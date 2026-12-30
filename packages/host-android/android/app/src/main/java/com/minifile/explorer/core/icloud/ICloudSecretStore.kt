package com.minifile.explorer.core.icloud

import java.security.GeneralSecurityException
import java.util.Base64
import java.util.concurrent.ConcurrentHashMap
import javax.crypto.Cipher
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Abstract secret storage for iCloud session material (trustToken, cookies, webservices).
 * Pure JVM interface; production implementation uses AndroidKeyStore AES-256-GCM.
 */
interface ICloudSecretStore {
    fun load(serverId: String): ICloudSessionSecrets?
    fun save(serverId: String, secrets: ICloudSessionSecrets)
    fun delete(serverId: String)
}

class InMemoryICloudSecretStore : ICloudSecretStore {
    private val map = ConcurrentHashMap<String, ICloudSessionSecrets>()

    override fun load(serverId: String): ICloudSessionSecrets? = map[serverId]

    override fun save(serverId: String, secrets: ICloudSessionSecrets) {
        map[serverId] = secrets
    }

    override fun delete(serverId: String) {
        map.remove(serverId)
    }
}

/**
 * Pure-JVM AES-256-GCM envelope codec (`v1:<base64(12-byte iv)>:<base64(ciphertext+tag)>`).
 *
 * On encryption, initializes `Cipher.ENCRYPT_MODE` with NO caller-supplied IV so AndroidKeyStore's
 * `setRandomizedEncryptionRequired(true)` generates the 12-byte IV directly.
 */
object AesGcmEnvelopeCodec {
    private const val PREFIX = "v1:"
    private const val TRANSFORMATION = "AES/GCM/NoPadding"
    private const val GCM_TAG_BITS = 128
    private const val EXPECTED_IV_BYTES = 12

    fun encrypt(plaintext: ByteArray, key: SecretKey): String {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, key)
        val iv = cipher.iv
            ?: throw GeneralSecurityException("AES-GCM cipher did not produce an IV")
        val ciphertext = cipher.doFinal(plaintext)
        val enc = Base64.getEncoder()
        return "$PREFIX${enc.encodeToString(iv)}:${enc.encodeToString(ciphertext)}"
    }

    fun decrypt(envelope: String, key: SecretKey): ByteArray {
        if (!envelope.startsWith(PREFIX)) {
            throw GeneralSecurityException("Unsupported secret envelope format")
        }
        val rest = envelope.removePrefix(PREFIX)
        val sep = rest.indexOf(':')
        if (sep <= 0 || sep >= rest.length - 1) {
            throw GeneralSecurityException("Malformed secret envelope")
        }
        val dec = Base64.getDecoder()
        val iv = try {
            dec.decode(rest.substring(0, sep))
        } catch (e: IllegalArgumentException) {
            throw GeneralSecurityException("Invalid IV encoding", e)
        }
        if (iv.size != EXPECTED_IV_BYTES) {
            throw GeneralSecurityException("Unexpected AES-GCM IV length: ${iv.size}")
        }
        val ciphertext = try {
            dec.decode(rest.substring(sep + 1))
        } catch (e: IllegalArgumentException) {
            throw GeneralSecurityException("Invalid ciphertext encoding", e)
        }
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(GCM_TAG_BITS, iv))
        return cipher.doFinal(ciphertext)
    }
}
