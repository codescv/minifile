package com.minifile.explorer.core.icloud

import com.minifile.explorer.core.diag.Diag
import com.minifile.explorer.core.diag.DiagnosticLogRedactor
import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.core.model.JsonValue
import com.minifile.explorer.core.model.Logger
import com.minifile.explorer.core.model.MiniJson
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.io.IOException
import java.util.Arrays
import java.util.Base64
import java.util.Locale
import java.util.UUID

sealed interface ICloudSignInStepResult {
    data class Needs2FA(
        val authState: ICloudAuthState,
        val pushRequested: Boolean,
        val regionSwitchedToChina: Boolean,
    ) : ICloudSignInStepResult

    data class Authenticated(
        val accountInfo: ICloudAccountInfo,
        val secrets: ICloudSessionSecrets,
        val resolvedDomain: String,
        val requiredPcsServices: List<ICloudPcsService>,
    ) : ICloudSignInStepResult
}

/**
 * Pure-JVM iCloud authentication, 2FA (Push + SMS), `.cn` domain redirect, session validation,
 * and ADP / PCS cookie acquisition client (spec §2.3 & §2.4).
 *
 * Never persists raw Apple ID passwords.
 */
class ICloudSessionClient(
    val http: ICloudHttp = ICloudHttp(),
    private val secretStore: ICloudSecretStore? = null,
    private val serverId: String? = null,
    initialEndpoints: ICloudEndpoints = ICloudEndpoints.GLOBAL,
    private val chinaEndpointsOverride: ICloudEndpoints? = null,
    private val logger: Logger = Logger.NOOP,
    private val pcsPollDelayMs: Long = 3_000L,
    private val maxPcsPollAttempts: Int = 100,
    private val onSessionUpdated: ((ICloudSessionSecrets, ICloudAccountInfo?) -> Unit)? = null,
) {
    private val stateLock = Any()
    private val validateMutex = Mutex()
    private val blockingValidateLock = Any()

    @Volatile
    private var invalidated = false

    fun markInvalidated() {
        invalidated = true
    }

    @Volatile
    var endpoints: ICloudEndpoints = initialEndpoints
        private set

    private var frameId: String = UUID.randomUUID().toString().lowercase(Locale.ROOT)
    private var trustToken: String = ""
    private var sessionToken: String = ""
    private var scnt: String = ""
    private var sessionId: String = ""
    private var authAttributes: String = ""
    private var accountCountry: String = ""
    private var dsid: String = ""
    private var webservicesJson: String = ""
    private var cookies: LinkedHashMap<String, String> = LinkedHashMap()

    @Volatile
    var accountInfo: ICloudAccountInfo = ICloudAccountInfo()
        private set

    fun restoreFromSecrets(secrets: ICloudSessionSecrets, region: ICloudRegion = ICloudRegion.AUTO) {
        synchronized(stateLock) {
            frameId = secrets.frameId.ifBlank { UUID.randomUUID().toString().lowercase(Locale.ROOT) }
            trustToken = secrets.trustToken
            sessionToken = secrets.sessionToken
            scnt = secrets.scnt
            sessionId = secrets.sessionId
            authAttributes = secrets.authAttributes
            accountCountry = secrets.accountCountry
            dsid = secrets.dsid
            webservicesJson = secrets.webservicesJson
            cookies = LinkedHashMap(secrets.cookies)
            val resolvedDomain = secrets.resolvedDomain
            if (resolvedDomain.equals(ICLOUD_DOMAIN_CHINA, ignoreCase = true)) {
                endpoints = chinaEndpointsOverride ?: ICloudEndpoints.CHINA_MAINLAND
            } else if (resolvedDomain.equals(ICLOUD_DOMAIN_GLOBAL, ignoreCase = true) && endpoints == ICloudEndpoints.CHINA_MAINLAND) {
                endpoints = ICloudEndpoints.GLOBAL
            } else if (region == ICloudRegion.CHINA_MAINLAND && chinaEndpointsOverride == null &&
                endpoints == ICloudEndpoints.GLOBAL
            ) {
                endpoints = ICloudEndpoints.CHINA_MAINLAND
            }
            val parsedWs = ICloudAccountInfo.parseWebservicesJson(webservicesJson)
            accountInfo = accountInfo.copy(
                dsid = dsid.ifBlank { accountInfo.dsid },
                webservices = parsedWs.ifEmpty { accountInfo.webservices },
            )
        }
    }

    fun snapshotSecrets(): ICloudSessionSecrets = synchronized(stateLock) {
        ICloudSessionSecrets(
            trustToken = trustToken,
            cookies = LinkedHashMap(cookies),
            sessionToken = sessionToken,
            scnt = scnt,
            sessionId = sessionId,
            authAttributes = authAttributes,
            accountCountry = accountCountry,
            frameId = frameId,
            webservicesJson = webservicesJson,
            dsid = dsid.ifBlank { accountInfo.dsid },
            resolvedDomain = endpoints.domainToUse,
        )
    }

    fun currentCookieHeader(): String = synchronized(stateLock) {
        ICloudHttp.serializeCookieJar(cookies)
    }

    fun currentDsid(): String = synchronized(stateLock) {
        dsid.ifBlank { accountInfo.dsid }
    }

    fun adpClientId(): String = synchronized(stateLock) {
        val fid = frameId.ifBlank {
            UUID.randomUUID().toString().lowercase(Locale.ROOT).also { frameId = it }
        }
        if (fid.startsWith("auth-")) fid else "auth-$fid"
    }

    fun webserviceUrl(wsKey: String): String? =
        accountInfo.webservice(wsKey)?.url?.takeIf { it.isNotBlank() }

    fun hasPcsCookies(service: ICloudPcsService): Boolean = synchronized(stateLock) {
        service.requiredCookies.all { name -> !cookies[name].isNullOrEmpty() }
    }

    fun missingPcsServices(): List<ICloudPcsService> {
        val info = accountInfo
        val missing = ArrayList<ICloudPcsService>()
        for (svc in ICloudPcsService.entries) {
            val ws = info.webservice(svc.wsKey)
            if (ws != null && ws.pcsRequired && !hasPcsCookies(svc)) {
                missing.add(svc)
            }
        }
        return missing
    }

    fun commonHeaders(
        contentType: String = "application/json",
        extra: Map<String, String> = emptyMap(),
    ): Map<String, String> {
        val ep = endpoints
        val map = LinkedHashMap<String, String>()
        if (contentType.isNotEmpty()) {
            map["Content-Type"] = contentType
        }
        map["Origin"] = ep.base
        map["Referer"] = "${ep.base}/"
        map["User-Agent"] = ICLOUD_USER_AGENT
        map.putAll(extra)
        return map
    }

    fun srpAuthHeaders(extra: Map<String, String> = emptyMap()): Map<String, String> {
        val ep = endpoints
        val snap = synchronized(stateLock) {
            if (frameId.isBlank()) frameId = UUID.randomUUID().toString().lowercase(Locale.ROOT)
            SrpHeaderSnap(
                frameTag = if (frameId.startsWith("auth-")) frameId else "auth-$frameId",
                authAttributes = authAttributes,
                scnt = scnt,
                sessionId = sessionId,
            )
        }
        val map = LinkedHashMap<String, String>()
        map["Accept"] = "application/json"
        map["Content-Type"] = "application/json"
        map["User-Agent"] = ICLOUD_USER_AGENT
        map["Origin"] = ep.authOrigin
        map["Referer"] = "${ep.authOrigin}/"
        map["X-Apple-Widget-Key"] = ICLOUD_WIDGET_KEY
        map["X-Apple-OAuth-Client-Id"] = ICLOUD_WIDGET_KEY
        map["X-Apple-OAuth-Client-Type"] = "firstPartyAuth"
        map["X-Apple-OAuth-Redirect-URI"] = ep.base
        map["X-Apple-OAuth-Require-Grant-Code"] = "true"
        map["X-Apple-OAuth-Response-Mode"] = "web_message"
        map["X-Apple-OAuth-Response-Type"] = "code"
        map["X-Apple-OAuth-State"] = snap.frameTag
        map["X-Apple-Frame-Id"] = snap.frameTag
        map["X-Requested-With"] = "XMLHttpRequest"
        map["X-Apple-Mandate-Security-Upgrade"] = "0"
        map["X-Apple-I-Require-UE"] = "true"
        map["X-Apple-I-FD-Client-Info"] =
            """{"U":"$ICLOUD_USER_AGENT","L":"en-US","Z":"GMT-05:00","V":"1.1","F":""}"""
        if (snap.authAttributes.isNotEmpty()) map["X-Apple-Auth-Attributes"] = snap.authAttributes
        if (snap.scnt.isNotEmpty()) map["scnt"] = snap.scnt
        if (snap.sessionId.isNotEmpty()) map["X-Apple-ID-Session-Id"] = snap.sessionId
        map.putAll(extra)
        return map
    }

    private data class SrpHeaderSnap(
        val frameTag: String,
        val authAttributes: String,
        val scnt: String,
        val sessionId: String,
    )

    fun absorbResponse(resp: ICloudHttpResponse) {
        if (!http.hostPolicy.isCookieEligible(resp.finalUrl)) return
        synchronized(stateLock) {
            ICloudHttp.mergeSetCookies(cookies, resp.setCookies())
            resp.header("X-Apple-ID-Account-Country")?.let { if (it.isNotEmpty()) accountCountry = it }
            resp.header("X-Apple-ID-Session-Id")?.let { if (it.isNotEmpty()) sessionId = it }
            resp.header("X-Apple-Session-Token")?.let { if (it.isNotEmpty()) sessionToken = it }
            resp.header("X-Apple-TwoSV-Trust-Token")?.let { if (it.isNotEmpty()) trustToken = it }
            resp.header("scnt")?.let { if (it.isNotEmpty()) scnt = it }
            resp.header("X-Apple-Auth-Attributes")?.let { if (it.isNotEmpty()) authAttributes = it }
        }
    }

    // =========================================================================
    // Steps 1–7: Interactive Sign-In, 2FA & .cn Domain Redirect
    // =========================================================================

    /**
     * Runs Steps 1–4 (and Step 7 if 2FA is not required).
     * Caller owns [password] and is responsible for zeroing it once sign-in finishes or cancels.
     */
    suspend fun beginSignIn(
        appleId: String,
        password: CharArray,
        region: ICloudRegion = ICloudRegion.AUTO,
    ): ICloudSignInStepResult {
        if (region == ICloudRegion.CHINA_MAINLAND) {
            endpoints = chinaEndpointsOverride ?: ICloudEndpoints.CHINA_MAINLAND
        }
        val normalizedId = appleId.trim().lowercase(Locale.ROOT)
        return runSrpStepsAndMaybeLogin(
            normalizedAppleId = normalizedId,
            password = password,
            allowDomainSwitch = true,
            regionSwitchedToChina = false,
        )
    }

    private suspend fun runSrpStepsAndMaybeLogin(
        normalizedAppleId: String,
        password: CharArray,
        allowDomainSwitch: Boolean,
        regionSwitchedToChina: Boolean,
    ): ICloudSignInStepResult {
        authStart()
        authFederate(normalizedAppleId)
        val (srpClient, initResp) = authSrpInitWithRetry(normalizedAppleId)

        val dec = Base64.getDecoder()
        val serverB = try {
            dec.decode(initResp.b)
        } catch (e: IllegalArgumentException) {
            throw ICloudAuthException(ICloudAuthErrorKind.NETWORK, "Invalid SRP server B encoding", cause = e)
        }
        val salt = try {
            dec.decode(initResp.salt)
        } catch (e: IllegalArgumentException) {
            throw ICloudAuthException(ICloudAuthErrorKind.NETWORK, "Invalid SRP salt encoding", cause = e)
        }

        val derivedKey = ICloudSrp.derivePassword(
            password = password,
            salt = salt,
            iterations = initResp.iteration,
            protocol = initResp.protocol,
        )
        val proof = try {
            srpClient.processChallenge(
                usernameBytes = normalizedAppleId.toByteArray(Charsets.UTF_8),
                derivedKey = derivedKey,
                salt = salt,
                serverBBytes = serverB,
            )
        } finally {
            Arrays.fill(derivedKey, 0.toByte())
        }

        val enc = Base64.getEncoder()
        val m1B64 = enc.encodeToString(proof.m1)
        val m2B64 = enc.encodeToString(proof.m2)
        Arrays.fill(proof.sessionKeyK, 0.toByte())

        return when (authSrpComplete(normalizedAppleId, m1B64, m2B64, initResp.c)) {
            SrpCompleteOutcome.OK -> completeAccountLogin(
                normalizedAppleId = normalizedAppleId,
                password = password,
                allowDomainSwitch = allowDomainSwitch,
            )

            SrpCompleteOutcome.NEEDS_2FA -> {
                prepare2FAState(regionSwitchedToChina = regionSwitchedToChina)
            }
        }
    }

    private suspend fun authStart() {
        val frameTag = adpClientId()
        val ep = endpoints
        val url = ICloudHttp.appendQuery(
            "${ep.auth}/authorize/signin",
            listOf(
                "frame_id" to frameTag,
                "language" to "en_US",
                "skVersion" to "7",
                "iframeId" to frameTag,
                "client_id" to ICLOUD_WIDGET_KEY,
                "redirect_uri" to ep.base,
                "response_type" to "code",
                "response_mode" to "web_message",
                "state" to frameTag,
                "authVersion" to "latest",
            ),
        )
        val resp = http.request(
            method = "GET",
            url = url,
            headers = mapOf("Accept" to "*/*", "User-Agent" to ICLOUD_USER_AGENT),
        )
        absorbResponse(resp)
        if (resp.status != 200) {
            Diag.breadcrumb(Diag.VFS) { "icloud_auth start_http status=${resp.status}" }
            throw ICloudAuthException(
                ICloudAuthErrorKind.NETWORK,
                AppI18n.current()[Str.ICLOUD_CONNECTION_ERROR],
            )
        }
    }

    private suspend fun authFederate(accountName: String) {
        val ep = endpoints
        val url = "${ep.auth}/federate?isRememberMeEnabled=true"
        val body = MiniJson.stringify(
            MiniJson.obj(
                "accountName" to JsonValue.Str(accountName),
                "rememberMe" to JsonValue.Bool(true),
            ),
        ).toByteArray(Charsets.UTF_8)
        val resp = http.request(
            method = "POST",
            url = url,
            headers = srpAuthHeaders(),
            bodyBytes = body,
        )
        absorbResponse(resp)
        if (resp.status != 200) {
            Diag.breadcrumb(Diag.VFS) { "icloud_auth federate_http status=${resp.status}" }
            throw ICloudAuthException(
                ICloudAuthErrorKind.NETWORK,
                AppI18n.current()[Str.ICLOUD_CONNECTION_ERROR],
            )
        }
    }

    private data class SrpInitResponse(
        val iteration: Int,
        val salt: String,
        val protocol: String,
        val b: String,
        val c: String,
    )

    private suspend fun authSrpInitWithRetry(accountName: String): Pair<ICloudSrp.Client, SrpInitResponse> {
        var retried = false
        while (true) {
            val srpClient = ICloudSrp.Client.createRandom()
            val aB64 = Base64.getEncoder().encodeToString(srpClient.getABytes())
            val body = MiniJson.stringify(
                MiniJson.obj(
                    "a" to JsonValue.Str(aB64),
                    "accountName" to JsonValue.Str(accountName),
                    "protocols" to JsonValue.Arr(listOf(JsonValue.Str("s2k"), JsonValue.Str("s2k_fo"))),
                ),
            ).toByteArray(Charsets.UTF_8)
            val resp = http.request(
                method = "POST",
                url = "${endpoints.auth}/signin/init",
                headers = srpAuthHeaders(),
                bodyBytes = body,
            )
            absorbResponse(resp)
            if (resp.status == 400 && !retried && isInitRefusedOnce900007(resp)) {
                retried = true
                continue
            }
            if (resp.status == 401 || resp.status == 403) {
                throw ICloudAuthException(
                    ICloudAuthErrorKind.INVALID_CREDENTIALS,
                    AppI18n.current()[Str.ICLOUD_INVALID_CREDENTIALS],
                )
            }
            if (resp.status != 200) {
                Diag.breadcrumb(Diag.VFS) { "icloud_auth srp_init_http status=${resp.status}" }
                throw ICloudAuthException(
                    ICloudAuthErrorKind.NETWORK,
                    AppI18n.current()[Str.ICLOUD_CONNECTION_ERROR],
                )
            }
            val obj = resp.parseJsonObjectOrNull()
                ?: throw ICloudAuthException(ICloudAuthErrorKind.NETWORK, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
            val iteration = obj.int("iteration", 0)
            val salt = obj.str("salt").orEmpty()
            val protocol = obj.str("protocol").orEmpty()
            val b = obj.str("b").orEmpty()
            val c = obj.str("c").orEmpty()
            if (iteration <= 0 || salt.isEmpty() || protocol.isEmpty() || b.isEmpty()) {
                throw ICloudAuthException(ICloudAuthErrorKind.NETWORK, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
            }
            return srpClient to SrpInitResponse(iteration, salt, protocol, b, c)
        }
    }

    private fun isInitRefusedOnce900007(resp: ICloudHttpResponse): Boolean {
        val obj = resp.parseJsonObjectOrNull() ?: return false
        val errors = obj.arr("serviceErrors")?.items ?: return false
        return errors.any { (it as? JsonValue.Obj)?.str("code") == "-900007" }
    }

    private enum class SrpCompleteOutcome { OK, NEEDS_2FA }

    private suspend fun authSrpComplete(
        accountName: String,
        m1Base64: String,
        m2Base64: String,
        c: String,
    ): SrpCompleteOutcome {
        val existingTrust = synchronized(stateLock) { trustToken }
        val trustTokensArr = if (existingTrust.isNotEmpty()) {
            JsonValue.Arr(listOf(JsonValue.Str(existingTrust)))
        } else {
            JsonValue.Arr(emptyList())
        }
        val body = MiniJson.stringify(
            MiniJson.obj(
                "accountName" to JsonValue.Str(accountName),
                "m1" to JsonValue.Str(m1Base64),
                "m2" to JsonValue.Str(m2Base64),
                "c" to JsonValue.Str(c),
                "rememberMe" to JsonValue.Bool(true),
                "trustTokens" to trustTokensArr,
            ),
        ).toByteArray(Charsets.UTF_8)

        val resp = http.request(
            method = "POST",
            url = "${endpoints.auth}/signin/complete?isRememberMeEnabled=true",
            headers = srpAuthHeaders(),
            bodyBytes = body,
        )
        absorbResponse(resp)
        return when (resp.status) {
            200 -> SrpCompleteOutcome.OK
            409 -> SrpCompleteOutcome.NEEDS_2FA
            412 -> {
                authRepairComplete()
                SrpCompleteOutcome.OK
            }
            401, 403 -> throw ICloudAuthException(
                ICloudAuthErrorKind.INVALID_CREDENTIALS,
                AppI18n.current()[Str.ICLOUD_INVALID_CREDENTIALS],
            )
            else -> {
                Diag.breadcrumb(Diag.VFS) { "icloud_auth srp_complete_http status=${resp.status}" }
                throw ICloudAuthException(
                    ICloudAuthErrorKind.NETWORK,
                    AppI18n.current()[Str.ICLOUD_REQUEST_FAILED],
                )
            }
        }
    }

    private suspend fun authRepairComplete() {
        val resp = http.request(
            method = "POST",
            url = "${endpoints.auth}/repair/complete",
            headers = srpAuthHeaders(),
            bodyBytes = "{}".toByteArray(Charsets.UTF_8),
        )
        absorbResponse(resp)
        if (resp.status != 200) {
            Diag.breadcrumb(Diag.VFS) { "icloud_auth repair_http status=${resp.status}" }
            throw ICloudAuthException(
                ICloudAuthErrorKind.NETWORK,
                AppI18n.current()[Str.ICLOUD_REQUEST_FAILED],
            )
        }
    }

    private suspend fun prepare2FAState(regionSwitchedToChina: Boolean): ICloudSignInStepResult.Needs2FA {
        val authState = runCatching { fetchAuthState() }.getOrElse {
            if (it is ICloudAuthException) throw it
            ICloudAuthState(
                trustedPhoneNumbers = emptyList(),
                noTrustedDevices = false,
                authenticationType = "hsa2",
                hsa2Account = true,
                hasFsaChallenge = false,
            )
        }
        if (authState.hasFsaChallenge && authState.trustedPhoneNumbers.isEmpty() && authState.noTrustedDevices) {
            throw ICloudAuthException(
                ICloudAuthErrorKind.FIDO2_UNSUPPORTED,
                AppI18n.current()[Str.ICLOUD_FIDO2_UNSUPPORTED],
            )
        }
        val pushRequested = if (!authState.noTrustedDevices) {
            runCatching { requestPushNotification() }.isSuccess
        } else {
            false
        }
        return ICloudSignInStepResult.Needs2FA(
            authState = authState,
            pushRequested = pushRequested,
            regionSwitchedToChina = regionSwitchedToChina,
        )
    }

    suspend fun fetchAuthState(): ICloudAuthState {
        val resp = http.request(
            method = "GET",
            url = endpoints.auth,
            headers = srpAuthHeaders(),
        )
        absorbResponse(resp)
        if (resp.status !in 200..299) {
            Diag.breadcrumb(Diag.VFS) { "icloud_auth state_http status=${resp.status}" }
            throw ICloudAuthException(ICloudAuthErrorKind.NETWORK, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
        }
        val root = resp.parseJsonObjectOrNull()
            ?: throw ICloudAuthException(ICloudAuthErrorKind.NETWORK, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
        val hasFsaChallenge = root.entries.containsKey("fsaChallenge") && root.entries["fsaChallenge"] != JsonValue.Null
        val effective = if (root.str("authenticationType").isNullOrEmpty() && root.obj("phoneNumberVerification") != null) {
            root.obj("phoneNumberVerification")!!
        } else {
            root
        }
        val phones = ArrayList<TrustedPhoneNumber>()
        effective.arr("trustedPhoneNumbers")?.items?.forEach { item ->
            val obj = item as? JsonValue.Obj ?: return@forEach
            phones.add(parseTrustedPhone(obj))
        }
        if (phones.isEmpty()) {
            effective.obj("trustedPhoneNumber")?.let { phones.add(parseTrustedPhone(it)) }
        }
        val noTrusted = effective.bool("noTrustedDevices", false)
        val authType = effective.str("authenticationType").orEmpty()
        val hsa2 = effective.bool("hsa2Account", false)
        if (hasFsaChallenge && phones.isEmpty() && noTrusted) {
            throw ICloudAuthException(
                ICloudAuthErrorKind.FIDO2_UNSUPPORTED,
                AppI18n.current()[Str.ICLOUD_FIDO2_UNSUPPORTED],
            )
        }
        return ICloudAuthState(
            trustedPhoneNumbers = phones,
            noTrustedDevices = noTrusted,
            authenticationType = authType,
            hsa2Account = hsa2,
            hasFsaChallenge = hasFsaChallenge,
        )
    }

    private fun parseTrustedPhone(obj: JsonValue.Obj): TrustedPhoneNumber = TrustedPhoneNumber(
        id = obj.int("id", 0),
        numberWithDialCode = obj.str("numberWithDialCode").orEmpty(),
        obfuscatedNumber = obj.str("obfuscatedNumber").orEmpty(),
        pushMode = obj.str("pushMode").orEmpty().ifBlank { "sms" },
    )

    suspend fun requestPushNotification() {
        val resp = http.request(
            method = "PUT",
            url = "${endpoints.auth}/verify/trusteddevice/securitycode",
            headers = srpAuthHeaders(),
            bodyBytes = ByteArray(0),
        )
        absorbResponse(resp)
    }

    suspend fun requestSmsCode(phoneId: Int, mode: String = "sms") {
        val body = MiniJson.stringify(
            MiniJson.obj(
                "phoneNumber" to MiniJson.obj("id" to JsonValue.Num(phoneId)),
                "mode" to JsonValue.Str(mode.ifBlank { "sms" }),
            ),
        ).toByteArray(Charsets.UTF_8)
        val resp = http.request(
            method = "PUT",
            url = "${endpoints.auth}/verify/phone",
            headers = srpAuthHeaders(),
            bodyBytes = body,
        )
        absorbResponse(resp)
        if (resp.status !in 200..299) {
            Diag.breadcrumb(Diag.VFS) { "icloud_auth sms_http status=${resp.status}" }
            throw ICloudAuthException(
                ICloudAuthErrorKind.NETWORK,
                AppI18n.current()[Str.ICLOUD_REQUEST_FAILED],
            )
        }
    }

    suspend fun verify2FACode(
        code: String,
        appleId: String,
        password: CharArray?,
        smsPhoneId: Int? = null,
        smsMode: String? = null,
        allowDomainSwitch: Boolean = true,
    ): ICloudSignInStepResult {
        val cleanCode = code.trim()
        val url: String
        val bodyObj: JsonValue.Obj
        if (smsPhoneId != null) {
            url = "${endpoints.auth}/verify/phone/securitycode"
            bodyObj = MiniJson.obj(
                "securityCode" to MiniJson.obj("code" to JsonValue.Str(cleanCode)),
                "phoneNumber" to MiniJson.obj("id" to JsonValue.Num(smsPhoneId)),
                "mode" to JsonValue.Str(smsMode?.ifBlank { "sms" } ?: "sms"),
            )
        } else {
            url = "${endpoints.auth}/verify/trusteddevice/securitycode"
            bodyObj = MiniJson.obj(
                "securityCode" to MiniJson.obj("code" to JsonValue.Str(cleanCode)),
            )
        }

        val resp = http.request(
            method = "POST",
            url = url,
            headers = srpAuthHeaders(),
            bodyBytes = MiniJson.stringify(bodyObj).toByteArray(Charsets.UTF_8),
        )
        absorbResponse(resp)

        if (!is2FAVerificationAccepted(resp)) {
            throw ICloudAuthException(
                ICloudAuthErrorKind.INVALID_2FA_CODE,
                AppI18n.current()[Str.ICLOUD_INVALID_2FA_CODE],
            )
        }

        trustSession()
        return completeAccountLogin(
            normalizedAppleId = appleId.trim().lowercase(Locale.ROOT),
            password = password,
            allowDomainSwitch = allowDomainSwitch,
        )
    }

    /**
     * Mid-2026 Apple 409 quirk: code validation is accepted if:
     * - `2xx` and `securityCode.valid != false`, OR
     * - `409` and (`X-Apple-Session-Token` non-empty OR (`securityCode.valid == true` and not locked/tooMany)).
     */
    private fun is2FAVerificationAccepted(resp: ICloudHttpResponse): Boolean {
        val obj = resp.parseJsonObjectOrNull()
        val secCodeObj = obj?.obj("securityCode")
        val validField = secCodeObj?.entries?.get("valid") as? JsonValue.Bool
        val tooMany = secCodeObj?.bool("tooManyCodesValidated", false) == true
        val locked = secCodeObj?.bool("securityCodeLocked", false) == true

        if (resp.status in 200..299) {
            return validField?.value != false && !tooMany && !locked
        }
        if (resp.status == 409) {
            val hasSessionToken = !resp.header("X-Apple-Session-Token").isNullOrBlank()
            if (hasSessionToken) return true
            if (validField?.value == true && !tooMany && !locked) return true
        }
        return false
    }

    private suspend fun trustSession() {
        val resp = http.request(
            method = "GET",
            url = "${endpoints.auth}/2sv/trust",
            headers = srpAuthHeaders(),
        )
        absorbResponse(resp)
        if (resp.status !in 200..299) {
            Diag.breadcrumb(Diag.VFS) { "icloud_auth trust_http status=${resp.status}" }
            throw ICloudAuthException(
                ICloudAuthErrorKind.NETWORK,
                AppI18n.current()[Str.ICLOUD_REQUEST_FAILED],
            )
        }
    }

    private suspend fun completeAccountLogin(
        normalizedAppleId: String,
        password: CharArray?,
        allowDomainSwitch: Boolean,
    ): ICloudSignInStepResult {
        val (country, webAuthTok, trustTok) = synchronized(stateLock) {
            Triple(accountCountry, sessionToken, trustToken)
        }
        val body = MiniJson.stringify(
            MiniJson.obj(
                "accountCountryCode" to JsonValue.Str(country),
                "dsWebAuthToken" to JsonValue.Str(webAuthTok),
                "extended_login" to JsonValue.Bool(true),
                "trustToken" to JsonValue.Str(trustTok),
            ),
        ).toByteArray(Charsets.UTF_8)

        val resp = http.request(
            method = "POST",
            url = "${endpoints.setup}/accountLogin",
            headers = commonHeaders(),
            bodyBytes = body,
            cookieHeader = currentCookieHeader(),
            includeCookies = true,
        )
        absorbResponse(resp)

        val obj = resp.parseJsonObjectOrNull()
        val domainToUse = obj?.str("domainToUse")?.trim().orEmpty()

        if (resp.status == 302 || (resp.status == 200 && domainToUse.isNotEmpty())) {
            if (!domainToUse.equals(ICLOUD_DOMAIN_CHINA, ignoreCase = true)) {
                throw ICloudAuthException(
                    ICloudAuthErrorKind.UNTRUSTED_HOST,
                    "Unsupported iCloud domainToUse: $domainToUse",
                )
            }
            if (!allowDomainSwitch) {
                throw ICloudAuthException(
                    ICloudAuthErrorKind.NETWORK,
                    "Repeated iCloud domain switch redirect",
                )
            }
            if (password == null || password.isEmpty()) {
                throw ICloudAuthException(
                    ICloudAuthErrorKind.REAUTH_REQUIRED,
                    AppI18n.current()[Str.ICLOUD_SESSION_EXPIRED],
                )
            }
            switchToChinaMainlandKeepingTrustToken()
            return runSrpStepsAndMaybeLogin(
                normalizedAppleId = normalizedAppleId,
                password = password,
                allowDomainSwitch = false,
                regionSwitchedToChina = true,
            )
        }

        if (resp.status != 200 || obj == null) {
            if (resp.status == 401 || resp.status == 421) {
                throw ICloudAuthException(
                    ICloudAuthErrorKind.REAUTH_REQUIRED,
                    AppI18n.current()[Str.ICLOUD_SESSION_EXPIRED],
                )
            }
            Diag.breadcrumb(Diag.VFS) { "icloud_auth account_login_http status=${resp.status}" }
            throw ICloudAuthException(
                ICloudAuthErrorKind.NETWORK,
                AppI18n.current()[Str.ICLOUD_REQUEST_FAILED],
            )
        }

        applyAccountInfoJson(obj)
        val snap = snapshotSecrets()
        persistSecretsIfBound(snap)
        return ICloudSignInStepResult.Authenticated(
            accountInfo = accountInfo,
            secrets = snap,
            resolvedDomain = endpoints.domainToUse,
            requiredPcsServices = missingPcsServices(),
        )
    }

    private fun switchToChinaMainlandKeepingTrustToken() {
        synchronized(stateLock) {
            val preservedTrust = trustToken
            endpoints = chinaEndpointsOverride ?: ICloudEndpoints.CHINA_MAINLAND
            cookies.clear()
            accountInfo = ICloudAccountInfo()
            sessionToken = ""
            scnt = ""
            sessionId = ""
            authAttributes = ""
            webservicesJson = ""
            dsid = ""
            frameId = UUID.randomUUID().toString().lowercase(Locale.ROOT)
            trustToken = preservedTrust
        }
    }

    private fun applyAccountInfoJson(obj: JsonValue.Obj) {
        val parsed = ICloudAccountInfo.parse(obj)
        val wsRaw = obj.obj("webservices")?.let { MiniJson.stringify(it) }.orEmpty()
        synchronized(stateLock) {
            if (parsed.dsid.isNotEmpty()) dsid = parsed.dsid
            if (wsRaw.isNotEmpty()) webservicesJson = wsRaw
            accountInfo = if (parsed.webservices.isEmpty() && accountInfo.webservices.isNotEmpty()) {
                parsed.copy(webservices = accountInfo.webservices)
            } else {
                parsed
            }
        }
    }

    private fun persistSecretsIfBound(secrets: ICloudSessionSecrets) {
        if (invalidated) return
        val sid = serverId
        if (sid != null && secretStore != null) {
            secretStore.save(sid, secrets)
        }
        onSessionUpdated?.invoke(secrets, accountInfo)
    }

    // =========================================================================
    // Step 8: Session Validation & Re-auth Recovery
    // =========================================================================

    suspend fun validateSession(): Boolean = validateMutex.withLock {
        val resp = http.request(
            method = "POST",
            url = "${endpoints.setup}/validate",
            headers = commonHeaders(),
            bodyBytes = ByteArray(0),
            cookieHeader = currentCookieHeader(),
            includeCookies = true,
        )
        absorbResponse(resp)
        if (resp.status == 200) {
            resp.parseJsonObjectOrNull()?.let(::applyAccountInfoJson)
            persistSecretsIfBound(snapshotSecrets())
            return@withLock true
        }
        if (resp.status == 401 || resp.status == 421) {
            throw ICloudAuthException(
                ICloudAuthErrorKind.REAUTH_REQUIRED,
                AppI18n.current()[Str.ICLOUD_SESSION_EXPIRED],
            )
        }
        Diag.breadcrumb(Diag.VFS) { "icloud_auth validate_http status=${resp.status}" }
        throw ICloudAuthException(
            ICloudAuthErrorKind.NETWORK,
            AppI18n.current()[Str.ICLOUD_REQUEST_FAILED],
        )
    }

    fun validateSessionBlocking(): Boolean = synchronized(blockingValidateLock) {
        val resp = http.executeSingleBlocking(
            method = "POST",
            url = "${endpoints.setup}/validate",
            headers = commonHeaders(),
            bodyBytes = ByteArray(0),
            cookieHeader = currentCookieHeader(),
            includeCookies = true,
        )
        absorbResponse(resp)
        if (resp.status == 200) {
            resp.parseJsonObjectOrNull()?.let(::applyAccountInfoJson)
            persistSecretsIfBound(snapshotSecrets())
            return true
        }
        if (resp.status == 401 || resp.status == 421) {
            throw ICloudAuthException(
                ICloudAuthErrorKind.REAUTH_REQUIRED,
                AppI18n.current()[Str.ICLOUD_SESSION_EXPIRED],
            )
        }
        Diag.breadcrumb(Diag.VFS) { "icloud_auth validate_http status=${resp.status}" }
        throw ICloudAuthException(
            ICloudAuthErrorKind.NETWORK,
            AppI18n.current()[Str.ICLOUD_REQUEST_FAILED],
        )
    }

    // =========================================================================
    // §2.4: Advanced Data Protection (ADP / PCS) Consent & Cookie Acquisition
    // =========================================================================

    fun clearPcsCookies(service: ICloudPcsService) {
        synchronized(stateLock) {
            for (name in service.requiredCookies) {
                cookies.remove(name)
            }
        }
    }

    suspend fun acquirePcsCookies(
        service: ICloudPcsService,
        onStatus: (String) -> Unit = {},
    ) {
        // Drop any stale/expired PCS cookies so renewal requires fresh Set-Cookie from Apple
        clearPcsCookies(service)
        val workflowUuid = UUID.randomUUID().toString().uppercase(Locale.ROOT)
        val clientId = adpClientId() // R4: persistent auth-{frameId}
        val currentDsid = currentDsid()
        val query = buildList {
            add("clientBuildNumber" to "2522Project44")
            add("clientMasteringNumber" to "2522B2")
            add("clientId" to clientId)
            if (currentDsid.isNotEmpty()) {
                add("dsid" to currentDsid)
            }
        }
        val pcsHeaders = commonHeaders(contentType = "text/plain;charset=UTF-8")

        suspend fun callSetup(method: String, path: String, body: JsonValue.Obj?): ICloudHttpResponse {
            val url = ICloudHttp.appendQuery("${endpoints.setup}/$path", query)
            val bytes = body?.let { MiniJson.stringify(it).toByteArray(Charsets.UTF_8) }
            val resp = http.request(
                method = method,
                url = url,
                headers = pcsHeaders,
                bodyBytes = bytes,
                cookieHeader = currentCookieHeader(),
                includeCookies = true,
            )
            absorbResponse(resp)
            return resp
        }

        // Step 1–2: requestWebAccessState (with 404/400 fallback directly to requestPCS)
        val workflowBody = MiniJson.obj("workflowUuid" to JsonValue.Str(workflowUuid))
        val stateResp = callSetup("POST", "requestWebAccessState", workflowBody)
        if (stateResp.status == 200) {
            var stateJson = stateResp.parseJsonObjectOrNull()
            if (stateJson != null) {
                val allowedField = stateJson.entries["isWebAccessAllowed"] as? JsonValue.Bool
                if (allowedField?.value == false) {
                    throw ICloudAuthException(
                        ICloudAuthErrorKind.WEB_ACCESS_DISABLED,
                        AppI18n.current()[Str.ICLOUD_WEB_ACCESS_DISABLED],
                        pcsService = service,
                    )
                }
                var consented = stateJson.bool("isDeviceConsentedForPCS", true)
                if (!consented) {
                    callSetup("POST", "enableDeviceConsentForPCS", workflowBody)
                    onStatus(AppI18n.current()[Str.ICLOUD_WAITING_APPROVAL])
                    var attempts = 0
                    while (!consented && attempts < maxPcsPollAttempts) {
                        delay(pcsPollDelayMs)
                        attempts++
                        val pollResp = callSetup("POST", "requestWebAccessState", workflowBody)
                        if (pollResp.status == 200) {
                            stateJson = pollResp.parseJsonObjectOrNull()
                            if (stateJson != null) {
                                val allowed = stateJson.entries["isWebAccessAllowed"] as? JsonValue.Bool
                                if (allowed?.value == false) {
                                    throw ICloudAuthException(
                                        ICloudAuthErrorKind.WEB_ACCESS_DISABLED,
                                        AppI18n.current()[Str.ICLOUD_WEB_ACCESS_DISABLED],
                                        pcsService = service,
                                    )
                                }
                                consented = stateJson.bool("isDeviceConsentedForPCS", false)
                            }
                        }
                    }
                    if (!consented) {
                        throw ICloudAuthException(
                            ICloudAuthErrorKind.PCS_REQUIRED,
                            AppI18n.current()[Str.ICLOUD_ADP_DESC],
                            pcsService = service,
                        )
                    }
                }
                runCatching { callSetup("GET", "generateSessionIdToken", null) }
            }
        } else if (stateResp.status == 401 || stateResp.status == 421) {
            throw ICloudAuthException(
                ICloudAuthErrorKind.REAUTH_REQUIRED,
                AppI18n.current()[Str.ICLOUD_SESSION_EXPIRED],
            )
        } else if (stateResp.status != 404 && stateResp.status != 400) {
            throw ICloudAuthException(
                ICloudAuthErrorKind.PCS_REQUIRED,
                AppI18n.current()[Str.ICLOUD_ADP_DESC],
                pcsService = service,
            )
        }

        // Step 3: Poll requestPCS until status == "success" AND required PCS cookies are present
        onStatus(AppI18n.current()[Str.ICLOUD_WAITING_APPROVAL])
        for (attempt in 0 until maxPcsPollAttempts) {
            val reqBody = MiniJson.obj(
                "appName" to JsonValue.Str(service.appName),
                "derivedFromUserAction" to JsonValue.Bool(attempt == 0),
                "isFinalAttempt" to JsonValue.Bool(false),
                "workflowUuid" to JsonValue.Str(workflowUuid),
            )
            val pcsResp = callSetup("POST", "requestPCS", reqBody)
            if (pcsResp.status == 401 || pcsResp.status == 421) {
                throw ICloudAuthException(
                    ICloudAuthErrorKind.REAUTH_REQUIRED,
                    AppI18n.current()[Str.ICLOUD_SESSION_EXPIRED],
                )
            }
            if (pcsResp.status in 200..299) {
                val json = pcsResp.parseJsonObjectOrNull()
                val statusStr = json?.str("status").orEmpty()
                if (statusStr.equals("success", ignoreCase = true) && hasPcsCookies(service)) {
                    persistSecretsIfBound(snapshotSecrets())
                    return
                }
            }
            if (attempt + 1 < maxPcsPollAttempts) {
                delay(pcsPollDelayMs)
            }
        }

        throw ICloudAuthException(
            ICloudAuthErrorKind.PCS_REQUIRED,
            AppI18n.current()[Str.ICLOUD_ADP_DESC],
            pcsService = service,
        )
    }

    // =========================================================================
    // Authenticated Webservice Execution Helpers (401/421 -> /validate, 423 -> PCS)
    // =========================================================================

    suspend fun executeAuthenticated(
        method: String,
        url: String,
        contentType: String = "application/json",
        bodyBytes: ByteArray? = null,
        idempotentRead: Boolean = false,
        pcsService: ICloudPcsService? = null,
        extraHeaders: Map<String, String> = emptyMap(),
    ): ICloudHttpResponse {
        var validatedOnce = false
        while (true) {
            val headers = commonHeaders(contentType = contentType, extra = extraHeaders)
            val resp = if (idempotentRead) {
                http.requestIdempotentWithRetry(
                    method = method,
                    url = url,
                    headers = headers,
                    bodyBytes = bodyBytes,
                    cookieHeader = currentCookieHeader(),
                    includeCookies = true,
                    onResponse = ::absorbResponse,
                )
            } else {
                http.request(
                    method = method,
                    url = url,
                    headers = headers,
                    bodyBytes = bodyBytes,
                    cookieHeader = currentCookieHeader(),
                    includeCookies = true,
                ).also(::absorbResponse)
            }

            if ((resp.status == 401 || resp.status == 421) && !validatedOnce) {
                validatedOnce = true
                validateSession()
                continue
            }
            if (resp.status == 401 || resp.status == 421) {
                throw ICloudAuthException(
                    ICloudAuthErrorKind.REAUTH_REQUIRED,
                    AppI18n.current()[Str.ICLOUD_SESSION_EXPIRED],
                )
            }
            if (resp.status == 423) {
                pcsService?.let(::clearPcsCookies)
                throw ICloudAuthException(
                    ICloudAuthErrorKind.PCS_REQUIRED,
                    AppI18n.current()[Str.ICLOUD_PCS_REQUIRED_MSG],
                    pcsService = pcsService,
                )
            }
            return resp
        }
    }

    fun executeAuthenticatedBlocking(
        method: String,
        url: String,
        contentType: String = "application/json",
        bodyBytes: ByteArray? = null,
        idempotentRead: Boolean = false,
        pcsService: ICloudPcsService? = null,
        extraHeaders: Map<String, String> = emptyMap(),
    ): ICloudHttpResponse {
        var validatedOnce = false
        while (true) {
            val headers = commonHeaders(contentType = contentType, extra = extraHeaders)
            val resp = if (idempotentRead) {
                http.executeIdempotentBlockingWithRetry(
                    method = method,
                    url = url,
                    headers = headers,
                    bodyBytes = bodyBytes,
                    cookieHeader = currentCookieHeader(),
                    includeCookies = true,
                    onResponse = ::absorbResponse,
                )
            } else {
                http.executeSingleBlocking(
                    method = method,
                    url = url,
                    headers = headers,
                    bodyBytes = bodyBytes,
                    cookieHeader = currentCookieHeader(),
                    includeCookies = true,
                ).also(::absorbResponse)
            }

            if ((resp.status == 401 || resp.status == 421) && !validatedOnce) {
                validatedOnce = true
                validateSessionBlocking()
                continue
            }
            if (resp.status == 401 || resp.status == 421) {
                throw ICloudAuthException(
                    ICloudAuthErrorKind.REAUTH_REQUIRED,
                    AppI18n.current()[Str.ICLOUD_SESSION_EXPIRED],
                )
            }
            if (resp.status == 423) {
                pcsService?.let(::clearPcsCookies)
                throw ICloudAuthException(
                    ICloudAuthErrorKind.PCS_REQUIRED,
                    AppI18n.current()[Str.ICLOUD_PCS_REQUIRED_MSG],
                    pcsService = pcsService,
                )
            }
            return resp
        }
    }

    /**
     * Best-effort quota check (`GET {setup}/storageUsageInfo`), fail-soft returning null on error.
     */
    suspend fun fetchStorageQuota(): Pair<Long, Long>? {
        return try {
            val resp = executeAuthenticated(
                method = "GET",
                url = "${endpoints.setup}/storageUsageInfo",
                idempotentRead = true,
            )
            if (resp.status !in 200..299) return null
            val root = resp.parseJsonObjectOrNull() ?: return null
            val usageObj = root.obj("storageUsageInfo") ?: root
            val total = usageObj.long("totalStorageInBytes", -1L)
            val used = usageObj.long("usedStorageInBytes", -1L)
            if (total <= 0L || used < 0L) return null
            total to (total - used).coerceAtLeast(0L)
        } catch (auth: ICloudAuthException) {
            logger.log("ICloudSession", "storageUsageInfo skipped: ${DiagnosticLogRedactor.redact(auth.message)}", null)
            null
        } catch (_: Exception) {
            null
        }
    }
}
