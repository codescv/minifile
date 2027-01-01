package com.minifile.explorer.data

import android.content.Context
import com.minifile.explorer.core.gallery.GalleryMutation
import com.minifile.explorer.core.gdrive.GoogleDriveFileSystem
import com.minifile.explorer.core.gdrive.WORKSPACE_EXPORT_FORMATS
import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.core.icloud.ICloudFileSystem
import com.minifile.explorer.core.icloud.ICloudPcsService
import com.minifile.explorer.core.model.MediaScanNotifier
import com.minifile.explorer.core.model.OperationKind
import com.minifile.explorer.core.model.OperationProgress
import com.minifile.explorer.core.model.TransferMode
import com.minifile.explorer.core.ops.ConflictResolution
import com.minifile.explorer.core.ops.ConflictResolver
import com.minifile.explorer.core.ops.FileOperations
import com.minifile.explorer.core.ops.ArchiveFormat
import com.minifile.explorer.core.ops.RarArchiver
import com.minifile.explorer.core.ops.ZipArchiver
import com.minifile.explorer.core.vfs.FileSystemRepository
import com.minifile.explorer.core.vfs.PathUtils
import com.minifile.explorer.core.vfs.VfsNode
import com.minifile.explorer.core.vfs.VfsPath
import com.minifile.explorer.core.vfs.useAbortable
import com.minifile.explorer.service.OperationRegistry
import com.minifile.explorer.service.OperationRunOutcome
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.io.IOException
import java.util.UUID

data class ActiveConflictPrompt(
    val conflictId: String,
    val source: VfsNode,
    val existing: VfsNode,
    val deferred: CompletableDeferred<Pair<ConflictResolution, Boolean>>,
)

/**
 * Native file-operation orchestration extracted from legacy `MainViewModel.kt`.
 * Manages interactive conflict prompts, copy/move/delete/zip/extract, and Workspace export.
 */
class TransferOrchestrator(
    private val settingsRepository: SettingsRepository,
    private val fileSystem: FileSystemRepository,
    private val fileOperations: FileOperations,
    private val zipArchiver: ZipArchiver,
    private val rarArchiver: RarArchiver? = null,
    private val operationRegistry: OperationRegistry,
    private val mediaScanNotifier: MediaScanNotifier,
    private val googleDriveFileSystem: GoogleDriveFileSystem? = null,
    private val onGalleryMutation: (GalleryMutation) -> Unit = {},
    private val onDirectoryInvalidated: (VfsPath?) -> Unit = {},
) {
    private val _conflictPrompt = MutableStateFlow<ActiveConflictPrompt?>(null)
    val conflictPrompt: StateFlow<ActiveConflictPrompt?> = _conflictPrompt.asStateFlow()

    fun answerConflict(conflictId: String, resolution: ConflictResolution, applyToAll: Boolean): Boolean {
        val current = _conflictPrompt.value ?: return false
        if (conflictId.isNotBlank() && current.conflictId != conflictId) return false
        return current.deferred.complete(resolution to applyToAll)
    }

    fun executeTransfer(
        context: Context,
        items: List<VfsPath>,
        mode: TransferMode,
        destinationDir: VfsPath,
        destinationLabel: String = destinationDir.displayName,
    ): String {
        require(items.isNotEmpty()) { "No items to transfer" }
        val appContext = context.applicationContext ?: context
        val opKind = if (mode == TransferMode.COPY) OperationKind.COPY else OperationKind.MOVE
        val sStart = AppI18n.current()
        val countLabel = if (items.size == 1) items.first().displayName else sStart.itemsCount(items.size)
        val opTitle = if (mode == TransferMode.COPY) {
            sStart.format(Str.COPYING_TO, countLabel, destinationLabel)
        } else {
            sStart.format(Str.MOVING_TO, countLabel, destinationLabel)
        }

        return operationRegistry.enqueue(
            context = appContext,
            kind = opKind,
            title = opTitle,
            retryAction = {
                executeTransfer(appContext, items, mode, destinationDir, destinationLabel)
            },
        ) { _, sink ->
            val resolver = buildInteractiveConflictResolver()
            val res = if (mode == TransferMode.COPY) {
                fileOperations.copy(items, destinationDir, resolver, sink)
            } else {
                fileOperations.move(items, destinationDir, resolver, sink)
            }
            val scanTargets = buildList {
                add(destinationDir)
                for (item in items) {
                    if (mode == TransferMode.MOVE) add(item)
                    runCatching { fileSystem.child(destinationDir, item.displayName) }.getOrNull()?.let(::add)
                }
            }
            mediaScanNotifier.rescanFiles(scanTargets)
            if (mode == TransferMode.MOVE && res.succeeded > 0) {
                onGalleryMutation(GalleryMutation.Removed(items))
            }
            onDirectoryInvalidated(destinationDir)

            val firstFailed = res.failed.firstOrNull()
            val expiredGDriveServerId = if (firstFailed != null && AppI18n.isSignInExpiredMessage(firstFailed.second)) {
                (firstFailed.first as? VfsPath.GDrive)?.serverId
                    ?: (destinationDir as? VfsPath.GDrive)?.serverId
            } else {
                null
            }
            val expiredICloudServerId = if (firstFailed != null && AppI18n.isICloudSessionExpiredMessage(firstFailed.second)) {
                (firstFailed.first as? VfsPath.ICloud)?.serverId
                    ?: (destinationDir as? VfsPath.ICloud)?.serverId
            } else {
                null
            }
            val pcsICloudReq = if (firstFailed != null && AppI18n.isICloudPcsRequiredMessage(firstFailed.second)) {
                val failedIc = (firstFailed.first as? VfsPath.ICloud) ?: (destinationDir as? VfsPath.ICloud)
                failedIc?.let { p ->
                    val svc = if (ICloudFileSystem.isPhotosPath(p)) ICloudPcsService.PHOTOS else ICloudPcsService.DRIVE
                    p.serverId to svc
                }
            } else {
                null
            }
            val sEnd = AppI18n.current()
            val summary = when {
                expiredGDriveServerId != null && res.succeeded == 0 -> sEnd[Str.GDRIVE_SIGNIN_EXPIRED]
                expiredICloudServerId != null && res.succeeded == 0 -> sEnd[Str.ICLOUD_SESSION_EXPIRED]
                pcsICloudReq != null && res.succeeded == 0 -> sEnd[Str.ICLOUD_PCS_REQUIRED_MSG]
                else -> buildString {
                    append(
                        sEnd.format(
                            if (mode == TransferMode.COPY) Str.COPIED_ITEMS_TO else Str.MOVED_ITEMS_TO,
                            sEnd.itemsCount(res.succeeded),
                            destinationLabel,
                        ),
                    )
                    if (res.warnings.isNotEmpty()) {
                        append(" · ")
                        append(sEnd.format(Str.ICLOUD_SKIPPED_EMPTY_WARNING_FMT, res.warnings.size))
                    } else if (res.skipped > 0) {
                        append(sEnd.format(Str.SKIPPED_SUFFIX, res.skipped))
                    }
                    if (res.failed.isNotEmpty()) {
                        append(sEnd.format(Str.FAILED_SUFFIX, res.failed.size, res.failed.first().second))
                    }
                }
            }
            OperationRunOutcome(
                message = summary,
                destinationToOpen = if (expiredGDriveServerId == null && expiredICloudServerId == null && pcsICloudReq == null) {
                    destinationDir
                } else {
                    null
                },
                openLabel = sEnd[Str.OPEN],
                errorSummary = firstFailed?.second,
                reauthGDriveServerId = expiredGDriveServerId,
                reauthICloudServerId = expiredICloudServerId,
                pcsICloudRequest = pcsICloudReq,
            )
        }
    }

    fun deleteItems(context: Context, items: List<VfsPath>): String {
        require(items.isNotEmpty()) { "No items to delete" }
        val appContext = context.applicationContext ?: context
        val allGDrive = items.all { it is VfsPath.GDrive }
        val allICloud = items.all { it is VfsPath.ICloud }
        val sStart = AppI18n.current()
        val label = if (items.size == 1) items.first().displayName else sStart.itemsCount(items.size)
        return operationRegistry.enqueue(
            context = appContext,
            kind = OperationKind.DELETE,
            title = if (allGDrive || allICloud) {
                sStart.format(Str.MOVING_TO_TRASH, label)
            } else {
                sStart.format(Str.DELETING_ITEMS, label)
            },
        ) { _, sink ->
            val res = fileOperations.delete(items, sink)
            mediaScanNotifier.rescanFiles(items)
            if (res.succeeded > 0) {
                onGalleryMutation(GalleryMutation.Removed(items))
            }
            onDirectoryInvalidated(null)

            val firstFailed = res.failed.firstOrNull()
            val expiredServerId = if (firstFailed != null && AppI18n.isSignInExpiredMessage(firstFailed.second)) {
                (firstFailed.first as? VfsPath.GDrive)?.serverId
            } else {
                null
            }
            val expiredICloudId = if (firstFailed != null && AppI18n.isICloudSessionExpiredMessage(firstFailed.second)) {
                (firstFailed.first as? VfsPath.ICloud)?.serverId
            } else {
                null
            }
            val pcsICloudReq = if (firstFailed != null && AppI18n.isICloudPcsRequiredMessage(firstFailed.second)) {
                (firstFailed.first as? VfsPath.ICloud)?.let { it.serverId to ICloudPcsService.DRIVE }
            } else {
                null
            }
            val sEnd = AppI18n.current()
            val msg = when {
                expiredServerId != null && res.succeeded == 0 -> sEnd[Str.GDRIVE_SIGNIN_EXPIRED]
                expiredICloudId != null && res.succeeded == 0 -> sEnd[Str.ICLOUD_SESSION_EXPIRED]
                pcsICloudReq != null && res.succeeded == 0 -> sEnd[Str.ICLOUD_PCS_REQUIRED_MSG]
                allGDrive && res.succeeded > 0 -> buildString {
                    append(sEnd[Str.MOVED_GDRIVE_TRASH])
                    if (items.size > 1) append(sEnd.format(Str.ITEMS_PARENS, sEnd.itemsCount(res.succeeded)))
                    if (res.failed.isNotEmpty()) append(sEnd.format(Str.FAILED_PARENS, res.failed.size))
                }
                allICloud && res.succeeded > 0 -> buildString {
                    append(sEnd[Str.MOVED_ICLOUD_TRASH])
                    if (items.size > 1) append(sEnd.format(Str.ITEMS_PARENS, sEnd.itemsCount(res.succeeded)))
                    if (res.failed.isNotEmpty()) append(sEnd.format(Str.FAILED_PARENS, res.failed.size))
                }
                else -> buildString {
                    append(sEnd.format(Str.DELETED_ITEMS, sEnd.itemsCount(res.succeeded)))
                    if (res.failed.isNotEmpty()) append(sEnd.format(Str.FAILED_PARENS, res.failed.size))
                }
            }
            OperationRunOutcome(
                message = msg,
                errorSummary = firstFailed?.second,
                reauthGDriveServerId = expiredServerId,
                reauthICloudServerId = expiredICloudId,
                pcsICloudRequest = pcsICloudReq,
            )
        }
    }

    fun compressItemsToZip(
        context: Context,
        items: List<VfsPath>,
        destinationDir: VfsPath,
        archiveName: String,
        compressionLevel: Int,
    ): String {
        require(items.isNotEmpty()) { "No items to compress" }
        val appContext = context.applicationContext ?: context
        val finalZipName = if (archiveName.endsWith(".zip", ignoreCase = true)) archiveName else "$archiveName.zip"
        val sStart = AppI18n.current()
        return operationRegistry.enqueue(
            context = appContext,
            kind = OperationKind.COMPRESS,
            title = sStart.format(Str.COMPRESSING_ZIP, finalZipName),
            retryAction = {
                compressItemsToZip(appContext, items, destinationDir, archiveName, compressionLevel)
            },
        ) { _, sink ->
            val created = zipArchiver.compress(
                items = items,
                dstDir = destinationDir,
                archiveName = finalZipName,
                level = compressionLevel,
                sink = sink,
            )
            onDirectoryInvalidated(destinationDir)
            val sEnd = AppI18n.current()
            OperationRunOutcome(
                message = sEnd.format(Str.CREATED_ARCHIVE, created.displayName),
                destinationToOpen = created,
                openLabel = sEnd[Str.OPEN],
            )
        }
    }

    fun extractArchive(
        context: Context,
        zipPath: VfsPath,
        destinationDir: VfsPath,
        createSubfolderName: String?,
        selectedEntries: Set<String>? = null,
        overwrite: Boolean = false,
        allowBombOverride: Boolean = false,
    ): String {
        val appContext = context.applicationContext ?: context
        val sStart = AppI18n.current()
        return operationRegistry.enqueue(
            context = appContext,
            kind = OperationKind.EXTRACT,
            title = sStart.format(Str.EXTRACTING_ZIP, zipPath.displayName),
            retryAction = {
                extractArchive(appContext, zipPath, destinationDir, createSubfolderName, selectedEntries, overwrite, allowBombOverride)
            },
        ) { _, sink ->
            val actualDest = if (!createSubfolderName.isNullOrBlank()) {
                val existingNames = runCatching {
                    fileSystem.list(destinationDir, includeHidden = true).map { it.name }.toSet()
                }.getOrDefault(emptySet())
                val folderName = if (overwrite) {
                    createSubfolderName
                } else {
                    PathUtils.uniqueName(createSubfolderName, existingNames, isDirectory = true)
                }
                val existingChild = fileSystem.child(destinationDir, folderName)
                if (fileSystem.stat(existingChild)?.isDirectory == true) {
                    existingChild
                } else {
                    fileSystem.createDirectory(destinationDir, folderName)
                }
            } else {
                destinationDir
            }

            val format = ArchiveFormat.sniff(fileSystem, zipPath)
            val res = if (format == ArchiveFormat.RAR) {
                val rar = rarArchiver ?: throw IOException("RAR extractor unavailable")
                rar.extract(
                    rar = zipPath,
                    dstDir = actualDest,
                    entries = selectedEntries,
                    overwrite = overwrite,
                    allowLargeArchive = allowBombOverride,
                    sink = sink,
                )
            } else {
                zipArchiver.extract(
                    zip = zipPath,
                    dstDir = actualDest,
                    entries = selectedEntries,
                    overwrite = overwrite,
                    allowLargeArchive = allowBombOverride,
                    sink = sink,
                )
            }
            mediaScanNotifier.rescanFiles(listOf(actualDest))
            onDirectoryInvalidated(actualDest)
            val sEnd = AppI18n.current()
            val unsafeNote = when (res.unsafeEntriesSkipped) {
                0 -> ""
                1 -> sEnd[Str.UNSAFE_SKIPPED_SINGLE]
                else -> sEnd.format(Str.UNSAFE_SKIPPED_PLURAL, res.unsafeEntriesSkipped)
            }
            OperationRunOutcome(
                message = sEnd.format(Str.EXTRACTED_FILES, sEnd.filesCount(res.extractedFiles), unsafeNote),
                destinationToOpen = actualDest,
                openLabel = sEnd[Str.OPEN],
                unsafeSkipped = res.unsafeEntriesSkipped,
            )
        }
    }

    fun exportRemoteDocument(
        context: Context,
        path: VfsPath.GDrive,
        formatId: String,
        destinationDir: VfsPath,
    ): String {
        val gdrive = googleDriveFileSystem
            ?: throw IOException("Google Drive backend unavailable")
        val allFormats = WORKSPACE_EXPORT_FORMATS.values.flatten()
        val chosenFormat = allFormats.firstOrNull { it.id.equals(formatId, ignoreCase = true) }
            ?: throw IllegalArgumentException("Unsupported export format: $formatId")
        val appContext = context.applicationContext ?: context
        val title = "Exporting ${path.displayName} (${chosenFormat.fileExtension.uppercase()})"
        return operationRegistry.enqueue(
            context = appContext,
            kind = OperationKind.EXPORT,
            title = title,
            retryAction = { exportRemoteDocument(appContext, path, formatId, destinationDir) },
        ) { opId, sink ->
            val (baseName, input) = gdrive.openWorkspaceExportInput(path, chosenFormat.mimeType)
            val desiredName = "${baseName.removeSuffix(".${chosenFormat.fileExtension}")}.${chosenFormat.fileExtension}"
            val existingNames = runCatching {
                fileSystem.list(destinationDir, includeHidden = true).mapTo(HashSet()) { it.name }
            }.getOrDefault(HashSet())
            val uniqueName = PathUtils.uniqueName(desiredName, existingNames, isDirectory = false)
            val targetPath = fileSystem.createFile(destinationDir, uniqueName, chosenFormat.mimeType)
            var bytes = 0L
            input.use { ins ->
                fileSystem.openOutput(targetPath, append = false).useAbortable(shouldAbort = { sink.isCancelled() }) { out ->
                    val buf = ByteArray(64 * 1024)
                    while (true) {
                        if (sink.isCancelled()) break
                        val n = ins.read(buf)
                        if (n < 0) break
                        if (n > 0) {
                            out.write(buf, 0, n)
                            bytes += n
                            sink.onProgress(
                                OperationProgress(
                                    id = opId,
                                    kind = OperationKind.EXPORT,
                                    title = title,
                                    currentItem = uniqueName,
                                    processedItems = 0,
                                    totalItems = 1,
                                    processedBytes = bytes,
                                    totalBytes = -1L,
                                ),
                            )
                        }
                    }
                    out.flush()
                }
            }
            if (sink.isCancelled()) {
                runCatching { fileSystem.delete(targetPath) }
                return@enqueue OperationRunOutcome(message = "Export cancelled")
            }
            mediaScanNotifier.rescanFiles(listOf(targetPath))
            onDirectoryInvalidated(destinationDir)
            OperationRunOutcome(
                message = "Exported $uniqueName",
                destinationToOpen = destinationDir,
                openLabel = AppI18n.current()[Str.OPEN],
            )
        }
    }

    private fun buildInteractiveConflictResolver(): ConflictResolver {
        var stickyResolution: ConflictResolution? = null
        return ConflictResolver { src, existing ->
            if (!settingsRepository.settings.value.confirmOverwrite) {
                return@ConflictResolver ConflictResolution.OVERWRITE
            }
            stickyResolution?.let { return@ConflictResolver it }
            val def = CompletableDeferred<Pair<ConflictResolution, Boolean>>()
            val prompt = ActiveConflictPrompt(
                conflictId = UUID.randomUUID().toString(),
                source = src,
                existing = existing,
                deferred = def,
            )
            _conflictPrompt.value = prompt
            try {
                val (choice, applyAll) = def.await()
                if (applyAll) {
                    stickyResolution = choice
                }
                choice
            } finally {
                if (_conflictPrompt.value?.conflictId == prompt.conflictId) {
                    _conflictPrompt.value = null
                }
            }
        }
    }
}
