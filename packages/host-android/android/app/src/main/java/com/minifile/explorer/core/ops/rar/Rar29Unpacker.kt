// Decoding algorithm derived from libarchive (https://github.com/libarchive/libarchive), BSD-2-Clause. See THIRD_PARTY_NOTICES.md.
package com.minifile.explorer.core.ops.rar

import java.io.Closeable
import java.io.File
import java.io.InputStream
import kotlin.math.min

/**
 * RAR4 (unpack version 29/36) LZSS + Huffman + PPMd7 + RarVM standard filter unpacker.
 * Supports solid streams by keeping window, Huffman length table, old offsets, and PPMd state
 * across entries.
 */
internal class Rar29Unpacker(
    private val maxMemoryBytes: Long,
    private val scratchDir: File? = null,
) : Closeable {
    private var window = ByteArray(0)
    private var windowMask = 0
    private var windowSize = 0
    private var writePos = 0L // monotonically increasing within current entry / solid stream

    private val lengthTable = ByteArray(HUFFMAN_TABLE_SIZE)
    private val preCode = RarHuffmanTable(MAX_SYMBOLS, 7)
    private val mainCode = RarHuffmanTable(MAINCODE_SIZE, 10)
    private val offsetCode = RarHuffmanTable(OFFSETCODE_SIZE, 7)
    private val lowOffsetCode = RarHuffmanTable(LOWOFFSETCODE_SIZE, 6)
    private val lengthCode = RarHuffmanTable(LENGTHCODE_SIZE, 7)

    private val oldOffset = IntArray(4)
    private var lastOffset = 0
    private var lastLength = 0
    private var lastLowOffset = 0
    private var numLowOffsetRepeats = 0

    private var startNewTable = true
    private var isPpmdBlock = false
    private var ppmdValid = false
    private var ppmdEscape = 2
    private var ppmdEod = false
    private var ppmd: RarPpmd7? = null
    private val filters = Rar29Filters()

    private var activeBitReader: RarBitReader? = null

    fun ensureWindow(requestedSize: Long) {
        val target = requestedSize.coerceAtLeast(MIN_WINDOW_SIZE.toLong())
        if (target > maxMemoryBytes) {
            throw RarUnsupportedException(
                "Dictionary too large for this device (${RarByteArena.formatSize(target)} requested, limit ${RarByteArena.formatSize(maxMemoryBytes)})",
            )
        }
        val pow2 = nextPow2(target.toInt())
        if (pow2.toLong() > maxMemoryBytes) {
            throw RarUnsupportedException(
                "Dictionary too large for this device (${RarByteArena.formatSize(pow2.toLong())} requested, limit ${RarByteArena.formatSize(maxMemoryBytes)})",
            )
        }
        if (window.size < pow2) {
            val newBuf = try {
                ByteArray(pow2)
            } catch (e: OutOfMemoryError) {
                throw RarUnsupportedException(
                    "Dictionary too large for this device (${RarByteArena.formatSize(pow2.toLong())})",
                )
            }
            if (window.isNotEmpty()) {
                // Preserve prior solid history (rarely resized mid-solid, but safe)
                val copyLen = min(window.size, newBuf.size)
                val srcStart = ((writePos - copyLen) and windowMask.toLong()).toInt()
                for (i in 0 until copyLen) {
                    newBuf[((writePos - copyLen + i) and (pow2 - 1).toLong()).toInt()] =
                        window[(srcStart + i) and windowMask]
                }
            }
            window = newBuf
            windowSize = pow2
            windowMask = pow2 - 1
        }
    }

    fun resetForNewStream() {
        writePos = 0L
        lengthTable.fill(0)
        oldOffset.fill(0)
        lastOffset = 0
        lastLength = 0
        lastLowOffset = 0
        numLowOffsetRepeats = 0
        startNewTable = true
        isPpmdBlock = false
        ppmdValid = false
        ppmdEscape = 2
        ppmdEod = false
        ppmd?.close()
        ppmd = null
        filters.reset()
        window.fill(0)
    }

    override fun close() {
        ppmd?.close()
        ppmd = null
        window = ByteArray(0)
        windowSize = 0
        windowMask = 0
    }

    fun prepareEntry(solid: Boolean, dictSize: Long, windowHint: Long) {
        val effectiveDict = dictSize.coerceAtLeast(MIN_WINDOW_SIZE.toLong())
        val effectiveHint = if (windowHint < 0L) effectiveDict else windowHint.coerceAtLeast(MIN_WINDOW_SIZE.toLong())
        val desired = min(effectiveDict, effectiveHint)
        if (!solid) {
            resetForNewStream()
            ensureWindow(desired)
        } else {
            if (window.isEmpty()) {
                resetForNewStream()
                ensureWindow(desired)
            } else if (desired > windowSize.toLong()) {
                ensureWindow(desired)
            }
            // Carry over window, oldOffset, lengthTable, ppmd model, and startNewTable/isPpmdBlock flags
            ppmdEod = false
            filters.readyBytes = null
            filters.readyOffset = 0
            filters.readyLength = 0
            // Shift filter positions relative to reset writePos
            val basePos = writePos
            filters.reset()
            writePos = basePos
        }
    }

    fun openEntryStream(
        packedRead: (dst: ByteArray, off: Int, len: Int) -> Int,
        unpackedSize: Long,
        solid: Boolean,
        dictSize: Long,
        windowHint: Long,
        hasPackedData: Boolean = true,
        consumeSolidTrailer: Boolean = solid,
    ): InputStream {
        prepareEntry(solid = solid, dictSize = dictSize, windowHint = windowHint)
        val br = RarBitReader(packedRead)
        activeBitReader = br
        ppmd?.readByte = { br.readAlignedByte() }
        return EntryUnpackStream(br, unpackedSize, hasPackedData, consumeSolidTrailer)
    }

    private fun parseCodes(br: RarBitReader) {
        br.alignToByte()
        val ppmdFlag = br.readBits(1)
        if (ppmdFlag != 0) {
            isPpmdBlock = true
            val ppmdFlags = br.readBits(7)
            val resetFlag = (ppmdFlags and 0x20) != 0
            val hasCustomEsc = (ppmdFlags and 0x40) != 0
            val memBytes = if (resetFlag) (br.readBits(8) + 1) shl 20 else 0
            val customEsc = if (hasCustomEsc) br.readBits(8) else 2
            ppmdEscape = customEsc
            if (resetFlag) {
                var maxOrder = (ppmdFlags and 0x1F) + 1
                if (maxOrder > 16) {
                    maxOrder = 16 + (maxOrder - 16) * 3
                }
                if (maxOrder == 1) {
                    throw RarCorruptException("Invalid RAR PPMd order 1")
                }
                if (memBytes <= 0) {
                    throw RarCorruptException("Invalid RAR PPMd memory size")
                }
                ppmd?.close()
                ppmd = null
                val decoder = RarPpmd7 { br.readAlignedByte() }
                try {
                    decoder.alloc(memBytes, maxMemoryBytes, scratchDir)
                    if (hasCustomEsc) decoder.initEsc = customEsc
                    decoder.initModel(maxOrder)
                    if (!decoder.initRangeDecoder()) {
                        throw RarCorruptException("Failed to initialize RAR PPMd range decoder")
                    }
                    ppmd = decoder
                    ppmdValid = true
                } catch (t: Throwable) {
                    decoder.close()
                    throw t
                }
            } else {
                val decoder = ppmd
                if (!ppmdValid || decoder == null) {
                    throw RarCorruptException("Invalid RAR PPMd continuation sequence")
                }
                decoder.readByte = { br.readAlignedByte() }
                if (hasCustomEsc) decoder.initEsc = customEsc
                if (!decoder.initRangeDecoder()) {
                    throw RarCorruptException("Failed to reinitialize RAR PPMd range decoder")
                }
            }
        } else {
            isPpmdBlock = false
            lastLowOffset = 0
            numLowOffsetRepeats = 0
            val keepTable = br.readBits(1)
            if (keepTable == 0) {
                lengthTable.fill(0)
            }
            val preLengths = ByteArray(MAX_SYMBOLS)
            var i = 0
            while (i < MAX_SYMBOLS) {
                val v = br.readBits(4)
                if (v == 0x0F) {
                    val zeroCount = br.readBits(4)
                    if (zeroCount != 0) {
                        var k = 0
                        while (k < zeroCount + 2 && i < MAX_SYMBOLS) {
                            preLengths[i++] = 0
                            k++
                        }
                    } else {
                        preLengths[i++] = 0x0F
                    }
                } else {
                    preLengths[i++] = v.toByte()
                }
            }
            preCode.build(preLengths, 0)

            i = 0
            while (i < HUFFMAN_TABLE_SIZE) {
                val sym = preCode.decode(br)
                when {
                    sym < 16 -> {
                        lengthTable[i] = ((lengthTable[i].toInt() + sym) and 0x0F).toByte()
                        i++
                    }
                    sym < 18 -> {
                        if (i == 0) throw RarCorruptException("Invalid Huffman repeat at index 0")
                        val count = if (sym == 16) br.readBits(3) + 3 else br.readBits(7) + 11
                        val prev = lengthTable[i - 1]
                        var k = 0
                        while (k < count && i < HUFFMAN_TABLE_SIZE) {
                            lengthTable[i++] = prev
                            k++
                        }
                    }
                    else -> {
                        val count = if (sym == 18) br.readBits(3) + 3 else br.readBits(7) + 11
                        var k = 0
                        while (k < count && i < HUFFMAN_TABLE_SIZE) {
                            lengthTable[i++] = 0
                            k++
                        }
                    }
                }
            }
            mainCode.build(lengthTable, 0)
            offsetCode.build(lengthTable, MAINCODE_SIZE)
            lowOffsetCode.build(lengthTable, MAINCODE_SIZE + OFFSETCODE_SIZE)
            lengthCode.build(lengthTable, MAINCODE_SIZE + OFFSETCODE_SIZE + LOWOFFSETCODE_SIZE)
        }
        startNewTable = false
    }

    private fun readFilterDef(br: RarBitReader) {
        val flags = br.readBits(8)
        var length = (flags and 0x07) + 1
        if (length == 7) {
            length = br.readBits(8) + 7
        } else if (length == 8) {
            val hi = br.readBits(8)
            val lo = br.readBits(8)
            length = (hi shl 8) or lo
        }
        val code = ByteArray(length)
        for (i in 0 until length) {
            code[i] = br.readBits(8).toByte()
        }
        filters.parseFilter(code, flags, writePos, windowSize)
    }

    private fun emitLiteral(b: Int) {
        window[(writePos and windowMask.toLong()).toInt()] = b.toByte()
        writePos++
    }

    private fun emitMatch(offset: Int, length: Int) {
        if (offset <= 0 || offset > windowSize) {
            throw RarCorruptException("Invalid RAR4 match distance: $offset")
        }
        var wp = writePos
        var rp = wp - offset.toLong()
        val mask = windowMask.toLong()
        for (i in 0 until length) {
            window[(wp and mask).toInt()] = window[(rp and mask).toInt()]
            wp++
            rp++
        }
        writePos = wp
    }

    private inner class EntryUnpackStream(
        private val br: RarBitReader,
        private val unpackedSize: Long,
        private val hasPackedData: Boolean,
        private val consumeSolidTrailer: Boolean,
    ) : InputStream() {
        private var readPos = writePos // output offset in window / solid stream
        private var entryOutBytes = 0L
        private var entryDone = false
        private var trailerConsumed = false
        private val singleByte = ByteArray(1)

        override fun read(): Int {
            val n = read(singleByte, 0, 1)
            return if (n <= 0) -1 else (singleByte[0].toInt() and 0xFF)
        }

        private fun consumeTrailerIfNeeded() {
            if (trailerConsumed || !consumeSolidTrailer || !hasPackedData) return
            trailerConsumed = true
            if (entryDone && !isPpmdBlock) {
                // Already consumed sym 256 NewFile marker (or hit EOF)
                return
            }
            if (ppmdEod) return

            if (startNewTable) {
                runCatching { parseCodes(br) }.onFailure { return }
            }
            if (isPpmdBlock) {
                val decoder = ppmd ?: return
                val sym = decoder.decodeSymbol()
                if (sym < 0) return
                if (sym == ppmdEscape) {
                    val code = decoder.decodeSymbol()
                    when (code) {
                        0 -> startNewTable = true
                        2 -> ppmdEod = true
                        else -> if (code >= 0) throw RarCorruptException("Unexpected PPMd end-of-entry code: $code")
                    }
                }
            } else {
                var iterations = 0
                while (iterations++ < 4) {
                    val sym = try {
                        mainCode.decode(br)
                    } catch (_: RarCorruptException) {
                        return
                    }
                    if (sym == 256) {
                        val nextBit = br.peekBitsOrEof(1)
                        if (nextBit < 0) return
                        br.consume(1)
                        val newFile = nextBit == 0
                        if (newFile) {
                            val tblBit = br.peekBitsOrEof(1)
                            if (tblBit >= 0) {
                                br.consume(1)
                                startNewTable = tblBit != 0
                            }
                            return
                        } else {
                            runCatching { parseCodes(br) }.onFailure { return }
                        }
                    } else {
                        return
                    }
                }
            }
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (len <= 0) return 0
            if (unpackedSize == 0L) {
                consumeTrailerIfNeeded()
                entryDone = true
                return -1
            }
            if (entryDone && filters.readyLength == 0 && readPos >= writePos) {
                consumeTrailerIfNeeded()
                return -1
            }

            var totalCopied = 0
            while (totalCopied < len) {
                if (entryOutBytes >= unpackedSize) {
                    consumeTrailerIfNeeded()
                    entryDone = true
                    break
                }
                // 1. Flush any ready bytes produced by an already-executed filter chain
                if (filters.readyLength > 0) {
                    val src = filters.readyBytes!!
                    val avail = minOf(
                        filters.readyLength.toLong(),
                        unpackedSize - entryOutBytes,
                        (len - totalCopied).toLong(),
                    ).toInt()
                    System.arraycopy(src, filters.readyOffset, b, off + totalCopied, avail)
                    filters.readyOffset += avail
                    filters.readyLength -= avail
                    readPos += avail
                    entryOutBytes += avail
                    totalCopied += avail
                    continue
                }

                // 2. Drain already-emitted non-filtered bytes from window
                val safeLimit = minOf(writePos, filters.filterStart)
                if (readPos < safeLimit) {
                    val avail = minOf(
                        safeLimit - readPos,
                        unpackedSize - entryOutBytes,
                        (len - totalCopied).toLong(),
                    ).toInt()
                    copyFromWindow(readPos, b, off + totalCopied, avail)
                    readPos += avail
                    entryOutBytes += avail
                    totalCopied += avail
                    continue
                }

                // 3. If we've reached the start of a pending filter block, run it
                if (filters.stack.isNotEmpty() && readPos == filters.filterStart) {
                    val first = filters.stack.first()
                    val filterEnd = first.blockStartPos + first.blockLength
                    if (writePos < filterEnd && !entryDone) {
                        decodeMore(filterEnd)
                        continue
                    }
                    filters.stack.removeFirst()
                    filters.executeChain(first, window, windowMask, entryOutBytes)
                    continue
                }

                if (entryDone || ppmdEod) break

                // 4. Decode more data into the window (bounded to prevent wrapping past readPos)
                val maxEmitTarget = if (windowSize > 260) {
                    readPos + (windowSize - 260).toLong()
                } else {
                    readPos + windowSize.toLong()
                }
                val entryEndTarget = readPos + (unpackedSize - entryOutBytes)
                val target = minOf(maxEmitTarget, entryEndTarget, filters.filterStart)
                if (target <= writePos) {
                    // Only possible if a filter starts right at writePos (handled in step 3)
                    if (filters.stack.isNotEmpty() && readPos == filters.filterStart) continue
                    break
                }
                decodeMore(target)
            }
            return if (totalCopied == 0 && (entryDone || entryOutBytes >= unpackedSize || ppmdEod)) {
                -1
            } else {
                totalCopied
            }
        }

        private fun decodeMore(targetWritePos: Long) {
            var guard = 0
            while (writePos < targetWritePos && !entryDone && !ppmdEod) {
                if (guard++ > 10_000_000) {
                    throw RarCorruptException("RAR4 decoder made no progress")
                }
                if (startNewTable) {
                    parseCodes(br)
                }
                if (isPpmdBlock) {
                    val decoder = ppmd ?: throw RarCorruptException("PPMd decoder not initialized")
                    val sym = decoder.decodeSymbol()
                    if (sym < 0) throw RarCorruptException("Invalid RAR PPMd symbol: $sym")
                    if (sym != ppmdEscape) {
                        emitLiteral(sym)
                    } else {
                        val code = decoder.decodeSymbol()
                        if (code < 0) throw RarCorruptException("Invalid RAR PPMd escape code")
                        when (code) {
                            0 -> {
                                startNewTable = true
                                continue
                            }
                            2 -> {
                                ppmdEod = true
                                entryDone = true
                                break
                            }
                            3 -> {
                                throw RarUnsupportedException("RAR PPMd embedded filters are not supported")
                            }
                            4 -> {
                                var lzssOff = 0
                                for (k in 0 until 3) {
                                    val c = decoder.decodeSymbol()
                                    if (c < 0) throw RarCorruptException("Truncated PPMd match offset")
                                    lzssOff = (lzssOff shl 8) or c
                                }
                                val matchLen = decoder.decodeSymbol()
                                if (matchLen < 0) throw RarCorruptException("Truncated PPMd match length")
                                emitMatch(lzssOff + 2, matchLen + 32)
                            }
                            5 -> {
                                val matchLen = decoder.decodeSymbol()
                                if (matchLen < 0) throw RarCorruptException("Truncated PPMd RLE length")
                                emitMatch(1, matchLen + 4)
                            }
                            else -> {
                                emitLiteral(sym)
                            }
                        }
                    }
                    // Yield promptly once we have at least one full buffer chunk
                    if (writePos - readPos >= 32 * 1024) break
                } else {
                    val sym = mainCode.decode(br)
                    if (sym < 256) {
                        emitLiteral(sym)
                    } else if (sym == 256) {
                        val newFile = br.readBits(1) == 0
                        if (newFile) {
                            startNewTable = br.readBits(1) != 0
                            entryDone = true
                            break
                        } else {
                            parseCodes(br)
                        }
                    } else if (sym == 257) {
                        readFilterDef(br)
                        if (filters.filterStart <= writePos) break
                    } else if (sym == 258) {
                        if (lastLength != 0) {
                            emitMatch(lastOffset, lastLength)
                        }
                    } else if (sym <= 262) {
                        val offsIndex = sym - 259
                        val offs = oldOffset[offsIndex]
                        val lenSym = lengthCode.decode(br)
                        if (lenSym !in LENGTH_BASES.indices) throw RarCorruptException("Invalid RAR4 length symbol")
                        var matchLen = LENGTH_BASES[lenSym] + 2
                        val lbits = LENGTH_BITS[lenSym]
                        if (lbits > 0) matchLen += br.readBits(lbits)
                        for (i in offsIndex downTo 1) oldOffset[i] = oldOffset[i - 1]
                        oldOffset[0] = offs
                        lastOffset = offs
                        lastLength = matchLen
                        emitMatch(offs, matchLen)
                    } else if (sym <= 270) {
                        val idx = sym - 263
                        var offs = SHORT_BASES[idx] + 1
                        val sbits = SHORT_BITS[idx]
                        if (sbits > 0) offs += br.readBits(sbits)
                        for (i in 3 downTo 1) oldOffset[i] = oldOffset[i - 1]
                        oldOffset[0] = offs
                        lastOffset = offs
                        lastLength = 2
                        emitMatch(offs, 2)
                    } else {
                        val idx = sym - 271
                        if (idx !in LENGTH_BASES.indices) throw RarCorruptException("Invalid RAR4 long length symbol")
                        var matchLen = LENGTH_BASES[idx] + 3
                        val lbits = LENGTH_BITS[idx]
                        if (lbits > 0) matchLen += br.readBits(lbits)

                        val offSym = offsetCode.decode(br)
                        if (offSym !in OFFSET_BASES.indices) throw RarCorruptException("Invalid RAR4 offset symbol")
                        var offs = OFFSET_BASES[offSym] + 1
                        val obits = OFFSET_BITS[offSym]
                        if (obits > 0) {
                            if (offSym > 9) {
                                if (obits > 4) {
                                    offs += br.readBits(obits - 4) shl 4
                                }
                                if (numLowOffsetRepeats > 0) {
                                    numLowOffsetRepeats--
                                    offs += lastLowOffset
                                } else {
                                    val lowSym = lowOffsetCode.decode(br)
                                    if (lowSym == 16) {
                                        numLowOffsetRepeats = 15
                                        offs += lastLowOffset
                                    } else {
                                        offs += lowSym
                                        lastLowOffset = lowSym
                                    }
                                }
                            } else {
                                offs += br.readBits(obits)
                            }
                        }
                        if (offs >= 0x40000) matchLen++
                        if (offs >= 0x2000) matchLen++
                        for (i in 3 downTo 1) oldOffset[i] = oldOffset[i - 1]
                        oldOffset[0] = offs
                        lastOffset = offs
                        lastLength = matchLen
                        emitMatch(offs, matchLen)
                    }
                    // Stop right before a pending filter block so it executes cleanly
                    if (filters.filterStart <= writePos) break
                }
            }
        }

        private fun copyFromWindow(startPos: Long, dst: ByteArray, dstOff: Int, count: Int) {
            val mask = windowMask
            val startIdx = (startPos and mask.toLong()).toInt()
            val first = min(count, windowSize - startIdx)
            System.arraycopy(window, startIdx, dst, dstOff, first)
            if (first < count) {
                System.arraycopy(window, 0, dst, dstOff + first, count - first)
            }
        }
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
        private const val MAX_SYMBOLS = 20
        private const val MAINCODE_SIZE = 299
        private const val OFFSETCODE_SIZE = 60
        private const val LOWOFFSETCODE_SIZE = 17
        private const val LENGTHCODE_SIZE = 28
        private const val HUFFMAN_TABLE_SIZE =
            MAINCODE_SIZE + OFFSETCODE_SIZE + LOWOFFSETCODE_SIZE + LENGTHCODE_SIZE

        private val LENGTH_BASES = intArrayOf(
            0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16, 20,
            24, 28, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224,
        )
        private val LENGTH_BITS = intArrayOf(
            0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2,
            2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5,
        )
        private val OFFSET_BASES = intArrayOf(
            0, 1, 2, 3, 4, 6, 8, 12, 16, 24, 32, 48,
            64, 96, 128, 192, 256, 384, 512, 768, 1024, 1536, 2048, 3072,
            4096, 6144, 8192, 12288, 16384, 24576, 32768, 49152, 65536, 98304,
            131072, 196608, 262144, 327680, 393216, 458752, 524288, 589824,
            655360, 720896, 786432, 851968, 917504, 983040, 1048576, 1310720,
            1572864, 1835008, 2097152, 2359296, 2621440, 2883584, 3145728,
            3407872, 3670016, 3932160,
        )
        private val OFFSET_BITS = intArrayOf(
            0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4,
            5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10,
            11, 11, 12, 12, 13, 13, 14, 14, 15, 15, 16, 16,
            16, 16, 16, 16, 16, 16, 16, 16, 16, 16, 16, 16,
            18, 18, 18, 18, 18, 18, 18, 18, 18, 18, 18, 18,
        )
        private val SHORT_BASES = intArrayOf(0, 4, 8, 16, 32, 64, 128, 192)
        private val SHORT_BITS = intArrayOf(2, 2, 3, 4, 5, 6, 6, 6)
    }
}
