package com.minifile.explorer.ui.screens

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.NoteAdd
import androidx.compose.material.icons.automirrored.filled.Sort
import androidx.compose.material.icons.automirrored.filled.ViewList
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.CreateNewFolder
import androidx.compose.material.icons.filled.FolderOpen
import androidx.compose.material.icons.filled.GridView
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.PhotoLibrary
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Star
import androidx.compose.material.icons.filled.StarBorder
import androidx.compose.material3.Button
import androidx.compose.material3.Checkbox
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.FloatingActionButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.minifile.explorer.core.gallery.BrowseLens
import com.minifile.explorer.core.gallery.GalleryGroupBy
import com.minifile.explorer.core.gallery.GalleryScope
import com.minifile.explorer.core.gallery.MediaExtensionRegistry
import com.minifile.explorer.core.gallery.MediaFilter
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.core.icloud.ICLOUD_ROOT_DRIVE
import com.minifile.explorer.core.icloud.ICLOUD_ROOT_PHOTOS
import com.minifile.explorer.core.model.GDriveServerBookmark
import com.minifile.explorer.core.model.TransferMode
import com.minifile.explorer.core.model.ViewMode
import com.minifile.explorer.core.vfs.PathUtils
import com.minifile.explorer.core.vfs.VfsNode
import com.minifile.explorer.core.vfs.VfsPath
import com.minifile.explorer.core.vfs.Volume
import com.minifile.explorer.data.AndroidVolumeProvider
import com.minifile.explorer.ui.ClipboardHolder
import com.minifile.explorer.ui.MainViewModel
import com.minifile.explorer.ui.OverlayScreen
import com.minifile.explorer.ui.components.AddFavoriteDialog
import com.minifile.explorer.ui.components.BreadcrumbBar
import com.minifile.explorer.ui.components.ClipboardBar
import com.minifile.explorer.ui.components.CompressZipDialog
import com.minifile.explorer.ui.components.CreateFileDialog
import com.minifile.explorer.ui.components.CreateFolderDialog
import com.minifile.explorer.ui.components.DeleteConfirmDialog
import com.minifile.explorer.ui.components.ExtractZipDialog
import com.minifile.explorer.ui.components.FavoritePickerSheet
import com.minifile.explorer.ui.components.FileGridCell
import com.minifile.explorer.ui.components.FileListRow
import com.minifile.explorer.ui.components.PropertiesSheet
import com.minifile.explorer.ui.components.RenameDialog
import com.minifile.explorer.ui.components.RowAction
import com.minifile.explorer.ui.components.SelectionBarVariant
import com.minifile.explorer.ui.components.SelectionBottomBar
import com.minifile.explorer.ui.components.SelectionMoreAction
import com.minifile.explorer.ui.components.SelectionTopBar
import com.minifile.explorer.ui.components.SendToDeviceSheet
import com.minifile.explorer.ui.components.SortBottomSheet
import com.minifile.explorer.ui.i18n.LocalAppStrings
import com.minifile.explorer.ui.util.UiFormatters
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private data class FavoriteTransferRequest(
    val items: List<VfsPath>,
    val initialMode: TransferMode,
    val fromClipboard: Boolean,
)

private data class PendingFavorite(
    val defaultName: String,
    val path: VfsPath,
    val isDirectory: Boolean,
)

@OptIn(ExperimentalMaterial3Api::class, ExperimentalFoundationApi::class)
@Composable
fun BrowserScreen(
    viewModel: MainViewModel,
    onGrantAllFilesAccess: () -> Unit,
    onMountVolumeSaf: (Volume) -> Unit,
    onPickGoogleAccount: (String, String, GDriveServerBookmark?) -> Unit = { _, _, _ -> },
    onRequestMediaLocationPermission: () -> Unit = {},
    isActiveTab: Boolean = true,
) {
    val context = LocalContext.current
    val s = LocalAppStrings.current
    val scope = rememberCoroutineScope()

    val browser by viewModel.browser.collectAsState()
    val galleryState by viewModel.galleryController.state.collectAsState()
    val recentMediaItems by viewModel.galleryController.recentHomeItems.collectAsState()
    val settings by viewModel.settings.collectAsState()
    val favorites by viewModel.favorites.collectAsState()
    val ftpServers by viewModel.ftpServers.collectAsState()
    val gdriveServers by viewModel.gdriveServers.collectAsState()
    val gdriveSignInState by viewModel.gdriveSignInState.collectAsState()
    val icloudServers by viewModel.icloudServers.collectAsState()
    val icloudSignInState by viewModel.icloudSignInState.collectAsState()
    val volumes by viewModel.volumes.collectAsState()
    val clipboard by viewModel.clipboard.collectAsState()

    var showSortSheet by remember { mutableStateOf(false) }
    var showCreateFolderDialog by remember { mutableStateOf(false) }
    var showCreateFileDialog by remember { mutableStateOf(false) }
    var renameTarget by remember { mutableStateOf<VfsNode?>(null) }
    var deleteTargets by remember { mutableStateOf<List<VfsNode>?>(null) }
    var propertiesTarget by remember { mutableStateOf<VfsNode?>(null) }
    var addFavoriteTarget by remember { mutableStateOf<PendingFavorite?>(null) }
    var compressTargets by remember { mutableStateOf<List<VfsNode>?>(null) }
    var sendToDeviceTargets by remember { mutableStateOf<List<VfsNode>?>(null) }
    var sendTargetsFromGallery by remember { mutableStateOf(false) }
    var extractTarget by remember { mutableStateOf<VfsPath?>(null) }
    var favoritePickerRequest by remember { mutableStateOf<FavoriteTransferRequest?>(null) }

    // Gated on isActiveTab: inside the main HorizontalPager this page can stay composed while the
    // user swipes to Transfer/Settings; it must never hijack Back there (MiniFileRoot's BackHandler
    // + MainViewModel.handleBack() return to Browse with the folder/search/selection preserved).
    BackHandler(
        enabled = isActiveTab && (
            galleryState.isSelectionMode ||
                browser.isSelectionMode ||
                browser.searchActive ||
                browser.galleryScope is GalleryScope.Library ||
                browser.currentDir != null
            ),
    ) {
        viewModel.handleBack()
    }

    // Storage Home mode when currentDir == null and not in Gallery Library scope
    val curDir = browser.currentDir
    val isLibraryGallery = curDir == null && browser.galleryScope is GalleryScope.Library
    if (curDir == null && !isLibraryGallery) {
        StorageHomeScreen(
            volumes = volumes,
            favorites = favorites,
            ftpServers = ftpServers,
            gdriveServers = gdriveServers,
            gdriveSignInState = gdriveSignInState,
            icloudServers = icloudServers,
            icloudSignInState = icloudSignInState,
            defaultGDriveClientId = settings.gdriveLastClientId,
            defaultGDriveClientSecret = settings.gdriveLastClientSecret,
            hasAllFilesAccess = AndroidVolumeProvider.hasAllFilesAccess(context),
            onboardingDismissed = settings.onboardingDone,
            clipboard = clipboard,
            onGrantAllFilesAccess = onGrantAllFilesAccess,
            onDismissOnboarding = {
                viewModel.container.settingsRepository.update { it.copy(onboardingDone = true) }
            },
            onMountVolumeSaf = onMountVolumeSaf,
            onOpenVolume = { viewModel.openVolume(it) },
            onOpenFtpServer = { viewModel.openFtpServer(it) },
            onAddFtpServer = { name, host, port, anon, user, pass, path ->
                viewModel.addFtpServer(name, host, port, anon, user, pass, path)
            },
            onUpdateFtpServer = { viewModel.updateFtpServer(it) },
            onRemoveFtpServer = { viewModel.removeFtpServer(it) },
            onOpenGDriveServer = { viewModel.openGDriveServer(it) },
            onUpdateGDriveServer = { viewModel.updateGDriveServer(it) },
            onRemoveGDriveServer = { viewModel.removeGDriveServer(it) },
            onPickGoogleAccount = onPickGoogleAccount,
            onStartGDriveBrowserSignIn = { cid, csec, dispName, startFolder, existing ->
                viewModel.startGDriveBrowserSignIn(cid, csec, dispName, startFolder, existing)
            },
            onSubmitGDrivePastedToken = { raw, cid, csec, dispName, startFolder, existing ->
                viewModel.submitGDrivePastedCredentials(raw, cid, csec, dispName, startFolder, existing)
            },
            onCancelGDriveSignIn = { viewModel.cancelGDriveSignIn() },
            onGDriveSignedInSuccess = { bookmark, isReauth ->
                viewModel.resetGDriveSignIn()
                if (isReauth) {
                    viewModel.emitSimpleMessage(s.format(Str.SIGNED_IN_GDRIVE, bookmark.name))
                    viewModel.reloadCurrentDirectory(silent = false)
                } else {
                    viewModel.emitSimpleMessage(s.format(Str.ADDED_GDRIVE_MSG, bookmark.name))
                    viewModel.openGDriveServer(bookmark)
                }
            },
            onOpenICloudServer = { viewModel.openICloudServer(it) },
            onUpdateICloudServer = { viewModel.updateICloudServer(it) },
            onRemoveICloudServer = { viewModel.removeICloudServer(it) },
            onStartICloudSignIn = { appleId, password, dispName, region, existing ->
                viewModel.startICloudSignIn(appleId, password, dispName, region, existing)
            },
            onSubmitICloud2FACode = { viewModel.submitICloud2FACode(it) },
            onResendICloudPush = { viewModel.resendICloudPush() },
            onSwitchICloudToSms = { viewModel.switchICloudToSms() },
            onSelectICloudSmsPhone = { viewModel.selectICloudSmsPhone(it) },
            onCancelICloudSignIn = { viewModel.cancelICloudSignIn() },
            onICloudSignedInSuccess = { bookmark, isReauth ->
                viewModel.resetICloudSignIn()
                if (isReauth) {
                    viewModel.emitSimpleMessage(s.format(Str.SIGNED_IN_ICLOUD, bookmark.name))
                    viewModel.reloadCurrentDirectory(silent = false)
                } else {
                    viewModel.emitSimpleMessage(s.format(Str.ADDED_ICLOUD_MSG, bookmark.name))
                    viewModel.openICloudServer(bookmark)
                }
            },
            onCopiedMessage = { viewModel.emitSimpleMessage(it) },
            onOpenQuickPath = { path, rootLabel ->
                viewModel.navigateToDirectory(path, rootVolumeName = rootLabel)
            },
            onOpenFavorite = { viewModel.openFavoriteInBrowse(it, context) },
            onSeeAllFavorites = { viewModel.openOverlay(OverlayScreen.Favorites) },
            onRenameFavorite = { fav, newName -> viewModel.renameFavorite(fav.id, newName) },
            onRemoveFavorite = { fav -> viewModel.removeFavorite(fav) },
            onMoveFavorite = { fav, delta -> viewModel.moveFavorite(fav.id, delta) },
            onShowFavoriteProperties = { fav ->
                scope.launch {
                    val st = withContext(Dispatchers.IO) {
                        runCatching { viewModel.container.fileSystem.stat(fav.path) }.getOrNull()
                    }
                    if (st != null) {
                        propertiesTarget = st
                    } else {
                        viewModel.emitSimpleMessage(s.format(Str.ITEM_UNAVAILABLE_MSG, fav.name))
                    }
                }
            },
            onClipboardToFavorite = {
                val clip = clipboard ?: return@StorageHomeScreen
                favoritePickerRequest = FavoriteTransferRequest(
                    items = clip.items,
                    initialMode = clip.mode,
                    fromClipboard = true,
                )
            },
            onClearClipboard = { ClipboardHolder.clear() },
            recentMediaItems = recentMediaItems,
            showRecentMedia = settings.galleryShowRecentOnHome && settings.showThumbnails,
            thumbnailCache = viewModel.container.galleryThumbnailCache,
            onOpenRecentMedia = { item ->
                viewModel.openMediaViewer(GalleryScope.Library, item.path)
            },
            onSeeAllMedia = { viewModel.openGalleryLibrary() },
        )

        val homeFavoritePaths = remember(favorites) { favorites.map { it.path }.toSet() }
        propertiesTarget?.let { node ->
            PropertiesSheet(
                node = node,
                isFavorite = node.path in homeFavoritePaths,
                fileOps = viewModel.container.fileOperations,
                checksumCalculator = viewModel.container.checksumCalculator,
                safFs = viewModel.container.safFileSystem,
                onRequestRename = { renameTarget = node },
                onToggleFavorite = {
                    if (node.path in homeFavoritePaths) {
                        viewModel.removeFavoriteByPath(node.path)
                    } else {
                        addFavoriteTarget = PendingFavorite(node.name, node.path, node.isDirectory)
                    }
                },
                onToggleNomedia = { viewModel.toggleNomedia(node.path) },
                onCopiedMessage = { viewModel.emitSimpleMessage(it) },
                onDismiss = { propertiesTarget = null },
            )
        }

        renameTarget?.let { target ->
            RenameDialog(
                node = target,
                onConfirm = { newName, onErr, onSuccess ->
                    viewModel.renameItem(target.path, newName, onErr, onSuccess)
                },
                onDismiss = { renameTarget = null },
            )
        }

        addFavoriteTarget?.let { pending ->
            AddFavoriteDialog(
                defaultName = pending.defaultName,
                onConfirm = { chosenName ->
                    viewModel.addOrUpdateFavorite(
                        name = chosenName,
                        path = pending.path,
                        isDirectory = pending.isDirectory,
                    )
                },
                onDismiss = { addFavoriteTarget = null },
            )
        }

        favoritePickerRequest?.let { req ->
            FavoritePickerSheet(
                items = req.items,
                initialMode = req.initialMode,
                favorites = favorites,
                sortByRecency = settings.favoritePickerSortByRecency,
                volumes = volumes,
                currentDir = null,
                fs = viewModel.container.fileSystem,
                onSelectFavorite = { fav, chosenMode ->
                    favoritePickerRequest = null
                    viewModel.executeTransferToFavorite(
                        context = context,
                        items = req.items,
                        mode = chosenMode,
                        favorite = fav,
                        clearClipboardOnComplete = req.fromClipboard,
                    )
                },
                onSelectCustomFolder = { dir, label, chosenMode ->
                    favoritePickerRequest = null
                    viewModel.executeTransfer(
                        context = context,
                        items = req.items,
                        mode = chosenMode,
                        destinationDir = dir,
                        destinationLabel = label,
                        clearClipboardOnComplete = req.fromClipboard,
                    )
                },
                onAddCurrentFolderToFavorites = {},
                onDismiss = { favoritePickerRequest = null },
            )
        }
        return
    }

    // Directory Browser / Gallery Lens mode
    val isGalleryMode = browser.isGalleryLens || isLibraryGallery
    val isAnySelectionMode = if (isGalleryMode) galleryState.isSelectionMode else browser.isSelectionMode
    var overflowExpanded by remember { mutableStateOf(false) }
    var fabMenuExpanded by remember { mutableStateOf(false) }

    val favoritePaths = remember(favorites) { favorites.map { it.path }.toSet() }
    val isCurrentDirFavorite = curDir != null && curDir in favoritePaths
    val cutSet = remember(clipboard) {
        if (clipboard?.mode == TransferMode.MOVE) clipboard!!.items.toSet() else emptySet()
    }
    val existingNames = remember(browser.rawEntries) { browser.rawEntries.map { it.name }.toSet() }
    val canWriteHere = curDir != null && browser.currentDirNode?.canWrite != false

    fun gallerySelectedNodes(): List<VfsNode> = viewModel.galleryController.selectedItems().map { item ->
        val writable = when (val p = item.path) {
            is VfsPath.ICloud -> {
                val norm = PathUtils.normalizeLocalPath(p.remotePath)
                norm.startsWith("/$ICLOUD_ROOT_DRIVE/")
            }
            else -> true
        }
        VfsNode(
            path = item.path,
            name = item.name,
            isDirectory = false,
            size = item.sizeBytes,
            lastModified = item.modifiedMs,
            mimeType = item.mime,
            canWrite = writable,
        )
    }

    fun handleNodeTap(node: VfsNode) {
        if (browser.isSelectionMode) {
            viewModel.toggleSelection(node.path)
            return
        }
        if (node.isDirectory) {
            viewModel.navigateToDirectory(node.path)
            return
        }
        val ext = PathUtils.extensionOf(node.name)
        when {
            MediaExtensionRegistry.isMedia(node.name, node.mimeType) && curDir != null -> {
                viewModel.openMediaViewer(
                    scope = GalleryScope.Folder(curDir, includeSubtree = false),
                    startPath = node.path,
                )
            }

            ext == "pdf" -> {
                viewModel.openOverlay(OverlayScreen.PdfViewer(node.path))
            }

            ext == "zip" || ext == "jar" -> {
                viewModel.openOverlay(OverlayScreen.ArchivePreview(node.path))
            }

            ext == "apk" -> {
                propertiesTarget = node
            }

            else -> {
                scope.launch {
                    val isText = settings.openTextInBuiltInEditor &&
                        UiFormatters.shouldOpenAsText(node, viewModel.container.fileSystem)
                    if (isText) {
                        viewModel.openOverlay(OverlayScreen.TextEditor(node.path))
                    } else {
                        UiFormatters.openExternallyAsync(
                            context = context,
                            safFs = viewModel.container.safFileSystem,
                            fs = viewModel.container.fileSystem,
                            node = node,
                        ).onFailure { err ->
                            viewModel.emitSimpleMessage(s.format(Str.CANNOT_OPEN_FILE, node.name, err.message.orEmpty()))
                        }
                    }
                }
            }
        }
    }

    fun handleRowAction(node: VfsNode, action: RowAction) {
        when (action) {
            RowAction.OPEN_WITH -> {
                scope.launch {
                    UiFormatters.openExternallyAsync(
                        context = context,
                        safFs = viewModel.container.safFileSystem,
                        fs = viewModel.container.fileSystem,
                        node = node,
                        forceChooser = true,
                    ).onFailure { viewModel.emitSimpleMessage(s.format(Str.NO_APP_FOUND, it.message.orEmpty())) }
                }
            }

            RowAction.OPEN_AS_TEXT -> {
                viewModel.openOverlay(OverlayScreen.TextEditor(node.path, forceEdit = false))
            }

            RowAction.RENAME -> renameTarget = node
            RowAction.COPY -> viewModel.copyPathsToClipboard(listOf(node.path), TransferMode.COPY)
            RowAction.CUT -> viewModel.copyPathsToClipboard(listOf(node.path), TransferMode.MOVE)
            RowAction.COPY_TO_FAVORITE -> {
                favoritePickerRequest = FavoriteTransferRequest(
                    items = listOf(node.path),
                    initialMode = TransferMode.COPY,
                    fromClipboard = false,
                )
            }

            RowAction.MOVE_TO_FAVORITE -> {
                favoritePickerRequest = FavoriteTransferRequest(
                    items = listOf(node.path),
                    initialMode = TransferMode.MOVE,
                    fromClipboard = false,
                )
            }

            RowAction.COMPRESS_ZIP -> compressTargets = listOf(node)
            RowAction.SEND_TO_DEVICE -> sendToDeviceTargets = listOf(node)
            RowAction.TOGGLE_FAVORITE -> {
                if (node.path in favoritePaths) {
                    viewModel.removeFavoriteByPath(node.path)
                } else {
                    addFavoriteTarget = PendingFavorite(node.name, node.path, node.isDirectory)
                }
            }

            RowAction.TOGGLE_NOMEDIA -> viewModel.toggleNomedia(node.path)
            RowAction.PROPERTIES -> propertiesTarget = node
            RowAction.DELETE -> deleteTargets = listOf(node)
        }
    }

    Scaffold(
        topBar = {
            when {
                isAnySelectionMode -> {
                    SelectionTopBar(
                        selectedCount = if (isGalleryMode) galleryState.selectedPaths.size else browser.selectedPaths.size,
                        onExitSelection = {
                            if (isGalleryMode) viewModel.galleryController.clearSelection() else viewModel.clearSelection()
                        },
                        onSelectAll = {
                            if (isGalleryMode) viewModel.galleryController.selectAll() else viewModel.selectAll()
                        },
                        onInvertSelection = {
                            if (isGalleryMode) viewModel.galleryController.invertSelection() else viewModel.invertSelection()
                        },
                    )
                }

                browser.searchActive -> {
                    TopAppBar(
                        navigationIcon = {
                            IconButton(onClick = { viewModel.closeSearch() }) {
                                Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = s[Str.CLOSE_SEARCH])
                            }
                        },
                        title = {
                            OutlinedTextField(
                                value = browser.searchQuery,
                                onValueChange = { viewModel.updateSearchQuery(it) },
                                placeholder = { Text(s[Str.FILTER_FILES]) },
                                singleLine = true,
                                trailingIcon = {
                                    if (browser.searchQuery.isNotEmpty()) {
                                        IconButton(onClick = { viewModel.updateSearchQuery("") }) {
                                            Icon(Icons.Filled.Close, contentDescription = s[Str.CLEAR_SEARCH])
                                        }
                                    }
                                },
                                modifier = Modifier.fillMaxWidth(),
                            )
                        },
                    )
                }

                else -> {
                    val titleLabel = if (isLibraryGallery) {
                        s[Str.GALLERY_PHOTOS_AND_VIDEOS]
                    } else {
                        browser.breadcrumbs.lastOrNull()?.label ?: curDir!!.displayName
                    }
                    TopAppBar(
                        navigationIcon = {
                            IconButton(
                                onClick = {
                                    if (isLibraryGallery) viewModel.navigateToStorageHome() else viewModel.navigateUpOrHome()
                                },
                            ) {
                                Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = s[Str.NAVIGATE_UP])
                            }
                        },
                        title = {
                            Text(
                                text = titleLabel,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                fontWeight = FontWeight.SemiBold,
                            )
                        },
                        actions = {
                            if (!isLibraryGallery) {
                                IconButton(onClick = { viewModel.openSearch() }) {
                                    Icon(Icons.Filled.Search, contentDescription = s[Str.SEARCH])
                                }
                            }
                            // Reuse the existing top-bar view-toggle slot as View as files <-> View as gallery escape hatch (spec §3.3)
                            if (curDir != null) {
                                if (isGalleryMode) {
                                    IconButton(onClick = { viewModel.switchBrowseLens(BrowseLens.FILES) }) {
                                        Icon(
                                            imageVector = Icons.AutoMirrored.Filled.ViewList,
                                            contentDescription = s[Str.GALLERY_VIEW_AS_FILES],
                                        )
                                    }
                                } else if (browser.isMediaRootCandidate) {
                                    IconButton(onClick = { viewModel.switchBrowseLens(BrowseLens.GALLERY) }) {
                                        Icon(
                                            imageVector = Icons.Filled.PhotoLibrary,
                                            contentDescription = s[Str.GALLERY_VIEW_AS_GALLERY],
                                        )
                                    }
                                } else {
                                    IconButton(onClick = { viewModel.toggleViewMode() }) {
                                        Icon(
                                            imageVector = if (settings.viewMode == ViewMode.LIST) Icons.Filled.GridView else Icons.AutoMirrored.Filled.ViewList,
                                            contentDescription = s[Str.TOGGLE_VIEW_MODE],
                                        )
                                    }
                                }
                            }
                            if (!isGalleryMode || galleryState.filter == MediaFilter.VIDEOS) {
                                IconButton(onClick = { showSortSheet = true }) {
                                    Icon(Icons.AutoMirrored.Filled.Sort, contentDescription = s[Str.SORT])
                                }
                            }
                            if (curDir != null) {
                                IconButton(
                                    onClick = {
                                        if (isCurrentDirFavorite) {
                                            viewModel.removeFavoriteByPath(curDir)
                                        } else {
                                            addFavoriteTarget = PendingFavorite(titleLabel, curDir, true)
                                        }
                                    },
                                ) {
                                    Icon(
                                        imageVector = if (isCurrentDirFavorite) Icons.Filled.Star else Icons.Filled.StarBorder,
                                        contentDescription = if (isCurrentDirFavorite) s[Str.REMOVE_FROM_FAVORITES] else s[Str.ADD_TO_FAVORITES],
                                        tint = if (isCurrentDirFavorite) {
                                            MaterialTheme.colorScheme.primary
                                        } else {
                                            MaterialTheme.colorScheme.onSurfaceVariant
                                        },
                                    )
                                }
                            }
                            Box {
                                IconButton(onClick = { overflowExpanded = true }) {
                                    Icon(Icons.Filled.MoreVert, contentDescription = s[Str.MORE_OPTIONS])
                                }
                                DropdownMenu(
                                    expanded = overflowExpanded,
                                    onDismissRequest = { overflowExpanded = false },
                                ) {
                                    if (isGalleryMode) {
                                        if (curDir != null) {
                                            DropdownMenuItem(
                                                text = { Text(s[Str.GALLERY_VIEW_AS_FILES]) },
                                                onClick = {
                                                    overflowExpanded = false
                                                    viewModel.switchBrowseLens(BrowseLens.FILES)
                                                },
                                            )
                                            DropdownMenuItem(
                                                text = { Text(s[Str.GALLERY_ALWAYS_OPEN_AS_FILES]) },
                                                onClick = {
                                                    overflowExpanded = false
                                                    viewModel.alwaysOpenCurrentFolderAsFiles()
                                                },
                                            )
                                            DropdownMenuItem(
                                                text = { Text(s[Str.SEARCH]) },
                                                onClick = {
                                                    overflowExpanded = false
                                                    viewModel.openSearch()
                                                },
                                            )
                                        }
                                        DropdownMenuItem(
                                            text = {
                                                Row(verticalAlignment = Alignment.CenterVertically) {
                                                    Checkbox(checked = settings.showHidden, onCheckedChange = null)
                                                    Spacer(Modifier.width(8.dp))
                                                    Text(s[Str.SHOW_HIDDEN_FILES])
                                                }
                                            },
                                            onClick = {
                                                overflowExpanded = false
                                                viewModel.toggleShowHidden()
                                            },
                                        )
                                        if (curDir != null) {
                                            DropdownMenuItem(
                                                text = { Text(s[Str.PROPERTIES]) },
                                                onClick = {
                                                    overflowExpanded = false
                                                    browser.currentDirNode?.let { propertiesTarget = it }
                                                },
                                            )
                                        }
                                        DropdownMenuItem(
                                            text = { Text(s[Str.REFRESH]) },
                                            onClick = {
                                                overflowExpanded = false
                                                val sc = browser.galleryScope
                                                if (sc != null) {
                                                    viewModel.galleryController.openScope(
                                                        sc,
                                                        isMediaRootAggregate = galleryState.isMediaRootAggregate,
                                                        preserveFilter = true,
                                                    )
                                                }
                                            },
                                        )
                                    } else if (curDir != null) {
                                        DropdownMenuItem(
                                            text = { Text(s[Str.SORT_ELLIPSIS]) },
                                            onClick = {
                                                overflowExpanded = false
                                                showSortSheet = true
                                            },
                                        )
                                        DropdownMenuItem(
                                            text = {
                                                Text(if (settings.viewMode == ViewMode.LIST) s[Str.VIEW_GRID_MENU] else s[Str.VIEW_LIST_MENU])
                                            },
                                            onClick = {
                                                overflowExpanded = false
                                                viewModel.toggleViewMode()
                                            },
                                        )
                                        DropdownMenuItem(
                                            text = { Text(s[Str.GALLERY_VIEW_AS_GALLERY]) },
                                            onClick = {
                                                overflowExpanded = false
                                                viewModel.switchBrowseLens(BrowseLens.GALLERY)
                                            },
                                        )
                                        DropdownMenuItem(
                                            text = {
                                                Row(verticalAlignment = Alignment.CenterVertically) {
                                                    Checkbox(checked = settings.showHidden, onCheckedChange = null)
                                                    Spacer(Modifier.width(8.dp))
                                                    Text(s[Str.SHOW_HIDDEN_FILES])
                                                }
                                            },
                                            onClick = {
                                                overflowExpanded = false
                                                viewModel.toggleShowHidden()
                                            },
                                        )
                                        DropdownMenuItem(
                                            text = { Text(s[Str.SELECT_ALL]) },
                                            onClick = {
                                                overflowExpanded = false
                                                viewModel.selectAll()
                                            },
                                        )
                                        HorizontalDivider()
                                        if (canWriteHere) {
                                            DropdownMenuItem(
                                                text = { Text(s[Str.NEW_FOLDER]) },
                                                onClick = {
                                                    overflowExpanded = false
                                                    showCreateFolderDialog = true
                                                },
                                            )
                                            DropdownMenuItem(
                                                text = { Text(s[Str.NEW_FILE]) },
                                                onClick = {
                                                    overflowExpanded = false
                                                    showCreateFileDialog = true
                                                },
                                            )
                                        }
                                        DropdownMenuItem(
                                            text = {
                                                Text(if (isCurrentDirFavorite) s[Str.REMOVE_FROM_FAVORITES] else s[Str.ADD_TO_FAVORITES])
                                            },
                                            onClick = {
                                                overflowExpanded = false
                                                if (isCurrentDirFavorite) {
                                                    viewModel.removeFavoriteByPath(curDir)
                                                } else {
                                                    addFavoriteTarget = PendingFavorite(titleLabel, curDir, true)
                                                }
                                            },
                                        )
                                        if (canWriteHere) {
                                            DropdownMenuItem(
                                                text = { Text(s[Str.HIDE_FROM_GALLERY_NOMEDIA]) },
                                                onClick = {
                                                    overflowExpanded = false
                                                    viewModel.toggleNomedia(curDir)
                                                },
                                            )
                                        }
                                        DropdownMenuItem(
                                            text = { Text(s[Str.PROPERTIES]) },
                                            onClick = {
                                                overflowExpanded = false
                                                browser.currentDirNode?.let { propertiesTarget = it }
                                            },
                                        )
                                        DropdownMenuItem(
                                            text = { Text(s[Str.REFRESH]) },
                                            onClick = {
                                                overflowExpanded = false
                                                viewModel.reloadCurrentDirectory(silent = false)
                                            },
                                        )
                                    }
                                }
                            }
                        },
                    )
                }
            }
        },
        floatingActionButton = {
            if (!isGalleryMode && !browser.isSelectionMode && canWriteHere && !browser.permissionRequired) {
                Box {
                    FloatingActionButton(
                        onClick = { fabMenuExpanded = true },
                    ) {
                        Icon(Icons.Filled.Add, contentDescription = s[Str.CREATE])
                    }
                    DropdownMenu(
                        expanded = fabMenuExpanded,
                        onDismissRequest = { fabMenuExpanded = false },
                    ) {
                        DropdownMenuItem(
                            leadingIcon = { Icon(Icons.Filled.CreateNewFolder, contentDescription = null) },
                            text = { Text(s[Str.NEW_FOLDER]) },
                            onClick = {
                                fabMenuExpanded = false
                                showCreateFolderDialog = true
                            },
                        )
                        DropdownMenuItem(
                            leadingIcon = { Icon(Icons.AutoMirrored.Filled.NoteAdd, contentDescription = null) },
                            text = { Text(s[Str.NEW_FILE]) },
                            onClick = {
                                fabMenuExpanded = false
                                showCreateFileDialog = true
                            },
                        )
                        if (clipboard != null) {
                            HorizontalDivider()
                            DropdownMenuItem(
                                text = { Text(s[Str.PASTE_HERE]) },
                                onClick = {
                                    fabMenuExpanded = false
                                    viewModel.pasteClipboardInto(context, curDir)
                                },
                            )
                        }
                    }
                }
            }
        },
        bottomBar = {
            when {
                isGalleryMode && galleryState.isSelectionMode -> {
                    val selectedNodes = gallerySelectedNodes()
                    SelectionBottomBar(
                        selectedNodes = selectedNodes,
                        variant = SelectionBarVariant.MEDIA,
                        onSend = {
                            sendTargetsFromGallery = true
                            sendToDeviceTargets = selectedNodes
                        },
                        onCopy = {
                            viewModel.copyPathsToClipboard(selectedNodes.map { it.path }, TransferMode.COPY)
                            viewModel.galleryController.clearSelection()
                        },
                        onCut = {
                            viewModel.copyPathsToClipboard(selectedNodes.map { it.path }, TransferMode.MOVE)
                            viewModel.galleryController.clearSelection()
                        },
                        onDelete = { deleteTargets = selectedNodes },
                        onShare = {
                            scope.launch {
                                val paths = if (settings.galleryExportFormat != com.minifile.explorer.core.gallery.MediaExportFormat.ORIGINAL || settings.galleryRemoveLocationOnExport) {
                                    viewModel.container.imageEditorEngine.prepareForExport(
                                        paths = selectedNodes.map { it.path },
                                        format = settings.galleryExportFormat,
                                        removeLocation = settings.galleryRemoveLocationOnExport,
                                    ).first
                                } else {
                                    selectedNodes.map { it.path }
                                }
                                val shareNodes = withContext(Dispatchers.IO) {
                                    paths.mapNotNull { p -> runCatching { viewModel.container.fileSystem.stat(p) }.getOrNull() }
                                }.ifEmpty { selectedNodes }
                                UiFormatters.shareItemsAsync(
                                    context = context,
                                    safFs = viewModel.container.safFileSystem,
                                    fs = viewModel.container.fileSystem,
                                    nodes = shareNodes,
                                ).onFailure { viewModel.emitSimpleMessage(it.message ?: s[Str.CANNOT_SHARE_SELECTION]) }
                            }
                        },
                        onMoreAction = { action ->
                            when (action) {
                                SelectionMoreAction.CUT_MEDIA -> {
                                    viewModel.copyPathsToClipboard(selectedNodes.map { it.path }, TransferMode.MOVE)
                                    viewModel.galleryController.clearSelection()
                                }
                                SelectionMoreAction.EDIT_MEDIA -> {
                                    selectedNodes.singleOrNull()?.let {
                                        viewModel.galleryController.clearSelection()
                                        viewModel.openMediaEditor(it.path)
                                    }
                                }
                                SelectionMoreAction.RENAME -> selectedNodes.singleOrNull()?.let { renameTarget = it }
                                SelectionMoreAction.COPY_TO_FAVORITE -> {
                                    favoritePickerRequest = FavoriteTransferRequest(
                                        items = selectedNodes.map { it.path },
                                        initialMode = TransferMode.COPY,
                                        fromClipboard = false,
                                    )
                                }
                                SelectionMoreAction.MOVE_TO_FAVORITE -> {
                                    favoritePickerRequest = FavoriteTransferRequest(
                                        items = selectedNodes.map { it.path },
                                        initialMode = TransferMode.MOVE,
                                        fromClipboard = false,
                                    )
                                }
                                SelectionMoreAction.COMPRESS_ZIP -> compressTargets = selectedNodes
                                SelectionMoreAction.SEND_TO_DEVICE -> {
                                    sendTargetsFromGallery = true
                                    sendToDeviceTargets = selectedNodes
                                }
                                SelectionMoreAction.PROPERTIES -> selectedNodes.singleOrNull()?.let { propertiesTarget = it }
                                else -> Unit
                            }
                        },
                    )
                }

                browser.isSelectionMode -> {
                    val selectedNodes = viewModel.selectedNodes()
                    SelectionBottomBar(
                        selectedNodes = selectedNodes,
                        onCopy = { viewModel.copyPathsToClipboard(selectedNodes.map { it.path }, TransferMode.COPY) },
                        onCut = { viewModel.copyPathsToClipboard(selectedNodes.map { it.path }, TransferMode.MOVE) },
                        onDelete = { deleteTargets = selectedNodes },
                        onShare = {
                            scope.launch {
                                UiFormatters.shareItemsAsync(
                                    context = context,
                                    safFs = viewModel.container.safFileSystem,
                                    fs = viewModel.container.fileSystem,
                                    nodes = selectedNodes,
                                ).onFailure { viewModel.emitSimpleMessage(it.message ?: s[Str.CANNOT_SHARE_SELECTION]) }
                            }
                        },
                        onMoreAction = { action ->
                            when (action) {
                                SelectionMoreAction.RENAME -> selectedNodes.singleOrNull()?.let { renameTarget = it }
                                SelectionMoreAction.COPY_TO_FAVORITE -> {
                                    favoritePickerRequest = FavoriteTransferRequest(
                                        items = selectedNodes.map { it.path },
                                        initialMode = TransferMode.COPY,
                                        fromClipboard = false,
                                    )
                                }

                                SelectionMoreAction.MOVE_TO_FAVORITE -> {
                                    favoritePickerRequest = FavoriteTransferRequest(
                                        items = selectedNodes.map { it.path },
                                        initialMode = TransferMode.MOVE,
                                        fromClipboard = false,
                                    )
                                }

                                SelectionMoreAction.COMPRESS_ZIP -> compressTargets = selectedNodes
                                SelectionMoreAction.SEND_TO_DEVICE -> {
                                    sendTargetsFromGallery = false
                                    sendToDeviceTargets = selectedNodes
                                }
                                SelectionMoreAction.EXTRACT_ZIP -> selectedNodes.singleOrNull()?.let { extractTarget = it.path }
                                SelectionMoreAction.ADD_TO_FAVORITES -> selectedNodes.singleOrNull()?.let {
                                    if (it.path in favoritePaths) {
                                        viewModel.removeFavoriteByPath(it.path)
                                    } else {
                                        addFavoriteTarget = PendingFavorite(it.name, it.path, it.isDirectory)
                                    }
                                    viewModel.clearSelection()
                                }

                                SelectionMoreAction.TOGGLE_NOMEDIA -> {
                                    selectedNodes.filter { it.isDirectory }.forEach { viewModel.toggleNomedia(it.path) }
                                    viewModel.clearSelection()
                                }

                                SelectionMoreAction.PROPERTIES -> selectedNodes.singleOrNull()?.let { propertiesTarget = it }
                                SelectionMoreAction.EDIT_MEDIA -> selectedNodes.singleOrNull()?.let { viewModel.openMediaEditor(it.path) }
                                SelectionMoreAction.CUT_MEDIA -> viewModel.copyPathsToClipboard(selectedNodes.map { it.path }, TransferMode.MOVE)
                            }
                        },
                    )
                }

                clipboard != null -> {
                    val disabledPasteReason = when {
                        curDir == null -> s[Str.OPEN_FOLDER_TO_PASTE]
                        !canWriteHere && curDir is VfsPath.ICloud -> {
                            val norm = PathUtils.normalizeLocalPath(curDir.remotePath)
                            when {
                                norm == "/" -> s[Str.ICLOUD_ROOT_READ_ONLY]
                                norm == "/$ICLOUD_ROOT_PHOTOS" ||
                                    norm.startsWith("/$ICLOUD_ROOT_PHOTOS/") -> s[Str.ICLOUD_PHOTOS_READ_ONLY]
                                else -> s[Str.READ_ONLY_FOLDER]
                            }
                        }
                        !canWriteHere -> s[Str.READ_ONLY_FOLDER]
                        else -> null
                    }
                    ClipboardBar(
                        clipboard = clipboard!!,
                        canPasteHere = canWriteHere,
                        disabledPasteReason = disabledPasteReason,
                        onPasteHere = { curDir?.let { viewModel.pasteClipboardInto(context, it) } },
                        onPickFavorite = {
                            favoritePickerRequest = FavoriteTransferRequest(
                                items = clipboard!!.items,
                                initialMode = clipboard!!.mode,
                                fromClipboard = true,
                            )
                        },
                        onClear = { ClipboardHolder.clear() },
                    )
                }
            }
        },
    ) { innerPadding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding),
        ) {
            if (curDir != null) {
                BreadcrumbBar(
                    crumbs = browser.breadcrumbs,
                    onHomeClick = { viewModel.navigateToStorageHome() },
                    onCrumbClick = { target ->
                        if (target != curDir) viewModel.navigateToDirectory(target)
                    },
                    onCrumbLongPress = { target ->
                        val raw = when (target) {
                            is VfsPath.Local -> target.normalized
                            is VfsPath.Saf -> target.documentId
                            is VfsPath.Ftp -> target.serialize()
                            is VfsPath.GDrive -> target.serialize()
                            is VfsPath.ICloud -> target.serialize()
                        }
                        UiFormatters.copyToSystemClipboard(context, s[Str.PATH], raw)
                        viewModel.emitSimpleMessage(s.format(Str.COPIED_PATH, raw))
                    },
                )
            }

            if (isGalleryMode) {
                GalleryLensContent(
                    state = galleryState,
                    exportFormat = settings.galleryExportFormat,
                    removeLocationOnExport = settings.galleryRemoveLocationOnExport,
                    thumbnailCache = viewModel.container.galleryThumbnailCache,
                    onSelectFilter = { viewModel.galleryController.setFilter(it) },
                    onSelectGroupBy = { groupBy ->
                        if (groupBy == GalleryGroupBy.PLACE) {
                            onRequestMediaLocationPermission()
                        }
                        viewModel.galleryController.setGroupBy(groupBy)
                    },
                    onSelectDensity = { viewModel.galleryController.setDensity(it) },
                    onSelectExportFormat = { viewModel.galleryController.setExportFormat(it) },
                    onToggleRemoveLocation = { viewModel.galleryController.setRemoveLocationOnExport(it) },
                    onOpenSubfolder = { subPath -> viewModel.navigateToDirectory(subPath) },
                    onItemClick = { item ->
                        val sc = browser.galleryScope ?: GalleryScope.Library
                        viewModel.openMediaViewer(sc, item.path)
                    },
                    onToggleSelect = { viewModel.galleryController.toggleSelection(it) },
                    onToggleSectionSelect = { viewModel.galleryController.toggleSectionSelection(it) },
                    onDragSelectUpdate = { anchor, cur, initSel, targetSel ->
                        viewModel.galleryController.applyDragSelection(anchor, cur, initSel, targetSel)
                    },
                    onViewAsFiles = { viewModel.switchBrowseLens(BrowseLens.FILES) },
                )
            } else {

            if (browser.searchActive) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 4.dp),
                ) {
                    FilterChip(
                        selected = browser.recursiveSearch,
                        onClick = { viewModel.toggleRecursiveSearch(!browser.recursiveSearch) },
                        label = { Text(s[Str.SEARCH_SUBFOLDERS]) },
                    )
                    if (browser.recursiveSearch) {
                        Text(
                            text = s.format(Str.MATCHES_COUNT, browser.recursiveHits.size),
                            style = MaterialTheme.typography.labelMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                }
                if (browser.isRecursiveSearching) {
                    LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                }
            }

            when {
                browser.isLoading -> {
                    Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                        CircularProgressIndicator()
                    }
                }

                browser.permissionRequired -> {
                    Column(
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.Center,
                        modifier = Modifier
                            .fillMaxSize()
                            .padding(24.dp),
                    ) {
                        Icon(
                            Icons.Filled.Lock,
                            contentDescription = null,
                            tint = MaterialTheme.colorScheme.primary,
                            modifier = Modifier.size(48.dp),
                        )
                        Spacer(Modifier.height(12.dp))
                        Text(s[Str.ALLOW_MANAGE_STORAGE_TITLE], style = MaterialTheme.typography.titleMedium)
                        Spacer(Modifier.height(6.dp))
                        Text(
                            s[Str.ALLOW_MANAGE_STORAGE_DESC],
                            style = MaterialTheme.typography.bodyMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                        Spacer(Modifier.height(16.dp))
                        Button(onClick = onGrantAllFilesAccess) {
                            Text(s[Str.GRANT_ACCESS])
                        }
                    }
                }

                browser.errorMessage != null -> {
                    Column(
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.Center,
                        modifier = Modifier
                            .fillMaxSize()
                            .padding(24.dp),
                    ) {
                        Text(browser.errorMessage!!, style = MaterialTheme.typography.bodyLarge)
                        Spacer(Modifier.height(12.dp))
                        OutlinedButton(onClick = { viewModel.reloadCurrentDirectory(silent = false) }) {
                            Text(s[Str.RETRY])
                        }
                    }
                }

                browser.searchActive && browser.recursiveSearch -> {
                    if (browser.recursiveHits.isEmpty() && !browser.isRecursiveSearching) {
                        EmptyFolderView(
                            title = s[Str.NO_MATCHING_FILES],
                            subtitle = s[Str.TRY_ANOTHER_QUERY],
                        )
                    } else {
                        LazyColumn(
                            contentPadding = PaddingValues(bottom = 88.dp),
                            modifier = Modifier.fillMaxSize(),
                        ) {
                            items(browser.recursiveHits, key = { it.node.path.serialize() }) { hit ->
                                FileListRow(
                                    node = hit.node,
                                    selected = hit.node.path in browser.selectedPaths,
                                    selectionMode = browser.isSelectionMode,
                                    isFavorite = hit.node.path in favoritePaths,
                                    isCutPending = hit.node.path in cutSet,
                                    showThumbnails = settings.showThumbnails,
                                    safFs = viewModel.container.safFileSystem,
                                    icloudFs = viewModel.container.icloudFileSystem,
                                    subtitleOverride = "${hit.relativePath} · ${UiFormatters.formatSize(context, hit.node.size)}",
                                    onClick = { handleNodeTap(hit.node) },
                                    onLongClick = { viewModel.toggleSelection(hit.node.path, rangeSelect = true) },
                                    onToggleSelect = { viewModel.toggleSelection(hit.node.path) },
                                    onAction = { handleRowAction(hit.node, it) },
                                )
                            }
                        }
                    }
                }

                browser.visibleEntries.isEmpty() -> {
                    val softNotice = browser.softNoticeMessage
                    if (browser.searchQuery.isEmpty() && softNotice != null) {
                        Column(
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.Center,
                            modifier = Modifier
                                .fillMaxSize()
                                .padding(24.dp),
                        ) {
                            Text(softNotice, style = MaterialTheme.typography.bodyLarge)
                            Spacer(Modifier.height(12.dp))
                            OutlinedButton(onClick = { viewModel.reloadCurrentDirectory(silent = false) }) {
                                Text(s[Str.RETRY])
                            }
                        }
                    } else {
                        EmptyFolderView(
                            title = if (browser.searchQuery.isNotEmpty()) s[Str.NO_MATCHING_ITEMS] else s[Str.NOTHING_HERE_YET],
                            subtitle = when {
                                browser.searchQuery.isNotEmpty() -> s[Str.CLEAR_FILTER_OR_SUBFOLDERS]
                                canWriteHere -> s[Str.TAP_PLUS_TO_CREATE]
                                else -> ""
                            },
                        )
                    }
                }

                settings.viewMode == ViewMode.GRID -> {
                    LazyVerticalGrid(
                        columns = GridCells.Adaptive(minSize = 108.dp),
                        contentPadding = PaddingValues(start = 12.dp, end = 12.dp, top = 8.dp, bottom = 92.dp),
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                        modifier = Modifier.fillMaxSize(),
                    ) {
                        items(browser.visibleEntries, key = { it.path.serialize() }) { node ->
                            FileGridCell(
                                node = node,
                                selected = node.path in browser.selectedPaths,
                                isFavorite = node.path in favoritePaths,
                                isCutPending = node.path in cutSet,
                                showThumbnails = settings.showThumbnails,
                                safFs = viewModel.container.safFileSystem,
                                icloudFs = viewModel.container.icloudFileSystem,
                                onClick = { handleNodeTap(node) },
                                onLongClick = { viewModel.toggleSelection(node.path, rangeSelect = browser.isSelectionMode) },
                                onAction = { handleRowAction(node, it) },
                            )
                        }
                    }
                }

                else -> {
                    LazyColumn(
                        contentPadding = PaddingValues(bottom = 92.dp),
                        modifier = Modifier.fillMaxSize(),
                    ) {
                        items(browser.visibleEntries, key = { it.path.serialize() }) { node ->
                            FileListRow(
                                node = node,
                                selected = node.path in browser.selectedPaths,
                                selectionMode = browser.isSelectionMode,
                                isFavorite = node.path in favoritePaths,
                                isCutPending = node.path in cutSet,
                                showThumbnails = settings.showThumbnails,
                                safFs = viewModel.container.safFileSystem,
                                icloudFs = viewModel.container.icloudFileSystem,
                                onClick = { handleNodeTap(node) },
                                onLongClick = { viewModel.toggleSelection(node.path, rangeSelect = browser.isSelectionMode) },
                                onToggleSelect = { viewModel.toggleSelection(node.path) },
                                onAction = { handleRowAction(node, it) },
                            )
                        }
                    }
                }
            }
            }
        }
    }

    // Sheets & Dialogs
    if (showSortSheet) {
        val isVideoSortActive = isGalleryMode && galleryState.filter == MediaFilter.VIDEOS
        SortBottomSheet(
            currentSort = settings.sort,
            viewMode = settings.viewMode,
            showHidden = settings.showHidden,
            onUpdateSort = { viewModel.updateSort(it) },
            onToggleViewMode = { viewModel.toggleViewMode() },
            onToggleShowHidden = { viewModel.toggleShowHidden() },
            onDismiss = { showSortSheet = false },
            videoSortMode = if (isVideoSortActive) galleryState.videoSort else null,
            onSelectVideoSort = if (isVideoSortActive) { { viewModel.galleryController.setVideoSort(it) } } else null,
        )
    }

    if (showCreateFolderDialog) {
        CreateFolderDialog(
            existingNames = existingNames,
            onConfirm = { name, onErr -> viewModel.createNewFolder(name, onErr) },
            onDismiss = { showCreateFolderDialog = false },
        )
    }

    if (showCreateFileDialog) {
        CreateFileDialog(
            existingNames = existingNames,
            onConfirm = { name, openEd, onErr -> viewModel.createNewFile(name, openEd, onErr) },
            onDismiss = { showCreateFileDialog = false },
        )
    }

    renameTarget?.let { target ->
        RenameDialog(
            node = target,
            onConfirm = { newName, onErr, onSuccess ->
                viewModel.renameItem(target.path, newName, onErr, onSuccess)
            },
            onDismiss = { renameTarget = null },
        )
    }

    deleteTargets?.let { list ->
        DeleteConfirmDialog(
            nodes = list,
            onConfirm = { viewModel.deleteItems(context, list.map { it.path }) },
            onDismiss = { deleteTargets = null },
        )
    }

    propertiesTarget?.let { node ->
        PropertiesSheet(
            node = node,
            isFavorite = node.path in favoritePaths,
            fileOps = viewModel.container.fileOperations,
            checksumCalculator = viewModel.container.checksumCalculator,
            safFs = viewModel.container.safFileSystem,
            onRequestRename = { renameTarget = node },
            onToggleFavorite = {
                if (node.path in favoritePaths) {
                    viewModel.removeFavoriteByPath(node.path)
                } else {
                    addFavoriteTarget = PendingFavorite(node.name, node.path, node.isDirectory)
                }
            },
            onToggleNomedia = { viewModel.toggleNomedia(node.path) },
            onCopiedMessage = { viewModel.emitSimpleMessage(it) },
            onDismiss = { propertiesTarget = null },
        )
    }

    addFavoriteTarget?.let { pending ->
        AddFavoriteDialog(
            defaultName = pending.defaultName,
            onConfirm = { chosenName ->
                viewModel.addOrUpdateFavorite(
                    name = chosenName,
                    path = pending.path,
                    isDirectory = pending.isDirectory,
                )
            },
            onDismiss = { addFavoriteTarget = null },
        )
    }

    compressTargets?.let { nodes ->
        val compressDir = curDir ?: VfsPath.Local(android.os.Environment.getExternalStorageDirectory().absolutePath)
        CompressZipDialog(
            items = nodes,
            currentDir = compressDir,
            existingNames = existingNames,
            favorites = favorites,
            onConfirm = { name, dst, lvl ->
                viewModel.compressItemsToZip(
                    context = context,
                    items = nodes.map { it.path },
                    destinationDir = dst,
                    archiveName = name,
                    compressionLevel = lvl,
                )
            },
            onDismiss = { compressTargets = null },
        )
    }

    extractTarget?.let { zipPath ->
        val extractDir = curDir ?: VfsPath.Local(android.os.Environment.getExternalStorageDirectory().absolutePath)
        ExtractZipDialog(
            zipPath = zipPath,
            defaultParentDir = extractDir,
            favorites = favorites,
            onConfirm = { dst, sub, overwrite ->
                viewModel.extractArchive(
                    context = context,
                    zipPath = zipPath,
                    destinationDir = dst,
                    createSubfolderName = sub,
                    overwrite = overwrite,
                )
            },
            onDismiss = { extractTarget = null },
        )
    }

    favoritePickerRequest?.let { req ->
        FavoritePickerSheet(
            items = req.items,
            initialMode = req.initialMode,
            favorites = favorites,
            sortByRecency = settings.favoritePickerSortByRecency,
            volumes = volumes,
            currentDir = curDir,
            fs = viewModel.container.fileSystem,
            onSelectFavorite = { fav, chosenMode ->
                favoritePickerRequest = null
                viewModel.executeTransferToFavorite(
                    context = context,
                    items = req.items,
                    mode = chosenMode,
                    favorite = fav,
                    clearClipboardOnComplete = req.fromClipboard,
                )
            },
            onSelectCustomFolder = { dir, label, chosenMode ->
                favoritePickerRequest = null
                viewModel.executeTransfer(
                    context = context,
                    items = req.items,
                    mode = chosenMode,
                    destinationDir = dir,
                    destinationLabel = label,
                    clearClipboardOnComplete = req.fromClipboard,
                )
            },
            onAddCurrentFolderToFavorites = {
                if (curDir != null) {
                    addFavoriteTarget = PendingFavorite(
                        defaultName = browser.breadcrumbs.lastOrNull()?.label ?: curDir.displayName,
                        path = curDir,
                        isDirectory = true,
                    )
                }
            },
            onDismiss = { favoritePickerRequest = null },
        )
    }

    sendToDeviceTargets?.let { nodes ->
        SendToDeviceSheet(
            items = nodes,
            viewModel = viewModel,
            onSelectPeer = { peer ->
                sendToDeviceTargets = null
                val fromGallery = sendTargetsFromGallery
                sendTargetsFromGallery = false
                if (fromGallery) {
                    viewModel.sendMediaToPeer(
                        context = context,
                        peer = peer,
                        paths = nodes.map { it.path },
                    )
                } else {
                    viewModel.sendToPeer(
                        context = context,
                        peer = peer,
                        items = nodes.map { it.path },
                    )
                }
            },
            onDismiss = {
                sendToDeviceTargets = null
                sendTargetsFromGallery = false
            },
        )
    }
}

@Composable
private fun EmptyFolderView(title: String, subtitle: String) {
    Column(
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center,
        modifier = Modifier
            .fillMaxSize()
            .padding(24.dp),
    ) {
        Icon(
            imageVector = Icons.Filled.FolderOpen,
            contentDescription = null,
            tint = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.size(52.dp),
        )
        Spacer(Modifier.height(10.dp))
        Text(title, style = MaterialTheme.typography.titleMedium)
        Spacer(Modifier.height(4.dp))
        Text(
            subtitle,
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}
