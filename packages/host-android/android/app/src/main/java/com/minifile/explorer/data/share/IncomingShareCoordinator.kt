package com.minifile.explorer.data.share

import android.content.Context
import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.core.icloud.ICLOUD_ROOT_DRIVE
import com.minifile.explorer.core.icloud.ICloudFileSystem
import com.minifile.explorer.core.icloud.ICloudPcsService
import com.minifile.explorer.core.model.OperationKind
import com.minifile.explorer.core.peer.PeerConflictPolicy
import com.minifile.explorer.core.share.ShareImportEngine
import com.minifile.explorer.core.share.ShareImportProgress
import com.minifile.explorer.core.share.ShareImportSource
import com.minifile.explorer.core.vfs.NameValidation
import com.minifile.explorer.core.vfs.PathUtils
import com.minifile.explorer.core.vfs.VfsPath
import com.minifile.explorer.core.vfs.Volume
import com.minifile.explorer.core.vfs.VolumeKind
import com.minifile.explorer.data.FavoritesRepository
import com.minifile.explorer.data.FtpServersRepository
import com.minifile.explorer.data.GDriveServersRepository
import com.minifile.explorer.data.ICloudServersRepository
import com.minifile.explorer.data.SettingsRepository
import com.minifile.explorer.service.OperationCompletionEvent
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean

enum class ShareDestinationKind {
    RECEIVED,
    DOWNLOADS,
    CURRENT,
    VOLUME,
    FTP,
    GDRIVE,
    ICLOUD,
    FAVORITE,
}

data class ShareQuickDestination(
    val id: String,
    val label: String,
    val path: VfsPath,
    val kind: ShareDestinationKind,
)

data class IncomingShareEditableItem(
    val id: String,
    val originalName: String,
    val editedName: String,
    val sizeBytes: Long,
    val mimeType: String,
    val isTextSnippet: Boolean,
    val uriIndex: Int? = null,
)

data class SaveSharedUiState(
    val sessionId: String,
    val payload: IncomingSharePayload,
    val items: List<IncomingShareEditableItem>,
    val skippedUnsafeCount: Int,
    val editableFileName: String,
    val selectedDestination: VfsPath,
    val selectedDestinationLabel: String,
    val conflictPolicy: PeerConflictPolicy = PeerConflictPolicy.RENAME,
    val isSaving: Boolean = false,
    val progress: ShareImportProgress? = null,
    val errorMessage: String? = null,
    val reauthGDriveServerId: String? = null,
    val reauthICloudServerId: String? = null,
)

data class IncomingShareSaveOutcome(
    val savedCount: Int,
    val skippedCount: Int,
    val failedCount: Int,
    val destPath: VfsPath,
    val message: String,
    val reauthGDriveServerId: String? = null,
    val reauthICloudServerId: String? = null,
    val pcsICloudRequest: Pair<String, ICloudPcsService>? = null,
)

/**
 * Native coordinator for incoming `ACTION_SEND` / `ACTION_SEND_MULTIPLE` shares ("Save to Files"),
 * extracted from legacy `MainViewModel.kt`.
 */
class IncomingShareCoordinator(
    private val scope: CoroutineScope,
    private val settingsRepository: SettingsRepository,
    private val favoritesRepository: FavoritesRepository,
    private val ftpServersRepository: FtpServersRepository,
    private val gdriveServersRepository: GDriveServersRepository,
    private val icloudServersRepository: ICloudServersRepository?,
    private val shareImportEngine: ShareImportEngine,
    private val volumesProvider: () -> List<Volume>,
    private val primaryStoragePathProvider: () -> String,
    private val currentBrowserDirProvider: () -> Pair<VfsPath?, Boolean> = { null to false },
    private val onAfterSave: (VfsPath) -> Unit = {},
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) {
    private sealed interface PendingIncomingShare {
        data class Raw(val appContext: Context, val raw: RawShareIntent) : PendingIncomingShare
        data class Resolved(val payload: IncomingSharePayload) : PendingIncomingShare
    }

    private val pendingIncomingShares = ArrayDeque<PendingIncomingShare>()
    private var shareResolveJob: Job? = null
    private var shareSaveJob: Job? = null
    private var shareSaveCancelled = AtomicBoolean(false)

    private val _state = MutableStateFlow<SaveSharedUiState?>(null)
    val state: StateFlow<SaveSharedUiState?> = _state.asStateFlow()

    private val _saveProgress = MutableSharedFlow<Pair<String, ShareImportProgress>>(extraBufferCapacity = 16)
    val saveProgress: SharedFlow<Pair<String, ShareImportProgress>> = _saveProgress.asSharedFlow()

    private val _events = MutableSharedFlow<OperationCompletionEvent>(extraBufferCapacity = 16)
    val events: SharedFlow<OperationCompletionEvent> = _events.asSharedFlow()

    fun defaultShareReceivedPath(): VfsPath {
        val st = settingsRepository.settings.value
        val rootRaw = st.ftpRoot ?: st.httpRoot
        val baseRoot = rootRaw?.let { runCatching { VfsPath.parse(it) }.getOrNull() }
            ?: VfsPath.Local(primaryStoragePathProvider())
        return when (baseRoot) {
            is VfsPath.Local -> {
                if (baseRoot.displayName.equals("Received", ignoreCase = true)) {
                    baseRoot
                } else {
                    VfsPath.Local("${baseRoot.normalized.trimEnd('/')}/Received")
                }
            }
            is VfsPath.Ftp -> {
                if (baseRoot.displayName.equals("Received", ignoreCase = true)) {
                    baseRoot
                } else {
                    val p = if (baseRoot.normalizedRemotePath == "/") "/Received" else "${baseRoot.normalizedRemotePath}/Received"
                    VfsPath.Ftp(baseRoot.serverId, p)
                }
            }
            is VfsPath.GDrive -> {
                if (baseRoot.displayName.equals("Received", ignoreCase = true)) {
                    baseRoot
                } else {
                    val p = if (baseRoot.normalizedRemotePath == "/") "/Received" else "${baseRoot.normalizedRemotePath}/Received"
                    VfsPath.GDrive(baseRoot.serverId, p)
                }
            }
            is VfsPath.ICloud -> {
                val driveBase = if (ICloudFileSystem.isDrivePath(baseRoot)) {
                    baseRoot.normalizedRemotePath
                } else {
                    "/$ICLOUD_ROOT_DRIVE"
                }
                if (baseRoot.displayName.equals("Received", ignoreCase = true) && ICloudFileSystem.isDrivePath(baseRoot)) {
                    baseRoot
                } else {
                    VfsPath.ICloud(baseRoot.serverId, "$driveBase/Received")
                }
            }
            is VfsPath.Saf -> baseRoot
        }
    }

    fun defaultDownloadsPath(): VfsPath.Local =
        VfsPath.Local("${primaryStoragePathProvider().trimEnd('/')}/Download")

    fun friendlyShareDestinationLabel(path: VfsPath): String {
        val s = AppI18n.current()
        if (path == defaultShareReceivedPath()) return s[Str.RECEIVED]
        if (path == defaultDownloadsPath()) return s[Str.DOWNLOADS]
        return when (path) {
            is VfsPath.Ftp -> {
                val serverName = ftpServersRepository.findById(path.serverId)?.name ?: "FTP"
                if (path.normalizedRemotePath == "/") serverName else "$serverName / ${path.displayName}"
            }
            is VfsPath.GDrive -> {
                val serverName = gdriveServersRepository.findById(path.serverId)?.name ?: "Google Drive"
                if (path.normalizedRemotePath == "/") serverName else "$serverName / ${path.displayName}"
            }
            is VfsPath.ICloud -> {
                val serverName = icloudServersRepository?.findById(path.serverId)?.name ?: "iCloud"
                if (path.normalizedRemotePath == "/") serverName else "$serverName / ${path.displayName}"
            }
            is VfsPath.Local, is VfsPath.Saf -> path.displayName
        }
    }

    fun buildShareQuickDestinations(): List<ShareQuickDestination> {
        val s = AppI18n.current()
        val result = ArrayList<ShareQuickDestination>()
        val seen = HashSet<VfsPath>()
        fun addUnique(id: String, label: String, path: VfsPath, kind: ShareDestinationKind) {
            if (seen.add(path)) {
                result.add(ShareQuickDestination(id = id, label = label, path = path, kind = kind))
            }
        }

        addUnique("received", s[Str.RECEIVED], defaultShareReceivedPath(), ShareDestinationKind.RECEIVED)
        addUnique("downloads", s[Str.DOWNLOADS], defaultDownloadsPath(), ShareDestinationKind.DOWNLOADS)

        val (curDir, curWritable) = currentBrowserDirProvider()
        if (curDir != null && curWritable) {
            val curLabel = s.format(Str.CURRENT_DEST_FMT, friendlyShareDestinationLabel(curDir))
            addUnique("current", curLabel, curDir, ShareDestinationKind.CURRENT)
        }

        for (ic in icloudServersRepository?.servers?.value.orEmpty()) {
            addUnique("icloud:${ic.id}", ic.name, ic.driveRootPath, ShareDestinationKind.ICLOUD)
        }
        for (gd in gdriveServersRepository.servers.value) {
            addUnique("gdrive:${gd.id}", gd.name, gd.rootPath, ShareDestinationKind.GDRIVE)
        }
        for (ftp in ftpServersRepository.servers.value) {
            addUnique("ftp:${ftp.id}", ftp.name, ftp.rootPath, ShareDestinationKind.FTP)
        }
        for (vol in volumesProvider()) {
            val root = vol.root ?: continue
            if (vol.kind == VolumeKind.PRIMARY) continue
            addUnique("vol:${vol.id}", vol.name, root, ShareDestinationKind.VOLUME)
        }
        for (fav in favoritesRepository.favorites.value) {
            if (!fav.isDirectory) continue
            addUnique("fav:${fav.id}", fav.name, fav.path, ShareDestinationKind.FAVORITE)
        }
        return result
    }

    fun handleIncomingShare(context: Context, raw: RawShareIntent) {
        val appContext = context.applicationContext ?: context
        if (_state.value?.isSaving == true) {
            pendingIncomingShares.addLast(PendingIncomingShare.Raw(appContext, raw))
            emitSimpleMessage(AppI18n.current()[Str.QUEUED_INCOMING_SHARE])
            return
        }
        shareResolveJob?.cancel()
        shareResolveJob = scope.launch {
            val payload = ShareIntentExtractor.resolvePayload(appContext, raw) ?: return@launch
            presentOrQueueIncomingPayload(payload)
        }
    }

    fun presentOrQueueIncomingPayload(payload: IncomingSharePayload) {
        if (payload is IncomingSharePayload.Files && payload.items.isEmpty()) {
            if (payload.skippedBlockedCount > 0) {
                emitSimpleMessage(AppI18n.current()[Str.BLOCKED_UNSAFE_URI])
            }
            return
        }
        if (_state.value?.isSaving == true) {
            pendingIncomingShares.addLast(PendingIncomingShare.Resolved(payload))
            emitSimpleMessage(AppI18n.current()[Str.QUEUED_INCOMING_SHARE])
            return
        }
        val defaultDest = defaultShareReceivedPath()
        val editableItems = when (payload) {
            is IncomingSharePayload.Text -> listOf(
                IncomingShareEditableItem(
                    id = "item-0",
                    originalName = payload.suggestedFileName,
                    editedName = payload.suggestedFileName,
                    sizeBytes = payload.byteCount,
                    mimeType = "text/plain",
                    isTextSnippet = true,
                    uriIndex = null,
                ),
            )
            is IncomingSharePayload.Files -> payload.items.mapIndexed { idx, file ->
                IncomingShareEditableItem(
                    id = "item-$idx",
                    originalName = file.displayName,
                    editedName = file.displayName,
                    sizeBytes = file.sizeBytes,
                    mimeType = file.mimeType ?: "application/octet-stream",
                    isTextSnippet = false,
                    uriIndex = idx,
                )
            }
        }
        val skippedUnsafe = (payload as? IncomingSharePayload.Files)?.skippedBlockedCount ?: 0
        val singleName = editableItems.singleOrNull()?.editedName.orEmpty()
        _state.value = SaveSharedUiState(
            sessionId = UUID.randomUUID().toString(),
            payload = payload,
            items = editableItems,
            skippedUnsafeCount = skippedUnsafe,
            editableFileName = singleName,
            selectedDestination = defaultDest,
            selectedDestinationLabel = friendlyShareDestinationLabel(defaultDest),
            conflictPolicy = PeerConflictPolicy.RENAME,
        )
    }

    fun updateFileName(sessionId: String, itemId: String, newName: String) {
        val cur = _state.value ?: return
        if (cur.sessionId != sessionId || cur.isSaving) return
        val updatedItems = cur.items.map { item ->
            if (item.id == itemId) item.copy(editedName = newName) else item
        }
        val singleName = updatedItems.singleOrNull()?.editedName ?: cur.editableFileName
        _state.value = cur.copy(
            items = updatedItems,
            editableFileName = singleName,
            errorMessage = null,
        )
    }

    fun removeItem(sessionId: String, itemId: String) {
        val cur = _state.value ?: return
        if (cur.sessionId != sessionId || cur.isSaving) return
        val remaining = cur.items.filterNot { it.id == itemId }
        if (remaining.isEmpty()) {
            _state.value = null
            drainNextPendingShare()
        } else {
            val singleName = remaining.singleOrNull()?.editedName ?: ""
            _state.value = cur.copy(items = remaining, editableFileName = singleName, errorMessage = null)
        }
    }

    suspend fun executeSave(
        context: Context,
        sessionId: String,
        destDir: VfsPath,
        conflictPolicy: PeerConflictPolicy,
    ): IncomingShareSaveOutcome {
        val cur = _state.value
            ?: throw IllegalStateException("No pending incoming share")
        if (cur.sessionId != sessionId) {
            throw IllegalArgumentException("Share session mismatch")
        }
        val appContext = context.applicationContext ?: context
        val fatSafe = destDir is VfsPath.Saf
        for (item in cur.items) {
            val trimmed = item.editedName.trim()
            val v = PathUtils.validateName(trimmed, fatSafe = fatSafe)
            if (v is NameValidation.Invalid) {
                throw IllegalArgumentException(v.reason)
            }
        }
        val sources = buildSourcesForCurrentItems(appContext, cur, fatSafe)
        _state.value = cur.copy(
            selectedDestination = destDir,
            selectedDestinationLabel = friendlyShareDestinationLabel(destDir),
            conflictPolicy = conflictPolicy,
        )
        return runSaveSourcesSuspend(sources, destDir, conflictPolicy)
    }

    /** Async fire-and-forget variant preserved for JUnit4 queue tests. */
    fun startSaveSharedSources(sources: List<ShareImportSource>) {
        val cur = _state.value ?: return
        if (cur.isSaving) return
        if (sources.isEmpty()) {
            _state.value = null
            drainNextPendingShare()
            return
        }
        val dest = cur.selectedDestination
        val policy = cur.conflictPolicy
        val knownTotal = if (sources.all { it.sizeBytes >= 0L }) sources.sumOf { it.sizeBytes } else -1L
        val cancelFlag = AtomicBoolean(false)
        shareSaveCancelled = cancelFlag
        _state.value = cur.copy(
            isSaving = true,
            errorMessage = null,
            reauthGDriveServerId = null,
            progress = ShareImportProgress(
                processedItems = 0,
                totalItems = sources.size,
                currentItemName = sources.first().desiredName,
                processedBytes = 0L,
                totalBytes = knownTotal,
            ),
        )
        shareSaveJob = scope.launch {
            runSaveSourcesInternal(cur.sessionId, sources, dest, policy, cancelFlag)
        }
    }

    private suspend fun runSaveSourcesSuspend(
        sources: List<ShareImportSource>,
        dest: VfsPath,
        policy: PeerConflictPolicy,
    ): IncomingShareSaveOutcome {
        val cur = _state.value ?: throw IllegalStateException("No pending share")
        if (sources.isEmpty()) {
            _state.value = null
            drainNextPendingShare()
            return IncomingShareSaveOutcome(0, 0, 0, dest, "")
        }
        val knownTotal = if (sources.all { it.sizeBytes >= 0L }) sources.sumOf { it.sizeBytes } else -1L
        val cancelFlag = AtomicBoolean(false)
        shareSaveCancelled = cancelFlag
        _state.value = cur.copy(
            isSaving = true,
            errorMessage = null,
            reauthGDriveServerId = null,
            progress = ShareImportProgress(
                processedItems = 0,
                totalItems = sources.size,
                currentItemName = sources.first().desiredName,
                processedBytes = 0L,
                totalBytes = knownTotal,
            ),
        )
        return runSaveSourcesInternal(cur.sessionId, sources, dest, policy, cancelFlag)
    }

    private suspend fun runSaveSourcesInternal(
        sessionId: String,
        sources: List<ShareImportSource>,
        dest: VfsPath,
        policy: PeerConflictPolicy,
        cancelFlag: AtomicBoolean,
    ): IncomingShareSaveOutcome {
        val res = withContext(ioDispatcher) {
            shareImportEngine.importItems(
                sources = sources,
                destinationDir = dest,
                conflictPolicy = policy,
                isCancelled = { cancelFlag.get() },
                onProgress = { progress ->
                    val latest = _state.value
                    if (latest != null && latest.isSaving && latest.sessionId == sessionId) {
                        _state.value = latest.copy(progress = progress)
                    }
                    _saveProgress.tryEmit(sessionId to progress)
                },
            )
        }
        val finalDest = res.destinationDir
        val finalLabel = friendlyShareDestinationLabel(finalDest)
        onAfterSave(finalDest)
        val sEnd = AppI18n.current()

        val message: String
        when {
            res.cancelled -> {
                _state.value = null
                message = if (res.saved.isNotEmpty()) {
                    sEnd.format(Str.SAVE_CANCELLED_PARTIAL, res.saved.size, finalLabel)
                } else {
                    sEnd[Str.SAVE_CANCELLED]
                }
                emitShareSnackbar(message, if (res.saved.isNotEmpty()) finalDest else null)
                drainNextPendingShare()
            }
            res.saved.isEmpty() && res.failed.isNotEmpty() -> {
                val err = res.failed.first().second
                message = err
                val latest = _state.value
                if (latest != null && latest.sessionId == sessionId) {
                    _state.value = latest.copy(
                        isSaving = false,
                        progress = null,
                        errorMessage = err,
                        reauthGDriveServerId = res.reauthGDriveServerId,
                        reauthICloudServerId = res.reauthICloudServerId,
                    )
                } else {
                    drainNextPendingShare()
                }
            }
            else -> {
                _state.value = null
                message = when {
                    res.saved.size == 1 && res.skipped.isEmpty() && res.failed.isEmpty() ->
                        sEnd.format(Str.SAVED_SINGLE_TO, res.saved.first().name, finalLabel)
                    res.saved.isNotEmpty() -> buildString {
                        append(sEnd.format(Str.SAVED_MULTI_TO, sEnd.filesCount(res.saved.size), finalLabel))
                        if (res.skipped.isNotEmpty()) append(sEnd.format(Str.SKIPPED_SUFFIX, res.skipped.size))
                        if (res.failed.isNotEmpty()) append(sEnd.format(Str.FAILED_COUNT_SUFFIX, res.failed.size))
                    }
                    else -> sEnd.format(Str.SKIPPED_EXISTING_IN, sEnd.filesCount(res.skipped.size), finalLabel)
                }
                emitShareSnackbar(message, finalDest)
                drainNextPendingShare()
            }
        }
        return IncomingShareSaveOutcome(
            savedCount = res.saved.size,
            skippedCount = res.skipped.size,
            failedCount = res.failed.size,
            destPath = finalDest,
            message = message,
            reauthGDriveServerId = res.reauthGDriveServerId,
            reauthICloudServerId = res.reauthICloudServerId,
            pcsICloudRequest = res.pcsICloudRequest,
        )
    }

    fun cancelOrDismiss(sessionId: String? = null) {
        val cur = _state.value ?: return
        if (sessionId != null && cur.sessionId != sessionId) return
        if (cur.isSaving) {
            shareSaveCancelled.set(true)
        } else {
            shareResolveJob?.cancel()
            _state.value = null
            drainNextPendingShare()
        }
    }

    private fun buildSourcesForCurrentItems(
        appContext: Context,
        cur: SaveSharedUiState,
        fatSafe: Boolean,
    ): List<ShareImportSource> {
        return when (val payload = cur.payload) {
            is IncomingSharePayload.Text -> {
                val edited = cur.items.firstOrNull()?.editedName?.trim()
                ShareIntentExtractor.buildImportSources(
                    context = appContext,
                    payload = payload,
                    editedSingleName = edited,
                    fatSafe = fatSafe,
                )
            }
            is IncomingSharePayload.Files -> {
                val keptFiles = cur.items.mapNotNull { item ->
                    val idx = item.uriIndex ?: return@mapNotNull null
                    val orig = payload.items.getOrNull(idx) ?: return@mapNotNull null
                    orig.copy(displayName = item.editedName.trim().ifEmpty { orig.displayName })
                }
                val filteredPayload = IncomingSharePayload.Files(
                    items = keptFiles,
                    skippedBlockedCount = payload.skippedBlockedCount,
                )
                ShareIntentExtractor.buildImportSources(
                    context = appContext,
                    payload = filteredPayload,
                    editedSingleName = if (keptFiles.size == 1) keptFiles.first().displayName else null,
                    fatSafe = fatSafe,
                )
            }
        }
    }

    private fun drainNextPendingShare() {
        if (_state.value != null) return
        val next = pendingIncomingShares.removeFirstOrNull() ?: return
        when (next) {
            is PendingIncomingShare.Raw -> handleIncomingShare(next.appContext, next.raw)
            is PendingIncomingShare.Resolved -> presentOrQueueIncomingPayload(next.payload)
        }
    }

    private fun emitShareSnackbar(message: String, destinationToOpen: VfsPath?) {
        val s = AppI18n.current()
        _events.tryEmit(
            OperationCompletionEvent(
                id = "share-save-${System.currentTimeMillis()}",
                kind = OperationKind.RECEIVE,
                title = s[Str.SAVE_TO_FILES],
                snackbarMessage = message,
                destinationToOpen = destinationToOpen,
                openLabel = s[Str.OPEN],
            ),
        )
    }

    private fun emitSimpleMessage(text: String) {
        _events.tryEmit(
            OperationCompletionEvent(
                id = "share-info-${System.currentTimeMillis()}",
                kind = OperationKind.RECEIVE,
                title = "MiniFile",
                snackbarMessage = text,
            ),
        )
    }
}
