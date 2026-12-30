package com.minifile.explorer.data

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import com.minifile.explorer.core.icloud.AesGcmEnvelopeCodec
import com.minifile.explorer.core.model.JsonValue
import com.minifile.explorer.core.model.KeyValueStore
import com.minifile.explorer.core.model.MiniJson
import java.security.GeneralSecurityException
import java.security.KeyStore
import java.security.ProviderException
import java.security.UnrecoverableKeyException
import javax.crypto.AEADBadTagException
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey

/**
 * Encrypted key-value vault for local credentials (FTP server password, FTP bookmark passwords,
 * Google Drive OAuth tokens & client secrets). Fail-closed: never falls back to plaintext.
 */
interface SecretVault {
    fun get(key: String): String?
    fun put(key: String, value: String): Boolean
    fun remove(key: String)
}

/**
 * Pure-JVM AES-256-GCM encrypted vault reusing [AesGcmEnvelopeCodec].
 * Used in production by [AndroidKeyStoreSecretVault] and directly in JVM unit tests.
 */
open class AesGcmSecretVault(
    private val backingStore: KeyValueStore,
    private val keyProvider: () -> SecretKey,
    private val onPermanentKeyLoss: () -> Unit = {},
) : SecretVault {

    private val lock = Any()

    override fun get(key: String): String? = synchronized(lock) {
        if (key.isBlank()) return null
        val envelope = backingStore.getString(prefKey(key), null) ?: return null
        return try {
            val plaintext = AesGcmEnvelopeCodec.decrypt(envelope, keyProvider())
            String(plaintext, Charsets.UTF_8)
        } catch (_: AEADBadTagException) {
            backingStore.remove(prefKey(key))
            null
        } catch (_: UnrecoverableKeyException) {
            onPermanentKeyLoss()
            backingStore.remove(prefKey(key))
            null
        } catch (_: KeyPermanentlyInvalidatedException) {
            onPermanentKeyLoss()
            backingStore.remove(prefKey(key))
            null
        } catch (_: GeneralSecurityException) {
            // Transient keystore error: fail closed without deleting encrypted payload
            null
        } catch (_: ProviderException) {
            null
        } catch (_: Exception) {
            null
        }
    }

    override fun put(key: String, value: String): Boolean = synchronized(lock) {
        if (key.isBlank()) return false
        if (value.isEmpty()) {
            backingStore.remove(prefKey(key))
            return true
        }
        val bytes = value.toByteArray(Charsets.UTF_8)
        return try {
            val envelope = try {
                AesGcmEnvelopeCodec.encrypt(bytes, keyProvider())
            } catch (_: UnrecoverableKeyException) {
                onPermanentKeyLoss()
                AesGcmEnvelopeCodec.encrypt(bytes, keyProvider())
            } catch (_: KeyPermanentlyInvalidatedException) {
                onPermanentKeyLoss()
                AesGcmEnvelopeCodec.encrypt(bytes, keyProvider())
            }
            backingStore.putString(prefKey(key), envelope)
            true
        } catch (_: Exception) {
            false
        }
    }

    override fun remove(key: String): Unit = synchronized(lock) {
        if (key.isBlank()) return
        backingStore.remove(prefKey(key))
    }

    private fun prefKey(key: String): String = "sec_v1_$key"
}

/**
 * Production AndroidKeyStore AES-256-GCM implementation of [SecretVault].
 */
class AndroidKeyStoreSecretVault(
    context: Context,
) : AesGcmSecretVault(
    backingStore = SharedPrefsKeyValueStore(
        context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE),
    ),
    keyProvider = { getOrCreateAndroidKey() },
    onPermanentKeyLoss = { deleteBrokenKeyAlias() },
) {
    companion object {
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val KEY_ALIAS = "minifile_secret_vault_v1"
        private const val PREFS_NAME = "minifile_secret_vault"

        private fun deleteBrokenKeyAlias() {
            runCatching {
                val ks = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
                if (ks.containsAlias(KEY_ALIAS)) {
                    ks.deleteEntry(KEY_ALIAS)
                }
            }
        }

        private fun getOrCreateAndroidKey(): SecretKey {
            val ks = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
            val existing = ks.getKey(KEY_ALIAS, null) as? SecretKey
            if (existing != null) return existing

            val spec = KeyGenParameterSpec.Builder(
                KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .setRandomizedEncryptionRequired(true)
                .build()

            val keyGen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE)
            keyGen.init(spec)
            return keyGen.generateKey()
        }
    }
}

/**
 * Vault key constants and idempotent v1.2.3 -> v2.0.0 plaintext secret migration.
 *
 * Guarantees:
 * - Copies every plaintext secret from `SharedPreferences("minifile")` into [SecretVault].
 * - Verifies decrypt round-trip for EVERY migrated secret before scrubbing ANY plaintext.
 * - Fails closed on transient keystore errors (leaves legacy plaintext untouched so the user
 *   never loses credentials, and retries on next boot).
 */
object SecretVaultMigration {
    const val KEY_MIGRATED_FLAG = "secret_vault_migrated_v1"
    const val VAULT_FTP_PASSWORD = "settings:ftp_password"
    const val VAULT_GDRIVE_CLIENT_SECRET = "settings:gdrive_last_client_secret"

    fun ftpServerPasswordKey(serverId: String): String = "ftp:$serverId:password"
    fun gdriveAccessTokenKey(serverId: String): String = "gdrive:$serverId:accessToken"
    fun gdriveRefreshTokenKey(serverId: String): String = "gdrive:$serverId:refreshToken"
    fun gdriveClientSecretKey(serverId: String): String = "gdrive:$serverId:clientSecret"

    data class MigrationResult(
        val migratedSecrets: Int,
        val scrubbedPlaintext: Boolean,
        val alreadyMigrated: Boolean,
    )

    fun migratePlaintextSecretsIfNeeded(
        prefsStore: KeyValueStore,
        vault: SecretVault,
    ): MigrationResult {
        val alreadyFlag = prefsStore.getBoolean(KEY_MIGRATED_FLAG, false)

        val pendingWrites = LinkedHashMap<String, String>()
        var hasLegacyFtpPassword = false
        var hasLegacyGDriveClientSecret = false
        var scrubbedFtpJson: String? = null
        var scrubbedGDriveJson: String? = null

        val rawFtpPassword = prefsStore.getString(SettingsRepository.KEY_FTP_PASSWORD, null)
        if (!rawFtpPassword.isNullOrEmpty()) {
            hasLegacyFtpPassword = true
            pendingWrites[VAULT_FTP_PASSWORD] = rawFtpPassword
        }

        val rawGDriveSecret = prefsStore.getString(SettingsRepository.KEY_GDRIVE_LAST_CLIENT_SECRET, null)
        if (!rawGDriveSecret.isNullOrEmpty()) {
            hasLegacyGDriveClientSecret = true
            pendingWrites[VAULT_GDRIVE_CLIENT_SECRET] = rawGDriveSecret
        }

        val rawFtpServers = prefsStore.getString(DefaultFtpServersRepository.PREF_KEY, null)
        if (!rawFtpServers.isNullOrBlank()) {
            val arr = runCatching { MiniJson.parse(rawFtpServers) as? JsonValue.Arr }.getOrNull()
            if (arr != null) {
                var modified = false
                val cleanedItems = ArrayList<JsonValue>(arr.items.size)
                for (item in arr.items) {
                    val obj = item as? JsonValue.Obj
                    if (obj == null) {
                        cleanedItems.add(item)
                        continue
                    }
                    val id = obj.str("id").orEmpty()
                    val pw = obj.str("password").orEmpty()
                    if (id.isNotBlank() && pw.isNotEmpty()) {
                        pendingWrites[ftpServerPasswordKey(id)] = pw
                        val copy = LinkedHashMap(obj.entries)
                        copy["password"] = JsonValue.Str("")
                        cleanedItems.add(JsonValue.Obj(copy))
                        modified = true
                    } else {
                        cleanedItems.add(obj)
                    }
                }
                if (modified) {
                    scrubbedFtpJson = MiniJson.stringify(JsonValue.Arr(cleanedItems))
                }
            }
        }

        val rawGDriveServers = prefsStore.getString(DefaultGDriveServersRepository.PREF_KEY, null)
        if (!rawGDriveServers.isNullOrBlank()) {
            val arr = runCatching { MiniJson.parse(rawGDriveServers) as? JsonValue.Arr }.getOrNull()
            if (arr != null) {
                var modified = false
                val cleanedItems = ArrayList<JsonValue>(arr.items.size)
                for (item in arr.items) {
                    val obj = item as? JsonValue.Obj
                    if (obj == null) {
                        cleanedItems.add(item)
                        continue
                    }
                    val id = obj.str("id").orEmpty()
                    val acc = obj.str("accessToken").orEmpty()
                    val ref = obj.str("refreshToken").orEmpty()
                    val sec = obj.str("clientSecret").orEmpty()
                    if (id.isNotBlank() && (acc.isNotEmpty() || ref.isNotEmpty() || sec.isNotEmpty())) {
                        if (acc.isNotEmpty()) pendingWrites[gdriveAccessTokenKey(id)] = acc
                        if (ref.isNotEmpty()) pendingWrites[gdriveRefreshTokenKey(id)] = ref
                        if (sec.isNotEmpty()) pendingWrites[gdriveClientSecretKey(id)] = sec
                        val copy = LinkedHashMap(obj.entries)
                        copy["accessToken"] = JsonValue.Str("")
                        copy["refreshToken"] = JsonValue.Str("")
                        copy["clientSecret"] = JsonValue.Str("")
                        cleanedItems.add(JsonValue.Obj(copy))
                        modified = true
                    } else {
                        cleanedItems.add(obj)
                    }
                }
                if (modified) {
                    scrubbedGDriveJson = MiniJson.stringify(JsonValue.Arr(cleanedItems))
                }
            }
        }

        if (pendingWrites.isEmpty()) {
            if (!alreadyFlag) {
                prefsStore.putBoolean(KEY_MIGRATED_FLAG, true)
            }
            return MigrationResult(
                migratedSecrets = 0,
                scrubbedPlaintext = false,
                alreadyMigrated = alreadyFlag,
            )
        }

        // Phase 1: encrypt + round-trip verify EVERY secret before touching plaintext
        for ((k, plain) in pendingWrites) {
            if (!vault.put(k, plain)) {
                return MigrationResult(migratedSecrets = 0, scrubbedPlaintext = false, alreadyMigrated = false)
            }
            val roundTrip = vault.get(k)
            if (roundTrip != plain) {
                return MigrationResult(migratedSecrets = 0, scrubbedPlaintext = false, alreadyMigrated = false)
            }
        }

        // Phase 2: all vault writes verified -> scrub plaintext copies
        if (hasLegacyFtpPassword) {
            prefsStore.putString(SettingsRepository.KEY_FTP_PASSWORD, "")
        }
        if (hasLegacyGDriveClientSecret) {
            prefsStore.putString(SettingsRepository.KEY_GDRIVE_LAST_CLIENT_SECRET, "")
        }
        if (scrubbedFtpJson != null) {
            prefsStore.putString(DefaultFtpServersRepository.PREF_KEY, scrubbedFtpJson)
        }
        if (scrubbedGDriveJson != null) {
            prefsStore.putString(DefaultGDriveServersRepository.PREF_KEY, scrubbedGDriveJson)
        }
        prefsStore.putBoolean(KEY_MIGRATED_FLAG, true)

        return MigrationResult(
            migratedSecrets = pendingWrites.size,
            scrubbedPlaintext = true,
            alreadyMigrated = false,
        )
    }
}
