package com.minifile.explorer.data.icloud

import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.core.icloud.ICloudAuthErrorKind
import com.minifile.explorer.core.icloud.ICloudAuthException
import com.minifile.explorer.core.icloud.ICloudEndpoints
import com.minifile.explorer.core.icloud.ICloudErrorMapper
import com.minifile.explorer.core.icloud.ICloudFileSystem
import com.minifile.explorer.core.icloud.ICloudHttp
import com.minifile.explorer.core.icloud.ICloudPcsService
import com.minifile.explorer.core.icloud.ICloudRegion
import com.minifile.explorer.core.icloud.ICloudSecretStore
import com.minifile.explorer.core.icloud.ICloudServerBookmark
import com.minifile.explorer.core.icloud.ICloudSessionClient
import com.minifile.explorer.core.icloud.ICloudSignInStepResult
import com.minifile.explorer.core.icloud.TrustedPhoneNumber
import com.minifile.explorer.core.model.Clock
import com.minifile.explorer.data.ICloudServersRepository
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.Arrays
import java.util.UUID
import java.util.concurrent.atomic.AtomicLong

enum class ICloud2FAMode {
    PUSH,
    SMS_PICK_PHONE,
    SMS_CODE,
}

/**
 * UI state machine for iCloud sign-in, 2FA, `.cn` domain switch, and ADP PCS consent (spec §3.4).
 *
 * Security invariant (B2): NEVER holds passwords, 2FA codes, cookies, or trust tokens.
 */
sealed interface ICloudSignInState {
    data object Idle : ICloudSignInState

    data object SigningIn : ICloudSignInState

    data class Needs2FA(
        val mode: ICloud2FAMode,
        val phones: List<TrustedPhoneNumber>,
        val selectedPhone: TrustedPhoneNumber?,
        val maskedHint: String,
        val regionSwitchedToChina: Boolean,
        val errorMessage: String? = null,
        val busy: Boolean = false,
    ) : ICloudSignInState

    data class NeedsPcsApproval(
        val service: ICloudPcsService,
        val statusMessage: String,
        val canCancel: Boolean = true,
    ) : ICloudSignInState

    data class Success(
        val bookmark: ICloudServerBookmark,
        val isReauth: Boolean,
    ) : ICloudSignInState

    data class Error(
        val message: String,
        val kind: ICloudAuthErrorKind,
    ) : ICloudSignInState
}

/**
 * Orchestrates interactive iCloud sign-in, 2FA, `.cn` redirect, and ADP PCS approval.
 *
 * Security invariant (B2): Holds the raw password ONLY in a private ephemeral `CharArray` buffer
 * until `accountLogin` returns `200 OK` (or sign-in is cancelled / fails terminally), and zeroes
 * it immediately via `Arrays.fill(..., '\u0000')` in every terminal branch.
 */
class ICloudSignInController(
    private val serversRepository: ICloudServersRepository,
    private val secretStore: ICloudSecretStore,
    private val icloudFileSystem: ICloudFileSystem,
    private val clock: Clock = Clock.SYSTEM,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val sessionFactory: (ICloudRegion) -> ICloudSessionClient = { region ->
        ICloudSessionClient(
            http = ICloudHttp(),
            initialEndpoints = ICloudEndpoints.forRegion(region),
        )
    },
) {
    private val _state = MutableStateFlow<ICloudSignInState>(ICloudSignInState.Idle)
    val state: StateFlow<ICloudSignInState> = _state.asStateFlow()

    private val lock = Any()
    private val attemptSeq = AtomicLong(0L)
    @Volatile
    private var currentAttemptId: Long = 0L
    private var activeJob: Job? = null
    private var activeSession: ICloudSessionClient? = null
    private var activeAppleId: String = ""
    private var activeDisplayName: String = ""
    private var activeRegion: ICloudRegion = ICloudRegion.AUTO
    private var activeExistingBookmark: ICloudServerBookmark? = null
    private var ephemeralPassword: CharArray? = null

    private fun isCurrentAttempt(attemptId: Long): Boolean = synchronized(lock) {
        currentAttemptId == attemptId
    }

    /** Visible only for unit tests verifying password zeroing invariant (B2). */
    internal fun hasEphemeralPassword(): Boolean = synchronized(lock) {
        val buf = ephemeralPassword ?: return false
        buf.any { it != '\u0000' }
    }

    private fun setEphemeralPassword(attemptId: Long, password: CharArray) {
        synchronized(lock) {
            if (currentAttemptId != attemptId) return
            ephemeralPassword?.let { Arrays.fill(it, '\u0000') }
            ephemeralPassword = password.copyOf()
        }
    }

    private fun wipeEphemeralPasswordIfCurrent(attemptId: Long) {
        synchronized(lock) {
            if (currentAttemptId != attemptId) return
            ephemeralPassword?.let { Arrays.fill(it, '\u0000') }
            ephemeralPassword = null
        }
    }

    private fun wipeEphemeralPasswordLocked() {
        ephemeralPassword?.let { Arrays.fill(it, '\u0000') }
        ephemeralPassword = null
    }

    fun startSignIn(
        scope: CoroutineScope,
        appleId: String,
        password: CharArray,
        displayName: String = "",
        region: ICloudRegion = ICloudRegion.AUTO,
        existingBookmark: ICloudServerBookmark? = null,
    ) {
        cancel()
        val cleanAppleId = appleId.trim()
        if (cleanAppleId.isEmpty() || password.isEmpty()) {
            Arrays.fill(password, '\u0000')
            _state.value = ICloudSignInState.Error(
                message = AppI18n.current()[Str.ICLOUD_INVALID_CREDENTIALS],
                kind = ICloudAuthErrorKind.INVALID_CREDENTIALS,
            )
            return
        }

        val sameAppleId = existingBookmark != null &&
            existingBookmark.appleId.equals(cleanAppleId, ignoreCase = true)
        val effectiveRegion = if (region == ICloudRegion.AUTO && sameAppleId && existingBookmark.isChinaMainland) {
            ICloudRegion.CHINA_MAINLAND
        } else {
            region
        }
        val session = sessionFactory(effectiveRegion)
        // On re-auth with unchanged Apple ID, seed prior trustToken & resolvedDomain to avoid redundant 2FA/.cn hop
        if (sameAppleId) {
            secretStore.load(existingBookmark.id)?.let { prior ->
                if (prior.trustToken.isNotBlank() || prior.resolvedDomain.isNotBlank()) {
                    session.restoreFromSecrets(prior.copy(cookies = emptyMap()), effectiveRegion)
                }
            }
        }

        val attemptId = attemptSeq.incrementAndGet()
        synchronized(lock) {
            currentAttemptId = attemptId
            activeSession = session
            activeAppleId = cleanAppleId
            activeDisplayName = displayName.trim()
            activeRegion = region
            activeExistingBookmark = existingBookmark
        }
        setEphemeralPassword(attemptId, password)
        Arrays.fill(password, '\u0000')

        _state.value = ICloudSignInState.SigningIn
        val job = scope.launch {
            try {
                val pwdSnapshot = synchronized(lock) {
                    if (currentAttemptId != attemptId) return@launch
                    ephemeralPassword?.copyOf() ?: CharArray(0)
                }
                val step = try {
                    withContext(ioDispatcher) {
                        session.beginSignIn(cleanAppleId, pwdSnapshot, region)
                    }
                } finally {
                    Arrays.fill(pwdSnapshot, '\u0000')
                }
                if (!isCurrentAttempt(attemptId)) return@launch
                handleStepResult(attemptId, session, step)
            } catch (_: CancellationException) {
                wipeEphemeralPasswordIfCurrent(attemptId)
            } catch (auth: ICloudAuthException) {
                if (!isCurrentAttempt(attemptId)) return@launch
                wipeEphemeralPasswordIfCurrent(attemptId)
                _state.value = ICloudSignInState.Error(ICloudErrorMapper.userMessage(auth), auth.kind)
            } catch (e: Exception) {
                if (!isCurrentAttempt(attemptId)) return@launch
                wipeEphemeralPasswordIfCurrent(attemptId)
                _state.value = ICloudSignInState.Error(
                    message = ICloudErrorMapper.userMessage(e, AppI18n.current()[Str.ICLOUD_CONNECTION_ERROR]),
                    kind = ICloudAuthErrorKind.NETWORK,
                )
            }
        }
        synchronized(lock) {
            if (currentAttemptId == attemptId) activeJob = job else job.cancel()
        }
    }

    fun resendPush(scope: CoroutineScope) {
        val (attemptId, session) = synchronized(lock) { currentAttemptId to activeSession }
        if (session == null) return
        val cur = _state.value as? ICloudSignInState.Needs2FA ?: return
        _state.value = cur.copy(busy = true, errorMessage = null)
        val job = scope.launch {
            try {
                withContext(ioDispatcher) { session.requestPushNotification() }
                if (!isCurrentAttempt(attemptId)) return@launch
                _state.value = cur.copy(mode = ICloud2FAMode.PUSH, busy = false, errorMessage = null)
            } catch (_: CancellationException) {
                Unit
            } catch (e: Exception) {
                if (!isCurrentAttempt(attemptId)) return@launch
                _state.value = cur.copy(busy = false, errorMessage = ICloudErrorMapper.userMessage(e))
            }
        }
        synchronized(lock) {
            if (currentAttemptId == attemptId) activeJob = job else job.cancel()
        }
    }

    fun switchToSms(scope: CoroutineScope) {
        val (attemptId, session) = synchronized(lock) { currentAttemptId to activeSession }
        if (session == null) return
        val cur = _state.value as? ICloudSignInState.Needs2FA ?: return
        _state.value = cur.copy(busy = true, errorMessage = null)
        val job = scope.launch {
            try {
                val phones = cur.phones.ifEmpty {
                    withContext(ioDispatcher) { session.fetchAuthState().trustedPhoneNumbers }
                }
                if (!isCurrentAttempt(attemptId)) return@launch
                if (phones.isEmpty()) {
                    _state.value = cur.copy(
                        busy = false,
                        errorMessage = AppI18n.current()[Str.ICLOUD_2FA_PUSH_HINT],
                    )
                    return@launch
                }
                if (phones.size == 1) {
                    val only = phones.first()
                    withContext(ioDispatcher) { session.requestSmsCode(only.id, only.pushMode) }
                    if (!isCurrentAttempt(attemptId)) return@launch
                    _state.value = cur.copy(
                        mode = ICloud2FAMode.SMS_CODE,
                        phones = phones,
                        selectedPhone = only,
                        maskedHint = only.displayLabel,
                        busy = false,
                        errorMessage = null,
                    )
                } else {
                    _state.value = cur.copy(
                        mode = ICloud2FAMode.SMS_PICK_PHONE,
                        phones = phones,
                        selectedPhone = cur.selectedPhone ?: phones.first(),
                        busy = false,
                        errorMessage = null,
                    )
                }
            } catch (_: CancellationException) {
                Unit
            } catch (e: Exception) {
                if (!isCurrentAttempt(attemptId)) return@launch
                _state.value = cur.copy(busy = false, errorMessage = ICloudErrorMapper.userMessage(e))
            }
        }
        synchronized(lock) {
            if (currentAttemptId == attemptId) activeJob = job else job.cancel()
        }
    }

    fun selectSmsPhone(scope: CoroutineScope, phone: TrustedPhoneNumber) {
        val (attemptId, session) = synchronized(lock) { currentAttemptId to activeSession }
        if (session == null) return
        val cur = _state.value as? ICloudSignInState.Needs2FA ?: return
        _state.value = cur.copy(busy = true, errorMessage = null)
        val job = scope.launch {
            try {
                withContext(ioDispatcher) { session.requestSmsCode(phone.id, phone.pushMode) }
                if (!isCurrentAttempt(attemptId)) return@launch
                _state.value = cur.copy(
                    mode = ICloud2FAMode.SMS_CODE,
                    selectedPhone = phone,
                    maskedHint = phone.displayLabel,
                    busy = false,
                    errorMessage = null,
                )
            } catch (_: CancellationException) {
                Unit
            } catch (e: Exception) {
                if (!isCurrentAttempt(attemptId)) return@launch
                _state.value = cur.copy(busy = false, errorMessage = ICloudErrorMapper.userMessage(e))
            }
        }
        synchronized(lock) {
            if (currentAttemptId == attemptId) activeJob = job else job.cancel()
        }
    }

    fun submit2FACode(scope: CoroutineScope, code: String) {
        val (attemptId, session) = synchronized(lock) { currentAttemptId to activeSession }
        if (session == null) return
        val cur = _state.value as? ICloudSignInState.Needs2FA ?: return
        val clean = code.filter { it.isDigit() }
        if (clean.length != 6) {
            _state.value = cur.copy(errorMessage = AppI18n.current()[Str.ICLOUD_INVALID_2FA_CODE])
            return
        }
        val appleId = synchronized(lock) { activeAppleId }
        val smsPhone = if (cur.mode == ICloud2FAMode.SMS_CODE) cur.selectedPhone else null

        _state.value = cur.copy(busy = true, errorMessage = null)
        val job = scope.launch {
            try {
                val pwdSnapshot = synchronized(lock) {
                    if (currentAttemptId != attemptId) return@launch
                    ephemeralPassword?.copyOf()
                }
                val step = try {
                    withContext(ioDispatcher) {
                        session.verify2FACode(
                            code = clean,
                            appleId = appleId,
                            password = pwdSnapshot,
                            smsPhoneId = smsPhone?.id,
                            smsMode = smsPhone?.pushMode,
                            allowDomainSwitch = !cur.regionSwitchedToChina,
                        )
                    }
                } finally {
                    pwdSnapshot?.let { Arrays.fill(it, '\u0000') }
                }
                if (!isCurrentAttempt(attemptId)) return@launch
                handleStepResult(attemptId, session, step)
            } catch (_: CancellationException) {
                wipeEphemeralPasswordIfCurrent(attemptId)
            } catch (auth: ICloudAuthException) {
                if (!isCurrentAttempt(attemptId)) return@launch
                if (auth.kind == ICloudAuthErrorKind.INVALID_2FA_CODE) {
                    _state.value = cur.copy(busy = false, errorMessage = ICloudErrorMapper.userMessage(auth))
                } else {
                    wipeEphemeralPasswordIfCurrent(attemptId)
                    _state.value = ICloudSignInState.Error(ICloudErrorMapper.userMessage(auth), auth.kind)
                }
            } catch (e: Exception) {
                if (!isCurrentAttempt(attemptId)) return@launch
                wipeEphemeralPasswordIfCurrent(attemptId)
                _state.value = ICloudSignInState.Error(
                    message = ICloudErrorMapper.userMessage(e, AppI18n.current()[Str.ICLOUD_CONNECTION_ERROR]),
                    kind = ICloudAuthErrorKind.NETWORK,
                )
            }
        }
        synchronized(lock) {
            if (currentAttemptId == attemptId) activeJob = job else job.cancel()
        }
    }

    /**
     * Runtime ADP PCS approval flow (triggered when browsing/downloading/copy/delete/share returns HTTP 423).
     */
    fun startRuntimePcsApproval(
        scope: CoroutineScope,
        serverId: String,
        service: ICloudPcsService,
    ) {
        cancel()
        val bookmark = serversRepository.findById(serverId) ?: return
        val session = icloudFileSystem.getSessionClient(serverId) ?: return
        val attemptId = attemptSeq.incrementAndGet()
        synchronized(lock) {
            currentAttemptId = attemptId
        }
        _state.value = ICloudSignInState.NeedsPcsApproval(
            service = service,
            statusMessage = AppI18n.current()[Str.ICLOUD_WAITING_APPROVAL],
            canCancel = true,
        )
        val job = scope.launch {
            try {
                withContext(ioDispatcher) {
                    session.acquirePcsCookies(service) { statusMsg ->
                        if (isCurrentAttempt(attemptId)) {
                            _state.value = ICloudSignInState.NeedsPcsApproval(
                                service = service,
                                statusMessage = statusMsg,
                                canCancel = true,
                            )
                        }
                    }
                }
                if (!isCurrentAttempt(attemptId)) return@launch
                icloudFileSystem.invalidateServer(serverId)
                _state.value = ICloudSignInState.Success(bookmark = bookmark, isReauth = true)
            } catch (_: CancellationException) {
                if (isCurrentAttempt(attemptId)) {
                    _state.value = ICloudSignInState.Idle
                }
            } catch (auth: ICloudAuthException) {
                if (!isCurrentAttempt(attemptId)) return@launch
                _state.value = ICloudSignInState.Error(ICloudErrorMapper.userMessage(auth), auth.kind)
            } catch (e: Exception) {
                if (!isCurrentAttempt(attemptId)) return@launch
                _state.value = ICloudSignInState.Error(
                    message = ICloudErrorMapper.userMessage(e, AppI18n.current()[Str.ICLOUD_ADP_DESC]),
                    kind = ICloudAuthErrorKind.PCS_REQUIRED,
                )
            }
        }
        synchronized(lock) {
            if (currentAttemptId == attemptId) activeJob = job else job.cancel()
        }
    }

    private suspend fun handleStepResult(
        attemptId: Long,
        session: ICloudSessionClient,
        step: ICloudSignInStepResult,
    ) {
        if (!isCurrentAttempt(attemptId)) return
        when (step) {
            is ICloudSignInStepResult.Needs2FA -> {
                val phones = step.authState.trustedPhoneNumbers
                if (step.authState.noTrustedDevices && phones.isNotEmpty()) {
                    if (phones.size == 1) {
                        val only = phones.first()
                        var smsErr: String? = null
                        try {
                            withContext(ioDispatcher) { session.requestSmsCode(only.id, only.pushMode) }
                        } catch (ce: CancellationException) {
                            throw ce
                        } catch (e: Exception) {
                            smsErr = ICloudErrorMapper.userMessage(e)
                        }
                        if (!isCurrentAttempt(attemptId)) return
                        _state.value = ICloudSignInState.Needs2FA(
                            mode = ICloud2FAMode.SMS_CODE,
                            phones = phones,
                            selectedPhone = only,
                            maskedHint = only.displayLabel,
                            regionSwitchedToChina = step.regionSwitchedToChina,
                            errorMessage = smsErr,
                        )
                    } else {
                        _state.value = ICloudSignInState.Needs2FA(
                            mode = ICloud2FAMode.SMS_PICK_PHONE,
                            phones = phones,
                            selectedPhone = phones.first(),
                            maskedHint = "",
                            regionSwitchedToChina = step.regionSwitchedToChina,
                        )
                    }
                } else {
                    _state.value = ICloudSignInState.Needs2FA(
                        mode = ICloud2FAMode.PUSH,
                        phones = phones,
                        selectedPhone = phones.firstOrNull(),
                        maskedHint = "",
                        regionSwitchedToChina = step.regionSwitchedToChina,
                    )
                }
            }

            is ICloudSignInStepResult.Authenticated -> {
                // B2: accountLogin returned 200 OK -> wipe ephemeral password IMMEDIATELY!
                wipeEphemeralPasswordIfCurrent(attemptId)

                // Acquire any required ADP PCS cookies before finalizing
                for (pcsSvc in step.requiredPcsServices) {
                    if (!isCurrentAttempt(attemptId)) return
                    _state.value = ICloudSignInState.NeedsPcsApproval(
                        service = pcsSvc,
                        statusMessage = AppI18n.current()[Str.ICLOUD_WAITING_APPROVAL],
                        canCancel = true,
                    )
                    withContext(ioDispatcher) {
                        session.acquirePcsCookies(pcsSvc) { statusMsg ->
                            if (isCurrentAttempt(attemptId)) {
                                _state.value = ICloudSignInState.NeedsPcsApproval(
                                    service = pcsSvc,
                                    statusMessage = statusMsg,
                                    canCancel = true,
                                )
                            }
                        }
                    }
                }
                if (!isCurrentAttempt(attemptId)) return

                val finalSecrets = session.snapshotSecrets()
                val existing = synchronized(lock) { activeExistingBookmark }
                val appleId = synchronized(lock) { activeAppleId }
                val dispName = synchronized(lock) { activeDisplayName }
                val region = synchronized(lock) { activeRegion }

                val effectiveAppleId = step.accountInfo.appleId.ifBlank {
                    step.accountInfo.primaryEmail.ifBlank { appleId }
                }
                val id = existing?.id ?: UUID.randomUUID().toString()
                val finalName = dispName.ifBlank {
                    existing?.name?.ifBlank { null }
                        ?: step.accountInfo.fullName.ifBlank { effectiveAppleId.ifBlank { "iCloud" } }
                }
                val bookmark = ICloudServerBookmark(
                    id = id,
                    name = finalName,
                    appleId = effectiveAppleId,
                    region = region,
                    resolvedDomain = step.resolvedDomain,
                    dsid = step.accountInfo.dsid.ifBlank { finalSecrets.dsid },
                    createdAt = existing?.createdAt ?: clock.nowMs(),
                )

                // Invalidate BOTH before AND after saving secrets (N3: blocks late /validate overwrite
                // before save, and drops any handle rebuilt from old secrets while Keystore was encrypting!)
                icloudFileSystem.invalidateServer(bookmark.id)
                secretStore.save(bookmark.id, finalSecrets)
                val persisted = if (existing != null) {
                    serversRepository.update(bookmark)
                    bookmark
                } else {
                    serversRepository.add(bookmark)
                }
                icloudFileSystem.invalidateServer(persisted.id)
                _state.value = ICloudSignInState.Success(
                    bookmark = persisted,
                    isReauth = existing != null,
                )
            }
        }
    }

    fun cancel() {
        val jobToCancel: Job?
        synchronized(lock) {
            currentAttemptId = attemptSeq.incrementAndGet()
            jobToCancel = activeJob
            activeJob = null
            activeSession = null
            activeExistingBookmark = null
            wipeEphemeralPasswordLocked()
        }
        jobToCancel?.cancel()
        if (_state.value != ICloudSignInState.Idle) {
            _state.value = ICloudSignInState.Idle
        }
    }

    fun reset() {
        cancel()
        _state.value = ICloudSignInState.Idle
    }
}
