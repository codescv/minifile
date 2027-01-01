package com.minifile.explorer.bridge

import com.getcapacitor.JSArray
import com.getcapacitor.JSObject
import com.minifile.explorer.core.gallery.GalleryGroupBy
import com.minifile.explorer.core.gallery.GridDensity
import com.minifile.explorer.core.gallery.MediaExportFormat
import com.minifile.explorer.core.gallery.MediaItem
import com.minifile.explorer.core.gallery.MediaItemFlags
import com.minifile.explorer.core.gallery.MediaKind
import com.minifile.explorer.core.gallery.SectionKind
import com.minifile.explorer.core.gallery.SubfolderChipInfo
import com.minifile.explorer.core.gallery.TimelineSection
import com.minifile.explorer.core.gdrive.WorkspaceExportFormat
import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.AppLanguage
import com.minifile.explorer.core.i18n.ResolvedLanguage
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.core.icloud.ICloudFileSystem
import com.minifile.explorer.core.icloud.ICloudRegion
import com.minifile.explorer.core.icloud.ICloudServerBookmark
import com.minifile.explorer.core.icloud.TrustedPhoneNumber
import com.minifile.explorer.core.model.AppSettings
import com.minifile.explorer.core.model.Favorite
import com.minifile.explorer.core.model.FtpServerBookmark
import com.minifile.explorer.core.model.GDriveServerBookmark
import com.minifile.explorer.core.model.OperationProgress
import com.minifile.explorer.core.model.SortField
import com.minifile.explorer.core.model.SortSpec
import com.minifile.explorer.core.model.ThemeMode
import com.minifile.explorer.core.model.ViewMode
import com.minifile.explorer.core.ops.BomKind
import com.minifile.explorer.core.ops.LineEnding
import com.minifile.explorer.core.ops.ZipArchiver
import com.minifile.explorer.core.ops.ZipEntryInfo
import com.minifile.explorer.core.peer.PeerConflictPolicy
import com.minifile.explorer.core.peer.PeerInfo
import com.minifile.explorer.core.peer.PeerSource
import com.minifile.explorer.core.qr.QrCodeGenerator
import com.minifile.explorer.core.vfs.PathUtils
import com.minifile.explorer.core.vfs.VfsNode
import com.minifile.explorer.core.vfs.VfsPath
import com.minifile.explorer.core.vfs.Volume
import com.minifile.explorer.data.gdrive.GDriveSignInState
import com.minifile.explorer.data.icloud.ICloud2FAMode
import com.minifile.explorer.data.icloud.ICloudSignInState
import com.minifile.explorer.data.share.SaveSharedUiState
import com.minifile.explorer.data.share.ShareQuickDestination
import com.minifile.explorer.data.update.UpdateUiState
import com.minifile.explorer.service.BleAvailability
import com.minifile.explorer.service.BleLinkUiState
import com.minifile.explorer.service.FtpServerState
import com.minifile.explorer.service.HotspotState
import com.minifile.explorer.service.HttpServerState
import com.minifile.explorer.service.IncomingBleRequest
import com.minifile.explorer.service.JoinUiState
import com.minifile.explorer.service.OperationCompletionEvent
import org.json.JSONArray
import org.json.JSONObject
import java.util.Base64

/**
 * Canonical Capacitor 8 JSObject <-> Kotlin core/DTO serializers matching
 * `packages/platform/src/contracts.ts` and verified against
 * `packages/platform/test/fixtures/bridge-golden.json`.
 *
 * SECURITY INVARIANT:
 * Passwords, OAuth tokens, client secrets, and hotspot passphrases NEVER appear in any
 * serialized DTO (snapshots, settings, or events). Hotspot QR codes are emitted strictly
 * as packed 1-bit-per-module [QrMatrixDto] bitmaps.
 */
object BridgeJson {

    /**
     * Complete §5.2 bridge non-logging lists matching `contracts.ts`.
     */
    val SENSITIVE_METHODS: Set<String> = setOf(
        "saveFtpServer",
        "testFtpConnection",
        "gdriveStartBrowserSignIn",
        "gdriveSubmitPastedToken",
        "icloudStartSignIn",
        "icloudSubmit2FA",
        "updateSettings",
        "saveIosHotspotCredentials",
        "startHotspotDirect",
        "getTransferSnapshot",
        "handleQrPayload",
        "scanQrCode",
        "addPeerByAddress",
        "readTextFile",
        "saveTextFile",
        "saveTextFileAs",
        "sendAndroidFeedbackEmail",
        "revealLocalFtpPassword",
        "revealHotspotPassword",
    )

    val SENSITIVE_EVENTS: Set<String> = setOf(
        "hotspotStateChanged",
        "joinStateChanged",
        "bleLinkUiChanged",
        "gdriveSignInState",
        "icloudSignInState",
    )

    fun toJSObject(obj: JSONObject): JSObject = JSObject(obj.toString())

    fun workspaceExportFormat(fmt: WorkspaceExportFormat): JSONObject = JSONObject().apply {
        put("id", fmt.id)
        put("label", fmt.label)
        put("mimeType", fmt.mimeType)
        put("fileExtension", fmt.fileExtension)
    }

    fun vfsNode(
        node: VfsNode,
        streamToken: MiniFileStreamToken? = null,
        showThumbnails: Boolean = true,
        exportFormats: List<WorkspaceExportFormat> = emptyList(),
    ): JSONObject = JSONObject().apply {
        val serialized = node.path.serialize()
        put("path", serialized)
        put("name", node.name)
        put("isDirectory", node.isDirectory)
        put("size", if (node.isDirectory) -1L else node.size)
        put("lastModifiedMs", node.lastModified)
        put("mimeType", node.resolvedMimeType)
        put("isHidden", node.isHidden)
        put("canRead", node.canRead)
        put("canWrite", node.canWrite)
        put("isSymlink", node.isSymlink)
        if (node.symlinkTarget != null) {
            put("symlinkTarget", node.symlinkTarget)
        }
        put("childCount", node.childCount)
        put("hasNomedia", node.hasNomedia)
        if (node.posixPermissions != null) {
            put("posixPermissions", node.posixPermissions)
        }
        if (showThumbnails && streamToken != null && !node.isDirectory) {
            val mime = node.resolvedMimeType
            if (mime.startsWith("image/") || mime.startsWith("video/")) {
                put("thumbToken", streamToken.seal(StreamTokenKind.THUMB, serialized, node.lastModified))
            }
        }
        if (exportFormats.isNotEmpty()) {
            put("exportFormats", JSONArray().apply { exportFormats.forEach { put(workspaceExportFormat(it)) } })
        }
    }

    fun volume(vol: Volume): JSONObject = JSONObject().apply {
        put("id", vol.id)
        put("name", vol.name)
        put("kind", vol.kind.name)
        put("rootPath", vol.root?.serialize() ?: JSONObject.NULL)
        put("totalBytes", vol.totalBytes)
        put("freeBytes", vol.freeBytes)
        put("isMounted", vol.isMounted)
        put("needsGrant", vol.needsSafGrant)
        if (vol.subtitle != null) {
            put("subtitle", vol.subtitle)
        }
    }

    fun favorite(fav: Favorite): JSONObject = JSONObject().apply {
        put("id", fav.id)
        put("name", fav.name)
        put("path", fav.path.serialize())
        put("isDirectory", fav.isDirectory)
        put("createdAtMs", fav.createdAt)
        put("lastUsedAtMs", fav.lastUsedAt)
        put("order", fav.order)
        if (fav.color != null) {
            put("color", fav.color)
        }
    }

    fun ftpServerBookmark(b: FtpServerBookmark): JSONObject = JSONObject().apply {
        put("id", b.id)
        put("kind", "ftp")
        put("name", b.name)
        put("displayUrl", b.displayUrl)
        put("rootPath", b.rootPath.serialize())
        put("createdAtMs", b.createdAt)
        put("host", b.host)
        put("port", b.port)
        put("anonymous", b.anonymous)
        put("username", b.username)
        put("hasPassword", !b.anonymous && b.password.isNotEmpty())
        put("useUTF8", b.useUTF8)
        put("initialPath", b.initialPath)
    }

    fun gdriveServerBookmark(b: GDriveServerBookmark): JSONObject = JSONObject().apply {
        put("id", b.id)
        put("kind", "gdrive")
        put("name", b.name)
        put("displayUrl", b.displayUrl)
        put("rootPath", b.rootPath.serialize())
        put("createdAtMs", b.createdAt)
        put("initialPath", b.initialPath)
        put("email", b.email)
        put("authMode", b.authMode.name)
        if (b.accountName.isNotEmpty()) {
            put("accountName", b.accountName)
        }
        if (b.clientId.isNotEmpty()) {
            put("clientId", b.clientId)
        }
        put("hasClientSecret", b.clientSecret.isNotEmpty())
    }

    fun icloudServerBookmark(b: ICloudServerBookmark): JSONObject = JSONObject().apply {
        put("id", b.id)
        put("kind", "icloud")
        put("name", b.name)
        put("displayUrl", b.displayUrl)
        put("rootPath", b.rootPath.serialize())
        put("createdAtMs", b.createdAt)
        put("appleId", b.appleId)
        put(
            "region",
            when (b.region) {
                ICloudRegion.AUTO -> "AUTO"
                ICloudRegion.GLOBAL -> "GLOBAL"
                ICloudRegion.CHINA_MAINLAND -> "CHINA"
            },
        )
        put("isChinaMainland", b.isChinaMainland)
    }

    fun trustedPhone(p: TrustedPhoneNumber): JSONObject = JSONObject().apply {
        put("id", p.id)
        put("numberWithDialCode", p.numberWithDialCode)
        if (!p.pushMode.isNullOrBlank()) {
            put("pushMode", p.pushMode)
        }
    }

    fun gdriveSignInState(state: GDriveSignInState): JSONObject = JSONObject().apply {
        when (state) {
            GDriveSignInState.Idle -> put("phase", "IDLE")
            is GDriveSignInState.WaitingForBrowser -> {
                put("phase", "WAITING_FOR_BROWSER")
                put("authUrl", state.authUrl)
            }
            GDriveSignInState.Exchanging -> put("phase", "VERIFYING")
            is GDriveSignInState.Success -> {
                put("phase", "SUCCESS")
                put("server", gdriveServerBookmark(state.bookmark))
                put("isReauth", state.isReauth)
            }
            is GDriveSignInState.Error -> {
                put("phase", "ERROR")
                put("code", "AUTH_REQUIRED")
                put("message", state.message)
            }
        }
    }

    fun icloudSignInState(state: ICloudSignInState, serverId: String = ""): JSONObject = JSONObject().apply {
        when (state) {
            ICloudSignInState.Idle -> put("phase", "IDLE")
            ICloudSignInState.SigningIn -> put("phase", "SIGNING_IN")
            is ICloudSignInState.Needs2FA -> {
                if (state.mode == ICloud2FAMode.SMS_PICK_PHONE) {
                    put("phase", "SELECT_SMS_PHONE")
                    put("trustedPhones", JSONArray().apply { state.phones.forEach { put(trustedPhone(it)) } })
                } else {
                    put("phase", "NEED_2FA")
                    put("mode", if (state.mode == ICloud2FAMode.SMS_CODE) "SMS" else "PUSH")
                    if (state.maskedHint.isNotBlank()) {
                        put("smsTarget", state.maskedHint)
                    }
                    put("chinaSwitched", state.regionSwitchedToChina)
                    put("trustedPhones", JSONArray().apply { state.phones.forEach { put(trustedPhone(it)) } })
                    if (!state.errorMessage.isNullOrBlank()) {
                        put("error", state.errorMessage)
                    }
                }
            }
            is ICloudSignInState.NeedsPcsApproval -> {
                put("phase", "NEED_PCS_APPROVAL")
                put("serverId", serverId)
                put("service", state.service.name.lowercase())
                if (state.statusMessage.isNotBlank()) {
                    put("message", state.statusMessage)
                }
            }
            is ICloudSignInState.Success -> {
                put("phase", "SUCCESS")
                put("server", icloudServerBookmark(state.bookmark))
                put("isReauth", state.isReauth)
            }
            is ICloudSignInState.Error -> {
                put("phase", "ERROR")
                put("code", "AUTH_REQUIRED")
                put("message", state.message)
            }
        }
    }

    fun incomingShareState(
        state: SaveSharedUiState,
        quickDestinations: List<ShareQuickDestination>,
    ): JSONObject = JSONObject().apply {
        put("sessionId", state.sessionId)
        put(
            "items",
            JSONArray().apply {
                for (item in state.items) {
                    put(
                        JSONObject().apply {
                            put("id", item.id)
                            put("name", item.originalName)
                            put("editedName", item.editedName)
                            put("size", item.sizeBytes)
                            put("isDirectory", false)
                            put("mimeType", item.mimeType)
                            if (item.isTextSnippet) put("isTextSnippet", true)
                        },
                    )
                }
            },
        )
        put("skippedUnsafeCount", state.skippedUnsafeCount)
        put("defaultDestinationPath", state.selectedDestination.serialize())
        put("defaultDestinationLabel", state.selectedDestinationLabel)
        put(
            "quickDestinations",
            JSONArray().apply {
                for (qd in quickDestinations) {
                    put(
                        JSONObject().apply {
                            put("id", qd.id)
                            put("label", qd.label)
                            put("path", qd.path.serialize())
                            put("kind", qd.kind.name)
                        },
                    )
                }
            },
        )
    }

    fun sortSpec(sort: SortSpec): JSONObject = JSONObject().apply {
        put("by", sort.by.name)
        put("ascending", sort.ascending)
        put("foldersFirst", sort.foldersFirst)
    }

    fun parseSortSpec(obj: JSONObject?, fallback: SortSpec = SortSpec()): SortSpec {
        if (obj == null) return fallback
        val by = obj.optString("by", "").let { raw ->
            SortField.entries.firstOrNull { it.name.equals(raw, ignoreCase = true) }
        } ?: fallback.by
        val ascending = if (obj.has("ascending")) obj.optBoolean("ascending", fallback.ascending) else fallback.ascending
        val foldersFirst = if (obj.has("foldersFirst")) obj.optBoolean("foldersFirst", fallback.foldersFirst) else fallback.foldersFirst
        return SortSpec(by = by, ascending = ascending, foldersFirst = foldersFirst)
    }

    fun zipEntry(entry: ZipEntryInfo): JSONObject = JSONObject().apply {
        put("name", entry.name)
        put("isDirectory", entry.isDirectory)
        put("size", entry.size)
        put("compressedSize", entry.compressedSize)
        put("lastModifiedMs", entry.lastModified)
        put("isSafe", !entry.isSymlink && ZipArchiver.sanitizeEntrySegments(entry.name) != null)
    }

    fun galleryItem(
        item: MediaItem,
        streamToken: MiniFileStreamToken,
        canWrite: Boolean = item.path !is VfsPath.ICloud || ICloudFileSystem.isDrivePath(item.path),
    ): JSONObject = JSONObject().apply {
        val serialized = item.path.serialize()
        put("mediaId", streamToken.seal(StreamTokenKind.THUMB, serialized, item.modifiedMs))
        put("path", serialized)
        put("name", item.name)
        put("kind", item.kind.name)
        put("mime", item.mime)
        put("sizeBytes", item.sizeBytes)
        put("bestDateMs", item.bestDateMs)
        put("modifiedMs", item.modifiedMs)
        put("width", item.width)
        put("height", item.height)
        put("orientation", item.orientation)
        put("durationMs", item.durationMs)
        if (item.bucketDir.isNotBlank()) {
            put("bucketDir", item.bucketDir)
        }
        val g = item.geo
        if (g != null && g.isValid) {
            put(
                "geo",
                JSONObject().apply {
                    put("lat", g.lat)
                    put("lon", g.lon)
                },
            )
        }
        put(
            "flags",
            JSONObject().apply {
                put("livePhoto", item.hasFlag(MediaItemFlags.MOTION_OR_LIVE))
                put("hdr", item.hasFlag(MediaItemFlags.HDR))
                put("slowMo", false)
                put("edited", false)
                put("favorite", false)
                put("hiddenByNomedia", item.hasFlag(MediaItemFlags.HIDDEN_BY_NOMEDIA))
            },
        )
        put("canWrite", canWrite)
    }

    fun timelineSection(sec: TimelineSection, startIndex: Int): JSONObject = JSONObject().apply {
        put("id", sec.id)
        val resolvedTitle = when (sec.kind) {
            SectionKind.TODAY -> sec.titleHint.ifBlank { AppI18n.current()[Str.GALLERY_TODAY] }
            SectionKind.YESTERDAY -> sec.titleHint.ifBlank { AppI18n.current()[Str.GALLERY_YESTERDAY] }
            SectionKind.NO_LOCATION -> sec.titleHint.ifBlank { AppI18n.current()[Str.GALLERY_NO_LOCATION] }
            else -> sec.titleHint.ifBlank { sec.id }
        }
        put("title", resolvedTitle)
        if (!sec.subtitleHint.isNullOrBlank()) {
            put("subtitle", sec.subtitleHint)
        }
        sec.placeCluster?.id?.let { put("placeClusterId", it) }
        put("startIndex", startIndex)
        put("count", sec.items.size)
        if (sec.keyEpochMs > 0L) {
            put("dateMs", sec.keyEpochMs)
        }
    }

    fun subfolderChip(chip: SubfolderChipInfo): JSONObject = JSONObject().apply {
        put("name", chip.name)
        put("path", chip.path.serialize())
    }

    /** Packs a QR code matrix into row-major MSB-first base64 (`QrMatrixDto`). */
    fun qrMatrix(matrix: QrCodeGenerator.QrMatrix): JSONObject {
        val size = matrix.size
        val totalBits = size * size
        val bytes = ByteArray((totalBits + 7) / 8)
        var bitIdx = 0
        for (y in 0 until size) {
            for (x in 0 until size) {
                if (matrix[x, y]) {
                    bytes[bitIdx ushr 3] = (bytes[bitIdx ushr 3].toInt() or (1 shl (7 - (bitIdx and 7)))).toByte()
                }
                bitIdx++
            }
        }
        return JSONObject().apply {
            put("size", size)
            put("bitsBase64", Base64.getEncoder().encodeToString(bytes))
        }
    }

    fun encodeQrMatrix(payload: String): JSONObject? =
        runCatching { qrMatrix(QrCodeGenerator.encode(payload)) }.getOrNull()

    fun peerInfo(p: PeerInfo): JSONObject = JSONObject().apply {
        put("id", p.id)
        put("name", p.name)
        put("host", p.host)
        put("port", p.port)
        put(
            "source",
            when (p.source) {
                PeerSource.BEACON, PeerSource.PROBE -> "LAN"
                PeerSource.BLE -> "BLE"
                PeerSource.QR -> "QR"
                PeerSource.MANUAL -> "MANUAL"
                PeerSource.ANNOUNCE -> "HOTSPOT"
            },
        )
        if (!p.platform.isNullOrBlank()) {
            put("platform", p.platform)
        }
        put("readOnly", p.readOnly)
        put("isHotspotSubnet", p.source == PeerSource.ANNOUNCE || p.host.startsWith("192.168.49.") || p.host.startsWith("172.20.10."))
        put("bleDirectOnly", p.needsLink)
    }

    fun serverState(
        http: HttpServerState,
        ftp: FtpServerState,
        activeInterfaceBadge: String = "Wi-Fi",
    ): JSONObject = JSONObject().apply {
        put("httpRunning", http.isRunning)
        put("httpStarting", http.isStarting)
        put("httpUrls", JSONArray(http.urls))
        put("httpBoundPort", http.boundPort)
        put("httpUploads", http.uploadsCount)
        put("httpDownloads", http.downloadsCount)
        put("ftpRunning", ftp.isRunning)
        put("ftpStarting", ftp.isStarting)
        put("ftpUrls", JSONArray(ftp.urls))
        put("ftpClients", ftp.activeClients)
        val err = http.lastError ?: ftp.lastError
        if (!err.isNullOrBlank()) {
            put("lastError", err)
        }
        put("activeInterfaceBadge", activeInterfaceBadge)
    }

    fun hotspotState(
        state: HotspotState,
        joinedPeers: List<PeerInfo> = emptyList(),
        wifiQrPayload: String? = null,
        filesQrPayload: String? = null,
        filesOnlyQr: Boolean = false,
    ): JSONObject = JSONObject().apply {
        when (state) {
            HotspotState.Idle -> {
                put("status", "IDLE")
                put("hasPassword", false)
                put("joinedPeers", JSONArray())
            }
            HotspotState.Starting -> {
                put("status", "STARTING")
                put("hasPassword", false)
                put("joinedPeers", JSONArray())
            }
            is HotspotState.Failed -> {
                put("status", "ERROR")
                put("hasPassword", false)
                put("joinedPeers", JSONArray())
                put("error", state.message)
            }
            is HotspotState.Active -> {
                val info = state.info
                put("status", "ACTIVE")
                put("ssid", info.ssid)
                // Password NEVER included in snapshot or events!
                put("hasPassword", info.pass.isNotEmpty())
                if (info.hostIp.isNotEmpty()) {
                    put("hostIp", info.hostIp)
                }
                if (info.httpPort > 0) {
                    put("httpPort", info.httpPort)
                }
                wifiQrPayload?.let(::encodeQrMatrix)?.let { put("wifiQrMatrix", it) }
                filesQrPayload?.let(::encodeQrMatrix)?.let { put("filesQrMatrix", it) }
                info.url?.let { put("browserUrl", it) }
                put("filesOnlyQr", filesOnlyQr)
                put("bridgeActive", false)
                put("hasSavedHotspotPassword", false)
                put("joinedPeers", JSONArray().apply { joinedPeers.forEach { put(peerInfo(it)) } })
            }
        }
    }

    fun incomingConsent(req: IncomingBleRequest, nowMs: Long = System.currentTimeMillis()): JSONObject =
        JSONObject().apply {
            put("requestId", req.requestId.toString())
            put("channel", if (req.viaLan) "LAN" else "BLE")
            put("peerName", req.fromName)
            if (req.os.isNotBlank()) {
                put("platform", req.os)
            }
            put("fileCount", req.files)
            put("totalBytes", req.bytes)
            put("expiresInSeconds", ((req.deadlineMs - nowMs) / 1000L).coerceAtLeast(0L).toInt())
        }

    fun bleLinkUi(ui: BleLinkUiState, qrPayload: String? = null): JSONObject = JSONObject().apply {
        put("peerName", ui.peerName)
        put("phase", ui.phase)
        if ((ui.showQr || ui.qrFallback) && !qrPayload.isNullOrBlank()) {
            encodeQrMatrix(qrPayload)?.let { put("qrMatrix", it) }
        }
        if (ui.progress != null) {
            put("progressFraction", ui.progress.toDouble())
        }
        if (!ui.error.isNullOrBlank()) {
            put("error", ui.error)
        }
        put("canCancel", !ui.finished && ui.error == null)
        put("canDismiss", ui.finished || ui.error != null)
    }

    fun hotspotJoinState(state: JoinUiState): JSONObject = JSONObject().apply {
        when (state) {
            is JoinUiState.Joining -> {
                put("status", "JOINING")
                put("role", "QR_JOIN")
                put("ssid", state.ssid)
                put("hasPassword", state.hasPassword)
                put("message", "Joining ${state.ssid}…")
                put("canFallbackWifi", false)
            }
            is JoinUiState.FindingHost -> {
                put("status", "FINDING")
                put("role", "QR_JOIN")
                put("ssid", state.label)
                put("hasPassword", state.hasPassword)
                put("message", "Searching for Files device on ${state.label}…")
                put("canFallbackWifi", false)
            }
            is JoinUiState.Found -> {
                put("status", "CONNECTED")
                put("role", "QR_JOIN")
                if (!state.ssid.isNullOrBlank()) put("ssid", state.ssid)
                put("hasPassword", state.hasPassword)
                put("peer", peerInfo(state.peer))
                put("message", "Connected to ${state.peer.name}")
                put("canFallbackWifi", false)
            }
            is JoinUiState.Failed -> {
                put("status", "FAILED")
                put("role", "QR_JOIN")
                state.wifiFallback?.ssid?.let { put("ssid", it) }
                put("hasPassword", state.wifiFallback?.password?.isNotEmpty() == true)
                put("message", state.message)
                put("canFallbackWifi", state.wifiFallback != null)
            }
        }
    }

    fun bleAvailabilityWire(avail: BleAvailability): String = when (avail) {
        BleAvailability.READY -> "READY"
        BleAvailability.NO_PERMISSION -> "NO_PERMISSION"
        BleAvailability.BLUETOOTH_OFF -> "BT_OFF"
        BleAvailability.LOCATION_OFF -> "LOCATION_OFF"
        BleAvailability.UNSUPPORTED -> "UNSUPPORTED"
    }

    fun activityLogRows(http: HttpServerState, ftp: FtpServerState, maxRows: Int = 100): JSONArray {
        data class Row(val id: String, val ts: Long, val fmt: String, val proto: String, val ip: String, val summary: String)
        val merged = ArrayList<Row>(http.log.size + ftp.log.size)
        for (h in http.log) {
            merged.add(Row("http-${h.id}", h.timestampMs, h.formattedTime, "HTTP", h.clientIp, h.summary))
        }
        for (f in ftp.log) {
            merged.add(Row("ftp-${f.id}", f.timestampMs, f.formattedTime, "FTP", f.clientIp, f.summary))
        }
        merged.sortByDescending { it.ts }
        val arr = JSONArray()
        for (row in merged.take(maxRows)) {
            arr.put(
                JSONObject().apply {
                    put("id", row.id)
                    put("timestampMs", row.ts)
                    put("formattedTime", row.fmt)
                    put("protocol", row.proto)
                    put("clientIp", row.ip)
                    put("summary", row.summary)
                },
            )
        }
        return arr
    }

    fun operationProgress(op: OperationProgress): JSONObject = JSONObject().apply {
        put("id", op.id)
        put("kind", op.kind.name)
        put("title", op.title)
        put("currentItem", op.currentItem)
        put("processedItems", op.processedItems)
        put("totalItems", op.totalItems)
        put("processedBytes", op.processedBytes)
        put("totalBytes", op.totalBytes)
        put("bytesPerSecond", op.bytesPerSecond)
        put("finished", op.finished)
        put("cancelled", op.cancelled)
        if (!op.errorSummary.isNullOrBlank()) {
            put("errorSummary", op.errorSummary)
        }
        put("unsafeSkipped", op.unsafeSkipped)
    }

    fun operationCompleted(ev: OperationCompletionEvent, canRetry: Boolean): JSONObject = JSONObject().apply {
        put("id", ev.id)
        put("kind", ev.kind.name)
        put("message", ev.snackbarMessage)
        ev.destinationToOpen?.let { put("destinationToOpen", it.serialize()) }
        if (ev.destinationToOpen != null && ev.openLabel.isNotBlank()) {
            put("openLabel", ev.openLabel)
        }
        if (!ev.error.isNullOrBlank()) {
            put("error", ev.error)
        }
        put("canRetry", canRetry)
        ev.reauthGDriveServerId?.let { put("reauthGDriveServerId", it) }
        ev.reauthICloudServerId?.let { put("reauthICloudServerId", it) }
        ev.pcsICloudRequest?.let { (srvId, svc) ->
            put(
                "pcsICloudRequest",
                JSONObject().apply {
                    put("serverId", srvId)
                    put("service", svc.name.lowercase())
                },
            )
        }
    }

    fun apkUpdateState(state: UpdateUiState): JSONObject = JSONObject().apply {
        when (state) {
            UpdateUiState.Idle -> put("phase", "IDLE")
            UpdateUiState.Checking -> put("phase", "CHECKING")
            is UpdateUiState.UpToDate -> {
                put("phase", "UP_TO_DATE")
                put("checkedAtMs", state.checkedAtMs)
            }
            is UpdateUiState.Available -> {
                put("phase", "AVAILABLE")
                put("tagName", state.release.tagName)
                state.release.name?.let { put("releaseName", it) }
                state.release.body?.let { put("body", it) }
                put("assetName", state.asset.name)
                put("assetSizeBytes", state.asset.size)
                put("releasePageUrl", state.release.htmlUrl ?: UpdateUiState.DEFAULT_RELEASE_PAGE)
            }
            is UpdateUiState.Downloading -> {
                put("phase", "DOWNLOADING")
                put("tagName", state.release.tagName)
                put("downloadedBytes", state.downloadedBytes)
                put("totalBytes", state.totalBytes)
                put("speedBytesPerSec", state.speedBytesPerSec)
            }
            is UpdateUiState.Verifying -> {
                put("phase", "VERIFYING")
                put("tagName", state.release.tagName)
            }
            is UpdateUiState.Ready -> {
                put("phase", "READY")
                put("tagName", state.release.tagName)
            }
            is UpdateUiState.Error -> {
                put("phase", "ERROR")
                put("code", state.code.name)
                put("message", state.message)
                put("releasePageUrl", state.releasePageUrl)
            }
        }
    }

    fun dynamicPaletteTokens(t: DynamicPaletteTokens): JSONObject = JSONObject().apply {
        put("bg", t.bg)
        put("surface", t.surface)
        put("surfaceDim", t.surfaceDim)
        put("surfaceBright", t.surfaceBright)
        put("surfaceLowest", t.surfaceLowest)
        put("surfaceLow", t.surfaceLow)
        put("surfaceContainer", t.surfaceContainer)
        put("surfaceHigh", t.surfaceHigh)
        put("surfaceHighest", t.surfaceHighest)
        put("surfaceVariant", t.surfaceVariant)
        put("onSurface", t.onSurface)
        put("onSurfaceVariant", t.onSurfaceVariant)
        put("outline", t.outline)
        put("outlineVariant", t.outlineVariant)
        put("primary", t.primary)
        put("onPrimary", t.onPrimary)
        put("primaryContainer", t.primaryContainer)
        put("onPrimaryContainer", t.onPrimaryContainer)
        put("secondary", t.secondary)
        put("onSecondary", t.onSecondary)
        put("secondaryContainer", t.secondaryContainer)
        put("onSecondaryContainer", t.onSecondaryContainer)
        put("tertiary", t.tertiary)
        put("onTertiary", t.onTertiary)
        put("tertiaryContainer", t.tertiaryContainer)
        put("onTertiaryContainer", t.onTertiaryContainer)
        put("error", t.error)
        put("onError", t.onError)
        put("errorContainer", t.errorContainer)
        put("onErrorContainer", t.onErrorContainer)
    }

    fun dynamicPaletteResponse(resp: DynamicPaletteResponse): JSONObject = JSONObject().apply {
        put("supported", resp.supported)
        if (resp.supported && resp.dark != null) {
            put("dark", dynamicPaletteTokens(resp.dark))
        }
        if (resp.supported && resp.light != null) {
            put("light", dynamicPaletteTokens(resp.light))
        }
    }

    fun unifiedSettings(s: AppSettings): JSONObject = JSONObject().apply {
        put("appLanguage", s.appLanguage.storageValue)
        put(
            "resolvedLanguage",
            when (AppI18n.currentLanguage.value) {
                ResolvedLanguage.ZH -> "zh"
                ResolvedLanguage.JA -> "ja"
                ResolvedLanguage.EN -> "en"
            },
        )
        put("themeMode", s.themeMode.name)
        put("dynamicColor", s.dynamicColor)
        put("showHidden", s.showHidden)
        put("viewMode", s.viewMode.name)
        put("sort", sortSpec(s.sort))
        put("showThumbnails", s.showThumbnails)
        put("confirmOverwrite", s.confirmOverwrite)
        put("openTextInBuiltInEditor", s.openTextInBuiltInEditor)
        put("editorFontSp", s.editorFontSp)
        put("editorWrap", s.editorWrap)
        put("editorLineNumbers", s.editorLineNumbers)
        put("rememberLastFolder", s.rememberLastFolder)
        put("lastFolder", s.lastFolder ?: JSONObject.NULL)
        put("onboardingDone", s.onboardingDone)
        put("favoritePickerSortByRecency", s.favoritePickerSortByRecency)
        // Transfer & Servers (ZERO raw secrets!)
        put("httpPort", s.httpPort)
        put("httpRoot", s.httpRoot ?: JSONObject.NULL)
        put("httpReadOnly", s.httpReadOnly)
        put("hasHttpPin", false)
        put("ftpPort", s.ftpPort)
        put("ftpRoot", s.ftpRoot ?: JSONObject.NULL)
        put("ftpAnonymous", s.ftpAnonymous)
        put("ftpUsername", s.ftpUsername)
        put("hasFtpPassword", s.ftpPassword.isNotEmpty())
        put("ftpReadOnly", s.ftpReadOnly)
        put("ftpPasvStart", s.ftpPasvStart)
        put("ftpPasvEnd", s.ftpPasvEnd)
        put("ftpIdleTimeoutSec", s.ftpIdleTimeoutSec)
        put("ftpKeepScreenOn", s.ftpKeepScreenOn)
        put("peerDeviceId", s.peerDeviceId)
        put("peerDeviceName", s.peerDeviceName)
        put("peerDiscoverable", s.peerDiscoverable)
        put("peerConflictPolicy", s.peerConflictPolicy.name)
        put("peerConfirmReceive", s.peerConfirmReceive)
        // Gallery / Photos
        put("galleryAutoOpenMediaFolders", s.galleryAutoOpenMediaFolders)
        put("galleryShowRecentOnHome", s.galleryShowRecentOnHome)
        put("galleryGroupBy", s.galleryGroupBy.name)
        put("galleryGridDensity", s.galleryGridDensity.name)
        put("galleryVideoSort", "RECENT")
        put("galleryExportFormat", s.galleryExportFormat.name)
        put("galleryRemoveLocationOnExport", s.galleryRemoveLocationOnExport)
        put("galleryIncludeLivePhotoVideo", false)
        put("galleryOnlinePlaceNames", s.galleryOnlinePlaceNames)
        // Diagnostics, Feedback, Android Updates
        put("diagnosticLoggingEnabled", s.diagnosticLoggingEnabled)
        put("agentFeedbackEmail", s.agentFeedbackEmail)
        put("updateAutoCheck", s.updateAutoCheck)
        put("updateIncludePre", s.updateIncludePre)
    }

    fun applySettingsPatch(current: AppSettings, patch: JSONObject?, ftpPassword: String?): AppSettings {
        var next = current
        if (patch != null) {
            if (patch.has("appLanguage")) {
                next = next.copy(appLanguage = AppLanguage.fromStorage(patch.optString("appLanguage")))
            }
            if (patch.has("themeMode")) {
                ThemeMode.entries.firstOrNull { it.name.equals(patch.optString("themeMode"), true) }
                    ?.let { next = next.copy(themeMode = it) }
            }
            if (patch.has("dynamicColor")) next = next.copy(dynamicColor = patch.optBoolean("dynamicColor", next.dynamicColor))
            if (patch.has("showHidden")) next = next.copy(showHidden = patch.optBoolean("showHidden", next.showHidden))
            if (patch.has("viewMode")) {
                ViewMode.entries.firstOrNull { it.name.equals(patch.optString("viewMode"), true) }
                    ?.let { next = next.copy(viewMode = it) }
            }
            if (patch.has("sort")) {
                next = next.copy(sort = parseSortSpec(patch.optJSONObject("sort"), next.sort))
            }
            if (patch.has("showThumbnails")) next = next.copy(showThumbnails = patch.optBoolean("showThumbnails", next.showThumbnails))
            if (patch.has("confirmOverwrite")) next = next.copy(confirmOverwrite = patch.optBoolean("confirmOverwrite", next.confirmOverwrite))
            if (patch.has("openTextInBuiltInEditor")) next = next.copy(openTextInBuiltInEditor = patch.optBoolean("openTextInBuiltInEditor", next.openTextInBuiltInEditor))
            if (patch.has("editorFontSp")) next = next.copy(editorFontSp = patch.optInt("editorFontSp", next.editorFontSp).coerceIn(10, 32))
            if (patch.has("editorWrap")) next = next.copy(editorWrap = patch.optBoolean("editorWrap", next.editorWrap))
            if (patch.has("editorLineNumbers")) next = next.copy(editorLineNumbers = patch.optBoolean("editorLineNumbers", next.editorLineNumbers))
            if (patch.has("rememberLastFolder")) next = next.copy(rememberLastFolder = patch.optBoolean("rememberLastFolder", next.rememberLastFolder))
            if (patch.has("lastFolder")) next = next.copy(lastFolder = if (patch.isNull("lastFolder")) null else patch.optString("lastFolder"))
            if (patch.has("onboardingDone")) next = next.copy(onboardingDone = patch.optBoolean("onboardingDone", next.onboardingDone))
            if (patch.has("favoritePickerSortByRecency")) next = next.copy(favoritePickerSortByRecency = patch.optBoolean("favoritePickerSortByRecency", next.favoritePickerSortByRecency))
            if (patch.has("httpPort")) {
                val p = patch.optInt("httpPort", next.httpPort)
                if (p in 1024..65535) next = next.copy(httpPort = p)
            }
            if (patch.has("httpRoot")) next = next.copy(httpRoot = if (patch.isNull("httpRoot")) null else patch.optString("httpRoot"))
            if (patch.has("httpReadOnly")) next = next.copy(httpReadOnly = patch.optBoolean("httpReadOnly", next.httpReadOnly))
            if (patch.has("ftpPort")) {
                val p = patch.optInt("ftpPort", next.ftpPort)
                if (p in 1024..65535) next = next.copy(ftpPort = p)
            }
            if (patch.has("ftpRoot")) next = next.copy(ftpRoot = if (patch.isNull("ftpRoot")) null else patch.optString("ftpRoot"))
            if (patch.has("ftpAnonymous")) next = next.copy(ftpAnonymous = patch.optBoolean("ftpAnonymous", next.ftpAnonymous))
            if (patch.has("ftpUsername")) next = next.copy(ftpUsername = patch.optString("ftpUsername", next.ftpUsername))
            if (patch.has("ftpReadOnly")) next = next.copy(ftpReadOnly = patch.optBoolean("ftpReadOnly", next.ftpReadOnly))
            if (patch.has("ftpPasvStart")) {
                val s = patch.optInt("ftpPasvStart", next.ftpPasvStart).coerceIn(1024, 65535)
                next = next.copy(ftpPasvStart = s, ftpPasvEnd = next.ftpPasvEnd.coerceAtLeast(s))
            }
            if (patch.has("ftpPasvEnd")) {
                val e = patch.optInt("ftpPasvEnd", next.ftpPasvEnd).coerceIn(next.ftpPasvStart, 65535)
                next = next.copy(ftpPasvEnd = e)
            }
            if (patch.has("ftpIdleTimeoutSec")) {
                next = next.copy(ftpIdleTimeoutSec = patch.optInt("ftpIdleTimeoutSec", next.ftpIdleTimeoutSec).coerceIn(15, 7200))
            }
            if (patch.has("ftpKeepScreenOn")) next = next.copy(ftpKeepScreenOn = patch.optBoolean("ftpKeepScreenOn", next.ftpKeepScreenOn))
            if (patch.has("peerDeviceName")) next = next.copy(peerDeviceName = patch.optString("peerDeviceName", next.peerDeviceName))
            if (patch.has("peerDiscoverable")) next = next.copy(peerDiscoverable = patch.optBoolean("peerDiscoverable", next.peerDiscoverable))
            if (patch.has("peerConflictPolicy")) {
                PeerConflictPolicy.entries.firstOrNull { it.name.equals(patch.optString("peerConflictPolicy"), true) }
                    ?.let { next = next.copy(peerConflictPolicy = it) }
            }
            if (patch.has("peerConfirmReceive")) next = next.copy(peerConfirmReceive = patch.optBoolean("peerConfirmReceive", next.peerConfirmReceive))
            if (patch.has("galleryAutoOpenMediaFolders")) next = next.copy(galleryAutoOpenMediaFolders = patch.optBoolean("galleryAutoOpenMediaFolders", next.galleryAutoOpenMediaFolders))
            if (patch.has("galleryShowRecentOnHome")) next = next.copy(galleryShowRecentOnHome = patch.optBoolean("galleryShowRecentOnHome", next.galleryShowRecentOnHome))
            if (patch.has("galleryGroupBy")) {
                GalleryGroupBy.entries.firstOrNull { it.name.equals(patch.optString("galleryGroupBy"), true) }
                    ?.let { next = next.copy(galleryGroupBy = it) }
            }
            if (patch.has("galleryGridDensity")) {
                GridDensity.entries.firstOrNull { it.name.equals(patch.optString("galleryGridDensity"), true) }
                    ?.let { next = next.copy(galleryGridDensity = it) }
            }
            if (patch.has("galleryExportFormat")) {
                MediaExportFormat.entries.firstOrNull { it.name.equals(patch.optString("galleryExportFormat"), true) }
                    ?.let { next = next.copy(galleryExportFormat = it) }
            }
            if (patch.has("galleryRemoveLocationOnExport")) next = next.copy(galleryRemoveLocationOnExport = patch.optBoolean("galleryRemoveLocationOnExport", next.galleryRemoveLocationOnExport))
            if (patch.has("galleryOnlinePlaceNames")) next = next.copy(galleryOnlinePlaceNames = patch.optBoolean("galleryOnlinePlaceNames", next.galleryOnlinePlaceNames))
            if (patch.has("diagnosticLoggingEnabled")) next = next.copy(diagnosticLoggingEnabled = patch.optBoolean("diagnosticLoggingEnabled", next.diagnosticLoggingEnabled))
            if (patch.has("agentFeedbackEmail")) next = next.copy(agentFeedbackEmail = patch.optString("agentFeedbackEmail", next.agentFeedbackEmail))
            if (patch.has("updateAutoCheck")) next = next.copy(updateAutoCheck = patch.optBoolean("updateAutoCheck", next.updateAutoCheck))
            if (patch.has("updateIncludePre")) next = next.copy(updateIncludePre = patch.optBoolean("updateIncludePre", next.updateIncludePre))
        }
        if (ftpPassword != null) {
            next = next.copy(ftpPassword = ftpPassword)
        }
        return next
    }

    fun platformCapabilitiesAndroid(
        appVersion: String,
        buildNumber: Int,
        hasDynamicColor: Boolean,
        signingSha1: String,
        packageName: String,
        useNativeVideoPlayer: Boolean = false,
    ): JSONObject = JSONObject().apply {
        put("platform", "android")
        put("appVersion", appVersion)
        put("buildNumber", buildNumber)
        put("hasAllFilesAccessFlow", true)
        put("hasSafVolumeMount", true)
        put("hasIosExternalFolderMount", false)
        put("hasPhotoKitLibrary", false)
        put("hasMediaStoreGallery", true)
        put("hasNomediaTools", true)
        put("hasAndroidApkUpdater", true)
        put("hasPassiveWebOta", true)
        put("hasNativeFeedbackSheet", false)
        put("hasAndroidAccountGDrive", true)
        put("hasIosPersonalHotspotSetup", false)
        put("hasAndroidLohsHotspot", true)
        put("hasHttpPinAuth", false)
        put("hasPdfTextSearch", false)
        put("hasNativePdfQuickLook", false)
        put("hasLivePhotoVideoOption", false)
        put("hasDynamicColor", hasDynamicColor)
        put("useNativeVideoPlayer", useNativeVideoPlayer)
        put("signingSha1", signingSha1)
        put("packageName", packageName)
    }

    fun lineEndingWire(eol: LineEnding): String = when (eol) {
        LineEnding.CRLF -> "CRLF"
        LineEnding.LF, LineEnding.CR -> "LF"
    }

    fun parseLineEnding(raw: String?): LineEnding = when (raw?.uppercase()) {
        "CRLF" -> LineEnding.CRLF
        else -> LineEnding.LF
    }

    fun parseBomKind(raw: String?): BomKind =
        BomKind.entries.firstOrNull { it.name.equals(raw, ignoreCase = true) } ?: BomKind.NONE

    fun toJSArray(arr: JSONArray): JSArray = JSArray(arr.toString())
}
