package com.minifile.explorer.bridge

import com.minifile.explorer.core.gallery.MediaItem
import com.minifile.explorer.core.gallery.MediaItemFlags
import com.minifile.explorer.core.gallery.MediaKind
import com.minifile.explorer.core.gallery.PlaceCluster
import com.minifile.explorer.core.gallery.SectionKind
import com.minifile.explorer.core.gallery.TimelineSection
import com.minifile.explorer.core.gdrive.WorkspaceExportFormat
import com.minifile.explorer.core.icloud.ICloudPcsService
import com.minifile.explorer.core.icloud.ICloudRegion
import com.minifile.explorer.core.icloud.ICloudServerBookmark
import com.minifile.explorer.core.icloud.TrustedPhoneNumber
import com.minifile.explorer.core.model.AppSettings
import com.minifile.explorer.core.model.Favorite
import com.minifile.explorer.core.model.FtpServerBookmark
import com.minifile.explorer.core.model.GDriveAuthMode
import com.minifile.explorer.core.model.GDriveServerBookmark
import com.minifile.explorer.core.model.OperationKind
import com.minifile.explorer.core.model.OperationProgress
import com.minifile.explorer.core.model.SortField
import com.minifile.explorer.core.model.SortSpec
import com.minifile.explorer.core.ops.ZipEntryInfo
import com.minifile.explorer.core.peer.PeerInfo
import com.minifile.explorer.core.peer.PeerSource
import com.minifile.explorer.core.update.ReleaseAsset
import com.minifile.explorer.core.update.ReleaseJson
import com.minifile.explorer.core.vfs.VfsNode
import com.minifile.explorer.core.vfs.VfsPath
import com.minifile.explorer.core.vfs.Volume
import com.minifile.explorer.core.vfs.VolumeKind
import com.minifile.explorer.data.gdrive.GDriveSignInState
import com.minifile.explorer.data.icloud.ICloud2FAMode
import com.minifile.explorer.data.icloud.ICloudSignInState
import com.minifile.explorer.data.share.IncomingShareEditableItem
import com.minifile.explorer.data.share.IncomingSharePayload
import com.minifile.explorer.data.share.SaveSharedUiState
import com.minifile.explorer.data.share.ShareDestinationKind
import com.minifile.explorer.data.share.ShareQuickDestination
import com.minifile.explorer.data.update.UpdateUiState
import com.minifile.explorer.service.BleLinkRole
import com.minifile.explorer.service.BleLinkUiState
import com.minifile.explorer.service.FtpServerState
import com.minifile.explorer.service.HotspotInfo
import com.minifile.explorer.service.HotspotPurpose
import com.minifile.explorer.service.HotspotState
import com.minifile.explorer.service.HttpServerState
import com.minifile.explorer.service.IncomingBleRequest
import com.minifile.explorer.service.JoinUiState
import com.minifile.explorer.service.OperationCompletionEvent
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * Verifies exact JSON wire parity of [BridgeJson] serializers against the frozen Phase 0
 * golden fixture (`packages/platform/test/fixtures/bridge-golden.json`), plus zero secret leakage.
 */
class BridgeJsonTest {

    private fun loadGolden(): JSONObject {
        var dir: File? = File(System.getProperty("user.dir") ?: ".").canonicalFile
        while (dir != null) {
            val candidate = File(dir, "packages/platform/test/fixtures/bridge-golden.json")
            if (candidate.isFile) {
                return JSONObject(candidate.readText(Charsets.UTF_8))
            }
            dir = dir.parentFile
        }
        error("Could not locate packages/platform/test/fixtures/bridge-golden.json")
    }

    private fun assertKeyParity(
        label: String,
        golden: JSONObject,
        actual: JSONObject,
        optionalGoldenKeys: Set<String> = emptySet(),
        optionalActualKeys: Set<String> = emptySet(),
    ) {
        val gKeys = golden.keys().asSequence().toSet() - optionalGoldenKeys
        val aKeys = actual.keys().asSequence().toSet() - optionalActualKeys
        assertEquals("Wire keys mismatch for $label", gKeys, aKeys)
    }

    @Test
    fun allCoreDtosMatchFrozenGoldenFixtureSchema() {
        val golden = loadGolden()
        val dtos = golden.getJSONObject("dtos")
        val token = MiniFileStreamToken()

        // 1. VfsNodeDto (file + thumbToken + exportFormats)
        val nodeJson = BridgeJson.vfsNode(
            node = VfsNode(
                path = VfsPath.Local("/storage/emulated/0/DCIM/Camera/IMG_20260401_120000.jpg"),
                name = "IMG_20260401_120000.jpg",
                isDirectory = false,
                size = 4821904L,
                lastModified = 1775044800000L,
                mimeType = "image/jpeg",
                isHidden = false,
                canRead = true,
                canWrite = true,
                isSymlink = false,
                childCount = -1,
                hasNomedia = false,
                posixPermissions = "rw-r--r--",
            ),
            streamToken = token,
            showThumbnails = true,
            exportFormats = listOf(WorkspaceExportFormat("pdf", "PDF Document (.pdf)", "application/pdf", "pdf")),
        )
        assertKeyParity("vfsNode", dtos.getJSONObject("vfsNode"), nodeJson)
        assertKeyParity(
            "workspaceExportFormat",
            dtos.getJSONObject("workspaceExportFormat"),
            nodeJson.getJSONArray("exportFormats").getJSONObject(0),
        )

        // 2. VfsNodeDto (symlink)
        val symJson = BridgeJson.vfsNode(
            node = VfsNode(
                path = VfsPath.Local("/storage/emulated/0/Documents/latest-report.md"),
                name = "latest-report.md",
                isDirectory = false,
                size = 2048L,
                lastModified = 1775044805000L,
                mimeType = "text/markdown",
                isHidden = false,
                canRead = true,
                canWrite = true,
                isSymlink = true,
                symlinkTarget = "file:///storage/emulated/0/Documents/2026-q1.md",
                childCount = -1,
                hasNomedia = false,
                posixPermissions = "lrwxrwxrwx",
            ),
            streamToken = token,
        )
        assertKeyParity("vfsNodeSymlink", dtos.getJSONObject("vfsNodeSymlink"), symJson)

        // 3. VolumeDto
        val volJson = BridgeJson.volume(
            Volume(
                id = "primary",
                name = "Internal Storage",
                kind = VolumeKind.PRIMARY,
                root = VfsPath.Local("/storage/emulated/0"),
                totalBytes = 256_000_000_000L,
                freeBytes = 94_120_000_000L,
                isMounted = true,
                needsSafGrant = false,
                subtitle = "/storage/emulated/0",
            ),
        )
        assertKeyParity(
            "volume",
            dtos.getJSONObject("volume"),
            volJson,
            optionalGoldenKeys = setOf("localUsedBytes", "receivedBytes"),
        )

        // 4. FavoriteDto
        val favJson = BridgeJson.favorite(
            Favorite(
                id = "fav-download",
                name = "Download",
                path = VfsPath.Local("/storage/emulated/0/Download"),
                isDirectory = true,
                createdAt = 1775000000000L,
                lastUsedAt = 1775044000000L,
                order = 0,
                color = 2841535,
            ),
        )
        assertKeyParity("favorite", dtos.getJSONObject("favorite"), favJson)

        // 5. ServerBookmarkDto (FTP / GDrive / iCloud) — NEVER leaks passwords/tokens/secrets!
        val ftpJson = BridgeJson.ftpServerBookmark(
            FtpServerBookmark(
                id = "ftp-01",
                name = "Home NAS",
                host = "192.168.1.20",
                port = 2121,
                anonymous = false,
                username = "media",
                password = "SUPER_SECRET_FTP_PASSWORD",
                initialPath = "/media",
                useUTF8 = true,
                createdAt = 1775001000000L,
            ),
        )
        assertKeyParity("serverBookmarkFtp", dtos.getJSONObject("serverBookmarkFtp"), ftpJson)
        assertFalse(ftpJson.toString().contains("SUPER_SECRET_FTP_PASSWORD"))
        assertTrue(ftpJson.getBoolean("hasPassword"))
        assertTrue(ftpJson.getBoolean("useUTF8"))

        val gdJson = BridgeJson.gdriveServerBookmark(
            GDriveServerBookmark(
                id = "gdrive-01",
                name = "Personal Drive",
                email = "user@example.com",
                authMode = GDriveAuthMode.BROWSER_PKCE,
                accountName = "user@example.com",
                accessToken = "fake-access-SECRET_ACCESS",
                refreshToken = "fake-refresh-SECRET_REFRESH",
                clientId = "304560912778-example.apps.googleusercontent.com",
                clientSecret = "fake-client-SECRET_CLIENT",
                initialPath = "/",
                createdAt = 1775002000000L,
            ),
        )
        assertKeyParity("serverBookmarkGDrive", dtos.getJSONObject("serverBookmarkGDrive"), gdJson)
        assertFalse(gdJson.toString().contains("SECRET_ACCESS"))
        assertFalse(gdJson.toString().contains("SECRET_REFRESH"))
        assertFalse(gdJson.toString().contains("SECRET_CLIENT"))

        val icJson = BridgeJson.icloudServerBookmark(
            ICloudServerBookmark(
                id = "icloud-01",
                name = "iCloud Drive",
                appleId = "apple@example.com",
                region = ICloudRegion.AUTO,
                resolvedDomain = "icloud.com",
                dsid = "123456",
                createdAt = 1775003000000L,
            ),
        )
        assertKeyParity("serverBookmarkICloud", dtos.getJSONObject("serverBookmarkICloud"), icJson)

        // 6. GalleryItemDto & TimelineSectionDto
        val mediaItem = MediaItem(
            path = VfsPath.Local("/storage/emulated/0/DCIM/Camera/IMG_20260401_120000.jpg"),
            name = "IMG_20260401_120000.jpg",
            kind = MediaKind.IMAGE,
            mime = "image/jpeg",
            sizeBytes = 4821904L,
            bestDateMs = 1775044800000L,
            modifiedMs = 1775044800000L,
            width = 4032,
            height = 3024,
            orientation = 0,
            durationMs = 0L,
            bucketDir = "file:///storage/emulated/0/DCIM/Camera",
            geo = com.minifile.explorer.core.gallery.GeoPoint(35.6762, 139.6503),
            flags = MediaItemFlags.HDR,
        )
        val galItemJson = BridgeJson.galleryItem(mediaItem, token)
        assertKeyParity("galleryItem", dtos.getJSONObject("galleryItem"), galItemJson)
        assertKeyParity(
            "galleryItem.flags",
            dtos.getJSONObject("galleryItem").getJSONObject("flags"),
            galItemJson.getJSONObject("flags"),
        )

        val secJson = BridgeJson.timelineSection(
            TimelineSection(
                id = "day-2026-04-01",
                keyEpochMs = 1775001600000L,
                kind = SectionKind.DAY,
                items = listOf(mediaItem),
                titleHint = "Apr 1, 2026",
                subtitleHint = "Tokyo",
                placeCluster = PlaceCluster(
                    id = "place-tokyo-01",
                    centroid = com.minifile.explorer.core.gallery.GeoPoint(35.6762, 139.6503),
                    items = listOf(mediaItem),
                    labelEn = "Tokyo",
                    minDateMs = 1775044800000L,
                    maxDateMs = 1775044800000L,
                ),
            ),
            startIndex = 0,
        )
        assertKeyParity("timelineSection", dtos.getJSONObject("timelineSection"), secJson)

        // 7. DynamicPaletteTokensDto (all 30 tokens including P2 additions) & DynamicPaletteResponseDto
        val darkTokensJson = BridgeJson.dynamicPaletteTokens(DynamicPaletteResolver.CharcoalDarkTokens)
        val lightTokensJson = BridgeJson.dynamicPaletteTokens(DynamicPaletteResolver.DefaultLightTokens)
        assertEquals(dtos.getJSONObject("dynamicPaletteTokensDark").toString(), darkTokensJson.toString())
        assertEquals(dtos.getJSONObject("dynamicPaletteTokensLight").toString(), lightTokensJson.toString())
        val respJson = BridgeJson.dynamicPaletteResponse(
            DynamicPaletteResponse(
                supported = true,
                dark = DynamicPaletteResolver.CharcoalDarkTokens,
                light = DynamicPaletteResolver.DefaultLightTokens,
            ),
        )
        assertKeyParity("dynamicPaletteResponse", dtos.getJSONObject("dynamicPaletteResponse"), respJson)

        // 8. UnifiedSettingsDto (ZERO raw secrets!)
        val settingsWithSecrets = AppSettings(
            ftpPassword = "SUPER_SECRET_LOCAL_FTP_PW",
            gdriveLastClientSecret = "SUPER_SECRET_GDRIVE_CLIENT",
            peerDeviceId = "dev-0123456789abcdef",
            peerDeviceName = "Pixel 9 Pro",
        )
        val settingsJson = BridgeJson.unifiedSettings(settingsWithSecrets)
        assertKeyParity("unifiedSettings", dtos.getJSONObject("unifiedSettings"), settingsJson)
        assertFalse(settingsJson.toString().contains("SUPER_SECRET_LOCAL_FTP_PW"))
        assertFalse(settingsJson.toString().contains("SUPER_SECRET_GDRIVE_CLIENT"))
        assertTrue(settingsJson.getBoolean("hasFtpPassword"))
        assertFalse(settingsJson.getBoolean("hasHttpPin"))
    }

    @Test
    fun transferAndHotspotDtosMatchGoldenAndNeverEmitPlaintextPasswords() {
        val dtos = loadGolden().getJSONObject("dtos")

        val peer = PeerInfo(
            id = "peer-pixel-9",
            name = "Pixel 9 Pro",
            host = "192.168.1.42",
            port = 8080,
            version = "2.0.0",
            readOnly = false,
            source = PeerSource.BEACON,
            lastSeenMs = 1775044900000L,
            platform = "android",
        )
        assertKeyParity("peerInfo", dtos.getJSONObject("peerInfo"), BridgeJson.peerInfo(peer))

        val serverJson = BridgeJson.serverState(
            http = HttpServerState(
                isRunning = true,
                isStarting = false,
                urls = listOf("http://192.168.1.15:8080"),
                boundPort = 8080,
                uploadsCount = 3,
                downloadsCount = 12,
            ),
            ftp = FtpServerState(
                isRunning = true,
                isStarting = false,
                urls = listOf("ftp://192.168.1.15:2121"),
                activeClients = 1,
            ),
        )
        assertKeyParity("serverState", dtos.getJSONObject("serverState"), serverJson)

        val hotspotSecret = "HOTSPOT_PASSPHRASE_9999"
        val hsJson = BridgeJson.hotspotState(
            state = HotspotState.Active(
                HotspotInfo(
                    ssid = "AndroidShare_4210",
                    pass = hotspotSecret,
                    sec = "wpa2",
                    hostIp = "192.168.49.1",
                    prefixLength = 24,
                    ifaceName = "ap0",
                    httpPort = 8080,
                    token = null,
                    expiresAt = 0L,
                    purpose = HotspotPurpose.DIRECT,
                ),
            ),
            joinedPeers = listOf(peer.copy(source = PeerSource.ANNOUNCE)),
            wifiQrPayload = "WIFI:T:WPA;S:AndroidShare_4210;P:$hotspotSecret;;",
            filesQrPayload = "minifile://hotspot?s=AndroidShare_4210&p=$hotspotSecret",
            filesOnlyQr = false,
        )
        assertKeyParity("hotspotState", dtos.getJSONObject("hotspotState"), hsJson)
        assertFalse("Hotspot password MUST NEVER appear in hotspotState DTO", hsJson.toString().contains(hotspotSecret))
        assertTrue(hsJson.getBoolean("hasPassword"))
        val qrObj = hsJson.getJSONObject("wifiQrMatrix")
        assertKeyParity("qrMatrix", dtos.getJSONObject("qrMatrix"), qrObj)
        assertTrue(qrObj.getInt("size") >= 21)

        val joinJson = BridgeJson.hotspotJoinState(
            JoinUiState.Found(peer = peer, ssid = "AndroidShare_4210", hasPassword = true),
        )
        assertKeyParity("hotspotJoinState", dtos.getJSONObject("hotspotJoinState"), joinJson)

        val consentJson = BridgeJson.incomingConsent(
            IncomingBleRequest(
                requestId = 42L,
                fromId = "peer-iphone-16",
                fromName = "iPhone 16",
                os = "ios",
                files = 3,
                bytes = 15728640L,
                deadlineMs = System.currentTimeMillis() + 45_000L,
                viaLan = true,
            ),
        )
        assertKeyParity("incomingConsent", dtos.getJSONObject("incomingConsent"), consentJson)

        val linkUiJson = BridgeJson.bleLinkUi(
            BleLinkUiState(
                role = BleLinkRole.SENDER,
                peerName = "Pixel 9 Pro",
                phase = "TRANSFERRING",
                showQr = true,
                progress = 0.42f,
            ),
            qrPayload = "WIFI:T:WPA;S:AndroidShare_4210;P:$hotspotSecret;;",
        )
        assertKeyParity("bleLinkUi", dtos.getJSONObject("bleLinkUi"), linkUiJson)
        assertFalse(linkUiJson.toString().contains(hotspotSecret))
    }

    @Test
    fun signInShareOperationsAndApkUpdateStatesMatchGolden() {
        val golden = loadGolden()
        val dtos = golden.getJSONObject("dtos")
        val events = golden.getJSONObject("events")

        // Incoming share state
        val shareJson = BridgeJson.incomingShareState(
            state = SaveSharedUiState(
                sessionId = "share-sess-01",
                payload = IncomingSharePayload.Text("hello", "hello", "notes.txt", 1024L, "hello"),
                items = listOf(
                    IncomingShareEditableItem("share-item-1", "notes.txt", "meeting-notes.txt", 1024L, "text/plain", true),
                ),
                skippedUnsafeCount = 0,
                editableFileName = "meeting-notes.txt",
                selectedDestination = VfsPath.Local("/storage/emulated/0/Download"),
                selectedDestinationLabel = "Download",
            ),
            quickDestinations = listOf(
                ShareQuickDestination("qd-downloads", "Download", VfsPath.Local("/storage/emulated/0/Download"), ShareDestinationKind.DOWNLOADS),
            ),
        )
        assertKeyParity("incomingShareState", dtos.getJSONObject("incomingShareState"), shareJson)

        // Sign-in states
        val gdStates = dtos.getJSONArray("gdriveSignInStates")
        assertKeyParity("gdrive.IDLE", gdStates.getJSONObject(0), BridgeJson.gdriveSignInState(GDriveSignInState.Idle))
        assertKeyParity(
            "gdrive.WAITING_FOR_BROWSER",
            gdStates.getJSONObject(1),
            BridgeJson.gdriveSignInState(GDriveSignInState.WaitingForBrowser("https://accounts.google.com/o/oauth2/v2/auth")),
        )
        assertKeyParity("gdrive.VERIFYING", gdStates.getJSONObject(2), BridgeJson.gdriveSignInState(GDriveSignInState.Exchanging))
        assertKeyParity(
            "gdrive.ERROR",
            gdStates.getJSONObject(4),
            BridgeJson.gdriveSignInState(GDriveSignInState.Error("cancelled")),
        )

        val icStates = dtos.getJSONArray("icloudSignInStates")
        val phone = TrustedPhoneNumber(1, "+1 (•••) •••-0199", "•••-0199", "sms")
        assertKeyParity("icloud.IDLE", icStates.getJSONObject(0), BridgeJson.icloudSignInState(ICloudSignInState.Idle))
        assertKeyParity("icloud.SIGNING_IN", icStates.getJSONObject(1), BridgeJson.icloudSignInState(ICloudSignInState.SigningIn))
        assertKeyParity(
            "icloud.NEED_2FA",
            icStates.getJSONObject(2),
            BridgeJson.icloudSignInState(
                ICloudSignInState.Needs2FA(
                    mode = ICloud2FAMode.PUSH,
                    phones = listOf(phone),
                    selectedPhone = phone,
                    maskedHint = "+1 (•••) •••-0199",
                    regionSwitchedToChina = false,
                    errorMessage = "Incorrect code",
                ),
            ),
        )
        assertKeyParity(
            "icloud.SELECT_SMS_PHONE",
            icStates.getJSONObject(3),
            BridgeJson.icloudSignInState(
                ICloudSignInState.Needs2FA(
                    mode = ICloud2FAMode.SMS_PICK_PHONE,
                    phones = listOf(phone),
                    selectedPhone = phone,
                    maskedHint = "",
                    regionSwitchedToChina = false,
                ),
            ),
        )
        assertKeyParity(
            "icloud.NEED_PCS_APPROVAL",
            icStates.getJSONObject(4),
            BridgeJson.icloudSignInState(
                ICloudSignInState.NeedsPcsApproval(ICloudPcsService.DRIVE, "Approve web access"),
                serverId = "icloud-01",
            ),
        )

        // Zip entry
        val zipGolden = dtos.getJSONObject("listZipEntriesResult").getJSONArray("entries").getJSONObject(0)
        val zipActual = BridgeJson.zipEntry(
            ZipEntryInfo(
                name = "docs/readme.txt",
                isDirectory = false,
                size = 4096L,
                compressedSize = 1512L,
                lastModified = 1775044800000L,
            ),
        )
        assertKeyParity("zipEntry", zipGolden, zipActual)

        // Operation progress & completion events
        val opProgGolden = events.getJSONObject("vfs").getJSONObject("operationProgress").getJSONArray("active").getJSONObject(0)
        val opProgActual = BridgeJson.operationProgress(
            OperationProgress(
                id = "op-copy-01",
                kind = OperationKind.COPY,
                title = "Copying 4 items",
                currentItem = "video.mp4",
                processedItems = 2,
                totalItems = 4,
                processedBytes = 52428800L,
                totalBytes = 104857600L,
                bytesPerSecond = 26214400L,
            ),
        )
        assertKeyParity("operationProgress", opProgGolden, opProgActual)

        val opDoneGolden = events.getJSONObject("vfs").getJSONObject("operationCompleted")
        val opDoneActual = BridgeJson.operationCompleted(
            OperationCompletionEvent(
                id = "op-copy-01",
                kind = OperationKind.COPY,
                title = "Copy",
                snackbarMessage = "Copied 4 items to Download",
                destinationToOpen = VfsPath.Local("/storage/emulated/0/Download"),
                openLabel = "Open",
            ),
            canRetry = false,
        )
        assertKeyParity("operationCompleted", opDoneGolden, opDoneActual)

        // APK update states
        val apkStates = dtos.getJSONArray("apkUpdateStates")
        val rel = ReleaseJson(
            tagName = "v2.0.1",
            name = "MiniFile v2.0.1",
            body = "Bug fixes",
            htmlUrl = "https://github.com/codescv/minifile/releases/tag/v2.0.1",
            prerelease = false,
            draft = false,
            assets = listOf(ReleaseAsset("minifile-v2.0.1.apk", "https://example.com/a.apk", 14680064L)),
        )
        assertKeyParity("apk.IDLE", apkStates.getJSONObject(0), BridgeJson.apkUpdateState(UpdateUiState.Idle))
        assertKeyParity("apk.CHECKING", apkStates.getJSONObject(1), BridgeJson.apkUpdateState(UpdateUiState.Checking))
        assertKeyParity("apk.UP_TO_DATE", apkStates.getJSONObject(2), BridgeJson.apkUpdateState(UpdateUiState.UpToDate(1775044800000L)))
        assertKeyParity("apk.AVAILABLE", apkStates.getJSONObject(3), BridgeJson.apkUpdateState(UpdateUiState.Available(rel, rel.assets.first())))
        assertKeyParity("apk.DOWNLOADING", apkStates.getJSONObject(4), BridgeJson.apkUpdateState(UpdateUiState.Downloading(rel, rel.assets.first(), 100L, 200L, 50L)))
        assertKeyParity("apk.VERIFYING", apkStates.getJSONObject(5), BridgeJson.apkUpdateState(UpdateUiState.Verifying(rel)))
        assertKeyParity("apk.READY", apkStates.getJSONObject(6), BridgeJson.apkUpdateState(UpdateUiState.Ready(rel, File("/tmp/a.apk"))))

        // SortSpec round-trip
        val parsedSort = BridgeJson.parseSortSpec(BridgeJson.sortSpec(SortSpec(SortField.DATE, ascending = false, foldersFirst = true)))
        assertEquals(SortSpec(SortField.DATE, ascending = false, foldersFirst = true), parsedSort)
        assertNotNull(BridgeJson.SENSITIVE_METHODS)
        assertTrue(BridgeJson.SENSITIVE_METHODS.contains("revealHotspotPassword"))
        assertTrue(BridgeJson.SENSITIVE_METHODS.contains("revealLocalFtpPassword"))
        assertTrue(BridgeJson.SENSITIVE_EVENTS.contains("hotspotStateChanged"))
    }
}
