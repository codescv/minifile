package com.minifile.explorer.core.icloud

import com.minifile.explorer.core.diag.Diag
import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.core.model.JsonValue
import com.minifile.explorer.core.model.MiniJson
import com.minifile.explorer.core.vfs.PathUtils
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import java.io.BufferedInputStream
import java.io.IOException
import java.io.InputStream
import java.util.Base64
import java.util.Locale
import kotlin.math.min

data class PhotoBucketDescriptor(
    val displayName: String,
    val startRank: Int,
    val limit: Int,
    val isContinuationProbe: Boolean = false,
    val isNewestRange: Boolean = false,
)

data class AlbumListingPage(
    val photos: List<ICloudPhotoItem>,
    val buckets: List<PhotoBucketDescriptor>,
    val cacheable: Boolean = true,
)

/**
 * Pure-JVM iCloud Photos (`ckdatabasews`) client supporting:
 * - `PrimarySync` (with moved `PrimarySync*` fallback) + `SharedSync-*` across `private` & `shared` areas
 * - Filtering out `CMM-*` shared-album CloudKit zones
 * - 4 core smart albums (`All Photos`, `Favorites`, `Videos`, `Screenshots`) + user albums & folders
 * - Count-first (`HyperionIndexCountLookup`) + adaptive rank-range bucketing (`BUCKET_SIZE = 1000`, newest first)
 *   plus non-truncating continuation buckets when counts are unavailable (R3, B5)
 * - Per-`CPLAsset` iteration with `previousMasterRecords` carry-over across pages (R2)
 * - `filenameEnc` decoding (`type == "STRING"` plain vs Base64 + UTI fallback) (R2)
 * - Companions (Live Photo `.MOV`, `-edited`, RAW alt) + zero-extra-RPC thumbnails/previews + fresh `records/lookup`
 * - Best-effort fail-soft sparse private record cross-zone resolution (§2.6.5, B1)
 * - Bounded LRU cache (max 12 buckets/albums) with reference-counted pinning (B5)
 */
class ICloudPhotosClient(
    private val session: ICloudSessionClient,
    private val maxCachedBuckets: Int = 12,
    private val parallelWorkers: Int = 4,
) {
    companion object {
        const val BUCKET_SIZE = 1000
        const val PHOTOS_QUERY_LIMIT = 200
        const val PAGE_STRIDE = 100
        private const val AREA_PRIVATE = "private"
        private const val AREA_SHARED = "shared"
        private const val ROOT_FOLDER_RECORD = "----Root-Folder----"
        private const val PROJECT_ROOT_FOLDER_RECORD = "----Project-Root-Folder----"
        private const val RECORD_TYPE_ALBUM = "CPLAlbumByPositionLive"
        private const val RECORD_TYPE_COUNT_INDEX = "HyperionIndexCountLookup"
        private const val ALBUM_TYPE_FOLDER = 3
        private const val ADJUST_SLOMO = "com.apple.video.slomo"
        private const val MAX_SPARSE_LOOKUP_BATCH = 50
        private const val MAX_SPARSE_DEPTH = 2
        private val VIDEO_RESOURCE_KEYS = setOf(
            "resOriginalVidComplRes",
            "resVidFullRes",
            "resVidMedRes",
            "resVidSmallRes",
        )
        private val VIDEO_EXTENSIONS = setOf(
            "mp4", "m4v", "mov", "3gp", "3gpp", "mkv", "webm", "avi", "ts", "m2v", "mpg", "mpeg",
        )
        private val DECODABLE_IMAGE_EXTENSIONS = setOf(
            "jpg", "jpeg", "png", "webp", "gif", "heic", "heif", "bmp", "avif",
        )

        val SMART_ALBUM_ORDER = listOf("All Photos", "Favorites", "Videos", "Screenshots")

        val UTI_EXTENSIONS: Map<String, String> = mapOf(
            "public.jpeg" to ".jpg",
            "public.png" to ".png",
            "public.heic" to ".heic",
            "public.heif" to ".heif",
            "public.tiff" to ".tiff",
            "public.mpeg-4" to ".mp4",
            "com.apple.quicktime-movie" to ".mov",
            "com.compuserve.gif" to ".gif",
            "com.adobe.raw-image" to ".dng",
            "com.canon.cr2-raw-image" to ".cr2",
            "com.canon.cr3-raw-image" to ".cr3",
            "com.nikon.raw-image" to ".nef",
            "com.sony.arw-raw-image" to ".arw",
            "public.avif" to ".avif",
            "org.webmproject.webp" to ".webp",
            "public.mpeg-2-video" to ".m2v",
            "com.apple.m4v-video" to ".m4v",
            "public.avi" to ".avi",
            "public.mp3" to ".mp3",
            "com.apple.m4a-audio" to ".m4a",
            "public.image" to ".heic",
            "com.fuji.raw-image" to ".raf",
            "com.panasonic.rw2-raw-image" to ".rw2",
            "com.olympus.raw-image" to ".orf",
            "com.pentax.raw-image" to ".pef",
            "com.nikon.nrw-raw-image" to ".nrw",
            "com.canon.crw-raw-image" to ".crw",
        )

        val DESIRED_KEYS: List<String> = listOf(
            "filenameEnc", "itemType", "assetDate", "addedDate", "masterRef",
            "isFavorite", "isHidden", "isDeleted", "duration", "orientation",
            "assetSubtype", "assetSubtypeV2", "burstId",
            "adjustmentRenderType", "adjustmentType",
            "resOriginalRes", "resOriginalWidth", "resOriginalHeight", "resOriginalFileType",
            "resOriginalVidComplRes", "resOriginalAltRes", "resOriginalAltFileType",
            "resJPEGFullRes", "resJPEGFullFileType", "resVidFullRes", "resVidFullFileType",
            "resJPEGThumbRes", "resJPEGMedRes", "resVidSmallRes", "resVidMedRes",
            "isSparsePrivateRecord", "linkedShareRecordName", "linkedShareZoneName", "linkedShareZoneOwner",
        )
    }

    data class DiscoveredZones(
        val primaryZone: ICloudPhotoZone?,
        val sharedLibraryZones: List<ICloudPhotoZone>,
    ) {
        val allZonesByName: Map<String, ICloudPhotoZone> by lazy {
            LinkedHashMap<String, ICloudPhotoZone>().apply {
                primaryZone?.let { put(it.zoneName, it) }
                for (z in sharedLibraryZones) put(z.zoneName, z)
            }
        }
    }

    private data class CachedBucketEntry(
        val listing: AlbumListingPage,
        var pinCount: Int = 0,
        var lastAccessSeq: Long = 0L,
    )

    private val cacheLock = Any()
    private var cachedZones: DiscoveredZones? = null
    private val albumsCache = HashMap<String, List<ICloudPhotoAlbum>>()
    private val bucketCache = LinkedHashMap<String, CachedBucketEntry>()
    private var accessSeq = 0L

    fun invalidateAll() {
        synchronized(cacheLock) {
            cachedZones = null
            albumsCache.clear()
            // Preserve pinned buckets so in-flight transfers/viewers never lose metadata
            val iter = bucketCache.entries.iterator()
            while (iter.hasNext()) {
                val entry = iter.next()
                if (entry.value.pinCount <= 0) {
                    iter.remove()
                }
            }
        }
    }

    fun pin(cacheKey: String) {
        synchronized(cacheLock) {
            bucketCache[cacheKey]?.let {
                it.pinCount++
                it.lastAccessSeq = ++accessSeq
            }
        }
    }

    fun unpin(cacheKey: String) {
        synchronized(cacheLock) {
            bucketCache[cacheKey]?.let {
                it.pinCount = (it.pinCount - 1).coerceAtLeast(0)
            }
            evictCacheLocked()
        }
    }

    fun cachedBucketKeys(): Set<String> = synchronized(cacheLock) { bucketCache.keys.toSet() }

    private fun getCachedBucket(cacheKey: String): AlbumListingPage? = synchronized(cacheLock) {
        val entry = bucketCache[cacheKey] ?: return null
        entry.lastAccessSeq = ++accessSeq
        entry.listing
    }

    private fun putCachedBucket(cacheKey: String, listing: AlbumListingPage) {
        synchronized(cacheLock) {
            val prevPin = bucketCache[cacheKey]?.pinCount ?: 0
            bucketCache[cacheKey] = CachedBucketEntry(
                listing = listing,
                pinCount = prevPin,
                lastAccessSeq = ++accessSeq,
            )
            evictCacheLocked()
        }
    }

    private fun evictCacheLocked() {
        while (bucketCache.size > maxCachedBuckets) {
            val victim = bucketCache.entries
                .filter { it.value.pinCount <= 0 }
                .minByOrNull { it.value.lastAccessSeq }
                ?: break
            bucketCache.remove(victim.key)
        }
    }

    private fun ckBaseUrl(): String {
        val ws = session.webserviceUrl("ckdatabasews")
            ?: throw ICloudAuthException(
                ICloudAuthErrorKind.REAUTH_REQUIRED,
                AppI18n.current()[Str.ICLOUD_SESSION_EXPIRED],
            )
        return "$ws/database/1/com.apple.photos.cloud/production"
    }

    private suspend fun ckPost(area: String, endpoint: String, body: JsonValue.Obj): ICloudHttpResponse {
        val url = "${ckBaseUrl()}/$area/$endpoint?remapEnums=true&getCurrentSyncToken=true"
        val resp = session.executeAuthenticated(
            method = "POST",
            url = url,
            contentType = "text/plain",
            bodyBytes = MiniJson.stringify(body).toByteArray(Charsets.UTF_8),
            idempotentRead = true,
            pcsService = ICloudPcsService.PHOTOS,
        )
        return resp
    }

    private fun ckPostBlocking(area: String, endpoint: String, body: JsonValue.Obj): ICloudHttpResponse {
        val url = "${ckBaseUrl()}/$area/$endpoint?remapEnums=true&getCurrentSyncToken=true"
        return session.executeAuthenticatedBlocking(
            method = "POST",
            url = url,
            contentType = "text/plain",
            bodyBytes = MiniJson.stringify(body).toByteArray(Charsets.UTF_8),
            idempotentRead = true,
            pcsService = ICloudPcsService.PHOTOS,
        )
    }

    // =========================================================================
    // §2.6.1 Zone Discovery (PrimarySync* + SharedSync-*, filtering CMM-*)
    // =========================================================================

    suspend fun discoverZones(forceRefresh: Boolean = false): DiscoveredZones {
        if (!forceRefresh) {
            synchronized(cacheLock) { cachedZones }?.let { return it }
        }
        val byName = LinkedHashMap<String, ICloudPhotoZone>()
        for (area in listOf(AREA_PRIVATE, AREA_SHARED)) {
            val zones = fetchAreaZones(area)
            for (zone in zones) {
                // Private takes precedence over shared for identical zoneName
                if (!byName.containsKey(zone.zoneName)) {
                    byName[zone.zoneName] = zone
                }
            }
        }
        val primary = byName["PrimarySync"]
            ?: byName.values.firstOrNull { it.zoneName.startsWith("PrimarySync") }
        val sharedLibs = byName.values.filter { it.zoneName.startsWith("SharedSync") }
        val result = DiscoveredZones(primaryZone = primary, sharedLibraryZones = sharedLibs)
        synchronized(cacheLock) { cachedZones = result }
        return result
    }

    private suspend fun fetchAreaZones(area: String): List<ICloudPhotoZone> {
        var resp = try {
            ckPost(area, "changes/database", MiniJson.obj())
        } catch (ce: CancellationException) {
            throw ce
        } catch (auth: ICloudAuthException) {
            if (area == AREA_PRIVATE) throw auth else return emptyList()
        } catch (e: Exception) {
            if (area == AREA_PRIVATE) throw e else return emptyList()
        }

        if (resp.status !in 200..299) {
            // Fallback to zones/list for both private and shared areas
            resp = try {
                ckPost(area, "zones/list", MiniJson.obj())
            } catch (ce: CancellationException) {
                throw ce
            } catch (auth: ICloudAuthException) {
                if (area == AREA_PRIVATE) throw auth else return emptyList()
            } catch (e: Exception) {
                if (area == AREA_PRIVATE) throw e else return emptyList()
            }
            if (resp.status !in 200..299) {
                if (area == AREA_SHARED) return emptyList()
                Diag.breadcrumb(Diag.VFS) { "icloud_photos zones_http status=${resp.status}" }
                throw ICloudApiException(resp.status, null, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
            }
        }

        var parsed = parseZoneEntries(resp.parseJsonObjectOrNull(), area)
        if (parsed.isEmpty()) {
            val fallbackResp = try {
                ckPost(area, "zones/list", MiniJson.obj())
            } catch (ce: CancellationException) {
                throw ce
            } catch (_: Exception) {
                null
            }
            if (fallbackResp != null && fallbackResp.status in 200..299) {
                parsed = parseZoneEntries(fallbackResp.parseJsonObjectOrNull(), area)
            }
        }
        return parsed
    }

    private fun parseZoneEntries(root: JsonValue.Obj?, area: String): List<ICloudPhotoZone> {
        if (root == null) return emptyList()
        val arr = root.arr("zones")?.items ?: return emptyList()
        val out = ArrayList<ICloudPhotoZone>()
        for (entry in arr) {
            val obj = entry as? JsonValue.Obj ?: continue
            if (obj.bool("deleted", false)) continue
            if (!obj.str("serverErrorCode").isNullOrBlank()) continue
            val zoneIdObj = obj.obj("zoneID") ?: continue
            val name = zoneIdObj.str("zoneName")?.trim().orEmpty()
            if (name.isEmpty()) continue
            // Filter out CMM-* shared-album zones; keep only PrimarySync* and SharedSync*
            if (!name.startsWith("PrimarySync") && !name.startsWith("SharedSync")) continue
            out.add(
                ICloudPhotoZone(
                    zoneName = name,
                    area = area,
                    ownerRecordName = zoneIdObj.str("ownerRecordName").orEmpty(),
                    zoneType = zoneIdObj.str("zoneType").orEmpty(),
                ),
            )
        }
        return out
    }

    // =========================================================================
    // §2.6.2 Smart Albums, User Albums, Album Folders & Batched Counts
    // =========================================================================

    suspend fun listLibraryAlbums(
        zone: ICloudPhotoZone,
        parentFolderRecordName: String? = null,
        visitedFolders: Set<String> = emptySet(),
    ): List<ICloudPhotoAlbum> {
        val cacheKey = "${zone.area}:${zone.zoneName}:${parentFolderRecordName ?: "ROOT"}"
        synchronized(cacheLock) { albumsCache[cacheKey] }?.let { return it }

        val albums = ArrayList<ICloudPhotoAlbum>()
        val isRoot = parentFolderRecordName == null
        if (isRoot) {
            albums.addAll(buildCoreSmartAlbums(zone))
        }

        // User albums & folders: queried on private area (skipped on area=="shared"; falls back to smart albums on SharedSync 400)
        if (zone.area == AREA_PRIVATE) {
            val userRecords = queryUserAlbumRecords(zone, parentFolderRecordName)
            val resolvedUsers = buildUserAlbumsFromRecords(
                zone = zone,
                records = userRecords,
                smartNames = if (isRoot) SMART_ALBUM_ORDER.toSet() else emptySet(),
                visitedFolders = visitedFolders,
            )
            albums.addAll(resolvedUsers)
        }

        // Batch HyperionIndexCountLookup for all non-folder albums in a single RPC
        val countTargets = albums.filter { !it.isFolder && it.objectType.isNotEmpty() }
        val countsByObjectType = if (countTargets.isNotEmpty()) {
            fetchAlbumCountsBatch(zone, countTargets.map { it.objectType })
        } else {
            emptyMap()
        }
        val enriched = albums.map { album ->
            val cnt = if (!album.isFolder) countsByObjectType[album.objectType] else null
            if (cnt != null) album.copy(knownCount = cnt) else album
        }
        synchronized(cacheLock) { albumsCache[cacheKey] = enriched }
        return enriched
    }

    private fun buildCoreSmartAlbums(zone: ICloudPhotoZone): List<ICloudPhotoAlbum> = listOf(
        ICloudPhotoAlbum(
            displayName = "All Photos",
            rawName = "All Photos",
            objectType = "CPLAssetByAssetDateWithoutHiddenOrDeleted",
            listType = "CPLAssetAndMasterByAssetDateWithoutHiddenOrDeleted",
            direction = "ASCENDING",
            zone = zone,
            isSmart = true,
        ),
        ICloudPhotoAlbum(
            displayName = "Favorites",
            rawName = "Favorites",
            objectType = "CPLAssetInSmartAlbumByAssetDate:Favorite",
            listType = "CPLAssetAndMasterInSmartAlbumByAssetDate",
            direction = "ASCENDING",
            zone = zone,
            isSmart = true,
            filters = listOf(
                ICloudPhotoFilter("smartAlbum", "EQUALS", "STRING", stringValue = "FAVORITE"),
            ),
        ),
        ICloudPhotoAlbum(
            displayName = "Videos",
            rawName = "Videos",
            objectType = "CPLAssetInSmartAlbumByAssetDate:Video",
            listType = "CPLAssetAndMasterInSmartAlbumByAssetDate",
            direction = "ASCENDING",
            zone = zone,
            isSmart = true,
            filters = listOf(
                ICloudPhotoFilter("smartAlbum", "EQUALS", "STRING", stringValue = "VIDEO"),
            ),
        ),
        ICloudPhotoAlbum(
            displayName = "Screenshots",
            rawName = "Screenshots",
            objectType = "CPLAssetInSmartAlbumByAssetDate:Screenshot",
            listType = "CPLAssetAndMasterInSmartAlbumByAssetDate",
            direction = "ASCENDING",
            zone = zone,
            isSmart = true,
            filters = listOf(
                ICloudPhotoFilter("smartAlbum", "EQUALS", "STRING", stringValue = "SCREENSHOT"),
            ),
        ),
    )

    private data class RawAlbumRecord(
        val recordName: String,
        val rawName: String,
        val albumType: Int,
        val parentId: String,
    )

    private suspend fun queryUserAlbumRecords(
        zone: ICloudPhotoZone,
        parentFolderRecordName: String?,
    ): List<RawAlbumRecord> {
        val out = ArrayList<RawAlbumRecord>()
        var continuationMarker = ""
        val seenMarkers = HashSet<String>()

        while (true) {
            val queryFields = mutableListOf<Pair<String, JsonValue>>(
                "recordType" to JsonValue.Str(RECORD_TYPE_ALBUM),
            )
            if (parentFolderRecordName != null) {
                queryFields.add(
                    "filterBy" to JsonValue.Arr(
                        listOf(
                            ICloudPhotoFilter("parentId", "EQUALS", "STRING", stringValue = parentFolderRecordName).toJson(),
                        ),
                    ),
                )
            }
            val bodyPairs = mutableListOf<Pair<String, JsonValue>>(
                "query" to MiniJson.obj(*queryFields.toTypedArray()),
                "zoneID" to zone.toZoneIdJson(),
                "desiredKeys" to JsonValue.Arr(
                    listOf(
                        JsonValue.Str("albumNameEnc"),
                        JsonValue.Str("albumType"),
                        JsonValue.Str("parentId"),
                        JsonValue.Str("isDeleted"),
                    ),
                ),
            )
            if (continuationMarker.isNotEmpty()) {
                bodyPairs.add("continuationMarker" to JsonValue.Str(continuationMarker))
            }

            val resp = ckPost(zone.area, "records/query", MiniJson.obj(*bodyPairs.toTypedArray()))
            if (resp.status !in 200..299) {
                // SharedSync zones often return 400 BAD_REQUEST / "Index has invalid data" on CPLAlbumByPositionLive
                if (zone.isSharedLibrary && resp.status == 400) {
                    return emptyList()
                }
                Diag.breadcrumb(Diag.VFS) { "icloud_photos albums_http status=${resp.status}" }
                throw ICloudApiException(resp.status, null, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
            }

            val root = resp.parseJsonObjectOrNull() ?: break
            val records = root.arr("records")?.items.orEmpty()
            for (recVal in records) {
                val rec = recVal as? JsonValue.Obj ?: continue
                val recordName = rec.str("recordName").orEmpty()
                if (recordName.isEmpty() ||
                    recordName == ROOT_FOLDER_RECORD ||
                    recordName == PROJECT_ROOT_FOLDER_RECORD
                ) {
                    continue
                }
                val fields = rec.obj("fields") ?: continue
                if (ckBoolField(fields, "isDeleted")) continue
                val nameField = fields.obj("albumNameEnc") ?: continue
                val decoded = decodeCloudKitStringField(nameField) ?: continue
                val parentId = fields.obj("parentId")?.str("value").orEmpty()
                // Defensive client-side parentId check for both root and nested album folders
                if (parentFolderRecordName == null) {
                    if (parentId.isNotEmpty() &&
                        parentId != ROOT_FOLDER_RECORD &&
                        parentId != PROJECT_ROOT_FOLDER_RECORD
                    ) {
                        continue
                    }
                } else if (parentId != parentFolderRecordName) {
                    continue
                }
                val albumType = fields.obj("albumType")?.int("value", 0) ?: 0
                out.add(RawAlbumRecord(recordName, decoded, albumType, parentId))
            }

            val nextMarker = root.str("continuationMarker").orEmpty()
            if (nextMarker.isEmpty() || !seenMarkers.add(nextMarker)) break
            continuationMarker = nextMarker
        }
        return out
    }

    private fun buildUserAlbumsFromRecords(
        zone: ICloudPhotoZone,
        records: List<RawAlbumRecord>,
        smartNames: Set<String>,
        visitedFolders: Set<String>,
    ): List<ICloudPhotoAlbum> {
        val smartFold = smartNames.mapTo(HashSet()) { ICloudNameSanitizer.caseFoldKey(it) }
        data class Draft(
            val rec: RawAlbumRecord,
            val isFolder: Boolean,
            var disp: String,
        )
        val drafts = ArrayList<Draft>(records.size)
        for (rec in records) {
            val isFolder = rec.albumType == ALBUM_TYPE_FOLDER
            if (isFolder && rec.recordName in visitedFolders) continue
            var disp = ICloudNameSanitizer.displaySegment(rec.rawName, rec.recordName)
            if (ICloudNameSanitizer.caseFoldKey(disp) in smartFold) {
                disp = "$disp (Album)"
            }
            drafts.add(Draft(rec, isFolder, disp))
        }

        // Duplicate sibling user albums/folders in same parent -> ALL colliding siblings get " (<recordName.take(6)>)"
        val counts = HashMap<String, Int>()
        for (d in drafts) {
            val k = ICloudNameSanitizer.caseFoldKey(d.disp)
            counts[k] = (counts[k] ?: 0) + 1
        }
        for (d in drafts) {
            val k = ICloudNameSanitizer.caseFoldKey(d.disp)
            if ((counts[k] ?: 0) > 1) {
                val suffix = d.rec.recordName.take(6).ifEmpty { "dup" }
                d.disp = "${d.disp} ($suffix)"
            }
        }

        return drafts.map { d ->
            if (d.isFolder) {
                ICloudPhotoAlbum(
                    displayName = d.disp,
                    rawName = d.rec.rawName,
                    objectType = "",
                    listType = "",
                    direction = "ASCENDING",
                    zone = zone,
                    recordName = d.rec.recordName,
                    isFolder = true,
                    isSmart = false,
                )
            } else {
                ICloudPhotoAlbum(
                    displayName = d.disp,
                    rawName = d.rec.rawName,
                    objectType = "CPLContainerRelationNotDeletedByAssetDate:${d.rec.recordName}",
                    listType = "CPLContainerRelationLiveByAssetDate",
                    direction = "ASCENDING",
                    zone = zone,
                    recordName = d.rec.recordName,
                    isFolder = false,
                    isSmart = false,
                    filters = listOf(
                        ICloudPhotoFilter("parentId", "EQUALS", "STRING", stringValue = d.rec.recordName),
                    ),
                )
            }
        }
    }

    /**
     * Normative `HyperionIndexCountLookup` batch query (R2, `rclone_ref/api/photos.go:countQuery`).
     */
    suspend fun fetchAlbumCountsBatch(zone: ICloudPhotoZone, objectTypes: List<String>): Map<String, Long> {
        if (objectTypes.isEmpty()) return emptyMap()
        val batchArr = objectTypes.map { buildCountQuery(it, zone) }
        val body = MiniJson.obj("batch" to JsonValue.Arr(batchArr))
        val resp = try {
            ckPost(zone.area, "internal/records/query/batch", body)
        } catch (ce: CancellationException) {
            throw ce
        } catch (auth: ICloudAuthException) {
            throw auth
        } catch (_: Exception) {
            return emptyMap()
        }
        if (resp.status !in 200..299) return emptyMap()
        val root = resp.parseJsonObjectOrNull() ?: return emptyMap()
        val batch = root.arr("batch")?.items ?: return emptyMap()
        val out = LinkedHashMap<String, Long>(objectTypes.size)
        for ((idx, objType) in objectTypes.withIndex()) {
            val entry = batch.getOrNull(idx) as? JsonValue.Obj ?: continue
            val firstRec = entry.arr("records")?.items?.firstOrNull() as? JsonValue.Obj ?: continue
            val countVal = firstRec.obj("fields")?.obj("itemCount")?.long("value", -1L) ?: -1L
            if (countVal >= 0L) {
                out[objType] = countVal
            }
        }
        return out
    }

    internal fun buildCountQuery(objectType: String, zone: ICloudPhotoZone): JsonValue.Obj = MiniJson.obj(
        "resultsLimit" to JsonValue.Num(1),
        "query" to MiniJson.obj(
            "filterBy" to MiniJson.obj(
                "fieldName" to JsonValue.Str("indexCountID"),
                "fieldValue" to MiniJson.obj(
                    "type" to JsonValue.Str("STRING_LIST"),
                    "value" to JsonValue.Arr(listOf(JsonValue.Str(objectType))),
                ),
                "comparator" to JsonValue.Str("IN"),
            ),
            "recordType" to JsonValue.Str(RECORD_TYPE_COUNT_INDEX),
        ),
        "zoneWide" to JsonValue.Bool(true),
        "zoneID" to zone.toZoneIdJson(),
    )

    // =========================================================================
    // §2.6.3 Large-Album Strategy (Count-First + Rank Buckets + Non-Truncating Probe)
    // =========================================================================

    fun bucketCacheKey(album: ICloudPhotoAlbum, bucket: PhotoBucketDescriptor? = null): String {
        val base = "${album.zone.area}:${album.zone.zoneName}:${album.objectType}"
        return if (bucket == null) "$base:DIRECT" else "$base:B:${bucket.startRank}:${bucket.limit}:${bucket.isContinuationProbe}"
    }

    suspend fun listAlbumTopLevel(album: ICloudPhotoAlbum): AlbumListingPage {
        val directKey = bucketCacheKey(album, null)
        getCachedBucket(directKey)?.let { return it }

        val count: Long? = album.knownCount ?: fetchAlbumCountsBatch(album.zone, listOf(album.objectType))[album.objectType]

        // Large album (> BUCKET_SIZE): zero-RPC virtual rank-range buckets, newest first (R3, B5)
        if (count != null && count > BUCKET_SIZE.toLong()) {
            val numBuckets = ((count + BUCKET_SIZE - 1L) / BUCKET_SIZE).toInt()
            val buckets = ArrayList<PhotoBucketDescriptor>(numBuckets)
            for (b in numBuckets downTo 1) {
                val start = (b - 1) * BUCKET_SIZE
                val end = min(b.toLong() * BUCKET_SIZE, count).toInt()
                buckets.add(
                    PhotoBucketDescriptor(
                        displayName = "Items ${start + 1}\u2013$end",
                        startRank = start,
                        limit = end - start,
                        isContinuationProbe = false,
                        isNewestRange = (b == numBuckets),
                    ),
                )
            }
            val page = AlbumListingPage(photos = emptyList(), buckets = buckets)
            putCachedBucket(directKey, page)
            return page
        }

        // Small/medium album with known count <= BUCKET_SIZE
        if (count != null) {
            if (count <= 0L) {
                val empty = AlbumListingPage(emptyList(), emptyList())
                putCachedBucket(directKey, empty)
                return empty
            }
            val photos = fetchRangeParallel(
                album = album,
                startRank = 0,
                expectedCount = count.toInt(),
                tailCheckIfFull = true,
            )
            val page = AlbumListingPage(photos = deduplicateBucketPhotos(photos), buckets = emptyList())
            putCachedBucket(directKey, page)
            return page
        }

        // Count unavailable -> bounded 1,000-item probe + tail-check continuation bucket (R3)
        val page = probeUnboundedSlice(album, startRank = 0)
        if (page.cacheable) {
            putCachedBucket(directKey, page)
        }
        return page
    }

    suspend fun listAlbumBucket(album: ICloudPhotoAlbum, bucket: PhotoBucketDescriptor): AlbumListingPage {
        val key = bucketCacheKey(album, bucket)
        getCachedBucket(key)?.let { return it }

        val page = if (bucket.isContinuationProbe) {
            probeUnboundedSlice(album, startRank = bucket.startRank)
        } else {
            val photos = fetchRangeParallel(
                album = album,
                startRank = bucket.startRank,
                expectedCount = bucket.limit,
                tailCheckIfFull = bucket.isNewestRange,
            )
            AlbumListingPage(photos = deduplicateBucketPhotos(photos), buckets = emptyList())
        }
        if (page.cacheable) {
            putCachedBucket(key, page)
        }
        return page
    }

    /**
     * Fetches `[startRank, startRank + expectedCount)` in parallel (`PAGE_STRIDE = 100`, up to
     * [parallelWorkers] concurrent requests) and assembles pages IN ORDER carrying `previousMasterRecords`
     * across page boundaries (R2).
     */
    private suspend fun fetchRangeParallel(
        album: ICloudPhotoAlbum,
        startRank: Int,
        expectedCount: Int,
        tailCheckIfFull: Boolean,
    ): List<ICloudPhotoItem> {
        val numPages = ((expectedCount + PAGE_STRIDE - 1) / PAGE_STRIDE).coerceAtLeast(1)
        val sem = Semaphore(parallelWorkers)
        val rawPages: List<List<RawPhotoRecord>> = coroutineScope {
            (0 until numPages).map { idx ->
                async {
                    sem.withPermit {
                        fetchSinglePageRecords(album, startRank + idx * PAGE_STRIDE, PHOTOS_QUERY_LIMIT)
                    }
                }
            }.awaitAll()
        }

        val allPages = ArrayList<List<RawPhotoRecord>>(rawPages.size + 1)
        allPages.addAll(rawPages)

        // Tail check if last page filled completely (stale count grew slightly)
        var nextRank = startRank + numPages * PAGE_STRIDE
        var lastCount = rawPages.lastOrNull()?.size ?: 0
        var tailHops = 0
        while (tailCheckIfFull && lastCount >= PHOTOS_QUERY_LIMIT && tailHops < 5) {
            val tail = fetchSinglePageRecords(album, nextRank, PHOTOS_QUERY_LIMIT)
            if (tail.isEmpty()) break
            allPages.add(tail)
            lastCount = tail.size
            nextRank += PAGE_STRIDE
            tailHops++
        }

        return assemblePhotosFromOrderedPages(album, allPages)
    }

    /**
     * Sequential probe up to [BUCKET_SIZE] assets when `HyperionIndexCountLookup` is unavailable (R3).
     * Advances `rank` by actual `CPLAsset` count per page and carries `previousMasterRecords` across
     * every page (R2). If the probe fills completely, performs a 1-call tail-check and exposes a
     * continuation bucket so no items are ever silently truncated!
     */
    private suspend fun probeUnboundedSlice(album: ICloudPhotoAlbum, startRank: Int): AlbumListingPage {
        val pages = ArrayList<List<RawPhotoRecord>>()
        var rank = startRank
        var collectedAssets = 0
        var lastPageHadAssets = false

        while (collectedAssets < BUCKET_SIZE) {
            val remaining = BUCKET_SIZE - collectedAssets
            val reqLimit = min(PHOTOS_QUERY_LIMIT, remaining * 2).coerceAtLeast(2)
            val records = fetchSinglePageRecords(album, rank, reqLimit)
            val assetCount = records.count { it.recordType == "CPLAsset" }
            if (assetCount == 0) {
                lastPageHadAssets = false
                break
            }
            lastPageHadAssets = true
            pages.add(records)
            collectedAssets += assetCount
            rank += assetCount
        }

        val photos = deduplicateBucketPhotos(assemblePhotosFromOrderedPages(album, pages))
        val buckets = ArrayList<PhotoBucketDescriptor>()
        var tailCheckFailed = false
        if (lastPageHadAssets && collectedAssets >= BUCKET_SIZE) {
            // Tail check (B8 / R3): 1 lightweight query to check if more items exist beyond this 1,000-item slice.
            // If tail check fails transiently, NEVER silently truncate or cache as complete: expose continuation bucket!
            val hasMore = try {
                fetchSinglePageRecords(album, rank, resultsLimit = 2).any { it.recordType == "CPLAsset" }
            } catch (ce: CancellationException) {
                throw ce
            } catch (auth: ICloudAuthException) {
                throw auth
            } catch (e: Exception) {
                Diag.breadcrumb(Diag.VFS) { "icloud_photos tail_check_err type=${e.javaClass.simpleName}" }
                tailCheckFailed = true
                true
            }
            if (hasMore) {
                buckets.add(
                    PhotoBucketDescriptor(
                        displayName = "More Items (${rank + 1}+)",
                        startRank = rank,
                        limit = BUCKET_SIZE,
                        isContinuationProbe = true,
                    ),
                )
            }
        }
        return AlbumListingPage(photos = photos, buckets = buckets, cacheable = !tailCheckFailed)
    }

    internal fun buildPartitionQuery(
        album: ICloudPhotoAlbum,
        startRank: Int,
        resultsLimit: Int = PHOTOS_QUERY_LIMIT,
    ): JsonValue.Obj {
        val filters = mutableListOf<JsonValue>(
            ICloudPhotoFilter("startRank", "EQUALS", "INT64", intValue = startRank.toLong()).toJson(),
            ICloudPhotoFilter("direction", "EQUALS", "STRING", stringValue = album.direction).toJson(),
        )
        for (f in album.filters) {
            filters.add(f.toJson())
        }
        return MiniJson.obj(
            "query" to MiniJson.obj(
                "filterBy" to JsonValue.Arr(filters),
                "recordType" to JsonValue.Str(album.listType),
            ),
            "resultsLimit" to JsonValue.Num(resultsLimit),
            "desiredKeys" to JsonValue.Arr(DESIRED_KEYS.map { JsonValue.Str(it) }),
            "zoneID" to album.zone.toZoneIdJson(),
        )
    }

    private suspend fun fetchSinglePageRecords(
        album: ICloudPhotoAlbum,
        startRank: Int,
        resultsLimit: Int,
    ): List<RawPhotoRecord> {
        val body = buildPartitionQuery(album, startRank, resultsLimit)
        val resp = ckPost(album.zone.area, "records/query", body)
        if (resp.status !in 200..299) {
            Diag.breadcrumb(Diag.VFS) { "icloud_photos query_http status=${resp.status}" }
            throw ICloudApiException(resp.status, null, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
        }
        val root = resp.parseJsonObjectOrNull() ?: return emptyList()
        return root.arr("records")?.items.orEmpty().mapNotNull { (it as? JsonValue.Obj)?.let(::parseRawPhotoRecord) }
    }

    // =========================================================================
    // Record Assembly, Previous-Page Master Carry-Over (R2) & Sparse Lookup (§2.6.5)
    // =========================================================================

    internal data class CkResource(
        val size: Long,
        val downloadUrl: String,
    )

    internal data class RawPhotoRecord(
        val recordName: String,
        val recordType: String,
        val filenameEncValue: String?,
        val filenameEncType: String?,
        val itemType: String?,
        val masterRef: String?,
        val assetDateMs: Long,
        val addedDateMs: Long,
        val width: Int,
        val height: Int,
        val adjustmentType: String?,
        val resOriginalRes: CkResource?,
        val resOriginalFileType: String?,
        val resOriginalVidComplRes: CkResource?,
        val resOriginalAltRes: CkResource?,
        val resOriginalAltFileType: String?,
        val resJPEGFullRes: CkResource?,
        val resJPEGFullFileType: String?,
        val resVidFullRes: CkResource?,
        val resVidFullFileType: String?,
        val resJPEGThumbRes: CkResource?,
        val resJPEGMedRes: CkResource?,
        // §2.6.5 Sparse private record fields
        val isSparsePrivateRecord: Boolean,
        val linkedShareRecordName: String?,
        val linkedShareZoneName: String?,
        val linkedShareZoneOwner: String?,
    )

    private data class SparsePointer(
        val sourceAssetRecordName: String,
        val targetRecordName: String,
        val targetZoneName: String,
        val targetZoneOwner: String,
    )

    private suspend fun assemblePhotosFromOrderedPages(
        album: ICloudPhotoAlbum,
        pages: List<List<RawPhotoRecord>>,
    ): List<ICloudPhotoItem> {
        val out = ArrayList<ICloudPhotoItem>()
        val seenAssets = HashSet<String>()
        var previousMasters: Map<String, RawPhotoRecord> = emptyMap()
        val sparsePointers = ArrayList<SparsePointer>()

        for (page in pages) {
            val currentMasters = LinkedHashMap<String, RawPhotoRecord>()
            val currentAssets = ArrayList<RawPhotoRecord>()
            for (rec in page) {
                when (rec.recordType) {
                    "CPLMaster" -> currentMasters[rec.recordName] = rec
                    "CPLAsset" -> currentAssets.add(rec)
                }
            }

            // R2: Iterate per CPLAsset and carry previous page's CPLMaster records across pages
            for (asset in currentAssets) {
                if (!seenAssets.add(asset.recordName)) continue
                val masterId = asset.masterRef
                if (masterId.isNullOrEmpty()) {
                    // Check §2.6.5 sparse private record alias
                    if ((asset.isSparsePrivateRecord || !asset.linkedShareRecordName.isNullOrEmpty()) &&
                        !asset.linkedShareRecordName.isNullOrEmpty() &&
                        !asset.linkedShareZoneName.isNullOrEmpty()
                    ) {
                        sparsePointers.add(
                            SparsePointer(
                                sourceAssetRecordName = asset.recordName,
                                targetRecordName = asset.linkedShareRecordName,
                                targetZoneName = asset.linkedShareZoneName,
                                targetZoneOwner = asset.linkedShareZoneOwner.orEmpty(),
                            ),
                        )
                    }
                    continue
                }
                val master = currentMasters[masterId] ?: previousMasters[masterId] ?: continue
                out.addAll(buildPhotos(master = master, asset = asset, zone = album.zone))
            }

            // If a page had masters without any CPLAsset records (unlikely, e.g. mock), still retain masters
            if (currentMasters.isNotEmpty()) {
                previousMasters = currentMasters
            }
        }

        // §2.6.5 Best-effort fail-soft sparse private record cross-zone resolution
        if (sparsePointers.isNotEmpty()) {
            val resolvedSparse = resolveSparseRecordsFailSoft(sparsePointers)
            out.addAll(resolvedSparse)
        }

        return out
    }

    /**
     * §2.6.5 Sparse Private Record Resolution (UNVERIFIED against live Apple — STRICT FAIL-SOFT).
     */
    private suspend fun resolveSparseRecordsFailSoft(
        pointers: List<SparsePointer>,
    ): List<ICloudPhotoItem> {
        return try {
            val zones = discoverZones()
            val out = ArrayList<ICloudPhotoItem>()
            val byZone = pointers.groupBy { it.targetZoneName to it.targetZoneOwner }
            val visitedRecordNames = HashSet<String>()

            for ((zoneKey, group) in byZone) {
                val (targetZoneName, targetZoneOwner) = zoneKey
                val matchedZone = zones.allZonesByName[targetZoneName]
                    ?: zones.sharedLibraryZones.firstOrNull {
                        it.zoneName == targetZoneName ||
                            (targetZoneOwner.isNotEmpty() && it.ownerRecordName == targetZoneOwner)
                    }
                    ?: continue

                val assetNames = group.map { it.targetRecordName }
                    .filter { visitedRecordNames.add(it) }
                if (assetNames.isEmpty()) continue

                val fetchedAssets = batchLookupRecordsFailSoft(
                    zone = matchedZone,
                    recordNames = assetNames,
                    depth = 0,
                    visited = visitedRecordNames,
                )
                val masterIds = fetchedAssets.mapNotNull { it.masterRef?.takeIf(String::isNotBlank) }.distinct()
                if (masterIds.isEmpty()) continue

                val fetchedMasters = batchLookupRecordsFailSoft(
                    zone = matchedZone,
                    recordNames = masterIds,
                    depth = 1,
                    visited = visitedRecordNames,
                ).associateBy { it.recordName }

                for (asset in fetchedAssets) {
                    val mId = asset.masterRef ?: continue
                    val master = fetchedMasters[mId] ?: continue
                    out.addAll(buildPhotos(master = master, asset = asset, zone = matchedZone))
                }
            }
            out
        } catch (ce: CancellationException) {
            throw ce
        } catch (auth: ICloudAuthException) {
            throw auth
        } catch (e: Exception) {
            Diag.breadcrumb(Diag.VFS) {
                "icloud_photos sparse_resolve_skipped err=${e.javaClass.simpleName}"
            }
            emptyList()
        }
    }

    private suspend fun batchLookupRecordsFailSoft(
        zone: ICloudPhotoZone,
        recordNames: List<String>,
        depth: Int,
        visited: MutableSet<String>,
    ): List<RawPhotoRecord> {
        if (depth >= MAX_SPARSE_DEPTH || recordNames.isEmpty()) return emptyList()
        val out = ArrayList<RawPhotoRecord>()
        for (chunk in recordNames.chunked(MAX_SPARSE_LOOKUP_BATCH)) {
            val body = MiniJson.obj(
                "records" to JsonValue.Arr(chunk.map { MiniJson.obj("recordName" to JsonValue.Str(it)) }),
                "desiredKeys" to JsonValue.Arr(DESIRED_KEYS.map { JsonValue.Str(it) }),
                "zoneID" to zone.toZoneIdJson(),
            )
            val resp = try {
                ckPost(zone.area, "records/lookup", body)
            } catch (ce: CancellationException) {
                throw ce
            } catch (auth: ICloudAuthException) {
                throw auth
            } catch (e: Exception) {
                Diag.breadcrumb(Diag.VFS) {
                    "icloud_photos sparse_lookup_err type=${e.javaClass.simpleName}"
                }
                continue
            }
            if (resp.status !in 200..299) {
                val keys = resp.parseJsonObjectOrNull()?.entries?.keys?.sorted()?.joinToString(",").orEmpty()
                Diag.breadcrumb(Diag.VFS) {
                    "icloud_photos sparse_lookup_http status=${resp.status} keys=[$keys]"
                }
                continue
            }
            val root = resp.parseJsonObjectOrNull() ?: continue
            val records = root.arr("records")?.items
            if (records == null) {
                val keys = root.entries.keys.sorted().joinToString(",")
                Diag.breadcrumb(Diag.VFS) { "icloud_photos sparse_lookup_shape keys=[$keys]" }
                continue
            }
            for (item in records) {
                val obj = item as? JsonValue.Obj ?: continue
                if (!obj.str("serverErrorCode").isNullOrBlank()) continue
                val parsed = parseRawPhotoRecord(obj) ?: continue
                if (parsed.recordName.isNotEmpty()) visited.add(parsed.recordName)
                out.add(parsed)
            }
        }
        return out
    }

    internal fun buildPhotos(
        master: RawPhotoRecord,
        asset: RawPhotoRecord?,
        zone: ICloudPhotoZone,
    ): List<ICloudPhotoItem> {
        // R2: filenameEnc decoding (type=="STRING" plain vs Base64 + UTI fallback)
        var rawFilename = ""
        if (!master.filenameEncValue.isNullOrEmpty()) {
            rawFilename = if (master.filenameEncType.equals("STRING", ignoreCase = true)) {
                master.filenameEncValue
            } else {
                runCatching {
                    String(Base64.getDecoder().decode(master.filenameEncValue), Charsets.UTF_8)
                }.getOrDefault("")
            }
        }
        if (rawFilename.isEmpty() && !master.itemType.isNullOrEmpty()) {
            val ext = UTI_EXTENSIONS[master.itemType]
            if (ext != null) {
                rawFilename = "${master.recordName}$ext"
            }
        }
        if (rawFilename.isEmpty()) return emptyList()

        val origRes = master.resOriginalRes
        if (origRes == null || origRes.downloadUrl.isEmpty()) return emptyList()

        val displayFilename = ICloudNameSanitizer.displaySegment(rawFilename, master.recordName)
        val assetDateMs = asset?.assetDateMs ?: 0L
        val addedDateMs = asset?.addedDateMs ?: 0L
        val thumbUrl = (master.resJPEGThumbRes?.downloadUrl?.takeIf { it.isNotBlank() }
            ?: asset?.resJPEGThumbRes?.downloadUrl?.takeIf { it.isNotBlank() }
            ?: master.resJPEGMedRes?.downloadUrl?.takeIf { it.isNotBlank() }
            ?: asset?.resJPEGMedRes?.downloadUrl?.takeIf { it.isNotBlank() })
        val previewUrl = (master.resJPEGMedRes?.downloadUrl?.takeIf { it.isNotBlank() }
            ?: asset?.resJPEGMedRes?.downloadUrl?.takeIf { it.isNotBlank() }
            ?: asset?.resJPEGFullRes?.downloadUrl?.takeIf { it.isNotBlank() }
            ?: master.resJPEGFullRes?.downloadUrl?.takeIf { it.isNotBlank() })

        val primary = ICloudPhotoItem(
            recordName = master.recordName,
            assetRecordName = asset?.recordName ?: master.recordName,
            masterRecordName = master.recordName,
            filename = displayFilename,
            size = origRes.size.coerceAtLeast(0L),
            assetDateMs = assetDateMs,
            addedDateMs = addedDateMs,
            width = master.width,
            height = master.height,
            resourceKey = "resOriginalRes",
            zone = zone,
            thumbnailUrl = thumbUrl,
            previewUrl = previewUrl,
            directDownloadUrl = origRes.downloadUrl,
            mimeType = PathUtils.guessMimeType(displayFilename),
        )

        val result = ArrayList<ICloudPhotoItem>(4)
        result.add(primary)

        val (stem, ext) = PathUtils.splitBaseAndExtension(displayFilename, isDirectory = false)

        // Live Photo .MOV companion
        val liveRes = master.resOriginalVidComplRes
        if (liveRes != null && liveRes.downloadUrl.isNotEmpty()) {
            val movName = ICloudNameSanitizer.displaySegment("$stem.MOV", master.recordName)
            result.add(
                primary.copy(
                    recordName = master.recordName,
                    filename = movName,
                    size = liveRes.size.coerceAtLeast(0L),
                    resourceKey = "resOriginalVidComplRes",
                    directDownloadUrl = liveRes.downloadUrl,
                    mimeType = "video/quicktime",
                ),
            )
        }

        // Edited version (skip com.apple.video.slomo metadata-only edits)
        val adjType = asset?.adjustmentType.orEmpty()
        if (asset != null && adjType.isNotEmpty() && adjType != ADJUST_SLOMO) {
            val editJpeg = asset.resJPEGFullRes
            val editVid = asset.resVidFullRes
            if (editJpeg != null && editJpeg.downloadUrl.isNotEmpty()) {
                val editExt = extFromUti(asset.resJPEGFullFileType, ext.ifEmpty { ".jpg" })
                val editName = ICloudNameSanitizer.displaySegment("$stem-edited$editExt", asset.recordName)
                result.add(
                    primary.copy(
                        recordName = asset.recordName,
                        filename = editName,
                        size = editJpeg.size.coerceAtLeast(0L),
                        resourceKey = "resJPEGFullRes",
                        directDownloadUrl = editJpeg.downloadUrl,
                        mimeType = PathUtils.guessMimeType(editName),
                    ),
                )
            } else if (editVid != null && editVid.downloadUrl.isNotEmpty()) {
                val editExt = extFromUti(asset.resVidFullFileType, ext.ifEmpty { ".mov" })
                val editName = ICloudNameSanitizer.displaySegment("$stem-edited$editExt", asset.recordName)
                result.add(
                    primary.copy(
                        recordName = asset.recordName,
                        filename = editName,
                        size = editVid.size.coerceAtLeast(0L),
                        resourceKey = "resVidFullRes",
                        directDownloadUrl = editVid.downloadUrl,
                        mimeType = PathUtils.guessMimeType(editName),
                    ),
                )
            }
        }

        // RAW alternative
        val altRes = master.resOriginalAltRes
        if (altRes != null && altRes.downloadUrl.isNotEmpty()) {
            val altExt = extFromUti(master.resOriginalAltFileType, ext)
            val candidate = "$stem$altExt"
            val altRawName = if (candidate.equals(displayFilename, ignoreCase = true)) {
                "$stem-alt$altExt"
            } else {
                candidate
            }
            val altName = ICloudNameSanitizer.displaySegment(altRawName, master.recordName)
            result.add(
                primary.copy(
                    recordName = master.recordName,
                    filename = altName,
                    size = altRes.size.coerceAtLeast(0L),
                    resourceKey = "resOriginalAltRes",
                    directDownloadUrl = altRes.downloadUrl,
                    mimeType = PathUtils.guessMimeType(altName),
                ),
            )
        }

        return result
    }

    /**
     * Bucket-local deterministic deduplication (§2.6.3, §3.1.1 B3):
     * If >1 entry shares the same case-insensitive NFC display filename, ALL colliding entries are
     * renamed to `stem_<id8>.ext` (extending to full `assetRecordName` if the 8-char prefix collides).
     */
    internal fun deduplicateBucketPhotos(photos: List<ICloudPhotoItem>): List<ICloudPhotoItem> {
        if (photos.size <= 1) return photos
        val freq = HashMap<String, Int>(photos.size)
        for (p in photos) {
            val k = ICloudNameSanitizer.caseFoldKey(p.filename)
            freq[k] = (freq[k] ?: 0) + 1
        }
        val firstPass = photos.map { p ->
            val k = ICloudNameSanitizer.caseFoldKey(p.filename)
            if ((freq[k] ?: 0) <= 1) {
                p
            } else {
                val (stem, ext) = PathUtils.splitBaseAndExtension(p.filename, isDirectory = false)
                val shortId = p.assetRecordName.ifBlank { p.recordName }.take(8)
                p.copy(filename = "${stem}_$shortId$ext")
            }
        }
        // Check if 8-char prefix itself collided -> extend colliding ones to full assetRecordName
        val freq2 = HashMap<String, Int>(firstPass.size)
        for (p in firstPass) {
            val k = ICloudNameSanitizer.caseFoldKey(p.filename)
            freq2[k] = (freq2[k] ?: 0) + 1
        }
        return firstPass.mapIndexed { idx, p ->
            val k = ICloudNameSanitizer.caseFoldKey(p.filename)
            if ((freq2[k] ?: 0) <= 1) {
                p
            } else {
                val orig = photos[idx]
                val (stem, ext) = PathUtils.splitBaseAndExtension(orig.filename, isDirectory = false)
                val fullId = orig.assetRecordName.ifBlank { orig.recordName }
                p.copy(filename = "${stem}_$fullId$ext")
            }
        }
    }

    // =========================================================================
    // Fresh Download Lookup (`records/lookup`) & CDN Streaming (NO Cookies!)
    // =========================================================================

    fun lookupDownloadUrlBlocking(item: ICloudPhotoItem): String {
        val body = MiniJson.obj(
            "records" to JsonValue.Arr(listOf(MiniJson.obj("recordName" to JsonValue.Str(item.recordName)))),
            "zoneID" to item.zone.toZoneIdJson(),
        )
        val resp = ckPostBlocking(item.zone.area, "records/lookup", body)
        if (resp.status !in 200..299) {
            Diag.breadcrumb(Diag.VFS) { "icloud_photos lookup_http status=${resp.status}" }
            throw ICloudApiException(resp.status, null, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
        }
        val root = resp.parseJsonObjectOrNull()
            ?: throw IOException("Malformed iCloud Photos lookup JSON")
        val firstRec = root.arr("records")?.items?.firstOrNull() as? JsonValue.Obj
            ?: throw IOException("iCloud Photos lookup returned no records for ${item.recordName}")
        val resObj = firstRec.obj("fields")?.obj(item.resourceKey)?.obj("value")
        val url = resObj?.str("downloadURL")?.takeIf { it.isNotBlank() }
            ?: throw IOException("iCloud Photos lookup missing downloadURL for ${item.resourceKey}")
        return session.http.hostPolicy.validate(url).toASCIIString()
    }

    suspend fun lookupDownloadUrl(item: ICloudPhotoItem): String =
        lookupResourceUrl(item, item.resourceKey)
            ?: throw IOException("iCloud Photos lookup missing downloadURL for ${item.resourceKey}")

    private suspend fun lookupResourceUrl(item: ICloudPhotoItem, vararg candidateKeys: String): String? {
        val recordNames = listOf(item.masterRecordName, item.assetRecordName, item.recordName)
            .map { it.trim() }
            .filter { it.isNotEmpty() }
            .distinct()
        if (recordNames.isEmpty()) return null
        val body = MiniJson.obj(
            "records" to JsonValue.Arr(recordNames.map { MiniJson.obj("recordName" to JsonValue.Str(it)) }),
            "zoneID" to item.zone.toZoneIdJson(),
        )
        val resp = ckPost(item.zone.area, "records/lookup", body)
        if (resp.status !in 200..299) {
            Diag.breadcrumb(Diag.VFS) { "icloud_photos lookup_http status=${resp.status}" }
            throw ICloudApiException(resp.status, null, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
        }
        val root = resp.parseJsonObjectOrNull()
            ?: throw IOException("Malformed iCloud Photos lookup JSON")
        val records = root.arr("records")?.items
            ?.mapNotNull { it as? JsonValue.Obj }
            ?.filter { it.str("serverErrorCode").isNullOrBlank() }
            .orEmpty()
        if (records.isEmpty()) return null

        val primaryRecName = item.recordName.trim()
        val masterRecName = item.masterRecordName.trim()
        val assetRecName = item.assetRecordName.trim()
        val orderedFields = records
            .sortedBy { rec ->
                val name = rec.str("recordName").orEmpty().trim()
                val type = rec.str("recordType").orEmpty()
                when {
                    primaryRecName.isNotEmpty() && name == primaryRecName -> 0
                    (masterRecName.isNotEmpty() && name == masterRecName) || type == "CPLMaster" -> 1
                    (assetRecName.isNotEmpty() && name == assetRecName) || type == "CPLAsset" -> 2
                    else -> 3
                }
            }
            .mapNotNull { it.obj("fields") }

        for (k in candidateKeys) {
            for (fields in orderedFields) {
                val url = fields.obj(k)?.obj("value")?.str("downloadURL")?.trim()?.takeIf { it.isNotEmpty() }
                if (url != null) {
                    return session.http.hostPolicy.validate(url).toASCIIString()
                }
            }
        }
        return null
    }

    private suspend fun lookupResourceUrlOrNull(item: ICloudPhotoItem, vararg candidateKeys: String): String? =
        try {
            lookupResourceUrl(item, *candidateKeys)
        } catch (ce: CancellationException) {
            throw ce
        } catch (_: Exception) {
            null
        }

    private fun isVideoOrNonImage(item: ICloudPhotoItem): Boolean {
        if (item.resourceKey in VIDEO_RESOURCE_KEYS || item.resourceKey.startsWith("resVid", ignoreCase = true)) {
            return true
        }
        val mime = item.mimeType?.lowercase(Locale.ROOT).orEmpty()
        if (mime.startsWith("video/") || mime.startsWith("audio/")) return true
        val ext = PathUtils.extensionOf(item.filename)
        if (ext in VIDEO_EXTENSIONS) return true
        if (mime.startsWith("image/") && mime != "image/svg+xml") return false
        if (ext in DECODABLE_IMAGE_EXTENSIONS) return false
        if (item.resourceKey.startsWith("resJPEG", ignoreCase = true)) return false
        return true
    }

    fun openDownloadBlocking(item: ICloudPhotoItem, offset: Long = 0L): InputStream {
        require(offset >= 0L) { "Negative offset: $offset" }
        var downloadUrl = lookupDownloadUrlBlocking(item)
        val opened = try {
            session.http.openDownloadBlocking(
                url = downloadUrl,
                offset = offset,
                cookieHeader = null, // NEVER attach cookies to signed CDN downloads!
                includeCookiesIfEligible = false,
            )
        } catch (apiErr: ICloudApiException) {
            if (apiErr.status in setOf(401, 403, 410)) {
                downloadUrl = lookupDownloadUrlBlocking(item)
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
                val freshUrl = lookupDownloadUrlBlocking(item)
                session.http.openDownloadBlocking(
                    url = freshUrl,
                    offset = resumeOffset,
                    cookieHeader = null,
                    includeCookiesIfEligible = false,
                )
            },
        )
    }

    suspend fun fetchThumbnailBytes(item: ICloudPhotoItem): ByteArray? {
        val cachedUrl = item.thumbnailUrl?.trim()?.takeIf { it.isNotEmpty() }
            ?: item.previewUrl?.trim()?.takeIf { it.isNotEmpty() }
        if (cachedUrl == null) {
            val freshUrl = lookupResourceUrlOrNull(
                item,
                "resJPEGThumbRes",
                "resJPEGMedRes",
                "resJPEGFullRes",
            ) ?: return null
            return fetchCdnBytesOnce(freshUrl, maxBytes = 4 * 1024 * 1024)
        }
        return fetchCdnBytesWithExpiryRefresh(
            initialUrl = cachedUrl,
            maxBytes = 4 * 1024 * 1024,
            refreshUrl = {
                lookupResourceUrl(item, "resJPEGThumbRes", "resJPEGMedRes", "resJPEGFullRes")
            },
        )
    }

    suspend fun fetchPreviewBytes(item: ICloudPhotoItem): ByteArray? {
        val imageOnly = isVideoOrNonImage(item)
        val previewKeys = if (imageOnly) {
            arrayOf("resJPEGMedRes", "resJPEGFullRes", "resJPEGThumbRes")
        } else {
            arrayOf("resJPEGMedRes", "resJPEGFullRes", "resJPEGThumbRes", item.resourceKey)
        }
        val cachedUrl = item.previewUrl?.trim()?.takeIf { it.isNotEmpty() }
            ?: if (imageOnly) item.thumbnailUrl?.trim()?.takeIf { it.isNotEmpty() } else null
        if (cachedUrl == null) {
            val freshUrl = lookupResourceUrlOrNull(item, *previewKeys) ?: return null
            return fetchCdnBytesOnce(freshUrl, maxBytes = 24 * 1024 * 1024)
        }
        return fetchCdnBytesWithExpiryRefresh(
            initialUrl = cachedUrl,
            maxBytes = 24 * 1024 * 1024,
            refreshUrl = {
                lookupResourceUrl(item, *previewKeys)
            },
        )
    }

    private suspend fun fetchCdnBytesOnce(url: String, maxBytes: Int): ByteArray? =
        try {
            session.http.fetchBytesCancellable(url, maxBytes = maxBytes)
        } catch (ce: CancellationException) {
            throw ce
        } catch (_: Exception) {
            null
        }

    private suspend fun fetchCdnBytesWithExpiryRefresh(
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

    // =========================================================================
    // CloudKit JSON Field Parsers
    // =========================================================================

    private fun parseRawPhotoRecord(obj: JsonValue.Obj): RawPhotoRecord? {
        val recordName = obj.str("recordName").orEmpty()
        val recordType = obj.str("recordType").orEmpty()
        if (recordName.isEmpty() || recordType.isEmpty()) return null
        val fields = obj.obj("fields") ?: MiniJson.obj()
        val fnObj = fields.obj("filenameEnc")

        // §2.6.5: linkedShareRecordName can be either STRING value or REFERENCE {recordName}
        val linkedRecField = fields.obj("linkedShareRecordName")
        val linkedRecName = linkedRecField?.str("value")?.takeIf { it.isNotBlank() }
            ?: linkedRecField?.obj("value")?.str("recordName")?.takeIf { it.isNotBlank() }

        return RawPhotoRecord(
            recordName = recordName,
            recordType = recordType,
            filenameEncValue = fnObj?.str("value"),
            filenameEncType = fnObj?.str("type"),
            itemType = fields.obj("itemType")?.str("value"),
            masterRef = fields.obj("masterRef")?.obj("value")?.str("recordName"),
            assetDateMs = fields.obj("assetDate")?.long("value", 0L) ?: 0L,
            addedDateMs = fields.obj("addedDate")?.long("value", 0L) ?: 0L,
            width = fields.obj("resOriginalWidth")?.int("value", 0) ?: 0,
            height = fields.obj("resOriginalHeight")?.int("value", 0) ?: 0,
            adjustmentType = fields.obj("adjustmentType")?.str("value"),
            resOriginalRes = ckResource(fields, "resOriginalRes"),
            resOriginalFileType = fields.obj("resOriginalFileType")?.str("value"),
            resOriginalVidComplRes = ckResource(fields, "resOriginalVidComplRes"),
            resOriginalAltRes = ckResource(fields, "resOriginalAltRes"),
            resOriginalAltFileType = fields.obj("resOriginalAltFileType")?.str("value"),
            resJPEGFullRes = ckResource(fields, "resJPEGFullRes"),
            resJPEGFullFileType = fields.obj("resJPEGFullFileType")?.str("value"),
            resVidFullRes = ckResource(fields, "resVidFullRes"),
            resVidFullFileType = fields.obj("resVidFullFileType")?.str("value"),
            resJPEGThumbRes = ckResource(fields, "resJPEGThumbRes"),
            resJPEGMedRes = ckResource(fields, "resJPEGMedRes"),
            isSparsePrivateRecord = ckBoolField(fields, "isSparsePrivateRecord"),
            linkedShareRecordName = linkedRecName,
            linkedShareZoneName = fields.obj("linkedShareZoneName")?.str("value")?.takeIf { it.isNotBlank() },
            linkedShareZoneOwner = fields.obj("linkedShareZoneOwner")?.str("value")?.takeIf { it.isNotBlank() },
        )
    }

    private fun ckResource(fields: JsonValue.Obj, key: String): CkResource? {
        val v = fields.obj(key)?.obj("value") ?: return null
        val url = v.str("downloadURL").orEmpty()
        val size = v.long("size", 0L).coerceAtLeast(0L)
        if (url.isEmpty() && size == 0L) return null
        return CkResource(size = size, downloadUrl = url)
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

    private fun decodeCloudKitStringField(fieldObj: JsonValue.Obj): String? {
        val value = fieldObj.str("value") ?: return null
        val type = fieldObj.str("type")
        if (type.equals("STRING", ignoreCase = true)) return value
        return runCatching {
            String(Base64.getDecoder().decode(value), Charsets.UTF_8)
        }.getOrNull()
    }

    private fun extFromUti(uti: String?, fallback: String): String {
        if (!uti.isNullOrEmpty()) {
            UTI_EXTENSIONS[uti]?.let { return it }
        }
        return fallback
    }
}
