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
import java.net.URI
import java.net.URLDecoder
import java.time.Instant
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
 * Implements ordered fallback across Strategy 1 (`webgetalbumslist` + `webgetassets`) and
 * Strategy 2 (`getchanges` + `webgetalbumview`(<=10) + `webstream` + `webasseturls`(<=25)),
 * enforces [ICloudHostPolicy] on every `albumlocation`, `X-Apple-MMe-Host`, and CDN `url_location`,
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
        private const val ASSETS_PAGE_LIMIT = 200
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

        val fallback = if (session.endpoints.isChinaMainland) {
            "https://p01-sharedstreams.icloud.com.cn"
        } else {
            "https://p01-sharedstreams.icloud.com"
        }
        return fallback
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
        var lastShapeTelemetry = "none"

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
                lastShapeTelemetry = "strategy=${strategy.name} err=${auth.kind}"
            } catch (e: ShapeTelemetryException) {
                lastShapeTelemetry = "strategy=${strategy.name} status=${e.status} keys=[${e.topKeys.joinToString(",")}]"
            } catch (e: Exception) {
                lastShapeTelemetry = "strategy=${strategy.name} err=${e.javaClass.simpleName}"
            }
        }

        // Mandatory fail-soft + single redacted key-shape telemetry breadcrumb + visible R6 hint
        val hint = AppI18n.current()[Str.ICLOUD_SHARED_ALBUMS_LOAD_FAILED]
        softErrorsByKey[ROOT_SOFT_ERROR_KEY] = hint
        Diag.breadcrumb(Diag.VFS) { "icloud_sharedstreams soft_fail $lastShapeTelemetry" }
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
        var lastTelemetry = "none"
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
                lastTelemetry = "strategy=${strategy.name} err=${auth.kind}"
            } catch (e: ShapeTelemetryException) {
                lastTelemetry = "strategy=${strategy.name} status=${e.status} keys=[${e.topKeys.joinToString(",")}]"
            } catch (e: Exception) {
                lastTelemetry = "strategy=${strategy.name} err=${e.javaClass.simpleName}"
            }
        }
        softErrorsByKey[album.albumGuid] = AppI18n.current()[Str.ICLOUD_SHARED_ALBUMS_LOAD_FAILED]
        Diag.breadcrumb(Diag.VFS) { "icloud_sharedstreams items_soft_fail $lastTelemetry" }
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
        val refreshed = fetchAssetUrlsBatch(item.album.albumLocation, listOf(item.photoGuid))
        val resolved = refreshed[item.checksum]?.url ?: refreshed.values.firstOrNull()?.url
            ?: cached
            ?: throw IOException("Unable to resolve Shared Album asset URL")
        return session.http.hostPolicy.validate(resolved).toASCIIString()
    }

    suspend fun fetchThumbnailBytes(item: ICloudSharedAlbumItem): ByteArray? {
        val url = item.thumbUrl?.takeIf { it.isNotBlank() } ?: return null
        return fetchSharedCdnWithRefresh(url, maxBytes = 4 * 1024 * 1024) {
            val refreshed = fetchAssetUrlsBatch(item.album.albumLocation, listOf(item.photoGuid))
            val key = item.thumbChecksum ?: item.checksum
            refreshed[key]?.url ?: refreshed[item.checksum]?.url
        }
    }

    suspend fun fetchPreviewBytes(item: ICloudSharedAlbumItem): ByteArray? {
        val url = runCatching { resolveStreamUrl(item) }.getOrNull() ?: item.thumbUrl ?: return null
        return fetchSharedCdnWithRefresh(url, maxBytes = 24 * 1024 * 1024) {
            val refreshed = fetchAssetUrlsBatch(item.album.albumLocation, listOf(item.photoGuid))
            refreshed[item.checksum]?.url ?: refreshed.values.firstOrNull()?.url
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

    private fun resolveFreshDownloadUrlBlocking(item: ICloudSharedAlbumItem, forceRefresh: Boolean): String {
        val now = clock.nowMs()
        val cached = item.downloadUrl
        if (!forceRefresh && !cached.isNullOrBlank() &&
            (item.urlExpiryMs <= 0L || item.urlExpiryMs - now > EXPIRY_REFRESH_MARGIN_MS)
        ) {
            return session.http.hostPolicy.validate(cached).toASCIIString()
        }
        val refreshed = fetchAssetUrlsBatchBlocking(item.album.albumLocation, listOf(item.photoGuid))
        val resolved = refreshed[item.checksum]?.url ?: refreshed.values.firstOrNull()?.url
            ?: cached
            ?: throw IOException("Unable to resolve Shared Album asset URL")
        return session.http.hostPolicy.validate(resolved).toASCIIString()
    }

    // =========================================================================
    // HTTP 330 Redirect-Aware POST Helper (`X-Apple-MMe-Host` validated via hostPolicy)
    // =========================================================================

    private class ShapeTelemetryException(
        val status: Int,
        val topKeys: List<String>,
    ) : IOException("SharedStreams unexpected shape (HTTP $status, keys=$topKeys)")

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
            val fullUrl = "$currentBase/${pathSuffix.trimStart('/')}"
            session.http.hostPolicy.validate(fullUrl)
            val resp = session.executeAuthenticated(
                method = "POST",
                url = fullUrl,
                contentType = "text/plain",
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
            val fullUrl = "$currentBase/${pathSuffix.trimStart('/')}"
            session.http.hostPolicy.validate(fullUrl)
            val resp = session.executeAuthenticatedBlocking(
                method = "POST",
                url = fullUrl,
                contentType = "text/plain",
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
    // Strategy 1 — Primary (`pyicloud` PhotoStreamLibrary style)
    // =========================================================================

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
            val allPhotos = ArrayList<JsonValue.Obj>()
            var offset = 0
            while (true) {
                val body = MiniJson.obj(
                    "albumguid" to JsonValue.Str(album.albumGuid),
                    "albumctag" to JsonValue.Str(album.albumCtag),
                    "limit" to JsonValue.Num(ASSETS_PAGE_LIMIT),
                    "offset" to JsonValue.Num(offset),
                )
                val resp = postWith330Redirect(
                    baseUrl = albumBase,
                    pathSuffix = "webgetassets",
                    body = body,
                    cacheHostOnRedirect = false,
                )
                val root = resp.parseJsonObjectOrNull()
                if (resp.status !in 200..299 || root == null) {
                    throw ShapeTelemetryException(resp.status, root?.entries?.keys?.sorted().orEmpty())
                }
                val items = root.arr("photos")?.items ?: root.arr("assets")?.items
                    ?: throw ShapeTelemetryException(resp.status, root.entries.keys.sorted())
                val objs = items.mapNotNull { it as? JsonValue.Obj }
                allPhotos.addAll(objs)
                if (objs.size < ASSETS_PAGE_LIMIT) break
                offset += objs.size
            }
            return buildSharedItemsFromPhotoObjects(album, allPhotos)
        }
    }

    // =========================================================================
    // Strategy 2 — Fallback (`getchanges` + `webgetalbumview` + `webstream` + `webasseturls`)
    // =========================================================================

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

            // Resolve missing album titles via webgetalbumview in batches of <= 10 GUIDs
            val missingGuids = parsed.filter { it.rawName.isBlank() }.map { it.albumGuid }
            if (missingGuids.isNotEmpty()) {
                val titles = fetchAlbumTitlesBatch(baseUrl, dsid, missingGuids)
                for (i in parsed.indices) {
                    val cur = parsed[i]
                    if (cur.rawName.isBlank()) {
                        val title = titles[cur.albumGuid]
                        if (!title.isNullOrBlank()) {
                            parsed[i] = cur.copy(
                                rawName = title,
                                displayName = ICloudNameSanitizer.displaySegment(title, cur.albumGuid),
                            )
                        }
                    }
                }
            }
            return parsed
        }

        private suspend fun fetchAlbumTitlesBatch(
            baseUrl: String,
            dsid: String,
            guids: List<String>,
        ): Map<String, String> {
            val out = HashMap<String, String>()
            for (chunk in guids.chunked(MAX_ALBUM_VIEW_BATCH)) {
                val resp = try {
                    postWith330Redirect(
                        baseUrl = baseUrl,
                        pathSuffix = "$dsid/sharedstreams/webgetalbumview",
                        body = MiniJson.obj("albumguids" to JsonValue.Arr(chunk.map { JsonValue.Str(it) })),
                        cacheHostOnRedirect = false,
                    )
                } catch (ce: CancellationException) {
                    throw ce
                } catch (_: Exception) {
                    null
                } ?: continue
                if (resp.status !in 200..299) continue
                val parsed = resp.parseJsonValueOrNull() ?: continue
                // Tolerate both array and map response shapes defensively
                when (parsed) {
                    is JsonValue.Arr -> {
                        for (entry in parsed.items) {
                            val obj = entry as? JsonValue.Obj ?: continue
                            val guid = obj.str("albumguid") ?: obj.str("guid") ?: continue
                            val name = extractAlbumTitle(obj)
                            if (!name.isNullOrBlank()) out[guid] = name
                        }
                    }
                    is JsonValue.Obj -> {
                        val arr = parsed.arr("albums")?.items
                        if (arr != null) {
                            for (entry in arr) {
                                val obj = entry as? JsonValue.Obj ?: continue
                                val guid = obj.str("albumguid") ?: obj.str("guid") ?: continue
                                val name = extractAlbumTitle(obj)
                                if (!name.isNullOrBlank()) out[guid] = name
                            }
                        } else {
                            for ((k, v) in parsed.entries) {
                                val obj = v as? JsonValue.Obj ?: continue
                                val name = extractAlbumTitle(obj)
                                if (!name.isNullOrBlank()) out[k] = name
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
    // Shared Asset Parsing & `webasseturls` Resolution (<= 25 photoGuids/batch)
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

            // Thumbnail: PosterFrame for video, else smallest derivative with max(w,h) >= 240px (fallback smallest)
            val thumbDeriv = if (isVideo) {
                parsedDerivs.firstOrNull { it.key.equals("PosterFrame", ignoreCase = true) }
                    ?: parsedDerivs.minByOrNull { it.fileSize }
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
        for (d in drafts) {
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
                    urlExpiryMs = fullResolved?.expiryMs ?: 0L,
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
            val guid = obj.str("albumguid") ?: obj.str("guid") ?: continue
            val ctag = obj.str("albumctag") ?: obj.str("ctag") ?: ""
            val rawLoc = obj.str("albumlocation")?.trim()?.trimEnd('/').orEmpty()
            if (rawLoc.isEmpty()) continue
            // Validate every server-supplied albumlocation before storing!
            if (runCatching { session.http.hostPolicy.validate(rawLoc) }.isFailure) continue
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
        is JsonValue.Str -> value.value.trim().toLongOrNull() ?: 0L
        else -> 0L
    }

    private fun parseDateMs(value: JsonValue?): Long = when (value) {
        is JsonValue.Num -> {
            val raw = value.toLongOrNull() ?: 0L
            if (raw in 1L..9_999_999_999L) raw * 1000L else raw
        }
        is JsonValue.Str -> {
            val s = value.value.trim()
            s.toLongOrNull()?.let { n -> if (n in 1L..9_999_999_999L) n * 1000L else n }
                ?: runCatching { Instant.parse(s).toEpochMilli() }.getOrDefault(0L)
        }
        else -> 0L
    }
}
