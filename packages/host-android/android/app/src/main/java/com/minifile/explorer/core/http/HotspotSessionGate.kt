package com.minifile.explorer.core.http

import com.minifile.explorer.core.diag.Diag
import com.minifile.explorer.core.peer.HostDecision
import com.minifile.explorer.core.peer.HotspotLinkCodec
import java.net.Inet4Address
import java.net.InetAddress

/**
 * Shared, thread-safe hotspot/BLE session state consulted by [HttpFileServerEngine]
 * (spec §2.4, `zero android.* imports`).
 *
 * - [hotspotBindIp]: IPv4 of the LocalOnlyHotspot interface this device currently hosts (`null` = not hosting).
 *   Drives `/api/peer/info` `"hotspot"` and the `announce` interface check.
 * - [confineToHotspot] (`httpStartedForHotspot`): the HTTP share was auto-started for a hotspot session, so every
 *   request whose `socket.localAddress != hotspotBindIp` is rejected (the share is never silently exposed on `wlan0`).
 * - Session token (hotspot `lohs-r` / Files-only QR): while armed and not expired, `begin` requires `tok`
 *   and skips the receiver approval prompt when it matches (`403 {"code":"token"}` otherwise). Universal
 *   `WIFI:` QR (Scheme B) never arms it.
 * - Pre-approved begin token (accepted BLE `hello` over shared LAN): single-use and non-locking. When `tok`
 *   matches in constant time, it is consumed atomically and skips the second receiver approval prompt;
 *   other plain-LAN peers are never 403-locked and continue through normal Discoverable + Require Approval.
 * - Announce token (BLE `lohs-s`): single-use; while armed a matching `tok` is always required.
 * - [openAnnounce] (Hotspot Direct only): with no announce token armed, an iPhone that joined via the universal
 *   `WIFI:` QR may announce without `tok`, but only on the hotspot interface, from inside the hotspot subnet, and
 *   bounded by [OPEN_ANNOUNCE_MAX_PER_WINDOW] accepts per [OPEN_ANNOUNCE_WINDOW_MS] and
 *   [OPEN_ANNOUNCE_MAX_DISTINCT_IDS] distinct ids per session. Otherwise unarmed ⇒ `403 {"code":"token"}`.
 */
class HotspotSessionGate(
    private val nowMs: () -> Long = { System.currentTimeMillis() },
) {
    private val lock = Any()

    @Volatile
    var hotspotBindIp: InetAddress? = null

    @Volatile
    var confineToHotspot: Boolean = false

    /** Real prefix length of the hotspot subnet (fallback 24); used by the [openAnnounce] client-subnet check. */
    @Volatile
    var hotspotPrefixLength: Int = 24

    private var openAnnounce: Boolean = false
    private val openAcceptTimes = ArrayDeque<Long>()
    private val openAnnounceIds = LinkedHashSet<String>()

    private var sessionToken: String? = null
    private var sessionExpiresAt: Long = 0L
    private var preApprovedBeginToken: String? = null
    private var preApprovedBeginExpiresAt: Long = 0L
    private var announceToken: String? = null
    private var announceExpiresAt: Long = 0L

    /**
     * After the announce token was consumed by peer [reannounceId], the same token from the same id stays valid until
     * [reannounceExpiresAt] so the receiver can re-announce (e.g. an iPhone that restarted its HTTP listener on a new
     * port after being suspended while the user was in the Camera app). Any other id is still rejected.
     */
    private var reannounceToken: String? = null
    private var reannounceId: String? = null
    private var reannounceExpiresAt: Long = 0L

    val isHosting: Boolean
        get() = hotspotBindIp != null

    /** `true` while a non-expired hotspot session token gates `/api/peer/begin`. */
    val isSessionArmed: Boolean
        get() = synchronized(lock) { activeSessionTokenLocked() != null }

    /** `true` while a single-use BLE pre-approved `/api/peer/begin` token is armed. */
    val isPreApprovedArmed: Boolean
        get() = synchronized(lock) { activePreApprovedBeginTokenLocked() != null }

    val isAnnounceArmed: Boolean
        get() = synchronized(lock) { activeAnnounceTokenLocked() != null }

    /** `true` while any non-expired hotspot or BLE token (session, pre-approved begin, announce, or re-announce) is armed. */
    val hasAnyArmedToken: Boolean
        get() = synchronized(lock) {
            activeSessionTokenLocked() != null ||
                activePreApprovedBeginTokenLocked() != null ||
                activeAnnounceTokenLocked() != null ||
                activeReannounceTokenLocked() != null
        }

    /** `true` while unauthenticated Hotspot Direct announces may be admitted (see [admitOpenAnnounce]). */
    val isOpenAnnounce: Boolean
        get() = synchronized(lock) { openAnnounce }

    /** How `/api/peer/announce` is currently authorised. An armed token always wins over [openAnnounce]. */
    val announceMode: AnnounceMode
        get() = synchronized(lock) {
            when {
                activeAnnounceTokenLocked() != null -> AnnounceMode.TOKEN
                activeReannounceTokenLocked() != null -> AnnounceMode.TOKEN
                openAnnounce -> AnnounceMode.OPEN
                else -> AnnounceMode.CLOSED
            }
        }

    /** Enables / disables open (token-less) announces; any change resets the rate-limit and id budget. */
    fun setOpenAnnounce(enabled: Boolean) = synchronized(lock) {
        if (openAnnounce != enabled) {
            Diag.log(Diag.PEER) { "gate openAnnounce=$enabled bind=${hotspotBindIp?.hostAddress}" }
            openAcceptTimes.clear()
            openAnnounceIds.clear()
        }
        openAnnounce = enabled
    }

    fun armSessionToken(token: String, ttlMs: Long = TOKEN_TTL_MS) = synchronized(lock) {
        val trimmed = token.trim()
        if (trimmed.isEmpty()) return
        Diag.log(Diag.PEER) { "gate arm session tok=$trimmed ttlMs=$ttlMs" }
        sessionToken = trimmed
        sessionExpiresAt = nowMs() + ttlMs
    }

    fun armAnnounceToken(token: String, ttlMs: Long = TOKEN_TTL_MS) = synchronized(lock) {
        Diag.log(Diag.PEER) { "gate arm announce tok=$token ttlMs=$ttlMs bind=${hotspotBindIp?.hostAddress}" }
        announceToken = token
        announceExpiresAt = nowMs() + ttlMs
        clearReannounceLocked()
    }

    fun clearSessionToken() = synchronized(lock) {
        sessionToken = null
        sessionExpiresAt = 0L
    }

    /**
     * Clears the armed session token only when it matches [expectedToken] in constant time, so cleanup of an
     * earlier session (e.g. a finished/aborted BLE offer or L2CAP takeover) cannot wipe a newer armed token.
     */
    fun clearSessionTokenIfMatches(expectedToken: String): Boolean = synchronized(lock) {
        val trimmed = expectedToken.trim()
        if (trimmed.isEmpty()) return false
        val cur = sessionToken ?: return false
        if (!HotspotLinkCodec.constantTimeEquals(cur, trimmed)) return false
        Diag.log(Diag.PEER) { "gate clear session tok=$trimmed" }
        sessionToken = null
        sessionExpiresAt = 0L
        true
    }

    /**
     * Arms a single-use, non-locking `/api/peer/begin` token after a BLE `hello` was accepted. Unlike
     * [armSessionToken], this never 403-locks concurrent plain-LAN transfers and is consumed atomically on
     * the first matching `begin` so a cleartext token seen on shared Wi-Fi cannot be replayed.
     */
    fun armPreApprovedBeginToken(token: String, ttlMs: Long = TOKEN_TTL_MS) = synchronized(lock) {
        val trimmed = token.trim()
        if (trimmed.isEmpty()) return
        Diag.log(Diag.PEER) { "gate arm preApproved tok=$trimmed ttlMs=$ttlMs" }
        preApprovedBeginToken = trimmed
        preApprovedBeginExpiresAt = nowMs() + ttlMs
    }

    /** Clears the armed BLE pre-approved token only when it matches [expectedToken] in constant time. */
    fun clearPreApprovedBeginTokenIfMatches(expectedToken: String): Boolean = synchronized(lock) {
        clearPreApprovedBeginTokenIfMatchesLocked(expectedToken)
    }

    fun clearAnnounceToken() = synchronized(lock) {
        announceToken = null
        announceExpiresAt = 0L
        clearReannounceLocked()
    }

    /** Clears hotspot tokens and binding (host stop / cancel / BLE `error`); preserves unrelated BLE pre-approval. */
    fun reset() {
        Diag.log(Diag.PEER) { "gate reset (bind=${hotspotBindIp?.hostAddress})" }
        synchronized(lock) {
            sessionToken = null
            sessionExpiresAt = 0L
            announceToken = null
            announceExpiresAt = 0L
            clearReannounceLocked()
            openAnnounce = false
            openAcceptTimes.clear()
            openAnnounceIds.clear()
        }
        hotspotBindIp = null
        hotspotPrefixLength = 24
        confineToHotspot = false
    }

    /**
     * `begin` gate:
     * - While a hotspot `sessionToken` (`lohs-r` / Files-only QR) is armed and unexpired, [tok] must match
     *   in constant time ([BeginGate.MATCHED]) or else [BeginGate.REJECTED] (`403 {"code":"token"}`).
     * - Otherwise, if a single-use BLE [preApprovedBeginToken] is armed and [tok] matches in constant time,
     *   it is consumed atomically and [BeginGate.MATCHED] is returned so the already-accepted BLE offer skips
     *   a second approval prompt without 403-locking plain-LAN transfers or permitting replay.
     * - Otherwise [BeginGate.OPEN] (normal LAN Discoverable + Require Approval flow).
     */
    fun checkBeginToken(tok: String?): BeginGate = synchronized(lock) {
        val trimmed = tok?.trim()
        val expected = activeSessionTokenLocked()
        if (expected != null) {
            if (!trimmed.isNullOrEmpty() && HotspotLinkCodec.constantTimeEquals(expected, trimmed)) {
                clearPreApprovedBeginTokenIfMatchesLocked(expected)
                return BeginGate.MATCHED
            }
            return BeginGate.REJECTED
        }
        val preApproved = activePreApprovedBeginTokenLocked()
        if (preApproved != null && !trimmed.isNullOrEmpty() && HotspotLinkCodec.constantTimeEquals(preApproved, trimmed)) {
            Diag.log(Diag.PEER) { "gate consume preApproved tok=$preApproved" }
            preApprovedBeginToken = null
            preApprovedBeginExpiresAt = 0L
            return BeginGate.MATCHED
        }
        BeginGate.OPEN
    }

    /**
     * Announce token check. Without [id] it is strictly single-use (`true` exactly once for the armed, non-expired
     * token). With [id] the first match binds the token to that peer: later announces with the same token **and the
     * same id** are accepted again until the original TTL ends (idempotent re-announce, e.g. after the receiver
     * restarted its HTTP listener on a new port); any other id is rejected.
     */
    fun consumeAnnounceToken(tok: String?, id: String? = null): Boolean =
        consumeAnnounceTokenLocked(tok, id).also { ok ->
            Diag.log(Diag.PEER) { "gate announce tok=${tok.orEmpty()} id=${id.orEmpty()} -> ${if (ok) "accepted" else "rejected"}" }
        }

    private fun consumeAnnounceTokenLocked(tok: String?, id: String?): Boolean = synchronized(lock) {
        if (tok == null) return false
        val expected = activeAnnounceTokenLocked()
        if (expected != null) {
            if (!HotspotLinkCodec.constantTimeEquals(expected, tok)) return false
            val expiresAt = announceExpiresAt
            announceToken = null
            announceExpiresAt = 0L
            if (!id.isNullOrEmpty()) {
                reannounceToken = expected
                reannounceId = id
                reannounceExpiresAt = expiresAt
            }
            return true
        }
        val again = activeReannounceTokenLocked() ?: return false
        if (id.isNullOrEmpty() || id != reannounceId) return false
        HotspotLinkCodec.constantTimeEquals(again, tok)
    }

    /**
     * Open announce admission (Hotspot Direct, no token armed). Accepts only when [openAnnounce] is on, the
     * request's [localAddress] is the hotspot IP, [clientAddress] is an IPv4 inside the hotspot subnet, the
     * sliding-window rate limit has room and [id] is known or the distinct-id budget has room.
     */
    fun admitOpenAnnounce(localAddress: InetAddress?, clientAddress: InetAddress?, id: String): OpenAnnounce =
        synchronized(lock) {
            if (!openAnnounce || activeAnnounceTokenLocked() != null || activeReannounceTokenLocked() != null) {
                return OpenAnnounce.CLOSED
            }
            val bind = hotspotBindIp as? Inet4Address ?: return OpenAnnounce.WRONG_NETWORK
            if (localAddress == null || localAddress != bind) return OpenAnnounce.WRONG_NETWORK
            val client = clientAddress as? Inet4Address ?: return OpenAnnounce.WRONG_NETWORK
            if (client == bind) return OpenAnnounce.WRONG_NETWORK
            if (!HostDecision.inSubnet(client.address, bind.address, hotspotPrefixLength)) {
                return OpenAnnounce.WRONG_NETWORK
            }
            val now = nowMs()
            while (openAcceptTimes.isNotEmpty() && now - openAcceptTimes.first() >= OPEN_ANNOUNCE_WINDOW_MS) {
                openAcceptTimes.removeFirst()
            }
            if (openAcceptTimes.size >= OPEN_ANNOUNCE_MAX_PER_WINDOW) return OpenAnnounce.RATE_LIMITED
            if (id !in openAnnounceIds && openAnnounceIds.size >= OPEN_ANNOUNCE_MAX_DISTINCT_IDS) {
                return OpenAnnounce.RATE_LIMITED
            }
            openAcceptTimes.addLast(now)
            openAnnounceIds.add(id)
            OpenAnnounce.ACCEPTED
        }

    /**
     * Interface confinement: when hosting, `announce` (always) and every request (when [confineToHotspot])
     * must arrive on the hotspot address.
     */
    fun isOnHotspotInterface(localAddress: InetAddress?): Boolean {
        val bind = hotspotBindIp ?: return false
        return localAddress != null && localAddress == bind
    }

    fun shouldRejectForConfinement(localAddress: InetAddress?): Boolean {
        if (!confineToHotspot) return false
        return !isOnHotspotInterface(localAddress)
    }

    private fun activeSessionTokenLocked(): String? {
        val t = sessionToken ?: return null
        if (nowMs() >= sessionExpiresAt) {
            sessionToken = null
            sessionExpiresAt = 0L
            return null
        }
        return t
    }

    private fun activePreApprovedBeginTokenLocked(): String? {
        val t = preApprovedBeginToken ?: return null
        if (nowMs() >= preApprovedBeginExpiresAt) {
            preApprovedBeginToken = null
            preApprovedBeginExpiresAt = 0L
            return null
        }
        return t
    }

    private fun clearPreApprovedBeginTokenIfMatchesLocked(expectedToken: String): Boolean {
        val trimmed = expectedToken.trim()
        if (trimmed.isEmpty()) return false
        val cur = preApprovedBeginToken ?: return false
        if (!HotspotLinkCodec.constantTimeEquals(cur, trimmed)) return false
        Diag.log(Diag.PEER) { "gate clear preApproved tok=$trimmed" }
        preApprovedBeginToken = null
        preApprovedBeginExpiresAt = 0L
        return true
    }

    private fun activeAnnounceTokenLocked(): String? {
        val t = announceToken ?: return null
        if (nowMs() >= announceExpiresAt) {
            announceToken = null
            announceExpiresAt = 0L
            return null
        }
        return t
    }

    private fun activeReannounceTokenLocked(): String? {
        val t = reannounceToken ?: return null
        if (nowMs() >= reannounceExpiresAt) {
            clearReannounceLocked()
            return null
        }
        return t
    }

    private fun clearReannounceLocked() {
        reannounceToken = null
        reannounceId = null
        reannounceExpiresAt = 0L
    }

    enum class BeginGate { OPEN, MATCHED, REJECTED }

    enum class AnnounceMode { TOKEN, OPEN, CLOSED }

    enum class OpenAnnounce { ACCEPTED, CLOSED, WRONG_NETWORK, RATE_LIMITED }

    companion object {
        /** Spec §2.4: `expiresAt = armedAt + 240 s`. */
        const val TOKEN_TTL_MS = 240_000L

        const val OPEN_ANNOUNCE_WINDOW_MS = 60_000L
        const val OPEN_ANNOUNCE_MAX_PER_WINDOW = 8
        const val OPEN_ANNOUNCE_MAX_DISTINCT_IDS = 16
    }
}
