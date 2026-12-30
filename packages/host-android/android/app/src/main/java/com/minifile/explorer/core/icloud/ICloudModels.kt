package com.minifile.explorer.core.icloud

import com.minifile.explorer.core.diag.Diag
import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.core.model.JsonValue
import com.minifile.explorer.core.model.MiniJson
import com.minifile.explorer.core.vfs.EmptyFileUnsupportedException
import com.minifile.explorer.core.vfs.NameValidation
import com.minifile.explorer.core.vfs.PathUtils
import com.minifile.explorer.core.vfs.VfsPath
import java.io.IOException
import java.net.ConnectException
import java.net.SocketException
import java.net.SocketTimeoutException
import java.net.URI
import java.net.UnknownHostException
import java.text.Normalizer
import java.util.Locale
import javax.net.ssl.SSLException

const val ICLOUD_WIDGET_KEY = "d39ba9916b7251055b22c7f910e2ea796ee65e98b2ddecea8f5dde8d9d1a815d"
const val ICLOUD_USER_AGENT =
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3.1 Safari/605.1.15"

const val ICLOUD_DOMAIN_GLOBAL = "iCloud.com"
const val ICLOUD_DOMAIN_CHINA = "iCloud.com.cn"

const val ICLOUD_ROOT_DRIVE = "iCloud Drive"
const val ICLOUD_ROOT_PHOTOS = "iCloud Photos"
const val ICLOUD_PHOTOS_PERSONAL = "Personal Library"
const val ICLOUD_PHOTOS_SHARED_LIBRARY = "Shared Library"
const val ICLOUD_PHOTOS_SHARED_ALBUMS = "Shared Albums"

enum class ICloudRegion {
    AUTO,
    GLOBAL,
    CHINA_MAINLAND,
}

data class ICloudEndpoints(
    val base: String,
    val setup: String,
    val auth: String,
    val authOrigin: String,
    val domainToUse: String,
) {
    val isChinaMainland: Boolean
        get() = domainToUse.equals(ICLOUD_DOMAIN_CHINA, ignoreCase = true)

    companion object {
        val GLOBAL = ICloudEndpoints(
            base = "https://www.icloud.com",
            setup = "https://setup.icloud.com/setup/ws/1",
            auth = "https://idmsa.apple.com/appleauth/auth",
            authOrigin = "https://idmsa.apple.com",
            domainToUse = ICLOUD_DOMAIN_GLOBAL,
        )

        val CHINA_MAINLAND = ICloudEndpoints(
            base = "https://www.icloud.com.cn",
            setup = "https://setup.icloud.com.cn/setup/ws/1",
            auth = "https://idmsa.apple.com.cn/appleauth/auth",
            authOrigin = "https://idmsa.apple.com.cn",
            domainToUse = ICLOUD_DOMAIN_CHINA,
        )

        fun forDomain(domain: String?): ICloudEndpoints =
            if (domain.equals(ICLOUD_DOMAIN_CHINA, ignoreCase = true)) CHINA_MAINLAND else GLOBAL

        fun forRegion(region: ICloudRegion): ICloudEndpoints =
            if (region == ICloudRegion.CHINA_MAINLAND) CHINA_MAINLAND else GLOBAL
    }
}

/**
 * Mandatory host allowlist and cookie-scoping policy for all Apple / iCloud URLs (spec §2.1, B7).
 */
class ICloudHostPolicy(
    val allowInsecureLoopback: Boolean = false,
    private val contentOnlyLoopbackAuthorities: Set<String> = emptySet(),
) {
    companion object {
        val DEFAULT = ICloudHostPolicy(allowInsecureLoopback = false)

        private val COOKIE_ELIGIBLE_SUFFIXES = listOf(
            "icloud.com",
            "icloud.com.cn",
            "apple.com",
            "apple.com.cn",
        )

        private val CONTENT_CDN_SUFFIXES = listOf(
            "icloud-content.com",
            "icloud-content.com.cn",
        )

        private val LOOPBACK_HOSTS = setOf("127.0.0.1", "localhost", "::1", "[::1]")

        /**
         * Percent-encodes illegal RFC 3986 characters (e.g. `{`, `}`, spaces, `|`, `^`, `` ` ``,
         * `[`, `]` in path/query) that Apple's CloudKit CDN `downloadURL` templates like `.../${f}?o=...`
         * contain, so `java.net.URI` and Android `MediaPlayer` accept them cleanly (B6).
         */
        fun sanitizeUrlForUri(rawUrl: String): String {
            val trimmed = rawUrl.trim()
            val schemeEnd = trimmed.indexOf("://")
            val pathStart = if (schemeEnd >= 0) {
                val slash = trimmed.indexOf('/', schemeEnd + 3)
                val q = trimmed.indexOf('?', schemeEnd + 3)
                when {
                    slash >= 0 && q >= 0 -> minOf(slash, q)
                    slash >= 0 -> slash
                    q >= 0 -> q
                    else -> trimmed.length
                }
            } else {
                0
            }
            val sb = StringBuilder(trimmed.length + 16)
            sb.append(trimmed, 0, pathStart)
            for (i in pathStart until trimmed.length) {
                when (val ch = trimmed[i]) {
                    '{' -> sb.append("%7B")
                    '}' -> sb.append("%7D")
                    ' ' -> sb.append("%20")
                    '|' -> sb.append("%7C")
                    '^' -> sb.append("%5E")
                    '`' -> sb.append("%60")
                    '[' -> sb.append("%5B")
                    ']' -> sb.append("%5D")
                    '"' -> sb.append("%22")
                    '<' -> sb.append("%3C")
                    '>' -> sb.append("%3E")
                    '\\' -> sb.append("%5C")
                    else -> sb.append(ch)
                }
            }
            return sb.toString()
        }
    }

    fun validate(rawUrl: String): URI {
        val sanitized = sanitizeUrlForUri(rawUrl)
        val uri = try {
            URI(sanitized)
        } catch (e: Exception) {
            throw ICloudAuthException(
                kind = ICloudAuthErrorKind.UNTRUSTED_HOST,
                message = AppI18n.current()[Str.ICLOUD_CONNECTION_ERROR],
                cause = e,
            )
        }
        val scheme = uri.scheme?.lowercase(Locale.ROOT)
        val host = uri.host?.lowercase(Locale.ROOT)?.trimEnd('.')
            ?: throw ICloudAuthException(
                kind = ICloudAuthErrorKind.UNTRUSTED_HOST,
                message = AppI18n.current()[Str.ICLOUD_CONNECTION_ERROR],
            )

        if (allowInsecureLoopback && host in LOOPBACK_HOSTS) {
            if (scheme != "http" && scheme != "https") {
                throw ICloudAuthException(
                    kind = ICloudAuthErrorKind.UNTRUSTED_HOST,
                    message = AppI18n.current()[Str.ICLOUD_CONNECTION_ERROR],
                )
            }
            return uri
        }

        if (scheme != "https") {
            throw ICloudAuthException(
                kind = ICloudAuthErrorKind.UNTRUSTED_HOST,
                message = AppI18n.current()[Str.ICLOUD_CONNECTION_ERROR],
            )
        }

        if (!matchesAnySuffix(host, COOKIE_ELIGIBLE_SUFFIXES) && !matchesAnySuffix(host, CONTENT_CDN_SUFFIXES)) {
            throw ICloudAuthException(
                kind = ICloudAuthErrorKind.UNTRUSTED_HOST,
                message = AppI18n.current()[Str.ICLOUD_CONNECTION_ERROR],
            )
        }
        return uri
    }

    fun validateCookieEligibleHost(rawHostOrUrl: String): String {
        val trimmed = rawHostOrUrl.trim()
        val candidateUrl = if (trimmed.contains("://")) trimmed else "https://$trimmed"
        val uri = validate(candidateUrl)
        if (!isCookieEligible(uri)) {
            throw ICloudAuthException(
                kind = ICloudAuthErrorKind.UNTRUSTED_HOST,
                message = AppI18n.current()[Str.ICLOUD_CONNECTION_ERROR],
            )
        }
        return if (uri.port > 0) "${uri.host}:${uri.port}" else uri.host
    }

    fun isCookieEligible(url: String): Boolean {
        val uri = runCatching { validate(url) }.getOrNull() ?: return false
        return isCookieEligible(uri)
    }

    fun isCookieEligible(uri: URI): Boolean {
        val host = uri.host?.lowercase(Locale.ROOT)?.trimEnd('.') ?: return false
        if (allowInsecureLoopback && host in LOOPBACK_HOSTS) {
            val authority = if (uri.port > 0) "$host:${uri.port}" else host
            if (authority.lowercase(Locale.ROOT) in contentOnlyLoopbackAuthorities ||
                host in contentOnlyLoopbackAuthorities
            ) {
                return false
            }
            return true
        }
        return matchesAnySuffix(host, COOKIE_ELIGIBLE_SUFFIXES)
    }

    fun isContentCdn(uri: URI): Boolean {
        val host = uri.host?.lowercase(Locale.ROOT)?.trimEnd('.') ?: return false
        if (allowInsecureLoopback && host in LOOPBACK_HOSTS) {
            val authority = if (uri.port > 0) "$host:${uri.port}" else host
            return authority.lowercase(Locale.ROOT) in contentOnlyLoopbackAuthorities ||
                host in contentOnlyLoopbackAuthorities
        }
        return matchesAnySuffix(host, CONTENT_CDN_SUFFIXES)
    }

    private fun matchesAnySuffix(host: String, suffixes: List<String>): Boolean {
        for (suffix in suffixes) {
            if (host == suffix || host.endsWith(".$suffix")) return true
        }
        return false
    }
}

/**
 * Normative path-segment sanitizer shared across iCloud Drive, Photos, and Shared Albums (spec §3.1.1, B3).
 */
object ICloudNameSanitizer {
    const val DIVISION_SLASH: Char = '\u2215'

    fun displaySegment(raw: String?, fallbackId: String = ""): String {
        val normalized = Normalizer.normalize(raw ?: "", Normalizer.Form.NFC)
        val sb = StringBuilder(normalized.length)
        for (ch in normalized) {
            when {
                ch == '\u0000' || ch.code < 0x20 || ch.code == 0x7F -> Unit
                ch == '/' || ch == '\\' -> sb.append(DIVISION_SLASH)
                else -> sb.append(ch)
            }
        }
        val cleaned = sb.toString()
        if (cleaned.isBlank() || cleaned == "." || cleaned == "..") {
            val shortId = fallbackId.filter { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' }
                .take(8)
                .ifEmpty { "item" }
            return "(unnamed $shortId)"
        }
        return cleaned
    }

    fun requireValidWriteName(name: String) {
        val validation = PathUtils.validateName(name)
        if (validation is NameValidation.Invalid) {
            throw IOException("Invalid name: ${validation.reason}")
        }
        if (name.contains('\\') || name.contains(DIVISION_SLASH)) {
            throw IOException("Invalid name: contains forbidden separator character")
        }
    }

    fun caseFoldKey(segment: String): String =
        Normalizer.normalize(segment, Normalizer.Form.NFC).lowercase(Locale.ROOT)
}

/**
 * Non-secret iCloud server bookmark stored in SharedPreferences (`icloud_servers`).
 * Never contains passwords, trust tokens, or cookies.
 */
data class ICloudServerBookmark(
    val id: String,
    val name: String,
    val appleId: String,
    val region: ICloudRegion = ICloudRegion.AUTO,
    val resolvedDomain: String = "",
    val dsid: String = "",
    val createdAt: Long = 0L,
) {
    val rootPath: VfsPath.ICloud
        get() = VfsPath.ICloud(id, "/")

    val driveRootPath: VfsPath.ICloud
        get() = VfsPath.ICloud(id, "/$ICLOUD_ROOT_DRIVE")

    val photosRootPath: VfsPath.ICloud
        get() = VfsPath.ICloud(id, "/$ICLOUD_ROOT_PHOTOS")

    val isChinaMainland: Boolean
        get() = resolvedDomain.equals(ICLOUD_DOMAIN_CHINA, ignoreCase = true) ||
            region == ICloudRegion.CHINA_MAINLAND

    val displayUrl: String
        get() = "icloud://${appleId.ifBlank { "…" }}"

    fun effectiveEndpoints(): ICloudEndpoints = when {
        resolvedDomain.equals(ICLOUD_DOMAIN_CHINA, ignoreCase = true) -> ICloudEndpoints.CHINA_MAINLAND
        resolvedDomain.equals(ICLOUD_DOMAIN_GLOBAL, ignoreCase = true) -> ICloudEndpoints.GLOBAL
        else -> ICloudEndpoints.forRegion(region)
    }

    fun toJson(): JsonValue.Obj = MiniJson.obj(
        "id" to JsonValue.Str(id),
        "name" to JsonValue.Str(name),
        "appleId" to JsonValue.Str(appleId),
        "region" to JsonValue.Str(region.name),
        "resolvedDomain" to JsonValue.Str(resolvedDomain),
        "dsid" to JsonValue.Str(dsid),
        "createdAt" to JsonValue.Num(createdAt),
    )

    companion object {
        fun fromJson(obj: JsonValue.Obj): ICloudServerBookmark? {
            val id = obj.str("id")?.takeIf { it.isNotBlank() } ?: return null
            val appleId = obj.str("appleId")?.trim() ?: ""
            val name = obj.str("name")?.trim()?.takeIf { it.isNotEmpty() }
                ?: appleId.ifEmpty { "iCloud" }
            val region = obj.str("region")?.let { raw ->
                ICloudRegion.entries.firstOrNull { it.name == raw }
            } ?: ICloudRegion.AUTO
            val resolvedDomain = obj.str("resolvedDomain")?.trim() ?: ""
            val dsid = obj.str("dsid")?.trim() ?: ""
            val createdAt = obj.long("createdAt", 0L)
            return ICloudServerBookmark(
                id = id,
                name = name,
                appleId = appleId,
                region = region,
                resolvedDomain = resolvedDomain,
                dsid = dsid,
                createdAt = createdAt,
            )
        }
    }
}

/**
 * Encrypted session material stored ONLY in [ICloudSecretStore] (never in bookmark JSON).
 * Never stores raw Apple ID passwords.
 */
data class ICloudSessionSecrets(
    val trustToken: String = "",
    val cookies: Map<String, String> = emptyMap(),
    val sessionToken: String = "",
    val scnt: String = "",
    val sessionId: String = "",
    val authAttributes: String = "",
    val accountCountry: String = "",
    val frameId: String = "",
    val webservicesJson: String = "",
    val dsid: String = "",
    val resolvedDomain: String = "",
) {
    /** Persistent `auth-{frameId}` clientId used for ADP query strings (R4). */
    val adpClientId: String
        get() {
            val fid = frameId.trim()
            return when {
                fid.isEmpty() -> ""
                fid.startsWith("auth-") -> fid
                else -> "auth-$fid"
            }
        }

    fun toJson(): JsonValue.Obj {
        val cookieEntries = LinkedHashMap<String, JsonValue>(cookies.size)
        for ((k, v) in cookies) {
            if (k.isNotBlank() && v.isNotEmpty()) {
                cookieEntries[k] = JsonValue.Str(v)
            }
        }
        return MiniJson.obj(
            "trustToken" to JsonValue.Str(trustToken),
            "cookies" to JsonValue.Obj(cookieEntries),
            "sessionToken" to JsonValue.Str(sessionToken),
            "scnt" to JsonValue.Str(scnt),
            "sessionId" to JsonValue.Str(sessionId),
            "authAttributes" to JsonValue.Str(authAttributes),
            "accountCountry" to JsonValue.Str(accountCountry),
            "frameId" to JsonValue.Str(frameId),
            "webservicesJson" to JsonValue.Str(webservicesJson),
            "dsid" to JsonValue.Str(dsid),
            "resolvedDomain" to JsonValue.Str(resolvedDomain),
        )
    }

    companion object {
        fun fromJson(obj: JsonValue.Obj): ICloudSessionSecrets {
            val cookieMap = LinkedHashMap<String, String>()
            obj.obj("cookies")?.entries?.forEach { (k, v) ->
                val str = (v as? JsonValue.Str)?.value
                if (k.isNotBlank() && !str.isNullOrEmpty()) {
                    cookieMap[k] = str
                }
            }
            return ICloudSessionSecrets(
                trustToken = obj.str("trustToken") ?: "",
                cookies = cookieMap,
                sessionToken = obj.str("sessionToken") ?: "",
                scnt = obj.str("scnt") ?: "",
                sessionId = obj.str("sessionId") ?: "",
                authAttributes = obj.str("authAttributes") ?: "",
                accountCountry = obj.str("accountCountry") ?: "",
                frameId = obj.str("frameId") ?: "",
                webservicesJson = obj.str("webservicesJson") ?: "",
                dsid = obj.str("dsid") ?: "",
                resolvedDomain = obj.str("resolvedDomain") ?: "",
            )
        }
    }
}

enum class ICloudPcsService(
    val wsKey: String,
    val appName: String,
    val requiredCookies: List<String>,
) {
    DRIVE(
        wsKey = "drivews",
        appName = "iclouddrive",
        requiredCookies = listOf("X-APPLE-WEBAUTH-PCS-Documents"),
    ),
    PHOTOS(
        wsKey = "ckdatabasews",
        appName = "photos",
        requiredCookies = listOf("X-APPLE-WEBAUTH-PCS-Photos", "X-APPLE-WEBAUTH-PCS-Sharing"),
    ),
}

enum class ICloudAuthErrorKind {
    INVALID_CREDENTIALS,
    INVALID_2FA_CODE,
    REAUTH_REQUIRED,
    PCS_REQUIRED,
    WEB_ACCESS_DISABLED,
    FIDO2_UNSUPPORTED,
    UNTRUSTED_HOST,
    NETWORK,
    CANCELLED,
}

class ICloudAuthException(
    val kind: ICloudAuthErrorKind,
    override val message: String,
    val pcsService: ICloudPcsService? = null,
    cause: Throwable? = null,
) : IOException(message, cause)

class ICloudApiException(
    val status: Int,
    val reason: String?,
    override val message: String,
    cause: Throwable? = null,
) : IOException(message, cause)

class ICloudEmptyFileUnsupportedException(
    override val message: String,
    cause: Throwable? = null,
) : EmptyFileUnsupportedException(message, cause)

/**
 * Maps iCloud exceptions to strictly localized user-facing messages across EN/ZH/JA (B10),
 * ensuring raw JVM network strings (`Connection refused`) or internal technical messages never
 * reach the UI while preserving redacted diagnostic breadcrumbs.
 */
object ICloudErrorMapper {
    /**
     * Maps [t] to a localized iCloud message ONLY if it originated from iCloud / network I/O,
     * leaving genuine local-filesystem errors (e.g. "Permission denied", "No space left") intact
     * during mixed local <-> iCloud transfers.
     */
    fun userMessageForTransfer(t: Throwable): String {
        if (isICloudOrNetworkException(t)) {
            return userMessage(t)
        }
        val msg = t.message.orEmpty()
        if (msg.contains("iCloud", ignoreCase = true) || msg.contains("CloudKit", ignoreCase = true)) {
            return userMessage(t)
        }
        return msg.ifBlank { t::class.java.simpleName }
    }

    private fun isICloudOrNetworkException(t: Throwable): Boolean {
        var cur: Throwable? = t
        while (cur != null) {
            if (cur is ICloudAuthException ||
                cur is ICloudApiException ||
                cur is ICloudEmptyFileUnsupportedException ||
                cur is EmptyFileUnsupportedException ||
                cur is UnknownHostException ||
                cur is ConnectException ||
                cur is SocketTimeoutException ||
                cur is SSLException ||
                cur is SocketException
            ) {
                return true
            }
            cur = cur.cause
        }
        return false
    }

    fun userMessage(t: Throwable, fallback: String? = null): String {
        val s = AppI18n.current()
        val effectiveFallback = fallback ?: s[Str.ICLOUD_REQUEST_FAILED]
        var cur: Throwable? = t
        while (cur != null) {
            when (cur) {
                is ICloudAuthException -> return when (cur.kind) {
                    ICloudAuthErrorKind.INVALID_CREDENTIALS -> s[Str.ICLOUD_INVALID_CREDENTIALS]
                    ICloudAuthErrorKind.INVALID_2FA_CODE -> s[Str.ICLOUD_INVALID_2FA_CODE]
                    ICloudAuthErrorKind.REAUTH_REQUIRED -> s[Str.ICLOUD_SESSION_EXPIRED]
                    ICloudAuthErrorKind.PCS_REQUIRED -> s[Str.ICLOUD_PCS_REQUIRED_MSG]
                    ICloudAuthErrorKind.WEB_ACCESS_DISABLED -> s[Str.ICLOUD_WEB_ACCESS_DISABLED]
                    ICloudAuthErrorKind.FIDO2_UNSUPPORTED -> s[Str.ICLOUD_FIDO2_UNSUPPORTED]
                    ICloudAuthErrorKind.UNTRUSTED_HOST,
                    ICloudAuthErrorKind.NETWORK,
                    -> s[Str.ICLOUD_CONNECTION_ERROR]
                    ICloudAuthErrorKind.CANCELLED -> effectiveFallback
                }
                is ICloudEmptyFileUnsupportedException,
                is EmptyFileUnsupportedException,
                -> return s[Str.ICLOUD_EMPTY_FILE_UNSUPPORTED]
                is ICloudApiException -> return s[Str.ICLOUD_REQUEST_FAILED]
                is UnknownHostException,
                is ConnectException,
                is SocketTimeoutException,
                is SSLException,
                is SocketException,
                -> {
                    Diag.breadcrumb(Diag.VFS) { "icloud_net_err type=${cur.javaClass.simpleName}" }
                    return s[Str.ICLOUD_CONNECTION_ERROR]
                }
            }
            cur = cur.cause
        }
        // Preserve explicitly localized read-only iCloud messages if already one of our Str messages
        val msg = t.message
        if (!msg.isNullOrBlank()) {
            val allowedLocalized = listOf(
                Str.ICLOUD_PHOTOS_READ_ONLY,
                Str.ICLOUD_ROOT_READ_ONLY,
                Str.ICLOUD_SESSION_EXPIRED,
                Str.ICLOUD_PCS_REQUIRED_MSG,
                Str.ICLOUD_EMPTY_FILE_UNSUPPORTED,
                Str.ICLOUD_REQUEST_FAILED,
                Str.ICLOUD_CONNECTION_ERROR,
                Str.ICLOUD_INVALID_CREDENTIALS,
                Str.ICLOUD_INVALID_2FA_CODE,
                Str.ICLOUD_WEB_ACCESS_DISABLED,
                Str.ICLOUD_FIDO2_UNSUPPORTED,
                Str.ICLOUD_ADP_DESC,
            )
            if (allowedLocalized.any { msg == s[it] }) {
                return msg
            }
        }
        Diag.breadcrumb(Diag.VFS) { "icloud_err_mapped type=${t.javaClass.simpleName}" }
        return effectiveFallback
    }
}

data class ICloudWebServiceInfo(
    val url: String,
    val status: String = "",
    val pcsRequired: Boolean = false,
    val uploadUrl: String = "",
) {
    val isActive: Boolean get() = status.equals("active", ignoreCase = true) || (status.isEmpty() && url.isNotBlank())
}

data class ICloudAccountInfo(
    val dsid: String = "",
    val appleId: String = "",
    val primaryEmail: String = "",
    val fullName: String = "",
    val hsaVersion: Int = 0,
    val hsaChallengeRequired: Boolean = false,
    val hsaTrustedBrowser: Boolean = false,
    val pcsEnabled: Boolean = false,
    val webservices: Map<String, ICloudWebServiceInfo> = emptyMap(),
) {
    fun webservice(key: String): ICloudWebServiceInfo? = webservices[key]

    companion object {
        fun parse(obj: JsonValue.Obj): ICloudAccountInfo {
            val dsInfo = obj.obj("dsInfo")
            val dsid = dsInfo?.entries?.get("dsid")?.let { raw ->
                when (raw) {
                    is JsonValue.Str -> raw.value
                    is JsonValue.Num -> raw.raw
                    else -> ""
                }
            }?.trim().orEmpty()
            val appleId = dsInfo?.str("appleId")?.trim().orEmpty()
            val primaryEmail = dsInfo?.str("primaryEmail")?.trim().orEmpty()
            val fullName = dsInfo?.str("fullName")?.trim().orEmpty()
            val hsaVersion = dsInfo?.int("hsaVersion", 0) ?: 0

            val wsMap = parseWebservices(obj.obj("webservices"))
            return ICloudAccountInfo(
                dsid = dsid,
                appleId = appleId,
                primaryEmail = primaryEmail,
                fullName = fullName,
                hsaVersion = hsaVersion,
                hsaChallengeRequired = obj.bool("hsaChallengeRequired", false),
                hsaTrustedBrowser = obj.bool("hsaTrustedBrowser", false),
                pcsEnabled = obj.bool("pcsEnabled", false),
                webservices = wsMap,
            )
        }

        fun parseWebservices(wsObj: JsonValue.Obj?): Map<String, ICloudWebServiceInfo> {
            if (wsObj == null) return emptyMap()
            val map = LinkedHashMap<String, ICloudWebServiceInfo>()
            for ((k, v) in wsObj.entries) {
                val entry = v as? JsonValue.Obj ?: continue
                val url = entry.str("url")?.trim().orEmpty()
                if (url.isEmpty()) continue
                map[k] = ICloudWebServiceInfo(
                    url = url.trimEnd('/'),
                    status = entry.str("status")?.trim().orEmpty(),
                    pcsRequired = entry.bool("pcsRequired", false),
                    uploadUrl = entry.str("uploadUrl")?.trim().orEmpty(),
                )
            }
            return map
        }

        fun parseWebservicesJson(raw: String): Map<String, ICloudWebServiceInfo> {
            if (raw.isBlank()) return emptyMap()
            val parsed = runCatching { MiniJson.parse(raw) as? JsonValue.Obj }.getOrNull() ?: return emptyMap()
            return parseWebservices(parsed)
        }
    }
}

data class TrustedPhoneNumber(
    val id: Int,
    val numberWithDialCode: String,
    val obfuscatedNumber: String,
    val pushMode: String,
) {
    val displayLabel: String
        get() = numberWithDialCode.ifBlank { obfuscatedNumber.ifBlank { "#$id" } }
}

data class ICloudAuthState(
    val trustedPhoneNumbers: List<TrustedPhoneNumber>,
    val noTrustedDevices: Boolean,
    val authenticationType: String,
    val hsa2Account: Boolean,
    val hasFsaChallenge: Boolean,
)

data class ICloudDriveItem(
    val drivewsid: String,
    val docwsid: String,
    val itemId: String,
    val zone: String,
    val name: String,
    val extension: String,
    val type: String,
    val etag: String,
    val parentId: String,
    val size: Long,
    val dateModifiedMs: Long,
    val dateCreatedMs: Long,
    val directChildrenCount: Int,
    val status: String,
    val displayName: String = "",
) {
    val isFolder: Boolean
        get() = type == "FOLDER" || type == "APP_CONTAINER" || type == "APP_LIBRARY"

    val fullName: String
        get() = if (extension.isNotEmpty()) "$name.$extension" else name

    val resolvedDisplayName: String
        get() = displayName.ifEmpty { ICloudNameSanitizer.displaySegment(fullName, drivewsid) }

    companion object {
        const val DEFAULT_ZONE = "com.apple.CloudDocs"
        const val ROOT_DRIVEWSID = "FOLDER::com.apple.CloudDocs::root"

        fun zoneFromDriveId(drivewsid: String): String {
            val parts = drivewsid.split("::")
            return if (parts.size >= 3 && parts[1].isNotBlank()) parts[1] else DEFAULT_ZONE
        }

        fun docIdFromDriveId(drivewsid: String): String {
            val parts = drivewsid.split("::")
            return parts.lastOrNull().orEmpty()
        }

        fun constructDriveId(docId: String, zone: String = DEFAULT_ZONE, type: String = "FILE"): String =
            "$type::${zone.ifBlank { DEFAULT_ZONE }}::$docId"
    }
}

data class ICloudPhotoZone(
    val zoneName: String,
    val area: String, // "private" or "shared"
    val ownerRecordName: String = "",
    val zoneType: String = "",
) {
    val isSharedLibrary: Boolean get() = zoneName.startsWith("SharedSync")

    fun toZoneIdJson(): JsonValue.Obj {
        val pairs = mutableListOf<Pair<String, JsonValue>>(
            "zoneName" to JsonValue.Str(zoneName),
        )
        if (ownerRecordName.isNotEmpty()) {
            pairs.add("ownerRecordName" to JsonValue.Str(ownerRecordName))
        }
        if (zoneType.isNotEmpty()) {
            pairs.add("zoneType" to JsonValue.Str(zoneType))
        }
        return MiniJson.obj(*pairs.toTypedArray())
    }
}

data class ICloudPhotoFilter(
    val fieldName: String,
    val comparator: String,
    val valueType: String,
    val stringValue: String? = null,
    val intValue: Long? = null,
) {
    fun toJson(): JsonValue.Obj {
        val fieldVal = when {
            stringValue != null -> MiniJson.obj(
                "type" to JsonValue.Str(valueType),
                "value" to JsonValue.Str(stringValue),
            )
            intValue != null -> MiniJson.obj(
                "type" to JsonValue.Str(valueType),
                "value" to JsonValue.Num(intValue),
            )
            else -> MiniJson.obj("type" to JsonValue.Str(valueType))
        }
        return MiniJson.obj(
            "fieldName" to JsonValue.Str(fieldName),
            "comparator" to JsonValue.Str(comparator),
            "fieldValue" to fieldVal,
        )
    }
}

data class ICloudPhotoAlbum(
    val displayName: String,
    val rawName: String,
    val objectType: String,
    val listType: String,
    val direction: String,
    val zone: ICloudPhotoZone,
    val recordName: String = "",
    val isFolder: Boolean = false,
    val isSmart: Boolean = false,
    val filters: List<ICloudPhotoFilter> = emptyList(),
    val knownCount: Long? = null,
)

data class ICloudPhotoItem(
    val recordName: String, // lookup recordName (master recordName for original/live/raw, asset recordName for edited)
    val assetRecordName: String,
    val masterRecordName: String,
    val filename: String,
    val size: Long,
    val assetDateMs: Long,
    val addedDateMs: Long,
    val width: Int,
    val height: Int,
    val resourceKey: String,
    val zone: ICloudPhotoZone,
    val thumbnailUrl: String? = null,
    val previewUrl: String? = null,
    val directDownloadUrl: String? = null,
    val mimeType: String? = null,
)

data class ICloudSharedAlbum(
    val albumGuid: String,
    val albumCtag: String,
    val albumLocation: String,
    val rawName: String,
    val displayName: String,
)

enum class ICloudSharedAlbumItemSource {
    WEBGETASSETS,
    WEBSTREAM,
}

data class ICloudSharedAlbumItem(
    val photoGuid: String,
    val checksum: String,
    val thumbChecksum: String?,
    val filename: String,
    val size: Long,
    val dateCreatedMs: Long,
    val isVideo: Boolean,
    val album: ICloudSharedAlbum,
    val downloadUrl: String? = null,
    val thumbUrl: String? = null,
    val previewUrl: String? = null,
    val urlExpiryMs: Long = 0L,
    val sourceKind: ICloudSharedAlbumItemSource = ICloudSharedAlbumItemSource.WEBGETASSETS,
    val assetIndex: Int = -1,
    val masterRecordName: String = "",
)
