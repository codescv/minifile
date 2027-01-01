package com.minifile.explorer.di

import android.content.Context
import android.os.Build
import android.os.Environment
import com.minifile.explorer.bridge.DynamicPaletteResponse
import com.minifile.explorer.bridge.MiniFileStreamToken
import com.minifile.explorer.bridge.PdfSessionRegistry
import com.minifile.explorer.core.ftp.FtpClientFileSystem
import com.minifile.explorer.core.gallery.GalleryRepository
import com.minifile.explorer.core.gallery.VfsListingIndexSource
import com.minifile.explorer.core.gdrive.GoogleDriveFileSystem
import com.minifile.explorer.core.gdrive.OAuthTokenProvider
import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.icloud.ICloudFileSystem
import com.minifile.explorer.core.icloud.ICloudSecretStore
import com.minifile.explorer.core.model.Clock
import com.minifile.explorer.core.model.GDriveAuthMode
import com.minifile.explorer.core.ops.ChecksumCalculator
import com.minifile.explorer.core.ops.FileOperations
import com.minifile.explorer.core.ops.NomediaManager
import com.minifile.explorer.core.ops.RarArchiver
import com.minifile.explorer.core.ops.ZipArchiver
import com.minifile.explorer.core.peer.PeerInfo
import com.minifile.explorer.core.peer.PeerMerge
import com.minifile.explorer.core.share.ShareImportEngine
import com.minifile.explorer.core.vfs.FileSystemRepository
import com.minifile.explorer.core.vfs.LocalFileSystem
import com.minifile.explorer.core.vfs.VfsPath
import com.minifile.explorer.data.AndroidKeyStoreSecretVault
import com.minifile.explorer.data.AndroidMediaScanNotifier
import com.minifile.explorer.data.AndroidVolumeProvider
import com.minifile.explorer.data.DefaultFavoritesRepository
import com.minifile.explorer.data.DefaultFtpServersRepository
import com.minifile.explorer.data.DefaultGDriveServersRepository
import com.minifile.explorer.data.DefaultICloudServersRepository
import com.minifile.explorer.data.DiagnosticsController
import com.minifile.explorer.data.FavoritesRepository
import com.minifile.explorer.data.FtpServersRepository
import com.minifile.explorer.data.GDriveServersRepository
import com.minifile.explorer.data.ICloudServersRepository
import com.minifile.explorer.data.LanAddressResolver
import com.minifile.explorer.data.PersistedTreeStore
import com.minifile.explorer.data.SafFileSystem
import com.minifile.explorer.data.SecretVault
import com.minifile.explorer.data.SecretVaultMigration
import com.minifile.explorer.data.SettingsRepository
import com.minifile.explorer.data.SharedPrefsKeyValueStore
import com.minifile.explorer.data.TransferOrchestrator
import com.minifile.explorer.data.gallery.ExifGeoReader
import com.minifile.explorer.data.gallery.GalleryController
import com.minifile.explorer.data.gallery.GalleryThumbnailCache
import com.minifile.explorer.data.gallery.GeoIndexStore
import com.minifile.explorer.data.gallery.MediaStoreIndexSource
import com.minifile.explorer.data.gallery.MediaStoreObserver
import com.minifile.explorer.data.gdrive.AndroidAccountTokenProvider
import com.minifile.explorer.data.gdrive.GDriveSignInController
import com.minifile.explorer.data.icloud.AndroidKeyStoreICloudSecretStore
import com.minifile.explorer.data.icloud.ICloudSignInController
import com.minifile.explorer.data.media.ImageEditorEngine
import com.minifile.explorer.data.media.LosslessMp4Remuxer
import com.minifile.explorer.data.media.VideoTranscoder
import com.minifile.explorer.data.share.IncomingShareCoordinator
import com.minifile.explorer.data.update.UpdateManager
import com.minifile.explorer.service.BlePeerCoordinator
import com.minifile.explorer.service.HotspotJoinOrchestrator
import com.minifile.explorer.service.LocalOnlyHotspotManager
import com.minifile.explorer.service.NsdAdvertiser
import com.minifile.explorer.service.OperationRegistry
import com.minifile.explorer.service.PeerDiscoveryHolder
import com.minifile.explorer.service.PeerReceiveBridge
import com.minifile.explorer.service.PeerSendOrchestrator
import com.minifile.explorer.service.WifiSpecifierConnector
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import java.io.File

data class PendingTabIntent(
    val openTab: String? = null,
    val openOverlay: String? = null,
)

data class ToastPayload(
    val message: String,
    val actionLabel: String? = null,
    val actionPath: String? = null,
)

data class DeepLinkTransferEvent(
    val qrHandled: Boolean,
    val message: String? = null,
)

class AppContainer(context: Context) {
    val appContext: Context = context.applicationContext
    val appScope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    /** Ephemeral per-launch AES-256-GCM key for opaque `/_minifile_stream_/` tokens (R2-3). */
    val streamToken = MiniFileStreamToken()

    /** Thread-safe open `PdfRenderer` sessions for `/_minifile_stream_/pdf/<sessionId>/page/<index>`. */
    val pdfSessionRegistry = PdfSessionRegistry(appContext.cacheDir)

    val keyValueStore = SharedPrefsKeyValueStore(appContext)
    val secretVault: SecretVault = AndroidKeyStoreSecretVault(appContext).also { vault ->
        // Idempotent v1.2.3 -> v2.0.0 migration of SharedPreferences("minifile") plaintext secrets
        runCatching { SecretVaultMigration.migratePlaintextSecretsIfNeeded(keyValueStore, vault) }
    }

    val settingsRepository = SettingsRepository(
        store = keyValueStore,
        defaultDeviceNameProvider = { Build.MODEL?.takeIf { it.isNotBlank() } ?: "Android" },
        onLanguageChanged = { AppI18n.setSetting(it) },
        secretVault = secretVault,
    ).also { repo ->
        AppI18n.setSetting(repo.settings.value.appLanguage)
    }

    /** Settings -> Diagnostics: installs the process-wide diagnostic logger and syncs with persisted toggle. */
    val diagnostics = DiagnosticsController(appContext, settingsRepository).also { it.start() }
    val persistedTreeStore = PersistedTreeStore(appContext, keyValueStore)
    val ftpServersRepository: FtpServersRepository = DefaultFtpServersRepository(
        store = keyValueStore,
        clock = Clock.SYSTEM,
        secretVault = secretVault,
    )
    val gdriveServersRepository: GDriveServersRepository = DefaultGDriveServersRepository(
        store = keyValueStore,
        clock = Clock.SYSTEM,
        secretVault = secretVault,
    )
    val icloudSecretStore: ICloudSecretStore = AndroidKeyStoreICloudSecretStore(appContext)
    val icloudServersRepository: ICloudServersRepository = DefaultICloudServersRepository(
        store = keyValueStore,
        clock = Clock.SYSTEM,
    )

    val localFileSystem = LocalFileSystem()
    val safFileSystem = SafFileSystem(appContext)
    val ftpClientFileSystem = FtpClientFileSystem(
        serverLookup = { id -> ftpServersRepository.findById(id) },
    )
    val googleDriveFileSystem = GoogleDriveFileSystem(
        serverLookup = { id -> gdriveServersRepository.findById(id) },
        tokenProviderFor = { bookmark ->
            when (bookmark.authMode) {
                GDriveAuthMode.SYSTEM_ACCOUNT -> AndroidAccountTokenProvider(
                    context = appContext,
                    accountName = bookmark.accountName,
                    clock = Clock.SYSTEM,
                )

                GDriveAuthMode.BROWSER_PKCE,
                GDriveAuthMode.PASTED_TOKEN -> OAuthTokenProvider(
                    clientId = bookmark.clientId,
                    clientSecret = bookmark.clientSecret,
                    initialAccessToken = bookmark.accessToken,
                    initialRefreshToken = bookmark.refreshToken,
                    initialExpiresAtMs = bookmark.expiresAtMs,
                    clock = Clock.SYSTEM,
                    onTokensRefreshed = { accessToken, refreshToken, expiresAtMs ->
                        gdriveServersRepository.updateTokens(
                            id = bookmark.id,
                            accessToken = accessToken,
                            refreshToken = refreshToken,
                            expiresAtMs = expiresAtMs,
                        )
                    },
                )
            }
        },
        clock = Clock.SYSTEM,
    )
    val gdriveSignInController = GDriveSignInController(
        appContext = appContext,
        serversRepository = gdriveServersRepository,
        settingsRepository = settingsRepository,
        driveFileSystem = googleDriveFileSystem,
        clock = Clock.SYSTEM,
    )
    val icloudFileSystem = ICloudFileSystem(
        serverLookup = { id -> icloudServersRepository.findById(id) },
        secretStore = icloudSecretStore,
        uploadTempDirProvider = { File(appContext.cacheDir, "icloud_upload_tmp") },
        clock = Clock.SYSTEM,
    )
    val icloudSignInController = ICloudSignInController(
        serversRepository = icloudServersRepository,
        secretStore = icloudSecretStore,
        icloudFileSystem = icloudFileSystem,
        clock = Clock.SYSTEM,
    )
    val fileSystem = FileSystemRepository(
        listOf(localFileSystem, safFileSystem, ftpClientFileSystem, googleDriveFileSystem, icloudFileSystem),
    )

    val favoritesRepository: FavoritesRepository = DefaultFavoritesRepository(
        store = keyValueStore,
        clock = Clock.SYSTEM,
        defaultPrimaryRoot = Environment.getExternalStorageDirectory().absolutePath,
    )

    val volumeProvider = AndroidVolumeProvider(appContext, persistedTreeStore)
    val mediaScanNotifier = AndroidMediaScanNotifier(appContext)
    val nomediaManager = NomediaManager(fileSystem, mediaScanNotifier)
    val fileOperations = FileOperations(fileSystem, Clock.SYSTEM)
    val shareImportEngine = ShareImportEngine(fileSystem, mediaScanNotifier)
    val zipArchiver = ZipArchiver(fileSystem)
    val rarArchiver = RarArchiver(
        fs = fileSystem,
        scratchDir = File(appContext.cacheDir, "rar_window"),
    ).also { it.cleanupStaleTempFiles() }
    val checksumCalculator = ChecksumCalculator(fileSystem)

    // Gallery / Photos infrastructure
    val mediaStoreIndexSource = MediaStoreIndexSource(appContext)
    val mediaStoreObserver = MediaStoreObserver(appContext)
    val galleryThumbnailCache = GalleryThumbnailCache(appContext, safFileSystem, icloudFileSystem)
    val geoIndexStore = GeoIndexStore(appContext)
    val exifGeoReader = ExifGeoReader(appContext, safFileSystem, geoIndexStore)
    val losslessMp4Remuxer = LosslessMp4Remuxer(appContext, fileSystem, mediaScanNotifier, safFileSystem)
    val videoTranscoder: VideoTranscoder = VideoTranscoder.UNAVAILABLE
    val imageEditorEngine = ImageEditorEngine(
        context = appContext,
        fs = fileSystem,
        mediaScanNotifier = mediaScanNotifier,
        losslessMp4Remuxer = losslessMp4Remuxer,
    ).also { it.cleanupStaleTempFiles() }
    val galleryRepository = GalleryRepository(
        fs = fileSystem,
        primaryIndexSource = mediaStoreIndexSource,
        mediaScanNotifier = mediaScanNotifier,
        vfsSource = VfsListingIndexSource(
            fs = fileSystem,
            libraryRootsProvider = {
                val base = Environment.getExternalStorageDirectory()?.absolutePath ?: "/storage/emulated/0"
                listOf(
                    VfsPath.Local("$base/DCIM"),
                    VfsPath.Local("$base/Pictures"),
                    VfsPath.Local("$base/Movies"),
                    VfsPath.Local("$base/Download"),
                )
            },
        ),
    )
    val galleryController: GalleryController = GalleryController(
        scope = appScope,
        settingsRepository = settingsRepository,
        repository = galleryRepository,
        mediaStoreIndexSource = mediaStoreIndexSource,
        mediaStoreObserver = mediaStoreObserver,
        geoIndexStore = geoIndexStore,
        exifGeoReader = exifGeoReader,
    )

    val lanAddressResolver = LanAddressResolver(appContext)
    val updateManager = UpdateManager(appContext, settingsRepository)
    val operationRegistry = OperationRegistry.instance
    val peerDiscoveryHolder = PeerDiscoveryHolder(
        context = appContext,
        settingsRepository = settingsRepository,
        lanAddressResolver = lanAddressResolver,
    )
    val peerReceiveBridge = PeerReceiveBridge(
        context = appContext,
        operationRegistry = operationRegistry,
        fs = fileSystem,
    )

    // Direct Hotspot + BLE + QR
    val nsdAdvertiser by lazy {
        NsdAdvertiser(
            context = appContext,
            settingsRepository = settingsRepository,
            peerDiscoveryHolder = peerDiscoveryHolder,
        )
    }
    val localOnlyHotspotManager by lazy {
        LocalOnlyHotspotManager(
            context = appContext,
            lanAddressResolver = lanAddressResolver,
            peerDiscoveryHolder = peerDiscoveryHolder,
        )
    }
    val wifiSpecifierConnector by lazy {
        WifiSpecifierConnector(
            context = appContext,
            peerDiscoveryHolder = peerDiscoveryHolder,
        )
    }
    val blePeerCoordinator by lazy {
        BlePeerCoordinator(
            context = appContext,
            settingsRepository = settingsRepository,
            lanAddressResolver = lanAddressResolver,
            peerDiscoveryHolder = peerDiscoveryHolder,
            hotspotManager = localOnlyHotspotManager,
            connector = wifiSpecifierConnector,
            fileSystem = fileSystem,
            mediaScanNotifier = mediaScanNotifier,
            peerReceiveBridge = peerReceiveBridge,
        )
    }

    val mergedPeers: StateFlow<List<PeerInfo>> by lazy {
        combine(peerDiscoveryHolder.peers, blePeerCoordinator.blePeers) { lan, ble ->
            PeerMerge.merge(lan, ble)
        }.stateIn(appScope, SharingStarted.Eagerly, emptyList())
    }

    // Bridge-shared event buses
    val directoryInvalidations = MutableSharedFlow<String?>(extraBufferCapacity = 16)
    val openTabEvents = MutableSharedFlow<PendingTabIntent>(extraBufferCapacity = 4)
    val dynamicPaletteEvents = MutableSharedFlow<DynamicPaletteResponse>(extraBufferCapacity = 4)
    val storagePermissionEvents = MutableSharedFlow<Pair<Boolean, Boolean>>(extraBufferCapacity = 4)
    val toastEvents = MutableSharedFlow<ToastPayload>(extraBufferCapacity = 16)
    val deepLinkTransferEvents = MutableSharedFlow<DeepLinkTransferEvent>(extraBufferCapacity = 4)

    @Volatile
    var pendingTabIntent: PendingTabIntent? = null

    @Volatile
    var currentBrowserDir: Pair<VfsPath?, Boolean> = null to false

    // Extracted native orchestrators
    val transferOrchestrator: TransferOrchestrator by lazy {
        TransferOrchestrator(
            settingsRepository = settingsRepository,
            fileSystem = fileSystem,
            fileOperations = fileOperations,
            zipArchiver = zipArchiver,
            rarArchiver = rarArchiver,
            operationRegistry = operationRegistry,
            mediaScanNotifier = mediaScanNotifier,
            googleDriveFileSystem = googleDriveFileSystem,
            onGalleryMutation = { galleryController.onMutation(it) },
            onDirectoryInvalidated = { dir -> directoryInvalidations.tryEmit(dir?.serialize()) },
        )
    }

    val incomingShareCoordinator: IncomingShareCoordinator by lazy {
        IncomingShareCoordinator(
            scope = appScope,
            settingsRepository = settingsRepository,
            favoritesRepository = favoritesRepository,
            ftpServersRepository = ftpServersRepository,
            gdriveServersRepository = gdriveServersRepository,
            icloudServersRepository = icloudServersRepository,
            shareImportEngine = shareImportEngine,
            volumesProvider = { volumeProvider.volumes.value },
            primaryStoragePathProvider = {
                Environment.getExternalStorageDirectory()?.absolutePath ?: "/storage/emulated/0"
            },
            currentBrowserDirProvider = { currentBrowserDir },
            onAfterSave = { dest ->
                directoryInvalidations.tryEmit(dest.serialize())
                appScope.launch { volumeProvider.refresh() }
            },
        )
    }

    val hotspotJoinOrchestrator: HotspotJoinOrchestrator by lazy {
        HotspotJoinOrchestrator(
            scope = appScope,
            settingsRepository = settingsRepository,
            hotspotJoinController = wifiSpecifierConnector,
            peersProvider = { mergedPeers.value },
            probePeer = { host, port, source, timeoutMs ->
                peerDiscoveryHolder.engine.probe(host = host, port = port, source = source, timeoutMs = timeoutMs)
            },
            upsertPeer = { peerDiscoveryHolder.engine.upsert(it) },
            scanPeersSubnetAction = { peerDiscoveryHolder.scanSubnet() },
        )
    }

    val peerSendOrchestrator: PeerSendOrchestrator by lazy {
        PeerSendOrchestrator(
            settingsRepository = settingsRepository,
            fileSystem = fileSystem,
            operationRegistry = operationRegistry,
            hotspotJoinOrchestrator = hotspotJoinOrchestrator,
            peerSocketBinder = peerDiscoveryHolder::bindTcpSocket,
            hasBleRouteTo = { blePeerCoordinator.hasBleRouteTo(it) },
            isVpnActive = { peerDiscoveryHolder.isVpnActive() },
            beginBleSendAction = { blePeerCoordinator.beginSenderPreparing(it) },
            endBleSendPreparingAction = { name, error -> blePeerCoordinator.endSenderPreparing(name, error) },
            cancelBleLinkAction = { blePeerCoordinator.cancelLink() },
            setLinkSendAbort = { blePeerCoordinator.setActiveSendAbort(it) },
            linkProgressSink = { blePeerCoordinator.linkProgressSink(it) },
            linkPhase = { blePeerCoordinator.updateSenderPhase(it) },
            negotiateBleLink = { peer, files, bytes, lanHttpBlocked ->
                blePeerCoordinator.negotiate(peer, files, bytes, lanHttpBlocked)
            },
            onSimpleMessage = { msg -> toastEvents.tryEmit(ToastPayload(msg)) },
        )
    }
}
