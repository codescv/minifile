package com.minifile.explorer.bridge

import com.getcapacitor.PluginMethod
import com.minifile.explorer.ota.VibeOtaConfig
import com.minifile.explorer.ota.VibeOtaCrypto
import com.minifile.explorer.ota.VibeOtaHttp
import com.minifile.explorer.ota.VibeOtaManager
import com.minifile.explorer.ota.VibeOtaSemver
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.ByteArrayOutputStream
import java.io.File
import java.security.KeyPairGenerator
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.util.Base64
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/**
 * Verifies vendored `VibeOta*` crypto/semver/rollback behavior, public-key parity with
 * `packages/host-android/ota-config.json`, and the App Store policy invariant that
 * [MiniFileOtaPlugin] exposes ONLY passive methods (zero manual check method).
 */
class VibeOtaTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    @Test
    fun runtimeConfigMatchesOtaConfigJsonAndPluginIsStrictlyPassive() {
        var dir: File? = File(System.getProperty("user.dir") ?: ".").canonicalFile
        var otaConfigFile: File? = null
        while (dir != null) {
            val candidate = File(dir, "packages/host-android/ota-config.json")
            if (candidate.isFile) {
                otaConfigFile = candidate
                break
            }
            dir = dir.parentFile
        }
        assertNotNull("Could not locate packages/host-android/ota-config.json", otaConfigFile)
        val cfg = JSONObject(otaConfigFile!!.readText(Charsets.UTF_8))

        assertEquals(cfg.getString("appId"), MiniFileOtaRuntime.APP_ID)
        assertEquals(cfg.getInt("nativeBridgeVersion"), MiniFileOtaRuntime.NATIVE_BRIDGE_VERSION)
        assertEquals(cfg.getString("manifestUrl"), MiniFileOtaRuntime.MANIFEST_URL)
        assertEquals(cfg.getString("publicKeySpkiBase64"), MiniFileOtaRuntime.PUBLIC_KEY_SPKI_BASE64)

        // Verify public key parses as a real EC P-256 SPKI key
        val parsedKey = VibeOtaCrypto.parseSpkiPublicKey(MiniFileOtaRuntime.PUBLIC_KEY_SPKI_BASE64)
        assertEquals("EC", parsedKey.algorithm)

        // Structural passive-only guarantee: only the 4 contract methods are annotated @PluginMethod
        val exposedMethods = MiniFileOtaPlugin::class.java.declaredMethods
            .filter { it.isAnnotationPresent(PluginMethod::class.java) }
            .map { it.name }
            .toSet()
        assertEquals(
            setOf("getStatus", "confirmBootHealthy", "applyPendingUpdate", "resetToBundled"),
            exposedMethods,
        )
    }

    @Test
    fun semverAndEcdsaP256VerificationAndWatchdogRollbackWorkEndToEnd() {
        // Semver comparisons
        assertTrue(VibeOtaSemver.isValid("2.0.1"))
        assertTrue(VibeOtaSemver.isValid("2.0.1-rc.1"))
        assertFalse(VibeOtaSemver.isValid("ota-latest"))
        assertTrue(VibeOtaSemver.compare("2.0.1", "2.0.0") > 0)
        assertTrue(VibeOtaSemver.compare("2.0.1", "2.0.1-rc.1") > 0)

        // Generate an ephemeral EC P-256 keypair & sign a valid OTA bundle
        val kpg = KeyPairGenerator.getInstance("EC")
        kpg.initialize(ECGenParameterSpec("secp256r1"))
        val kp = kpg.generateKeyPair()
        val pubB64 = Base64.getEncoder().encodeToString(kp.public.encoded)

        val bundleZip = ByteArrayOutputStream().use { baos ->
            ZipOutputStream(baos).use { zos ->
                zos.putNextEntry(ZipEntry("index.html"))
                zos.write("<!doctype html><html><body>MiniFile 2.0.1</body></html>".toByteArray(Charsets.UTF_8))
                zos.closeEntry()
            }
            baos.toByteArray()
        }
        val tmpZip = tempFolder.newFile("bundle.zip").apply { writeBytes(bundleZip) }
        val sha256 = VibeOtaCrypto.sha256Hex(tmpZip)
        val bundleUrl = "https://github.com/codescv/minifile/releases/download/ota-latest/minifile-web-2.0.1.zip"
        val publishedAt = "2026-04-19T00:00:00Z"

        val payload = VibeOtaCrypto.canonicalSigningPayload(
            MiniFileOtaRuntime.APP_ID,
            "2.0.1",
            1,
            bundleUrl,
            sha256,
            bundleZip.size.toLong(),
            publishedAt,
        )
        val signer = Signature.getInstance("SHA256withECDSA")
        signer.initSign(kp.private)
        signer.update(payload)
        val sigB64 = Base64.getEncoder().encodeToString(signer.sign())

        assertTrue(VibeOtaCrypto.verifyP256Signature(pubB64, payload, sigB64))
        assertFalse(VibeOtaCrypto.verifyP256Signature(pubB64, payload + byteArrayOf(1), sigB64))

        val manifestText = JSONObject().apply {
            put("schema", 1)
            put("appId", MiniFileOtaRuntime.APP_ID)
            put("webVersion", "2.0.1")
            put("minNativeBridgeVersion", 1)
            put("bundleUrl", bundleUrl)
            put("sha256", sha256)
            put("sizeBytes", bundleZip.size)
            put("publishedAt", publishedAt)
            put("signature", sigB64)
        }.toString()

        val fakeHttp = object : VibeOtaHttp {
            override fun fetchText(url: String, config: VibeOtaConfig, maxBytes: Int): String = manifestText
            override fun downloadToFile(url: String, targetFile: File, config: VibeOtaConfig, maxBytes: Long): Long {
                targetFile.writeBytes(bundleZip)
                return bundleZip.size.toLong()
            }
        }

        val otaRoot = tempFolder.newFolder("vibe_ota")
        val config = VibeOtaConfig(
            MiniFileOtaRuntime.APP_ID,
            "2.0.0",
            1,
            MiniFileOtaRuntime.MANIFEST_URL,
            pubB64,
            MiniFileOtaRuntime.ALLOWED_BUNDLE_HOSTS,
            otaRoot,
        )
        val mgr = VibeOtaManager(config, fakeHttp) {}

        // First launch: bundled
        val d0 = mgr.prepareLaunch()
        assertFalse(d0.isOtaActive)
        assertEquals("2.0.0", d0.activeVersion)

        // Passive sync stages 2.0.1 as pending
        val sync = mgr.sync()
        assertEquals("staged", sync.status)
        assertEquals("2.0.1", mgr.getStatus().pendingVersion)

        // Next launch activates 2.0.1 needing confirmation
        val mgr2 = VibeOtaManager(config, fakeHttp) {}
        val d1 = mgr2.prepareLaunch()
        assertTrue(d1.isOtaActive)
        assertTrue(d1.needsConfirmation)
        assertEquals("2.0.1", d1.activeVersion)

        // Simulated watchdog failure rolls back to bundled 2.0.0
        val rb = mgr2.rollbackUnconfirmedLaunch("watchdog_timeout")
        assertTrue(rb.rolledBack)
        assertEquals("2.0.1", rb.failedVersion)
        assertEquals("2.0.0", rb.targetVersion)
        assertNull(rb.targetDirectory)
    }
}
