package com.minifile.explorer.core.icloud

import java.math.BigInteger
import java.nio.ByteBuffer
import java.nio.CharBuffer
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Arrays
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * RFC 5054 2048-bit SRP-6a with SHA-256, Apple `NoUserNameInX`, and direct HMAC-SHA256 PBKDF2
 * over raw 32-byte SHA-256 digests (`s2k`) or 64-byte ASCII hex (`s2k_fo`).
 *
 * Pure JVM (zero `android.*` / `androidx.*` / `dalvik.*` imports).
 */
object ICloudSrp {
    const val N_LEN_BYTES = 256
    private const val SRP_SECRET_LEN_BYTES = 32
    private const val DERIVED_KEY_LEN_BYTES = 32

    private const val N_HEX =
        "AC6BDB41324A9A9BF166DE5E1389582FAF72B6651987EE07FC3192943DB56050" +
            "A37329CBB4A099ED8193E0757767A13DD52312AB4B03310DCD7F48A9DA04FD50" +
            "E8083969EDB767B0CF6095179A163AB3661A05FBD5FAAAE82918A9962F0B93B8" +
            "55F97993EC975EEAA80D740ADBF4FF747359D041D5C33EA71D281E446B14773B" +
            "CA97B43A23FB801676BD207A436C6481F1D2B9078717461A5B9D32E688F87748" +
            "544523B524B0D57D5EA77A2775D2ECFA032CFBDBF52FB3786160279004E57AE6" +
            "AF874E7303CE53299CCC041C7BC308D82A5698F3A8D0C38271AE35F8E9DBFBB6" +
            "94B5C803D89F7AE435DE236D525F54759B65E372FCD68EF20FA7111F9E4AFF73"

    val N: BigInteger = BigInteger(N_HEX, 16)
    val G: BigInteger = BigInteger.valueOf(2L)

    val K_MULTIPLIER: BigInteger by lazy {
        val md = sha256Digest()
        md.update(padToN(N))
        md.update(padToN(G))
        BigInteger(1, md.digest())
    }

    val HXOR: ByteArray by lazy {
        val hg = sha256(padToN(G))
        val hn = sha256(padToN(N))
        ByteArray(hg.size) { i -> (hg[i].toInt() xor hn[i].toInt()).toByte() }
    }

    data class SrpProof(
        val sessionKeyK: ByteArray,
        val m1: ByteArray,
        val m2: ByteArray,
    ) {
        override fun equals(other: Any?): Boolean {
            if (this === other) return true
            if (other !is SrpProof) return false
            return sessionKeyK.contentEquals(other.sessionKeyK) &&
                m1.contentEquals(other.m1) &&
                m2.contentEquals(other.m2)
        }

        override fun hashCode(): Int {
            var result = sessionKeyK.contentHashCode()
            result = 31 * result + m1.contentHashCode()
            result = 31 * result + m2.contentHashCode()
            return result
        }
    }

    class Client private constructor(
        internal val a: BigInteger,
        val publicA: BigInteger,
    ) {
        val k: BigInteger = K_MULTIPLIER

        fun getABytes(): ByteArray = padToN(publicA)

        fun processChallenge(
            usernameBytes: ByteArray,
            derivedKey: ByteArray,
            salt: ByteArray,
            serverBBytes: ByteArray,
        ): SrpProof {
            val bigB = BigInteger(1, serverBBytes)
            if (bigB <= BigInteger.ZERO || bigB >= N) {
                throw IllegalArgumentException("srp: invalid server-supplied B, must be 1..N-1")
            }

            val x = calculateX(salt, derivedKey)
            val u = calculateU(publicA, bigB)
            if (u.signum() == 0) {
                throw IllegalArgumentException("srp: calculated u is zero, aborting")
            }

            val sBytes = calculateS(k = k, x = x, a = a, bigB = bigB, u = u)
            val keyK = sha256(sBytes)

            val aBytes = padToN(publicA)
            val bBytes = padToN(bigB)
            val m1 = calculateM1(usernameBytes, salt, aBytes, bBytes, keyK)
            val m2 = calculateM2(aBytes, m1, keyK)
            Arrays.fill(sBytes, 0.toByte())
            return SrpProof(sessionKeyK = keyK, m1 = m1, m2 = m2)
        }

        companion object {
            fun createRandom(secureRandom: SecureRandom = SecureRandom()): Client {
                val secret = ByteArray(SRP_SECRET_LEN_BYTES)
                var a: BigInteger
                do {
                    secureRandom.nextBytes(secret)
                    a = BigInteger(1, secret)
                } while (a.signum() == 0)
                Arrays.fill(secret, 0.toByte())
                return withSecret(a)
            }

            fun withSecret(secretA: BigInteger): Client {
                require(secretA.signum() > 0) { "srp: client secret a must be positive" }
                val publicA = G.modPow(secretA, N)
                return Client(a = secretA, publicA = publicA)
            }
        }
    }

    fun padToN(value: BigInteger): ByteArray {
        require(value.signum() >= 0) { "srp: padToN requires non-negative integer" }
        val raw = toUnsignedBigEndian(value)
        if (raw.size == N_LEN_BYTES) return raw
        if (raw.size > N_LEN_BYTES) {
            return raw.copyOfRange(raw.size - N_LEN_BYTES, raw.size)
        }
        val out = ByteArray(N_LEN_BYTES)
        System.arraycopy(raw, 0, out, N_LEN_BYTES - raw.size, raw.size)
        return out
    }

    fun toUnsignedBigEndian(value: BigInteger): ByteArray {
        val signed = value.toByteArray()
        return if (signed.size > 1 && signed[0] == 0.toByte()) {
            signed.copyOfRange(1, signed.size)
        } else {
            signed
        }
    }

    fun derivePassword(
        password: String,
        salt: ByteArray,
        iterations: Int,
        protocol: String,
    ): ByteArray {
        val chars = password.toCharArray()
        return try {
            derivePassword(chars, salt, iterations, protocol)
        } finally {
            Arrays.fill(chars, '\u0000')
        }
    }

    /**
     * Derives the 32-byte Apple SRP password key using direct RFC 2898 PBKDF2-HMAC-SHA256 over raw
     * bytes (never via `PBEKeySpec(CharArray)` which UTF-8-corrupts high bytes in `s2k`).
     */
    fun derivePassword(
        password: CharArray,
        salt: ByteArray,
        iterations: Int,
        protocol: String,
    ): ByteArray {
        require(iterations > 0) { "srp: iteration count must be positive: $iterations" }
        val utf8Bytes = encodeUtf8(password)
        val passHash = sha256(utf8Bytes)
        Arrays.fill(utf8Bytes, 0.toByte())
        val passInput: ByteArray = when (protocol) {
            "s2k" -> passHash.copyOf()
            "s2k_fo" -> toLowerHex(passHash).toByteArray(Charsets.US_ASCII)
            else -> {
                Arrays.fill(passHash, 0.toByte())
                throw IllegalArgumentException("unsupported SRP protocol: \"$protocol\"")
            }
        }
        Arrays.fill(passHash, 0.toByte())
        return try {
            pbkdf2HmacSha256(
                passwordBytes = passInput,
                salt = salt,
                iterations = iterations,
                dkLen = DERIVED_KEY_LEN_BYTES,
            )
        } finally {
            Arrays.fill(passInput, 0.toByte())
        }
    }

    /**
     * Direct RFC 2898 PBKDF2-HMAC-SHA256 over arbitrary raw key bytes.
     */
    fun pbkdf2HmacSha256(
        passwordBytes: ByteArray,
        salt: ByteArray,
        iterations: Int,
        dkLen: Int = DERIVED_KEY_LEN_BYTES,
    ): ByteArray {
        require(iterations > 0) { "iterations must be > 0" }
        require(dkLen > 0) { "dkLen must be > 0" }
        val hLen = 32
        val blocks = (dkLen + hLen - 1) / hLen
        val out = ByteArray(blocks * hLen)
        val mac = Mac.getInstance("HmacSHA256")
        val keySpec = SecretKeySpec(passwordBytes, "HmacSHA256")
        mac.init(keySpec)

        val blockIdxBuf = ByteArray(4)
        for (block in 1..blocks) {
            blockIdxBuf[0] = (block ushr 24).toByte()
            blockIdxBuf[1] = (block ushr 16).toByte()
            blockIdxBuf[2] = (block ushr 8).toByte()
            blockIdxBuf[3] = block.toByte()

            mac.reset()
            mac.update(salt)
            mac.update(blockIdxBuf)
            var u = mac.doFinal()
            val t = u.copyOf()

            for (iter in 2..iterations) {
                mac.reset()
                u = mac.doFinal(u)
                for (j in 0 until hLen) {
                    t[j] = (t[j].toInt() xor u[j].toInt()).toByte()
                }
            }
            System.arraycopy(t, 0, out, (block - 1) * hLen, hLen)
            Arrays.fill(t, 0.toByte())
            Arrays.fill(u, 0.toByte())
        }
        return if (out.size == dkLen) out else out.copyOf(dkLen)
    }

    /**
     * Apple `NoUserNameInX`: `x = int_be(H(salt || H(":" || derivedKey)))`.
     */
    fun calculateX(salt: ByteArray, derivedKey: ByteArray): BigInteger {
        val innerMd = sha256Digest()
        innerMd.update(':'.code.toByte())
        innerMd.update(derivedKey)
        val inner = innerMd.digest()

        val outerMd = sha256Digest()
        outerMd.update(salt)
        outerMd.update(inner)
        return BigInteger(1, outerMd.digest())
    }

    fun calculateU(publicA: BigInteger, bigB: BigInteger): BigInteger {
        val md = sha256Digest()
        md.update(padToN(publicA))
        md.update(padToN(bigB))
        return BigInteger(1, md.digest())
    }

    /**
     * Computes `S = pad(((B - (k * g^x mod N)) mod N) ^ (a + u * x) mod N)`.
     * Java's [BigInteger.mod] always returns a non-negative residue in `[0, N-1]`, correctly
     * wrapping the negative branch when `B < (k * g^x mod N)`.
     */
    fun calculateS(
        k: BigInteger,
        x: BigInteger,
        a: BigInteger,
        bigB: BigInteger,
        u: BigInteger,
    ): ByteArray {
        val gx = G.modPow(x, N)
        val kgx = k.multiply(gx).mod(N)
        val base = bigB.subtract(kgx).mod(N)
        val exp = a.add(u.multiply(x))
        val sVal = base.modPow(exp, N)
        return padToN(sVal)
    }

    fun calculateM1(
        usernameBytes: ByteArray,
        salt: ByteArray,
        aBytes: ByteArray,
        bBytes: ByteArray,
        keyK: ByteArray,
    ): ByteArray {
        val md = sha256Digest()
        md.update(HXOR)
        md.update(sha256(usernameBytes))
        md.update(salt)
        md.update(aBytes)
        md.update(bBytes)
        md.update(keyK)
        return md.digest()
    }

    fun calculateM2(aBytes: ByteArray, m1: ByteArray, keyK: ByteArray): ByteArray {
        val md = sha256Digest()
        md.update(aBytes)
        md.update(m1)
        md.update(keyK)
        return md.digest()
    }

    fun sha256(data: ByteArray): ByteArray = sha256Digest().digest(data)

    fun toLowerHex(bytes: ByteArray): String {
        val hexChars = "0123456789abcdef"
        val sb = StringBuilder(bytes.size * 2)
        for (b in bytes) {
            val v = b.toInt() and 0xFF
            sb.append(hexChars[v ushr 4])
            sb.append(hexChars[v and 0x0F])
        }
        return sb.toString()
    }

    private fun sha256Digest(): MessageDigest = MessageDigest.getInstance("SHA-256")

    private fun encodeUtf8(chars: CharArray): ByteArray {
        val bb: ByteBuffer = Charsets.UTF_8.encode(CharBuffer.wrap(chars))
        val out = ByteArray(bb.remaining())
        bb.get(out)
        if (bb.hasArray()) {
            Arrays.fill(bb.array(), 0.toByte())
        }
        return out
    }
}
