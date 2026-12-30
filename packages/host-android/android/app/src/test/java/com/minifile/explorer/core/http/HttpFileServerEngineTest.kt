package com.minifile.explorer.core.http

import com.minifile.explorer.core.model.JsonValue
import com.minifile.explorer.core.model.MiniJson
import com.minifile.explorer.core.vfs.LocalFileSystem
import com.minifile.explorer.core.vfs.VfsPath
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.Socket
import java.net.URL
import java.nio.file.Files
import java.util.Locale
import java.util.zip.ZipInputStream

class HttpFileServerEngineTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private lateinit var rootDir: File
    private var server: HttpFileServerEngine? = null

    @Before
    fun setUp() {
        rootDir = tempFolder.newFolder("http_root")
    }

    @After
    fun tearDown() {
        server?.stop()
        server = null
    }

    private fun startServer(
        readOnly: Boolean = false,
        showHidden: Boolean = false,
    ): HttpFileServerEngine {
        val srv = HttpFileServerEngine(
            config = HttpConfig(
                port = 0,
                bindAddress = "127.0.0.1",
                root = VfsPath.Local(rootDir.canonicalPath),
                readOnly = readOnly,
                showHidden = showHidden,
            ),
            fs = LocalFileSystem(),
        )
        srv.start()
        assertTrue(srv.isRunning)
        assertTrue(srv.boundPort > 0)
        server = srv
        return srv
    }

    private data class RawHttpResponse(
        val status: Int,
        val statusLine: String,
        val headers: Map<String, String>,
        val headerList: List<Pair<String, String>>,
        val body: ByteArray,
    ) {
        val text: String get() = String(body, Charsets.UTF_8)
    }

    private fun sendRawHttp(
        port: Int,
        method: String,
        target: String,
        headers: Map<String, String> = emptyMap(),
        body: ByteArray? = null,
    ): RawHttpResponse {
        val reqHeaders = ArrayList<Pair<String, String>>()
        if (!headers.keys.any { it.equals("Host", ignoreCase = true) }) {
            reqHeaders.add("Host" to "127.0.0.1:$port")
        }
        if (!headers.keys.any { it.equals("Connection", ignoreCase = true) }) {
            reqHeaders.add("Connection" to "close")
        }
        if (body != null && !headers.keys.any { it.equals("Content-Length", ignoreCase = true) } &&
            !headers.keys.any { it.equals("Transfer-Encoding", ignoreCase = true) }
        ) {
            reqHeaders.add("Content-Length" to body.size.toString())
        }
        for ((k, v) in headers) {
            reqHeaders.add(k to v)
        }
        return sendRawHttpWithHeaderList(port, method, target, reqHeaders, body)
    }

    private fun sendRawHttpWithHeaderList(
        port: Int,
        method: String,
        target: String,
        headerList: List<Pair<String, String>>,
        body: ByteArray? = null,
    ): RawHttpResponse {
        Socket("127.0.0.1", port).use { sock ->
            sock.soTimeout = 10_000
            val out = sock.getOutputStream()

            val sb = StringBuilder()
            sb.append("$method $target HTTP/1.1\r\n")
            for ((k, v) in headerList) {
                sb.append("$k: $v\r\n")
            }
            sb.append("\r\n")
            out.write(sb.toString().toByteArray(Charsets.ISO_8859_1))
            if (body != null) {
                out.write(body)
            }
            out.flush()

            val ins = sock.getInputStream()
            val statusLine = readCrlfLine(ins) ?: error("Empty response from server")
            val status = statusLine.split(' ').getOrNull(1)?.toIntOrNull()
                ?: error("Invalid status line: $statusLine")

            val respHeaders = LinkedHashMap<String, String>()
            val respHeaderList = ArrayList<Pair<String, String>>()
            while (true) {
                val line = readCrlfLine(ins) ?: break
                if (line.isEmpty()) break
                val colon = line.indexOf(':')
                if (colon > 0) {
                    val key = line.substring(0, colon).trim().lowercase(Locale.ROOT)
                    val value = line.substring(colon + 1).trim()
                    respHeaders[key] = value
                    respHeaderList.add(key to value)
                }
            }

            val respBody = ins.readBytes()
            return RawHttpResponse(
                status = status,
                statusLine = statusLine,
                headers = respHeaders,
                headerList = respHeaderList,
                body = respBody,
            )
        }
    }

    private fun readCrlfLine(ins: InputStream): String? {
        val buf = ByteArrayOutputStream()
        var sawAny = false
        while (true) {
            val b = ins.read()
            if (b < 0) return if (sawAny) String(buf.toByteArray(), Charsets.ISO_8859_1) else null
            sawAny = true
            if (b == '\n'.code) break
            if (b != '\r'.code) buf.write(b)
        }
        return String(buf.toByteArray(), Charsets.ISO_8859_1)
    }

    @Test
    fun browseRootAndSubfolder_rendersResponsiveHtmlBreadcrumbsAndEscapesHtml() {
        File(rootDir, "notes.txt").writeText("Hello HTTP Share")
        val sub = File(rootDir, "Photos & Trips").apply { mkdirs() }
        File(sub, "<xss>.jpg").writeBytes(ByteArray(128) { 0x42 })
        File(rootDir, ".secret_hidden").writeText("hidden")

        val srv = startServer(readOnly = false, showHidden = false)

        val rootResp = sendRawHttp(srv.boundPort, "GET", "/")
        assertEquals(200, rootResp.status)
        assertTrue(rootResp.headers["content-type"].orEmpty().contains("text/html"))
        assertTrue(rootResp.text.contains("notes.txt"))
        assertTrue(rootResp.text.contains("Photos &amp; Trips"))
        assertFalse("Hidden files should be excluded when showHidden=false", rootResp.text.contains(".secret_hidden"))
        assertTrue("Read-write mode must render New Folder & Upload UI", rootResp.text.contains("New Folder"))
        assertTrue("Read-write mode must render Upload Files UI", rootResp.text.contains("Upload"))

        val subResp = sendRawHttp(srv.boundPort, "GET", "/browse?path=%2FPhotos%20%26%20Trips")
        assertEquals(200, subResp.status)
        assertTrue("Filenames must be HTML-escaped", subResp.text.contains("&lt;xss&gt;.jpg"))
        assertFalse("Raw unescaped tag must never appear", subResp.text.contains("<xss>.jpg"))
    }

    @Test
    fun rawDownloadAndRangeRequests_supportFullAnd206PartialContentAnd416InvalidRange() {
        val payload = "abcdefghijklmnopqrstuvwxyz".toByteArray(Charsets.US_ASCII)
        File(rootDir, "alphabet.txt").writeBytes(payload)
        val pdfBytes = "%PDF-1.7\n1 0 obj\n<<>>\nendobj\n%%EOF".toByteArray(Charsets.US_ASCII)
        File(rootDir, "manual.pdf").writeBytes(pdfBytes)

        val srv = startServer()

        // 1. Full GET /raw?path=/manual.pdf&download=1
        val fullPdf = sendRawHttp(srv.boundPort, "GET", "/raw?path=/manual.pdf&download=1")
        assertEquals(200, fullPdf.status)
        assertEquals("application/pdf", fullPdf.headers["content-type"])
        assertEquals(pdfBytes.size.toString(), fullPdf.headers["content-length"])
        assertEquals("bytes", fullPdf.headers["accept-ranges"])
        assertTrue(fullPdf.headers["content-disposition"].orEmpty().startsWith("attachment;"))
        assertArrayEquals(pdfBytes, fullPdf.body)

        // 2. HEAD /raw?path=/alphabet.txt
        val headResp = sendRawHttp(srv.boundPort, "HEAD", "/raw?path=/alphabet.txt")
        assertEquals(200, headResp.status)
        assertEquals("26", headResp.headers["content-length"])
        assertEquals(0, headResp.body.size)

        // 3. Explicit byte range bytes=4-9 -> "efghij"
        val rangeMid = sendRawHttp(
            port = srv.boundPort,
            method = "GET",
            target = "/raw?path=/alphabet.txt",
            headers = mapOf("Range" to "bytes=4-9"),
        )
        assertEquals(206, rangeMid.status)
        assertEquals("bytes 4-9/26", rangeMid.headers["content-range"])
        assertEquals("6", rangeMid.headers["content-length"])
        assertEquals("efghij", rangeMid.text)

        // 4. Open-ended range bytes=20- -> "uvwxyz"
        val rangeOpen = sendRawHttp(
            port = srv.boundPort,
            method = "GET",
            target = "/raw?path=/alphabet.txt",
            headers = mapOf("Range" to "bytes=20-"),
        )
        assertEquals(206, rangeOpen.status)
        assertEquals("bytes 20-25/26", rangeOpen.headers["content-range"])
        assertEquals("uvwxyz", rangeOpen.text)

        // 5. Suffix range bytes=-4 -> "wxyz"
        val rangeSuffix = sendRawHttp(
            port = srv.boundPort,
            method = "GET",
            target = "/raw?path=/alphabet.txt",
            headers = mapOf("Range" to "bytes=-4"),
        )
        assertEquals(206, rangeSuffix.status)
        assertEquals("bytes 22-25/26", rangeSuffix.headers["content-range"])
        assertEquals("wxyz", rangeSuffix.text)

        // 6. Unsatisfiable range bytes=100-200 -> 416
        val badRange = sendRawHttp(
            port = srv.boundPort,
            method = "GET",
            target = "/raw?path=/alphabet.txt",
            headers = mapOf("Range" to "bytes=100-200"),
        )
        assertEquals(416, badRange.status)
        assertEquals("bytes */26", badRange.headers["content-range"])
    }

    @Test
    fun zipEndpoint_streamsDirectoryTreeOnTheFlyAndSkipsSymlinks() {
        val docs = File(rootDir, "ProjectDocs").apply { mkdirs() }
        File(docs, "readme.md").writeText("# Project Docs\nLine 2")
        val sub = File(docs, "specs").apply { mkdirs() }
        val binData = ByteArray(4096) { idx -> (idx * 31 and 0xFF).toByte() }
        File(sub, "data.bin").writeBytes(binData)

        // Create outside secret file + symlink inside docs -> must be excluded from zip
        val outsideSecret = tempFolder.newFile("outside_secret.txt").apply {
            writeText("TOP SECRET OUTSIDE JAIL")
        }
        runCatching {
            Files.createSymbolicLink(
                File(docs, "escape_link.txt").toPath(),
                outsideSecret.toPath(),
            )
        }

        val srv = startServer()
        val zipResp = sendRawHttp(srv.boundPort, "GET", "/zip?path=/ProjectDocs")
        assertEquals(200, zipResp.status)
        assertEquals("application/zip", zipResp.headers["content-type"])
        assertTrue(zipResp.headers["content-disposition"].orEmpty().contains("ProjectDocs.zip"))

        val extracted = LinkedHashMap<String, ByteArray>()
        ZipInputStream(ByteArrayInputStream(zipResp.body)).use { zis ->
            while (true) {
                val entry = zis.nextEntry ?: break
                if (!entry.isDirectory) {
                    extracted[entry.name] = zis.readBytes()
                }
                zis.closeEntry()
            }
        }

        assertEquals(setOf("ProjectDocs/readme.md", "ProjectDocs/specs/data.bin"), extracted.keys)
        assertEquals("# Project Docs\nLine 2", String(extracted.getValue("ProjectDocs/readme.md"), Charsets.UTF_8))
        assertArrayEquals(binData, extracted.getValue("ProjectDocs/specs/data.bin"))
        assertFalse(extracted.keys.any { it.contains("escape_link") })
    }

    @Test
    fun mkdirAndUpload_supportRawOctetStreamChunkedAndMultipartUploads() {
        val srv = startServer(readOnly = false)

        // 1. POST /mkdir?path=/&name=Uploads
        val mkdirResp = sendRawHttp(srv.boundPort, "POST", "/mkdir?path=/&name=Uploads")
        assertEquals(201, mkdirResp.status)
        val uploadsDir = File(rootDir, "Uploads")
        assertTrue(uploadsDir.isDirectory)

        // 2. POST /upload?path=/Uploads&name=binary.dat (raw application/octet-stream with all 256 byte values)
        val rawBinary = ByteArray(10_000) { i -> (i and 0xFF).toByte() }
        val rawUploadResp = sendRawHttp(
            port = srv.boundPort,
            method = "POST",
            target = "/upload?path=/Uploads&name=binary.dat",
            headers = mapOf("Content-Type" to "application/octet-stream"),
            body = rawBinary,
        )
        assertEquals(201, rawUploadResp.status)
        assertArrayEquals(rawBinary, File(uploadsDir, "binary.dat").readBytes())

        // 3. POST /upload with Transfer-Encoding: chunked via HttpURLConnection
        val chunkedPayload = "Chunked stream payload ".repeat(500).toByteArray(Charsets.UTF_8)
        val conn = (URL("http://127.0.0.1:${srv.boundPort}/upload?path=/Uploads&name=chunked.txt").openConnection() as HttpURLConnection).apply {
            requestMethod = "POST"
            doOutput = true
            setChunkedStreamingMode(256)
            setRequestProperty("Content-Type", "application/octet-stream")
        }
        conn.outputStream.use { it.write(chunkedPayload) }
        assertEquals(201, conn.responseCode)
        conn.disconnect()
        assertArrayEquals(chunkedPayload, File(uploadsDir, "chunked.txt").readBytes())

        // 4. POST /upload multipart/form-data with multiple files
        val boundary = "----MiniFileBoundary987654321"
        val file1Bytes = "First multipart file content".toByteArray(Charsets.UTF_8)
        val file2Bytes = ByteArray(512) { idx -> (255 - (idx and 0xFF)).toByte() }

        val mpOut = ByteArrayOutputStream()
        fun writeAscii(s: String) = mpOut.write(s.toByteArray(Charsets.UTF_8))
        writeAscii("--$boundary\r\n")
        writeAscii("Content-Disposition: form-data; name=\"files\"; filename=\"hello.txt\"\r\n")
        writeAscii("Content-Type: text/plain\r\n\r\n")
        mpOut.write(file1Bytes)
        writeAscii("\r\n--$boundary\r\n")
        writeAscii("Content-Disposition: form-data; name=\"files\"; filename=\"bytes.bin\"\r\n")
        writeAscii("Content-Type: application/octet-stream\r\n\r\n")
        mpOut.write(file2Bytes)
        writeAscii("\r\n--$boundary--\r\n")

        val mpResp = sendRawHttp(
            port = srv.boundPort,
            method = "POST",
            target = "/upload?path=/Uploads",
            headers = mapOf("Content-Type" to "multipart/form-data; boundary=$boundary"),
            body = mpOut.toByteArray(),
        )
        assertEquals(201, mpResp.status)
        assertArrayEquals(file1Bytes, File(uploadsDir, "hello.txt").readBytes())
        assertArrayEquals(file2Bytes, File(uploadsDir, "bytes.bin").readBytes())
    }

    @Test
    fun readOnlyMode_blocksMkdirAndUploadWith403WhileAllowingReads() {
        File(rootDir, "readonly.txt").writeText("safe to read")
        val srv = startServer(readOnly = true)

        val browseResp = sendRawHttp(srv.boundPort, "GET", "/")
        assertEquals(200, browseResp.status)
        assertTrue(browseResp.text.contains("Read-only"))

        val rawResp = sendRawHttp(srv.boundPort, "GET", "/raw?path=/readonly.txt")
        assertEquals(200, rawResp.status)
        assertEquals("safe to read", rawResp.text)

        val mkdirResp = sendRawHttp(srv.boundPort, "POST", "/mkdir?path=/&name=ForbiddenDir")
        assertEquals(403, mkdirResp.status)
        assertFalse(File(rootDir, "ForbiddenDir").exists())

        val uploadResp = sendRawHttp(
            port = srv.boundPort,
            method = "POST",
            target = "/upload?path=/&name=forbidden.txt",
            headers = mapOf("Content-Type" to "application/octet-stream"),
            body = "nope".toByteArray(Charsets.UTF_8),
        )
        assertEquals(403, uploadResp.status)
        assertFalse(File(rootDir, "forbidden.txt").exists())
    }

    @Test
    fun pathTraversalAndSymlinkEscape_rejectedWith403AcrossAllEndpoints() {
        val outsideFile = tempFolder.newFile("secret_outside.txt").apply {
            writeText("DO NOT LEAK")
        }
        val outsideDir = tempFolder.newFolder("outside_dir").apply {
            File(this, "nested.txt").writeText("OUTSIDE DIR")
        }

        val symlinkFile = File(rootDir, "sym_secret.txt")
        val symlinkDir = File(rootDir, "sym_dir")
        val symlinksCreated = runCatching {
            Files.createSymbolicLink(symlinkFile.toPath(), outsideFile.toPath())
            Files.createSymbolicLink(symlinkDir.toPath(), outsideDir.toPath())
            true
        }.getOrDefault(false)

        val srv = startServer(readOnly = false)

        val traversalTargets = listOf(
            "GET" to "/browse?path=..",
            "GET" to "/browse?path=/../../etc",
            "GET" to "/raw?path=../secret_outside.txt",
            "GET" to "/raw?path=%2e%2e%2fsecret_outside.txt",
            "GET" to "/raw?path=/sub/../../secret_outside.txt",
            "GET" to "/zip?path=..",
            "GET" to "/../../secret_outside.txt",
            "POST" to "/mkdir?path=..&name=escape",
            "POST" to "/mkdir?path=/&name=../escape",
            "POST" to "/upload?path=..&name=evil.txt",
            "POST" to "/upload?path=/&name=../evil.txt",
        )

        for ((method, target) in traversalTargets) {
            val body = if (method == "POST") "x".toByteArray() else null
            val resp = sendRawHttp(srv.boundPort, method, target, body = body)
            assertEquals("Expected 403 Forbidden for $method $target", 403, resp.status)
        }

        if (symlinksCreated) {
            assertNotNull(Files.readSymbolicLink(symlinkFile.toPath()))
            assertEquals(403, sendRawHttp(srv.boundPort, "GET", "/raw?path=/sym_secret.txt").status)
            assertEquals(403, sendRawHttp(srv.boundPort, "GET", "/browse?path=/sym_dir").status)
            assertEquals(403, sendRawHttp(srv.boundPort, "GET", "/zip?path=/sym_dir").status)
            assertEquals(
                403,
                sendRawHttp(
                    srv.boundPort,
                    "POST",
                    "/upload?path=/sym_dir&name=injected.txt",
                    body = "bad".toByteArray(),
                ).status,
            )
            assertFalse(File(outsideDir, "injected.txt").exists())
        }
    }

    @Test
    fun peerEndpoints_exposeInfoEnforce405_411_SymlinkGuardAndSessionCap() {
        val srv = HttpFileServerEngine(
            config = HttpConfig(
                port = 0,
                bindAddress = "127.0.0.1",
                root = VfsPath.Local(rootDir.canonicalPath),
                readOnly = false,
                deviceId = "dev-uuid-123",
                deviceName = "Pixel\u0000 8",
                appVersion = "1.0.6",
            ),
            fs = LocalFileSystem(),
        )
        srv.start()
        server = srv

        // 1. GET /api/peer/info
        val infoResp = sendRawHttp(srv.boundPort, "GET", "/api/peer/info")
        assertEquals(200, infoResp.status)
        assertTrue(infoResp.headers["content-type"].orEmpty().contains("application/json"))
        assertTrue(infoResp.text.contains("\"app\":\"Files\""))
        assertTrue(infoResp.text.contains("\"proto\":1"))
        assertTrue(infoResp.text.contains("\"id\":\"dev-uuid-123\""))
        assertTrue(infoResp.text.contains("\"name\":\"Pixel 8\""))
        assertTrue(infoResp.text.contains("\"ver\":\"1.0.6\""))
        assertTrue(infoResp.text.contains("\"readOnly\":false"))

        // 2. Wrong HTTP methods on known /api/peer/* routes return 405 Method Not Allowed
        assertEquals(405, sendRawHttp(srv.boundPort, "POST", "/api/peer/info").status)
        assertEquals(405, sendRawHttp(srv.boundPort, "GET", "/api/peer/begin").status)
        assertEquals(405, sendRawHttp(srv.boundPort, "GET", "/api/peer/send?path=a.txt").status)
        assertEquals(405, sendRawHttp(srv.boundPort, "GET", "/api/peer/mkdir?path=dir").status)
        assertEquals(405, sendRawHttp(srv.boundPort, "GET", "/api/peer/end?session=abc").status)

        // Begin an active peer session for /api/peer/send tests (steps 3-4), then close it before step 5.
        val beginResp = sendRawHttp(srv.boundPort, "POST", "/api/peer/begin?files=2&bytes=4&device=TestPhone")
        assertEquals(200, beginResp.status)
        val sid = (MiniJson.parse(beginResp.text) as JsonValue.Obj).str("session")!!

        // 3. POST /api/peer/send without Content-Length returns 411 Length Required
        val missingLenResp = sendRawHttp(
            port = srv.boundPort,
            method = "POST",
            target = "/api/peer/send?session=$sid&path=test.txt",
            headers = emptyMap(),
            body = null,
        )
        assertEquals(411, missingLenResp.status)

        // 4. Symlink directory inside Received/ rejected with 403 Forbidden
        val outsideDir = tempFolder.newFolder("peer_outside_escape")
        val inbox = File(rootDir, "Received").apply { mkdirs() }
        val symCreated = runCatching {
            Files.createSymbolicLink(File(inbox, "sym_escape").toPath(), outsideDir.toPath())
            true
        }.getOrDefault(false)
        if (symCreated) {
            val symResp = sendRawHttp(
                port = srv.boundPort,
                method = "POST",
                target = "/api/peer/send?session=$sid&path=sym_escape/pwned.txt",
                body = "evil".toByteArray(Charsets.UTF_8),
            )
            assertEquals(403, symResp.status)
            assertFalse(File(outsideDir, "pwned.txt").exists())
        }

        assertEquals(200, sendRawHttp(srv.boundPort, "POST", "/api/peer/end?session=$sid&ok=1").status)

        // 5. Concurrent session cap (max 8 active sessions -> 9th returns 503)
        repeat(8) { idx ->
            val r = sendRawHttp(srv.boundPort, "POST", "/api/peer/begin?files=1&bytes=10&device=Phone$idx")
            assertEquals(200, r.status)
        }
        val ninth = sendRawHttp(srv.boundPort, "POST", "/api/peer/begin?files=1&bytes=10&device=Phone9")
        assertEquals(503, ninth.status)
    }

    @Test
    fun peerSendAndMkdir_requireNonEmptySessionParameter() {
        val srv = startServer(readOnly = false)
        fun assertMissingSession(resp: RawHttpResponse) {
            assertEquals(400, resp.status)
            val body = MiniJson.parse(resp.text) as JsonValue.Obj
            assertEquals("missing", body.str("code"))
        }

        // POST /api/peer/send rejects omitted, empty, and blank session parameters with 400 (code="missing").
        assertMissingSession(
            sendRawHttp(srv.boundPort, "POST", "/api/peer/send?path=no_session.txt", body = "abc".toByteArray()),
        )
        assertMissingSession(
            sendRawHttp(srv.boundPort, "POST", "/api/peer/send?session=&path=empty_session.txt", body = "abc".toByteArray()),
        )
        assertMissingSession(
            sendRawHttp(srv.boundPort, "POST", "/api/peer/send?session=%20%20&path=blank_session.txt", body = "abc".toByteArray()),
        )
        assertFalse(File(rootDir, "Received/no_session.txt").exists())
        assertFalse(File(rootDir, "Received/empty_session.txt").exists())
        assertFalse(File(rootDir, "Received/blank_session.txt").exists())

        // POST /api/peer/mkdir rejects omitted, empty, and blank session parameters with 400 (code="missing").
        assertMissingSession(sendRawHttp(srv.boundPort, "POST", "/api/peer/mkdir?path=no_session_dir"))
        assertMissingSession(sendRawHttp(srv.boundPort, "POST", "/api/peer/mkdir?session=&path=empty_session_dir"))
        assertMissingSession(sendRawHttp(srv.boundPort, "POST", "/api/peer/mkdir?session=%20%20&path=blank_session_dir"))
        assertFalse(File(rootDir, "Received/no_session_dir").exists())
        assertFalse(File(rootDir, "Received/empty_session_dir").exists())
        assertFalse(File(rootDir, "Received/blank_session_dir").exists())

        // POST /api/peer/end also returns 400 (code="missing") when session is omitted.
        assertMissingSession(sendRawHttp(srv.boundPort, "POST", "/api/peer/end"))

        // With an active session from /api/peer/begin, both /api/peer/mkdir and /api/peer/send succeed.
        val beginResp = sendRawHttp(srv.boundPort, "POST", "/api/peer/begin?files=1&bytes=2&device=Peer")
        assertEquals(200, beginResp.status)
        val sid = (MiniJson.parse(beginResp.text) as JsonValue.Obj).str("session")!!

        val mkdirResp = sendRawHttp(srv.boundPort, "POST", "/api/peer/mkdir?session=$sid&path=valid_dir")
        assertEquals(201, mkdirResp.status)
        assertTrue(File(rootDir, "Received/valid_dir").isDirectory)

        val sendResp = sendRawHttp(
            port = srv.boundPort,
            method = "POST",
            target = "/api/peer/send?session=$sid&path=valid_dir/ok.txt",
            body = "ok".toByteArray(Charsets.UTF_8),
        )
        assertEquals(201, sendResp.status)
        assertEquals("ok", File(rootDir, "Received/valid_dir/ok.txt").readText())
        assertEquals(200, sendRawHttp(srv.boundPort, "POST", "/api/peer/end?session=$sid&ok=1").status)
    }

    @Test
    fun hostAndOriginHelpers_enforcePureSyntacticLocalHostAndIpv6SafeSameOrigin() {
        val validHosts = listOf(
            "127.0.0.1",
            "127.0.0.1:8080",
            "192.168.1.42:8080",
            "10.0.0.1",
            "[::1]",
            "[::1]:8080",
            "[fe80::1%25wlan0]:8080",
            "[fe80::1%wlan0]:8080",
            "[::ffff:192.168.1.5]:8080",
            "[2001:db8::1]",
            "localhost",
            "localhost.",
            "LOCALHOST:8080",
            "pixel",
            "my-phone-8:8080",
            "pixel.local",
            "pixel.local.:8080",
            "router.lan:8080",
            "nas.home",
            "app.internal",
            "box.localdomain",
            "phone.home.arpa:8080",
            "phone.home.arpa.",
            "sub.localhost:8080",
        )
        for (h in validHosts) {
            assertTrue("Expected valid local Host: $h", HttpFileServerEngine.isLocalHostHeader(h))
        }

        val invalidHosts = listOf(
            "",
            "   ",
            "127.0.0.1 :8080",
            "127.0.0.1:8080 ",
            "user@127.0.0.1:8080",
            "127.0.0.1:8080/path",
            "127.0.0.1\\evil.com",
            "127.0.0.1:0",
            "127.0.0.1:65536",
            "127.0.0.1:abc",
            "127.0.0.1:",
            "127.0.0.1:080",
            "256.0.0.1",
            "0177.0.0.1",
            "::1",
            "[evil.example.com]:8080",
            "[::1::2]:8080",
            "[fe80::1%25]:8080",
            "[fe80::1%]:8080",
            "evil.example.com",
            "evil.example.com:8080",
            "127.0.0.1.evil.com",
            "attacker.test:8080",
            "localhost.evil.com",
            "pixel.local.evil.com",
            ".local",
            "localhost..",
            "-bad",
            "bad-",
            "bad_host",
        )
        for (h in invalidHosts) {
            assertFalse("Expected rejected Host: $h", HttpFileServerEngine.isLocalHostHeader(h))
        }

        // Same-origin positive cases (including IPv6 brackets, RFC 6874 zone IDs, default port 80)
        assertTrue(HttpFileServerEngine.isSameOrigin("http://127.0.0.1:8080", "127.0.0.1:8080"))
        assertTrue(HttpFileServerEngine.isSameOrigin("http://127.0.0.1", "127.0.0.1:80"))
        assertTrue(HttpFileServerEngine.isSameOrigin("http://127.0.0.1:80", "127.0.0.1"))
        assertTrue(HttpFileServerEngine.isSameOrigin("http://[::1]:8080", "[::1]:8080"))
        assertTrue(HttpFileServerEngine.isSameOrigin("http://[FE80::1%25wlan0]:8080", "[fe80::1%25wlan0]:8080"))
        assertTrue(HttpFileServerEngine.isSameOrigin("http://[fe80::1%25wlan0]:8080", "[fe80::1%wlan0]:8080"))
        assertTrue(HttpFileServerEngine.isSameOrigin("http://[::ffff:192.168.1.5]:8080", "[::ffff:192.168.1.5]:8080"))
        assertTrue(HttpFileServerEngine.isSameOrigin("http://Pixel.Local:8080", "pixel.local:8080"))

        // Same-origin negative cases
        assertFalse(HttpFileServerEngine.isSameOrigin("null", "127.0.0.1:8080"))
        assertFalse(HttpFileServerEngine.isSameOrigin("", "127.0.0.1:8080"))
        assertFalse(HttpFileServerEngine.isSameOrigin("   ", "127.0.0.1:8080"))
        assertFalse(HttpFileServerEngine.isSameOrigin("http://127.0.0.1:8080", null))
        assertFalse(HttpFileServerEngine.isSameOrigin("http://127.0.0.1:8080", ""))
        assertFalse(HttpFileServerEngine.isSameOrigin("https://127.0.0.1:8080", "127.0.0.1:8080"))
        assertFalse(HttpFileServerEngine.isSameOrigin("https://evil.example", "127.0.0.1:8080"))
        assertFalse(HttpFileServerEngine.isSameOrigin("http://127.0.0.1:9999", "127.0.0.1:8080"))
        assertFalse(HttpFileServerEngine.isSameOrigin("http://127.0.0.1", "127.0.0.1:8080"))
        assertFalse(HttpFileServerEngine.isSameOrigin("http://[::1]:8080", "127.0.0.1:8080"))
        assertFalse(HttpFileServerEngine.isSameOrigin("http://127.0.0.1:8080/path", "127.0.0.1:8080"))
        assertFalse(HttpFileServerEngine.isSameOrigin("http://user@127.0.0.1:8080", "127.0.0.1:8080"))
    }

    @Test
    fun dnsRebindingHostGuard_rejectsPublicAndDuplicateHostsAndAcceptsLocalHosts() {
        val srv = startServer(readOnly = false)
        val port = srv.boundPort

        // Public FQDN Host headers -> 421 Misdirected Request (code="bad_host")
        for (badHost in listOf("evil.example.com", "127.0.0.1.evil.com", "attacker.test:$port")) {
            val resp = sendRawHttp(port, "GET", "/", headers = mapOf("Host" to badHost))
            assertEquals("Expected 421 for Host: $badHost", 421, resp.status)
            val body = MiniJson.parse(resp.text) as JsonValue.Obj
            assertEquals("bad_host", body.str("code"))
        }

        // Duplicate Host header -> 400 Bad Request (code="bad_host")
        val dupHost = sendRawHttpWithHeaderList(
            port = port,
            method = "GET",
            target = "/",
            headerList = listOf(
                "Host" to "127.0.0.1:$port",
                "Host" to "evil.example.com",
                "Connection" to "close",
            ),
        )
        assertEquals(400, dupHost.status)
        assertEquals("bad_host", (MiniJson.parse(dupHost.text) as JsonValue.Obj).str("code"))

        // Valid local Host headers -> 200 OK
        val okHosts = listOf(
            "127.0.0.1:$port",
            "[::1]:$port",
            "[fe80::1%25wlan0]:$port",
            "[fe80::1%wlan0]:$port",
            "[::ffff:192.168.1.5]:$port",
            "localhost:$port",
            "pixel.local:$port",
        )
        for (goodHost in okHosts) {
            val resp = sendRawHttp(port, "GET", "/", headers = mapOf("Host" to goodHost))
            assertEquals("Expected 200 for Host: $goodHost", 200, resp.status)
        }

        // Legacy non-browser request without Host header stays lenient on GET
        val noHost = sendRawHttpWithHeaderList(
            port = port,
            method = "GET",
            target = "/",
            headerList = listOf("Connection" to "close"),
        )
        assertEquals(200, noHost.status)
    }

    @Test
    fun csrfGuard_rejectsCrossOriginMutationsBefore100ContinueAndAllowsSameOrigin() {
        val srv = startServer(readOnly = false)
        val port = srv.boundPort
        val tok = "0123456789abcdef0123456789abcdef"
        srv.hotspotGate.armAnnounceToken(tok)

        val beginResp = sendRawHttp(port, "POST", "/api/peer/begin?files=1&bytes=4&device=Peer")
        assertEquals(200, beginResp.status)
        val sid = (MiniJson.parse(beginResp.text) as JsonValue.Obj).str("session")!!

        fun assertCrossOriginRejected(resp: RawHttpResponse, label: String) {
            assertEquals("Expected 403 for $label (statusLine=${resp.statusLine})", 403, resp.status)
            assertFalse("Must never emit 100 Continue for $label", resp.statusLine.contains(" 100 "))
            val body = MiniJson.parse(resp.text) as JsonValue.Obj
            assertEquals("cross_origin", body.str("code"))
        }

        // 1. POST /mkdir with cross-origin Origin, null Origin, Sec-Fetch-Site: cross-site, foreign Referer, or Origin without Host
        assertCrossOriginRejected(
            sendRawHttp(port, "POST", "/mkdir?path=/&name=csrf_origin", headers = mapOf("Origin" to "https://evil.example")),
            "mkdir cross-origin Origin",
        )
        assertCrossOriginRejected(
            sendRawHttp(port, "POST", "/mkdir?path=/&name=csrf_null", headers = mapOf("Origin" to "null")),
            "mkdir null Origin",
        )
        assertCrossOriginRejected(
            sendRawHttp(port, "POST", "/mkdir?path=/&name=csrf_sfs", headers = mapOf("Sec-Fetch-Site" to "cross-site")),
            "mkdir Sec-Fetch-Site cross-site",
        )
        assertCrossOriginRejected(
            sendRawHttp(port, "POST", "/mkdir?path=/&name=csrf_ref", headers = mapOf("Referer" to "https://evil.example/page.html")),
            "mkdir foreign Referer",
        )
        assertCrossOriginRejected(
            sendRawHttpWithHeaderList(
                port = port,
                method = "POST",
                target = "/mkdir?path=/&name=csrf_nohost",
                headerList = listOf(
                    "Origin" to "http://127.0.0.1:$port",
                    "Connection" to "close",
                ),
            ),
            "mkdir Origin with omitted Host",
        )

        // 2. POST /upload with duplicate Origin, duplicate Sec-Fetch-Site, and Expect: 100-continue (no body sent!)
        assertCrossOriginRejected(
            sendRawHttpWithHeaderList(
                port = port,
                method = "POST",
                target = "/upload?path=/&name=dup_origin.txt",
                headerList = listOf(
                    "Host" to "127.0.0.1:$port",
                    "Origin" to "https://evil.example",
                    "Origin" to "http://127.0.0.1:$port",
                    "Content-Type" to "application/octet-stream",
                    "Content-Length" to "4",
                    "Connection" to "close",
                ),
                body = "evil".toByteArray(),
            ),
            "upload duplicate Origin",
        )
        assertCrossOriginRejected(
            sendRawHttpWithHeaderList(
                port = port,
                method = "POST",
                target = "/upload?path=/&name=dup_sfs.txt",
                headerList = listOf(
                    "Host" to "127.0.0.1:$port",
                    "Sec-Fetch-Site" to "cross-site",
                    "Sec-Fetch-Site" to "same-origin",
                    "Content-Type" to "application/octet-stream",
                    "Content-Length" to "4",
                    "Connection" to "close",
                ),
                body = "evil".toByteArray(),
            ),
            "upload duplicate Sec-Fetch-Site",
        )
        assertCrossOriginRejected(
            sendRawHttpWithHeaderList(
                port = port,
                method = "POST",
                target = "/upload?path=/&name=expect_continue.txt",
                headerList = listOf(
                    "Host" to "127.0.0.1:$port",
                    "Origin" to "https://evil.example",
                    "Content-Type" to "application/octet-stream",
                    "Content-Length" to "1048576",
                    "Expect" to "100-continue",
                    "Connection" to "close",
                ),
                body = null,
            ),
            "upload Expect: 100-continue",
        )

        // 3. POST /api/peer/* mutations rejected BEFORE 100 Continue or token consumption
        assertCrossOriginRejected(
            sendRawHttp(port, "POST", "/api/peer/begin?files=1&bytes=4&device=Evil", headers = mapOf("Origin" to "https://evil.example")),
            "peer begin cross-origin",
        )
        assertCrossOriginRejected(
            sendRawHttp(port, "POST", "/api/peer/mkdir?session=$sid&path=evil_dir", headers = mapOf("Origin" to "null")),
            "peer mkdir null Origin",
        )
        assertCrossOriginRejected(
            sendRawHttpWithHeaderList(
                port = port,
                method = "POST",
                target = "/api/peer/send?session=$sid&path=evil_peer.txt",
                headerList = listOf(
                    "Host" to "127.0.0.1:$port",
                    "Sec-Fetch-Site" to "cross-site",
                    "Content-Length" to "1048576",
                    "Expect" to "100-continue",
                    "Connection" to "close",
                ),
                body = null,
            ),
            "peer send Expect: 100-continue",
        )
        assertCrossOriginRejected(
            sendRawHttp(port, "POST", "/api/peer/end?session=$sid&ok=1", headers = mapOf("Origin" to "https://evil.example")),
            "peer end cross-origin",
        )
        assertCrossOriginRejected(
            sendRawHttp(
                port,
                "POST",
                "/api/peer/announce?tok=$tok&port=8123&id=evil&name=Evil&os=ios",
                headers = mapOf("Origin" to "https://evil.example"),
            ),
            "peer announce cross-origin",
        )
        assertTrue("Cross-origin announce must not consume armed token", srv.hotspotGate.isAnnounceArmed)

        // Verify zero filesystem writes from all rejected CSRF attempts
        assertEquals(emptyList<String>(), rootDir.list()?.toList().orEmpty())

        // 4. Same-origin IPv4, IPv6, IPv6 zone-ID, and same-origin Referer mutations succeed
        val v4Mkdir = sendRawHttp(
            port = port,
            method = "POST",
            target = "/mkdir?path=/&name=SameV4",
            headers = mapOf(
                "Host" to "127.0.0.1:$port",
                "Origin" to "http://127.0.0.1:$port",
                "Sec-Fetch-Site" to "same-origin",
            ),
        )
        assertEquals(201, v4Mkdir.status)
        assertTrue(File(rootDir, "SameV4").isDirectory)

        val v6Upload = sendRawHttp(
            port = port,
            method = "POST",
            target = "/upload?path=/SameV4&name=ipv6_ok.txt",
            headers = mapOf(
                "Host" to "[::1]:$port",
                "Origin" to "http://[::1]:$port",
                "Sec-Fetch-Site" to "same-origin",
                "Content-Type" to "application/octet-stream",
            ),
            body = "ipv6 payload".toByteArray(Charsets.UTF_8),
        )
        assertEquals(201, v6Upload.status)
        assertEquals("ipv6 payload", File(rootDir, "SameV4/ipv6_ok.txt").readText())

        val zoneMkdir = sendRawHttp(
            port = port,
            method = "POST",
            target = "/mkdir?path=/&name=SameZone",
            headers = mapOf(
                "Host" to "[fe80::1%25wlan0]:$port",
                "Origin" to "http://[fe80::1%25wlan0]:$port",
                "Sec-Fetch-Site" to "same-origin",
            ),
        )
        assertEquals(201, zoneMkdir.status)
        assertTrue(File(rootDir, "SameZone").isDirectory)

        val refMkdir = sendRawHttp(
            port = port,
            method = "POST",
            target = "/mkdir?path=/&name=SameRef",
            headers = mapOf(
                "Host" to "127.0.0.1:$port",
                "Referer" to "http://127.0.0.1:$port/browse?path=%2F",
            ),
        )
        assertEquals(201, refMkdir.status)
        assertTrue(File(rootDir, "SameRef").isDirectory)

        assertEquals(200, sendRawHttp(port, "POST", "/api/peer/end?session=$sid&ok=1").status)
    }

    @Test
    fun securityHeaders_rawSandboxPdfExceptionAndBrowseClickjackingProtection() {
        File(rootDir, "doc.html").writeText("<!doctype html><script>alert(1)</script>")
        File(rootDir, "vector.svg").writeText("<svg xmlns=\"http://www.w3.org/2000/svg\"><script>alert(1)</script></svg>")
        File(rootDir, "manual.pdf").writeBytes("%PDF-1.7\n1 0 obj\n<<>>\nendobj\n%%EOF".toByteArray(Charsets.US_ASCII))
        File(rootDir, "notes.txt").writeText("hello world")

        val srv = startServer(readOnly = false)
        val port = srv.boundPort

        fun assertBaseSecurityHeadersOnce(resp: RawHttpResponse, label: String) {
            assertEquals("$label must emit X-Content-Type-Options: nosniff", "nosniff", resp.headers["x-content-type-options"])
            assertEquals("$label must emit Referrer-Policy: no-referrer", "no-referrer", resp.headers["referrer-policy"])
            assertEquals(1, resp.headerList.count { it.first == "x-content-type-options" })
            assertEquals(1, resp.headerList.count { it.first == "referrer-policy" })
        }

        // 1. `/` and `/browse` emit clickjacking headers without breaking inline Web UI scripts/handlers
        for (target in listOf("/", "/browse?path=/")) {
            val resp = sendRawHttp(port, "GET", target)
            assertEquals(200, resp.status)
            assertBaseSecurityHeadersOnce(resp, target)
            assertEquals("DENY", resp.headers["x-frame-options"])
            assertEquals("frame-ancestors 'none'", resp.headers["content-security-policy"])
            assertTrue(resp.text.contains("onclick=\"promptMkdir()\""))
            assertTrue(resp.text.contains("onchange=\"uploadFiles(this.files)\""))
            assertTrue(resp.text.contains("<script>"))
        }

        // 2. `/raw` HTML & SVG (both 200 and 206) emit `Content-Security-Policy: sandbox`
        for (path in listOf("/doc.html", "/vector.svg")) {
            val full = sendRawHttp(port, "GET", "/raw?path=$path")
            assertEquals(200, full.status)
            assertBaseSecurityHeadersOnce(full, "200 $path")
            assertEquals("sandbox", full.headers["content-security-policy"])

            val partial = sendRawHttp(port, "GET", "/raw?path=$path", headers = mapOf("Range" to "bytes=0-7"))
            assertEquals(206, partial.status)
            assertBaseSecurityHeadersOnce(partial, "206 $path")
            assertEquals("sandbox", partial.headers["content-security-policy"])
        }

        // 3. `/raw` plain text also gets `CSP: sandbox`
        val txt = sendRawHttp(port, "GET", "/raw?path=/notes.txt")
        assertEquals(200, txt.status)
        assertBaseSecurityHeadersOnce(txt, "200 /notes.txt")
        assertEquals("sandbox", txt.headers["content-security-policy"])

        // 4. Inline `/raw` PDF (200 & 206) OMITS `CSP: sandbox` while keeping `nosniff` + `no-referrer`
        val inlinePdf200 = sendRawHttp(port, "GET", "/raw?path=/manual.pdf")
        assertEquals(200, inlinePdf200.status)
        assertEquals("application/pdf", inlinePdf200.headers["content-type"])
        assertBaseSecurityHeadersOnce(inlinePdf200, "200 inline PDF")
        assertNull("Inline PDF must omit CSP: sandbox for browser PDF viewer", inlinePdf200.headers["content-security-policy"])

        val inlinePdf206 = sendRawHttp(port, "GET", "/raw?path=/manual.pdf", headers = mapOf("Range" to "bytes=0-7"))
        assertEquals(206, inlinePdf206.status)
        assertEquals("application/pdf", inlinePdf206.headers["content-type"])
        assertBaseSecurityHeadersOnce(inlinePdf206, "206 inline PDF")
        assertNull("206 inline PDF must omit CSP: sandbox for browser PDF viewer", inlinePdf206.headers["content-security-policy"])

        // 5. Attachment `/raw` PDF (`download=1`, 200 & 206) KEEPS `CSP: sandbox`
        val dlPdf200 = sendRawHttp(port, "GET", "/raw?path=/manual.pdf&download=1")
        assertEquals(200, dlPdf200.status)
        assertTrue(dlPdf200.headers["content-disposition"].orEmpty().startsWith("attachment;"))
        assertBaseSecurityHeadersOnce(dlPdf200, "200 download PDF")
        assertEquals("sandbox", dlPdf200.headers["content-security-policy"])

        val dlPdf206 = sendRawHttp(port, "GET", "/raw?path=/manual.pdf&download=1", headers = mapOf("Range" to "bytes=0-7"))
        assertEquals(206, dlPdf206.status)
        assertBaseSecurityHeadersOnce(dlPdf206, "206 download PDF")
        assertEquals("sandbox", dlPdf206.headers["content-security-policy"])

        // 6. Error responses & JSON endpoints unconditionally emit `nosniff` + `no-referrer`
        val err421 = sendRawHttp(port, "GET", "/", headers = mapOf("Host" to "evil.example.com"))
        assertEquals(421, err421.status)
        assertBaseSecurityHeadersOnce(err421, "421 error")
    }
}
