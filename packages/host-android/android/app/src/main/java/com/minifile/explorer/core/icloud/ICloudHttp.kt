package com.minifile.explorer.core.icloud

import com.minifile.explorer.core.diag.Diag
import com.minifile.explorer.core.diag.DiagnosticLogRedactor
import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.core.model.JsonValue
import com.minifile.explorer.core.model.Logger
import com.minifile.explorer.core.model.MiniJson
import kotlinx.coroutines.CancellableContinuation
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.io.InputStream
import java.io.InterruptedIOException
import java.net.HttpURLConnection
import java.net.SocketTimeoutException
import java.net.URI
import java.net.URL
import java.net.URLEncoder
import java.util.Locale
import java.util.UUID
import java.util.concurrent.ThreadLocalRandom
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

data class ICloudHttpResponse(
    val status: Int,
    val body: String,
    val headers: Map<String, List<String>>,
    val finalUrl: String,
) {
    fun header(name: String): String? = ICloudHttp.firstHeaderIgnoreCase(headers, name)

    fun setCookies(): List<String> = ICloudHttp.allHeadersIgnoreCase(headers, "Set-Cookie")

    fun parseJsonObjectOrNull(): JsonValue.Obj? {
        if (body.isBlank()) return null
        return runCatching { MiniJson.parse(body) as? JsonValue.Obj }.getOrNull()
    }

    fun parseJsonValueOrNull(): JsonValue? {
        if (body.isBlank()) return null
        return runCatching { MiniJson.parse(body) }.getOrNull()
    }
}

data class ICloudOpenedStream(
    val status: Int,
    val contentLength: Long,
    val stream: InputStream,
    val headers: Map<String, List<String>>,
    val finalUrl: String,
    val disconnect: () -> Unit,
)

/**
 * Pure-JVM `HttpURLConnection` transport for iCloud webservices & signed CDN downloads.
 *
 * Enforces:
 * - [ICloudHostPolicy] validation on every URL and every redirect hop (`301`/`302`/`307`/`308`/`330`).
 * - Manual redirects (`instanceFollowRedirects = false`).
 * - Strict cookie scoping: `Cookie` headers are attached ONLY to cookie-eligible Apple API hosts
 *   and NEVER to `*.icloud-content.com(.cn)` signed CDN hosts.
 * - Cancelable coroutine sockets (`invokeOnCancellation { conn.disconnect() }`).
 * - Fixed-length streaming multipart upload from a single disk file (<= 64 KiB heap buffer).
 */
class ICloudHttp(
    val hostPolicy: ICloudHostPolicy = ICloudHostPolicy.DEFAULT,
    private val logger: Logger = Logger.NOOP,
    private val connectTimeoutMs: Int = 20_000,
    private val readTimeoutMs: Int = 30_000,
    private val uploadReadTimeoutMs: Int = 120_000,
    private val baseBackoffMs: Long = 350L,
    private val maxJitterMs: Long = 150L,
) {
    companion object {
        const val MAX_READ_RETRIES = 4
        const val MAX_REDIRECT_HOPS = 3
        private const val STREAM_COPY_BUFFER_BYTES = 64 * 1024
        private val IDEMPOTENT_RETRY_STATUSES = setOf(400, 408, 409, 429, 500, 502, 503, 504)
        private val REDIRECT_STATUSES = setOf(301, 302, 303, 307, 308, 330)

        fun urlEncode(raw: String): String =
            URLEncoder.encode(raw, "UTF-8").replace("+", "%20")

        fun buildQuery(params: List<Pair<String, String>>): String {
            if (params.isEmpty()) return ""
            return params.joinToString("&") { (k, v) -> "${urlEncode(k)}=${urlEncode(v)}" }
        }

        fun appendQuery(url: String, params: List<Pair<String, String>>): String {
            if (params.isEmpty()) return url
            val sep = if (url.contains('?')) '&' else '?'
            return "$url$sep${buildQuery(params)}"
        }

        fun firstHeaderIgnoreCase(headers: Map<String, List<String>>, name: String): String? {
            for ((k, values) in headers) {
                if (k.equals(name, ignoreCase = true)) {
                    val v = values.firstOrNull { it.isNotEmpty() }
                    if (v != null) return v
                }
            }
            return null
        }

        fun allHeadersIgnoreCase(headers: Map<String, List<String>>, name: String): List<String> {
            val out = ArrayList<String>()
            for ((k, values) in headers) {
                if (k.equals(name, ignoreCase = true)) {
                    out.addAll(values)
                }
            }
            return out
        }

        /**
         * Merges `Set-Cookie` headers into [jar].
         * Tombstone cookies (empty value OR `Max-Age=0`) delete the entry from [jar].
         */
        fun mergeSetCookies(jar: MutableMap<String, String>, setCookieHeaders: List<String>) {
            for (raw in setCookieHeaders) {
                if (raw.isBlank()) continue
                val parts = raw.split(';')
                val first = parts.firstOrNull()?.trim().orEmpty()
                val eq = first.indexOf('=')
                if (eq <= 0) continue
                val name = first.substring(0, eq).trim()
                if (name.isEmpty()) continue
                val value = first.substring(eq + 1).trim()
                var maxAgeZero = false
                for (i in 1 until parts.size) {
                    val attr = parts[i].trim()
                    val aEq = attr.indexOf('=')
                    if (aEq > 0) {
                        val aKey = attr.substring(0, aEq).trim()
                        val aVal = attr.substring(aEq + 1).trim()
                        if (aKey.equals("Max-Age", ignoreCase = true)) {
                            val parsed = aVal.toLongOrNull()
                            if (parsed != null && parsed <= 0L) {
                                maxAgeZero = true
                            }
                        }
                    }
                }
                if (value.isEmpty() || maxAgeZero) {
                    jar.remove(name)
                } else {
                    jar[name] = value
                }
            }
        }

        fun serializeCookieJar(jar: Map<String, String>): String =
            jar.entries
                .filter { (k, v) -> k.isNotBlank() && v.isNotEmpty() }
                .joinToString("; ") { (k, v) -> "$k=$v" }

        fun readHttpBody(conn: HttpURLConnection, status: Int): String {
            val stream = try {
                if (status in 200..399) conn.inputStream else conn.errorStream
            } catch (_: IOException) {
                conn.errorStream
            } ?: return ""
            return stream.use { ins ->
                val out = ByteArrayOutputStream()
                val buf = ByteArray(16 * 1024)
                while (true) {
                    val n = ins.read(buf)
                    if (n < 0) break
                    if (n > 0) out.write(buf, 0, n)
                }
                out.toString(Charsets.UTF_8.name())
            }
        }

        fun readHttpBytes(conn: HttpURLConnection, status: Int, maxBytes: Int): ByteArray {
            val stream = try {
                if (status in 200..399) conn.inputStream else conn.errorStream
            } catch (_: IOException) {
                conn.errorStream
            } ?: return ByteArray(0)
            return stream.use { ins ->
                val out = ByteArrayOutputStream()
                val buf = ByteArray(16 * 1024)
                var total = 0
                while (total < maxBytes) {
                    val toRead = minOf(buf.size, maxBytes - total)
                    val n = ins.read(buf, 0, toRead)
                    if (n < 0) break
                    if (n > 0) {
                        out.write(buf, 0, n)
                        total += n
                    }
                }
                out.toByteArray()
            }
        }
    }

    suspend fun request(
        method: String,
        url: String,
        headers: Map<String, String> = emptyMap(),
        bodyBytes: ByteArray? = null,
        cookieHeader: String? = null,
        includeCookies: Boolean = false,
        readTimeoutOverrideMs: Int = readTimeoutMs,
    ): ICloudHttpResponse = withContext(Dispatchers.IO) {
        val connRef = AtomicReference<HttpURLConnection?>(null)
        val cancelled = AtomicBoolean(false)
        suspendCancellableCoroutine { cont: CancellableContinuation<ICloudHttpResponse> ->
            cont.invokeOnCancellation {
                cancelled.set(true)
                runCatching { connRef.getAndSet(null)?.disconnect() }
            }
            try {
                val res = executeSingleBlocking(
                    method = method,
                    url = url,
                    headers = headers,
                    bodyBytes = bodyBytes,
                    cookieHeader = cookieHeader,
                    includeCookies = includeCookies,
                    readTimeoutOverrideMs = readTimeoutOverrideMs,
                    connTracker = connRef,
                )
                if (cancelled.get()) {
                    cont.resumeWithException(CancellationException("iCloud HTTP request cancelled"))
                } else if (cont.isActive) {
                    cont.resume(res)
                }
            } catch (t: Throwable) {
                if (cancelled.get()) {
                    if (cont.isActive) {
                        cont.resumeWithException(CancellationException("iCloud HTTP request cancelled"))
                    }
                } else if (cont.isActive) {
                    cont.resumeWithException(t)
                }
            }
        }
    }

    suspend fun requestIdempotentWithRetry(
        method: String,
        url: String,
        headers: Map<String, String> = emptyMap(),
        bodyBytes: ByteArray? = null,
        cookieHeader: String? = null,
        includeCookies: Boolean = false,
        maxRetries: Int = MAX_READ_RETRIES,
        onResponse: ((ICloudHttpResponse) -> Unit)? = null,
    ): ICloudHttpResponse {
        var attempt = 0
        while (true) {
            val resp = try {
                request(
                    method = method,
                    url = url,
                    headers = headers,
                    bodyBytes = bodyBytes,
                    cookieHeader = cookieHeader,
                    includeCookies = includeCookies,
                )
            } catch (timeout: SocketTimeoutException) {
                if (attempt >= maxRetries) throw timeout
                delay(computeBackoffMs(attempt))
                attempt++
                continue
            }
            onResponse?.invoke(resp)
            if (resp.status in IDEMPOTENT_RETRY_STATUSES && attempt < maxRetries) {
                delay(computeBackoffMs(attempt))
                attempt++
                continue
            }
            return resp
        }
    }

    fun executeIdempotentBlockingWithRetry(
        method: String,
        url: String,
        headers: Map<String, String> = emptyMap(),
        bodyBytes: ByteArray? = null,
        cookieHeader: String? = null,
        includeCookies: Boolean = false,
        maxRetries: Int = MAX_READ_RETRIES,
        onResponse: ((ICloudHttpResponse) -> Unit)? = null,
    ): ICloudHttpResponse {
        var attempt = 0
        while (true) {
            val resp = try {
                executeSingleBlocking(
                    method = method,
                    url = url,
                    headers = headers,
                    bodyBytes = bodyBytes,
                    cookieHeader = cookieHeader,
                    includeCookies = includeCookies,
                )
            } catch (timeout: SocketTimeoutException) {
                if (attempt >= maxRetries) throw timeout
                sleepBlocking(computeBackoffMs(attempt))
                attempt++
                continue
            }
            onResponse?.invoke(resp)
            if (resp.status in IDEMPOTENT_RETRY_STATUSES && attempt < maxRetries) {
                sleepBlocking(computeBackoffMs(attempt))
                attempt++
                continue
            }
            return resp
        }
    }

    fun executeSingleBlocking(
        method: String,
        url: String,
        headers: Map<String, String> = emptyMap(),
        bodyBytes: ByteArray? = null,
        cookieHeader: String? = null,
        includeCookies: Boolean = false,
        readTimeoutOverrideMs: Int = readTimeoutMs,
        connTracker: AtomicReference<HttpURLConnection?>? = null,
    ): ICloudHttpResponse {
        val uri = hostPolicy.validate(url)
        val allowCookieForHost = includeCookies && hostPolicy.isCookieEligible(uri)
        val conn = (URL(uri.toASCIIString()).openConnection() as HttpURLConnection).apply {
            instanceFollowRedirects = false
            requestMethod = method
            connectTimeout = connectTimeoutMs
            readTimeout = readTimeoutOverrideMs
            setRequestProperty("Accept-Encoding", "identity")
            var hasUserAgent = false
            for ((k, v) in headers) {
                if (k.equals("Cookie", ignoreCase = true)) {
                    if (allowCookieForHost && v.isNotBlank()) {
                        setRequestProperty("Cookie", v)
                    }
                    continue
                }
                if (k.equals("User-Agent", ignoreCase = true)) {
                    hasUserAgent = true
                }
                setRequestProperty(k, v)
            }
            if (!hasUserAgent) {
                setRequestProperty("User-Agent", ICLOUD_USER_AGENT)
            }
            if (allowCookieForHost && !cookieHeader.isNullOrBlank()) {
                setRequestProperty("Cookie", cookieHeader)
            }
            if (bodyBytes != null) {
                doOutput = true
                setFixedLengthStreamingMode(bodyBytes.size)
            } else if (method == "POST" || method == "PUT") {
                // Explicit Content-Length: 0 for bodyless POST/PUT (matches rclone/icloud.com)
                doOutput = true
                setFixedLengthStreamingMode(0)
            }
        }
        connTracker?.set(conn)
        try {
            if (bodyBytes != null && bodyBytes.isNotEmpty()) {
                conn.outputStream.use { out ->
                    out.write(bodyBytes)
                }
            } else if (conn.doOutput) {
                conn.outputStream.close()
            }
            val status = conn.responseCode
            val rawBody = readHttpBody(conn, status)
            val respHeaders = sanitizeHeaderMap(conn.headerFields)
            return ICloudHttpResponse(
                status = status,
                body = rawBody,
                headers = respHeaders,
                finalUrl = uri.toASCIIString(),
            )
        } finally {
            connTracker?.compareAndSet(conn, null)
            conn.disconnect()
        }
    }

    /**
     * Opens a streaming download (following up to [MAX_REDIRECT_HOPS] validated `301`/`302`/`307`/`308`/`330`
     * redirects). Enforces [ICloudHostPolicy] on every hop and NEVER attaches cookies to
     * `*.icloud-content.com(.cn)`.
     */
    fun openDownloadBlocking(
        url: String,
        offset: Long = 0L,
        cookieHeader: String? = null,
        includeCookiesIfEligible: Boolean = false,
        extraHeaders: Map<String, String> = emptyMap(),
    ): ICloudOpenedStream {
        var currentUrl = url
        var hops = 0
        while (true) {
            val uri = hostPolicy.validate(currentUrl)
            val sendCookies = includeCookiesIfEligible && hostPolicy.isCookieEligible(uri) && !cookieHeader.isNullOrBlank()
            val conn = (URL(uri.toASCIIString()).openConnection() as HttpURLConnection).apply {
                instanceFollowRedirects = false
                requestMethod = "GET"
                connectTimeout = connectTimeoutMs
                readTimeout = readTimeoutMs
                setRequestProperty("User-Agent", ICLOUD_USER_AGENT)
                setRequestProperty("Accept-Encoding", "identity")
                for ((k, v) in extraHeaders) {
                    if (k.equals("Cookie", ignoreCase = true)) continue
                    setRequestProperty(k, v)
                }
                if (sendCookies) {
                    setRequestProperty("Cookie", cookieHeader)
                }
                if (offset > 0L) {
                    setRequestProperty("Range", "bytes=$offset-")
                }
            }

            var keepOpen = false
            try {
                val status = conn.responseCode
                val respHeaders = sanitizeHeaderMap(conn.headerFields)
                if (status in REDIRECT_STATUSES && hops < MAX_REDIRECT_HOPS) {
                    val location = firstHeaderIgnoreCase(respHeaders, "Location")
                    if (!location.isNullOrBlank()) {
                        val resolved = uri.resolve(ICloudHostPolicy.sanitizeUrlForUri(location)).toASCIIString()
                        hostPolicy.validate(resolved)
                        currentUrl = resolved
                        hops++
                        runCatching { readHttpBody(conn, status) }
                        continue
                    }
                }
                if (status == 200 || status == 206) {
                    val contentLength = conn.contentLengthLong
                    val stream = conn.inputStream
                    keepOpen = true
                    return ICloudOpenedStream(
                        status = status,
                        contentLength = contentLength,
                        stream = stream,
                        headers = respHeaders,
                        finalUrl = uri.toASCIIString(),
                        disconnect = { conn.disconnect() },
                    )
                }
                val errBody = readHttpBody(conn, status)
                Diag.breadcrumb(Diag.VFS) {
                    "icloud_download_http status=$status body=${DiagnosticLogRedactor.redact(errBody.take(120))}"
                }
                throw ICloudApiException(
                    status = status,
                    reason = null,
                    message = AppI18n.current()[Str.ICLOUD_REQUEST_FAILED],
                )
            } finally {
                if (!keepOpen) {
                    conn.disconnect()
                }
            }
        }
    }

    /**
     * Downloads bounded bytes (used for thumbnails and viewer previews, with NO cookies on CDN hosts).
     */
    suspend fun fetchBytesCancellable(
        url: String,
        maxBytes: Int = 20 * 1024 * 1024,
    ): ByteArray = withContext(Dispatchers.IO) {
        val connRef = AtomicReference<HttpURLConnection?>(null)
        val cancelled = AtomicBoolean(false)
        suspendCancellableCoroutine { cont ->
            cont.invokeOnCancellation {
                cancelled.set(true)
                runCatching { connRef.getAndSet(null)?.disconnect() }
            }
            try {
                var currentUrl = url
                var hops = 0
                var resultBytes: ByteArray? = null
                while (resultBytes == null) {
                    val uri = hostPolicy.validate(currentUrl)
                    val conn = (URL(uri.toASCIIString()).openConnection() as HttpURLConnection).apply {
                        instanceFollowRedirects = false
                        requestMethod = "GET"
                        connectTimeout = connectTimeoutMs
                        readTimeout = readTimeoutMs
                        setRequestProperty("User-Agent", ICLOUD_USER_AGENT)
                        setRequestProperty("Accept-Encoding", "identity")
                    }
                    connRef.set(conn)
                    try {
                        val status = conn.responseCode
                        val respHeaders = sanitizeHeaderMap(conn.headerFields)
                        if (status in REDIRECT_STATUSES && hops < MAX_REDIRECT_HOPS) {
                            val loc = firstHeaderIgnoreCase(respHeaders, "Location")
                            if (!loc.isNullOrBlank()) {
                                currentUrl = uri.resolve(ICloudHostPolicy.sanitizeUrlForUri(loc)).toASCIIString()
                                hostPolicy.validate(currentUrl)
                                hops++
                                continue
                            }
                        }
                        if (status !in 200..299) {
                            Diag.breadcrumb(Diag.VFS) { "icloud_cdn_fetch_http status=$status" }
                            throw ICloudApiException(status, null, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
                        }
                        resultBytes = readHttpBytes(conn, status, maxBytes)
                    } finally {
                        connRef.compareAndSet(conn, null)
                        conn.disconnect()
                    }
                }
                if (cancelled.get()) {
                    cont.resumeWithException(CancellationException("iCloud CDN fetch cancelled"))
                } else if (cont.isActive) {
                    cont.resume(resultBytes)
                }
            } catch (t: Throwable) {
                if (cancelled.get()) {
                    if (cont.isActive) cont.resumeWithException(CancellationException("iCloud CDN fetch cancelled"))
                } else if (cont.isActive) {
                    cont.resumeWithException(t)
                }
            }
        }
    }

    /**
     * Streams [sourceFile] as a `multipart/form-data` POST (`name="files"; filename="..."`) using
     * exact fixed-length streaming mode and a 64 KiB copy buffer (zero full-file RAM buffering).
     */
    fun uploadMultipartFileBlocking(
        uploadUrl: String,
        sourceFile: File,
        filename: String,
        contentType: String,
        headers: Map<String, String>,
        cookieHeader: String?,
    ): ICloudHttpResponse {
        val uri = hostPolicy.validate(uploadUrl)
        val allowCookie = hostPolicy.isCookieEligible(uri) && !cookieHeader.isNullOrBlank()
        val boundary = "----MiniFileBoundary${UUID.randomUUID().toString().replace("-", "")}"
        val escapedName = filename
            .replace("\\", "\\\\")
            .replace("\"", "\\\"")
            .replace("\r", "")
            .replace("\n", "")
        val preamble = (
            "--$boundary\r\n" +
                "Content-Disposition: form-data; name=\"files\"; filename=\"$escapedName\"\r\n" +
                "Content-Type: ${contentType.ifBlank { "application/octet-stream" }}\r\n\r\n"
            ).toByteArray(Charsets.UTF_8)
        val epilogue = "\r\n--$boundary--\r\n".toByteArray(Charsets.UTF_8)
        val fileLen = if (sourceFile.isFile) sourceFile.length() else 0L
        val totalLen = preamble.size.toLong() + fileLen + epilogue.size.toLong()

        val conn = (URL(uri.toASCIIString()).openConnection() as HttpURLConnection).apply {
            instanceFollowRedirects = false
            requestMethod = "POST"
            connectTimeout = connectTimeoutMs
            readTimeout = uploadReadTimeoutMs
            doOutput = true
            setRequestProperty("Accept-Encoding", "identity")
            setRequestProperty("Content-Type", "multipart/form-data; boundary=$boundary")
            var hasUa = false
            for ((k, v) in headers) {
                if (k.equals("Cookie", ignoreCase = true) || k.equals("Content-Type", ignoreCase = true)) continue
                if (k.equals("User-Agent", ignoreCase = true)) hasUa = true
                setRequestProperty(k, v)
            }
            if (!hasUa) setRequestProperty("User-Agent", ICLOUD_USER_AGENT)
            if (allowCookie) {
                setRequestProperty("Cookie", cookieHeader)
            }
            setFixedLengthStreamingMode(totalLen)
        }
        try {
            conn.outputStream.use { out ->
                out.write(preamble)
                if (fileLen > 0L) {
                    FileInputStream(sourceFile).use { fis ->
                        val buf = ByteArray(STREAM_COPY_BUFFER_BYTES)
                        while (true) {
                            val n = fis.read(buf)
                            if (n < 0) break
                            if (n > 0) out.write(buf, 0, n)
                        }
                    }
                }
                out.write(epilogue)
                out.flush()
            }
            val status = conn.responseCode
            val rawBody = readHttpBody(conn, status)
            return ICloudHttpResponse(
                status = status,
                body = rawBody,
                headers = sanitizeHeaderMap(conn.headerFields),
                finalUrl = uri.toASCIIString(),
            )
        } finally {
            conn.disconnect()
        }
    }

    fun computeBackoffMs(attempt: Int): Long {
        val exp = baseBackoffMs * (1L shl attempt.coerceIn(0, 5))
        val jitter = if (maxJitterMs > 0L) ThreadLocalRandom.current().nextLong(0L, maxJitterMs + 1L) else 0L
        return exp + jitter
    }

    fun sleepBlocking(ms: Long) {
        if (ms <= 0L) return
        try {
            Thread.sleep(ms)
        } catch (ie: InterruptedException) {
            Thread.currentThread().interrupt()
            throw InterruptedIOException("Interrupted during iCloud retry backoff").apply {
                initCause(ie)
            }
        }
    }

    private fun sanitizeHeaderMap(raw: Map<String?, List<String>>?): Map<String, List<String>> {
        if (raw.isNullOrEmpty()) return emptyMap()
        val out = LinkedHashMap<String, List<String>>(raw.size)
        for ((k, v) in raw) {
            if (k != null) {
                out[k] = v
            }
        }
        return out
    }
}
