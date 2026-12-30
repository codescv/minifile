package com.minifile.explorer.bridge

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.activity.result.ActivityResult
import androidx.core.content.ContextCompat
import com.getcapacitor.JSObject
import com.getcapacitor.Plugin
import com.getcapacitor.PluginCall
import com.getcapacitor.PluginMethod
import com.getcapacitor.annotation.ActivityCallback
import com.getcapacitor.annotation.CapacitorPlugin
import com.minifile.explorer.MainActivity
import com.minifile.explorer.MiniFileApplication
import com.minifile.explorer.core.peer.HostDecision
import com.minifile.explorer.core.peer.HotspotLinkCodec
import com.minifile.explorer.core.peer.PeerInfo
import com.minifile.explorer.core.peer.PeerTransferException
import com.minifile.explorer.core.qr.QrPayload
import com.minifile.explorer.core.qr.QrPayloads
import com.minifile.explorer.core.vfs.VfsPath
import com.minifile.explorer.data.NearbyPermissions
import com.minifile.explorer.data.SystemWifiJoin
import com.minifile.explorer.di.AppContainer
import com.minifile.explorer.service.FtpServerHolder
import com.minifile.explorer.service.FtpServerService
import com.minifile.explorer.service.HotspotInfo
import com.minifile.explorer.service.HotspotPurpose
import com.minifile.explorer.service.HotspotState
import com.minifile.explorer.service.HttpServerHolder
import com.minifile.explorer.service.PeerOfferApprovals
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

/**
 * Plugin 3: `MiniFileTransfer` — Nearby Devices (BLE/L2CAP/NSD/UDP/subnet), unified HTTP & FTP
 * server, Hotspot Direct LOHS (native QR matrices + pull-only password reveal, NEVER emitted on
 * snapshots or events), QR scanner modal, and incoming consent dialog bridge.
 */
@CapacitorPlugin(name = "MiniFileTransfer")
class MiniFileTransferPlugin : Plugin() {

    private val pluginScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private val container: AppContainer
        get() = (context.applicationContext as MiniFileApplication).container

    @Volatile
    private var peerBrowseActive = false

    @Volatile
    private var hotspotFilesOnlyQr = false

    @Volatile
    private var pendingPickSendPeer: PeerInfo? = null

    override fun load() {
        super.load()
        val c = container

        pluginScope.launch {
            combine(c.mergedPeers, c.peerDiscoveryHolder.isScanning) { peers, scanning ->
                peers to scanning
            }.collectLatest { (peers, scanning) ->
                val arr = JSONArray().apply { peers.forEach { put(BridgeJson.peerInfo(it)) } }
                val payload = JSONObject().apply {
                    put("peers", arr)
                    put("isScanning", scanning)
                }
                notifyListeners("peersChanged", BridgeJson.toJSObject(payload))
            }
        }

        pluginScope.launch {
            combine(HttpServerHolder.state, FtpServerHolder.state) { http, ftp ->
                http to ftp
            }.collectLatest { (http, ftp) ->
                val serverObj = JSONObject().apply {
                    put("server", BridgeJson.serverState(http, ftp, activeInterfaceBadge()))
                }
                notifyListeners("serverStateChanged", BridgeJson.toJSObject(serverObj))

                val logObj = JSONObject().apply {
                    put("rows", BridgeJson.activityLogRows(http, ftp))
                }
                notifyListeners("activityLogUpdated", BridgeJson.toJSObject(logObj))
            }
        }

        pluginScope.launch {
            combine(c.localOnlyHotspotManager.state, c.mergedPeers) { hs, peers ->
                hs to peers
            }.collectLatest { (hs, peers) ->
                val hsObj = JSONObject().apply {
                    put("hotspot", buildHotspotStateJson(hs, peers))
                }
                notifyListeners("hotspotStateChanged", BridgeJson.toJSObject(hsObj))
            }
        }

        pluginScope.launch {
            combine(
                c.blePeerCoordinator.pendingIncoming,
                PeerOfferApprovals.instance.pendingRequest,
            ) { bleReq, lanReq ->
                bleReq ?: lanReq
            }.collectLatest { req ->
                val payload = JSONObject().apply {
                    put("consent", req?.let { BridgeJson.incomingConsent(it) } ?: JSONObject.NULL)
                }
                notifyListeners("pendingConsentChanged", BridgeJson.toJSObject(payload))
            }
        }

        pluginScope.launch {
            c.blePeerCoordinator.linkUi.collectLatest { ui ->
                val qrPayload = ui?.hotspot?.let { buildWifiQrPayload(it) }
                val payload = JSONObject().apply {
                    put("linkUi", ui?.let { BridgeJson.bleLinkUi(it, qrPayload) } ?: JSONObject.NULL)
                }
                notifyListeners("bleLinkUiChanged", BridgeJson.toJSObject(payload))
            }
        }

        pluginScope.launch {
            c.hotspotJoinOrchestrator.joinState.collectLatest { st ->
                val payload = JSONObject().apply {
                    put("joinState", st?.let { BridgeJson.hotspotJoinState(it) } ?: JSONObject.NULL)
                }
                notifyListeners("joinStateChanged", BridgeJson.toJSObject(payload))
            }
        }

        pluginScope.launch {
            c.blePeerCoordinator.availability.collectLatest { avail ->
                val banner = NearbyPermissions.nearbyHint(context)
                val payload = JSONObject().apply {
                    put("availability", BridgeJson.bleAvailabilityWire(avail))
                    if (!banner.isNullOrBlank()) put("banner", banner)
                }
                notifyListeners("bleAvailabilityChanged", BridgeJson.toJSObject(payload))
            }
        }

        pluginScope.launch {
            c.deepLinkTransferEvents.collect { ev ->
                val payload = JSONObject().apply {
                    put("qrHandled", ev.qrHandled)
                    if (!ev.message.isNullOrBlank()) put("message", ev.message)
                }
                notifyListeners("deepLinkTransferTab", BridgeJson.toJSObject(payload))
            }
        }
    }

    override fun handleOnDestroy() {
        if (peerBrowseActive) {
            peerBrowseActive = false
            container.peerDiscoveryHolder.releaseBrowser()
            container.blePeerCoordinator.release()
            runCatching { container.nsdAdvertiser.stopBrowse() }
        }
        pluginScope.cancel()
        super.handleOnDestroy()
    }

    @PluginMethod
    fun setPeerBrowsingActive(call: PluginCall) {
        val active = call.getBoolean("active") ?: false
        pluginScope.launch {
            if (active && !peerBrowseActive) {
                peerBrowseActive = true
                container.peerDiscoveryHolder.acquireBrowser()
                container.blePeerCoordinator.acquire()
                runCatching { container.nsdAdvertiser.startBrowse() }
            } else if (!active && peerBrowseActive) {
                peerBrowseActive = false
                container.peerDiscoveryHolder.releaseBrowser()
                container.blePeerCoordinator.release()
                runCatching { container.nsdAdvertiser.stopBrowse() }
            }
            call.resolve()
        }
    }

    @PluginMethod
    fun getTransferSnapshot(call: PluginCall) {
        pluginScope.launch {
            val c = container
            val peers = c.mergedPeers.value
            val http = HttpServerHolder.state.value
            val ftp = FtpServerHolder.state.value
            val hs = c.localOnlyHotspotManager.state.value
            val consent = c.blePeerCoordinator.pendingIncoming.value ?: PeerOfferApprovals.instance.pendingRequest.value
            val linkUi = c.blePeerCoordinator.linkUi.value
            val joinSt = c.hotspotJoinOrchestrator.joinState.value
            val bleAvail = c.blePeerCoordinator.refreshAvailability()
            val banner = NearbyPermissions.nearbyHint(context)

            val ret = JSONObject().apply {
                put("discoverable", c.settingsRepository.settings.value.peerDiscoverable)
                put("bleAvailability", BridgeJson.bleAvailabilityWire(bleAvail))
                if (!banner.isNullOrBlank()) put("bleBanner", banner)
                put("peers", JSONArray().apply { peers.forEach { put(BridgeJson.peerInfo(it)) } })
                put("isScanning", c.peerDiscoveryHolder.isScanning.value)
                put("server", BridgeJson.serverState(http, ftp, activeInterfaceBadge()))
                put("hotspot", buildHotspotStateJson(hs, peers))
                put("activityLog", BridgeJson.activityLogRows(http, ftp))
                put("pendingConsent", consent?.let { BridgeJson.incomingConsent(it) } ?: JSONObject.NULL)
                put(
                    "bleLinkUi",
                    linkUi?.let { BridgeJson.bleLinkUi(it, it.hotspot?.let(::buildWifiQrPayload)) } ?: JSONObject.NULL,
                )
                put("joinState", joinSt?.let { BridgeJson.hotspotJoinState(it) } ?: JSONObject.NULL)
            }
            call.resolve(BridgeJson.toJSObject(ret))
        }
    }

    @PluginMethod
    fun setDiscoverable(call: PluginCall) {
        val enabled = call.getBoolean("enabled") ?: true
        pluginScope.launch {
            val c = container
            c.settingsRepository.setPeerDiscoverable(enabled)
            c.blePeerCoordinator.onDiscoverableChanged()
            val http = HttpServerHolder.state.value
            if (http.isRunning) {
                c.peerDiscoveryHolder.setReceiverRole(enabled)
                if (enabled) {
                    runCatching { c.nsdAdvertiser.register(http.boundPort) }
                } else {
                    runCatching { c.nsdAdvertiser.unregister() }
                }
            }
            if (!enabled) PeerOfferApprovals.instance.declinePending()
            call.resolve()
        }
    }

    @PluginMethod
    fun scanSubnet(call: PluginCall) {
        pluginScope.launch {
            container.peerDiscoveryHolder.scanSubnet()
            call.resolve()
        }
    }

    @PluginMethod
    fun probeHotspotGateway(call: PluginCall) {
        pluginScope.launch {
            container.peerDiscoveryHolder.onAppResumed()
            call.resolve()
        }
    }

    @PluginMethod
    fun addPeerByAddress(call: PluginCall) {
        val raw = call.getString("rawAddress")?.trim().orEmpty()
        if (raw.isEmpty()) {
            call.reject("Enter a host or IP address", "INVALID_ARGUMENT")
            return
        }
        pluginScope.launch {
            try {
                val peer = container.peerDiscoveryHolder.probeAddress(raw)
                call.resolve(
                    BridgeJson.toJSObject(
                        JSONObject().apply { put("peer", BridgeJson.peerInfo(peer)) },
                    ),
                )
            } catch (e: PeerTransferException) {
                call.reject(e.userMessage, "NETWORK_ERROR", e)
            } catch (e: Exception) {
                call.reject(e.message ?: "Could not reach peer", "NETWORK_ERROR", e)
            }
        }
    }

    @PluginMethod
    fun forgetPeer(call: PluginCall) {
        // Android peers expire naturally from PeerDiscoveryEngine; acknowledge cleanly.
        call.resolve()
    }

    @PluginMethod
    fun setFileSharingEnabled(call: PluginCall) {
        val enabled = call.getBoolean("enabled") ?: false
        if (!enabled) {
            pluginScope.launch {
                FtpServerService.stopBoth(context)
                call.resolve()
            }
            return
        }

        fun startSharingNow() {
            pluginScope.launch {
                container.localOnlyHotspotManager.onUserStartedHttp()
                container.blePeerCoordinator.onUserStartedHttp()
                FtpServerService.startBoth(context)
                call.resolve()
            }
        }

        // P1-15: Request POST_NOTIFICATIONS on Android 13+ before starting the foreground server service
        val needsNotifPerm = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) !=
                PackageManager.PERMISSION_GRANTED
        val act = activity as? MainActivity
        if (needsNotifPerm && act != null) {
            act.requestRuntimePermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS)) {
                startSharingNow()
            }
        } else {
            startSharingNow()
        }
    }

    @PluginMethod
    fun clearActivityLog(call: PluginCall) {
        HttpServerHolder.clearLog()
        FtpServerHolder.clearLog()
        call.resolve()
    }

    @PluginMethod
    fun sendPathsToPeer(call: PluginCall) {
        val peerId = call.getString("peerId")?.trim().orEmpty()
        val rawPaths = call.getArray("paths")
        val applyExport = call.getBoolean("applyMediaExportOptions") ?: false
        val scratchDirRaw = call.getString("scratchDir")?.trim()?.takeIf { it.isNotEmpty() }
        if (peerId.isEmpty() || rawPaths == null || rawPaths.length() == 0) {
            call.reject("Missing peerId or paths", "INVALID_ARGUMENT")
            return
        }
        pluginScope.launch {
            try {
                val peer = findPeerById(peerId)
                    ?: run {
                        call.reject("Peer not found: $peerId", "NOT_FOUND")
                        return@launch
                    }
                val parsedPaths = ArrayList<VfsPath>(rawPaths.length())
                val appDataDir = runCatching { context.dataDir }.getOrNull()
                val filesDir = runCatching { context.filesDir }.getOrNull()
                val cacheDir = runCatching { context.cacheDir }.getOrNull()
                for (i in 0 until rawPaths.length()) {
                    val raw = rawPaths.optString(i).trim()
                    if (raw.isEmpty()) continue
                    val parsed = runCatching { VfsPath.parse(raw) }.getOrNull()
                        ?: run {
                            call.reject("Invalid path: $raw", "INVALID_ARGUMENT")
                            return@launch
                        }
                    // P1-23: Enforce canonical private-directory & ancestor jail on every outbound path
                    if (parsed is VfsPath.Local &&
                        MiniFileFileAccessGuard.isBlockedPrivateLocalFile(
                            target = File(parsed.normalized),
                            appDataDir = appDataDir,
                            filesDir = filesDir,
                            cacheDir = cacheDir,
                            allowExportScratch = true,
                            blockPrivateAncestors = true,
                        )
                    ) {
                        call.reject("Access denied", "PATH_TRAVERSAL")
                        return@launch
                    }
                    parsedPaths.add(parsed)
                }
                if (parsedPaths.isEmpty()) {
                    call.reject("No valid paths provided", "INVALID_ARGUMENT")
                    return@launch
                }

                // P1-23: Strictly confine caller-supplied scratchDir cleanup to canonical <cacheDir>/export_scratch
                val validatedScratchDir: File? = scratchDirRaw?.let { raw ->
                    val candidate = runCatching {
                        val parsed = VfsPath.parse(raw)
                        if (parsed is VfsPath.Local) File(parsed.normalized) else null
                    }.getOrNull() ?: File(raw)
                    if (MiniFileFileAccessGuard.isAllowedScratchCleanupDir(candidate, cacheDir)) {
                        candidate
                    } else {
                        null
                    }
                }

                val finalPaths = if (applyExport) {
                    val s = container.settingsRepository.settings.value
                    container.imageEditorEngine.prepareForExport(
                        paths = parsedPaths,
                        format = s.galleryExportFormat,
                        removeLocation = s.galleryRemoveLocationOnExport,
                    ).first
                } else {
                    parsedPaths
                }
                val opId = container.peerSendOrchestrator.sendToPeer(context, peer, finalPaths)
                if (validatedScratchDir != null && opId == null) {
                    runCatching { validatedScratchDir.deleteRecursively() }
                }
                if (opId == null) {
                    call.reject("Transfer could not be started", "READ_ONLY")
                } else {
                    if (validatedScratchDir != null) {
                        pluginScope.launch {
                            container.operationRegistry.completions.collect { ev ->
                                if (ev.id == opId) {
                                    runCatching { validatedScratchDir.deleteRecursively() }
                                    throw kotlinx.coroutines.CancellationException("scratch cleaned")
                                }
                            }
                        }
                    }
                    call.resolve(JSObject().apply { put("operationId", opId) })
                }
            } catch (e: Exception) {
                call.reject(e.message ?: "Failed to send files", "INTERNAL_ERROR", e)
            }
        }
    }

    @PluginMethod
    fun pickAndSendToPeer(call: PluginCall) {
        val peerId = call.getString("peerId")?.trim().orEmpty()
        val source = call.getString("source") ?: "FILES"
        val peer = findPeerById(peerId)
        if (peer == null) {
            call.reject("Peer not found", "NOT_FOUND")
            return
        }
        pendingPickSendPeer = peer
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
            if (source.equals("PHOTOS", ignoreCase = true)) {
                type = "*/*"
                putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("image/*", "video/*"))
            } else {
                type = "*/*"
            }
        }
        runCatching { startActivityForResult(call, intent, "onPickAndSendResult") }
            .onFailure {
                pendingPickSendPeer = null
                call.reject(it.message ?: "Picker unavailable", "UNAVAILABLE", it as? Exception)
            }
    }

    @ActivityCallback
    private fun onPickAndSendResult(call: PluginCall?, result: ActivityResult?) {
        val peer = pendingPickSendPeer
        pendingPickSendPeer = null
        if (call == null) return
        if (peer == null || result?.resultCode != Activity.RESULT_OK) {
            if (peer != null) {
                container.hotspotJoinOrchestrator.releaseJoinedHotspotForPeer(peer, immediate = true)
            }
            call.resolve(JSObject().apply { put("started", false) })
            return
        }
        val uris = extractUrisFromPickerIntent(result.data)
        if (uris.isEmpty()) {
            container.hotspotJoinOrchestrator.releaseJoinedHotspotForPeer(peer, immediate = true)
            call.resolve(JSObject().apply { put("started", false) })
            return
        }
        pluginScope.launch {
            val opId = container.peerSendOrchestrator.sendUrisToPeer(context, peer, uris)
            call.resolve(JSObject().apply { put("started", opId != null) })
        }
    }

    @PluginMethod
    fun cancelActiveTransfer(call: PluginCall) {
        val direction = call.getString("direction")?.uppercase() ?: "SEND"
        pluginScope.launch {
            val targetKind = if (direction == "RECEIVE") {
                com.minifile.explorer.core.model.OperationKind.RECEIVE
            } else {
                com.minifile.explorer.core.model.OperationKind.SEND
            }
            for (op in container.operationRegistry.active.value) {
                if (op.kind == targetKind) {
                    container.operationRegistry.cancel(op.id)
                }
            }
            call.resolve()
        }
    }

    @PluginMethod
    fun respondToConsent(call: PluginCall) {
        val rawId = call.getString("requestId")?.toLongOrNull()
        val accept = call.getBoolean("accept") ?: false
        if (rawId == null) {
            call.reject("Invalid requestId", "INVALID_ARGUMENT")
            return
        }
        pluginScope.launch {
            PeerOfferApprovals.instance.respond(rawId, accept)
            container.blePeerCoordinator.respondToIncoming(rawId, accept)
            call.resolve()
        }
    }

    @PluginMethod
    fun cancelBleLink(call: PluginCall) {
        pluginScope.launch {
            container.blePeerCoordinator.cancelLink()
            call.resolve()
        }
    }

    @PluginMethod
    fun dismissBleLinkUi(call: PluginCall) {
        pluginScope.launch {
            container.blePeerCoordinator.dismissLinkUi()
            call.resolve()
        }
    }

    @PluginMethod
    fun startHotspotDirect(call: PluginCall) {
        val filesOnlyQr = call.getBoolean("filesOnlyQr") ?: false
        hotspotFilesOnlyQr = filesOnlyQr

        fun startNow() {
            pluginScope.launch {
                try {
                    val info = container.localOnlyHotspotManager.start(
                        purpose = HotspotPurpose.DIRECT,
                        token = if (filesOnlyQr) HotspotLinkCodec.generateToken() else null,
                    )
                    val hsJson = buildHotspotStateJson(HotspotState.Active(info), container.mergedPeers.value)
                    call.resolve(BridgeJson.toJSObject(JSONObject().apply { put("state", hsJson) }))
                } catch (e: Exception) {
                    call.reject(e.message ?: "Could not start hotspot", "UNAVAILABLE", e)
                }
            }
        }

        // P1-15: Request hotspot permission before starting LOHS on fresh installs
        val act = activity as? MainActivity
        if (!NearbyPermissions.hasHotspotPermissions(context) && act != null) {
            act.requestRuntimePermissions(NearbyPermissions.hotspotPermissions()) {
                if (NearbyPermissions.hasHotspotPermissions(context)) {
                    startNow()
                } else {
                    call.reject("Nearby Wi-Fi permission is required to start Hotspot Direct", "PERMISSION_DENIED")
                }
            }
        } else {
            startNow()
        }
    }

    @PluginMethod
    fun stopHotspotDirect(call: PluginCall) {
        pluginScope.launch {
            container.localOnlyHotspotManager.stop()
            call.resolve()
        }
    }

    @PluginMethod
    fun setHotspotDirectPresented(call: PluginCall) {
        val presented = call.getBoolean("presented") ?: false
        if (presented) {
            container.localOnlyHotspotManager.touch()
        }
        call.resolve()
    }

    @PluginMethod
    fun saveIosHotspotCredentials(call: PluginCall) {
        call.reject("iOS Personal Hotspot credentials are iOS-only", "UNIMPLEMENTED")
    }

    @PluginMethod
    fun clearIosHotspotPassword(call: PluginCall) {
        call.reject("iOS Personal Hotspot credentials are iOS-only", "UNIMPLEMENTED")
    }

    @PluginMethod
    fun copyHotspotPassword(call: PluginCall) {
        val source = call.getString("source")?.uppercase() ?: "HOST"
        val password = resolveHotspotPassword(source)
        if (password.isNullOrEmpty()) {
            call.reject("No hotspot password available", "NOT_FOUND")
            return
        }
        bridge.executeOnMainThread {
            SystemWifiJoin.copyPassword(context, password)
            call.resolve()
        }
    }

    @PluginMethod
    fun revealHotspotPassword(call: PluginCall) {
        val source = call.getString("source")?.uppercase() ?: "HOST"
        val password = resolveHotspotPassword(source)
        call.resolve(JSObject().apply { put("password", password ?: JSObject.NULL) })
    }

    @PluginMethod
    fun scanQrCode(call: PluginCall) {
        val title = call.getString("title")
        val intent = MiniFileQrScannerActivity.createIntent(context, title)
        runCatching { startActivityForResult(call, intent, "onQrScanResult") }
            .onFailure { call.reject(it.message ?: "QR scanner unavailable", "UNAVAILABLE", it as? Exception) }
    }

    @ActivityCallback
    private fun onQrScanResult(call: PluginCall?, result: ActivityResult?) {
        if (call == null) return
        val data = result?.data
        val status = data?.getStringExtra(MiniFileQrScannerActivity.EXTRA_STATUS)
            ?: MiniFileQrScannerActivity.STATUS_CANCELLED
        val rawText = data?.getStringExtra(MiniFileQrScannerActivity.EXTRA_RAW_TEXT)
        call.resolve(
            JSObject().apply {
                put("status", status)
                if (rawText != null) put("rawText", rawText)
            },
        )
    }

    @PluginMethod
    fun handleQrPayload(call: PluginCall) {
        val rawText = call.getString("rawText")?.trim().orEmpty()
        if (rawText.isEmpty()) {
            call.reject("Empty QR payload", "INVALID_ARGUMENT")
            return
        }
        pluginScope.launch {
            val kind = container.hotspotJoinOrchestrator.joinFromQr(rawText)
            if (kind == "INVALID") {
                call.reject("Not a Files or Wi-Fi QR code", "INVALID_ARGUMENT")
            } else {
                call.resolve(
                    JSObject().apply {
                        put("kind", kind)
                    },
                )
            }
        }
    }

    @PluginMethod
    fun cancelJoinHotspot(call: PluginCall) {
        pluginScope.launch {
            container.hotspotJoinOrchestrator.cancelJoin()
            call.resolve()
        }
    }

    @PluginMethod
    fun dismissJoinHotspot(call: PluginCall) {
        pluginScope.launch {
            container.hotspotJoinOrchestrator.dismissJoinDialog()
            call.resolve()
        }
    }

    @PluginMethod
    fun openSystemWifiSettings(call: PluginCall) {
        val fallbackCreds = container.hotspotJoinOrchestrator.activeJoinCredentials()
        bridge.executeOnMainThread {
            if (fallbackCreds != null) {
                SystemWifiJoin.launch(context, fallbackCreds.ssid, fallbackCreds.password, fallbackCreds.sec)
            } else {
                val intent = Intent(Settings.ACTION_WIFI_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                runCatching { context.startActivity(intent) }
            }
            call.resolve()
        }
    }

    @PluginMethod
    fun openLocationSettings(call: PluginCall) {
        bridge.executeOnMainThread {
            val intent = NearbyPermissions.locationSettingsIntent().addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            runCatching { context.startActivity(intent) }
            call.resolve()
        }
    }

    @PluginMethod
    fun requestNearbyPermissions(call: PluginCall) {
        val perms = NearbyPermissions.allNearbyPermissions()
        val act = activity as? MainActivity
        if (act == null || perms.isEmpty()) {
            val avail = container.blePeerCoordinator.refreshAvailability()
            call.resolve(JSObject().apply { put("bleAvailability", BridgeJson.bleAvailabilityWire(avail)) })
            return
        }
        act.requestRuntimePermissions(perms) {
            container.blePeerCoordinator.restartRadios()
            val avail = container.blePeerCoordinator.refreshAvailability()
            call.resolve(JSObject().apply { put("bleAvailability", BridgeJson.bleAvailabilityWire(avail)) })
        }
    }

    // --- Helpers ---

    private fun findPeerById(peerId: String): PeerInfo? {
        container.mergedPeers.value.firstOrNull { it.id == peerId }?.let { return it }
        val joined = (container.hotspotJoinOrchestrator.joinState.value as? com.minifile.explorer.service.JoinUiState.Found)?.peer
        return joined?.takeIf { it.id == peerId }
    }

    private fun resolveHotspotPassword(source: String): String? = when (source) {
        "JOIN" -> container.hotspotJoinOrchestrator.activeJoinPassword()
        else -> container.localOnlyHotspotManager.activeInfo?.pass?.takeIf { it.isNotEmpty() }
    }

    private fun buildWifiQrPayload(info: HotspotInfo): String =
        QrPayloads.buildCameraWifi(info.ssid, info.pass, info.sec)

    private fun buildFilesQrPayload(info: HotspotInfo): String? {
        if (info.hostIp.isEmpty() || info.httpPort <= 0) return null
        val settings = container.settingsRepository.settings.value
        return QrPayloads.buildHotspotUri(
            QrPayload.Hotspot(
                ssid = info.ssid,
                password = info.pass,
                sec = info.sec,
                ip = info.hostIp,
                port = info.httpPort,
                id = settings.peerDeviceId,
                name = settings.peerDeviceName,
                tok = info.token,
            ),
        )
    }

    private fun buildHotspotStateJson(hs: HotspotState, peers: List<PeerInfo>): JSONObject {
        val active = (hs as? HotspotState.Active)?.info
        val joinedPeers = if (active != null && active.hostIp.isNotEmpty()) {
            peers.filter { p -> !p.needsLink && HostDecision.inSubnet(p.host, active.hostIp, active.prefixLength) }
        } else {
            emptyList()
        }
        return BridgeJson.hotspotState(
            state = hs,
            joinedPeers = joinedPeers,
            wifiQrPayload = active?.let(::buildWifiQrPayload),
            filesQrPayload = active?.let(::buildFilesQrPayload),
            filesOnlyQr = hotspotFilesOnlyQr,
        )
    }

    private fun activeInterfaceBadge(): String {
        val hs = container.localOnlyHotspotManager.activeInfo
        if (hs != null) return "Hotspot"
        val ips = container.lanAddressResolver.currentIpv4List()
        return if (ips.isNotEmpty()) "Wi-Fi" else "Offline"
    }

    private fun extractUrisFromPickerIntent(intent: Intent?): List<Uri> {
        if (intent == null) return emptyList()
        val out = ArrayList<Uri>()
        intent.data?.let(out::add)
        val clip = intent.clipData
        if (clip != null) {
            for (i in 0 until clip.itemCount) {
                clip.getItemAt(i)?.uri?.let { if (it !in out) out.add(it) }
            }
        }
        return out
    }
}
