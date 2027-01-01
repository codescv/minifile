// Decoding algorithm derived from libarchive (https://github.com/libarchive/libarchive), BSD-2-Clause. See THIRD_PARTY_NOTICES.md.
package com.minifile.explorer.core.ops.rar

import java.io.File
import java.io.IOException
import java.io.InputStream
import kotlin.math.min

/**
 * Streaming RAR4/RAR5 archive reader with multi-volume stitching, solid group handling,
 * CRC32 verification (checked against the final part of split entries), and hard bounds checks.
 *
 * Only [IOException] subclasses escape [list] and [extract].
 */
class RarArchiveReader(
    openedVolumeName: String,
    private val openVolume: (name: String, offset: Long) -> InputStream?,
    private val volumeExists: (name: String) -> Boolean,
    private val maxEntries: Int = 200_000,
    private val maxMemoryBytes: Long = defaultMaxMemoryBytes(),
    private val scratchDir: File? = null,
) {
    private val resolvedFirstName: String = run {
        val candidateFirst = RarVolumeNaming.firstVolumeName(openedVolumeName)
        if (candidateFirst != openedVolumeName && volumeExists(candidateFirst)) {
            candidateFirst
        } else {
            openedVolumeName
        }
    }

    private data class ArchiveScan(
        val format: Int,
        val isNewStyle: Boolean,
        val entries: List<RarEntry>,
        val totalUnpackedBytes: Long,
        val hasSolidEntries: Boolean,
        val hasUnknownSize: Boolean,
    )

    private var cachedScan: ArchiveScan? = null

    fun list(): List<RarEntry> = wrapErrors {
        scanArchive().entries
    }

    fun extract(
        want: (RarEntry) -> Boolean,
        visitor: (RarEntry, InputStream?) -> Unit,
    ) = wrapErrors {
        val scan = scanArchive()
        val wantedIndices = HashSet<Int>()
        var lastWantedIndex = -1
        for (i in scan.entries.indices) {
            if (want(scan.entries[i])) {
                wantedIndices.add(i)
                lastWantedIndex = i
            }
        }
        if (wantedIndices.isEmpty()) return@wrapErrors

        val format = scan.format
        val rar4Unpacker = if (format == RarFormat.RAR4) Rar29Unpacker(maxMemoryBytes, scratchDir) else null
        val rar5Unpacker = if (format == RarFormat.RAR5) Rar5Unpacker(maxMemoryBytes, scratchDir) else null
        val solidWindowHint = if (scan.hasUnknownSize) -1L else scan.totalUnpackedBytes.coerceAtLeast(256L * 1024L)

        var volumeIndex = 0
        var currentVolName = resolvedFirstName
        var newStyle = scan.isNewStyle
        var stream: RarVolumeStream? = null
        var entryIndex = -1
        var anySolidSeen = false
        val discardBuf = ByteArray(32 * 1024)

        try {
            stream = openAndSkipSignature(currentVolName, format)
            while (true) {
                val activeStream = stream!!
                if (entryIndex >= lastWantedIndex && lastWantedIndex >= 0) break

                val block = RarHeaderReader.readNextBlock(format, activeStream)
                if (block == null) {
                    // Implicit volume transition if no ENDARC was found
                    break
                }

                when (block) {
                    is RarParsedBlock.Main -> {
                        if (format == RarFormat.RAR4) {
                            newStyle = block.header.isNewNumbering
                        }
                        activeStream.seekTo(block.nextOffset)
                    }
                    is RarParsedBlock.EndArc -> {
                        if (!block.hasNextVolume) return@wrapErrors
                        activeStream.close()
                        stream = null
                        volumeIndex++
                        currentVolName = RarVolumeNaming.volumeName(resolvedFirstName, volumeIndex, newStyle)
                        if (!volumeExists(currentVolName)) {
                            throw RarMissingVolumeException(currentVolName)
                        }
                        stream = openAndSkipSignature(currentVolName, format)
                    }
                    is RarParsedBlock.Skip -> {
                        activeStream.seekTo(block.nextOffset)
                    }
                    is RarParsedBlock.File -> {
                        val fh = block.header
                        if (fh.splitBefore) {
                            // Continuation block encountered out of order; skip past it
                            activeStream.seekTo(block.nextOffset)
                            continue
                        }
                        entryIndex++
                        if (entryIndex >= scan.entries.size) return@wrapErrors
                        val mergedEntry = scan.entries[entryIndex]
                        if (mergedEntry.encrypted) throw RarEncryptedException()

                        val isWanted = entryIndex in wantedIndices
                        val isSolid = mergedEntry.solid || (anySolidSeen && fh.entry.solid)
                        if (mergedEntry.solid) anySolidSeen = true

                        if (mergedEntry.isDirectory || mergedEntry.isSymlink) {
                            activeStream.seekTo(block.nextOffset)
                            if (isWanted) {
                                visitor(mergedEntry, null)
                            }
                            continue
                        }

                        // If this entry is not wanted AND not part of a solid archive chain we still need, skip its data!
                        val mustDecodeForSolid = scan.hasSolidEntries && entryIndex < lastWantedIndex
                        if (!isWanted && !mustDecodeForSolid) {
                            if (!fh.splitAfter) {
                                activeStream.seekTo(block.nextOffset)
                            } else {
                                // Advance across continuation volumes until last part
                                var curStream = activeStream
                                var curNext = block.nextOffset
                                var curSplitAfter = fh.splitAfter
                                var curVolIdx = volumeIndex
                                while (curSplitAfter) {
                                    curStream.seekTo(curNext)
                                    curStream.close()
                                    stream = null
                                    curVolIdx++
                                    val nextName = RarVolumeNaming.volumeName(resolvedFirstName, curVolIdx, newStyle)
                                    if (!volumeExists(nextName)) {
                                        throw RarMissingVolumeException(nextName)
                                    }
                                    curStream = openAndSkipSignature(nextName, format)
                                    stream = curStream
                                    val cont = advanceToSplitContinuation(format, curStream) { ns -> newStyle = ns }
                                        ?: throw RarCorruptException("Missing continuation header in $nextName")
                                    curNext = cont.nextOffset
                                    curSplitAfter = cont.header.splitAfter
                                }
                                stream = curStream
                                volumeIndex = curVolIdx
                                currentVolName = RarVolumeNaming.volumeName(resolvedFirstName, volumeIndex, newStyle)
                                curStream.seekTo(curNext)
                            }
                            continue
                        }

                        // Build multi-volume packed data reader
                        var curStream = activeStream
                        var curRemaining = fh.packedSize
                        var curSplitAfter = fh.splitAfter
                        var curVolIdx = volumeIndex
                        var finalCrc = fh.partCrc32
                        var curNextOffset = block.nextOffset

                        fun readPacked(dst: ByteArray, off: Int, len: Int): Int {
                            var written = 0
                            while (written < len) {
                                if (curRemaining > 0L) {
                                    val toRead = min(curRemaining, (len - written).toLong()).toInt()
                                    val n = curStream.read(dst, off + written, toRead)
                                    if (n <= 0) {
                                        throw RarCorruptException("Unexpected EOF in packed data of ${mergedEntry.name}")
                                    }
                                    curRemaining -= n
                                    written += n
                                    return written
                                }
                                if (!curSplitAfter) {
                                    return if (written > 0) written else -1
                                }
                                // Switch to next volume for split continuation
                                curStream.seekTo(curNextOffset)
                                curStream.close()
                                stream = null
                                curVolIdx++
                                val nextName = RarVolumeNaming.volumeName(resolvedFirstName, curVolIdx, newStyle)
                                if (!volumeExists(nextName)) {
                                    throw RarMissingVolumeException(nextName)
                                }
                                curStream = openAndSkipSignature(nextName, format)
                                stream = curStream
                                val cont = advanceToSplitContinuation(format, curStream) { ns -> newStyle = ns }
                                    ?: throw RarCorruptException("Missing continuation header in $nextName")
                                curRemaining = cont.header.packedSize
                                curSplitAfter = cont.header.splitAfter
                                curNextOffset = cont.nextOffset
                                finalCrc = cont.header.partCrc32
                            }
                            return if (written > 0) written else -1
                        }

                        fun isStored(): Boolean = when (format) {
                            RarFormat.RAR4 -> mergedEntry.method == 0x30
                            RarFormat.RAR5 -> mergedEntry.method == 0
                            else -> false
                        }

                        val entryHint = if (isSolid || scan.hasSolidEntries) {
                            solidWindowHint
                        } else if (mergedEntry.unpackedSize < 0L) {
                            -1L
                        } else {
                            mergedEntry.unpackedSize.coerceAtLeast(256L * 1024L)
                        }

                        val rawStream: InputStream = if (isStored()) {
                            StoredEntryStream(::readPacked, mergedEntry.unpackedSize)
                        } else if (format == RarFormat.RAR4) {
                            if (mergedEntry.unpackVersion != 29 && mergedEntry.unpackVersion != 36) {
                                throw RarUnsupportedException(
                                    "Unsupported RAR4 compression version: ${mergedEntry.unpackVersion}",
                                )
                            }
                            rar4Unpacker!!.openEntryStream(
                                packedRead = ::readPacked,
                                unpackedSize = mergedEntry.unpackedSize,
                                solid = isSolid,
                                dictSize = mergedEntry.dictSize,
                                windowHint = entryHint,
                                hasPackedData = fh.packedSize > 0L || fh.splitAfter,
                                consumeSolidTrailer = isSolid || scan.hasSolidEntries,
                            )
                        } else {
                            val algoVer = mergedEntry.unpackVersion - 50
                            if (algoVer != 0) {
                                throw RarUnsupportedException("Unsupported RAR5 compression version: $algoVer")
                            }
                            rar5Unpacker!!.openEntryStream(
                                packedRead = ::readPacked,
                                unpackedSize = mergedEntry.unpackedSize,
                                solid = isSolid,
                                dictSize = mergedEntry.dictSize,
                                windowHint = entryHint,
                            )
                        }

                        val crcStream = CrcVerifyingInputStream(
                            delegate = rawStream,
                            entryName = mergedEntry.name,
                            expectedCrcProvider = { finalCrc },
                        )

                        if (isWanted) {
                            visitor(mergedEntry, crcStream)
                            // Ensure stream drained so CRC is verified and multi-volume position advances cleanly
                            while (crcStream.read(discardBuf, 0, discardBuf.size) >= 0) {
                                // drain remaining bytes if visitor stopped early
                            }
                        } else {
                            // Solid archive: decode and discard so sliding window stays synchronized
                            while (crcStream.read(discardBuf, 0, discardBuf.size) >= 0) {
                                // discard
                            }
                        }

                        // Drain any leftover packed bytes (e.g., padding/bit-reader slack) in final volume part
                        while (curRemaining > 0L) {
                            val skip = min(curRemaining, discardBuf.size.toLong()).toInt()
                            val n = curStream.read(discardBuf, 0, skip)
                            if (n <= 0) break
                            curRemaining -= n
                        }
                        while (curSplitAfter) {
                            curStream.seekTo(curNextOffset)
                            curStream.close()
                            stream = null
                            curVolIdx++
                            val nextName = RarVolumeNaming.volumeName(resolvedFirstName, curVolIdx, newStyle)
                            if (!volumeExists(nextName)) {
                                throw RarMissingVolumeException(nextName)
                            }
                            curStream = openAndSkipSignature(nextName, format)
                            stream = curStream
                            val cont = advanceToSplitContinuation(format, curStream) { ns -> newStyle = ns }
                                ?: throw RarCorruptException("Missing continuation header in $nextName")
                            curRemaining = cont.header.packedSize
                            curSplitAfter = cont.header.splitAfter
                            curNextOffset = cont.nextOffset
                            finalCrc = cont.header.partCrc32
                            while (curRemaining > 0L) {
                                val skip = min(curRemaining, discardBuf.size.toLong()).toInt()
                                val n = curStream.read(discardBuf, 0, skip)
                                if (n <= 0) break
                                curRemaining -= n
                            }
                        }

                        stream = curStream
                        volumeIndex = curVolIdx
                        currentVolName = RarVolumeNaming.volumeName(resolvedFirstName, volumeIndex, newStyle)
                        curStream.seekTo(curNextOffset)
                    }
                }
            }
        } finally {
            rar4Unpacker?.close()
            rar5Unpacker?.close()
            stream?.close()
        }
    }

    private fun scanArchive(): ArchiveScan {
        cachedScan?.let { return it }

        val firstStream = RarVolumeStream(resolvedFirstName, { off -> openVolume(resolvedFirstName, off) })
        val format: Int
        try {
            val head = ByteArray(8)
            val got = firstStream.read(head, 0, 8)
            format = RarFormat.detect(head, got)
            if (format == RarFormat.UNKNOWN) {
                throw RarUnsupportedException("Not a supported RAR4/RAR5 archive")
            }
        } finally {
            firstStream.close()
        }

        val entries = ArrayList<RarEntry>()
        var newStyle = RarVolumeNaming.isNewStyle(resolvedFirstName)
        var volumeIndex = 0
        var totalUnpacked = 0L
        var anySolid = false
        var anyUnknownSize = false
        var stream = openAndSkipSignature(resolvedFirstName, format)

        try {
            while (true) {
                val block = RarHeaderReader.readNextBlock(format, stream) ?: break
                when (block) {
                    is RarParsedBlock.Main -> {
                        if (format == RarFormat.RAR4) {
                            newStyle = block.header.isNewNumbering
                        }
                        if (block.header.isSolid) anySolid = true
                        stream.seekTo(block.nextOffset)
                    }
                    is RarParsedBlock.EndArc -> {
                        if (!block.hasNextVolume) break
                        stream.close()
                        volumeIndex++
                        val nextName = RarVolumeNaming.volumeName(resolvedFirstName, volumeIndex, newStyle)
                        if (!volumeExists(nextName)) {
                            // Stop scan gracefully if later volume isn't present during listing;
                            // extraction will throw RarMissingVolumeException if needed.
                            break
                        }
                        stream = openAndSkipSignature(nextName, format)
                    }
                    is RarParsedBlock.Skip -> {
                        stream.seekTo(block.nextOffset)
                    }
                    is RarParsedBlock.File -> {
                        val fh = block.header
                        if (fh.entry.encrypted) throw RarEncryptedException()
                        if (fh.splitBefore && entries.isNotEmpty()) {
                            val prev = entries[entries.lastIndex]
                            entries[entries.lastIndex] = prev.copy(
                                packedSize = prev.packedSize + fh.packedSize,
                                crc32 = fh.partCrc32 ?: prev.crc32,
                            )
                        } else if (!fh.splitBefore) {
                            if (entries.size >= maxEntries) {
                                throw RarCorruptException("Archive exceeds maximum entry count ($maxEntries)")
                            }
                            entries.add(fh.entry)
                            if (fh.entry.unpackedSize > 0L) {
                                val sum = totalUnpacked + fh.entry.unpackedSize
                                totalUnpacked = if (sum < totalUnpacked) Long.MAX_VALUE else sum
                            } else if (fh.entry.unpackedSize < 0L) {
                                anyUnknownSize = true
                            }
                            if (fh.entry.solid) anySolid = true
                        }
                        stream.seekTo(block.nextOffset)
                    }
                }
            }
        } finally {
            stream.close()
        }

        val scan = ArchiveScan(
            format = format,
            isNewStyle = newStyle,
            entries = entries,
            totalUnpackedBytes = totalUnpacked,
            hasSolidEntries = anySolid,
            hasUnknownSize = anyUnknownSize,
        )
        cachedScan = scan
        return scan
    }

    private fun openAndSkipSignature(name: String, format: Int): RarVolumeStream {
        val sigLen = if (format == RarFormat.RAR5) RarFormat.RAR5_SIG_LEN else RarFormat.RAR4_SIG_LEN
        val s = RarVolumeStream(name, { off -> openVolume(name, off) })
        try {
            val head = ByteArray(sigLen)
            s.readFully(head, 0, sigLen)
            if (RarFormat.detect(head, sigLen) != format) {
                throw RarCorruptException("Volume signature mismatch in $name")
            }
            return s
        } catch (t: Throwable) {
            s.close()
            throw t
        }
    }

    private fun advanceToSplitContinuation(
        format: Int,
        stream: RarVolumeStream,
        onNewStyle: (Boolean) -> Unit,
    ): RarParsedBlock.File? {
        while (true) {
            val block = RarHeaderReader.readNextBlock(format, stream) ?: return null
            when (block) {
                is RarParsedBlock.Main -> {
                    if (format == RarFormat.RAR4) onNewStyle(block.header.isNewNumbering)
                    stream.seekTo(block.nextOffset)
                }
                is RarParsedBlock.File -> {
                    if (block.header.entry.encrypted) throw RarEncryptedException()
                    if (block.header.splitBefore) return block
                    return null
                }
                is RarParsedBlock.Skip -> stream.seekTo(block.nextOffset)
                is RarParsedBlock.EndArc -> return null
            }
        }
    }

    private class StoredEntryStream(
        private val packedRead: (dst: ByteArray, off: Int, len: Int) -> Int,
        private val unpackedSize: Long,
    ) : InputStream() {
        private var readBytes = 0L
        private val one = ByteArray(1)

        override fun read(): Int {
            val n = read(one, 0, 1)
            return if (n <= 0) -1 else (one[0].toInt() and 0xFF)
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (len <= 0) return 0
            if (unpackedSize >= 0L && readBytes >= unpackedSize) return -1
            val maxRead = if (unpackedSize >= 0L) min(len.toLong(), unpackedSize - readBytes).toInt() else len
            val n = packedRead(b, off, maxRead)
            if (n <= 0) return -1
            readBytes += n
            return n
        }
    }

    private class CrcVerifyingInputStream(
        private val delegate: InputStream,
        private val entryName: String,
        private val expectedCrcProvider: () -> Long?,
    ) : InputStream() {
        private var crc = 0
        private var verified = false
        private val one = ByteArray(1)

        override fun read(): Int {
            val n = read(one, 0, 1)
            return if (n <= 0) -1 else (one[0].toInt() and 0xFF)
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            val n = delegate.read(b, off, len)
            if (n > 0) {
                crc = RarCrc32.update(crc, b, off, n)
            } else if (!verified) {
                verified = true
                val expected = expectedCrcProvider()
                if (expected != null) {
                    val actual = crc.toLong() and 0xFFFFFFFFL
                    if (actual != expected) {
                        throw RarCrcException(entryName)
                    }
                }
            }
            return n
        }

        override fun close() {
            delegate.close()
        }
    }

    private inline fun <T> wrapErrors(block: () -> T): T {
        return try {
            block()
        } catch (e: IOException) {
            throw e
        } catch (e: OutOfMemoryError) {
            throw RarUnsupportedException("Dictionary too large for this device")
        } catch (e: IndexOutOfBoundsException) {
            throw RarCorruptException("Corrupt RAR archive (index out of bounds)", e)
        } catch (e: NegativeArraySizeException) {
            throw RarCorruptException("Corrupt RAR archive (negative array size)", e)
        } catch (e: IllegalArgumentException) {
            throw RarCorruptException("Corrupt RAR archive (${e.message})", e)
        } catch (e: IllegalStateException) {
            throw RarCorruptException("Corrupt RAR archive (${e.message})", e)
        } catch (e: ArithmeticException) {
            throw RarCorruptException("Corrupt RAR archive (arithmetic error)", e)
        }
    }

    companion object {
        fun defaultMaxMemoryBytes(): Long {
            val arch = (System.getProperty("os.arch") ?: "").lowercase()
            val is64Bit = arch.contains("64")
            return if (is64Bit) {
                // Sparse file-backed mmap uses zero JVM/ART heap above 16 MiB and supports
                // the full RAR5 v0 dictionary range (128 KiB .. 4 GiB).
                4L shl 30
            } else {
                256L shl 20
            }
        }
    }
}
