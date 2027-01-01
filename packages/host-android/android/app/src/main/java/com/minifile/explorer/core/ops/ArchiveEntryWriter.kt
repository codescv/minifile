package com.minifile.explorer.core.ops

import com.minifile.explorer.core.model.OperationKind
import com.minifile.explorer.core.model.OperationProgress
import com.minifile.explorer.core.vfs.FileSystem
import com.minifile.explorer.core.vfs.LocalFileSystem
import com.minifile.explorer.core.vfs.PathUtils
import com.minifile.explorer.core.vfs.VfsPath
import com.minifile.explorer.core.vfs.useAbortable
import java.io.File
import java.io.InputStream

/**
 * Shared extraction writer used by both [ZipArchiver] and [RarArchiver] so Zip-Slip defense,
 * symlink skipping, conflict handling, progress reporting, and bomb protection are identical.
 */
internal class ArchiveEntryWriter(
    private val fs: FileSystem,
    private val maxEntries: Int = 200_000,
    private val maxExpansionRatio: Long = 20L,
    private val bombBytesThreshold: Long = 2L * 1024 * 1024 * 1024,
    private val bufferSize: Int = 64 * 1024,
) {
    class ExtractionState(
        val archiveSize: Long,
        val allowLargeArchive: Boolean,
        val checkExpansionRatio: Boolean = true,
    ) {
        var entryCount: Int = 0
        var totalUncompressedBytes: Long = 0L
        var extractedFiles: Int = 0
        var extractedDirs: Int = 0
        var skippedConflicts: Int = 0
        var unsafeSkipped: Int = 0

        fun toResult(cancelled: Boolean): ExtractResult = ExtractResult(
            extractedFiles = extractedFiles,
            extractedDirs = extractedDirs,
            skippedConflicts = skippedConflicts,
            unsafeEntriesSkipped = unsafeSkipped,
            cancelled = cancelled,
        )
    }

    fun matchesSelection(entryName: String, selected: Set<String>?): Boolean {
        if (selected == null) return true
        val clean = entryName.trimEnd('/')
        return selected.any { sel ->
            val cleanSel = sel.trimEnd('/')
            entryName == sel || clean == cleanSel || clean.startsWith("$cleanSel/")
        }
    }

    fun isZipBombTripped(uncompressedBytes: Long, archiveSize: Long, checkRatio: Boolean): Boolean {
        if (uncompressedBytes <= bombBytesThreshold) return false
        if (!checkRatio) return true
        return archiveSize <= 0L || uncompressedBytes > archiveSize * maxExpansionRatio
    }

    suspend fun processEntry(
        rawName: String,
        isDirectory: Boolean,
        lastModified: Long,
        contentStream: InputStream?,
        dstDir: VfsPath,
        overwrite: Boolean,
        state: ExtractionState,
        sink: ProgressSink,
        progressId: String = "zip-extract",
    ) {
        state.entryCount++
        if (!state.allowLargeArchive && state.entryCount > maxEntries) {
            throw ZipBombException("Archive exceeds maximum entry count ($maxEntries)")
        }

        val segments = ZipArchiver.sanitizeEntrySegments(rawName)
        if (segments == null) {
            state.unsafeSkipped++
            return
        }
        if (segments.isEmpty()) {
            return
        }

        val localRootFile = (dstDir as? VfsPath.Local)?.let { File(it.normalized) }
        if (localRootFile != null) {
            var probe = localRootFile
            for (seg in segments) {
                probe = File(probe, seg)
                if (!LocalFileSystem.isInside(probe, localRootFile)) {
                    state.unsafeSkipped++
                    return
                }
            }
        }

        sink.onProgress(
            OperationProgress(
                id = progressId,
                kind = OperationKind.EXTRACT,
                title = "Extracting archive",
                currentItem = segments.joinToString("/"),
                processedItems = state.entryCount,
                processedBytes = state.totalUncompressedBytes,
                unsafeSkipped = state.unsafeSkipped,
            ),
        )

        val parentSegments = if (isDirectory) segments else segments.dropLast(1)
        var currentDir = dstDir
        for (seg in parentSegments) {
            if (localRootFile != null) {
                val candidate = File((currentDir as VfsPath.Local).normalized, seg)
                if (!LocalFileSystem.isInside(candidate, localRootFile)) {
                    state.unsafeSkipped++
                    return
                }
            }
            val next = fs.child(currentDir, seg)
            val stat = fs.stat(next)
            currentDir = if (stat != null) {
                if (!stat.isDirectory) {
                    if (!overwrite) {
                        state.skippedConflicts++
                        return
                    }
                    fs.delete(next)
                    fs.createDirectory(currentDir, seg)
                } else {
                    next
                }
            } else {
                fs.createDirectory(currentDir, seg)
            }
        }

        if (isDirectory) {
            state.extractedDirs++
            if (lastModified > 0L) {
                runCatching { fs.setLastModified(currentDir, lastModified) }
            }
            return
        }

        val fileName = segments.last()
        if (localRootFile != null) {
            val targetFile = File((currentDir as VfsPath.Local).normalized, fileName)
            if (!LocalFileSystem.isInside(targetFile, localRootFile)) {
                state.unsafeSkipped++
                return
            }
        }

        val existingPath = fs.child(currentDir, fileName)
        val existingStat = fs.stat(existingPath)
        if (existingStat != null) {
            if (existingStat.isDirectory || !overwrite) {
                state.skippedConflicts++
                return
            }
        }

        val targetPath = existingStat?.path
            ?: fs.createFile(currentDir, fileName, PathUtils.guessMimeType(fileName))

        var ok = false
        try {
            fs.openOutput(targetPath, append = false).useAbortable(shouldAbort = { sink.isCancelled() }) { out ->
                val buf = ByteArray(bufferSize)
                val stream = contentStream ?: return@useAbortable
                while (true) {
                    if (sink.isCancelled()) return
                    val n = stream.read(buf)
                    if (n < 0) break
                    if (n > 0) {
                        state.totalUncompressedBytes += n
                        if (!state.allowLargeArchive &&
                            isZipBombTripped(state.totalUncompressedBytes, state.archiveSize, state.checkExpansionRatio)
                        ) {
                            throw ZipBombException("Archive exceeded safe expansion threshold (possible zip bomb)")
                        }
                        out.write(buf, 0, n)
                    }
                }
                out.flush()
            }
            ok = true
        } finally {
            if (!ok && existingStat == null) {
                if (targetPath is VfsPath.ICloud) {
                    runCatching { fs.discardPendingCreate(targetPath) }
                } else {
                    runCatching { fs.delete(targetPath) }
                }
            }
        }

        if (lastModified > 0L) {
            runCatching { fs.setLastModified(targetPath, lastModified) }
        }
        state.extractedFiles++
    }
}
