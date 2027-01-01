// Decoding algorithm derived from libarchive (https://github.com/libarchive/libarchive), BSD-2-Clause. See THIRD_PARTY_NOTICES.md.
package com.minifile.explorer.core.ops.rar

import java.io.Closeable
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.nio.MappedByteBuffer
import java.nio.channels.FileChannel
import java.util.Locale
import kotlin.math.min

/**
 * Dual-mode byte arena for RAR sliding windows and PPMd heaps.
 *
 * Small allocations (`<= HEAP_THRESHOLD_BYTES`) live on the JVM heap for minimal overhead.
 * Larger allocations (e.g. 32 MiB–4 GiB RAR5 dictionaries or 32–256 MiB RAR4 PPMd heaps)
 * use demand-paged, sparse file-backed [MappedByteBuffer] chunks so they consume zero
 * ART/JVM Java heap and let the OS page out cold dictionary pages under memory pressure.
 */
internal class RarByteArena private constructor(
    val size: Long,
    private var heap: ByteArray?,
    private var singleMap: MappedByteBuffer?,
    private var chunks: Array<MappedByteBuffer>?,
    private var raf: RandomAccessFile?,
    private var backingFile: File?,
    private val isSharedMap: Boolean,
) : Closeable {
    val isOffHeap: Boolean
        get() = heap == null

    private var closed = false

    fun getByte(pos: Long): Byte {
        heap?.let { return it[pos.toInt()] }
        singleMap?.let { return it.get(pos.toInt()) }
        val c = chunks!!
        return c[(pos ushr CHUNK_SHIFT).toInt()].get((pos and CHUNK_MASK).toInt())
    }

    fun setByte(pos: Long, value: Byte) {
        heap?.let { it[pos.toInt()] = value; return }
        singleMap?.let { it.put(pos.toInt(), value); return }
        val c = chunks!!
        c[(pos ushr CHUNK_SHIFT).toInt()].put((pos and CHUNK_MASK).toInt(), value)
    }

    fun getByte(pos: Int): Byte {
        heap?.let { return it[pos] }
        singleMap?.let { return it.get(pos) }
        return getByte(pos.toLong() and 0xFFFFFFFFL)
    }

    fun setByte(pos: Int, value: Byte) {
        heap?.let { it[pos] = value; return }
        singleMap?.let { it.put(pos, value); return }
        setByte(pos.toLong() and 0xFFFFFFFFL, value)
    }

    /**
     * LZSS match copy within a power-of-2 ring buffer (`size == mask + 1`).
     * Dispatches once per match rather than per byte to keep decompression hot loops fast.
     */
    fun copyMatch(writePos: Long, dist: Long, matchLen: Int, mask: Long) {
        var wp = writePos
        var rp = wp - dist
        val h = heap
        if (h != null) {
            val m = mask.toInt()
            for (i in 0 until matchLen) {
                h[(wp.toInt()) and m] = h[(rp.toInt()) and m]
                wp++
                rp++
            }
            return
        }
        val sm = singleMap
        if (sm != null) {
            val m = mask.toInt()
            for (i in 0 until matchLen) {
                sm.put(wp.toInt() and m, sm.get(rp.toInt() and m))
                wp++
                rp++
            }
            return
        }
        val c = chunks!!
        for (i in 0 until matchLen) {
            val rIdx = rp and mask
            val wIdx = wp and mask
            val b = c[(rIdx ushr CHUNK_SHIFT).toInt()].get((rIdx and CHUNK_MASK).toInt())
            c[(wIdx ushr CHUNK_SHIFT).toInt()].put((wIdx and CHUNK_MASK).toInt(), b)
            wp++
            rp++
        }
    }

    /**
     * Copies [count] bytes from ring buffer starting at [startPos] into [dst] at [dstOff].
     */
    fun copyOut(startPos: Long, mask: Long, dst: ByteArray, dstOff: Int, count: Int) {
        if (count <= 0) return
        val h = heap
        if (h != null) {
            val startIdx = (startPos and mask).toInt()
            val first = min(count, h.size - startIdx)
            System.arraycopy(h, startIdx, dst, dstOff, first)
            if (first < count) {
                System.arraycopy(h, 0, dst, dstOff + first, count - first)
            }
            return
        }
        val sm = singleMap
        if (sm != null) {
            val winSize = size.toInt()
            val startIdx = (startPos and mask).toInt()
            val first = min(count, winSize - startIdx)
            val dup = sm.duplicate()
            dup.position(startIdx)
            dup.get(dst, dstOff, first)
            if (first < count) {
                dup.position(0)
                dup.get(dst, dstOff + first, count - first)
            }
            return
        }
        val c = chunks!!
        var rem = count
        var outOff = dstOff
        var pos = startPos and mask
        while (rem > 0) {
            val chunkIdx = (pos ushr CHUNK_SHIFT).toInt()
            val chunkOff = (pos and CHUNK_MASK).toInt()
            val chunkCap = c[chunkIdx].capacity()
            val take = min(rem, chunkCap - chunkOff)
            val dup = c[chunkIdx].duplicate()
            dup.position(chunkOff)
            dup.get(dst, outOff, take)
            outOff += take
            rem -= take
            pos = (pos + take.toLong()) and mask
        }
    }

    /**
     * Copies [count] bytes from [src] at [srcOff] into ring buffer starting at [startPos].
     */
    fun copyIn(startPos: Long, mask: Long, src: ByteArray, srcOff: Int, count: Int) {
        if (count <= 0) return
        val h = heap
        if (h != null) {
            val startIdx = (startPos and mask).toInt()
            val first = min(count, h.size - startIdx)
            System.arraycopy(src, srcOff, h, startIdx, first)
            if (first < count) {
                System.arraycopy(src, srcOff + first, h, 0, count - first)
            }
            return
        }
        val sm = singleMap
        if (sm != null) {
            val winSize = size.toInt()
            val startIdx = (startPos and mask).toInt()
            val first = min(count, winSize - startIdx)
            val dup = sm.duplicate()
            dup.position(startIdx)
            dup.put(src, srcOff, first)
            if (first < count) {
                dup.position(0)
                dup.put(src, srcOff + first, count - first)
            }
            return
        }
        val c = chunks!!
        var rem = count
        var inOff = srcOff
        var pos = startPos and mask
        while (rem > 0) {
            val chunkIdx = (pos ushr CHUNK_SHIFT).toInt()
            val chunkOff = (pos and CHUNK_MASK).toInt()
            val chunkCap = c[chunkIdx].capacity()
            val take = min(rem, chunkCap - chunkOff)
            val dup = c[chunkIdx].duplicate()
            dup.position(chunkOff)
            dup.put(src, inOff, take)
            inOff += take
            rem -= take
            pos = (pos + take.toLong()) and mask
        }
    }

    /**
     * Copies [len] bytes from this ring buffer to [target] ring buffer in bulk blocks.
     */
    fun copyRingHistoryTo(
        target: RarByteArena,
        startPos: Long,
        srcMask: Long,
        dstMask: Long,
        len: Long,
    ) {
        if (len <= 0L) return
        val tmp = ByteArray(64 * 1024)
        var copied = 0L
        while (copied < len) {
            val step = min(tmp.size.toLong(), len - copied).toInt()
            val pos = startPos + copied
            copyOut(pos, srcMask, tmp, 0, step)
            target.copyIn(pos, dstMask, tmp, 0, step)
            copied += step
        }
    }

    /**
     * Linear copy inside the arena (used by PPMd7 allocator, `<= 256 MiB`).
     */
    fun copyWithin(srcOff: Int, dstOff: Int, len: Int) {
        if (len <= 0 || srcOff == dstOff) return
        val h = heap
        if (h != null) {
            System.arraycopy(h, srcOff, h, dstOff, len)
            return
        }
        val sm = singleMap
        if (sm != null) {
            if (dstOff < srcOff || dstOff >= srcOff + len) {
                for (i in 0 until len) {
                    sm.put(dstOff + i, sm.get(srcOff + i))
                }
            } else {
                for (i in len - 1 downTo 0) {
                    sm.put(dstOff + i, sm.get(srcOff + i))
                }
            }
            return
        }
        if (dstOff < srcOff || dstOff >= srcOff + len) {
            for (i in 0 until len) {
                setByte((dstOff + i).toLong(), getByte((srcOff + i).toLong()))
            }
        } else {
            for (i in len - 1 downTo 0) {
                setByte((dstOff + i).toLong(), getByte((srcOff + i).toLong()))
            }
        }
    }

    /**
     * Resets the first [maxWritten] bytes back to zero so the arena can be reused across
     * non-solid entries without allocating new VMAs.
     *
     * For large `MAP_SHARED` arenas, truncating the backing file to 0 and re-extending it to
     * [size] drops page-cache pages and disk blocks in O(1) while preserving the existing mapping.
     */
    fun resetToZero(maxWritten: Long) {
        val dirty = min(maxWritten, size)
        if (dirty <= 0L) return
        val h = heap
        if (h != null) {
            h.fill(0, 0, dirty.toInt())
            return
        }
        val r = raf
        if (isSharedMap && r != null && dirty > ZERO_IN_PLACE_THRESHOLD_BYTES) {
            try {
                r.channel.truncate(0L)
                r.setLength(size)
                return
            } catch (_: IOException) {
                // Fall through to in-place zeroing if truncate/extend is unsupported.
            }
        }
        // In-place bulk zeroing of only the dirty prefix [0, dirty).
        val zeroBuf = ByteArray(64 * 1024)
        var pos = 0L
        val mask = size - 1L
        val isPow2 = (size and mask) == 0L
        while (pos < dirty) {
            val step = min(zeroBuf.size.toLong(), dirty - pos).toInt()
            if (isPow2) {
                copyIn(pos, mask, zeroBuf, 0, step)
            } else {
                val sm = singleMap
                if (sm != null) {
                    val dup = sm.duplicate()
                    dup.position(pos.toInt())
                    dup.put(zeroBuf, 0, step)
                } else {
                    for (i in 0 until step) setByte(pos + i, 0)
                }
            }
            pos += step
        }
    }

    override fun close() {
        if (closed) return
        closed = true
        // Clear buffer references first so no code can access the mapping after truncation.
        heap = null
        singleMap = null
        chunks = null
        val r = raf
        raf = null
        val f = backingFile
        backingFile = null
        if (r != null) {
            try {
                // Immediately releases page cache pages and any allocated disk blocks on Linux/Android.
                r.channel.truncate(0L)
            } catch (_: Throwable) {
                // Best effort
            }
            try {
                r.close()
            } catch (_: Throwable) {
                // Best effort
            }
        }
        if (f != null) {
            try {
                f.delete()
            } catch (_: Throwable) {
                // Best effort
            }
        }
    }

    companion object {
        const val HEAP_THRESHOLD_BYTES: Long = 16L * 1024L * 1024L
        private const val ZERO_IN_PLACE_THRESHOLD_BYTES: Long = 4L * 1024L * 1024L
        private const val CHUNK_SHIFT = 30 // 1 GiB chunks (<= Int.MAX_VALUE)
        private const val CHUNK_SIZE: Long = 1L shl CHUNK_SHIFT
        private const val CHUNK_MASK: Long = CHUNK_SIZE - 1L
        private const val DISK_SAFETY_MARGIN_BYTES: Long = 256L * 1024L * 1024L
        private const val MAX_PRIVATE_FALLBACK_BYTES: Long = 256L * 1024L * 1024L
        private const val TEMP_PREFIX = "minifile-rar-win-"
        private const val TEMP_SUFFIX = ".tmp"

        fun allocate(
            size: Long,
            scratchDir: File? = null,
            forceOffHeap: Boolean = false,
        ): RarByteArena {
            require(size > 0L) { "Arena size must be positive: $size" }
            if (!forceOffHeap && size <= HEAP_THRESHOLD_BYTES && size <= Int.MAX_VALUE) {
                try {
                    return RarByteArena(
                        size = size,
                        heap = ByteArray(size.toInt()),
                        singleMap = null,
                        chunks = null,
                        raf = null,
                        backingFile = null,
                        isSharedMap = false,
                    )
                } catch (_: OutOfMemoryError) {
                    // Fall through to off-heap mmap instead of failing under JVM heap pressure.
                }
            }
            return allocateOffHeap(size, scratchDir)
        }

        private fun allocateOffHeap(size: Long, scratchDir: File?): RarByteArena {
            val dir = resolveScratchDir(scratchDir)
            val usable = try {
                dir.usableSpace
            } catch (_: Throwable) {
                0L
            }
            val mapMode = when {
                usable >= size + DISK_SAFETY_MARGIN_BYTES -> FileChannel.MapMode.READ_WRITE
                size <= MAX_PRIVATE_FALLBACK_BYTES -> FileChannel.MapMode.PRIVATE
                else -> throw RarUnsupportedException(
                    "Dictionary too large for this device (requires ${formatSize(size)}, free storage ${formatSize(usable)})",
                )
            }
            val shared = mapMode == FileChannel.MapMode.READ_WRITE

            var file: File? = null
            var raf: RandomAccessFile? = null
            try {
                file = File.createTempFile(TEMP_PREFIX, TEMP_SUFFIX, dir)
                raf = RandomAccessFile(file, "rw")
                // Unlink immediately on POSIX/Android so even SIGKILL leaves zero orphaned temp files.
                val unlinked = runCatching { file.delete() }.getOrDefault(false)
                val trackedFile = if (unlinked) null else file
                raf.setLength(size)
                val ch = raf.channel
                if (size <= CHUNK_SIZE) {
                    val map = ch.map(mapMode, 0L, size)
                    return RarByteArena(
                        size = size,
                        heap = null,
                        singleMap = map,
                        chunks = null,
                        raf = raf,
                        backingFile = trackedFile,
                        isSharedMap = shared,
                    )
                }
                val numChunks = ((size + CHUNK_SIZE - 1L) ushr CHUNK_SHIFT).toInt()
                val mapped = Array(numChunks) { i ->
                    val off = i.toLong() shl CHUNK_SHIFT
                    val len = min(CHUNK_SIZE, size - off)
                    ch.map(mapMode, off, len)
                }
                return RarByteArena(
                    size = size,
                    heap = null,
                    singleMap = null,
                    chunks = mapped,
                    raf = raf,
                    backingFile = trackedFile,
                    isSharedMap = shared,
                )
            } catch (e: RarUnsupportedException) {
                cleanupFailed(raf, file)
                throw e
            } catch (e: OutOfMemoryError) {
                cleanupFailed(raf, file)
                throw RarUnsupportedException("Dictionary too large for this device (${formatSize(size)})")
            } catch (e: IOException) {
                cleanupFailed(raf, file)
                val detail = e.message?.takeIf { it.isNotBlank() }
                val suffix = if (detail != null) ": $detail" else ""
                throw RarUnsupportedException("Dictionary too large for this device (${formatSize(size)}$suffix)")
            } catch (e: RuntimeException) {
                cleanupFailed(raf, file)
                val detail = e.message?.takeIf { it.isNotBlank() }
                val suffix = if (detail != null) ": $detail" else ""
                throw RarUnsupportedException("Dictionary too large for this device (${formatSize(size)}$suffix)")
            }
        }

        private fun resolveScratchDir(scratchDir: File?): File {
            if (scratchDir != null) {
                if (scratchDir.isDirectory || scratchDir.mkdirs()) {
                    return scratchDir
                }
            }
            val tmp = File(System.getProperty("java.io.tmpdir") ?: "/tmp")
            tmp.mkdirs()
            return tmp
        }

        private fun cleanupFailed(raf: RandomAccessFile?, file: File?) {
            try {
                raf?.channel?.truncate(0L)
            } catch (_: Throwable) {
            }
            try {
                raf?.close()
            } catch (_: Throwable) {
            }
            try {
                file?.delete()
            } catch (_: Throwable) {
            }
        }

        fun cleanupStaleTempFiles(dir: File?) {
            val target = dir ?: return
            val files = target.listFiles() ?: return
            for (f in files) {
                if (f.isFile && f.name.startsWith(TEMP_PREFIX) && f.name.endsWith(TEMP_SUFFIX)) {
                    runCatching { f.delete() }
                }
            }
        }

        fun formatSize(bytes: Long): String {
            val gib = 1L shl 30
            val mib = 1L shl 20
            val kib = 1L shl 10
            return when {
                bytes >= gib && bytes % gib == 0L -> "${bytes / gib} GB"
                bytes >= gib -> String.format(Locale.US, "%.1f GB", bytes.toDouble() / gib)
                bytes >= mib && bytes % mib == 0L -> "${bytes / mib} MB"
                bytes >= mib -> String.format(Locale.US, "%.1f MB", bytes.toDouble() / mib)
                bytes >= kib -> "${bytes / kib} KB"
                else -> "$bytes B"
            }
        }
    }
}
