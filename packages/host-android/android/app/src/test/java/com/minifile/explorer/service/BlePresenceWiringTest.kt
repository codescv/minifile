package com.minifile.explorer.service

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * Source-level regression guards for Android-only BLE wiring that cannot run on the JVM: foreground-wide receiver
 * presence, live radio-state reactivity, and the Android ↔ Android "no QR" receiver dialog.
 */
class BlePresenceWiringTest {

    private val repoRoot: File by lazy {
        var root: File? = File(System.getProperty("user.dir") ?: ".").canonicalFile
        while (root != null && !(File(root, "settings.gradle.kts").isFile && File(root, "app").isDirectory)) {
            root = root.parentFile
        }
        checkNotNull(root) { "Could not locate repository root" }
    }

    private fun src(rel: String) = File(repoRoot, "app/src/main/java/com/minifile/explorer/$rel").readText()

    @Test
    fun lohsReceiver_showsQrOnlyForIphones() {
        val ble = src("service/BlePeerCoordinator.kt")
        val lohsR = ble.substringAfter("LinkMode.LOHS_R -> {\n                if (!canHostHotspot())")
            .substringBefore("LinkMode.LOHS_S ->")
        assertTrue(lohsR.contains("showQr = isIos,"))
        assertTrue(lohsR.contains("qrFallback = !isIos,"))
        assertFalse(lohsR.contains("showQr = true"))
        val dialog = src("ui/components/PeerConsentDialog.kt")
        assertTrue(dialog.contains("NearbyStatusCopy.SHOW_QR_INSTEAD"))
        assertTrue(dialog.contains("state.qrFallback"))
    }

    @Test
    fun presenceAndScanning_areSplitAndWiredToActivityLifecycle() {
        val ble = src("service/BlePeerCoordinator.kt")
        assertTrue(ble.contains("fun acquirePresence()"))
        assertTrue(ble.contains("fun releasePresence()"))
        assertTrue(ble.contains("fun acquire()"))
        assertTrue(ble.contains("fun release()"))
        assertTrue(ble.contains("BluetoothAdapter.ACTION_STATE_CHANGED"))
        assertTrue(ble.contains("LocationManager.MODE_CHANGED_ACTION"))
        assertTrue(ble.contains("ContextCompat.RECEIVER_NOT_EXPORTED"))
        assertTrue(ble.contains("HostDecision.capsFor(canHostHotspot())"))
        assertFalse(ble.contains("listOf(\"lohs\", \"join\")"))

        val activity = src("MainActivity.kt")
        val onStart = activity.substringAfter("override fun onStart()").substringBefore("override fun onStop()")
        assertTrue(onStart.contains("blePeerCoordinator.acquirePresence()"))
        val onStop = activity.substringAfter("override fun onStop()").substringBefore("override fun onResume()")
        assertTrue(onStop.contains("blePeerCoordinator.releasePresence()"))
        val onResume = activity.substringAfter("override fun onResume()").substringBefore("private fun handleLaunchIntent")
        assertTrue(onResume.contains("blePeerCoordinator.restartRadios()"))
    }

    @Test
    fun nearbyAccessRow_requiresHotspotPermissionAndRefreshesOnResume() {
        val sheet = src("ui/components/SendToDeviceSheet.kt")
        val row = sheet.substringAfter("fun NearbyAccessRow(").substringBefore("fun PeerDeviceRow(")
        assertTrue(row.contains("viewModel.bleAvailability.collectAsState()"))
        assertTrue(row.contains("Lifecycle.Event.ON_RESUME"))
        assertTrue(row.contains("NearbyPermissions.nearbyIssue(context)"))
        assertTrue(row.contains("NearbyPermissions.allNearbyPermissions()"))
        val perms = src("ui/util/NearbyPermissions.kt")
        assertTrue(perms.contains("hasAllBlePermissions(context) && hasHotspotPermissions(context)"))
    }

    @Test
    fun bleAccept_armsPreApprovedTokenBeforeAck_correlatesHttpEvents_andHardensCleanup() {
        val ble = src("service/BlePeerCoordinator.kt")
        val onHello = ble.substringAfter("private suspend fun onHello(").substringBefore("private suspend fun ensureHttpForReceive(")
        val armIdx = onHello.indexOf("HttpServerHolder.hotspotGate.armPreApprovedBeginToken(hello.tok)")
        val ackIdx = onHello.indexOf("notifyMessage(device, ack)")
        assertTrue("onHello must arm the single-use BLE pre-approved token after accept", armIdx >= 0)
        assertTrue("onHello must send ack", ackIdx >= 0)
        assertTrue("pre-approved token must be armed BEFORE sending ack so LAN short-circuit never prompts twice", armIdx < ackIdx)
        val lockArmIdx = onHello.lastIndexOf("synchronized(lock)", startIndex = armIdx)
        assertTrue("check-and-arm must run under lock", lockArmIdx in 0 until armIdx)
        assertTrue("onHello must re-verify incomingSession after notifyMessage(ack)", onHello.indexOf("if (incomingSession !== sess) return", startIndex = ackIdx) > ackIdx)

        val onHttp = ble.substringAfter("private fun onHttpPeerEvent(").substringBefore("private suspend fun finishIncoming(")
        assertTrue("onHttpPeerEvent must ignore plain-LAN starts while waiting for a tokened BLE session", onHttp.contains("if (!ev.tokenGated && sess.hello.tok.isNotBlank()) return"))
        assertTrue("onHttpPeerEvent must correlate PeerSessionEnd by httpSessionId", onHttp.contains("if (sess.httpSessionId != ev.sessionId) return"))

        val finish = ble.substringAfter("private suspend fun finishIncoming(").substringBefore("private fun endIncomingSession(")
        assertTrue(finish.contains("HttpServerHolder.hotspotGate.clearPreApprovedBeginTokenIfMatches(sess.hello.tok)"))

        val end = ble.substringAfter("private fun endIncomingSession(").substringBefore("private fun updateReceiverUi(")
        assertTrue(end.contains("expected: IncomingSession? = null"))
        assertTrue(end.contains("HttpServerHolder.hotspotGate.clearPreApprovedBeginTokenIfMatches("))

        val cancel = ble.substringAfter("fun cancelLink() {").substringBefore("fun dismissLinkUi()")
        val cancelEndIdx = cancel.indexOf("endIncomingSession(error = null, expected = sess)")
        val cancelNotifyIdx = cancel.indexOf("notifyMessage(sess.device, HotspotLinkMessage.Error(HotspotLinkMessage.ERR_CANCELLED))")
        assertTrue("cancelLink must end session and clear token before async BLE notify", cancelEndIdx in 0 until cancelNotifyIdx)

        val l2cap = ble.substringAfter("private suspend fun runL2capReceiver(").substringBefore("private suspend fun runL2capSender(")
        val onBeginIdx = l2cap.indexOf("override fun onBegin(")
        val l2capClearIdx = l2cap.indexOf("HttpServerHolder.hotspotGate.clearPreApprovedBeginTokenIfMatches(sess.hello.tok)")
        assertTrue("L2CAP receiver must clear HTTP pre-approved token only after MFL2 token validation in onBegin", onBeginIdx in 0 until l2capClearIdx)

        val hotspot = src("service/LocalOnlyHotspotManager.kt")
        val publish = hotspot.substringAfter("private suspend fun publishEndpoint(").substringBefore("private suspend fun ensureHttpRunning(")
        assertTrue("publishEndpoint must update only endpoint fields without re-arming or clearing tokens", publish.contains("applyGateEndpoint(updated)"))
        assertFalse(publish.contains("applyGate(updated)"))
    }

    @Test
    fun ephemeralHttpOwnership_isCoordinatorScoped_guardedAndWiredAcrossBleHotspotAndViewModel() {
        val vm = src("ui/MainViewModel.kt")
        val onUserStarted = vm.substringAfter("fun onUserStartedHttp() {").substringBefore("// --- Scheme B host:")
        assertTrue("MainViewModel.onUserStartedHttp must notify LocalOnlyHotspotManager", onUserStarted.contains("localOnlyHotspotManager?.onUserStartedHttp()"))
        assertTrue("MainViewModel.onUserStartedHttp must notify BlePeerCoordinator", onUserStarted.contains("blePeerCoordinator?.onUserStartedHttp()"))

        val ble = src("service/BlePeerCoordinator.kt")
        assertFalse("per-session httpStartedHere must be replaced by coordinator-level ownership", ble.contains("httpStartedHere"))
        assertTrue(ble.contains("private val ephemeralHttp = BleEphemeralHttpController("))
        assertTrue(ble.contains("fun onUserStartedHttp()"))
        assertTrue(ble.contains("fun onHotspotOwnedHttp(): Boolean"))
        assertTrue(ble.contains("fun cancelEphemeralHttpStop()"))
        assertTrue(ble.contains("hotspotManager.setEphemeralHttpHandoff("))
        assertTrue(ble.contains("ephemeralHttp.onHttpStoppedExternally()"))

        val busy = ble.substringAfter("private fun isHttpBusyForEphemeralStop(): Boolean {").substringBefore("private suspend fun onLink(")
        assertTrue(busy.contains("incomingSession != null"))
        assertTrue(busy.contains("receivingSession != null"))
        assertTrue(busy.contains("negotiationJob?.isActive == true"))
        assertTrue(busy.contains("HttpServerHolder.state.value.activeClients > 0"))
        assertTrue(busy.contains("HttpServerHolder.hasActivePeerSessions"))
        assertTrue(busy.contains("peerReceiveBridge?.hasActiveSessions == true"))
        assertTrue(busy.contains("PeerOfferApprovals.instance.hasPending"))
        assertTrue(busy.contains("gate.hasAnyArmedToken"))
        assertTrue(busy.contains("hotspotManager.isActiveOrStarting"))

        val finish = ble.substringAfter("private suspend fun finishIncoming(").substringBefore("private fun endIncomingSession(")
        assertTrue(finish.contains("ephemeralHttp.scheduleStop(LocalOnlyHotspotManager.SESSION_GRACE_MS)"))
        assertFalse(finish.contains("FtpServerService.stopHttp"))

        val end = ble.substringAfter("private fun endIncomingSession(").substringBefore("private fun updateReceiverUi(")
        assertTrue(end.contains("ephemeralHttp.requestStopNowOrDefer()"))
        assertFalse(end.contains("FtpServerService.stopHttp"))

        val onHello = ble.substringAfter("private suspend fun onHello(").substringBefore("private suspend fun ensureHttpForReceive(")
        assertTrue(onHello.contains("ephemeralHttp.requestStopNowOrDefer()"))
        assertFalse(onHello.contains("FtpServerService.stopHttp"))

        val hotspot = src("service/LocalOnlyHotspotManager.kt")
        assertTrue(hotspot.contains("private val httpOwner = HotspotHttpOwner("))
        assertTrue(hotspot.contains("val isActiveOrStarting: Boolean"))
        assertTrue(hotspot.contains("internal fun setEphemeralHttpHandoff("))
        assertTrue(hotspot.contains("httpOwner.onReservationActive()"))
        assertTrue(hotspot.contains("httpOwner.consumeStopHttpOnTeardown()"))

        val container = src("di/AppContainer.kt")
        assertTrue(container.contains("peerReceiveBridge = peerReceiveBridge"))

        val holder = src("service/HttpServerHolder.kt")
        assertTrue("Web UI /upload and downloads rely on event.peerSessionId == null", holder.contains("if (event.peerSessionId == null)"))
        assertTrue(holder.contains("val hasActivePeerSessions: Boolean"))
        val clearLog = holder.substringAfter("fun clearLog()").substringBefore("private fun logDiagEvent(")
        assertFalse("clearLog must not clear activePeerSessionIds", clearLog.contains("activePeerSessionIds"))
    }
}
