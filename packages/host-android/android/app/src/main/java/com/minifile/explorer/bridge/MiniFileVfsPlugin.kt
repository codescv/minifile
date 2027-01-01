package com.minifile.explorer.bridge

import android.accounts.AccountManager
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.os.Environment
import android.provider.OpenableColumns
import androidx.activity.result.ActivityResult
import androidx.core.content.FileProvider
import com.getcapacitor.JSObject
import com.getcapacitor.Plugin
import com.getcapacitor.PluginCall
import com.getcapacitor.PluginMethod
import com.getcapacitor.annotation.ActivityCallback
import com.getcapacitor.annotation.CapacitorPlugin
import com.minifile.explorer.BuildConfig
import com.minifile.explorer.MiniFileApplication
import com.minifile.explorer.core.gallery.BrowseLens
import com.minifile.explorer.core.gallery.GalleryMutation
import com.minifile.explorer.core.gallery.GalleryScopePolicy
import com.minifile.explorer.core.gallery.MediaExtensionRegistry
import com.minifile.explorer.core.gdrive.GDriveAuthException
import com.minifile.explorer.core.gdrive.WORKSPACE_EXPORT_FORMATS
import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.core.icloud.ICloudAuthErrorKind
import com.minifile.explorer.core.icloud.ICloudAuthException
import com.minifile.explorer.core.icloud.ICloudEmptyFileUnsupportedException
import com.minifile.explorer.core.icloud.ICloudFileSystem
import com.minifile.explorer.core.icloud.ICloudPcsService
import com.minifile.explorer.core.icloud.ICloudRegion
import com.minifile.explorer.core.model.FtpServerBookmark
import com.minifile.explorer.core.model.OperationKind
import com.minifile.explorer.core.model.OperationProgress
import com.minifile.explorer.core.model.SortField
import com.minifile.explorer.core.model.SortSpec
import com.minifile.explorer.core.model.TransferMode
import com.minifile.explorer.core.ops.BomKind
import com.minifile.explorer.core.ops.ConflictResolution
import com.minifile.explorer.core.ops.LineEnding
import com.minifile.explorer.core.ops.ProgressSink
import com.minifile.explorer.core.ops.TextFileCodec
import com.minifile.explorer.core.ops.ArchiveFormat
import com.minifile.explorer.core.ops.ZipArchiver
import com.minifile.explorer.core.ops.rar.RarCorruptException
import com.minifile.explorer.core.ops.rar.RarCrcException
import com.minifile.explorer.core.ops.rar.RarEncryptedException
import com.minifile.explorer.core.ops.rar.RarMissingVolumeException
import com.minifile.explorer.core.ops.rar.RarUnsupportedException
import com.minifile.explorer.core.peer.PeerConflictPolicy
import com.minifile.explorer.core.vfs.EmptyFileUnsupportedException
import com.minifile.explorer.core.vfs.NameValidation
import com.minifile.explorer.core.vfs.PathUtils
import com.minifile.explorer.core.vfs.VfsNode
import com.minifile.explorer.core.vfs.VfsPath
import com.minifile.explorer.core.vfs.useAbortable
import com.minifile.explorer.data.PersistedTreeStore
import com.minifile.explorer.data.gdrive.AndroidAccountTokenProvider
import com.minifile.explorer.data.gdrive.GDriveSignInState
import com.minifile.explorer.data.icloud.ICloudSignInState
import com.minifile.explorer.di.AppContainer
import com.minifile.explorer.service.OperationRunOutcome
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.nio.charset.Charset
import java.util.Locale
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.zip.Deflater

/**
 * Plugin 1: `MiniFileVfs` — unified virtual filesystem across Local, SAF/OTG, FTP, Google Drive,
 * and iCloud, with R2-4 windowed directory snapshots (LRU-4), batched recursive search (<= 10 Hz),
 * atomic text codec, ZIP archive inspector/packer/extractor, native `PdfRenderer` sessions,
 * R2-3 opaque stream URLs, R2-1 pure-View native video fallback, favorites, remote server auth,
 * and incoming external share coordination.
 */
@CapacitorPlugin(name = "MiniFileVfs")
class MiniFileVfsPlugin : Plugin() {

    companion object {
        const val DIRECTORY_SNAPSHOT_DEFAULT_LIMIT = 500
        const val DIRECTORY_SNAPSHOT_MAX_LIMIT = 2000
        const val DIRECTORY_SNAPSHOT_MAX_ACTIVE = 4
        const val DEFAULT_MAX_INLINE_TEXT_BYTES = 2 * 1024 * 1024
        const val HARD_TEXT_CEILING_BYTES = 20 * 1024 * 1024
        private const val EVENT_THROTTLE_MS = 100L
        private const val SEARCH_BATCH_SIZE = 40
        private const val KEY_PDF_LAST_PAGE_PREFIX = "pdf_last_page:"
    }

    private data class CachedDirectorySnapshot(
        val snapshotId: String,
        val dirPath: VfsPath,
        val nodes: List<VfsNode>,
        val showThumbnails: Boolean,
    )

    private data class PendingMountArgs(
        val volumeId: String?,
        val label: String?,
    )

    private data class PendingGDriveAccountArgs(
        val displayName: String,
        val initialPath: String,
        val existingId: String?,
    )

    private val pluginScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private val container: AppContainer
        get() = (context.applicationContext as MiniFileApplication).container

    private val snapshotLock = Any()
    private val dirSnapshots = object : LinkedHashMap<String, CachedDirectorySnapshot>(8, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, CachedDirectorySnapshot>?): Boolean =
            size > DIRECTORY_SNAPSHOT_MAX_ACTIVE
    }

    private val activeRequests = ConcurrentHashMap<String, Job>()
    private val activeCancelFlags = ConcurrentHashMap<String, AtomicBoolean>()

    @Volatile
    private var pendingMountArgs: PendingMountArgs? = null

    @Volatile
    private var pendingImportDestDir: VfsPath? = null

    @Volatile
    private var pendingGDriveAccountArgs: PendingGDriveAccountArgs? = null

    @Volatile
    private var activeICloudPcsServerId: String = ""

    override fun load() {
        super.load()
        val c = container

        pluginScope.launch {
            c.volumeProvider.refresh()
        }

        pluginScope.launch {
            c.volumeProvider.volumes.collectLatest { vols ->
                val arr = JSONArray().apply { vols.forEach { put(BridgeJson.volume(it)) } }
                val payload = JSONObject().apply { put("volumes", arr) }
                notifyListeners("volumesChanged", BridgeJson.toJSObject(payload))
            }
        }

        pluginScope.launch {
            c.directoryInvalidations.collect { dirStr ->
                val payload = JSONObject().apply {
                    if (dirStr != null) put("dirPath", dirStr)
                }
                notifyListeners("directoryInvalidated", BridgeJson.toJSObject(payload))
            }
        }

        pluginScope.launch {
            var lastEmitMs = 0L
            combine(
                c.operationRegistry.active,
                c.operationRegistry.recentFailedRetryable,
            ) { running, failedRetryable ->
                running + failedRetryable
            }.collect { ops ->
                val now = System.currentTimeMillis()
                val allTerminal = ops.isEmpty() || ops.all { it.finished || it.cancelled }
                if (!allTerminal && now - lastEmitMs < EVENT_THROTTLE_MS) return@collect
                lastEmitMs = now
                val arr = JSONArray().apply { ops.forEach { put(BridgeJson.operationProgress(it)) } }
                notifyListeners("operationProgress", BridgeJson.toJSObject(JSONObject().apply { put("active", arr) }))
            }
        }

        pluginScope.launch {
            c.operationRegistry.completions.collect { ev ->
                val canRetry = c.operationRegistry.canRetry(ev.id)
                notifyListeners("operationCompleted", BridgeJson.toJSObject(BridgeJson.operationCompleted(ev, canRetry)))
            }
        }

        pluginScope.launch {
            c.transferOrchestrator.conflictPrompt.collectLatest { prompt ->
                if (prompt == null) return@collectLatest
                val payload = JSONObject().apply {
                    put("conflictId", prompt.conflictId)
                    put("source", serializeNode(prompt.source, showThumbnails = false))
                    put("existing", serializeNode(prompt.existing, showThumbnails = false))
                }
                notifyListeners("conflictPrompt", BridgeJson.toJSObject(payload))
            }
        }

        pluginScope.launch {
            c.gdriveSignInController.state.collectLatest { state ->
                val payload = JSONObject().apply { put("state", BridgeJson.gdriveSignInState(state)) }
                notifyListeners("gdriveSignInState", BridgeJson.toJSObject(payload))
            }
        }

        pluginScope.launch {
            c.icloudSignInController.state.collectLatest { state ->
                val payload = JSONObject().apply {
                    put("state", BridgeJson.icloudSignInState(state, activeICloudPcsServerId))
                }
                notifyListeners("icloudSignInState", BridgeJson.toJSObject(payload))
            }
        }

        pluginScope.launch {
            c.incomingShareCoordinator.state.collectLatest { shareState ->
                val payload = JSONObject().apply {
                    if (shareState == null) {
                        put("share", JSONObject.NULL)
                    } else {
                        val quickDests = c.incomingShareCoordinator.buildShareQuickDestinations()
                        put("share", BridgeJson.incomingShareState(shareState, quickDests))
                    }
                }
                notifyListeners("incomingShareUpdated", BridgeJson.toJSObject(payload))
            }
        }

        pluginScope.launch {
            var lastEmitMs = 0L
            c.incomingShareCoordinator.saveProgress.collect { (sessionId, prog) ->
                val now = System.currentTimeMillis()
                if (prog.processedItems < prog.totalItems && now - lastEmitMs < EVENT_THROTTLE_MS) return@collect
                lastEmitMs = now
                val payload = JSONObject().apply {
                    put("sessionId", sessionId)
                    put("currentItem", prog.currentItemName)
                    put("processedItems", prog.processedItems)
                    put("totalItems", prog.totalItems)
                    put("processedBytes", prog.processedBytes)
                    put("totalBytes", prog.totalBytes)
                }
                notifyListeners("incomingShareSaveProgress", BridgeJson.toJSObject(payload))
            }
        }
    }

    override fun handleOnDestroy() {
        activeCancelFlags.values.forEach { it.set(true) }
        activeCancelFlags.clear()
        activeRequests.values.forEach { it.cancel() }
        activeRequests.clear()
        pluginScope.cancel()
        super.handleOnDestroy()
    }

    // =========================================================================
    // Volumes & Mounts
    // =========================================================================

    @PluginMethod
    fun listVolumes(call: PluginCall) {
        pluginScope.launch {
            try {
                container.volumeProvider.refresh()
                val vols = container.volumeProvider.volumes.value
                val arr = JSONArray().apply { vols.forEach { put(BridgeJson.volume(it)) } }
                val primaryBase = VfsPath.Local(
                    Environment.getExternalStorageDirectory()?.absolutePath ?: "/storage/emulated/0",
                ).serialize()
                val ret = JSONObject().apply {
                    put("volumes", arr)
                    put("primaryBasePath", primaryBase)
                }
                call.resolve(BridgeJson.toJSObject(ret))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun mountFolder(call: PluginCall) {
        val volumeId = call.getString("volumeId")
        val initialDocId = call.getString("initialDocId")
        val label = call.getString("label")
        val targetVol = volumeId?.let { id -> container.volumeProvider.volumes.value.firstOrNull { it.id == id } }
        pendingMountArgs = PendingMountArgs(volumeId = volumeId, label = label)
        val intent = container.volumeProvider.buildOpenTreeIntent(volume = targetVol, initialDocId = initialDocId)
        try {
            startActivityForResult(call, intent, "onMountFolderResult")
        } catch (e: Exception) {
            pendingMountArgs = null
            rejectMapped(call, e)
        }
    }

    @ActivityCallback
    private fun onMountFolderResult(call: PluginCall?, result: ActivityResult) {
        val args = pendingMountArgs
        pendingMountArgs = null
        if (call == null) return
        val uri: Uri? = if (result.resultCode == Activity.RESULT_OK) result.data?.data else null
        if (uri == null) {
            call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("mounted", JSONObject.NULL) }))
            return
        }
        pluginScope.launch {
            try {
                val grant = if (!args?.volumeId.isNullOrBlank()) {
                    container.persistedTreeStore.recordTreeGrant(args!!.volumeId!!, uri, args.label)
                } else {
                    container.persistedTreeStore.recordGenericMountedFolder(uri, args?.label)
                }
                container.volumeProvider.refresh()
                val mountedVol = container.volumeProvider.volumes.value.firstOrNull { it.id == grant.key }
                    ?: com.minifile.explorer.core.vfs.Volume(
                        id = grant.key,
                        name = grant.label,
                        kind = com.minifile.explorer.core.vfs.VolumeKind.MOUNTED_TREE,
                        root = grant.toVfsPath(),
                        totalBytes = -1L,
                        freeBytes = -1L,
                        isMounted = true,
                        needsSafGrant = false,
                        subtitle = grant.treeUri,
                    )
                call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("mounted", BridgeJson.volume(mountedVol)) }))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun unmountFolder(call: PluginCall) {
        val id = call.getString("id")?.trim().orEmpty()
        if (id.isEmpty()) {
            call.reject("Missing volume id", "INVALID_ARGUMENT")
            return
        }
        pluginScope.launch {
            try {
                container.persistedTreeStore.revoke(id)
                container.volumeProvider.refresh()
                call.resolve()
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun importFilesToDir(call: PluginCall) {
        val destRaw = call.getString("destDir")?.trim().orEmpty()
        val destDir = runCatching { VfsPath.parse(destRaw) }.getOrNull()
        if (destDir == null) {
            call.reject("Invalid destDir", "INVALID_ARGUMENT")
            return
        }
        pendingImportDestDir = destDir
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        try {
            startActivityForResult(call, intent, "onImportFilesResult")
        } catch (e: Exception) {
            pendingImportDestDir = null
            rejectMapped(call, e)
        }
    }

    @ActivityCallback
    private fun onImportFilesResult(call: PluginCall?, result: ActivityResult) {
        val destDir = pendingImportDestDir
        pendingImportDestDir = null
        if (call == null) return
        if (result.resultCode != Activity.RESULT_OK || destDir == null) {
            call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("importedCount", 0) }))
            return
        }
        val uris = ArrayList<Uri>()
        val clip = result.data?.clipData
        if (clip != null) {
            for (i in 0 until clip.itemCount) {
                clip.getItemAt(i)?.uri?.let(uris::add)
            }
        } else {
            result.data?.data?.let(uris::add)
        }
        if (uris.isEmpty()) {
            call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("importedCount", 0) }))
            return
        }
        pluginScope.launch {
            try {
                val appCtx = context.applicationContext
                val title = "Importing ${uris.size} item(s)"
                val opId = container.operationRegistry.enqueue(
                    context = appCtx,
                    kind = OperationKind.COPY,
                    title = title,
                ) { id, sink ->
                    val existing = runCatching {
                        container.fileSystem.list(destDir, includeHidden = true).mapTo(HashSet()) { it.name }
                    }.getOrDefault(HashSet())
                    var imported = 0
                    var bytesCopied = 0L
                    for ((idx, uri) in uris.withIndex()) {
                        if (sink.isCancelled()) break
                        val (rawName, mime) = queryContentUriNameAndMime(uri)
                        val safeName = PathUtils.uniqueName(rawName, existing, isDirectory = false)
                        existing.add(safeName)
                        val target = container.fileSystem.createFile(destDir, safeName, mime)
                        appCtx.contentResolver.openInputStream(uri)?.use { ins ->
                            container.fileSystem.openOutput(target, append = false).useAbortable(
                                shouldAbort = { sink.isCancelled() },
                            ) { out ->
                                val buf = ByteArray(64 * 1024)
                                while (true) {
                                    if (sink.isCancelled()) break
                                    val n = ins.read(buf)
                                    if (n < 0) break
                                    if (n > 0) {
                                        out.write(buf, 0, n)
                                        bytesCopied += n
                                    }
                                }
                                out.flush()
                            }
                        }
                        if (sink.isCancelled()) {
                            runCatching { container.fileSystem.delete(target) }
                            break
                        }
                        imported++
                        sink.onProgress(
                            OperationProgress(
                                id = id,
                                kind = OperationKind.COPY,
                                title = title,
                                currentItem = safeName,
                                processedItems = idx + 1,
                                totalItems = uris.size,
                                processedBytes = bytesCopied,
                                totalBytes = -1L,
                            ),
                        )
                    }
                    container.mediaScanNotifier.rescanFiles(listOf(destDir))
                    container.directoryInvalidations.tryEmit(destDir.serialize())
                    OperationRunOutcome(
                        message = "Imported $imported file(s)",
                        destinationToOpen = destDir,
                        openLabel = AppI18n.current()[Str.OPEN],
                    )
                }
                val ret = JSONObject().apply {
                    put("operationId", opId)
                    put("importedCount", uris.size)
                }
                call.resolve(BridgeJson.toJSObject(ret))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    // =========================================================================
    // Browsing & Windowed Listing / Search (R2-4)
    // =========================================================================

    @PluginMethod
    fun stat(call: PluginCall) {
        val raw = call.getString("path")?.trim().orEmpty()
        val path = runCatching { VfsPath.parse(raw) }.getOrNull()
        if (path == null) {
            call.reject("Invalid path", "INVALID_ARGUMENT")
            return
        }
        if (isBlockedPrivatePath(path, allowExportScratch = true, blockPrivateAncestors = false)) {
            call.reject("Access denied", "PATH_TRAVERSAL")
            return
        }
        pluginScope.launch {
            try {
                val node = container.fileSystem.stat(path)
                val showThumbs = container.settingsRepository.settings.value.showThumbnails
                val ret = JSONObject().apply {
                    put("node", if (node == null) JSONObject.NULL else serializeNode(node, showThumbs))
                }
                call.resolve(BridgeJson.toJSObject(ret))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun listDirectory(call: PluginCall) {
        val raw = call.getString("path")?.trim().orEmpty()
        val path = runCatching { VfsPath.parse(raw) }.getOrNull()
        if (path == null) {
            call.reject("Invalid path", "INVALID_ARGUMENT")
            return
        }
        if (isBlockedPrivatePath(path, allowExportScratch = false, blockPrivateAncestors = false)) {
            call.reject("Access denied", "PATH_TRAVERSAL")
            return
        }
        val includeHidden = call.getBoolean("includeHidden", false) ?: false
        val filterQuery = call.getString("filterQuery")?.trim().orEmpty()
        val limit = (call.getInt("limit") ?: DIRECTORY_SNAPSHOT_DEFAULT_LIMIT)
            .coerceIn(1, DIRECTORY_SNAPSHOT_MAX_LIMIT)
        val offset = (call.getInt("offset") ?: 0).coerceAtLeast(0)
        val requestId = call.getString("requestId")
        val sortObj = call.getObject("sort")
        val defaultSort = container.settingsRepository.settings.value.sort
        val sortSpec = BridgeJson.parseSortSpec(sortObj, defaultSort)

        val job = pluginScope.launch {
            try {
                val settings = container.settingsRepository.settings.value
                val dirNode = runCatching { container.fileSystem.stat(path) }.getOrNull()
                val rawChildren = container.fileSystem.list(path, includeHidden = includeHidden)
                ensureActive()

                val filtered = if (filterQuery.isEmpty()) {
                    rawChildren
                } else {
                    val needle = filterQuery.lowercase(Locale.ROOT)
                    rawChildren.filter { it.name.lowercase(Locale.ROOT).contains(needle) }
                }
                val sorted = sortNodes(filtered, sortSpec)

                val isReadOnly = when (path) {
                    is VfsPath.ICloud -> ICloudFileSystem.isPhotosPath(path) || dirNode?.canWrite == false
                    else -> dirNode?.canWrite == false
                }
                container.currentBrowserDir = path to !isReadOnly

                val volumeRoots = container.volumeProvider.volumes.value.mapNotNull { it.root }
                val hasNomedia = dirNode?.hasNomedia == true ||
                    rawChildren.any { !it.isDirectory && it.name == ".nomedia" }
                val directMediaCount = rawChildren.count { !it.isDirectory && MediaExtensionRegistry.isMedia(it.name, it.resolvedMimeType) }
                val hasSubdirs = rawChildren.any { it.isDirectory && !it.name.startsWith(".") }
                val isMediaRootCandidate = GalleryScopePolicy.isMediaRoot(path, volumeRoots) ||
                    GalleryScopePolicy.isInsideMediaRoot(path, volumeRoots)
                val scopeDecision = GalleryScopePolicy.decide(
                    dir = path,
                    volumeRoots = volumeRoots,
                    autoOpenMediaFolders = settings.galleryAutoOpenMediaFolders,
                    overrides = container.galleryController.folderModePreferences(),
                    hasNomediaInDirOrAncestorToMediaRoot = hasNomedia,
                    mediaCountInSubtree = if (directMediaCount > 0 || (isMediaRootCandidate && hasSubdirs)) 1 else 0,
                )
                val softNotice = if (path is VfsPath.ICloud) {
                    container.icloudFileSystem.softNoticeFor(path)
                } else {
                    null
                }

                val snapshotId = "dir-${UUID.randomUUID()}"
                val cached = CachedDirectorySnapshot(
                    snapshotId = snapshotId,
                    dirPath = path,
                    nodes = sorted,
                    showThumbnails = settings.showThumbnails,
                )
                synchronized(snapshotLock) {
                    dirSnapshots[snapshotId] = cached
                }

                val total = sorted.size
                val safeOffset = offset.coerceAtMost(total)
                val sliceEnd = (safeOffset + limit).coerceAtMost(total)
                val itemsArr = JSONArray()
                for (i in safeOffset until sliceEnd) {
                    itemsArr.put(serializeNode(sorted[i], settings.showThumbnails))
                }

                val ret = JSONObject().apply {
                    if (!requestId.isNullOrBlank()) put("requestId", requestId)
                    put("snapshotId", snapshotId)
                    put("dirNode", if (dirNode == null) JSONObject.NULL else serializeNode(dirNode, showThumbnails = false))
                    put("items", itemsArr)
                    put("offset", safeOffset)
                    put("totalCount", total)
                    put("hasMore", sliceEnd < total)
                    put("isReadOnly", isReadOnly)
                    if (!softNotice.isNullOrBlank()) put("softNotice", softNotice)
                    put("isMediaRootCandidate", isMediaRootCandidate)
                    put("resolvedLens", if (scopeDecision.lens == BrowseLens.GALLERY) "GALLERY" else "FILES")
                }
                call.resolve(BridgeJson.toJSObject(ret))
            } catch (_: CancellationException) {
                call.reject("Directory listing cancelled", "CANCELLED")
            } catch (e: Exception) {
                rejectMapped(call, e)
            } finally {
                if (!requestId.isNullOrBlank()) activeRequests.remove(requestId)
            }
        }
        if (!requestId.isNullOrBlank()) {
            activeRequests.put(requestId, job)?.cancel()
        }
    }

    @PluginMethod
    fun listDirectoryPage(call: PluginCall) {
        val snapshotId = call.getString("snapshotId")?.trim().orEmpty()
        val offset = (call.getInt("offset") ?: 0).coerceAtLeast(0)
        val limit = (call.getInt("limit") ?: DIRECTORY_SNAPSHOT_DEFAULT_LIMIT)
            .coerceIn(1, DIRECTORY_SNAPSHOT_MAX_LIMIT)
        val snap = synchronized(snapshotLock) { dirSnapshots[snapshotId] }
        if (snap == null) {
            call.reject("Directory snapshot expired or not found", "NOT_FOUND")
            return
        }
        pluginScope.launch {
            val total = snap.nodes.size
            val safeOffset = offset.coerceAtMost(total)
            val sliceEnd = (safeOffset + limit).coerceAtMost(total)
            val arr = JSONArray()
            for (i in safeOffset until sliceEnd) {
                arr.put(serializeNode(snap.nodes[i], snap.showThumbnails))
            }
            val ret = JSONObject().apply {
                put("items", arr)
                put("offset", safeOffset)
                put("totalCount", total)
                put("hasMore", sliceEnd < total)
            }
            call.resolve(BridgeJson.toJSObject(ret))
        }
    }

    @PluginMethod
    fun releaseDirectorySnapshot(call: PluginCall) {
        val snapshotId = call.getString("snapshotId")?.trim().orEmpty()
        if (snapshotId.isNotEmpty()) {
            synchronized(snapshotLock) {
                dirSnapshots.remove(snapshotId)
            }
        }
        call.resolve()
    }

    @PluginMethod
    fun getSnapshotPaths(call: PluginCall) {
        val snapshotId = call.getString("snapshotId")?.trim().orEmpty()
        val rangesArr = call.getArray("ranges")
        val snap = synchronized(snapshotLock) { dirSnapshots[snapshotId] }
        if (snap == null) {
            call.reject("Directory snapshot expired or not found", "NOT_FOUND")
            return
        }
        val total = snap.nodes.size
        val paths = LinkedHashSet<String>()
        if (rangesArr != null) {
            for (i in 0 until rangesArr.length()) {
                val r = rangesArr.optJSONObject(i) ?: continue
                val start = r.optInt("start", 0).coerceIn(0, total)
                val end = r.optInt("end", start).coerceIn(start, total)
                for (idx in start until end) {
                    paths.add(snap.nodes[idx].path.serialize())
                }
            }
        }
        val outArr = JSONArray().apply { paths.forEach { put(it) } }
        call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("paths", outArr) }))
    }

    @PluginMethod
    fun getParent(call: PluginCall) {
        val raw = call.getString("path")?.trim().orEmpty()
        val path = runCatching { VfsPath.parse(raw) }.getOrNull()
        if (path == null) {
            call.reject("Invalid path", "INVALID_ARGUMENT")
            return
        }
        pluginScope.launch {
            try {
                val parent = container.fileSystem.parent(path)
                val ret = JSONObject().apply {
                    put("parentPath", parent?.serialize() ?: JSONObject.NULL)
                }
                call.resolve(BridgeJson.toJSObject(ret))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun searchRecursive(call: PluginCall) {
        val rawDir = call.getString("dir")?.trim().orEmpty()
        val dir = runCatching { VfsPath.parse(rawDir) }.getOrNull()
        val query = call.getString("query")?.trim().orEmpty()
        val requestId = call.getString("requestId")?.trim().orEmpty()
        if (dir == null || query.isEmpty() || requestId.isEmpty()) {
            call.reject("Missing dir, query, or requestId", "INVALID_ARGUMENT")
            return
        }
        if (isBlockedPrivatePath(dir)) {
            call.reject("Access denied", "PATH_TRAVERSAL")
            return
        }
        val includeHidden = call.getBoolean("includeHidden", false) ?: false
        val maxDepth = (call.getInt("maxDepth") ?: 10).coerceIn(1, 32)
        val showThumbs = container.settingsRepository.settings.value.showThumbnails

        // Acknowledge start immediately; hits stream via batched `searchHits` + `searchDone`
        call.resolve()

        val job = pluginScope.launch {
            val needle = query.lowercase(Locale.ROOT)
            val pendingBatch = ArrayList<JSONObject>(SEARCH_BATCH_SIZE)
            var lastFlushMs = System.currentTimeMillis()
            var totalHits = 0
            var cancelled = false
            var errorMsg: String? = null

            fun flushBatch() {
                if (pendingBatch.isEmpty()) return
                val arr = JSONArray().apply { pendingBatch.forEach { put(it) } }
                pendingBatch.clear()
                lastFlushMs = System.currentTimeMillis()
                val payload = JSONObject().apply {
                    put("requestId", requestId)
                    put("hits", arr)
                }
                notifyListeners("searchHits", BridgeJson.toJSObject(payload))
            }

            try {
                suspend fun walk(current: VfsPath, relPrefix: String, depth: Int) {
                    ensureActive()
                    if (depth > maxDepth) return
                    val children = runCatching { container.fileSystem.list(current, includeHidden) }
                        .getOrDefault(emptyList())
                    for (child in children) {
                        ensureActive()
                        if (isBlockedPrivatePath(child.path)) continue
                        val rel = if (relPrefix.isEmpty()) child.name else "$relPrefix/${child.name}"
                        if (child.name.lowercase(Locale.ROOT).contains(needle)) {
                            totalHits++
                            pendingBatch.add(
                                JSONObject().apply {
                                    put("relativePath", rel)
                                    put("node", serializeNode(child, showThumbs))
                                },
                            )
                            val now = System.currentTimeMillis()
                            if (pendingBatch.size >= SEARCH_BATCH_SIZE || now - lastFlushMs >= EVENT_THROTTLE_MS) {
                                flushBatch()
                            }
                        }
                        if (child.isDirectory && !child.isSymlink && depth < maxDepth) {
                            walk(child.path, rel, depth + 1)
                        }
                    }
                }
                walk(dir, "", 0)
            } catch (_: CancellationException) {
                cancelled = true
            } catch (e: Exception) {
                errorMsg = e.message ?: "Search failed"
            } finally {
                // Always flush buffered hits BEFORE emitting searchDone (R2-4)
                flushBatch()
                activeRequests.remove(requestId)
                val donePayload = JSONObject().apply {
                    put("requestId", requestId)
                    put("totalHits", totalHits)
                    put("cancelled", cancelled)
                    if (!errorMsg.isNullOrBlank()) put("error", errorMsg)
                }
                notifyListeners("searchDone", BridgeJson.toJSObject(donePayload))
            }
        }
        activeRequests.put(requestId, job)?.cancel()
    }

    @PluginMethod
    fun cancelRequest(call: PluginCall) {
        val requestId = call.getString("requestId")?.trim().orEmpty()
        if (requestId.isNotEmpty()) {
            activeCancelFlags.remove(requestId)?.set(true)
            activeRequests.remove(requestId)?.cancel()
        }
        call.resolve()
    }

    // =========================================================================
    // Core File Operations
    // =========================================================================

    @PluginMethod
    fun createFolder(call: PluginCall) {
        val dir = parsePathOrReject(call, "dir") ?: return
        val name = call.getString("name")?.trim().orEmpty()
        val validation = PathUtils.validateName(name, fatSafe = dir is VfsPath.Saf)
        if (validation is NameValidation.Invalid) {
            call.reject(validation.reason, "INVALID_ARGUMENT")
            return
        }
        pluginScope.launch {
            try {
                val created = container.fileSystem.createDirectory(dir, name)
                container.directoryInvalidations.tryEmit(dir.serialize())
                call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("path", created.serialize()) }))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun createFile(call: PluginCall) {
        val dir = parsePathOrReject(call, "dir") ?: return
        val name = call.getString("name")?.trim().orEmpty()
        val validation = PathUtils.validateName(name, fatSafe = dir is VfsPath.Saf)
        if (validation is NameValidation.Invalid) {
            call.reject(validation.reason, "INVALID_ARGUMENT")
            return
        }
        pluginScope.launch {
            try {
                val mime = PathUtils.guessMimeType(name)
                val created = container.fileSystem.createFile(dir, name, mime)
                container.mediaScanNotifier.rescanFiles(listOf(created))
                container.directoryInvalidations.tryEmit(dir.serialize())
                call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("path", created.serialize()) }))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun rename(call: PluginCall) {
        val path = parsePathOrReject(call, "path") ?: return
        val newName = call.getString("newName")?.trim().orEmpty()
        val validation = PathUtils.validateName(newName, fatSafe = path is VfsPath.Saf)
        if (validation is NameValidation.Invalid) {
            call.reject(validation.reason, "INVALID_ARGUMENT")
            return
        }
        pluginScope.launch {
            try {
                val renamed = container.fileSystem.rename(path, newName)
                container.mediaScanNotifier.rescanFiles(listOf(path, renamed))
                container.galleryController.onMutation(GalleryMutation.Renamed(path, renamed, newName))
                container.directoryInvalidations.tryEmit(container.fileSystem.parent(renamed)?.serialize())
                call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("path", renamed.serialize()) }))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun transfer(call: PluginCall) {
        val items = parsePathListOrReject(call, "items", allowExportScratch = true) ?: return
        val destDir = parsePathOrReject(call, "destDir") ?: return
        val modeRaw = call.getString("mode")?.uppercase(Locale.ROOT) ?: "COPY"
        val mode = if (modeRaw == "MOVE") TransferMode.MOVE else TransferMode.COPY
        if (items.isEmpty()) {
            call.reject("No items provided", "INVALID_ARGUMENT")
            return
        }
        pluginScope.launch {
            try {
                val opId = container.transferOrchestrator.executeTransfer(
                    context = context.applicationContext,
                    items = items,
                    mode = mode,
                    destinationDir = destDir,
                    destinationLabel = destDir.displayName,
                )
                call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("operationId", opId) }))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun exportRemoteDocument(call: PluginCall) {
        val path = parsePathOrReject(call, "path") ?: return
        val gdrivePath = path as? VfsPath.GDrive
        if (gdrivePath == null) {
            call.reject("exportRemoteDocument requires a gdrive:// path", "INVALID_ARGUMENT")
            return
        }
        val formatId = call.getString("formatId")?.trim().orEmpty()
        val destDir = parsePathOrReject(call, "destDir") ?: return
        if (formatId.isEmpty()) {
            call.reject("Missing formatId", "INVALID_ARGUMENT")
            return
        }
        pluginScope.launch {
            try {
                val opId = container.transferOrchestrator.exportRemoteDocument(
                    context = context.applicationContext,
                    path = gdrivePath,
                    formatId = formatId,
                    destinationDir = destDir,
                )
                call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("operationId", opId) }))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun deleteItems(call: PluginCall) {
        val items = parsePathListOrReject(call, "items", allowExportScratch = false) ?: return
        if (items.isEmpty()) {
            call.reject("No items provided", "INVALID_ARGUMENT")
            return
        }
        pluginScope.launch {
            try {
                val opId = container.transferOrchestrator.deleteItems(context.applicationContext, items)
                call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("operationId", opId) }))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun resolveConflict(call: PluginCall) {
        val conflictId = call.getString("conflictId").orEmpty()
        val resRaw = call.getString("resolution")?.uppercase(Locale.ROOT) ?: "SKIP"
        val applyToAll = call.getBoolean("applyToAll", false) ?: false
        val resolution = when (resRaw) {
            "OVERWRITE" -> ConflictResolution.OVERWRITE
            "KEEP_BOTH" -> ConflictResolution.KEEP_BOTH
            else -> ConflictResolution.SKIP
        }
        container.transferOrchestrator.answerConflict(conflictId, resolution, applyToAll)
        call.resolve()
    }

    @PluginMethod
    fun cancelOperation(call: PluginCall) {
        val opId = call.getString("operationId")?.trim().orEmpty()
        if (opId.isNotEmpty()) {
            container.operationRegistry.cancel(opId)
        }
        call.resolve()
    }

    @PluginMethod
    fun retryOperation(call: PluginCall) {
        val opId = call.getString("operationId")?.trim().orEmpty()
        if (opId.isEmpty() || !container.operationRegistry.retry(opId)) {
            call.reject("Operation cannot be retried", "NOT_FOUND")
            return
        }
        call.resolve()
    }

    @PluginMethod
    fun getActiveOperations(call: PluginCall) {
        val combined = container.operationRegistry.active.value +
            container.operationRegistry.recentFailedRetryable.value
        val arr = JSONArray().apply {
            combined.forEach { put(BridgeJson.operationProgress(it)) }
        }
        call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("operations", arr) }))
    }

    // =========================================================================
    // Properties, Checksums, .nomedia
    // =========================================================================

    @PluginMethod
    fun computeFolderStats(call: PluginCall) {
        val path = parsePathOrReject(call, "path") ?: return
        val requestId = call.getString("requestId")?.trim().orEmpty()
        if (requestId.isEmpty()) {
            call.reject("Missing requestId", "INVALID_ARGUMENT")
            return
        }
        call.resolve()

        val job = pluginScope.launch {
            var totalBytes = 0L
            var fileCount = 0
            var dirCount = 0
            var lastEmit = 0L
            var errorMsg: String? = null

            fun emit(done: Boolean) {
                val payload = JSONObject().apply {
                    put("requestId", requestId)
                    put("totalBytes", totalBytes)
                    put("fileCount", fileCount)
                    put("dirCount", dirCount)
                    put("done", done)
                    if (!errorMsg.isNullOrBlank()) put("error", errorMsg)
                }
                notifyListeners("folderStatsProgress", BridgeJson.toJSObject(payload))
            }

            try {
                suspend fun walk(cur: VfsPath) {
                    ensureActive()
                    val children = container.fileSystem.list(cur, includeHidden = true)
                    for (child in children) {
                        ensureActive()
                        if (child.isDirectory) {
                            dirCount++
                            if (!child.isSymlink) walk(child.path)
                        } else {
                            fileCount++
                            if (child.size > 0L) totalBytes += child.size
                        }
                        val now = System.currentTimeMillis()
                        if (now - lastEmit >= EVENT_THROTTLE_MS) {
                            lastEmit = now
                            emit(done = false)
                        }
                    }
                }
                val rootNode = container.fileSystem.stat(path)
                if (rootNode?.isDirectory == true) {
                    walk(path)
                } else if (rootNode != null) {
                    fileCount = 1
                    totalBytes = rootNode.size.coerceAtLeast(0L)
                }
            } catch (_: CancellationException) {
                errorMsg = "Cancelled"
            } catch (e: Exception) {
                errorMsg = e.message ?: "Failed to compute folder stats"
            } finally {
                activeRequests.remove(requestId)
                emit(done = true)
            }
        }
        activeRequests.put(requestId, job)?.cancel()
    }

    @PluginMethod
    fun computeChecksum(call: PluginCall) {
        val path = parsePathOrReject(call, "path") ?: return
        val algorithm = call.getString("algorithm")?.uppercase(Locale.ROOT) ?: "SHA-256"
        if (algorithm != "MD5" && algorithm != "SHA-256") {
            call.reject("Unsupported algorithm: $algorithm", "INVALID_ARGUMENT")
            return
        }
        val requestId = call.getString("requestId")?.trim().orEmpty()
        if (requestId.isEmpty()) {
            call.reject("Missing requestId", "INVALID_ARGUMENT")
            return
        }
        val cancelFlag = AtomicBoolean(false)
        activeCancelFlags.put(requestId, cancelFlag)?.set(true)
        val job = pluginScope.launch {
            var lastEmit = 0L
            val sink = object : ProgressSink {
                override fun onProgress(p: OperationProgress) {
                    val now = System.currentTimeMillis()
                    if (now - lastEmit < EVENT_THROTTLE_MS && p.processedBytes < p.totalBytes) return
                    lastEmit = now
                    val payload = JSONObject().apply {
                        put("requestId", requestId)
                        put("processedBytes", p.processedBytes)
                        put("totalBytes", p.totalBytes)
                    }
                    notifyListeners("checksumProgress", BridgeJson.toJSObject(payload))
                }

                override fun isCancelled(): Boolean = cancelFlag.get()
            }
            try {
                val hash = container.checksumCalculator.digest(path, algorithm, sink)
                call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("hash", hash) }))
            } catch (_: CancellationException) {
                call.reject("Checksum cancelled", "CANCELLED")
            } catch (e: Exception) {
                if (cancelFlag.get()) {
                    call.reject("Checksum cancelled", "CANCELLED")
                } else {
                    rejectMapped(call, e)
                }
            } finally {
                activeCancelFlags.remove(requestId, cancelFlag)
                activeRequests.remove(requestId)
            }
        }
        // P1-27: onCancelling = true ensures cancelFlag flips IMMEDIATELY when cancelRequest() fires
        @OptIn(kotlinx.coroutines.InternalCoroutinesApi::class)
        job.invokeOnCompletion(onCancelling = true) { cause ->
            if (cause != null) cancelFlag.set(true)
        }
        activeRequests.put(requestId, job)?.cancel()
    }

    @PluginMethod
    fun toggleNomedia(call: PluginCall) {
        val dir = parsePathOrReject(call, "dir") ?: return
        val hidden = call.getBoolean("hidden", true) ?: true
        pluginScope.launch {
            try {
                val hasNomedia = container.nomediaManager.set(dir, hidden)
                container.directoryInvalidations.tryEmit(dir.serialize())
                call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("hasNomedia", hasNomedia) }))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun scanNomedia(call: PluginCall) {
        val rootRaw = call.getString("rootPath")?.trim()
        val rootPath = if (!rootRaw.isNullOrEmpty()) {
            runCatching { VfsPath.parse(rootRaw) }.getOrNull()
        } else {
            VfsPath.Local(Environment.getExternalStorageDirectory()?.absolutePath ?: "/storage/emulated/0")
        }
        val requestId = call.getString("requestId")?.trim().orEmpty()
        if (rootPath == null || requestId.isEmpty()) {
            call.reject("Invalid rootPath or missing requestId", "INVALID_ARGUMENT")
            return
        }
        val job = pluginScope.launch {
            val found = ArrayList<String>()
            var scannedDirs = 0
            var lastEmit = 0L
            try {
                suspend fun walk(dir: VfsPath, depth: Int) {
                    ensureActive()
                    if (depth > 8) return
                    scannedDirs++
                    val children = runCatching { container.fileSystem.list(dir, includeHidden = true) }
                        .getOrDefault(emptyList())
                    if (children.any { !it.isDirectory && it.name == ".nomedia" }) {
                        found.add(dir.serialize())
                    }
                    val now = System.currentTimeMillis()
                    if (now - lastEmit >= EVENT_THROTTLE_MS) {
                        lastEmit = now
                        val prog = JSONObject().apply {
                            put("requestId", requestId)
                            put("scannedDirs", scannedDirs)
                            put("foundCount", found.size)
                        }
                        notifyListeners("nomediaScanProgress", BridgeJson.toJSObject(prog))
                    }
                    for (child in children) {
                        if (child.isDirectory && !child.isSymlink) {
                            walk(child.path, depth + 1)
                        }
                    }
                }
                walk(rootPath, 0)
                val finalProg = JSONObject().apply {
                    put("requestId", requestId)
                    put("scannedDirs", scannedDirs)
                    put("foundCount", found.size)
                }
                notifyListeners("nomediaScanProgress", BridgeJson.toJSObject(finalProg))
                call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("folders", JSONArray(found)) }))
            } catch (_: CancellationException) {
                call.reject("Scan cancelled", "CANCELLED")
            } catch (e: Exception) {
                rejectMapped(call, e)
            } finally {
                activeRequests.remove(requestId)
            }
        }
        activeRequests.put(requestId, job)?.cancel()
    }

    // =========================================================================
    // Text Editor Codec
    // =========================================================================

    @PluginMethod
    fun readTextFile(call: PluginCall) {
        val path = parsePathOrReject(call, "path") ?: return
        val overrideCharsetName = call.getString("overrideCharset")?.trim()?.takeIf { it.isNotEmpty() }
        val overrideCharset = overrideCharsetName?.let {
            runCatching { Charset.forName(it) }.getOrNull() ?: run {
                call.reject("Unsupported charset: $it", "INVALID_ARGUMENT")
                return
            }
        }
        val maxInline = (call.getInt("maxInlineBytes") ?: DEFAULT_MAX_INLINE_TEXT_BYTES)
            .coerceIn(64 * 1024, HARD_TEXT_CEILING_BYTES)

        pluginScope.launch {
            try {
                val stat = container.fileSystem.stat(path)
                if (stat == null) {
                    call.reject("File not found", "NOT_FOUND")
                    return@launch
                }
                val sizeBytes = stat.size.coerceAtLeast(0L)
                val hardViewerOnly = sizeBytes > HARD_TEXT_CEILING_BYTES
                val canWrite = stat.canWrite && !hardViewerOnly &&
                    !(path is VfsPath.ICloud && ICloudFileSystem.isPhotosPath(path))

                if (sizeBytes <= maxInline) {
                    val decoded = TextFileCodec.readFile(
                        fs = container.fileSystem,
                        path = path,
                        overrideCharset = overrideCharset,
                        maxBytes = HARD_TEXT_CEILING_BYTES,
                    )
                    val ret = JSONObject().apply {
                        put("text", decoded.text)
                        put("charset", decoded.charset.name())
                        put("bom", decoded.bom.name)
                        put("eol", if (decoded.eol == LineEnding.CRLF) "CRLF" else "LF")
                        put("sizeBytes", sizeBytes)
                        put("canWrite", canWrite)
                        put("hardViewerOnly", hardViewerOnly)
                        put("truncated", false)
                    }
                    call.resolve(BridgeJson.toJSObject(ret))
                } else {
                    // Stream > 2 MiB text over /_minifile_stream_/text/<token>
                    val probeHead = container.fileSystem.openInput(path).use { ins ->
                        val buf = ByteArray(64 * 1024)
                        val n = ins.read(buf)
                        if (n > 0) buf.copyOf(n) else ByteArray(0)
                    }
                    val detected = TextFileCodec.detect(probeHead)
                    val charset = overrideCharset ?: detected.charset
                    val bom = if (overrideCharset == null || overrideCharset == detected.charset) {
                        detected.bom
                    } else {
                        BomKind.NONE
                    }
                    val token = container.streamToken.seal(StreamTokenKind.TEXT, path.serialize(), stat.lastModified)
                    val url = "/_minifile_stream_/text/$token?charset=${Uri.encode(charset.name())}"
                    val ret = JSONObject().apply {
                        put("streamUrl", url)
                        put("charset", charset.name())
                        put("bom", bom.name)
                        put("eol", if (detected.eol == LineEnding.CRLF) "CRLF" else "LF")
                        put("sizeBytes", sizeBytes)
                        put("canWrite", canWrite)
                        put("hardViewerOnly", hardViewerOnly)
                        put("truncated", sizeBytes > HARD_TEXT_CEILING_BYTES)
                    }
                    call.resolve(BridgeJson.toJSObject(ret))
                }
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun saveTextFile(call: PluginCall) {
        val path = parsePathOrReject(call, "path") ?: return
        val text = call.getString("text") ?: ""
        val charset = parseCharset(call.getString("charset"))
        val eol = parseLineEnding(call.getString("eol"))
        val bom = parseBom(call.getString("bom"))

        pluginScope.launch {
            try {
                TextFileCodec.saveFile(container.fileSystem, path, text, charset, eol, bom)
                val sizeBytes = runCatching { container.fileSystem.stat(path)?.size }.getOrNull()
                    ?: TextFileCodec.encode(text, charset, eol, bom).size.toLong()
                container.directoryInvalidations.tryEmit(container.fileSystem.parent(path)?.serialize())
                call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("sizeBytes", sizeBytes) }))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun saveTextFileAs(call: PluginCall) {
        val destDir = parsePathOrReject(call, "destDir") ?: return
        val fileName = call.getString("fileName")?.trim().orEmpty()
        val validation = PathUtils.validateName(fileName, fatSafe = destDir is VfsPath.Saf)
        if (validation is NameValidation.Invalid) {
            call.reject(validation.reason, "INVALID_ARGUMENT")
            return
        }
        val text = call.getString("text") ?: ""
        val charset = parseCharset(call.getString("charset"))
        val eol = parseLineEnding(call.getString("eol"))
        val bom = parseBom(call.getString("bom"))

        pluginScope.launch {
            try {
                val target = container.fileSystem.createFile(destDir, fileName, PathUtils.guessMimeType(fileName))
                TextFileCodec.saveFile(container.fileSystem, target, text, charset, eol, bom)
                val sizeBytes = runCatching { container.fileSystem.stat(target)?.size }.getOrNull()
                    ?: TextFileCodec.encode(text, charset, eol, bom).size.toLong()
                container.directoryInvalidations.tryEmit(destDir.serialize())
                val ret = JSONObject().apply {
                    put("path", target.serialize())
                    put("sizeBytes", sizeBytes)
                }
                call.resolve(BridgeJson.toJSObject(ret))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    // =========================================================================
    // ZIP Archive
    // =========================================================================

    @PluginMethod
    fun listZipEntries(call: PluginCall) {
        val path = parsePathOrReject(call, "path") ?: return
        pluginScope.launch {
            try {
                val entries = when (ArchiveFormat.sniff(container.fileSystem, path)) {
                    ArchiveFormat.RAR -> container.rarArchiver.listEntries(path)
                    else -> container.zipArchiver.listEntries(path)
                }
                val arr = JSONArray()
                var unsafeCount = 0
                var totalUncompressed = 0L
                for (e in entries) {
                    if (e.isSymlink || ZipArchiver.sanitizeEntrySegments(e.name) == null) unsafeCount++
                    if (e.size > 0L) totalUncompressed += e.size
                    arr.put(BridgeJson.zipEntry(e))
                }
                val exceedsBomb = totalUncompressed > 2L * 1024L * 1024L * 1024L ||
                    entries.size > 200_000
                val ret = JSONObject().apply {
                    put("entries", arr)
                    put("unsafeCount", unsafeCount)
                    put("exceedsBombThreshold", exceedsBomb)
                }
                call.resolve(BridgeJson.toJSObject(ret))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun compressToZip(call: PluginCall) {
        val items = parsePathListOrReject(call, "items", allowExportScratch = false) ?: return
        val destDir = parsePathOrReject(call, "destDir") ?: return
        val archiveName = call.getString("archiveName")?.trim().orEmpty()
        if (items.isEmpty() || archiveName.isEmpty()) {
            call.reject("Missing items or archiveName", "INVALID_ARGUMENT")
            return
        }
        val level = when (call.getString("level")?.uppercase(Locale.ROOT)) {
            "STORE" -> Deflater.NO_COMPRESSION
            "FAST" -> Deflater.BEST_SPEED
            "BEST" -> Deflater.BEST_COMPRESSION
            else -> Deflater.DEFAULT_COMPRESSION
        }
        pluginScope.launch {
            try {
                val opId = container.transferOrchestrator.compressItemsToZip(
                    context = context.applicationContext,
                    items = items,
                    destinationDir = destDir,
                    archiveName = archiveName,
                    compressionLevel = level,
                )
                call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("operationId", opId) }))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun extractZip(call: PluginCall) {
        val zipPath = parsePathOrReject(call, "zipPath") ?: return
        val destDir = parsePathOrReject(call, "destDir") ?: return
        val subfolderName = call.getString("subfolderName")?.trim()?.takeIf { it.isNotEmpty() }
        val overwrite = call.getBoolean("overwrite", false) ?: false
        val overrideBombGuard = call.getBoolean("overrideBombGuard", false) ?: false
        val selectedArr = call.getArray("selectedEntries")
        val selectedEntries: Set<String>? = if (selectedArr != null && selectedArr.length() > 0) {
            LinkedHashSet<String>().apply {
                for (i in 0 until selectedArr.length()) {
                    selectedArr.optString(i).takeIf { it.isNotEmpty() }?.let(::add)
                }
            }
        } else {
            null
        }
        pluginScope.launch {
            try {
                val opId = container.transferOrchestrator.extractArchive(
                    context = context.applicationContext,
                    zipPath = zipPath,
                    destinationDir = destDir,
                    createSubfolderName = subfolderName,
                    selectedEntries = selectedEntries,
                    overwrite = overwrite,
                    allowBombOverride = overrideBombGuard,
                )
                call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("operationId", opId) }))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    // =========================================================================
    // PDF Native Render Sessions
    // =========================================================================

    @PluginMethod
    fun pdfOpen(call: PluginCall) {
        val path = parsePathOrReject(call, "path") ?: return
        pluginScope.launch {
            try {
                val opened = when (path) {
                    is VfsPath.Local -> {
                        val file = File(path.normalized)
                        if (!file.isFile || !file.canRead()) {
                            call.reject("PDF file not found", "NOT_FOUND")
                            return@launch
                        }
                        container.pdfSessionRegistry.openLocal(file)
                    }
                    is VfsPath.Saf -> {
                        val uri = container.safFileSystem.buildDocumentUri(path)
                        val pfd = context.contentResolver.openFileDescriptor(uri, "r")
                            ?: throw IOException("Cannot open SAF PDF")
                        container.pdfSessionRegistry.openPfd(pfd)
                    }
                    else -> {
                        val tmp = container.pdfSessionRegistry.createTempPdfFile()
                        try {
                            container.fileSystem.openInput(path).use { ins ->
                                FileOutputStream(tmp).use { out -> ins.copyTo(out, 64 * 1024) }
                            }
                            container.pdfSessionRegistry.openLocal(tmp, tempFile = tmp)
                        } catch (t: Throwable) {
                            tmp.delete()
                            throw t
                        }
                    }
                }
                val pagesArr = JSONArray().apply {
                    for (p in opened.pages) {
                        put(
                            JSONObject().apply {
                                put("index", p.index)
                                put("widthPt", p.widthPt)
                                put("heightPt", p.heightPt)
                            },
                        )
                    }
                }
                val lastPage = container.keyValueStore.getInt(KEY_PDF_LAST_PAGE_PREFIX + path.serialize(), -1)
                val ret = JSONObject().apply {
                    put("sessionId", opened.sessionId)
                    put("pageCount", opened.pageCount)
                    put("pages", pagesArr)
                    if (lastPage in 0 until opened.pageCount) {
                        put("lastReadPage", lastPage)
                    }
                }
                call.resolve(BridgeJson.toJSObject(ret))
            } catch (sec: SecurityException) {
                call.reject(sec.message ?: "PDF is password-protected", "PDF_PROTECTED")
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun pdfSaveLastPage(call: PluginCall) {
        val raw = call.getString("path")?.trim().orEmpty()
        val page = call.getInt("page") ?: 0
        if (raw.isNotEmpty() && page >= 0) {
            container.keyValueStore.putInt(KEY_PDF_LAST_PAGE_PREFIX + raw, page)
        }
        call.resolve()
    }

    @PluginMethod
    fun pdfSearch(call: PluginCall) {
        // Android's PdfRenderer does not expose text extraction; return empty matches cleanly
        call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("matches", JSONArray()) }))
    }

    @PluginMethod
    fun pdfClose(call: PluginCall) {
        val sessionId = call.getString("sessionId")?.trim().orEmpty()
        if (sessionId.isNotEmpty()) {
            container.pdfSessionRegistry.close(sessionId)
        }
        call.resolve()
    }

    @PluginMethod
    fun presentNativePdfViewer(call: PluginCall) {
        call.reject("Native PDF viewer handoff is iOS-only", "UNIMPLEMENTED")
    }

    // =========================================================================
    // Streaming & Native Open / Share / Video Fallback (R2-1, R2-3)
    // =========================================================================

    @PluginMethod
    fun createStreamUrl(call: PluginCall) {
        val path = parsePathOrReject(call, "path", allowExportScratch = true) ?: return
        val kindRaw = call.getString("kind")?.lowercase(Locale.ROOT) ?: "media"
        val kind = when (kindRaw) {
            "image" -> StreamTokenKind.IMAGE
            "media" -> StreamTokenKind.MEDIA
            "thumb" -> StreamTokenKind.THUMB
            "text" -> StreamTokenKind.TEXT
            else -> {
                call.reject("Invalid stream kind: $kindRaw", "INVALID_ARGUMENT")
                return
            }
        }
        pluginScope.launch {
            try {
                val stat = container.fileSystem.stat(path)
                val mtime = stat?.lastModified ?: 0L
                val sizeBytes = stat?.size?.coerceAtLeast(0L) ?: 0L
                val mime = stat?.resolvedMimeType ?: PathUtils.guessMimeType(path.displayName)
                val token = container.streamToken.seal(kind, path.serialize(), mtime)
                val url = "/_minifile_stream_/${kind.wireName}/$token"
                val ret = JSONObject().apply {
                    put("token", token)
                    put("url", url)
                    put("mimeType", mime)
                    put("sizeBytes", sizeBytes)
                }
                call.resolve(BridgeJson.toJSObject(ret))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun presentNativeVideoPlayer(call: PluginCall) {
        val path = parsePathOrReject(call, "path") ?: return
        val act = activity
        if (act == null) {
            call.reject("No foreground activity", "UNAVAILABLE")
            return
        }
        val intent = MiniFileNativeVideoActivity.createIntent(act, path.serialize())
        act.runOnUiThread {
            try {
                act.startActivity(intent)
                call.resolve()
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun openExternally(call: PluginCall) {
        val path = parsePathOrReject(call, "path", allowExportScratch = true) ?: return
        val chooser = call.getBoolean("chooser", false) ?: false
        val act = activity
        if (act == null) {
            call.reject("No foreground activity", "UNAVAILABLE")
            return
        }
        pluginScope.launch {
            try {
                val (uri, mime) = resolveShareableUriAndMime(path)
                val baseIntent = Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(uri, mime)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
                val finalIntent = if (chooser) Intent.createChooser(baseIntent, path.displayName) else baseIntent
                withContext(Dispatchers.Main) {
                    act.startActivity(finalIntent)
                }
                call.resolve()
            } catch (_: ActivityNotFoundException) {
                call.reject("No app found to open this file", "UNAVAILABLE")
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun shareItems(call: PluginCall) {
        val paths = parsePathListOrReject(call, "paths", allowExportScratch = true) ?: return
        if (paths.isEmpty()) {
            call.reject("No paths to share", "INVALID_ARGUMENT")
            return
        }
        val act = activity
        if (act == null) {
            call.reject("No foreground activity", "UNAVAILABLE")
            return
        }
        pluginScope.launch {
            try {
                val resolved = paths.map { resolveShareableUriAndMime(it) }
                val uris = ArrayList<Uri>(resolved.map { it.first })
                val intent = if (uris.size == 1) {
                    Intent(Intent.ACTION_SEND).apply {
                        type = resolved[0].second
                        putExtra(Intent.EXTRA_STREAM, uris[0])
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    }
                } else {
                    val allImage = resolved.all { it.second.startsWith("image/") }
                    val allVideo = resolved.all { it.second.startsWith("video/") }
                    Intent(Intent.ACTION_SEND_MULTIPLE).apply {
                        type = when {
                            allImage -> "image/*"
                            allVideo -> "video/*"
                            else -> "*/*"
                        }
                        putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris)
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    }
                }
                withContext(Dispatchers.Main) {
                    act.startActivity(Intent.createChooser(intent, AppI18n.current()[Str.SHARE]))
                }
                call.resolve()
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun installApk(call: PluginCall) {
        val path = parsePathOrReject(call, "path") ?: return
        val act = activity
        if (act == null) {
            call.reject("No foreground activity", "UNAVAILABLE")
            return
        }
        pluginScope.launch {
            try {
                val localApk = when (path) {
                    is VfsPath.Local -> File(path.normalized)
                    else -> {
                        val dir = File(context.cacheDir, "apk_install_tmp").apply { mkdirs() }
                        val tmp = File(dir, "install_${System.nanoTime()}.apk")
                        container.fileSystem.openInput(path).use { ins ->
                            FileOutputStream(tmp).use { out -> ins.copyTo(out, 64 * 1024) }
                        }
                        tmp
                    }
                }
                if (!localApk.isFile) {
                    call.reject("APK file not found", "NOT_FOUND")
                    return@launch
                }
                withContext(Dispatchers.Main) {
                    if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.O &&
                        !act.packageManager.canRequestPackageInstalls()
                    ) {
                        val settingsIntent = Intent(
                            android.provider.Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                            Uri.parse("package:${act.packageName}"),
                        )
                        act.startActivity(settingsIntent)
                    } else {
                        val contentUri = FileProvider.getUriForFile(
                            act,
                            "${act.packageName}.fileprovider",
                            localApk,
                        )
                        val installIntent = Intent(Intent.ACTION_VIEW).apply {
                            setDataAndType(contentUri, "application/vnd.android.package-archive")
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        act.startActivity(installIntent)
                    }
                }
                call.resolve()
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    // =========================================================================
    // Favorites
    // =========================================================================

    @PluginMethod
    fun listFavorites(call: PluginCall) {
        val arr = JSONArray().apply {
            container.favoritesRepository.favorites.value.forEach { put(BridgeJson.favorite(it)) }
        }
        call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("favorites", arr) }))
    }

    @PluginMethod
    fun addFavorite(call: PluginCall) {
        val path = parsePathOrReject(call, "path") ?: return
        val name = call.getString("name")?.trim().orEmpty()
        val isDirectory = call.getBoolean("isDirectory", true) ?: true
        pluginScope.launch {
            try {
                val fav = container.favoritesRepository.add(name = name, path = path, isDirectory = isDirectory)
                call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("favorite", BridgeJson.favorite(fav)) }))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun removeFavorite(call: PluginCall) {
        val id = call.getString("id")?.trim().orEmpty()
        if (id.isEmpty()) {
            call.reject("Missing favorite id", "INVALID_ARGUMENT")
            return
        }
        pluginScope.launch {
            try {
                container.favoritesRepository.remove(id)
                call.resolve()
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun renameFavorite(call: PluginCall) {
        val id = call.getString("id")?.trim().orEmpty()
        val name = call.getString("name")?.trim().orEmpty()
        if (id.isEmpty() || name.isEmpty()) {
            call.reject("Missing id or name", "INVALID_ARGUMENT")
            return
        }
        pluginScope.launch {
            try {
                container.favoritesRepository.rename(id, name)
                call.resolve()
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun reorderFavorites(call: PluginCall) {
        val arr = call.getArray("ids")
        val ids = ArrayList<String>()
        if (arr != null) {
            for (i in 0 until arr.length()) {
                arr.optString(i).takeIf { it.isNotEmpty() }?.let(ids::add)
            }
        }
        pluginScope.launch {
            try {
                container.favoritesRepository.reorder(ids)
                call.resolve()
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun touchFavorite(call: PluginCall) {
        val id = call.getString("id")?.trim().orEmpty()
        pluginScope.launch {
            try {
                if (id.isNotEmpty()) container.favoritesRepository.touch(id)
                call.resolve()
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun restoreDefaultFavorites(call: PluginCall) {
        pluginScope.launch {
            try {
                val list = container.favoritesRepository.restoreDefaults()
                val arr = JSONArray().apply { list.forEach { put(BridgeJson.favorite(it)) } }
                call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("favorites", arr) }))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun exportFavoritesJson(call: PluginCall) {
        pluginScope.launch {
            try {
                val json = container.favoritesRepository.exportJson()
                call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("json", json) }))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun importFavoritesJson(call: PluginCall) {
        val json = call.getString("json").orEmpty()
        val merge = call.getBoolean("merge", true) ?: true
        pluginScope.launch {
            try {
                container.favoritesRepository.importJson(json, merge)
                val arr = JSONArray().apply {
                    container.favoritesRepository.favorites.value.forEach { put(BridgeJson.favorite(it)) }
                }
                call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("favorites", arr) }))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    // =========================================================================
    // Remote Servers (FTP, Google Drive, iCloud)
    // =========================================================================

    @PluginMethod
    fun listServers(call: PluginCall) {
        val servers = JSONArray().apply {
            container.ftpServersRepository.servers.value.forEach { put(BridgeJson.ftpServerBookmark(it)) }
            container.gdriveServersRepository.servers.value.forEach { put(BridgeJson.gdriveServerBookmark(it)) }
            container.icloudServersRepository.servers.value.forEach { put(BridgeJson.icloudServerBookmark(it)) }
        }
        val settings = container.settingsRepository.settings.value
        val defaultClientId = settings.gdriveLastClientId.ifBlank { BuildConfig.GDRIVE_DEFAULT_CLIENT_ID }
        val ret = JSONObject().apply {
            put("servers", servers)
            put("hasGoogleAccountAuth", AndroidAccountTokenProvider.hasGoogleAccountAuthenticator(context))
            put("defaultGDriveClientId", defaultClientId)
            put("hasDefaultGDriveClientSecret", settings.gdriveLastClientSecret.isNotBlank())
        }
        call.resolve(BridgeJson.toJSObject(ret))
    }

    @PluginMethod
    fun testFtpConnection(call: PluginCall) {
        val host = call.getString("host")?.trim().orEmpty()
        val port = (call.getInt("port") ?: 21).coerceIn(1, 65535)
        val anonymous = call.getBoolean("anonymous", true) ?: true
        val username = call.getString("username")?.trim().orEmpty()
        val rawPassword = call.getString("password")
        val initialPath = call.getString("initialPath")?.trim().orEmpty().ifEmpty { "/" }
        val useUTF8 = call.getBoolean("useUTF8", true) ?: true
        val existingId = call.getString("existingId")?.trim()?.takeIf { it.isNotEmpty() }

        if (host.isEmpty()) {
            call.reject("Missing FTP host", "INVALID_ARGUMENT")
            return
        }
        pluginScope.launch {
            val effectivePassword = if (!rawPassword.isNullOrEmpty()) {
                rawPassword
            } else if (existingId != null) {
                container.ftpServersRepository.findById(existingId)?.password.orEmpty()
            } else {
                ""
            }
            val probeBookmark = FtpServerBookmark(
                id = existingId ?: "probe-${System.nanoTime()}",
                name = host,
                host = host,
                port = port,
                anonymous = anonymous,
                username = if (anonymous) "anonymous" else username,
                password = if (anonymous) "" else effectivePassword,
                initialPath = initialPath,
                useUTF8 = useUTF8,
            )
            val result = container.ftpClientFileSystem.testConnection(probeBookmark)
            val ret = JSONObject().apply {
                result.fold(
                    onSuccess = { banner ->
                        put("ok", true)
                        if (banner.isNotBlank()) put("welcomeBanner", banner)
                    },
                    onFailure = { err ->
                        put("ok", false)
                        put("error", err.message ?: "FTP connection failed")
                    },
                )
            }
            call.resolve(BridgeJson.toJSObject(ret))
        }
    }

    @PluginMethod
    fun saveFtpServer(call: PluginCall) {
        val existingId = call.getString("id")?.trim()?.takeIf { it.isNotEmpty() }
        val host = call.getString("host")?.trim().orEmpty()
        val port = (call.getInt("port") ?: 21).coerceIn(1, 65535)
        val anonymous = call.getBoolean("anonymous", true) ?: true
        val username = call.getString("username")?.trim().orEmpty()
        val rawPassword = call.getString("password")
        val initialPath = call.getString("initialPath")?.trim().orEmpty().ifEmpty { "/" }
        val useUTF8 = call.getBoolean("useUTF8", true) ?: true
        val name = call.getString("name")?.trim().orEmpty().ifEmpty { host }

        if (host.isEmpty()) {
            call.reject("Missing FTP host", "INVALID_ARGUMENT")
            return
        }
        pluginScope.launch {
            try {
                val prior = existingId?.let { container.ftpServersRepository.findById(it) }
                val effectivePassword = when {
                    anonymous -> ""
                    rawPassword != null -> rawPassword
                    prior != null -> prior.password
                    else -> ""
                }
                val bookmark = FtpServerBookmark(
                    id = prior?.id ?: existingId ?: UUID.randomUUID().toString(),
                    name = name,
                    host = host,
                    port = port,
                    anonymous = anonymous,
                    username = if (anonymous) "anonymous" else username,
                    password = effectivePassword,
                    initialPath = PathUtils.normalizePosixPath(initialPath),
                    useUTF8 = useUTF8,
                    createdAt = prior?.createdAt ?: System.currentTimeMillis(),
                )
                val saved = if (prior != null) {
                    container.ftpServersRepository.update(bookmark)
                    bookmark
                } else {
                    container.ftpServersRepository.add(
                        name = bookmark.name,
                        host = bookmark.host,
                        port = bookmark.port,
                        anonymous = bookmark.anonymous,
                        username = bookmark.username,
                        password = bookmark.password,
                        initialPath = bookmark.initialPath,
                        useUTF8 = bookmark.useUTF8,
                    )
                }
                call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("server", BridgeJson.ftpServerBookmark(saved)) }))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun removeServer(call: PluginCall) {
        val kind = call.getString("kind")?.lowercase(Locale.ROOT) ?: ""
        val id = call.getString("id")?.trim().orEmpty()
        if (id.isEmpty()) {
            call.reject("Missing server id", "INVALID_ARGUMENT")
            return
        }
        pluginScope.launch {
            try {
                when (kind) {
                    "ftp" -> {
                        container.ftpServersRepository.remove(id)
                    }
                    "gdrive" -> {
                        container.gdriveServersRepository.remove(id)
                        container.googleDriveFileSystem.invalidateServer(id)
                    }
                    "icloud" -> {
                        container.icloudServersRepository.remove(id)
                        container.icloudSecretStore.delete(id)
                        container.icloudFileSystem.invalidateServer(id)
                    }
                    else -> {
                        call.reject("Invalid server kind: $kind", "INVALID_ARGUMENT")
                        return@launch
                    }
                }
                call.resolve()
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun updateGDriveMetadata(call: PluginCall) {
        val id = call.getString("id")?.trim().orEmpty()
        val name = call.getString("name")?.trim().orEmpty()
        val initialPath = call.getString("initialPath")?.trim().orEmpty().ifEmpty { "/" }
        pluginScope.launch {
            val existing = container.gdriveServersRepository.findById(id)
            if (existing == null) {
                call.reject("Google Drive server not found", "NOT_FOUND")
                return@launch
            }
            val updated = existing.copy(
                name = name.ifEmpty { existing.name },
                initialPath = PathUtils.normalizePosixPath(initialPath),
            )
            container.gdriveServersRepository.update(updated)
            call.resolve()
        }
    }

    @PluginMethod
    fun getGDriveSignInState(call: PluginCall) {
        val state = container.gdriveSignInController.state.value
        call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("state", BridgeJson.gdriveSignInState(state)) }))
    }

    @PluginMethod
    fun gdriveSignInSystemAccount(call: PluginCall) {
        val displayName = call.getString("displayName")?.trim().orEmpty()
        val initialPath = call.getString("initialPath")?.trim().orEmpty().ifEmpty { "/" }
        val existingId = call.getString("existingId")?.trim()?.takeIf { it.isNotEmpty() }
        if (!AndroidAccountTokenProvider.hasGoogleAccountAuthenticator(context)) {
            call.reject(AndroidAccountTokenProvider.UNAVAILABLE_MESSAGE, "UNAVAILABLE")
            return
        }
        pendingGDriveAccountArgs = PendingGDriveAccountArgs(displayName, initialPath, existingId)
        try {
            startActivityForResult(call, AndroidAccountTokenProvider.newChooseGoogleAccountIntent(), "onGoogleAccountPicked")
        } catch (e: Exception) {
            pendingGDriveAccountArgs = null
            rejectMapped(call, e)
        }
    }

    @ActivityCallback
    private fun onGoogleAccountPicked(call: PluginCall?, result: ActivityResult) {
        val args = pendingGDriveAccountArgs
        pendingGDriveAccountArgs = null
        if (call == null) return
        val accountName = if (result.resultCode == Activity.RESULT_OK) {
            result.data?.getStringExtra(AccountManager.KEY_ACCOUNT_NAME)
        } else {
            null
        }
        if (accountName.isNullOrBlank() || args == null) {
            call.reject("Google account selection cancelled", "CANCELLED")
            return
        }
        val act = activity
        if (act == null) {
            call.reject("No foreground activity", "UNAVAILABLE")
            return
        }
        pluginScope.launch {
            val existing = args.existingId?.let { container.gdriveServersRepository.findById(it) }
            container.gdriveSignInController.completeSystemAccountSignIn(
                scope = pluginScope,
                activity = act,
                accountName = accountName,
                displayName = args.displayName,
                initialPath = args.initialPath,
                existingBookmark = existing,
            )
            awaitGDriveSignInTerminal(call)
        }
    }

    @PluginMethod
    fun gdriveStartBrowserSignIn(call: PluginCall) {
        val settings = container.settingsRepository.settings.value
        val clientId = call.getString("clientId")?.trim()?.takeIf { it.isNotEmpty() }
            ?: settings.gdriveLastClientId
        val clientSecret = call.getString("clientSecret")?.trim()?.takeIf { it.isNotEmpty() }
            ?: settings.gdriveLastClientSecret
        val displayName = call.getString("displayName")?.trim().orEmpty()
        val initialPath = call.getString("initialPath")?.trim().orEmpty().ifEmpty { "/" }
        val existingId = call.getString("existingId")?.trim()?.takeIf { it.isNotEmpty() }

        pluginScope.launch {
            val existing = existingId?.let { container.gdriveServersRepository.findById(it) }
            container.gdriveSignInController.startBrowserSignIn(
                scope = pluginScope,
                clientId = clientId,
                clientSecret = clientSecret,
                displayName = displayName,
                initialPath = initialPath,
                existingBookmark = existing,
            )
            awaitGDriveSignInTerminal(call)
        }
    }

    @PluginMethod
    fun gdriveSubmitPastedToken(call: PluginCall) {
        val rawText = call.getString("rawText").orEmpty()
        val settings = container.settingsRepository.settings.value
        val clientId = call.getString("clientId")?.trim()?.takeIf { it.isNotEmpty() }
            ?: settings.gdriveLastClientId
        val clientSecret = call.getString("clientSecret")?.trim()?.takeIf { it.isNotEmpty() }
            ?: settings.gdriveLastClientSecret
        val displayName = call.getString("displayName")?.trim().orEmpty()
        val initialPath = call.getString("initialPath")?.trim().orEmpty().ifEmpty { "/" }
        val existingId = call.getString("existingId")?.trim()?.takeIf { it.isNotEmpty() }

        pluginScope.launch {
            val existing = existingId?.let { container.gdriveServersRepository.findById(it) }
            container.gdriveSignInController.submitPastedCredentials(
                scope = pluginScope,
                rawText = rawText,
                overrideClientId = clientId,
                overrideClientSecret = clientSecret,
                displayName = displayName,
                initialPath = initialPath,
                existingBookmark = existing,
            )
            awaitGDriveSignInTerminal(call)
        }
    }

    @PluginMethod
    fun gdriveCancelSignIn(call: PluginCall) {
        container.gdriveSignInController.cancel()
        call.resolve()
    }

    private suspend fun awaitGDriveSignInTerminal(call: PluginCall) {
        val terminal = container.gdriveSignInController.state.first { s ->
            s is GDriveSignInState.Success || s is GDriveSignInState.Error || s is GDriveSignInState.Idle
        }
        when (terminal) {
            is GDriveSignInState.Success -> {
                call.resolve(
                    BridgeJson.toJSObject(
                        JSONObject().apply { put("server", BridgeJson.gdriveServerBookmark(terminal.bookmark)) },
                    ),
                )
            }
            is GDriveSignInState.Error -> call.reject(terminal.message, "AUTH_REQUIRED")
            else -> call.reject("Google Drive sign-in cancelled", "CANCELLED")
        }
    }

    @PluginMethod
    fun updateICloudMetadata(call: PluginCall) {
        val id = call.getString("id")?.trim().orEmpty()
        val name = call.getString("name")?.trim().orEmpty()
        pluginScope.launch {
            val existing = container.icloudServersRepository.findById(id)
            if (existing == null) {
                call.reject("iCloud server not found", "NOT_FOUND")
                return@launch
            }
            container.icloudServersRepository.update(existing.copy(name = name.ifEmpty { existing.name }))
            call.resolve()
        }
    }

    @PluginMethod
    fun getICloudSignInState(call: PluginCall) {
        val state = container.icloudSignInController.state.value
        call.resolve(
            BridgeJson.toJSObject(
                JSONObject().apply { put("state", BridgeJson.icloudSignInState(state, activeICloudPcsServerId)) },
            ),
        )
    }

    @PluginMethod
    fun icloudStartSignIn(call: PluginCall) {
        val appleId = call.getString("appleId")?.trim().orEmpty()
        val password = call.getString("password").orEmpty().toCharArray()
        val displayName = call.getString("displayName")?.trim().orEmpty()
        val regionRaw = call.getString("region")?.uppercase(Locale.ROOT) ?: "AUTO"
        val region = when (regionRaw) {
            "GLOBAL" -> ICloudRegion.GLOBAL
            "CHINA" -> ICloudRegion.CHINA_MAINLAND
            else -> ICloudRegion.AUTO
        }
        val existingId = call.getString("existingId")?.trim()?.takeIf { it.isNotEmpty() }

        pluginScope.launch {
            val existing = existingId?.let { container.icloudServersRepository.findById(it) }
            activeICloudPcsServerId = existingId.orEmpty()
            container.icloudSignInController.startSignIn(
                scope = pluginScope,
                appleId = appleId,
                password = password,
                displayName = displayName,
                region = region,
                existingBookmark = existing,
            )
            awaitICloudInteractiveOrTerminal(call)
        }
    }

    @PluginMethod
    fun icloudSubmit2FA(call: PluginCall) {
        val code = call.getString("code").orEmpty()
        pluginScope.launch {
            container.icloudSignInController.submit2FACode(pluginScope, code)
            awaitICloudInteractiveOrTerminal(call)
        }
    }

    @PluginMethod
    fun icloudResendPush(call: PluginCall) {
        container.icloudSignInController.resendPush(pluginScope)
        call.resolve()
    }

    @PluginMethod
    fun icloudSwitchToSms(call: PluginCall) {
        pluginScope.launch {
            container.icloudSignInController.switchToSms(pluginScope)
            awaitICloudInteractiveOrTerminal(call)
        }
    }

    @PluginMethod
    fun icloudSelectSmsPhone(call: PluginCall) {
        val phoneId = call.getInt("phoneId")
        val cur = container.icloudSignInController.state.value as? ICloudSignInState.Needs2FA
        val phone = cur?.phones?.firstOrNull { it.id == phoneId }
        if (phone == null) {
            call.reject("Trusted phone not found", "INVALID_ARGUMENT")
            return
        }
        pluginScope.launch {
            container.icloudSignInController.selectSmsPhone(pluginScope, phone)
            awaitICloudInteractiveOrTerminal(call)
        }
    }

    @PluginMethod
    fun icloudApprovePcs(call: PluginCall) {
        val serverId = call.getString("serverId")?.trim().orEmpty()
        val serviceRaw = call.getString("service")?.lowercase(Locale.ROOT) ?: "drive"
        val service = if (serviceRaw == "photos") ICloudPcsService.PHOTOS else ICloudPcsService.DRIVE
        if (serverId.isEmpty()) {
            call.reject("Missing serverId", "INVALID_ARGUMENT")
            return
        }
        pluginScope.launch {
            activeICloudPcsServerId = serverId
            container.icloudSignInController.startRuntimePcsApproval(pluginScope, serverId, service)
            val settled = container.icloudSignInController.state.first { s ->
                s is ICloudSignInState.Success || s is ICloudSignInState.Error || s is ICloudSignInState.Idle
            }
            call.resolve(
                BridgeJson.toJSObject(
                    JSONObject().apply { put("state", BridgeJson.icloudSignInState(settled, serverId)) },
                ),
            )
        }
    }

    @PluginMethod
    fun icloudCancelSignIn(call: PluginCall) {
        container.icloudSignInController.cancel()
        activeICloudPcsServerId = ""
        call.resolve()
    }

    private suspend fun awaitICloudInteractiveOrTerminal(call: PluginCall) {
        val settled = container.icloudSignInController.state.first { s ->
            when (s) {
                is ICloudSignInState.SigningIn -> false
                is ICloudSignInState.Needs2FA -> !s.busy
                else -> true
            }
        }
        call.resolve(
            BridgeJson.toJSObject(
                JSONObject().apply { put("state", BridgeJson.icloudSignInState(settled, activeICloudPcsServerId)) },
            ),
        )
    }

    // =========================================================================
    // Incoming External Shares ("Save to Files")
    // =========================================================================

    @PluginMethod
    fun getPendingIncomingShare(call: PluginCall) {
        val state = container.incomingShareCoordinator.state.value
        val payload = JSONObject().apply {
            if (state == null) {
                put("share", JSONObject.NULL)
            } else {
                val quickDests = container.incomingShareCoordinator.buildShareQuickDestinations()
                put("share", BridgeJson.incomingShareState(state, quickDests))
            }
        }
        call.resolve(BridgeJson.toJSObject(payload))
    }

    @PluginMethod
    fun updateIncomingShareFileName(call: PluginCall) {
        val sessionId = call.getString("sessionId").orEmpty()
        val itemId = call.getString("itemId").orEmpty()
        val name = call.getString("name").orEmpty()
        container.incomingShareCoordinator.updateFileName(sessionId, itemId, name)
        call.resolve()
    }

    @PluginMethod
    fun removeIncomingShareItem(call: PluginCall) {
        val sessionId = call.getString("sessionId").orEmpty()
        val itemId = call.getString("itemId").orEmpty()
        container.incomingShareCoordinator.removeItem(sessionId, itemId)
        call.resolve()
    }

    @PluginMethod
    fun executeIncomingShareSave(call: PluginCall) {
        val sessionId = call.getString("sessionId")?.trim().orEmpty()
        val destDir = parsePathOrReject(call, "destDir") ?: return
        val policyRaw = call.getString("conflictPolicy")?.uppercase(Locale.ROOT) ?: "RENAME"
        val policy = when (policyRaw) {
            "OVERWRITE" -> PeerConflictPolicy.OVERWRITE
            "SKIP" -> PeerConflictPolicy.SKIP
            else -> PeerConflictPolicy.RENAME
        }
        pluginScope.launch {
            try {
                val outcome = container.incomingShareCoordinator.executeSave(
                    context = context.applicationContext,
                    sessionId = sessionId,
                    destDir = destDir,
                    conflictPolicy = policy,
                )
                val ret = JSONObject().apply {
                    put("savedCount", outcome.savedCount)
                    put("skippedCount", outcome.skippedCount)
                    put("failedCount", outcome.failedCount)
                    put("destPath", outcome.destPath.serialize())
                    put("message", outcome.message)
                }
                call.resolve(BridgeJson.toJSObject(ret))
            } catch (e: Exception) {
                rejectMapped(call, e)
            }
        }
    }

    @PluginMethod
    fun cancelIncomingShare(call: PluginCall) {
        val sessionId = call.getString("sessionId")?.trim()?.takeIf { it.isNotEmpty() }
        container.incomingShareCoordinator.cancelOrDismiss(sessionId)
        call.resolve()
    }

    // =========================================================================
    // Helpers
    // =========================================================================

    private fun serializeNode(node: VfsNode, showThumbnails: Boolean): JSONObject {
        val exportFormats = if (node.path is VfsPath.GDrive && !node.isDirectory) {
            WORKSPACE_EXPORT_FORMATS[node.mimeType.orEmpty()].orEmpty()
        } else {
            emptyList()
        }
        return BridgeJson.vfsNode(
            node = node,
            streamToken = container.streamToken,
            showThumbnails = showThumbnails,
            exportFormats = exportFormats,
        )
    }

    private fun parsePathOrReject(
        call: PluginCall,
        key: String,
        allowExportScratch: Boolean = false,
        blockPrivateAncestors: Boolean = true,
    ): VfsPath? {
        val raw = call.getString(key)?.trim().orEmpty()
        val parsed = runCatching { VfsPath.parse(raw) }.getOrNull()
        if (parsed == null) {
            call.reject("Invalid $key", "INVALID_ARGUMENT")
            return null
        }
        if (isBlockedPrivatePath(parsed, allowExportScratch, blockPrivateAncestors)) {
            call.reject("Access denied", "PATH_TRAVERSAL")
            return null
        }
        return parsed
    }

    private fun parsePathListOrReject(
        call: PluginCall,
        key: String,
        allowExportScratch: Boolean = false,
        blockPrivateAncestors: Boolean = true,
    ): List<VfsPath>? {
        val arr = call.getArray(key) ?: return emptyList()
        val out = ArrayList<VfsPath>(arr.length())
        for (i in 0 until arr.length()) {
            val raw = arr.optString(i).trim()
            if (raw.isEmpty()) continue
            val parsed = runCatching { VfsPath.parse(raw) }.getOrNull() ?: continue
            if (isBlockedPrivatePath(parsed, allowExportScratch, blockPrivateAncestors)) {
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
        blockPrivateAncestors: Boolean = true,
    ): Boolean {
        if (path !is VfsPath.Local) return false
        return MiniFileFileAccessGuard.isBlockedPrivateLocalFile(
            target = File(path.normalized),
            appDataDir = runCatching { context.dataDir }.getOrNull(),
            filesDir = runCatching { context.filesDir }.getOrNull(),
            cacheDir = runCatching { context.cacheDir }.getOrNull(),
            allowExportScratch = allowExportScratch,
            blockPrivateAncestors = blockPrivateAncestors,
        )
    }

    private suspend fun resolveShareableUriAndMime(path: VfsPath): Pair<Uri, String> {
        val mime = PathUtils.guessMimeType(path.displayName)
        return when (path) {
            is VfsPath.Local -> {
                val file = File(path.normalized)
                val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
                uri to mime
            }
            is VfsPath.Saf -> {
                container.safFileSystem.buildDocumentUri(path) to mime
            }
            else -> {
                val dir = File(context.cacheDir, "open_tmp").apply { mkdirs() }
                val safeName = path.displayName.replace(Regex("[^A-Za-z0-9._-]"), "_").ifBlank { "file.bin" }
                val tmp = File(dir, "${System.currentTimeMillis()}_$safeName")
                container.fileSystem.openInput(path).use { ins ->
                    FileOutputStream(tmp).use { out -> ins.copyTo(out, 64 * 1024) }
                }
                val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", tmp)
                uri to mime
            }
        }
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
        val cleanName = name?.trim()?.takeIf { it.isNotEmpty() } ?: "imported_${System.currentTimeMillis()}"
        val mime = context.contentResolver.getType(uri) ?: PathUtils.guessMimeType(cleanName)
        return cleanName to mime
    }

    private fun parseCharset(raw: String?): Charset =
        raw?.trim()?.takeIf { it.isNotEmpty() }?.let { runCatching { Charset.forName(it) }.getOrNull() }
            ?: Charsets.UTF_8

    private fun parseLineEnding(raw: String?): LineEnding = when (raw?.uppercase(Locale.ROOT)) {
        "CRLF" -> LineEnding.CRLF
        else -> LineEnding.LF
    }

    private fun parseBom(raw: String?): BomKind = when (raw?.uppercase(Locale.ROOT)) {
        "UTF8" -> BomKind.UTF8
        "UTF16_LE" -> BomKind.UTF16_LE
        "UTF16_BE" -> BomKind.UTF16_BE
        else -> BomKind.NONE
    }

    private fun sortNodes(nodes: List<VfsNode>, spec: SortSpec): List<VfsNode> {
        val comparator = Comparator<VfsNode> { a, b ->
            if (spec.foldersFirst && a.isDirectory != b.isDirectory) {
                return@Comparator if (a.isDirectory) -1 else 1
            }
            val cmp = when (spec.by) {
                SortField.NAME -> PathUtils.naturalCompare(a.name, b.name)
                SortField.SIZE -> a.size.compareTo(b.size)
                SortField.DATE -> a.lastModified.compareTo(b.lastModified)
                SortField.TYPE -> {
                    val extA = if (a.isDirectory) "" else PathUtils.extensionOf(a.name)
                    val extB = if (b.isDirectory) "" else PathUtils.extensionOf(b.name)
                    val extCmp = extA.compareTo(extB, ignoreCase = true)
                    if (extCmp != 0) extCmp else PathUtils.naturalCompare(a.name, b.name)
                }
            }
            val directed = if (spec.ascending) cmp else -cmp
            if (directed != 0) directed else PathUtils.naturalCompare(a.name, b.name)
        }
        return nodes.sortedWith(comparator)
    }

    private fun rejectMapped(call: PluginCall, e: Throwable) {
        val code = when (e) {
            is IllegalArgumentException -> "INVALID_ARGUMENT"
            is SecurityException -> "PERMISSION_DENIED"
            is GDriveAuthException -> "AUTH_REQUIRED"
            is EmptyFileUnsupportedException -> "ICLOUD_EMPTY_FILE"
            is ICloudAuthException -> when (e.kind) {
                ICloudAuthErrorKind.PCS_REQUIRED -> "ICLOUD_PCS_REQUIRED"
                ICloudAuthErrorKind.INVALID_2FA_CODE -> "ICLOUD_2FA_REQUIRED"
                else -> "AUTH_REQUIRED"
            }
            is CancellationException -> "CANCELLED"
            is RarEncryptedException -> "ZIP_ENCRYPTED"
            is RarUnsupportedException -> "UNSUPPORTED_FORMAT"
            is RarMissingVolumeException -> "NOT_FOUND"
            is RarCrcException, is RarCorruptException -> "INTERNAL_ERROR"
            is IOException -> {
                val msg = e.message.orEmpty().lowercase(Locale.ROOT)
                when {
                    "not found" in msg || "does not exist" in msg -> "NOT_FOUND"
                    "already exists" in msg -> "ALREADY_EXISTS"
                    "read-only" in msg || "read only" in msg -> "READ_ONLY"
                    "no space" in msg || "insufficient" in msg -> "NO_SPACE"
                    "encrypted" in msg -> "ZIP_ENCRYPTED"
                    "bomb" in msg || "too large" in msg -> "ZIP_BOMB_GUARD"
                    "network" in msg || "connect" in msg || "timeout" in msg -> "NETWORK_ERROR"
                    else -> "INTERNAL_ERROR"
                }
            }
            else -> "INTERNAL_ERROR"
        }
        call.reject(e.message ?: code, code)
    }
}
