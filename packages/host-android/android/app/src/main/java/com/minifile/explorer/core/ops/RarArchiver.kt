package com.minifile.explorer.core.ops

import com.minifile.explorer.core.ops.rar.RarArchiveReader
import com.minifile.explorer.core.ops.rar.RarByteArena
import com.minifile.explorer.core.ops.rar.RarEntry
import com.minifile.explorer.core.vfs.FileSystem
import com.minifile.explorer.core.vfs.VfsPath
import kotlinx.coroutines.runBlocking
import java.io.File
import java.io.IOException

/**
 * VFS-backed RAR4/RAR5 lister and extractor delegating path sanitization, symlink skipping,
 * conflict checks, and bomb protection to [ArchiveEntryWriter].
 */
class RarArchiver(
    private val fs: FileSystem,
    private val maxEntries: Int = 200_000,
    private val maxExpansionRatio: Long = 20L,
    private val bombBytesThreshold: Long = 2L * 1024 * 1024 * 1024,
    private val scratchDir: File? = null,
) {
    fun cleanupStaleTempFiles() {
        RarByteArena.cleanupStaleTempFiles(scratchDir)
    }
    private val entryWriter = ArchiveEntryWriter(
        fs = fs,
        maxEntries = maxEntries,
        maxExpansionRatio = maxExpansionRatio,
        bombBytesThreshold = bombBytesThreshold,
    )

    suspend fun listEntries(rar: VfsPath): List<ZipEntryInfo> {
        val reader = createReader(rar)
        return reader.list().map { it.toZipEntryInfo() }
    }

    suspend fun extract(
        rar: VfsPath,
        dstDir: VfsPath,
        entries: Set<String>? = null,
        overwrite: Boolean = false,
        allowLargeArchive: Boolean = false,
        sink: ProgressSink = ProgressSink.NOOP,
    ): ExtractResult {
        val archiveNode = fs.stat(rar) ?: throw IOException("Archive not found: ${rar.displayName}")
        val dstNode = fs.stat(dstDir)
        if (dstNode == null || !dstNode.isDirectory) {
            throw IOException("Destination directory does not exist: ${dstDir.displayName}")
        }

        val state = ArchiveEntryWriter.ExtractionState(
            archiveSize = archiveNode.size,
            allowLargeArchive = allowLargeArchive,
            checkExpansionRatio = false,
        )
        val reader = createReader(rar)
        var cancelled = false
        reader.extract(
            want = { entry ->
                if (sink.isCancelled()) {
                    cancelled = true
                    false
                } else {
                    entryWriter.matchesSelection(entry.name, entries)
                }
            },
            visitor = { entry, stream ->
                if (sink.isCancelled()) {
                    cancelled = true
                    return@extract
                }
                if (entry.isSymlink) {
                    state.unsafeSkipped++
                    return@extract
                }
                runBlocking {
                    entryWriter.processEntry(
                        rawName = entry.name,
                        isDirectory = entry.isDirectory,
                        lastModified = entry.mtimeMs,
                        contentStream = stream,
                        dstDir = dstDir,
                        overwrite = overwrite,
                        state = state,
                        sink = sink,
                        progressId = "rar-extract",
                    )
                }
            },
        )
        return state.toResult(cancelled = cancelled || sink.isCancelled())
    }

    private suspend fun createReader(rar: VfsPath): RarArchiveReader {
        val parent = fs.parent(rar)
        val openedName = rar.displayName
        val siblingCache = HashMap<String, VfsPath?>()
        siblingCache[openedName] = rar

        suspend fun resolveSibling(name: String): VfsPath? {
            if (name in siblingCache) return siblingCache[name]
            val p = parent ?: return null
            val child = fs.child(p, name)
            val exists = fs.stat(child) != null
            val resolved = if (exists) child else null
            siblingCache[name] = resolved
            return resolved
        }

        return RarArchiveReader(
            openedVolumeName = openedName,
            openVolume = { name, offset ->
                val path = runBlocking { resolveSibling(name) } ?: return@RarArchiveReader null
                fs.openInput(path, offset)
            },
            volumeExists = { name ->
                runBlocking { resolveSibling(name) != null }
            },
            maxEntries = maxEntries,
            scratchDir = scratchDir,
        )
    }

    private fun RarEntry.toZipEntryInfo(): ZipEntryInfo = ZipEntryInfo(
        name = name,
        isDirectory = isDirectory,
        size = unpackedSize,
        compressedSize = packedSize,
        lastModified = mtimeMs.coerceAtLeast(0L),
        isEncrypted = encrypted,
        isSymlink = isSymlink,
    )
}
