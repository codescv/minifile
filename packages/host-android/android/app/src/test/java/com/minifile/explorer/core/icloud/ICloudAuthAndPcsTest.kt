package com.minifile.explorer.core.icloud

import com.minifile.explorer.core.gdrive.HttpExchange
import com.minifile.explorer.core.gdrive.HttpServer
import com.minifile.explorer.core.model.Clock
import com.minifile.explorer.core.model.InMemoryKeyValueStore
import com.minifile.explorer.core.model.JsonValue
import com.minifile.explorer.core.model.MiniJson
import com.minifile.explorer.data.DefaultICloudServersRepository
import com.minifile.explorer.data.icloud.ICloud2FAMode
import com.minifile.explorer.data.icloud.ICloudSignInController
import com.minifile.explorer.data.icloud.ICloudSignInState
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.math.BigInteger
import java.net.InetSocketAddress
import java.util.Base64
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger

class ICloudAuthAndPcsTest {

    private fun respondJson(
        ex: HttpExchange,
        status: Int,
        body: String,
        headers: Map<String, String> = emptyMap(),
        setCookies: List<String> = emptyList(),
    ) {
        ex.responseHeaders.set("Content-Type", "application/json")
        headers.forEach { (k, v) -> ex.responseHeaders.set(k, v) }
        setCookies.forEach { ex.responseHeaders.add("Set-Cookie", it) }
        val bytes = body.toByteArray(Charsets.UTF_8)
        ex.sendResponseHeaders(status, bytes.size.toLong())
        ex.responseBody.use { it.write(bytes) }
    }

    private fun readBodyText(ex: HttpExchange): String =
        ex.requestBody.readBytes().toString(Charsets.UTF_8)

    private fun parseJsonObj(raw: String): JsonValue.Obj =
        MiniJson.parse(raw) as JsonValue.Obj

    private fun serverEndpoints(port: Int, domain: String = ICLOUD_DOMAIN_GLOBAL): ICloudEndpoints {
        val base = "http://127.0.0.1:$port"
        return ICloudEndpoints(
            base = base,
            setup = "$base/setup/ws/1",
            auth = "$base/appleauth/auth",
            authOrigin = base,
            domainToUse = domain,
        )
    }

    /**
     * Real server-side RFC 5054 SRP verifier so auth tests validate actual M1/M2 proofs end-to-end!
     */
    private class MockSrpVerifier(
        private val appleId: String,
        private val password: String,
        private val protocol: String = "s2k",
        private val iterations: Int = 100,
    ) {
        private val salt = "mock_srp_salt_16".toByteArray(Charsets.UTF_8)
        private val bSecret = BigInteger("998877665544332211", 16)
        private val derivedKey = ICloudSrp.derivePassword(password, salt, iterations, protocol)
        private val x = ICloudSrp.calculateX(salt, derivedKey)
        private val v = ICloudSrp.G.modPow(x, ICloudSrp.N)
        private val bigB = ICloudSrp.K_MULTIPLIER.multiply(v)
            .add(ICloudSrp.G.modPow(bSecret, ICloudSrp.N))
            .mod(ICloudSrp.N)

        @Volatile
        private var lastClientA: BigInteger? = null

        fun handleInit(bodyJson: JsonValue.Obj): String {
            val aB64 = bodyJson.str("a").orEmpty()
            lastClientA = BigInteger(1, Base64.getDecoder().decode(aB64))
            return MiniJson.stringify(
                MiniJson.obj(
                    "iteration" to JsonValue.Num(iterations),
                    "salt" to JsonValue.Str(Base64.getEncoder().encodeToString(salt)),
                    "protocol" to JsonValue.Str(protocol),
                    "b" to JsonValue.Str(Base64.getEncoder().encodeToString(ICloudSrp.padToN(bigB))),
                    "c" to JsonValue.Str("challenge-token-1"),
                ),
            )
        }

        fun verifyComplete(bodyJson: JsonValue.Obj): Boolean {
            val clientA = lastClientA ?: return false
            val u = ICloudSrp.calculateU(clientA, bigB)
            val s = clientA.multiply(v.modPow(u, ICloudSrp.N)).mod(ICloudSrp.N).modPow(bSecret, ICloudSrp.N)
            val keyK = ICloudSrp.sha256(ICloudSrp.padToN(s))
            val aBytes = ICloudSrp.padToN(clientA)
            val bBytes = ICloudSrp.padToN(bigB)
            val expectedM1 = ICloudSrp.calculateM1(appleId.lowercase().toByteArray(Charsets.UTF_8), salt, aBytes, bBytes, keyK)
            val expectedM2 = ICloudSrp.calculateM2(aBytes, expectedM1, keyK)
            val gotM1 = bodyJson.str("m1").orEmpty()
            val gotM2 = bodyJson.str("m2").orEmpty()
            return gotM1 == Base64.getEncoder().encodeToString(expectedM1) &&
                gotM2 == Base64.getEncoder().encodeToString(expectedM2)
        }
    }

    @Test
    fun srpSignInRetry900007Repair412AndCookieMergeTombstones() = runBlocking {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val verifier = MockSrpVerifier("alice@icloud.com", "MySecretPass!99", protocol = "s2k")
        val initCalls = AtomicInteger(0)
        val repairCalls = AtomicInteger(0)
        val observedFrameIds = CopyOnWriteArrayList<String>()

        server.createContext("/") { ex ->
            val path = ex.requestURI.rawPath
            val body = readBodyText(ex)
            ex.requestHeaders.getFirst("X-Apple-Frame-Id")?.let { observedFrameIds.add(it) }

            when {
                path == "/appleauth/auth/authorize/signin" -> {
                    respondJson(ex, 200, "<html>signin</html>", setCookies = listOf("aasp=initial_aasp; Path=/"))
                }
                path == "/appleauth/auth/federate" -> {
                    respondJson(ex, 200, """{"federated":false}""", headers = mapOf("X-Apple-Auth-Attributes" to "attr1"))
                }
                path == "/appleauth/auth/signin/init" -> {
                    val n = initCalls.incrementAndGet()
                    if (n == 1) {
                        respondJson(
                            ex,
                            400,
                            """{"serviceErrors":[{"code":"-900007","message":"retry"}]}""",
                            headers = mapOf("scnt" to "scnt-after-retry"),
                        )
                    } else {
                        val reqObj = parseJsonObj(body)
                        respondJson(
                            ex,
                            200,
                            verifier.handleInit(reqObj),
                            headers = mapOf("scnt" to "scnt-ok", "X-Apple-ID-Session-Id" to "sid-1"),
                        )
                    }
                }
                path == "/appleauth/auth/signin/complete" -> {
                    val reqObj = parseJsonObj(body)
                    assertTrue("Server SRP M1/M2 verification failed!", verifier.verifyComplete(reqObj))
                    // Return 412 -> requires /repair/complete
                    respondJson(
                        ex,
                        412,
                        """{"repair":true}""",
                        headers = mapOf("X-Apple-Session-Token" to "st-after-complete"),
                        setCookies = listOf(
                            "X-APPLE-WEBAUTH-HSA-LOGIN=temp_hsa; Path=/",
                            "X-APPLE-WEBAUTH-TOKEN=tok_v1; Path=/",
                        ),
                    )
                }
                path == "/appleauth/auth/repair/complete" -> {
                    repairCalls.incrementAndGet()
                    respondJson(
                        ex,
                        200,
                        """{"repaired":true}""",
                        headers = mapOf("X-Apple-Session-Token" to "st-repaired"),
                    )
                }
                path == "/setup/ws/1/accountLogin" -> {
                    val reqObj = parseJsonObj(body)
                    assertEquals("st-repaired", reqObj.str("dsWebAuthToken"))
                    val baseUrl = "http://127.0.0.1:${server.address.port}"
                    val loginResp = """
                        {
                          "dsInfo": {"dsid": "100200300", "fullName": "Alice Smith"},
                          "webservices": {
                            "drivews": {"url": "$baseUrl/drivews", "status": "active", "pcsRequired": false},
                            "docws": {"url": "$baseUrl/docws", "status": "active", "pcsRequired": false}
                          }
                        }
                    """.trimIndent()
                    // Tombstone deletes X-APPLE-WEBAUTH-HSA-LOGIN (empty value) and aasp (Max-Age=0)
                    respondJson(
                        ex,
                        200,
                        loginResp,
                        setCookies = listOf(
                            "X-APPLE-WEBAUTH-HSA-LOGIN=; Path=/",
                            "aasp=gone; Max-Age=0; Path=/",
                            "X-APPLE-WEBAUTH-USER=u100200300; Path=/",
                        ),
                    )
                }
                else -> respondJson(ex, 404, """{"error":"not found $path"}""")
            }
        }
        server.start()
        try {
            val port = server.address.port
            val secretStore = InMemoryICloudSecretStore()
            val http = ICloudHttp(hostPolicy = ICloudHostPolicy(allowInsecureLoopback = true))
            val session = ICloudSessionClient(
                http = http,
                secretStore = secretStore,
                serverId = "srv-1",
                initialEndpoints = serverEndpoints(port),
            )
            val step = session.beginSignIn("Alice@iCloud.com", "MySecretPass!99".toCharArray(), ICloudRegion.GLOBAL)
            assertTrue("Expected Authenticated step, got $step", step is ICloudSignInStepResult.Authenticated)
            val authed = step as ICloudSignInStepResult.Authenticated

            assertEquals(2, initCalls.get())
            assertEquals(1, repairCalls.get())
            assertEquals("100200300", authed.accountInfo.dsid)
            assertTrue("Must send X-Apple-Frame-Id header", observedFrameIds.any { it.startsWith("auth-") })

            // Verify cookie merge + tombstone deletions!
            val cookies = authed.secrets.cookies
            assertFalse("Empty-value tombstone cookie must be removed", cookies.containsKey("X-APPLE-WEBAUTH-HSA-LOGIN"))
            assertFalse("Max-Age=0 tombstone cookie must be removed", cookies.containsKey("aasp"))
            assertEquals("tok_v1", cookies["X-APPLE-WEBAUTH-TOKEN"])
            assertEquals("u100200300", cookies["X-APPLE-WEBAUTH-USER"])
            assertEquals(authed.secrets, secretStore.load("srv-1"))
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun twoFaPushAndSmsMid2026409QuirkPhoneUnwrapAndFido2Unsupported() = runBlocking {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val verifier = MockSrpVerifier("bob@icloud.com", "Pass2FA!2026", protocol = "s2k_fo")
        val pushRequested = AtomicInteger(0)
        val smsRequested = AtomicInteger(0)
        var authGetMode = "nested_singular" // or "fido2"

        server.createContext("/") { ex ->
            val path = ex.requestURI.rawPath
            val body = readBodyText(ex)
            when {
                path == "/appleauth/auth/authorize/signin" -> respondJson(ex, 200, "ok")
                path == "/appleauth/auth/federate" -> respondJson(ex, 200, "{}")
                path == "/appleauth/auth/signin/init" -> {
                    respondJson(ex, 200, verifier.handleInit(parseJsonObj(body)))
                }
                path == "/appleauth/auth/signin/complete" -> {
                    assertTrue(verifier.verifyComplete(parseJsonObj(body)))
                    respondJson(ex, 409, """{"authType":"hsa2"}""", headers = mapOf("X-Apple-ID-Session-Id" to "sid-2fa"))
                }
                path == "/appleauth/auth" && ex.requestMethod == "GET" -> {
                    if (authGetMode == "fido2") {
                        respondJson(
                            ex,
                            200,
                            """{"fsaChallenge":{"challenge":"abc"},"noTrustedDevices":true,"trustedPhoneNumbers":[]}""",
                        )
                    } else {
                        // Nested phoneNumberVerification + singular trustedPhoneNumber fallback!
                        respondJson(
                            ex,
                            200,
                            """
                            {
                              "phoneNumberVerification": {
                                "authenticationType": "hsa2",
                                "noTrustedDevices": false,
                                "trustedPhoneNumber": {"id": 7, "numberWithDialCode": "+1 (•••) •••-4242", "pushMode": "sms"}
                              }
                            }
                            """.trimIndent(),
                        )
                    }
                }
                path == "/appleauth/auth/verify/trusteddevice/securitycode" && ex.requestMethod == "PUT" -> {
                    pushRequested.incrementAndGet()
                    respondJson(ex, 200, """{"sent":true}""")
                }
                path == "/appleauth/auth/verify/trusteddevice/securitycode" && ex.requestMethod == "POST" -> {
                    val code = parseJsonObj(body).obj("securityCode")?.str("code")
                    if (code == "000000") {
                        respondJson(ex, 400, """{"securityCode":{"valid":false},"service_errors":[{"code":"-21669","message":"Incorrect verification code"}]}""")
                    } else {
                        // Mid-2026 Apple 409-accepted quirk with X-Apple-Session-Token!
                        respondJson(
                            ex,
                            409,
                            """{"securityCode":{"valid":true}}""",
                            headers = mapOf("X-Apple-Session-Token" to "st-after-2fa-409"),
                        )
                    }
                }
                path == "/appleauth/auth/verify/phone" && ex.requestMethod == "PUT" -> {
                    smsRequested.incrementAndGet()
                    respondJson(ex, 200, """{"sent":true}""")
                }
                path == "/appleauth/auth/verify/phone/securitycode" && ex.requestMethod == "POST" -> {
                    // Mid-2026 409 with securityCode.valid=true (no session token yet until /2sv/trust)
                    respondJson(ex, 409, """{"securityCode":{"valid":true,"tooManyCodesValidated":false}}""")
                }
                path == "/appleauth/auth/2sv/trust" -> {
                    respondJson(
                        ex,
                        200,
                        """{}""",
                        headers = mapOf(
                            "X-Apple-TwoSV-Trust-Token" to "trust-tok-2fa",
                            "X-Apple-Session-Token" to "st-trusted",
                        ),
                    )
                }
                path == "/setup/ws/1/accountLogin" -> {
                    respondJson(
                        ex,
                        200,
                        """{"dsInfo":{"dsid":"200300"},"webservices":{}}""",
                        setCookies = listOf("X-APPLE-WEBAUTH-TOKEN=tok_2fa; Path=/"),
                    )
                }
                else -> respondJson(ex, 404, "{}")
            }
        }
        server.start()
        try {
            val port = server.address.port
            val http = ICloudHttp(hostPolicy = ICloudHostPolicy(allowInsecureLoopback = true))
            val session = ICloudSessionClient(http = http, initialEndpoints = serverEndpoints(port))

            val step1 = session.beginSignIn("bob@icloud.com", "Pass2FA!2026".toCharArray(), ICloudRegion.GLOBAL)
            assertTrue(step1 is ICloudSignInStepResult.Needs2FA)
            val needs = step1 as ICloudSignInStepResult.Needs2FA
            assertTrue(needs.pushRequested)
            assertEquals(1, pushRequested.get())
            assertEquals(1, needs.authState.trustedPhoneNumbers.size)
            assertEquals(7, needs.authState.trustedPhoneNumbers.first().id)

            // Wrong code fails cleanly
            try {
                session.verify2FACode(code = "000000", appleId = "bob@icloud.com", password = "Pass2FA!2026".toCharArray())
                fail("Expected INVALID_2FA_CODE for 000000")
            } catch (e: ICloudAuthException) {
                assertEquals(ICloudAuthErrorKind.INVALID_2FA_CODE, e.kind)
            }

            // SMS fallback works + mid-2026 409 with valid=true succeeds through trust + accountLogin
            session.requestSmsCode(7, "sms")
            assertEquals(1, smsRequested.get())
            val authedSms = session.verify2FACode(
                code = "654321",
                appleId = "bob@icloud.com",
                password = "Pass2FA!2026".toCharArray(),
                smsPhoneId = 7,
                smsMode = "sms",
            )
            assertTrue(authedSms is ICloudSignInStepResult.Authenticated)
            assertEquals("trust-tok-2fa", (authedSms as ICloudSignInStepResult.Authenticated).secrets.trustToken)

            // Push mid-2026 409 with X-Apple-Session-Token also succeeds through trust + accountLogin
            val sessionPush = ICloudSessionClient(http = http, initialEndpoints = serverEndpoints(port))
            sessionPush.beginSignIn("bob@icloud.com", "Pass2FA!2026".toCharArray(), ICloudRegion.GLOBAL)
            val authedPush = sessionPush.verify2FACode(
                code = "123456",
                appleId = "bob@icloud.com",
                password = "Pass2FA!2026".toCharArray(),
            )
            assertTrue(authedPush is ICloudSignInStepResult.Authenticated)
            assertEquals("trust-tok-2fa", (authedPush as ICloudSignInStepResult.Authenticated).secrets.trustToken)

            // FIDO2 hardware key with no fallback -> FIDO2_UNSUPPORTED
            authGetMode = "fido2"
            val sessionFido = ICloudSessionClient(http = http, initialEndpoints = serverEndpoints(port))
            try {
                sessionFido.beginSignIn("bob@icloud.com", "Pass2FA!2026".toCharArray(), ICloudRegion.GLOBAL)
                fail("Expected FIDO2_UNSUPPORTED for fsaChallenge with no push/SMS fallback")
            } catch (e: ICloudAuthException) {
                assertEquals(ICloudAuthErrorKind.FIDO2_UNSUPPORTED, e.kind)
            }
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun china302After2FaPreservesTrustTokenHandlesSecond409AndWipesEphemeralPassword() = runBlocking {
        val globalServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val cnServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val globalVerifier = MockSrpVerifier("cnuser@icloud.com", "ChinaPass!2026", protocol = "s2k")
        val cnVerifier = MockSrpVerifier("cnuser@icloud.com", "ChinaPass!2026", protocol = "s2k_fo")

        val cnObservedTrustTokens = CopyOnWriteArrayList<String>()
        val cnObservedCookies = CopyOnWriteArrayList<String>()

        globalServer.createContext("/") { ex ->
            val path = ex.requestURI.rawPath
            val body = readBodyText(ex)
            when (path) {
                "/appleauth/auth/authorize/signin" -> respondJson(ex, 200, "ok", setCookies = listOf("GLOBAL_COOKIE=g1; Path=/"))
                "/appleauth/auth/federate" -> respondJson(ex, 200, "{}")
                "/appleauth/auth/signin/init" -> respondJson(ex, 200, globalVerifier.handleInit(parseJsonObj(body)))
                "/appleauth/auth/signin/complete" -> {
                    assertTrue(globalVerifier.verifyComplete(parseJsonObj(body)))
                    respondJson(ex, 409, """{"authType":"hsa2"}""")
                }
                "/appleauth/auth" -> respondJson(ex, 200, """{"authenticationType":"hsa2","trustedPhoneNumbers":[]}""")
                "/appleauth/auth/verify/trusteddevice/securitycode" -> {
                    if (ex.requestMethod == "PUT") respondJson(ex, 200, "{}")
                    else respondJson(ex, 200, """{"securityCode":{"valid":true}}""")
                }
                "/appleauth/auth/2sv/trust" -> respondJson(
                    ex,
                    200,
                    "{}",
                    headers = mapOf(
                        "X-Apple-TwoSV-Trust-Token" to "tt-preserved-across-cn",
                        "X-Apple-Session-Token" to "st-global",
                    ),
                )
                "/setup/ws/1/accountLogin" -> {
                    // 302 redirect to China Mainland AFTER global 2FA!
                    respondJson(ex, 302, """{"domainToUse":"iCloud.com.cn"}""")
                }
                else -> respondJson(ex, 404, "{}")
            }
        }

        cnServer.createContext("/") { ex ->
            val path = ex.requestURI.rawPath
            val body = readBodyText(ex)
            ex.requestHeaders.getFirst("Cookie")?.let { cnObservedCookies.add(it) }
            when (path) {
                "/appleauth/auth/authorize/signin" -> respondJson(ex, 200, "ok")
                "/appleauth/auth/federate" -> respondJson(ex, 200, "{}")
                "/appleauth/auth/signin/init" -> respondJson(ex, 200, cnVerifier.handleInit(parseJsonObj(body)))
                "/appleauth/auth/signin/complete" -> {
                    val obj = parseJsonObj(body)
                    assertTrue(cnVerifier.verifyComplete(obj))
                    obj.arr("trustTokens")?.items?.mapNotNull { item -> (item as? JsonValue.Str)?.value }
                        ?.let { list -> cnObservedTrustTokens.addAll(list) }
                    // Second 409 on .cn!
                    respondJson(ex, 409, """{"authType":"hsa2"}""")
                }
                "/appleauth/auth" -> respondJson(ex, 200, """{"authenticationType":"hsa2","trustedPhoneNumbers":[]}""")
                "/appleauth/auth/verify/trusteddevice/securitycode" -> {
                    if (ex.requestMethod == "PUT") respondJson(ex, 200, "{}")
                    else respondJson(ex, 200, """{"securityCode":{"valid":true}}""")
                }
                "/appleauth/auth/2sv/trust" -> respondJson(
                    ex,
                    200,
                    "{}",
                    headers = mapOf(
                        "X-Apple-TwoSV-Trust-Token" to "tt-cn-final",
                        "X-Apple-Session-Token" to "st-cn-final",
                    ),
                )
                "/setup/ws/1/accountLogin" -> {
                    val base = "http://127.0.0.1:${cnServer.address.port}"
                    respondJson(
                        ex,
                        200,
                        """{"dsInfo":{"dsid":"861001"},"webservices":{"drivews":{"url":"$base/drivews","status":"active","pcsRequired":false}}}""",
                        setCookies = listOf("X-APPLE-WEBAUTH-TOKEN=cn_tok; Path=/"),
                    )
                }
                else -> respondJson(ex, 404, "{}")
            }
        }

        globalServer.start()
        cnServer.start()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        try {
            val store = InMemoryKeyValueStore()
            val repo = DefaultICloudServersRepository(store, Clock { 1_700_000_000_000L })
            val secretStore = InMemoryICloudSecretStore()
            val policy = ICloudHostPolicy(allowInsecureLoopback = true)
            val globalEp = serverEndpoints(globalServer.address.port, ICLOUD_DOMAIN_GLOBAL)
            val cnEp = serverEndpoints(cnServer.address.port, ICLOUD_DOMAIN_CHINA)

            val icloudFs = ICloudFileSystem(
                serverLookup = { repo.findById(it) },
                secretStore = secretStore,
                httpFactory = { ICloudHttp(hostPolicy = policy) },
                endpointsFactory = { if (it.isChinaMainland) cnEp else globalEp },
                chinaEndpointsOverride = cnEp,
            )

            val controller = ICloudSignInController(
                serversRepository = repo,
                secretStore = secretStore,
                icloudFileSystem = icloudFs,
                ioDispatcher = Dispatchers.Unconfined,
                sessionFactory = { _ ->
                    ICloudSessionClient(
                        http = ICloudHttp(hostPolicy = policy),
                        initialEndpoints = globalEp,
                        chinaEndpointsOverride = cnEp,
                    )
                },
            )

            val callerPwd = "ChinaPass!2026".toCharArray()
            controller.startSignIn(scope, "cnuser@icloud.com", callerPwd, "My CN iCloud", ICloudRegion.AUTO)
            // Caller's CharArray must be zeroed immediately by startSignIn!
            assertTrue("Caller password array must be wiped", callerPwd.all { it == '\u0000' })

            // Step 1: Global 2FA
            val st1 = withTimeout(5_000L) { controller.state.first { it !is ICloudSignInState.SigningIn && it !is ICloudSignInState.Idle } }
            assertTrue("Expected Needs2FA on global, got $st1", st1 is ICloudSignInState.Needs2FA)
            assertFalse((st1 as ICloudSignInState.Needs2FA).regionSwitchedToChina)
            assertEquals(ICloud2FAMode.PUSH, st1.mode)
            assertTrue("Ephemeral password must stay in memory until accountLogin 200", controller.hasEphemeralPassword())

            // Submit global 2FA -> triggers 302 domainToUse=iCloud.com.cn -> re-runs SRP on .cn -> second 409!
            controller.submit2FACode(scope, "111222")
            val st2 = withTimeout(5_000L) {
                controller.state.first { s -> (s is ICloudSignInState.Needs2FA && s.regionSwitchedToChina && !s.busy) || s is ICloudSignInState.Error }
            }
            assertTrue("Expected second Needs2FA after .cn switch, got $st2", st2 is ICloudSignInState.Needs2FA)
            assertTrue("regionSwitchedToChina must be true", (st2 as ICloudSignInState.Needs2FA).regionSwitchedToChina)
            assertTrue("trustToken must be preserved across .cn switch", cnObservedTrustTokens.contains("tt-preserved-across-cn"))
            assertTrue("Global cookies must be cleared before hitting .cn", cnObservedCookies.none { it.contains("GLOBAL_COOKIE") })

            // Submit .cn 2FA -> accountLogin 200 -> Success + ephemeral password WIPED!
            controller.submit2FACode(scope, "333444")
            val st3 = withTimeout(5_000L) {
                controller.state.first { it is ICloudSignInState.Success || it is ICloudSignInState.Error }
            }
            assertTrue("Expected Success after .cn 2FA, got $st3", st3 is ICloudSignInState.Success)
            val success = st3 as ICloudSignInState.Success
            assertTrue(success.bookmark.isChinaMainland)
            assertEquals("861001", success.bookmark.dsid)
            assertFalse("B2: Ephemeral password MUST be wiped immediately on accountLogin 200!", controller.hasEphemeralPassword())

            // Also verify cancel() wipes ephemeral password mid-2FA
            controller.startSignIn(scope, "cnuser@icloud.com", "ChinaPass!2026".toCharArray(), "", ICloudRegion.AUTO)
            withTimeout(5_000L) { controller.state.first { it is ICloudSignInState.Needs2FA } }
            assertTrue(controller.hasEphemeralPassword())
            controller.cancel()
            assertFalse("B2: Ephemeral password MUST be wiped immediately on cancel!", controller.hasEphemeralPassword())

            // Re-auth on existing .cn bookmark with Region=AUTO preserves trustToken, frameId & .cn endpoint!
            val observedReauthRegions = CopyOnWriteArrayList<ICloudRegion>()
            val reauthFrameIds = CopyOnWriteArrayList<String>()
            val priorSecrets = secretStore.load(success.bookmark.id)!!
            val reauthController = ICloudSignInController(
                serversRepository = repo,
                secretStore = secretStore,
                icloudFileSystem = icloudFs,
                ioDispatcher = Dispatchers.Unconfined,
                sessionFactory = { reg ->
                    observedReauthRegions.add(reg)
                    ICloudSessionClient(
                        http = ICloudHttp(hostPolicy = policy),
                        initialEndpoints = if (reg == ICloudRegion.CHINA_MAINLAND) cnEp else globalEp,
                        chinaEndpointsOverride = cnEp,
                    )
                },
            )
            cnObservedTrustTokens.clear()
            reauthController.startSignIn(
                scope = scope,
                appleId = "cnuser@icloud.com",
                password = "ChinaPass!2026".toCharArray(),
                displayName = "My CN iCloud",
                region = ICloudRegion.AUTO,
                existingBookmark = success.bookmark,
            )
            withTimeout(5_000L) { reauthController.state.first { it is ICloudSignInState.Needs2FA } }
            assertEquals("Re-auth on .cn account with AUTO must go straight to CHINA_MAINLAND", listOf(ICloudRegion.CHINA_MAINLAND), observedReauthRegions)
            assertTrue("Re-auth must preserve existing trustToken", cnObservedTrustTokens.contains(priorSecrets.trustToken))
            reauthController.submit2FACode(scope, "555666")
            val reauthDone = withTimeout(5_000L) { reauthController.state.first { it is ICloudSignInState.Success || it is ICloudSignInState.Error } }
            assertTrue("Expected Success on re-auth, got $reauthDone", reauthDone is ICloudSignInState.Success)
            reauthFrameIds.add(secretStore.load(success.bookmark.id)!!.frameId)
            assertEquals("Re-auth must preserve persistent frameId (R4)", priorSecrets.frameId, reauthFrameIds.first())
            assertFalse(reauthController.hasEphemeralPassword())
        } finally {
            scope.cancel()
            globalServer.stop(0)
            cnServer.stop(0)
        }
    }

    @Test
    fun domainToUseUntrustedHostRejectedValidateOn401AndAdpPcsWithPersistentClientIdR4() = runBlocking {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val validateCalls = AtomicInteger(0)
        val driveCalls = AtomicInteger(0)
        val webAccessCalls = AtomicInteger(0)
        val enableConsentCalls = AtomicInteger(0)
        val genTokenCalls = AtomicInteger(0)
        val pcsCalls = AtomicInteger(0)
        val adpClientIds = CopyOnWriteArrayList<String>()

        var validateShouldFail = false
        var webAccessMode = "consent_then_success" // "disabled" | "404_fallback"

        server.createContext("/") { ex ->
            val path = ex.requestURI.rawPath
            val query = ex.requestURI.rawQuery.orEmpty()
            val body = readBodyText(ex)
            query.split("&").firstOrNull { it.startsWith("clientId=") }
                ?.substringAfter("clientId=")
                ?.let { adpClientIds.add(it) }

            when {
                path == "/setup/ws/1/validate" -> {
                    validateCalls.incrementAndGet()
                    if (validateShouldFail) {
                        respondJson(ex, 401, """{"error":"expired"}""")
                    } else {
                        val base = "http://127.0.0.1:${server.address.port}"
                        respondJson(
                            ex,
                            200,
                            """{"dsInfo":{"dsid":"555"},"webservices":{"drivews":{"url":"$base/drivews","status":"active","pcsRequired":false}}}""",
                            setCookies = listOf("X-APPLE-WEBAUTH-TOKEN=refreshed_tok; Path=/"),
                        )
                    }
                }
                path == "/drivews/ping" -> {
                    val n = driveCalls.incrementAndGet()
                    if (n == 1) {
                        respondJson(ex, 401, """{"error":"need validate"}""")
                    } else if (n == 2) {
                        assertTrue(ex.requestHeaders.getFirst("Cookie").orEmpty().contains("refreshed_tok"))
                        respondJson(ex, 200, """{"ok":true}""")
                    } else {
                        // HTTP 423 Locked -> PCS_REQUIRED
                        respondJson(ex, 423, """{"error":"pcs required"}""")
                    }
                }
                path == "/setup/ws/1/requestWebAccessState" -> {
                    val n = webAccessCalls.incrementAndGet()
                    when (webAccessMode) {
                        "disabled" -> respondJson(ex, 200, """{"isWebAccessAllowed":false,"isDeviceConsentedForPCS":false}""")
                        "404_fallback" -> respondJson(ex, 404, """{"error":"not found"}""")
                        else -> {
                            val consented = n >= 2
                            respondJson(ex, 200, """{"isWebAccessAllowed":true,"isDeviceConsentedForPCS":$consented}""")
                        }
                    }
                }
                path == "/setup/ws/1/enableDeviceConsentForPCS" -> {
                    enableConsentCalls.incrementAndGet()
                    respondJson(ex, 200, """{"ok":true}""")
                }
                path == "/setup/ws/1/generateSessionIdToken" -> {
                    genTokenCalls.incrementAndGet()
                    respondJson(ex, 200, """{"sessionIdToken":"ok"}""")
                }
                path == "/setup/ws/1/requestPCS" -> {
                    val n = pcsCalls.incrementAndGet()
                    val obj = parseJsonObj(body)
                    assertEquals("iclouddrive", obj.str("appName"))
                    if (n == 1 && webAccessMode == "consent_then_success") {
                        assertEquals(true, obj.bool("derivedFromUserAction"))
                        respondJson(ex, 200, """{"status":"pending"}""")
                    } else {
                        respondJson(
                            ex,
                            200,
                            """{"status":"success"}""",
                            setCookies = listOf("X-APPLE-WEBAUTH-PCS-Documents=pcs_doc_cookie_ok; Path=/"),
                        )
                    }
                }
                else -> respondJson(ex, 404, "{}")
            }
        }
        server.start()
        try {
            val port = server.address.port
            val base = "http://127.0.0.1:$port"
            val secretStore = InMemoryICloudSecretStore()
            val http = ICloudHttp(hostPolicy = ICloudHostPolicy(allowInsecureLoopback = true))
            val session = ICloudSessionClient(
                http = http,
                secretStore = secretStore,
                serverId = "srv-adp",
                initialEndpoints = serverEndpoints(port),
                pcsPollDelayMs = 5L,
                maxPcsPollAttempts = 10,
            )
            val fixedFrameId = "11223344-aaaa-bbbb-cccc-556677889900"
            session.restoreFromSecrets(
                ICloudSessionSecrets(
                    trustToken = "tt",
                    cookies = mapOf("X-APPLE-WEBAUTH-TOKEN" to "stale_tok"),
                    frameId = fixedFrameId,
                    dsid = "555",
                    webservicesJson = """{"drivews":{"url":"$base/drivews","status":"active","pcsRequired":true}}""",
                ),
            )

            // 1. Validate on 401 + retry once
            val resp = session.executeAuthenticated(
                method = "GET",
                url = "$base/drivews/ping",
                pcsService = ICloudPcsService.DRIVE,
            )
            assertEquals(200, resp.status)
            assertEquals(1, validateCalls.get())
            assertEquals("refreshed_tok", secretStore.load("srv-adp")?.cookies?.get("X-APPLE-WEBAUTH-TOKEN"))

            // 2. Stale PCS cookies + HTTP 423 -> PCS_REQUIRED & clears stale cookies so renewal genuinely runs!
            session.restoreFromSecrets(
                session.snapshotSecrets().copy(
                    cookies = session.snapshotSecrets().cookies + ("X-APPLE-WEBAUTH-PCS-Documents" to "stale_expired_pcs"),
                ),
            )
            assertTrue(session.hasPcsCookies(ICloudPcsService.DRIVE))
            try {
                session.executeAuthenticated(
                    method = "GET",
                    url = "$base/drivews/ping",
                    pcsService = ICloudPcsService.DRIVE,
                )
                fail("Expected PCS_REQUIRED on HTTP 423")
            } catch (e: ICloudAuthException) {
                assertEquals(ICloudAuthErrorKind.PCS_REQUIRED, e.kind)
                assertEquals(ICloudPcsService.DRIVE, e.pcsService)
            }
            assertFalse("Stale PCS cookies must be cleared on 423", session.hasPcsCookies(ICloudPcsService.DRIVE))

            // 3. ADP consent + requestPCS polling with persistent auth-{frameId} clientId (R4!)
            val statusUpdates = CopyOnWriteArrayList<String>()
            session.acquirePcsCookies(ICloudPcsService.DRIVE) { statusUpdates.add(it) }
            assertEquals(1, enableConsentCalls.get())
            assertEquals(1, genTokenCalls.get())
            assertEquals(2, pcsCalls.get())
            assertTrue(session.hasPcsCookies(ICloudPcsService.DRIVE))
            assertEquals("pcs_doc_cookie_ok", secretStore.load("srv-adp")?.cookies?.get("X-APPLE-WEBAUTH-PCS-Documents"))
            assertTrue(adpClientIds.isNotEmpty())
            assertTrue(
                "R4: All ADP requests must use persistent clientId=auth-$fixedFrameId, got $adpClientIds",
                adpClientIds.all { it == "auth-$fixedFrameId" },
            )

            // 4. isWebAccessAllowed == false -> WEB_ACCESS_DISABLED
            webAccessMode = "disabled"
            try {
                session.acquirePcsCookies(ICloudPcsService.DRIVE)
                fail("Expected WEB_ACCESS_DISABLED")
            } catch (e: ICloudAuthException) {
                assertEquals(ICloudAuthErrorKind.WEB_ACCESS_DISABLED, e.kind)
            }

            // 5. requestWebAccessState 404 -> falls back directly to requestPCS
            webAccessMode = "404_fallback"
            pcsCalls.set(0)
            session.acquirePcsCookies(ICloudPcsService.DRIVE)
            assertEquals(1, pcsCalls.get())

            // 6. Invalidated session (removed server) MUST NOT re-persist secrets on late /validate 200!
            secretStore.delete("srv-adp")
            session.markInvalidated()
            session.validateSession()
            assertEquals(null, secretStore.load("srv-adp"))

            // 7. /validate returning 401 -> REAUTH_REQUIRED
            validateShouldFail = true
            try {
                session.validateSession()
                fail("Expected REAUTH_REQUIRED when /validate returns 401")
            } catch (e: ICloudAuthException) {
                assertEquals(ICloudAuthErrorKind.REAUTH_REQUIRED, e.kind)
            }
        } finally {
            server.stop(0)
        }
    }
}
