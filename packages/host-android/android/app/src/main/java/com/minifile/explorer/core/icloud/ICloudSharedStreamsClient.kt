package com.minifile.explorer.core.icloud

import com.minifile.explorer.core.diag.Diag
import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.core.model.Clock
import com.minifile.explorer.core.model.JsonValue
import com.minifile.explorer.core.model.MiniJson
import com.minifile.explorer.core.vfs.PathUtils
import kotlinx.coroutines.CancellationException
import java.io.BufferedInputStream
import java.io.IOException
import java.io.InputStream
import java.io.InterruptedIOException
import java.net.URI
import java.net.URLDecoder
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
import java.time.Instant
import java.util.Base64
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import kotlin.math.min

data class SharedAlbumsListResult(
    val albums: List<ICloudSharedAlbum>,
    val softErrorMessage: String? = null,
)

/**
 * Strategy seam for authenticated iCloud Shared Albums (`sharedstreams`, spec §2.7, B1).
 */
interface ICloudSharedStreamsStrategy {
    val name: String
    suspend fun listAlbums(baseUrl: String, dsid: String): List<ICloudSharedAlbum>?
    suspend fun listAlbumItems(album: ICloudSharedAlbum): List<ICloudSharedAlbumItem>?
}

/**
 * Pure-JVM authenticated iCloud Shared Albums (`sharedstreams`) client (spec §2.7, R6).
 *
 * Implements ordered fallback across:
 * - Strategy 1 (`webgetalbumslist` + `webgetassets` with string `[offset, limit)` exclusive range
 *   parsing CloudKit-style `records` (`CPLMaster` + `CPLAsset` with `res*FileSize` fallback) as
 *   well as backward-compatible `photos`/`assets` derivative payloads), and
 * - Strategy 2 (`getchanges` + adaptive-halving `webgetalbumview`(<=10) + `webstream` +
 *   `webasseturls`(<=25)),
 * enforces [ICloudHostPolicy] on every `albumlocation`, `X-Apple-MMe-Host`, and CDN URL,
 * handles HTTP `330` redirects (max 3 hops), and fails soft with redacted key-shape breadcrumbs
 * and a user-visible retry hint (R6).
 */
class ICloudSharedStreamsClient(
    private val session: ICloudSessionClient,
    private val clock: Clock = Clock.SYSTEM,
    private val strategiesOverride: List<ICloudSharedStreamsStrategy>? = null,
) {
    companion object {
        private const val ROOT_SOFT_ERROR_KEY = "__SHARED_ALBUMS_ROOT__"
        private const val MAX_330_HOPS = 3
        private const val MAX_ALBUM_VIEW_BATCH = 10
        private const val MAX_ASSET_URLS_BATCH = 25
        private const val EXPIRY_REFRESH_MARGIN_MS = 60_000L
        private const val WEBGETASSETS_URL_TTL_MS = 150L * 60_000L
        private const val ASSETS_PAGE_SIZE = 100
        private const val MAX_ASSET_PAGES = 500
        private const val REFRESH_WINDOW_BACK = 5
        private const val REFRESH_WINDOW_AHEAD = 10
        private const val SHARED_STREAMS_CONTENT_TYPE = "text/plain;charset=UTF-8"

        private val VIDEO_UTIS = setOf(
            "public.mpeg-4",
            "com.apple.quicktime-movie",
            "com.apple.m4v-video",
            "public.mpeg-2-video",
            "public.avi",
        )

        private val VIDEO_EXTENSIONS = setOf(".mov", ".mp4", ".m4v", ".avi", ".3gp")
        private val IMAGE_EXTENSIONS = setOf(".jpg", ".jpeg", ".heic", ".heif", ".png", ".gif", ".webp", ".tif", ".tiff", ".dng")
    }

    private val lock = Any()
    private var cachedHostBaseUrl: String? = null
    private var cachedAlbums: List<ICloudSharedAlbum>? = null
    private val cachedItemsByAlbumGuid = HashMap<String, List<ICloudSharedAlbumItem>>()
    private val softErrorsByKey = ConcurrentHashMap<String, String>()

    fun softErrorForRoot(): String? = softErrorsByKey[ROOT_SOFT_ERROR_KEY]

    fun softErrorForAlbumName(albumDisplayName: String): String? {
        val fold = ICloudNameSanitizer.caseFoldKey(albumDisplayName)
        val guid = synchronized(lock) {
            cachedAlbums?.firstOrNull { ICloudNameSanitizer.caseFoldKey(it.displayName) == fold }?.albumGuid
        } ?: return null
        return softErrorsByKey[guid]
    }

    fun invalidateAll() {
        synchronized(lock) {
            cachedAlbums = null
            cachedItemsByAlbumGuid.clear()
        }
        softErrorsByKey.clear()
    }

    internal fun resolveInitialBaseUrl(): String {
        synchronized(lock) { cachedHostBaseUrl }?.let { return it }

        val explicit = session.webserviceUrl("sharedstreams")
        if (!explicit.isNullOrBlank()) {
            session.http.hostPolicy.validate(explicit)
            return explicit.trimEnd('/')
        }

        // Derive partition prefix pXX from ckdatabasews or drivews preserving .icloud.com.cn
        val peerUrl = session.webserviceUrl("ckdatabasews") ?: session.webserviceUrl("drivews")
        if (!peerUrl.isNullOrBlank()) {
            val derived = runCatching {
                val uri = URI(peerUrl)
                val host = uri.host ?: return@runCatching null
                val replaced = host
                    .replace("-ckdatabasews.", "-sharedstreams.", ignoreCase = true)
                    .replace("-drivews.", "-sharedstreams.", ignoreCase = true)
                if (replaced != host) {
                    val portPart = if (uri.port > 0) ":${uri.port}" else ""
                    "${uri.scheme}://$replaced$portPart"
                } else {
                    null
                }
            }.getOrNull()
            if (derived != null) {
                session.http.hostPolicy.validate(derived)
                return derived.trimEnd('/')
            }
        }

        return if (session.endpoints.isChinaMainland) {
            "https://p01-sharedstreams.icloud.com.cn"
        } else {
            "https://p01-sharedstreams.icloud.com"
        }
    }

    suspend fun listAlbums(forceRefresh: Boolean = false): SharedAlbumsListResult {
        if (!forceRefresh) {
            synchronized(lock) { cachedAlbums }?.let {
                softErrorsByKey.remove(ROOT_SOFT_ERROR_KEY)
                return SharedAlbumsListResult(albums = it, softErrorMessage = null)
            }
        }
        val dsid = session.currentDsid()
        if (dsid.isBlank()) {
            val hint = AppI18n.current()[Str.ICLOUD_SHARED_ALBUMS_LOAD_FAILED]
            softErrorsByKey[ROOT_SOFT_ERROR_KEY] = hint
            Diag.breadcrumb(Diag.VFS) { "icloud_sharedstreams soft_fail reason=missing_dsid" }
            return SharedAlbumsListResult(albums = emptyList(), softErrorMessage = hint)
        }

        val baseUrl = try {
            resolveInitialBaseUrl()
        } catch (ce: CancellationException) {
            throw ce
        } catch (auth: ICloudAuthException) {
            if (auth.kind == ICloudAuthErrorKind.REAUTH_REQUIRED || auth.kind == ICloudAuthErrorKind.PCS_REQUIRED) {
                throw auth
            }
            val hint = AppI18n.current()[Str.ICLOUD_SHARED_ALBUMS_LOAD_FAILED]
            softErrorsByKey[ROOT_SOFT_ERROR_KEY] = hint
            Diag.breadcrumb(Diag.VFS) { "icloud_sharedstreams soft_fail reason=${auth.kind}" }
            return SharedAlbumsListResult(albums = emptyList(), softErrorMessage = hint)
        }

        val strategies = strategiesOverride ?: listOf(
            PhotoStreamLibraryStrategy(),
            GetChangesWebStreamStrategy(),
        )
        val failures = ArrayList<String>(strategies.size)

        for (strategy in strategies) {
            try {
                val albums = strategy.listAlbums(baseUrl, dsid)
                if (albums != null) {
                    val disambiguated = disambiguateAlbumNames(albums)
                    synchronized(lock) { cachedAlbums = disambiguated }
                    softErrorsByKey.remove(ROOT_SOFT_ERROR_KEY)
                    return SharedAlbumsListResult(albums = disambiguated, softErrorMessage = null)
                }
            } catch (ce: CancellationException) {
                throw ce
            } catch (auth: ICloudAuthException) {
                if (auth.kind == ICloudAuthErrorKind.REAUTH_REQUIRED || auth.kind == ICloudAuthErrorKind.PCS_REQUIRED) {
                    throw auth
                }
                failures.add("strategy=${strategy.name} err=${auth.kind}")
            } catch (e: ShapeTelemetryException) {
                failures.add("strategy=${strategy.name} status=${e.status} keys=[${e.topKeys.joinToString(",")}]")
            } catch (e: Exception) {
                failures.add("strategy=${strategy.name} err=${e.javaClass.simpleName}")
            }
        }

        // Mandatory fail-soft + single redacted key-shape telemetry breadcrumb + visible R6 hint
        val hint = AppI18n.current()[Str.ICLOUD_SHARED_ALBUMS_LOAD_FAILED]
        softErrorsByKey[ROOT_SOFT_ERROR_KEY] = hint
        val telemetry = failures.joinToString("; ").ifEmpty { "none" }
        Diag.breadcrumb(Diag.VFS) { "icloud_sharedstreams soft_fail $telemetry" }
        return SharedAlbumsListResult(albums = emptyList(), softErrorMessage = hint)
    }

    suspend fun listAlbumItems(album: ICloudSharedAlbum, forceRefresh: Boolean = false): List<ICloudSharedAlbumItem> {
        if (!forceRefresh) {
            synchronized(lock) { cachedItemsByAlbumGuid[album.albumGuid] }?.let {
                softErrorsByKey.remove(album.albumGuid)
                return it
            }
        }
        val strategies = strategiesOverride ?: listOf(
            PhotoStreamLibraryStrategy(),
            GetChangesWebStreamStrategy(),
        )
        val failures = ArrayList<String>(strategies.size)
        for (strategy in strategies) {
            try {
                val items = strategy.listAlbumItems(album)
                if (items != null) {
                    val deduped = deduplicateSharedItems(items)
                    synchronized(lock) { cachedItemsByAlbumGuid[album.albumGuid] = deduped }
                    softErrorsByKey.remove(album.albumGuid)
                    return deduped
                }
            } catch (ce: CancellationException) {
                throw ce
            } catch (auth: ICloudAuthException) {
                if (auth.kind == ICloudAuthErrorKind.REAUTH_REQUIRED || auth.kind == ICloudAuthErrorKind.PCS_REQUIRED) {
                    throw auth
                }
                failures.add("strategy=${strategy.name} err=${auth.kind}")
            } catch (e: ShapeTelemetryException) {
                failures.add("strategy=${strategy.name} status=${e.status} keys=[${e.topKeys.joinToString(",")}]")
            } catch (e: Exception) {
                failures.add("strategy=${strategy.name} err=${e.javaClass.simpleName}")
            }
        }
        softErrorsByKey[album.albumGuid] = AppI18n.current()[Str.ICLOUD_SHARED_ALBUMS_LOAD_FAILED]
        val telemetry = failures.joinToString("; ").ifEmpty { "none" }
        Diag.breadcrumb(Diag.VFS) { "icloud_sharedstreams items_soft_fail $telemetry" }
        return emptyList()
    }

    fun openDownloadBlocking(item: ICloudSharedAlbumItem, offset: Long = 0L): InputStream {
        require(offset >= 0L) { "Negative offset: $offset" }
        var downloadUrl = resolveFreshDownloadUrlBlocking(item, forceRefresh = false)
        val opened = try {
            session.http.openDownloadBlocking(
                url = downloadUrl,
                offset = offset,
                cookieHeader = null, // NEVER attach cookies to signed CDN downloads!
                includeCookiesIfEligible = false,
            )
        } catch (apiErr: ICloudApiException) {
            if (apiErr.status in setOf(401, 403, 410)) {
                downloadUrl = resolveFreshDownloadUrlBlocking(item, forceRefresh = true)
                session.http.openDownloadBlocking(
                    url = downloadUrl,
                    offset = offset,
                    cookieHeader = null,
                    includeCookiesIfEligible = false,
                )
            } else {
                throw apiErr
            }
        }
        val buffered = BufferedInputStream(opened.stream, 64 * 1024)
        if (offset > 0L && opened.status == 200) {
            var remaining = offset
            val scratch = ByteArray(8192)
            while (remaining > 0L) {
                val n = buffered.read(scratch, 0, min(remaining, scratch.size.toLong()).toInt())
                if (n < 0) break
                remaining -= n
            }
        }
        val expectedBytes = when {
            opened.contentLength < 0L -> -1L
            offset > 0L && opened.status == 200 -> (opened.contentLength - offset).coerceAtLeast(0L)
            else -> opened.contentLength
        }
        return ICloudReconnectInputStream(
            label = item.filename,
            initialOffset = offset,
            initialExpectedBytes = expectedBytes,
            initialStream = buffered,
            initialDisconnect = opened.disconnect,
            reopenAtOffset = { resumeOffset ->
                val freshUrl = resolveFreshDownloadUrlBlocking(item, forceRefresh = true)
                session.http.openDownloadBlocking(
                    url = freshUrl,
                    offset = resumeOffset,
                    cookieHeader = null,
                    includeCookiesIfEligible = false,
                )
            },
        )
    }

    suspend fun resolveStreamUrl(item: ICloudSharedAlbumItem): String {
        val now = clock.nowMs()
        val cached = item.downloadUrl
        if (!cached.isNullOrBlank() && (item.urlExpiryMs <= 0L || item.urlExpiryMs - now > EXPIRY_REFRESH_MARGIN_MS)) {
            return session.http.hostPolicy.validate(cached).toASCIIString()
        }
        val resolved = refreshItemDownloadUrl(item)
            ?: cached
            ?: throw IOException("Unable to resolve Shared Album asset URL")
        return session.http.hostPolicy.validate(resolved).toASCIIString()
    }

    suspend fun fetchThumbnailBytes(item: ICloudSharedAlbumItem): ByteArray? {
        val url = item.thumbUrl?.takeIf { it.isNotBlank() }
            ?: (if (!item.isVideo) item.downloadUrl?.takeIf { it.isNotBlank() } else null)
            ?: return null
        return fetchSharedCdnWithRefresh(url, maxBytes = 4 * 1024 * 1024) {
            if (item.sourceKind == ICloudSharedAlbumItemSource.WEBGETASSETS) {
                val refreshed = refreshWebGetAssetsItem(item)
                refreshed?.thumbUrl?.takeIf { it.isNotBlank() }
                    ?: (if (!item.isVideo) refreshed?.downloadUrl?.takeIf { it.isNotBlank() } else null)
            } else {
                val refreshed = fetchAssetUrlsBatch(item.album.albumLocation, listOf(item.photoGuid))
                if (item.isVideo) {
                    val key = item.thumbChecksum ?: return@fetchSharedCdnWithRefresh null
                    refreshed[key]?.url
                } else {
                    val key = item.thumbChecksum ?: item.checksum
                    refreshed[key]?.url ?: refreshed[item.checksum]?.url
                }
            }
        }
    }

    suspend fun fetchPreviewBytes(item: ICloudSharedAlbumItem): ByteArray? {
        val url = if (item.isVideo) {
            item.previewUrl?.takeIf { it.isNotBlank() }
                ?: item.thumbUrl?.takeIf { it.isNotBlank() }
                ?: return null
        } else {
            val resolvedStream = try {
                item.previewUrl?.takeIf { it.isNotBlank() } ?: resolveStreamUrl(item)
            } catch (ce: CancellationException) {
                throw ce
            } catch (auth: ICloudAuthException) {
                if (auth.kind == ICloudAuthErrorKind.REAUTH_REQUIRED || auth.kind == ICloudAuthErrorKind.PCS_REQUIRED) {
                    throw auth
                }
                null
            } catch (_: Exception) {
                null
            }
            resolvedStream ?: item.thumbUrl?.takeIf { it.isNotBlank() } ?: return null
        }
        return fetchSharedCdnWithRefresh(url, maxBytes = 24 * 1024 * 1024) {
            if (item.sourceKind == ICloudSharedAlbumItemSource.WEBGETASSETS) {
                val refreshed = refreshWebGetAssetsItem(item)
                if (item.isVideo) {
                    refreshed?.previewUrl?.takeIf { it.isNotBlank() }
                        ?: refreshed?.thumbUrl?.takeIf { it.isNotBlank() }
                } else {
                    refreshed?.previewUrl?.takeIf { it.isNotBlank() }
                        ?: refreshed?.downloadUrl?.takeIf { it.isNotBlank() }
                        ?: refreshed?.thumbUrl?.takeIf { it.isNotBlank() }
                }
            } else {
                val refreshed = fetchAssetUrlsBatch(item.album.albumLocation, listOf(item.photoGuid))
                if (item.isVideo) {
                    val key = item.thumbChecksum ?: return@fetchSharedCdnWithRefresh null
                    refreshed[key]?.url
                } else {
                    refreshed[item.checksum]?.url ?: refreshed.values.firstOrNull()?.url
                }
            }
        }
    }

    private suspend fun fetchSharedCdnWithRefresh(
        initialUrl: String,
        maxBytes: Int,
        refreshUrl: suspend () -> String?,
    ): ByteArray? {
        return try {
            session.http.fetchBytesCancellable(initialUrl, maxBytes = maxBytes)
        } catch (ce: CancellationException) {
            throw ce
        } catch (apiErr: ICloudApiException) {
            if (apiErr.status in setOf(401, 403, 410)) {
                val fresh = try {
                    refreshUrl()
                } catch (ce: CancellationException) {
                    throw ce
                } catch (_: Exception) {
                    null
                } ?: return null
                try {
                    session.http.fetchBytesCancellable(fresh, maxBytes = maxBytes)
                } catch (ce: CancellationException) {
                    throw ce
                } catch (_: Exception) {
                    null
                }
            } else {
                null
            }
        } catch (_: Exception) {
            null
        }
    }

    private suspend fun refreshItemDownloadUrl(item: ICloudSharedAlbumItem): String? {
        if (item.sourceKind == ICloudSharedAlbumItemSource.WEBGETASSETS) {
            val refreshed = refreshWebGetAssetsItem(item)
            if (!refreshed?.downloadUrl.isNullOrBlank()) {
                return refreshed!!.downloadUrl
            }
            return null
        }
        val refreshed = fetchAssetUrlsBatch(item.album.albumLocation, listOf(item.photoGuid))
        return refreshed[item.checksum]?.url ?: refreshed.values.firstOrNull()?.url
    }

    private fun resolveFreshDownloadUrlBlocking(item: ICloudSharedAlbumItem, forceRefresh: Boolean): String {
        val now = clock.nowMs()
        val cached = item.downloadUrl
        if (!forceRefresh && !cached.isNullOrBlank() &&
            (item.urlExpiryMs <= 0L || item.urlExpiryMs - now > EXPIRY_REFRESH_MARGIN_MS)
        ) {
            return session.http.hostPolicy.validate(cached).toASCIIString()
        }
        val resolved = if (item.sourceKind == ICloudSharedAlbumItemSource.WEBGETASSETS) {
            refreshWebGetAssetsItemBlocking(item)?.downloadUrl
        } else {
            val refreshed = fetchAssetUrlsBatchBlocking(item.album.albumLocation, listOf(item.photoGuid))
            refreshed[item.checksum]?.url ?: refreshed.values.firstOrNull()?.url
        } ?: cached
            ?: throw IOException("Unable to resolve Shared Album asset URL")
        return session.http.hostPolicy.validate(resolved).toASCIIString()
    }

    private suspend fun refreshWebGetAssetsItem(item: ICloudSharedAlbumItem): ICloudSharedAlbumItem? {
        val albumBase = item.album.albumLocation.trimEnd('/')
        if (item.assetIndex >= 0) {
            val start = (item.assetIndex - REFRESH_WINDOW_BACK).coerceAtLeast(0)
            val end = item.assetIndex + REFRESH_WINDOW_AHEAD
            val windowItems = try {
                fetchWebGetAssetsWindow(albumBase, item.album, start, end)
            } catch (ce: CancellationException) {
                throw ce
            } catch (auth: ICloudAuthException) {
                if (auth.kind == ICloudAuthErrorKind.REAUTH_REQUIRED || auth.kind == ICloudAuthErrorKind.PCS_REQUIRED) {
                    throw auth
                }
                emptyList()
            } catch (_: Exception) {
                emptyList()
            }
            val hit = findMatchingRefreshedItem(windowItems, item)
            if (hit != null) {
                updateCachedItem(item.album.albumGuid, hit)
                return hit
            }
        }
        val full = try {
            listAlbumItems(item.album, forceRefresh = true)
        } catch (ce: CancellationException) {
            throw ce
        } catch (auth: ICloudAuthException) {
            if (auth.kind == ICloudAuthErrorKind.REAUTH_REQUIRED || auth.kind == ICloudAuthErrorKind.PCS_REQUIRED) {
                throw auth
            }
            emptyList()
        } catch (_: Exception) {
            emptyList()
        }
        return findMatchingRefreshedItem(full, item)
    }

    private fun refreshWebGetAssetsItemBlocking(item: ICloudSharedAlbumItem): ICloudSharedAlbumItem? {
        val albumBase = item.album.albumLocation.trimEnd('/')
        if (item.assetIndex >= 0) {
            val start = (item.assetIndex - REFRESH_WINDOW_BACK).coerceAtLeast(0)
            val end = item.assetIndex + REFRESH_WINDOW_AHEAD
            val windowItems = try {
                fetchWebGetAssetsWindowBlocking(albumBase, item.album, start, end)
            } catch (ie: InterruptedIOException) {
                throw ie
            } catch (auth: ICloudAuthException) {
                if (auth.kind == ICloudAuthErrorKind.REAUTH_REQUIRED || auth.kind == ICloudAuthErrorKind.PCS_REQUIRED) {
                    throw auth
                }
                emptyList()
            } catch (_: Exception) {
                emptyList()
            }
            val hit = findMatchingRefreshedItem(windowItems, item)
            if (hit != null) {
                updateCachedItem(item.album.albumGuid, hit)
                return hit
            }
        }
        val full = try {
            listWebGetAssetsCloudKitBlocking(item.album)
        } catch (ie: InterruptedIOException) {
            throw ie
        } catch (auth: ICloudAuthException) {
            if (auth.kind == ICloudAuthErrorKind.REAUTH_REQUIRED || auth.kind == ICloudAuthErrorKind.PCS_REQUIRED) {
                throw auth
            }
            emptyList()
        } catch (_: Exception) {
            emptyList()
        }
        val hit = findMatchingRefreshedItem(full, item)
        if (hit != null) {
            updateCachedItem(item.album.albumGuid, hit)
        }
        return hit
    }

    private fun findMatchingRefreshedItem(
        candidates: List<ICloudSharedAlbumItem>,
        target: ICloudSharedAlbumItem,
    ): ICloudSharedAlbumItem? =
        candidates.firstOrNull { it.photoGuid == target.photoGuid }
            ?: target.masterRecordName.takeIf { it.isNotBlank() }?.let { master ->
                candidates.firstOrNull { it.masterRecordName == master }
            }

    private fun updateCachedItem(albumGuid: String, updated: ICloudSharedAlbumItem) {
        synchronized(lock) {
            val existing = cachedItemsByAlbumGuid[albumGuid] ?: return
            val idx = existing.indexOfFirst { it.photoGuid == updated.photoGuid }.let { exact ->
                if (exact >= 0 || updated.masterRecordName.isBlank()) {
                    exact
                } else {
                    existing.indexOfFirst { it.masterRecordName == updated.masterRecordName }
                }
            }
            if (idx >= 0) {
                val copy = existing.toMutableList()
                // Preserve deduplicated display filename already exposed in the VFS tree
                copy[idx] = updated.copy(filename = existing[idx].filename)
                cachedItemsByAlbumGuid[albumGuid] = copy
            }
        }
    }

    // =========================================================================
    // HTTP 330 Redirect-Aware POST Helper (`X-Apple-MMe-Host` validated via hostPolicy)
    // =========================================================================

    private class ShapeTelemetryException(
        val status: Int,
        val topKeys: List<String>,
    ) : IOException("SharedStreams unexpected shape (HTTP $status, keys=$topKeys)")

    private fun appendSharedStreamsQuery(url: String): String {
        val existingQuery = runCatching { URI(ICloudHostPolicy.sanitizeUrlForUri(url)).rawQuery }.getOrNull().orEmpty()
        val existingKeys = existingQuery.split('&')
            .mapNotNull { part -> part.substringBefore('=').takeIf { it.isNotEmpty() }?.lowercase(Locale.ROOT) }
            .toSet()
        val params = ArrayList<Pair<String, String>>(3)
        val clientId = session.adpClientId()
        if (clientId.isNotBlank() && "clientid" !in existingKeys) {
            params.add("clientId" to clientId)
        }
        val dsid = session.currentDsid()
        if (dsid.isNotBlank() && "dsid" !in existingKeys) {
            params.add("dsid" to dsid)
        }
        if ("remapenums" !in existingKeys) {
            params.add("remapEnums" to "true")
        }
        return ICloudHttp.appendQuery(url, params)
    }

    private suspend fun postWith330Redirect(
        baseUrl: String,
        pathSuffix: String,
        body: JsonValue.Obj,
        cacheHostOnRedirect: Boolean,
    ): ICloudHttpResponse {
        var currentBase = baseUrl.trimEnd('/')
        var hops = 0
        val payload = MiniJson.stringify(body).toByteArray(Charsets.UTF_8)

        while (true) {
            val fullUrl = appendSharedStreamsQuery("$currentBase/${pathSuffix.trimStart('/')}")
            session.http.hostPolicy.validate(fullUrl)
            val resp = session.executeAuthenticated(
                method = "POST",
                url = fullUrl,
                contentType = SHARED_STREAMS_CONTENT_TYPE,
                bodyBytes = payload,
                idempotentRead = false,
                pcsService = ICloudPcsService.PHOTOS,
            )
            if (resp.status == 330 && hops < MAX_330_HOPS) {
                val mmeHost = resp.header("X-Apple-MMe-Host")
                    ?: resp.parseJsonObjectOrNull()?.str("X-Apple-MMe-Host")
                if (!mmeHost.isNullOrBlank()) {
                    val validatedHost = session.http.hostPolicy.validateCookieEligibleHost(mmeHost)
                    val curUri = URI(ICloudHostPolicy.sanitizeUrlForUri(currentBase))
                    val scheme = curUri.scheme ?: "https"
                    val preservedPath = curUri.rawPath?.trimEnd('/').orEmpty()
                    currentBase = "$scheme://$validatedHost$preservedPath"
                    if (cacheHostOnRedirect) {
                        synchronized(lock) { cachedHostBaseUrl = "$scheme://$validatedHost" }
                    }
                    hops++
                    continue
                }
            }
            return resp
        }
    }

    private fun postWith330RedirectBlocking(
        baseUrl: String,
        pathSuffix: String,
        body: JsonValue.Obj,
    ): ICloudHttpResponse {
        var currentBase = baseUrl.trimEnd('/')
        var hops = 0
        val payload = MiniJson.stringify(body).toByteArray(Charsets.UTF_8)

        while (true) {
            val fullUrl = appendSharedStreamsQuery("$currentBase/${pathSuffix.trimStart('/')}")
            session.http.hostPolicy.validate(fullUrl)
            val resp = session.executeAuthenticatedBlocking(
                method = "POST",
                url = fullUrl,
                contentType = SHARED_STREAMS_CONTENT_TYPE,
                bodyBytes = payload,
                pcsService = ICloudPcsService.PHOTOS,
            )
            if (resp.status == 330 && hops < MAX_330_HOPS) {
                val mmeHost = resp.header("X-Apple-MMe-Host")
                    ?: resp.parseJsonObjectOrNull()?.str("X-Apple-MMe-Host")
                if (!mmeHost.isNullOrBlank()) {
                    val validatedHost = session.http.hostPolicy.validateCookieEligibleHost(mmeHost)
                    val curUri = URI(ICloudHostPolicy.sanitizeUrlForUri(currentBase))
                    val scheme = curUri.scheme ?: "https"
                    val preservedPath = curUri.rawPath?.trimEnd('/').orEmpty()
                    currentBase = "$scheme://$validatedHost$preservedPath"
                    hops++
                    continue
                }
            }
            return resp
        }
    }

    // =========================================================================
    // Strategy 1 — Primary (`webgetalbumslist` + `webgetassets` CloudKit `records`)
    // =========================================================================

    private fun buildWebGetAssetsBody(
        album: ICloudSharedAlbum,
        offset: Int,
        endIndex: Int,
        includeCtag: Boolean,
    ): JsonValue.Obj {
        val pairs = ArrayList<Pair<String, JsonValue>>(4)
        pairs.add("albumguid" to JsonValue.Str(album.albumGuid))
        pairs.add("offset" to JsonValue.Str(offset.toString()))
        pairs.add("limit" to JsonValue.Str(endIndex.toString()))
        if (includeCtag && album.albumCtag.isNotBlank()) {
            pairs.add("albumctag" to JsonValue.Str(album.albumCtag))
        }
        return MiniJson.obj(*pairs.toTypedArray())
    }

    private suspend fun fetchWebGetAssetsWindow(
        albumBase: String,
        album: ICloudSharedAlbum,
        startOffset: Int,
        endIndex: Int,
    ): List<ICloudSharedAlbumItem> {
        session.http.hostPolicy.validate(albumBase)
        val body = buildWebGetAssetsBody(album, startOffset, endIndex, includeCtag = false)
        val resp = postWith330Redirect(
            baseUrl = albumBase,
            pathSuffix = "webgetassets",
            body = body,
            cacheHostOnRedirect = false,
        )
        val root = resp.parseJsonObjectOrNull() ?: return emptyList()
        if (resp.status !in 200..299) return emptyList()
        val records = root.arr("records")?.items ?: return emptyList()
        val masters = LinkedHashMap<String, JsonValue.Obj>()
        val assets = ArrayList<JsonValue.Obj>()
        for (entry in records) {
            val obj = entry as? JsonValue.Obj ?: continue
            when (obj.str("recordType")) {
                "CPLMaster" -> obj.str("recordName")?.takeIf { it.isNotBlank() }?.let { masters[it] = obj }
                "CPLAsset" -> assets.add(obj)
            }
        }
        return buildSharedItemsFromCloudKitRecords(album, assets, masters, startIndex = startOffset)
    }

    private fun fetchWebGetAssetsWindowBlocking(
        albumBase: String,
        album: ICloudSharedAlbum,
        startOffset: Int,
        endIndex: Int,
    ): List<ICloudSharedAlbumItem> {
        session.http.hostPolicy.validate(albumBase)
        val body = buildWebGetAssetsBody(album, startOffset, endIndex, includeCtag = false)
        val resp = postWith330RedirectBlocking(
            baseUrl = albumBase,
            pathSuffix = "webgetassets",
            body = body,
        )
        val root = resp.parseJsonObjectOrNull() ?: return emptyList()
        if (resp.status !in 200..299) return emptyList()
        val records = root.arr("records")?.items ?: return emptyList()
        val masters = LinkedHashMap<String, JsonValue.Obj>()
        val assets = ArrayList<JsonValue.Obj>()
        for (entry in records) {
            val obj = entry as? JsonValue.Obj ?: continue
            when (obj.str("recordType")) {
                "CPLMaster" -> obj.str("recordName")?.takeIf { it.isNotBlank() }?.let { masters[it] = obj }
                "CPLAsset" -> assets.add(obj)
            }
        }
        return buildSharedItemsFromCloudKitRecords(album, assets, masters, startIndex = startOffset)
    }

    private fun listWebGetAssetsCloudKitBlocking(album: ICloudSharedAlbum): List<ICloudSharedAlbumItem> {
        val albumBase = album.albumLocation.trimEnd('/')
        session.http.hostPolicy.validate(albumBase)
        val mastersByName = LinkedHashMap<String, JsonValue.Obj>()
        val orderedAssets = ArrayList<JsonValue.Obj>()
        val seenAssetNames = HashSet<String>()
        var offset = 0

        for (pageIdx in 0 until MAX_ASSET_PAGES) {
            val endIndex = offset + ASSETS_PAGE_SIZE
            val body = buildWebGetAssetsBody(album, offset, endIndex, includeCtag = false)
            val resp = postWith330RedirectBlocking(
                baseUrl = albumBase,
                pathSuffix = "webgetassets",
                body = body,
            )
            val root = resp.parseJsonObjectOrNull()
            if (resp.status !in 200..299 || root == null) break
            val records = root.arr("records")?.items ?: break
            if (records.isEmpty()) break

            var pageAssets = 0
            var newAssets = 0
            var pageMasters = 0
            var newMasters = 0
            for (entry in records) {
                val obj = entry as? JsonValue.Obj ?: continue
                val recName = obj.str("recordName").orEmpty()
                when (obj.str("recordType")) {
                    "CPLMaster" -> {
                        pageMasters++
                        if (recName.isNotEmpty()) {
                            if (mastersByName.put(recName, obj) == null) newMasters++
                        }
                    }
                    "CPLAsset" -> {
                        pageAssets++
                        if (recName.isEmpty() || seenAssetNames.add(recName)) {
                            orderedAssets.add(obj)
                            newAssets++
                        }
                    }
                }
            }
            if (pageAssets == 0 && pageMasters == 0) break
            if (pageAssets > 0) {
                if (newAssets == 0 || pageAssets < ASSETS_PAGE_SIZE) break
            } else {
                if (newMasters == 0 || pageMasters < ASSETS_PAGE_SIZE) break
            }
            offset = endIndex
        }
        return buildSharedItemsFromCloudKitRecords(album, orderedAssets, mastersByName, startIndex = 0)
    }

    private inner class PhotoStreamLibraryStrategy : ICloudSharedStreamsStrategy {
        override val name: String = "webgetalbumslist"

        override suspend fun listAlbums(baseUrl: String, dsid: String): List<ICloudSharedAlbum>? {
            val resp = postWith330Redirect(
                baseUrl = baseUrl,
                pathSuffix = "$dsid/sharedstreams/webgetalbumslist",
                body = MiniJson.obj(),
                cacheHostOnRedirect = true,
            )
            val root = resp.parseJsonObjectOrNull()
            if (resp.status !in 200..299 || root == null) {
                throw ShapeTelemetryException(resp.status, root?.entries?.keys?.sorted().orEmpty())
            }
            val arr = root.arr("albums")
                ?: throw ShapeTelemetryException(resp.status, root.entries.keys.sorted())
            return parseSharedAlbumList(arr.items)
        }

        override suspend fun listAlbumItems(album: ICloudSharedAlbum): List<ICloudSharedAlbumItem>? {
            val albumBase = album.albumLocation.trimEnd('/')
            session.http.hostPolicy.validate(albumBase)

            val mastersByName = LinkedHashMap<String, JsonValue.Obj>()
            val orderedAssets = ArrayList<JsonValue.Obj>()
            val seenAssetNames = HashSet<String>()
            val legacyPhotos = ArrayList<JsonValue.Obj>()
            val seenLegacyGuids = HashSet<String>()
            var sawCloudKitRecords = false
            var includeCtag = album.albumCtag.isNotBlank()
            var offset = 0

            for (pageIdx in 0 until MAX_ASSET_PAGES) {
                val endIndex = offset + ASSETS_PAGE_SIZE
                var resp = postWith330Redirect(
                    baseUrl = albumBase,
                    pathSuffix = "webgetassets",
                    body = buildWebGetAssetsBody(album, offset, endIndex, includeCtag = includeCtag),
                    cacheHostOnRedirect = false,
                )
                // If Apple rejects a stale albumctag (on page 0 or mid-pagination drift), retry once without albumctag.
                if (includeCtag && resp.status in setOf(400, 500)) {
                    includeCtag = false
                    resp = postWith330Redirect(
                        baseUrl = albumBase,
                        pathSuffix = "webgetassets",
                        body = buildWebGetAssetsBody(album, offset, endIndex, includeCtag = false),
                        cacheHostOnRedirect = false,
                    )
                }

                val root = resp.parseJsonObjectOrNull()
                if (resp.status !in 200..299 || root == null) {
                    throw ShapeTelemetryException(resp.status, root?.entries?.keys?.sorted().orEmpty())
                }

                val recordsArr = root.arr("records")
                if (recordsArr != null) {
                    sawCloudKitRecords = true
                    if (recordsArr.items.isEmpty()) break

                    var pageAssets = 0
                    var newAssets = 0
                    var pageMasters = 0
                    var newMasters = 0
                    for (entry in recordsArr.items) {
                        val obj = entry as? JsonValue.Obj ?: continue
                        val recName = obj.str("recordName").orEmpty()
                        when (obj.str("recordType")) {
                            "CPLMaster" -> {
                                pageMasters++
                                if (recName.isNotEmpty()) {
                                    if (mastersByName.put(recName, obj) == null) newMasters++
                                }
                            }
                            "CPLAsset" -> {
                                pageAssets++
                                if (recName.isEmpty() || seenAssetNames.add(recName)) {
                                    orderedAssets.add(obj)
                                    newAssets++
                                }
                            }
                        }
                    }
                    if (pageAssets == 0 && pageMasters == 0) break
                    if (pageAssets > 0) {
                        if (newAssets == 0 || pageAssets < ASSETS_PAGE_SIZE) break
                    } else {
                        if (newMasters == 0 || pageMasters < ASSETS_PAGE_SIZE) break
                    }
                    offset = endIndex
                    continue
                }

                // Backward-compatible legacy `photos` / `assets` derivative payload
                val items = root.arr("photos")?.items ?: root.arr("assets")?.items
                    ?: throw ShapeTelemetryException(resp.status, root.entries.keys.sorted())
                val objs = items.mapNotNull { it as? JsonValue.Obj }
                var newLegacy = 0
                for (obj in objs) {
                    val guid = obj.str("photoGuid") ?: obj.str("guid")
                    if (guid == null || seenLegacyGuids.add(guid)) {
                        legacyPhotos.add(obj)
                        newLegacy++
                    }
                }
                if (objs.size < ASSETS_PAGE_SIZE || newLegacy == 0) break
                offset = endIndex
            }

            return if (sawCloudKitRecords) {
                buildSharedItemsFromCloudKitRecords(album, orderedAssets, mastersByName, startIndex = 0)
            } else {
                buildSharedItemsFromPhotoObjects(album, legacyPhotos)
            }
        }
    }

    // =========================================================================
    // Strategy 2 — Fallback (`getchanges` + `webgetalbumview` + `webstream` + `webasseturls`)
    // =========================================================================

    private data class AlbumViewInfo(
        val name: String?,
        val ctag: String?,
    )

    private inner class GetChangesWebStreamStrategy : ICloudSharedStreamsStrategy {
        override val name: String = "getchanges"

        override suspend fun listAlbums(baseUrl: String, dsid: String): List<ICloudSharedAlbum>? {
            val resp = postWith330Redirect(
                baseUrl = baseUrl,
                pathSuffix = "$dsid/sharedstreams/getchanges",
                body = MiniJson.obj("rootctag" to JsonValue.Null),
                cacheHostOnRedirect = true,
            )
            val root = resp.parseJsonObjectOrNull()
            if (resp.status !in 200..299 || root == null) {
                throw ShapeTelemetryException(resp.status, root?.entries?.keys?.sorted().orEmpty())
            }
            val arr = root.arr("albums")
                ?: throw ShapeTelemetryException(resp.status, root.entries.keys.sorted())
            val parsed = parseSharedAlbumList(arr.items).toMutableList()

            // Resolve missing album titles (and optional albumctags) via webgetalbumview in batches of <= 10 GUIDs
            val missingGuids = parsed.filter { it.rawName.isBlank() }.map { it.albumGuid }
            if (missingGuids.isNotEmpty()) {
                val views = fetchAlbumViewsBatch(baseUrl, dsid, missingGuids)
                for (i in parsed.indices) {
                    val cur = parsed[i]
                    val info = views[cur.albumGuid] ?: continue
                    val title = if (cur.rawName.isBlank()) info.name else cur.rawName
                    val ctag = cur.albumCtag.ifBlank { info.ctag.orEmpty() }
                    if (!title.isNullOrBlank() || ctag != cur.albumCtag) {
                        val effectiveRaw = title.orEmpty()
                        parsed[i] = cur.copy(
                            albumCtag = ctag,
                            rawName = effectiveRaw,
                            displayName = ICloudNameSanitizer.displaySegment(effectiveRaw, cur.albumGuid),
                        )
                    }
                }
            }
            return parsed
        }

        private suspend fun fetchAlbumViewsBatch(
            baseUrl: String,
            dsid: String,
            guids: List<String>,
        ): Map<String, AlbumViewInfo> {
            val out = HashMap<String, AlbumViewInfo>()
            val queue = ArrayDeque<List<String>>()
            for (chunk in guids.chunked(MAX_ALBUM_VIEW_BATCH)) {
                queue.addLast(chunk)
            }
            while (queue.isNotEmpty()) {
                val chunk = queue.removeFirst()
                val resp = try {
                    postWith330Redirect(
                        baseUrl = baseUrl,
                        pathSuffix = "$dsid/sharedstreams/webgetalbumview",
                        body = MiniJson.obj("albumguids" to JsonValue.Arr(chunk.map { JsonValue.Str(it) })),
                        cacheHostOnRedirect = false,
                    )
                } catch (ce: CancellationException) {
                    throw ce
                } catch (auth: ICloudAuthException) {
                    if (auth.kind == ICloudAuthErrorKind.REAUTH_REQUIRED || auth.kind == ICloudAuthErrorKind.PCS_REQUIRED) {
                        throw auth
                    }
                    null
                } catch (_: Exception) {
                    null
                }
                if (resp == null || resp.status !in 200..299) {
                    // Adaptive batch halving only when Apple rejects a multi-GUID batch (not offline/404)
                    if (resp != null && resp.status in setOf(400, 413, 500, 502, 503) && chunk.size > 1) {
                        val mid = chunk.size / 2
                        queue.addLast(chunk.subList(0, mid))
                        queue.addLast(chunk.subList(mid, chunk.size))
                    }
                    continue
                }
                val parsed = resp.parseJsonValueOrNull() ?: continue
                // Tolerate both array and map response shapes defensively
                when (parsed) {
                    is JsonValue.Arr -> {
                        for (entry in parsed.items) {
                            val obj = entry as? JsonValue.Obj ?: continue
                            val guid = obj.str("albumguid") ?: obj.str("albumGuid") ?: obj.str("guid") ?: continue
                            val name = extractAlbumTitle(obj)
                            val ctag = obj.str("albumctag") ?: obj.str("albumCtag") ?: obj.str("ctag")
                            if (!name.isNullOrBlank() || !ctag.isNullOrBlank()) {
                                out[guid] = AlbumViewInfo(name = name, ctag = ctag)
                            }
                        }
                    }
                    is JsonValue.Obj -> {
                        val arr = parsed.arr("albums")?.items
                        if (arr != null) {
                            for (entry in arr) {
                                val obj = entry as? JsonValue.Obj ?: continue
                                val guid = obj.str("albumguid") ?: obj.str("albumGuid") ?: obj.str("guid") ?: continue
                                val name = extractAlbumTitle(obj)
                                val ctag = obj.str("albumctag") ?: obj.str("albumCtag") ?: obj.str("ctag")
                                if (!name.isNullOrBlank() || !ctag.isNullOrBlank()) {
                                    out[guid] = AlbumViewInfo(name = name, ctag = ctag)
                                }
                            }
                        } else {
                            for ((k, v) in parsed.entries) {
                                val obj = v as? JsonValue.Obj ?: continue
                                val name = extractAlbumTitle(obj)
                                val ctag = obj.str("albumctag") ?: obj.str("albumCtag") ?: obj.str("ctag")
                                if (!name.isNullOrBlank() || !ctag.isNullOrBlank()) {
                                    out[k] = AlbumViewInfo(name = name, ctag = ctag)
                                }
                            }
                        }
                    }
                    else -> Unit
                }
            }
            return out
        }

        override suspend fun listAlbumItems(album: ICloudSharedAlbum): List<ICloudSharedAlbumItem>? {
            val albumBase = album.albumLocation.trimEnd('/')
            session.http.hostPolicy.validate(albumBase)
            val resp = postWith330Redirect(
                baseUrl = albumBase,
                pathSuffix = "webstream",
                body = MiniJson.obj("streamCtag" to JsonValue.Null),
                cacheHostOnRedirect = false,
            )
            val root = resp.parseJsonObjectOrNull()
            if (resp.status !in 200..299 || root == null) {
                throw ShapeTelemetryException(resp.status, root?.entries?.keys?.sorted().orEmpty())
            }
            val photos = root.arr("photos")?.items
                ?: throw ShapeTelemetryException(resp.status, root.entries.keys.sorted())
            return buildSharedItemsFromPhotoObjects(album, photos.mapNotNull { it as? JsonValue.Obj })
        }
    }

    // =========================================================================
    // CloudKit `webgetassets` Record Parsing (`CPLMaster` + `CPLAsset`)
    // =========================================================================

    private data class CkSharedRendition(
        val url: String,
        val size: Long,
        val fileType: String,
        val checksum: String,
    )

    private fun buildSharedItemsFromCloudKitRecords(
        album: ICloudSharedAlbum,
        orderedAssets: List<JsonValue.Obj>,
        mastersByName: Map<String, JsonValue.Obj>,
        startIndex: Int,
    ): List<ICloudSharedAlbumItem> {
        val out = ArrayList<ICloudSharedAlbumItem>(maxOf(orderedAssets.size, mastersByName.size))
        if (orderedAssets.isNotEmpty()) {
            for ((idx, assetObj) in orderedAssets.withIndex()) {
                val assetFields = assetObj.obj("fields") ?: MiniJson.obj()
                if (ckBoolField(assetFields, "isDeleted") || ckBoolField(assetFields, "isExpunged")) {
                    continue
                }
                val masterRef = assetFields.obj("masterRef")?.obj("value")?.str("recordName")
                val masterObj = masterRef?.let { mastersByName[it] } ?: continue
                buildCloudKitSharedItem(
                    album = album,
                    masterObj = masterObj,
                    assetObj = assetObj,
                    assetIndex = startIndex + idx,
                )?.let(out::add)
            }
        } else if (mastersByName.isNotEmpty()) {
            // Defensive fallback if a server returns standalone CPLMaster records without CPLAsset records
            var idx = 0
            for (masterObj in mastersByName.values) {
                val masterFields = masterObj.obj("fields") ?: MiniJson.obj()
                if (ckBoolField(masterFields, "isDeleted") || ckBoolField(masterFields, "isExpunged")) {
                    idx++
                    continue
                }
                buildCloudKitSharedItem(
                    album = album,
                    masterObj = masterObj,
                    assetObj = null,
                    assetIndex = startIndex + idx,
                )?.let(out::add)
                idx++
            }
        }
        return out
    }

    private fun buildCloudKitSharedItem(
        album: ICloudSharedAlbum,
        masterObj: JsonValue.Obj,
        assetObj: JsonValue.Obj?,
        assetIndex: Int,
    ): ICloudSharedAlbumItem? {
        val masterName = masterObj.str("recordName").orEmpty()
        val assetName = assetObj?.str("recordName")?.takeIf { it.isNotBlank() } ?: masterName
        if (assetName.isBlank()) return null

        val masterFields = masterObj.obj("fields") ?: MiniJson.obj()
        val assetFields = assetObj?.obj("fields") ?: MiniJson.obj()

        val resOriginal = parseCkSharedRendition(masterFields, "resOriginal")
        val resJPEGFull = parseCkSharedRendition(assetFields, "resJPEGFull")
            ?: parseCkSharedRendition(masterFields, "resJPEGFull")
        val resJPEGLarge = parseCkSharedRendition(assetFields, "resJPEGLarge")
            ?: parseCkSharedRendition(masterFields, "resJPEGLarge")
        val resJPEGMed = parseCkSharedRendition(assetFields, "resJPEGMed")
            ?: parseCkSharedRendition(masterFields, "resJPEGMed")
        val resJPEGThumb = parseCkSharedRendition(assetFields, "resJPEGThumb")
            ?: parseCkSharedRendition(masterFields, "resJPEGThumb")
        val resVidFull = parseCkSharedRendition(assetFields, "resVidFull")
            ?: parseCkSharedRendition(masterFields, "resVidFull")
        val resVidMed = parseCkSharedRendition(assetFields, "resVidMed")
            ?: parseCkSharedRendition(masterFields, "resVidMed")
        val resVidSmall = parseCkSharedRendition(assetFields, "resVidSmall")
            ?: parseCkSharedRendition(masterFields, "resVidSmall")
        val hasLiveCompl = parseCkSharedRendition(masterFields, "resOriginalVidCompl") != null

        val decodedFilename = decodeFilenameEnc(masterFields.obj("filenameEnc"))
            ?: decodeFilenameEnc(assetFields.obj("filenameEnc"))
        val itemType = masterFields.obj("itemType")?.str("value")?.trim()?.takeIf { it.isNotEmpty() }
        val origFileType = resOriginal?.fileType?.takeIf { it.isNotEmpty() }

        val isVideo = detectCloudKitVideo(
            itemType = itemType,
            origFileType = origFileType,
            filename = decodedFilename,
            hasVideoRendition = resVidFull != null || resVidMed != null || resVidSmall != null,
            hasLiveCompanion = hasLiveCompl,
        )

        val origIsImage = origFileType != null && isImageUti(origFileType)
        val downloadRendition = if (isVideo) {
            listOfNotNull(
                resOriginal?.takeIf { !origIsImage },
                resVidFull,
                resVidMed,
                resVidSmall,
                resOriginal,
            ).firstOrNull()
        } else {
            listOfNotNull(
                resOriginal,
                resJPEGFull,
                resJPEGLarge,
                resJPEGMed,
                resJPEGThumb,
            ).firstOrNull()
        } ?: return null

        val thumbRendition = if (isVideo) {
            listOfNotNull(
                resJPEGThumb,
                resJPEGMed,
                resJPEGLarge,
                resJPEGFull,
                resOriginal?.takeIf { origIsImage },
            ).firstOrNull()
        } else {
            listOfNotNull(
                resJPEGThumb,
                resJPEGMed,
                resJPEGLarge,
                resJPEGFull,
                resOriginal,
            ).firstOrNull()
        }

        val previewRendition = if (isVideo) {
            listOfNotNull(
                resJPEGMed,
                resJPEGLarge,
                resJPEGFull,
                resJPEGThumb,
            ).firstOrNull()
        } else {
            listOfNotNull(
                resJPEGFull,
                resOriginal,
                resJPEGLarge,
                resJPEGMed,
                resJPEGThumb,
            ).firstOrNull()
        }

        val fallbackExt = itemType?.lowercase(Locale.ROOT)?.let { ICloudPhotosClient.UTI_EXTENSIONS[it] }
            ?: downloadRendition.fileType.lowercase(Locale.ROOT).takeIf { it.isNotEmpty() }?.let { ICloudPhotosClient.UTI_EXTENSIONS[it] }
            ?: if (isVideo) ".mp4" else ".jpg"
        val rawName = decodedFilename?.takeIf { it.isNotBlank() } ?: "$assetName$fallbackExt"
        val displayFilename = ICloudNameSanitizer.displaySegment(rawName, assetName)

        val dateMs = listOf(
            masterFields.obj("originalCreationDate")?.entries?.get("value"),
            assetFields.obj("assetDate")?.entries?.get("value"),
            assetFields.obj("addedDate")?.entries?.get("value"),
            assetFields.obj("batchCreateDate")?.entries?.get("value"),
        ).firstNotNullOfOrNull { v -> parseDateMs(v).takeIf { it > 0L } } ?: 0L

        return ICloudSharedAlbumItem(
            photoGuid = assetName,
            checksum = downloadRendition.checksum.ifBlank { masterName.ifBlank { assetName } },
            thumbChecksum = thumbRendition?.checksum?.takeIf { it.isNotBlank() },
            filename = displayFilename,
            size = downloadRendition.size.coerceAtLeast(0L),
            dateCreatedMs = dateMs,
            isVideo = isVideo,
            album = album,
            downloadUrl = downloadRendition.url,
            thumbUrl = thumbRendition?.url,
            previewUrl = previewRendition?.url,
            urlExpiryMs = clock.nowMs() + WEBGETASSETS_URL_TTL_MS,
            sourceKind = ICloudSharedAlbumItemSource.WEBGETASSETS,
            assetIndex = assetIndex,
            masterRecordName = masterName,
        )
    }

    private fun parseCkSharedRendition(fields: JsonValue.Obj, prefix: String): CkSharedRendition? {
        val resVal = fields.obj("${prefix}Res")?.obj("value") ?: return null
        val rawUrl = resVal.str("downloadURL")?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val validatedUrl = runCatching { session.http.hostPolicy.validate(rawUrl).toASCIIString() }.getOrNull()
            ?: return null
        // Shared album webgetassets frequently reports `resOriginalRes.value.size == 0` and stores
        // the real byte length in `resOriginalFileSize` (and similarly for other rendition prefixes).
        val inlineSize = parseFlexibleLong(resVal.entries["size"])
        val fieldSize = parseFlexibleLong(fields.obj("${prefix}FileSize")?.entries?.get("value"))
        val size = if (inlineSize > 0L) inlineSize else fieldSize.coerceAtLeast(0L)
        val fileType = fields.obj("${prefix}FileType")?.str("value")?.trim().orEmpty()
        val checksum = resVal.str("fileChecksum")?.takeIf { it.isNotBlank() }
            ?: fields.obj("${prefix}Fingerprint")?.str("value")?.takeIf { it.isNotBlank() }
            ?: ""
        return CkSharedRendition(
            url = validatedUrl,
            size = size,
            fileType = fileType,
            checksum = checksum,
        )
    }

    private fun decodeFilenameEnc(fieldObj: JsonValue.Obj?): String? {
        val value = fieldObj?.str("value")?.takeIf { it.isNotBlank() } ?: return null
        val type = fieldObj.str("type")
        if (type.equals("STRING", ignoreCase = true)) return value
        val decodedBytes = runCatching { Base64.getDecoder().decode(value) }.getOrNull()
        if (decodedBytes != null) {
            val strictUtf8 = runCatching {
                Charsets.UTF_8.newDecoder()
                    .onMalformedInput(CodingErrorAction.REPORT)
                    .onUnmappableCharacter(CodingErrorAction.REPORT)
                    .decode(ByteBuffer.wrap(decodedBytes))
                    .toString()
            }.getOrNull()
            if (!strictUtf8.isNullOrBlank()) return strictUtf8
        }
        return value.takeIf { it.contains('.') }
    }

    private fun detectCloudKitVideo(
        itemType: String?,
        origFileType: String?,
        filename: String?,
        hasVideoRendition: Boolean,
        hasLiveCompanion: Boolean,
    ): Boolean {
        if (!itemType.isNullOrBlank()) {
            val lowerUti = itemType.lowercase(Locale.ROOT)
            if (lowerUti in VIDEO_UTIS || lowerUti.contains("video") || lowerUti.contains("movie")) {
                return true
            }
            if (isImageUti(lowerUti)) {
                return false
            }
        }
        val lowerName = filename?.lowercase(Locale.ROOT).orEmpty()
        if (VIDEO_EXTENSIONS.any { lowerName.endsWith(it) }) return true
        if (IMAGE_EXTENSIONS.any { lowerName.endsWith(it) }) return false
        if (hasVideoRendition && !hasLiveCompanion) return true
        if (!origFileType.isNullOrBlank()) {
            val lowerOrig = origFileType.lowercase(Locale.ROOT)
            if (lowerOrig in VIDEO_UTIS || lowerOrig.contains("video") || lowerOrig.contains("movie")) {
                return true
            }
            if (isImageUti(lowerOrig)) {
                return false
            }
        }
        return false
    }

    private fun isImageUti(uti: String): Boolean {
        val lower = uti.lowercase(Locale.ROOT)
        return lower == "public.jpeg" ||
            lower == "public.heic" ||
            lower == "public.heif" ||
            lower == "public.png" ||
            lower == "public.tiff" ||
            lower == "com.compuserve.gif" ||
            lower == "org.webmproject.webp" ||
            lower == "public.avif" ||
            lower == "public.image" ||
            lower.contains("image") ||
            lower.contains("raw")
    }

    private fun ckBoolField(fields: JsonValue.Obj, key: String): Boolean {
        val rawVal = fields.obj(key)?.entries?.get("value") ?: return false
        return when (rawVal) {
            is JsonValue.Bool -> rawVal.value
            is JsonValue.Num -> (rawVal.toLongOrNull() ?: 0L) != 0L
            is JsonValue.Str -> rawVal.value == "1" || rawVal.value.equals("true", ignoreCase = true)
            else -> false
        }
    }

    // =========================================================================
    // Legacy `webstream` Asset Parsing & `webasseturls` Resolution (<= 25 photoGuids/batch)
    // =========================================================================

    private data class ResolvedAssetUrl(
        val url: String,
        val filename: String?,
        val expiryMs: Long,
    )

    private data class ParsedDerivative(
        val key: String,
        val checksum: String,
        val fileSize: Long,
        val width: Int,
        val height: Int,
    )

    private suspend fun buildSharedItemsFromPhotoObjects(
        album: ICloudSharedAlbum,
        photoObjs: List<JsonValue.Obj>,
    ): List<ICloudSharedAlbumItem> {
        if (photoObjs.isEmpty()) return emptyList()

        data class DraftItem(
            val photoGuid: String,
            val dateMs: Long,
            val isVideo: Boolean,
            val fullDeriv: ParsedDerivative,
            val thumbDeriv: ParsedDerivative?,
        )

        val drafts = ArrayList<DraftItem>(photoObjs.size)
        for (obj in photoObjs) {
            val guid = obj.str("photoGuid") ?: obj.str("guid") ?: continue
            val isVideo = obj.str("mediaAssetType")?.equals("video", ignoreCase = true) == true
            val dateMs = parseDateMs(obj.entries["dateCreated"])
            val derivsObj = obj.obj("derivatives") ?: continue
            val parsedDerivs = ArrayList<ParsedDerivative>()
            for ((dKey, dVal) in derivsObj.entries) {
                val dObj = dVal as? JsonValue.Obj ?: continue
                val checksum = dObj.str("checksum")?.takeIf { it.isNotBlank() } ?: continue
                val fileSize = parseFlexibleLong(dObj.entries["fileSize"])
                val width = parseFlexibleLong(dObj.entries["width"]).toInt()
                val height = parseFlexibleLong(dObj.entries["height"]).toInt()
                parsedDerivs.add(ParsedDerivative(dKey, checksum, fileSize, width, height))
            }
            if (parsedDerivs.isEmpty()) continue

            // Full-res: largest fileSize (excluding PosterFrame for video if another derivative exists)
            val fullCandidates = if (isVideo) {
                parsedDerivs.filterNot { it.key.equals("PosterFrame", ignoreCase = true) }.ifEmpty { parsedDerivs }
            } else {
                parsedDerivs
            }
            val fullDeriv = fullCandidates.maxByOrNull { it.fileSize } ?: parsedDerivs.first()

            // Thumbnail: PosterFrame ONLY for video (never a video MP4 stream), else smallest >= 240px (fallback smallest)
            val thumbDeriv = if (isVideo) {
                parsedDerivs.firstOrNull { it.key.equals("PosterFrame", ignoreCase = true) }
            } else {
                parsedDerivs.filter { maxOf(it.width, it.height) >= 240 }
                    .minByOrNull { maxOf(it.width, it.height) }
                    ?: parsedDerivs.minByOrNull { it.fileSize }
            }

            drafts.add(DraftItem(guid, dateMs, isVideo, fullDeriv, thumbDeriv))
        }

        if (drafts.isEmpty()) return emptyList()

        // Resolve CDN URLs & filenames via webasseturls in chunks of <= 25 photoGuids
        val resolvedByChecksum = HashMap<String, ResolvedAssetUrl>()
        for (chunk in drafts.map { it.photoGuid }.distinct().chunked(MAX_ASSET_URLS_BATCH)) {
            resolvedByChecksum.putAll(fetchAssetUrlsBatch(album.albumLocation, chunk))
        }

        val out = ArrayList<ICloudSharedAlbumItem>(drafts.size)
        for ((idx, d) in drafts.withIndex()) {
            val fullResolved = resolvedByChecksum[d.fullDeriv.checksum]
            val thumbResolved = d.thumbDeriv?.let { resolvedByChecksum[it.checksum] }
            val fallbackExt = if (d.isVideo) ".mp4" else ".jpg"
            val rawName = fullResolved?.filename?.takeIf { it.isNotBlank() } ?: "${d.photoGuid}$fallbackExt"
            val dispName = ICloudNameSanitizer.displaySegment(rawName, d.photoGuid)
            out.add(
                ICloudSharedAlbumItem(
                    photoGuid = d.photoGuid,
                    checksum = d.fullDeriv.checksum,
                    thumbChecksum = d.thumbDeriv?.checksum,
                    filename = dispName,
                    size = d.fullDeriv.fileSize.coerceAtLeast(0L),
                    dateCreatedMs = d.dateMs,
                    isVideo = d.isVideo,
                    album = album,
                    downloadUrl = fullResolved?.url,
                    thumbUrl = thumbResolved?.url,
                    previewUrl = if (d.isVideo) thumbResolved?.url else fullResolved?.url,
                    urlExpiryMs = fullResolved?.expiryMs ?: 0L,
                    sourceKind = ICloudSharedAlbumItemSource.WEBSTREAM,
                    assetIndex = idx,
                ),
            )
        }
        return out
    }

    private suspend fun fetchAssetUrlsBatch(
        albumLocation: String,
        photoGuids: List<String>,
    ): Map<String, ResolvedAssetUrl> {
        val albumBase = albumLocation.trimEnd('/')
        session.http.hostPolicy.validate(albumBase)
        val resp = postWith330Redirect(
            baseUrl = albumBase,
            pathSuffix = "webasseturls",
            body = MiniJson.obj("photoGuids" to JsonValue.Arr(photoGuids.map { JsonValue.Str(it) })),
            cacheHostOnRedirect = false,
        )
        if (resp.status !in 200..299) return emptyMap()
        return parseAssetUrlsResponse(resp.parseJsonObjectOrNull())
    }

    private fun fetchAssetUrlsBatchBlocking(
        albumLocation: String,
        photoGuids: List<String>,
    ): Map<String, ResolvedAssetUrl> {
        val albumBase = albumLocation.trimEnd('/')
        session.http.hostPolicy.validate(albumBase)
        val resp = postWith330RedirectBlocking(
            baseUrl = albumBase,
            pathSuffix = "webasseturls",
            body = MiniJson.obj("photoGuids" to JsonValue.Arr(photoGuids.map { JsonValue.Str(it) })),
        )
        if (resp.status !in 200..299) return emptyMap()
        return parseAssetUrlsResponse(resp.parseJsonObjectOrNull())
    }

    private fun parseAssetUrlsResponse(root: JsonValue.Obj?): Map<String, ResolvedAssetUrl> {
        if (root == null) return emptyMap()
        val locationsObj = root.obj("locations")
        val itemsObj = root.obj("items") ?: return emptyMap()
        val out = HashMap<String, ResolvedAssetUrl>(itemsObj.entries.size)
        for ((checksum, rawItem) in itemsObj.entries) {
            val itemObj = rawItem as? JsonValue.Obj ?: continue
            val urlLocation = itemObj.str("url_location")?.trim().orEmpty()
            val urlPath = itemObj.str("url_path")?.trim().orEmpty()
            if (urlLocation.isEmpty() || urlPath.isEmpty()) continue
            val locEntry = locationsObj?.obj(urlLocation)
            val scheme = locEntry?.str("scheme")?.takeIf { it.isNotBlank() } ?: "https"
            val host = locEntry?.arr("hosts")?.items?.firstOrNull()?.let { (it as? JsonValue.Str)?.value }
                ?.takeIf { it.isNotBlank() }
                ?: urlLocation
            val normalizedPath = if (urlPath.startsWith("/")) urlPath else "/$urlPath"
            val fullUrl = "$scheme://$host$normalizedPath"
            // Validate every CDN URL against ICloudHostPolicy!
            if (runCatching { session.http.hostPolicy.validate(fullUrl) }.isFailure) continue
            val expiryMs = parseDateMs(itemObj.entries["url_expiry"])
            val filename = extractFilenameFromUrlPath(normalizedPath)
            out[checksum] = ResolvedAssetUrl(url = fullUrl, filename = filename, expiryMs = expiryMs)
        }
        return out
    }

    private fun parseSharedAlbumList(items: List<JsonValue>): List<ICloudSharedAlbum> {
        val out = ArrayList<ICloudSharedAlbum>(items.size)
        for (entry in items) {
            val obj = entry as? JsonValue.Obj ?: continue
            val guid = obj.str("albumguid") ?: obj.str("albumGuid") ?: obj.str("guid") ?: continue
            val ctag = obj.str("albumctag") ?: obj.str("albumCtag") ?: obj.str("ctag") ?: ""
            val rawLoc = (obj.str("albumlocation") ?: obj.str("albumLocation"))?.trim()?.trimEnd('/').orEmpty()
            if (rawLoc.isEmpty()) continue
            // Validate every server-supplied albumlocation before storing (must be cookie-eligible Apple API host)!
            val validatedUri = runCatching { session.http.hostPolicy.validate(rawLoc) }.getOrNull() ?: continue
            if (!session.http.hostPolicy.isCookieEligible(validatedUri)) continue
            val rawName = extractAlbumTitle(obj).orEmpty()
            val displayName = ICloudNameSanitizer.displaySegment(rawName, guid)
            out.add(
                ICloudSharedAlbum(
                    albumGuid = guid,
                    albumCtag = ctag,
                    albumLocation = rawLoc,
                    rawName = rawName,
                    displayName = displayName,
                ),
            )
        }
        return out
    }

    private fun extractAlbumTitle(obj: JsonValue.Obj): String? =
        obj.obj("attributes")?.str("name")?.takeIf { it.isNotBlank() }
            ?: obj.str("albumname")?.takeIf { it.isNotBlank() }
            ?: obj.str("albumName")?.takeIf { it.isNotBlank() }
            ?: obj.str("name")?.takeIf { it.isNotBlank() }
            ?: obj.str("streamName")?.takeIf { it.isNotBlank() }

    private fun disambiguateAlbumNames(albums: List<ICloudSharedAlbum>): List<ICloudSharedAlbum> {
        if (albums.size <= 1) return albums
        val freq = HashMap<String, Int>(albums.size)
        for (a in albums) {
            val k = ICloudNameSanitizer.caseFoldKey(a.displayName)
            freq[k] = (freq[k] ?: 0) + 1
        }
        return albums.map { a ->
            val k = ICloudNameSanitizer.caseFoldKey(a.displayName)
            if ((freq[k] ?: 0) <= 1) {
                a
            } else {
                a.copy(displayName = "${a.displayName} (${a.albumGuid.take(6)})")
            }
        }
    }

    private fun deduplicateSharedItems(items: List<ICloudSharedAlbumItem>): List<ICloudSharedAlbumItem> {
        if (items.size <= 1) return items
        val freq = HashMap<String, Int>(items.size)
        for (item in items) {
            val k = ICloudNameSanitizer.caseFoldKey(item.filename)
            freq[k] = (freq[k] ?: 0) + 1
        }
        return items.map { item ->
            val k = ICloudNameSanitizer.caseFoldKey(item.filename)
            if ((freq[k] ?: 0) <= 1) {
                item
            } else {
                val (stem, ext) = PathUtils.splitBaseAndExtension(item.filename, isDirectory = false)
                item.copy(filename = "${stem}_${item.photoGuid.take(8)}$ext")
            }
        }
    }

    private fun extractFilenameFromUrlPath(urlPath: String): String? {
        val beforeQuery = urlPath.substringBefore('?')
        val tail = beforeQuery.substringAfterLast('/')
        if (tail.isBlank()) return null
        return runCatching { URLDecoder.decode(tail, "UTF-8") }.getOrDefault(tail)
    }

    private fun parseFlexibleLong(value: JsonValue?): Long = when (value) {
        is JsonValue.Num -> value.toLongOrNull() ?: 0L
        is JsonValue.Str -> value.value.trim().toLongOrNull() ?: value.value.trim().toDoubleOrNull()?.toLong() ?: 0L
        else -> 0L
    }

    private fun parseDateMs(value: JsonValue?): Long = when (value) {
        is JsonValue.Num -> {
            val raw = value.toLongOrNull() ?: 0L
            if (raw in 1L..9_999_999_999L) raw * 1000L else raw
        }
        is JsonValue.Str -> {
            val s = value.value.trim()
            val num = s.toLongOrNull() ?: s.toDoubleOrNull()?.toLong()
            num?.let { n -> if (n in 1L..9_999_999_999L) n * 1000L else n }
                ?: runCatching { Instant.parse(s).toEpochMilli() }.getOrDefault(0L)
        }
        else -> 0L
    }
}
