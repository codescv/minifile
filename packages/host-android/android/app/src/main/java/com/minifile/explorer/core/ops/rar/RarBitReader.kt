// Decoding algorithm derived from libarchive (https://github.com/libarchive/libarchive), BSD-2-Clause. See THIRD_PARTY_NOTICES.md.
package com.minifile.explorer.core.ops.rar

/**
 * MSB-first buffered bit reader over a streaming packed byte source.
 * Allows up to [EOF_SLACK_BYTES] trailing zero bytes after packed EOF so Huffman
 * lookahead at the tail of a block succeeds without falsely aborting early.
 */
internal class RarBitReader(
    private val readChunk: (dst: ByteArray, off: Int, len: Int) -> Int,
) {
    private val buf = ByteArray(BUF_SIZE)
    private var bufPos = 0
    private var bufEnd = 0
    private var cache: Long = 0L
    private var availableBits = 0
    private var eofReached = false
    private var slackFed = 0

    var totalBytesConsumed: Long = 0L
        private set

    fun reset() {
        bufPos = 0
        bufEnd = 0
        cache = 0L
        availableBits = 0
        eofReached = false
        slackFed = 0
        totalBytesConsumed = 0L
    }

    /** Ensure at least [bits] (<= 32) bits are buffered in [cache]. Returns false on hard EOF past slack. */
    fun ensure(bits: Int): Boolean {
        while (availableBits < bits) {
            if (bufPos >= bufEnd) {
                if (!refill()) return false
            }
            val b = buf[bufPos++].toLong() and 0xFFL
            cache = (cache shl 8) or b
            availableBits += 8
        }
        return true
    }

    fun peekBits(bits: Int): Int {
        if (bits == 0) return 0
        if (!ensure(bits)) throw RarCorruptException("Truncated RAR bitstream")
        val shift = availableBits - bits
        val mask = if (bits == 32) -1L else (1L shl bits) - 1L
        return ((cache ushr shift) and mask).toInt()
    }

    fun peekBitsOrEof(bits: Int): Int {
        if (bits == 0) return 0
        if (!ensure(bits)) return -1
        val shift = availableBits - bits
        val mask = if (bits == 32) -1L else (1L shl bits) - 1L
        return ((cache ushr shift) and mask).toInt()
    }

    fun readBits(bits: Int): Int {
        val v = peekBits(bits)
        availableBits -= bits
        return v
    }

    fun consume(bits: Int) {
        if (bits <= 0) return
        if (bits > availableBits) {
            if (!ensure(bits)) throw RarCorruptException("Truncated RAR bitstream")
        }
        availableBits -= bits
    }

    fun alignToByte() {
        val rem = availableBits and 7
        if (rem != 0) availableBits -= rem
    }

    /** Read one raw aligned byte for PPMd range decoding. Returns -1 at hard EOF past slack. */
    fun readAlignedByte(): Int {
        if (availableBits >= 8) {
            val shift = availableBits - 8
            availableBits -= 8
            return ((cache ushr shift) and 0xFFL).toInt()
        }
        availableBits = 0
        if (bufPos >= bufEnd) {
            if (!refill()) return -1
        }
        return buf[bufPos++].toInt() and 0xFF
    }

    fun readAlignedByteStrict(): Int {
        val b = readAlignedByte()
        if (b < 0) throw RarCorruptException("Truncated RAR bitstream")
        return b
    }

    private fun refill(): Boolean {
        bufPos = 0
        bufEnd = 0
        if (!eofReached) {
            val n = readChunk(buf, 0, buf.size)
            if (n > 0) {
                bufEnd = n
                totalBytesConsumed += n
                return true
            }
            eofReached = true
        }
        if (slackFed >= EOF_SLACK_BYTES) return false
        val add = minOf(buf.size, EOF_SLACK_BYTES - slackFed)
        buf.fill(0, 0, add)
        bufEnd = add
        slackFed += add
        return true
    }

    companion object {
        private const val BUF_SIZE = 16 * 1024
        const val EOF_SLACK_BYTES = 64
    }
}
