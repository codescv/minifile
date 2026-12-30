package com.minifile.explorer.core.http

import com.minifile.explorer.core.model.JsonValue
import com.minifile.explorer.core.model.MiniJson
import com.minifile.explorer.core.peer.PeerHttpClient
import com.minifile.explorer.core.peer.PeerHttpResponse
import com.minifile.explorer.core.vfs.LocalFileSystem
import com.minifile.explorer.core.vfs.VfsPath
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch

/** Transfer ▸ Discoverable / Require Approval gates on `POST /api/peer/begin` (iOS `TransferView` parity). */
class HttpPeerReceivePolicyTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private var server: HttpFileServerEngine? = null
    private val client = PeerHttpClient(connectTimeoutMs = 3_000, soTimeoutMs = 5_000)
    private val tok = "0123456789abcdef0123456789abcdef"

    @After
    fun tearDown() {
        client.close()
        server?.stop()
        server = null
    }

    private fun start(
        gate: HotspotSessionGate = HotspotSessionGate(),
        allowed: () -> Boolean = { true },
        approver: ((PeerBeginOffer) -> Boolean)? = null,
        clock: () -> Long = System::currentTimeMillis,
    ): HttpFileServerEngine {
        val srv = HttpFileServerEngine(
            config = HttpConfig(
                port = 0,
                bindAddress = "127.0.0.1",
                root = VfsPath.Local(tempFolder.newFolder().canonicalPath),
            ),
            fs = LocalFileSystem(),
            hotspotGate = gate,
            peerReceiveAllowed = allowed,
            peerBeginApprover = approver,
            clock = clock,
        )
        srv.start()
        server = srv
        return srv
    }

    private fun begin(srv: HttpFileServerEngine, extra: String = ""): PeerHttpResponse =
        client.postEmpty("http://127.0.0.1:${srv.boundPort}/api/peer/begin?files=2&bytes=7&device=Phone$extra")

    private fun code(resp: PeerHttpResponse): String? =
        (MiniJson.parse(resp.bodyText) as JsonValue.Obj).str("code")

    @Test
    fun notDiscoverable_rejectsBegin_andTogglingBackAccepts() {
        val discoverable = AtomicBoolean(false)
        val srv = start(allowed = { discoverable.get() })
        val rejected = begin(srv)
        assertEquals(403, rejected.status)
        assertEquals("not_discoverable", code(rejected))

        discoverable.set(true)
        assertEquals(200, begin(srv).status)
    }

    @Test
    fun approver_receivesOffer_andDeclineRejects() {
        val seen = AtomicReference<PeerBeginOffer?>(null)
        val accept = AtomicBoolean(false)
        val srv = start(approver = { offer -> seen.set(offer); accept.get() })
        val declined = begin(srv)
        assertEquals(403, declined.status)
        assertEquals("declined", code(declined))
        assertEquals(PeerBeginOffer("127.0.0.1", "Phone", 2, 7L), seen.get())

        accept.set(true)
        assertEquals(200, begin(srv).status)
    }

    @Test
    fun tokenGatedSession_bypassesDiscoverableAndApproval() {
        val gate = HotspotSessionGate()
        gate.armSessionToken(tok)
        val asked = AtomicBoolean(false)
        val srv = start(gate = gate, allowed = { false }, approver = { asked.set(true); false })
        assertEquals(200, begin(srv, "&tok=$tok").status)
        assertTrue(!asked.get())
    }

    @Test
    fun blePreApprovedToken_skipsSecondApproval_isSingleUse_andNeverLocksPlainLan() {
        val gate = HotspotSessionGate()
        gate.armPreApprovedBeginToken(tok)
        val asked = AtomicBoolean(false)
        val srv = start(gate = gate, allowed = { true }, approver = { asked.set(true); false })

        // Concurrent plain-LAN transfer while BLE pre-approval is armed is NEVER 403-token-locked
        // (goes through normal Require Approval) and does NOT consume the BLE pre-approval token.
        val lanFirst = begin(srv)
        assertEquals(403, lanFirst.status)
        assertEquals("declined", code(lanFirst))
        assertTrue(asked.get())
        assertTrue(gate.isPreApprovedArmed)

        // BLE-accepted sender's LAN begin matches once without prompting a second time and consumes the token.
        asked.set(false)
        val ok = begin(srv, "&tok=$tok")
        assertEquals(200, ok.status)
        assertTrue("BLE pre-approved token must not prompt a second approval dialog", !asked.get())
        assertTrue(!gate.isPreApprovedArmed)

        // Replaying the same cleartext token on shared Wi-Fi while the session is active is NOT auto-approved.
        val replay = begin(srv, "&tok=$tok")
        assertEquals(403, replay.status)
        assertEquals("declined", code(replay))
        assertTrue(asked.get())

        val session = (MiniJson.parse(ok.bodyText) as JsonValue.Obj).str("session")!!
        assertEquals(200, client.postEmpty("http://127.0.0.1:${srv.boundPort}/api/peer/end?session=$session&ok=1").status)
    }

    @Test
    fun tokenGatedSession_cancelAndIdleSweep_clearOnlyMatchingSessionToken() {
        val gate = HotspotSessionGate()
        val tok2 = "fedcba9876543210fedcba9876543210"
        gate.armSessionToken(tok)
        val srv = start(gate = gate, allowed = { true }, approver = { false })

        val ok = begin(srv, "&tok=$tok")
        assertEquals(200, ok.status)
        val session = (MiniJson.parse(ok.bodyText) as JsonValue.Obj).str("session")!!
        assertTrue(srv.cancelSession(session))
        assertTrue(!gate.isSessionArmed)

        // Re-arming with tok2 while an older tok session expires must not wipe tok2.
        gate.armSessionToken(tok)
        val s1 = (MiniJson.parse(begin(srv, "&tok=$tok").bodyText) as JsonValue.Obj).str("session")!!
        gate.armSessionToken(tok2)
        srv.sweepExpiredPeerSessions(System.currentTimeMillis() + 600_000L)
        assertTrue(gate.isSessionArmed)
        assertEquals(HotspotSessionGate.BeginGate.MATCHED, gate.checkBeginToken(tok2))

        // Idle sweep of a session whose token is still the active one clears it.
        val s2 = (MiniJson.parse(begin(srv, "&tok=$tok2").bodyText) as JsonValue.Obj).str("session")!!
        assertTrue(s1 != s2)
        srv.sweepExpiredPeerSessions(System.currentTimeMillis() + 600_000L)
        assertTrue(!gate.isSessionArmed)
    }

    @Test
    fun tokenGatedSession_lookupIdleExpiry_clearsSessionTokenAndEmitsSessionEnd() {
        val now = AtomicLong(1_000_000L)
        val gate = HotspotSessionGate(nowMs = { now.get() })
        gate.armSessionToken(tok)
        val srv = start(gate = gate, allowed = { true }, approver = { false }, clock = { now.get() })

        val events = CopyOnWriteArrayList<HttpEvent>()
        val collectScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val job = collectScope.launch(start = CoroutineStart.UNDISPATCHED) { srv.events.collect { events.add(it) } }
        try {
            val ok = begin(srv, "&tok=$tok")
            assertEquals(200, ok.status)
            val session = (MiniJson.parse(ok.bodyText) as JsonValue.Obj).str("session")!!
            assertTrue(gate.isSessionArmed)

            // Advance past PEER_SESSION_IDLE_TIMEOUT_MS (60 s) without triggering the reaper, then send mkdir.
            now.addAndGet(90_000L)
            val expired = client.postEmpty("http://127.0.0.1:${srv.boundPort}/api/peer/mkdir?session=$session&path=sub")
            assertEquals(408, expired.status)
            assertTrue("Idle expiry in lookupActiveSessionOrThrow must clear sessionToken", !gate.isSessionArmed)

            val deadline = System.currentTimeMillis() + 1_000L
            while (events.none { it is HttpEvent.PeerSessionEnd && it.sessionId == session } && System.currentTimeMillis() < deadline) {
                Thread.sleep(10)
            }
            assertTrue(events.any { it is HttpEvent.PeerSessionStart && it.sessionId == session && it.tokenGated })
            assertTrue(events.any { it is HttpEvent.PeerSessionEnd && it.sessionId == session && !it.ok })
        } finally {
            job.cancel()
            collectScope.cancel()
        }
    }
}
