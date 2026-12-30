package com.minifile.explorer.service

import android.content.Context
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.core.model.OperationKind
import com.minifile.explorer.core.ops.ProgressSink
import com.minifile.explorer.core.peer.PeerHttpClient
import com.minifile.explorer.core.peer.PeerInfo
import com.minifile.explorer.core.peer.PeerPathPolicy
import com.minifile.explorer.core.peer.PeerSendFallback
import com.minifile.explorer.core.peer.PeerSendItem
import com.minifile.explorer.core.peer.PeerSendResult
import com.minifile.explorer.core.peer.PeerTransferEngine
import com.minifile.explorer.core.peer.PeerTransferException
import com.minifile.explorer.core.peer.ReannounceRetry
import com.minifile.explorer.core.vfs.FileSystem
import com.minifile.explorer.core.vfs.NameValidation
import com.minifile.explorer.core.vfs.PathUtils
import com.minifile.explorer.core.vfs.VfsPath
import com.minifile.explorer.data.SettingsRepository
import java.io.FileNotFoundException
import java.net.InetAddress
import java.net.Socket
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Native peer send orchestration (LAN -> BLE fallback, L2CAP / hotspot negotiation,
 * URI content streaming, and hotspot join teardown) extracted from legacy `MainViewModel.kt`.
 */
class PeerSendOrchestrator(
    private val settingsRepository: SettingsRepository,
    private val fileSystem: FileSystem,
    private val operationRegistry: OperationRegistry,
    private val hotspotJoinOrchestrator: HotspotJoinOrchestrator,
    private val peerSocketBinder: ((Socket, InetAddress) -> Unit)? = null,
    private val hasBleRouteTo: (PeerInfo) -> Boolean = { false },
    private val isVpnActive: () -> Boolean = { false },
    private val beginBleSendAction: (String) -> Unit = {},
    private val endBleSendPreparingAction: (String, String?) -> Unit = { _, _ -> },
    private val cancelBleLinkAction: () -> Unit = {},
    private val setLinkSendAbort: ((() -> Unit)?) -> Unit = {},
    private val linkProgressSink: (ProgressSink) -> ProgressSink = { it },
    private val linkPhase: (String) -> Unit = {},
    private val negotiateBleLink: suspend (PeerInfo, Int, Long, Boolean) -> LinkResult = { _, _, _, _ ->
        throw UnsupportedOperationException("BLE link negotiation not wired")
    },
    private val onSimpleMessage: (String) -> Unit = {},
) {
    fun sendToPeer(
        context: Context,
        peer: PeerInfo,
        items: List<VfsPath>,
    ): String? {
        if (items.isEmpty()) {
            hotspotJoinOrchestrator.releaseJoinedNetworkIfTarget(peer, immediate = true)
            return null
        }
        val appContext = context.applicationContext ?: context
        val peerName = PeerPathPolicy.sanitizeDisplayName(peer.name, 64).ifEmpty { peer.host }
        val sStart = AppI18n.current()
        if (peer.readOnly) {
            hotspotJoinOrchestrator.releaseJoinedNetworkIfTarget(peer, immediate = true)
            onSimpleMessage(sStart.format(Str.PEER_IS_READ_ONLY_HINT, peerName))
            return null
        }
        onSimpleMessage(sStart.format(Str.SENDING_TO_ELLIPSIS, peerName))
        if (peer.needsLink) beginBleSendAction(peerName)

        val countLabel = if (items.size == 1) items.first().displayName else sStart.itemsCount(items.size)
        val txClient = PeerHttpClient(socketBinder = peerSocketBinder ?: { _, _ -> })
        val bleFallback = AtomicBoolean(false)

        return operationRegistry.enqueue(
            context = appContext,
            kind = OperationKind.SEND,
            title = sStart.format(Str.SENDING_ITEMS_TO, countLabel, peerName),
            retryAction = { sendToPeer(appContext, peer, items) },
            onCancel = {
                txClient.close()
                if (peer.needsLink || bleFallback.get()) cancelBleLinkAction()
                if (!peer.needsLink) hotspotJoinOrchestrator.releaseJoinedNetworkIfTarget(peer, immediate = true)
            },
        ) { opId, sink ->
            var enteredRunPeerSend = false
            var preparingError: String? = null
            try {
                txClient.use { client ->
                    try {
                        val sendItems = PeerTransferEngine.collectSendItems(
                            fs = fileSystem,
                            roots = items,
                            includeHidden = settingsRepository.settings.value.showHidden,
                        )
                        val sRun = AppI18n.current()
                        if (sink.isCancelled()) {
                            return@use OperationRunOutcome(message = sRun.format(Str.SENDING_CANCELLED, peerName))
                        }
                        if (sendItems.isEmpty()) {
                            val nothingMsg = sRun.format(Str.NOTHING_TO_SEND, peerName)
                            preparingError = nothingMsg
                            return@use OperationRunOutcome(message = nothingMsg)
                        }
                        enteredRunPeerSend = true
                        val res = runPeerSend(peer, sendItems, client, sink, bleFallback) { operationRegistry.cancel(opId) }
                        formatPeerSendOutcome(peerName, res, sink.isCancelled())
                    } catch (e: PeerTransferException) {
                        if (sink.isCancelled()) {
                            OperationRunOutcome(message = AppI18n.current().format(Str.SENDING_CANCELLED, peerName))
                        } else {
                            if (!enteredRunPeerSend) preparingError = e.userMessage
                            OperationRunOutcome(message = e.userMessage, errorSummary = e.userMessage)
                        }
                    }
                }
            } catch (e: Exception) {
                if (!enteredRunPeerSend && e !is kotlinx.coroutines.CancellationException) {
                    preparingError = e.message ?: AppI18n.current()[Str.COULD_NOT_READ_SELECTED]
                }
                throw e
            } finally {
                if (!enteredRunPeerSend) {
                    if (peer.needsLink) endBleSendPreparingAction(peerName, preparingError)
                    hotspotJoinOrchestrator.releaseJoinedNetworkIfTarget(peer, immediate = true)
                }
            }
        }
    }

    fun sendUrisToPeer(
        context: Context,
        peer: PeerInfo,
        uris: List<Uri>,
    ): String? {
        if (uris.isEmpty()) {
            hotspotJoinOrchestrator.releaseJoinedNetworkIfTarget(peer, immediate = true)
            return null
        }
        val appContext = context.applicationContext ?: context
        val peerName = PeerPathPolicy.sanitizeDisplayName(peer.name, 64).ifEmpty { peer.host }
        val sStart = AppI18n.current()
        if (peer.readOnly) {
            hotspotJoinOrchestrator.releaseJoinedNetworkIfTarget(peer, immediate = true)
            onSimpleMessage(sStart.format(Str.PEER_IS_READ_ONLY_HINT, peerName))
            return null
        }
        onSimpleMessage(sStart.format(Str.SENDING_TO_ELLIPSIS, peerName))
        if (peer.needsLink) beginBleSendAction(peerName)

        val countLabel = sStart.filesCount(uris.size)
        val txClient = PeerHttpClient(socketBinder = peerSocketBinder ?: { _, _ -> })
        val bleFallback = AtomicBoolean(false)

        return operationRegistry.enqueue(
            context = appContext,
            kind = OperationKind.SEND,
            title = sStart.format(Str.SENDING_ITEMS_TO, countLabel, peerName),
            retryAction = { sendUrisToPeer(appContext, peer, uris) },
            onCancel = {
                txClient.close()
                if (peer.needsLink || bleFallback.get()) cancelBleLinkAction()
                if (!peer.needsLink) hotspotJoinOrchestrator.releaseJoinedNetworkIfTarget(peer, immediate = true)
            },
        ) { opId, sink ->
            var enteredRunPeerSend = false
            var preparingError: String? = null
            try {
                txClient.use { client ->
                    try {
                        val sendItems = resolveUriSendItems(appContext, uris, sink)
                        val sRun = AppI18n.current()
                        if (sink.isCancelled()) {
                            return@use OperationRunOutcome(message = sRun.format(Str.SENDING_CANCELLED, peerName))
                        }
                        if (sendItems.isEmpty()) {
                            val nothingMsg = sRun.format(Str.NOTHING_TO_SEND, peerName)
                            preparingError = nothingMsg
                            return@use OperationRunOutcome(message = nothingMsg)
                        }
                        enteredRunPeerSend = true
                        val res = runPeerSend(peer, sendItems, client, sink, bleFallback) { operationRegistry.cancel(opId) }
                        formatPeerSendOutcome(peerName, res, sink.isCancelled())
                    } catch (e: PeerTransferException) {
                        if (sink.isCancelled()) {
                            OperationRunOutcome(message = AppI18n.current().format(Str.SENDING_CANCELLED, peerName))
                        } else {
                            if (!enteredRunPeerSend) preparingError = e.userMessage
                            OperationRunOutcome(message = e.userMessage, errorSummary = e.userMessage)
                        }
                    }
                }
            } catch (e: Exception) {
                if (!enteredRunPeerSend && e !is kotlinx.coroutines.CancellationException) {
                    preparingError = e.message ?: AppI18n.current()[Str.COULD_NOT_READ_SELECTED]
                }
                throw e
            } finally {
                if (!enteredRunPeerSend) {
                    if (peer.needsLink) endBleSendPreparingAction(peerName, preparingError)
                    hotspotJoinOrchestrator.releaseJoinedNetworkIfTarget(peer, immediate = true)
                }
            }
        }
    }

    private suspend fun runPeerSend(
        peer: PeerInfo,
        sendItems: List<PeerSendItem>,
        client: PeerHttpClient,
        sink: ProgressSink,
        bleFallbackActive: AtomicBoolean?,
        onLinkCancel: () -> Unit,
    ): PeerSendResult {
        val engine = PeerTransferEngine(
            client = client,
            senderDeviceNameProvider = { settingsRepository.settings.value.peerDeviceName },
        )
        val files = sendItems.count { !it.isDirectory }
        val bytes = sendItems.sumOf { if (it.isDirectory) 0L else it.size.coerceAtLeast(0L) }
        if (!peer.needsLink) {
            var ok = false
            try {
                val res = PeerSendFallback.sendWithBleFallback(
                    peer = peer,
                    bytes = bytes,
                    isCancelled = { sink.isCancelled() },
                    blePeerAvailable = { hasBleRouteTo(peer) },
                    vpnActive = isVpnActive,
                    lanSend = {
                        engine.send(
                            peer = peer,
                            items = sendItems,
                            sink = sink,
                            conflict = settingsRepository.settings.value.peerConflictPolicy,
                        )
                    },
                    onFallback = {
                        bleFallbackActive?.set(true)
                        beginBleSendAction(PeerPathPolicy.sanitizeDisplayName(peer.name, 64).ifEmpty { peer.host })
                    },
                    bleSend = { lanHttpBlocked ->
                        sendOverNegotiatedLink(peer, sendItems, engine, client, sink, files, bytes, lanHttpBlocked, onLinkCancel)
                    },
                )
                ok = !res.cancelled && !sink.isCancelled() && res.errors.isEmpty()
                return res
            } finally {
                hotspotJoinOrchestrator.releaseJoinedNetworkIfTarget(peer, immediate = !ok)
            }
        }
        return sendOverNegotiatedLink(peer, sendItems, engine, client, sink, files, bytes, lanHttpBlocked = false, onLinkCancel)
    }

    private suspend fun sendOverNegotiatedLink(
        peer: PeerInfo,
        sendItems: List<PeerSendItem>,
        engine: PeerTransferEngine,
        client: PeerHttpClient,
        sink: ProgressSink,
        files: Int,
        bytes: Long,
        lanHttpBlocked: Boolean,
        onLinkCancel: () -> Unit,
    ): PeerSendResult {
        val link = negotiateBleLink(peer, files, bytes, lanHttpBlocked)
        var ok = false
        setLinkSendAbort(onLinkCancel)
        try {
            val direct = link.directSend
            val res = if (direct != null) {
                direct(sendItems, sink)
            } else {
                val uiSink = linkProgressSink(sink)
                val name = PeerPathPolicy.sanitizeDisplayName(link.peer.name, 64)
                    .ifEmpty { AppI18n.current()[Str.THE_IPHONE] }
                ReannounceRetry.run(
                    initial = link.peer,
                    reannounces = link.reannounces,
                    abortActive = { client.cancelActive() },
                    isCancelled = { sink.isCancelled() },
                    onWaiting = { linkPhase(AppI18n.current().format(Str.WAITING_FOR_PEER_OPEN_FILES, name)) },
                    onRetry = { linkPhase(AppI18n.current().format(Str.SENDING_TO_ELLIPSIS, name)) },
                ) { target, onSessionStarted ->
                    engine.send(
                        peer = target,
                        items = sendItems,
                        sink = uiSink,
                        conflict = settingsRepository.settings.value.peerConflictPolicy,
                        onSessionStarted = { onSessionStarted() },
                    )
                }
            }
            ok = !res.cancelled && !sink.isCancelled() && res.errors.isEmpty()
            return res
        } finally {
            setLinkSendAbort(null)
            link.teardown(ok)
        }
    }

    private fun resolveUriSendItems(
        appContext: Context,
        uris: List<Uri>,
        sink: ProgressSink,
    ): List<PeerSendItem> {
        val resolver = appContext.contentResolver
        val usedNames = HashSet<String>()
        val items = ArrayList<PeerSendItem>(uris.size)

        for (uri in uris) {
            if (sink.isCancelled()) break
            var rawName: String? = null
            var knownSize = -1L
            var lastMod = 0L

            runCatching {
                resolver.query(
                    uri,
                    arrayOf(
                        OpenableColumns.DISPLAY_NAME,
                        OpenableColumns.SIZE,
                        DocumentsContract.Document.COLUMN_LAST_MODIFIED,
                    ),
                    null,
                    null,
                    null,
                )?.use { c ->
                    if (c.moveToFirst()) {
                        val nameIdx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                        if (nameIdx >= 0 && !c.isNull(nameIdx)) rawName = c.getString(nameIdx)
                        val sizeIdx = c.getColumnIndex(OpenableColumns.SIZE)
                        if (sizeIdx >= 0 && !c.isNull(sizeIdx)) knownSize = c.getLong(sizeIdx)
                        val modIdx = c.getColumnIndex(DocumentsContract.Document.COLUMN_LAST_MODIFIED)
                        if (modIdx >= 0 && !c.isNull(modIdx)) lastMod = c.getLong(modIdx)
                    }
                }
            }

            if (knownSize < 0L) {
                knownSize = runCatching {
                    resolver.openAssetFileDescriptor(uri, "r")?.use { afd -> afd.length } ?: -1L
                }.getOrDefault(-1L)
            }
            if (knownSize < 0L) {
                knownSize = resolver.openInputStream(uri)?.use { stream ->
                    val buf = ByteArray(64 * 1024)
                    var total = 0L
                    while (true) {
                        if (sink.isCancelled()) return emptyList()
                        val n = stream.read(buf)
                        if (n < 0) break
                        total += n
                    }
                    total
                } ?: throw FileNotFoundException(AppI18n.current()[Str.CANNOT_OPEN_DOCUMENT])
            }

            val fallbackName = uri.lastPathSegment?.substringAfterLast('/')?.substringAfterLast(':').orEmpty()
            val cleaned = (rawName ?: fallbackName)
                .replace('\u0000', '_')
                .replace('/', '_')
                .replace('\\', '_')
                .trim()
                .ifEmpty { "file" }
            val validated = if (PathUtils.validateName(cleaned) is NameValidation.Valid) cleaned else "file"
            val uniqueRelName = PathUtils.uniqueName(validated, usedNames, isDirectory = false)
            usedNames.add(uniqueRelName)

            items.add(
                PeerSendItem(
                    relPath = uniqueRelName,
                    size = knownSize.coerceAtLeast(0L),
                    mtime = if (lastMod > 0L) lastMod else System.currentTimeMillis(),
                    isDirectory = false,
                    open = {
                        resolver.openInputStream(uri)
                            ?: throw FileNotFoundException(AppI18n.current().format(Str.CANNOT_OPEN_ITEM, uniqueRelName))
                    },
                ),
            )
        }
        return items
    }

    private fun formatPeerSendOutcome(
        peerName: String,
        res: PeerSendResult,
        cancelled: Boolean,
    ): OperationRunOutcome {
        val s = AppI18n.current()
        if (cancelled || res.cancelled) {
            return OperationRunOutcome(message = s.format(Str.SENDING_CANCELLED, peerName))
        }
        val summary = buildString {
            when {
                res.files > 0 -> append(s.format(Str.SENT_FILES_TO, s.filesCount(res.files), peerName))
                res.dirs > 0 -> append(s.format(Str.SENT_FOLDERS_TO, s.foldersCount(res.dirs), peerName))
                else -> append(s.format(Str.SENT_ZERO_FILES_TO, peerName))
            }
            if (res.skipped > 0) append(s.format(Str.SKIPPED_SUFFIX, res.skipped))
        }
        return OperationRunOutcome(message = summary)
    }
}
