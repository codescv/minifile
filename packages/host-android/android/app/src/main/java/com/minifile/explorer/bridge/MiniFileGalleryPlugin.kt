package com.minifile.explorer.bridge

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Environment
import android.provider.OpenableColumns
import androidx.activity.result.ActivityResult
import com.getcapacitor.Plugin
import com.getcapacitor.PluginCall
import com.getcapacitor.PluginMethod
import com.getcapacitor.annotation.ActivityCallback
import com.getcapacitor.annotation.CapacitorPlugin
import com.minifile.explorer.MiniFileApplication
import com.minifile.explorer.core.gallery.EditRecipe
import com.minifile.explorer.core.gallery.FolderLensOverride
import com.minifile.explorer.core.gallery.GalleryGroupBy
import com.minifile.explorer.core.gallery.GalleryMutation
import com.minifile.explorer.core.gallery.GalleryScope
import com.minifile.explorer.core.gallery.GallerySnapshot
import com.minifile.explorer.core.gallery.MediaEditErrorCode
import com.minifile.explorer.core.gallery.MediaEditException
import com.minifile.explorer.core.gallery.MediaExportFormat
import com.minifile.explorer.core.gallery.MediaExtensionRegistry
import com.minifile.explorer.core.gallery.MediaFilter
import com.minifile.explorer.core.gallery.MediaItem
import com.minifile.explorer.core.gallery.MediaKind
import com.minifile.explorer.core.gallery.NormalizedRect
import com.minifile.explorer.core.gallery.RemuxPlanResult
import com.minifile.explorer.core.gallery.RemuxPlanner
import com.minifile.explorer.core.gallery.TimelineBuilder
import com.minifile.explorer.core.gallery.TimelineResult
import com.minifile.explorer.core.gallery.VideoEditSpec
import com.minifile.explorer.core.gallery.VideoSort
import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.ResolvedLanguage
import com.minifile.explorer.core.vfs.PathUtils
import com.minifile.explorer.core.vfs.VfsPath
import com.minifile.explorer.core.vfs.useAbortable
import com.minifile.explorer.data.AndroidVolumeProvider
import com.minifile.explorer.data.media.VideoProbeInfo
import com.minifile.explorer.di.AppContainer
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.time.ZoneId
import java.util.Locale
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

/**
 * Plugin 2: `MiniFileGallery` — windowed Gallery snapshots (LRU-4, R2-4 `getGallerySnapshotPaths`),
 * two-stage MediaStore + VFS reconciliation, Places EXIF geo clustering + cluster renaming,
 * image editor (`ImageEditorEngine`), lossless video remuxer (`LosslessMp4Remuxer`), and
 * media export preparation (`MOST_COMPATIBLE` + GPS stripping).
 */
@CapacitorPlugin(name = "MiniFileGallery")
class MiniFileGalleryPlugin : Plugin() {

    companion object {
        const val GALLERY_SNAPSHOT_DEFAULT_LIMIT = 120
        const val GALLERY_SNAPSHOT_MAX_LIMIT = 500
        const val GALLERY_SNAPSHOT_MAX_ACTIVE = 4
        private const val EVENT_THROTTLE_MS = 100L
    }

    private data class CachedGallerySnapshot(
        val snapshotId: String,
        val requestId: String?,
        val scope: GalleryScope,
        val placeClusterFilter: String?,
        val filter: MediaFilter,
        val groupBy: GalleryGroupBy,
        val videoSort: VideoSort,
        val includeHidden: Boolean,
        val initialLimit: Int,
        var rawSnapshot: GallerySnapshot,
        var timeline: TimelineResult,
        var stage: String,
        var isRefreshingGeo: Boolean = false,
        var bgJob: Job? = null,
    )

    private data class PendingPickPhotosArgs(
        val destDir: VfsPath?,
        val peerId: String?,
    )

    private val pluginScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private val container: AppContainer
        get() = (context.applicationContext as MiniFileApplication).container

    private val snapshotLock = Any()
    private val gallerySnapshots = object : LinkedHashMap<String, CachedGallerySnapshot>(8, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, CachedGallerySnapshot>?): Boolean {
            val evict = size > GALLERY_SNAPSHOT_MAX_ACTIVE
            if (evict) eldest?.value?.bgJob?.cancel()
            return evict
        }
    }

    private val activeRequests = ConcurrentHashMap<String, Job>()
    private val videoProbeCache = ConcurrentHashMap<String, VideoProbeInfo>()

    @Volatile
    private var pendingPickPhotosArgs: PendingPickPhotosArgs? = null

    override fun load() {
        super.load()
        val c = container
        c.galleryController.setForeground(true)

        pluginScope.launch {
            c.galleryController.recentHomeItems.collectLatest { items ->
                val arr = JSONArray().apply {
                    items.forEach { put(BridgeJson.galleryItem(it, c.streamToken)) }
                }
                notifyListeners("recentMediaUpdated", BridgeJson.toJSObject(JSONObject().apply { put("items", arr) }))
            }
        }
    }

    override fun handleOnResume() {
        super.handleOnResume()
        container.galleryController.setForeground(true)
    }

    override fun handleOnPause() {
        container.galleryController.setForeground(false)
        super.handleOnPause()
    }

    override fun handleOnDestroy() {
        synchronized(snapshotLock) {
            gallerySnapshots.values.forEach { it.bgJob?.cancel() }
            gallerySnapshots.clear()
        }
        activeRequests.values.forEach { it.cancel() }
        activeRequests.clear()
        pluginScope.cancel()
        super.handleOnDestroy()
    }

    // =========================================================================
    // Photo Authorization & Zero-Permission Picker
    // =========================================================================

    @PluginMethod
    fun getPhotoAuthStatus(call: PluginCall) {
        pluginScope.launch {
            val hasStorage = AndroidVolumeProvider.hasAllFilesAccess(context)
            val status = if (hasStorage) "authorized" else "denied"
            val totalCount = runCatching { container.galleryController.recentHomeItems.value.size }.getOrDefault(0)
            val ret = JSONObject().apply {
                put("status", status)
                put("totalCount", totalCount)
            }
            call.resolve(BridgeJson.toJSObject(ret))
        }
    }

    @PluginMethod
    fun requestPhotoAccess(call: PluginCall) {
        val status = if (AndroidVolumeProvider.hasAllFilesAccess(context)) "authorized" else "denied"
        call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("status", status) }))
    }

    @PluginMethod
    fun presentLimitedLibraryPicker(call: PluginCall) {
        call.reject("Limited photo library picker is iOS-only", "UNIMPLEMENTED")
    }

    @PluginMethod
    fun pickPhotosZeroPermission(call: PluginCall) {
        val destRaw = call.getString("destDir")?.trim()?.takeIf { it.isNotEmpty() }
        val destDir = destRaw?.let { runCatching { VfsPath.parse(it) }.getOrNull() }
        val peerId = call.getString("peerId")?.trim()?.takeIf { it.isNotEmpty() }
        pendingPickPhotosArgs = PendingPickPhotosArgs(destDir = destDir, peerId = peerId)
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("image/*", "video/*"))
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        try {
            startActivityForResult(call, intent, "onPickPhotosResult")
        } catch (e: Exception) {
            pendingPickPhotosArgs = null
            rejectMapped(call, e)
        }
    }

    @ActivityCallback
    private fun onPickPhotosResult(call: PluginCall?, result: ActivityResult) {
        val args = pendingPickPhotosArgs
        pendingPickPhotosArgs = null
        if (call == null) return
        if (result.resultCode != Activity.RESULT_OK) {
            call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("pickedPaths", JSONArray()) }))
            return
        }
        val uris = ArrayList<Uri>()
        val clip = result.data?.clipData
        if (clip != null) {
            for (i in 0 until clip.itemCount) clip.getItemAt(i)?.uri?.let(uris::add)
        } else {
            result.data?.data?.let(uris::add)
        }
        if (uris.isEmpty()) {
            call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("pickedPaths", JSONArray()) }))
            return
        }
        pluginScope.launch {
            try {
                val destDir = args?.destDir
                val scratchDirFile = if (destDir == null) {
                    val exportScratchRoot = File(context.cacheDir, MiniFileFileAccessGuard.EXPORT_SCRATCH_DIR_NAME)
                    File(exportScratchRoot, "picked_${System.nanoTime()}").apply { mkdirs() }
                } else {
                    null
                }
                val targetDir = destDir ?: VfsPath.Local(scratchDirFile!!.absolutePath)
                val existing = runCatching {
                    container.fileSystem.list(targetDir, includeHidden = true).mapTo(HashSet()) { it.name }
                }.getOrDefault(HashSet())

                val pickedPaths = JSONArray()
                for (uri in uris) {
                    val (rawName, mime) = queryContentUriNameAndMime(uri)
                    val unique = PathUtils.uniqueName(rawName, existing, isDirectory = false)
                    existing.add(unique)
                    val created = container.fileSystem.createFile(targetDir, unique, mime)
                    context.contentResolver.openInputStream(uri)?.use { ins ->
                        container.fileSystem.openOutput(created, append = false).useAbortable { out ->
                            ins.copyTo(out, 64 * 1024)
                            out.flush()
                        }
                    }
                    pickedPaths.put(created.serialize())
                }
                if (destDir != null) {
                    container.mediaScanNotifier.rescanFiles(listOf(destDir))
                    container.directoryInvalidations.tryEmit(destDir.serialize())
                }
                val ret = JSONObject().apply {
                    put("pickedPaths", pickedPaths)
                    if (scratchDirFile != null) {
                        put("scratchDir", VfsPath.Local(scratchDirFile.absolutePath).serialize())
                    }
                }
                call.resolve(BridgeJson.toJSObject(ret))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    // =========================================================================
    // Recent Media & Windowed Gallery Snapshots (R2-4)
    // =========================================================================

    @PluginMethod
    fun getRecentMedia(call: PluginCall) {
        val limit = (call.getInt("limit") ?: 8).coerceIn(1, 64)
        pluginScope.launch {
            try {
                val items = container.galleryRepository.loadRecent(limit)
                val arr = JSONArray().apply {
                    items.forEach { put(BridgeJson.galleryItem(it, container.streamToken)) }
                }
                call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("items", arr) }))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun openGalleryScope(call: PluginCall) {
        val requestId = call.getString("requestId")?.trim().orEmpty()
        val scopeObj = call.getObject("scope")
        if (scopeObj == null) {
            call.reject("Missing scope", "INVALID_ARGUMENT")
            return
        }
        val (galleryScope, placeClusterFilter) = parseScope(scopeObj) ?: run {
            call.reject("Invalid gallery scope", "INVALID_ARGUMENT")
            return
        }
        val filter = parseFilter(call.getString("filter"))
        val groupBy = parseGroupBy(call.getString("groupBy"))
        val videoSort = parseVideoSort(call.getString("videoSort"))
        val includeHidden = call.getBoolean("includeHidden", false) ?: false
        val initialLimit = (call.getInt("initialLimit") ?: GALLERY_SNAPSHOT_DEFAULT_LIMIT)
            .coerceIn(1, GALLERY_SNAPSHOT_MAX_LIMIT)

        val job = pluginScope.launch {
            try {
                val snapshotId = "gal-${UUID.randomUUID()}"
                val headSnap = if (placeClusterFilter == null) {
                    runCatching { container.galleryRepository.loadFastHead(galleryScope, initialLimit) }.getOrNull()
                } else {
                    null
                }
                ensureActive()

                val useTwoStage = headSnap != null && headSnap.items.isNotEmpty()
                val initialRaw = if (useTwoStage) {
                    headSnap!!
                } else {
                    container.galleryRepository.loadAndReconcile(galleryScope, includeHidden)
                }
                ensureActive()

                val initialTimeline = buildTimeline(initialRaw, placeClusterFilter, filter, groupBy, videoSort)
                val initialStage = if (useTwoStage) "HEAD" else "FULL"
                val willRefreshGeo = groupBy == GalleryGroupBy.PLACE

                val entry = CachedGallerySnapshot(
                    snapshotId = snapshotId,
                    requestId = requestId.takeIf { it.isNotEmpty() },
                    scope = galleryScope,
                    placeClusterFilter = placeClusterFilter,
                    filter = filter,
                    groupBy = groupBy,
                    videoSort = videoSort,
                    includeHidden = includeHidden,
                    initialLimit = initialLimit,
                    rawSnapshot = initialRaw,
                    timeline = initialTimeline,
                    stage = initialStage,
                    isRefreshingGeo = willRefreshGeo,
                )
                synchronized(snapshotLock) {
                    gallerySnapshots[snapshotId] = entry
                }

                call.resolve(BridgeJson.toJSObject(buildSnapshotHeaderJson(entry)))

                // Launch Stage 1 FULL reconciliation and/or EXIF geo pass asynchronously
                if (useTwoStage || willRefreshGeo) {
                    val bgJob = pluginScope.launch {
                        try {
                            if (useTwoStage) {
                                val fullRaw = container.galleryRepository.loadAndReconcile(galleryScope, includeHidden)
                                ensureActive()
                                val fullTimeline = buildTimeline(fullRaw, placeClusterFilter, filter, groupBy, videoSort)
                                val stillPresent = synchronized(snapshotLock) {
                                    val cur = gallerySnapshots[snapshotId] ?: return@synchronized false
                                    cur.rawSnapshot = fullRaw
                                    cur.timeline = fullTimeline
                                    cur.stage = "FULL"
                                    true
                                }
                                if (stillPresent) {
                                    notifyListeners(
                                        "gallerySnapshotUpdated",
                                        BridgeJson.toJSObject(buildSnapshotHeaderJson(entry)),
                                    )
                                }
                            }
                            if (willRefreshGeo) {
                                runGeoPassForSnapshot(entry)
                            }
                        } catch (_: CancellationException) {
                            // Snapshot closed or cancelled
                        }
                    }
                    entry.bgJob = bgJob
                }
            } catch (_: CancellationException) {
                call.reject("Gallery load cancelled", "CANCELLED")
            } catch (e: Exception) {
                rejectMapped(call, e)
            } finally {
                if (requestId.isNotEmpty()) activeRequests.remove(requestId)
            }
        }
        if (requestId.isNotEmpty()) {
            activeRequests.put(requestId, job)?.cancel()
        }
    }

    @PluginMethod
    fun getGalleryItems(call: PluginCall) {
        val snapshotId = call.getString("snapshotId")?.trim().orEmpty()
        val offset = (call.getInt("offset") ?: 0).coerceAtLeast(0)
        val limit = (call.getInt("limit") ?: GALLERY_SNAPSHOT_DEFAULT_LIMIT)
            .coerceIn(1, GALLERY_SNAPSHOT_MAX_LIMIT)
        val entry = synchronized(snapshotLock) { gallerySnapshots[snapshotId] }
        if (entry == null) {
            call.reject("Gallery snapshot expired or not found", "NOT_FOUND")
            return
        }
        pluginScope.launch {
            val flat = entry.timeline.flatItems
            val total = flat.size
            val safeOffset = offset.coerceAtMost(total)
            val sliceEnd = (safeOffset + limit).coerceAtMost(total)
            val arr = JSONArray()
            for (i in safeOffset until sliceEnd) {
                arr.put(BridgeJson.galleryItem(flat[i], container.streamToken))
            }
            val ret = JSONObject().apply {
                put("items", arr)
                put("totalCount", total)
            }
            call.resolve(BridgeJson.toJSObject(ret))
        }
    }

    @PluginMethod
    fun getGallerySnapshotPaths(call: PluginCall) {
        val snapshotId = call.getString("snapshotId")?.trim().orEmpty()
        val rangesArr = call.getArray("ranges")
        val entry = synchronized(snapshotLock) { gallerySnapshots[snapshotId] }
        if (entry == null) {
            call.reject("Gallery snapshot expired or not found", "NOT_FOUND")
            return
        }
        val flat = entry.timeline.flatItems
        val total = flat.size
        val paths = LinkedHashSet<String>()
        if (rangesArr != null) {
            for (i in 0 until rangesArr.length()) {
                val r = rangesArr.optJSONObject(i) ?: continue
                val start = r.optInt("start", 0).coerceIn(0, total)
                val end = r.optInt("end", start).coerceIn(start, total)
                for (idx in start until end) {
                    paths.add(flat[idx].path.serialize())
                }
            }
        }
        val out = JSONArray().apply { paths.forEach { put(it) } }
        call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("paths", out) }))
    }

    @PluginMethod
    fun closeGalleryScope(call: PluginCall) {
        val snapshotId = call.getString("snapshotId")?.trim().orEmpty()
        if (snapshotId.isNotEmpty()) {
            val removed = synchronized(snapshotLock) { gallerySnapshots.remove(snapshotId) }
            removed?.bgJob?.cancel()
        }
        call.resolve()
    }

    @PluginMethod
    fun cancelRequest(call: PluginCall) {
        val requestId = call.getString("requestId")?.trim().orEmpty()
        if (requestId.isNotEmpty()) {
            activeRequests.remove(requestId)?.cancel()
        }
        call.resolve()
    }

    // =========================================================================
    // Lens Overrides & Place Renaming
    // =========================================================================

    @PluginMethod
    fun setFolderLensOverride(call: PluginCall) {
        val dir = parsePathOrReject(call, "dir") ?: return
        val lensRaw = call.getString("lens")?.uppercase(Locale.ROOT) ?: "FILES"
        val alwaysFiles = call.getBoolean("alwaysFiles", false) ?: false
        val override = if (lensRaw == "GALLERY") FolderLensOverride.GALLERY else FolderLensOverride.FILES
        container.galleryController.recordFolderMode(dir, override, alwaysFiles)
        call.resolve()
    }

    @PluginMethod
    fun resetFolderLensPreferences(call: PluginCall) {
        container.galleryController.resetFolderModePreferences()
        call.resolve()
    }

    @PluginMethod
    fun renamePlaceCluster(call: PluginCall) {
        val clusterId = call.getString("clusterId")?.trim().orEmpty()
        val customName = call.getString("customName")?.trim().orEmpty()
        if (clusterId.isEmpty() || customName.isEmpty()) {
            call.reject("Missing clusterId or customName", "INVALID_ARGUMENT")
            return
        }
        pluginScope.launch {
            container.geoIndexStore.savePlaceLabel(clusterId, customName)
            // Refresh any active PLACE-grouped snapshots
            val affected = synchronized(snapshotLock) {
                gallerySnapshots.values.filter { it.groupBy == GalleryGroupBy.PLACE }.toList()
            }
            for (snap in affected) {
                val rebuilt = buildTimeline(snap.rawSnapshot, snap.placeClusterFilter, snap.filter, snap.groupBy, snap.videoSort)
                synchronized(snapshotLock) {
                    if (gallerySnapshots[snap.snapshotId] === snap) {
                        snap.timeline = rebuilt
                    }
                }
                notifyListeners("gallerySnapshotUpdated", BridgeJson.toJSObject(buildSnapshotHeaderJson(snap)))
            }
            call.resolve()
        }
    }

    // =========================================================================
    // Image & Video Editing
    // =========================================================================

    @PluginMethod
    fun probeImageEdit(call: PluginCall) {
        val path = parsePathOrReject(call, "path") ?: return
        pluginScope.launch {
            try {
                val info = container.imageEditorEngine.probeImage(path)
                if (info == null) {
                    call.reject("Unable to probe image", "UNSUPPORTED_FORMAT")
                    return@launch
                }
                val stat = runCatching { container.fileSystem.stat(path) }.getOrNull()
                val token = container.streamToken.seal(StreamTokenKind.IMAGE, path.serialize(), stat?.lastModified ?: 0L)
                val previewUrl = "/_minifile_stream_/image/$token?maxPx=2048"
                val isHeic = MediaExtensionRegistry.isHeic(info.fileName, info.mime)
                val swapped = info.exifOrientation in 5..8
                val displayW = if (swapped) info.height else info.width
                val displayH = if (swapped) info.width else info.height
                val ret = JSONObject().apply {
                    put("width", displayW)
                    put("height", displayH)
                    put("mime", info.mime)
                    put("isHeic", isHeic)
                    put("isLivePhoto", false)
                    put("canReplaceOriginal", path is VfsPath.Local && !isHeic)
                    put("previewUrl", previewUrl)
                }
                call.resolve(BridgeJson.toJSObject(ret))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun saveImageEdit(call: PluginCall) {
        val path = parsePathOrReject(call, "path") ?: return
        val recipeObj = call.getObject("recipe")
        if (recipeObj == null) {
            call.reject("Missing recipe", "INVALID_ARGUMENT")
            return
        }
        val replaceOriginal = call.getBoolean("replaceOriginal", false) ?: false
        val rotateDegrees = recipeObj.optInt("rotateDegrees", 0)
        val flipHorizontal = recipeObj.optBoolean("flipHorizontal", false)
        val cropObj = recipeObj.optJSONObject("crop")
        val cropRect = if (cropObj != null) {
            val x = cropObj.optDouble("x", 0.0).toFloat()
            val y = cropObj.optDouble("y", 0.0).toFloat()
            val w = cropObj.optDouble("w", 1.0).toFloat()
            val h = cropObj.optDouble("h", 1.0).toFloat()
            NormalizedRect(x, y, x + w, y + h).clamped()
        } else {
            null
        }
        val recipe = EditRecipe(
            kind = MediaKind.IMAGE,
            rotateDegrees = rotateDegrees,
            flipHorizontal = flipHorizontal,
            crop = cropRect,
        )

        pluginScope.launch {
            val result = container.imageEditorEngine.applyEdit(path, recipe, replaceOriginal)
            result.fold(
                onSuccess = { outcome ->
                    container.directoryInvalidations.tryEmit(container.fileSystem.parent(outcome.savedPath)?.serialize())
                    container.galleryController.refreshRecentHome()
                    val ret = JSONObject().apply {
                        put("savedPath", outcome.savedPath.serialize())
                        put("fileName", outcome.fileName)
                        put("reducedResolution", outcome.reducedResolution)
                        put(
                            "message",
                            if (outcome.replacedOriginal) {
                                "Saved changes to ${outcome.fileName}"
                            } else {
                                "Saved copy ${outcome.fileName}"
                            },
                        )
                    }
                    call.resolve(BridgeJson.toJSObject(ret))
                },
                onFailure = { err -> rejectMapped(call, err) },
            )
        }
    }

    @PluginMethod
    fun probeVideoEdit(call: PluginCall) {
        val path = parsePathOrReject(call, "path") ?: return
        pluginScope.launch {
            try {
                val probe = container.losslessMp4Remuxer.probeVideo(path)
                if (probe == null) {
                    call.reject("Unable to probe video", "UNSUPPORTED_FORMAT")
                    return@launch
                }
                videoProbeCache[path.serialize()] = probe
                val stat = runCatching { container.fileSystem.stat(path) }.getOrNull()
                val token = container.streamToken.seal(StreamTokenKind.MEDIA, path.serialize(), stat?.lastModified ?: 0L)
                val mediaUrl = "/_minifile_stream_/media/$token"
                val src = probe.sourceInfo
                val isSupportedContainer = MediaExtensionRegistry.isLosslessEditableVideo(src.fileName, src.mime)
                val canLossless = isSupportedContainer && src.durationMs >= 500L
                val unsupportedReason = when {
                    !isSupportedContainer -> "Unsupported video container for lossless editing"
                    src.durationMs < 500L -> "Video is too short for lossless editing"
                    else -> null
                }
                val keyframesMs = JSONArray().apply {
                    for (us in src.keyframeTimestampsUs) put(us / 1000L)
                }
                val ret = JSONObject().apply {
                    put("durationMs", src.durationMs)
                    put("width", src.width)
                    put("height", src.height)
                    put("rotationDegrees", probe.sourceRotationDegrees)
                    put("hasAudio", src.hasAudio)
                    put("canLosslessEdit", canLossless)
                    put("canReplaceOriginal", path is VfsPath.Local)
                    if (unsupportedReason != null) put("unsupportedReason", unsupportedReason)
                    put("mediaUrl", mediaUrl)
                    put("keyframesMs", keyframesMs)
                }
                call.resolve(BridgeJson.toJSObject(ret))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun previewVideoRemuxPlan(call: PluginCall) {
        val path = parsePathOrReject(call, "path") ?: return
        val trimStartMs = call.getLong("trimStartMs") ?: 0L
        val trimEndMs = call.getLong("trimEndMs") ?: 0L
        val cutStartMs = call.getLong("cutStartMs")
        val cutEndMs = call.getLong("cutEndMs")
        val mute = call.getBoolean("mute", false) ?: false
        val rotateDelta = call.getInt("rotateDeltaDegrees") ?: 0

        pluginScope.launch {
            try {
                val probe = videoProbeCache[path.serialize()]
                    ?: container.losslessMp4Remuxer.probeVideo(path)?.also { videoProbeCache[path.serialize()] = it }
                if (probe == null) {
                    call.resolve(
                        BridgeJson.toJSObject(
                            JSONObject().apply {
                                put("valid", false)
                                put("actualStartMs", trimStartMs)
                                put("actualEndMs", trimEndMs)
                                put("keyframesAligned", false)
                                put("error", "Unable to probe video")
                            },
                        ),
                    )
                    return@launch
                }
                val keepRanges = buildKeepRanges(trimStartMs, trimEndMs, cutStartMs, cutEndMs)
                val res = RemuxPlanner.plan(
                    durationMs = probe.sourceInfo.durationMs,
                    keyframeTimestampsUs = probe.sourceInfo.keyframeTimestampsUs,
                    keepRangesMs = keepRanges,
                    mute = mute,
                    rotationDeltaDegrees = rotateDelta,
                )
                val ret = when (res) {
                    is RemuxPlanResult.Ready -> {
                        val firstStartMs = res.plan.segments.first().sourceStartUs / 1000L
                        val lastEndMs = res.plan.segments.last().sourceEndUs / 1000L
                        JSONObject().apply {
                            put("valid", true)
                            put("actualStartMs", firstStartMs)
                            put("actualEndMs", lastEndMs)
                            put("keyframesAligned", true)
                        }
                    }
                    RemuxPlanResult.TooShortForLossless -> JSONObject().apply {
                        put("valid", false)
                        put("actualStartMs", trimStartMs)
                        put("actualEndMs", trimEndMs)
                        put("keyframesAligned", false)
                        put("error", "Clip is too short for lossless edit")
                    }
                    RemuxPlanResult.InvalidRanges -> JSONObject().apply {
                        put("valid", false)
                        put("actualStartMs", trimStartMs)
                        put("actualEndMs", trimEndMs)
                        put("keyframesAligned", false)
                        put("error", "Invalid trim or cut ranges")
                    }
                }
                call.resolve(BridgeJson.toJSObject(ret))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun saveVideoEdit(call: PluginCall) {
        val path = parsePathOrReject(call, "path") ?: return
        val trimStartMs = call.getLong("trimStartMs") ?: 0L
        val trimEndMs = call.getLong("trimEndMs") ?: 0L
        val cutStartMs = call.getLong("cutStartMs")
        val cutEndMs = call.getLong("cutEndMs")
        val mute = call.getBoolean("mute", false) ?: false
        val rotateDelta = call.getInt("rotateDeltaDegrees") ?: 0
        val replaceOriginal = call.getBoolean("replaceOriginal", false) ?: false

        pluginScope.launch {
            val probe = videoProbeCache[path.serialize()]
            val keepRanges = buildKeepRanges(trimStartMs, trimEndMs, cutStartMs, cutEndMs)
            val recipe = EditRecipe(
                kind = MediaKind.VIDEO,
                rotateDegrees = rotateDelta,
                video = VideoEditSpec(keepRangesMs = keepRanges, mute = mute),
            )
            val result = container.losslessMp4Remuxer.applyEdit(
                sourcePath = path,
                recipe = recipe,
                probe = probe,
                replaceOriginal = replaceOriginal,
            )
            result.fold(
                onSuccess = { outcome ->
                    container.directoryInvalidations.tryEmit(container.fileSystem.parent(outcome.savedPath)?.serialize())
                    container.galleryController.refreshRecentHome()
                    val ret = JSONObject().apply {
                        put("savedPath", outcome.savedPath.serialize())
                        put("fileName", outcome.fileName)
                        put(
                            "message",
                            if (outcome.replacedOriginal) {
                                "Saved changes to ${outcome.fileName}"
                            } else {
                                "Saved copy ${outcome.fileName}"
                            },
                        )
                    }
                    call.resolve(BridgeJson.toJSObject(ret))
                },
                onFailure = { err -> rejectMapped(call, err) },
            )
        }
    }

    // =========================================================================
    // Media Export, Save to Photos Library, Delete Media
    // =========================================================================

    @PluginMethod
    fun prepareMediaForExport(call: PluginCall) {
        val requestId = call.getString("requestId")?.trim().orEmpty()
        val paths = parsePathListOrReject(call, "paths", allowExportScratch = true) ?: return
        val formatRaw = call.getString("format")?.uppercase(Locale.ROOT) ?: "ORIGINAL"
        val format = if (formatRaw == "MOST_COMPATIBLE") MediaExportFormat.MOST_COMPATIBLE else MediaExportFormat.ORIGINAL
        val removeLocation = call.getBoolean("removeLocation", false) ?: false

        if (paths.isEmpty()) {
            call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("preparedPaths", JSONArray()) }))
            return
        }

        val job = pluginScope.launch {
            try {
                if (requestId.isNotEmpty()) {
                    notifyListeners(
                        "mediaExportProgress",
                        BridgeJson.toJSObject(
                            JSONObject().apply {
                                put("requestId", requestId)
                                put("processedItems", 0)
                                put("totalItems", paths.size)
                                put("currentItem", paths.first().displayName)
                            },
                        ),
                    )
                }
                val (prepared, tempFiles) = container.imageEditorEngine.prepareForExport(
                    paths = paths,
                    format = format,
                    removeLocation = removeLocation,
                )
                ensureActive()
                if (requestId.isNotEmpty()) {
                    notifyListeners(
                        "mediaExportProgress",
                        BridgeJson.toJSObject(
                            JSONObject().apply {
                                put("requestId", requestId)
                                put("processedItems", paths.size)
                                put("totalItems", paths.size)
                                put("currentItem", paths.last().displayName)
                            },
                        ),
                    )
                }
                val scratchDir = tempFiles.firstOrNull()?.parentFile?.absolutePath
                val ret = JSONObject().apply {
                    put("preparedPaths", JSONArray().apply { prepared.forEach { put(it.serialize()) } })
                    if (scratchDir != null) put("scratchDir", VfsPath.Local(scratchDir).serialize())
                }
                call.resolve(BridgeJson.toJSObject(ret))
            } catch (_: CancellationException) {
                call.reject("Export preparation cancelled", "CANCELLED")
            } catch (e: Exception) {
                rejectMapped(call, e)
            } finally {
                if (requestId.isNotEmpty()) activeRequests.remove(requestId)
            }
        }
        if (requestId.isNotEmpty()) {
            activeRequests.put(requestId, job)?.cancel()
        }
    }

    @PluginMethod
    fun saveToPhotosLibrary(call: PluginCall) {
        val requestId = call.getString("requestId")?.trim().orEmpty()
        val paths = parsePathListOrReject(call, "paths", allowExportScratch = true) ?: return
        if (paths.isEmpty()) {
            call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("savedCount", 0) }))
            return
        }
        val job = pluginScope.launch {
            try {
                val picturesDir = File(
                    Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES),
                    "MiniFile",
                ).apply { mkdirs() }
                val destVfs = VfsPath.Local(picturesDir.absolutePath)
                val existing = picturesDir.list()?.toHashSet() ?: HashSet()
                val rescans = ArrayList<VfsPath>()
                var saved = 0
                var lastEmit = 0L

                for ((idx, src) in paths.withIndex()) {
                    ensureActive()
                    val unique = PathUtils.uniqueName(src.displayName, existing, isDirectory = false)
                    existing.add(unique)
                    val outFile = File(picturesDir, unique)
                    container.fileSystem.openInput(src).use { ins ->
                        FileOutputStream(outFile).use { out -> ins.copyTo(out, 64 * 1024) }
                    }
                    rescans.add(VfsPath.Local(outFile.absolutePath))
                    saved++
                    val now = System.currentTimeMillis()
                    if (requestId.isNotEmpty() && (now - lastEmit >= EVENT_THROTTLE_MS || idx == paths.lastIndex)) {
                        lastEmit = now
                        notifyListeners(
                            "photosImportProgress",
                            BridgeJson.toJSObject(
                                JSONObject().apply {
                                    put("requestId", requestId)
                                    put("processedItems", saved)
                                    put("totalItems", paths.size)
                                },
                            ),
                        )
                    }
                }
                if (rescans.isNotEmpty()) {
                    container.mediaScanNotifier.rescanFiles(rescans)
                    container.directoryInvalidations.tryEmit(destVfs.serialize())
                    container.galleryController.refreshRecentHome()
                }
                call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("savedCount", saved) }))
            } catch (_: CancellationException) {
                call.reject("Save to Photos cancelled", "CANCELLED")
            } catch (e: Exception) {
                rejectMapped(call, e)
            } finally {
                if (requestId.isNotEmpty()) activeRequests.remove(requestId)
            }
        }
        if (requestId.isNotEmpty()) {
            activeRequests.put(requestId, job)?.cancel()
        }
    }

    @PluginMethod
    fun deleteMediaItems(call: PluginCall) {
        val paths = parsePathListOrReject(call, "paths", allowExportScratch = false) ?: return
        if (paths.isEmpty()) {
            call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("deletedCount", 0) }))
            return
        }
        pluginScope.launch {
            try {
                val deleted = ArrayList<VfsPath>(paths.size)
                for (p in paths) {
                    if (runCatching { container.fileSystem.delete(p) }.getOrDefault(false)) {
                        deleted.add(p)
                    }
                }
                if (deleted.isNotEmpty()) {
                    container.mediaScanNotifier.rescanFiles(deleted)
                    container.galleryController.onMutation(GalleryMutation.Removed(deleted))
                    container.directoryInvalidations.tryEmit(null)
                    // Optimistically prune from active gallery snapshots
                    val removeSet = deleted.toSet()
                    val activeSnaps = synchronized(snapshotLock) { gallerySnapshots.values.toList() }
                    for (snap in activeSnaps) {
                        val nextItems = snap.rawSnapshot.items.filterNot { it.path in removeSet }
                        if (nextItems.size != snap.rawSnapshot.items.size) {
                            val nextRaw = snap.rawSnapshot.copy(items = nextItems)
                            val nextTimeline = buildTimeline(nextRaw, snap.placeClusterFilter, snap.filter, snap.groupBy, snap.videoSort)
                            synchronized(snapshotLock) {
                                if (gallerySnapshots[snap.snapshotId] === snap) {
                                    snap.rawSnapshot = nextRaw
                                    snap.timeline = nextTimeline
                                }
                            }
                            notifyListeners("gallerySnapshotUpdated", BridgeJson.toJSObject(buildSnapshotHeaderJson(snap)))
                        }
                    }
                }
                call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("deletedCount", deleted.size) }))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    // =========================================================================
    // Internal Helpers
    // =========================================================================

    private suspend fun runGeoPassForSnapshot(entry: CachedGallerySnapshot) {
        try {
            val extracted = container.exifGeoReader.extractMissingGeo(entry.rawSnapshot.items)
            if (extracted.isNotEmpty()) {
                val patchedItems = entry.rawSnapshot.items.map { item ->
                    val g = extracted[item.path]
                    if (g != null && item.geo != g) item.copy(geo = g) else item
                }
                val patchedRaw = entry.rawSnapshot.copy(items = patchedItems)
                val patchedTimeline = buildTimeline(patchedRaw, entry.placeClusterFilter, entry.filter, entry.groupBy, entry.videoSort)
                synchronized(snapshotLock) {
                    if (gallerySnapshots[entry.snapshotId] === entry) {
                        entry.rawSnapshot = patchedRaw
                        entry.timeline = patchedTimeline
                    }
                }
            }
            if (container.settingsRepository.settings.value.galleryOnlinePlaceNames) {
                val cached = container.geoIndexStore.loadPlaceLabels()
                var anyRefined = false
                for (sec in entry.timeline.sections) {
                    val cluster = sec.placeCluster ?: continue
                    if (cluster.id in cached) continue
                    val refined = container.exifGeoReader.resolveOnlinePlaceName(cluster.id, cluster.centroid)
                    if (refined != null) anyRefined = true
                }
                if (anyRefined) {
                    val rebuilt = buildTimeline(entry.rawSnapshot, entry.placeClusterFilter, entry.filter, entry.groupBy, entry.videoSort)
                    synchronized(snapshotLock) {
                        if (gallerySnapshots[entry.snapshotId] === entry) {
                            entry.timeline = rebuilt
                        }
                    }
                }
            }
        } finally {
            val stillPresent = synchronized(snapshotLock) {
                val cur = gallerySnapshots[entry.snapshotId]
                if (cur === entry) {
                    cur.isRefreshingGeo = false
                    true
                } else {
                    false
                }
            }
            if (stillPresent) {
                notifyListeners("gallerySnapshotUpdated", BridgeJson.toJSObject(buildSnapshotHeaderJson(entry)))
                notifyListeners(
                    "geoRefreshDone",
                    BridgeJson.toJSObject(JSONObject().apply { put("snapshotId", entry.snapshotId) }),
                )
            }
        }
    }

    private fun buildTimeline(
        snap: GallerySnapshot,
        placeClusterFilter: String?,
        filter: MediaFilter,
        groupBy: GalleryGroupBy,
        videoSort: VideoSort,
    ): TimelineResult {
        val lang = AppI18n.currentLanguage.value
        val locale = when (lang) {
            ResolvedLanguage.ZH -> Locale.SIMPLIFIED_CHINESE
            ResolvedLanguage.JA -> Locale.JAPANESE
            ResolvedLanguage.EN -> Locale.US
        }
        val preferZh = lang == ResolvedLanguage.ZH
        val customLabels = container.geoIndexStore.loadPlaceLabels()
        val effectiveItems = if (!placeClusterFilter.isNullOrBlank()) {
            val placed = TimelineBuilder.build(
                items = snap.items,
                filter = MediaFilter.ALL,
                groupBy = GalleryGroupBy.PLACE,
                videoSort = VideoSort.RECENT,
                zoneId = ZoneId.systemDefault(),
                nowMs = System.currentTimeMillis(),
                locale = locale,
                gazetteer = container.geoIndexStore.gazetteer,
                customPlaceLabels = customLabels,
                preferChinesePlaceNames = preferZh,
            )
            placed.sections.firstOrNull { it.placeCluster?.id == placeClusterFilter }?.items.orEmpty()
        } else {
            snap.items
        }
        return TimelineBuilder.build(
            items = effectiveItems,
            filter = filter,
            groupBy = groupBy,
            videoSort = videoSort,
            zoneId = ZoneId.systemDefault(),
            nowMs = System.currentTimeMillis(),
            locale = locale,
            gazetteer = container.geoIndexStore.gazetteer,
            customPlaceLabels = customLabels,
            preferChinesePlaceNames = preferZh,
        )
    }

    private fun buildSnapshotHeaderJson(entry: CachedGallerySnapshot): JSONObject {
        val sectionsArr = JSONArray()
        var runningIndex = 0
        for (sec in entry.timeline.sections) {
            sectionsArr.put(BridgeJson.timelineSection(sec, runningIndex))
            runningIndex += sec.items.size
        }
        val subArr = JSONArray().apply {
            entry.rawSnapshot.directSubfolders.forEach { put(BridgeJson.subfolderChip(it)) }
        }
        val initialSlice = entry.timeline.flatItems.take(entry.initialLimit)
        val initialArr = JSONArray().apply {
            initialSlice.forEach { put(BridgeJson.galleryItem(it, container.streamToken)) }
        }
        return JSONObject().apply {
            entry.requestId?.let { put("requestId", it) }
            put("snapshotId", entry.snapshotId)
            put("stage", entry.stage)
            put("totalCount", entry.timeline.flatItems.size)
            put("photoCount", entry.timeline.photoCount)
            put("videoCount", entry.timeline.videoCount)
            put("sections", sectionsArr)
            put("directSubfolders", subArr)
            put("nonMediaDirectCount", entry.rawSnapshot.nonMediaDirectCount)
            put("hiddenByNomedia", entry.rawSnapshot.hiddenByNomedia)
            put("truncatedByBudget", entry.rawSnapshot.truncatedByBudget)
            put("isRefreshingGeo", entry.isRefreshingGeo)
            put("initialItems", initialArr)
        }
    }

    private fun parseScope(obj: JSONObject): Pair<GalleryScope, String?>? {
        return when (obj.optString("kind").uppercase(Locale.ROOT)) {
            "LIBRARY" -> GalleryScope.Library to null
            "FOLDER" -> {
                val dirRaw = obj.optString("dir").trim()
                val dir = runCatching { VfsPath.parse(dirRaw) }.getOrNull() ?: return null
                if (isBlockedPrivatePath(dir)) return null
                val includeSubtree = obj.optBoolean("includeSubtree", true)
                GalleryScope.Folder(dir = dir, includeSubtree = includeSubtree) to null
            }
            "PLACE" -> {
                val clusterId = obj.optString("clusterId").trim().takeIf { it.isNotEmpty() } ?: return null
                GalleryScope.Library to clusterId
            }
            "ALBUM" -> {
                val albumId = obj.optString("albumId").trim()
                val asPath = runCatching { VfsPath.parse(albumId) }.getOrNull()
                if (asPath != null && !isBlockedPrivatePath(asPath)) {
                    GalleryScope.Folder(dir = asPath, includeSubtree = false) to null
                } else {
                    GalleryScope.Library to null
                }
            }
            else -> null
        }
    }

    private fun parseFilter(raw: String?): MediaFilter = when (raw?.uppercase(Locale.ROOT)) {
        "PHOTOS" -> MediaFilter.PHOTOS
        "VIDEOS" -> MediaFilter.VIDEOS
        else -> MediaFilter.ALL
    }

    private fun parseGroupBy(raw: String?): GalleryGroupBy = when (raw?.uppercase(Locale.ROOT)) {
        "MONTH" -> GalleryGroupBy.MONTH
        "YEAR" -> GalleryGroupBy.YEAR
        "PLACE" -> GalleryGroupBy.PLACE
        "FOLDER", "ALBUM" -> GalleryGroupBy.FOLDER
        else -> GalleryGroupBy.DAY
    }

    private fun parseVideoSort(raw: String?): VideoSort = when (raw?.uppercase(Locale.ROOT)) {
        "LARGEST" -> VideoSort.LARGEST
        "LONGEST" -> VideoSort.LONGEST
        else -> VideoSort.RECENT
    }

    private fun buildKeepRanges(
        trimStartMs: Long,
        trimEndMs: Long,
        cutStartMs: Long?,
        cutEndMs: Long?,
    ): List<LongRange> {
        return if (cutStartMs != null && cutEndMs != null && cutStartMs > trimStartMs && cutEndMs < trimEndMs && cutEndMs > cutStartMs) {
            listOf(trimStartMs..cutStartMs, cutEndMs..trimEndMs)
        } else {
            listOf(trimStartMs..trimEndMs)
        }
    }

    private fun parsePathOrReject(call: PluginCall, key: String): VfsPath? {
        val raw = call.getString(key)?.trim().orEmpty()
        val parsed = runCatching { VfsPath.parse(raw) }.getOrNull()
        if (parsed == null) {
            call.reject("Invalid $key", "INVALID_ARGUMENT")
            return null
        }
        if (isBlockedPrivatePath(parsed)) {
            call.reject("Access denied", "PATH_TRAVERSAL")
            return null
        }
        return parsed
    }

    private fun parsePathListOrReject(
        call: PluginCall,
        key: String,
        allowExportScratch: Boolean = false,
    ): List<VfsPath>? {
        val arr = call.getArray(key) ?: return emptyList()
        val out = ArrayList<VfsPath>(arr.length())
        for (i in 0 until arr.length()) {
            val raw = arr.optString(i).trim()
            if (raw.isEmpty()) continue
            val parsed = runCatching { VfsPath.parse(raw) }.getOrNull() ?: continue
            if (isBlockedPrivatePath(parsed, allowExportScratch)) {
                call.reject("Access denied", "PATH_TRAVERSAL")
                return null
            }
            out.add(parsed)
        }
        return out
    }

    private fun isBlockedPrivatePath(
        path: VfsPath,
        allowExportScratch: Boolean = false,
    ): Boolean {
        if (path !is VfsPath.Local) return false
        return MiniFileFileAccessGuard.isBlockedPrivateLocalFile(
            target = File(path.normalized),
            appDataDir = runCatching { context.dataDir }.getOrNull(),
            filesDir = runCatching { context.filesDir }.getOrNull(),
            cacheDir = runCatching { context.cacheDir }.getOrNull(),
            allowExportScratch = allowExportScratch,
            blockPrivateAncestors = true,
        )
    }

    private fun queryContentUriNameAndMime(uri: Uri): Pair<String, String> {
        var name: String? = null
        runCatching {
            context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                if (c.moveToFirst()) {
                    val idx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (idx >= 0) name = c.getString(idx)
                }
            }
        }
        val cleanName = name?.trim()?.takeIf { it.isNotEmpty() } ?: "media_${System.currentTimeMillis()}.jpg"
        val mime = context.contentResolver.getType(uri) ?: PathUtils.guessMimeType(cleanName)
        return cleanName to mime
    }

    private fun rejectMapped(call: PluginCall, e: Throwable) {
        val code = when (e) {
            is MediaEditException -> when (e.code) {
                MediaEditErrorCode.NO_EDITS -> "INVALID_ARGUMENT"
                MediaEditErrorCode.UNSUPPORTED_FORMAT,
                MediaEditErrorCode.CLIP_TOO_SHORT -> "UNSUPPORTED_FORMAT"
                MediaEditErrorCode.INSUFFICIENT_SPACE -> "NO_SPACE"
                MediaEditErrorCode.READ_FAILED -> "NOT_FOUND"
                MediaEditErrorCode.WRITE_FAILED -> "INTERNAL_ERROR"
            }
            is IllegalArgumentException -> "INVALID_ARGUMENT"
            is SecurityException -> "PERMISSION_DENIED"
            is CancellationException -> "CANCELLED"
            else -> "INTERNAL_ERROR"
        }
        call.reject(e.message ?: code, code)
    }
}
