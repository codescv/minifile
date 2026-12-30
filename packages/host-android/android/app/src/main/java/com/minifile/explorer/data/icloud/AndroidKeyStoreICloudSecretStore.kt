package com.minifile.explorer.data.icloud

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import com.minifile.explorer.core.icloud.AesGcmEnvelopeCodec
import com.minifile.explorer.core.icloud.ICloudSecretStore
import com.minifile.explorer.core.icloud.ICloudSessionSecrets
import com.minifile.explorer.core.model.JsonValue
import com.minifile.explorer.core.model.MiniJson
import java.security.GeneralSecurityException
import java.security.KeyStore
import java.security.ProviderException
import java.security.UnrecoverableKeyException
import javax.crypto.AEADBadTagException
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey

/**
 * Fail-closed `AndroidKeyStore` AES-256-GCM implementation of [ICloudSecretStore] (spec §4.1, N6).
 *
 * - Zero external dependencies (Android SDK Keystore only, minSdk 26).
 * - Uses `setRandomizedEncryptionRequired(true)` and KeyStore-generated 12-byte IVs.
 * - Never falls back to plaintext storage.
 * - Deletes stored ciphertext ONLY on permanent key/tag invalidation (`AEADBadTagException`,
 *   `UnrecoverableKeyException`, `KeyPermanentlyInvalidatedException`). Transient keystore daemon
 *   failures return `null` without wiping the user's persisted session.
 */
class AndroidKeyStoreICloudSecretStore(
    context: Context,
) : ICloudSecretStore {

    companion object {
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val KEY_ALIAS = "minifile_icloud_vault_v1"
        private const val PREFS_NAME = "minifile_icloud_secrets"
        private const val KEY_PREFIX = "icloud_sec_"
    }

    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private val lock = Any()

    override fun load(serverId: String): ICloudSessionSecrets? = synchronized(lock) {
        if (serverId.isBlank()) return null
        val envelope = prefs.getString(prefKey(serverId), null) ?: return null
        return try {
            val key = getOrCreateKey()
            val plaintext = AesGcmEnvelopeCodec.decrypt(envelope, key)
            val parsed = MiniJson.parse(String(plaintext, Charsets.UTF_8)) as? JsonValue.Obj
            parsed?.let(ICloudSessionSecrets::fromJson)
        } catch (_: AEADBadTagException) {
            prefs.edit().remove(prefKey(serverId)).apply()
            null
        } catch (_: UnrecoverableKeyException) {
            deleteBrokenKeyAlias()
            prefs.edit().remove(prefKey(serverId)).apply()
            null
        } catch (_: KeyPermanentlyInvalidatedException) {
            deleteBrokenKeyAlias()
            prefs.edit().remove(prefKey(serverId)).apply()
            null
        } catch (_: GeneralSecurityException) {
            // Transient Keystore failure: fail closed WITHOUT deleting the encrypted blob (N6)
            null
        } catch (_: ProviderException) {
            null
        } catch (_: Exception) {
            null
        }
    }

    override fun save(serverId: String, secrets: ICloudSessionSecrets): Unit = synchronized(lock) {
        if (serverId.isBlank()) return
        val plaintext = MiniJson.stringify(secrets.toJson()).toByteArray(Charsets.UTF_8)
        val envelope = try {
            AesGcmEnvelopeCodec.encrypt(plaintext, getOrCreateKey())
        } catch (_: UnrecoverableKeyException) {
            deleteBrokenKeyAlias()
            AesGcmEnvelopeCodec.encrypt(plaintext, getOrCreateKey())
        } catch (_: KeyPermanentlyInvalidatedException) {
            deleteBrokenKeyAlias()
            AesGcmEnvelopeCodec.encrypt(plaintext, getOrCreateKey())
        }
        prefs.edit().putString(prefKey(serverId), envelope).apply()
    }

    override fun delete(serverId: String): Unit = synchronized(lock) {
        if (serverId.isBlank()) return
        prefs.edit().remove(prefKey(serverId)).apply()
    }

    private fun prefKey(serverId: String): String = "$KEY_PREFIX$serverId"

    private fun deleteBrokenKeyAlias() {
        runCatching {
            val ks = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
            if (ks.containsAlias(KEY_ALIAS)) {
                ks.deleteEntry(KEY_ALIAS)
            }
        }
    }

    private fun getOrCreateKey(): SecretKey {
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
