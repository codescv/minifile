// Decoding algorithm derived from libarchive (https://github.com/libarchive/libarchive), BSD-2-Clause. See THIRD_PARTY_NOTICES.md.
package com.minifile.explorer.core.ops.rar

import java.io.InputStream
import kotlin.math.min

/**
 * RAR5 (v0) LZ + Huffman + DELTA/E8/E8E9/ARM filter unpacker.
 * Uses block-based MSB-first bit reading and supports solid streams across entries.
 */
internal class Rar5Unpacker(
    private val maxMemoryBytes: Long,
) {
    private class FilterInfo(
        val type: Int,
        val blockStart: Long,
        val blockLength: Int,
        val channels: Int,
    )

    private var window = ByteArray(0)
    private var windowMask = 0
    private var windowSize = 0
    private var solidOffset = 0L

    private val bd = RarHuffmanTable(HUFF_BC, 7)
    private val ld = RarHuffmanTable(HUFF_NC, 10)
    private val dd = RarHuffmanTable(HUFF_DC, 7)
    private val ldd = RarHuffmanTable(HUFF_LDC, 6)
    private val rd = RarHuffmanTable(HUFF_RC, 7)

    private val distCache = IntArray(4)
    private var lastLen = 0
    private var tablesLoaded = false

    private val filters = ArrayDeque<FilterInfo>()
    private var lastBlockStart = 0L
    private var lastBlockLength = 0

    // Per-block buffer state
    private var blockBuf = ByteArray(0)
    private var blockSize = 0
    private var blockBitSize = 0
    private var blockIsLast = false
    private var inAddr = 0
    private var bitAddr = 0
    private var blockDone = true

    fun ensureWindow(requestedSize: Long) {
        val target = requestedSize.coerceAtLeast(MIN_WINDOW_SIZE.toLong())
        if (target > maxMemoryBytes) {
            throw RarUnsupportedException("Dictionary too large for this device")
        }
        val pow2 = nextPow2(target.toInt())
        if (pow2.toLong() > maxMemoryBytes) {
            throw RarUnsupportedException("Dictionary too large for this device")
        }
        if (window.size < pow2) {
            val newBuf = try {
                ByteArray(pow2)
            } catch (e: OutOfMemoryError) {
                throw RarUnsupportedException("Dictionary too large for this device")
            }
            if (window.isNotEmpty()) {
                val copyLen = min(window.size, newBuf.size)
                val srcStart = ((solidOffset - copyLen) and windowMask.toLong()).toInt()
                for (i in 0 until copyLen) {
                    newBuf[((solidOffset - copyLen + i) and (pow2 - 1).toLong()).toInt()] =
                        window[(srcStart + i) and windowMask]
                }
            }
            window = newBuf
            windowSize = pow2
            windowMask = pow2 - 1
        }
    }

    fun resetForNewStream() {
        solidOffset = 0L
        distCache.fill(0)
        lastLen = 0
        tablesLoaded = false
        filters.clear()
        lastBlockStart = 0L
        lastBlockLength = 0
        blockDone = true
        blockIsLast = false
        inAddr = 0
        bitAddr = 0
        window.fill(0)
    }

    fun openEntryStream(
        packedRead: (dst: ByteArray, off: Int, len: Int) -> Int,
        unpackedSize: Long,
        solid: Boolean,
        dictSize: Long,
        windowHint: Long,
    ): InputStream {
        if (!solid) {
            resetForNewStream()
            ensureWindow(min(dictSize.coerceAtLeast(MIN_WINDOW_SIZE.toLong()), windowHint.coerceAtLeast(MIN_WINDOW_SIZE.toLong())))
        } else {
            if (window.isEmpty()) {
                resetForNewStream()
                ensureWindow(min(dictSize.coerceAtLeast(MIN_WINDOW_SIZE.toLong()), windowHint.coerceAtLeast(MIN_WINDOW_SIZE.toLong())))
            }
            filters.clear()
            lastBlockStart = 0L
            lastBlockLength = 0
            blockDone = true
            blockIsLast = false
        }
        return EntryUnpackStream(packedRead, unpackedSize)
    }

    private inner class EntryUnpackStream(
        private val packedRead: (dst: ByteArray, off: Int, len: Int) -> Int,
        private val unpackedSize: Long,
    ) : InputStream() {
        private var writePtr = 0L // relative to solidOffset
        private var lastWritePtr = 0L
        private var filteredBuf: ByteArray? = null
        private var filteredPos = 0
        private var filteredLen = 0
        private var eof = unpackedSize == 0L
        private val singleByte = ByteArray(1)

        override fun read(): Int {
            val n = read(singleByte, 0, 1)
            return if (n <= 0) -1 else (singleByte[0].toInt() and 0xFF)
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (len <= 0) return 0
            if (eof && filteredLen == 0 && lastWritePtr >= writePtr) return -1

            var copied = 0
            while (copied < len) {
                // 1. Drain filtered output
                if (filteredLen > 0) {
                    val avail = minOf(filteredLen, len - copied)
                    System.arraycopy(filteredBuf!!, filteredPos, b, off + copied, avail)
                    filteredPos += avail
                    filteredLen -= avail
                    lastWritePtr += avail
                    copied += avail
                    continue
                }

                // 2. Check if a pending filter can run or if we have unflushed pre-filter bytes
                if (filters.isNotEmpty()) {
                    val flt = filters.first()
                    if (writePtr >= flt.blockStart + flt.blockLength) {
                        if (lastWritePtr < flt.blockStart) {
                            val avail = minOf((flt.blockStart - lastWritePtr), (len - copied).toLong()).toInt()
                            copyFromWindow(solidOffset + lastWritePtr, b, off + copied, avail)
                            lastWritePtr += avail
                            copied += avail
                            continue
                        }
                        filters.removeFirst()
                        filteredBuf = runFilter(flt)
                        filteredPos = 0
                        filteredLen = flt.blockLength
                        continue
                    }
                    if (lastWritePtr < flt.blockStart && lastWritePtr < writePtr) {
                        val avail = minOf(minOf(writePtr, flt.blockStart) - lastWritePtr, (len - copied).toLong()).toInt()
                        copyFromWindow(solidOffset + lastWritePtr, b, off + copied, avail)
                        lastWritePtr += avail
                        copied += avail
                        continue
                    }
                } else if (lastWritePtr < writePtr) {
                    val avail = minOf(writePtr - lastWritePtr, (len - copied).toLong()).toInt()
                    copyFromWindow(solidOffset + lastWritePtr, b, off + copied, avail)
                    lastWritePtr += avail
                    copied += avail
                    continue
                }

                if (unpackedSize >= 0L && lastWritePtr >= unpackedSize) {
                    eof = true
                    break
                }

                // 3. Need more decoded data
                if (blockDone) {
                    if (blockIsLast) {
                        eof = true
                        break
                    }
                    if (!readNextBlock()) {
                        eof = true
                        break
                    }
                }
                decodeBlockChunk()
            }

            if (eof && filteredLen == 0 && lastWritePtr >= writePtr) {
                solidOffset += writePtr
            }
            return if (copied == 0 && eof) -1 else copied
        }

        private fun readExact(dst: ByteArray, off: Int, len: Int): Boolean {
            var got = 0
            while (got < len) {
                val n = packedRead(dst, off + got, len - got)
                if (n <= 0) {
                    return if (got == 0) false else throw RarCorruptException("Truncated RAR5 compressed block")
                }
                got += n
            }
            return true
        }

        private fun readNextBlock(): Boolean {
            val head2 = ByteArray(2)
            if (!readExact(head2, 0, 2)) return false
            val blockFlags = head2[0].toInt() and 0xFF
            val cksum = head2[1].toInt() and 0xFF
            val bitSize = (blockFlags and 7) + 1
            val byteCount = (blockFlags ushr 3) and 7
            val isLast = ((blockFlags ushr 6) and 1) != 0
            val tablePresent = ((blockFlags ushr 7) and 1) != 0
            if (byteCount > 2) {
                throw RarCorruptException("Unsupported RAR5 block header byte count: $byteCount")
            }
            val sizeBytes = ByteArray(byteCount + 1)
            if (!readExact(sizeBytes, 0, sizeBytes.size)) {
                throw RarCorruptException("Truncated RAR5 block size")
            }
            var sz = 0
            for (i in sizeBytes.indices) {
                sz = sz or ((sizeBytes[i].toInt() and 0xFF) shl (i * 8))
            }
            val expectedCksum = (0x5A xor blockFlags xor
                (sz and 0xFF) xor ((sz ushr 8) and 0xFF) xor ((sz ushr 16) and 0xFF)) and 0xFF
            if (cksum != expectedCksum) {
                throw RarCorruptException("RAR5 block header checksum mismatch")
            }
            // Allocate with slack for safe 32-bit lookahead reads
            val needed = sz + 8
            if (blockBuf.size < needed) {
                blockBuf = ByteArray(needed)
            }
            if (sz > 0 && !readExact(blockBuf, 0, sz)) {
                throw RarCorruptException("Truncated RAR5 block payload")
            }
            blockBuf.fill(0, sz, sz + 8)
            blockSize = sz
            blockBitSize = bitSize
            blockIsLast = isLast
            inAddr = 0
            bitAddr = 0
            blockDone = false

            if (tablePresent) {
                parseTables()
                tablesLoaded = true
            } else if (!tablesLoaded) {
                throw RarCorruptException("RAR5 block missing initial Huffman tables")
            }
            return true
        }

        private fun parseTables() {
            val bitLengths = ByteArray(HUFF_BC)
            var w = 0
            var i = 0
            var nibbleShift = 4
            var nibbleMask = 0xF0

            while (w < HUFF_BC) {
                if (i >= blockSize) throw RarCorruptException("Truncated RAR5 Huffman precode")
                var value = (blockBuf[i].toInt() and nibbleMask) ushr nibbleShift
                if (nibbleMask == 0x0F) i++
                nibbleMask = nibbleMask xor 0xFF
                nibbleShift = nibbleShift xor 4

                if (value == 15) {
                    if (i >= blockSize) throw RarCorruptException("Truncated RAR5 Huffman precode escape")
                    value = (blockBuf[i].toInt() and nibbleMask) ushr nibbleShift
                    if (nibbleMask == 0x0F) i++
                    nibbleMask = nibbleMask xor 0xFF
                    nibbleShift = nibbleShift xor 4
                    if (value == 0) {
                        bitLengths[w++] = 15
                    } else {
                        var k = 0
                        while (k < value + 2 && w < HUFF_BC) {
                            bitLengths[w++] = 0
                            k++
                        }
                    }
                } else {
                    bitLengths[w++] = value.toByte()
                }
            }
            inAddr = i
            bitAddr = nibbleShift xor 4
            bd.build(bitLengths, 0)

            val table = ByteArray(HUFF_TABLE_SIZE)
            var ti = 0
            while (ti < HUFF_TABLE_SIZE) {
                val sym = decodeSymbol(bd)
                when {
                    sym < 16 -> table[ti++] = sym.toByte()
                    sym < 18 -> {
                        if (ti == 0) throw RarCorruptException("Invalid RAR5 Huffman repeat at index 0")
                        val n = if (sym == 16) readConsumeBits(3) + 3 else readConsumeBits(7) + 11
                        val prev = table[ti - 1]
                        var k = 0
                        while (k < n && ti < HUFF_TABLE_SIZE) {
                            table[ti++] = prev
                            k++
                        }
                    }
                    else -> {
                        val n = if (sym == 18) readConsumeBits(3) + 3 else readConsumeBits(7) + 11
                        var k = 0
                        while (k < n && ti < HUFF_TABLE_SIZE) {
                            table[ti++] = 0
                            k++
                        }
                    }
                }
            }
            var off = 0
            ld.build(table, off); off += HUFF_NC
            dd.build(table, off); off += HUFF_DC
            ldd.build(table, off); off += HUFF_LDC
            rd.build(table, off)
        }

        private fun readBits16(): Int {
            if (inAddr >= blockSize) throw RarCorruptException("Premature end of RAR5 block")
            val b0 = blockBuf[inAddr].toInt() and 0xFF
            val b1 = blockBuf[inAddr + 1].toInt() and 0xFF
            val b2 = blockBuf[inAddr + 2].toInt() and 0xFF
            val v = (b0 shl 16) or (b1 shl 8) or b2
            return (v ushr (8 - bitAddr)) and 0xFFFF
        }

        private fun readBits32(): Int {
            if (inAddr >= blockSize) throw RarCorruptException("Premature end of RAR5 block")
            val b0 = blockBuf[inAddr].toInt() and 0xFF
            val b1 = blockBuf[inAddr + 1].toInt() and 0xFF
            val b2 = blockBuf[inAddr + 2].toInt() and 0xFF
            val b3 = blockBuf[inAddr + 3].toInt() and 0xFF
            val b4 = blockBuf[inAddr + 4].toInt() and 0xFF
            val v = (b0 shl 24) or (b1 shl 16) or (b2 shl 8) or b3
            return (v shl bitAddr) or (b4 ushr (8 - bitAddr))
        }

        private fun skipBits(bits: Int) {
            val nb = bitAddr + bits
            inAddr += nb ushr 3
            bitAddr = nb and 7
        }

        private fun readConsumeBits(n: Int): Int {
            val v = readBits16() ushr (16 - n)
            skipBits(n)
            return v
        }

        private fun decodeSymbol(table: RarHuffmanTable): Int {
            val packed = table.decodeFromField(readBits16())
            skipBits(packed ushr 16)
            return packed and 0xFFFF
        }

        private fun decodeCodeLength(code: Int): Int {
            val lbits: Int
            var length = 2
            if (code < 8) {
                lbits = 0
                length += code
            } else {
                lbits = code / 4 - 1
                length += (4 or (code and 3)) shl lbits
            }
            if (lbits > 0) {
                length += readConsumeBits(lbits)
            }
            return length
        }

        private fun parseFilterData(): Int {
            val bytes = readConsumeBits(2) + 1
            var data = 0
            for (i in 0 until bytes) {
                val b = readBits16() ushr 8
                data += b shl (i * 8)
                skipBits(8)
            }
            return data
        }

        private fun parseFilter() {
            val startDelta = parseFilterData().toLong() and 0xFFFFFFFFL
            val blockLen = parseFilterData()
            val filterType = readConsumeBits(3)
            val blockStart = writePtr + startDelta
            if (blockLen < 4 || blockLen > 0x400000 || blockLen > (windowSize ushr 1)) {
                throw RarCorruptException("Invalid RAR5 filter length: $blockLen")
            }
            if (lastBlockStart != 0L && lastBlockLength != 0 && blockStart < lastBlockStart + lastBlockLength) {
                throw RarCorruptException("Invalid RAR5 filter start offset")
            }
            val channels = if (filterType == FILTER_DELTA) {
                readConsumeBits(5) + 1
            } else {
                0
            }
            if (filterType != FILTER_DELTA && filterType != FILTER_E8 &&
                filterType != FILTER_E8E9 && filterType != FILTER_ARM
            ) {
                throw RarUnsupportedException("Unsupported RAR5 filter type: $filterType")
            }
            filters.addLast(FilterInfo(filterType, blockStart, blockLen, channels))
            lastBlockStart = blockStart
            lastBlockLength = blockLen
        }

        private fun copyString(matchLen: Int, dist: Int) {
            if (dist <= 0 || dist > windowSize) {
                throw RarCorruptException("Invalid RAR5 match distance: $dist")
            }
            if (unpackedSize >= 0L && (writePtr > unpackedSize || matchLen > unpackedSize - writePtr)) {
                throw RarCorruptException("Uncompressed RAR5 data exceeds declared size")
            }
            val mask = windowMask.toLong()
            var wp = solidOffset + writePtr
            var rp = wp - dist.toLong()
            for (i in 0 until matchLen) {
                window[(wp and mask).toInt()] = window[(rp and mask).toInt()]
                wp++
                rp++
            }
            writePtr += matchLen
        }

        private fun decodeBlockChunk() {
            val maxGrow = (windowSize ushr 1).toLong()
            while (true) {
                if (writePtr - lastWritePtr > maxGrow) break
                if (inAddr > blockSize - 1 || (inAddr == blockSize - 1 && bitAddr >= blockBitSize)) {
                    blockDone = true
                    break
                }
                val num = decodeSymbol(ld)
                if (num < 256) {
                    if (unpackedSize >= 0L && writePtr >= unpackedSize) {
                        throw RarCorruptException("Uncompressed RAR5 data exceeds declared size")
                    }
                    window[((solidOffset + writePtr) and windowMask.toLong()).toInt()] = num.toByte()
                    writePtr++
                } else if (num >= 262) {
                    val lenCode = num - 262
                    var matchLen = decodeCodeLength(lenCode)
                    val distSlot = decodeSymbol(dd)
                    var dist = 1
                    val dbits: Int
                    if (distSlot < 4) {
                        dbits = 0
                        dist += distSlot
                    } else {
                        dbits = distSlot / 2 - 1
                        dist += (2 or (distSlot and 1)) shl dbits
                    }
                    if (dbits > 0) {
                        if (dbits >= 4) {
                            if (dbits > 4) {
                                val add = readBits32()
                                skipBits(dbits - 4)
                                dist += (add ushr (36 - dbits)) shl 4
                            }
                            val lowDist = decodeSymbol(ldd)
                            if (dist < 0 || dist >= Int.MAX_VALUE - lowDist - 1) {
                                throw RarCorruptException("RAR5 distance overflow")
                            }
                            dist += lowDist
                        } else {
                            dist += readConsumeBits(dbits)
                        }
                    }
                    if (dist > 0x100) {
                        matchLen++
                        if (dist > 0x2000) {
                            matchLen++
                            if (dist > 0x40000) {
                                matchLen++
                            }
                        }
                    }
                    distCache[3] = distCache[2]
                    distCache[2] = distCache[1]
                    distCache[1] = distCache[0]
                    distCache[0] = dist
                    lastLen = matchLen
                    copyString(matchLen, dist)
                } else if (num == 256) {
                    parseFilter()
                } else if (num == 257) {
                    if (lastLen != 0) {
                        copyString(lastLen, distCache[0])
                    }
                } else {
                    val idx = num - 258
                    val dist = distCache[idx]
                    for (k in idx downTo 1) distCache[k] = distCache[k - 1]
                    distCache[0] = dist
                    val lenSlot = decodeSymbol(rd)
                    val matchLen = decodeCodeLength(lenSlot)
                    lastLen = matchLen
                    copyString(matchLen, dist)
                }
            }
        }

        private fun runFilter(flt: FilterInfo): ByteArray {
            val out = ByteArray(flt.blockLength)
            val base = solidOffset + flt.blockStart
            val mask = windowMask.toLong()
            when (flt.type) {
                FILTER_DELTA -> {
                    var srcPos = 0L
                    for (i in 0 until flt.channels) {
                        var prev = 0
                        var dstPos = i
                        while (dstPos < flt.blockLength) {
                            val b = window[((base + srcPos) and mask).toInt()].toInt() and 0xFF
                            prev = (prev - b) and 0xFF
                            out[dstPos] = prev.toByte()
                            srcPos++
                            dstPos += flt.channels
                        }
                    }
                }
                FILTER_E8, FILTER_E8E9 -> {
                    val extended = flt.type == FILTER_E8E9
                    val fileSize = 0x1000000
                    copyFromWindow(base, out, 0, flt.blockLength)
                    var i = 0
                    while (i < flt.blockLength - 4) {
                        val b = out[i++].toInt() and 0xFF
                        if (b == 0xE8 || (extended && b == 0xE9)) {
                            val offset = ((i.toLong() + flt.blockStart) % fileSize.toLong()).toInt()
                            val addr = readLe32(out, i)
                            if (addr < 0) {
                                if ((addr + offset) >= 0) {
                                    writeLe32(out, i, addr + fileSize)
                                }
                            } else {
                                if ((addr - fileSize) < 0) {
                                    writeLe32(out, i, addr - offset)
                                }
                            }
                            i += 4
                        }
                    }
                }
                FILTER_ARM -> {
                    copyFromWindow(base, out, 0, flt.blockLength)
                    var i = 0
                    while (i < flt.blockLength - 3) {
                        if ((out[i + 3].toInt() and 0xFF) == 0xEB) {
                            var offset = readLe32(out, i) and 0x00FFFFFF
                            offset = (offset - ((i.toLong() + flt.blockStart) / 4L).toInt()) and 0x00FFFFFF
                            writeLe32(out, i, offset or 0xEB000000.toInt())
                        }
                        i += 4
                    }
                }
                else -> throw RarUnsupportedException("Unsupported RAR5 filter type: ${flt.type}")
            }
            return out
        }

        private fun copyFromWindow(startPos: Long, dst: ByteArray, dstOff: Int, count: Int) {
            val startIdx = (startPos and windowMask.toLong()).toInt()
            val first = min(count, windowSize - startIdx)
            System.arraycopy(window, startIdx, dst, dstOff, first)
            if (first < count) {
                System.arraycopy(window, 0, dst, dstOff + first, count - first)
            }
        }
    }

    private fun readLe32(buf: ByteArray, off: Int): Int =
        (buf[off].toInt() and 0xFF) or
            ((buf[off + 1].toInt() and 0xFF) shl 8) or
            ((buf[off + 2].toInt() and 0xFF) shl 16) or
            ((buf[off + 3].toInt() and 0xFF) shl 24)

    private fun writeLe32(buf: ByteArray, off: Int, v: Int) {
        buf[off] = v.toByte()
        buf[off + 1] = (v ushr 8).toByte()
        buf[off + 2] = (v ushr 16).toByte()
        buf[off + 3] = (v ushr 24).toByte()
    }

    private fun nextPow2(v: Int): Int {
        if (v <= 1) return 1
        var n = v - 1
        n = n or (n ushr 1)
        n = n or (n ushr 2)
        n = n or (n ushr 4)
        n = n or (n ushr 8)
        n = n or (n ushr 16)
        return if (n < 0 || n >= (1 shl 30)) 1 shl 30 else n + 1
    }

    companion object {
        private const val MIN_WINDOW_SIZE = 256 * 1024
        private const val HUFF_BC = 20
        private const val HUFF_NC = 306
        private const val HUFF_DC = 64
        private const val HUFF_LDC = 16
        private const val HUFF_RC = 44
        private const val HUFF_TABLE_SIZE = HUFF_NC + HUFF_DC + HUFF_RC + HUFF_LDC

        private const val FILTER_DELTA = 0
        private const val FILTER_E8 = 1
        private const val FILTER_E8E9 = 2
        private const val FILTER_ARM = 3
    }
}
