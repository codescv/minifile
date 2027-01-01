// Decoding algorithm derived from libarchive (https://github.com/libarchive/libarchive), BSD-2-Clause. See THIRD_PARTY_NOTICES.md.
// PPMd7 (PPMd var.H) codec derived from libarchive/archive_ppmd7.c (Igor Pavlov / Dmitry Shkarin, public domain).
package com.minifile.explorer.core.ops.rar

import java.io.Closeable
import java.io.File

/**
 * Pure-JVM offset-based PPMd7 (var.H) decoder with the RAR range decoder (`PpmdRAR_RangeDec`).
 * All contexts, states, and text live in a single flat [RarByteArena] heap with 12-byte units
 * (on-heap `ByteArray` when `<= 16 MiB`, demand-paged off-heap mmap when larger).
 */
internal class RarPpmd7(var readByte: () -> Int) : Closeable {
    private var base: RarByteArena? = null
    private var baseSize = 0
    private var memSize = 0
    private var alignOffset = 0
    private var loUnit = 0
    private var hiUnit = 0
    private var textPtr = 0
    private var unitsStart = 0
    private var glueCount = 0

    private var minContext = 0
    private var maxContext = 0
    private var foundState = 0
    private var orderFall = 0
    var initEsc = 0
    private var prevSuccess = 0
    private var maxOrder = 0
    private var hiBitsFlag = 0
    private var runLength = 0
    private var initRL = 0

    private val indx2Units = IntArray(PPMD_NUM_INDEXES)
    private val units2Indx = IntArray(128)
    private val freeList = IntArray(PPMD_NUM_INDEXES)
    private val ns2Indx = IntArray(256)
    private val ns2BSIndx = IntArray(256)
    private val hb2Flag = IntArray(256)

    // SEE contexts: 25 * 16, flat arrays
    private val seeSumm = IntArray(25 * 16)
    private val seeShift = IntArray(25 * 16)
    private val seeCount = IntArray(25 * 16)
    private var dummySeeSumm = 0
    private var dummySeeShift = PPMD_PERIOD_BITS
    private var dummySeeCount = 64

    // BinSumm[128][64]
    private val binSumm = IntArray(128 * 64)

    // Scratch arrays (avoid allocation per symbol)
    private val charMask = BooleanArray(256)
    private val psStates = IntArray(256)
    private val succPs = IntArray(PPMD7_MAX_ORDER)

    // Range decoder state (unsigned 32-bit held in Long or masked Int)
    private var rcRange: Long = 0L
    private var rcCode: Long = 0L
    private var rcLow: Long = 0L
    private var rcBottom: Long = 0L

    var isAllocated: Boolean = false
        private set

    init {
        var i = 0
        var k = 0
        while (i < PPMD_NUM_INDEXES) {
            var step = if (i >= 12) 4 else (i ushr 2) + 1
            do {
                units2Indx[k++] = i
            } while (--step > 0)
            indx2Units[i] = k
            i++
        }
        ns2BSIndx[0] = 0
        ns2BSIndx[1] = 2
        for (j in 2 until 11) ns2BSIndx[j] = 4
        for (j in 11 until 256) ns2BSIndx[j] = 6

        for (j in 0 until 3) ns2Indx[j] = j
        var m = 3
        k = 1
        for (j in 3 until 256) {
            ns2Indx[j] = m
            if (--k == 0) k = (++m) - 2
        }
        for (j in 0 until 0x40) hb2Flag[j] = 0
        for (j in 0x40 until 0x100) hb2Flag[j] = 8
    }

    fun alloc(size: Int, maxMemoryBytes: Long, scratchDir: File? = null): Boolean {
        if (size < UNIT_SIZE) return false
        if (size.toLong() > maxMemoryBytes) {
            throw RarUnsupportedException(
                "Dictionary too large for this device (${RarByteArena.formatSize(size.toLong())} requested, limit ${RarByteArena.formatSize(maxMemoryBytes)})",
            )
        }
        if (base == null || memSize != size) {
            val align = 4 - (size and 3)
            val total = align + size + UNIT_SIZE
            if (total.toLong() > maxMemoryBytes + UNIT_SIZE + 8) {
                throw RarUnsupportedException(
                    "Dictionary too large for this device (${RarByteArena.formatSize(total.toLong())} requested, limit ${RarByteArena.formatSize(maxMemoryBytes)})",
                )
            }
            close()
            base = RarByteArena.allocate(total.toLong(), scratchDir)
            baseSize = total
            alignOffset = align
            memSize = size
            isAllocated = true
        }
        return true
    }

    override fun close() {
        base?.close()
        base = null
        baseSize = 0
        memSize = 0
        isAllocated = false
    }

    fun initModel(order: Int) {
        maxOrder = order.coerceIn(PPMD7_MIN_ORDER, PPMD7_MAX_ORDER)
        restartModel()
        dummySeeShift = PPMD_PERIOD_BITS
        dummySeeSumm = 0
        dummySeeCount = 64
    }

    fun initRangeDecoder(): Boolean {
        rcLow = 0L
        rcRange = 0xFFFFFFFFL
        rcCode = 0L
        for (i in 0 until 4) {
            val b = readByte()
            if (b < 0) return false
            rcCode = ((rcCode shl 8) or (b.toLong() and 0xFFL)) and 0xFFFFFFFFL
        }
        rcBottom = 0x8000L
        return rcCode < 0xFFFFFFFFL
    }

    // ---- Little-endian memory helpers ----
    private fun u8(off: Int): Int = base!!.getByte(off).toInt() and 0xFF
    private fun s8(off: Int): Byte = base!!.getByte(off)
    private fun set8(off: Int, v: Int) {
        base!!.setByte(off, v.toByte())
    }

    private fun u16(off: Int): Int {
        val b = base!!
        return (b.getByte(off).toInt() and 0xFF) or ((b.getByte(off + 1).toInt() and 0xFF) shl 8)
    }

    private fun set16(off: Int, v: Int) {
        val b = base!!
        b.setByte(off, v.toByte())
        b.setByte(off + 1, (v ushr 8).toByte())
    }

    private fun u32(off: Int): Int {
        val b = base!!
        return (b.getByte(off).toInt() and 0xFF) or
            ((b.getByte(off + 1).toInt() and 0xFF) shl 8) or
            ((b.getByte(off + 2).toInt() and 0xFF) shl 16) or
            ((b.getByte(off + 3).toInt() and 0xFF) shl 24)
    }

    private fun set32(off: Int, v: Int) {
        val b = base!!
        b.setByte(off, v.toByte())
        b.setByte(off + 1, (v ushr 8).toByte())
        b.setByte(off + 2, (v ushr 16).toByte())
        b.setByte(off + 3, (v ushr 24).toByte())
    }

    // Context layout (12 bytes): NumStats u16 @+0, SummFreq u16 @+2, Stats u32 @+4, Suffix u32 @+8
    // OneState(ctx) = ctx + 2 (Symbol u8 @+2, Freq u8 @+3, SuccessorLow u16 @+4, SuccessorHigh u16 @+6)
    // State layout (6 bytes): Symbol u8 @+0, Freq u8 @+1, SuccessorLow u16 @+2, SuccessorHigh u16 @+4
    private fun stateSuccessor(s: Int): Int = u16(s + 2) or (u16(s + 4) shl 16)
    private fun setStateSuccessor(s: Int, v: Int) {
        set16(s + 2, v and 0xFFFF)
        set16(s + 4, (v ushr 16) and 0xFFFF)
    }

    private fun copyState(dst: Int, src: Int) {
        val b = base!!
        b.setByte(dst, b.getByte(src))
        b.setByte(dst + 1, b.getByte(src + 1))
        b.setByte(dst + 2, b.getByte(src + 2))
        b.setByte(dst + 3, b.getByte(src + 3))
        b.setByte(dst + 4, b.getByte(src + 4))
        b.setByte(dst + 5, b.getByte(src + 5))
    }

    private fun swapStates(a: Int, bOff: Int) {
        val mem = base!!
        for (k in 0 until 6) {
            val t = mem.getByte(a + k)
            mem.setByte(a + k, mem.getByte(bOff + k))
            mem.setByte(bOff + k, t)
        }
    }

    private fun mem12Copy(dst: Int, src: Int, numUnits: Int) {
        base!!.copyWithin(src, dst, numUnits * UNIT_SIZE)
    }

    private fun insertNode(node: Int, indx: Int) {
        set32(node, freeList[indx])
        freeList[indx] = node
    }

    private fun removeNode(indx: Int): Int {
        val node = freeList[indx]
        freeList[indx] = u32(node)
        return node
    }

    private fun splitBlock(ptr: Int, oldIndx: Int, newIndx: Int) {
        val nu = indx2Units[oldIndx] - indx2Units[newIndx]
        val tail = ptr + indx2Units[newIndx] * UNIT_SIZE
        var i = units2Indx[nu - 1]
        if (indx2Units[i] != nu) {
            val k = indx2Units[--i]
            insertNode(tail + k * UNIT_SIZE, nu - k - 1)
        }
        insertNode(tail, i)
    }

    private fun glueFreeBlocks() {
        val head = alignOffset + memSize
        var n = head
        glueCount = 255
        for (i in 0 until PPMD_NUM_INDEXES) {
            val nu = indx2Units[i]
            var next = freeList[i]
            freeList[i] = 0
            while (next != 0) {
                val node = next
                set32(node + 4, n) // node.Next = n
                set32(n + 8, node) // n.Prev = node
                n = node
                next = u32(node) // stored free link at +0
                set16(node, 0) // Stamp = 0
                set16(node + 2, nu) // NU = nu
            }
        }
        set16(head, 1) // head.Stamp = 1
        set32(head + 4, n) // head.Next = n
        set32(n + 8, head) // n.Prev = head
        if (loUnit != hiUnit) {
            set16(loUnit, 1) // loUnit.Stamp = 1
        }
        while (n != head) {
            var nu = u16(n + 2)
            while (true) {
                val node2 = n + nu * UNIT_SIZE
                if (node2 + 12 > baseSize) break
                val nu2 = u16(node2 + 2)
                val combined = nu + nu2
                if (u16(node2) != 0 || combined >= 0x10000) break
                nu = combined
                val prev2 = u32(node2 + 8)
                val next2 = u32(node2 + 4)
                set32(prev2 + 4, next2)
                set32(next2 + 8, prev2)
                set16(n + 2, nu)
            }
            n = u32(n + 4)
        }
        n = u32(head + 4)
        while (n != head) {
            var node = n
            val next = u32(node + 4)
            var nu = u16(node + 2)
            while (nu > 128) {
                insertNode(node, PPMD_NUM_INDEXES - 1)
                nu -= 128
                node += 128 * UNIT_SIZE
            }
            var i = units2Indx[nu - 1]
            if (indx2Units[i] != nu) {
                val k = indx2Units[--i]
                insertNode(node + k * UNIT_SIZE, nu - k - 1)
            }
            insertNode(node, i)
            n = next
        }
    }

    private fun allocUnitsRare(indx: Int): Int {
        if (glueCount == 0) {
            glueFreeBlocks()
            if (freeList[indx] != 0) return removeNode(indx)
        }
        var i = indx
        while (true) {
            if (++i == PPMD_NUM_INDEXES) {
                val numBytes = indx2Units[indx] * UNIT_SIZE
                glueCount--
                return if (unitsStart - textPtr > numBytes) {
                    unitsStart -= numBytes
                    unitsStart
                } else {
                    0
                }
            }
            if (freeList[i] != 0) {
                val ret = removeNode(i)
                splitBlock(ret, i, indx)
                return ret
            }
        }
    }

    private fun allocUnits(indx: Int): Int {
        if (freeList[indx] != 0) return removeNode(indx)
        val numBytes = indx2Units[indx] * UNIT_SIZE
        if (numBytes <= hiUnit - loUnit) {
            val ret = loUnit
            loUnit += numBytes
            return ret
        }
        return allocUnitsRare(indx)
    }

    private fun shrinkUnits(oldPtr: Int, oldNU: Int, newNU: Int): Int {
        val i0 = units2Indx[oldNU - 1]
        val i1 = units2Indx[newNU - 1]
        if (i0 == i1) return oldPtr
        if (freeList[i1] != 0) {
            val ptr = removeNode(i1)
            mem12Copy(ptr, oldPtr, newNU)
            insertNode(oldPtr, i0)
            return ptr
        }
        splitBlock(oldPtr, i0, i1)
        return oldPtr
    }

    private fun restartModel() {
        freeList.fill(0)
        textPtr = alignOffset
        hiUnit = textPtr + memSize
        unitsStart = hiUnit - (memSize / 8 / UNIT_SIZE) * 7 * UNIT_SIZE
        loUnit = unitsStart
        glueCount = 0

        orderFall = maxOrder
        initRL = -(if (maxOrder < 12) maxOrder else 12) - 1
        runLength = initRL
        prevSuccess = 0

        hiUnit -= UNIT_SIZE
        minContext = hiUnit
        maxContext = hiUnit
        set32(minContext + 8, 0) // Suffix = 0
        set16(minContext, 256) // NumStats = 256
        set16(minContext + 2, 257) // SummFreq = 257
        foundState = loUnit
        loUnit += (256 / 2) * UNIT_SIZE
        set32(minContext + 4, foundState) // Stats
        for (i in 0 until 256) {
            val s = foundState + i * 6
            set8(s, i)
            set8(s + 1, 1)
            setStateSuccessor(s, 0)
        }
        for (i in 0 until 128) {
            for (k in 0 until 8) {
                val val16 = (PPMD_BIN_SCALE - INIT_BIN_ESC[k] / (i + 2)) and 0xFFFF
                var m = k
                while (m < 64) {
                    binSumm[i * 64 + m] = val16
                    m += 8
                }
            }
        }
        for (i in 0 until 25) {
            for (k in 0 until 16) {
                val idx = i * 16 + k
                seeShift[idx] = PPMD_PERIOD_BITS - 4
                seeSumm[idx] = (5 * i + 10) shl seeShift[idx]
                seeCount[idx] = 4
            }
        }
    }

    private fun createSuccessors(skip: Boolean): Int {
        var c = minContext
        val upBranch = stateSuccessor(foundState)
        var numPs = 0
        if (!skip) succPs[numPs++] = foundState
        val fSym = u8(foundState)

        while (u32(c + 8) != 0) {
            c = u32(c + 8)
            val s: Int = if (u16(c) != 1) {
                var p = u32(c + 4)
                while (u8(p) != fSym) p += 6
                p
            } else {
                c + 2
            }
            val successor = stateSuccessor(s)
            if (successor != upBranch) {
                c = successor
                if (numPs == 0) return c
                break
            }
            if (numPs >= succPs.size) return 0
            succPs[numPs++] = s
        }

        val upSym = u8(upBranch)
        val upSucc = upBranch + 1
        val upFreq: Int
        if (u16(c) == 1) {
            upFreq = u8(c + 3)
        } else {
            var s = u32(c + 4)
            while (u8(s) != upSym) s += 6
            val cf = u8(s + 1) - 1
            val s0 = u16(c + 2) - u16(c) - cf
            upFreq = (1 + if (2 * cf <= s0) {
                if (5 * cf > s0) 1 else 0
            } else {
                if (s0 == 0) 0 else (2 * cf + 3 * s0 - 1) / (2 * s0)
            }) and 0xFF
        }

        while (numPs != 0) {
            val c1: Int
            if (hiUnit != loUnit) {
                hiUnit -= UNIT_SIZE
                c1 = hiUnit
            } else if (freeList[0] != 0) {
                c1 = removeNode(0)
            } else {
                c1 = allocUnitsRare(0)
                if (c1 == 0) return 0
            }
            set16(c1, 1) // NumStats = 1
            set8(c1 + 2, upSym)
            set8(c1 + 3, upFreq)
            setStateSuccessor(c1 + 2, upSucc)
            set32(c1 + 8, c) // Suffix
            setStateSuccessor(succPs[--numPs], c1)
            c = c1
        }
        return c
    }

    private fun updateModel() {
        var fSuccessor = stateSuccessor(foundState)
        val fSym = u8(foundState)
        val fFreq = u8(foundState + 1)
        if (fFreq < MAX_FREQ / 4 && u32(minContext + 8) != 0) {
            val c = u32(minContext + 8)
            if (u16(c) == 1) {
                val sFreq = u8(c + 3)
                if (sFreq < 32) set8(c + 3, sFreq + 1)
            } else {
                var s = u32(c + 4)
                if (u8(s) != fSym) {
                    do {
                        s += 6
                    } while (u8(s) != fSym)
                    if (u8(s + 1) >= u8(s - 5)) {
                        swapStates(s, s - 6)
                        s -= 6
                    }
                }
                val sf = u8(s + 1)
                if (sf < MAX_FREQ - 9) {
                    set8(s + 1, sf + 2)
                    set16(c + 2, u16(c + 2) + 2)
                }
            }
        }

        if (orderFall == 0) {
            val next = createSuccessors(true)
            minContext = next
            maxContext = next
            if (next == 0) {
                restartModel()
                return
            }
            setStateSuccessor(foundState, next)
            return
        }

        set8(textPtr++, fSym)
        var successor = textPtr
        if (textPtr >= unitsStart) {
            restartModel()
            return
        }

        if (fSuccessor != 0) {
            if (fSuccessor <= successor) {
                val cs = createSuccessors(false)
                if (cs == 0) {
                    restartModel()
                    return
                }
                fSuccessor = cs
            }
            if (--orderFall == 0) {
                successor = fSuccessor
                if (maxContext != minContext) textPtr--
            }
        } else {
            setStateSuccessor(foundState, successor)
            fSuccessor = minContext
        }

        val ns = u16(minContext)
        val s0 = u16(minContext + 2) - ns - (u8(foundState + 1) - 1)
        var c = maxContext
        while (c != minContext) {
            val ns1 = u16(c)
            if (ns1 != 1) {
                if ((ns1 and 1) == 0) {
                    val oldNU = ns1 ushr 1
                    val i = units2Indx[oldNU - 1]
                    if (i != units2Indx[oldNU]) {
                        val ptr = allocUnits(i + 1)
                        if (ptr == 0) {
                            restartModel()
                            return
                        }
                        val oldPtr = u32(c + 4)
                        mem12Copy(ptr, oldPtr, oldNU)
                        insertNode(oldPtr, i)
                        set32(c + 4, ptr)
                    }
                }
                val oldSumm = u16(c + 2)
                var summ = oldSumm + (if (2 * ns1 < ns) 1 else 0)
                summ += if (4 * ns1 <= ns && oldSumm <= 8 * ns1) 2 else 0
                set16(c + 2, summ)
            } else {
                val s = allocUnits(0)
                if (s == 0) {
                    restartModel()
                    return
                }
                copyState(s, c + 2)
                set32(c + 4, s)
                var sf = u8(s + 1)
                sf = if (sf < MAX_FREQ / 4 - 1) sf shl 1 else MAX_FREQ - 4
                set8(s + 1, sf)
                set16(c + 2, sf + initEsc + if (ns > 3) 1 else 0)
            }
            val cSumm = u16(c + 2)
            var cf = 2L * (u8(foundState + 1).toLong()) * (cSumm.toLong() + 6L)
            val sf = s0.toLong() + cSumm.toLong()
            if (cf < 6L * sf) {
                cf = 1L + (if (cf > sf) 1L else 0L) + (if (cf >= 4L * sf) 1L else 0L)
                set16(c + 2, cSumm + 3)
            } else {
                cf = 4L + (if (cf >= 9L * sf) 1L else 0L) + (if (cf >= 12L * sf) 1L else 0L) + (if (cf >= 15L * sf) 1L else 0L)
                set16(c + 2, cSumm + cf.toInt())
            }
            val st = u32(c + 4) + ns1 * 6
            setStateSuccessor(st, successor)
            set8(st, u8(foundState))
            set8(st + 1, cf.toInt())
            set16(c, ns1 + 1)
            c = u32(c + 8)
        }
        maxContext = fSuccessor
        minContext = fSuccessor
    }

    private fun rescale() {
        val mem = base!!
        val stats = u32(minContext + 4)
        var s = foundState
        val tmp0 = mem.getByte(s); val tmp1 = mem.getByte(s + 1); val tmp2 = mem.getByte(s + 2)
        val tmp3 = mem.getByte(s + 3); val tmp4 = mem.getByte(s + 4); val tmp5 = mem.getByte(s + 5)
        while (s != stats) {
            copyState(s, s - 6)
            s -= 6
        }
        mem.setByte(s, tmp0); mem.setByte(s + 1, tmp1); mem.setByte(s + 2, tmp2)
        mem.setByte(s + 3, tmp3); mem.setByte(s + 4, tmp4); mem.setByte(s + 5, tmp5)

        var escFreq = u16(minContext + 2) - u8(s + 1)
        val adder = if (orderFall != 0) 1 else 0
        val f0 = ((u8(s + 1) + 4) + adder) ushr 1
        set8(s + 1, f0)
        var sumFreq = f0

        val numStats = u16(minContext)
        var i = numStats - 1
        do {
            s += 6
            escFreq -= u8(s + 1)
            val f = (u8(s + 1) + adder) ushr 1
            set8(s + 1, f)
            sumFreq += f
            if (f > u8(s - 5)) {
                var s1 = s
                val t0 = mem.getByte(s1); val t1 = mem.getByte(s1 + 1); val t2 = mem.getByte(s1 + 2)
                val t3 = mem.getByte(s1 + 3); val t4 = mem.getByte(s1 + 4); val t5 = mem.getByte(s1 + 5)
                do {
                    copyState(s1, s1 - 6)
                    s1 -= 6
                } while (s1 != stats && f > u8(s1 - 5))
                mem.setByte(s1, t0); mem.setByte(s1 + 1, t1); mem.setByte(s1 + 2, t2)
                mem.setByte(s1 + 3, t3); mem.setByte(s1 + 4, t4); mem.setByte(s1 + 5, t5)
            }
        } while (--i > 0)

        if (u8(s + 1) == 0) {
            var zeroCount = 0
            do {
                zeroCount++
                s -= 6
            } while (u8(s + 1) == 0)
            escFreq += zeroCount
            val newNS = numStats - zeroCount
            set16(minContext, newNS)
            if (newNS == 1) {
                var tSym = u8(stats)
                var tFreq = u8(stats + 1)
                val tSucc = stateSuccessor(stats)
                do {
                    tFreq -= tFreq ushr 1
                    escFreq = escFreq ushr 1
                } while (escFreq > 1)
                insertNode(stats, units2Indx[((numStats + 1) ushr 1) - 1])
                foundState = minContext + 2
                set8(foundState, tSym)
                set8(foundState + 1, tFreq)
                setStateSuccessor(foundState, tSucc)
                return
            }
            val n0 = (numStats + 1) ushr 1
            val n1 = (newNS + 1) ushr 1
            if (n0 != n1) {
                set32(minContext + 4, shrinkUnits(stats, n0, n1))
            }
        }
        set16(minContext + 2, sumFreq + escFreq - (escFreq ushr 1))
        foundState = u32(minContext + 4)
    }

    private fun makeEscFreq(numMasked: Int): Int {
        val ns = u16(minContext)
        val nonMasked = ns - numMasked
        return if (ns != 256) {
            val suf = u32(minContext + 8)
            val idx = ns2Indx[nonMasked - 1] * 16 +
                (if (nonMasked.toLong() < ((u16(suf) - ns).toLong() and 0xFFFFFFFFL)) 1 else 0) +
                2 * (if (u16(minContext + 2) < 11 * ns) 1 else 0) +
                4 * (if (numMasked > nonMasked) 1 else 0) +
                hiBitsFlag
            lastSeeIdx = idx
            val r = seeSumm[idx] ushr seeShift[idx]
            seeSumm[idx] = (seeSumm[idx] - r) and 0xFFFF
            if (r == 0) 1 else r
        } else {
            lastSeeIdx = -1
            1
        }
    }

    private var lastSeeIdx = -1

    private fun updateSee(idx: Int) {
        if (idx < 0) return
        if (seeShift[idx] < PPMD_PERIOD_BITS && --seeCount[idx] == 0) {
            seeSumm[idx] = (seeSumm[idx] shl 1) and 0xFFFF
            seeCount[idx] = (3 shl seeShift[idx]++) and 0xFF
        }
    }

    private fun nextContext() {
        val c = stateSuccessor(foundState)
        if (orderFall == 0 && c > textPtr) {
            minContext = c
            maxContext = c
        } else {
            updateModel()
        }
    }

    private fun update1() {
        var s = foundState
        set8(s + 1, u8(s + 1) + 4)
        set16(minContext + 2, u16(minContext + 2) + 4)
        if (u8(s + 1) > u8(s - 5)) {
            swapStates(s, s - 6)
            s -= 6
            foundState = s
            if (u8(s + 1) > MAX_FREQ) rescale()
        }
        nextContext()
    }

    private fun update1_0() {
        prevSuccess = if (2 * u8(foundState + 1) > u16(minContext + 2)) 1 else 0
        runLength += prevSuccess
        set16(minContext + 2, u16(minContext + 2) + 4)
        val nf = u8(foundState + 1) + 4
        set8(foundState + 1, nf)
        if (nf > MAX_FREQ) rescale()
        nextContext()
    }

    private fun updateBin() {
        val f = u8(foundState + 1)
        set8(foundState + 1, f + if (f < 128) 1 else 0)
        prevSuccess = 1
        runLength++
        nextContext()
    }

    private fun update2() {
        set16(minContext + 2, u16(minContext + 2) + 4)
        val nf = u8(foundState + 1) + 4
        set8(foundState + 1, nf)
        if (nf > MAX_FREQ) rescale()
        runLength = initRL
        updateModel()
    }

    // ---- RAR Range Decoder ----
    private fun rcGetThreshold(total: Long): Long {
        if (total == 0L) throw RarCorruptException("Invalid PPMd zero total frequency")
        rcRange = (rcRange / total) and 0xFFFFFFFFL
        if (rcRange == 0L) throw RarCorruptException("Invalid PPMd zero range")
        return ((rcCode - rcLow) and 0xFFFFFFFFL) / rcRange
    }

    private fun rcNormalize() {
        while (true) {
            if (((rcLow xor ((rcLow + rcRange) and 0xFFFFFFFFL)) and 0xFFFFFFFFL) >= K_TOP_VALUE) {
                if (rcRange >= rcBottom) break
                rcRange = ((-rcLow) and (rcBottom - 1L)) and 0xFFFFFFFFL
            }
            val b = readByte()
            val byteVal = if (b < 0) 0L else (b.toLong() and 0xFFL)
            rcCode = ((rcCode shl 8) or byteVal) and 0xFFFFFFFFL
            rcRange = (rcRange shl 8) and 0xFFFFFFFFL
            rcLow = (rcLow shl 8) and 0xFFFFFFFFL
        }
    }

    private fun rcDecode(start: Long, size: Long) {
        rcLow = (rcLow + start * rcRange) and 0xFFFFFFFFL
        rcRange = (rcRange * size) and 0xFFFFFFFFL
        rcNormalize()
    }

    private fun rcDecodeBit(size0: Long): Int {
        val value = rcGetThreshold(PPMD_BIN_SCALE.toLong())
        return if (value < size0) {
            rcDecode(0L, size0)
            0
        } else {
            rcDecode(size0, PPMD_BIN_SCALE.toLong() - size0)
            1
        }
    }

    fun decodeSymbol(): Int {
        val nsInit = u16(minContext)
        if (nsInit != 1) {
            var s = u32(minContext + 4)
            val summ = u16(minContext + 2).toLong()
            val count = rcGetThreshold(summ)
            var hiCnt = u8(s + 1).toLong()
            if (count < hiCnt) {
                rcDecode(0L, hiCnt)
                foundState = s
                val sym = u8(s)
                update1_0()
                return sym
            }
            prevSuccess = 0
            var i = nsInit - 1
            do {
                s += 6
                val sf = u8(s + 1).toLong()
                hiCnt += sf
                if (hiCnt > count) {
                    rcDecode(hiCnt - sf, sf)
                    foundState = s
                    val sym = u8(s)
                    update1()
                    return sym
                }
            } while (--i > 0)
            if (count >= summ) return -2
            hiBitsFlag = hb2Flag[u8(foundState)]
            rcDecode(hiCnt, summ - hiCnt)
            charMask.fill(true)
            charMask[u8(s)] = false
            i = nsInit - 1
            do {
                s -= 6
                charMask[u8(s)] = false
            } while (--i > 0)
        } else {
            val suf = u32(minContext + 8)
            val row = (u8(minContext + 3) - 1).coerceIn(0, 127)
            hiBitsFlag = hb2Flag[u8(foundState)]
            val col = prevSuccess +
                ns2BSIndx[(u16(suf) - 1).coerceIn(0, 255)] +
                hiBitsFlag +
                2 * hb2Flag[u8(minContext + 2)] +
                ((runLength ushr 26) and 0x20)
            val probIdx = row * 64 + (col and 63)
            var prob = binSumm[probIdx]
            if (rcDecodeBit(prob.toLong()) == 0) {
                prob = (prob + (1 shl PPMD_INT_BITS) - ppmdGetMean(prob)) and 0xFFFF
                binSumm[probIdx] = prob
                foundState = minContext + 2
                val sym = u8(foundState)
                updateBin()
                return sym
            }
            prob = (prob - ppmdGetMean(prob)) and 0xFFFF
            binSumm[probIdx] = prob
            initEsc = EXP_ESCAPE[(prob ushr 10) and 15]
            charMask.fill(true)
            charMask[u8(minContext + 2)] = false
            prevSuccess = 0
        }

        while (true) {
            val numMasked = u16(minContext)
            do {
                orderFall++
                val suf = u32(minContext + 8)
                if (suf == 0) return -1
                minContext = suf
            } while (u16(minContext) == numMasked)

            var hiCnt = 0L
            var s = u32(minContext + 4)
            var i = 0
            val num = u16(minContext) - numMasked
            while (i != num) {
                val masked = charMask[u8(s)]
                if (masked) {
                    hiCnt += u8(s + 1).toLong()
                    psStates[i] = s
                    i++
                }
                s += 6
            }

            var freqSum = makeEscFreq(numMasked).toLong()
            val seeIdx = lastSeeIdx
            freqSum += hiCnt
            val count = rcGetThreshold(freqSum)
            if (count < hiCnt) {
                var idx = 0
                var acc = 0L
                while (true) {
                    val st = psStates[idx]
                    val sf = u8(st + 1).toLong()
                    acc += sf
                    if (acc > count) {
                        rcDecode(acc - sf, sf)
                        updateSee(seeIdx)
                        foundState = st
                        val sym = u8(st)
                        update2()
                        return sym
                    }
                    idx++
                }
            }
            if (count >= freqSum) return -2
            rcDecode(hiCnt, freqSum - hiCnt)
            if (seeIdx >= 0) {
                seeSumm[seeIdx] = (seeSumm[seeIdx] + freqSum.toInt()) and 0xFFFF
            }
            for (k in i - 1 downTo 0) {
                charMask[u8(psStates[k])] = false
            }
        }
    }

    private fun ppmdGetMean(summ: Int): Int =
        (summ + (1 shl (PPMD_PERIOD_BITS - 2))) ushr PPMD_PERIOD_BITS

    companion object {
        private const val PPMD7_MIN_ORDER = 2
        private const val PPMD7_MAX_ORDER = 64
        private const val PPMD_INT_BITS = 7
        private const val PPMD_PERIOD_BITS = 7
        private const val PPMD_BIN_SCALE = 1 shl (PPMD_INT_BITS + PPMD_PERIOD_BITS)
        private const val PPMD_N1 = 4
        private const val PPMD_N2 = 4
        private const val PPMD_N3 = 4
        private const val PPMD_N4 = (128 + 3 - PPMD_N1 - 2 * PPMD_N2 - 3 * PPMD_N3) / 4
        private const val PPMD_NUM_INDEXES = PPMD_N1 + PPMD_N2 + PPMD_N3 + PPMD_N4
        private const val UNIT_SIZE = 12
        private const val MAX_FREQ = 124
        private const val K_TOP_VALUE = 1L shl 24

        private val INIT_BIN_ESC = intArrayOf(0x3CDD, 0x1F3F, 0x59BF, 0x48F3, 0x64A1, 0x5ABC, 0x6632, 0x6051)
        private val EXP_ESCAPE = intArrayOf(25, 14, 9, 7, 5, 5, 4, 4, 4, 3, 3, 3, 2, 2, 2, 2)
    }
}
