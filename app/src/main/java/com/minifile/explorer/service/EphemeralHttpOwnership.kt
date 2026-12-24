package com.minifile.explorer.service

import com.minifile.explorer.core.diag.Diag
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import java.io.IOException

/**
 * Coordinator-level lifecycle owner for an HTTP server auto-started ephemerally by an incoming BLE transfer.
 *
 * Parity with MiniFile iOS v1.2.5 (`Services.ephemeralHttpForHotspot` + `ephemeralHttpStopTask`):
 * - Uses coordinator-level [ephemeralHttpOwned] + a single cancellable [ephemeralHttpStopJob] instead of
 *   per-session booleans and uncancelled delay coroutines.
 * - Checks `isRunning || isStarting` before claiming ephemeral ownership so a user-started or hotspot-started
 *   server still binding is never claimed or double-started.
 * - Cancels any pending stop timer when a new BLE receive starts while preserving [ephemeralHttpOwned] if
 *   BLE already owned the running server (so overlapping BLE receives neither race nor leak HTTP forever).
 * - Promotion by the user ([onUserStartedHttp]) or handoff to a hotspot ([onHotspotOwnedHttp]) clears
 *   ownership and cancels the stop timer atomically.
 * - Guards both grace-delayed ([scheduleStop]) and immediate ([requestStopNowOrDefer]) teardown with [isBusy];
 *   when busy, re-defers cleanly until idle rather than stopping HTTP mid-transfer.
 */
class BleEphemeralHttpController(
    private val scope: CoroutineScope,
    private val httpStateFlow: StateFlow<HttpServerState> = HttpServerHolder.state,
    private val startHttp: () -> Unit,
    private val stopHttp: () -> Unit,
    private val isBusy: () -> Boolean,
    private val graceMs: Long = LocalOnlyHotspotManager.SESSION_GRACE_MS,
    private val busyPollMs: Long = DEFAULT_BUSY_POLL_MS,
    private val startTimeoutMs: Long = DEFAULT_START_TIMEOUT_MS,
) {
    private val lock = Any()

    private var _ephemeralHttpOwned: Boolean = false
    private var ephemeralHttpStopJob: Job? = null
    private var ownershipGen: Long = 0L
    private var userPromotionEpoch: Long = 0L
    private var lastHotspotClaimUserEpoch: Long = -1L
    private var startingInFlight: Boolean = false

    val ephemeralHttpOwned: Boolean
        get() = synchronized(lock) { _ephemeralHttpOwned }

    val hasPendingStopJob: Boolean
        get() = synchronized(lock) { ephemeralHttpStopJob?.isActive == true }

    /**
     * Ensures the HTTP server is running and returns its bound port. Cancels any pending BLE ephemeral stop
     * timer, preserves existing [ephemeralHttpOwned] across overlapping BLE receives, and only claims
     * ownership when HTTP is neither running nor starting.
     */
    suspend fun ensureHttpForReceive(): Int {
        var shouldStart = false
        var generation = 0L
        synchronized(lock) {
            cancelStopJobLocked()
            val st = httpStateFlow.value
            if (st.isRunning && st.boundPort in 1..65535) {
                return st.boundPort
            }
            if (!st.isRunning && !st.isStarting) {
                _ephemeralHttpOwned = true
                ownershipGen++
                generation = ownershipGen
                startingInFlight = true
                shouldStart = true
            }
        }
        if (shouldStart) {
            try {
                startHttp()
            } catch (e: Exception) {
                synchronized(lock) {
                    startingInFlight = false
                    if (_ephemeralHttpOwned && ownershipGen == generation &&
                        !httpStateFlow.value.isRunning && !httpStateFlow.value.isStarting
                    ) {
                        _ephemeralHttpOwned = false
                    }
                }
                throw e
            }
            synchronized(lock) {
                startingInFlight = false
            }
        }
        return try {
            var observedStarting = !shouldStart
            val settled = withTimeout(startTimeoutMs) {
                httpStateFlow.first { s ->
                    if (s.isStarting) observedStarting = true
                    when {
                        s.isRunning && s.boundPort in 1..65535 -> true
                        !s.isRunning && !s.isStarting && (s.lastError != null || observedStarting) -> true
                        else -> false
                    }
                }
            }
            if (settled.isRunning && settled.boundPort in 1..65535) {
                settled.boundPort
            } else {
                throw IOException(settled.lastError ?: "HTTP server failed to start")
            }
        } catch (e: Exception) {
            if (shouldStart) {
                synchronized(lock) {
                    if (_ephemeralHttpOwned && ownershipGen == generation &&
                        !httpStateFlow.value.isRunning && !httpStateFlow.value.isStarting
                    ) {
                        _ephemeralHttpOwned = false
                    }
                }
            }
            throw e
        }
    }

    /** User explicitly started HTTP File Sharing: promote ownership and cancel any pending BLE teardown. */
    fun onUserStartedHttp() {
        synchronized(lock) {
            if (_ephemeralHttpOwned || ephemeralHttpStopJob != null) {
                Diag.log(Diag.BLE) { "ephemeral HTTP promoted to user-owned" }
            }
            userPromotionEpoch++
            _ephemeralHttpOwned = false
            ownershipGen++
            cancelStopJobLocked()
        }
    }

    /**
     * Hands off BLE-ephemeral HTTP ownership to [LocalOnlyHotspotManager] and cancels any pending BLE stop
     * timer. Returns `true` when BLE owned the HTTP server so the hotspot manager takes over teardown
     * responsibility (unless later promoted by [onUserStartedHttp]).
     */
    fun onHotspotOwnedHttp(): Boolean = synchronized(lock) {
        val wasOwned = _ephemeralHttpOwned
        _ephemeralHttpOwned = false
        ownershipGen++
        cancelStopJobLocked()
        if (wasOwned) {
            lastHotspotClaimUserEpoch = userPromotionEpoch
            Diag.log(Diag.BLE) { "ephemeral HTTP handed off to hotspot" }
        } else {
            lastHotspotClaimUserEpoch = -1L
        }
        wasOwned
    }

    /**
     * Called if [LocalOnlyHotspotManager] failed to acquire a hotspot reservation after adopting BLE's
     * ephemeral HTTP server: reclaims ownership (unless the user promoted HTTP in the meantime) and
     * stops immediately if idle or defers cleanly if busy.
     */
    fun reclaimFromHotspotRollback() {
        val reclaimed = synchronized(lock) {
            val st = httpStateFlow.value
            if (lastHotspotClaimUserEpoch != userPromotionEpoch || (!st.isRunning && !st.isStarting)) {
                lastHotspotClaimUserEpoch = -1L
                false
            } else {
                lastHotspotClaimUserEpoch = -1L
                _ephemeralHttpOwned = true
                ownershipGen++
                true
            }
        }
        if (reclaimed) {
            requestStopNowOrDefer()
        }
    }

    /** Cancels any pending ephemeral HTTP stop timer without altering ownership. */
    fun cancelEphemeralHttpStop() {
        synchronized(lock) {
            cancelStopJobLocked()
        }
    }

    /** Clears stale BLE ownership if the HTTP server stopped externally (e.g. user toggle or service timeout). */
    fun onHttpStoppedExternally() {
        synchronized(lock) {
            val st = httpStateFlow.value
            if (startingInFlight || st.isRunning || st.isStarting) return
            _ephemeralHttpOwned = false
            ownershipGen++
            cancelStopJobLocked()
        }
    }

    /** Schedules teardown after [delayMs] (default 15 s grace); re-defers cleanly if busy when it fires. */
    fun scheduleStop(delayMs: Long = graceMs) {
        synchronized(lock) {
            if (!_ephemeralHttpOwned) return
            val gen = ownershipGen
            cancelStopJobLocked()
            ephemeralHttpStopJob = scope.launch {
                runStopLoop(initialDelayMs = delayMs, expectedGen = gen)
            }
        }
    }

    /**
     * Requests immediate ephemeral HTTP teardown (session cancel / error / `!stillActive`): stops now when
     * idle, or defers cleanly via [ephemeralHttpStopJob] until idle if another transfer/hotspot/token is active.
     */
    fun requestStopNowOrDefer() {
        val stopNow = synchronized(lock) {
            if (!_ephemeralHttpOwned) return
            val st = httpStateFlow.value
            if (!st.isRunning && !st.isStarting) {
                _ephemeralHttpOwned = false
                ownershipGen++
                cancelStopJobLocked()
                return
            }
            if (!isBusy()) {
                _ephemeralHttpOwned = false
                ownershipGen++
                cancelStopJobLocked()
                true
            } else {
                val gen = ownershipGen
                cancelStopJobLocked()
                ephemeralHttpStopJob = scope.launch {
                    runStopLoop(initialDelayMs = busyPollMs, expectedGen = gen)
                }
                false
            }
        }
        if (stopNow) {
            Diag.log(Diag.BLE) { "stopping ephemeral HTTP immediately" }
            runCatching { stopHttp() }
        }
    }

    private suspend fun runStopLoop(initialDelayMs: Long, expectedGen: Long) {
        if (initialDelayMs > 0L) {
            delay(initialDelayMs)
        }
        while (scope.isActive) {
            val shouldStop = synchronized(lock) {
                if (!_ephemeralHttpOwned || ownershipGen != expectedGen) {
                    return
                }
                val st = httpStateFlow.value
                if (!st.isRunning && !st.isStarting) {
                    _ephemeralHttpOwned = false
                    ephemeralHttpStopJob = null
                    return
                }
                if (isBusy()) {
                    false
                } else {
                    _ephemeralHttpOwned = false
                    ownershipGen++
                    ephemeralHttpStopJob = null
                    true
                }
            }
            if (shouldStop) {
                Diag.log(Diag.BLE) { "stopping ephemeral HTTP after grace/idle" }
                runCatching { stopHttp() }
                return
            }
            delay(busyPollMs)
        }
    }

    private fun cancelStopJobLocked() {
        ephemeralHttpStopJob?.cancel()
        ephemeralHttpStopJob = null
    }

    companion object {
        const val DEFAULT_BUSY_POLL_MS = 1_000L
        const val DEFAULT_START_TIMEOUT_MS = 6_000L
    }
}

/**
 * Pure-Kotlin HTTP ownership helper for [LocalOnlyHotspotManager]:
 * - Checks `!st.isRunning && !st.isStarting` before claiming ownership or calling [startHttp].
 * - Claims ephemeral ownership from [BlePeerCoordinator] when reusing an HTTP server BLE auto-started,
 *   cancelling BLE's stop timer and handing teardown responsibility to the hotspot unless promoted by
 *   [onUserStartedHttp].
 * - Returns adopted ownership back to BLE if hotspot reservation fails before becoming active.
 */
internal class HotspotHttpOwner(
    private val httpStateFlow: StateFlow<HttpServerState> = HttpServerHolder.state,
    private val startHttp: () -> Unit,
    private val stopHttp: () -> Unit,
    private val startTimeoutMs: Long = DEFAULT_START_TIMEOUT_MS,
) {
    private val lock = Any()

    @Volatile
    private var claimExternalEphemeralHttp: (() -> Boolean)? = null

    @Volatile
    private var releaseAdoptedEphemeralHttp: (() -> Unit)? = null

    private var _httpStartedForHotspot: Boolean = false
    private var adoptedExternalEphemeralHttp: Boolean = false
    private var userPromotionEpoch: Long = 0L

    val httpStartedForHotspot: Boolean
        get() = synchronized(lock) { _httpStartedForHotspot }

    fun setExternalHandoff(claim: () -> Boolean, releaseOnRollback: () -> Unit) {
        claimExternalEphemeralHttp = claim
        releaseAdoptedEphemeralHttp = releaseOnRollback
    }

    fun onUserStartedHttp() {
        synchronized(lock) {
            userPromotionEpoch++
            _httpStartedForHotspot = false
            adoptedExternalEphemeralHttp = false
        }
    }

    fun adoptEphemeralHttp() {
        synchronized(lock) {
            _httpStartedForHotspot = true
        }
    }

    /** Marks that the hotspot reservation succeeded; hotspot teardown now owns HTTP cleanup cleanly. */
    fun onReservationActive() {
        synchronized(lock) {
            adoptedExternalEphemeralHttp = false
        }
    }

    /** Atomically consumes whether hotspot teardown should stop HTTP. */
    fun consumeStopHttpOnTeardown(): Boolean = synchronized(lock) {
        val stop = _httpStartedForHotspot
        _httpStartedForHotspot = false
        adoptedExternalEphemeralHttp = false
        stop
    }

    /**
     * Ensures HTTP is running and returns its bound port, or `null` on failure (after rolling back any
     * ephemeral HTTP ownership acquired during this attempt).
     */
    suspend fun ensureHttpRunning(): Int? {
        val promoBefore = synchronized(lock) { userPromotionEpoch }
        val claimedFromExternal = claimExternalEphemeralHttp?.invoke() == true
        var shouldStart = false
        synchronized(lock) {
            if (claimedFromExternal && userPromotionEpoch == promoBefore) {
                _httpStartedForHotspot = true
                adoptedExternalEphemeralHttp = true
            }
            val st = httpStateFlow.value
            if (st.isRunning && st.boundPort in 1..65535) {
                return st.boundPort
            }
            if (!st.isRunning && !st.isStarting) {
                if (userPromotionEpoch == promoBefore) {
                    _httpStartedForHotspot = true
                    adoptedExternalEphemeralHttp = false
                }
                shouldStart = true
            }
        }
        if (shouldStart) {
            try {
                startHttp()
            } catch (_: Exception) {
                rollbackHttpIfNeeded()
                return null
            }
        }
        var observedStarting = !shouldStart
        val settled = withTimeoutOrNull(startTimeoutMs) {
            httpStateFlow.first { s ->
                if (s.isStarting) observedStarting = true
                when {
                    s.isRunning && s.boundPort in 1..65535 -> true
                    !s.isRunning && !s.isStarting && (s.lastError != null || observedStarting) -> true
                    else -> false
                }
            }
        }
        if (settled != null && settled.isRunning && settled.boundPort in 1..65535) {
            return settled.boundPort
        }
        rollbackHttpIfNeeded()
        return null
    }

    fun rollbackHttpIfNeeded() {
        val (shouldStop, wasAdopted) = synchronized(lock) {
            val stop = _httpStartedForHotspot
            val adopted = adoptedExternalEphemeralHttp
            _httpStartedForHotspot = false
            adoptedExternalEphemeralHttp = false
            stop to adopted
        }
        if (!shouldStop) return
        if (wasAdopted) {
            val release = releaseAdoptedEphemeralHttp
            if (release != null) {
                runCatching { release() }
                return
            }
        }
        runCatching { stopHttp() }
    }

    companion object {
        const val DEFAULT_START_TIMEOUT_MS = 6_000L
    }
}
