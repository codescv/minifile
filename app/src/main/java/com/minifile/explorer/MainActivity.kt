package com.minifile.explorer

import android.Manifest
import android.accounts.AccountManager
import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.provider.DocumentsContract
import android.provider.Settings
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.DragInteraction
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.PagerState
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Folder
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Wifi
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarDuration
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.SnackbarResult
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.minifile.explorer.core.gallery.GalleryScope
import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.core.model.GDriveServerBookmark
import com.minifile.explorer.core.model.OperationKind
import com.minifile.explorer.core.vfs.PathUtils
import com.minifile.explorer.data.AndroidVolumeProvider
import com.minifile.explorer.data.gdrive.AndroidAccountTokenProvider
import com.minifile.explorer.data.gdrive.GDriveSignInState
import com.minifile.explorer.data.icloud.ICloudSignInState
import com.minifile.explorer.ui.components.EditICloudServerDialog
import com.minifile.explorer.ui.components.ICloudPcsApprovalDialog
import com.minifile.explorer.data.share.ShareIntentExtractor
import com.minifile.explorer.data.update.InstallLaunchResult
import com.minifile.explorer.data.update.UpdateUiState
import com.minifile.explorer.service.FtpServerHolder
import com.minifile.explorer.service.HttpServerHolder
import com.minifile.explorer.service.VolumeChangeReceiver
import com.minifile.explorer.ui.MainTab
import com.minifile.explorer.ui.MainTabPagerCommand
import com.minifile.explorer.ui.MainTabPagerSync
import com.minifile.explorer.ui.MainViewModel
import com.minifile.explorer.ui.OverlayScreen
import com.minifile.explorer.ui.components.ActiveOperationsSheet
import com.minifile.explorer.ui.components.ConflictDialog
import com.minifile.explorer.ui.components.HotspotLinkDialog
import com.minifile.explorer.ui.components.PeerConsentDialog
import com.minifile.explorer.ui.components.SaveSharedFilesSheet
import com.minifile.explorer.ui.i18n.LocalAppStrings
import com.minifile.explorer.ui.screens.ArchivePreviewScreen
import com.minifile.explorer.ui.screens.BrowserScreen
import com.minifile.explorer.ui.screens.EditGDriveServerDialog
import com.minifile.explorer.ui.screens.FavoritesScreen
import com.minifile.explorer.ui.screens.MediaEditorScreen
import com.minifile.explorer.ui.screens.MediaViewerScreen
import com.minifile.explorer.ui.screens.PdfViewerScreen
import com.minifile.explorer.ui.screens.TextEditorScreen
import com.minifile.explorer.ui.screens.ToolsScreen
import com.minifile.explorer.ui.screens.WirelessScreen
import com.minifile.explorer.ui.theme.MiniFileTheme
import com.minifile.explorer.ui.util.NearbyPermissions
import com.minifile.explorer.ui.util.UiFormatters
import java.util.Locale
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.isActive

private data class SafMountRequest(
    val key: String,
    val expectedDocIdPrefix: String?,
    val label: String?,
    val navigateOnMount: Boolean,
)

private data class GoogleAccountPickRequest(
    val displayName: String,
    val initialPath: String,
    val existingBookmark: GDriveServerBookmark?,
)

private tailrec fun Context.findActivity(): Activity? = when (this) {
    is Activity -> this
    is ContextWrapper -> baseContext.findActivity()
    else -> null
}

class MainActivity : ComponentActivity() {

    private val viewModel: MainViewModel by viewModels {
        MainViewModel.factory((application as MiniFileApplication).container)
    }

    private var hasAllFilesAccess by mutableStateOf(false)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        hasAllFilesAccess = AndroidVolumeProvider.hasAllFilesAccess(this)
        handleLaunchIntent(intent, isFreshLaunch = savedInstanceState == null)

        setContent {
            val settings by viewModel.settings.collectAsState()
            val ftpState by FtpServerHolder.state.collectAsState()
            val httpState by HttpServerHolder.state.collectAsState()
            val anyTransferRunning = ftpState.isRunning || httpState.isRunning

            DisposableEffect(anyTransferRunning) {
                if (anyTransferRunning) {
                    window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                } else {
                    window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                }
                onDispose {
                    window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                }
            }

            val config = LocalConfiguration.current
            val systemLocale = config.locales[0] ?: Locale.getDefault()
            val resolvedLanguage = remember(settings.appLanguage, systemLocale) {
                AppI18n.resolve(settings.appLanguage, systemLocale)
            }
            SideEffect {
                AppI18n.setResolved(settings.appLanguage, resolvedLanguage)
            }
            val appStrings = remember(resolvedLanguage) {
                AppI18n.stringsFor(resolvedLanguage)
            }

            CompositionLocalProvider(LocalAppStrings provides appStrings) {
                MiniFileTheme(
                    themeMode = settings.themeMode,
                    dynamicColor = settings.dynamicColor,
                ) {
                    MiniFileRoot(
                        viewModel = viewModel,
                        hasAllFilesAccess = hasAllFilesAccess,
                        onRefreshStoragePermission = {
                            hasAllFilesAccess = AndroidVolumeProvider.hasAllFilesAccess(this@MainActivity)
                        },
                    )
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleLaunchIntent(intent, isFreshLaunch = true)
    }

    override fun onStart() {
        super.onStart()
        // Foreground-wide Bluetooth presence: discoverable (and consent dialog reachable) from any tab.
        // Only activates when BLE permissions are already granted and Bluetooth is on; never prompts.
        (application as MiniFileApplication).container.blePeerCoordinator.acquirePresence()
        (application as MiniFileApplication).container.peerDiscoveryHolder.setForeground(true)
        viewModel.galleryController.setForeground(true)
    }

    override fun onStop() {
        viewModel.galleryController.setForeground(false)
        (application as MiniFileApplication).container.peerDiscoveryHolder.setForeground(false)
        (application as MiniFileApplication).container.blePeerCoordinator.releasePresence()
        super.onStop()
    }

    override fun onResume() {
        super.onResume()
        hasAllFilesAccess = AndroidVolumeProvider.hasAllFilesAccess(this)
        val container = (application as MiniFileApplication).container
        // Returning from App info / Bluetooth settings: pick up newly granted permissions immediately.
        container.blePeerCoordinator.restartRadios()
        // Camera `WIFI:` QR joined a phone hotspot while away: probe its gateway for a Files host + announce.
        container.peerDiscoveryHolder.onAppResumed()
        // v1.0.16: auto-install the verified update APK once 'Install unknown apps' was granted.
        val resumedInstall = container.updateManager.onHostResume(this)
        if (resumedInstall is InstallLaunchResult.Failed) {
            viewModel.emitSimpleMessage(resumedInstall.message)
        }
        viewModel.refreshVolumes()
        if (viewModel.browser.value.currentDir != null) {
            viewModel.reloadCurrentDirectory(silent = true)
        }
    }

    private fun handleLaunchIntent(intent: Intent?, isFreshLaunch: Boolean) {
        if (intent == null) return
        val container = (application as MiniFileApplication).container

        val launchedFromHistory = (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0
        if (ShareIntentExtractor.isShareAction(intent)) {
            if (!isFreshLaunch || launchedFromHistory) {
                ShareIntentExtractor.extractAndConsume(this, intent)
                setIntent(intent)
                return
            }
            val rawShare = ShareIntentExtractor.extractAndConsume(this, intent)
            setIntent(intent)
            if (rawShare != null) {
                viewModel.handleIncomingShare(applicationContext, rawShare)
            }
            return
        }

        if (BuildConfig.DEBUG) {
            val port = readOptionalIntExtra(intent, "ftp_port")
            val pasvMin = readOptionalIntExtra(intent, "pasv_min")
            val pasvMax = readOptionalIntExtra(intent, "pasv_max")
            if (port != null || pasvMin != null || pasvMax != null) {
                container.settingsRepository.setDebugFtpOverrides(
                    port = port,
                    pasvMin = pasvMin,
                    pasvMax = pasvMax,
                )
            }
            val httpPort = readOptionalIntExtra(intent, "http_port")
            if (httpPort != null && httpPort in 1024..65535) {
                container.settingsRepository.update { it.copy(httpPort = httpPort) }
            }
        }

        intent.getStringExtra("open_tab")?.trim()?.takeIf { it.isNotEmpty() }?.let { rawTab ->
            if (rawTab.equals("favorites", ignoreCase = true)) {
                viewModel.selectTab(MainTab.BROWSE)
                viewModel.openOverlay(OverlayScreen.Favorites)
                return@let
            }
            val matchedTab = when {
                rawTab.equals("transfer", ignoreCase = true) ||
                    rawTab.equals("wireless", ignoreCase = true) -> MainTab.WIRELESS

                rawTab.equals("settings", ignoreCase = true) ||
                    rawTab.equals("tools", ignoreCase = true) -> MainTab.TOOLS

                else -> MainTab.entries.firstOrNull {
                    it.name.equals(rawTab, ignoreCase = true) ||
                        it.label.equals(rawTab, ignoreCase = true)
                }
            }
            matchedTab?.let { tab ->
                viewModel.selectTab(tab)
            }
        }
    }

    private fun readOptionalIntExtra(intent: Intent, key: String): Int? {
        if (!intent.hasExtra(key)) return null
        val extras = intent.extras ?: return null
        @Suppress("DEPRECATION")
        val raw = extras.get(key)
        return when (raw) {
            is Number -> raw.toInt()
            is String -> raw.trim().toIntOrNull()
            else -> null
        }
    }
}

@Composable
private fun MiniFileRoot(
    viewModel: MainViewModel,
    hasAllFilesAccess: Boolean,
    onRefreshStoragePermission: () -> Unit,
) {
    val context = LocalContext.current
    val s = LocalAppStrings.current
    val container = viewModel.container

    val activeTab by viewModel.activeTab.collectAsState()
    val overlay by viewModel.overlay.collectAsState()
    val browser by viewModel.browser.collectAsState()
    val galleryState by viewModel.galleryController.state.collectAsState()
    val settings by viewModel.settings.collectAsState()
    val volumes by viewModel.volumes.collectAsState()
    val ftpServers by viewModel.ftpServers.collectAsState()
    val gdriveServers by viewModel.gdriveServers.collectAsState()
    val icloudServers by viewModel.icloudServers.collectAsState()
    val favorites by viewModel.favorites.collectAsState()
    val saveSharedState by viewModel.saveSharedState.collectAsState()
    val conflictPrompt by viewModel.conflictPrompt.collectAsState()
    val pendingIncomingBle by viewModel.pendingIncomingBle.collectAsState()
    val bleLinkUi by viewModel.bleLinkUi.collectAsState()
    val reauthGDriveBookmark by viewModel.reauthGDriveBookmark.collectAsState()
    val gdriveSignInState by viewModel.gdriveSignInState.collectAsState()
    val reauthICloudBookmark by viewModel.reauthICloudBookmark.collectAsState()
    val pcsICloudPrompt by viewModel.pcsICloudPrompt.collectAsState()
    val icloudSignInState by viewModel.icloudSignInState.collectAsState()
    val activeOps by container.operationRegistry.active.collectAsState()
    val ftpState by FtpServerHolder.state.collectAsState()
    val httpState by HttpServerHolder.state.collectAsState()
    val updateState by container.updateManager.state.collectAsState()

    val snackbarHostState = remember { SnackbarHostState() }
    var pendingSafMount by remember { mutableStateOf<SafMountRequest?>(null) }
    var pendingGoogleAccountPick by remember { mutableStateOf<GoogleAccountPickRequest?>(null) }
    var showActiveOpsSheet by remember { mutableStateOf(false) }
    var dismissedOpIds by remember { mutableStateOf<Set<String>>(emptySet()) }

    val canHandleBack = overlay != null ||
        activeTab != MainTab.BROWSE ||
        galleryState.isSelectionMode ||
        browser.isSelectionMode ||
        browser.searchActive ||
        browser.galleryScope is GalleryScope.Library ||
        browser.currentDir != null

    BackHandler(enabled = canHandleBack) {
        viewModel.handleBack()
    }

    // --- Main tab pager (v1.0.17: swipe left/right between Browse / Transfer / Settings) ---
    // Hoisted above the overlay switch so the page survives overlays and can be snapped to the
    // right tab while hidden (e.g. Favorite back navigation that also restores an overlay).
    val pagerState = rememberPagerState(initialPage = MainTabPagerSync.pageOf(activeTab)) {
        MainTabPagerSync.pageCount
    }
    // Keeps rememberSaveable state (list scroll positions, Settings drafts) of the tab pages while
    // an overlay replaces the pager.
    val tabsStateHolder = rememberSaveableStateHolder()
    var tabSyncState by remember { mutableStateOf(MainTabPagerSync.initialState(activeTab)) }
    val latestActiveTab by rememberUpdatedState(activeTab)
    val pagerVisible = overlay == null

    // ViewModel -> pager (NavigationBar taps, Snackbar actions, open_tab intents, Back, Favorites).
    LaunchedEffect(activeTab, pagerVisible) {
        val change = MainTabPagerSync.onActiveTabChanged(
            state = tabSyncState,
            activeTab = activeTab,
            pagerCurrentPage = pagerState.currentPage,
            pagerScrolling = pagerState.isScrollInProgress,
            pagerVisible = pagerVisible,
        )
        tabSyncState = change.state
        driveTabPager(
            pagerState = pagerState,
            command = change.command,
            isStillPending = { page -> tabSyncState.programmaticTarget == page },
            onFinished = { page -> tabSyncState = MainTabPagerSync.onProgrammaticScrollFinished(tabSyncState, page) },
        )
    }

    // A user drag takes over any programmatic jump still in flight.
    LaunchedEffect(pagerState) {
        pagerState.interactionSource.interactions.collect { interaction ->
            if (interaction is DragInteraction.Start) {
                tabSyncState = MainTabPagerSync.onUserDragStarted(tabSyncState)
            }
        }
    }

    // Pager -> ViewModel: commit a user swipe once it settles. Evaluated at every scroll end (not
    // only when settledPage changes): a drag that interrupts a programmatic animation and lands
    // back on the starting page leaves settledPage unchanged but must still be committed.
    LaunchedEffect(pagerState) {
        snapshotFlow { pagerState.isScrollInProgress to pagerState.settledPage }
            .filter { (scrolling, _) -> !scrolling }
            .collect { (_, page) ->
                val settle = MainTabPagerSync.onPageSettled(
                    state = tabSyncState,
                    settledPage = page,
                    activeTab = viewModel.activeTab.value,
                )
                tabSyncState = settle.state
                settle.tabToSelect?.let { viewModel.selectTab(it) }
            }
    }

    val selectedTab by remember(pagerState) {
        derivedStateOf {
            MainTabPagerSync.selectedTab(
                state = tabSyncState,
                activeTab = latestActiveTab,
                pagerScrolling = pagerState.isScrollInProgress,
                pagerTargetPage = pagerState.targetPage,
                pagerSettledPage = pagerState.settledPage,
            )
        }
    }

    DisposableEffect(context) {
        val unregister = VolumeChangeReceiver.register(context) {
            viewModel.refreshVolumes()
        }
        onDispose { unregister() }
    }

    LaunchedEffect(Unit) {
        container.updateManager.checkOnStartupIfDue()
    }

    // Auto-present ActiveOperationsSheet if an operation runs > 500 ms (DESIGN.md §2.5) — but never on top of the
    // Bluetooth / hotspot link dialog, whose QR code and status the user needs while a peer send negotiates.
    val primaryOpId = activeOps.firstOrNull()?.id
    val linkDialogShown = bleLinkUi != null
    LaunchedEffect(primaryOpId, activeOps.isEmpty(), linkDialogShown) {
        if (activeOps.isEmpty()) {
            showActiveOpsSheet = false
            dismissedOpIds = emptySet()
        } else if (linkDialogShown) {
            showActiveOpsSheet = false
        } else if (primaryOpId != null && primaryOpId !in dismissedOpIds) {
            delay(500L)
            if (container.operationRegistry.active.value.any { it.id == primaryOpId } &&
                primaryOpId !in dismissedOpIds
            ) {
                showActiveOpsSheet = true
            }
        }
    }

    // Operation completion & general UI snackbars
    LaunchedEffect(Unit) {
        viewModel.snackbarMessages.collect { event ->
            val reauthServerId = event.reauthGDriveServerId
            val reauthICloudId = event.reauthICloudServerId
            val pcsICloudReq = event.pcsICloudRequest
            val dest = event.destinationToOpen
            val canRetry = event.error != null && container.operationRegistry.canRetry(event.id)
            val curStrings = AppI18n.current()
            val actionLabel = when {
                reauthServerId != null || reauthICloudId != null -> curStrings[Str.SIGN_IN]
                pcsICloudReq != null -> curStrings[Str.ICLOUD_APPROVE_PCS_ACTION]
                dest != null -> event.openLabel
                canRetry -> curStrings[Str.RETRY]
                else -> null
            }
            val result = snackbarHostState.showSnackbar(
                message = event.snackbarMessage,
                actionLabel = actionLabel,
                duration = if (reauthServerId != null || reauthICloudId != null || pcsICloudReq != null) {
                    SnackbarDuration.Long
                } else {
                    SnackbarDuration.Short
                },
            )
            if (result == SnackbarResult.ActionPerformed) {
                if (reauthServerId != null) {
                    viewModel.openReauthGDriveDialog(reauthServerId)
                } else if (reauthICloudId != null) {
                    viewModel.openReauthICloudDialog(reauthICloudId)
                } else if (pcsICloudReq != null) {
                    viewModel.openPcsICloudDialog(pcsICloudReq.first, pcsICloudReq.second)
                } else if (dest != null) {
                    if (event.kind == OperationKind.COMPRESS &&
                        PathUtils.extensionOf(dest.displayName) == "zip"
                    ) {
                        viewModel.openOverlay(OverlayScreen.ArchivePreview(dest))
                    } else {
                        viewModel.closeOverlay()
                        viewModel.selectTab(MainTab.BROWSE)
                        viewModel.navigateToDirectory(dest)
                    }
                } else if (canRetry) {
                    container.operationRegistry.retry(event.id)
                }
            }
        }
    }

    LaunchedEffect(reauthGDriveBookmark?.id, gdriveSignInState) {
        val success = gdriveSignInState as? GDriveSignInState.Success
        if (reauthGDriveBookmark != null && success != null) {
            viewModel.dismissReauthGDriveDialog()
            viewModel.resetGDriveSignIn()
            viewModel.clearShareSaveError()
            viewModel.emitSimpleMessage(AppI18n.current().format(Str.SIGNED_IN_GDRIVE, success.bookmark.name))
            if (browser.currentDir != null) {
                viewModel.reloadCurrentDirectory(silent = false)
            }
        }
    }

    LaunchedEffect(reauthICloudBookmark?.id, pcsICloudPrompt?.first?.id, icloudSignInState) {
        val success = icloudSignInState as? ICloudSignInState.Success
        if ((reauthICloudBookmark != null || pcsICloudPrompt != null) && success != null) {
            viewModel.dismissReauthICloudDialog()
            viewModel.dismissPcsICloudDialog()
            viewModel.resetICloudSignIn()
            viewModel.clearShareSaveError()
            viewModel.emitSimpleMessage(AppI18n.current().format(Str.SIGNED_IN_ICLOUD, success.bookmark.name))
            if (browser.currentDir != null) {
                viewModel.reloadCurrentDirectory(silent = false)
            }
        }
    }

    // Silent startup update notice (DESIGN.md §7.1 / ARCHITECTURE.md §10.2)
    LaunchedEffect(Unit) {
        container.updateManager.silentAvailablePrompt.collect { release ->
            val curStrings = AppI18n.current()
            val result = snackbarHostState.showSnackbar(
                message = curStrings.format(Str.UPDATE_AVAILABLE_SNACKBAR, release.tagName),
                actionLabel = curStrings[Str.VIEW],
                duration = SnackbarDuration.Long,
            )
            when (result) {
                SnackbarResult.ActionPerformed -> {
                    viewModel.closeOverlay()
                    viewModel.selectTab(MainTab.TOOLS)
                }

                SnackbarResult.Dismissed -> {
                    container.updateManager.dismissSilentNotice(release.tagName)
                }
            }
        }
    }

    // SAF OpenDocumentTree result handler
    val safTreeLauncher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.StartActivityForResult(),
    ) { res ->
        val req = pendingSafMount
        pendingSafMount = null
        val uri = res.data?.data
        if (res.resultCode == Activity.RESULT_OK && uri != null && req != null) {
            val pickedDocId = runCatching { DocumentsContract.getTreeDocumentId(uri) }.getOrNull()
            val expectedPrefix = req.expectedDocIdPrefix
            val mismatchedPick = expectedPrefix != null &&
                pickedDocId != null &&
                !pickedDocId.equals(expectedPrefix, ignoreCase = false) &&
                !pickedDocId.startsWith(expectedPrefix)

            val grant = if (mismatchedPick) {
                container.persistedTreeStore.recordGenericMountedFolder(uri)
            } else {
                container.persistedTreeStore.recordTreeGrant(req.key, uri, req.label)
            }
            viewModel.refreshVolumes()
            if (req.navigateOnMount) {
                val vfsRoot = grant.toVfsPath()
                viewModel.closeOverlay()
                viewModel.selectTab(MainTab.BROWSE)
                viewModel.navigateToDirectory(
                    dir = vfsRoot,
                    rootVolumeName = grant.label,
                    rootVolumeBase = vfsRoot,
                )
            }
        }
    }

    val googleAccountLauncher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.StartActivityForResult(),
    ) { res ->
        val req = pendingGoogleAccountPick
        pendingGoogleAccountPick = null
        if (req != null && res.resultCode == Activity.RESULT_OK) {
            val accountName = res.data?.getStringExtra(AccountManager.KEY_ACCOUNT_NAME)?.trim().orEmpty()
            val activity = context.findActivity()
            if (accountName.isNotEmpty() && activity != null) {
                viewModel.completeGDriveSystemAccount(
                    activity = activity,
                    accountName = accountName,
                    displayName = req.displayName,
                    initialPath = req.initialPath,
                    existingBookmark = req.existingBookmark,
                )
            }
        }
    }

    val pickGoogleAccount: (String, String, GDriveServerBookmark?) -> Unit = { dispName, startFolder, existing ->
        pendingGoogleAccountPick = GoogleAccountPickRequest(
            displayName = dispName,
            initialPath = startFolder,
            existingBookmark = existing,
        )
        runCatching {
            googleAccountLauncher.launch(AndroidAccountTokenProvider.newChooseGoogleAccountIntent())
        }.onFailure {
            pendingGoogleAccountPick = null
            viewModel.emitSimpleMessage(AndroidAccountTokenProvider.UNAVAILABLE_MESSAGE)
        }
    }

    val allFilesSettingsLauncher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.StartActivityForResult(),
    ) {
        onRefreshStoragePermission()
        viewModel.refreshVolumes()
        viewModel.reloadCurrentDirectory(silent = false)
    }

    val legacyPermissionsLauncher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.RequestMultiplePermissions(),
    ) {
        onRefreshStoragePermission()
        viewModel.refreshVolumes()
        viewModel.reloadCurrentDirectory(silent = false)
    }

    val mediaLocationLauncher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.RequestPermission(),
    ) { granted ->
        viewModel.galleryController.onAccessMediaLocationResult(granted)
        if (!granted) {
            viewModel.emitSimpleMessage(AppI18n.current()[Str.GALLERY_ACCESS_MEDIA_LOCATION_DENIED])
        }
    }

    val requestMediaLocationIfNeeded: () -> Unit = {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val granted = androidx.core.content.ContextCompat.checkSelfPermission(
                context,
                Manifest.permission.ACCESS_MEDIA_LOCATION,
            ) == android.content.pm.PackageManager.PERMISSION_GRANTED
            if (!granted) {
                runCatching { mediaLocationLauncher.launch(Manifest.permission.ACCESS_MEDIA_LOCATION) }
            }
        }
    }

    val requestAllFilesAccess: () -> Unit = {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            runCatching {
                allFilesSettingsLauncher.launch(UiFormatters.buildAllFilesAccessIntent(context))
            }.onFailure {
                runCatching {
                    allFilesSettingsLauncher.launch(Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION))
                }
            }
        } else {
            legacyPermissionsLauncher.launch(
                arrayOf(
                    Manifest.permission.READ_EXTERNAL_STORAGE,
                    Manifest.permission.WRITE_EXTERNAL_STORAGE,
                ),
            )
        }
    }

    Scaffold(
        contentWindowInsets = WindowInsets(0, 0, 0, 0),
        snackbarHost = { SnackbarHost(snackbarHostState) },
        bottomBar = {
            if (overlay == null) {
                Column {
                    if (activeOps.isNotEmpty() && !showActiveOpsSheet) {
                        ActiveOperationPill(
                            title = activeOps.first().title,
                            count = activeOps.size,
                            onClick = { showActiveOpsSheet = true },
                        )
                    }
                    NavigationBar {
                        val hasUpdateDot = updateState is UpdateUiState.Available ||
                            updateState is UpdateUiState.Ready
                        val hasTransferDot = ftpState.isRunning || httpState.isRunning

                        NavigationBarItem(
                            selected = selectedTab == MainTab.BROWSE,
                            onClick = { viewModel.selectTab(MainTab.BROWSE) },
                            icon = { Icon(Icons.Filled.Folder, contentDescription = s[Str.TAB_BROWSE]) },
                            label = { Text(s[Str.TAB_BROWSE]) },
                        )
                        NavigationBarItem(
                            selected = selectedTab == MainTab.WIRELESS,
                            onClick = { viewModel.selectTab(MainTab.WIRELESS) },
                            icon = {
                                BadgedBox(
                                    badge = {
                                        if (hasTransferDot) {
                                            Badge()
                                        }
                                    },
                                ) {
                                    Icon(Icons.Filled.Wifi, contentDescription = s[Str.TAB_TRANSFER])
                                }
                            },
                            label = { Text(s[Str.TAB_TRANSFER]) },
                        )
                        NavigationBarItem(
                            selected = selectedTab == MainTab.TOOLS,
                            onClick = { viewModel.selectTab(MainTab.TOOLS) },
                            icon = {
                                BadgedBox(
                                    badge = {
                                        if (hasUpdateDot) {
                                            Badge()
                                        }
                                    },
                                ) {
                                    Icon(Icons.Filled.Settings, contentDescription = s[Str.TAB_SETTINGS])
                                }
                            },
                            label = { Text(s[Str.TAB_SETTINGS]) },
                        )
                    }
                }
            }
        },
    ) { outerPadding ->
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(outerPadding),
        ) {
            when (val currentOverlay = overlay) {
                is OverlayScreen.Favorites -> {
                    FavoritesScreen(
                        viewModel = viewModel,
                        onClose = { viewModel.closeOverlay() },
                    )
                }

                is OverlayScreen.TextEditor -> {
                    TextEditorScreen(
                        initialPath = currentOverlay.path,
                        forceEditInitial = currentOverlay.forceEdit,
                        viewModel = viewModel,
                        onClose = { viewModel.closeOverlay() },
                    )
                }

                is OverlayScreen.ArchivePreview -> {
                    ArchivePreviewScreen(
                        zipPath = currentOverlay.path,
                        viewModel = viewModel,
                        onClose = { viewModel.closeOverlay() },
                    )
                }

                is OverlayScreen.PdfViewer -> {
                    PdfViewerScreen(
                        pdfPath = currentOverlay.path,
                        viewModel = viewModel,
                        onClose = { viewModel.closeOverlay() },
                    )
                }

                is OverlayScreen.MediaViewer -> {
                    MediaViewerScreen(
                        galleryScope = currentOverlay.scope,
                        startPath = currentOverlay.startPath,
                        viewModel = viewModel,
                        onClose = { viewModel.closeOverlay() },
                    )
                }

                is OverlayScreen.MediaEditor -> {
                    MediaEditorScreen(
                        sourcePath = currentOverlay.path,
                        viewModel = viewModel,
                        onClose = { viewModel.closeOverlay() },
                    )
                }

                null -> tabsStateHolder.SaveableStateProvider(MAIN_TABS_STATE_KEY) {
                    HorizontalPager(
                        state = pagerState,
                        modifier = Modifier.fillMaxSize(),
                        key = { page -> MainTabPagerSync.tabAt(page).name },
                    ) { page ->
                        when (MainTabPagerSync.tabAt(page)) {
                            MainTab.BROWSE -> {
                                BrowserScreen(
                                    viewModel = viewModel,
                                    isActiveTab = activeTab == MainTab.BROWSE,
                                    onGrantAllFilesAccess = requestAllFilesAccess,
                                    onMountVolumeSaf = { volume ->
                                        pendingSafMount = SafMountRequest(
                                            key = volume.id,
                                            expectedDocIdPrefix = volume.safInitialDocId,
                                            label = volume.name,
                                            navigateOnMount = true,
                                        )
                                        runCatching {
                                            safTreeLauncher.launch(
                                                container.volumeProvider.buildOpenTreeIntent(volume = volume),
                                            )
                                        }.onFailure { e ->
                                            pendingSafMount = null
                                            viewModel.emitSimpleMessage(
                                                AppI18n.current().format(Str.COULD_NOT_OPEN_FOLDER_PICKER, e.message ?: ""),
                                            )
                                        }
                                    },
                                    onPickGoogleAccount = pickGoogleAccount,
                                    onRequestMediaLocationPermission = requestMediaLocationIfNeeded,
                                )
                            }

                            MainTab.WIRELESS -> {
                                WirelessScreen(viewModel = viewModel)
                            }

                            MainTab.TOOLS -> {
                                ToolsScreen(
                                    viewModel = viewModel,
                                    onGrantAllFilesAccess = requestAllFilesAccess,
                                    onRequestUnknownSourcesPermission = { intent ->
                                        // Open 'Install unknown apps' directly (no extra confirmation tap); the
                                        // verified APK stays pending and installs automatically on return.
                                        runCatching { context.startActivity(intent) }
                                            .onSuccess {
                                                viewModel.emitSimpleMessage(
                                                    AppI18n.current()[Str.ALLOW_INSTALL_UNKNOWN_APPS_HINT],
                                                )
                                            }
                                            .onFailure { e ->
                                                viewModel.emitSimpleMessage(
                                                    AppI18n.current().format(
                                                        Str.COULD_NOT_OPEN_INSTALL_SETTINGS,
                                                        e.message ?: e.javaClass.simpleName,
                                                    ),
                                                )
                                            }
                                    },
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    // v1.0.18: incoming BLE transfer consent (60 s) + hotspot link progress / QR, visible from any tab.
    // Accepting without NEARBY_WIFI_DEVICES (Location on ≤ 12) would make the QR-free hotspot fail: ask at the
    // moment the user taps Accept (never at app start), then accept regardless of the answer — LAN may still work.
    var acceptAfterHotspotPermission by remember { mutableStateOf<Long?>(null) }
    val hotspotPermissionLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions(),
    ) {
        val id = acceptAfterHotspotPermission
        acceptAfterHotspotPermission = null
        viewModel.onNearbyPermissionsChanged()
        if (id != null) viewModel.respondToIncomingBle(id, accept = true)
    }
    pendingIncomingBle?.let { req ->
        PeerConsentDialog(
            request = req,
            onAccept = accept@{
                // LAN offers (Require Approval on a `begin`) never need the hotspot permission.
                if (!req.viaLan && !NearbyPermissions.hasHotspotPermissions(context)) {
                    // A permission prompt is already up: ignore repeated taps until the user answers it.
                    if (acceptAfterHotspotPermission != null) return@accept
                    acceptAfterHotspotPermission = req.requestId
                    val launched = runCatching {
                        hotspotPermissionLauncher.launch(NearbyPermissions.hotspotPermissions())
                    }.isSuccess
                    if (!launched) {
                        acceptAfterHotspotPermission = null
                        viewModel.respondToIncomingBle(req.requestId, accept = true)
                    }
                } else {
                    viewModel.respondToIncomingBle(req.requestId, accept = true)
                }
            },
            onDecline = { viewModel.respondToIncomingBle(req.requestId, accept = false) },
        )
    }
    if (pendingIncomingBle == null) {
        bleLinkUi?.let { ui ->
            HotspotLinkDialog(
                state = ui,
                onCancel = { viewModel.cancelBleLink() },
                onDismiss = { viewModel.dismissBleLinkUi() },
            )
        }
    }

    if (conflictPrompt != null) {
        ConflictDialog(
            prompt = conflictPrompt!!,
            onResolve = { resolution, applyAll ->
                viewModel.answerConflict(resolution, applyAll)
            },
        )
    }

    saveSharedState?.let { shareUi ->
        val quickDestinations = remember(
            browser.currentDir,
            browser.currentDirNode,
            volumes,
            ftpServers,
            gdriveServers,
            icloudServers,
            favorites,
            settings.ftpRoot,
            settings.httpRoot,
        ) {
            viewModel.buildShareQuickDestinations()
        }
        SaveSharedFilesSheet(
            state = shareUi,
            quickDestinations = quickDestinations,
            volumes = volumes,
            ftpServers = ftpServers,
            gdriveServers = gdriveServers,
            icloudServers = icloudServers,
            favorites = favorites,
            fs = container.fileSystem,
            hasAllFilesAccess = hasAllFilesAccess,
            onSelectDestination = { dest, label ->
                viewModel.selectShareDestination(dest, label)
            },
            onEditFileName = { name ->
                viewModel.updateShareFileName(name)
            },
            onConflictPolicyChange = { policy ->
                viewModel.updateShareConflictPolicy(policy)
            },
            onGrantAllFilesAccess = requestAllFilesAccess,
            onReauthGDrive = { serverId ->
                viewModel.openReauthGDriveDialog(serverId)
            },
            onReauthICloud = { serverId ->
                viewModel.openReauthICloudDialog(serverId)
            },
            onSave = {
                viewModel.startSaveSharedFiles(context)
            },
            onCancelOrDismiss = {
                viewModel.cancelOrDismissShareSave()
            },
        )
    }

    reauthGDriveBookmark?.let { target ->
        EditGDriveServerDialog(
            bookmark = target,
            startInReauthMode = true,
            hasGoogleAccountAuthenticator = remember(context) {
                AndroidAccountTokenProvider.hasGoogleAccountAuthenticator(context)
            },
            signInState = gdriveSignInState,
            defaultClientId = settings.gdriveLastClientId,
            defaultClientSecret = settings.gdriveLastClientSecret,
            onSaveMetadata = { updated ->
                viewModel.updateGDriveServer(updated)
                viewModel.dismissReauthGDriveDialog()
            },
            onRemove = {
                viewModel.removeGDriveServer(target.id)
                viewModel.dismissReauthGDriveDialog()
            },
            onPickGoogleAccount = { dispName, startFolder ->
                pickGoogleAccount(dispName, startFolder, target)
            },
            onStartBrowserSignIn = { cid, csec, dispName, startFolder ->
                viewModel.startGDriveBrowserSignIn(cid, csec, dispName, startFolder, target)
            },
            onSubmitPastedToken = { raw, cid, csec, dispName, startFolder ->
                viewModel.submitGDrivePastedCredentials(raw, cid, csec, dispName, startFolder, target)
            },
            onCancelSignIn = { viewModel.cancelGDriveSignIn() },
            onCopiedMessage = { viewModel.emitSimpleMessage(it) },
            onDismiss = { viewModel.dismissReauthGDriveDialog() },
        )
    }

    reauthICloudBookmark?.let { target ->
        EditICloudServerDialog(
            bookmark = target,
            startInReauthMode = true,
            signInState = icloudSignInState,
            onSaveMetadata = { updated ->
                viewModel.updateICloudServer(updated)
                viewModel.dismissReauthICloudDialog()
            },
            onRemove = {
                viewModel.removeICloudServer(target.id)
                viewModel.dismissReauthICloudDialog()
            },
            onStartReauth = { appleId, pwd, dispName, reg ->
                viewModel.startICloudSignIn(appleId, pwd, dispName, reg, target)
            },
            onSubmit2FACode = { viewModel.submitICloud2FACode(it) },
            onResendPush = { viewModel.resendICloudPush() },
            onSwitchToSms = { viewModel.switchICloudToSms() },
            onSelectSmsPhone = { viewModel.selectICloudSmsPhone(it) },
            onCancelSignIn = { viewModel.cancelICloudSignIn() },
            onDismiss = { viewModel.dismissReauthICloudDialog() },
        )
    }

    pcsICloudPrompt?.let { (bookmark, service) ->
        ICloudPcsApprovalDialog(
            bookmark = bookmark,
            service = service,
            signInState = icloudSignInState,
            onRetry = { viewModel.openPcsICloudDialog(bookmark.id, service) },
            onCancel = { viewModel.dismissPcsICloudDialog() },
        )
    }

    if (showActiveOpsSheet && activeOps.isNotEmpty()) {
        ActiveOperationsSheet(
            operations = activeOps,
            onCancel = { opId -> container.operationRegistry.cancel(opId) },
            onDismiss = {
                dismissedOpIds = dismissedOpIds + activeOps.map { it.id }
                showActiveOpsSheet = false
            },
        )
    }
}

private const val MAIN_TABS_STATE_KEY = "main_tabs_pager"

/**
 * Executes a [MainTabPagerCommand]. A scroll interrupted by a user gesture (or a higher-priority
 * scroll) is retried once the pager is idle, unless the gesture took over ([isStillPending] false).
 * Cancellation of the calling effect itself (newer tab change, pager leaving) is propagated.
 */
private suspend fun driveTabPager(
    pagerState: PagerState,
    command: MainTabPagerCommand,
    isStillPending: (Int) -> Boolean,
    onFinished: (Int) -> Unit,
) {
    var next = command
    while (true) {
        val (page, animate) = when (val c = next) {
            MainTabPagerCommand.None -> return
            is MainTabPagerCommand.AnimateTo -> c.page to true
            is MainTabPagerCommand.SnapTo -> c.page to false
        }
        try {
            if (animate) pagerState.animateScrollToPage(page) else pagerState.scrollToPage(page)
            onFinished(page)
            return
        } catch (e: CancellationException) {
            if (!currentCoroutineContext().isActive) throw e
            snapshotFlow { pagerState.isScrollInProgress }.first { !it }
            if (!isStillPending(page)) return
            if (pagerState.currentPage == page) {
                onFinished(page)
                return
            }
            next = MainTabPagerCommand.SnapTo(page)
        }
    }
}

@Composable
private fun ActiveOperationPill(
    title: String,
    count: Int,
    onClick: () -> Unit,
) {
    val s = LocalAppStrings.current
    Surface(
        shape = RoundedCornerShape(topStart = 12.dp, topEnd = 12.dp),
        color = MaterialTheme.colorScheme.secondaryContainer,
        tonalElevation = 3.dp,
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick),
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 16.dp, vertical = 10.dp),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                modifier = Modifier.weight(1f),
            ) {
                CircularProgressIndicator(
                    modifier = Modifier.size(16.dp),
                    strokeWidth = 2.dp,
                )
                Spacer(Modifier.width(10.dp))
                Text(
                    text = if (count > 1) s.format(Str.ACTIVE_OP_MORE, title, count - 1) else title,
                    style = MaterialTheme.typography.bodyMedium,
                    fontWeight = FontWeight.Medium,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            Spacer(Modifier.width(8.dp))
            Text(
                text = s[Str.DETAILS],
                style = MaterialTheme.typography.labelLarge,
                color = MaterialTheme.colorScheme.primary,
            )
        }
    }
}
