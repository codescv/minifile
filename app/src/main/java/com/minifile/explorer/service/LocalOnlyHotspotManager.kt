package com.minifile.explorer.service

import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.Str
import android.annotation.SuppressLint
import com.minifile.explorer.core.diag.Diag
import android.content.Context
import android.net.wifi.SoftApConfiguration
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.annotation.RequiresApi
import com.minifile.explorer.core.http.HotspotSessionGate
import com.minifile.explorer.core.http.HttpEvent
import com.minifile.explorer.data.LanAddressResolver
import com.minifile.explorer.ui.util.NearbyPermissions
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.net.Inet4Address
import java.net.InetAddress
import kotlin.coroutines.resume

/** Why the hotspot is up (drives token arming + auto-stop policy, spec §3.2). */
enum class HotspotPurpose {
    /** Scheme B "Hotspot Direct": universal `WIFI:` QR, no token (or Files-only QR token), 5 min idle stop. */
    DIRECT,

    /** BLE `lohs-r`: this device receives; `sessionToken` gates `begin`; stop 15 s after the session ends. */
    BLE_RECEIVER,

    /** BLE `lohs-s`: this device sends to an iOS joiner; `announce` token armed; stop 15 s after done. */
    BLE_SENDER,
}

data class HotspotInfo(
    val ssid: String,
    val pass: String,
    /** `wpa2` | `wpa3t` | `wpa3` | `open`. */
    val sec: String,
    val hostIp: String,
    val prefixLength: Int,
    val ifaceName: String,
    val httpPort: Int,
    val token: String?,
    val expiresAt: Long,
    val purpose: HotspotPurpose,
) {
    val url: String? get() = if (hostIp.isNotEmpty() && httpPort > 0) "http://$hostIp:$httpPort/" else null
}

sealed interface HotspotState {
    data object Idle : HotspotState
    data object Starting : HotspotState
    data class Active(val info: HotspotInfo) : HotspotState
    data class Failed(val message: String) : HotspotState
}

class HotspotException(message: String) : Exception(message)

/**
 * Android `LocalOnlyHotspot` owner (spec §3.2). Started from a foreground UI action; the reservation is held while
 * [FtpServerService] keeps the process at foreground-service importance (it always runs the HTTP share the hotspot
 * serves), and [FtpServerService] tears it down with itself.
 */
class LocalOnlyHotspotManager(
    context: Context,
    private val lanAddressResolver: LanAddressResolver,
    private val peerDiscoveryHolder: PeerDiscoveryHolder,
    private val gate: HotspotSessionGate = HttpServerHolder.hotspotGate,
) {
    private val appContext = context.applicationContext
    private val wifiManager = appContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val mutex = Mutex()

    private val _state = MutableStateFlow<HotspotState>(HotspotState.Idle)
    val state: StateFlow<HotspotState> = _state.asStateFlow()

    @Volatile
    private var reservation: WifiManager.LocalOnlyHotspotReservation? = null

    /** Spec §2.4 [v2]: the HTTP share was auto-started for this hotspot and is stopped with it. */
    @Volatile
    var httpStartedForHotspot: Boolean = false
        private set

    private var autoStopJob: Job? = null
    private var endpointRefineJob: Job? = null
    private var stopping = false

    /** LAN IPv4s seen just before the current reservation started (spec §3.4 new-address detection). */
    @Volatile
    private var preLohsIps: Set<String>? = null

    /** Interface names that carried an IPv4 just before the current reservation started. */
    @Volatile
    private var preLohsIfaces: Set<String>? = null

    val activeInfo: HotspotInfo?
        get() = (state.value as? HotspotState.Active)?.info

    init {
        scope.launch {
            HttpServerHolder.peerEvents.collect { ev -> onPeerEvent(ev) }
        }
    }

    /**
     * Starts (or reuses) the LocalOnlyHotspot and returns its credentials. For [HotspotPurpose.BLE_RECEIVER]
     * [token] arms the `begin` gate; for [HotspotPurpose.BLE_SENDER] it arms the single-use `announce` gate;
     * for [HotspotPurpose.DIRECT] a non-null [token] (Files-only QR) arms the `begin` gate.
     */
    suspend fun start(purpose: HotspotPurpose, token: String? = null): HotspotInfo = mutex.withLock {
        val wm = wifiManager ?: throw HotspotException(AppI18n.current()[Str.HOTSPOT_WIFI_UNAVAILABLE])
        if (!NearbyPermissions.hasHotspotPermissions(appContext)) {
            throw HotspotException(
                if (Build.VERSION.SDK_INT >= 33) AppI18n.current()[Str.HOTSPOT_ALLOW_NEARBY] else AppI18n.current()[Str.HOTSPOT_ALLOW_LOCATION],
            )
        }
        if (NearbyPermissions.needsLocationServices(appContext)) {
            throw HotspotException(AppI18n.current()[Str.HOTSPOT_LOCATION_NEEDED])
        }
        autoStopJob?.cancel()
        Diag.log(Diag.HOTSPOT) { "start purpose=$purpose tok=${token.orEmpty()} existing=${activeInfo != null && reservation != null}" }

        val port = ensureHttpRunning()

        val existing = activeInfo
        val base: HotspotInfo = if (existing != null && reservation != null) {
            existing
        } else {
            _state.value = HotspotState.Starting
            // Spec §3.4: IPv4s present before LOHS so a newly appeared wireless address (OnePlus `wlan1`/`wlan2`,
            // or `wlan0` when STA is off) is recognised as the hotspot gateway.
            val snap = withContext(Dispatchers.IO) { runCatching { lanAddressResolver.snapshotLocalIfaces() }.getOrNull() }
            val before = snap?.mapTo(HashSet()) { it.ipv4 }
            preLohsIps = before
            preLohsIfaces = snap?.mapTo(HashSet()) { it.interfaceName }
            val res = try {
                startReservation(wm)
            } catch (e: HotspotException) {
                Diag.log(Diag.HOTSPOT) { "reservation failed: ${e.message.orEmpty()}" }
                _state.value = HotspotState.Failed(e.message ?: AppI18n.current()[Str.HOTSPOT_FAILED])
                rollbackHttpIfNeeded()
                throw e
            }
            reservation = res
            // Keep MFP1 discovery unbound from `wlan0` while hosting, even before the LOHS address is known.
            peerDiscoveryHolder.setHostingHotspot(true)
            val cfg = extractConfig(res)
            Diag.log(Diag.HOTSPOT) { "reservation started ssid=${cfg.ssid} sec=${cfg.sec} passLen=${cfg.pass.length} preIps=$before" }
            val endpoint = awaitHotspotEndpoint(before, preLohsIfaces)
            if (endpoint != null) {
                Diag.log(Diag.HOTSPOT) { "endpoint ${endpoint.interfaceName} ${endpoint.ipv4}/${endpoint.prefixLength}" }
            } else {
                val ifaces = withContext(Dispatchers.IO) { lanAddressResolver.describeIpv4Interfaces(before) }
                Diag.log(Diag.HOTSPOT) { "endpoint not found within ${ENDPOINT_POLL_MS}ms -> background refine ifaces=$ifaces" }
            }
            HotspotInfo(
                ssid = cfg.ssid,
                pass = cfg.pass,
                sec = cfg.sec,
                hostIp = endpoint?.ipv4.orEmpty(),
                prefixLength = endpoint?.prefixLength ?: 24,
                ifaceName = endpoint?.interfaceName.orEmpty(),
                httpPort = port,
                token = null,
                expiresAt = 0L,
                purpose = purpose,
            )
        }

        val now = System.currentTimeMillis()
        val info = base.copy(
            httpPort = port,
            token = token,
            expiresAt = if (token != null) now + HotspotSessionGate.TOKEN_TTL_MS else 0L,
            purpose = purpose,
        )
        applyGate(info)
        _state.value = HotspotState.Active(info)
        Diag.log(Diag.HOTSPOT) {
            "active purpose=$purpose hostIp=${info.hostIp.ifEmpty { "?" }} iface=${info.ifaceName} " +
                "http=$port httpForHotspot=$httpStartedForHotspot"
        }
        scheduleIdleStopIfDirect(info)
        if (info.hostIp.isEmpty()) refineEndpointInBackground()
        info
    }

    /** Re-arms the 5-minute idle timer (Hotspot Direct) after visible activity. */
    fun touch() {
        val info = activeInfo ?: return
        scheduleIdleStopIfDirect(info)
    }

    /** Stops the hotspot [delayMs] from now (BLE sessions: 15 s grace after the transfer). */
    fun scheduleStop(delayMs: Long = SESSION_GRACE_MS) {
        Diag.log(Diag.HOTSPOT) { "schedule stop in ${delayMs}ms" }
        autoStopJob?.cancel()
        autoStopJob = scope.launch {
            delay(delayMs)
            stop()
        }
    }

    /**
     * Stops the hotspot, clears every token / binding and stops the HTTP share if it was auto-started for it.
     * [fromService] = `true` when called by [FtpServerService] teardown (never re-enter the service then).
     */
    fun stop(fromService: Boolean = false) {
        if (stopping) return
        stopping = true
        Diag.log(Diag.HOTSPOT) {
            "stop fromService=$fromService hadReservation=${reservation != null} stopHttp=$httpStartedForHotspot state=${_state.value::class.simpleName}"
        }
        try {
            autoStopJob?.cancel()
            autoStopJob = null
            endpointRefineJob?.cancel()
            endpointRefineJob = null
            preLohsIps = null
            preLohsIfaces = null
            runCatching { reservation?.close() }
            reservation = null
            gate.reset()
            peerDiscoveryHolder.setLocalHotspot(null)
            peerDiscoveryHolder.setHostingHotspot(false)
            val stopHttp = httpStartedForHotspot
            httpStartedForHotspot = false
            if (stopHttp && !fromService) {
                runCatching { FtpServerService.stopHttp(appContext) }
            }
            if (_state.value !is HotspotState.Idle) _state.value = HotspotState.Idle
        } finally {
            stopping = false
        }
    }

    /** The user explicitly started the HTTP share: it is no longer ephemeral nor confined to the hotspot. */
    fun onUserStartedHttp() {
        httpStartedForHotspot = false
        gate.confineToHotspot = false
    }

    /**
     * The HTTP share was auto-started moments ago for this hotspot session (BLE receiver accepted before the
     * link mode was known): treat it as ephemeral so it is confined to the hotspot and stopped with it.
     */
    fun adoptEphemeralHttp() {
        httpStartedForHotspot = true
    }

    private fun applyGate(info: HotspotInfo) {
        applyGateEndpoint(info)
        val tok = info.token
        when {
            tok != null && info.purpose == HotspotPurpose.BLE_SENDER -> {
                gate.clearSessionToken()
                gate.armAnnounceToken(tok)
            }
            tok != null && (info.purpose == HotspotPurpose.BLE_RECEIVER || info.purpose == HotspotPurpose.DIRECT) -> {
                gate.clearAnnounceToken()
                gate.armSessionToken(tok)
            }
            else -> {
                gate.clearSessionToken()
                gate.clearAnnounceToken()
            }
        }
    }

    /** Updates hotspot interface binding / confinement / open-announce without touching armed session/announce tokens. */
    private fun applyGateEndpoint(info: HotspotInfo) {
        val bindIp: Inet4Address? = info.hostIp.takeIf { it.isNotEmpty() }
            ?.let { runCatching { InetAddress.getByName(it) as? Inet4Address }.getOrNull() }
        gate.hotspotBindIp = bindIp
        gate.hotspotPrefixLength = info.prefixLength
        gate.confineToHotspot = httpStartedForHotspot && bindIp != null
        // Hotspot Direct: an iPhone that joined via the Camera `WIFI:` QR announces without a token (spec §2.4).
        gate.setOpenAnnounce(info.purpose == HotspotPurpose.DIRECT && bindIp != null)
        peerDiscoveryHolder.setLocalHotspot(
            bindIp?.let { LocalHotspotBinding(info.ifaceName, it, info.prefixLength) },
        )
    }

    private fun scheduleIdleStopIfDirect(info: HotspotInfo) {
        if (info.purpose != HotspotPurpose.DIRECT) return
        autoStopJob?.cancel()
        autoStopJob = scope.launch {
            delay(DIRECT_IDLE_MS)
            stop()
        }
    }

    private fun onPeerEvent(ev: HttpEvent) {
        val info = activeInfo ?: return
        when (ev) {
            is HttpEvent.PeerAnnounce -> {
                if (info.purpose == HotspotPurpose.DIRECT) {
                    touch()
                    if (ev.open) onOpenAnnounce(ev)
                } else {
                    autoStopJob?.cancel()
                }
            }
            is HttpEvent.PeerSessionStart -> {
                if (info.purpose == HotspotPurpose.DIRECT) touch() else autoStopJob?.cancel()
            }
            is HttpEvent.PeerSessionEnd -> {
                if (info.purpose == HotspotPurpose.BLE_RECEIVER) scheduleStop(SESSION_GRACE_MS) else touch()
            }
            else -> Unit
        }
    }

    /** Probe + upsert the device that announced itself on the Hotspot Direct network ("Joined devices"). */
    private fun onOpenAnnounce(ev: HttpEvent.PeerAnnounce) {
        scope.launch(Dispatchers.IO) {
            runCatching {
                peerDiscoveryHolder.probeAnnouncedPeer(
                    clientIp = ev.clientIp,
                    port = ev.port,
                    id = ev.id,
                    name = ev.name,
                    os = ev.os,
                )
            }
        }
    }

    /**
     * The hotspot address was not found within [ENDPOINT_POLL_MS] (slow DHCP server start on some OEMs, or an
     * interface the classifier could not place): keep looking for up to [ENDPOINT_REFINE_MS] — the whole BLE
     * announce window — and publish it as soon as it appears so `hostIp` / the joined-device filter / interface
     * confinement / the `hotspot` re-send start working. Logs the full interface table periodically.
     */
    private fun refineEndpointInBackground() {
        endpointRefineJob?.cancel()
        endpointRefineJob = scope.launch {
            var waited = 0L
            var step = 500L
            var nextDump = ENDPOINT_DUMP_FIRST_MS
            while (waited < ENDPOINT_REFINE_MS) {
                delay(step)
                waited += step
                step = (step + 250L).coerceAtMost(ENDPOINT_REFINE_MAX_STEP_MS)
                val cur = activeInfo ?: return@launch
                if (cur.hostIp.isNotEmpty()) return@launch
                val ep = withContext(Dispatchers.IO) {
                    runCatching { lanAddressResolver.hotspotEndpoints(preLohsIps, preLohsIfaces).firstOrNull() }.getOrNull()
                }
                if (ep == null) {
                    if (waited >= nextDump) {
                        nextDump *= 2
                        val ifaces = withContext(Dispatchers.IO) { lanAddressResolver.describeIpv4Interfaces(preLohsIps) }
                        Diag.log(Diag.HOTSPOT) { "endpoint still unknown after ${waited}ms ifaces=$ifaces" }
                    }
                    continue
                }
                publishEndpoint(ep, "refined after ${waited}ms")
                return@launch
            }
            val ifaces = withContext(Dispatchers.IO) { lanAddressResolver.describeIpv4Interfaces(preLohsIps) }
            Diag.log(Diag.HOTSPOT) { "endpoint refine gave up after ${waited}ms ifaces=$ifaces" }
        }
    }

    /**
     * A joined peer reported [peerIp] (BLE `ready`) while `hostIp` is still unknown: adopt the new local IPv4 on the
     * peer's subnet as the hotspot endpoint (never a pre-LOHS station address). Returns the current [HotspotInfo]
     * (updated or not); `null` when no hotspot is active.
     */
    suspend fun adoptEndpointForPeer(peerIp: String): HotspotInfo? {
        val cur = activeInfo ?: return null
        if (cur.hostIp.isNotEmpty()) return cur
        val before = preLohsIps
        val ep = withContext(Dispatchers.IO) {
            runCatching { lanAddressResolver.hotspotEndpointForPeer(peerIp, before) }.getOrNull()
                ?: runCatching { lanAddressResolver.hotspotEndpoints(before, preLohsIfaces).firstOrNull() }.getOrNull()
        }
        if (ep == null) {
            val ifaces = withContext(Dispatchers.IO) { lanAddressResolver.describeIpv4Interfaces(before) }
            Diag.log(Diag.HOTSPOT) { "no local endpoint matches peer $peerIp ifaces=$ifaces" }
            return activeInfo
        }
        publishEndpoint(ep, "adopted from peer $peerIp")
        return activeInfo
    }

    private suspend fun publishEndpoint(ep: com.minifile.explorer.data.HotspotEndpoint, reason: String) {
        mutex.withLock {
            val latest = activeInfo ?: return
            if (latest.hostIp.isNotEmpty()) return
            val updated = latest.copy(hostIp = ep.ipv4, prefixLength = ep.prefixLength, ifaceName = ep.interfaceName)
            Diag.log(Diag.HOTSPOT) { "endpoint $reason: ${ep.interfaceName} ${ep.ipv4}/${ep.prefixLength}" }
            applyGateEndpoint(updated)
            _state.value = HotspotState.Active(updated)
        }
    }

    private suspend fun ensureHttpRunning(): Int {
        val st = HttpServerHolder.state.value
        if (st.isRunning && st.boundPort in 1..65535) return st.boundPort
        if (!st.isRunning) {
            httpStartedForHotspot = true
            FtpServerService.startHttp(appContext)
        }
        val deadline = System.currentTimeMillis() + HTTP_START_TIMEOUT_MS
        while (System.currentTimeMillis() < deadline) {
            val s = HttpServerHolder.state.value
            if (s.isRunning && s.boundPort in 1..65535) return s.boundPort
            if (!s.isStarting && !s.isRunning && s.lastError != null) break
            delay(100)
        }
        rollbackHttpIfNeeded()
        Diag.log(Diag.HOTSPOT) { "HTTP server did not start for hotspot: ${HttpServerHolder.state.value.lastError.orEmpty()}" }
        throw HotspotException(HttpServerHolder.state.value.lastError ?: AppI18n.current()[Str.HOTSPOT_SERVER_FAILED])
    }

    private fun rollbackHttpIfNeeded() {
        if (httpStartedForHotspot) {
            httpStartedForHotspot = false
            runCatching { FtpServerService.stopHttp(appContext) }
        }
    }

    @SuppressLint("MissingPermission") // checked via NearbyPermissions.hasHotspotPermissions above
    private suspend fun startReservation(wm: WifiManager): WifiManager.LocalOnlyHotspotReservation =
        withContext(Dispatchers.Main) {
            val result = withTimeoutOrNull(LOHS_START_TIMEOUT_MS) {
                suspendCancellableCoroutine<Result<WifiManager.LocalOnlyHotspotReservation>> { cont ->
                    val cb = object : WifiManager.LocalOnlyHotspotCallback() {
                        override fun onStarted(res: WifiManager.LocalOnlyHotspotReservation?) {
                            if (res == null) {
                                if (cont.isActive) cont.resume(Result.failure(HotspotException(AppI18n.current()[Str.HOTSPOT_FAILED_TO_START])))
                                return
                            }
                            if (cont.isActive) cont.resume(Result.success(res)) else runCatching { res.close() }
                        }

                        override fun onStopped() {
                            onSystemStopped()
                        }

                        override fun onFailed(reason: Int) {
                            Diag.log(Diag.HOTSPOT) { "LocalOnlyHotspot onFailed reason=$reason (${mapFailure(reason)})" }
                            if (cont.isActive) cont.resume(Result.failure(HotspotException(mapFailure(reason))))
                        }
                    }
                    try {
                        wm.startLocalOnlyHotspot(cb, Handler(Looper.getMainLooper()))
                    } catch (e: SecurityException) {
                        if (cont.isActive) cont.resume(Result.failure(HotspotException(AppI18n.current().format(Str.HOTSPOT_PERMISSION_DENIED_FMT, e.message.orEmpty()))))
                    } catch (e: IllegalStateException) {
                        if (cont.isActive) {
                            cont.resume(Result.failure(HotspotException(AppI18n.current()[Str.HOTSPOT_REQUEST_ACTIVE])))
                        }
                    }
                }
            } ?: throw HotspotException(AppI18n.current()[Str.HOTSPOT_START_TIMEOUT])
            result.getOrElse { throw (it as? HotspotException ?: HotspotException(it.message ?: AppI18n.current()[Str.HOTSPOT_FAILED])) }
        }

    private fun onSystemStopped() {
        Diag.log(Diag.HOTSPOT) { "system stopped the hotspot (onStopped)" }
        scope.launch {
            if (reservation != null || _state.value is HotspotState.Active) {
                stop()
                _state.value = HotspotState.Failed(AppI18n.current()[Str.HOTSPOT_SYSTEM_STOPPED])
            }
        }
    }

    private suspend fun awaitHotspotEndpoint(before: Set<String>?, beforeIfaces: Set<String>?) = withContext(Dispatchers.IO) {
        var found = lanAddressResolver.hotspotEndpoints(before, beforeIfaces).firstOrNull()
        var waited = 0L
        while (found == null && waited < ENDPOINT_POLL_MS) {
            delay(250)
            waited += 250
            found = lanAddressResolver.hotspotEndpoints(before, beforeIfaces).firstOrNull()
        }
        found
    }

    private data class Cfg(val ssid: String, val pass: String, val sec: String)

    private fun extractConfig(res: WifiManager.LocalOnlyHotspotReservation): Cfg =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            extractSoftApConfig(res)
        } else {
            extractLegacyConfig(res)
        }

    @RequiresApi(Build.VERSION_CODES.R)
    private fun extractSoftApConfig(res: WifiManager.LocalOnlyHotspotReservation): Cfg {
        val c: SoftApConfiguration = res.softApConfiguration
        val ssid = (if (Build.VERSION.SDK_INT >= 33) ssidFromWifiSsid(c) else null)
            ?: @Suppress("DEPRECATION") c.ssid.orEmpty().removeSurrounding("\"")
        val sec = when (c.securityType) {
            SoftApConfiguration.SECURITY_TYPE_WPA2_PSK -> "wpa2"
            SoftApConfiguration.SECURITY_TYPE_WPA3_SAE_TRANSITION -> "wpa3t"
            SoftApConfiguration.SECURITY_TYPE_WPA3_SAE -> "wpa3"
            SoftApConfiguration.SECURITY_TYPE_OPEN -> "open"
            else -> "wpa2"
        }
        return Cfg(ssid = ssid, pass = c.passphrase.orEmpty(), sec = sec)
    }

    /** Never `WifiSsid.toString()` (hex for non-ASCII) — decode the raw UTF-8 bytes (spec §3.2 [v2]). */
    @RequiresApi(33)
    private fun ssidFromWifiSsid(c: SoftApConfiguration): String? =
        c.wifiSsid?.bytes?.decodeToString()?.takeIf { it.isNotEmpty() }

    @Suppress("DEPRECATION")
    private fun extractLegacyConfig(res: WifiManager.LocalOnlyHotspotReservation): Cfg {
        val wc = res.wifiConfiguration
        return Cfg(
            ssid = wc?.SSID.orEmpty().removeSurrounding("\""),
            pass = wc?.preSharedKey.orEmpty().removeSurrounding("\""),
            sec = "wpa2",
        )
    }

    companion object {
        const val SESSION_GRACE_MS = 15_000L
        const val DIRECT_IDLE_MS = 5L * 60L * 1000L
        private const val LOHS_START_TIMEOUT_MS = 15_000L
        private const val HTTP_START_TIMEOUT_MS = 6_000L
        private const val ENDPOINT_POLL_MS = 5_000L
        /** Matches the BLE announce window (`BlePeerCoordinator.ANNOUNCE_WAIT_MS`): an iPhone may join late. */
        private const val ENDPOINT_REFINE_MS = 180_000L
        private const val ENDPOINT_REFINE_MAX_STEP_MS = 2_000L
        private const val ENDPOINT_DUMP_FIRST_MS = 5_000L

        fun mapFailure(reason: Int): String = when (reason) {
            WifiManager.LocalOnlyHotspotCallback.ERROR_INCOMPATIBLE_MODE ->
                AppI18n.current()[Str.HOTSPOT_ERR_INCOMPATIBLE]
            WifiManager.LocalOnlyHotspotCallback.ERROR_TETHERING_DISALLOWED -> AppI18n.current()[Str.HOTSPOT_ERR_POLICY]
            WifiManager.LocalOnlyHotspotCallback.ERROR_NO_CHANNEL,
            WifiManager.LocalOnlyHotspotCallback.ERROR_GENERIC,
            -> AppI18n.current()[Str.HOTSPOT_ERR_WIFI_OFF]
            else -> AppI18n.current().format(Str.HOTSPOT_ERR_CODE_FMT, reason)
        }
    }
}
