package com.minifile.explorer.service

import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.ResolvedLanguage
import com.minifile.explorer.core.i18n.Str
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * Source-level regression guards for the Android → iPhone `lohs-s` hand-off ("stuck on Sending to iPhone after the
 * iPhone joined the hotspot with the Camera"). These paths need real Bluetooth / LocalOnlyHotspot, so the wiring is
 * asserted on the sources; the pure-JVM pieces are covered by `ReannounceRetryTest`, `PeerHttpClientWriteStallTest`,
 * `HotspotSessionGateTest` and `HttpPeerHotspotTest`.
 */
class HotspotHandoffWiringTest {

    private val repoRoot: File by lazy {
        var root: File? = File(System.getProperty("user.dir") ?: ".").canonicalFile
        while (root != null && !(File(root, "pnpm-workspace.yaml").isFile && File(root, "packages/host-android/android/app").isDirectory)) {
            root = root.parentFile
        }
        checkNotNull(root) { "Could not locate repository root" }
    }

    private fun src(rel: String) = File(repoRoot, "packages/host-android/android/app/src/main/java/com/minifile/explorer/$rel").readText()
    private fun uiSrc(rel: String) = File(repoRoot, "packages/ui/src/$rel").readText()

    private fun lohsS(): String = src("service/BlePeerCoordinator.kt")
        .substringAfter("suspend fun runLohsS(): LinkResult {")
        .substringBefore("when (plan.mode) {")

    @Test
    fun lohsS_subscribesToAnnounceBeforeSendingCredentials_andChecksWrites() {
        val body = lohsS()
        val subscribe = body.indexOf("startAnnounceWaiter(")
        val creds = body.indexOf("c.writeMessage(hotspotMessage(info, tok))")
        assertTrue("announce subscription must exist", subscribe >= 0)
        assertTrue("hotspot credentials must be sent", creds >= 0)
        assertTrue("subscribe before the credentials leave the phone", subscribe < creds)
        assertTrue(body.contains("val credsSent = c.writeMessage(HotspotLinkMessage.Link(LinkMode.LOHS_S)) &&"))
        assertTrue(body.contains("announced.cancel()"))
        assertTrue(body.contains("awaitHotspotHostIp(HOST_IP_WAIT_MS)"))
        assertTrue(body.contains("reannounces = reannouncesFrom(target2.id)"))
        val ble = src("service/BlePeerCoordinator.kt")
        assertTrue(ble.contains("scope.async(start = CoroutineStart.UNDISPATCHED)"))
        // Hotspot IP discovered after the credentials were sent ⇒ the `hotspot` message is re-sent.
        assertTrue(ble.contains("c.writeMessage(hotspotMessage(refined, tok))"))
    }

    @Test
    fun lohsS_copy_isAccurateAndEnglishOnly() {
        val body = lohsS()
        assertFalse("Accept already happened on the iPhone", body.contains("tap Accept"))
        assertTrue(body.contains("Str.BLE_QR_SCAN_IPHONE"))
        assertEquals(
            "Scan this QR with the iPhone Camera to join, then return to Files on the iPhone",
            AppI18n.stringsFor(ResolvedLanguage.EN)[Str.BLE_QR_SCAN_IPHONE],
        )
    }

    @Test
    fun linkDialogCancel_abortsTheHttpPhaseOfTheSend() {
        val ble = src("service/BlePeerCoordinator.kt")
        val cancel = ble.substringAfter("fun cancelLink() {").substringBefore("fun dismissLinkUi()")
        assertTrue(cancel.contains("activeSendAbort.getAndSet(null)?.let { abort -> runCatching { abort() } }"))

        val orchestrator = src("service/PeerSendOrchestrator.kt")
        val send = orchestrator.substringAfter("private suspend fun sendOverNegotiatedLink(").substringBefore("private fun resolveUriSendItems(")
        assertTrue(send.contains("setLinkSendAbort(onLinkCancel)"))
        assertTrue(send.contains("setLinkSendAbort(null)"))
        assertTrue(send.contains("ReannounceRetry.run("))
        assertTrue(send.contains("abortActive = { client.cancelActive() }"))
        assertTrue(send.contains("val uiSink = linkProgressSink(sink)"))
        assertTrue(orchestrator.contains("runPeerSend(peer, sendItems, client, sink, bleFallback) { operationRegistry.cancel(opId) }"))

        val container = src("di/AppContainer.kt")
        assertTrue(container.contains("setLinkSendAbort = { blePeerCoordinator.setActiveSendAbort(it) }"))
        assertTrue(container.contains("linkProgressSink = { blePeerCoordinator.linkProgressSink(it) }"))
    }

    @Test
    fun activeOperationsSheet_neverCoversTheLinkDialog() {
        val app = uiSrc("app/App.tsx")
        assertTrue(app.contains("<BleLinkDialog linkUi={transferSnapshot?.bleLinkUi ?? null} />"))
        assertTrue(app.contains("open={modals.activeOperationsOpen && !transferSnapshot?.bleLinkUi}"))
    }
}
