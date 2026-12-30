package com.minifile.explorer.core.icloud

import com.minifile.explorer.core.gdrive.HttpExchange
import com.minifile.explorer.core.gdrive.HttpServer
import com.minifile.explorer.core.model.JsonValue
import com.minifile.explorer.core.model.MiniJson
import com.minifile.explorer.core.vfs.VfsPath
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.InetSocketAddress
import java.util.Base64
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

class ICloudPhotosAndSharedStreamsTest {

    private fun respondJson(
        ex: HttpExchange,
        status: Int,
        body: String,
        headers: Map<String, String> = emptyMap(),
    ) {
        ex.responseHeaders.set("Content-Type", "application/json")
        headers.forEach { (k, v) -> ex.responseHeaders.set(k, v) }
        val bytes = body.toByteArray(Charsets.UTF_8)
        ex.sendResponseHeaders(status, bytes.size.toLong())
        ex.responseBody.use { it.write(bytes) }
    }

    private fun b64(s: String): String = Base64.getEncoder().encodeToString(s.toByteArray(Charsets.UTF_8))

    private fun makeMasterJson(
        recordName: String,
        filenameValue: String? = null,
        filenameType: String? = null,
        itemType: String? = "public.jpeg",
        origUrl: String,
        origSize: Long = 1000L,
        thumbUrl: String? = null,
        medUrl: String? = null,
        liveVidUrl: String? = null,
        altUrl: String? = null,
        altUti: String? = null,
    ): JsonValue.Obj {
        val fields = linkedMapOf<String, JsonValue>(
            "resOriginalRes" to MiniJson.obj(
                "value" to MiniJson.obj(
                    "size" to JsonValue.Num(origSize),
                    "downloadURL" to JsonValue.Str(origUrl),
                ),
            ),
        )
        if (filenameValue != null) {
            val fnMap = linkedMapOf<String, JsonValue>("value" to JsonValue.Str(filenameValue))
            if (filenameType != null) fnMap["type"] = JsonValue.Str(filenameType)
            fields["filenameEnc"] = JsonValue.Obj(fnMap)
        }
        if (itemType != null) {
            fields["itemType"] = MiniJson.obj("value" to JsonValue.Str(itemType))
        }
        if (thumbUrl != null) {
            fields["resJPEGThumbRes"] = MiniJson.obj(
                "value" to MiniJson.obj("size" to JsonValue.Num(200), "downloadURL" to JsonValue.Str(thumbUrl)),
            )
        }
        if (medUrl != null) {
            fields["resJPEGMedRes"] = MiniJson.obj(
                "value" to MiniJson.obj("size" to JsonValue.Num(500), "downloadURL" to JsonValue.Str(medUrl)),
            )
        }
        if (liveVidUrl != null) {
            fields["resOriginalVidComplRes"] = MiniJson.obj(
                "value" to MiniJson.obj("size" to JsonValue.Num(400), "downloadURL" to JsonValue.Str(liveVidUrl)),
            )
        }
        if (altUrl != null) {
            fields["resOriginalAltRes"] = MiniJson.obj(
                "value" to MiniJson.obj("size" to JsonValue.Num(800), "downloadURL" to JsonValue.Str(altUrl)),
            )
            if (altUti != null) {
                fields["resOriginalAltFileType"] = MiniJson.obj("value" to JsonValue.Str(altUti))
            }
        }
        return MiniJson.obj(
            "recordName" to JsonValue.Str(recordName),
            "recordType" to JsonValue.Str("CPLMaster"),
            "fields" to JsonValue.Obj(fields),
        )
    }

    private fun makeAssetJson(
        recordName: String,
        masterRef: String?,
        assetDateMs: Long = 1_700_000_000_000L,
        editedUrl: String? = null,
        editedUti: String? = null,
        adjustmentType: String? = null,
        sparseBoolInt: Boolean = false,
        linkedShareRecordName: String? = null,
        linkedShareAsReference: Boolean = false,
        linkedShareZoneName: String? = null,
        linkedShareZoneOwner: String? = null,
    ): JsonValue.Obj {
        val fields = linkedMapOf<String, JsonValue>(
            "assetDate" to MiniJson.obj("value" to JsonValue.Num(assetDateMs)),
            "addedDate" to MiniJson.obj("value" to JsonValue.Num(assetDateMs)),
        )
        if (masterRef != null) {
            fields["masterRef"] = MiniJson.obj("value" to MiniJson.obj("recordName" to JsonValue.Str(masterRef)))
        }
        if (editedUrl != null) {
            fields["resJPEGFullRes"] = MiniJson.obj(
                "value" to MiniJson.obj("size" to JsonValue.Num(950), "downloadURL" to JsonValue.Str(editedUrl)),
            )
            if (editedUti != null) {
                fields["resJPEGFullFileType"] = MiniJson.obj("value" to JsonValue.Str(editedUti))
            }
        }
        if (adjustmentType != null) {
            fields["adjustmentType"] = MiniJson.obj("value" to JsonValue.Str(adjustmentType))
        }
        if (sparseBoolInt) {
            fields["isSparsePrivateRecord"] = MiniJson.obj("value" to JsonValue.Num(1))
        }
        if (linkedShareRecordName != null) {
            fields["linkedShareRecordName"] = if (linkedShareAsReference) {
                MiniJson.obj("value" to MiniJson.obj("recordName" to JsonValue.Str(linkedShareRecordName)))
            } else {
                MiniJson.obj("value" to JsonValue.Str(linkedShareRecordName))
            }
        }
        if (linkedShareZoneName != null) {
            fields["linkedShareZoneName"] = MiniJson.obj("value" to JsonValue.Str(linkedShareZoneName))
        }
        if (linkedShareZoneOwner != null) {
            fields["linkedShareZoneOwner"] = MiniJson.obj("value" to JsonValue.Str(linkedShareZoneOwner))
        }
        return MiniJson.obj(
            "recordName" to JsonValue.Str(recordName),
            "recordType" to JsonValue.Str("CPLAsset"),
            "fields" to JsonValue.Obj(fields),
        )
    }

    @Test
    fun zonesAlbumsR2NormativeWireFormatCarryOverCompanionsSparseAndZeroCookieCdn() = runBlocking {
        val apiServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val cdnServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val cdnCookiesObserved = CopyOnWriteArrayList<String>()
        val observedCountQueryJson = CopyOnWriteArrayList<JsonValue.Obj>()
        val observedPartitionQueries = CopyOnWriteArrayList<JsonValue.Obj>()
        val lookupCalls = AtomicInteger(0)
        val cdnExpiredOnce = AtomicBoolean(true)
        var sparseFailSoftMode = false

        val cdnPayloads = mapOf(
            "/thumb/m1" to "THUMB-BYTES-1".toByteArray(),
            "/med/m1" to "MED-PREVIEW-1".toByteArray(),
            "/orig/m1-fresh" to "FULL-ORIG-M1-FRESH".toByteArray(),
            "/orig/m1-stale" to "STALE".toByteArray(),
            "/live/m1" to "LIVE-MOV-BYTES".toByteArray(),
            "/edited/m1" to "EDITED-JPG-BYTES".toByteArray(),
            "/raw/m1" to "RAW-DNG-BYTES".toByteArray(),
            "/orig/sparse-m" to "SPARSE-SHARED-BYTES".toByteArray(),
        )

        cdnServer.createContext("/") { ex ->
            ex.requestHeaders.getFirst("Cookie")?.let { cdnCookiesObserved.add(it) }
            val path = ex.requestURI.rawPath
            if (path == "/orig/m1-stale" && cdnExpiredOnce.compareAndSet(true, false)) {
                ex.sendResponseHeaders(410, 0)
                ex.responseBody.close()
                return@createContext
            }
            val bytes = cdnPayloads[path]
            if (bytes == null) {
                ex.sendResponseHeaders(404, 0)
                ex.responseBody.close()
            } else {
                ex.sendResponseHeaders(200, bytes.size.toLong())
                ex.responseBody.use { it.write(bytes) }
            }
        }

        apiServer.createContext("/") { ex ->
            val path = ex.requestURI.rawPath
            val body = ex.requestBody.readBytes().toString(Charsets.UTF_8)
            val cdnBase = "http://127.0.0.1:${cdnServer.address.port}"

            when {
                // Private zones: moved PrimarySync1 + SharedSync-Fam + CMM-SharedAlbum (must filter CMM-*)
                path.endsWith("/private/zones/list") -> {
                    respondJson(
                        ex,
                        200,
                        """
                        {
                          "zones": [
                            {"zoneID": {"zoneName": "PrimarySync1", "ownerRecordName": "_me", "zoneType": "REGULAR_CUSTOM_ZONE"}},
                            {"zoneID": {"zoneName": "SharedSync-Fam", "ownerRecordName": "_me", "zoneType": "REGULAR_CUSTOM_ZONE"}},
                            {"zoneID": {"zoneName": "CMM-SharedAlbum123", "ownerRecordName": "_me", "zoneType": "REGULAR_CUSTOM_ZONE"}}
                          ]
                        }
                        """.trimIndent(),
                    )
                }
                // Shared zones: duplicate SharedSync-Fam (private must take precedence!) + SharedSync-Friend
                path.endsWith("/shared/zones/list") -> {
                    respondJson(
                        ex,
                        200,
                        """
                        {
                          "zones": [
                            {"zoneID": {"zoneName": "SharedSync-Fam", "ownerRecordName": "_other", "zoneType": "REGULAR_CUSTOM_ZONE"}},
                            {"zoneID": {"zoneName": "SharedSync-Friend", "ownerRecordName": "_friend", "zoneType": "REGULAR_CUSTOM_ZONE"}},
                            {"zoneID": {"zoneName": "CMM-OtherShared", "ownerRecordName": "_friend", "zoneType": "REGULAR_CUSTOM_ZONE"}}
                          ]
                        }
                        """.trimIndent(),
                    )
                }
                path.endsWith("/internal/records/query/batch") -> {
                    val reqObj = MiniJson.parse(body) as JsonValue.Obj
                    observedCountQueryJson.add(reqObj)
                    val count = 120L // <= 1000 so direct listing with 2 pages (startRank=0 & startRank=100)
                    respondJson(
                        ex,
                        200,
                        """{"batch":[{"records":[{"fields":{"itemCount":{"value":$count}}}]}]}""",
                    )
                }
                path.endsWith("/records/query") -> {
                    val reqObj = MiniJson.parse(body) as JsonValue.Obj
                    val recType = reqObj.obj("query")?.str("recordType").orEmpty()
                    val zoneName = reqObj.obj("zoneID")?.str("zoneName").orEmpty()
                    if (recType == "CPLAlbumByPositionLive") {
                        // SharedSync-Friend returns 400 -> fallback to smart albums!
                        if (zoneName == "SharedSync-Friend") {
                            respondJson(ex, 400, """{"serverErrorCode":"BAD_REQUEST"}""")
                        } else {
                            // User albums: "Favorites" (shadows smart album -> "Favorites (Album)"),
                            // two sibling "Trip" albums (deduped), plus a folder "Trips" with cycle child!
                            respondJson(
                                ex,
                                200,
                                """
                                {
                                  "records": [
                                    {"recordName":"alb-fav","fields":{"albumNameEnc":{"type":"STRING","value":"Favorites"},"albumType":{"value":0},"parentId":{"value":"----Root-Folder----"}}},
                                    {"recordName":"alb-t1","fields":{"albumNameEnc":{"value":"${b64("Trip")}"},"albumType":{"value":0},"parentId":{"value":"----Root-Folder----"}}},
                                    {"recordName":"alb-t2","fields":{"albumNameEnc":{"value":"${b64("Trip")}"},"albumType":{"value":0},"parentId":{"value":"----Root-Folder----"}}},
                                    {"recordName":"fld-1","fields":{"albumNameEnc":{"type":"STRING","value":"2026/Trips"},"albumType":{"value":3},"parentId":{"value":"----Root-Folder----"}}},
                                    {"recordName":"alb-in-fld","fields":{"albumNameEnc":{"type":"STRING","value":"Kyoto"},"albumType":{"value":0},"parentId":{"value":"fld-1"}}},
                                    {"recordName":"fld-cycle","fields":{"albumNameEnc":{"type":"STRING","value":"Cycle"},"albumType":{"value":3},"parentId":{"value":"fld-cycle"}}}
                                  ]
                                }
                                """.trimIndent(),
                            )
                        }
                        return@createContext
                    }

                    observedPartitionQueries.add(reqObj)
                    val filters = reqObj.obj("query")?.arr("filterBy")?.items.orEmpty()
                    val startRank = filters.mapNotNull { it as? JsonValue.Obj }
                        .firstOrNull { it.str("fieldName") == "startRank" }
                        ?.obj("fieldValue")?.int("value", 0) ?: 0

                    val records = when (startRank) {
                        0 -> listOf(
                            // Master M1: plain STRING filenameEnc + Live .MOV + RAW alt + thumb + med
                            makeMasterJson(
                                recordName = "M1",
                                filenameValue = "IMG_0001.HEIC",
                                filenameType = "STRING",
                                itemType = "public.heic",
                                origUrl = "$cdnBase/orig/m1-stale",
                                thumbUrl = "$cdnBase/thumb/m1",
                                medUrl = "$cdnBase/med/m1",
                                liveVidUrl = "$cdnBase/live/m1",
                                altUrl = "$cdnBase/raw/m1",
                                altUti = "com.adobe.raw-image",
                            ),
                            // Asset A1 referencing M1 with edited JPEG
                            makeAssetJson(
                                recordName = "A1",
                                masterRef = "M1",
                                editedUrl = "$cdnBase/edited/m1",
                                editedUti = "public.jpeg",
                                adjustmentType = "com.apple.photo",
                            ),
                            // Master M2: Base64 filenameEnc + slomo adjustment (must SKIP -edited!)
                            makeMasterJson(
                                recordName = "M2",
                                filenameValue = b64("SLOMO_02.MOV"),
                                filenameType = "ENCRYPTED_BYTES",
                                itemType = "com.apple.quicktime-movie",
                                origUrl = "$cdnBase/orig/m1-fresh",
                            ),
                            makeAssetJson(
                                recordName = "A2",
                                masterRef = "M2",
                                editedUrl = "$cdnBase/edited/m1",
                                adjustmentType = "com.apple.video.slomo",
                            ),
                            // Master M3: missing filenameEnc -> UTI fallback (M3.png)
                            makeMasterJson(
                                recordName = "M3",
                                filenameValue = null,
                                itemType = "public.png",
                                origUrl = "$cdnBase/orig/m1-fresh",
                            ),
                            makeAssetJson(recordName = "A3", masterRef = "M3"),
                            // Master M_CARRY emitted at end of page 0; its CPLAsset A_CARRY appears ONLY on page 100! (R2!)
                            makeMasterJson(
                                recordName = "M_CARRY",
                                filenameValue = "CARRIED_ACROSS_PAGE.JPG",
                                filenameType = "STRING",
                                origUrl = "$cdnBase/orig/m1-fresh",
                            ),
                            // Sparse private record pointing to SharedSync-Fam (§2.6.5)
                            makeAssetJson(
                                recordName = "A_SPARSE_1",
                                masterRef = null,
                                sparseBoolInt = true,
                                linkedShareRecordName = "SA_SHARED_1",
                                linkedShareAsReference = true,
                                linkedShareZoneName = "SharedSync-Fam",
                                linkedShareZoneOwner = "_me",
                            ),
                        )
                        100 -> listOf(
                            // Page 2 carries NO M_CARRY master — must resolve via previousMasters carry-over (R2)!
                            makeAssetJson(recordName = "A_CARRY", masterRef = "M_CARRY"),
                        )
                        else -> emptyList()
                    }
                    respondJson(ex, 200, MiniJson.stringify(MiniJson.obj("records" to JsonValue.Arr(records))))
                }
                path.endsWith("/records/lookup") -> {
                    val reqObj = MiniJson.parse(body) as JsonValue.Obj
                    val zoneName = reqObj.obj("zoneID")?.str("zoneName").orEmpty()
                    val recNames = reqObj.arr("records")?.items.orEmpty()
                        .mapNotNull { (it as? JsonValue.Obj)?.str("recordName") }

                    if (zoneName == "SharedSync-Fam") {
                        if (sparseFailSoftMode) {
                            respondJson(ex, 500, """{"error":"sparse lookup boom"}""")
                            return@createContext
                        }
                        val outRecs = ArrayList<JsonValue>()
                        if ("SA_SHARED_1" in recNames) {
                            outRecs.add(makeAssetJson("SA_SHARED_1", masterRef = "SM_SHARED_1"))
                        }
                        if ("SM_SHARED_1" in recNames) {
                            outRecs.add(
                                makeMasterJson(
                                    recordName = "SM_SHARED_1",
                                    filenameValue = "FAMILY_SPARSE.JPG",
                                    filenameType = "STRING",
                                    origUrl = "$cdnBase/orig/sparse-m",
                                ),
                            )
                        }
                        respondJson(ex, 200, MiniJson.stringify(MiniJson.obj("records" to JsonValue.Arr(outRecs))))
                        return@createContext
                    }

                    // PrimarySync fresh download lookup: 1st call returns stale URL (triggers 410), 2nd returns fresh URL!
                    val callNum = lookupCalls.incrementAndGet()
                    val url = if (callNum == 1) "$cdnBase/orig/m1-stale" else "$cdnBase/orig/m1-fresh"
                    val rec = makeMasterJson("M1", filenameValue = "IMG_0001.HEIC", filenameType = "STRING", origUrl = url)
                    respondJson(ex, 200, MiniJson.stringify(MiniJson.obj("records" to JsonValue.Arr(listOf(rec)))))
                }
                else -> respondJson(ex, 404, "{}")
            }
        }

        apiServer.start()
        cdnServer.start()
        try {
            val apiBase = "http://127.0.0.1:${apiServer.address.port}"
            val cdnPort = cdnServer.address.port
            val policy = ICloudHostPolicy(
                allowInsecureLoopback = true,
                contentOnlyLoopbackAuthorities = setOf("127.0.0.1:$cdnPort"),
            )
            val bookmark = ICloudServerBookmark(id = "ic-photos", name = "iCloud", appleId = "p@icloud.com", dsid = "777")
            val secrets = ICloudSessionSecrets(
                trustToken = "tt",
                cookies = mapOf("X-APPLE-WEBAUTH-TOKEN" to "photos_cookie_secret"),
                dsid = "777",
                webservicesJson = """{"ckdatabasews":{"url":"$apiBase/ck","status":"active","pcsRequired":false}}""",
            )
            val secretStore = InMemoryICloudSecretStore().apply { save(bookmark.id, secrets) }
            val ep = ICloudEndpoints(apiBase, "$apiBase/setup/ws/1", "$apiBase/auth", apiBase, ICLOUD_DOMAIN_GLOBAL)
            val fs = ICloudFileSystem(
                serverLookup = { if (it == bookmark.id) bookmark else null },
                secretStore = secretStore,
                httpFactory = { ICloudHttp(hostPolicy = policy) },
                endpointsFactory = { ep },
            )

            // 1. Photos root lists Personal Library, Shared Library (2 SharedSync zones, CMM-* filtered, private precedence), Shared Albums
            val photosRoot = fs.list(bookmark.photosRootPath, includeHidden = true)
            assertEquals(
                listOf(ICLOUD_PHOTOS_PERSONAL, ICLOUD_PHOTOS_SHARED_LIBRARY, ICLOUD_PHOTOS_SHARED_ALBUMS),
                photosRoot.map { it.name },
            )
            assertTrue(photosRoot.all { !it.canWrite })

            // Shared Library lists SharedSync-Fam and SharedSync-Friend (never CMM-*)
            val sharedLibEntries = fs.list(VfsPath.ICloud(bookmark.id, "/$ICLOUD_ROOT_PHOTOS/$ICLOUD_PHOTOS_SHARED_LIBRARY"), includeHidden = true)
            assertEquals(2, sharedLibEntries.size)
            assertTrue(sharedLibEntries.none { it.name.contains("CMM") })

            // SharedSync-Friend falls back cleanly to smart albums when CPLAlbumByPositionLive returns 400
            val friendSmart = fs.list(sharedLibEntries.last().path, includeHidden = true)
            assertEquals(ICloudPhotosClient.SMART_ALBUM_ORDER, friendSmart.map { it.name })

            // Personal Library lists 4 smart albums + shadowed "Favorites (Album)" + deduped "Trip (alb-t1)" / "Trip (alb-t2)" + sanitized folder "2026∕Trips"
            val personalAlbums = fs.list(VfsPath.ICloud(bookmark.id, "/$ICLOUD_ROOT_PHOTOS/$ICLOUD_PHOTOS_PERSONAL"), includeHidden = true)
            val names = personalAlbums.map { it.name }
            assertEquals(ICloudPhotosClient.SMART_ALBUM_ORDER, names.take(4))
            assertTrue("Smart-album shadow must get ' (Album)' suffix: $names", "Favorites (Album)" in names)
            assertTrue("Duplicate sibling albums must get 6-char id suffix: $names", "Trip (alb-t1)" in names && "Trip (alb-t2)" in names)
            assertTrue("Folder '/' must sanitize to U+2215: $names", "2026${ICloudNameSanitizer.DIVISION_SLASH}Trips" in names)

            // Nested album folder lists child "Kyoto" cleanly (cycle folder ignored!)
            val tripsChildren = fs.list(
                VfsPath.ICloud(bookmark.id, "/$ICLOUD_ROOT_PHOTOS/$ICLOUD_PHOTOS_PERSONAL/2026${ICloudNameSanitizer.DIVISION_SLASH}Trips"),
                includeHidden = true,
            )
            assertEquals(listOf("Kyoto"), tripsChildren.map { it.name })

            // 2. List "All Photos" -> verifies R2 HyperionIndexCountLookup, typed filterBy, filenameEnc (STRING/base64/UTI),
            //    previous-page CPLMaster carry-over, companions (Live .MOV, -edited, RAW alt, slomo skip), and sparse private resolution!
            val allPhotosPath = VfsPath.ICloud(bookmark.id, "/$ICLOUD_ROOT_PHOTOS/$ICLOUD_PHOTOS_PERSONAL/All Photos")
            val photos = fs.list(allPhotosPath, includeHidden = true)
            val photoNames = photos.map { it.name }

            assertTrue("Plain STRING filenameEnc: $photoNames", "IMG_0001.HEIC" in photoNames)
            assertTrue("Live Photo companion .MOV: $photoNames", "IMG_0001.MOV" in photoNames)
            assertTrue("Edited companion: $photoNames", "IMG_0001-edited.jpg" in photoNames)
            assertTrue("RAW alt companion: $photoNames", "IMG_0001.dng" in photoNames)
            assertTrue("Base64 filenameEnc: $photoNames", "SLOMO_02.MOV" in photoNames)
            assertFalse("Slomo must NOT emit -edited companion: $photoNames", photoNames.any { it.startsWith("SLOMO_02-edited") })
            assertTrue("Missing filenameEnc falls back to UTI extension: $photoNames", "M3.png" in photoNames)
            assertTrue("R2: Previous-page CPLMaster carry-over resolved A_CARRY: $photoNames", "CARRIED_ACROSS_PAGE.JPG" in photoNames)
            assertTrue("§2.6.5 Sparse private record resolved across SharedSync-Fam: $photoNames", "FAMILY_SPARSE.JPG" in photoNames)

            // Assert R2 normative HyperionIndexCountLookup batch query body
            val countBatch = observedCountQueryJson.first().arr("batch")?.items?.first() as JsonValue.Obj
            assertEquals("HyperionIndexCountLookup", countBatch.obj("query")?.str("recordType"))
            assertEquals(true, countBatch.bool("zoneWide"))
            val countFilter = countBatch.obj("query")?.obj("filterBy")!!
            assertEquals("indexCountID", countFilter.str("fieldName"))
            assertEquals("IN", countFilter.str("comparator"))
            assertEquals("STRING_LIST", countFilter.obj("fieldValue")?.str("type"))

            // Assert R2 normative records/query typed filterBy
            val firstQuery = observedPartitionQueries.first().obj("query")!!
            val filterArr = firstQuery.arr("filterBy")!!.items.map { it as JsonValue.Obj }
            assertEquals("INT64", filterArr.first { it.str("fieldName") == "startRank" }.obj("fieldValue")?.str("type"))
            assertEquals("STRING", filterArr.first { it.str("fieldName") == "direction" }.obj("fieldValue")?.str("type"))

            // 3. Thumbnails & previews: zero extra records/lookup RPCs, zero cookies!
            val img1Path = VfsPath.ICloud(bookmark.id, "/$ICLOUD_ROOT_PHOTOS/$ICLOUD_PHOTOS_PERSONAL/All Photos/IMG_0001.HEIC")
            assertArrayEquals("THUMB-BYTES-1".toByteArray(), fs.fetchThumbnailBytes(img1Path))
            assertArrayEquals("MED-PREVIEW-1".toByteArray(), fs.fetchPreviewBytes(img1Path))
            assertEquals("Thumbnail + preview must NOT trigger records/lookup RPCs", 0, lookupCalls.get())

            // 4. Full download: fresh records/lookup + 410 re-lookup + ZERO cookies on CDN!
            val fullBytes = fs.openInput(img1Path).use { it.readBytes() }
            assertArrayEquals("FULL-ORIG-M1-FRESH".toByteArray(), fullBytes)
            assertEquals("Expected 2 lookup calls (initial stale 410 + fresh retry)", 2, lookupCalls.get())
            assertTrue("B7: ZERO cookies may ever be sent to Photos CDN server", cdnCookiesObserved.isEmpty())

            // 5. Sparse private record fail-soft: HTTP 500 on SharedSync lookup skips sparse record without failing album listing!
            sparseFailSoftMode = true
            fs.invalidate(allPhotosPath)
            val photosAfterSparseError = fs.list(allPhotosPath, includeHidden = true).map { it.name }
            assertTrue("Core photos still load when sparse lookup fails soft", "IMG_0001.HEIC" in photosAfterSparseError)
            assertFalse("Failed sparse record skipped cleanly", "FAMILY_SPARSE.JPG" in photosAfterSparseError)
        } finally {
            apiServer.stop(0)
            cdnServer.stop(0)
        }
    }

    @Test
    fun r3LargeAlbumBucketsNonTruncatingContinuationProbeAndPinnedLruEviction() = runBlocking {
        val apiServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val cdnServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        var countUnavailable = false
        val totalItems = 1050 // when countUnavailable=true, tests 1000 probe + More Items (1001+) with 50 remaining items!

        cdnServer.createContext("/") { ex ->
            val data = "PHOTO-DATA-${ex.requestURI.rawPath}".toByteArray()
            ex.sendResponseHeaders(200, data.size.toLong())
            ex.responseBody.use { it.write(data) }
        }

        apiServer.createContext("/") { ex ->
            val path = ex.requestURI.rawPath
            val body = ex.requestBody.readBytes().toString(Charsets.UTF_8)
            val cdnBase = "http://127.0.0.1:${cdnServer.address.port}"

            when {
                path.endsWith("/private/zones/list") -> {
                    respondJson(ex, 200, """{"zones":[{"zoneID":{"zoneName":"PrimarySync","ownerRecordName":"_me"}}]}""")
                }
                path.endsWith("/shared/zones/list") -> respondJson(ex, 200, """{"zones":[]}""")
                path.endsWith("/internal/records/query/batch") -> {
                    if (countUnavailable) {
                        respondJson(ex, 500, """{"error":"count unavailable"}""")
                    } else {
                        respondJson(ex, 200, """{"batch":[{"records":[{"fields":{"itemCount":{"value":2500}}}]}]}""")
                    }
                }
                path.endsWith("/records/query") -> {
                    val reqObj = MiniJson.parse(body) as JsonValue.Obj
                    val recType = reqObj.obj("query")?.str("recordType").orEmpty()
                    if (recType == "CPLAlbumByPositionLive") {
                        respondJson(ex, 200, """{"records":[]}""")
                        return@createContext
                    }
                    val startRank = reqObj.obj("query")?.arr("filterBy")?.items.orEmpty()
                        .mapNotNull { it as? JsonValue.Obj }
                        .firstOrNull { it.str("fieldName") == "startRank" }
                        ?.obj("fieldValue")?.int("value", 0) ?: 0
                    val limit = reqObj.int("resultsLimit", 200)
                    val maxTotal = if (countUnavailable) totalItems else 2500
                    val assetCount = ((maxTotal - startRank).coerceAtLeast(0)).coerceAtMost(minOf(limit / 2, 100))
                    val recs = ArrayList<JsonValue>(assetCount * 2)
                    for (i in 0 until assetCount) {
                        val idx = startRank + i
                        val mId = "M_$idx"
                        val aId = "A_$idx"
                        recs.add(makeMasterJson(mId, filenameValue = "IMG_%04d.JPG".format(idx), filenameType = "STRING", origUrl = "$cdnBase/$mId"))
                        recs.add(makeAssetJson(aId, masterRef = mId))
                    }
                    respondJson(ex, 200, MiniJson.stringify(MiniJson.obj("records" to JsonValue.Arr(recs))))
                }
                path.endsWith("/records/lookup") -> {
                    val reqObj = MiniJson.parse(body) as JsonValue.Obj
                    val recName = (reqObj.arr("records")?.items?.firstOrNull() as? JsonValue.Obj)?.str("recordName") ?: "M_0"
                    val rec = makeMasterJson(recName, filenameValue = "$recName.JPG", filenameType = "STRING", origUrl = "$cdnBase/$recName")
                    respondJson(ex, 200, MiniJson.stringify(MiniJson.obj("records" to JsonValue.Arr(listOf(rec)))))
                }
                else -> respondJson(ex, 404, "{}")
            }
        }

        apiServer.start()
        cdnServer.start()
        try {
            val apiBase = "http://127.0.0.1:${apiServer.address.port}"
            val policy = ICloudHostPolicy(
                allowInsecureLoopback = true,
                contentOnlyLoopbackAuthorities = setOf("127.0.0.1:${cdnServer.address.port}"),
            )
            val session = ICloudSessionClient(
                http = ICloudHttp(hostPolicy = policy),
                initialEndpoints = ICloudEndpoints(apiBase, "$apiBase/setup/ws/1", "$apiBase/auth", apiBase, ICLOUD_DOMAIN_GLOBAL),
            )
            session.restoreFromSecrets(
                ICloudSessionSecrets(
                    trustToken = "tt",
                    cookies = mapOf("X-APPLE-WEBAUTH-TOKEN" to "tok"),
                    dsid = "777",
                    webservicesJson = """{"ckdatabasews":{"url":"$apiBase/ck","status":"active","pcsRequired":false}}""",
                ),
            )

            // Test with maxCachedBuckets = 2 to verify B5 LRU + pin/unpin protection!
            val photosClient = ICloudPhotosClient(session, maxCachedBuckets = 2, parallelWorkers = 2)
            val zones = photosClient.discoverZones()
            val allPhotos = photosClient.listLibraryAlbums(zones.primaryZone!!).first { it.displayName == "All Photos" }

            // 1. Count = 2,500 -> 3 newest-first zero-RPC rank-range buckets!
            val topLevel = photosClient.listAlbumTopLevel(allPhotos)
            assertTrue(topLevel.photos.isEmpty())
            assertEquals(
                listOf("Items 2001\u20132500", "Items 1001\u20132000", "Items 1\u20131000"),
                topLevel.buckets.map { it.displayName },
            )
            assertEquals(2000, topLevel.buckets[0].startRank)
            assertEquals(500, topLevel.buckets[0].limit)
            assertEquals(1000, topLevel.buckets[1].startRank)
            assertEquals(0, topLevel.buckets[2].startRank)

            // Open bucket 0, pin it, then load bucket 1 and bucket 2 -> pinned bucket 0 MUST NOT be evicted!
            val b0Key = photosClient.bucketCacheKey(allPhotos, topLevel.buckets[0])
            val b1Key = photosClient.bucketCacheKey(allPhotos, topLevel.buckets[1])
            val b2Key = photosClient.bucketCacheKey(allPhotos, topLevel.buckets[2])
            val b0Listing = photosClient.listAlbumBucket(allPhotos, topLevel.buckets[0])
            assertEquals(500, b0Listing.photos.size)
            photosClient.pin(b0Key)

            photosClient.listAlbumBucket(allPhotos, topLevel.buckets[1])
            photosClient.listAlbumBucket(allPhotos, topLevel.buckets[2])
            assertTrue("B5: Pinned bucket 0 must remain cached under LRU eviction", b0Key in photosClient.cachedBucketKeys())
            assertFalse("Unpinned bucket 1 should be evicted when maxCachedBuckets=2", b1Key in photosClient.cachedBucketKeys())
            assertTrue(b2Key in photosClient.cachedBucketKeys())

            // Unpin bucket 0 -> now eligible for eviction
            photosClient.unpin(b0Key)
            photosClient.listAlbumBucket(allPhotos, topLevel.buckets[1])
            assertFalse("Unpinned bucket 0 should now evict under LRU", b0Key in photosClient.cachedBucketKeys())

            // 2. R3: Count unavailable + 1,050 items -> probes first 1,000 AND exposes "More Items (1001+)" (never silently truncates!)
            countUnavailable = true
            photosClient.invalidateAll()
            val allPhotosNoCount = allPhotos.copy(knownCount = null)
            val probePage = photosClient.listAlbumTopLevel(allPhotosNoCount)
            assertEquals(1000, probePage.photos.size)
            assertEquals(1, probePage.buckets.size)
            assertEquals("More Items (1001+)", probePage.buckets.first().displayName)
            assertTrue(probePage.buckets.first().isContinuationProbe)

            // Opening the continuation bucket fetches the remaining 50 items with no further continuation bucket!
            val tailPage = photosClient.listAlbumBucket(allPhotosNoCount, probePage.buckets.first())
            assertEquals(50, tailPage.photos.size)
            assertTrue("Tail page has only 50 items so no further continuation bucket", tailPage.buckets.isEmpty())
            assertEquals("IMG_1049.JPG", tailPage.photos.last().filename)
        } finally {
            apiServer.stop(0)
            cdnServer.stop(0)
        }
    }

    @Test
    fun sharedStreamsStrategy1Strategy2Fallback330AllowlistAndR6FailSoftRetryHint() = runBlocking {
        val primaryServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val redirectServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val cdnServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val cdnCookiesObserved = CopyOnWriteArrayList<String>()
        val albumViewBatchSizes = CopyOnWriteArrayList<Int>()
        val assetUrlBatchSizes = CopyOnWriteArrayList<Int>()

        // Mode: "strategy1_330" | "strategy2" | "untrusted_330" | "all_fail"
        var mode = "strategy1_330"

        cdnServer.createContext("/") { ex ->
            ex.requestHeaders.getFirst("Cookie")?.let { cdnCookiesObserved.add(it) }
            val bytes = "SHARED-PHOTO-BYTES".toByteArray()
            ex.sendResponseHeaders(200, bytes.size.toLong())
            ex.responseBody.use { it.write(bytes) }
        }

        fun handleSharedEndpoints(ex: HttpExchange, serverPort: Int) {
            val path = ex.requestURI.rawPath
            val body = ex.requestBody.readBytes().toString(Charsets.UTF_8)
            val cdnPort = cdnServer.address.port
            val selfBase = "http://127.0.0.1:$serverPort/shared"

            when {
                path.endsWith("/sharedstreams/webgetalbumslist") -> {
                    when (mode) {
                        "strategy1_330" -> {
                            respondJson(
                                ex,
                                200,
                                """{"albums":[{"albumguid":"g-1","albumctag":"c1","albumname":"Family Trip","albumlocation":"$selfBase"}]}""",
                            )
                        }
                        else -> respondJson(ex, 404, """{"error":"not supported"}""")
                    }
                }
                path.endsWith("/shared/webgetassets") -> {
                    if (mode != "strategy1_330") {
                        respondJson(ex, 404, """{"error":"webgetassets unsupported"}""")
                        return
                    }
                    respondJson(
                        ex,
                        200,
                        """
                        {
                          "photos": [
                            {
                              "photoGuid": "p-1",
                              "dateCreated": "2026-04-01T10:00:00Z",
                              "derivatives": {
                                "2048": {"checksum": "chk-full-1", "fileSize": 18, "width": 2048, "height": 1536},
                                "360": {"checksum": "chk-thumb-1", "fileSize": 5, "width": 360, "height": 270}
                              }
                            }
                          ]
                        }
                        """.trimIndent(),
                    )
                }
                path.endsWith("/sharedstreams/getchanges") -> {
                    if (mode == "all_fail") {
                        respondJson(ex, 500, """{"unexpectedShape":true}""")
                        return
                    }
                    // Emit 12 untitled albums to verify <=10 batching on webgetalbumview!
                    val albumsJson = (1..12).joinToString(",") { i ->
                        """{"albumguid":"g2-$i","albumctag":"ct-$i","albumlocation":"$selfBase"}"""
                    }
                    respondJson(ex, 200, """{"albums":[$albumsJson]}""")
                }
                path.endsWith("/sharedstreams/webgetalbumview") -> {
                    val guids = (MiniJson.parse(body) as JsonValue.Obj).arr("albumguids")?.items.orEmpty()
                        .mapNotNull { (it as? JsonValue.Str)?.value }
                    albumViewBatchSizes.add(guids.size)
                    val out = guids.joinToString(",") { g -> """{"albumguid":"$g","name":"Album $g"}""" }
                    respondJson(ex, 200, """{"albums":[$out]}""")
                }
                path.endsWith("/shared/webstream") -> {
                    // Emit 30 photos to verify <=25 batching on webasseturls!
                    val photos = (1..30).joinToString(",") { i ->
                        """{"photoGuid":"pg-$i","derivatives":{"1024":{"checksum":"chk-$i","fileSize":18,"width":1024,"height":768}}}"""
                    }
                    respondJson(ex, 200, """{"photos":[$photos]}""")
                }
                path.endsWith("/shared/webasseturls") -> {
                    val guids = (MiniJson.parse(body) as JsonValue.Obj).arr("photoGuids")?.items.orEmpty()
                        .mapNotNull { (it as? JsonValue.Str)?.value }
                    assetUrlBatchSizes.add(guids.size)
                    val itemsEntries = linkedMapOf<String, JsonValue>()
                    for (g in guids) {
                        if (g == "p-1") {
                            itemsEntries["chk-full-1"] = MiniJson.obj(
                                "url_location" to JsonValue.Str("cdn"),
                                "url_path" to JsonValue.Str("/img/sunset.jpg?v=1"),
                            )
                            itemsEntries["chk-thumb-1"] = MiniJson.obj(
                                "url_location" to JsonValue.Str("cdn"),
                                "url_path" to JsonValue.Str("/img/sunset_thumb.jpg"),
                            )
                        } else {
                            val idx = g.removePrefix("pg-")
                            itemsEntries["chk-$idx"] = MiniJson.obj(
                                "url_location" to JsonValue.Str("cdn"),
                                "url_path" to JsonValue.Str("/img/photo_$idx.jpg"),
                            )
                        }
                    }
                    val resp = MiniJson.obj(
                        "locations" to MiniJson.obj(
                            "cdn" to MiniJson.obj(
                                "scheme" to JsonValue.Str("http"),
                                "hosts" to JsonValue.Arr(listOf(JsonValue.Str("127.0.0.1:$cdnPort"))),
                            ),
                        ),
                        "items" to JsonValue.Obj(itemsEntries),
                    )
                    respondJson(ex, 200, MiniJson.stringify(resp))
                }
                else -> respondJson(ex, 404, "{}")
            }
        }

        primaryServer.createContext("/") { ex ->
            val path = ex.requestURI.rawPath
            if (path.endsWith("/private/zones/list") || path.endsWith("/shared/zones/list")) {
                respondJson(ex, 200, """{"zones":[]}""")
                return@createContext
            }
            if (mode == "strategy1_330" && path.endsWith("/webgetalbumslist")) {
                // HTTP 330 redirect to allowlisted redirectServer!
                respondJson(
                    ex,
                    330,
                    """{"X-Apple-MMe-Host":"127.0.0.1:${redirectServer.address.port}"}""",
                    headers = mapOf("X-Apple-MMe-Host" to "127.0.0.1:${redirectServer.address.port}"),
                )
                return@createContext
            }
            if (mode == "untrusted_330") {
                // HTTP 330 redirect to EVIL host -> MUST be rejected by ICloudHostPolicy!
                respondJson(
                    ex,
                    330,
                    """{"X-Apple-MMe-Host":"evil.attacker.com"}""",
                    headers = mapOf("X-Apple-MMe-Host" to "evil.attacker.com"),
                )
                return@createContext
            }
            handleSharedEndpoints(ex, primaryServer.address.port)
        }

        redirectServer.createContext("/") { ex ->
            handleSharedEndpoints(ex, redirectServer.address.port)
        }

        primaryServer.start()
        redirectServer.start()
        cdnServer.start()
        try {
            val primaryBase = "http://127.0.0.1:${primaryServer.address.port}"
            val policy = ICloudHostPolicy(
                allowInsecureLoopback = true,
                contentOnlyLoopbackAuthorities = setOf("127.0.0.1:${cdnServer.address.port}"),
            )
            val bookmark = ICloudServerBookmark(id = "ic-ss", name = "iCloud", appleId = "s@icloud.com", dsid = "888")
            val secrets = ICloudSessionSecrets(
                trustToken = "tt",
                cookies = mapOf("X-APPLE-WEBAUTH-TOKEN" to "ss_secret_cookie"),
                dsid = "888",
                webservicesJson = """
                    {
                      "ckdatabasews": {"url": "$primaryBase/ck", "status": "active", "pcsRequired": false},
                      "sharedstreams": {"url": "$primaryBase", "status": "active", "pcsRequired": false}
                    }
                """.trimIndent(),
            )
            val secretStore = InMemoryICloudSecretStore().apply { save(bookmark.id, secrets) }
            val ep = ICloudEndpoints(primaryBase, "$primaryBase/setup/ws/1", "$primaryBase/auth", primaryBase, ICLOUD_DOMAIN_GLOBAL)
            val fs = ICloudFileSystem(
                serverLookup = { if (it == bookmark.id) bookmark else null },
                secretStore = secretStore,
                httpFactory = { ICloudHttp(hostPolicy = policy) },
                endpointsFactory = { ep },
            )
            val sharedAlbumsPath = VfsPath.ICloud(bookmark.id, "/$ICLOUD_ROOT_PHOTOS/$ICLOUD_PHOTOS_SHARED_ALBUMS")

            // 1. Strategy 1 + valid HTTP 330 redirect + download with ZERO cookies on CDN!
            val s1Albums = fs.list(sharedAlbumsPath, includeHidden = true)
            assertEquals(listOf("Family Trip"), s1Albums.map { it.name })
            assertNull("No soft error notice when Shared Albums succeeded", fs.softNoticeFor(sharedAlbumsPath))

            val s1Items = fs.list(s1Albums.first().path, includeHidden = true)
            assertEquals(listOf("sunset.jpg"), s1Items.map { it.name })
            val data = fs.openInput(s1Items.first().path).use { it.readBytes() }
            assertArrayEquals("SHARED-PHOTO-BYTES".toByteArray(), data)
            assertTrue("B7: ZERO cookies may hit sharedstreams CDN", cdnCookiesObserved.isEmpty())

            // 2. Strategy 2 fallback (getchanges + webgetalbumview <= 10 + webstream + webasseturls <= 25)
            assetUrlBatchSizes.clear()
            mode = "strategy2"
            fs.invalidateServer(bookmark.id)
            val s2Albums = fs.list(sharedAlbumsPath, includeHidden = true)
            assertEquals(12, s2Albums.size)
            assertEquals("Album g2-1", s2Albums.first().name)
            assertEquals("webgetalbumview must batch <= 10", listOf(10, 2), albumViewBatchSizes)

            val s2Items = fs.list(s2Albums.first().path, includeHidden = true)
            assertEquals(30, s2Items.size)
            assertEquals("webasseturls must batch <= 25", listOf(25, 5), assetUrlBatchSizes)

            // 3. Untrusted 330 host -> rejected + fail-soft R6 notice!
            mode = "untrusted_330"
            fs.invalidateServer(bookmark.id)
            val untrustedAlbums = fs.list(sharedAlbumsPath, includeHidden = true)
            assertTrue("Untrusted 330 redirect must fail soft to empty list", untrustedAlbums.isEmpty())
            assertNotNull("R6: Must surface user-visible retry hint when Shared Albums fails soft", fs.softNoticeFor(sharedAlbumsPath))

            // 4. All strategies fail -> fail-soft R6 notice; subsequent retry success clears notice!
            mode = "all_fail"
            fs.invalidateServer(bookmark.id)
            assertTrue(fs.list(sharedAlbumsPath, includeHidden = true).isEmpty())
            assertNotNull("R6: Soft failure notice must be populated", fs.softNoticeFor(sharedAlbumsPath))

            mode = "strategy1_330"
            fs.invalidate(sharedAlbumsPath)
            assertEquals(1, fs.list(sharedAlbumsPath, includeHidden = true).size)
            assertNull("R6: Soft failure notice must clear once retry succeeds", fs.softNoticeFor(sharedAlbumsPath))
        } finally {
            primaryServer.stop(0)
            redirectServer.stop(0)
            cdnServer.stop(0)
        }
    }

    @Test
    fun sharedStreamsWebGetAssetsCloudKitRecordsPaginationSizesVideosTemplateUrlAndRefresh() = runBlocking {
        val apiServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val cdnServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val cdnCookiesObserved = CopyOnWriteArrayList<String>()
        val observedRanges = CopyOnWriteArrayList<Triple<String, String, Boolean>>()
        val observedQueries = CopyOnWriteArrayList<String>()
        val webAssetUrlsCalls = AtomicInteger(0)
        val webStreamCalls = AtomicInteger(0)
        val staleDownloadOnce = AtomicBoolean(true)
        val webGetAssetsTotalCalls = AtomicInteger(0)

        cdnServer.createContext("/") { ex ->
            ex.requestHeaders.getFirst("Cookie")?.let { cdnCookiesObserved.add(it) }
            val path = ex.requestURI.rawPath
            if (path.contains("stale-photo-0") && staleDownloadOnce.compareAndSet(true, false)) {
                ex.sendResponseHeaders(410, 0)
                ex.responseBody.close()
                return@createContext
            }
            val payload = when {
                path.contains("vid-mp4") -> "SHARED-MP4-VIDEO-BYTES".toByteArray()
                path.contains("vid-poster") -> "SHARED-VIDEO-POSTER-JPEG".toByteArray()
                path.contains("thumb-") -> "SHARED-THUMB-JPEG".toByteArray()
                path.contains("fresh-photo-0") -> "SHARED-FRESH-PHOTO-0".toByteArray()
                else -> "SHARED-PHOTO-BYTES-$path".toByteArray()
            }
            ex.sendResponseHeaders(200, payload.size.toLong())
            ex.responseBody.use { it.write(payload) }
        }

        val totalAssets = 125 // spans 2 pages: [0, 100) and [100, 200)
        apiServer.createContext("/") { ex ->
            val path = ex.requestURI.rawPath
            val query = ex.requestURI.rawQuery.orEmpty()
            val body = ex.requestBody.readBytes().toString(Charsets.UTF_8)
            val cdnBase = "http://127.0.0.1:${cdnServer.address.port}"
            val selfAlbumLoc = "http://127.0.0.1:${apiServer.address.port}/v2qTokenABC/sharedstreams/"

            when {
                path.endsWith("/private/zones/list") || path.endsWith("/shared/zones/list") -> {
                    respondJson(ex, 200, """{"zones":[]}""")
                }
                path.endsWith("/sharedstreams/webgetalbumslist") -> {
                    observedQueries.add(query)
                    respondJson(
                        ex,
                        200,
                        """
                        {
                          "rootctag": "rt-1",
                          "albums": [
                            {
                              "albumguid": "ALBUM-UUID-1",
                              "albumctag": "ctag-v1",
                              "albumlocation": "$selfAlbumLoc",
                              "ownerdsid": "888",
                              "sharingtype": "owned",
                              "attributes": {"name": "Family Real Album"}
                            },
                            {
                              "albumguid": "ALBUM-EMPTY",
                              "albumctag": "ctag-empty",
                              "albumlocation": "$selfAlbumLoc",
                              "ownerdsid": "888",
                              "sharingtype": "owned",
                              "attributes": {"name": "Empty Album"}
                            }
                          ]
                        }
                        """.trimIndent(),
                    )
                }
                path.endsWith("/v2qTokenABC/sharedstreams/webgetassets") -> {
                    observedQueries.add(query)
                    val callNum = webGetAssetsTotalCalls.incrementAndGet()
                    val reqObj = MiniJson.parse(body) as JsonValue.Obj
                    val albumGuid = reqObj.str("albumguid").orEmpty()
                    // Apple requires string offset & limit where limit is exclusive end index!
                    val offsetStr = reqObj.str("offset")
                    val limitStr = reqObj.str("limit")
                    if (offsetStr == null || limitStr == null) {
                        respondJson(ex, 400, """{"error":"offset and limit must be strings"}""")
                        return@createContext
                    }
                    val start = offsetStr.toInt()
                    val end = limitStr.toInt()
                    if (end < start) {
                        respondJson(ex, 500, """{"error":"limit < offset"}""")
                        return@createContext
                    }
                    observedRanges.add(Triple(offsetStr, limitStr, reqObj.str("albumctag") != null))

                    if (albumGuid == "ALBUM-EMPTY") {
                        respondJson(ex, 200, """{"records":[]}""")
                        return@createContext
                    }

                    val clampedEnd = minOf(end, totalAssets)
                    val records = ArrayList<JsonValue>()
                    // Emit CPLMaster records first (Apple's real response order), with cross-page master carry-over!
                    for (i in start until clampedEnd) {
                        val masterId = "M_$i"
                        if (i == 0) {
                            // Asset 0: resOriginalRes.size == 0 (real size in resOriginalFileSize!) + ${f} template URL!
                            val origUrl = if (callNum <= 2) {
                                "$cdnBase/B/stale-photo-0/\${f}?o=1"
                            } else {
                                "$cdnBase/B/fresh-photo-0/\${f}?o=2"
                            }
                            records.add(
                                MiniJson.obj(
                                    "recordName" to JsonValue.Str(masterId),
                                    "recordType" to JsonValue.Str("CPLMaster"),
                                    "fields" to MiniJson.obj(
                                        "filenameEnc" to MiniJson.obj("value" to JsonValue.Str(b64("IMG_0000.JPG"))),
                                        "originalCreationDate" to MiniJson.obj("value" to JsonValue.Num(1700000000000L)),
                                        "resOriginalFileType" to MiniJson.obj("value" to JsonValue.Str("public.jpeg")),
                                        "resOriginalFileSize" to MiniJson.obj("value" to JsonValue.Num(456789L)),
                                        "resOriginalRes" to MiniJson.obj(
                                            "value" to MiniJson.obj(
                                                "size" to JsonValue.Num(0),
                                                "fileChecksum" to JsonValue.Str("chk-0"),
                                                "downloadURL" to JsonValue.Str(origUrl),
                                            ),
                                        ),
                                        "resJPEGThumbRes" to MiniJson.obj(
                                            "value" to MiniJson.obj(
                                                "size" to JsonValue.Num(1234),
                                                "downloadURL" to JsonValue.Str("$cdnBase/B/thumb-0/\${f}?t=1"),
                                            ),
                                        ),
                                    ),
                                ),
                            )
                        } else if (i == 1) {
                            // Asset 1: Video with resVidMedRes + resVidMedFileSize + JPEG poster (no resOriginalRes!)
                            records.add(
                                MiniJson.obj(
                                    "recordName" to JsonValue.Str(masterId),
                                    "recordType" to JsonValue.Str("CPLMaster"),
                                    "fields" to MiniJson.obj(
                                        "filenameEnc" to MiniJson.obj("value" to JsonValue.Str(b64("CLIP_0001.MOV"))),
                                        "itemType" to MiniJson.obj("value" to JsonValue.Str("com.apple.quicktime-movie")),
                                        "originalCreationDate" to MiniJson.obj("value" to JsonValue.Num(1700000005000L)),
                                        "resVidMedFileSize" to MiniJson.obj("value" to JsonValue.Num(987654L)),
                                        "resVidMedRes" to MiniJson.obj(
                                            "value" to MiniJson.obj(
                                                "size" to JsonValue.Num(0),
                                                "downloadURL" to JsonValue.Str("$cdnBase/B/vid-mp4/\${f}?v=1"),
                                            ),
                                        ),
                                        "resJPEGThumbRes" to MiniJson.obj(
                                            "value" to MiniJson.obj(
                                                "size" to JsonValue.Num(2222),
                                                "downloadURL" to JsonValue.Str("$cdnBase/B/vid-poster/\${f}?p=1"),
                                            ),
                                        ),
                                    ),
                                ),
                            )
                        } else if (i != 100) {
                            records.add(
                                MiniJson.obj(
                                    "recordName" to JsonValue.Str(masterId),
                                    "recordType" to JsonValue.Str("CPLMaster"),
                                    "fields" to MiniJson.obj(
                                        "filenameEnc" to MiniJson.obj("value" to JsonValue.Str(b64("IMG_%04d.JPG".format(i)))),
                                        "resOriginalFileSize" to MiniJson.obj("value" to JsonValue.Num(1000L + i)),
                                        "resOriginalRes" to MiniJson.obj(
                                            "value" to MiniJson.obj(
                                                "size" to JsonValue.Num(0),
                                                "downloadURL" to JsonValue.Str("$cdnBase/B/photo-$i.jpg"),
                                            ),
                                        ),
                                    ),
                                ),
                            )
                        }
                    }
                    // Emit master M_100 at the end of page 0 to prove cross-page master carry-over into page 1!
                    if (start == 0 && end >= 100) {
                        records.add(
                            MiniJson.obj(
                                "recordName" to JsonValue.Str("M_100"),
                                "recordType" to JsonValue.Str("CPLMaster"),
                                "fields" to MiniJson.obj(
                                    "filenameEnc" to MiniJson.obj("value" to JsonValue.Str(b64("CARRIED_0100.JPG"))),
                                    "resOriginalFileSize" to MiniJson.obj("value" to JsonValue.Num(2048L)),
                                    "resOriginalRes" to MiniJson.obj(
                                        "value" to MiniJson.obj(
                                            "size" to JsonValue.Num(0),
                                            "downloadURL" to JsonValue.Str("$cdnBase/B/photo-100.jpg"),
                                        ),
                                    ),
                                ),
                            ),
                        )
                    }
                    // Emit CPLAsset records
                    for (i in start until clampedEnd) {
                        records.add(
                            MiniJson.obj(
                                "recordName" to JsonValue.Str("ASSET-$i"),
                                "recordType" to JsonValue.Str("CPLAsset"),
                                "fields" to MiniJson.obj(
                                    "masterRef" to MiniJson.obj("value" to MiniJson.obj("recordName" to JsonValue.Str("M_$i"))),
                                    "addedDate" to MiniJson.obj("value" to JsonValue.Num(1700000000000L + i * 1000L)),
                                ),
                            ),
                        )
                    }
                    respondJson(ex, 200, MiniJson.stringify(MiniJson.obj("records" to JsonValue.Arr(records))))
                }
                path.endsWith("/webstream") -> {
                    webStreamCalls.incrementAndGet()
                    respondJson(ex, 400, "")
                }
                path.endsWith("/webasseturls") -> {
                    webAssetUrlsCalls.incrementAndGet()
                    respondJson(ex, 400, "")
                }
                else -> respondJson(ex, 404, "{}")
            }
        }

        apiServer.start()
        cdnServer.start()
        try {
            val apiBase = "http://127.0.0.1:${apiServer.address.port}"
            val policy = ICloudHostPolicy(
                allowInsecureLoopback = true,
                contentOnlyLoopbackAuthorities = setOf("127.0.0.1:${cdnServer.address.port}"),
            )
            val bookmark = ICloudServerBookmark(id = "ic-ss-real", name = "iCloud", appleId = "r@icloud.com", dsid = "888")
            val secrets = ICloudSessionSecrets(
                trustToken = "tt",
                cookies = mapOf("X-APPLE-WEBAUTH-TOKEN" to "secret_cookie"),
                dsid = "888",
                frameId = "frame-test-1",
                webservicesJson = """
                    {
                      "ckdatabasews": {"url": "$apiBase/ck", "status": "active", "pcsRequired": false},
                      "sharedstreams": {"url": "$apiBase", "status": "active", "pcsRequired": false}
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

            val sharedAlbumsPath = VfsPath.ICloud(bookmark.id, "/$ICLOUD_ROOT_PHOTOS/$ICLOUD_PHOTOS_SHARED_ALBUMS")
            val albums = fs.list(sharedAlbumsPath, includeHidden = true)
            assertEquals(listOf("Family Real Album", "Empty Album"), albums.map { it.name })

            // Empty album succeeds cleanly with zero items and zero soft error
            val emptyItems = fs.list(albums[1].path, includeHidden = true)
            assertTrue(emptyItems.isEmpty())
            assertNull(fs.softNoticeFor(albums[1].path as VfsPath.ICloud))

            // Real 125-item album paginates with string exclusive [offset, limit): ("0","100") then ("100","200")
            val items = fs.list(albums[0].path, includeHidden = true)
            assertEquals(125, items.size)
            assertNull(fs.softNoticeFor(albums[0].path as VfsPath.ICloud))
            assertEquals(0, webStreamCalls.get())
            assertEquals(0, webAssetUrlsCalls.get())
            assertTrue("Query params must include dsid & clientId", observedQueries.all { it.contains("dsid=888") && it.contains("clientId=auth-frame-test-1") })
            assertTrue(
                "webgetassets must paginate exclusive range [0,100) then [100,200): $observedRanges",
                observedRanges.contains(Triple("0", "100", true)) && observedRanges.contains(Triple("100", "200", true)),
            )

            // Verify asset 0: Base64 filenameEnc, resOriginalFileSize fallback (not 0!), ${f} CDN thumb & 410 refresh via targeted webgetassets!
            val photo0 = items[0]
            assertEquals("IMG_0000.JPG", photo0.name)
            assertEquals(456789L, photo0.size)
            assertArrayEquals("SHARED-THUMB-JPEG".toByteArray(), fs.fetchThumbnailBytes(photo0.path as VfsPath.ICloud))
            val refreshedBytes = fs.openInput(photo0.path).use { it.readBytes() }
            assertArrayEquals("SHARED-FRESH-PHOTO-0".toByteArray(), refreshedBytes)
            assertEquals("410 refresh must use webgetassets, NEVER webasseturls", 0, webAssetUrlsCalls.get())

            // Verify asset 1 (video): resVidMedFileSize fallback, poster for thumb/preview, MP4 for stream/download!
            val video1 = items[1]
            assertEquals("CLIP_0001.MOV", video1.name)
            assertEquals(987654L, video1.size)
            assertArrayEquals("SHARED-VIDEO-POSTER-JPEG".toByteArray(), fs.fetchThumbnailBytes(video1.path as VfsPath.ICloud))
            assertArrayEquals("SHARED-VIDEO-POSTER-JPEG".toByteArray(), fs.fetchPreviewBytes(video1.path as VfsPath.ICloud))
            val streamUrl = fs.resolveStreamUrl(video1.path as VfsPath.ICloud)
            assertNotNull(streamUrl)
            assertTrue("Video stream URL must point to MP4 rendition: $streamUrl", streamUrl!!.contains("vid-mp4"))
            val vidBytes = fs.openInput(video1.path).use { it.readBytes() }
            assertArrayEquals("SHARED-MP4-VIDEO-BYTES".toByteArray(), vidBytes)

            // Verify cross-page carried master at index 100
            assertEquals("CARRIED_0100.JPG", items[100].name)
            assertEquals(2048L, items[100].size)

            assertTrue("ZERO cookies may ever hit CDN", cdnCookiesObserved.isEmpty())
        } finally {
            apiServer.stop(0)
            cdnServer.stop(0)
        }
    }

    @Test
    fun sharedStreamsGetChangesAdaptiveBatchHalvingAndWebGetAssetsItems() = runBlocking {
        val apiServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val cdnServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val observedBatchSizes = CopyOnWriteArrayList<Int>()

        cdnServer.createContext("/") { ex ->
            val bytes = "ADAPTIVE-PHOTO".toByteArray()
            ex.sendResponseHeaders(200, bytes.size.toLong())
            ex.responseBody.use { it.write(bytes) }
        }

        apiServer.createContext("/") { ex ->
            val path = ex.requestURI.rawPath
            val body = ex.requestBody.readBytes().toString(Charsets.UTF_8)
            val cdnBase = "http://127.0.0.1:${cdnServer.address.port}"
            val selfLoc = "http://127.0.0.1:${apiServer.address.port}/tok99/sharedstreams/"
            when {
                path.endsWith("/sharedstreams/webgetalbumslist") -> respondJson(ex, 404, "{}")
                path.endsWith("/sharedstreams/getchanges") -> {
                    val albums = (1..6).joinToString(",") { i ->
                        """{"albumguid":"g-$i","albumlocation":"$selfLoc"}"""
                    }
                    respondJson(ex, 200, """{"albums":[$albums]}""")
                }
                path.endsWith("/sharedstreams/webgetalbumview") -> {
                    val guids = (MiniJson.parse(body) as JsonValue.Obj).arr("albumguids")?.items.orEmpty()
                        .mapNotNull { (it as? JsonValue.Str)?.value }
                    observedBatchSizes.add(guids.size)
                    // Simulate Apple rejecting batches > 2 GUIDs to exercise adaptive halving!
                    if (guids.size > 2) {
                        respondJson(ex, 500, """{"error":"batch too large"}""")
                        return@createContext
                    }
                    val entries = guids.joinToString(",") { g ->
                        """{"albumguid":"$g","albumctag":"ct-$g","attributes":{"name":"Shared $g"}}"""
                    }
                    respondJson(ex, 200, """{"albums":[$entries]}""")
                }
                path.endsWith("/tok99/sharedstreams/webgetassets") -> {
                    respondJson(
                        ex,
                        200,
                        """
                        {
                          "records": [
                            {
                              "recordName": "M1",
                              "recordType": "CPLMaster",
                              "fields": {
                                "filenameEnc": {"type": "STRING", "value": "FROM_GETCHANGES.JPG"},
                                "resOriginalFileSize": {"value": 14},
                                "resOriginalRes": {"value": {"size": 0, "downloadURL": "$cdnBase/p1.jpg"}}
                              }
                            },
                            {
                              "recordName": "A1",
                              "recordType": "CPLAsset",
                              "fields": {
                                "masterRef": {"value": {"recordName": "M1"}}
                              }
                            }
                          ]
                        }
                        """.trimIndent(),
                    )
                }
                else -> respondJson(ex, 404, "{}")
            }
        }

        apiServer.start()
        cdnServer.start()
        try {
            val apiBase = "http://127.0.0.1:${apiServer.address.port}"
            val policy = ICloudHostPolicy(
                allowInsecureLoopback = true,
                contentOnlyLoopbackAuthorities = setOf("127.0.0.1:${cdnServer.address.port}"),
            )
            val bookmark = ICloudServerBookmark(id = "ic-ss-gc", name = "iCloud", appleId = "g@icloud.com", dsid = "888")
            val secrets = ICloudSessionSecrets(
                trustToken = "tt",
                cookies = mapOf("X-APPLE-WEBAUTH-TOKEN" to "tok"),
                dsid = "888",
                webservicesJson = """{"sharedstreams":{"url":"$apiBase","status":"active","pcsRequired":false}}""",
            )
            val fs = ICloudFileSystem(
                serverLookup = { if (it == bookmark.id) bookmark else null },
                secretStore = InMemoryICloudSecretStore().apply { save(bookmark.id, secrets) },
                httpFactory = { ICloudHttp(hostPolicy = policy) },
                endpointsFactory = { ICloudEndpoints(apiBase, "$apiBase/setup/ws/1", "$apiBase/auth", apiBase, ICLOUD_DOMAIN_GLOBAL) },
            )

            val root = VfsPath.ICloud(bookmark.id, "/$ICLOUD_ROOT_PHOTOS/$ICLOUD_PHOTOS_SHARED_ALBUMS")
            val albums = fs.list(root, includeHidden = true)
            assertEquals(6, albums.size)
            assertEquals("Shared g-1", albums.first().name)
            assertTrue("Expected adaptive batch halving from 6 -> 3 -> (1,2): $observedBatchSizes", observedBatchSizes.contains(6) && observedBatchSizes.contains(3))

            // Albums discovered via getchanges MUST still list items via webgetassets CloudKit records!
            val items = fs.list(albums.first().path, includeHidden = true)
            assertEquals(listOf("FROM_GETCHANGES.JPG"), items.map { it.name })
            assertArrayEquals("ADAPTIVE-PHOTO".toByteArray(), fs.openInput(items.first().path).use { it.readBytes() })
        } finally {
            apiServer.stop(0)
            cdnServer.stop(0)
        }
    }

    @Test
    fun sharedStreamsStaleCtagRetryDeletedFilterDuplicateRefreshAndVideoWithoutPoster() = runBlocking {
        val apiServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val cdnServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val ctagRejectedCount = AtomicInteger(0)
        val webGetAssetsWithoutCtagCount = AtomicInteger(0)

        cdnServer.createContext("/") { ex ->
            val path = ex.requestURI.rawPath
            val data = "BYTES-$path".toByteArray()
            ex.sendResponseHeaders(200, data.size.toLong())
            ex.responseBody.use { it.write(data) }
        }

        apiServer.createContext("/") { ex ->
            val path = ex.requestURI.rawPath
            val body = ex.requestBody.readBytes().toString(Charsets.UTF_8)
            val cdnBase = "http://127.0.0.1:${cdnServer.address.port}"
            val selfLoc = "http://127.0.0.1:${apiServer.address.port}/tokEdge/sharedstreams/"
            val wsLoc = "http://127.0.0.1:${apiServer.address.port}/tokWs/sharedstreams/"
            when {
                path.endsWith("/sharedstreams/webgetalbumslist") -> {
                    respondJson(
                        ex,
                        200,
                        """
                        {
                          "albums": [
                            {"albumguid":"g-edge","albumctag":"stale-ctag","albumlocation":"$selfLoc","attributes":{"name":"Edge Album"}},
                            {"albumguid":"g-ws-vid","albumctag":"","albumlocation":"$wsLoc","attributes":{"name":"Ws Video Album"}}
                          ]
                        }
                        """.trimIndent(),
                    )
                }
                path.endsWith("/tokEdge/sharedstreams/webgetassets") -> {
                    val reqObj = MiniJson.parse(body) as JsonValue.Obj
                    if (reqObj.str("albumctag") == "stale-ctag") {
                        ctagRejectedCount.incrementAndGet()
                        respondJson(ex, 400, """{"error":"stale albumctag"}""")
                        return@createContext
                    }
                    val call = webGetAssetsWithoutCtagCount.incrementAndGet()
                    val urlSuffix = if (call == 1) "v1" else "v2"
                    respondJson(
                        ex,
                        200,
                        """
                        {
                          "records": [
                            {"recordName":"M-A","recordType":"CPLMaster","fields":{"filenameEnc":{"type":"STRING","value":"DUP.JPG"},"resOriginalFileSize":{"value":10},"resOriginalRes":{"value":{"size":0,"downloadURL":"$cdnBase/dup-a-$urlSuffix.jpg"}}}},
                            {"recordName":"M-B","recordType":"CPLMaster","fields":{"filenameEnc":{"type":"STRING","value":"DUP.JPG"},"resOriginalFileSize":{"value":10},"resOriginalRes":{"value":{"size":0,"downloadURL":"$cdnBase/dup-b-$urlSuffix.jpg"}}}},
                            {"recordName":"M-DEL","recordType":"CPLMaster","fields":{"filenameEnc":{"type":"STRING","value":"DELETED.JPG"},"resOriginalFileSize":{"value":10},"resOriginalRes":{"value":{"size":0,"downloadURL":"$cdnBase/del.jpg"}}}},
                            {"recordName":"A-11111111","recordType":"CPLAsset","fields":{"masterRef":{"value":{"recordName":"M-A"}}}},
                            {"recordName":"A-22222222","recordType":"CPLAsset","fields":{"masterRef":{"value":{"recordName":"M-B"}}}},
                            {"recordName":"A-DEL","recordType":"CPLAsset","fields":{"masterRef":{"value":{"recordName":"M-DEL"}},"isDeleted":{"value":1}}}
                          ]
                        }
                        """.trimIndent(),
                    )
                }
                path.endsWith("/tokWs/sharedstreams/webgetassets") -> {
                    respondJson(ex, 404, """{"error":"force webstream fallback"}""")
                }
                path.endsWith("/tokWs/sharedstreams/webstream") -> {
                    respondJson(
                        ex,
                        200,
                        """
                        {
                          "photos": [
                            {
                              "photoGuid": "vid-no-poster",
                              "mediaAssetType": "video",
                              "derivatives": {
                                "720p": {"checksum": "chk-vid-720", "fileSize": 5000, "width": 1280, "height": 720},
                                "360p": {"checksum": "chk-vid-360", "fileSize": 1000, "width": 640, "height": 360}
                              }
                            }
                          ]
                        }
                        """.trimIndent(),
                    )
                }
                path.endsWith("/tokWs/sharedstreams/webasseturls") -> {
                    respondJson(
                        ex,
                        200,
                        """
                        {
                          "locations": {"cdn": {"scheme": "http", "hosts": ["127.0.0.1:${cdnServer.address.port}"]}},
                          "items": {
                            "chk-vid-720": {"url_location": "cdn", "url_path": "/vid/movie720.mp4"},
                            "chk-vid-360": {"url_location": "cdn", "url_path": "/vid/movie360.mp4"}
                          }
                        }
                        """.trimIndent(),
                    )
                }
                else -> respondJson(ex, 404, "{}")
            }
        }

        apiServer.start()
        cdnServer.start()
        try {
            var nowMs = 1_700_000_000_000L
            val clock = com.minifile.explorer.core.model.Clock { nowMs }
            val apiBase = "http://127.0.0.1:${apiServer.address.port}"
            val policy = ICloudHostPolicy(
                allowInsecureLoopback = true,
                contentOnlyLoopbackAuthorities = setOf("127.0.0.1:${cdnServer.address.port}"),
            )
            val bookmark = ICloudServerBookmark(id = "ic-ss-edge", name = "iCloud", appleId = "e@icloud.com", dsid = "888")
            val secrets = ICloudSessionSecrets(
                trustToken = "tt",
                cookies = mapOf("X-APPLE-WEBAUTH-TOKEN" to "tok"),
                dsid = "888",
                webservicesJson = """{"sharedstreams":{"url":"$apiBase","status":"active","pcsRequired":false}}""",
            )
            val fs = ICloudFileSystem(
                serverLookup = { if (it == bookmark.id) bookmark else null },
                secretStore = InMemoryICloudSecretStore().apply { save(bookmark.id, secrets) },
                httpFactory = { ICloudHttp(hostPolicy = policy) },
                endpointsFactory = { ICloudEndpoints(apiBase, "$apiBase/setup/ws/1", "$apiBase/auth", apiBase, ICLOUD_DOMAIN_GLOBAL) },
                clock = clock,
            )

            val root = VfsPath.ICloud(bookmark.id, "/$ICLOUD_ROOT_PHOTOS/$ICLOUD_PHOTOS_SHARED_ALBUMS")
            val albums = fs.list(root, includeHidden = true)

            // 1. Stale albumctag triggers 1 automatic retry without albumctag; isDeleted filtered; duplicate filenames disambiguated
            val edgeItems = fs.list(albums[0].path, includeHidden = true)
            assertEquals(1, ctagRejectedCount.get())
            assertEquals(listOf("DUP_A-111111.JPG", "DUP_A-222222.JPG"), edgeItems.map { it.name })

            // Advance clock past 150-min TTL -> proactive refresh via targeted webgetassets updates URL & preserves disambiguated filename!
            nowMs += 160L * 60_000L
            val freshUrl = fs.resolveStreamUrl(edgeItems[0].path as VfsPath.ICloud)
            assertNotNull(freshUrl)
            assertTrue("Expected refreshed v2 URL after TTL expiry: $freshUrl", freshUrl!!.contains("dup-a-v2.jpg"))
            // Cached list still resolves the same disambiguated path cleanly!
            val stillThere = fs.stat(edgeItems[0].path)
            assertEquals("DUP_A-111111.JPG", stillThere?.name)

            // 2. WEBSTREAM video without PosterFrame must return null for thumbnail & preview (never MP4 stream!)
            val wsItems = fs.list(albums[1].path, includeHidden = true)
            assertEquals(1, wsItems.size)
            val vidPath = wsItems.first().path as VfsPath.ICloud
            assertNull("Video without PosterFrame must not return MP4 as thumbnail", fs.fetchThumbnailBytes(vidPath))
            assertNull("Video without PosterFrame must not return MP4 as preview", fs.fetchPreviewBytes(vidPath))
            val vidStream = fs.resolveStreamUrl(vidPath)
            assertNotNull(vidStream)
            assertTrue(vidStream!!.contains("movie720.mp4"))
        } finally {
            apiServer.stop(0)
            cdnServer.stop(0)
        }
    }

    @Test
    fun editedPhotoDualRecordLookupPreviewFallbackAndVideoNeverFetchesVideoPayloads() = runBlocking {
        val apiServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val cdnServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val observedLookups = CopyOnWriteArrayList<List<String>>()
        val observedCdnPaths = CopyOnWriteArrayList<String>()
        val cdnCookiesObserved = CopyOnWriteArrayList<String>()

        cdnServer.createContext("/") { ex ->
            ex.requestHeaders.getFirst("Cookie")?.let { cdnCookiesObserved.add(it) }
            val path = ex.requestURI.rawPath
            observedCdnPaths.add(path)
            when (path) {
                "/expired/edited-thumb-403.jpg" -> {
                    ex.sendResponseHeaders(403, 0)
                    ex.responseBody.close()
                }
                "/expired/video-thumb-410.jpg",
                "/expired/video-preview-410.jpg",
                -> {
                    ex.sendResponseHeaders(410, 0)
                    ex.responseBody.close()
                }
                "/fresh/master-thumb-for-edited.jpg" -> {
                    val data = "FRESH-MASTER-THUMB-FOR-EDITED".toByteArray()
                    ex.sendResponseHeaders(200, data.size.toLong())
                    ex.responseBody.use { it.write(data) }
                }
                "/fresh/asset-med-for-normal.jpg" -> {
                    val data = "FRESH-ASSET-MED-THUMB".toByteArray()
                    ex.sendResponseHeaders(200, data.size.toLong())
                    ex.responseBody.use { it.write(data) }
                }
                "/preview/fallback-only.jpg" -> {
                    val data = "PREVIEW-FALLBACK-THUMB".toByteArray()
                    ex.sendResponseHeaders(200, data.size.toLong())
                    ex.responseBody.use { it.write(data) }
                }
                "/fresh/photo-orig-preview.heic" -> {
                    val data = "NON-VIDEO-PHOTO-ORIG-PREVIEW".toByteArray()
                    ex.sendResponseHeaders(200, data.size.toLong())
                    ex.responseBody.use { it.write(data) }
                }
                "/video/full-movie.mov",
                "/video/edited-movie.mov",
                "/video/live-compl.mov",
                -> {
                    val data = "MUST-NEVER-BE-FETCHED-AS-THUMB-OR-PREVIEW".toByteArray()
                    ex.sendResponseHeaders(200, data.size.toLong())
                    ex.responseBody.use { it.write(data) }
                }
                else -> {
                    ex.sendResponseHeaders(404, 0)
                    ex.responseBody.close()
                }
            }
        }

        apiServer.createContext("/") { ex ->
            val path = ex.requestURI.rawPath
            val body = ex.requestBody.readBytes().toString(Charsets.UTF_8)
            val cdnBase = "http://127.0.0.1:${cdnServer.address.port}"
            if (!path.endsWith("/records/lookup")) {
                respondJson(ex, 404, "{}")
                return@createContext
            }
            val reqObj = MiniJson.parse(body) as JsonValue.Obj
            val recNames = reqObj.arr("records")?.items.orEmpty()
                .mapNotNull { (it as? JsonValue.Obj)?.str("recordName") }
            observedLookups.add(recNames)

            when {
                "A_EDITED" in recNames -> {
                    // CPLAsset only has resJPEGFullRes; CPLMaster holds resJPEGThumbRes!
                    // Dual-record lookup must query [M_EDITED, A_EDITED] and pick resJPEGThumbRes
                    // across both returned records before falling down to resJPEGFullRes.
                    respondJson(
                        ex,
                        200,
                        """
                        {
                          "records": [
                            {
                              "recordName": "A_EDITED",
                              "recordType": "CPLAsset",
                              "fields": {
                                "resJPEGFullRes": {"value": {"size": 4096, "downloadURL": "$cdnBase/edited/full-should-not-win-over-thumb.jpg"}}
                              }
                            },
                            {
                              "recordName": "M_EDITED",
                              "recordType": "CPLMaster",
                              "fields": {
                                "resJPEGThumbRes": {"value": {"size": 128, "downloadURL": "$cdnBase/fresh/master-thumb-for-edited.jpg"}}
                              }
                            }
                          ]
                        }
                        """.trimIndent(),
                    )
                }
                "M_ASSET_MED" in recNames -> {
                    // Master has no JPEG renditions (only resOriginalRes); CPLAsset holds resJPEGMedRes!
                    respondJson(
                        ex,
                        200,
                        """
                        {
                          "records": [
                            {
                              "recordName": "M_ASSET_MED",
                              "recordType": "CPLMaster",
                              "fields": {
                                "resOriginalRes": {"value": {"size": 5000000, "downloadURL": "$cdnBase/orig/not-thumb.heic"}}
                              }
                            },
                            {
                              "recordName": "A_ASSET_MED",
                              "recordType": "CPLAsset",
                              "fields": {
                                "resJPEGMedRes": {"value": {"size": 512, "downloadURL": "$cdnBase/fresh/asset-med-for-normal.jpg"}}
                              }
                            }
                          ]
                        }
                        """.trimIndent(),
                    )
                }
                "M_VIDEO" in recNames -> {
                    // Video records contain ONLY video renditions (resOriginalRes, resVidFullRes, resOriginalVidComplRes)
                    // and zero JPEG renditions.
                    respondJson(
                        ex,
                        200,
                        """
                        {
                          "records": [
                            {
                              "recordName": "M_VIDEO",
                              "recordType": "CPLMaster",
                              "fields": {
                                "resOriginalRes": {"value": {"size": 45000000, "downloadURL": "$cdnBase/video/full-movie.mov"}},
                                "resOriginalVidComplRes": {"value": {"size": 3000000, "downloadURL": "$cdnBase/video/live-compl.mov"}}
                              }
                            },
                            {
                              "recordName": "A_VIDEO",
                              "recordType": "CPLAsset",
                              "fields": {
                                "resVidFullRes": {"value": {"size": 42000000, "downloadURL": "$cdnBase/video/edited-movie.mov"}}
                              }
                            }
                          ]
                        }
                        """.trimIndent(),
                    )
                }
                "M_PHOTO_ORIG_ONLY" in recNames -> {
                    // Non-video photo with no JPEG renditions — preview may still fall back to resOriginalRes.
                    respondJson(
                        ex,
                        200,
                        """
                        {
                          "records": [
                            {
                              "recordName": "M_PHOTO_ORIG_ONLY",
                              "recordType": "CPLMaster",
                              "fields": {
                                "resOriginalRes": {"value": {"size": 2048, "downloadURL": "$cdnBase/fresh/photo-orig-preview.heic"}}
                              }
                            }
                          ]
                        }
                        """.trimIndent(),
                    )
                }
                else -> respondJson(ex, 200, """{"records":[]}""")
            }
        }

        apiServer.start()
        cdnServer.start()
        try {
            val apiBase = "http://127.0.0.1:${apiServer.address.port}"
            val cdnBase = "http://127.0.0.1:${cdnServer.address.port}"
            val policy = ICloudHostPolicy(
                allowInsecureLoopback = true,
                contentOnlyLoopbackAuthorities = setOf("127.0.0.1:${cdnServer.address.port}"),
            )
            val session = ICloudSessionClient(
                http = ICloudHttp(hostPolicy = policy, baseBackoffMs = 1L, maxJitterMs = 0L),
                initialEndpoints = ICloudEndpoints(apiBase, "$apiBase/setup/ws/1", "$apiBase/auth", apiBase, ICLOUD_DOMAIN_GLOBAL),
            ).apply {
                restoreFromSecrets(
                    ICloudSessionSecrets(
                        trustToken = "tt",
                        cookies = mapOf("X-APPLE-WEBAUTH-TOKEN" to "FAKE-APPLE-TOKEN-123"),
                        dsid = "777",
                        webservicesJson = """{"ckdatabasews":{"url":"$apiBase/ck","status":"active","pcsRequired":false}}""",
                    ),
                )
            }
            val client = ICloudPhotosClient(session)
            val zone = ICloudPhotoZone("PrimarySync", "private")

            // 1. Edited photo (recordName=A_EDITED, masterRecordName=M_EDITED, assetRecordName=A_EDITED):
            //    Expired 403 thumb triggers dual-record lookup ["M_EDITED", "A_EDITED"] and finds
            //    resJPEGThumbRes on CPLMaster before resJPEGFullRes on CPLAsset.
            val editedPhoto = ICloudPhotoItem(
                recordName = "A_EDITED",
                assetRecordName = "A_EDITED",
                masterRecordName = "M_EDITED",
                filename = "IMG_0001-edited.jpg",
                size = 4096L,
                assetDateMs = 1L,
                addedDateMs = 1L,
                width = 1000,
                height = 1000,
                resourceKey = "resJPEGFullRes",
                zone = zone,
                thumbnailUrl = "$cdnBase/expired/edited-thumb-403.jpg",
                previewUrl = null,
                mimeType = "image/jpeg",
            )
            assertArrayEquals(
                "FRESH-MASTER-THUMB-FOR-EDITED".toByteArray(),
                client.fetchThumbnailBytes(editedPhoto),
            )
            assertEquals(listOf("M_EDITED", "A_EDITED"), observedLookups.first())

            // 2. Blank/whitespace thumbnailUrl falls back to previewUrl without extra records/lookup.
            val lookupsBeforePreviewFallback = observedLookups.size
            val previewOnlyPhoto = ICloudPhotoItem(
                recordName = "M_PREV",
                assetRecordName = "A_PREV",
                masterRecordName = "M_PREV",
                filename = "PREVIEW_ONLY.JPG",
                size = 1024L,
                assetDateMs = 1L,
                addedDateMs = 1L,
                width = 800,
                height = 600,
                resourceKey = "resOriginalRes",
                zone = zone,
                thumbnailUrl = "   ",
                previewUrl = "$cdnBase/preview/fallback-only.jpg",
                mimeType = "image/jpeg",
            )
            assertArrayEquals(
                "PREVIEW-FALLBACK-THUMB".toByteArray(),
                client.fetchThumbnailBytes(previewOnlyPhoto),
            )
            assertEquals(
                "thumbnailUrl-blank -> previewUrl fallback must not trigger records/lookup when previewUrl is valid",
                lookupsBeforePreviewFallback,
                observedLookups.size,
            )

            // 3. Missing both thumbnailUrl & previewUrl resolves CPLAsset resJPEGMedRes via dual-record lookup.
            val assetMedPhoto = ICloudPhotoItem(
                recordName = "M_ASSET_MED",
                assetRecordName = "A_ASSET_MED",
                masterRecordName = "M_ASSET_MED",
                filename = "ASSET_MED.HEIC",
                size = 5000000L,
                assetDateMs = 1L,
                addedDateMs = 1L,
                width = 4000,
                height = 3000,
                resourceKey = "resOriginalRes",
                zone = zone,
                thumbnailUrl = null,
                previewUrl = "",
                mimeType = "image/heic",
            )
            assertArrayEquals(
                "FRESH-ASSET-MED-THUMB".toByteArray(),
                client.fetchThumbnailBytes(assetMedPhoto),
            )
            assertTrue(observedLookups.any { it == listOf("M_ASSET_MED", "A_ASSET_MED") })

            // 4. Video items (primary MOV, Live Photo MOV companion, edited video) NEVER fetch
            //    resOriginalRes / resVidFullRes / resOriginalVidComplRes in fetchThumbnailBytes or fetchPreviewBytes!
            val primaryVideoExpired = ICloudPhotoItem(
                recordName = "M_VIDEO",
                assetRecordName = "A_VIDEO",
                masterRecordName = "M_VIDEO",
                filename = "MOVIE.MOV",
                size = 45_000_000L,
                assetDateMs = 1L,
                addedDateMs = 1L,
                width = 1920,
                height = 1080,
                resourceKey = "resOriginalRes",
                zone = zone,
                thumbnailUrl = "$cdnBase/expired/video-thumb-410.jpg",
                previewUrl = "$cdnBase/expired/video-preview-410.jpg",
                mimeType = "video/quicktime",
            )
            assertNull("Expired video thumbnail must return null without downloading video", client.fetchThumbnailBytes(primaryVideoExpired))
            assertNull("Expired video preview must return null without downloading video", client.fetchPreviewBytes(primaryVideoExpired))

            val videoNoUrls = primaryVideoExpired.copy(thumbnailUrl = null, previewUrl = null)
            assertNull("Missing-URL video thumbnail must return null without downloading video", client.fetchThumbnailBytes(videoNoUrls))
            assertNull("Missing-URL video preview must return null without downloading video", client.fetchPreviewBytes(videoNoUrls))

            val editedVideo = primaryVideoExpired.copy(
                recordName = "A_VIDEO",
                filename = "MOVIE-edited.mov",
                resourceKey = "resVidFullRes",
                thumbnailUrl = null,
                previewUrl = null,
            )
            assertNull("Edited video thumbnail must never fetch resVidFullRes", client.fetchThumbnailBytes(editedVideo))
            assertNull("Edited video preview must never fetch resVidFullRes", client.fetchPreviewBytes(editedVideo))

            val liveCompanion = primaryVideoExpired.copy(
                filename = "LIVE.MOV",
                resourceKey = "resOriginalVidComplRes",
                thumbnailUrl = null,
                previewUrl = null,
                mimeType = null,
            )
            assertNull("Live companion thumbnail must never fetch resOriginalVidComplRes", client.fetchThumbnailBytes(liveCompanion))
            assertNull("Live companion preview must never fetch resOriginalVidComplRes", client.fetchPreviewBytes(liveCompanion))

            assertTrue(
                "Video thumbnail/preview must NEVER hit video CDN paths: $observedCdnPaths",
                observedCdnPaths.none { it.startsWith("/video/") },
            )
            assertTrue("CDN requests must send zero cookies", cdnCookiesObserved.isEmpty())

            // 5. Non-video photo preview still works when previewUrl is blank and only resOriginalRes exists.
            val photoOrigOnly = ICloudPhotoItem(
                recordName = "M_PHOTO_ORIG_ONLY",
                assetRecordName = "A_PHOTO_ORIG_ONLY",
                masterRecordName = "M_PHOTO_ORIG_ONLY",
                filename = "STILL.HEIC",
                size = 2048L,
                assetDateMs = 1L,
                addedDateMs = 1L,
                width = 1200,
                height = 900,
                resourceKey = "resOriginalRes",
                zone = zone,
                thumbnailUrl = null,
                previewUrl = null,
                mimeType = "image/heic",
            )
            assertArrayEquals(
                "NON-VIDEO-PHOTO-ORIG-PREVIEW".toByteArray(),
                client.fetchPreviewBytes(photoOrigOnly),
            )
            // Thumbnail of that same photo (no JPEG renditions) must STILL refuse to download resOriginalRes!
            assertNull(
                "Photo thumbnail must NEVER download resOriginalRes when JPEG renditions are absent",
                client.fetchThumbnailBytes(photoOrigOnly),
            )
        } finally {
            apiServer.stop(0)
            cdnServer.stop(0)
        }
    }
}
