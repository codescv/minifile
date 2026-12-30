package com.minifile.explorer.core.icloud

import com.minifile.explorer.core.diag.DiagnosticLogRedactor
import com.minifile.explorer.core.gallery.BrowseLens
import com.minifile.explorer.core.gallery.FolderLensOverride
import com.minifile.explorer.core.gallery.FolderModePreferences
import com.minifile.explorer.core.gallery.GalleryScopePolicy
import com.minifile.explorer.core.model.Clock
import com.minifile.explorer.core.model.InMemoryKeyValueStore
import com.minifile.explorer.core.model.JsonValue
import com.minifile.explorer.core.model.MiniJson
import com.minifile.explorer.core.vfs.PathUtils
import com.minifile.explorer.core.vfs.VfsPath
import com.minifile.explorer.data.DefaultICloudServersRepository
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.security.GeneralSecurityException
import java.util.Base64
import javax.crypto.AEADBadTagException
import javax.crypto.KeyGenerator

class ICloudSecretStoreAndRedactorTest {

    private fun generateAes256Key() = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()

    @Test
    fun aesGcmEnvelopeCodecRoundTripRandomIvAndTamperDetection() {
        val key = generateAes256Key()
        val secrets = ICloudSessionSecrets(
            trustToken = "tt-secret-9999",
            cookies = linkedMapOf(
                "X-APPLE-WEBAUTH-TOKEN" to "tok-value-abc",
                "X-APPLE-WEBAUTH-PCS-Documents" to "pcs-doc-val",
            ),
            sessionToken = "st-secret",
            scnt = "scnt-secret",
            sessionId = "sid-secret",
            authAttributes = "attr-secret",
            accountCountry = "USA",
            frameId = "frame-1234",
            webservicesJson = """{"drivews":{"url":"https://p01-drivews.icloud.com","status":"active","pcsRequired":false}}""",
            dsid = "12345678",
            resolvedDomain = ICLOUD_DOMAIN_GLOBAL,
        )
        val plaintext = MiniJson.stringify(secrets.toJson()).toByteArray(Charsets.UTF_8)

        val env1 = AesGcmEnvelopeCodec.encrypt(plaintext, key)
        val env2 = AesGcmEnvelopeCodec.encrypt(plaintext, key)
        assertTrue(env1.startsWith("v1:"))
        assertNotEquals("Each encryption must produce a fresh random IV", env1, env2)

        val dec = AesGcmEnvelopeCodec.decrypt(env1, key)
        assertArrayEquals(plaintext, dec)
        val parsed = ICloudSessionSecrets.fromJson(MiniJson.parse(String(dec, Charsets.UTF_8)) as JsonValue.Obj)
        assertEquals(secrets, parsed)

        // Tamper ciphertext byte -> AEADBadTagException
        val parts = env1.removePrefix("v1:").split(":")
        val ctBytes = Base64.getDecoder().decode(parts[1])
        ctBytes[ctBytes.lastIndex] = (ctBytes[ctBytes.lastIndex].toInt() xor 0xFF).toByte()
        val tampered = "v1:${parts[0]}:${Base64.getEncoder().encodeToString(ctBytes)}"
        try {
            AesGcmEnvelopeCodec.decrypt(tampered, key)
            fail("Expected AEADBadTagException on tampered ciphertext")
        } catch (_: AEADBadTagException) {
            // expected
        }

        // Wrong key -> AEADBadTagException
        try {
            AesGcmEnvelopeCodec.decrypt(env1, generateAes256Key())
            fail("Expected AEADBadTagException with wrong key")
        } catch (_: AEADBadTagException) {
            // expected
        }

        // Malformed envelopes
        for (bad in listOf("v2:abc:def", "v1:nocolon", "v1:!!bad!!:abc", "v1:${Base64.getEncoder().encodeToString(ByteArray(8))}:AAAA")) {
            try {
                AesGcmEnvelopeCodec.decrypt(bad, key)
                fail("Expected GeneralSecurityException on malformed envelope: $bad")
            } catch (_: GeneralSecurityException) {
                // expected
            }
        }
    }

    @Test
    fun bookmarkRepositoryPersistsZeroSecretsAndRoundTrips() = runBlocking {
        val store = InMemoryKeyValueStore()
        var now = 1_700_000_000_000L
        val clock = Clock { now }
        val repo = DefaultICloudServersRepository(store, clock)

        val added = repo.add(
            ICloudServerBookmark(
                id = "ic-1",
                name = "Alice iCloud",
                appleId = "alice@icloud.com",
                region = ICloudRegion.AUTO,
                resolvedDomain = ICLOUD_DOMAIN_CHINA,
                dsid = "998877",
            ),
        )
        assertEquals(1, repo.servers.value.size)
        assertTrue(added.isChinaMainland)
        assertEquals("icloud://alice@icloud.com", added.displayUrl)

        val rawJson = store.getString(DefaultICloudServersRepository.PREF_KEY, "").orEmpty()
        assertFalse(rawJson.contains("password", ignoreCase = true))
        assertFalse(rawJson.contains("trustToken", ignoreCase = true))
        assertFalse(rawJson.contains("cookie", ignoreCase = true))
        assertFalse(rawJson.contains("sessionToken", ignoreCase = true))

        // Reload from store
        val reloaded = DefaultICloudServersRepository(store, clock)
        assertEquals(listOf(added), reloaded.servers.value)

        // Update + remove
        reloaded.update(added.copy(name = "Renamed Cloud"))
        assertEquals("Renamed Cloud", reloaded.findById("ic-1")?.name)
        reloaded.remove("ic-1")
        assertNull(reloaded.findById("ic-1"))
    }

    @Test
    fun vfsPathSerializationParsingIsStrictDescendantAndGalleryPolicy() = runBlocking {
        val root = VfsPath.ICloud("ic-1", "/")
        assertEquals("icloud://ic-1/", root.serialize())
        assertEquals(root, VfsPath.parse("icloud://ic-1/"))
        assertEquals(root, VfsPath.parse("icloud://ic-1"))

        val nested = VfsPath.ICloud("ic-1", "/iCloud Drive/Work/Report.pdf")
        assertEquals("icloud://ic-1/iCloud Drive/Work/Report.pdf", nested.serialize())
        assertEquals(nested, VfsPath.parse(nested.serialize()))
        assertEquals("Report.pdf", nested.displayName)
        val fs = ICloudFileSystem(serverLookup = { null }, secretStore = InMemoryICloudSecretStore())
        assertNull(fs.parent(root))
        assertEquals(VfsPath.ICloud("ic-1", "/iCloud Drive/Work"), fs.parent(nested))
        assertEquals(VfsPath.ICloud("ic-1", "/iCloud Drive"), fs.parent(VfsPath.ICloud("ic-1", "/iCloud Drive/Work")))
        assertEquals(root, fs.parent(VfsPath.ICloud("ic-1", "/iCloud Drive")))

        assertTrue(PathUtils.isStrictDescendant(VfsPath.ICloud("ic-1", "/iCloud Drive/Work"), nested))
        assertFalse(PathUtils.isStrictDescendant(nested, nested))
        assertFalse(PathUtils.isStrictDescendant(VfsPath.ICloud("ic-2", "/iCloud Drive/Work"), nested))
        assertFalse(PathUtils.isStrictDescendant(VfsPath.ICloud("ic-1", "/iCloud Drive/Work"), VfsPath.ICloud("ic-1", "/iCloud Drive/Work2/a")))

        // GalleryScopePolicy: never auto-activates on iCloud Drive; honors manual override
        val icDriveDcim = VfsPath.ICloud("ic-1", "/iCloud Drive/DCIM")
        assertEquals(BrowseLens.FILES, GalleryScopePolicy.decide(icDriveDcim, mediaCountInSubtree = 50).lens)
        val overrides = FolderModePreferences().record(icDriveDcim, FolderLensOverride.GALLERY, nowMs = 1L)
        assertEquals(BrowseLens.GALLERY, GalleryScopePolicy.decide(icDriveDcim, overrides = overrides, mediaCountInSubtree = 50).lens)
    }

    @Test
    fun diagnosticLogRedactorScrubsAllAppleSecretsCookiesSrpProofsAndContentCdnUrlsIdempotently() {
        val sampleM1 = "jPnfiP5mnYhgoST17FXPEZHY8IFgQfSduJaktDZ+mkg="
        val sampleM2 = "YWMnK3lfo1Mz/M/nWiQbaTv2d+/oCkanVWYwQU/Hj9g="
        val sampleA = "EJZJt6gpqMBxqN/ChIsjUyCcwOckx8rECMJBTfDREvptAkzt6XOGbn0vOD=="
        val sampleB = "poL89C7lCHdFAu5uRB2d3qbWSCAlHzj1a2fuWiNwYtWHads/A28EUJRqKb=="
        val sampleSalt = "dGVzdF9zYWx0X3ZhbHVlIQ=="

        val inputs = listOf(
            // Headers & Apple session tokens
            "scnt: 1a2b3c4d5e6f7g8h9i0j",
            "X-Apple-ID-Session-Id: sess-xyz-123456",
            "X-Apple-Session-Token: tok-xyz-abcdef",
            "X-Apple-TwoSV-Trust-Token: trust-xyz-999999",
            "X-Apple-Auth-Attributes: attr-secret-val",
            // JSON auth & PCS fields
            """{"dsWebAuthToken":"dswat-12345","trustToken":"tt-9999","session_token":"st-1","session_id":"sid-2","wrapping_key":"wk-1","wrappingKey":"wk-2","receipt":"rcpt-abc","securityCode":{"code":"123456"}}""",
            """{"trustTokens":["tt-alpha-1111","tt-beta-2222"]}""",
            // SRP JSON fields (long values redacted, short non-SRP values preserved)
            """{"a":"$sampleA","b":"$sampleB","m1":"$sampleM1","m2":"$sampleM2","salt":"$sampleSalt","short":"ok"}""",
            // Apple named cookies & Cookie/Set-Cookie headers (including standalone quoted cookie & JSON Cookie key!)
            "Cookie: X-APPLE-WEBAUTH-TOKEN=\"v=2:t=SECRET\"; X-APPLE-WEBAUTH-PCS-Documents=PCS_SECRET; DES1234abcd=DES_VAL; acn01=ACN_VAL; aasp_foo=AASP_VAL; X_APPLE_WEB_KB-123=KB_VAL",
            "standalone X-APPLE-WEBAUTH-TOKEN=\"v=2:t=QUOTED_SECRET\" end",
            """{"Cookie":"X-APPLE-WEBAUTH-TOKEN=JSON_COOKIE_SECRET"}""",
            "Set-Cookie: X-APPLE-WEBAUTH-HSA-LOGIN=HSA_SECRET; Path=/; HttpOnly",
            // Signed CDN URLs (global & .cn)
            "GET https://cvws.icloud-content.com/B/AZ12345/IMG_0001.HEIC?o=secretSig&v=1&x=3&a=CAogSECRET_TOKEN failed",
            "GET https://p42-content.icloud-content.com.cn/B/CN99999/video.mov?signature=XYZ123&e=1700000000",
        )

        val sensitiveFragments = listOf(
            "1a2b3c4d5e6f7g8h9i0j",
            "sess-xyz-123456",
            "tok-xyz-abcdef",
            "trust-xyz-999999",
            "attr-secret-val",
            "dswat-12345",
            "tt-9999",
            "st-1",
            "sid-2",
            "wk-1",
            "wk-2",
            "rcpt-abc",
            "123456",
            "tt-alpha-1111",
            "tt-beta-2222",
            sampleA,
            sampleB,
            sampleM1,
            sampleM2,
            sampleSalt,
            "PCS_SECRET",
            "DES_VAL",
            "ACN_VAL",
            "AASP_VAL",
            "KB_VAL",
            "QUOTED_SECRET",
            "JSON_COOKIE_SECRET",
            "HSA_SECRET",
            "AZ12345",
            "IMG_0001.HEIC",
            "SECRET_TOKEN",
            "CN99999",
            "XYZ123",
        )

        for (raw in inputs) {
            val redacted = DiagnosticLogRedactor.redact(raw)
            // Idempotency invariant
            assertEquals("Redaction must be idempotent for: $raw", redacted, DiagnosticLogRedactor.redact(redacted))
            for (frag in sensitiveFragments) {
                if (raw.contains(frag)) {
                    assertFalse("Secret fragment '$frag' leaked in: $redacted", redacted.contains(frag))
                }
            }
        }

        // Verify exact CDN URL shape preserves host and scrubs full path + query
        assertEquals(
            "GET https://cvws.icloud-content.com/<redacted> failed",
            DiagnosticLogRedactor.redact("GET https://cvws.icloud-content.com/B/AZ12345/IMG_0001.HEIC?o=secretSig&a=CAogSECRET_TOKEN failed"),
        )
        assertEquals(
            "GET https://p42-content.icloud-content.com.cn/<redacted>",
            DiagnosticLogRedactor.redact("GET https://p42-content.icloud-content.com.cn/B/CN99999/video.mov?signature=XYZ123"),
        )

        // Verify short non-SRP "a":"1" / "b":"ok" are NOT falsely redacted
        val benignJson = """{"a":"1","b":"ok","name":"vacation"}"""
        assertEquals(benignJson, DiagnosticLogRedactor.redact(benignJson))
    }

    @Test
    fun hostPolicyEnforcesHttpsAppleSuffixesAndCookieScoping() {
        val policy = ICloudHostPolicy.DEFAULT

        // Allowed cookie-eligible hosts
        for (url in listOf(
            "https://idmsa.apple.com/appleauth/auth/signin/init",
            "https://idmsa.apple.com.cn/appleauth/auth/signin/init",
            "https://setup.icloud.com/setup/ws/1/accountLogin",
            "https://setup.icloud.com.cn/setup/ws/1/accountLogin",
            "https://p42-drivews.icloud.com/retrieveItemDetailsInFolders",
            "https://p42-ckdatabasews.icloud.com.cn/database/1/com.apple.photos.cloud/production/private/zones/list",
            "https://p01-sharedstreams.icloud.com/12345/sharedstreams/webgetalbumslist",
        )) {
            assertNotNull(policy.validate(url))
            assertTrue("Expected cookie-eligible: $url", policy.isCookieEligible(url))
        }

        // Allowed content CDN hosts — NEVER cookie-eligible!
        for (cdn in listOf(
            "https://cvws.icloud-content.com/B/abc/file.bin",
            "https://p12-content.icloud-content.com.cn/B/xyz/photo.heic",
        )) {
            val uri = policy.validate(cdn)
            assertFalse("CDN host must NEVER receive cookies: $cdn", policy.isCookieEligible(uri))
            assertTrue("Expected content CDN: $cdn", policy.isContentCdn(uri))
            try {
                policy.validateCookieEligibleHost(cdn)
                fail("Expected CDN host to fail validateCookieEligibleHost: $cdn")
            } catch (e: ICloudAuthException) {
                assertEquals(ICloudAuthErrorKind.UNTRUSTED_HOST, e.kind)
            }
        }

        // Rejected hosts: HTTP, suffix spoofing, evil domains, loopback when disabled
        for (bad in listOf(
            "http://setup.icloud.com/setup/ws/1/validate",
            "http://cvws.icloud-content.com/B/abc",
            "https://evil-icloud.com/setup/ws/1/validate",
            "https://icloud.com.evil.org/auth",
            "https://apple.com.attacker.cn/auth",
            "https://noticloud-content.com/B/abc",
            "http://127.0.0.1:8080/auth",
            "ftp://setup.icloud.com/file",
        )) {
            try {
                policy.validate(bad)
                fail("Expected UNTRUSTED_HOST for: $bad")
            } catch (e: ICloudAuthException) {
                assertEquals("Wrong kind for $bad", ICloudAuthErrorKind.UNTRUSTED_HOST, e.kind)
            }
        }
    }
}
