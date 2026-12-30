package com.minifile.explorer.data.gallery

import androidx.exifinterface.media.ExifInterface
import com.minifile.explorer.core.gdrive.HttpExchange
import com.minifile.explorer.core.gdrive.HttpServer
import com.minifile.explorer.core.icloud.ICLOUD_DOMAIN_GLOBAL
import com.minifile.explorer.core.icloud.ICLOUD_PHOTOS_PERSONAL
import com.minifile.explorer.core.icloud.ICLOUD_ROOT_PHOTOS
import com.minifile.explorer.core.icloud.ICloudEndpoints
import com.minifile.explorer.core.icloud.ICloudFileSystem
import com.minifile.explorer.core.icloud.ICloudHostPolicy
import com.minifile.explorer.core.icloud.ICloudHttp
import com.minifile.explorer.core.icloud.ICloudServerBookmark
import com.minifile.explorer.core.icloud.ICloudSessionSecrets
import com.minifile.explorer.core.icloud.InMemoryICloudSecretStore
import com.minifile.explorer.core.vfs.VfsPath
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.net.InetSocketAddress
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

class GalleryThumbnailCacheICloudTest {

    private fun respondJson(ex: HttpExchange, status: Int, body: String) {
        ex.responseHeaders.set("Content-Type", "application/json")
        val bytes = body.toByteArray(Charsets.UTF_8)
        ex.sendResponseHeaders(status, bytes.size.toLong())
        ex.responseBody.use { it.write(bytes) }
    }

    private fun buildPhotosEnv(
        photoCount: Int,
        cdnHandler: (HttpExchange) -> Unit,
        readTimeoutMs: Int = 15_000,
    ): Triple<HttpServer, HttpServer, Pair<ICloudFileSystem, List<VfsPath.ICloud>>> {
        val apiServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val cdnServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)

        cdnServer.createContext("/") { ex -> cdnHandler(ex) }

        apiServer.createContext("/") { ex ->
            val path = ex.requestURI.rawPath
            ex.requestBody.readBytes()
            val cdnBase = "http://127.0.0.1:${cdnServer.address.port}"
            when {
                path.endsWith("/private/zones/list") -> respondJson(
                    ex,
                    200,
                    """{"zones":[{"zoneID":{"zoneName":"PrimarySync","ownerRecordName":"_me","zoneType":"REGULAR_CUSTOM_ZONE"}}]}""",
                )
                path.endsWith("/shared/zones/list") -> respondJson(ex, 200, """{"zones":[]}""")
                path.endsWith("/internal/records/query/batch") -> respondJson(
                    ex,
                    200,
                    """{"batch":[{"records":[{"fields":{"itemCount":{"value":$photoCount}}}]}]}""",
                )
                path.endsWith("/records/query") -> {
                    val recs = (0 until photoCount).joinToString(",") { i ->
                        """{"recordName":"M$i","recordType":"CPLMaster","fields":{"filenameEnc":{"type":"STRING","value":"P$i.JPG"},"resOriginalRes":{"value":{"size":1024,"downloadURL":"$cdnBase/orig/$i"}},"resJPEGThumbRes":{"value":{"size":128,"downloadURL":"$cdnBase/thumb/$i"}}}},{"recordName":"A$i","recordType":"CPLAsset","fields":{"masterRef":{"value":{"recordName":"M$i"}}}}"""
                    }
                    respondJson(ex, 200, """{"records":[$recs]}""")
                }
                else -> respondJson(ex, 404, "{}")
            }
        }

        apiServer.start()
        cdnServer.start()

        val apiBase = "http://127.0.0.1:${apiServer.address.port}"
        val policy = ICloudHostPolicy(
            allowInsecureLoopback = true,
            contentOnlyLoopbackAuthorities = setOf("127.0.0.1:${cdnServer.address.port}"),
        )
        val bookmark = ICloudServerBookmark(
            id = "ic-thumb-test",
            name = "iCloud",
            appleId = "alice@example.com",
            dsid = "12345",
        )
        val secrets = ICloudSessionSecrets(
            trustToken = "FAKE-TRUST-TOKEN",
            cookies = mapOf("X-APPLE-WEBAUTH-TOKEN" to "FAKE-APPLE-TOKEN-123"),
            dsid = "12345",
            webservicesJson = """{"ckdatabasews":{"url":"$apiBase/ck","status":"active","pcsRequired":false}}""",
        )
        val fs = ICloudFileSystem(
            serverLookup = { if (it == bookmark.id) bookmark else null },
            secretStore = InMemoryICloudSecretStore().apply { save(bookmark.id, secrets) },
            httpFactory = {
                ICloudHttp(
                    hostPolicy = policy,
                    connectTimeoutMs = 5_000,
                    readTimeoutMs = readTimeoutMs,
                    baseBackoffMs = 1L,
                    maxJitterMs = 0L,
                )
            },
            endpointsFactory = {
                ICloudEndpoints(apiBase, "$apiBase/setup/ws/1", "$apiBase/auth", apiBase, ICLOUD_DOMAIN_GLOBAL)
            },
        )

        val allPhotos = VfsPath.ICloud(bookmark.id, "/$ICLOUD_ROOT_PHOTOS/$ICLOUD_PHOTOS_PERSONAL/All Photos")
        val paths = runBlocking { fs.list(allPhotos, includeHidden = true).map { it.path as VfsPath.ICloud } }
        return Triple(apiServer, cdnServer, fs to paths)
    }

    @Test
    fun cancelDuringSlowICloudFetchTriggersCooperativeDisconnectAndRethrowsCancellationException() = runBlocking {
        val slowStarted = CountDownLatch(1)
        val releaseSlow = CountDownLatch(1)

        val (apiServer, cdnServer, env) = buildPhotosEnv(
            photoCount = 2,
            readTimeoutMs = 15_000,
            cdnHandler = { ex ->
                when (ex.requestURI.rawPath) {
                    "/thumb/0" -> {
                        slowStarted.countDown()
                        // Hold connection open well beyond cancel to verify conn.disconnect() unblocks immediately.
                        releaseSlow.await(12, TimeUnit.SECONDS)
                        runCatching {
                            val data = "TOO-LATE".toByteArray()
                            ex.sendResponseHeaders(200, data.size.toLong())
                            ex.responseBody.use { it.write(data) }
                        }
                    }
                    else -> {
                        val data = "HEALTHY-THUMB-1".toByteArray()
                        ex.sendResponseHeaders(200, data.size.toLong())
                        ex.responseBody.use { it.write(data) }
                    }
                }
            },
        )
        val (fs, paths) = env
        try {
            val fetcher = ICloudThumbnailFetcher(
                fetchBytes = { p, px -> fs.fetchThumbnailBytes(p, px) },
                maxConcurrentFetches = GalleryThumbnailCache.ICLOUD_MAX_CONCURRENT_FETCHES,
            )

            val job = async(Dispatchers.Default) {
                fetcher.fetchAndDecode(paths[0], 256) { bytes -> bytes }
            }
            assertTrue("Expected loopback CDN request to start", slowStarted.await(5, TimeUnit.SECONDS))

            val cancelStartMs = System.nanoTime() / 1_000_000L
            job.cancel()
            try {
                job.await()
                fail("Expected CancellationException to be rethrown, not swallowed to null")
            } catch (_: CancellationException) {
                // Expected! MediaGridTile relies on CancellationException so it never sets loadFailed = true.
            }
            val elapsedMs = (System.nanoTime() / 1_000_000L) - cancelStartMs
            assertTrue(
                "Cooperative disconnect should unblock far faster than the 15s read timeout (took ${elapsedMs}ms)",
                elapsedMs < 3_000L,
            )

            // Semaphore permit must have been released so a subsequent fetch completes cleanly.
            val recovered = fetcher.fetchAndDecode(paths[1], 256) { bytes -> bytes }
            assertArrayEquals("HEALTHY-THUMB-1".toByteArray(), recovered)
        } finally {
            releaseSlow.countDown()
            apiServer.stop(0)
            cdnServer.stop(0)
        }
    }

    @Test
    fun semaphoreCapsConcurrentICloudFetchesAtFourAndCancelsQueuedWaitersWithoutNetworkHit() = runBlocking {
        val inFlight = AtomicInteger(0)
        val maxObserved = AtomicInteger(0)
        val totalRequests = AtomicInteger(0)
        val fourInFlight = CountDownLatch(1)
        val releaseFirstWave = CountDownLatch(1)

        val (apiServer, cdnServer, env) = buildPhotosEnv(
            photoCount = 12,
            cdnHandler = { ex ->
                val cur = inFlight.incrementAndGet()
                maxObserved.accumulateAndGet(cur, ::maxOf)
                totalRequests.incrementAndGet()
                if (cur >= GalleryThumbnailCache.ICLOUD_MAX_CONCURRENT_FETCHES) {
                    fourInFlight.countDown()
                }
                try {
                    releaseFirstWave.await(10, TimeUnit.SECONDS)
                    val data = "THUMB-${ex.requestURI.rawPath}".toByteArray()
                    ex.sendResponseHeaders(200, data.size.toLong())
                    ex.responseBody.use { it.write(data) }
                } finally {
                    inFlight.decrementAndGet()
                }
            },
        )
        val (fs, paths) = env
        try {
            assertEquals(12, paths.size)
            val fetcher = ICloudThumbnailFetcher(
                fetchBytes = { p, px -> fs.fetchThumbnailBytes(p, px) },
                maxConcurrentFetches = GalleryThumbnailCache.ICLOUD_MAX_CONCURRENT_FETCHES,
            )

            // Launch first wave of 4 + 4 queued active + 4 queued to be cancelled before permit acquisition.
            val firstWave = (0 until 4).map { idx ->
                async(Dispatchers.Default) { fetcher.fetch(paths[idx], 256) }
            }
            assertTrue("Expected 4 concurrent CDN fetches to reach the server", fourInFlight.await(5, TimeUnit.SECONDS))

            val secondWave = (4 until 8).map { idx ->
                async(Dispatchers.Default) { fetcher.fetch(paths[idx], 256) }
            }
            val cancelledWave = (8 until 12).map { idx ->
                async(Dispatchers.Default) { fetcher.fetch(paths[idx], 256) }
            }

            // Give queued coroutines time to suspend on the semaphore and prove none slip past the cap.
            delay(150)
            assertEquals(GalleryThumbnailCache.ICLOUD_MAX_CONCURRENT_FETCHES, inFlight.get())
            assertEquals(GalleryThumbnailCache.ICLOUD_MAX_CONCURRENT_FETCHES, maxObserved.get())
            assertEquals(4, totalRequests.get())

            // Cancel the 4 queued waiters before releasing the first wave -> must rethrow CancellationException
            // and NEVER touch the loopback CDN server.
            cancelledWave.forEach { it.cancel() }
            for (job in cancelledWave) {
                try {
                    job.await()
                    fail("Queued waiter cancellation must rethrow CancellationException")
                } catch (_: CancellationException) {
                    // expected
                }
            }

            releaseFirstWave.countDown()

            val results = (firstWave + secondWave).map { it.await() }
            assertEquals(8, results.size)
            for (r in results) {
                assertNotNull(r)
            }
            assertEquals(
                "Concurrency cap must never exceed Semaphore(4)",
                GalleryThumbnailCache.ICLOUD_MAX_CONCURRENT_FETCHES,
                maxObserved.get(),
            )
            assertEquals(
                "Cancelled queued waiters must never reach the CDN",
                8,
                totalRequests.get(),
            )
        } finally {
            releaseFirstWave.countDown()
            apiServer.stop(0)
            cdnServer.stop(0)
        }
    }

    @Test
    fun fetchAndDecodeSwallowsNonCancellationErrorsReleasesPermitAndRethrowsDecodeCancellation() = runBlocking {
        var calls = 0
        val fetcher = ICloudThumbnailFetcher(
            fetchBytes = { _, _ ->
                calls++
                if (calls == 1) throw IllegalStateException("transient error")
                "OK-BYTES".toByteArray()
            },
            maxConcurrentFetches = 1,
        )
        val path = VfsPath.ICloud("ic-1", "/$ICLOUD_ROOT_PHOTOS/$ICLOUD_PHOTOS_PERSONAL/All Photos/a.jpg")

        assertNull(fetcher.fetch(path, 256))
        assertArrayEquals("OK-BYTES".toByteArray(), fetcher.fetch(path, 256))

        try {
            fetcher.fetchAndDecode<ByteArray>(path, 256) {
                throw CancellationException("cancelled during decode")
            }
            fail("CancellationException in decode must be rethrown")
        } catch (_: CancellationException) {
            // expected
        }
    }

    @Test
    fun readExifOrientationParsesRotatedJpegAndFallsBackSafelyOnPureJvm() {
        // Minimal valid JPEG SOI + APP1 Exif header (big-endian TIFF, IFD0 tag 0x0112 Orientation = 6) + EOI.
        val jpegWithRotate90Exif = byteArrayOf(
            0xFF.toByte(), 0xD8.toByte(), // SOI
            0xFF.toByte(), 0xE1.toByte(), // APP1
            0x00, 0x22, // length = 34
            0x45, 0x78, 0x69, 0x66, 0x00, 0x00, // "Exif\0\0"
            0x4D, 0x4D, // "MM" big-endian
            0x00, 0x2A, // TIFF magic 42
            0x00, 0x00, 0x00, 0x08, // IFD0 offset = 8
            0x00, 0x01, // 1 entry
            0x01, 0x12, // tag 0x0112 (Orientation)
            0x00, 0x03, // type SHORT
            0x00, 0x00, 0x00, 0x01, // count = 1
            0x00, 0x06, 0x00, 0x00, // value = 6 (ORIENTATION_ROTATE_90)
            0x00, 0x00, 0x00, 0x00, // next IFD = 0
            0xFF.toByte(), 0xD9.toByte(), // EOI
        )

        assertEquals(
            ExifInterface.ORIENTATION_ROTATE_90,
            GalleryThumbnailCache.readExifOrientation(jpegWithRotate90Exif),
        )
        assertEquals(
            ExifInterface.ORIENTATION_NORMAL,
            GalleryThumbnailCache.readExifOrientation("not-a-jpeg".toByteArray()),
        )
        assertEquals(
            ExifInterface.ORIENTATION_NORMAL,
            GalleryThumbnailCache.readExifOrientation(ByteArray(0)),
        )
    }
}
