package com.minifile.explorer.bridge

import android.content.ContextWrapper
import com.minifile.explorer.core.model.OperationKind
import com.minifile.explorer.core.model.OperationProgress
import com.minifile.explorer.core.ops.ChecksumCalculator
import com.minifile.explorer.core.ops.ProgressSink
import com.minifile.explorer.core.vfs.LocalFileSystem
import com.minifile.explorer.core.vfs.VfsPath
import com.minifile.explorer.service.OperationRegistry
import com.minifile.explorer.service.OperationRunOutcome
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * Verifies [MiniFileFileAccessGuard] WebView, ServiceWorker, OTA confinement, canonical
 * symlink private-file & ancestor-directory jail, `scratchDir` confinement (P1-23),
 * [OperationRegistry] failed-retryable LRU retention (P1-20), and [ChecksumCalculator]
 * immediate cooperative cancellation (P1-27).
 */
class MiniFileFileAccessGuardTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    @Test
    fun blocksTraversalNativeBridgeAndCapacitorFilePathsInWebViewAndServiceWorker() {
        val otaDir = tempFolder.newFolder("vibe_ota_active")
        File(otaDir, "index.html").writeText("<html></html>")

        assertTrue(MiniFileFileAccessGuard.isAllowedWebViewLocalPath("/index.html", "/index.html", otaDir))
        assertTrue(MiniFileFileAccessGuard.isAllowedWebViewLocalPath("/assets/app.js", "/assets/app.js", otaDir))
        assertTrue(MiniFileFileAccessGuard.isAllowedServiceWorkerPath("/assets/app.js", "/assets/app.js", otaDir))

        // Path traversal & unsafe chars
        assertFalse(MiniFileFileAccessGuard.isAllowedWebViewLocalPath("/../secret", "/../secret", otaDir))
        assertFalse(MiniFileFileAccessGuard.isAllowedWebViewLocalPath("/%2e%2e/secret", "/../secret", otaDir))
        assertFalse(MiniFileFileAccessGuard.isAllowedWebViewLocalPath("/foo\\bar", "/foo\\bar", otaDir))
        assertFalse(MiniFileFileAccessGuard.isAllowedWebViewLocalPath("/foo%00bar", "/foo\u0000bar", otaDir))

        // native-bridge.js blocked case-insensitively
        assertFalse(MiniFileFileAccessGuard.isAllowedWebViewLocalPath("/native-bridge.js", "/native-bridge.js", otaDir))
        assertFalse(MiniFileFileAccessGuard.isAllowedWebViewLocalPath("/sub/NATIVE-BRIDGE.JS", "/sub/NATIVE-BRIDGE.JS", otaDir))
        assertFalse(MiniFileFileAccessGuard.isAllowedServiceWorkerPath("/native-bridge.js", "/native-bridge.js", otaDir))

        // /_capacitor_file_ and /_capacitor_content_ blocked unconditionally
        assertFalse(MiniFileFileAccessGuard.isAllowedWebViewLocalPath("/_capacitor_file_/etc/passwd", "/_capacitor_file_/etc/passwd", otaDir))
        assertFalse(MiniFileFileAccessGuard.isAllowedWebViewLocalPath("/_capacitor_content_/media/1", "/_capacitor_content_/media/1", otaDir))
        assertFalse(MiniFileFileAccessGuard.isAllowedServiceWorkerPath("/_capacitor_file_/a", "/_capacitor_file_/a", otaDir))

        // ServiceWorker MUST ALWAYS block /_minifile_stream_/
        assertTrue(MiniFileFileAccessGuard.isStreamRequestPath("/_minifile_stream_/media/abc", "/_minifile_stream_/media/abc"))
        assertFalse(MiniFileFileAccessGuard.isAllowedServiceWorkerPath("/_minifile_stream_/media/abc", "/_minifile_stream_/media/abc", otaDir))
        assertFalse(MiniFileFileAccessGuard.isAllowedServiceWorkerPath("/%5fminifile_stream_/media/abc", "/_minifile_stream_/media/abc", otaDir))

        // Symlink inside OTA bundle pointing outside MUST be blocked
        val outside = tempFolder.newFile("outside_secret.txt").apply { writeText("nope") }
        val evilLink = File(otaDir, "escape.txt")
        Files.createSymbolicLink(evilLink.toPath(), outside.toPath())
        assertFalse(MiniFileFileAccessGuard.isAllowedWebViewLocalPath("/escape.txt", "/escape.txt", otaDir))
    }

    @Test
    fun canonicalSymlinkJailBlocksPrivateAppDirectoriesAncestorsAndAllowsExternalMedia() {
        val dataParent = tempFolder.newFolder("data_user_0")
        val dataDir = File(dataParent, "com.minifile.explorer").apply { mkdirs() }
        val filesDir = File(dataDir, "files").apply { mkdirs() }
        val cacheDir = File(dataDir, "cache").apply { mkdirs() }
        val otaDir = File(filesDir, "vibe_ota").apply { mkdirs() }
        val sharedPrefsDir = File(dataDir, "shared_prefs").apply { mkdirs() }
        val updatesDir = File(cacheDir, "updates").apply { mkdirs() }
        val diagDir = File(filesDir, "diag").apply { mkdirs() }
        val externalMediaDir = tempFolder.newFolder("sdcard_dcim")

        val otaState = File(otaDir, "ota-state.json").apply { writeText("{}") }
        val prefsXml = File(sharedPrefsDir, "minifile.xml").apply { writeText("<map/>") }
        val pendingApk = File(updatesDir, "update.apk").apply { writeText("apk") }
        val diagLog = File(diagDir, "diag.log").apply { writeText("log") }
        val userPhoto = File(externalMediaDir, "photo.jpg").apply { writeText("jpg") }

        // Private subdirs & files blocked
        assertTrue(MiniFileFileAccessGuard.isBlockedPrivateLocalFile(otaState, dataDir, filesDir, cacheDir))
        assertTrue(MiniFileFileAccessGuard.isBlockedPrivateLocalFile(prefsXml, dataDir, filesDir, cacheDir))
        assertTrue(MiniFileFileAccessGuard.isBlockedPrivateLocalFile(pendingApk, dataDir, filesDir, cacheDir))
        assertTrue(MiniFileFileAccessGuard.isBlockedPrivateLocalFile(diagLog, dataDir, filesDir, cacheDir))

        // P1-23: App private roots & ANY ancestor containing private app data MUST be blocked
        assertTrue(MiniFileFileAccessGuard.isBlockedPrivateLocalFile(dataDir, dataDir, filesDir, cacheDir))
        assertTrue(MiniFileFileAccessGuard.isBlockedPrivateLocalFile(filesDir, dataDir, filesDir, cacheDir))
        assertTrue(MiniFileFileAccessGuard.isBlockedPrivateLocalFile(cacheDir, dataDir, filesDir, cacheDir))
        assertTrue(
            "Parent directory of appDataDir must be blocked from copy/move/zip/delete/send",
            MiniFileFileAccessGuard.isBlockedPrivateLocalFile(dataParent, dataDir, filesDir, cacheDir),
        )
        assertTrue(
            "Filesystem root / contains appDataDir and must be blocked when blockPrivateAncestors=true",
            MiniFileFileAccessGuard.isBlockedPrivateLocalFile(File("/"), dataDir, filesDir, cacheDir),
        )

        // Sibling external storage remains allowed
        assertFalse(MiniFileFileAccessGuard.isBlockedPrivateLocalFile(userPhoto, dataDir, filesDir, cacheDir))
        assertFalse(MiniFileFileAccessGuard.isBlockedPrivateLocalFile(externalMediaDir, dataDir, filesDir, cacheDir))

        // Symlink inside public DCIM pointing to shared_prefs/minifile.xml MUST be blocked!
        val symlinkToPrefs = File(externalMediaDir, "innocent.jpg")
        Files.createSymbolicLink(symlinkToPrefs.toPath(), prefsXml.toPath())
        assertTrue(
            "Symlink escaping into shared_prefs must be blocked",
            MiniFileFileAccessGuard.isBlockedPrivateLocalFile(symlinkToPrefs, dataDir, filesDir, cacheDir),
        )

        // Symlink pointing into vibe_ota MUST be blocked!
        val symlinkToOta = File(externalMediaDir, "ota_link.json")
        Files.createSymbolicLink(symlinkToOta.toPath(), otaState.toPath())
        assertTrue(
            "Symlink escaping into vibe_ota must be blocked",
            MiniFileFileAccessGuard.isBlockedPrivateLocalFile(symlinkToOta, dataDir, filesDir, cacheDir),
        )

        // Symlink pointing to appDataDir itself MUST be blocked!
        val symlinkToDataDir = File(externalMediaDir, "app_root_link")
        Files.createSymbolicLink(symlinkToDataDir.toPath(), dataDir.toPath())
        assertTrue(
            "Symlink pointing to appDataDir must be blocked",
            MiniFileFileAccessGuard.isBlockedPrivateLocalFile(symlinkToDataDir, dataDir, filesDir, cacheDir),
        )
    }

    @Test
    fun exportScratchConfinementAllowsOnlyStrictNonSymlinkChildren() {
        val dataDir = tempFolder.newFolder("app_data_scratch")
        val filesDir = File(dataDir, "files").apply { mkdirs() }
        val cacheDir = File(dataDir, "cache").apply { mkdirs() }
        val scratchRoot = File(cacheDir, MiniFileFileAccessGuard.EXPORT_SCRATCH_DIR_NAME).apply { mkdirs() }
        val sessionDir = File(scratchRoot, "export_12345").apply { mkdirs() }
        val stagedFile = File(sessionDir, "photo.jpg").apply { writeText("jpg") }
        val updatesDir = File(cacheDir, "updates").apply { mkdirs() }
        val externalDir = tempFolder.newFolder("user_dcim")

        // Staged file inside export_scratch allowed ONLY when allowExportScratch = true
        assertTrue(
            MiniFileFileAccessGuard.isBlockedPrivateLocalFile(
                stagedFile, dataDir, filesDir, cacheDir, allowExportScratch = false,
            ),
        )
        assertFalse(
            MiniFileFileAccessGuard.isBlockedPrivateLocalFile(
                stagedFile, dataDir, filesDir, cacheDir, allowExportScratch = true,
            ),
        )
        // export_scratch root itself & sibling cache dirs remain blocked even with allowExportScratch = true
        assertTrue(
            MiniFileFileAccessGuard.isBlockedPrivateLocalFile(
                scratchRoot, dataDir, filesDir, cacheDir, allowExportScratch = true,
            ),
        )
        assertTrue(
            MiniFileFileAccessGuard.isBlockedPrivateLocalFile(
                updatesDir, dataDir, filesDir, cacheDir, allowExportScratch = true,
            ),
        )

        // scratchDir cleanup confinement (P1-23)
        assertTrue(MiniFileFileAccessGuard.isAllowedScratchCleanupDir(sessionDir, cacheDir))
        assertFalse("Must not allow deleting export_scratch root", MiniFileFileAccessGuard.isAllowedScratchCleanupDir(scratchRoot, cacheDir))
        assertFalse("Must not allow deleting cacheDir", MiniFileFileAccessGuard.isAllowedScratchCleanupDir(cacheDir, cacheDir))
        assertFalse("Must not allow deleting filesDir", MiniFileFileAccessGuard.isAllowedScratchCleanupDir(filesDir, cacheDir))
        assertFalse("Must not allow deleting arbitrary user dir", MiniFileFileAccessGuard.isAllowedScratchCleanupDir(externalDir, cacheDir))
        assertFalse(
            "Must not allow .. escape out of export_scratch",
            MiniFileFileAccessGuard.isAllowedScratchCleanupDir(File(scratchRoot, "../updates"), cacheDir),
        )

        // Symlink inside export_scratch pointing to user DCIM MUST be rejected
        val evilScratchLink = File(scratchRoot, "symlink_dcim")
        Files.createSymbolicLink(evilScratchLink.toPath(), externalDir.toPath())
        assertFalse(
            "Symlink inside export_scratch must never pass cleanup confinement",
            MiniFileFileAccessGuard.isAllowedScratchCleanupDir(evilScratchLink, cacheDir),
        )
    }

    @Test
    fun operationRegistryRetainsFailedRetryableOpsInBoundedLruAndSupportsRetry() = runBlocking {
        val registry = OperationRegistry()
        val dummyContext = ContextWrapper(null)
        val attemptCount = AtomicInteger(0)

        fun launchOp(): String = registry.enqueue(
            context = dummyContext,
            kind = OperationKind.COPY,
            title = "Copy test",
            retryAction = { launchOp() },
        ) { _, _ ->
            if (attemptCount.incrementAndGet() == 1) {
                OperationRunOutcome(message = "Disk full", errorSummary = "Disk full")
            } else {
                OperationRunOutcome(message = "Copied ok")
            }
        }

        val done1 = async(start = CoroutineStart.UNDISPATCHED) {
            withTimeout(5_000) { registry.completions.first() }
        }
        val opId = launchOp()
        val ev1 = done1.await()
        assertEquals("Disk full", ev1.error)

        // P1-20: Failed retryable op MUST remain visible in recentFailedRetryable and canRetry() == true
        assertTrue(registry.canRetry(opId))
        assertTrue(registry.recentFailedRetryable.value.any { it.id == opId && it.errorSummary == "Disk full" })

        // Invoking retry() removes the stale failed entry and re-executes the operation
        val done2 = async(start = CoroutineStart.UNDISPATCHED) {
            withTimeout(5_000) { registry.completions.first() }
        }
        assertTrue(registry.retry(opId))
        val ev2 = done2.await()
        assertEquals(null, ev2.error)
        assertEquals(2, attemptCount.get())
        assertFalse(registry.recentFailedRetryable.value.any { it.id == opId })
    }

    @Test
    fun checksumCalculatorAbortsImmediatelyOnCooperativeCancel() = runBlocking {
        // Create a 16 MiB file so hashing takes multiple 256 KiB read iterations
        val bigFile = tempFolder.newFile("hash_cancel.bin")
        val chunk = ByteArray(256 * 1024) { 0x5A }
        bigFile.outputStream().use { out -> repeat(64) { out.write(chunk) } }

        val calc = ChecksumCalculator(LocalFileSystem())
        val cancelFlag = AtomicBoolean(false)
        val firstChunkRead = CountDownLatch(1)
        var maxBytesBeforeCancel = 0L

        val sink = object : ProgressSink {
            override fun onProgress(p: OperationProgress) {
                maxBytesBeforeCancel = p.processedBytes
                firstChunkRead.countDown()
            }

            override fun isCancelled(): Boolean = cancelFlag.get()
        }

        var aborted = false
        val job = launch(Dispatchers.IO) {
            try {
                calc.digest(VfsPath.Local(bigFile.absolutePath), "SHA-256", sink)
            } catch (_: IOException) {
                aborted = true
            } catch (_: CancellationException) {
                aborted = true
            }
        }
        @OptIn(kotlinx.coroutines.InternalCoroutinesApi::class)
        job.invokeOnCompletion(onCancelling = true) { cause ->
            if (cause != null) cancelFlag.set(true)
        }

        assertTrue("Checksum should read first chunk", firstChunkRead.await(5, TimeUnit.SECONDS))
        cancelFlag.set(true)
        job.cancel()
        withTimeout(5_000) { job.join() }

        assertTrue("Checksum must abort cooperatively on cancel", aborted)
        assertTrue(
            "Checksum should abort well before reading all 16 MiB (read $maxBytesBeforeCancel)",
            maxBytesBeforeCancel < bigFile.length(),
        )
    }
}
