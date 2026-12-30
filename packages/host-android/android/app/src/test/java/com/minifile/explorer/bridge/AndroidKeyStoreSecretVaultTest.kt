package com.minifile.explorer.bridge

import com.minifile.explorer.core.model.Clock
import com.minifile.explorer.core.model.FtpServerBookmark
import com.minifile.explorer.core.model.GDriveAuthMode
import com.minifile.explorer.core.model.GDriveServerBookmark
import com.minifile.explorer.core.model.InMemoryKeyValueStore
import com.minifile.explorer.core.model.JsonValue
import com.minifile.explorer.core.model.MiniJson
import com.minifile.explorer.data.AesGcmSecretVault
import com.minifile.explorer.data.DefaultFtpServersRepository
import com.minifile.explorer.data.DefaultGDriveServersRepository
import com.minifile.explorer.data.SecretVault
import com.minifile.explorer.data.SecretVaultMigration
import com.minifile.explorer.data.SettingsRepository
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey

/**
 * Verifies [AesGcmSecretVault] AES-256-GCM encryption/tamper fail-closed behavior and
 * [SecretVaultMigration] idempotent v1.2.3 -> v2.0.0 migration with round-trip verification
 * before plaintext scrubbing.
 */
class AndroidKeyStoreSecretVaultTest {

    private fun generateTestKey(): SecretKey {
        val kg = KeyGenerator.getInstance("AES")
        kg.init(256)
        return kg.generateKey()
    }

    @Test
    fun aesGcmVaultRoundTripsAndFailsClosedOnTamper() {
        val backing = InMemoryKeyValueStore()
        val key = generateTestKey()
        val vault = AesGcmSecretVault(backingStore = backing, keyProvider = { key })

        assertTrue(vault.put("ftp:1:password", "p@ssw0rd!"))
        val rawEnvelope = backing.getString("sec_v1_ftp:1:password", null)
        assertTrue(rawEnvelope != null && !rawEnvelope.contains("p@ssw0rd!"))
        assertEquals("p@ssw0rd!", vault.get("ftp:1:password"))

        // Tamper stored envelope -> decrypt fails closed and removes corrupt entry
        backing.putString("sec_v1_ftp:1:password", rawEnvelope!!.dropLast(2) + "AA")
        assertNull(vault.get("ftp:1:password"))

        // Empty value removes entry
        assertTrue(vault.put("ftp:1:password", "abc"))
        assertEquals("abc", vault.get("ftp:1:password"))
        assertTrue(vault.put("ftp:1:password", ""))
        assertNull(vault.get("ftp:1:password"))
    }

    @Test
    fun migrationCopiesVerifiesAndScrubsPlaintextIdempotently() {
        val legacyPrefs = InMemoryKeyValueStore()
        val vaultBacking = InMemoryKeyValueStore()
        val key = generateTestKey()
        val vault = AesGcmSecretVault(backingStore = vaultBacking, keyProvider = { key })

        // Seed v1.2.3 plaintext secrets
        legacyPrefs.putString(SettingsRepository.KEY_FTP_PASSWORD, "local-ftp-pw")
        legacyPrefs.putString(SettingsRepository.KEY_GDRIVE_LAST_CLIENT_SECRET, "last-client-sec")
        val legacyFtp = FtpServerBookmark(
            id = "ftp-1",
            name = "NAS",
            host = "192.168.1.5",
            port = 21,
            anonymous = false,
            username = "admin",
            password = "nas-secret-password",
        )
        legacyPrefs.putString(
            DefaultFtpServersRepository.PREF_KEY,
            MiniJson.stringify(JsonValue.Arr(listOf(legacyFtp.toJson()))),
        )
        val legacyGd = GDriveServerBookmark(
            id = "gd-1",
            name = "Drive",
            email = "a@b.com",
            authMode = GDriveAuthMode.BROWSER_PKCE,
            accessToken = "test-access-token-1",
            refreshToken = "test-refresh-token-1",
            clientId = "cid-1",
            clientSecret = "gd-client-sec",
        )
        legacyPrefs.putString(
            DefaultGDriveServersRepository.PREF_KEY,
            MiniJson.stringify(JsonValue.Arr(listOf(legacyGd.toJson()))),
        )

        val res1 = SecretVaultMigration.migratePlaintextSecretsIfNeeded(legacyPrefs, vault)
        assertEquals(6, res1.migratedSecrets)
        assertTrue(res1.scrubbedPlaintext)
        assertFalse(res1.alreadyMigrated)

        // Plaintext copies are scrubbed from legacyPrefs
        assertEquals("", legacyPrefs.getString(SettingsRepository.KEY_FTP_PASSWORD, null))
        assertEquals("", legacyPrefs.getString(SettingsRepository.KEY_GDRIVE_LAST_CLIENT_SECRET, null))
        assertFalse(legacyPrefs.getString(DefaultFtpServersRepository.PREF_KEY, "").orEmpty().contains("nas-secret-password"))
        assertFalse(legacyPrefs.getString(DefaultGDriveServersRepository.PREF_KEY, "").orEmpty().contains("test-access-token-1"))
        assertFalse(legacyPrefs.getString(DefaultGDriveServersRepository.PREF_KEY, "").orEmpty().contains("test-refresh-token-1"))
        assertFalse(legacyPrefs.getString(DefaultGDriveServersRepository.PREF_KEY, "").orEmpty().contains("gd-client-sec"))

        // Repositories hydrate secrets seamlessly from vault
        val settingsRepo = SettingsRepository(legacyPrefs, secretVault = vault)
        assertEquals("local-ftp-pw", settingsRepo.settings.value.ftpPassword)
        assertEquals("last-client-sec", settingsRepo.settings.value.gdriveLastClientSecret)

        val ftpRepo = DefaultFtpServersRepository(legacyPrefs, Clock.SYSTEM, secretVault = vault)
        assertEquals("nas-secret-password", ftpRepo.findById("ftp-1")?.password)

        val gdRepo = DefaultGDriveServersRepository(legacyPrefs, Clock.SYSTEM, secretVault = vault)
        val hydratedGd = gdRepo.findById("gd-1")!!
        assertEquals("test-access-token-1", hydratedGd.accessToken)
        assertEquals("test-refresh-token-1", hydratedGd.refreshToken)
        assertEquals("gd-client-sec", hydratedGd.clientSecret)

        // Re-running migration is idempotent (0 secrets migrated)
        val res2 = SecretVaultMigration.migratePlaintextSecretsIfNeeded(legacyPrefs, vault)
        assertEquals(0, res2.migratedSecrets)
        assertFalse(res2.scrubbedPlaintext)
        assertTrue(res2.alreadyMigrated)
    }

    @Test
    fun migrationFailsClosedWithoutScrubbingWhenVaultFails() {
        val legacyPrefs = InMemoryKeyValueStore()
        legacyPrefs.putString(SettingsRepository.KEY_FTP_PASSWORD, "keep-me-safe")
        val brokenVault = object : SecretVault {
            override fun get(key: String): String? = null
            override fun put(key: String, value: String): Boolean = false
            override fun remove(key: String) {}
        }

        val res = SecretVaultMigration.migratePlaintextSecretsIfNeeded(legacyPrefs, brokenVault)
        assertEquals(0, res.migratedSecrets)
        assertFalse(res.scrubbedPlaintext)
        assertEquals("Plaintext must remain intact on vault failure", "keep-me-safe", legacyPrefs.getString(SettingsRepository.KEY_FTP_PASSWORD, null))
    }
}
