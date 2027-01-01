// Decoding algorithm derived from libarchive (https://github.com/libarchive/libarchive), BSD-2-Clause. See THIRD_PARTY_NOTICES.md.
package com.minifile.explorer.core.ops.rar

/**
 * Canonical prefix-free Huffman decoder used by RAR4 (max 15 bits).
 * Built purely from primitive IntArrays with a fast lookup table for short codes.
 */
internal class RarHuffmanTable(val size: Int, val quickBits: Int) {
    private val decodeLen = IntArray(16)
    private val decodePos = IntArray(16)
    private val decodeNum = IntArray(size)
    private val quickLen = IntArray(1 shl quickBits)
    private val quickNum = IntArray(1 shl quickBits)
    private var maxLen = 0
    private val lengthCounts = IntArray(16)
    private val posClone = IntArray(16)

    fun build(bitLengths: ByteArray, offset: Int) {
        lengthCounts.fill(0)
        var maxCodeLen = 0
        for (i in 0 until size) {
            val len = bitLengths[offset + i].toInt() and 0x0F
            lengthCounts[len]++
            if (len > maxCodeLen) maxCodeLen = len
        }
        lengthCounts[0] = 0
        maxLen = maxCodeLen

        // Validate prefix-free code distribution is not over-subscribed:
        // sum(lc[i] * 2^(16-i)) <= 65536
        var upper = 0
        for (i in 1..15) {
            upper = (upper + lengthCounts[i]) shl 1
        }
        if (upper > 65536) {
            throw RarCorruptException("Invalid over-subscribed Huffman table")
        }

        decodeNum.fill(0)
        decodeLen[0] = 0
        decodePos[0] = 0
        upper = 0
        for (i in 1..15) {
            upper += lengthCounts[i]
            decodeLen[i] = upper shl (16 - i)
            decodePos[i] = decodePos[i - 1] + lengthCounts[i - 1]
            upper = upper shl 1
        }

        System.arraycopy(decodePos, 0, posClone, 0, 16)
        for (i in 0 until size) {
            val clen = bitLengths[offset + i].toInt() and 0x0F
            if (clen > 0) {
                val p = posClone[clen]
                if (p < size) {
                    decodeNum[p] = i
                    posClone[clen] = p + 1
                }
            }
        }

        val quickSize = 1 shl quickBits
        var curLen = 1
        val shift = 16 - quickBits
        for (code in 0 until quickSize) {
            val bitField = code shl shift
            while (curLen < 16 && bitField >= decodeLen[curLen]) {
                curLen++
            }
            quickLen[code] = if (curLen > 15) 15 else curLen
            val clampedLen = if (curLen > 15) 15 else curLen
            val dist = (bitField - decodeLen[clampedLen - 1]) ushr (16 - clampedLen)
            val pos = decodePos[clampedLen] + dist
            quickNum[code] = if (curLen < 16 && pos in 0 until size) decodeNum[pos] else 0
        }
    }

    fun decode(br: RarBitReader): Int {
        val rawField = br.peekBits(16) and 0xFFFE
        val quickLimit = decodeLen[quickBits]
        if (rawField < quickLimit) {
            val code = rawField ushr (16 - quickBits)
            br.consume(quickLen[code])
            return quickNum[code]
        }
        var bits = 15
        for (i in (quickBits + 1) until 15) {
            if (rawField < decodeLen[i]) {
                bits = i
                break
            }
        }
        br.consume(bits)
        val dist = (rawField - decodeLen[bits - 1]) ushr (16 - bits)
        val pos = decodePos[bits] + dist
        return if (pos in 0 until size) decodeNum[pos] else 0
    }

    /** Decode from a 16-bit big-endian lookahead field (used by RAR5 block-local bit reader). */
    fun decodeFromField(bitField16: Int): Int {
        val bf = bitField16 and 0xFFFE
        if (bf < decodeLen[quickBits]) {
            val code = bf ushr (16 - quickBits)
            val sym = quickNum[code]
            val len = quickLen[code]
            return (len shl 16) or sym
        }
        var bits = 15
        for (i in (quickBits + 1) until 15) {
            if (bf < decodeLen[i]) {
                bits = i
                break
            }
        }
        val dist = (bf - decodeLen[bits - 1]) ushr (16 - bits)
        val pos = decodePos[bits] + dist
        val sym = if (pos in 0 until size) decodeNum[pos] else 0
        return (bits shl 16) or sym
    }
}
