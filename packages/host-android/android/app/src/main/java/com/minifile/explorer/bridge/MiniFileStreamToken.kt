package com.minifile.explorer.bridge

import com.minifile.explorer.core.model.JsonValue
import com.minifile.explorer.core.model.MiniJson
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

enum class StreamTokenKind(val wireName: String) {
    THUMB("thumb"),
    IMAGE("image"),
    MEDIA("media"),
    TEXT("text"),
    ;

    companion object {
        fun fromWire(raw: String?): StreamTokenKind? =
            entries.firstOrNull { it.wireName.equals(raw, ignoreCase = true) }
    }
}

data class StreamTokenPayload(
    val kind: StreamTokenKind,
    val canonicalPath: String,
    val mtimeMs: Long,
)

/**
 * R2-3 stateless per-launch AES-256-GCM sealed opaque stream token codec.
 *
 * Wire format:
 *   `base64url_nopad(nonce[12] || ciphertext || gcmTag[16])`
 * where:
 *   - Key:       ephemeral 256-bit CSPRNG key in RAM (never persisted)
 *   - Nonce:     random 12-byte CSPRNG IV per minted token
 *   - Plaintext: UTF-8 JSON `{"k":"<kind>","p":"<canonicalPath>","m":<mtimeMs>}`
 *   - AAD:       UTF-8 bytes of route kind `k` (`"thumb" | "image" | "media" | "text"`)
 *
 * Plaintext paths NEVER appear in URLs, WebView logs, or diagnostics, and cross-route token
 * replay fails GCM AAD authentication immediately.
 */
class MiniFileStreamToken(
    private val key: SecretKey = generateEphemeralKey(),
    private val random: SecureRandom = SecureRandom(),
) {
    companion object {
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        private const val KEY_BYTES = 32
        private const val NONCE_BYTES = 12
        private const val TAG_BYTES = 16
        private const val TAG_BITS = TAG_BYTES * 8
        const val MIN_ENCODED_LENGTH = 38

        private val OPAQUE_PATTERN = Regex("^[A-Za-z0-9_-]{38,}$")

        fun generateEphemeralKey(random: SecureRandom = SecureRandom()): SecretKey {
            val raw = ByteArray(KEY_BYTES)
            random.nextBytes(raw)
            return SecretKeySpec(raw, "AES")
        }

        fun isValidWireFormat(token: String?): Boolean =
            token != null && OPAQUE_PATTERN.matches(token)
    }

    fun seal(kind: StreamTokenKind, canonicalPath: String, mtimeMs: Long = 0L): String {
        require(canonicalPath.isNotBlank()) { "canonicalPath cannot be blank" }
        val json = MiniJson.stringify(
            MiniJson.obj(
                "k" to JsonValue.Str(kind.wireName),
                "p" to JsonValue.Str(canonicalPath),
                "m" to JsonValue.Num(mtimeMs),
            ),
        )
        val plaintext = json.toByteArray(Charsets.UTF_8)
        val nonce = ByteArray(NONCE_BYTES)
        random.nextBytes(nonce)

        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(TAG_BITS, nonce))
        cipher.updateAAD(kind.wireName.toByteArray(Charsets.UTF_8))
        val sealed = cipher.doFinal(plaintext)

        val combined = ByteArray(NONCE_BYTES + sealed.size)
        System.arraycopy(nonce, 0, combined, 0, NONCE_BYTES)
        System.arraycopy(sealed, 0, combined, NONCE_BYTES, sealed.size)
        return Base64.getUrlEncoder().withoutPadding().encodeToString(combined)
    }

    fun open(token: String?, expectedKind: StreamTokenKind): StreamTokenPayload? {
        if (!isValidWireFormat(token)) return null
        val combined = try {
            Base64.getUrlDecoder().decode(token)
        } catch (_: IllegalArgumentException) {
            return null
        }
        if (combined.size < NONCE_BYTES + TAG_BYTES) return null

        val nonce = combined.copyOfRange(0, NONCE_BYTES)
        val ciphertext = combined.copyOfRange(NONCE_BYTES, combined.size)

        val plaintext = try {
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(TAG_BITS, nonce))
            cipher.updateAAD(expectedKind.wireName.toByteArray(Charsets.UTF_8))
            cipher.doFinal(ciphertext)
        } catch (_: Exception) {
            return null
        }

        val obj = try {
            MiniJson.parse(String(plaintext, Charsets.UTF_8)) as? JsonValue.Obj
        } catch (_: Exception) {
            return null
        } ?: return null

        val parsedKind = StreamTokenKind.fromWire(obj.str("k")) ?: return null
        if (parsedKind != expectedKind) return null
        val canonicalPath = obj.str("p")?.takeIf { it.isNotBlank() } ?: return null
        val mtimeMs = obj.long("m", 0L)
        return StreamTokenPayload(
            kind = parsedKind,
            canonicalPath = canonicalPath,
            mtimeMs = mtimeMs,
        )
    }
}
