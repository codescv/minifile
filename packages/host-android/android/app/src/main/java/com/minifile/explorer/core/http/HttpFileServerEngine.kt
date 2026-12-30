package com.minifile.explorer.core.http

import com.minifile.explorer.core.diag.Diag
import com.minifile.explorer.core.ftp.FtpAccessDeniedException
import com.minifile.explorer.core.ftp.FtpPathResolver
import com.minifile.explorer.core.ftp.FtpServerEngine
import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.ResolvedLanguage
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.core.model.JsonValue
import com.minifile.explorer.core.model.MiniJson
import com.minifile.explorer.core.model.SortSpec
import com.minifile.explorer.core.peer.PeerConflictPolicy
import com.minifile.explorer.core.peer.PeerPathPolicy
import com.minifile.explorer.core.vfs.FileSystem
import com.minifile.explorer.core.vfs.NameValidation
import com.minifile.explorer.core.vfs.PathUtils
import com.minifile.explorer.core.vfs.VfsNode
import com.minifile.explorer.core.vfs.VfsPath
import com.minifile.explorer.core.vfs.useAbortable
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.ByteArrayOutputStream
import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.URLDecoder
import java.net.URLEncoder
import java.text.SimpleDateFormat
import java.util.Collections
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.UUID
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

data class HttpConfig(
    val port: Int = 8080,
    val bindAddress: String = "0.0.0.0",
    val root: VfsPath,
    val readOnly: Boolean = false,
    val showHidden: Boolean = false,
    val socketTimeoutMs: Int = 60_000,
    val maxClients: Int = 32,
    val serverName: String = "Files HTTP",
    val deviceId: String = "local",
    val deviceName: String = "Files",
    val appVersion: String = "1.0.6",
    val peerInboxDir: String = "Received",
    val freeSpaceReserveBytes: Long = DEFAULT_FREE_SPACE_RESERVE_BYTES,
    /** `/api/peer/info` `"os"` (spec §2.4). */
    val platform: String = "android",
) {
    companion object {
        const val DEFAULT_FREE_SPACE_RESERVE_BYTES = 64L * 1024L * 1024L
    }
}

enum class HttpTransferDirection {
    UPLOAD,
    DOWNLOAD,
}

sealed interface HttpEvent {
    data class Started(val port: Int) : HttpEvent
    data object Stopped : HttpEvent
    data class Request(
        val clientIp: String,
        val method: String,
        val target: String,
        val status: Int,
    ) : HttpEvent

    data class Transfer(
        val clientIp: String,
        val direction: HttpTransferDirection,
        val path: String,
        val bytes: Long,
        val durationMs: Long,
        val peerSessionId: String? = null,
    ) : HttpEvent

    data class PeerSessionStart(
        val sessionId: String,
        val clientIp: String,
        val deviceName: String,
        val totalFiles: Int,
        val totalBytes: Long,
        /** `true` when `POST /api/peer/begin` matched an armed BLE/hotspot token (skipped Require Approval). */
        val tokenGated: Boolean = false,
    ) : HttpEvent

    data class PeerProgress(
        val sessionId: String,
        val processedFiles: Int,
        val totalFiles: Int,
        val processedBytes: Long,
        val totalBytes: Long,
        val currentItem: String,
    ) : HttpEvent

    data class PeerSessionEnd(
        val sessionId: String,
        val clientIp: String,
        val deviceName: String,
        val files: Int,
        val bytes: Long,
        val durationMs: Long,
        val ok: Boolean,
        val cancelled: Boolean = false,
        val error: String? = null,
    ) : HttpEvent

    /** `POST /api/peer/announce` accepted (spec §2.4); [clientIp] is the request source IP. */
    data class PeerAnnounce(
        val clientIp: String,
        val port: Int,
        val id: String,
        val name: String,
        val os: String?,
        /** `true` when admitted via Hotspot Direct open announce (no token); `false` for the BLE `lohs-s` token. */
        val open: Boolean = false,
    ) : HttpEvent

    data class Error(val message: String) : HttpEvent
}

private class HttpStatusException(
    val status: Int,
    val reason: String,
    message: String,
    val code: String? = null,
) : IOException(message)

/**
 * Pure-Kotlin HTTP/1.1 wireless file share server (`zero android.* imports`).
 *
 * Security invariants:
 * - Enforces [FtpServerEngine.isAllowedClientAddress] LAN/loopback socket firewall on both peer and local endpoints.
 * - Enforces pure-syntactic local `Host` validation (anti DNS-rebinding, `421 bad_host`, duplicate `Host` -> `400 bad_host`)
 *   and same-origin `Origin` / `Sec-Fetch-Site` / `Referer` checks on mutating requests (`403 cross_origin`) before `100 Continue`.
 * - Enforces strict virtual path resolution via [FtpPathResolver] + `LocalFileSystem.isInside` canonical jail,
 *   explicitly rejecting `.` / `..` traversal segments, NUL bytes, backslashes, and out-of-root symlinks with `403`.
 * - Emits `X-Content-Type-Options: nosniff` and `Referrer-Policy: no-referrer` unconditionally, clickjacking headers
 *   on `/` and `/browse`, and `Content-Security-Policy: sandbox` on `/raw` (excluding inline `application/pdf`).
 * - Enforces [HttpConfig.readOnly] on `POST /mkdir` and `POST /upload` with `403`.
 */
/** Incoming `POST /api/peer/begin` offer handed to [HttpFileServerEngine]'s `peerBeginApprover`. */
data class PeerBeginOffer(
    val clientIp: String,
    val deviceName: String,
    val files: Int,
    val bytes: Long,
)

class HttpFileServerEngine(
    val config: HttpConfig,
    private val fs: FileSystem,
    val hotspotGate: HotspotSessionGate = HotspotSessionGate(),
    /** Transfer ▸ Discoverable: `false` rejects un-tokened peer `begin` offers with 403 `not_discoverable`. */
    private val peerReceiveAllowed: () -> Boolean = { true },
    /**
     * Transfer ▸ Require Approval: blocks the connection thread until the user accepts (`true`) or declines /
     * times out (`false` ⇒ 403 `declined`). `null` auto-accepts. Not consulted for token-gated (BLE-accepted) sessions.
     */
    private val peerBeginApprover: ((PeerBeginOffer) -> Boolean)? = null,
    /** Provides the active app language for the built-in HTML/JS Web UI. */
    private val languageProvider: () -> ResolvedLanguage = { AppI18n.currentLanguage.value },
    /** Clock used for peer session timestamps and idle expiry (injectable for tests). */
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private val pathResolver = FtpPathResolver(config.root, fs)
    private val sortComparator = SortSpec().comparator()

    private val _events = MutableSharedFlow<HttpEvent>(
        replay = 0,
        extraBufferCapacity = 512,
        onBufferOverflow = BufferOverflow.DROP_OLDEST,
    )
    val events: SharedFlow<HttpEvent> = _events.asSharedFlow()

    private val _activeClients = MutableStateFlow(0)
    val activeClients: StateFlow<Int> = _activeClients.asStateFlow()

    private val running = AtomicBoolean(false)
    private val openSockets = Collections.synchronizedSet(HashSet<Socket>())
    private val peerFsMutex = Mutex()
    private val peerSessionLock = Any()
    private val livePeerSessions = LinkedHashMap<String, PeerReceiveSession>()
    private val cancelledPeerSessions = LinkedHashMap<String, Long>()
    private val inFlightTempFiles = Collections.synchronizedSet(HashSet<VfsPath>())

    private class PeerReceiveSession(
        val id: String,
        val shortTag: String,
        val clientIp: String,
        val deviceName: String,
        val expectedFiles: Int,
        val expectedBytes: Long,
        val startedAtMs: Long,
        @Volatile var lastActiveMs: Long = startedAtMs,
        val tokenGated: Boolean = false,
        val matchedToken: String? = null,
    ) {
        var completedFiles: Int = 0
        var completedBytes: Long = 0L

        @Volatile
        var cancelled: Boolean = false

        @Volatile
        var ended: Boolean = false

        val activeSockets = HashSet<Socket>()
        val activeTempFiles = HashSet<VfsPath>()
    }

    @Volatile
    private var serverSocket: ServerSocket? = null

    @Volatile
    private var executor: ExecutorService? = null

    @Volatile
    var boundPort: Int = -1
        private set

    val isRunning: Boolean
        get() = running.get()

    @Synchronized
    fun start() {
        if (running.get()) return
        val ss = ServerSocket()
        ss.reuseAddress = true
        val bindSockAddr = if (
            config.bindAddress == "0.0.0.0" ||
            config.bindAddress == "::" ||
            config.bindAddress.isBlank()
        ) {
            InetSocketAddress(config.port)
        } else {
            InetSocketAddress(InetAddress.getByName(config.bindAddress), config.port)
        }
        try {
            ss.bind(bindSockAddr)
        } catch (t: Throwable) {
            runCatching { ss.close() }
            throw t
        }
        boundPort = ss.localPort
        serverSocket = ss
        running.set(true)

        val pool = Executors.newCachedThreadPool { runnable ->
            Thread(runnable, "minifile-http-worker").apply { isDaemon = true }
        }
        executor = pool
        Diag.log(Diag.HTTP) { "engine listening port=$boundPort bind=${config.bindAddress.ifBlank { "0.0.0.0" }} readOnly=${config.readOnly}" }
        _events.tryEmit(HttpEvent.Started(boundPort))

        pool.execute {
            acceptLoop(ss, pool)
        }
        pool.execute {
            peerSessionReaperLoop()
        }
    }

    private fun peerSessionReaperLoop() {
        while (running.get()) {
            try {
                Thread.sleep(5_000L)
            } catch (_: InterruptedException) {
                break
            }
            if (!running.get()) break
            sweepExpiredPeerSessions(clock())
        }
    }

    internal fun sweepExpiredPeerSessions(nowMs: Long = clock()) {
        val expired = ArrayList<PeerReceiveSession>()
        val expiredTemps = ArrayList<VfsPath>()
        synchronized(peerSessionLock) {
            val cancIt = cancelledPeerSessions.entries.iterator()
            while (cancIt.hasNext()) {
                if (nowMs - cancIt.next().value > CANCELLED_TOMBSTONE_TTL_MS) {
                    cancIt.remove()
                }
            }

            val it = livePeerSessions.entries.iterator()
            while (it.hasNext()) {
                val s = it.next().value
                if (s.activeSockets.isEmpty() && nowMs - s.lastActiveMs > PEER_SESSION_IDLE_TIMEOUT_MS) {
                    it.remove()
                    if (!s.ended) {
                        s.ended = true
                        expired.add(s)
                        expiredTemps.addAll(s.activeTempFiles)
                        s.activeTempFiles.clear()
                    }
                }
            }
        }

        if (expiredTemps.isNotEmpty()) {
            runBlocking {
                for (tp in expiredTemps) {
                    inFlightTempFiles.remove(tp)
                    runCatching { fs.delete(tp) }
                }
            }
        }
        for (s in expired) {
            clearMatchedSessionToken(s)
            val elapsed = (nowMs - s.startedAtMs).coerceAtLeast(1L)
            _events.tryEmit(
                HttpEvent.PeerSessionEnd(
                    sessionId = s.id,
                    clientIp = s.clientIp,
                    deviceName = s.deviceName,
                    files = s.completedFiles,
                    bytes = s.completedBytes,
                    durationMs = elapsed,
                    ok = false,
                    cancelled = false,
                    error = "Idle timeout",
                ),
            )
        }
    }

    /**
     * Cancels an active incoming peer receive session (`MUST-6`):
     * - Records a `410 Gone` tombstone for any subsequent requests referencing [sessionId]
     * - Closes any in-flight TCP sockets serving [sessionId]
     * - Deletes any active `.part-<session8>` temp files
     * - Emits [HttpEvent.PeerSessionEnd] with `cancelled = true`
     */
    fun cancelSession(sessionId: String): Boolean {
        val now = clock()
        var cancelledSession: PeerReceiveSession? = null
        val socketsToClose = ArrayList<Socket>()
        val tempsToDelete = ArrayList<VfsPath>()

        synchronized(peerSessionLock) {
            if (cancelledPeerSessions.size >= MAX_CANCELLED_TOMBSTONES && sessionId !in cancelledPeerSessions) {
                cancelledPeerSessions.keys.firstOrNull()?.let { cancelledPeerSessions.remove(it) }
            }
            cancelledPeerSessions[sessionId] = now

            val s = livePeerSessions.remove(sessionId)
            if (s != null) {
                s.cancelled = true
                socketsToClose.addAll(s.activeSockets)
                s.activeSockets.clear()
                tempsToDelete.addAll(s.activeTempFiles)
                s.activeTempFiles.clear()
                if (!s.ended) {
                    s.ended = true
                    cancelledSession = s
                }
            }
        }

        for (sock in socketsToClose) {
            runCatching { sock.close() }
        }
        if (tempsToDelete.isNotEmpty()) {
            runBlocking {
                for (tp in tempsToDelete) {
                    inFlightTempFiles.remove(tp)
                    runCatching { fs.delete(tp) }
                }
            }
        }

        val target = cancelledSession ?: return false
        clearMatchedSessionToken(target)
        val elapsed = (now - target.startedAtMs).coerceAtLeast(1L)
        _events.tryEmit(
            HttpEvent.PeerSessionEnd(
                sessionId = target.id,
                clientIp = target.clientIp,
                deviceName = target.deviceName,
                files = target.completedFiles,
                bytes = target.completedBytes,
                durationMs = elapsed,
                ok = false,
                cancelled = true,
                error = "Cancelled",
            ),
        )
        return true
    }

    private fun acceptLoop(ss: ServerSocket, pool: ExecutorService) {
        while (running.get() && !ss.isClosed) {
            val client = try {
                ss.accept()
            } catch (_: IOException) {
                if (running.get()) {
                    _events.tryEmit(HttpEvent.Error("HTTP accept loop terminated"))
                }
                break
            }

            val remoteAddr = client.inetAddress
            val localAddr = client.localAddress
            if (remoteAddr == null || localAddr == null ||
                !FtpServerEngine.isAllowedClientAddress(remoteAddr) ||
                !FtpServerEngine.isAllowedClientAddress(localAddr)
            ) {
                runCatching { client.close() }
                continue
            }

            if (openSockets.size >= config.maxClients) {
                runCatching {
                    val out = BufferedOutputStream(client.getOutputStream())
                    writeSimpleResponse(
                        out = out,
                        status = 503,
                        reason = "Service Unavailable",
                        contentType = "text/plain; charset=utf-8",
                        body = "Too many active connections\n".toByteArray(Charsets.UTF_8),
                        headOnly = false,
                        closeConnection = true,
                    )
                    client.close()
                }
                continue
            }

            openSockets.add(client)
            _activeClients.value = openSockets.size
            pool.execute {
                try {
                    handleConnection(client)
                } finally {
                    openSockets.remove(client)
                    _activeClients.value = openSockets.size
                    runCatching { client.close() }
                }
            }
        }
    }

    @Synchronized
    fun stop() {
        if (!running.compareAndSet(true, false)) return
        Diag.log(Diag.HTTP) { "engine stopping port=$boundPort livePeerSessions=${synchronized(peerSessionLock) { livePeerSessions.size }}" }
        runCatching { serverSocket?.close() }
        serverSocket = null

        val abortedSessions = ArrayList<PeerReceiveSession>()
        val tempsToDelete = HashSet<VfsPath>()
        synchronized(peerSessionLock) {
            for (s in livePeerSessions.values) {
                s.cancelled = true
                for (sock in s.activeSockets) {
                    runCatching { sock.close() }
                }
                s.activeSockets.clear()
                tempsToDelete.addAll(s.activeTempFiles)
                s.activeTempFiles.clear()
                if (!s.ended) {
                    s.ended = true
                    abortedSessions.add(s)
                }
            }
            livePeerSessions.clear()
            cancelledPeerSessions.clear()
        }

        val snapshot = synchronized(openSockets) { openSockets.toList() }
        for (sock in snapshot) {
            runCatching { sock.close() }
        }
        openSockets.clear()
        _activeClients.value = 0

        executor?.shutdownNow()
        executor = null

        synchronized(inFlightTempFiles) {
            tempsToDelete.addAll(inFlightTempFiles)
            inFlightTempFiles.clear()
        }
        if (tempsToDelete.isNotEmpty()) {
            runBlocking {
                for (tp in tempsToDelete) {
                    runCatching { fs.delete(tp) }
                }
            }
        }

        val now = System.currentTimeMillis()
        for (s in abortedSessions) {
            clearMatchedSessionToken(s)
            _events.tryEmit(
                HttpEvent.PeerSessionEnd(
                    sessionId = s.id,
                    clientIp = s.clientIp,
                    deviceName = s.deviceName,
                    files = s.completedFiles,
                    bytes = s.completedBytes,
                    durationMs = (now - s.startedAtMs).coerceAtLeast(1L),
                    ok = false,
                    cancelled = true,
                    error = "Server stopped",
                ),
            )
        }

        boundPort = -1
        _events.tryEmit(HttpEvent.Stopped)
    }

    private fun handleConnection(socket: Socket) {
        socket.soTimeout = config.socketTimeoutMs
        socket.tcpNoDelay = true
        val clientIp = socket.inetAddress?.hostAddress ?: "unknown"
        val input = BufferedInputStream(socket.getInputStream(), 32 * 1024)
        val output = BufferedOutputStream(socket.getOutputStream(), 32 * 1024)

        while (running.get() && !socket.isClosed) {
            val requestLine = try {
                readHeaderLine(input, maxBytes = 8192)
            } catch (_: IOException) {
                break
            } ?: break

            if (requestLine.isEmpty()) continue

            val parts = requestLine.split(' ')
            if (parts.size < 2) {
                writeJsonError(output, 400, "Bad Request", "Malformed HTTP request line", headOnly = false, close = true)
                break
            }
            val method = parts[0].uppercase(Locale.ROOT)
            val rawTarget = parts[1]
            val protocol = parts.getOrNull(2)?.uppercase(Locale.ROOT) ?: "HTTP/1.1"

            val headers = LinkedHashMap<String, String>()
            var duplicateHost = false
            var duplicateOrigin = false
            var duplicateSecFetchSite = false
            var duplicateReferer = false
            var headerError = false
            var headerCount = 0
            while (true) {
                val line = try {
                    readHeaderLine(input, maxBytes = 8192)
                } catch (_: IOException) {
                    headerError = true
                    null
                }
                if (line == null) {
                    headerError = true
                    break
                }
                if (line.isEmpty()) break
                headerCount++
                if (headerCount > 96) {
                    writeJsonError(output, 431, "Request Header Fields Too Large", "Too many headers", headOnly = false, close = true)
                    return
                }
                val colon = line.indexOf(':')
                if (colon > 0) {
                    val key = line.substring(0, colon).trim().lowercase(Locale.ROOT)
                    val value = line.substring(colon + 1).trim()
                    val prev = headers.put(key, value)
                    if (prev != null) {
                        when (key) {
                            "host" -> duplicateHost = true
                            "origin" -> duplicateOrigin = true
                            "sec-fetch-site" -> duplicateSecFetchSite = true
                            "referer" -> duplicateReferer = true
                        }
                    }
                }
            }
            if (headerError) break

            val connHeader = headers["connection"]?.lowercase(Locale.ROOT).orEmpty()
            var shouldClose = protocol == "HTTP/1.0" && !connHeader.contains("keep-alive") ||
                connHeader.contains("close")

            val keepConnectionOpen = runBlocking {
                dispatchRequest(
                    socket = socket,
                    clientIp = clientIp,
                    method = method,
                    rawTarget = rawTarget,
                    headers = headers,
                    duplicateHost = duplicateHost,
                    duplicateOrigin = duplicateOrigin,
                    duplicateSecFetchSite = duplicateSecFetchSite,
                    duplicateReferer = duplicateReferer,
                    input = input,
                    output = output,
                    requestWantsClose = shouldClose,
                )
            }
            if (!keepConnectionOpen) {
                break
            }
        }
    }

    private suspend fun dispatchRequest(
        socket: Socket,
        clientIp: String,
        method: String,
        rawTarget: String,
        headers: Map<String, String>,
        duplicateHost: Boolean,
        duplicateOrigin: Boolean,
        duplicateSecFetchSite: Boolean,
        duplicateReferer: Boolean,
        input: InputStream,
        output: OutputStream,
        requestWantsClose: Boolean,
    ): Boolean {
        val headOnly = method == "HEAD"
        val qIdx = rawTarget.indexOf('?')
        val rawUriPath = if (qIdx >= 0) rawTarget.substring(0, qIdx) else rawTarget
        val rawQuery = if (qIdx >= 0) rawTarget.substring(qIdx + 1) else ""

        try {
            validateRequestSecurityHeaders(
                method = method,
                headers = headers,
                duplicateHost = duplicateHost,
                duplicateOrigin = duplicateOrigin,
                duplicateSecFetchSite = duplicateSecFetchSite,
                duplicateReferer = duplicateReferer,
            )
            validateUriRoutePath(rawUriPath)
            val query = parseQueryString(rawQuery)

            // Spec §2.4 [v2]: an HTTP share auto-started for a hotspot session is confined to the hotspot interface.
            if (hotspotGate.shouldRejectForConfinement(socket.localAddress)) {
                throw HttpStatusException(403, "Forbidden", "Hotspot share is only reachable on the hotspot network", code = "iface")
            }

            return when {
                (rawUriPath == "/" || rawUriPath == "/browse") && (method == "GET" || method == "HEAD") -> {
                    handleBrowse(clientIp, rawTarget, query, output, headOnly, requestWantsClose)
                }

                rawUriPath == "/raw" && (method == "GET" || method == "HEAD") -> {
                    handleRaw(clientIp, rawTarget, query, headers, output, headOnly, requestWantsClose)
                }

                rawUriPath == "/zip" && (method == "GET" || method == "HEAD") -> {
                    handleZip(clientIp, rawTarget, query, output, headOnly)
                }

                rawUriPath == "/mkdir" && method == "POST" -> {
                    handleMkdir(clientIp, rawTarget, query, headers, input, output, requestWantsClose)
                }

                rawUriPath == "/upload" && method == "POST" -> {
                    handleUpload(clientIp, rawTarget, query, headers, input, output, requestWantsClose)
                }

                rawUriPath == "/api/peer/info" && (method == "GET" || method == "HEAD") -> {
                    handlePeerInfo(clientIp, rawTarget, output, headOnly, requestWantsClose)
                }

                rawUriPath == "/api/peer/begin" && method == "POST" -> {
                    handlePeerBegin(clientIp, rawTarget, query, headers, input, output, requestWantsClose)
                }

                rawUriPath == "/api/peer/mkdir" && method == "POST" -> {
                    handlePeerMkdir(clientIp, rawTarget, rawQuery, query, headers, input, output, requestWantsClose)
                }

                rawUriPath == "/api/peer/send" && method == "POST" -> {
                    Diag.log(Diag.PEER) {
                        "recv /api/peer/send <- $clientIp session=${query["session"].orEmpty()} " +
                            "path=${query["path"].orEmpty()} length=${headers["content-length"].orEmpty()}"
                    }
                    handlePeerSend(socket, clientIp, rawTarget, rawQuery, query, headers, input, output, requestWantsClose)
                }

                rawUriPath == "/api/peer/end" && method == "POST" -> {
                    handlePeerEnd(clientIp, rawTarget, query, headers, input, output, requestWantsClose)
                }

                rawUriPath == "/api/peer/announce" && method == "POST" -> {
                    handlePeerAnnounce(socket, clientIp, rawTarget, query, headers, input, output, requestWantsClose)
                }

                rawUriPath == "/favicon.ico" && (method == "GET" || method == "HEAD") -> {
                    writeSimpleResponse(
                        out = output,
                        status = 204,
                        reason = "No Content",
                        contentType = "image/x-icon",
                        body = ByteArray(0),
                        headOnly = true,
                        closeConnection = requestWantsClose,
                    )
                    !requestWantsClose
                }

                rawUriPath in KNOWN_HTTP_ROUTES -> {
                    drainSmallUnreadIfNoExpectContinue(socket, headers, input)
                    _events.tryEmit(HttpEvent.Request(clientIp, method, rawTarget, 405))
                    writeJsonError(output, 405, "Method Not Allowed", "Method $method not allowed", headOnly, close = true)
                    false
                }

                else -> {
                    drainSmallUnreadIfNoExpectContinue(socket, headers, input)
                    _events.tryEmit(HttpEvent.Request(clientIp, method, rawTarget, 404))
                    writeJsonError(output, 404, "Not Found", "Unknown endpoint: $rawUriPath", headOnly, close = true)
                    false
                }
            }
        } catch (e: FtpAccessDeniedException) {
            Diag.log(Diag.HTTP) { "$method $rawUriPath <- $clientIp -> 403 ${e.message.orEmpty()}" }
            drainSmallUnreadIfNoExpectContinue(socket, headers, input)
            _events.tryEmit(HttpEvent.Request(clientIp, method, rawTarget, 403))
            writeJsonError(output, 403, "Forbidden", e.message ?: "Access denied", headOnly, close = true)
            return false
        } catch (e: HttpStatusException) {
            Diag.log(if (rawUriPath.startsWith("/api/peer/")) Diag.PEER else Diag.HTTP) {
                "$method $rawUriPath <- $clientIp -> ${e.status} code=${e.code ?: "-"} ${e.message.orEmpty()}"
            }
            drainSmallUnreadIfNoExpectContinue(socket, headers, input)
            _events.tryEmit(HttpEvent.Request(clientIp, method, rawTarget, e.status))
            writeJsonError(output, e.status, e.reason, e.message ?: e.reason, headOnly, close = true, code = e.code)
            return false
        } catch (e: Exception) {
            Diag.log(if (rawUriPath.startsWith("/api/peer/")) Diag.PEER else Diag.HTTP) {
                "$method $rawUriPath <- $clientIp failed ${e.javaClass.simpleName}: ${e.message.orEmpty()}"
            }
            _events.tryEmit(HttpEvent.Error("${method} ${rawTarget}: ${e.message ?: "internal error"}"))
            runCatching {
                writeJsonError(output, 500, "Internal Server Error", e.message ?: "Internal server error", headOnly, close = true)
            }
            return false
        }
    }

    private suspend fun handleBrowse(
        clientIp: String,
        rawTarget: String,
        query: Map<String, String>,
        output: OutputStream,
        headOnly: Boolean,
        closeConnection: Boolean,
    ): Boolean {
        val relParam = query["path"].orEmpty().ifBlank { "/" }
        val resolved = resolveStrictPath(relParam)
        val dirNode = fs.stat(resolved.vfsPath)
            ?: throw HttpStatusException(404, "Not Found", AppI18n.stringsFor(languageProvider())[Str.WEB_ERR_FOLDER_NOT_FOUND])
        if (!dirNode.isDirectory) {
            throw HttpStatusException(400, "Bad Request", "Target path is not a folder")
        }

        val children = fs.list(resolved.vfsPath, includeHidden = config.showHidden)
            .sortedWith(sortComparator)

        val htmlBytes = renderBrowseHtml(
            virtualPath = resolved.virtualPath,
            entries = children,
            readOnly = config.readOnly,
        ).toByteArray(Charsets.UTF_8)

        _events.tryEmit(HttpEvent.Request(clientIp, if (headOnly) "HEAD" else "GET", rawTarget, 200))
        writeSimpleResponse(
            out = output,
            status = 200,
            reason = "OK",
            contentType = "text/html; charset=utf-8",
            body = htmlBytes,
            headOnly = headOnly,
            closeConnection = closeConnection,
            extraHeaders = listOf(
                "X-Frame-Options" to "DENY",
                "Content-Security-Policy" to "frame-ancestors 'none'",
            ),
        )
        return !closeConnection
    }

    private suspend fun handleRaw(
        clientIp: String,
        rawTarget: String,
        query: Map<String, String>,
        headers: Map<String, String>,
        output: OutputStream,
        headOnly: Boolean,
        closeConnection: Boolean,
    ): Boolean {
        val relParam = query["path"]?.takeIf { it.isNotBlank() }
            ?: throw HttpStatusException(400, "Bad Request", "Missing 'path' query parameter")
        val resolved = resolveStrictPath(relParam)
        val node = fs.stat(resolved.vfsPath)
            ?: throw HttpStatusException(404, "Not Found", "File not found")
        if (node.isDirectory) {
            throw HttpStatusException(400, "Bad Request", "Cannot stream directory via /raw; use /zip")
        }

        val totalSize = node.size.coerceAtLeast(0L)
        val forceDownload = query["download"] == "1" || query["download"].equals("true", ignoreCase = true)
        val dispositionType = if (forceDownload) "attachment" else "inline"
        val dispositionHeader = buildContentDisposition(dispositionType, node.name)
        val contentType = resolveHttpContentType(node)
        // Omit `CSP: sandbox` for inline PDF so built-in browser PDF viewers keep rendering cleanly.
        val isInlinePdf = !forceDownload &&
            contentType.substringBefore(';').trim().equals("application/pdf", ignoreCase = true)

        val rangeHeader = headers["range"]
        if (rangeHeader != null) {
            val byteRange = parseByteRange(rangeHeader, totalSize)
            if (byteRange == null) {
                _events.tryEmit(HttpEvent.Request(clientIp, if (headOnly) "HEAD" else "GET", rawTarget, 416))
                writeHeaders(
                    out = output,
                    status = 416,
                    reason = "Range Not Satisfiable",
                    headers = listOf(
                        "Content-Type" to "text/plain; charset=utf-8",
                        "Content-Range" to "bytes */$totalSize",
                        "Accept-Ranges" to "bytes",
                        "Content-Length" to "0",
                        "Connection" to if (closeConnection) "close" else "keep-alive",
                    ),
                )
                output.flush()
                return !closeConnection
            }

            val (start, end) = byteRange
            val sliceLength = end - start + 1L
            val partialHeaders = ArrayList<Pair<String, String>>(7).apply {
                add("Content-Type" to contentType)
                add("Content-Length" to sliceLength.toString())
                add("Content-Range" to "bytes $start-$end/$totalSize")
                add("Accept-Ranges" to "bytes")
                add("Content-Disposition" to dispositionHeader)
                if (!isInlinePdf) {
                    add("Content-Security-Policy" to "sandbox")
                }
                add("Connection" to if (closeConnection) "close" else "keep-alive")
            }
            _events.tryEmit(HttpEvent.Request(clientIp, if (headOnly) "HEAD" else "GET", rawTarget, 206))
            writeHeaders(
                out = output,
                status = 206,
                reason = "Partial Content",
                headers = partialHeaders,
            )
            if (headOnly) {
                output.flush()
                return !closeConnection
            }

            val t0 = System.currentTimeMillis()
            val sent = fs.openInput(resolved.vfsPath, offset = start).use { fileIn ->
                copyExact(fileIn, output, sliceLength)
            }
            output.flush()
            val elapsed = (System.currentTimeMillis() - t0).coerceAtLeast(1L)
            _events.tryEmit(
                HttpEvent.Transfer(
                    clientIp = clientIp,
                    direction = HttpTransferDirection.DOWNLOAD,
                    path = resolved.virtualPath,
                    bytes = sent,
                    durationMs = elapsed,
                ),
            )
            return sent == sliceLength && !closeConnection
        }

        val fullHeaders = ArrayList<Pair<String, String>>(6).apply {
            add("Content-Type" to contentType)
            add("Content-Length" to totalSize.toString())
            add("Accept-Ranges" to "bytes")
            add("Content-Disposition" to dispositionHeader)
            if (!isInlinePdf) {
                add("Content-Security-Policy" to "sandbox")
            }
            add("Connection" to if (closeConnection) "close" else "keep-alive")
        }
        _events.tryEmit(HttpEvent.Request(clientIp, if (headOnly) "HEAD" else "GET", rawTarget, 200))
        writeHeaders(
            out = output,
            status = 200,
            reason = "OK",
            headers = fullHeaders,
        )
        if (headOnly) {
            output.flush()
            return !closeConnection
        }

        val t0 = System.currentTimeMillis()
        val sent = fs.openInput(resolved.vfsPath, offset = 0L).use { fileIn ->
            copyExact(fileIn, output, totalSize)
        }
        output.flush()
        val elapsed = (System.currentTimeMillis() - t0).coerceAtLeast(1L)
        _events.tryEmit(
            HttpEvent.Transfer(
                clientIp = clientIp,
                direction = HttpTransferDirection.DOWNLOAD,
                path = resolved.virtualPath,
                bytes = sent,
                durationMs = elapsed,
            ),
        )
        return sent == totalSize && !closeConnection
    }

    private suspend fun handleZip(
        clientIp: String,
        rawTarget: String,
        query: Map<String, String>,
        output: OutputStream,
        headOnly: Boolean,
    ): Boolean {
        val relParam = query["path"].orEmpty().ifBlank { "/" }
        val resolved = resolveStrictPath(relParam)
        val rootNode = fs.stat(resolved.vfsPath)
            ?: throw HttpStatusException(404, "Not Found", AppI18n.stringsFor(languageProvider())[Str.WEB_ERR_FOLDER_NOT_FOUND])

        val baseArchiveStem = if (resolved.virtualPath == "/") {
            config.root.displayName.takeIf { it.isNotBlank() && it != "/" } ?: "files"
        } else {
            rootNode.name.ifBlank { "folder" }
        }
        val zipFileName = if (baseArchiveStem.endsWith(".zip", ignoreCase = true)) {
            baseArchiveStem
        } else {
            "$baseArchiveStem.zip"
        }

        _events.tryEmit(HttpEvent.Request(clientIp, if (headOnly) "HEAD" else "GET", rawTarget, 200))
        writeHeaders(
            out = output,
            status = 200,
            reason = "OK",
            headers = listOf(
                "Content-Type" to "application/zip",
                "Content-Disposition" to buildContentDisposition("attachment", zipFileName),
                "Cache-Control" to "no-store",
                "Connection" to "close",
            ),
        )
        if (headOnly) {
            output.flush()
            return false
        }

        val t0 = System.currentTimeMillis()
        val countingOut = CountingOutputStream(output)
        val addedEntries = HashSet<String>()
        ZipOutputStream(countingOut, Charsets.UTF_8).use { zos ->
            suspend fun writeTree(node: VfsNode, entryRelPath: String) {
                if (node.isSymlink) return
                pathResolver.ensureLocalInside(node.path)
                if (node.isDirectory) {
                    if (entryRelPath.isNotEmpty()) {
                        val dirEntryName = "${entryRelPath.trimEnd('/')}/"
                        if (addedEntries.add(dirEntryName)) {
                            val ze = ZipEntry(dirEntryName)
                            if (node.lastModified > 0L) ze.time = node.lastModified
                            zos.putNextEntry(ze)
                            zos.closeEntry()
                        }
                    }
                    val kids = fs.list(node.path, includeHidden = config.showHidden)
                        .sortedWith(sortComparator)
                    for (child in kids) {
                        val childRel = if (entryRelPath.isEmpty()) {
                            child.name
                        } else {
                            "${entryRelPath.trimEnd('/')}/${child.name}"
                        }
                        writeTree(child, childRel)
                    }
                } else {
                    val fileEntryName = entryRelPath.ifEmpty { node.name }
                    if (!addedEntries.add(fileEntryName)) return
                    val ze = ZipEntry(fileEntryName)
                    if (node.lastModified > 0L) ze.time = node.lastModified
                    zos.putNextEntry(ze)
                    fs.openInput(node.path, 0L).use { fileIn ->
                        val buf = ByteArray(64 * 1024)
                        while (true) {
                            val n = fileIn.read(buf)
                            if (n < 0) break
                            if (n > 0) zos.write(buf, 0, n)
                        }
                    }
                    zos.closeEntry()
                }
            }

            if (rootNode.isDirectory) {
                val topPrefix = if (resolved.virtualPath == "/") "" else rootNode.name
                writeTree(rootNode, topPrefix)
            } else {
                writeTree(rootNode, rootNode.name)
            }
            zos.finish()
        }
        output.flush()
        val elapsed = (System.currentTimeMillis() - t0).coerceAtLeast(1L)
        _events.tryEmit(
            HttpEvent.Transfer(
                clientIp = clientIp,
                direction = HttpTransferDirection.DOWNLOAD,
                path = "${resolved.virtualPath} (.zip)",
                bytes = countingOut.bytesWritten,
                durationMs = elapsed,
            ),
        )
        return false
    }

    private suspend fun handleMkdir(
        clientIp: String,
        rawTarget: String,
        query: Map<String, String>,
        headers: Map<String, String>,
        input: InputStream,
        output: OutputStream,
        closeConnection: Boolean,
    ): Boolean {
        val bodyInfo = prepareRequestBody(headers, input, sendContinueIfNeeded = false)
        drainSmallBodyIfBounded(bodyInfo)

        val s = AppI18n.stringsFor(languageProvider())
        if (config.readOnly) {
            throw FtpAccessDeniedException(s[Str.WEB_ERR_READ_ONLY])
        }

        val parentRel = query["path"].orEmpty().ifBlank { "/" }
        val rawFolderName = query["name"] ?: ""
        val cleanName = validateLeafName(rawFolderName)

        val resolvedParent = resolveStrictPath(parentRel)
        val parentNode = fs.stat(resolvedParent.vfsPath)
            ?: throw HttpStatusException(404, "Not Found", s[Str.WEB_ERR_PARENT_NOT_FOUND])
        if (!parentNode.isDirectory) {
            throw HttpStatusException(400, "Bad Request", s[Str.WEB_ERR_PARENT_NOT_FOLDER])
        }

        val candidateChild = fs.child(resolvedParent.vfsPath, cleanName)
        pathResolver.ensureLocalInside(candidateChild)

        val existing = fs.stat(candidateChild)
        if (existing != null && !existing.isDirectory) {
            throw HttpStatusException(409, "Conflict", s.format(Str.WEB_ERR_FILE_EXISTS, cleanName))
        }
        if (existing == null) {
            fs.createDirectory(resolvedParent.vfsPath, cleanName)
        }

        val createdVirtual = if (resolvedParent.virtualPath == "/") {
            "/$cleanName"
        } else {
            "${resolvedParent.virtualPath}/$cleanName"
        }

        _events.tryEmit(HttpEvent.Request(clientIp, "POST", rawTarget, 201))
        val payload = MiniJson.stringify(
            MiniJson.obj(
                "ok" to JsonValue.Bool(true),
                "path" to JsonValue.Str(createdVirtual),
            ),
        ).toByteArray(Charsets.UTF_8)

        val closeAfter = closeConnection || bodyInfo.requiresClose
        writeSimpleResponse(
            out = output,
            status = 201,
            reason = "Created",
            contentType = "application/json; charset=utf-8",
            body = payload,
            headOnly = false,
            closeConnection = closeAfter,
        )
        return !closeAfter
    }

    private suspend fun handleUpload(
        clientIp: String,
        rawTarget: String,
        query: Map<String, String>,
        headers: Map<String, String>,
        input: InputStream,
        output: OutputStream,
        closeConnection: Boolean,
    ): Boolean {
        val s = AppI18n.stringsFor(languageProvider())
        if (config.readOnly) {
            throw FtpAccessDeniedException(s[Str.WEB_ERR_READ_ONLY])
        }

        val dirRel = query["path"].orEmpty().ifBlank { "/" }
        val resolvedDir = resolveStrictPath(dirRel)
        val dirNode = fs.stat(resolvedDir.vfsPath)
            ?: throw HttpStatusException(404, "Not Found", s[Str.WEB_ERR_DEST_NOT_FOUND])
        if (!dirNode.isDirectory) {
            throw HttpStatusException(400, "Bad Request", s[Str.WEB_ERR_DEST_NOT_FOLDER])
        }

        val contentType = headers["content-type"].orEmpty()
        val isMultipart = contentType.startsWith("multipart/form-data", ignoreCase = true)

        if (!isMultipart) {
            val rawFileName = query["name"] ?: ""
            val leafName = validateLeafName(rawFileName)
            val candidateChild = fs.child(resolvedDir.vfsPath, leafName)
            pathResolver.ensureLocalInside(candidateChild)

            val existing = fs.stat(candidateChild)
            if (existing?.isDirectory == true) {
                throw HttpStatusException(409, "Conflict", s.format(Str.WEB_ERR_FOLDER_EXISTS, leafName))
            }

            val bodyInfo = prepareRequestBody(headers, input, sendContinueIfNeeded = true, rawOut = output)
            val targetPath = existing?.path
                ?: fs.createFile(resolvedDir.vfsPath, leafName, PathUtils.guessMimeType(leafName))

            val t0 = System.currentTimeMillis()
            var written = 0L
            var truncated = false
            fs.openOutput(targetPath, append = false).useAbortable(
                shouldAbort = {
                    val expected = bodyInfo.boundedLength
                    truncated = expected != null && written < expected
                    truncated
                },
            ) { fileOut ->
                val buf = ByteArray(64 * 1024)
                while (true) {
                    val n = bodyInfo.stream.read(buf)
                    if (n < 0) break
                    if (n > 0) {
                        fileOut.write(buf, 0, n)
                        written += n
                    }
                }
                fileOut.flush()
            }
            if (truncated) {
                if (existing == null && targetPath !is VfsPath.ICloud) {
                    runCatching { fs.delete(targetPath) }
                }
                throw HttpStatusException(400, "Bad Request", "Incomplete upload body")
            }
            val elapsed = (System.currentTimeMillis() - t0).coerceAtLeast(1L)
            val virtualFilePath = if (resolvedDir.virtualPath == "/") {
                "/$leafName"
            } else {
                "${resolvedDir.virtualPath}/$leafName"
            }

            _events.tryEmit(HttpEvent.Request(clientIp, "POST", rawTarget, 201))
            _events.tryEmit(
                HttpEvent.Transfer(
                    clientIp = clientIp,
                    direction = HttpTransferDirection.UPLOAD,
                    path = virtualFilePath,
                    bytes = written,
                    durationMs = elapsed,
                ),
            )

            val respJson = MiniJson.stringify(
                MiniJson.obj(
                    "ok" to JsonValue.Bool(true),
                    "name" to JsonValue.Str(leafName),
                    "path" to JsonValue.Str(virtualFilePath),
                    "bytes" to JsonValue.Num(written),
                ),
            ).toByteArray(Charsets.UTF_8)

            val closeAfter = closeConnection || bodyInfo.requiresClose
            writeSimpleResponse(
                out = output,
                status = 201,
                reason = "Created",
                contentType = "application/json; charset=utf-8",
                body = respJson,
                headOnly = false,
                closeConnection = closeAfter,
            )
            return !closeAfter
        }

        // Multipart upload (`multipart/form-data; boundary=...`)
        val boundary = extractMultipartBoundary(contentType)
            ?: throw HttpStatusException(400, "Bad Request", "Missing multipart boundary")

        val bodyInfo = prepareRequestBody(headers, input, sendContinueIfNeeded = true, rawOut = output)
        val (filesCount, totalBytes) = receiveMultipartFiles(
            bodyStream = bodyInfo.stream,
            boundary = boundary,
            resolvedDir = resolvedDir,
            fallbackName = query["name"],
            clientIp = clientIp,
        )

        if (filesCount == 0) {
            throw HttpStatusException(400, "Bad Request", "No files found in multipart upload")
        }

        _events.tryEmit(HttpEvent.Request(clientIp, "POST", rawTarget, 201))
        val respJson = MiniJson.stringify(
            MiniJson.obj(
                "ok" to JsonValue.Bool(true),
                "files" to JsonValue.Num(filesCount.toLong()),
                "bytes" to JsonValue.Num(totalBytes),
            ),
        ).toByteArray(Charsets.UTF_8)

        val closeAfter = closeConnection || bodyInfo.requiresClose
        writeSimpleResponse(
            out = output,
            status = 201,
            reason = "Created",
            contentType = "application/json; charset=utf-8",
            body = respJson,
            headOnly = false,
            closeConnection = closeAfter,
        )
        return !closeAfter
    }

    private suspend fun receiveMultipartFiles(
        bodyStream: InputStream,
        boundary: String,
        resolvedDir: ResolvedHttpPath,
        fallbackName: String?,
        clientIp: String,
    ): Pair<Int, Long> {
        val reader = MultipartStreamReader(bodyStream)
        val firstMarker = "--$boundary"
        val endMarker = "--$boundary--"
        val nextDelimiter = "\r\n--$boundary".toByteArray(Charsets.ISO_8859_1)

        // Skip preamble lines until initial `--boundary`
        while (true) {
            val line = reader.readCrlfLine(maxBytes = 8192)
                ?: throw HttpStatusException(400, "Bad Request", "Incomplete multipart preamble")
            if (line == endMarker) return 0 to 0L
            if (line == firstMarker) break
        }

        var uploadedFiles = 0
        var uploadedBytes = 0L

        while (true) {
            val partHeaders = LinkedHashMap<String, String>()
            while (true) {
                val hLine = reader.readCrlfLine(maxBytes = 8192)
                    ?: throw HttpStatusException(400, "Bad Request", "Unexpected EOF in multipart headers")
                if (hLine.isEmpty()) break
                val colon = hLine.indexOf(':')
                if (colon > 0) {
                    partHeaders[hLine.substring(0, colon).trim().lowercase(Locale.ROOT)] =
                        hLine.substring(colon + 1).trim()
                }
            }

            val disp = partHeaders["content-disposition"].orEmpty()
            val partFileName = extractDispositionFileName(disp) ?: fallbackName

            var isFinalBoundary = false
            if (!partFileName.isNullOrBlank()) {
                val leafName = validateLeafName(partFileName)
                val candidateChild = fs.child(resolvedDir.vfsPath, leafName)
                pathResolver.ensureLocalInside(candidateChild)
                val existing = fs.stat(candidateChild)
                if (existing?.isDirectory == true) {
                    throw HttpStatusException(
                        409,
                        "Conflict",
                        AppI18n.stringsFor(languageProvider()).format(Str.WEB_ERR_FOLDER_EXISTS, leafName),
                    )
                }
                val targetPath = existing?.path
                    ?: fs.createFile(resolvedDir.vfsPath, leafName, PathUtils.guessMimeType(leafName))

                val t0 = System.currentTimeMillis()
                var partBytes = 0L
                fs.openOutput(targetPath, append = false).useAbortable { fileOut ->
                    val res = reader.streamUntilBoundary(nextDelimiter, fileOut)
                    partBytes = res.first
                    isFinalBoundary = res.second
                    fileOut.flush()
                }
                val elapsed = (System.currentTimeMillis() - t0).coerceAtLeast(1L)
                val virtualFilePath = if (resolvedDir.virtualPath == "/") {
                    "/$leafName"
                } else {
                    "${resolvedDir.virtualPath}/$leafName"
                }
                uploadedFiles++
                uploadedBytes += partBytes
                _events.tryEmit(
                    HttpEvent.Transfer(
                        clientIp = clientIp,
                        direction = HttpTransferDirection.UPLOAD,
                        path = virtualFilePath,
                        bytes = partBytes,
                        durationMs = elapsed,
                    ),
                )
            } else {
                val (_, finalFlag) = reader.streamUntilBoundary(nextDelimiter, NullOutputStream)
                isFinalBoundary = finalFlag
            }

            if (isFinalBoundary) break
        }

        // Drain any trailing epilogue bytes in bounded stream cleanly
        val drain = ByteArray(1024)
        while (bodyStream.read(drain) >= 0) {
            // drain epilogue
        }

        return uploadedFiles to uploadedBytes
    }

    private fun handlePeerInfo(
        clientIp: String,
        rawTarget: String,
        output: OutputStream,
        headOnly: Boolean,
        closeConnection: Boolean,
    ): Boolean {
        val cleanName = PeerPathPolicy.sanitizeDisplayName(config.deviceName, 64).ifEmpty { "Files" }
        val cleanVer = PeerPathPolicy.sanitizeDisplayName(config.appVersion, 16).ifEmpty { "1.0.6" }
        val effectivePort = if (boundPort > 0) boundPort else config.port
        val body = MiniJson.stringify(
            MiniJson.obj(
                "app" to JsonValue.Str("Files"),
                "proto" to JsonValue.Num(1),
                "id" to JsonValue.Str(config.deviceId),
                "name" to JsonValue.Str(cleanName),
                "ver" to JsonValue.Str(cleanVer),
                "readOnly" to JsonValue.Bool(config.readOnly),
                "port" to JsonValue.Num(effectivePort),
                "os" to JsonValue.Str(config.platform),
                "hotspot" to JsonValue.Bool(hotspotGate.isHosting),
            ),
        ).toByteArray(Charsets.UTF_8)

        _events.tryEmit(HttpEvent.Request(clientIp, if (headOnly) "HEAD" else "GET", rawTarget, 200))
        writeSimpleResponse(
            out = output,
            status = 200,
            reason = "OK",
            contentType = "application/json; charset=utf-8",
            body = body,
            headOnly = headOnly,
            closeConnection = closeConnection,
        )
        return !closeConnection
    }

    private fun handlePeerBegin(
        clientIp: String,
        rawTarget: String,
        query: Map<String, String>,
        headers: Map<String, String>,
        input: InputStream,
        output: OutputStream,
        closeConnection: Boolean,
    ): Boolean {
        if (config.readOnly) {
            throw FtpAccessDeniedException("Server is in read-only mode")
        }

        val bodyInfo = prepareRequestBody(headers, input, sendContinueIfNeeded = false)
        drainSmallBodyIfBounded(bodyInfo)

        val now = clock()
        sweepExpiredPeerSessions(now)

        // Spec §2.4 token gate: while a BLE / Files-QR session is armed, `tok` must match (constant-time).
        val providedTok = query["tok"]?.trim()
        val gate = hotspotGate.checkBeginToken(providedTok)
        Diag.log(Diag.PEER) {
            "recv /api/peer/begin <- $clientIp device=${query["device"].orEmpty()} files=${query["files"].orEmpty()} " +
                "bytes=${query["bytes"].orEmpty()} tok=${query["tok"].orEmpty()} gate=$gate"
        }
        if (gate == HotspotSessionGate.BeginGate.REJECTED) {
            throw HttpStatusException(403, "Forbidden", "Session token required", code = "token")
        }

        val expectedFiles = query["files"]?.toIntOrNull()?.coerceAtLeast(0) ?: 0
        val expectedBytes = query["bytes"]?.toLongOrNull()?.coerceAtLeast(0L) ?: 0L
        val senderDevice = PeerPathPolicy.sanitizeDisplayName(query["device"].orEmpty(), 64)
            .ifEmpty { clientIp }

        if (gate != HotspotSessionGate.BeginGate.MATCHED) {
            if (!peerReceiveAllowed()) {
                throw HttpStatusException(403, "Forbidden", "Receiver is not discoverable", code = "not_discoverable")
            }
            val approver = peerBeginApprover
            if (approver != null) {
                Diag.log(Diag.PEER) { "begin from $clientIp needs approval prompt (no pre-approved token match)" }
                val approved = runCatching {
                    approver(PeerBeginOffer(clientIp, senderDevice, expectedFiles, expectedBytes))
                }.getOrDefault(false)
                Diag.log(Diag.PEER) { "begin approval from $clientIp -> ${if (approved) "accepted" else "declined"}" }
                if (!approved) {
                    throw HttpStatusException(403, "Forbidden", "Transfer declined", code = "declined")
                }
            }
        }

        val sessionId = UUID.randomUUID().toString().replace("-", "").take(16)
        val session = PeerReceiveSession(
            id = sessionId,
            shortTag = sessionId.take(8),
            clientIp = clientIp,
            deviceName = senderDevice,
            expectedFiles = expectedFiles,
            expectedBytes = expectedBytes,
            startedAtMs = now,
            tokenGated = gate == HotspotSessionGate.BeginGate.MATCHED,
            matchedToken = if (gate == HotspotSessionGate.BeginGate.MATCHED) providedTok else null,
        )

        synchronized(peerSessionLock) {
            if (livePeerSessions.size >= MAX_PEER_SESSIONS) {
                throw HttpStatusException(503, "Service Unavailable", "Too many concurrent peer transfer sessions")
            }
            livePeerSessions[sessionId] = session
        }
        Diag.log(Diag.PEER) { "begin accepted session=$sessionId from $clientIp tokenGated=${session.tokenGated}" }

        _events.tryEmit(HttpEvent.Request(clientIp, "POST", rawTarget, 200))
        _events.tryEmit(
            HttpEvent.PeerSessionStart(
                sessionId = sessionId,
                clientIp = clientIp,
                deviceName = senderDevice,
                totalFiles = expectedFiles,
                totalBytes = expectedBytes,
                tokenGated = session.tokenGated,
            ),
        )

        val respBytes = MiniJson.stringify(
            MiniJson.obj(
                "ok" to JsonValue.Bool(true),
                "session" to JsonValue.Str(sessionId),
            ),
        ).toByteArray(Charsets.UTF_8)

        val closeAfter = closeConnection || bodyInfo.requiresClose
        writeSimpleResponse(
            out = output,
            status = 200,
            reason = "OK",
            contentType = "application/json; charset=utf-8",
            body = respBytes,
            headOnly = false,
            closeConnection = closeAfter,
        )
        return !closeAfter
    }

    private fun clearMatchedSessionToken(session: PeerReceiveSession) {
        if (!session.tokenGated) return
        val tok = session.matchedToken
        if (tok != null) {
            hotspotGate.clearSessionTokenIfMatches(tok)
        } else {
            hotspotGate.clearSessionToken()
        }
    }

    /**
     * `POST /api/peer/announce?tok=<32hex>&port=<n>&id=<id>&name=<n>&os=<os>` (spec §2.3 step 5, §2.4).
     * - Announce token armed (BLE `lohs-s`): `tok` must match; single-use. While hosting, must arrive on the
     *   hotspot interface (checked BEFORE consuming the token so a spoof on `wlan0` cannot burn it).
     * - No token armed, Hotspot Direct [HotspotSessionGate.isOpenAnnounce]: `tok` may be absent; admitted only on the
     *   hotspot interface from inside the hotspot subnet, rate-limited (`429` when over budget).
     * - Otherwise `403 {"code":"token"}`.
     */
    private fun handlePeerAnnounce(
        socket: Socket,
        clientIp: String,
        rawTarget: String,
        query: Map<String, String>,
        headers: Map<String, String>,
        input: InputStream,
        output: OutputStream,
        closeConnection: Boolean,
    ): Boolean {
        val bodyInfo = prepareRequestBody(headers, input, sendContinueIfNeeded = false)
        drainSmallBodyIfBounded(bodyInfo)

        val mode = hotspotGate.announceMode
        Diag.log(Diag.PEER) {
            "recv /api/peer/announce <- $clientIp local=${socket.localAddress?.hostAddress} mode=$mode " +
                "hosting=${hotspotGate.isHosting} onHotspotIface=${hotspotGate.isOnHotspotInterface(socket.localAddress)} " +
                "port=${query["port"].orEmpty()} id=${query["id"].orEmpty()} os=${query["os"].orEmpty()} tok=${query["tok"].orEmpty()}"
        }
        if (mode == HotspotSessionGate.AnnounceMode.CLOSED) {
            throw HttpStatusException(403, "Forbidden", "No hotspot session is waiting for an announce", code = "token")
        }
        if ((hotspotGate.isHosting || mode == HotspotSessionGate.AnnounceMode.OPEN) &&
            !hotspotGate.isOnHotspotInterface(socket.localAddress)
        ) {
            throw HttpStatusException(403, "Forbidden", "Announce must arrive on the hotspot network", code = "token")
        }
        val port = query["port"]?.trim()?.toIntOrNull()
        if (port == null || port !in 1..65535) {
            throw HttpStatusException(400, "Bad Request", "Missing or invalid 'port' parameter")
        }
        val id = query["id"]?.trim()?.take(128).orEmpty().ifEmpty { "$clientIp:$port" }
        val open = when (mode) {
            HotspotSessionGate.AnnounceMode.TOKEN -> {
                // Bound to `id` on first use: the same peer may re-announce (new port after a listener restart).
                if (!hotspotGate.consumeAnnounceToken(query["tok"]?.trim(), id)) {
                    throw HttpStatusException(403, "Forbidden", "Invalid or expired session token", code = "token")
                }
                false
            }
            else -> {
                when (hotspotGate.admitOpenAnnounce(socket.localAddress, socket.inetAddress, id)) {
                    HotspotSessionGate.OpenAnnounce.ACCEPTED -> Unit
                    HotspotSessionGate.OpenAnnounce.RATE_LIMITED ->
                        throw HttpStatusException(429, "Too Many Requests", "Too many announces — retry later", code = "rate")
                    HotspotSessionGate.OpenAnnounce.WRONG_NETWORK ->
                        throw HttpStatusException(403, "Forbidden", "Announce must come from the hotspot network", code = "token")
                    HotspotSessionGate.OpenAnnounce.CLOSED ->
                        throw HttpStatusException(403, "Forbidden", "No hotspot session is waiting for an announce", code = "token")
                }
                true
            }
        }
        val name = PeerPathPolicy.sanitizeDisplayName(query["name"].orEmpty(), 64).ifEmpty { clientIp }
        val os = query["os"]?.trim()?.lowercase(Locale.ROOT)?.takeIf { it == "android" || it == "ios" }

        _events.tryEmit(HttpEvent.Request(clientIp, "POST", rawTarget, 200))
        Diag.log(Diag.PEER) { "announce accepted from $clientIp:$port id=$id open=$open" }
        _events.tryEmit(HttpEvent.PeerAnnounce(clientIp = clientIp, port = port, id = id, name = name, os = os, open = open))

        val respBytes = MiniJson.stringify(
            MiniJson.obj(
                "ok" to JsonValue.Bool(true),
                "ip" to JsonValue.Str(clientIp),
            ),
        ).toByteArray(Charsets.UTF_8)
        val closeAfter = closeConnection || bodyInfo.requiresClose
        writeSimpleResponse(
            out = output,
            status = 200,
            reason = "OK",
            contentType = "application/json; charset=utf-8",
            body = respBytes,
            headOnly = false,
            closeConnection = closeAfter,
        )
        return !closeAfter
    }

    private suspend fun handlePeerMkdir(
        clientIp: String,
        rawTarget: String,
        rawQuery: String,
        query: Map<String, String>,
        headers: Map<String, String>,
        input: InputStream,
        output: OutputStream,
        closeConnection: Boolean,
    ): Boolean {
        if (config.readOnly) {
            throw FtpAccessDeniedException("Server is in read-only mode")
        }

        val sessionId = query["session"]?.trim().orEmpty()
        if (sessionId.isEmpty()) {
            throw HttpStatusException(400, "Bad Request", "Missing 'session' parameter", code = "missing")
        }
        lookupActiveSessionOrThrow(sessionId)

        val rawPathParam = extractRawQueryParam(rawQuery, "path")
            ?: throw HttpStatusException(400, "Bad Request", "Missing 'path' query parameter")
        val isFatSafe = config.root is VfsPath.Saf
        val segments = PeerPathPolicy.validateRelPath(rawPathParam, fatSafe = isFatSafe)

        val bodyInfo = prepareRequestBody(headers, input, sendContinueIfNeeded = false)
        drainSmallBodyIfBounded(bodyInfo)

        val resolvedDir = ensurePeerDirectoryChain(segments)
        applyValidMtimeIfPresent(resolvedDir.vfsPath, query["mtime"])

        _events.tryEmit(HttpEvent.Request(clientIp, "POST", rawTarget, 201))
        val respBytes = MiniJson.stringify(
            MiniJson.obj(
                "ok" to JsonValue.Bool(true),
                "path" to JsonValue.Str(resolvedDir.virtualPath),
            ),
        ).toByteArray(Charsets.UTF_8)

        val closeAfter = closeConnection || bodyInfo.requiresClose
        writeSimpleResponse(
            out = output,
            status = 201,
            reason = "Created",
            contentType = "application/json; charset=utf-8",
            body = respBytes,
            headOnly = false,
            closeConnection = closeAfter,
        )
        return !closeAfter
    }

    private suspend fun handlePeerSend(
        socket: Socket,
        clientIp: String,
        rawTarget: String,
        rawQuery: String,
        query: Map<String, String>,
        headers: Map<String, String>,
        input: InputStream,
        output: OutputStream,
        closeConnection: Boolean,
    ): Boolean {
        // All 403 / 400 / 409 / 410 / 411 / 507 checks run BEFORE sending HTTP/1.1 100 Continue!
        if (config.readOnly) {
            throw FtpAccessDeniedException("Server is in read-only mode")
        }

        val sessionId = query["session"]?.trim().orEmpty()
        if (sessionId.isEmpty()) {
            throw HttpStatusException(400, "Bad Request", "Missing 'session' parameter", code = "missing")
        }
        val session = lookupActiveSessionOrThrow(sessionId)

        val te = headers["transfer-encoding"]?.lowercase(Locale.ROOT).orEmpty()
        val clHeader = headers["content-length"]
        if (te.contains("chunked") || clHeader == null) {
            throw HttpStatusException(411, "Length Required", "Content-Length header is required")
        }
        val contentLength = clHeader.trim().toLongOrNull()
        if (contentLength == null || contentLength < 0L) {
            throw HttpStatusException(400, "Bad Request", "Invalid Content-Length header")
        }

        val sizeParamStr = query["size"]?.trim()?.takeIf { it.isNotEmpty() }
        if (sizeParamStr != null) {
            val sizeParam = sizeParamStr.toLongOrNull()
                ?: throw HttpStatusException(400, "Bad Request", "Invalid size parameter")
            if (sizeParam != contentLength) {
                throw HttpStatusException(400, "Bad Request", "size parameter does not match Content-Length")
            }
        }

        val conflictPolicy = PeerConflictPolicy.fromWire(query["conflict"])
            ?: throw HttpStatusException(400, "Bad Request", "Invalid conflict policy")

        val rawPathParam = extractRawQueryParam(rawQuery, "path")
            ?: throw HttpStatusException(400, "Bad Request", "Missing 'path' query parameter")
        val isFatSafe = config.root is VfsPath.Saf
        val relSegments = PeerPathPolicy.validateRelPath(rawPathParam, fatSafe = isFatSafe)
        val dirSegments = relSegments.dropLast(1)
        val desiredLeafName = relSegments.last()
        val relDisplay = relSegments.joinToString("/")

        // Free-space check with 64 MB reserve (MUST-5)
        val spaceInfo = fs.space(config.root)
        if (spaceInfo != null) {
            val usableBytes = spaceInfo.second
            if (usableBytes - contentLength < config.freeSpaceReserveBytes) {
                throw HttpStatusException(507, "Insufficient Storage", "Not enough free storage space")
            }
        }

        val resolvedDir = ensurePeerDirectoryChain(dirSegments)
        val candidateFinal = fs.child(resolvedDir.vfsPath, desiredLeafName)
        pathResolver.ensureLocalInside(candidateFinal)

        val existingInitial = fs.stat(candidateFinal)
        if (existingInitial != null) {
            if (existingInitial.isSymlink) {
                throw FtpAccessDeniedException("Target path is a symbolic link")
            }
            if (existingInitial.isDirectory) {
                throw HttpStatusException(409, "Conflict", "A folder named '$desiredLeafName' already exists")
            }
            if (conflictPolicy == PeerConflictPolicy.SKIP) {
                val expectsContinue = headers["expect"]?.equals("100-continue", ignoreCase = true) == true
                if (!expectsContinue && contentLength > 0L) {
                    val bounded = BoundedInputStream(input, contentLength)
                    val drain = ByteArray(16 * 1024)
                    while (bounded.read(drain) >= 0) {
                        // drain body sent without 100-continue
                    }
                }
                val skipVirtual = "${resolvedDir.virtualPath}/$desiredLeafName"
                _events.tryEmit(HttpEvent.Request(clientIp, "POST", rawTarget, 200))
                val skipBytes = MiniJson.stringify(
                    MiniJson.obj(
                        "ok" to JsonValue.Bool(true),
                        "name" to JsonValue.Str(desiredLeafName),
                        "path" to JsonValue.Str(skipVirtual),
                        "bytes" to JsonValue.Num(0L),
                        "skipped" to JsonValue.Bool(true),
                    ),
                ).toByteArray(Charsets.UTF_8)
                val closeSkip = closeConnection || (expectsContinue && contentLength > 0L)
                writeSimpleResponse(
                    out = output,
                    status = 200,
                    reason = "OK",
                    contentType = "application/json; charset=utf-8",
                    body = skipBytes,
                    headOnly = false,
                    closeConnection = closeSkip,
                )
                return !closeSkip
            }
        }

        val sessionTag = session.shortTag
        val tempLeafName = buildTempPartName(desiredLeafName, sessionTag)
        val candidateTemp = fs.child(resolvedDir.vfsPath, tempLeafName)
        pathResolver.ensureLocalInside(candidateTemp)

        val existingTemp = fs.stat(candidateTemp)
        if (existingTemp != null) {
            if (existingTemp.isSymlink) {
                throw FtpAccessDeniedException("Temporary path is a symbolic link")
            }
            if (existingTemp.isDirectory) {
                throw HttpStatusException(409, "Conflict", "Temporary path collides with a folder")
            }
            runCatching { fs.delete(existingTemp.path) }
        }

        synchronized(peerSessionLock) {
            if (session.cancelled || session.id in cancelledPeerSessions) {
                throw HttpStatusException(410, "Gone", "Transfer rejected by receiver")
            }
            session.lastActiveMs = System.currentTimeMillis()
            session.activeSockets.add(socket)
        }

        var tempCreatedPath: VfsPath? = null
        var renamedFinalPath: VfsPath? = null
        try {
            val createdTemp = peerFsMutex.withLock {
                val created = fs.createFile(resolvedDir.vfsPath, tempLeafName, "application/octet-stream")
                pathResolver.ensureLocalInside(created)
                created
            }
            tempCreatedPath = createdTemp
            inFlightTempFiles.add(createdTemp)
            synchronized(peerSessionLock) {
                if (session.cancelled) {
                    throw HttpStatusException(410, "Gone", "Transfer rejected by receiver")
                }
                session.activeTempFiles.add(createdTemp)
            }

            // All guards passed — now send 100 Continue if requested!
            if (headers["expect"]?.equals("100-continue", ignoreCase = true) == true) {
                output.write("HTTP/1.1 100 Continue\r\n\r\n".toByteArray(Charsets.ISO_8859_1))
                output.flush()
            }

            val bodyStream = BoundedInputStream(input, contentLength)
            val t0 = System.currentTimeMillis()
            var written = 0L
            var sinceLastProgress = 0L

            _events.tryEmit(
                HttpEvent.PeerProgress(
                    sessionId = session.id,
                    processedFiles = synchronized(peerSessionLock) { session.completedFiles },
                    totalFiles = session.expectedFiles,
                    processedBytes = synchronized(peerSessionLock) { session.completedBytes },
                    totalBytes = session.expectedBytes,
                    currentItem = relDisplay,
                ),
            )

            fs.openOutput(createdTemp, append = false).useAbortable(
                shouldAbort = { written < contentLength || !running.get() || session.cancelled },
            ) { fileOut ->
                val buf = ByteArray(64 * 1024)
                while (written < contentLength) {
                    if (!running.get()) {
                        throw IOException("Server stopped during peer upload")
                    }
                    if (session.cancelled) {
                        throw HttpStatusException(410, "Gone", "Transfer rejected by receiver")
                    }
                    val toRead = minOf((contentLength - written), buf.size.toLong()).toInt()
                    val n = bodyStream.read(buf, 0, toRead)
                    if (n < 0) break
                    if (n > 0) {
                        fileOut.write(buf, 0, n)
                        written += n
                        sinceLastProgress += n
                        session.lastActiveMs = System.currentTimeMillis()
                        if (sinceLastProgress >= PEER_PROGRESS_STEP_BYTES) {
                            sinceLastProgress = 0L
                            val (doneFiles, doneBytes) = synchronized(peerSessionLock) {
                                session.completedFiles to (session.completedBytes + written)
                            }
                            _events.tryEmit(
                                HttpEvent.PeerProgress(
                                    sessionId = session.id,
                                    processedFiles = doneFiles,
                                    totalFiles = session.expectedFiles,
                                    processedBytes = doneBytes,
                                    totalBytes = session.expectedBytes,
                                    currentItem = relDisplay,
                                ),
                            )
                        }
                    }
                }
                fileOut.flush()
            }

            if (session.cancelled) {
                throw HttpStatusException(410, "Gone", "Transfer rejected by receiver")
            }
            if (written != contentLength) {
                throw HttpStatusException(
                    400,
                    "Bad Request",
                    "Incomplete peer file body ($written/$contentLength bytes)",
                )
            }

            val (finalPath, chosenLeafName) = peerFsMutex.withLock {
                if (session.cancelled) {
                    throw HttpStatusException(410, "Gone", "Transfer rejected by receiver")
                }
                val currentDest = fs.child(resolvedDir.vfsPath, desiredLeafName)
                pathResolver.ensureLocalInside(currentDest)
                val destStat = fs.stat(currentDest)
                if (destStat != null) {
                    if (destStat.isSymlink) {
                        throw FtpAccessDeniedException("Target path is a symbolic link")
                    }
                    if (destStat.isDirectory) {
                        throw HttpStatusException(409, "Conflict", "A folder named '$desiredLeafName' already exists")
                    }
                }

                val targetLeaf = when (conflictPolicy) {
                    PeerConflictPolicy.OVERWRITE -> {
                        if (destStat != null) {
                            fs.delete(destStat.path)
                        }
                        desiredLeafName
                    }

                    PeerConflictPolicy.RENAME -> {
                        if (destStat == null) {
                            desiredLeafName
                        } else {
                            val existingNames = fs.list(resolvedDir.vfsPath, includeHidden = true)
                                .mapTo(HashSet()) { it.name }
                            PathUtils.uniqueName(
                                desired = desiredLeafName,
                                existingNames = existingNames,
                                isDirectory = false,
                                caseInsensitive = isFatSafe,
                            )
                        }
                    }

                    PeerConflictPolicy.SKIP -> desiredLeafName
                }

                val checkTarget = fs.child(resolvedDir.vfsPath, targetLeaf)
                pathResolver.ensureLocalInside(checkTarget)
                val moved = fs.rename(createdTemp, targetLeaf)
                pathResolver.ensureLocalInside(moved)
                moved to targetLeaf
            }

            renamedFinalPath = finalPath
            applyValidMtimeIfPresent(finalPath, query["mtime"])

            val elapsed = (System.currentTimeMillis() - t0).coerceAtLeast(1L)
            val virtualFilePath = "${resolvedDir.virtualPath}/$chosenLeafName"

            val (doneFiles, doneBytes) = synchronized(peerSessionLock) {
                session.completedFiles += 1
                session.completedBytes += written
                session.lastActiveMs = System.currentTimeMillis()
                session.completedFiles to session.completedBytes
            }
            _events.tryEmit(
                HttpEvent.PeerProgress(
                    sessionId = session.id,
                    processedFiles = doneFiles,
                    totalFiles = session.expectedFiles,
                    processedBytes = doneBytes,
                    totalBytes = session.expectedBytes,
                    currentItem = relDisplay,
                ),
            )

            _events.tryEmit(HttpEvent.Request(clientIp, "POST", rawTarget, 201))
            _events.tryEmit(
                HttpEvent.Transfer(
                    clientIp = clientIp,
                    direction = HttpTransferDirection.UPLOAD,
                    path = virtualFilePath,
                    bytes = written,
                    durationMs = elapsed,
                    peerSessionId = session.id,
                ),
            )

            val respBytes = MiniJson.stringify(
                MiniJson.obj(
                    "ok" to JsonValue.Bool(true),
                    "name" to JsonValue.Str(chosenLeafName),
                    "path" to JsonValue.Str(virtualFilePath),
                    "bytes" to JsonValue.Num(written),
                    "skipped" to JsonValue.Bool(false),
                ),
            ).toByteArray(Charsets.UTF_8)

            writeSimpleResponse(
                out = output,
                status = 201,
                reason = "Created",
                contentType = "application/json; charset=utf-8",
                body = respBytes,
                headOnly = false,
                closeConnection = closeConnection,
            )
            return !closeConnection
        } finally {
            synchronized(peerSessionLock) {
                session.activeSockets.remove(socket)
                if (tempCreatedPath != null) {
                    session.activeTempFiles.remove(tempCreatedPath)
                }
            }
            if (tempCreatedPath != null) {
                inFlightTempFiles.remove(tempCreatedPath)
                if (renamedFinalPath == null) {
                    runCatching { fs.delete(tempCreatedPath) }
                }
            }
        }
    }

    private fun handlePeerEnd(
        clientIp: String,
        rawTarget: String,
        query: Map<String, String>,
        headers: Map<String, String>,
        input: InputStream,
        output: OutputStream,
        closeConnection: Boolean,
    ): Boolean {
        val bodyInfo = prepareRequestBody(headers, input, sendContinueIfNeeded = false)
        drainSmallBodyIfBounded(bodyInfo)

        val sessionId = query["session"]?.trim().orEmpty()
        if (sessionId.isEmpty()) {
            throw HttpStatusException(400, "Bad Request", "Missing 'session' parameter", code = "missing")
        }

        val okFlag = query["ok"] != "0" && !query["ok"].equals("false", ignoreCase = true)
        Diag.log(Diag.PEER) { "recv /api/peer/end <- $clientIp session=$sessionId ok=$okFlag" }
        var endedSession: PeerReceiveSession? = null
        val tempsToDelete = ArrayList<VfsPath>()
        synchronized(peerSessionLock) {
            if (sessionId in cancelledPeerSessions) {
                throw HttpStatusException(410, "Gone", "Transfer rejected by receiver")
            }
            val s = livePeerSessions.remove(sessionId)
            if (s != null) {
                tempsToDelete.addAll(s.activeTempFiles)
                s.activeTempFiles.clear()
                if (!s.ended) {
                    s.ended = true
                    endedSession = s
                }
            } else if (config.readOnly) {
                throw FtpAccessDeniedException("Server is in read-only mode")
            }
        }

        if (tempsToDelete.isNotEmpty()) {
            runBlocking {
                for (tp in tempsToDelete) {
                    inFlightTempFiles.remove(tp)
                    runCatching { fs.delete(tp) }
                }
            }
        }

        endedSession?.let { ended ->
            // Spec §2.4: the session token is cleared on `end` so LAN transfers are never left 403-locked.
            clearMatchedSessionToken(ended)
        }

        if (endedSession != null) {
            val now = System.currentTimeMillis()
            _events.tryEmit(
                HttpEvent.PeerSessionEnd(
                    sessionId = endedSession!!.id,
                    clientIp = clientIp,
                    deviceName = endedSession!!.deviceName,
                    files = endedSession!!.completedFiles,
                    bytes = endedSession!!.completedBytes,
                    durationMs = (now - endedSession!!.startedAtMs).coerceAtLeast(1L),
                    ok = okFlag,
                    cancelled = !okFlag,
                    error = if (okFlag) null else "Sender aborted",
                ),
            )
        }

        _events.tryEmit(HttpEvent.Request(clientIp, "POST", rawTarget, 200))
        val respBytes = MiniJson.stringify(
            MiniJson.obj("ok" to JsonValue.Bool(true)),
        ).toByteArray(Charsets.UTF_8)

        val closeAfter = closeConnection || bodyInfo.requiresClose
        writeSimpleResponse(
            out = output,
            status = 200,
            reason = "OK",
            contentType = "application/json; charset=utf-8",
            body = respBytes,
            headOnly = false,
            closeConnection = closeAfter,
        )
        return !closeAfter
    }

    private fun lookupActiveSessionOrThrow(sessionId: String): PeerReceiveSession {
        val now = clock()
        var expiredSession: PeerReceiveSession? = null
        val expiredTemps = ArrayList<VfsPath>()
        synchronized(peerSessionLock) {
            if (sessionId in cancelledPeerSessions) {
                throw HttpStatusException(410, "Gone", "Transfer rejected by receiver")
            }
            val session = livePeerSessions[sessionId]
                ?: throw HttpStatusException(400, "Bad Request", "Unknown or expired peer session")
            if (session.cancelled) {
                throw HttpStatusException(410, "Gone", "Transfer rejected by receiver")
            }
            if (session.activeSockets.isEmpty() && now - session.lastActiveMs > PEER_SESSION_IDLE_TIMEOUT_MS) {
                livePeerSessions.remove(sessionId)
                if (!session.ended) {
                    session.ended = true
                    expiredSession = session
                    expiredTemps.addAll(session.activeTempFiles)
                    session.activeTempFiles.clear()
                }
            } else {
                session.lastActiveMs = now
                return session
            }
        }
        if (expiredTemps.isNotEmpty()) {
            runBlocking {
                for (tp in expiredTemps) {
                    inFlightTempFiles.remove(tp)
                    runCatching { fs.delete(tp) }
                }
            }
        }
        expiredSession?.let { s ->
            clearMatchedSessionToken(s)
            val elapsed = (now - s.startedAtMs).coerceAtLeast(1L)
            _events.tryEmit(
                HttpEvent.PeerSessionEnd(
                    sessionId = s.id,
                    clientIp = s.clientIp,
                    deviceName = s.deviceName,
                    files = s.completedFiles,
                    bytes = s.completedBytes,
                    durationMs = elapsed,
                    ok = false,
                    cancelled = false,
                    error = "Idle timeout",
                ),
            )
        }
        throw HttpStatusException(408, "Request Timeout", "Peer transfer session expired")
    }

    private suspend fun ensurePeerDirectoryChain(subSegments: List<String>): ResolvedHttpPath {
        val isFatSafe = config.root is VfsPath.Saf
        val inboxRaw = config.peerInboxDir.trim('/')
        val inboxSegments = if (inboxRaw.isEmpty()) {
            emptyList()
        } else {
            PeerPathPolicy.validateRelPath(inboxRaw, fatSafe = isFatSafe)
        }

        val allSegments = inboxSegments + subSegments
        pathResolver.ensureLocalInside(config.root)
        var currentVfs = config.root
        var currentVirtual = ""

        for (seg in allSegments) {
            val nextCandidate = fs.child(currentVfs, seg)
            pathResolver.ensureLocalInside(nextCandidate)
            val existing = fs.stat(nextCandidate)
            currentVfs = if (existing != null) {
                if (existing.isSymlink) {
                    throw FtpAccessDeniedException("Symbolic link directory component is not permitted")
                }
                if (!existing.isDirectory) {
                    throw HttpStatusException(409, "Conflict", "A file already exists at '$seg'")
                }
                existing.path
            } else {
                peerFsMutex.withLock {
                    val recheck = fs.stat(nextCandidate)
                    when {
                        recheck == null -> {
                            val created = fs.createDirectory(currentVfs, seg)
                            pathResolver.ensureLocalInside(created)
                            created
                        }

                        recheck.isSymlink -> {
                            throw FtpAccessDeniedException("Symbolic link directory component is not permitted")
                        }

                        !recheck.isDirectory -> {
                            throw HttpStatusException(409, "Conflict", "A file already exists at '$seg'")
                        }

                        else -> recheck.path
                    }
                }
            }
            pathResolver.ensureLocalInside(currentVfs)
            currentVirtual += "/$seg"
        }

        return ResolvedHttpPath(
            virtualPath = currentVirtual.ifEmpty { "/" },
            vfsPath = currentVfs,
        )
    }

    private suspend fun applyValidMtimeIfPresent(path: VfsPath, rawMtime: String?) {
        val parsed = rawMtime?.trim()?.takeIf { it.isNotEmpty() }?.toLongOrNull() ?: return
        val maxAllowed = System.currentTimeMillis() + 86_400_000L
        if (parsed in 1L..maxAllowed) {
            runCatching { fs.setLastModified(path, parsed) }
        }
    }

    private data class ResolvedHttpPath(
        val virtualPath: String,
        val vfsPath: VfsPath,
    )

    private suspend fun resolveStrictPath(rawRel: String): ResolvedHttpPath {
        if (rawRel.contains('\u0000') || rawRel.contains('\\')) {
            throw FtpAccessDeniedException("Illegal path characters")
        }
        val segments = ArrayList<String>()
        for (seg in rawRel.split('/')) {
            if (seg.isEmpty()) continue
            if (seg == "." || seg == "..") {
                throw FtpAccessDeniedException("Path traversal is not permitted")
            }
            if (PathUtils.validateName(seg) is NameValidation.Invalid) {
                throw FtpAccessDeniedException("Invalid path segment")
            }
            segments.add(seg)
        }
        val normalizedVirtual = if (segments.isEmpty()) "/" else "/" + segments.joinToString("/")
        val resolved = pathResolver.resolve("/", normalizedVirtual)
        return ResolvedHttpPath(
            virtualPath = resolved.virtualPath,
            vfsPath = resolved.vfsPath,
        )
    }

    private fun validateRequestSecurityHeaders(
        method: String,
        headers: Map<String, String>,
        duplicateHost: Boolean,
        duplicateOrigin: Boolean,
        duplicateSecFetchSite: Boolean,
        duplicateReferer: Boolean,
    ) {
        if (duplicateHost) {
            throw HttpStatusException(400, "Bad Request", "Duplicate Host header", code = "bad_host")
        }
        val hostHeader = headers["host"]
        if (hostHeader != null && !isLocalHostHeader(hostHeader)) {
            throw HttpStatusException(421, "Misdirected Request", "Host header is not a local address", code = "bad_host")
        }
        if (duplicateOrigin || duplicateSecFetchSite) {
            throw HttpStatusException(403, "Forbidden", "Duplicate origin security header", code = "cross_origin")
        }
        if (method !in SAFE_HTTP_METHODS) {
            val secFetchSite = headers["sec-fetch-site"]?.lowercase(Locale.ROOT)
            if (secFetchSite != null && secFetchSite != "same-origin" && secFetchSite != "none") {
                throw HttpStatusException(403, "Forbidden", "Cross-site request rejected", code = "cross_origin")
            }
            val origin = headers["origin"]
            if (origin != null) {
                if (!isSameOrigin(origin, hostHeader)) {
                    throw HttpStatusException(403, "Forbidden", "Cross-origin request rejected", code = "cross_origin")
                }
            } else {
                if (duplicateReferer) {
                    throw HttpStatusException(403, "Forbidden", "Duplicate Referer header", code = "cross_origin")
                }
                val referer = headers["referer"]
                if (referer != null && !isSameOriginReferer(referer, hostHeader)) {
                    throw HttpStatusException(403, "Forbidden", "Cross-origin referer rejected", code = "cross_origin")
                }
            }
        }
    }

    private fun validateUriRoutePath(rawUriPath: String) {
        if (rawUriPath.isEmpty() || !rawUriPath.startsWith("/")) {
            throw FtpAccessDeniedException("Invalid URI path")
        }
        val decoded = decodePercentUtf8(rawUriPath)
        if (decoded.contains('\u0000') || decoded.contains('\\')) {
            throw FtpAccessDeniedException("Illegal URI characters")
        }
        for (part in decoded.split('/')) {
            if (part == "." || part == "..") {
                throw FtpAccessDeniedException("URI path traversal denied")
            }
        }
    }

    private fun validateLeafName(rawName: String): String {
        val s = AppI18n.stringsFor(languageProvider())
        if (rawName.contains('\u0000') || rawName.contains('/') || rawName.contains('\\')) {
            throw FtpAccessDeniedException(s[Str.WEB_ERR_ILLEGAL_SEPARATOR])
        }
        val trimmed = rawName.trim()
        if (trimmed == "." || trimmed == "..") {
            throw FtpAccessDeniedException(s[Str.WEB_ERR_RESERVED_TRAVERSAL])
        }
        when (val v = PathUtils.validateName(trimmed, fatSafe = config.root is VfsPath.Saf, strings = s)) {
            NameValidation.Valid -> return trimmed
            is NameValidation.Invalid -> throw HttpStatusException(400, "Bad Request", v.reason)
        }
    }

    private data class PreparedRequestBody(
        val stream: InputStream,
        val boundedLength: Long?,
        val requiresClose: Boolean,
    )

    private fun prepareRequestBody(
        headers: Map<String, String>,
        rawInput: InputStream,
        sendContinueIfNeeded: Boolean,
        rawOut: OutputStream? = null,
    ): PreparedRequestBody {
        if (sendContinueIfNeeded && rawOut != null &&
            headers["expect"]?.equals("100-continue", ignoreCase = true) == true
        ) {
            rawOut.write("HTTP/1.1 100 Continue\r\n\r\n".toByteArray(Charsets.ISO_8859_1))
            rawOut.flush()
        }

        val te = headers["transfer-encoding"]?.lowercase(Locale.ROOT).orEmpty()
        if (te.contains("chunked")) {
            return PreparedRequestBody(
                stream = ChunkedInputStream(rawInput),
                boundedLength = null,
                requiresClose = false,
            )
        }

        val clHeader = headers["content-length"]
        if (clHeader != null) {
            val len = clHeader.trim().toLongOrNull()
            if (len == null || len < 0L) {
                throw HttpStatusException(400, "Bad Request", "Invalid Content-Length header")
            }
            return PreparedRequestBody(
                stream = BoundedInputStream(rawInput, len),
                boundedLength = len,
                requiresClose = false,
            )
        }

        // Neither chunked nor Content-Length: for mkdir empty body, otherwise read until EOF & close
        return PreparedRequestBody(
            stream = rawInput,
            boundedLength = null,
            requiresClose = true,
        )
    }

    private fun drainSmallBodyIfBounded(body: PreparedRequestBody) {
        val len = body.boundedLength ?: return
        if (len <= 0L || len > 65536L) return
        val scratch = ByteArray(1024)
        while (body.stream.read(scratch) >= 0) {
            // drain
        }
    }

    private fun renderBrowseHtml(
        virtualPath: String,
        entries: List<VfsNode>,
        readOnly: Boolean,
    ): String {
        val lang = languageProvider()
        val s = AppI18n.stringsFor(lang)
        val appName = s[Str.APP_NAME]
        val segments = virtualPath.split('/').filter { it.isNotEmpty() }
        val pageTitle = if (segments.isEmpty()) appName else segments.last()
        val encodedCurPath = encodeUrlComponent(virtualPath)
        val jsCurPath = escapeJsSingleQuoted(virtualPath)

        val dateFmt = SimpleDateFormat("yyyy-MM-dd HH:mm", Locale.US)

        return buildString(8192 + entries.size * 320) {
            append("<!DOCTYPE html>\n<html lang=\"").append(lang.htmlLang).append("\">\n<head>\n")
            append("<meta charset=\"utf-8\">\n")
            append("<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n")
            append("<title>").append(escapeHtml(pageTitle)).append(" — ").append(escapeHtml(appName)).append("</title>\n")
            append("<style>\n")
            append(WEB_UI_CSS)
            append("\n</style>\n</head>\n<body>\n")
            append("<div class=\"container\">\n")

            // Header
            append("<header class=\"topbar\">\n")
            append("  <div class=\"brand\">\n")
            append("    <span class=\"logo\" aria-hidden=\"true\">&#128193;</span>\n")
            append("    <div>\n")
            append("      <h1>").append(escapeHtml(appName)).append("</h1>\n")
            append("      <div class=\"sub\">").append(escapeHtml(s.itemsCount(entries.size)))
            if (readOnly) append(" &middot; <span class=\"badge-ro\">").append(escapeHtml(s[Str.READ_ONLY])).append("</span>")
            append("</div>\n")
            append("    </div>\n")
            append("  </div>\n")

            append("  <div class=\"actions\">\n")
            append("    <a class=\"btn btn-tonal\" href=\"/zip?path=").append(encodedCurPath).append("\">&#11015; ")
                .append(escapeHtml(s[Str.WEB_DOWNLOAD_FOLDER_ZIP])).append("</a>\n")
            if (!readOnly) {
                append("    <button class=\"btn btn-tonal\" type=\"button\" onclick=\"promptMkdir()\">+ ")
                    .append(escapeHtml(s[Str.WEB_NEW_FOLDER])).append("</button>\n")
                append("    <label class=\"btn btn-primary\" for=\"file-input\">&#11014; ")
                    .append(escapeHtml(s[Str.WEB_UPLOAD_FILES])).append("</label>\n")
                append("    <input id=\"file-input\" type=\"file\" multiple hidden onchange=\"uploadFiles(this.files)\">\n")
            }
            append("  </div>\n")
            append("</header>\n")

            // Breadcrumbs
            append("<nav class=\"crumbs\" aria-label=\"").append(escapeHtml(s[Str.WEB_BREADCRUMB_ARIA])).append("\">\n")
            append("  <a href=\"/browse\">").append(escapeHtml(s[Str.WEB_HOME])).append("</a>")
            var running = ""
            for (seg in segments) {
                running += "/$seg"
                append(" <span class=\"sep\">/</span> <a href=\"/browse?path=")
                    .append(encodeUrlComponent(running))
                    .append("\">")
                    .append(escapeHtml(seg))
                    .append("</a>")
            }
            append("\n</nav>\n")

            // Upload progress panel
            if (!readOnly) {
                append("<div id=\"upload-card\" class=\"upload-card hidden\">\n")
                append("  <div class=\"upload-row\">\n")
                append("    <span id=\"upload-status\">").append(escapeHtml(s[Str.WEB_UPLOADING])).append("</span>\n")
                append("    <span id=\"upload-pct\">0%</span>\n")
                append("  </div>\n")
                append("  <div class=\"progress-track\"><div id=\"upload-bar\" class=\"progress-fill\"></div></div>\n")
                append("</div>\n")
            }

            // Directory & file listing card
            append("<main class=\"card\">\n")
            if (virtualPath != "/") {
                val parentPath = if (segments.size <= 1) "/" else "/" + segments.dropLast(1).joinToString("/")
                val parentHref = if (parentPath == "/") "/browse" else "/browse?path=${encodeUrlComponent(parentPath)}"
                append("  <div class=\"row\">\n")
                append("    <a class=\"row-main\" href=\"").append(parentHref).append("\">\n")
                append("      <span class=\"icon\" aria-hidden=\"true\">&#11014;&#65039;</span>\n")
                append("      <span class=\"meta\"><span class=\"name\">").append(escapeHtml(s[Str.WEB_PARENT_FOLDER]))
                    .append("</span><span class=\"detail\">").append(escapeHtml(s[Str.WEB_UP_ONE_LEVEL])).append("</span></span>\n")
                append("    </a>\n")
                append("  </div>\n")
            }

            if (entries.isEmpty()) {
                append("  <div class=\"empty\">").append(escapeHtml(s[Str.WEB_EMPTY_FOLDER])).append("</div>\n")
            } else {
                for (entry in entries) {
                    val itemVirtual = if (virtualPath == "/") "/${entry.name}" else "$virtualPath/${entry.name}"
                    val encItemPath = encodeUrlComponent(itemVirtual)
                    val mtimeStr = if (entry.lastModified > 0L) dateFmt.format(Date(entry.lastModified)) else ""

                    if (entry.isDirectory) {
                        val countNote = if (entry.childCount < 0) s[Str.FOLDER] else s.itemsCount(entry.childCount)
                        val detail = if (mtimeStr.isNotEmpty()) "${escapeHtml(countNote)} &middot; $mtimeStr" else escapeHtml(countNote)
                        append("  <div class=\"row\">\n")
                        append("    <a class=\"row-main\" href=\"/browse?path=").append(encItemPath).append("\">\n")
                        append("      <span class=\"icon folder\" aria-hidden=\"true\">&#128193;</span>\n")
                        append("      <span class=\"meta\"><span class=\"name\">").append(escapeHtml(entry.name))
                            .append("</span><span class=\"detail\">").append(detail).append("</span></span>\n")
                        append("    </a>\n")
                        append("    <div class=\"row-actions\">\n")
                        append("      <a class=\"btn-sm\" href=\"/zip?path=").append(encItemPath)
                            .append("\" title=\"").append(escapeHtml(s[Str.WEB_DOWNLOAD_FOLDER_AS_ZIP_TITLE])).append("\">.zip</a>\n")
                        append("    </div>\n")
                        append("  </div>\n")
                    } else {
                        val sizeStr = PathUtils.formatBytes(entry.size)
                        val detail = if (mtimeStr.isNotEmpty()) "$sizeStr &middot; $mtimeStr" else sizeStr
                        append("  <div class=\"row\">\n")
                        append("    <a class=\"row-main\" href=\"/raw?path=").append(encItemPath).append("\">\n")
                        append("      <span class=\"icon file\" aria-hidden=\"true\">").append(iconEntityForFile(entry.name)).append("</span>\n")
                        append("      <span class=\"meta\"><span class=\"name\">").append(escapeHtml(entry.name))
                            .append("</span><span class=\"detail\">").append(detail).append("</span></span>\n")
                        append("    </a>\n")
                        append("    <div class=\"row-actions\">\n")
                        append("      <a class=\"btn-sm btn-dl\" href=\"/raw?path=").append(encItemPath)
                            .append("&amp;download=1\" download>").append(escapeHtml(s[Str.WEB_DOWNLOAD])).append("</a>\n")
                        append("    </div>\n")
                        append("  </div>\n")
                    }
                }
            }
            append("</main>\n")
            append("</div>\n")

            if (!readOnly) {
                append("<script>\n")
                append("const CUR_PATH = '").append(jsCurPath).append("';\n")
                append("const I18N = {\n")
                append("  promptNewFolder: '").append(escapeJsSingleQuoted(s[Str.WEB_PROMPT_NEW_FOLDER])).append("',\n")
                append("  failedCreateFolder: '").append(escapeJsSingleQuoted(s[Str.WEB_FAILED_CREATE_FOLDER])).append("',\n")
                append("  uploadFailed: '").append(escapeJsSingleQuoted(s[Str.WEB_UPLOAD_FAILED])).append("',\n")
                append("  networkErrorUpload: '").append(escapeJsSingleQuoted(s[Str.WEB_NETWORK_ERROR_UPLOAD])).append("',\n")
                append("  uploadingProgress: '").append(escapeJsSingleQuoted(s[Str.WEB_UPLOADING_PROGRESS])).append("',\n")
                append("  uploadComplete: '").append(escapeJsSingleQuoted(s[Str.WEB_UPLOAD_COMPLETE])).append("',\n")
                append("};\n")
                append(WEB_UI_SCRIPT)
                append("\n</script>\n")
            }
            append("</body>\n</html>\n")
        }
    }

    companion object {
        const val MAX_PEER_SESSIONS = 8
        const val PEER_SESSION_IDLE_TIMEOUT_MS = 60_000L
        private const val CANCELLED_TOMBSTONE_TTL_MS = 300_000L
        private const val MAX_CANCELLED_TOMBSTONES = 128
        private const val PEER_PROGRESS_STEP_BYTES = 256L * 1024L

        private val SAFE_HTTP_METHODS = setOf("GET", "HEAD", "OPTIONS")

        private val LOCAL_HOST_SUFFIXES = arrayOf(
            ".local",
            ".lan",
            ".home",
            ".internal",
            ".localdomain",
            ".home.arpa",
            ".localhost",
        )

        private data class ParsedHostAuthority(
            val normalizedHost: String,
            val effectivePort: Int,
            val isIpv4Literal: Boolean,
            val isIpv6Literal: Boolean,
        )

        /**
         * Pure-syntactic local `Host` validator (never triggers DNS resolution).
         * Accepts IPv4 literals, bracketed IPv6 literals (including RFC 6874 zone IDs and IPv4-mapped IPv6),
         * `localhost`, valid single-label RFC 1123 hostnames, and local domain suffixes; rejects public FQDNs.
         */
        internal fun isLocalHostHeader(host: String): Boolean {
            val parsed = parseHostAuthority(host) ?: return false
            if (parsed.isIpv4Literal || parsed.isIpv6Literal) return true
            val bare = parsed.normalizedHost.removeSuffix(".")
            if (bare == "localhost") return true
            if (!bare.contains('.')) return true
            return LOCAL_HOST_SUFFIXES.any { suffix -> bare.endsWith(suffix) }
        }

        /**
         * Pure-syntactic same-origin check for plain HTTP (`http://` only).
         * Compares normalized host (lowercased, `[...]` stripped on both sides, RFC 6874 `%25` zone normalized)
         * and effective port (default 80).
         */
        internal fun isSameOrigin(origin: String, hostHeader: String?): Boolean {
            if (hostHeader.isNullOrBlank()) return false
            if (origin.isBlank() || origin.equals("null", ignoreCase = true)) return false
            if (origin.length <= 7 || !origin.substring(0, 7).equals("http://", ignoreCase = true)) {
                return false
            }
            val parsedOrigin = parseHostAuthority(origin.substring(7)) ?: return false
            val parsedHost = parseHostAuthority(hostHeader) ?: return false
            return parsedOrigin.normalizedHost == parsedHost.normalizedHost &&
                parsedOrigin.effectivePort == parsedHost.effectivePort
        }

        private fun isSameOriginReferer(referer: String, hostHeader: String?): Boolean {
            if (hostHeader.isNullOrBlank()) return false
            if (referer.length <= 7 || !referer.substring(0, 7).equals("http://", ignoreCase = true)) {
                return false
            }
            var end = referer.length
            for (i in 7 until referer.length) {
                val ch = referer[i]
                if (ch == '/' || ch == '?' || ch == '#') {
                    end = i
                    break
                }
            }
            return isSameOrigin(referer.substring(0, end), hostHeader)
        }

        private fun parseHostAuthority(raw: String): ParsedHostAuthority? {
            if (raw.isEmpty()) return null
            for (ch in raw) {
                if (ch.code <= 0x20 || ch.code >= 0x7F) return null
                if (ch == '@' || ch == '/' || ch == '\\' || ch == '?' || ch == '#' || ch == ',' || ch == ';') {
                    return null
                }
            }
            if (raw[0] == '[') {
                val closeIdx = raw.indexOf(']')
                if (closeIdx <= 1) return null
                if (raw.indexOf('[', 1) >= 0 || raw.indexOf(']', closeIdx + 1) >= 0) return null
                val inside = raw.substring(1, closeIdx)
                val tail = raw.substring(closeIdx + 1)
                val port = when {
                    tail.isEmpty() -> 80
                    tail[0] == ':' -> parseStrictPort(tail.substring(1)) ?: return null
                    else -> return null
                }
                val normalizedIpv6 = parseAndNormalizeIpv6Literal(inside) ?: return null
                return ParsedHostAuthority(
                    normalizedHost = normalizedIpv6,
                    effectivePort = port,
                    isIpv4Literal = false,
                    isIpv6Literal = true,
                )
            }

            if (raw.contains('[') || raw.contains(']')) return null
            val colonIdx = raw.indexOf(':')
            val hostPart: String
            val port: Int
            if (colonIdx >= 0) {
                if (raw.indexOf(':', colonIdx + 1) >= 0) return null
                hostPart = raw.substring(0, colonIdx)
                port = parseStrictPort(raw.substring(colonIdx + 1)) ?: return null
            } else {
                hostPart = raw
                port = 80
            }
            if (hostPart.isEmpty()) return null

            if (isValidIpv4Literal(hostPart)) {
                return ParsedHostAuthority(
                    normalizedHost = hostPart,
                    effectivePort = port,
                    isIpv4Literal = true,
                    isIpv6Literal = false,
                )
            }

            val lower = hostPart.lowercase(Locale.ROOT)
            val bare = if (lower.endsWith('.')) lower.dropLast(1) else lower
            if (bare.isEmpty() || bare.length > 253) return null
            val labels = bare.split('.')
            if (!labels.all(::isValidRfc1123Label)) return null
            return ParsedHostAuthority(
                normalizedHost = lower,
                effectivePort = port,
                isIpv4Literal = false,
                isIpv6Literal = false,
            )
        }

        private fun parseStrictPort(portStr: String): Int? {
            if (portStr.isEmpty() || portStr.length > 5 || portStr[0] == '0') return null
            for (ch in portStr) {
                if (ch !in '0'..'9') return null
            }
            val port = portStr.toIntOrNull() ?: return null
            return if (port in 1..65535) port else null
        }

        private fun isValidIpv4Literal(s: String): Boolean {
            val parts = s.split('.')
            if (parts.size != 4) return false
            for (part in parts) {
                if (part.isEmpty() || part.length > 3) return false
                if (part.length > 1 && part[0] == '0') return false
                var value = 0
                for (ch in part) {
                    if (ch !in '0'..'9') return false
                    value = value * 10 + (ch - '0')
                }
                if (value > 255) return false
            }
            return true
        }

        private fun parseAndNormalizeIpv6Literal(raw: String): String? {
            if (raw.isEmpty() || raw.length > 128) return null
            val pctIdx = raw.indexOf('%')
            val addrPart: String
            val normalizedZone: String?
            if (pctIdx >= 0) {
                addrPart = raw.substring(0, pctIdx)
                val rawZone = raw.substring(pctIdx + 1)
                val zone = if (rawZone.startsWith("25")) rawZone.substring(2) else rawZone
                if (zone.isEmpty() || zone.length > 64) return null
                for (ch in zone) {
                    val ok = ch in 'a'..'z' || ch in 'A'..'Z' || ch in '0'..'9' ||
                        ch == '_' || ch == '-' || ch == '.' || ch == '~'
                    if (!ok) return null
                }
                normalizedZone = zone.lowercase(Locale.ROOT)
            } else {
                addrPart = raw
                normalizedZone = null
            }
            if (!isValidIpv6AddressSyntax(addrPart)) return null
            val lowerAddr = addrPart.lowercase(Locale.ROOT)
            return if (normalizedZone != null) "$lowerAddr%$normalizedZone" else lowerAddr
        }

        private fun isValidIpv6AddressSyntax(addr: String): Boolean {
            if (addr.isEmpty() || !addr.contains(':')) return false
            val doubleColon = addr.indexOf("::")
            if (doubleColon >= 0) {
                if (addr.indexOf("::", doubleColon + 2) >= 0) return false
                val leftStr = addr.substring(0, doubleColon)
                val rightStr = addr.substring(doubleColon + 2)
                if (leftStr.startsWith(':') || leftStr.endsWith(':')) return false
                if (rightStr.startsWith(':') || rightStr.endsWith(':')) return false

                val leftGroups = if (leftStr.isEmpty()) emptyList() else leftStr.split(':')
                val rightGroups = if (rightStr.isEmpty()) emptyList() else rightStr.split(':')
                if (!leftGroups.all(::isValidIpv6Hextet)) return false

                val totalGroups = if (rightGroups.isNotEmpty() && rightGroups.last().contains('.')) {
                    if (!isValidIpv4Literal(rightGroups.last())) return false
                    if (!rightGroups.dropLast(1).all(::isValidIpv6Hextet)) return false
                    leftGroups.size + (rightGroups.size - 1) + 2
                } else {
                    if (!rightGroups.all(::isValidIpv6Hextet)) return false
                    leftGroups.size + rightGroups.size
                }
                return totalGroups < 8
            } else {
                if (addr.startsWith(':') || addr.endsWith(':')) return false
                val groups = addr.split(':')
                return if (groups.last().contains('.')) {
                    groups.size == 7 &&
                        groups.dropLast(1).all(::isValidIpv6Hextet) &&
                        isValidIpv4Literal(groups.last())
                } else {
                    groups.size == 8 && groups.all(::isValidIpv6Hextet)
                }
            }
        }

        private fun isValidIpv6Hextet(group: String): Boolean {
            if (group.length !in 1..4) return false
            for (ch in group) {
                val ok = ch in '0'..'9' || ch in 'a'..'f' || ch in 'A'..'F'
                if (!ok) return false
            }
            return true
        }

        private fun isValidRfc1123Label(label: String): Boolean {
            if (label.length !in 1..63) return false
            val first = label.first()
            val last = label.last()
            if (first !in 'a'..'z' && first !in '0'..'9') return false
            if (last !in 'a'..'z' && last !in '0'..'9') return false
            for (ch in label) {
                if (ch !in 'a'..'z' && ch !in '0'..'9' && ch != '-') return false
            }
            return true
        }

        private val KNOWN_HTTP_ROUTES = setOf(
            "/",
            "/browse",
            "/raw",
            "/zip",
            "/mkdir",
            "/upload",
            "/api/peer/info",
            "/api/peer/begin",
            "/api/peer/send",
            "/api/peer/mkdir",
            "/api/peer/end",
            "/api/peer/announce",
        )

        internal fun buildTempPartName(leafName: String, session8: String): String {
            val tag = session8.take(8).ifEmpty { "00000000" }
            val suffix = ".part-$tag"
            // Keep total UTF-8 length <= 255 bytes (prefix '.' + stem + suffix)
            val maxStemBytes = 255 - 1 - suffix.length
            val cleanBase = leafName.trimStart('.').ifEmpty { "file" }
            val utf8 = cleanBase.toByteArray(Charsets.UTF_8)
            val stem = if (utf8.size <= maxStemBytes) {
                cleanBase
            } else {
                var endChar = cleanBase.length
                while (endChar > 1 &&
                    cleanBase.substring(0, endChar).toByteArray(Charsets.UTF_8).size > maxStemBytes
                ) {
                    endChar--
                    if (endChar > 0 && Character.isHighSurrogate(cleanBase[endChar - 1])) {
                        endChar--
                    }
                }
                cleanBase.substring(0, endChar.coerceAtLeast(1)).trimEnd('.', ' ').ifEmpty { "file" }
            }
            return ".$stem$suffix"
        }

        internal fun extractRawQueryParam(rawQuery: String, paramName: String): String? {
            if (rawQuery.isEmpty()) return null
            var matched: String? = null
            for (pair in rawQuery.split('&')) {
                if (pair.isEmpty()) continue
                val eq = pair.indexOf('=')
                val rawKey = if (eq >= 0) pair.substring(0, eq) else pair
                val decodedKey = runCatching { decodeQueryComponent(rawKey) }.getOrNull() ?: continue
                if (decodedKey == paramName) {
                    matched = if (eq >= 0) pair.substring(eq + 1) else ""
                }
            }
            return matched
        }

        private fun drainSmallUnreadIfNoExpectContinue(
            socket: Socket,
            headers: Map<String, String>,
            input: InputStream,
        ) {
            if (headers["expect"]?.equals("100-continue", ignoreCase = true) == true) return
            val len = headers["content-length"]?.trim()?.toLongOrNull() ?: return
            if (len !in 1L..65_536L) return
            val prevTimeout = runCatching { socket.soTimeout }.getOrDefault(1_000)
            try {
                socket.soTimeout = 150
                var rem = len
                val buf = ByteArray(4096)
                while (rem > 0L) {
                    val n = input.read(buf, 0, minOf(rem, buf.size.toLong()).toInt())
                    if (n <= 0) break
                    rem -= n
                }
            } catch (_: Throwable) {
                // Best-effort drain to avoid TCP RST on small non-100-continue error responses
            } finally {
                runCatching { socket.soTimeout = prevTimeout }
            }
        }

        internal fun parseByteRange(rangeHeader: String, totalSize: Long): Pair<Long, Long>? {
            val trimmed = rangeHeader.trim()
            if (!trimmed.startsWith("bytes=", ignoreCase = true)) return null
            if (totalSize <= 0L) return null
            val spec = trimmed.substring(6).trim()
            if (spec.isEmpty() || spec.contains(',')) return null
            val dash = spec.indexOf('-')
            if (dash < 0) return null

            val startPart = spec.substring(0, dash).trim()
            val endPart = spec.substring(dash + 1).trim()

            return if (startPart.isEmpty()) {
                // Suffix range: bytes=-N
                val suffix = endPart.toLongOrNull() ?: return null
                if (suffix <= 0L) return null
                val start = (totalSize - suffix).coerceAtLeast(0L)
                start to (totalSize - 1L)
            } else {
                val start = startPart.toLongOrNull() ?: return null
                if (start < 0L || start >= totalSize) return null
                val end = if (endPart.isEmpty()) {
                    totalSize - 1L
                } else {
                    val parsedEnd = endPart.toLongOrNull() ?: return null
                    if (parsedEnd < start) return null
                    minOf(parsedEnd, totalSize - 1L)
                }
                start to end
            }
        }

        internal fun parseQueryString(rawQuery: String): Map<String, String> {
            if (rawQuery.isEmpty()) return emptyMap()
            val out = LinkedHashMap<String, String>()
            for (pair in rawQuery.split('&')) {
                if (pair.isEmpty()) continue
                val eq = pair.indexOf('=')
                if (eq >= 0) {
                    val key = decodeQueryComponent(pair.substring(0, eq))
                    val value = decodeQueryComponent(pair.substring(eq + 1))
                    out[key] = value
                } else {
                    out[decodeQueryComponent(pair)] = ""
                }
            }
            return out
        }

        private fun decodeQueryComponent(raw: String): String {
            return try {
                URLDecoder.decode(raw, "UTF-8")
            } catch (_: IllegalArgumentException) {
                throw FtpAccessDeniedException("Malformed URL encoding")
            }
        }

        private fun decodePercentUtf8(raw: String): String {
            // Unlike application/x-www-form-urlencoded, '+' in a URI path is literal '+'
            return try {
                URLDecoder.decode(raw.replace("+", "%2B"), "UTF-8")
            } catch (_: IllegalArgumentException) {
                throw FtpAccessDeniedException("Malformed URI percent-encoding")
            }
        }

        internal fun encodeUrlComponent(value: String): String =
            URLEncoder.encode(value, "UTF-8")
                .replace("+", "%20")
                .replace("%2F", "/")

        internal fun buildContentDisposition(dispositionType: String, fileName: String): String {
            val asciiSafe = buildString(fileName.length) {
                for (ch in fileName) {
                    when {
                        ch == '"' || ch == '\\' || ch.code < 0x20 -> append('_')
                        ch.code in 0x20..0x7E -> append(ch)
                        else -> append('_')
                    }
                }
            }.ifBlank { "download" }
            val rfc5987 = URLEncoder.encode(fileName, "UTF-8").replace("+", "%20")
            return "$dispositionType; filename=\"$asciiSafe\"; filename*=UTF-8''$rfc5987"
        }

        private fun resolveHttpContentType(node: VfsNode): String {
            val base = node.resolvedMimeType
            return if (base.startsWith("text/") && !base.contains("charset", ignoreCase = true)) {
                "$base; charset=utf-8"
            } else {
                base
            }
        }

        private fun extractMultipartBoundary(contentType: String): String? {
            for (param in contentType.split(';').drop(1)) {
                val trimmed = param.trim()
                if (trimmed.startsWith("boundary=", ignoreCase = true)) {
                    val raw = trimmed.substring("boundary=".length).trim().trim('"')
                    if (raw.isNotEmpty() && raw.length <= 200) return raw
                }
            }
            return null
        }

        private fun extractDispositionFileName(disposition: String): String? {
            if (disposition.isEmpty()) return null
            // Prefer RFC 5987 filename*=UTF-8''... if present
            for (part in disposition.split(';')) {
                val t = part.trim()
                if (t.startsWith("filename*=", ignoreCase = true)) {
                    val rawVal = t.substring("filename*=".length).trim().trim('"')
                    val encoded = rawVal.substringAfter("''", rawVal)
                    return runCatching { URLDecoder.decode(encoded.replace("+", "%2B"), "UTF-8") }.getOrNull()
                }
            }
            for (part in disposition.split(';')) {
                val t = part.trim()
                if (t.startsWith("filename=", ignoreCase = true)) {
                    val v = t.substring("filename=".length).trim()
                    val unquoted = if (v.length >= 2 && v.startsWith('"') && v.endsWith('"')) {
                        v.substring(1, v.length - 1)
                    } else {
                        v
                    }
                    return unquoted
                }
            }
            return null
        }

        private fun readHeaderLine(input: InputStream, maxBytes: Int): String? {
            val buf = ByteArrayOutputStream(128)
            var sawAny = false
            while (true) {
                val b = input.read()
                if (b < 0) {
                    return if (sawAny) buf.toString(Charsets.UTF_8.name()).trimEnd('\r') else null
                }
                sawAny = true
                if (b == '\n'.code) {
                    break
                }
                buf.write(b)
                if (buf.size() > maxBytes) {
                    throw HttpStatusException(414, "URI Too Long", "Header line exceeds maximum length")
                }
            }
            val bytes = buf.toByteArray()
            val len = if (bytes.isNotEmpty() && bytes[bytes.lastIndex] == '\r'.code.toByte()) {
                bytes.size - 1
            } else {
                bytes.size
            }
            return String(bytes, 0, len, Charsets.UTF_8)
        }

        private fun copyExact(input: InputStream, output: OutputStream, byteCount: Long): Long {
            var remaining = byteCount
            var totalSent = 0L
            val buf = ByteArray(64 * 1024)
            while (remaining > 0L) {
                val toRead = minOf(remaining, buf.size.toLong()).toInt()
                val n = input.read(buf, 0, toRead)
                if (n < 0) break
                if (n > 0) {
                    output.write(buf, 0, n)
                    remaining -= n
                    totalSent += n
                }
            }
            return totalSent
        }

        private fun writeHeaders(
            out: OutputStream,
            status: Int,
            reason: String,
            headers: List<Pair<String, String>>,
        ) {
            val sb = StringBuilder(320)
            sb.append("HTTP/1.1 ").append(status).append(' ').append(reason).append("\r\n")
            var hasContentTypeOptions = false
            var hasReferrerPolicy = false
            for ((k, v) in headers) {
                if (k.equals("X-Content-Type-Options", ignoreCase = true)) hasContentTypeOptions = true
                if (k.equals("Referrer-Policy", ignoreCase = true)) hasReferrerPolicy = true
                sb.append(k).append(": ").append(v).append("\r\n")
            }
            if (!hasContentTypeOptions) {
                sb.append("X-Content-Type-Options: nosniff\r\n")
            }
            if (!hasReferrerPolicy) {
                sb.append("Referrer-Policy: no-referrer\r\n")
            }
            sb.append("Date: ").append(httpDateNow()).append("\r\n\r\n")
            out.write(sb.toString().toByteArray(Charsets.ISO_8859_1))
        }

        private fun writeSimpleResponse(
            out: OutputStream,
            status: Int,
            reason: String,
            contentType: String,
            body: ByteArray,
            headOnly: Boolean,
            closeConnection: Boolean,
            extraHeaders: List<Pair<String, String>> = emptyList(),
        ) {
            val respHeaders = ArrayList<Pair<String, String>>(4 + extraHeaders.size).apply {
                add("Content-Type" to contentType)
                add("Content-Length" to body.size.toString())
                add("Cache-Control" to "no-store")
                add("Connection" to if (closeConnection) "close" else "keep-alive")
                addAll(extraHeaders)
            }
            writeHeaders(
                out = out,
                status = status,
                reason = reason,
                headers = respHeaders,
            )
            if (!headOnly && body.isNotEmpty()) {
                out.write(body)
            }
            out.flush()
        }

        private fun writeJsonError(
            out: OutputStream,
            status: Int,
            reason: String,
            message: String,
            headOnly: Boolean,
            close: Boolean,
            code: String? = null,
        ) {
            val fields = mutableListOf<Pair<String, JsonValue>>(
                "ok" to JsonValue.Bool(false),
                "error" to JsonValue.Str(message),
            )
            if (code != null) fields.add("code" to JsonValue.Str(code))
            val payload = MiniJson.stringify(MiniJson.obj(*fields.toTypedArray())).toByteArray(Charsets.UTF_8)
            writeSimpleResponse(
                out = out,
                status = status,
                reason = reason,
                contentType = "application/json; charset=utf-8",
                body = payload,
                headOnly = headOnly,
                closeConnection = close,
            )
        }

        private fun httpDateNow(): String {
            val fmt = SimpleDateFormat("EEE, dd MMM yyyy HH:mm:ss 'GMT'", Locale.US)
            fmt.timeZone = TimeZone.getTimeZone("GMT")
            return fmt.format(Date())
        }

        internal fun escapeHtml(text: String): String = buildString(text.length + 16) {
            for (ch in text) {
                when (ch) {
                    '&' -> append("&amp;")
                    '<' -> append("&lt;")
                    '>' -> append("&gt;")
                    '"' -> append("&quot;")
                    '\'' -> append("&#39;")
                    else -> append(ch)
                }
            }
        }

        private fun escapeJsSingleQuoted(text: String): String = buildString(text.length + 8) {
            for (ch in text) {
                when (ch) {
                    '\\' -> append("\\\\")
                    '\'' -> append("\\'")
                    '\n' -> append("\\n")
                    '\r' -> append("\\r")
                    '<' -> append("\\x3c")
                    '>' -> append("\\x3e")
                    else -> append(ch)
                }
            }
        }

        private fun iconEntityForFile(name: String): String {
            return when (PathUtils.extensionOf(name)) {
                "pdf" -> "&#128213;"
                "jpg", "jpeg", "png", "gif", "webp", "bmp", "svg", "heic" -> "&#128444;&#65039;"
                "mp4", "mkv", "webm", "mov", "avi" -> "&#127916;"
                "mp3", "flac", "wav", "ogg", "m4a", "aac" -> "&#127925;"
                "zip", "jar", "7z", "rar", "gz", "tgz" -> "&#128230;"
                "apk" -> "&#129302;"
                else -> "&#128196;"
            }
        }

        private val WEB_UI_CSS = """
            :root {
              color-scheme: light dark;
              --bg: #f6f8fc;
              --card: #ffffff;
              --fg: #1b1c1f;
              --muted: #5f6368;
              --border: #e1e5ec;
              --primary: #0b57d0;
              --primary-fg: #ffffff;
              --tonal-bg: #e8f0fe;
              --tonal-fg: #0b57d0;
              --hover: rgba(11, 87, 208, 0.06);
            }
            @media (prefers-color-scheme: dark) {
              :root {
                --bg: #111318;
                --card: #1b1e24;
                --fg: #e3e5ea;
                --muted: #9aa0a6;
                --border: #2c313a;
                --primary: #a8c7fa;
                --primary-fg: #062e6f;
                --tonal-bg: #1f3354;
                --tonal-fg: #d3e3fd;
                --hover: rgba(168, 199, 250, 0.08);
              }
            }
            * { box-sizing: border-box; }
            body {
              margin: 0;
              font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
              background: var(--bg);
              color: var(--fg);
              line-height: 1.45;
            }
            .container { max-width: 920px; margin: 0 auto; padding: 16px; }
            .topbar {
              display: flex; flex-wrap: wrap; gap: 12px;
              align-items: center; justify-content: space-between;
              margin-bottom: 12px;
            }
            .brand { display: flex; align-items: center; gap: 10px; }
            .logo { font-size: 28px; }
            h1 { margin: 0; font-size: 20px; font-weight: 650; }
            .sub { font-size: 13px; color: var(--muted); }
            .badge-ro {
              display: inline-block; padding: 1px 8px; border-radius: 999px;
              background: var(--tonal-bg); color: var(--tonal-fg); font-weight: 600; font-size: 11px;
            }
            .actions { display: flex; flex-wrap: wrap; gap: 8px; }
            .btn {
              display: inline-flex; align-items: center; justify-content: center;
              padding: 9px 14px; border-radius: 999px; font-size: 14px; font-weight: 600;
              text-decoration: none; border: none; cursor: pointer; min-height: 40px;
            }
            .btn-primary { background: var(--primary); color: var(--primary-fg); }
            .btn-tonal { background: var(--tonal-bg); color: var(--tonal-fg); }
            .crumbs {
              padding: 10px 14px; background: var(--card); border: 1px solid var(--border);
              border-radius: 14px; margin-bottom: 12px; font-size: 14px; overflow-x: auto; white-space: nowrap;
            }
            .crumbs a { color: var(--primary); text-decoration: none; font-weight: 500; }
            .crumbs a:hover { text-decoration: underline; }
            .sep { color: var(--muted); margin: 0 4px; }
            .upload-card {
              padding: 12px 16px; background: var(--card); border: 1px solid var(--border);
              border-radius: 14px; margin-bottom: 12px;
            }
            .hidden { display: none; }
            .upload-row { display: flex; justify-content: space-between; font-size: 13px; margin-bottom: 6px; }
            .progress-track { height: 8px; background: var(--border); border-radius: 999px; overflow: hidden; }
            .progress-fill { height: 100%; width: 0%; background: var(--primary); transition: width 0.12s linear; }
            .card {
              background: var(--card); border: 1px solid var(--border);
              border-radius: 16px; overflow: hidden;
            }
            .row {
              display: flex; align-items: center; justify-content: space-between;
              border-bottom: 1px solid var(--border); padding: 4px 12px 4px 4px;
            }
            .row:last-child { border-bottom: none; }
            .row:hover { background: var(--hover); }
            .row-main {
              display: flex; align-items: center; gap: 12px; flex: 1; min-width: 0;
              padding: 8px 10px; text-decoration: none; color: inherit;
            }
            .icon { font-size: 22px; flex-shrink: 0; width: 28px; text-align: center; }
            .meta { display: flex; flex-direction: column; min-width: 0; }
            .name { font-size: 15px; font-weight: 500; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
            .detail { font-size: 12px; color: var(--muted); }
            .row-actions { flex-shrink: 0; margin-left: 8px; }
            .btn-sm {
              display: inline-block; padding: 6px 12px; border-radius: 999px;
              background: var(--tonal-bg); color: var(--tonal-fg);
              text-decoration: none; font-size: 12px; font-weight: 600;
            }
            .empty { padding: 36px 16px; text-align: center; color: var(--muted); font-size: 15px; }
        """.trimIndent()

        private val WEB_UI_SCRIPT = """
            function fmtI18n(template, a, b, c) {
              return template
                .replace('{0}', a !== undefined ? String(a) : '')
                .replace('{1}', b !== undefined ? String(b) : '')
                .replace('{2}', c !== undefined ? String(c) : '');
            }

            async function promptMkdir() {
              const name = window.prompt(I18N.promptNewFolder);
              if (!name || !name.trim()) return;
              const url = '/mkdir?path=' + encodeURIComponent(CUR_PATH) + '&name=' + encodeURIComponent(name.trim());
              const res = await fetch(url, { method: 'POST' });
              if (!res.ok) {
                const data = await res.json().catch(() => ({}));
                alert(data.error || fmtI18n(I18N.failedCreateFolder, res.status));
                return;
              }
              window.location.reload();
            }

            function sendSingleFile(file, onProgress) {
              return new Promise((resolve, reject) => {
                const xhr = new XMLHttpRequest();
                const url = '/upload?path=' + encodeURIComponent(CUR_PATH) + '&name=' + encodeURIComponent(file.name);
                xhr.open('POST', url, true);
                xhr.setRequestHeader('Content-Type', 'application/octet-stream');
                xhr.upload.onprogress = (ev) => {
                  if (ev.lengthComputable) onProgress(ev.loaded, ev.total);
                };
                xhr.onload = () => {
                  if (xhr.status >= 200 && xhr.status < 300) resolve();
                  else {
                    let msg = fmtI18n(I18N.uploadFailed, xhr.status);
                    try { msg = JSON.parse(xhr.responseText).error || msg; } catch (_) {}
                    reject(new Error(msg));
                  }
                };
                xhr.onerror = () => reject(new Error(I18N.networkErrorUpload));
                xhr.send(file);
              });
            }

            async function uploadFiles(fileList) {
              if (!fileList || fileList.length === 0) return;
              const files = Array.from(fileList);
              const card = document.getElementById('upload-card');
              const statusEl = document.getElementById('upload-status');
              const pctEl = document.getElementById('upload-pct');
              const barEl = document.getElementById('upload-bar');
              card.classList.remove('hidden');

              const totalBytes = files.reduce((acc, f) => acc + (f.size || 0), 0);
              let completedBytes = 0;

              try {
                for (let i = 0; i < files.length; i++) {
                  const f = files[i];
                  statusEl.textContent = fmtI18n(I18N.uploadingProgress, i + 1, files.length, f.name);
                  await sendSingleFile(f, (loaded) => {
                    const pct = totalBytes > 0 ? Math.min(100, Math.round(((completedBytes + loaded) / totalBytes) * 100)) : 100;
                    pctEl.textContent = pct + '%';
                    barEl.style.width = pct + '%';
                  });
                  completedBytes += (f.size || 0);
                  const pct = totalBytes > 0 ? Math.min(100, Math.round((completedBytes / totalBytes) * 100)) : 100;
                  pctEl.textContent = pct + '%';
                  barEl.style.width = pct + '%';
                }
                statusEl.textContent = I18N.uploadComplete;
                window.location.reload();
              } catch (err) {
                alert(err.message || I18N.uploadFailed.replace(' ({0})', ''));
                card.classList.add('hidden');
              }
            }

            document.addEventListener('dragover', (e) => { e.preventDefault(); });
            document.addEventListener('drop', (e) => {
              e.preventDefault();
              if (e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files.length > 0) {
                uploadFiles(e.dataTransfer.files);
              }
            });
        """.trimIndent()
    }
}

private object NullOutputStream : OutputStream() {
    override fun write(b: Int) = Unit
    override fun write(b: ByteArray, off: Int, len: Int) = Unit
}

private class CountingOutputStream(private val delegate: OutputStream) : OutputStream() {
    var bytesWritten: Long = 0L
        private set

    override fun write(b: Int) {
        delegate.write(b)
        bytesWritten++
    }

    override fun write(b: ByteArray, off: Int, len: Int) {
        delegate.write(b, off, len)
        bytesWritten += len
    }

    override fun flush() = delegate.flush()
    override fun close() = delegate.flush()
}

private class BoundedInputStream(
    private val delegate: InputStream,
    private var remaining: Long,
) : InputStream() {
    override fun read(): Int {
        if (remaining <= 0L) return -1
        val b = delegate.read()
        if (b >= 0) remaining--
        return b
    }

    override fun read(b: ByteArray, off: Int, len: Int): Int {
        if (len == 0) return 0
        if (remaining <= 0L) return -1
        val toRead = minOf(len.toLong(), remaining).toInt()
        val n = delegate.read(b, off, toRead)
        if (n > 0) remaining -= n
        return n
    }
}

private class ChunkedInputStream(private val delegate: InputStream) : InputStream() {
    private var chunkRemaining = 0L
    private var finished = false

    override fun read(): Int {
        val single = ByteArray(1)
        val n = read(single, 0, 1)
        return if (n < 0) -1 else (single[0].toInt() and 0xFF)
    }

    override fun read(b: ByteArray, off: Int, len: Int): Int {
        if (len == 0) return 0
        if (finished) return -1
        if (chunkRemaining == 0L) {
            advanceChunk()
            if (finished) return -1
        }
        val toRead = minOf(len.toLong(), chunkRemaining).toInt()
        val n = delegate.read(b, off, toRead)
        if (n < 0) throw EOFException("Unexpected EOF inside HTTP chunk")
        chunkRemaining -= n
        if (chunkRemaining == 0L) {
            expectCrlf()
        }
        return n
    }

    private fun advanceChunk() {
        val line = readAsciiLine()
        val sizeHex = line.substringBefore(';').trim()
        val size = sizeHex.toLongOrNull(16)
            ?: throw IOException("Invalid chunk size: $sizeHex")
        if (size == 0L) {
            finished = true
            // Consume optional trailer headers up to empty line
            while (readAsciiLine().isNotEmpty()) {
                // ignore trailer
            }
        } else {
            chunkRemaining = size
        }
    }

    private fun expectCrlf() {
        val b1 = delegate.read()
        if (b1 == '\r'.code) {
            delegate.read()
        }
    }

    private fun readAsciiLine(): String {
        val sb = StringBuilder(32)
        while (true) {
            val b = delegate.read()
            if (b < 0) throw EOFException("Unexpected EOF reading chunk header")
            if (b == '\n'.code) break
            if (b != '\r'.code) sb.append(b.toChar())
            if (sb.length > 4096) throw IOException("Chunk header line too long")
        }
        return sb.toString()
    }
}

private class MultipartStreamReader(private val input: InputStream) {
    private val buf = ByteArray(64 * 1024)
    private var pos = 0
    private var limit = 0
    private var eof = false

    private fun fill(minAvailable: Int): Boolean {
        if (limit - pos >= minAvailable) return true
        if (pos > 0) {
            val rem = limit - pos
            if (rem > 0) {
                System.arraycopy(buf, pos, buf, 0, rem)
            }
            pos = 0
            limit = rem
        }
        while (!eof && limit - pos < minAvailable && limit < buf.size) {
            val n = input.read(buf, limit, buf.size - limit)
            if (n < 0) {
                eof = true
                break
            }
            if (n > 0) limit += n
        }
        return limit - pos >= minAvailable
    }

    fun readCrlfLine(maxBytes: Int): String? {
        val lineOut = ByteArrayOutputStream(128)
        while (true) {
            if (!fill(1)) {
                return if (lineOut.size() > 0) {
                    lineOut.toString(Charsets.UTF_8.name()).trimEnd('\r')
                } else {
                    null
                }
            }
            val b = buf[pos++]
            if (b == '\n'.code.toByte()) {
                break
            }
            lineOut.write(b.toInt() and 0xFF)
            if (lineOut.size() > maxBytes) {
                throw HttpStatusException(400, "Bad Request", "Multipart header line too long")
            }
        }
        val bytes = lineOut.toByteArray()
        val len = if (bytes.isNotEmpty() && bytes[bytes.lastIndex] == '\r'.code.toByte()) {
            bytes.size - 1
        } else {
            bytes.size
        }
        return String(bytes, 0, len, Charsets.UTF_8)
    }

    /**
     * Streams part content into [out] up to [delimiter] (`\r\n--boundary`), consuming the trailing
     * `\r\n` (more parts -> second=false) or `--[\r\n]` (final boundary -> second=true).
     */
    fun streamUntilBoundary(delimiter: ByteArray, out: OutputStream): Pair<Long, Boolean> {
        var totalWritten = 0L
        while (true) {
            fill(delimiter.size + 4)
            val avail = limit - pos
            if (avail <= 0) {
                throw HttpStatusException(400, "Bad Request", "Unexpected EOF before multipart boundary")
            }
            val matchOffset = indexOfSubArray(buf, pos, limit, delimiter)
            if (matchOffset >= 0) {
                val chunkLen = matchOffset - pos
                if (chunkLen > 0) {
                    out.write(buf, pos, chunkLen)
                    totalWritten += chunkLen
                }
                pos = matchOffset + delimiter.size
                fill(4)
                if (limit - pos >= 2 && buf[pos] == '-'.code.toByte() && buf[pos + 1] == '-'.code.toByte()) {
                    pos += 2
                    if (limit - pos >= 2 && buf[pos] == '\r'.code.toByte() && buf[pos + 1] == '\n'.code.toByte()) {
                        pos += 2
                    } else if (limit - pos >= 1 && buf[pos] == '\n'.code.toByte()) {
                        pos += 1
                    }
                    return totalWritten to true
                }
                if (limit - pos >= 2 && buf[pos] == '\r'.code.toByte() && buf[pos + 1] == '\n'.code.toByte()) {
                    pos += 2
                    return totalWritten to false
                }
                if (limit - pos >= 1 && buf[pos] == '\n'.code.toByte()) {
                    pos += 1
                    return totalWritten to false
                }
                throw HttpStatusException(400, "Bad Request", "Malformed multipart boundary terminator")
            }

            if (eof) {
                throw HttpStatusException(400, "Bad Request", "Missing closing multipart boundary")
            }

            val keepTail = delimiter.size - 1
            val safeFlush = avail - keepTail
            if (safeFlush > 0) {
                out.write(buf, pos, safeFlush)
                totalWritten += safeFlush
                pos += safeFlush
            } else {
                // Force at least one more byte read
                val prevLimit = limit
                fill(avail + 1)
                if (limit == prevLimit && eof) {
                    throw HttpStatusException(400, "Bad Request", "Truncated multipart stream")
                }
            }
        }
    }

    private fun indexOfSubArray(haystack: ByteArray, from: Int, to: Int, needle: ByteArray): Int {
        val maxStart = to - needle.size
        if (maxStart < from) return -1
        val first = needle[0]
        outer@ for (i in from..maxStart) {
            if (haystack[i] != first) continue
            for (j in 1 until needle.size) {
                if (haystack[i + j] != needle[j]) continue@outer
            }
            return i
        }
        return -1
    }
}
