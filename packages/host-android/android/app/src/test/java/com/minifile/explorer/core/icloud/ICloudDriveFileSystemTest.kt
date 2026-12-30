package com.minifile.explorer.core.icloud

import com.minifile.explorer.core.gdrive.HttpExchange
import com.minifile.explorer.core.gdrive.HttpServer
import com.minifile.explorer.core.model.Clock
import com.minifile.explorer.core.model.JsonValue
import com.minifile.explorer.core.model.MiniJson
import com.minifile.explorer.core.model.OperationProgress
import com.minifile.explorer.core.ops.ConflictResolver
import com.minifile.explorer.core.ops.FileOperations
import com.minifile.explorer.core.ops.ProgressSink
import com.minifile.explorer.core.ops.TextFileCodec
import com.minifile.explorer.core.ops.ZipArchiver
import com.minifile.explorer.core.peer.PeerConflictPolicy
import com.minifile.explorer.core.share.ShareImportEngine
import com.minifile.explorer.core.share.ShareImportSource
import com.minifile.explorer.core.vfs.FileSystemRepository
import com.minifile.explorer.core.vfs.LocalFileSystem
import com.minifile.explorer.core.vfs.VfsPath
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.ByteArrayInputStream
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.net.InetSocketAddress
import java.text.Normalizer
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

class ICloudDriveFileSystemTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    internal class FakeDriveNode(
        val drivewsid: String,
        val docwsid: String,
        val zone: String,
        var type: String, // FOLDER | FILE | APP_CONTAINER
        var name: String,
        var extension: String,
        var parentId: String,
        var etag: String,
        var bytes: ByteArray = ByteArray(0),
    )

    internal class FakeDriveAndCdnEnv : AutoCloseable {
        val apiServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val cdnServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)

        val nodes = ConcurrentHashMap<String, FakeDriveNode>()
        val eventLog = CopyOnWriteArrayList<String>()
        val cdnCookiesObserved = CopyOnWriteArrayList<String>()
        val uploadRequests = AtomicInteger(0)
        val trashRequests = AtomicInteger(0)
        val renameConflictOnce = AtomicBoolean(false)
        val trashConflictOnce = AtomicBoolean(false)
        val folderCreateUnknownOnce = AtomicBoolean(false)
        val rejectZeroByteUpload = AtomicBoolean(false)
        val redirect330Once = AtomicBoolean(false)
        val dropMidStreamOnce = AtomicBoolean(false)
        val failQuota = AtomicBoolean(false)
        val commit503Once = AtomicBoolean(false)
        val stepBNoSingleFile = AtomicBoolean(false)
        val commitStatusError = AtomicBoolean(false)
        val lastDownloadZone = CopyOnWriteArrayList<String>()
        val lastUploadZone = CopyOnWriteArrayList<String>()

        private val pendingUploads = ConcurrentHashMap<String, ByteArray>()

        init {
            nodes[ICloudDriveItem.ROOT_DRIVEWSID] = FakeDriveNode(
                drivewsid = ICloudDriveItem.ROOT_DRIVEWSID,
                docwsid = "root",
                zone = "com.apple.CloudDocs",
                type = "FOLDER",
                name = "root",
                extension = "",
                parentId = "",
                etag = "et-root",
            )

            cdnServer.createContext("/") { ex ->
                ex.requestHeaders.getFirst("Cookie")?.let { cdnCookiesObserved.add(it) }
                val path = ex.requestURI.rawPath
                if (path.startsWith("/upload/")) {
                    eventLog.add("multipart_upload")
                    val uploadId = path.removePrefix("/upload/")
                    val body = ex.requestBody.readBytes()
                    // Extract file payload from multipart body
                    val extracted = extractMultipartFilePayload(body)
                    pendingUploads[uploadId] = extracted
                    if (stepBNoSingleFile.get()) {
                        respond(ex, 200, """{"error":"missing_single_file"}""")
                        return@createContext
                    }
                    val resp = """
                        {
                          "singleFile": {
                            "fileChecksum": "chk-$uploadId",
                            "wrappingKey": "wk-$uploadId",
                            "referenceChecksum": "ref-$uploadId",
                            "receipt": "rcpt-$uploadId",
                            "size": ${extracted.size}
                          }
                        }
                    """.trimIndent().toByteArray(Charsets.UTF_8)
                    ex.responseHeaders.set("Content-Type", "application/json")
                    ex.sendResponseHeaders(200, resp.size.toLong())
                    ex.responseBody.use { it.write(resp) }
                    return@createContext
                }
                if (path.startsWith("/download/")) {
                    val docId = path.removePrefix("/download/")
                    if (redirect330Once.compareAndSet(true, false)) {
                        ex.responseHeaders.set("Location", "http://127.0.0.1:${cdnServer.address.port}/download/$docId")
                        ex.sendResponseHeaders(330, 0)
                        ex.responseBody.close()
                        return@createContext
                    }
                    val node = nodes.values.firstOrNull { it.docwsid == docId }
                    if (node == null) {
                        ex.sendResponseHeaders(404, 0)
                        ex.responseBody.close()
                        return@createContext
                    }
                    val range = ex.requestHeaders.getFirst("Range")
                    val start = if (range != null && range.startsWith("bytes=")) {
                        range.removePrefix("bytes=").substringBefore("-").toIntOrNull() ?: 0
                    } else {
                        0
                    }
                    val slice = node.bytes.copyOfRange(start.coerceAtMost(node.bytes.size), node.bytes.size)
                    if (dropMidStreamOnce.compareAndSet(true, false) && slice.size > 16) {
                        // Advertise full length, write half, then abruptly close socket -> tests single Range reconnect!
                        ex.responseHeaders.set("Content-Length", slice.size.toString())
                        ex.sendResponseHeaders(if (start > 0) 206 else 200, slice.size.toLong())
                        ex.responseBody.write(slice, 0, slice.size / 2)
                        ex.responseBody.flush()
                        ex.close()
                        return@createContext
                    }
                    ex.sendResponseHeaders(if (start > 0) 206 else 200, slice.size.toLong())
                    ex.responseBody.use { it.write(slice) }
                    return@createContext
                }
                ex.sendResponseHeaders(404, 0)
                ex.responseBody.close()
            }

            apiServer.createContext("/") { ex ->
                val path = ex.requestURI.rawPath
                val query = ex.requestURI.rawQuery.orEmpty()
                val body = ex.requestBody.readBytes().toString(Charsets.UTF_8)
                when {
                    path == "/drivews/retrieveItemDetailsInFolders" -> {
                        val arr = MiniJson.parse(body) as JsonValue.Arr
                        val reqId = (arr.items.first() as JsonValue.Obj).str("drivewsid").orEmpty()
                        val folder = nodes[reqId]
                        if (folder == null) {
                            respond(ex, 404, """{"error":"not found"}""")
                        } else {
                            val children = nodes.values.filter { it.parentId == reqId }
                            val itemsJson = JsonValue.Arr(children.map { nodeToJson(it) })
                            val out = JsonValue.Arr(
                                listOf(
                                    MiniJson.obj(
                                        "drivewsid" to JsonValue.Str(folder.drivewsid),
                                        "status" to JsonValue.Str("OK"),
                                        "items" to itemsJson,
                                    ),
                                ),
                            )
                            respond(ex, 200, MiniJson.stringify(out))
                        }
                    }
                    path == "/drivews/createFolders" -> {
                        val obj = MiniJson.parse(body) as JsonValue.Obj
                        val parentId = obj.str("destinationDrivewsId").orEmpty()
                        val folderName = (obj.arr("folders")?.items?.firstOrNull() as? JsonValue.Obj)?.str("name").orEmpty()
                        val docId = "dir-${UUID.randomUUID().toString().take(8)}"
                        val parent = nodes[parentId]
                        val zone = parent?.zone ?: "com.apple.CloudDocs"
                        val node = FakeDriveNode(
                            drivewsid = "FOLDER::$zone::$docId",
                            docwsid = docId,
                            zone = zone,
                            type = "FOLDER",
                            name = folderName,
                            extension = "",
                            parentId = parentId,
                            etag = "et-1",
                        )
                        nodes[node.drivewsid] = node
                        if (folderCreateUnknownOnce.compareAndSet(true, false)) {
                            respond(ex, 200, """{"folders":[{"status":"UNKNOWN"}]}""")
                        } else {
                            respond(ex, 200, MiniJson.stringify(MiniJson.obj("folders" to JsonValue.Arr(listOf(nodeToJson(node))))))
                        }
                    }
                    path == "/drivews/renameItems" -> {
                        val item = ((MiniJson.parse(body) as JsonValue.Obj).arr("items")?.items?.firstOrNull() as? JsonValue.Obj)!!
                        val id = item.str("drivewsid").orEmpty()
                        val node = nodes[id]!!
                        if (renameConflictOnce.compareAndSet(true, false)) {
                            node.etag = "et-server-bumped"
                            respond(ex, 200, """{"items":[{"drivewsid":"$id","status":"ETAG_CONFLICT"}]}""")
                        } else {
                            assertEquals(node.etag, item.str("etag"))
                            node.name = item.str("name").orEmpty()
                            node.extension = item.str("extension").orEmpty()
                            node.etag = "et-${UUID.randomUUID().toString().take(6)}"
                            respond(ex, 200, MiniJson.stringify(MiniJson.obj("items" to JsonValue.Arr(listOf(nodeToJson(node))))))
                        }
                    }
                    path == "/drivews/moveItems" -> {
                        val obj = MiniJson.parse(body) as JsonValue.Obj
                        val destId = obj.str("destinationDrivewsId").orEmpty()
                        val item = (obj.arr("items")?.items?.firstOrNull() as? JsonValue.Obj)!!
                        val id = item.str("drivewsid").orEmpty()
                        val node = nodes[id]!!
                        node.parentId = destId
                        node.etag = "et-moved"
                        respond(ex, 200, MiniJson.stringify(MiniJson.obj("items" to JsonValue.Arr(listOf(nodeToJson(node))))))
                    }
                    path == "/drivews/moveItemsToTrash" -> {
                        trashRequests.incrementAndGet()
                        eventLog.add("trash")
                        val item = ((MiniJson.parse(body) as JsonValue.Obj).arr("items")?.items?.firstOrNull() as? JsonValue.Obj)!!
                        val id = item.str("drivewsid").orEmpty()
                        val node = nodes[id]
                        if (node != null && trashConflictOnce.compareAndSet(true, false)) {
                            node.etag = "et-trash-bumped"
                            respond(ex, 200, """{"items":[{"drivewsid":"$id","status":"ETAG_CONFLICT"}]}""")
                        } else {
                            nodes.remove(id)
                            respond(ex, 200, """{"items":[{"drivewsid":"$id","status":"OK"}]}""")
                        }
                    }
                    path.startsWith("/docws/ws/") && path.endsWith("/download/by_id") -> {
                        val zone = path.removePrefix("/docws/ws/").removeSuffix("/download/by_id")
                        lastDownloadZone.add(zone)
                        val docId = query.substringAfter("document_id=").substringBefore("&")
                        val node = nodes.values.firstOrNull { it.docwsid == docId }
                        if (node == null) {
                            respond(ex, 404, """{"error":"not found"}""")
                        } else {
                            respond(
                                ex,
                                200,
                                """{"data_token":{"url":"http://127.0.0.1:${cdnServer.address.port}/download/$docId"}}""",
                            )
                        }
                    }
                    path.startsWith("/docws/ws/") && path.endsWith("/upload/web") -> {
                        uploadRequests.incrementAndGet()
                        eventLog.add("upload_web")
                        val zone = path.removePrefix("/docws/ws/").removeSuffix("/upload/web")
                        lastUploadZone.add(zone)
                        val obj = MiniJson.parse(body) as JsonValue.Obj
                        val size = obj.str("size")?.toLongOrNull() ?: obj.long("size", 0L)
                        if (size == 0L && rejectZeroByteUpload.get()) {
                            respond(ex, 400, """{"error":"Zero-byte upload rejected"}""")
                        } else {
                            val uploadId = "up-${UUID.randomUUID().toString().take(8)}"
                            respond(
                                ex,
                                200,
                                """[{"document_id":"doc-$uploadId","url":"http://127.0.0.1:${cdnServer.address.port}/upload/$uploadId"}]""",
                            )
                        }
                    }
                    path.startsWith("/docws/ws/") && path.endsWith("/update/documents") -> {
                        eventLog.add("update_documents")
                        if (commitStatusError.get()) {
                            respond(
                                ex,
                                200,
                                """{"status":{"status_code":0},"results":[{"status":{"status_code":7,"error_message":"INVALID_RECEIPT"}}]}""",
                            )
                            return@createContext
                        }
                        if (commit503Once.compareAndSet(true, false)) {
                            respond(ex, 503, """{"error":"transient 503"}""")
                            return@createContext
                        }
                        val zone = path.removePrefix("/docws/ws/").removeSuffix("/update/documents")
                        val obj = MiniJson.parse(body) as JsonValue.Obj
                        val docId = obj.str("document_id").orEmpty()
                        val uploadId = docId.removePrefix("doc-")
                        val pathObj = obj.obj("path")
                        val parentId = pathObj?.str("starting_document_id") ?: obj.str("parent_id").orEmpty()
                        val filename = pathObj?.str("path").orEmpty()
                        val dotIdx = filename.lastIndexOf('.')
                        val (stem, ext) = if (dotIdx > 0) filename.substring(0, dotIdx) to filename.substring(dotIdx + 1) else filename to ""
                        val data = pendingUploads.remove(uploadId) ?: ByteArray(0)
                        val parentDriveId = nodes.values.firstOrNull { it.docwsid == parentId }?.drivewsid
                            ?: ICloudDriveItem.ROOT_DRIVEWSID
                        val drivewsid = "FILE::$zone::$docId"
                        val node = FakeDriveNode(
                            drivewsid = drivewsid,
                            docwsid = docId,
                            zone = zone,
                            type = "FILE",
                            name = stem,
                            extension = ext,
                            parentId = parentDriveId,
                            etag = "et-committed",
                            bytes = data,
                        )
                        nodes[drivewsid] = node
                        respond(
                            ex,
                            200,
                            MiniJson.stringify(
                                MiniJson.obj(
                                    "results" to JsonValue.Arr(
                                        listOf(
                                            MiniJson.obj(
                                                "document" to MiniJson.obj(
                                                    "document_id" to JsonValue.Str(docId),
                                                    "etag" to JsonValue.Str(node.etag),
                                                    "name" to JsonValue.Str(stem),
                                                    "extension" to JsonValue.Str(ext),
                                                    "size" to JsonValue.Num(data.size),
                                                ),
                                            ),
                                        ),
                                    ),
                                ),
                            ),
                        )
                    }
                    path == "/setup/ws/1/storageUsageInfo" -> {
                        if (failQuota.get()) {
                            respond(ex, 500, """{"error":"unavailable"}""")
                        } else {
                            respond(
                                ex,
                                200,
                                """{"storageUsageInfo":{"totalStorageInBytes":214748364800,"usedStorageInBytes":10737418240}}""",
                            )
                        }
                    }
                    else -> respond(ex, 404, """{"error":"unknown $path"}""")
                }
            }
        }

        fun start() {
            apiServer.start()
            cdnServer.start()
        }

        fun addSeedNode(node: FakeDriveNode) {
            nodes[node.drivewsid] = node
        }

        fun createFs(): Pair<ICloudServerBookmark, ICloudFileSystem> {
            val apiPort = apiServer.address.port
            val cdnPort = cdnServer.address.port
            val apiBase = "http://127.0.0.1:$apiPort"
            val policy = ICloudHostPolicy(
                allowInsecureLoopback = true,
                contentOnlyLoopbackAuthorities = setOf("127.0.0.1:$cdnPort"),
            )
            val bookmark = ICloudServerBookmark(
                id = "ic-drive",
                name = "Test iCloud",
                appleId = "alice@icloud.com",
                dsid = "12345",
            )
            val secrets = ICloudSessionSecrets(
                trustToken = "tt-drive",
                cookies = mapOf("X-APPLE-WEBAUTH-TOKEN" to "secret_cookie_must_not_hit_cdn"),
                dsid = "12345",
                webservicesJson = """
                    {
                      "drivews": {"url": "$apiBase/drivews", "status": "active", "pcsRequired": false},
                      "docws": {"url": "$apiBase/docws", "status": "active", "pcsRequired": false}
                    }
                """.trimIndent(),
            )
            val secretStore = InMemoryICloudSecretStore().apply { save(bookmark.id, secrets) }
            val ep = ICloudEndpoints(apiBase, "$apiBase/setup/ws/1", "$apiBase/auth", apiBase, ICLOUD_DOMAIN_GLOBAL)
            val fs = ICloudFileSystem(
                serverLookup = { if (it == bookmark.id) bookmark else null },
                secretStore = secretStore,
                httpFactory = { ICloudHttp(hostPolicy = policy) },
                endpointsFactory = { ep },
            )
            return bookmark to fs
        }

        private fun nodeToJson(n: FakeDriveNode): JsonValue.Obj = MiniJson.obj(
            "drivewsid" to JsonValue.Str(n.drivewsid),
            "docwsid" to JsonValue.Str(n.docwsid),
            "zone" to JsonValue.Str(n.zone),
            "type" to JsonValue.Str(n.type),
            "name" to JsonValue.Str(n.name),
            "extension" to JsonValue.Str(n.extension),
            "parentId" to JsonValue.Str(n.parentId),
            "etag" to JsonValue.Str(n.etag),
            "size" to JsonValue.Num(n.bytes.size),
            "dateModified" to JsonValue.Str("2026-05-01T12:00:00Z"),
        )

        private fun respond(ex: HttpExchange, status: Int, body: String) {
            val bytes = body.toByteArray(Charsets.UTF_8)
            ex.responseHeaders.set("Content-Type", "application/json")
            ex.sendResponseHeaders(status, bytes.size.toLong())
            ex.responseBody.use { it.write(bytes) }
        }

        private fun extractMultipartFilePayload(raw: ByteArray): ByteArray {
            val marker = "\r\n\r\n".toByteArray(Charsets.ISO_8859_1)
            val startIdx = indexOf(raw, marker)
            if (startIdx < 0) return raw
            val contentStart = startIdx + marker.size
            val endMarker = "\r\n--".toByteArray(Charsets.ISO_8859_1)
            val endIdx = indexOf(raw, endMarker, contentStart)
            return if (endIdx >= contentStart) raw.copyOfRange(contentStart, endIdx) else raw.copyOfRange(contentStart, raw.size)
        }

        private fun indexOf(haystack: ByteArray, needle: ByteArray, from: Int = 0): Int {
            outer@ for (i in from..(haystack.size - needle.size)) {
                for (j in needle.indices) {
                    if (haystack[i + j] != needle[j]) continue@outer
                }
                return i
            }
            return -1
        }

        override fun close() {
            apiServer.stop(0)
            cdnServer.stop(0)
        }
    }

    @Test
    fun displaySegmentSanitizationAndWriteNameRejection() {
        // '/' and '\' -> U+2215
        assertEquals("2026${ICloudNameSanitizer.DIVISION_SLASH}05", ICloudNameSanitizer.displaySegment("2026/05"))
        assertEquals("a${ICloudNameSanitizer.DIVISION_SLASH}b", ICloudNameSanitizer.displaySegment("a\\b"))
        // NFD -> NFC
        val nfd = "Cafe\u0301.txt"
        val sanitized = ICloudNameSanitizer.displaySegment(nfd)
        assertEquals(Normalizer.normalize(nfd, Normalizer.Form.NFC), sanitized)
        assertTrue(Normalizer.isNormalized(sanitized, Normalizer.Form.NFC))
        // Control chars & NUL stripped
        assertEquals("hello.txt", ICloudNameSanitizer.displaySegment("he\u0000l\u0007lo\n.txt"))
        // '.', '..', blank -> unnamed fallback
        assertTrue(ICloudNameSanitizer.displaySegment(".", "rec123456789").startsWith("(unnamed rec12345"))
        assertTrue(ICloudNameSanitizer.displaySegment("..", "rec123456789").startsWith("(unnamed rec12345"))
        assertTrue(ICloudNameSanitizer.displaySegment("   ", "abc").startsWith("(unnamed abc"))
        // Leading dot preserved (hidden file)
        assertEquals(".gitignore", ICloudNameSanitizer.displaySegment(".gitignore"))

        // Write-side rejects '\' and U+2215
        for (bad in listOf("a\\b.txt", "a${ICloudNameSanitizer.DIVISION_SLASH}b.txt", ".", "..", "a/b")) {
            try {
                ICloudNameSanitizer.requireValidWriteName(bad)
                fail("Expected IOException for forbidden write name: $bad")
            } catch (_: IOException) {
                // expected
            }
        }
        ICloudNameSanitizer.requireValidWriteName("Normal Report (2026).pdf")
    }

    @Test
    fun unifiedRootReadOnlyEnforcementAndCrossSectionMoveGuard() = runBlocking {
        FakeDriveAndCdnEnv().use { env ->
            env.start()
            val (bm, fs) = env.createFs()
            val rootEntries = fs.list(bm.rootPath, includeHidden = true)
            assertEquals(listOf(ICLOUD_ROOT_DRIVE, ICLOUD_ROOT_PHOTOS), rootEntries.map { it.name })
            assertTrue(rootEntries.first { it.name == ICLOUD_ROOT_DRIVE }.canWrite)
            assertFalse(rootEntries.first { it.name == ICLOUD_ROOT_PHOTOS }.canWrite)

            // Read-only mutations rejected
            for (op in listOf<suspend () -> Unit>(
                { fs.createDirectory(bm.rootPath, "Nope") },
                { fs.createFile(bm.rootPath, "nope.txt") },
                { fs.delete(bm.driveRootPath) },
                { fs.rename(bm.driveRootPath, "Renamed") },
                { fs.createDirectory(bm.photosRootPath, "Nope") },
                { fs.delete(VfsPath.ICloud(bm.id, "/$ICLOUD_ROOT_PHOTOS/Personal Library/All Photos/IMG_1.JPG")) },
                { fs.moveWithinSameBackend(VfsPath.ICloud(bm.id, "/$ICLOUD_ROOT_PHOTOS/Personal Library/All Photos/IMG_1.JPG"), bm.driveRootPath) },
            )) {
                try {
                    op()
                    fail("Expected IOException on read-only / cross-section iCloud path")
                } catch (_: IOException) {
                    // expected
                }
            }
        }
    }

    @Test
    fun driveCrudEtagConflictAppContainerZoneQuotaAndZeroCookieRangeReconnectDownload() = runBlocking {
        FakeDriveAndCdnEnv().use { env ->
            val bigPayload = ByteArray(128 * 1024) { (it % 251).toByte() }
            env.addSeedNode(
                FakeDriveNode(
                    drivewsid = "APP_CONTAINER::iCloud.md.obsidian::root",
                    docwsid = "obsidian-root",
                    zone = "iCloud.md.obsidian",
                    type = "APP_CONTAINER",
                    name = "Obsidian",
                    extension = "",
                    parentId = ICloudDriveItem.ROOT_DRIVEWSID,
                    etag = "et-obs",
                ),
            )
            env.addSeedNode(
                FakeDriveNode(
                    drivewsid = "FILE::iCloud.md.obsidian::note-1",
                    docwsid = "note-1",
                    zone = "iCloud.md.obsidian",
                    type = "FILE",
                    name = "BigNote",
                    extension = "bin",
                    parentId = "APP_CONTAINER::iCloud.md.obsidian::root",
                    etag = "et-note",
                    bytes = bigPayload,
                ),
            )
            env.addSeedNode(
                FakeDriveNode(
                    drivewsid = "FILE::com.apple.CloudDocs::empty-1",
                    docwsid = "empty-1",
                    zone = "com.apple.CloudDocs",
                    type = "FILE",
                    name = "Zero",
                    extension = "txt",
                    parentId = ICloudDriveItem.ROOT_DRIVEWSID,
                    etag = "et-zero",
                    bytes = ByteArray(0),
                ),
            )
            env.start()
            val (bm, fs) = env.createFs()

            // Quota: FileSystem.space() returns Pair(totalBytes, freeBytes) matching LocalFileSystem
            val space = fs.space(bm.driveRootPath)
            assertNotNull(space)
            assertEquals(214_748_364_800L, space!!.first)
            assertEquals(214_748_364_800L - 10_737_418_240L, space.second)
            env.failQuota.set(true)
            assertNull(fs.space(bm.driveRootPath))

            // 0-byte download shortcut returns empty stream without hitting CDN
            val zeroPath = VfsPath.ICloud(bm.id, "/$ICLOUD_ROOT_DRIVE/Zero.txt")
            assertEquals(0, fs.openInput(zeroPath).use { it.readBytes().size })

            // APP_CONTAINER zone preservation + 330 redirect + mid-stream Range reconnect + ZERO CDN cookies!
            env.redirect330Once.set(true)
            env.dropMidStreamOnce.set(true)
            val notePath = VfsPath.ICloud(bm.id, "/$ICLOUD_ROOT_DRIVE/Obsidian/BigNote.bin")
            val downloaded = fs.openInput(notePath).use { it.readBytes() }
            assertArrayEquals("Range reconnect must deliver exact bytes", bigPayload, downloaded)
            assertEquals("APP_CONTAINER must pass its own zone to docws", "iCloud.md.obsidian", env.lastDownloadZone.last())
            assertTrue(
                "B7: ZERO cookies may ever be sent to content CDN server, got: ${env.cdnCookiesObserved}",
                env.cdnCookiesObserved.isEmpty(),
            )

            // createDirectory with UNKNOWN status verification
            env.folderCreateUnknownOnce.set(true)
            val workDir = fs.createDirectory(bm.driveRootPath, "Work")
            assertTrue(fs.exists(workDir))

            // Case-insensitive NFC collision check (N8):
            // - createDirectory on matching folder returns existing folder idempotently (no duplicate created)
            // - createFile colliding with existing folder (NFD lowercase) throws IOException
            val cafeDir = fs.createDirectory(workDir, "Café")
            assertTrue(fs.exists(cafeDir))
            val sameCafe = fs.createDirectory(workDir, "cafe\u0301")
            assertEquals(cafeDir, sameCafe)
            assertEquals(1, fs.list(workDir, includeHidden = true).size)
            try {
                fs.createFile(workDir, "cafe\u0301") // NFD lowercase file colliding with folder
                fail("Expected IOException for case-insensitive NFC file/folder collision")
            } catch (_: IOException) {
                // expected
            }

            // Rename with ETAG_CONFLICT retry-once
            env.renameConflictOnce.set(true)
            val renamedDir = fs.rename(cafeDir, "Projects")
            assertEquals("Projects", renamedDir.displayName)
            assertTrue(fs.exists(renamedDir))

            // Move folder + Delete with ETAG_CONFLICT retry-once
            val destFolder = fs.createDirectory(bm.driveRootPath, "Archive")
            val movedDir = fs.moveWithinSameBackend(renamedDir, destFolder)!!
            assertTrue(fs.exists(movedDir))
            env.trashConflictOnce.set(true)
            fs.delete(movedDir)
            assertFalse(fs.exists(movedDir))

            // setLastModified returns false; append=true throws IOException
            assertFalse(fs.setLastModified(zeroPath, 1_700_000_000_000L))
            try {
                fs.openOutput(zeroPath, append = true)
                fail("Expected IOException for append=true")
            } catch (_: IOException) {
                // expected
            }
        }
    }

    @Test
    fun r1AbortableOutputProtectsOriginalOnCancelAndErrorAcrossCallSites() = runBlocking {
        FakeDriveAndCdnEnv().use { env ->
            val originalBytes = "ORIGINAL-SAFE-CONTENT-V1".toByteArray(Charsets.UTF_8)
            env.addSeedNode(
                FakeDriveNode(
                    drivewsid = "FILE::com.apple.CloudDocs::doc-orig",
                    docwsid = "doc-orig",
                    zone = "com.apple.CloudDocs",
                    type = "FILE",
                    name = "important",
                    extension = "txt",
                    parentId = ICloudDriveItem.ROOT_DRIVEWSID,
                    etag = "et-orig",
                    bytes = originalBytes,
                ),
            )
            env.start()
            val (bm, icloudFs) = env.createFs()
            val repoFs = FileSystemRepository(listOf(LocalFileSystem(), icloudFs))
            val ops = FileOperations(repoFs, Clock { 1_700_000_000_000L })

            // 1. Lazy createFile performs ZERO uploads until openOutput closes
            val lazyNew = icloudFs.createFile(bm.driveRootPath, "lazy.txt")
            assertEquals(0, env.uploadRequests.get())
            assertTrue(icloudFs.exists(lazyNew))

            // 2. Cancelled overwrite via FileOperations.copy MUST abort without trashing original or uploading!
            val localFile = File(tempFolder.newFolder("src"), "important.txt").apply {
                writeBytes(ByteArray(256 * 1024) { 'X'.code.toByte() })
            }
            val cancelSink = object : ProgressSink {
                var ticks = 0
                override fun onProgress(p: OperationProgress) {
                    ticks++
                }
                override fun isCancelled(): Boolean = ticks >= 2
            }
            val copyRes = ops.copy(
                items = listOf(VfsPath.Local(localFile.path)),
                dstDir = bm.driveRootPath,
                resolver = ConflictResolver.OVERWRITE_ALL,
                sink = cancelSink,
            )
            assertTrue(copyRes.cancelled)
            assertEquals("Aborted overwrite must NOT call docws upload", 0, env.uploadRequests.get())
            assertEquals("Aborted overwrite must NOT trash original", 0, env.trashRequests.get())
            assertArrayEquals(
                originalBytes,
                icloudFs.openInput(VfsPath.ICloud(bm.id, "/$ICLOUD_ROOT_DRIVE/important.txt")).use { it.readBytes() },
            )

            // 3. Cancelled ShareImportEngine overwrite also aborts cleanly
            val shareEngine = ShareImportEngine(repoFs)
            val failingSource = ShareImportSource(
                desiredName = "important.txt",
                sizeBytes = 1024L,
                mimeType = "text/plain",
                openInput = {
                    object : InputStream() {
                        private var sent = false
                        override fun read(): Int {
                            if (!sent) {
                                sent = true
                                return 'A'.code
                            }
                            throw IOException("simulated mid-stream share failure")
                        }
                    }
                },
            )
            val shareRes = shareEngine.importItems(
                sources = listOf(failingSource),
                destinationDir = bm.driveRootPath,
                conflictPolicy = PeerConflictPolicy.OVERWRITE,
            )
            assertTrue(shareRes.saved.isEmpty())
            assertEquals(1, shareRes.failed.size)
            assertEquals(0, env.uploadRequests.get())
            assertEquals(0, env.trashRequests.get())

            // 4. Successful overwrite via TextFileCodec: Step B multipart upload completes BEFORE trashing old file,
            //    and Step C (update/documents) retries cleanly on transient 503 (N7)!
            env.eventLog.clear()
            env.commit503Once.set(true)
            TextFileCodec.saveFile(repoFs, VfsPath.ICloud(bm.id, "/$ICLOUD_ROOT_DRIVE/important.txt"), "UPDATED-V2")
            assertEquals(1, env.uploadRequests.get())
            assertEquals(1, env.trashRequests.get())
            val multipartIdx = env.eventLog.indexOf("multipart_upload")
            val trashIdx = env.eventLog.indexOf("trash")
            val updateIdx = env.eventLog.indexOf("update_documents")
            assertTrue("Step B multipart upload must succeed BEFORE trashing old file! log=${env.eventLog}", multipartIdx in 0 until trashIdx)
            assertTrue("Step C update/documents must run after trash (with 503 retry)! log=${env.eventLog}", updateIdx > trashIdx)
            assertEquals(
                "UPDATED-V2",
                String(icloudFs.openInput(VfsPath.ICloud(bm.id, "/$ICLOUD_ROOT_DRIVE/important.txt")).use { it.readBytes() }),
            )
            assertTrue("B7: ZERO cookies on CDN uploads", env.cdnCookiesObserved.isEmpty())

            // 5. ZipArchiver writes valid archive into iCloud Drive via useAbortable
            val localSrcDir = tempFolder.newFolder("zipsrc")
            val f1 = File(localSrcDir, "hello.txt").apply { writeText("zip-hello") }
            val zipPath = ZipArchiver(repoFs).compress(
                items = listOf(VfsPath.Local(f1.path)),
                dstDir = bm.driveRootPath,
                archiveName = "bundle.zip",
            )
            assertEquals(VfsPath.ICloud(bm.id, "/$ICLOUD_ROOT_DRIVE/bundle.zip"), zipPath)
            assertTrue(icloudFs.exists(zipPath))
        }
    }

    @Test
    fun r5ZeroByteUploadRejectionSkipsWithWarningInBatchAndRecursiveCopy() = runBlocking {
        FakeDriveAndCdnEnv().use { env ->
            env.rejectZeroByteUpload.set(true)
            env.start()
            val (bm, icloudFs) = env.createFs()
            val repoFs = FileSystemRepository(listOf(LocalFileSystem(), icloudFs))
            val ops = FileOperations(repoFs, Clock { 1_700_000_000_000L })

            val srcRoot = tempFolder.newFolder("batch_r5")
            val f1 = File(srcRoot, "a.txt").apply { writeText("alpha") }
            val empty = File(srcRoot, "empty.txt").apply { writeBytes(ByteArray(0)) }
            val f2 = File(srcRoot, "b.txt").apply { writeText("bravo") }

            // Multi-file flat batch copy
            val flatRes = ops.copy(
                items = listOf(VfsPath.Local(f1.path), VfsPath.Local(empty.path), VfsPath.Local(f2.path)),
                dstDir = bm.driveRootPath,
            )
            assertEquals("Both non-empty files must succeed", 2, flatRes.succeeded)
            assertEquals("Zero-byte file must be skipped, not hard-failed", 0, flatRes.failed.size)
            assertEquals(1, flatRes.skipped)
            assertEquals("R5 warning must be recorded for skipped 0-byte file", 1, flatRes.warnings.size)
            assertTrue(flatRes.warnings.first().contains("empty.txt"))
            assertTrue(icloudFs.exists(VfsPath.ICloud(bm.id, "/$ICLOUD_ROOT_DRIVE/a.txt")))
            assertTrue(icloudFs.exists(VfsPath.ICloud(bm.id, "/$ICLOUD_ROOT_DRIVE/b.txt")))
            assertFalse(icloudFs.exists(VfsPath.ICloud(bm.id, "/$ICLOUD_ROOT_DRIVE/empty.txt")))

            // Recursive directory copy containing a 0-byte file
            val nestedDir = File(srcRoot, "FolderWithZero").apply { mkdirs() }
            File(nestedDir, "keep.txt").writeText("kept")
            File(nestedDir, "zero_nested.txt").writeBytes(ByteArray(0))
            val dirRes = ops.copy(
                items = listOf(VfsPath.Local(nestedDir.path)),
                dstDir = bm.driveRootPath,
            )
            assertEquals(1, dirRes.succeeded)
            assertEquals(0, dirRes.failed.size)
            assertEquals(1, dirRes.warnings.size)
            assertTrue(dirRes.warnings.first().contains("zero_nested.txt"))
            assertTrue(icloudFs.exists(VfsPath.ICloud(bm.id, "/$ICLOUD_ROOT_DRIVE/FolderWithZero/keep.txt")))
        }
    }
}
