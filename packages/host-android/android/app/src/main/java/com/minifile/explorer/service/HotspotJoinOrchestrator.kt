package com.minifile.explorer.service

import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.core.peer.HostDecision
import com.minifile.explorer.core.peer.PeerInfo
import com.minifile.explorer.core.peer.PeerSource
import com.minifile.explorer.core.peer.PeerTransferException
import com.minifile.explorer.core.qr.QrPayload
import com.minifile.explorer.core.qr.QrPayloads
import com.minifile.explorer.data.SettingsRepository
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/** Credentials of a scanned `WIFI:` / `minifile://hotspot` QR, kept natively for system Wi-Fi fallback & pull-only password reveal. */
data class WifiJoinFallback(val ssid: String, val password: String, val sec: String) {
    override fun toString(): String = "WifiJoinFallback(ssid=$ssid, password=***, sec=$sec)"
}

sealed interface JoinUiState {
    data class Joining(val ssid: String, val hasPassword: Boolean = false) : JoinUiState
    data class FindingHost(val label: String, val hasPassword: Boolean = false) : JoinUiState
    data class Found(val peer: PeerInfo, val ssid: String? = null, val hasPassword: Boolean = false) : JoinUiState
    data class Failed(val message: String, val wifiFallback: WifiJoinFallback? = null) : JoinUiState
}

/**
 * Native Scheme B "Scan QR to Join" hotspot join & lifecycle orchestrator extracted from legacy `MainViewModel.kt`.
 */
class HotspotJoinOrchestrator(
    private val scope: CoroutineScope,
    private val settingsRepository: SettingsRepository,
    private val hotspotJoinController: HotspotJoinController,
    private val peersProvider: () -> List<PeerInfo>,
    private val probePeer: suspend (host: String, port: Int, source: PeerSource, timeoutMs: Int) -> PeerInfo?,
    private val upsertPeer: (PeerInfo) -> Unit = {},
    private val scanPeersSubnetAction: () -> Unit = {},
) {
    private val _joinState = MutableStateFlow<JoinUiState?>(null)
    val joinState: StateFlow<JoinUiState?> = _joinState.asStateFlow()

    @Volatile
    private var activeFallbackCreds: WifiJoinFallback? = null
    private var joinJob: Job? = null

    val isJoinedToPeerHotspot: Boolean
        get() = hotspotJoinController.isJoined

    /** Returns the active join Wi-Fi password ONLY for explicit native clipboard copy / pull-only reveal. */
    fun activeJoinPassword(): String? = activeFallbackCreds?.password?.takeIf { it.isNotEmpty() }

    /** Returns active Wi-Fi fallback credentials for SystemWifiJoin without exposing them on events. */
    fun activeJoinCredentials(): WifiJoinFallback? = activeFallbackCreds

    fun joinFromQr(raw: String): String {
        joinJob?.cancel()
        joinJob = null
        activeFallbackCreds = null
        runCatching { hotspotJoinController.release() }

        val payload = QrPayloads.parse(raw.trim())
        if (payload == null) {
            _joinState.value = JoinUiState.Failed(AppI18n.current()[Str.NOT_FILES_OR_WIFI_QR])
            return "INVALID"
        }

        val kind = when (payload) {
            is QrPayload.Wifi -> "WIFI"
            is QrPayload.Hotspot -> "HOTSPOT"
            is QrPayload.Peer -> "PEER"
            is QrPayload.Http -> "URL"
        }

        joinJob = scope.launch {
            var joinedHere = false
            var completed = false
            var wifiCreds: WifiJoinFallback? = null
            var wifiJoined = false
            try {
                val peer: PeerInfo = when (payload) {
                    is QrPayload.Wifi -> {
                        wifiCreds = WifiJoinFallback(payload.ssid, payload.password, payload.sec)
                        activeFallbackCreds = wifiCreds
                        val hasPw = payload.password.isNotEmpty()
                        _joinState.value = JoinUiState.Joining(payload.ssid, hasPassword = hasPw)
                        joinedHere = true
                        val joined = hotspotJoinController.join(
                            ssid = payload.ssid,
                            pass = payload.password,
                            sec = payload.sec,
                        )
                        wifiJoined = true
                        _joinState.value = JoinUiState.FindingHost(payload.ssid, hasPassword = hasPw)
                        findHotspotHost(joined.gateway, joined.ownIp, joined.prefixLength)
                            ?: throw JoinException(AppI18n.current().format(Str.JOINED_NO_DEVICE, payload.ssid))
                    }
                    is QrPayload.Hotspot -> {
                        wifiCreds = WifiJoinFallback(payload.ssid, payload.password, payload.sec)
                        activeFallbackCreds = wifiCreds
                        val hasPw = payload.password.isNotEmpty()
                        _joinState.value = JoinUiState.Joining(payload.ssid, hasPassword = hasPw)
                        joinedHere = true
                        val joined = hotspotJoinController.join(
                            ssid = payload.ssid,
                            pass = payload.password,
                            sec = payload.sec,
                            expectedHostIp = payload.ip,
                        )
                        wifiJoined = true
                        _joinState.value = JoinUiState.FindingHost(payload.ssid, hasPassword = hasPw)
                        val direct = probeRetrying(listOf(payload.ip), listOf(payload.port), attempts = 10)
                            ?: findHotspotHost(joined.gateway, joined.ownIp, joined.prefixLength)
                            ?: throw JoinException(
                                AppI18n.current().format(
                                    Str.JOINED_HOST_NO_ANSWER,
                                    payload.ssid,
                                    payload.name ?: AppI18n.current()[Str.THE_HOST],
                                ),
                            )
                        val withTok = direct.copy(linkToken = payload.tok, source = PeerSource.QR)
                        upsertPeer(withTok)
                        withTok
                    }
                    is QrPayload.Peer -> {
                        _joinState.value = JoinUiState.FindingHost(payload.ip, hasPassword = false)
                        probeRetrying(listOf(payload.ip), listOf(payload.port), attempts = 3)
                            ?: throw JoinException(AppI18n.current().format(Str.PEER_NOT_REACHABLE_WIFI, payload.ip, payload.port))
                    }
                    is QrPayload.Http -> {
                        _joinState.value = JoinUiState.FindingHost(payload.host, hasPassword = false)
                        probeRetrying(listOf(payload.host), listOf(payload.port), attempts = 3)
                            ?: throw JoinException(AppI18n.current().format(Str.NOT_A_FILES_DEVICE, payload.host, payload.port))
                    }
                }
                _joinState.value = JoinUiState.Found(
                    peer = peer,
                    ssid = wifiCreds?.ssid,
                    hasPassword = wifiCreds?.password?.isNotEmpty() == true,
                )
                completed = true
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                val msg = (e as? PeerTransferException)?.userMessage ?: e.message ?: AppI18n.current()[Str.COULD_NOT_CONNECT]
                _joinState.value = JoinUiState.Failed(msg, wifiFallback = wifiCreds?.takeIf { !wifiJoined })
            } finally {
                if (joinedHere && !completed) {
                    runCatching { hotspotJoinController.release() }
                }
            }
        }
        return kind
    }

    fun dismissJoinDialog() {
        _joinState.value = null
    }

    fun cancelJoin() {
        joinJob?.cancel()
        joinJob = null
        activeFallbackCreds = null
        _joinState.value = null
        runCatching { hotspotJoinController.release() }
    }

    fun releaseJoinedHotspotForPeer(peer: PeerInfo, immediate: Boolean = true) {
        releaseJoinedNetworkIfTarget(peer, immediate = immediate)
    }

    fun releaseJoinedNetworkIfTarget(peer: PeerInfo, immediate: Boolean) {
        val joined = hotspotJoinController.joined ?: return
        val anchor = joined.ownIp?.takeIf { it.isNotBlank() } ?: joined.gateway?.takeIf { it.isNotBlank() }
        val matches = anchor == null || HostDecision.inSubnet(peer.host, anchor, joined.prefixLength)
        if (!matches) return
        if (immediate) {
            runCatching { hotspotJoinController.release() }
        } else {
            runCatching { hotspotJoinController.releaseAfter(WifiSpecifierConnector.JOIN_GRACE_MS) }
        }
    }

    private suspend fun findHotspotHost(gateway: String?, ownIp: String?, prefixLength: Int): PeerInfo? {
        val ports = (listOf(settingsRepository.settings.value.httpPort) + (8080..8090)).distinct()
        val candidates = buildList {
            gateway?.takeIf { it.isNotBlank() }?.let(::add)
            ownIp?.let { HostDecision.parseIpv4(it) }?.let { b ->
                add("${b[0].toInt() and 0xFF}.${b[1].toInt() and 0xFF}.${b[2].toInt() and 0xFF}.1")
            }
        }.distinct().filter { it != ownIp }
        probeRetrying(candidates, ports, attempts = 3)?.let { return it }

        val anchor = ownIp?.takeIf { it.isNotBlank() } ?: gateway?.takeIf { it.isNotBlank() }
        if (anchor != null) {
            repeat(10) {
                peersProvider().firstOrNull { p ->
                    !p.needsLink && HostDecision.inSubnet(p.host, anchor, prefixLength)
                }?.let { return it }
                delay(500)
            }
            scanPeersSubnetAction()
            repeat(30) {
                peersProvider().firstOrNull { p ->
                    !p.needsLink && HostDecision.inSubnet(p.host, anchor, prefixLength)
                }?.let { return it }
                delay(500)
            }
        }
        return null
    }

    private suspend fun probeRetrying(hosts: List<String>, ports: List<Int>, attempts: Int): PeerInfo? {
        repeat(attempts) { attempt ->
            for (h in hosts) {
                for (p in ports) {
                    val res = runCatching {
                        probePeer(h, p, PeerSource.QR, if (ports.size > 1) 400 else 1_500)
                    }.getOrNull()
                    if (res != null) return res
                }
            }
            if (attempt < attempts - 1) delay(1_000)
        }
        return null
    }
}
