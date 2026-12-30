package com.minifile.explorer.service

import com.minifile.explorer.core.http.HotspotSessionGate
import com.minifile.explorer.core.http.HttpEvent
import com.minifile.explorer.core.http.PeerBeginOffer
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

/**
 * Behavioral JVM tests for BLE ephemeral HTTP ownership, guarded/deferred teardown, user promotion,
 * `isStarting` races, overlapping BLE receives, and Hotspot Direct / BLE `lohs-s` handoff
 * (parity with MiniFile iOS v1.2.5).
 */
class EphemeralHttpOwnershipTest {

    private lateinit var scope: CoroutineScope
    private lateinit var httpState: MutableStateFlow<HttpServerState>
    private lateinit var startCalls: AtomicInteger
    private lateinit var stopCalls: AtomicInteger

    @Before
    fun setUp() {
        scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        httpState = MutableStateFlow(HttpServerState())
        startCalls = AtomicInteger(0)
        stopCalls = AtomicInteger(0)
        HttpServerHolder.markStopped()
        HttpServerHolder.hotspotGate.reset()
        PeerOfferApprovals.instance.declinePending()
    }

    @After
    fun tearDown() {
        scope.cancel()
        HttpServerHolder.markStopped()
        HttpServerHolder.hotspotGate.reset()
        PeerOfferApprovals.instance.declinePending()
    }

    private fun fakeStartHttp(port: Int = 8080, autoBind: Boolean = true): () -> Unit = {
        startCalls.incrementAndGet()
        httpState.value = httpState.value.copy(isStarting = true, isRunning = false, lastError = null)
        if (autoBind) {
            httpState.value = httpState.value.copy(isStarting = false, isRunning = true, boundPort = port)
        }
    }

    private fun fakeStopHttp(): () -> Unit = {
        stopCalls.incrementAndGet()
        httpState.value = httpState.value.copy(isStarting = false, isRunning = false, activeClients = 0)
    }

    private fun createBleController(
        isBusy: () -> Boolean = { false },
        startHttp: () -> Unit = fakeStartHttp(),
        stopHttp: () -> Unit = fakeStopHttp(),
        graceMs: Long = 50L,
        busyPollMs: Long = 15L,
        startTimeoutMs: Long = 1_000L,
    ) = BleEphemeralHttpController(
        scope = scope,
        httpStateFlow = httpState,
        startHttp = startHttp,
        stopHttp = stopHttp,
        isBusy = isBusy,
        graceMs = graceMs,
        busyPollMs = busyPollMs,
        startTimeoutMs = startTimeoutMs,
    )

    private suspend fun awaitStopCount(expected: Int, timeoutMs: Long = 2_000L) {
        withTimeout(timeoutMs) {
            while (stopCalls.get() < expected) {
                delay(10)
            }
        }
    }

    @Test
    fun bleGraceTimer_stopsEphemeralHttpWhenIdle() = runBlocking {
        val ble = createBleController()
        val port = ble.ensureHttpForReceive()
        assertEquals(8080, port)
        assertTrue(ble.ephemeralHttpOwned)
        assertEquals(1, startCalls.get())

        ble.scheduleStop()
        awaitStopCount(1)
        assertFalse(ble.ephemeralHttpOwned)
        assertFalse(httpState.value.isRunning)
    }

    @Test
    fun bleTeardown_deferredWhileHttpClientActive_thenStopsWhenClientDisconnects() = runBlocking {
        val ble = createBleController(isBusy = { httpState.value.activeClients > 0 })
        ble.ensureHttpForReceive()
        httpState.value = httpState.value.copy(activeClients = 1)

        ble.scheduleStop(delayMs = 40L)
        delay(120L)
        assertEquals("active HTTP client must prevent ephemeral teardown", 0, stopCalls.get())
        assertTrue(ble.ephemeralHttpOwned)
        assertTrue(httpState.value.isRunning)

        httpState.value = httpState.value.copy(activeClients = 0)
        awaitStopCount(1)
        assertFalse(ble.ephemeralHttpOwned)
    }

    @Test
    fun bleTeardown_deferredWhilePeerReceiveSessionActive_evenAcrossClearLog_thenStopsAfterEnd() = runBlocking {
        val ble = createBleController(isBusy = { HttpServerHolder.hasActivePeerSessions })
        ble.ensureHttpForReceive()

        HttpServerHolder.onEvent(
            HttpEvent.PeerSessionStart("lan-sess-1", "192.168.1.20", "iPhone", totalFiles = 2, totalBytes = 4096L),
        )
        assertTrue(HttpServerHolder.hasActivePeerSessions)
        // Clearing Activity log must NOT wipe active peer session tracking.
        HttpServerHolder.clearLog()
        assertTrue(HttpServerHolder.hasActivePeerSessions)

        ble.scheduleStop(delayMs = 40L)
        delay(120L)
        assertEquals("active peer receive session must defer teardown", 0, stopCalls.get())
        assertTrue(ble.ephemeralHttpOwned)

        HttpServerHolder.onEvent(
            HttpEvent.PeerSessionEnd("lan-sess-1", "192.168.1.20", "iPhone", files = 2, bytes = 4096L, durationMs = 500L, ok = true),
        )
        assertFalse(HttpServerHolder.hasActivePeerSessions)
        awaitStopCount(1)
        assertFalse(ble.ephemeralHttpOwned)
    }

    @Test
    fun bleTeardown_deferredWhilePendingLanApprovalActive_thenStopsAfterDecision() = runBlocking {
        val approvals = PeerOfferApprovals(timeoutMs = 5_000L)
        val ble = createBleController(isBusy = { approvals.hasPending })
        ble.ensureHttpForReceive()

        val pool = Executors.newSingleThreadExecutor()
        try {
            val future = pool.submit<Boolean> {
                approvals.requestApproval(
                    PeerBeginOffer("192.168.1.30", "Pixel", files = 1, bytes = 128L),
                    confirmRequired = true,
                )
            }
            val pending = withTimeout(2_000) { approvals.pendingRequest.first { it != null } }!!
            assertTrue(approvals.hasPending)

            ble.scheduleStop(delayMs = 40L)
            delay(120L)
            assertEquals("pending LAN approval dialog must defer teardown", 0, stopCalls.get())
            assertTrue(ble.ephemeralHttpOwned)

            approvals.respond(pending.requestId, accept = false)
            assertFalse(future.get(2, TimeUnit.SECONDS))
            assertFalse(approvals.hasPending)

            awaitStopCount(1)
            assertFalse(ble.ephemeralHttpOwned)
        } finally {
            pool.shutdownNow()
        }
    }

    @Test
    fun bleTeardown_deferredWhileHotspotGateTokensArmed_thenStopsAfterClearOrExpiry() = runBlocking {
        val now = AtomicLong(1_000_000L)
        val gate = HotspotSessionGate(nowMs = { now.get() })
        val tok = "0123456789abcdef0123456789abcdef"
        val ble = createBleController(isBusy = { gate.hasAnyArmedToken || gate.isHosting || gate.isOpenAnnounce })
        ble.ensureHttpForReceive()

        // 1) Armed BLE pre-approval token blocks teardown.
        gate.armPreApprovedBeginToken(tok)
        ble.scheduleStop(delayMs = 40L)
        delay(120L)
        assertEquals("armed pre-approval token must block teardown", 0, stopCalls.get())

        // 2) Swapping to a locking hotspot sessionToken still blocks until TTL expiry.
        gate.clearPreApprovedBeginTokenIfMatches(tok)
        gate.armSessionToken(tok)
        delay(80L)
        assertEquals("armed sessionToken must block teardown", 0, stopCalls.get())

        // 3) Advancing past TOKEN_TTL_MS auto-expires the token and allows teardown.
        now.addAndGet(HotspotSessionGate.TOKEN_TTL_MS)
        awaitStopCount(1)
        assertFalse(ble.ephemeralHttpOwned)
    }

    @Test
    fun bleTeardown_deferredWhileHotspotActiveOrStarting_orBleSessionActive() = runBlocking {
        val hotspotState = MutableStateFlow<HotspotState>(HotspotState.Starting)
        val bleSessionActive = AtomicBoolean(true)
        val ble = createBleController(
            isBusy = {
                bleSessionActive.get() ||
                    hotspotState.value is HotspotState.Starting ||
                    hotspotState.value is HotspotState.Active
            },
        )
        ble.ensureHttpForReceive()

        ble.scheduleStop(delayMs = 40L)
        delay(100L)
        assertEquals("active BLE session + starting hotspot must defer teardown", 0, stopCalls.get())

        bleSessionActive.set(false)
        hotspotState.value = HotspotState.Active(
            HotspotInfo("AndroidShare_1", "pw123456", "wpa2", "192.168.43.1", 24, "ap0", 8080, null, 0L, HotspotPurpose.DIRECT),
        )
        delay(100L)
        assertEquals("active hotspot must defer teardown", 0, stopCalls.get())

        hotspotState.value = HotspotState.Idle
        awaitStopCount(1)
        assertFalse(ble.ephemeralHttpOwned)
    }

    @Test
    fun immediateStopRequest_defersWhenBusy_andStopsImmediatelyWhenIdle() = runBlocking {
        val lanTransferBusy = AtomicBoolean(true)
        val ble = createBleController(isBusy = { lanTransferBusy.get() })
        ble.ensureHttpForReceive()

        // Cancel / !stillActive while an unrelated plain-LAN transfer is active must NOT kill HTTP mid-stream.
        ble.requestStopNowOrDefer()
        delay(100L)
        assertEquals(0, stopCalls.get())
        assertTrue(ble.ephemeralHttpOwned)
        assertTrue(ble.hasPendingStopJob)

        // Once the plain-LAN transfer finishes, the deferred stop cleans up HTTP.
        lanTransferBusy.set(false)
        awaitStopCount(1)
        assertFalse(ble.ephemeralHttpOwned)

        // Next ephemeral receive cancelled while idle stops immediately (synchronously).
        ble.ensureHttpForReceive()
        assertTrue(ble.ephemeralHttpOwned)
        ble.requestStopNowOrDefer()
        assertEquals(2, stopCalls.get())
        assertFalse(ble.ephemeralHttpOwned)
    }

    @Test
    fun onUserStartedHttp_promotesBleEphemeralHttp_soGraceTimerNeverStopsServer() = runBlocking {
        val ble = createBleController()
        ble.ensureHttpForReceive()
        assertTrue(ble.ephemeralHttpOwned)

        // Case 1: User starts HTTP while grace timer is already ticking.
        ble.scheduleStop(delayMs = 60L)
        assertTrue(ble.hasPendingStopJob)
        delay(20L)
        ble.onUserStartedHttp()
        assertFalse(ble.ephemeralHttpOwned)
        assertFalse(ble.hasPendingStopJob)

        delay(120L)
        assertEquals("promoted HTTP server must not be stopped by BLE grace timer", 0, stopCalls.get())
        assertTrue(httpState.value.isRunning)

        // Case 2: Subsequent finishIncoming calls scheduleStop -> must remain a no-op.
        ble.scheduleStop(delayMs = 30L)
        delay(80L)
        assertEquals(0, stopCalls.get())
        assertTrue(httpState.value.isRunning)
    }

    @Test
    fun ensureHttpForReceive_whenServerIsStarting_doesNotClaimOwnershipOrDoubleStart() = runBlocking {
        // Simulate user having just toggled HTTP ON (isStarting = true, isRunning = false).
        httpState.value = HttpServerState(isStarting = true, isRunning = false)
        val ble = createBleController()

        val deferredPort = async { ble.ensureHttpForReceive() }
        delay(30L)
        assertEquals("must not double-start when server is already starting", 0, startCalls.get())
        assertFalse("must not claim ephemeral ownership of a server already starting", ble.ephemeralHttpOwned)

        httpState.value = httpState.value.copy(isStarting = false, isRunning = true, boundPort = 8085)
        assertEquals(8085, deferredPort.await())
        assertFalse(ble.ephemeralHttpOwned)

        // Finishing the BLE receive must not stop the user-started server.
        ble.scheduleStop(delayMs = 30L)
        delay(80L)
        assertEquals(0, stopCalls.get())
    }

    @Test
    fun overlappingSecondBleReceive_cancelsFirstTimer_andPreservesOwnershipWithoutLeak() = runBlocking {
        val ble = createBleController(graceMs = 80L)

        // 1st BLE receive starts HTTP ephemerally and finishes -> arms 80 ms grace timer.
        assertEquals(8080, ble.ensureHttpForReceive())
        assertTrue(ble.ephemeralHttpOwned)
        ble.scheduleStop(delayMs = 80L)
        assertTrue(ble.hasPendingStopJob)

        // 30 ms later (within grace window), 2nd BLE receive arrives while HTTP is already running.
        delay(30L)
        assertEquals(8080, ble.ensureHttpForReceive())
        assertEquals("reuses running HTTP without restarting", 1, startCalls.get())
        assertFalse("1st receive's stop timer must be cancelled", ble.hasPendingStopJob)
        assertTrue("ephemeralHttpOwned must be preserved so 2nd receive does not leak HTTP", ble.ephemeralHttpOwned)

        // Wait past 1st receive's original 80 ms deadline: HTTP must stay alive during 2nd receive!
        delay(100L)
        assertEquals("1st receive's timer must not kill 2nd receive", 0, stopCalls.get())
        assertTrue(httpState.value.isRunning)

        // 2nd BLE receive finishes -> schedules fresh grace timer -> stops HTTP cleanly (no leak!).
        ble.scheduleStop(delayMs = 50L)
        awaitStopCount(1)
        assertFalse(ble.ephemeralHttpOwned)
        assertFalse(httpState.value.isRunning)
    }

    @Test
    fun hotspotDirect_takesOverBleEphemeralHttp_cancelsBleTimer_andCleansUpOnHotspotStop() = runBlocking {
        val ble = createBleController(graceMs = 60L)
        val hotspotOwner = HotspotHttpOwner(
            httpStateFlow = httpState,
            startHttp = fakeStartHttp(),
            stopHttp = fakeStopHttp(),
            startTimeoutMs = 1_000L,
        )
        hotspotOwner.setExternalHandoff(
            claim = { ble.onHotspotOwnedHttp() },
            releaseOnRollback = { ble.reclaimFromHotspotRollback() },
        )

        // BLE starts HTTP, finishes, and arms its 60 ms grace timer.
        assertEquals(8080, ble.ensureHttpForReceive())
        ble.scheduleStop(delayMs = 60L)
        assertTrue(ble.ephemeralHttpOwned)
        assertTrue(ble.hasPendingStopJob)

        // Hotspot Direct (or follow-up BLE lohs-s) starts 20 ms later and reuses the running HTTP server.
        delay(20L)
        assertEquals(8080, hotspotOwner.ensureHttpRunning())
        hotspotOwner.onReservationActive()
        assertEquals(1, startCalls.get())
        assertFalse("BLE ownership must hand off to hotspot", ble.ephemeralHttpOwned)
        assertFalse("BLE grace timer must be cancelled on handoff", ble.hasPendingStopJob)
        assertTrue("hotspot must take over ephemeral ownership for cleanup", hotspotOwner.httpStartedForHotspot)

        // Wait well past BLE's original grace deadline: Hotspot Direct QR HTTP stays live!
        delay(120L)
        assertEquals(0, stopCalls.get())
        assertTrue(httpState.value.isRunning)

        // When Hotspot Direct stops, it cleans up the adopted HTTP server cleanly.
        assertTrue(hotspotOwner.consumeStopHttpOnTeardown())
        fakeStopHttp().invoke()
        assertEquals(1, stopCalls.get())
        assertFalse(hotspotOwner.httpStartedForHotspot)
    }

    @Test
    fun hotspotDirect_userPromotionAfterTakeover_preventsHotspotTeardownFromStoppingHttp() = runBlocking {
        val ble = createBleController(graceMs = 60L)
        val hotspotOwner = HotspotHttpOwner(
            httpStateFlow = httpState,
            startHttp = fakeStartHttp(),
            stopHttp = fakeStopHttp(),
            startTimeoutMs = 1_000L,
        )
        hotspotOwner.setExternalHandoff(
            claim = { ble.onHotspotOwnedHttp() },
            releaseOnRollback = { ble.reclaimFromHotspotRollback() },
        )

        ble.ensureHttpForReceive()
        ble.scheduleStop(delayMs = 60L)
        assertEquals(8080, hotspotOwner.ensureHttpRunning())
        hotspotOwner.onReservationActive()
        assertTrue(hotspotOwner.httpStartedForHotspot)

        // User explicitly starts HTTP File Sharing (MainViewModel.onUserStartedHttp notifies both).
        hotspotOwner.onUserStartedHttp()
        ble.onUserStartedHttp()

        assertFalse(hotspotOwner.httpStartedForHotspot)
        assertFalse(ble.ephemeralHttpOwned)
        assertFalse("hotspot teardown must not stop user-promoted HTTP", hotspotOwner.consumeStopHttpOnTeardown())
        delay(100L)
        assertEquals(0, stopCalls.get())
    }

    @Test
    fun hotspotEnsureHttpRunning_whenUserServerIsStarting_doesNotClaimOwnershipOrDoubleStart() = runBlocking {
        // User just started HTTP (isStarting = true, isRunning = false).
        httpState.value = HttpServerState(isStarting = true, isRunning = false)
        val hotspotOwner = HotspotHttpOwner(
            httpStateFlow = httpState,
            startHttp = fakeStartHttp(),
            stopHttp = fakeStopHttp(),
            startTimeoutMs = 1_000L,
        )

        val deferredPort = async { hotspotOwner.ensureHttpRunning() }
        delay(30L)
        assertEquals("must not double-start when user HTTP is starting", 0, startCalls.get())
        assertFalse("must not claim httpStartedForHotspot when HTTP was already starting", hotspotOwner.httpStartedForHotspot)

        httpState.value = httpState.value.copy(isStarting = false, isRunning = true, boundPort = 8089)
        assertEquals(8089, deferredPort.await())
        assertFalse(hotspotOwner.httpStartedForHotspot)
        assertFalse(hotspotOwner.consumeStopHttpOnTeardown())
    }

    @Test
    fun hotspotRollbackAfterAdoptingBleHttp_returnsOwnershipToBle_defersWhenBusy_andRespectsUserPromotion() = runBlocking {
        val busy = AtomicBoolean(true)
        val ble = createBleController(isBusy = { busy.get() }, graceMs = 60L)
        val hotspotOwner = HotspotHttpOwner(
            httpStateFlow = httpState,
            startHttp = fakeStartHttp(),
            stopHttp = fakeStopHttp(),
            startTimeoutMs = 1_000L,
        )
        hotspotOwner.setExternalHandoff(
            claim = { ble.onHotspotOwnedHttp() },
            releaseOnRollback = { ble.reclaimFromHotspotRollback() },
        )

        // 1) Busy rollback: hotspot adopts BLE HTTP, then startReservation fails while a LAN transfer is active.
        ble.ensureHttpForReceive()
        assertEquals(8080, hotspotOwner.ensureHttpRunning())
        assertTrue(hotspotOwner.httpStartedForHotspot)
        assertFalse(ble.ephemeralHttpOwned)

        hotspotOwner.rollbackHttpIfNeeded()
        assertFalse(hotspotOwner.httpStartedForHotspot)
        assertTrue("BLE must reclaim ownership on hotspot rollback", ble.ephemeralHttpOwned)
        delay(80L)
        assertEquals("busy plain-LAN transfer must not be killed by hotspot rollback", 0, stopCalls.get())

        busy.set(false)
        awaitStopCount(1)
        assertFalse(ble.ephemeralHttpOwned)

        // 2) User promoted concurrently before rollback: rollback must NOT reclaim or stop HTTP.
        ble.ensureHttpForReceive()
        assertEquals(8080, hotspotOwner.ensureHttpRunning())
        hotspotOwner.onUserStartedHttp()
        ble.onUserStartedHttp()
        hotspotOwner.rollbackHttpIfNeeded()
        delay(80L)
        assertEquals(1, stopCalls.get())
        assertFalse(ble.ephemeralHttpOwned)
        assertTrue(httpState.value.isRunning)

        // 3) Startup failure returns null cleanly without leaving ownership behind.
        httpState.value = HttpServerState(isRunning = false, isStarting = false)
        val failingOwner = HotspotHttpOwner(
            httpStateFlow = httpState,
            startHttp = {
                httpState.value = HttpServerState(isStarting = true)
                httpState.value = HttpServerState(isStarting = false, isRunning = false, lastError = "Port busy")
            },
            stopHttp = fakeStopHttp(),
            startTimeoutMs = 500L,
        )
        assertNull(failingOwner.ensureHttpRunning())
        assertFalse(failingOwner.httpStartedForHotspot)
    }

    @Test
    fun externalHttpStop_clearsStaleBleOwnership() = runBlocking {
        val ble = createBleController(graceMs = 60L)
        ble.ensureHttpForReceive()
        ble.scheduleStop(delayMs = 60L)
        assertTrue(ble.ephemeralHttpOwned)
        assertTrue(ble.hasPendingStopJob)

        // User stops HTTP externally via notification/switch.
        httpState.value = HttpServerState(isRunning = false, isStarting = false)
        ble.onHttpStoppedExternally()
        assertFalse(ble.ephemeralHttpOwned)
        assertFalse(ble.hasPendingStopJob)

        // Later user starts HTTP: BLE has no stale ownership or pending timer.
        httpState.value = HttpServerState(isRunning = true, boundPort = 8080)
        delay(100L)
        assertEquals(0, stopCalls.get())
    }
}
