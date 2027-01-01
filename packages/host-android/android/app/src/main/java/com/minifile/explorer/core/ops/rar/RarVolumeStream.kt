package com.minifile.explorer.core.ops.rar

import java.io.Closeable
import java.io.IOException
import java.io.InputStream

/**
 * Position-tracking stream over a single RAR volume with fast reopen-skip for large jumps.
 */
internal class RarVolumeStream(
    val volumeName: String,
    private val opener: (offset: Long) -> InputStream?,
    initialOffset: Long = 0L,
) : Closeable {
    private var stream: InputStream? = null
    private val scratch = ByteArray(64 * 1024)
    var position: Long = initialOffset
        private set

    init {
        stream = opener(initialOffset) ?: throw RarMissingVolumeException(volumeName)
    }

    private fun current(): InputStream = stream ?: throw RarCorruptException("Volume stream closed: $volumeName")

    fun read(dst: ByteArray, off: Int = 0, len: Int = dst.size - off): Int {
        if (len <= 0) return 0
        val n = current().read(dst, off, len)
        if (n > 0) position += n
        return n
    }

    fun readByteOrEof(): Int {
        val b = current().read()
        if (b >= 0) position++
        return b
    }

    fun readFullyOrNull(dst: ByteArray, off: Int = 0, len: Int = dst.size - off): Boolean {
        var read = 0
        while (read < len) {
            val n = current().read(dst, off + read, len - read)
            if (n <= 0) {
                return if (read == 0) false else throw RarCorruptException("Unexpected EOF in $volumeName at offset $position")
            }
            read += n
            position += n
        }
        return true
    }

    fun readFully(dst: ByteArray, off: Int = 0, len: Int = dst.size - off) {
        var read = 0
        while (read < len) {
            val n = current().read(dst, off + read, len - read)
            if (n <= 0) {
                throw RarCorruptException("Unexpected EOF in $volumeName at offset $position")
            }
            read += n
            position += n
        }
    }

    fun skipFully(count: Long) {
        if (count <= 0L) return
        val target = position + count
        if (count > REOPEN_SKIP_THRESHOLD) {
            runCatching { stream?.close() }
            stream = opener(target) ?: throw RarMissingVolumeException(volumeName)
            position = target
            return
        }
        var rem = count
        while (rem > 0L) {
            val toRead = minOf(rem, scratch.size.toLong()).toInt()
            val n = current().read(scratch, 0, toRead)
            if (n <= 0) {
                throw RarCorruptException("Unexpected EOF skipping in $volumeName at offset $position")
            }
            rem -= n
            position += n
        }
    }

    fun seekTo(offset: Long) {
        if (offset == position) return
        if (offset > position && offset - position <= REOPEN_SKIP_THRESHOLD) {
            skipFully(offset - position)
            return
        }
        runCatching { stream?.close() }
        stream = opener(offset) ?: throw RarMissingVolumeException(volumeName)
        position = offset
    }

    override fun close() {
        val s = stream
        stream = null
        try {
            s?.close()
        } catch (_: IOException) {
            // ignore close error
        }
    }

    companion object {
        private const val REOPEN_SKIP_THRESHOLD = 1L * 1024L * 1024L
    }
}
