package com.minifile.explorer.bridge

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.file.Files

/**
 * Verifies [MiniFileFileAccessGuard] WebView, ServiceWorker, OTA confinement, and canonical
 * symlink private-file jail invariants.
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
    fun canonicalSymlinkJailBlocksPrivateAppDirectoriesAndAllowsExternalMedia() {
        val dataDir = tempFolder.newFolder("app_data")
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

        assertTrue(MiniFileFileAccessGuard.isBlockedPrivateLocalFile(otaState, dataDir, filesDir, cacheDir))
        assertTrue(MiniFileFileAccessGuard.isBlockedPrivateLocalFile(prefsXml, dataDir, filesDir, cacheDir))
        assertTrue(MiniFileFileAccessGuard.isBlockedPrivateLocalFile(pendingApk, dataDir, filesDir, cacheDir))
        assertTrue(MiniFileFileAccessGuard.isBlockedPrivateLocalFile(diagLog, dataDir, filesDir, cacheDir))
        assertFalse(MiniFileFileAccessGuard.isBlockedPrivateLocalFile(userPhoto, dataDir, filesDir, cacheDir))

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
    }
}
