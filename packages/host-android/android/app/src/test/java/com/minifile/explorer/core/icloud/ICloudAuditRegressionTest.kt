package com.minifile.explorer.core.icloud

import com.minifile.explorer.core.diag.DiagnosticLogRedactor
import com.minifile.explorer.core.gdrive.HttpServer
import com.minifile.explorer.core.http.HttpConfig
import com.minifile.explorer.core.http.HttpFileServerEngine
import com.minifile.explorer.core.model.Clock
import com.minifile.explorer.core.model.InMemoryKeyValueStore
import com.minifile.explorer.core.model.JsonValue
import com.minifile.explorer.core.model.MiniJson
import com.minifile.explorer.core.model.OperationProgress
import com.minifile.explorer.core.ops.ConflictResolver
import com.minifile.explorer.core.ops.FileOperations
import com.minifile.explorer.core.ops.ProgressSink
import com.minifile.explorer.core.ops.ZipArchiver
import com.minifile.explorer.core.peer.PeerConflictPolicy
import com.minifile.explorer.core.share.ShareImportEngine
import com.minifile.explorer.core.share.ShareImportSource
import com.minifile.explorer.core.vfs.FileSystemRepository
import com.minifile.explorer.core.vfs.LocalFileSystem
import com.minifile.explorer.core.vfs.VfsPath
import com.minifile.explorer.data.DefaultICloudServersRepository
import com.minifile.explorer.data.icloud.ICloudSignInController
import com.minifile.explorer.data.icloud.ICloudSignInState
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.ByteArrayInputStream
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.math.BigInteger
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.Base64
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger

/**
 * Permanent regression suite covering Gate 2 blockers B1–B10 and hardening items.
 */
class ICloudAuditRegressionTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private val templatePhotosUrl =
        "https://cvws.icloud-content.com/B/AbCdEf/\${f}?o=SECRETO&v=1&x=3&a=SECRETA&e=1730586636&k=SECRETK&s=SECRETS"

    private fun seed(
        env: ICloudDriveFileSystemTest.FakeDriveAndCdnEnv,
        name: String,
        ext: String,
        id: String,
        bytes: ByteArray,
    ) {
        env.addSeedNode(
            ICloudDriveFileSystemTest.FakeDriveNode(
                drivewsid = "FILE::com.apple.CloudDocs::$id",
                docwsid = id,
                zone = "com.apple.CloudDocs",
                type = "FILE",
                name = name,
                extension = ext,
                parentId = ICloudDriveItem.ROOT_DRIVEWSID,
                etag = "et-$id",
                bytes = bytes,
            ),
        )
    }

    private fun cancelAfter2Ticks() = object : ProgressSink {
        var ticks = 0
        override fun onProgress(p: OperationProgress) {
            ticks++
        }
        override fun isCancelled(): Boolean = ticks >= 2
    }

    private fun newSession(base: String, ws: String): ICloudSessionClient = ICloudSessionClient(
        http = ICloudHttp(
            hostPolicy = ICloudHostPolicy(allowInsecureLoopback = true),
            baseBackoffMs = 1L,
            maxJitterMs = 0L,
        ),
        initialEndpoints = ICloudEndpoints(base, "$base/setup", "$base/auth", base, ICLOUD_DOMAIN_GLOBAL),
    ).apply {
        restoreFromSecrets(
            ICloudSessionSecrets(
                trustToken = "t",
                dsid = "9",
                cookies = mapOf("X-APPLE-WEBAUTH-TOKEN" to "b"),
                webservicesJson = ws,
            ),
        )
    }

    private fun newController(sf: (ICloudRegion) -> ICloudSessionClient): ICloudSignInController {
        val repo = DefaultICloudServersRepository(InMemoryKeyValueStore())
        val ss = InMemoryICloudSecretStore()
        return ICloudSignInController(
            serversRepository = repo,
            secretStore = ss,
            icloudFileSystem = ICloudFileSystem({ repo.findById(it) }, ss),
            sessionFactory = sf,
        )
    }

    @Test
    fun b6_hostPolicyAndRedactorHandleTemplateBracePhotosCdnUrls() {
        val validated = ICloudHostPolicy.DEFAULT.validate(templatePhotosUrl)
        assertEquals("cvws.icloud-content.com", validated.host)
        assertTrue(validated.toASCIIString().contains("%7Bf%7D"))

        val redacted = DiagnosticLogRedactor.redact("GET $templatePhotosUrl done")
        assertEquals("GET https://cvws.icloud-content.com/<redacted> done", redacted)
        assertEquals(redacted, DiagnosticLogRedactor.redact(redacted))
        for (secret in listOf("SECRETO", "SECRETA", "SECRETK", "SECRETS")) {
            assertFalse("$secret leaked in: $redacted", redacted.contains(secret))
        }
    }

    @Test
    fun b1_caseAndNfdVariantCopyAndZipPreserveOriginal() = runBlocking {
        ICloudDriveFileSystemTest.FakeDriveAndCdnEnv().use { env ->
            seed(env, "Important", "TXT", "orig", "ORIG".toByteArray())
            seed(env, "Bundle", "zip", "ziporig", "ZIPORIG".toByteArray())
            seed(env, "Caf\u00E9", "txt", "nfcorig", "CAFE".toByteArray())
            env.start()
            val (bm, ic) = env.createFs()
            val ops = FileOperations(FileSystemRepository(listOf(LocalFileSystem(), ic)), Clock { 1L })

            // Cancelled copy of case-variant file never trashes or uploads over Important.TXT
            val big = File(tmp.root, "important.txt").apply { writeBytes(ByteArray(256 * 1024)) }
            val cancelled = ops.copy(
                items = listOf(VfsPath.Local(big.path)),
                dstDir = bm.driveRootPath,
                resolver = ConflictResolver.KEEP_BOTH_ALL,
                sink = cancelAfter2Ticks(),
            )
            assertTrue(cancelled.cancelled)
            assertEquals(0, env.trashRequests.get())
            assertEquals(0, env.uploadRequests.get())

            // KEEP_BOTH copy of case-variant & NFD-variant files creates unique sibling without trashing original
            val small = File(tmp.root, "important.txt").apply { writeText("NEW") }
            val keepBoth = ops.copy(
                items = listOf(VfsPath.Local(small.path)),
                dstDir = bm.driveRootPath,
                resolver = ConflictResolver.KEEP_BOTH_ALL,
            )
            assertEquals(1, keepBoth.succeeded)
            assertEquals(0, env.trashRequests.get())

            val nfd = File(tmp.root, "cafe\u0301.txt").apply { writeText("NFD-NEW") }
            val keepBothNfd = ops.copy(
                items = listOf(VfsPath.Local(nfd.path)),
                dstDir = bm.driveRootPath,
                resolver = ConflictResolver.KEEP_BOTH_ALL,
            )
            assertEquals(1, keepBothNfd.succeeded)
            assertEquals(0, env.trashRequests.get())

            // ZipArchiver case-variant archive name creates unique sibling without trashing Bundle.zip
            val src = File(tmp.root, "a.txt").apply { writeText("ZIP-NEW") }
            ZipArchiver(FileSystemRepository(listOf(LocalFileSystem(), ic)))
                .compress(listOf(VfsPath.Local(src.path)), bm.driveRootPath, "bundle.zip")
            assertEquals(0, env.trashRequests.get())
        }
    }

    @Test
    fun b2_b3_b4_commit503ForeignSameNameMissingReceiptAndPerItemStatusError() = runBlocking {
        // B2: Foreign same-name file appearing during 503 retry must NOT be misidentified as our upload
        ICloudDriveFileSystemTest.FakeDriveAndCdnEnv().use { env ->
            env.start()
            val (bm, ic) = env.createFs()
            ic.list(bm.driveRootPath, true)
            seed(env, "report", "txt", "foreign", "FOREIGN".toByteArray())
            env.commit503Once.set(true)
            val p = ic.createFile(bm.driveRootPath, "report.txt")
            ic.openOutput(p, false).use { it.write("MINE".toByteArray()) }
            val contents = env.nodes.values.map { String(it.bytes) }
            assertTrue("Expected MINE to actually commit, got $contents", "MINE" in contents)
        }

        // B3: Missing Step B receipt must NOT trash original
        ICloudDriveFileSystemTest.FakeDriveAndCdnEnv().use { env ->
            seed(env, "doc", "txt", "orig", "ORIG".toByteArray())
            env.start()
            val (bm, ic) = env.createFs()
            env.stepBNoSingleFile.set(true)
            val r = runCatching { ic.openOutput(VfsPath.ICloud(bm.id, "/iCloud Drive/doc.txt"), false).use { it.write(1) } }
            assertTrue(r.isFailure)
            assertEquals(0, env.trashRequests.get())
        }

        // B4: Per-item status_code != 0 on HTTP 200 commit must fail, never fabricate success
        ICloudDriveFileSystemTest.FakeDriveAndCdnEnv().use { env ->
            seed(env, "doc", "txt", "orig", "ORIG".toByteArray())
            env.start()
            val (bm, ic) = env.createFs()
            env.commitStatusError.set(true)
            val r = runCatching { ic.openOutput(VfsPath.ICloud(bm.id, "/iCloud Drive/doc.txt"), false).use { it.write(1) } }
            assertTrue("Per-item commit error must fail", r.isFailure)
        }
    }

    @Test
    fun b5_httpRawUploadPrematureEofAbortsWithoutReplacingOriginal() = runBlocking {
        ICloudDriveFileSystemTest.FakeDriveAndCdnEnv().use { env ->
            seed(env, "important", "txt", "orig", "ORIGINAL".toByteArray())
            env.start()
            val (bm, ic) = env.createFs()
            val srv = HttpFileServerEngine(
                config = HttpConfig(port = 0, bindAddress = "127.0.0.1", root = bm.driveRootPath, deviceId = "d", deviceName = "n"),
                fs = FileSystemRepository(listOf(LocalFileSystem(), ic)),
            )
            srv.start()
            try {
                var statusLine: String? = null
                Socket("127.0.0.1", srv.boundPort).use { s ->
                    s.getOutputStream().write(
                        "POST /upload?path=/&name=important.txt HTTP/1.1\r\nHost: 127.0.0.1:${srv.boundPort}\r\nContent-Type: application/octet-stream\r\nContent-Length: 100000\r\n\r\nPARTIAL".toByteArray(),
                    )
                    s.getOutputStream().flush()
                    s.shutdownOutput()
                    s.soTimeout = 5_000
                    statusLine = runCatching { s.getInputStream().bufferedReader().readLine() }.getOrNull()
                }
                delay(300)
                assertTrue("Expected HTTP 400 on truncated body, got $statusLine", statusLine?.contains("400") == true)
                assertEquals(0, env.trashRequests.get())
                assertTrue("Original content must remain intact", env.nodes.values.any { String(it.bytes) == "ORIGINAL" })
            } finally {
                srv.stop()
            }
        }
    }

    @Test
    fun b7_albumLevel330PreservesAlbumPathAndPerAlbumSoftErrorsStayIsolated() = runBlocking {
        val a = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val b = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val seen = CopyOnWriteArrayList<String>()

        a.createContext("/") { ex ->
            ex.requestBody.readBytes()
            val path = ex.requestURI.rawPath
            if (path.endsWith("/webgetalbumslist")) {
                val baseA = "http://127.0.0.1:${a.address.port}"
                val payload = """{"albums":[{"albumguid":"G_FAIL","albumctag":"c","albumname":"Broken","albumlocation":"$baseA/9/sharedstreams/G_FAIL"},{"albumguid":"G_EMPTY","albumctag":"c","albumname":"EmptyOk","albumlocation":"$baseA/9/sharedstreams/G_EMPTY"}]}""".toByteArray()
                ex.sendResponseHeaders(200, payload.size.toLong())
                ex.responseBody.use { it.write(payload) }
            } else if (path.contains("G_FAIL")) {
                ex.sendResponseHeaders(500, 0)
                ex.responseBody.close()
            } else {
                ex.responseHeaders.set("X-Apple-MMe-Host", "127.0.0.1:${b.address.port}")
                ex.sendResponseHeaders(330, 0)
                ex.responseBody.close()
            }
        }
        b.createContext("/") { ex ->
            ex.requestBody.readBytes()
            seen.add(ex.requestURI.rawPath)
            val o = """{"photos":[]}""".toByteArray()
            ex.sendResponseHeaders(200, o.size.toLong())
            ex.responseBody.use { it.write(o) }
        }
        a.start()
        b.start()
        try {
            val base = "http://127.0.0.1:${a.address.port}"
            val client = ICloudSharedStreamsClient(newSession(base, """{"sharedstreams":{"url":"$base","status":"active"}}"""))
            val albums = client.listAlbums().albums
            assertEquals(2, albums.size)

            // Failing album sets soft error ONLY for G_FAIL
            client.listAlbumItems(albums.first { it.albumGuid == "G_FAIL" })
            assertNotNull(client.softErrorForAlbumName("Broken"))
            assertNull("Root must not inherit child album soft error", client.softErrorForRoot())
            assertNull("Unrelated empty album must not inherit broken album soft error", client.softErrorForAlbumName("EmptyOk"))

            // Album-level 330 redirect preserves full /9/sharedstreams/G_EMPTY path!
            client.listAlbumItems(albums.first { it.albumGuid == "G_EMPTY" })
            assertEquals("/9/sharedstreams/G_EMPTY/webgetassets", seen.first())
            assertNull(client.softErrorForAlbumName("EmptyOk"))
        } finally {
            a.stop(0)
            b.stop(0)
        }
    }

    @Test
    fun b8_tailCheckFailureExposesContinuationBucketWithoutCachingAndThumb410Refreshes() = runBlocking {
        val srv = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val cdn = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val thumbLookups = AtomicInteger(0)

        cdn.createContext("/") { ex ->
            if (ex.requestURI.rawPath == "/thumb/expired") {
                ex.sendResponseHeaders(410, 0)
                ex.responseBody.close()
            } else {
                val bytes = "FRESH-THUMB".toByteArray()
                ex.sendResponseHeaders(200, bytes.size.toLong())
                ex.responseBody.use { it.write(bytes) }
            }
        }
        srv.createContext("/") { ex ->
            val body = ex.requestBody.readBytes().toString(Charsets.UTF_8)
            fun out(c: Int, s: String) {
                val o = s.toByteArray()
                ex.sendResponseHeaders(c, o.size.toLong())
                ex.responseBody.use { it.write(o) }
            }
            val p = ex.requestURI.rawPath
            if (p.endsWith("query/batch")) {
                out(500, "{}")
                return@createContext
            }
            if (p.endsWith("/records/lookup")) {
                thumbLookups.incrementAndGet()
                val cdnBase = "http://127.0.0.1:${cdn.address.port}"
                out(
                    200,
                    """{"records":[{"recordName":"M0","fields":{"resJPEGThumbRes":{"value":{"size":11,"downloadURL":"$cdnBase/thumb/fresh"}}}}]}""",
                )
                return@createContext
            }
            val o = MiniJson.parse(body) as JsonValue.Obj
            val rank = o.obj("query")!!.arr("filterBy")!!.items.map { it as JsonValue.Obj }
                .first { it.str("fieldName") == "startRank" }.obj("fieldValue")!!.int("value", 0)
            if (rank >= 1000) {
                out(503, "{}")
                return@createContext
            }
            val cdnBase = "http://127.0.0.1:${cdn.address.port}"
            val recs = (rank until rank + 100).joinToString(",") { i ->
                """{"recordName":"M$i","recordType":"CPLMaster","fields":{"filenameEnc":{"type":"STRING","value":"I$i.JPG"},"resOriginalRes":{"value":{"size":1,"downloadURL":"$cdnBase/o/$i"}},"resJPEGThumbRes":{"value":{"size":11,"downloadURL":"$cdnBase/thumb/expired"}}}},{"recordName":"A$i","recordType":"CPLAsset","fields":{"masterRef":{"value":{"recordName":"M$i"}}}}"""
            }
            out(200, """{"records":[$recs]}""")
        }
        srv.start()
        cdn.start()
        try {
            val base = "http://127.0.0.1:${srv.address.port}"
            val policy = ICloudHostPolicy(
                allowInsecureLoopback = true,
                contentOnlyLoopbackAuthorities = setOf("127.0.0.1:${cdn.address.port}"),
            )
            val sess = ICloudSessionClient(
                http = ICloudHttp(hostPolicy = policy, baseBackoffMs = 1L, maxJitterMs = 0L),
                initialEndpoints = ICloudEndpoints(base, "$base/setup", "$base/auth", base, ICLOUD_DOMAIN_GLOBAL),
            ).apply {
                restoreFromSecrets(
                    ICloudSessionSecrets(
                        trustToken = "t",
                        dsid = "9",
                        cookies = mapOf("a" to "b"),
                        webservicesJson = """{"ckdatabasews":{"url":"$base/ck","status":"active"}}""",
                    ),
                )
            }
            val client = ICloudPhotosClient(sess)
            val alb = ICloudPhotoAlbum("All Photos", "All Photos", "T", "L", "ASCENDING", ICloudPhotoZone("PrimarySync", "private"))
            val page = client.listAlbumTopLevel(alb)
            assertEquals(1000, page.photos.size)
            assertTrue("B8: Failed tail-check must expose continuation bucket", page.buckets.isNotEmpty())
            assertTrue("B8: Failed tail-check must NOT cache probe as complete", client.cachedBucketKeys().isEmpty())

            // Expired thumbnail (410) refreshes via records/lookup once
            val thumb = client.fetchThumbnailBytes(page.photos.first())
            assertArrayEquals("FRESH-THUMB".toByteArray(), thumb)
            assertEquals(1, thumbLookups.get())
        } finally {
            srv.stop(0)
            cdn.stop(0)
        }
    }

    @Test
    fun b9_b10_offlineLocalizedErrorCancelDuringAutoSmsAndRestartAttemptPasswordIsolation() = runBlocking {
        // B10: Offline connect refused must show localized error, never raw JVM text
        val unusedPort = ServerSocket(0).use { it.localPort }
        val offlineCtrl = newController { newSession("http://127.0.0.1:$unusedPort", "{}") }
        coroutineScope { offlineCtrl.startSignIn(this, "a@icloud.com", "pw".toCharArray()) }
        val err = offlineCtrl.state.value as ICloudSignInState.Error
        assertFalse("Raw JVM error leaked: ${err.message}", err.message.contains("refused", ignoreCase = true))

        // B9a: Cancel during auto-SMS keeps state Idle (never transitions back to Needs2FA)
        val smsSrv = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val bPub = Base64.getEncoder().encodeToString(ICloudSrp.padToN(BigInteger.valueOf(12345)))
        smsSrv.createContext("/") { ex ->
            ex.requestBody.readBytes()
            val p = ex.requestURI.rawPath
            fun out(c: Int, s: String) {
                val o = s.toByteArray()
                ex.sendResponseHeaders(c, o.size.toLong())
                ex.responseBody.use { it.write(o) }
            }
            when {
                p.endsWith("/signin/init") -> out(200, """{"iteration":10,"salt":"c2FsdA==","protocol":"s2k","b":"$bPub","c":"c"}""")
                p.endsWith("/signin/complete") -> out(409, "{}")
                p.endsWith("/verify/phone") -> {
                    Thread.sleep(1500)
                    runCatching { out(200, "{}") }
                }
                p == "/auth" -> out(200, """{"authenticationType":"hsa2","noTrustedDevices":true,"trustedPhoneNumbers":[{"id":1,"numberWithDialCode":"+1 555"}]}""")
                else -> out(200, "{}")
            }
        }
        smsSrv.start()
        try {
            val base = "http://127.0.0.1:${smsSrv.address.port}"
            val c = newController { newSession(base, "{}") }
            coroutineScope {
                c.startSignIn(this, "a@icloud.com", "pw".toCharArray())
                delay(500)
                c.cancel()
            }
            assertEquals(ICloudSignInState.Idle, c.state.value)
        } finally {
            smsSrv.stop(0)
        }

        // B9b: Cancelled older attempt must NOT wipe newer attempt's password
        val slowSrv = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        slowSrv.createContext("/") { ex ->
            ex.requestBody.readBytes()
            Thread.sleep(2500)
            runCatching {
                ex.sendResponseHeaders(200, 0)
                ex.responseBody.close()
            }
        }
        slowSrv.start()
        try {
            val base = "http://127.0.0.1:${slowSrv.address.port}"
            val c = newController { newSession(base, "{}") }
            val scope = CoroutineScope(coroutineContext + SupervisorJob())
            c.startSignIn(scope, "a@icloud.com", "old".toCharArray())
            delay(250)
            c.startSignIn(scope, "a@icloud.com", "new".toCharArray())
            delay(600)
            assertTrue("New in-flight sign-in must retain its password", c.hasEphemeralPassword())
            c.cancel()
            scope.cancel()
        } finally {
            slowSrv.stop(0)
        }
    }

    @Test
    fun shouldFix_shareImport423ExtractsPcsRequestAndBlockingDownloadLookupRetriesOn429() = runBlocking {
        val srv = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val lookupAttempts = AtomicInteger(0)
        srv.createContext("/") { ex ->
            ex.requestBody.readBytes()
            val path = ex.requestURI.rawPath
            when {
                path.endsWith("/retrieveItemDetailsInFolders") -> {
                    ex.sendResponseHeaders(423, 0)
                    ex.responseBody.close()
                }
                path.endsWith("/download/by_id") -> {
                    if (lookupAttempts.incrementAndGet() == 1) {
                        ex.sendResponseHeaders(429, 0)
                        ex.responseBody.close()
                    } else {
                        val base = "http://127.0.0.1:${srv.address.port}"
                        val body = """{"data_token":{"url":"$base/blob"}}""".toByteArray()
                        ex.sendResponseHeaders(200, body.size.toLong())
                        ex.responseBody.use { it.write(body) }
                    }
                }
                else -> {
                    ex.sendResponseHeaders(404, 0)
                    ex.responseBody.close()
                }
            }
        }
        srv.start()
        try {
            val base = "http://127.0.0.1:${srv.address.port}"
            val bm = ICloudServerBookmark(id = "ic-pcs", name = "iCloud", appleId = "a@icloud.com", dsid = "1")
            val ss = InMemoryICloudSecretStore().apply {
                save(
                    bm.id,
                    ICloudSessionSecrets(
                        trustToken = "t",
                        cookies = mapOf("a" to "b"),
                        dsid = "1",
                        webservicesJson = """{"drivews":{"url":"$base/drivews","status":"active"},"docws":{"url":"$base/docws","status":"active"}}""",
                    ),
                )
            }
            val policy = ICloudHostPolicy(allowInsecureLoopback = true)
            val ep = ICloudEndpoints(base, "$base/setup", "$base/auth", base, ICLOUD_DOMAIN_GLOBAL)
            val fs = ICloudFileSystem(
                serverLookup = { if (it == bm.id) bm else null },
                secretStore = ss,
                httpFactory = { ICloudHttp(hostPolicy = policy, baseBackoffMs = 1L, maxJitterMs = 0L) },
                endpointsFactory = { ep },
            )

            // ShareImportEngine extracts pcsICloudRequest on HTTP 423
            val shareRes = ShareImportEngine(fs).importItems(
                sources = listOf(ShareImportSource("x.txt", 3L, "text/plain") { ByteArrayInputStream("abc".toByteArray()) }),
                destinationDir = bm.driveRootPath,
            )
            assertEquals(bm.id to ICloudPcsService.DRIVE, shareRes.pcsICloudRequest)

            // Blocking download lookup retries transient 429 cleanly (N7)
            val driveClient = ICloudDriveClient(fs.getSessionClient(bm.id)!!)
            val url = driveClient.getDownloadUrlBlocking("FILE::com.apple.CloudDocs::doc-1")
            assertTrue(url.endsWith("/blob"))
            assertEquals(2, lookupAttempts.get())
        } finally {
            srv.stop(0)
        }
    }

    @Test
    fun n1_failedUploadAndUnreadableSourceLeaveNoGhostFileAndPreserveLocalError() = runBlocking {
        // q1: Failed upload of a new file leaves zero ghost 0-byte placeholder
        ICloudDriveFileSystemTest.FakeDriveAndCdnEnv().use { env ->
            env.start()
            val (bm, ic) = env.createFs()
            env.commitStatusError.set(true)
            val f = File(tmp.root, "new.txt").apply { writeText("NEW") }
            val r = FileOperations(FileSystemRepository(listOf(LocalFileSystem(), ic)), Clock { 1L })
                .copy(listOf(VfsPath.Local(f.path)), bm.driveRootPath)
            val names = ic.list(bm.driveRootPath, true).map { "${it.name}:${it.size}" }
            assertEquals(1, r.failed.size)
            assertTrue("Ghost 0-byte file listed after failed upload: $names", names.isEmpty())
        }

        // q2: Unreadable local source leaves zero ghost file AND preserves local Permission denied message
        ICloudDriveFileSystemTest.FakeDriveAndCdnEnv().use { env ->
            env.start()
            val (bm, ic) = env.createFs()
            val f = File(tmp.root, "locked.txt").apply {
                writeText("X")
                setReadable(false, false)
            }
            try {
                val r = FileOperations(FileSystemRepository(listOf(LocalFileSystem(), ic)), Clock { 1L })
                    .copy(listOf(VfsPath.Local(f.path)), bm.driveRootPath)
                val names = ic.list(bm.driveRootPath, true).map { "${it.name}:${it.size}" }
                assertEquals(1, r.failed.size)
                assertTrue("Ghost file listed after unreadable source: $names", names.isEmpty())
                assertTrue(
                    "Local filesystem error should not be rewritten as iCloud error: ${r.failed.first().second}",
                    r.failed.first().second.contains("Permission denied", ignoreCase = true) ||
                        r.failed.first().second.contains("locked.txt", ignoreCase = true),
                )
            } finally {
                f.setReadable(true, true)
            }
        }
    }

    @Test
    fun n2_cancelDuringShareOverwriteUploadLeavesNoStagingFile() = runBlocking {
        // q4: Cancelling a share-overwrite during upload cleans up `.doc.txt.minifile-part` without touching `doc.txt`
        ICloudDriveFileSystemTest.FakeDriveAndCdnEnv().use { env ->
            seed(env, "doc", "txt", "o", "ORIG".toByteArray())
            env.start()
            val (bm, ic) = env.createFs()
            val r = ShareImportEngine(FileSystemRepository(listOf(LocalFileSystem(), ic))).importItems(
                sources = listOf(
                    ShareImportSource(
                        desiredName = "doc.txt",
                        sizeBytes = 3L,
                        mimeType = "text/plain",
                        openInput = { ByteArrayInputStream("NEW".toByteArray()) },
                    ),
                ),
                destinationDir = bm.driveRootPath,
                conflictPolicy = PeerConflictPolicy.OVERWRITE,
                isCancelled = { env.uploadRequests.get() > 0 },
            )
            assertTrue(r.cancelled)
            val names = env.nodes.values.filter { it.type == "FILE" }.map { "${it.name}.${it.extension}" }
            assertEquals("Staging file must be cleaned up on cancel", listOf("doc.txt"), names)
        }
    }

    @Test
    fun n3_reauthInvalidatesHandleRebuiltDuringSave() = runBlocking {
        // q3: Handle rebuilt from old secrets while Keystore save() is in progress is invalidated after save()
        val srv = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val bPub = Base64.getEncoder().encodeToString(ICloudSrp.padToN(BigInteger.valueOf(12345)))
        srv.createContext("/") { ex ->
            ex.requestBody.readBytes()
            val p = ex.requestURI.rawPath
            fun out(s: String) {
                val o = s.toByteArray()
                ex.sendResponseHeaders(200, o.size.toLong())
                ex.responseBody.use { it.write(o) }
            }
            when {
                p.endsWith("/signin/init") -> out("""{"iteration":10,"salt":"c2FsdA==","protocol":"s2k","b":"$bPub","c":"c"}""")
                p.endsWith("/signin/complete") -> {
                    ex.responseHeaders.set("X-Apple-Session-Token", "NEW")
                    out("{}")
                }
                else -> out("""{"dsInfo":{"dsid":"9"},"webservices":{}}""")
            }
        }
        srv.start()
        try {
            val base = "http://127.0.0.1:${srv.address.port}"
            val repo = DefaultICloudServersRepository(InMemoryKeyValueStore())
            val bm = repo.add(ICloudServerBookmark(id = "s1", name = "n", appleId = "a@icloud.com"))
            lateinit var fs: ICloudFileSystem
            val inner = InMemoryICloudSecretStore().apply {
                save("s1", ICloudSessionSecrets(sessionToken = "OLD", dsid = "9"))
            }
            val store = object : ICloudSecretStore {
                override fun load(serverId: String) = inner.load(serverId)
                override fun delete(serverId: String) = inner.delete(serverId)
                override fun save(serverId: String, secrets: ICloudSessionSecrets) {
                    // Simulates concurrent thumbnail/list rebuilding a handle from OLD secrets during encryption
                    fs.getSessionClient(serverId)
                    inner.save(serverId, secrets)
                }
            }
            fs = ICloudFileSystem({ repo.findById(it) }, store)
            val c = ICloudSignInController(
                serversRepository = repo,
                secretStore = store,
                icloudFileSystem = fs,
                sessionFactory = { newSession(base, "{}") },
            )
            coroutineScope {
                c.startSignIn(this, "a@icloud.com", "pw".toCharArray(), existingBookmark = bm)
            }
            val liveToken = fs.getSessionClient("s1")!!.snapshotSecrets().sessionToken
            assertTrue(c.state.value is ICloudSignInState.Success)
            assertEquals("Live handle must use NEW secrets after re-auth", "NEW", liveToken)
        } finally {
            srv.stop(0)
        }
    }

    @Test
    fun folderCopyWithCaseCollidingChildrenKeepBothSucceedsWithoutFailingFolder() = runBlocking {
        ICloudDriveFileSystemTest.FakeDriveAndCdnEnv().use { env ->
            env.start()
            val (bm, ic) = env.createFs()
            val ops = FileOperations(FileSystemRepository(listOf(LocalFileSystem(), ic)), Clock { 1L })
            val srcDir = tmp.newFolder("MixedCaseDir")
            File(srcDir, "a.txt").writeText("lower")
            File(srcDir, "A.txt").writeText("upper")
            val r = ops.copy(
                items = listOf(VfsPath.Local(srcDir.path)),
                dstDir = bm.driveRootPath,
                resolver = ConflictResolver.KEEP_BOTH_ALL,
            )
            assertEquals("Folder copy with a.txt and A.txt should succeed under KEEP_BOTH: ${r.failed}", 1, r.succeeded)
            assertTrue(r.failed.isEmpty())
            val uploaded = ic.list(VfsPath.ICloud(bm.id, "/iCloud Drive/MixedCaseDir"), includeHidden = true)
            assertEquals("Both files should be present with disambiguated name", 2, uploaded.size)
        }
    }

    @Test
    fun n4_failedOrCancelledShareMustNotTrashFileAddedFromAnotherDevice() = runBlocking {
        // r1a: Share fails mid-read -> must discard pending placeholder, never trash foreign Mac file
        ICloudDriveFileSystemTest.FakeDriveAndCdnEnv().use { env ->
            env.start()
            val (bm, ic) = env.createFs()
            ic.list(bm.driveRootPath, true) // cached listing before Mac adds report.pdf
            seed(env, "report", "pdf", "mac", "FROM-MAC".toByteArray())
            val r = ShareImportEngine(FileSystemRepository(listOf(LocalFileSystem(), ic))).importItems(
                sources = listOf(
                    ShareImportSource(
                        desiredName = "report.pdf",
                        sizeBytes = 3L,
                        mimeType = "application/pdf",
                        openInput = {
                            object : InputStream() {
                                override fun read(): Int = throw IOException("source died")
                            }
                        },
                    ),
                ),
                destinationDir = bm.driveRootPath,
            )
            assertEquals(1, r.failed.size)
            assertEquals("Cleanup must not trash a file added from another device", 0, env.trashRequests.get())
            assertArrayEquals("FROM-MAC".toByteArray(), env.nodes["FILE::com.apple.CloudDocs::mac"]?.bytes)
        }

        // r1b: Share cancelled mid-read (aborted before commit) -> must also never trash foreign Mac file
        ICloudDriveFileSystemTest.FakeDriveAndCdnEnv().use { env ->
            env.start()
            val (bm, ic) = env.createFs()
            ic.list(bm.driveRootPath, true)
            seed(env, "report", "pdf", "mac", "FROM-MAC".toByteArray())
            val cancelled = java.util.concurrent.atomic.AtomicBoolean(false)
            val r = ShareImportEngine(FileSystemRepository(listOf(LocalFileSystem(), ic))).importItems(
                sources = listOf(
                    ShareImportSource(
                        desiredName = "report.pdf",
                        sizeBytes = 10L,
                        mimeType = "application/pdf",
                        openInput = {
                            object : InputStream() {
                                override fun read(): Int {
                                    cancelled.set(true)
                                    return 'a'.code
                                }

                                override fun read(b: ByteArray, off: Int, len: Int): Int {
                                    cancelled.set(true)
                                    b[off] = 'a'.code.toByte()
                                    return 1
                                }
                            }
                        },
                    ),
                ),
                destinationDir = bm.driveRootPath,
                isCancelled = { cancelled.get() },
            )
            assertTrue(r.cancelled)
            assertEquals("Cancelled share before commit must not trash foreign file", 0, env.trashRequests.get())
            assertArrayEquals("FROM-MAC".toByteArray(), env.nodes["FILE::com.apple.CloudDocs::mac"]?.bytes)
        }
    }
}
