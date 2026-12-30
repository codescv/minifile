package com.minifile.explorer.core.vfs

import java.io.IOException
import java.io.InputStream
import java.io.OutputStream

/**
 * Optional marker for [OutputStream] implementations (such as remote uploads) that stage bytes
 * and commit on [OutputStream.close]. Calling [abortWithoutCommit] discards staged bytes and
 * turns a subsequent [OutputStream.close] into a no-op so failed or cancelled overwrites never
 * upload truncated content or trash the original remote file.
 */
interface AbortableOutputStream {
    fun abortWithoutCommit()
}

/**
 * Thrown by a [FileSystem] backend (such as iCloud Drive) when the remote service rejects a
 * 0-byte upload. Batch copy operations skip such files with a warning instead of aborting the batch.
 */
open class EmptyFileUnsupportedException(message: String, cause: Throwable? = null) : IOException(message, cause)

/**
 * Runs [block] on this [OutputStream], invoking [AbortableOutputStream.abortWithoutCommit] before
 * [OutputStream.close] if [block] throws, exits via a non-local `return`, or [shouldAbort] returns
 * `true` on normal completion.
 */
inline fun <T : OutputStream, R> T.useAbortable(
    shouldAbort: () -> Boolean = { false },
    block: (T) -> R,
): R {
    var completed = false
    try {
        val result = block(this)
        completed = !shouldAbort()
        return result
    } finally {
        if (!completed) {
            runCatching { (this as? AbortableOutputStream)?.abortWithoutCommit() }
            runCatching { close() }
        } else {
            close()
        }
    }
}

interface FileSystem {
    fun supports(path: VfsPath): Boolean
    suspend fun stat(path: VfsPath): VfsNode?
    suspend fun list(dir: VfsPath, includeHidden: Boolean): List<VfsNode>
    suspend fun child(dir: VfsPath, name: String): VfsPath
    suspend fun parent(path: VfsPath): VfsPath?
    suspend fun exists(path: VfsPath): Boolean
    suspend fun createDirectory(dir: VfsPath, name: String): VfsPath
    suspend fun createFile(
        dir: VfsPath,
        name: String,
        mime: String = "application/octet-stream",
    ): VfsPath

    suspend fun delete(path: VfsPath): Boolean
    /**
     * Discards an uncommitted in-memory placeholder created by [createFile] without ever deleting
     * or trashing an existing remote file. Default no-op for backends that do not stage placeholders.
     */
    suspend fun discardPendingCreate(path: VfsPath) = Unit
    suspend fun rename(path: VfsPath, newName: String): VfsPath
    suspend fun moveWithinSameBackend(src: VfsPath, dstDir: VfsPath): VfsPath?
    fun openInput(path: VfsPath, offset: Long = 0L): InputStream
    fun openOutput(path: VfsPath, append: Boolean = false): OutputStream
    suspend fun setLastModified(path: VfsPath, epochMs: Long): Boolean
    suspend fun space(path: VfsPath): Pair<Long, Long>?
}

class FileSystemRepository(
    private val backends: List<FileSystem>,
) : FileSystem {

    private fun backendFor(path: VfsPath): FileSystem =
        backends.firstOrNull { it.supports(path) }
            ?: throw IllegalArgumentException("No FileSystem backend supports $path")

    override fun supports(path: VfsPath): Boolean =
        backends.any { it.supports(path) }

    override suspend fun stat(path: VfsPath): VfsNode? =
        backendFor(path).stat(path)

    override suspend fun list(dir: VfsPath, includeHidden: Boolean): List<VfsNode> =
        backendFor(dir).list(dir, includeHidden)

    override suspend fun child(dir: VfsPath, name: String): VfsPath =
        backendFor(dir).child(dir, name)

    override suspend fun parent(path: VfsPath): VfsPath? =
        backendFor(path).parent(path)

    override suspend fun exists(path: VfsPath): Boolean =
        backendFor(path).exists(path)

    override suspend fun createDirectory(dir: VfsPath, name: String): VfsPath =
        backendFor(dir).createDirectory(dir, name)

    override suspend fun createFile(dir: VfsPath, name: String, mime: String): VfsPath =
        backendFor(dir).createFile(dir, name, mime)

    override suspend fun delete(path: VfsPath): Boolean =
        backendFor(path).delete(path)

    override suspend fun discardPendingCreate(path: VfsPath) =
        backendFor(path).discardPendingCreate(path)

    override suspend fun rename(path: VfsPath, newName: String): VfsPath =
        backendFor(path).rename(path, newName)

    override suspend fun moveWithinSameBackend(src: VfsPath, dstDir: VfsPath): VfsPath? {
        val srcBackend = backendFor(src)
        val dstBackend = backendFor(dstDir)
        if (srcBackend !== dstBackend) return null
        return srcBackend.moveWithinSameBackend(src, dstDir)
    }

    override fun openInput(path: VfsPath, offset: Long): InputStream =
        backendFor(path).openInput(path, offset)

    override fun openOutput(path: VfsPath, append: Boolean): OutputStream =
        backendFor(path).openOutput(path, append)

    override suspend fun setLastModified(path: VfsPath, epochMs: Long): Boolean =
        backendFor(path).setLastModified(path, epochMs)

    override suspend fun space(path: VfsPath): Pair<Long, Long>? =
        backendFor(path).space(path)
}
