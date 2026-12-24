package com.minifile.explorer.ui.screens

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.clickable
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
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.AddToDrive
import androidx.compose.material.icons.filled.ArrowDownward
import androidx.compose.material.icons.filled.ArrowUpward
import androidx.compose.material.icons.filled.Cloud
import androidx.compose.material.icons.filled.Description
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Star
import androidx.compose.material.icons.filled.StarBorder
import androidx.compose.material.icons.filled.Usb
import androidx.compose.material.icons.filled.VisibilityOff
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarDuration
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.SnackbarResult
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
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
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.core.model.Favorite
import com.minifile.explorer.core.vfs.VfsNode
import com.minifile.explorer.core.vfs.VfsPath
import com.minifile.explorer.ui.MainViewModel
import com.minifile.explorer.ui.components.PropertiesSheet
import com.minifile.explorer.ui.i18n.LocalAppStrings
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun FavoritesScreen(
    viewModel: MainViewModel,
    onClose: (() -> Unit)? = null,
) {
    val context = LocalContext.current
    val s = LocalAppStrings.current
    val scope = rememberCoroutineScope()
    val favorites by viewModel.favorites.collectAsState()
    val snackbarHostState = remember { SnackbarHostState() }

    val statMap = remember { mutableStateMapOf<String, VfsNode?>() }
    var renameTarget by remember { mutableStateOf<Favorite?>(null) }
    var unavailablePrompt by remember { mutableStateOf<Favorite?>(null) }
    var propertiesNode by remember { mutableStateOf<VfsNode?>(null) }

    BackHandler(enabled = onClose != null) {
        onClose?.invoke()
    }

    LaunchedEffect(favorites) {
        for (fav in favorites) {
            val st = withContext(Dispatchers.IO) {
                runCatching { viewModel.container.fileSystem.stat(fav.path) }.getOrNull()
            }
            statMap[fav.id] = st
        }
    }

    Scaffold(
        topBar = {
            TopAppBar(
                navigationIcon = {
                    if (onClose != null) {
                        IconButton(onClick = onClose) {
                            Icon(
                                Icons.AutoMirrored.Filled.ArrowBack,
                                contentDescription = s[Str.BACK],
                            )
                        }
                    }
                },
                title = { Text(s[Str.FAVORITES], fontWeight = FontWeight.SemiBold) },
            )
        },
        snackbarHost = { SnackbarHost(snackbarHostState) },
    ) { innerPadding ->
        if (favorites.isEmpty()) {
            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.Center,
                modifier = Modifier
                    .fillMaxSize()
                    .padding(innerPadding)
                    .padding(24.dp),
            ) {
                Icon(
                    Icons.Filled.StarBorder,
                    contentDescription = null,
                    tint = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.size(52.dp),
                )
                Spacer(Modifier.height(10.dp))
                Text(s[Str.NO_FAVORITES_YET], style = MaterialTheme.typography.titleMedium)
                Spacer(Modifier.height(4.dp))
                Text(
                    s[Str.NO_FAVORITES_HINT],
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        } else {
            LazyColumn(
                contentPadding = PaddingValues(
                    top = innerPadding.calculateTopPadding(),
                    bottom = innerPadding.calculateBottomPadding() + 24.dp,
                ),
                modifier = Modifier.fillMaxSize(),
            ) {
                itemsIndexed(favorites, key = { _, f -> f.id }) { idx, fav ->
                    val node = statMap[fav.id]
                    val isAvailable = !statMap.containsKey(fav.id) || node != null
                    val effectiveIsDir = node?.isDirectory ?: fav.isDirectory
                    var menuOpen by remember { mutableStateOf(false) }

                    ListItem(
                        leadingContent = {
                            Icon(
                                imageVector = when {
                                    !isAvailable -> Icons.Filled.Warning
                                    effectiveIsDir -> Icons.Filled.Star
                                    else -> Icons.Filled.Description
                                },
                                contentDescription = null,
                                tint = if (isAvailable) {
                                    MaterialTheme.colorScheme.primary
                                } else {
                                    MaterialTheme.colorScheme.error
                                },
                            )
                        },
                        headlineContent = {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Text(
                                    text = fav.name,
                                    fontWeight = FontWeight.Medium,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                                if (node?.hasNomedia == true) {
                                    Spacer(Modifier.width(6.dp))
                                    Icon(
                                        Icons.Filled.VisibilityOff,
                                        contentDescription = s[Str.HIDDEN_FROM_GALLERY],
                                        tint = MaterialTheme.colorScheme.tertiary,
                                        modifier = Modifier.size(16.dp),
                                    )
                                }
                                if (fav.path is VfsPath.Saf) {
                                    Spacer(Modifier.width(6.dp))
                                    Icon(
                                        Icons.Filled.Usb,
                                        contentDescription = s[Str.EXTERNAL_SAF],
                                        modifier = Modifier.size(15.dp),
                                    )
                                }
                                if (fav.path is VfsPath.Ftp) {
                                    Spacer(Modifier.width(6.dp))
                                    Icon(
                                        Icons.Filled.Cloud,
                                        contentDescription = "FTP",
                                        modifier = Modifier.size(15.dp),
                                    )
                                }
                                if (fav.path is VfsPath.GDrive) {
                                    Spacer(Modifier.width(6.dp))
                                    Icon(
                                        Icons.Filled.AddToDrive,
                                        contentDescription = "Google Drive",
                                        modifier = Modifier.size(15.dp),
                                    )
                                }
                                if (fav.path is VfsPath.ICloud) {
                                    Spacer(Modifier.width(6.dp))
                                    Icon(
                                        Icons.Filled.Cloud,
                                        contentDescription = "iCloud",
                                        modifier = Modifier.size(15.dp),
                                    )
                                }
                            }
                        },
                        supportingContent = {
                            val sub = when (val p = fav.path) {
                                is VfsPath.Local -> p.normalized
                                is VfsPath.Saf -> p.documentId
                                is VfsPath.Ftp -> p.serialize()
                                is VfsPath.GDrive -> p.serialize()
                                is VfsPath.ICloud -> p.serialize()
                            }
                            Text(
                                text = if (isAvailable) sub else s.format(Str.UNAVAILABLE_PREFIX, sub),
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        },
                        trailingContent = {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                if (idx > 0) {
                                    IconButton(
                                        onClick = {
                                            scope.launch {
                                                val ids = favorites.map { it.id }.toMutableList()
                                                val moved = ids.removeAt(idx)
                                                ids.add(idx - 1, moved)
                                                viewModel.container.favoritesRepository.reorder(ids)
                                            }
                                        },
                                    ) {
                                        Icon(Icons.Filled.ArrowUpward, contentDescription = s[Str.MOVE_UP])
                                    }
                                }
                                if (idx < favorites.lastIndex) {
                                    IconButton(
                                        onClick = {
                                            scope.launch {
                                                val ids = favorites.map { it.id }.toMutableList()
                                                val moved = ids.removeAt(idx)
                                                ids.add(idx + 1, moved)
                                                viewModel.container.favoritesRepository.reorder(ids)
                                            }
                                        },
                                    ) {
                                        Icon(Icons.Filled.ArrowDownward, contentDescription = s[Str.MOVE_DOWN])
                                    }
                                }
                                Box {
                                    IconButton(onClick = { menuOpen = true }) {
                                        Icon(Icons.Filled.MoreVert, contentDescription = s.format(Str.MORE_ACTIONS_FOR, fav.name))
                                    }
                                    DropdownMenu(
                                        expanded = menuOpen,
                                        onDismissRequest = { menuOpen = false },
                                    ) {
                                        DropdownMenuItem(
                                            text = { Text(s[Str.RENAME]) },
                                            onClick = {
                                                menuOpen = false
                                                renameTarget = fav
                                            },
                                        )
                                        if (node != null) {
                                            DropdownMenuItem(
                                                text = { Text(s[Str.PROPERTIES]) },
                                                onClick = {
                                                    menuOpen = false
                                                    propertiesNode = node
                                                },
                                            )
                                        }
                                        HorizontalDivider()
                                        DropdownMenuItem(
                                            text = { Text(s[Str.REMOVE], color = MaterialTheme.colorScheme.error) },
                                            onClick = {
                                                menuOpen = false
                                                scope.launch {
                                                    viewModel.container.favoritesRepository.remove(fav.id)
                                                    val res = snackbarHostState.showSnackbar(
                                                        message = s.format(Str.REMOVED_FAV_SNACKBAR, fav.name),
                                                        actionLabel = s[Str.UNDO],
                                                        duration = SnackbarDuration.Short,
                                                    )
                                                    if (res == SnackbarResult.ActionPerformed) {
                                                        viewModel.container.favoritesRepository.add(
                                                            name = fav.name,
                                                            path = fav.path,
                                                            color = fav.color,
                                                            isDirectory = fav.isDirectory,
                                                        )
                                                    }
                                                }
                                            },
                                        )
                                    }
                                }
                            }
                        },
                        modifier = Modifier
                            .fillMaxWidth()
                            .clickable {
                                if (isAvailable) {
                                    viewModel.openFavoriteInBrowse(fav, context)
                                } else {
                                    unavailablePrompt = fav
                                }
                            },
                    )
                }
            }
        }
    }

    renameTarget?.let { fav ->
        var text by remember(fav.id) { mutableStateOf(fav.name) }
        AlertDialog(
            onDismissRequest = { renameTarget = null },
            title = { Text(s[Str.RENAME_FAVORITE]) },
            text = {
                OutlinedTextField(
                    value = text,
                    onValueChange = { text = it },
                    label = { Text(s[Str.NAME]) },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
            },
            confirmButton = {
                Button(
                    onClick = {
                        scope.launch {
                            viewModel.container.favoritesRepository.rename(fav.id, text)
                        }
                        renameTarget = null
                    },
                ) {
                    Text(s[Str.SAVE])
                }
            },
            dismissButton = {
                TextButton(onClick = { renameTarget = null }) { Text(s[Str.CANCEL]) }
            },
        )
    }

    unavailablePrompt?.let { fav ->
        AlertDialog(
            onDismissRequest = { unavailablePrompt = null },
            title = { Text(s.format(Str.FAV_UNAVAILABLE_TITLE, fav.name)) },
            text = {
                Text(
                    if (fav.isDirectory) s[Str.FAV_UNAVAILABLE_FOLDER_DESC] else s[Str.FAV_UNAVAILABLE_FILE_DESC],
                )
            },
            confirmButton = {
                Button(
                    onClick = {
                        scope.launch { viewModel.container.favoritesRepository.remove(fav.id) }
                        unavailablePrompt = null
                    },
                ) {
                    Text(s[Str.REMOVE_FAVORITE])
                }
            },
            dismissButton = {
                TextButton(onClick = { unavailablePrompt = null }) { Text(s[Str.KEEP]) }
            },
        )
    }

    propertiesNode?.let { node ->
        PropertiesSheet(
            node = node,
            isFavorite = favorites.any { it.path == node.path },
            fileOps = viewModel.container.fileOperations,
            checksumCalculator = viewModel.container.checksumCalculator,
            safFs = viewModel.container.safFileSystem,
            onRequestRename = {},
            onToggleFavorite = {
                if (favorites.any { it.path == node.path }) {
                    viewModel.removeFavoriteByPath(node.path)
                } else {
                    viewModel.addOrUpdateFavorite(node.name, node.path, isDirectory = node.isDirectory)
                }
            },
            onToggleNomedia = { viewModel.toggleNomedia(node.path) },
            onCopiedMessage = { viewModel.emitSimpleMessage(it) },
            onDismiss = { propertiesNode = null },
        )
    }
}
