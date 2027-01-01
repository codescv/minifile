// Decoding algorithm derived from libarchive (https://github.com/libarchive/libarchive), BSD-2-Clause. See THIRD_PARTY_NOTICES.md.
package com.minifile.explorer.core.ops.rar

import kotlin.math.abs

/**
 * Standard RAR 2.9/3.x VM filter recognizer and executor (matched by bytecode CRC32 fingerprint).
 * Supports DELTA, E8, E8E9, RGB, and AUDIO. Unknown filters throw [RarUnsupportedException].
 */
internal class Rar29Filters {
    class ProgramCode(val fingerprint: Long) {
        var usageCount: Int = 0
        var oldFilterLength: Int = 0
    }

    class FilterInstance(
        val prog: ProgramCode,
        val initialRegisters: IntArray,
        val blockStartPos: Long,
        val blockLength: Int,
    ) {
        var filteredBlockAddress: Int = 0
        var filteredBlockLength: Int = 0
    }

    private class MemBitReader(val bytes: ByteArray) {
        var offset = 0
        private var bits = 0L
        private var available = 0
        var atEof = false

        fun readBits(count: Int): Int {
            if (count == 0) return 0
            while (available < count && offset < bytes.size) {
                bits = (bits shl 8) or (bytes[offset++].toLong() and 0xFFL)
                available += 8
            }
            if (count > available) {
                atEof = true
                return 0
            }
            available -= count
            val mask = if (count == 32) -1L else (1L shl count) - 1L
            return ((bits ushr available) and mask).toInt()
        }

        fun nextVmNumber(): Int = when (readBits(2)) {
            0 -> readBits(4)
            1 -> {
                val v = readBits(8)
                if (v >= 16) v else (0xFFFFFF00.toInt() or (v shl 4) or readBits(4))
            }
            2 -> readBits(16)
            else -> readBits(32)
        }
    }

    private val programs = ArrayList<ProgramCode>()
    val stack = ArrayDeque<FilterInstance>()
    private var lastFilterNum = 0
    private var vmMemory = ByteArray(0)

    var filterStart: Long = Long.MAX_VALUE
    var lastEnd: Long = 0L
    var readyBytes: ByteArray? = null
    var readyOffset: Int = 0
    var readyLength: Int = 0

    fun reset() {
        programs.clear()
        stack.clear()
        lastFilterNum = 0
        filterStart = Long.MAX_VALUE
        lastEnd = 0L
        readyBytes = null
        readyOffset = 0
        readyLength = 0
    }

    fun parseFilter(bytes: ByteArray, flags: Int, lzssPosition: Long, windowSize: Int) {
        val br = MemBitReader(bytes)
        val num: Int
        if ((flags and 0x80) != 0) {
            var n = br.nextVmNumber()
            if (n == 0) {
                stack.clear()
                programs.clear()
            } else {
                n--
            }
            if (n < 0 || n > programs.size) {
                throw RarCorruptException("Invalid RAR VM filter index: $n")
            }
            lastFilterNum = n
            num = n
        } else {
            num = lastFilterNum
        }

        var prog: ProgramCode? = if (num < programs.size) programs[num] else null
        if (prog != null) prog.usageCount++

        var blockStartPos = (br.nextVmNumber().toLong() and 0xFFFFFFFFL) + lzssPosition
        if ((flags and 0x40) != 0) blockStartPos += 258L

        val blockLength = if ((flags and 0x20) != 0) {
            br.nextVmNumber()
        } else {
            prog?.oldFilterLength ?: 0
        }
        if (blockLength < 0 || blockLength > windowSize || blockLength > VM_MEMORY_SIZE) {
            throw RarCorruptException("Invalid RAR VM filter block length: $blockLength")
        }

        val regs = IntArray(8)
        regs[3] = SYSTEM_GLOBAL_ADDRESS
        regs[4] = blockLength
        regs[5] = prog?.usageCount ?: 0
        regs[7] = VM_MEMORY_SIZE

        if ((flags and 0x10) != 0) {
            val mask = br.readBits(7)
            for (i in 0 until 7) {
                if ((mask and (1 shl i)) != 0) {
                    regs[i] = br.nextVmNumber()
                }
            }
        }

        if (prog == null) {
            val codeLen = br.nextVmNumber()
            if (codeLen <= 0 || codeLen > 0x10000) {
                throw RarCorruptException("Invalid RAR VM bytecode length: $codeLen")
            }
            val bytecode = ByteArray(codeLen)
            for (i in 0 until codeLen) {
                bytecode[i] = br.readBits(8).toByte()
            }
            var xor = 0
            for (i in 1 until bytecode.size) {
                xor = xor xor (bytecode[i].toInt() and 0xFF)
            }
            if ((bytecode[0].toInt() and 0xFF) != xor) {
                throw RarCorruptException("RAR VM bytecode checksum mismatch")
            }
            val fp = (codeLen.toLong() shl 32) or RarCrc32.compute(bytecode)
            if (fp !in SUPPORTED_FINGERPRINTS) {
                throw RarUnsupportedException("Unsupported RAR VM filter (0x${fp.toString(16)})")
            }
            prog = ProgramCode(fp)
            programs.add(prog)
        }
        prog.oldFilterLength = blockLength

        if ((flags and 0x08) != 0) {
            val gLen = br.nextVmNumber()
            if (gLen < 0 || gLen > USER_GLOBAL_SIZE) {
                throw RarCorruptException("Invalid RAR VM global data length: $gLen")
            }
            for (i in 0 until gLen) {
                br.readBits(8)
            }
        }

        if (br.atEof) {
            throw RarCorruptException("Truncated RAR VM filter definition")
        }

        val instance = FilterInstance(prog, regs, blockStartPos, blockLength)
        stack.addLast(instance)
        if (stack.size == 1) {
            filterStart = blockStartPos
        }
    }

    fun executeChain(
        first: FilterInstance,
        window: ByteArray,
        windowMask: Int,
        outOffset: Long,
    ): Long {
        if (vmMemory.size < VM_MEMORY_SIZE) {
            vmMemory = ByteArray(VM_MEMORY_SIZE)
        }
        val start = first.blockStartPos
        val end = start + first.blockLength
        if (first.blockLength > VM_MEMORY_SIZE) {
            throw RarCorruptException("RAR VM filter block exceeds memory")
        }
        for (i in 0 until first.blockLength) {
            vmMemory[i] = window[((start + i) and windowMask.toLong()).toInt()]
        }
        executeOne(first, outOffset)
        var lastAddr = first.filteredBlockAddress
        var lastLen = first.filteredBlockLength

        while (stack.isNotEmpty()) {
            val next = stack.first()
            if (next.blockStartPos != filterStart || next.blockLength != lastLen) break
            stack.removeFirst()
            if (lastAddr != 0) {
                System.arraycopy(vmMemory, lastAddr, vmMemory, 0, lastLen)
            }
            executeOne(next, outOffset)
            lastAddr = next.filteredBlockAddress
            lastLen = next.filteredBlockLength
        }

        if (stack.isNotEmpty()) {
            val nextStart = stack.first().blockStartPos
            if (nextStart < end) {
                throw RarCorruptException("Overlapping RAR VM filters")
            }
            filterStart = nextStart
        } else {
            filterStart = Long.MAX_VALUE
        }
        lastEnd = end
        readyBytes = vmMemory
        readyOffset = lastAddr
        readyLength = lastLen
        return end
    }

    private fun executeOne(filter: FilterInstance, pos: Long) {
        when (filter.prog.fingerprint) {
            FP_DELTA -> execDelta(filter)
            FP_E8 -> execE8(filter, pos, e9Also = false)
            FP_E8E9 -> execE8(filter, pos, e9Also = true)
            FP_RGB -> execRgb(filter)
            FP_AUDIO -> execAudio(filter)
            else -> throw RarUnsupportedException(
                "Unsupported RAR VM filter (0x${filter.prog.fingerprint.toString(16)})",
            )
        }
    }

    private fun execDelta(filter: FilterInstance) {
        val length = filter.initialRegisters[4]
        val numChannels = filter.initialRegisters[0]
        if (length < 0 || length > WORK_SIZE / 2 || numChannels <= 0 || numChannels > 128) {
            throw RarCorruptException("Invalid RAR DELTA filter parameters")
        }
        var src = 0
        val dst = length
        for (i in 0 until numChannels) {
            var lastByte = 0
            var idx = i
            while (idx < length) {
                if (src >= dst) throw RarCorruptException("RAR DELTA filter overlap")
                lastByte = (lastByte - (vmMemory[src++].toInt() and 0xFF)) and 0xFF
                vmMemory[dst + idx] = lastByte.toByte()
                idx += numChannels
            }
        }
        filter.filteredBlockAddress = dst
        filter.filteredBlockLength = length
    }

    private fun execE8(filter: FilterInstance, pos: Long, e9Also: Boolean) {
        val length = filter.initialRegisters[4]
        val fileSize = 0x1000000
        if (length < 0 || length > WORK_SIZE || length <= 4) {
            throw RarCorruptException("Invalid RAR E8 filter parameters")
        }
        var i = 0
        while (i <= length - 5) {
            val op = vmMemory[i].toInt() and 0xFF
            if (op == 0xE8 || (e9Also && op == 0xE9)) {
                val currPos = (pos.toInt() + i + 1)
                val addr = readLe32(vmMemory, i + 1)
                if (addr < 0 && (currPos.toLong() and 0xFFFFFFFFL) >= ((addr.inv().toLong() and 0xFFFFFFFFL) + 1L)) {
                    writeLe32(vmMemory, i + 1, addr + fileSize)
                } else if (addr >= 0 && addr < fileSize) {
                    writeLe32(vmMemory, i + 1, addr - currPos)
                }
                i += 4
            }
            i++
        }
        filter.filteredBlockAddress = 0
        filter.filteredBlockLength = length
    }

    private fun execRgb(filter: FilterInstance) {
        val stride = filter.initialRegisters[0]
        val byteOffset = filter.initialRegisters[1]
        val blockLength = filter.initialRegisters[4]
        if (blockLength < 3 || blockLength > WORK_SIZE / 2 || stride < 0 || stride > blockLength || byteOffset < 0 || byteOffset > 2) {
            throw RarCorruptException("Invalid RAR RGB filter parameters")
        }
        var src = 0
        val dst = blockLength
        for (i in 0 until 3) {
            var b = 0
            var prev = dst + i - stride
            var j = i
            while (j < blockLength) {
                if (src >= dst) throw RarCorruptException("RAR RGB filter overlap")
                if (prev >= dst) {
                    val p0 = vmMemory[prev].toInt() and 0xFF
                    val p3 = vmMemory[prev + 3].toInt() and 0xFF
                    val delta1 = abs(p3 - p0)
                    val delta2 = abs(b - p0)
                    val delta3 = abs(p3 - p0 + b - p0)
                    if (delta1 > delta2 || delta1 > delta3) {
                        b = if (delta2 <= delta3) p3 else p0
                    }
                }
                b = (b - (vmMemory[src++].toInt() and 0xFF)) and 0xFF
                vmMemory[dst + j] = b.toByte()
                prev += 3
                j += 3
            }
        }
        var i = byteOffset
        while (i < blockLength - 2) {
            val g = vmMemory[dst + i + 1].toInt() and 0xFF
            vmMemory[dst + i] = ((vmMemory[dst + i].toInt() and 0xFF) + g).toByte()
            vmMemory[dst + i + 2] = ((vmMemory[dst + i + 2].toInt() and 0xFF) + g).toByte()
            i += 3
        }
        filter.filteredBlockAddress = dst
        filter.filteredBlockLength = blockLength
    }

    private fun execAudio(filter: FilterInstance) {
        val length = filter.initialRegisters[4]
        val numChannels = filter.initialRegisters[0]
        if (length < 0 || length > WORK_SIZE / 2 || numChannels <= 0 || numChannels > 128) {
            throw RarCorruptException("Invalid RAR AUDIO filter parameters")
        }
        var src = 0
        val dst = length
        val err = IntArray(7)
        val deltaHist = IntArray(3)
        val weight = IntArray(3)
        for (ch in 0 until numChannels) {
            err.fill(0)
            deltaHist.fill(0)
            weight.fill(0)
            var lastByte = 0
            var lastDelta = 0
            var count = 0
            var j = ch
            while (j < length) {
                if (src >= dst) throw RarCorruptException("RAR AUDIO filter overlap")
                val delta = vmMemory[src++].toInt() // signed byte
                deltaHist[2] = deltaHist[1]
                deltaHist[1] = lastDelta - deltaHist[0]
                deltaHist[0] = lastDelta
                val predByte = ((8 * lastByte + weight[0] * deltaHist[0] + weight[1] * deltaHist[1] + weight[2] * deltaHist[2]) shr 3) and 0xFF
                val outByte = (predByte - delta) and 0xFF
                val predError = delta * 8
                err[0] += abs(predError)
                err[1] += abs(predError - deltaHist[0])
                err[2] += abs(predError + deltaHist[0])
                err[3] += abs(predError - deltaHist[1])
                err[4] += abs(predError + deltaHist[1])
                err[5] += abs(predError - deltaHist[2])
                err[6] += abs(predError + deltaHist[2])
                lastDelta = (outByte - lastByte).toByte().toInt()
                lastByte = outByte
                vmMemory[dst + j] = outByte.toByte()
                if ((count++ and 0x1F) == 0) {
                    var idx = 0
                    for (k in 1 until 7) {
                        if (err[k] < err[idx]) idx = k
                    }
                    err.fill(0)
                    when (idx) {
                        1 -> if (weight[0] >= -16) weight[0]--
                        2 -> if (weight[0] < 16) weight[0]++
                        3 -> if (weight[1] >= -16) weight[1]--
                        4 -> if (weight[1] < 16) weight[1]++
                        5 -> if (weight[2] >= -16) weight[2]--
                        6 -> if (weight[2] < 16) weight[2]++
                    }
                }
                j += numChannels
            }
        }
        filter.filteredBlockAddress = dst
        filter.filteredBlockLength = length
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

    companion object {
        private const val VM_MEMORY_SIZE = 0x40000
        private const val WORK_SIZE = 0x3C000
        private const val SYSTEM_GLOBAL_ADDRESS = 0x3C000
        private const val USER_GLOBAL_SIZE = 0x2000

        private const val FP_DELTA = 0x1D0E06077DL
        private const val FP_E8 = 0x35AD576887L
        private const val FP_E8E9 = 0x393CD7E57EL
        private const val FP_RGB = 0x951C2C5DC8L
        private const val FP_AUDIO = 0xD8BC85E701L
        private val SUPPORTED_FINGERPRINTS = setOf(FP_DELTA, FP_E8, FP_E8E9, FP_RGB, FP_AUDIO)
    }
}
