package com.minifile.explorer.bridge

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.file.StandardOpenOption

/**
 * Verifies R2-2 Mode A/B/C Range streaming semantics, >2 GiB sparse file support (3 GiB),
 * security headers (nosniff, CSP sandbox, zero ACAO), and 416 unsatisfiable handling.
 */
class MiniFileStreamHandlerTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private fun readAll(resp: MiniFileStreamHandler.StreamHttpResponse): ByteArray {
        return resp.body.use { ins ->
            val out = ByteArrayOutputStream()
            val buf = ByteArray(16 * 1024)
            while (true) {
                val n = ins.read(buf)
                if (n < 0) break
                if (n > 0) out.write(buf, 0, n)
            }
            out.toByteArray()
        }
    }

    @Test
    fun modeARangeHeaderUsesUnpositionedStreamWithAvailableHintSkipAndRangeCap() {
        val file = tempFolder.newFile("sample.mp4")
        val payload = ByteArray(4096) { (it % 251).toByte() }
        file.writeBytes(payload)

        val resp = MiniFileStreamHandler.serveLocalFile(
            file = file,
            mimeType = "video/mp4",
            method = "GET",
            rangeHeader = "bytes=1000-1499",
            queryStart = null,
            queryEnd = null,
        )

        assertEquals(206, resp.status)
        assertEquals("bytes 1000-1499/4096", resp.headers["Content-Range"])
        assertEquals("500", resp.headers["Content-Length"])
        assertEquals("bytes", resp.headers["Accept-Ranges"])
        assertEquals("nosniff", resp.headers["X-Content-Type-Options"])
        assertEquals("sandbox", resp.headers["Content-Security-Policy"])
        assertNull("Must never emit ACAO header", resp.headers["Access-Control-Allow-Origin"])

        // Mode A: Chromium checks available() == total (when <= Int.MAX_VALUE), calls skip(rangeStart), then reads until EOF at rangeEnd + 1
        resp.body.use { ins ->
            assertEquals(4096, ins.available())
            assertEquals(1000L, ins.skip(1000L))
            val slice = ins.readBytes()
            assertEquals(500, slice.size)
            assertArrayEquals(payload.copyOfRange(1000, 1500), slice)
        }
    }

    @Test
    fun modeBQuerySlicePrePositionsStreamWithoutRangeHeader() {
        val file = tempFolder.newFile("query.bin")
        val payload = ByteArray(2048) { ((it * 7) and 0xFF).toByte() }
        file.writeBytes(payload)

        val resp = MiniFileStreamHandler.serveLocalFile(
            file = file,
            mimeType = "application/octet-stream",
            method = "GET",
            rangeHeader = null,
            queryStart = "512",
            queryEnd = "767",
        )
        assertEquals(206, resp.status)
        assertEquals("bytes 512-767/2048", resp.headers["Content-Range"])
        assertEquals("256", resp.headers["Content-Length"])
        val bytes = readAll(resp)
        assertArrayEquals(payload.copyOfRange(512, 768), bytes)
    }

    @Test
    fun sparseFileAboveTwoGiBWorksInBothModeAAndModeB() {
        // 3 GiB sparse file (> Int.MAX_VALUE) with recognizable marker bytes near 3 GiB - 4 KiB
        val totalSize = 3L * 1024L * 1024L * 1024L
        val markerOffset = totalSize - 4096L
        val marker = "MINIFILE_3GIB_MARKER_OK_0123456789ABCDEF".toByteArray(Charsets.UTF_8)
        val sparseFile = File(tempFolder.root, "sparse_3gib.mp4")

        FileChannel.open(
            sparseFile.toPath(),
            StandardOpenOption.CREATE,
            StandardOpenOption.WRITE,
            StandardOpenOption.TRUNCATE_EXISTING,
        ).use { ch ->
            ch.position(markerOffset)
            ch.write(ByteBuffer.wrap(marker))
            ch.position(totalSize - 1L)
            ch.write(ByteBuffer.wrap(byteArrayOf(0x7F)))
        }
        assertEquals(totalSize, sparseFile.length())

        // Mode A (> Int.MAX_VALUE): available() MUST return 0, O(1) skip(markerOffset) must work, read stops at rangeEnd + 1
        val endOffset = markerOffset + marker.size - 1L
        val respA = MiniFileStreamHandler.serveLocalFile(
            file = sparseFile,
            mimeType = "video/mp4",
            method = "GET",
            rangeHeader = "bytes=$markerOffset-$endOffset",
            queryStart = null,
            queryEnd = null,
        )
        assertEquals(206, respA.status)
        assertEquals("bytes $markerOffset-$endOffset/$totalSize", respA.headers["Content-Range"])
        assertEquals(marker.size.toString(), respA.headers["Content-Length"])
        respA.body.use { ins ->
            assertEquals("Mode A available() MUST be 0 when total > Int.MAX_VALUE", 0, ins.available())
            assertEquals(markerOffset, ins.skip(markerOffset))
            val got = ins.readBytes()
            assertArrayEquals(marker, got)
        }

        // Mode B (> Int.MAX_VALUE): pre-positioned slice returns exact marker immediately
        val respB = MiniFileStreamHandler.serveLocalFile(
            file = sparseFile,
            mimeType = "video/mp4",
            method = "GET",
            rangeHeader = null,
            queryStart = markerOffset.toString(),
            queryEnd = endOffset.toString(),
        )
        assertEquals(206, respB.status)
        assertEquals("bytes $markerOffset-$endOffset/$totalSize", respB.headers["Content-Range"])
        assertArrayEquals(marker, readAll(respB))

        // HEAD returns empty body with Content-Length
        val respHead = MiniFileStreamHandler.serveLocalFile(
            file = sparseFile,
            mimeType = "video/mp4",
            method = "HEAD",
            rangeHeader = "bytes=$markerOffset-$endOffset",
            queryStart = null,
            queryEnd = null,
        )
        assertEquals(206, respHead.status)
        assertEquals(marker.size.toString(), respHead.headers["Content-Length"])
        assertEquals(0, readAll(respHead).size)
    }

    @Test
    fun unsatisfiableRangeReturns416AndFullRequestReturns200() {
        val file = tempFolder.newFile("small.bin").apply { writeBytes(ByteArray(128) { 42 }) }

        val r416 = MiniFileStreamHandler.serveLocalFile(
            file = file,
            mimeType = "application/octet-stream",
            method = "GET",
            rangeHeader = "bytes=500-600",
            queryStart = null,
            queryEnd = null,
        )
        assertEquals(416, r416.status)
        assertEquals("bytes */128", r416.headers["Content-Range"])

        val r200 = MiniFileStreamHandler.serveLocalFile(
            file = file,
            mimeType = "application/octet-stream",
            method = "GET",
            rangeHeader = null,
            queryStart = null,
            queryEnd = null,
        )
        assertEquals(200, r200.status)
        assertEquals("128", r200.headers["Content-Length"])
        assertFalse(r200.headers.containsKey("Content-Range"))
        assertEquals(128, readAll(r200).size)

        // Suffix range (Mode A: Range header -> unpositioned stream, skip(112) then read 16 bytes)
        val rSuffix = MiniFileStreamHandler.serveLocalFile(
            file = file,
            mimeType = "application/octet-stream",
            method = "GET",
            rangeHeader = "bytes=-16",
            queryStart = null,
            queryEnd = null,
        )
        assertEquals(206, rSuffix.status)
        assertEquals("bytes 112-127/128", rSuffix.headers["Content-Range"])
        rSuffix.body.use { ins ->
            assertEquals(128, ins.available())
            assertEquals(112L, ins.skip(112L))
            assertEquals(16, ins.readBytes().size)
        }

        // Mode A available hint boundary check
        assertEquals(Int.MAX_VALUE, MiniFileStreamHandler.modeAAvailableHint(Int.MAX_VALUE.toLong()))
        assertEquals(0, MiniFileStreamHandler.modeAAvailableHint(Int.MAX_VALUE.toLong() + 1L))
        assertTrue(MiniFileStreamHandler.modeAAvailableHint(1024L) == 1024)
    }
}
