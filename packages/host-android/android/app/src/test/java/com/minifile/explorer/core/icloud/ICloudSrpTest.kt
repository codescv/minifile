package com.minifile.explorer.core.icloud

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.math.BigInteger
import java.security.SecureRandom
import java.util.Base64

class ICloudSrpTest {

    private fun hexToBytes(hex: String): ByteArray {
        val clean = hex.trim()
        require(clean.length % 2 == 0)
        return ByteArray(clean.length / 2) { i ->
            clean.substring(i * 2, i * 2 + 2).toInt(16).toByte()
        }
    }

    private fun bytesToHex(bytes: ByteArray): String =
        bytes.joinToString("") { "%02x".format(it.toInt() and 0xFF) }

    private fun b64(bytes: ByteArray): String = Base64.getEncoder().encodeToString(bytes)
    private fun unb64(s: String): ByteArray = Base64.getDecoder().decode(s)

    @Test
    fun constantsAndPadToNMatchSpec() {
        assertEquals(2048, ICloudSrp.N.bitLength())
        assertEquals(BigInteger.valueOf(2L), ICloudSrp.G)
        assertEquals(
            "05b9e8ef059c6b32ea59fc1d322d37f04aa30bae5aa9003b8321e21ddb04e300",
            bytesToHex(ICloudSrp.toUnsignedBigEndian(ICloudSrp.K_MULTIPLIER)).padStart(64, '0'),
        )
        assertEquals(
            "a2b80ee3d957ede6b072f76f67415f3d1a7158bb8f0e765e34d87844031acc9c",
            bytesToHex(ICloudSrp.HXOR),
        )

        val paddedZero = ICloudSrp.padToN(BigInteger.ZERO)
        assertEquals(256, paddedZero.size)
        assertTrue(paddedZero.all { it == 0.toByte() })

        val paddedOne = ICloudSrp.padToN(BigInteger.ONE)
        assertEquals(256, paddedOne.size)
        assertEquals(0.toByte(), paddedOne[0])
        assertEquals(1.toByte(), paddedOne[255])

        // N has MSB = 0xAC (high bit set), so BigInteger.toByteArray() has a 257-byte leading 0x00 sign byte
        assertEquals(257, ICloudSrp.N.toByteArray().size)
        val paddedN = ICloudSrp.padToN(ICloudSrp.N)
        assertEquals(256, paddedN.size)
        assertEquals(0xAC.toByte(), paddedN[0])
        assertEquals(0x73.toByte(), paddedN[255])
        assertEquals(ICloudSrp.N, BigInteger(1, paddedN))
    }

    @Test
    fun vector0_exactRcloneGoTestProcessChallenge() {
        val username = "testuser@apple.com".toByteArray(Charsets.UTF_8)
        val salt = "fixed_salt_for_test!".toByteArray(Charsets.UTF_8)
        val derivedKey = hexToBytes("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")
        val a = BigInteger("42", 16)
        val b = BigInteger("99", 16)

        val expectedA = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAA=="
        val expectedB = "LXMP4cVHMYwQoxdHBfUQS0OM+PSwo/jPgOW57mQ2BVRQl06Iv0ZcXLK1GRVqhMfFRMWQJO8VuhlgVAvJnJQ40NEClDOlRvRjZoN1TX5jYV8XoPpJXj70qTy6XZmKiqRVHUtrdyHuLb9t3cAbmo+JGN7gCMrcQaftNDKonzFSRRbLulOx9GG39SrJIrBHB72zpZ1VTujvvzipRXFgMCV5HOpxggnoaPf7/WMrkW2Pb2XAA0X4++laorE3L7QbNZXD0nNk6JSBkUxUQ5V1lIySWzR1dfM+r5Q2VOgWcQjwxdLNkqz6GH4iDBzqs92JvYoqABTfTa+8wFKIgU+lUrgyOA=="

        val client = ICloudSrp.Client.withSecret(a)
        assertEquals(344, b64(client.getABytes()).length)
        assertEquals(expectedA, b64(client.getABytes()))

        // Independently verify B = (k*v + g^b) mod N matches Vector 0 B
        val x = ICloudSrp.calculateX(salt, derivedKey)
        val v = ICloudSrp.G.modPow(x, ICloudSrp.N)
        val bigB = ICloudSrp.K_MULTIPLIER.multiply(v).add(ICloudSrp.G.modPow(b, ICloudSrp.N)).mod(ICloudSrp.N)
        assertEquals(expectedB, b64(ICloudSrp.padToN(bigB)))

        val proof = client.processChallenge(
            usernameBytes = username,
            derivedKey = derivedKey,
            salt = salt,
            serverBBytes = unb64(expectedB),
        )
        assertEquals("50ed4b1c42b969fa086f5dffbbfb1bf0811f60f9de3fc59836175a2879a90e29", bytesToHex(proof.sessionKeyK))
        assertEquals("8cf9df88fe669d8860a124f5ec55cf1191d8f0816041f49db896a4b4367e9a48", bytesToHex(proof.m1))
        assertEquals("jPnfiP5mnYhgoST17FXPEZHY8IFgQfSduJaktDZ+mkg=", b64(proof.m1))
        assertEquals("6163272b795fa35333fccfe75a241b693bf677efe80a46a7556630414fc78fd8", bytesToHex(proof.m2))
        assertEquals("YWMnK3lfo1Mz/M/nWiQbaTv2d+/oCkanVWYwQU/Hj9g=", b64(proof.m2))
    }

    @Test
    fun vector1_endToEndS2kRawSha256IntoDirectPbkdf2() {
        val salt = "test_salt_value!".toByteArray(Charsets.UTF_8)
        assertEquals("dGVzdF9zYWx0X3ZhbHVlIQ==", b64(salt))

        val derivedKey = ICloudSrp.derivePassword("CorrectHorseBatteryStaple!", salt, 2048, "s2k")
        assertEquals("6a1dd4e9d61fa26c524fcb268d94b323f59c24d0924a559236b1e46cf5d0a084", bytesToHex(derivedKey))

        val x = ICloudSrp.calculateX(salt, derivedKey)
        assertEquals("80931488ad40361fbb7ea46f7e63f1d800f817f084f6e56f372f19481720d51d", bytesToHex(ICloudSrp.toUnsignedBigEndian(x)).padStart(64, '0'))

        val a = BigInteger("42", 16)
        val b = BigInteger("99", 16)
        val client = ICloudSrp.Client.withSecret(a)
        val expectedB = "YDTjfY2Xi85HJhFhVitPJ/i0PF7hcT5vepb+NrFMsKWNIh7beIyQFpPN68SmjNljXdujQR3XFSZt41WOXmannK7Xg9EVZqY8xZzfMIltv7JpS8N2QtxU7vIBLEdBhaC6QDG4yk1NIaM1ikt8TR7SXhm7gBrbizPR//IdiGLvYSiMiOAFTi6utfqqb24fpH/sWtUPOIubjGAOSDAJWFkPxjQVcURPf+DP621znGZB0kCQytF7nlL+fn8Mae51qQvcVyYcew4oodAldMkFFW9IGmGCk1KREuMCLOxrq4Uv3t4tcUc5gAc/zSDzsvLR4ijYO2jNcoDA6+yAl24aFLIg8Q=="
        val bigB = BigInteger(1, unb64(expectedB))
        assertEquals(
            bigB,
            ICloudSrp.K_MULTIPLIER.multiply(ICloudSrp.G.modPow(x, ICloudSrp.N)).add(ICloudSrp.G.modPow(b, ICloudSrp.N)).mod(ICloudSrp.N),
        )

        val u = ICloudSrp.calculateU(client.publicA, bigB)
        assertEquals("134058d8447ec0b013168cf3cfc5a7a67e6dace9801e4ba8e4b06c244739fe8c", bytesToHex(ICloudSrp.toUnsignedBigEndian(u)).padStart(64, '0'))

        val proof = client.processChallenge(
            usernameBytes = "alice@icloud.com".toByteArray(Charsets.UTF_8),
            derivedKey = derivedKey,
            salt = salt,
            serverBBytes = unb64(expectedB),
        )
        assertEquals("0d56814ee811009836072720647a736ef8e30a77a1418964dee274e82911ffe7", bytesToHex(proof.sessionKeyK))
        assertEquals("47232044b57c9ac48891f676e42d7f98642b2ecb3601fbf59bab5803868d5317", bytesToHex(proof.m1))
        assertEquals("RyMgRLV8msSIkfZ25C1/mGQrLss2Afv1m6tYA4aNUxc=", b64(proof.m1))
        assertEquals("4c09ed7c4f1a975d8bc9beec161ffab737d584af2e8b16db85f8ecde6a410075", bytesToHex(proof.m2))
        assertEquals("TAntfE8al12Lyb7sFh/6tzfVhK8uixbbhfjs3mpBAHU=", b64(proof.m2))
    }

    @Test
    fun vector2_endToEndS2kFo256BitKeysBGeKgx() {
        val salt = "0123456789abcdef".toByteArray(Charsets.UTF_8)
        assertEquals("MDEyMzQ1Njc4OWFiY2RlZg==", b64(salt))

        val derivedKey = ICloudSrp.derivePassword("P@ssw0rd!2026", salt, 1000, "s2k_fo")
        assertEquals("98e22d80b38fd0d66a06dee70ee074838b9c988fe3aa1005549e88eac3837fa3", bytesToHex(derivedKey))

        val x = ICloudSrp.calculateX(salt, derivedKey)
        assertEquals("fd4c2b6352565481e6f6532d657f2994e111fa4cac226ba971f1c16bc53ae9eb", bytesToHex(ICloudSrp.toUnsignedBigEndian(x)).padStart(64, '0'))

        val a = BigInteger("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", 16)
        val client = ICloudSrp.Client.withSecret(a)
        val expectedA = "EJZJt6gpqMBxqN/ChIsjUyCcwOckx8rECMJBTfDREvptAkzt6XOGbn0vOD/f6aAHd0vQVn//X/08IDvGCqfBtJPvroo3ABk9TBhwNdLXyq5MC95rlE5T24EsmSd3G+WEm2WpVaXDSyefaSzsiCeBKHW5DEs0wsLut3WHKXKuXhFoaJl/XqO/Ydi4CaAooPv/GJJrtoTylcZs1EsJL1gPVQMhK3QmcodUFLTvSZ4M9EB/WKxpiD5C4Ym3DOBOEEBufW7611e5CNsU2qxzRtTUMCDg+9TV+B/FQ0+N2UF02cuSeE1SJZw/kAGKDoCN/C/LB9C306dPbWJ3jbz8YQTlRQ=="
        val expectedB = "poL89C7lCHdFAu5uRB2d3qbWSCAlHzj1a2fuWiNwYtWHads/A28EUJRqKbZN7H4cVDuxQYHhaGnriDNp0x6xll+uSHckpFCEhnfUHvVXrJODXTfmbwjE7PI8LsIeVU0QeOHz/Y3e/Evi1uFD702lIRekUqG1PZOuijT8XYtdh8UG1DRMMro7TVoeJqKWoTcx/nWX3Wz6QgEwUORrLVAkdX+q9cyWQQET95nbblI6Oaf3Yr7AXm49+HG+KaXOhhY54KKrBwUFH/iKiWgFHUD1ptHeUasamClanq3uwnvkd4CEB16qxjCNKCtQzLhgBSSycH26Fs0UqpzU70sctJ6yrw=="
        assertEquals(expectedA, b64(client.getABytes()))

        val bigB = BigInteger(1, unb64(expectedB))
        val u = ICloudSrp.calculateU(client.publicA, bigB)
        assertEquals("f1388bda02431986c9de430349270ace7a30dff9c0533ada9aaab8ba3cb20994", bytesToHex(ICloudSrp.toUnsignedBigEndian(u)).padStart(64, '0'))

        val proof = client.processChallenge(
            usernameBytes = "user@icloud.com.cn".toByteArray(Charsets.UTF_8),
            derivedKey = derivedKey,
            salt = salt,
            serverBBytes = unb64(expectedB),
        )
        assertEquals("48cb6509813c5189e310d53d06a023495cbed44cbe228c70a6e1eb0a23a8fd85", bytesToHex(proof.sessionKeyK))
        assertEquals("1b76271ade97e0420dbe609cc511b1dcf91983252167ff8ba325bfc2d2488f7d", bytesToHex(proof.m1))
        assertEquals("G3YnGt6X4EINvmCcxRGx3PkZgyUhZ/+LoyW/wtJIj30=", b64(proof.m1))
        assertEquals("f398c97df799d5b35140f6127f485d902564dd66e83a1b15f4805ed7551e5fe4", bytesToHex(proof.m2))
        assertEquals("85jJffeZ1bNRQPYSf0hdkCVk3WboOhsV9IBe11UeX+Q=", b64(proof.m2))
    }

    @Test
    fun vector3_endToEndS2kFoNegativeWrapBranchBLessThanKgx() {
        val salt = "0123456789abcdef".toByteArray(Charsets.UTF_8)
        val derivedKey = ICloudSrp.derivePassword("P@ssw0rd!2026", salt, 1000, "s2k_fo")
        val x = ICloudSrp.calculateX(salt, derivedKey)
        val kgx = ICloudSrp.K_MULTIPLIER.multiply(ICloudSrp.G.modPow(x, ICloudSrp.N)).mod(ICloudSrp.N)

        val a = BigInteger("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", 16)
        val client = ICloudSrp.Client.withSecret(a)
        val expectedB = "EnV5UCwAxdEOUEMQXOCwG/XLj2lQU4gQgmmzqI0jmbJeylGydeuRJOtpJG7ySd6MsfyMSa5kG2Tm3wcnj5LYauulYkC2hFnrbyb8Qt814KEBqjRS2VEpDK9WALES3io6tXQWkUMFch7FePxhjXaIU0Bunr6sLYaCcrOHU4MFxVwIc29DDqQleFaI6zuHFAlLVsPdddjV+GHxoRumPER8nLz8EcLuesXXcnC3Ni0olvowszROSkBbG+u1zM4jz/FnZRD/0Ujl6ViBvdrY5tWS+qAQGKxDlDG+Hk6w6qKYLHHIarSS+q89FsbRlD08TB5zUmuEexUrT7qK6nfu5aGmVQ=="
        val bigB = BigInteger(1, unb64(expectedB))

        // Confirm this vector genuinely exercises the B < (k * g^x mod N) underflow/wrap branch!
        assertTrue("Vector 3 must have B < kgx", bigB < kgx)

        val u = ICloudSrp.calculateU(client.publicA, bigB)
        assertEquals("ed3f729276335b09cba512c12ee61526eb078495c91f7652b5e31ef54b144937", bytesToHex(ICloudSrp.toUnsignedBigEndian(u)).padStart(64, '0'))

        val proof = client.processChallenge(
            usernameBytes = "user@icloud.com.cn".toByteArray(Charsets.UTF_8),
            derivedKey = derivedKey,
            salt = salt,
            serverBBytes = unb64(expectedB),
        )
        assertEquals("56642cd74d955a3d8ca6a49fb630ccda20f809a8239b55dfe2ba3c7df96d4897", bytesToHex(proof.sessionKeyK))
        assertEquals("61275b5a747ddbebeef48c76b32b3c357ab189f94aa2b794552ed4b489e450b9", bytesToHex(proof.m1))
        assertEquals("YSdbWnR92+vu9Ix2sys8NXqxiflKoreUVS7UtInkULk=", b64(proof.m1))
        assertEquals("198c33f2b9a90ca23d25392337ff83cad53818bbebb0fa3fda79280c6c062f5d", bytesToHex(proof.m2))
        assertEquals("GYwz8rmpDKI9JTkjN/+DytU4GLvrsPo/2nkoDGwGL10=", b64(proof.m2))
    }

    @Test
    fun invalidParametersAndRandomKeyAgreement() {
        val salt = "rand_salt_123456".toByteArray(Charsets.UTF_8)
        val keyS2k = ICloudSrp.derivePassword("pw", salt, 100, "s2k")
        val keyFo = ICloudSrp.derivePassword("pw", salt, 100, "s2k_fo")
        assertFalse(keyS2k.contentEquals(keyFo))

        try {
            ICloudSrp.derivePassword("pw", salt, 100, "s2k_unknown")
            fail("Expected IllegalArgumentException for unknown SRP protocol")
        } catch (e: IllegalArgumentException) {
            assertTrue(e.message.orEmpty().contains("unsupported SRP protocol"))
        }

        val client = ICloudSrp.Client.createRandom(SecureRandom())
        for (badB in listOf(ByteArray(1) { 0 }, ICloudSrp.padToN(ICloudSrp.N), ICloudSrp.toUnsignedBigEndian(ICloudSrp.N.add(BigInteger.ONE)))) {
            try {
                client.processChallenge("u@apple.com".toByteArray(), keyS2k, salt, badB)
                fail("Expected IllegalArgumentException for invalid server B")
            } catch (_: IllegalArgumentException) {
                // expected
            }
        }

        // End-to-end random client <-> server SRP key agreement
        val x = ICloudSrp.calculateX(salt, keyS2k)
        val v = ICloudSrp.G.modPow(x, ICloudSrp.N)
        val serverSecret = ByteArray(32).also { SecureRandom().nextBytes(it) }
        val b = BigInteger(1, serverSecret).add(BigInteger.ONE)
        val bigB = ICloudSrp.K_MULTIPLIER.multiply(v).add(ICloudSrp.G.modPow(b, ICloudSrp.N)).mod(ICloudSrp.N)

        val proof = client.processChallenge("u@apple.com".toByteArray(), keyS2k, salt, ICloudSrp.padToN(bigB))
        val u = ICloudSrp.calculateU(client.publicA, bigB)
        // Server computes S_server = (A * v^u)^b mod N
        val serverS = client.publicA.multiply(v.modPow(u, ICloudSrp.N)).mod(ICloudSrp.N).modPow(b, ICloudSrp.N)
        val serverK = ICloudSrp.sha256(ICloudSrp.padToN(serverS))
        assertArrayEquals("Client and server session keys K must match", serverK, proof.sessionKeyK)
    }
}
