package com.minifile.explorer.core.ops.rar

import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Assume
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.security.MessageDigest

class RarLargeDictionaryTest {
    @get:Rule
    val tempFolder = TemporaryFolder()

    private fun loadResource(name: String): ByteArray {
        val stream = javaClass.getResourceAsStream("/rar/$name")
            ?: throw AssertionError("Missing fixture resource: /rar/$name")
        return stream.use { it.readBytes() }
    }

    private fun loadManifest(): JSONObject {
        val json = String(loadResource("manifest.json"), Charsets.UTF_8)
        return JSONObject(json).getJSONObject("fixtures")
    }

    private fun sha256Hex(bytes: ByteArray): String {
        val md = MessageDigest.getInstance("SHA-256")
        val digest = md.digest(bytes)
        return digest.joinToString("") { "%02x".format(it) }
    }

    private fun readVint(buf: ByteArray, start: Int): Pair<Long, Int> {
        var value = 0L
        var shift = 0
        var pos = start
        while (pos < buf.size) {
            val b = buf[pos++].toInt() and 0xFF
            value = value or ((b.toLong() and 0x7FL) shl shift)
            if ((b and 0x80) == 0) return value to pos
            shift += 7
        }
        throw IllegalStateException("Truncated vint")
    }

    private fun writeVint(out: ByteArrayOutputStream, value: Long) {
        var v = value
        while (true) {
            val b = (v and 0x7FL).toInt()
            v = v ushr 7
            if (v == 0L) {
                out.write(b)
                return
            }
            out.write(b or 0x80)
        }
    }

    private fun writeLe32(out: ByteArrayOutputStream, v: Long) {
        out.write((v and 0xFFL).toInt())
        out.write(((v ushr 8) and 0xFFL).toInt())
        out.write(((v ushr 16) and 0xFFL).toInt())
        out.write(((v ushr 24) and 0xFFL).toInt())
    }

    /**
     * Rewrites every RAR5 FILE block header in [raw] to declare dictionary size `128 KiB << dictExp`
     * and optionally sets the `unknownSize` flag (`0x08`) so the reader cannot shrink the window
     * down to the entry's unpacked size. Recomputes valid RAR5 header CRC32s.
     */
    private fun rewriteRar5DictSize(raw: ByteArray, dictExp: Int, setUnknownSize: Boolean): ByteArray {
        val out = ByteArrayOutputStream(raw.size + 64)
        out.write(raw, 0, RarFormat.RAR5_SIG_LEN)
        var pos = RarFormat.RAR5_SIG_LEN
        while (pos + 5 <= raw.size) {
            val blockStart = pos
            pos += 4 // skip old CRC32
            val (hdrSize, hdrStart) = readVint(raw, pos)
            val hdrEnd = hdrStart + hdrSize.toInt()

            val (type, p1) = readVint(raw, hdrStart)
            val (flags, p2) = readVint(raw, p1)
            var p = p2
            val hasExtra = (flags and 0x0001L) != 0L
            val hasData = (flags and 0x0002L) != 0L
            val extraSize = if (hasExtra) {
                val r = readVint(raw, p); p = r.second; r.first
            } else {
                0L
            }
            val dataSize = if (hasData) {
                val r = readVint(raw, p); p = r.second; r.first
            } else {
                0L
            }

            if (type == 2L) { // FILE block
                val newHdr = ByteArrayOutputStream()
                writeVint(newHdr, type)
                writeVint(newHdr, flags)
                if (hasExtra) writeVint(newHdr, extraSize)
                if (hasData) writeVint(newHdr, dataSize)

                val (fileFlags, pf) = readVint(raw, p); p = pf
                val isDir = (fileFlags and 0x01L) != 0L
                val hasMtime = (fileFlags and 0x02L) != 0L
                val hasCrc = (fileFlags and 0x04L) != 0L
                val updatedFileFlags = if (setUnknownSize && !isDir) (fileFlags or 0x08L) else fileFlags
                writeVint(newHdr, updatedFileFlags)

                val (unpSize, pu) = readVint(raw, p); p = pu
                writeVint(newHdr, unpSize)
                val (attr, pa) = readVint(raw, p); p = pa
                writeVint(newHdr, attr)
                if (hasMtime) {
                    newHdr.write(raw, p, 4); p += 4
                }
                if (hasCrc) {
                    newHdr.write(raw, p, 4); p += 4
                }
                val (compInfo, pc) = readVint(raw, p); p = pc
                val updatedCompInfo = if (isDir) {
                    compInfo
                } else {
                    (compInfo and (0x1FL shl 10).inv()) or ((dictExp.toLong() and 0x0FL) shl 10)
                }
                writeVint(newHdr, updatedCompInfo)
                // Copy remaining header fields (hostOs, nameLen, name, extra area)
                newHdr.write(raw, p, hdrEnd - p)

                val hdrBytes = newHdr.toByteArray()
                val sizeVintBuf = ByteArrayOutputStream()
                writeVint(sizeVintBuf, hdrBytes.size.toLong())
                val sizeVintBytes = sizeVintBuf.toByteArray()

                var crc = RarCrc32.update(0, sizeVintBytes, 0, sizeVintBytes.size)
                crc = RarCrc32.update(crc, hdrBytes, 0, hdrBytes.size)
                writeLe32(out, crc.toLong() and 0xFFFFFFFFL)
                out.write(sizeVintBytes)
                out.write(hdrBytes)
                out.write(raw, hdrEnd, dataSize.toInt())
            } else {
                val totalLen = (hdrEnd - blockStart) + dataSize.toInt()
                out.write(raw, blockStart, totalLen)
            }
            pos = hdrEnd + dataSize.toInt()
        }
        return out.toByteArray()
    }

    @Test
    fun rar5LargeDictionaries256MBAnd1GBExtractOffHeapAndCleanUp() {
        val manifest = loadManifest()
        val normalInfo = manifest.getJSONObject("rar5_normal.rar")
        val expectedArr = normalInfo.getJSONArray("entries")
        val expectedSha = HashMap<String, String>()
        for (i in 0 until expectedArr.length()) {
            val e = expectedArr.getJSONObject(i)
            if (!e.getBoolean("isDirectory")) {
                expectedSha[e.getString("name")] = e.getString("sha256")
            }
        }
        val baseBytes = loadResource("rar5_normal.rar")

        // exp=11 -> 256 MiB, exp=12 -> 512 MiB, exp=13 -> 1 GiB
        for (dictExp in listOf(11, 12, 13)) {
            val scratch = tempFolder.newFolder("scratch_exp_$dictExp")
            val patched = rewriteRar5DictSize(baseBytes, dictExp = dictExp, setUnknownSize = true)
            val expectedDict = 0x20000L shl dictExp

            val reader = RarArchiveReader(
                openedVolumeName = "large.rar",
                openVolume = { name, off ->
                    if (name != "large.rar") return@RarArchiveReader null
                    val s = off.coerceIn(0L, patched.size.toLong()).toInt()
                    ByteArrayInputStream(patched, s, patched.size - s)
                },
                volumeExists = { it == "large.rar" },
                scratchDir = scratch,
            )

            val listed = reader.list()
            val fileEntry = listed.first { !it.isDirectory }
            assertEquals("Parsed dictSize for exp=$dictExp", expectedDict, fileEntry.dictSize)
            assertEquals("Unknown size flag preserved", -1L, fileEntry.unpackedSize)

            val extracted = HashMap<String, ByteArray>()
            reader.extract(want = { true }) { entry, stream ->
                if (!entry.isDirectory && stream != null) {
                    extracted[entry.name] = stream.readBytes()
                }
            }

            assertEquals("All files extracted for exp=$dictExp", expectedSha.size, extracted.size)
            for ((name, sha) in expectedSha) {
                assertEquals("SHA-256 mismatch for $name (exp=$dictExp)", sha, sha256Hex(extracted[name]!!))
            }

            val leftovers = scratch.listFiles()?.toList().orEmpty()
            assertTrue("Expected zero leftover temp files in scratchDir, found: $leftovers", leftovers.isEmpty())
        }
    }

    @Test
    fun rar5ExceedingExplicitMaxMemoryThrowsDescriptiveMessage() {
        val baseBytes = loadResource("rar5_normal.rar")
        val patched = rewriteRar5DictSize(baseBytes, dictExp = 12, setUnknownSize = true) // 512 MiB
        val scratch = tempFolder.newFolder("scratch_limit")
        val reader = RarArchiveReader(
            openedVolumeName = "too_big.rar",
            openVolume = { name, off ->
                if (name != "too_big.rar") return@RarArchiveReader null
                ByteArrayInputStream(patched, off.toInt(), patched.size - off.toInt())
            },
            volumeExists = { it == "too_big.rar" },
            maxMemoryBytes = 128L * 1024L * 1024L,
            scratchDir = scratch,
        )
        try {
            reader.extract(want = { true }) { _, stream -> stream?.readBytes() }
            fail("Expected RarUnsupportedException when dictionary exceeds maxMemoryBytes")
        } catch (e: RarUnsupportedException) {
            assertTrue("Expected descriptive size in message: ${e.message}", e.message!!.contains("Dictionary too large"))
            assertTrue("Expected 512 MB in message: ${e.message}", e.message!!.contains("512 MB"))
        }
    }

    @Test
    fun multiChunk2GiBArenaRingBufferCrosses1GiBBoundaryAndWraps() {
        val scratch = tempFolder.newFolder("scratch_2g")
        val twoGiB = 2L shl 30
        Assume.assumeTrue("Requires >= 2.5 GiB free in tmpdir", scratch.usableSpace >= twoGiB + (512L shl 20))
        val mask = twoGiB - 1L
        val boundary = 1L shl 30

        RarByteArena.allocate(twoGiB, scratchDir = scratch).use { arena ->
            assertTrue("2 GiB arena must be off-heap", arena.isOffHeap)
            assertEquals(twoGiB, arena.size)

            // Write pattern straddling the 1 GiB chunk boundary
            val pattern = ByteArray(64) { (it * 7 + 13).toByte() }
            val start = boundary - 20L
            arena.copyIn(start, mask, pattern, 0, pattern.size)

            // Copy match across the 1 GiB chunk boundary into wrap-around tail near 2 GiB
            val tailStart = twoGiB - 16L
            val dist = tailStart - start
            arena.copyMatch(tailStart, dist, pattern.size, mask)

            val readBackBoundary = ByteArray(pattern.size)
            arena.copyOut(start, mask, readBackBoundary, 0, pattern.size)
            assertArrayEquals("Chunk boundary readback mismatch", pattern, readBackBoundary)

            val readBackWrapped = ByteArray(pattern.size)
            arena.copyOut(tailStart, mask, readBackWrapped, 0, pattern.size)
            assertArrayEquals("2 GiB wrap-around copyMatch/copyOut mismatch", pattern, readBackWrapped)
        }

        val leftovers = scratch.listFiles()?.toList().orEmpty()
        assertTrue("Expected zero leftover temp files after 2 GiB arena close, found: $leftovers", leftovers.isEmpty())
    }

    @Test
    fun ppmd7WorksOffHeapAbove16MiBThreshold() {
        val scratch = tempFolder.newFolder("scratch_ppmd")
        val ppmd = RarPpmd7 { 0 }
        try {
            assertTrue(ppmd.alloc(32 * 1024 * 1024, 256L * 1024L * 1024L, scratchDir = scratch))
            ppmd.initModel(6)
            assertTrue(ppmd.isAllocated)
        } finally {
            ppmd.close()
        }
        val leftovers = scratch.listFiles()?.toList().orEmpty()
        assertTrue("Expected zero leftover temp files after PPMd close", leftovers.isEmpty())
    }

    @Test
    fun cleanupStaleTempFilesRemovesOnlyRarWindowTemps() {
        val scratch = tempFolder.newFolder("scratch_cleanup")
        val stale = File(scratch, "minifile-rar-win-12345.tmp").apply { writeText("stale") }
        val keep = File(scratch, "other.tmp").apply { writeText("keep") }

        RarByteArena.cleanupStaleTempFiles(scratch)

        assertFalse("Stale RAR temp should be deleted", stale.exists())
        assertTrue("Unrelated file should be preserved", keep.exists())
    }

    @Test
    fun offHeapArenaResetToZeroClearsLargeAndSmallDirtyPrefixesWithoutReallocating() {
        val scratch = tempFolder.newFolder("scratch_reset")
        val size = 32L * 1024L * 1024L
        RarByteArena.allocate(size, scratchDir = scratch).use { arena ->
            assertTrue(arena.isOffHeap)
            // 1. Small dirty prefix (<= 4 MiB -> in-place zeroing)
            arena.setByte(0L, 0x5A)
            arena.setByte(1024L * 1024L, 0x7F)
            arena.resetToZero(2L * 1024L * 1024L)
            assertEquals(0.toByte(), arena.getByte(0L))
            assertEquals(0.toByte(), arena.getByte(1024L * 1024L))

            // 2. Large dirty prefix (> 4 MiB -> truncate(0) + setLength(size) on same unlinked fd)
            arena.setByte(0L, 0x42)
            arena.setByte(6L * 1024L * 1024L, 0x33)
            arena.setByte(12L * 1024L * 1024L, 0x11)
            arena.resetToZero(16L * 1024L * 1024L)
            assertEquals(0.toByte(), arena.getByte(0L))
            assertEquals(0.toByte(), arena.getByte(6L * 1024L * 1024L))
            assertEquals(0.toByte(), arena.getByte(12L * 1024L * 1024L))

            // 3. Still writable after truncate+re-extend
            arena.setByte(8L * 1024L * 1024L, 0x66)
            assertEquals(0x66.toByte(), arena.getByte(8L * 1024L * 1024L))
        }
        assertTrue(scratch.listFiles()?.isEmpty() == true)
    }
}
