import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  DIRECTORY_SNAPSHOT_DEFAULT_LIMIT,
  displayNameOfVfsPath,
  isImageOrVideoNode,
  type SearchHitDto,
  type VfsNodeDto,
  type VfsPathString,
} from '@minifile/platform';
import { useApp, type BridgeErrorSummary } from '../app/AppContext.js';
import { BreadcrumbBar } from '../components/BreadcrumbBar.js';
import { ClipboardBar } from '../components/ClipboardBar.js';
import {
  CompressZipDialog,
  DeleteConfirmDialog,
  NewFileDialog,
  NewFolderDialog,
  RenameDialog,
  SortAndViewSheet,
  WorkspaceExportDialog,
} from '../components/FileDialogs.js';
import { FileListItem } from '../components/FileListItem.js';
import {
  CloseIcon,
  FolderIcon,
  GalleryIcon,
  GridIcon,
  ListIcon,
  PlusIcon,
  SearchIcon,
  SortIcon,
  WarningIcon,
} from '../components/Icons.js';
import { OverflowMenu, TopAppBar, type DropdownMenuItemDef } from '../components/Primitives.js';
import { SelectionBottomBar, SelectionTopBar } from '../components/SelectionBars.js';
import { GalleryScreen } from './GalleryScreen.js';

export function BrowserScreen() {
  const {
    platform,
    capabilities,
    settings,
    favorites,
    nav,
    directoryEpoch,
    setModals,
    updateSettings,
    refreshFavorites,
    navigateToDir,
    navigateUp,
    openNode,
    openOverlay,
    setLens,
    toggleSelect,
    setSelection,
    clearSelection,
    setSearch,
    putClipboard,
    clearClipboard,
    showSnackbar,
    handleBridgeError,
    openServerReauth,
    openICloudPcsDialog,
    t,
  } = useApp();

  const currentDir = nav.currentDir!;
  const [dirNode, setDirNode] = useState<VfsNodeDto | null>(null);
  const [items, setItems] = useState<VfsNodeDto[]>([]);
  const [snapshotId, setSnapshotId] = useState<string | null>(null);
  const [totalCount, setTotalCount] = useState(0);
  const [hasMore, setHasMore] = useState(false);
  const [isReadOnly, setIsReadOnly] = useState(false);
  const [isMediaCandidate, setIsMediaCandidate] = useState(false);
  const [loading, setLoading] = useState(true);
  const [loadingMore, setLoadingMore] = useState(false);
  const [loadError, setLoadError] = useState<BridgeErrorSummary | null>(null);

  // Recursive search state (R2-4 batched `searchHits`)
  const [recursiveSearch, setRecursiveSearch] = useState(false);
  const [searchHits, setSearchHits] = useState<SearchHitDto[]>([]);
  const [searching, setSearching] = useState(false);

  // Local dialogs
  const [fabOpen, setFabOpen] = useState(false);
  const [newFolderOpen, setNewFolderOpen] = useState(false);
  const [newFileOpen, setNewFileOpen] = useState(false);
  const [sortSheetOpen, setSortSheetOpen] = useState(false);
  const [renameTarget, setRenameTarget] = useState<VfsNodeDto | null>(null);
  const [deleteTargets, setDeleteTargets] = useState<VfsPathString[] | null>(null);
  const [compressTargets, setCompressTargets] = useState<VfsPathString[] | null>(null);
  const [workspaceExportNode, setWorkspaceExportNode] = useState<VfsNodeDto | null>(null);

  const lastAnchorIndexRef = useRef<number | null>(null);
  const prevSnapshotRef = useRef<string | null>(null);
  const latestReqSeqRef = useRef(0);
  const lastLoadedDirRef = useRef<VfsPathString | null>(null);

  const loadDirectory = useCallback(async () => {
    const seq = ++latestReqSeqRef.current;
    const isDirChange = lastLoadedDirRef.current !== currentDir;
    lastLoadedDirRef.current = currentDir;

    setLoading(true);
    setLoadError(null);
    if (isDirChange) {
      // P0-8: Clear previous folder's rows immediately on path change so stale items never stay visible
      setItems([]);
      setDirNode(null);
      setSnapshotId(null);
      setTotalCount(0);
      setHasMore(false);
      setIsReadOnly(false);
      setIsMediaCandidate(false);
      lastAnchorIndexRef.current = null;
    }

    const reqId = `dir-${seq}`;
    try {
      const res = await platform.vfs.listDirectory({
        path: currentDir,
        includeHidden: settings.showHidden,
        sort: settings.sort,
        ...(!recursiveSearch && nav.searchActive && nav.searchQuery.trim()
          ? { filterQuery: nav.searchQuery.trim() }
          : {}),
        limit: DIRECTORY_SNAPSHOT_DEFAULT_LIMIT,
        offset: 0,
        requestId: reqId,
      });

      // P0-8: Drop stale responses from earlier slower requests
      if (seq !== latestReqSeqRef.current) {
        void platform.vfs.releaseDirectorySnapshot({ snapshotId: res.snapshotId }).catch(() => {});
        return;
      }

      if (prevSnapshotRef.current && prevSnapshotRef.current !== res.snapshotId) {
        void platform.vfs.releaseDirectorySnapshot({ snapshotId: prevSnapshotRef.current }).catch(() => {});
      }
      prevSnapshotRef.current = res.snapshotId;
      setSnapshotId(res.snapshotId);
      setDirNode(res.dirNode);
      setItems(res.items);
      setTotalCount(res.totalCount);
      setHasMore(res.hasMore);
      setIsReadOnly(res.isReadOnly);
      setIsMediaCandidate(res.isMediaRootCandidate);
      setLoadError(null);
      if (res.resolvedLens === 'GALLERY' && nav.lens !== 'GALLERY' && !nav.searchActive) {
        setLens('GALLERY');
      }
    } catch (err) {
      if (seq !== latestReqSeqRef.current) return;
      setItems([]);
      setDirNode(null);
      setTotalCount(0);
      setHasMore(false);
      const summary = handleBridgeError(err, { pathHint: currentDir, silent: true });
      setLoadError(summary);
    } finally {
      if (seq === latestReqSeqRef.current) {
        setLoading(false);
      }
    }
  }, [
    platform,
    currentDir,
    settings.showHidden,
    settings.sort,
    recursiveSearch,
    nav.searchActive,
    nav.searchQuery,
    directoryEpoch,
    handleBridgeError,
  ]);

  useEffect(() => {
    void loadDirectory();
  }, [loadDirectory]);

  useEffect(() => {
    return () => {
      if (prevSnapshotRef.current) {
        void platform.vfs.releaseDirectorySnapshot({ snapshotId: prevSnapshotRef.current }).catch(() => {});
      }
    };
  }, [platform]);

  // Recursive search listener
  useEffect(() => {
    if (!nav.searchActive || !recursiveSearch || !nav.searchQuery.trim()) {
      setSearchHits([]);
      setSearching(false);
      return;
    }
    const reqId = `search-${Date.now()}`;
    setSearchHits([]);
    setSearching(true);
    let active = true;

    const hHits = platform.vfs.addListener('searchHits', (ev) => {
      if (active && ev.requestId === reqId) {
        setSearchHits((prev) => [...prev, ...ev.hits]);
      }
    });
    const hDone = platform.vfs.addListener('searchDone', (ev) => {
      if (active && ev.requestId === reqId) {
        setSearching(false);
      }
    });

    void platform.vfs
      .searchRecursive({
        dir: currentDir,
        query: nav.searchQuery.trim(),
        includeHidden: settings.showHidden,
        maxDepth: 12,
        requestId: reqId,
      })
      .catch((err) => {
        if (active) {
          setSearching(false);
          handleBridgeError(err, { pathHint: currentDir });
        }
      });

    return () => {
      active = false;
      void platform.vfs.cancelRequest({ requestId: reqId }).catch(() => {});
      void hHits.then((h) => h.remove());
      void hDone.then((h) => h.remove());
    };
  }, [
    nav.searchActive,
    recursiveSearch,
    nav.searchQuery,
    currentDir,
    settings.showHidden,
    platform,
    handleBridgeError,
  ]);

  const loadMorePage = async () => {
    if (!snapshotId || !hasMore || loadingMore) return;
    setLoadingMore(true);
    try {
      const res = await platform.vfs.listDirectoryPage({
        snapshotId,
        offset: items.length,
        limit: DIRECTORY_SNAPSHOT_DEFAULT_LIMIT,
      });
      setItems((prev) => [...prev, ...res.items]);
      setTotalCount(res.totalCount);
      setHasMore(res.hasMore);
    } catch (err) {
      handleBridgeError(err, { pathHint: currentDir });
    } finally {
      setLoadingMore(false);
    }
  };

  const displayedNodes = useMemo(
    () => (recursiveSearch && nav.searchActive && nav.searchQuery.trim() ? searchHits.map((h) => h.node) : items),
    [recursiveSearch, nav.searchActive, nav.searchQuery, searchHits, items],
  );

  const handleSelectAll = async () => {
    try {
      if (snapshotId && totalCount > items.length) {
        const { paths } = await platform.vfs.getSnapshotPaths({
          snapshotId,
          ranges: [{ start: 0, end: totalCount }],
        });
        setSelection(paths);
      } else {
        setSelection(displayedNodes.map((n) => n.path));
      }
    } catch (err) {
      handleBridgeError(err, { pathHint: currentDir });
    }
  };

  const handleInvertSelection = async () => {
    try {
      let allPaths: VfsPathString[];
      if (snapshotId && totalCount > items.length) {
        const res = await platform.vfs.getSnapshotPaths({
          snapshotId,
          ranges: [{ start: 0, end: totalCount }],
        });
        allPaths = res.paths;
      } else {
        allPaths = displayedNodes.map((n) => n.path);
      }
      const inverted = allPaths.filter((p) => !nav.selectedPaths.has(p));
      setSelection(inverted);
    } catch (err) {
      handleBridgeError(err, { pathHint: currentDir });
    }
  };

  const handleToggleItemSelect = async (idx: number, path: VfsPathString, shiftKey: boolean) => {
    if (shiftKey && lastAnchorIndexRef.current !== null && snapshotId) {
      try {
        const start = Math.min(lastAnchorIndexRef.current, idx);
        const end = Math.max(lastAnchorIndexRef.current, idx) + 1;
        const { paths } = await platform.vfs.getSnapshotPaths({
          snapshotId,
          ranges: [{ start, end }],
        });
        const merged = new Set(nav.selectedPaths);
        for (const p of paths) merged.add(p);
        setSelection(merged);
        return;
      } catch (err) {
        handleBridgeError(err, { pathHint: currentDir });
      }
    }
    lastAnchorIndexRef.current = idx;
    toggleSelect(path);
  };

  const mediaSiblings = useMemo(
    () => displayedNodes.filter((n) => isImageOrVideoNode(n)),
    [displayedNodes],
  );

  // P1-24: Memoize folder gallery scope & callback so selection toggles never reopen the gallery scope
  const folderGalleryScope = useMemo(
    () => ({ kind: 'FOLDER' as const, dir: currentDir, includeSubtree: true }),
    [currentDir],
  );

  const handleSwitchToFiles = useCallback(
    async (alwaysFiles: boolean) => {
      try {
        await platform.gallery.setFolderLensOverride({
          dir: currentDir,
          lens: 'FILES',
          ...(alwaysFiles ? { alwaysFiles: true } : {}),
        });
        setLens('FILES');
      } catch (err) {
        handleBridgeError(err, { pathHint: currentDir });
      }
    },
    [platform, currentDir, setLens, handleBridgeError],
  );

  const favPathSet = useMemo(() => new Set(favorites.map((f) => f.path)), [favorites]);
  const isCurrentFav = favPathSet.has(currentDir);
  const selectionMode = nav.selectedPaths.size > 0;
  const selectedArray = useMemo(() => [...nav.selectedPaths], [nav.selectedPaths]);

  if (nav.lens === 'GALLERY' && !nav.searchActive) {
    return (
      <GalleryScreen
        scope={folderGalleryScope}
        title={displayNameOfVfsPath(currentDir)}
        canSwitchToFiles
        onSwitchToFiles={handleSwitchToFiles}
        onBack={navigateUp}
      />
    );
  }

  const buildRowMenu = (node: VfsNodeDto): DropdownMenuItemDef[] => {
    const out: DropdownMenuItemDef[] = [];
    if (node.exportFormats && node.exportFormats.length > 0) {
      out.push({
        id: 'export-as',
        label: t('export_as'),
        onClick: () => setWorkspaceExportNode(node),
      });
    }
    if (!node.isDirectory) {
      out.push(
        {
          id: 'open-with',
          label: t('open_with'),
          onClick: () =>
            void platform.vfs
              .openExternally({ path: node.path, chooser: true })
              .catch((err) => handleBridgeError(err, { pathHint: node.path })),
        },
        {
          id: 'open-text',
          label: t('open_as_text'),
          onClick: () => openOverlay({ kind: 'TEXT_EDITOR', path: node.path }),
        },
      );
    }
    out.push(
      { id: 'select', label: t('select'), onClick: () => toggleSelect(node.path) },
      { id: 'copy', label: t('copy'), onClick: () => putClipboard([node.path], 'COPY') },
      { id: 'cut', label: t('cut'), disabled: !node.canWrite, onClick: () => putClipboard([node.path], 'MOVE') },
      {
        id: 'copy-to',
        label: t('copy_to_favorite'),
        onClick: () =>
          setModals((m) => ({
            ...m,
            favoritePicker: { items: [node.path], initialMode: 'COPY', sourceDir: currentDir },
          })),
      },
      {
        id: 'send',
        label: t('send_to_device'),
        onClick: () => setModals((m) => ({ ...m, sendToDevicePaths: [node.path] })),
      },
      {
        id: 'rename',
        label: t('rename'),
        disabled: !node.canWrite,
        onClick: () => setRenameTarget(node),
      },
      {
        id: 'compress',
        label: t('compress_to_zip'),
        onClick: () => setCompressTargets([node.path]),
      },
      {
        id: 'fav',
        label: favPathSet.has(node.path) ? t('remove_from_favorites') : t('add_to_favorites'),
        onClick: async () => {
          try {
            const existing = favorites.find((f) => f.path === node.path);
            if (existing) await platform.vfs.removeFavorite({ id: existing.id });
            else await platform.vfs.addFavorite({ name: node.name, path: node.path, isDirectory: node.isDirectory });
            await refreshFavorites();
          } catch (err) {
            handleBridgeError(err, { pathHint: node.path });
          }
        },
      },
    );
    if (node.isDirectory && capabilities.hasNomediaTools) {
      out.push({
        id: 'nomedia',
        label: node.hasNomedia ? t('unhide') : t('hide_from_gallery'),
        onClick: () =>
          void platform.vfs
            .toggleNomedia({ dir: node.path, hidden: !node.hasNomedia })
            .catch((err) => handleBridgeError(err, { pathHint: node.path })),
      });
    }
    out.push(
      {
        id: 'props',
        label: t('properties'),
        onClick: () => setModals((m) => ({ ...m, propertiesNode: node })),
      },
      {
        id: 'delete',
        label: t('delete'),
        danger: true,
        disabled: !node.canWrite,
        onClick: () => setDeleteTargets([node.path]),
      },
    );
    return out;
  };

  const overflowMenuItems: DropdownMenuItemDef[] = [
    {
      id: 'select-items',
      label: t('select_items'),
      disabled: displayedNodes.length === 0,
      onClick: () => {
        if (displayedNodes[0]) toggleSelect(displayedNodes[0].path);
      },
    },
    { id: 'select-all', label: t('select_all'), disabled: displayedNodes.length === 0, onClick: () => void handleSelectAll() },
    { id: 'sort', label: t('sort_and_view'), onClick: () => setSortSheetOpen(true) },
    {
      id: 'hidden',
      label: `${t('show_hidden_files')}: ${settings.showHidden ? 'ON' : 'OFF'}`,
      onClick: () => void updateSettings({ showHidden: !settings.showHidden }),
    },
    { id: 'new-folder', label: t('new_folder'), disabled: isReadOnly, onClick: () => setNewFolderOpen(true) },
    { id: 'new-file', label: t('new_file'), disabled: isReadOnly, onClick: () => setNewFileOpen(true) },
    {
      id: 'fav-dir',
      label: isCurrentFav ? t('remove_from_favorites') : t('add_to_favorites'),
      onClick: async () => {
        try {
          const existing = favorites.find((f) => f.path === currentDir);
          if (existing) await platform.vfs.removeFavorite({ id: existing.id });
          else
            await platform.vfs.addFavorite({
              name: displayNameOfVfsPath(currentDir),
              path: currentDir,
              isDirectory: true,
            });
          await refreshFavorites();
        } catch (err) {
          handleBridgeError(err, { pathHint: currentDir });
        }
      },
    },
    ...(capabilities.hasNomediaTools && dirNode
      ? [
          {
            id: 'nomedia-dir',
            label: dirNode.hasNomedia ? t('unhide') : t('hide_from_gallery'),
            onClick: () =>
              void platform.vfs
                .toggleNomedia({ dir: currentDir, hidden: !dirNode.hasNomedia })
                .catch((err) => handleBridgeError(err, { pathHint: currentDir })),
          },
        ]
      : []),
    ...(dirNode
      ? [
          {
            id: 'props-dir',
            label: t('properties'),
            onClick: () => setModals((m) => ({ ...m, propertiesNode: dirNode })),
          },
        ]
      : []),
    { id: 'refresh', label: t('refresh'), onClick: () => void loadDirectory() },
  ];

  const selectionMoreItems: DropdownMenuItemDef[] = [
    ...(selectedArray.length === 1
      ? [
          {
            id: 'sel-rename',
            label: t('rename'),
            onClick: () => {
              const target = displayedNodes.find((n) => n.path === selectedArray[0]);
              if (target) setRenameTarget(target);
            },
          },
          {
            id: 'sel-props',
            label: t('properties'),
            onClick: () => {
              const target = displayedNodes.find((n) => n.path === selectedArray[0]);
              if (target) setModals((m) => ({ ...m, propertiesNode: target }));
            },
          },
        ]
      : []),
    {
      id: 'sel-compress',
      label: t('compress_to_zip'),
      onClick: () => setCompressTargets(selectedArray),
    },
    {
      id: 'sel-copy-fav',
      label: t('copy_to_favorite'),
      onClick: () =>
        setModals((m) => ({
          ...m,
          favoritePicker: { items: selectedArray, initialMode: 'COPY', sourceDir: currentDir },
        })),
    },
    {
      id: 'sel-move-fav',
      label: t('move_to_favorite'),
      onClick: () =>
        setModals((m) => ({
          ...m,
          favoritePicker: { items: selectedArray, initialMode: 'MOVE', sourceDir: currentDir },
        })),
    },
  ];

  return (
    <div className="mf-pager-page" data-testid="browser-screen">
      {selectionMode ? (
        <SelectionTopBar
          selectedCount={nav.selectedPaths.size}
          onClear={clearSelection}
          onSelectAll={() => void handleSelectAll()}
          onInvert={() => void handleInvertSelection()}
        />
      ) : nav.searchActive ? (
        <header className="mf-topbar">
          <button
            type="button"
            className="mf-icon-btn"
            aria-label={t('close')}
            onClick={() => {
              setRecursiveSearch(false);
              setSearch(false, '');
            }}
          >
            <CloseIcon />
          </button>
          <input
            className="mf-input mf-flex-1"
            placeholder={t('filter_files')}
            value={nav.searchQuery}
            onChange={(e) => setSearch(true, e.target.value)}
            autoFocus
          />
          <button
            type="button"
            className={`mf-chip${recursiveSearch ? ' mf-active' : ''}`}
            onClick={() => setRecursiveSearch((v) => !v)}
          >
            {t('search_subfolders')}
          </button>
        </header>
      ) : (
        <TopAppBar
          title={displayNameOfVfsPath(currentDir)}
          onBack={navigateUp}
          backLabel={t('back')}
          actions={
            <>
              <button
                type="button"
                className="mf-icon-btn"
                aria-label={t('search')}
                onClick={() => setSearch(true, '')}
              >
                <SearchIcon />
              </button>
              {isMediaCandidate ? (
                <button
                  type="button"
                  className="mf-icon-btn"
                  aria-label={t('view_as_gallery')}
                  onClick={async () => {
                    try {
                      await platform.gallery.setFolderLensOverride({
                        dir: currentDir,
                        lens: 'GALLERY',
                      });
                      setLens('GALLERY');
                    } catch (err) {
                      handleBridgeError(err, { pathHint: currentDir });
                    }
                  }}
                >
                  <GalleryIcon />
                </button>
              ) : (
                <button
                  type="button"
                  className="mf-icon-btn"
                  aria-label={settings.viewMode === 'LIST' ? t('grid_view') : t('list_view')}
                  onClick={() =>
                    void updateSettings({ viewMode: settings.viewMode === 'LIST' ? 'GRID' : 'LIST' })
                  }
                >
                  {settings.viewMode === 'LIST' ? <GridIcon /> : <ListIcon />}
                </button>
              )}
              <button
                type="button"
                className="mf-icon-btn"
                aria-label={t('sort')}
                onClick={() => setSortSheetOpen(true)}
              >
                <SortIcon />
              </button>
              <OverflowMenu items={overflowMenuItems} label={t('more')} />
            </>
          }
        />
      )}

      <BreadcrumbBar
        currentDir={currentDir}
        rootBase={nav.rootVolumeBase}
        rootLabel={nav.rootVolumeName}
        onNavigate={(p) => navigateToDir(p)}
        onCopyPath={(p) => {
          void platform.system.copyToClipboard({ text: p, label: 'Path' });
          showSnackbar(t('copied'));
        }}
      />

      {isReadOnly && (
        <div className="mf-banner" style={{ margin: '8px 12px 0' }}>
          <span>{t('read_only_folder')}</span>
        </div>
      )}

      {nav.searchActive && recursiveSearch && (
        <div className="mf-flex-between" style={{ padding: '6px 14px' }}>
          <span className="mf-text-muted">
            {searching ? `${t('search')}…` : t('matches_count', searchHits.length)}
          </span>
        </div>
      )}

      <div
        className="mf-scroll-flush"
        onScroll={(e) => {
          const el = e.currentTarget;
          if (hasMore && !loadingMore && el.scrollTop + el.clientHeight >= el.scrollHeight - 240) {
            void loadMorePage();
          }
        }}
      >
        {loadError ? (
          <div className="mf-empty" data-testid="browser-load-error">
            <WarningIcon size={40} />
            <h3 className="mf-empty-title">{t('load_failed')}</h3>
            <span className="mf-text-error">{loadError.message}</span>
            <div className="mf-flex-row">
              <button
                type="button"
                className="mf-btn mf-btn-primary"
                data-testid="browser-retry-btn"
                onClick={() => void loadDirectory()}
              >
                {t('retry')}
              </button>
              {loadError.authServerId && (
                <button
                  type="button"
                  className="mf-btn mf-btn-tonal"
                  data-testid="browser-reauth-btn"
                  onClick={() => openServerReauth(loadError.authServerId, currentDir)}
                >
                  {t('reauthenticate')}
                </button>
              )}
              {loadError.pcsRequest && (
                <button
                  type="button"
                  className="mf-btn mf-btn-tonal"
                  data-testid="browser-pcs-btn"
                  onClick={() => openICloudPcsDialog(loadError.pcsRequest!)}
                >
                  {t('icloud_approve_pcs')}
                </button>
              )}
            </div>
          </div>
        ) : loading && displayedNodes.length === 0 ? (
          <div className="mf-empty">{t('refresh')}…</div>
        ) : displayedNodes.length === 0 ? (
          <div className="mf-empty">
            <FolderIcon size={40} />
            <h3 className="mf-empty-title">
              {nav.searchActive ? t('no_matching_items') : t('nothing_here_yet')}
            </h3>
            <span>{nav.searchActive ? t('try_another_query') : t('tap_plus_to_create')}</span>
          </div>
        ) : (
          <div className={settings.viewMode === 'GRID' ? 'mf-file-grid' : undefined}>
            {displayedNodes.map((node, idx) => (
              <FileListItem
                key={node.path}
                node={node}
                viewMode={settings.viewMode}
                selected={nav.selectedPaths.has(node.path)}
                isCut={nav.clipboard?.mode === 'MOVE' && nav.clipboard.items.includes(node.path)}
                isFavorite={favPathSet.has(node.path)}
                showThumbnails={settings.showThumbnails}
                selectionMode={selectionMode}
                menuItems={buildRowMenu(node)}
                onClick={() =>
                  void openNode(node, mediaSiblings).catch((err) =>
                    handleBridgeError(err, { pathHint: node.path }),
                  )
                }
                onToggleSelect={(shift) => void handleToggleItemSelect(idx, node.path, shift)}
              />
            ))}
          </div>
        )}

        {hasMore && !recursiveSearch && !loadError && (
          <div className="mf-card-padded mf-flex-row">
            <button
              type="button"
              className="mf-btn mf-btn-tonal mf-flex-1"
              disabled={loadingMore}
              onClick={() => void loadMorePage()}
            >
              {t('load_more')} ({t('showing_count_of', items.length, totalCount)})
            </button>
          </div>
        )}
      </div>

      {!selectionMode && !isReadOnly && !loadError && (
        <div className="mf-fab-wrap">
          {fabOpen && (
            <div className="mf-fab-menu">
              <button
                type="button"
                className="mf-menu-item"
                onClick={() => {
                  setFabOpen(false);
                  setNewFolderOpen(true);
                }}
              >
                {t('new_folder')}
              </button>
              <button
                type="button"
                className="mf-menu-item"
                onClick={() => {
                  setFabOpen(false);
                  setNewFileOpen(true);
                }}
              >
                {t('new_file')}
              </button>
              {capabilities.platform === 'ios' && (
                <button
                  type="button"
                  className="mf-menu-item"
                  onClick={async () => {
                    setFabOpen(false);
                    try {
                      const res = await platform.vfs.importFilesToDir({ destDir: currentDir });
                      showSnackbar(`${t('import_files')}: ${res.importedCount}`);
                    } catch (err) {
                      handleBridgeError(err, { pathHint: currentDir });
                    }
                  }}
                >
                  {t('import_files')}
                </button>
              )}
            </div>
          )}
          <button
            type="button"
            className="mf-fab"
            aria-label={t('add')}
            data-testid="browser-fab"
            onClick={() => setFabOpen((v) => !v)}
          >
            <PlusIcon size={24} />
          </button>
        </div>
      )}

      {selectionMode ? (
        <SelectionBottomBar
          onCopy={() => putClipboard(selectedArray, 'COPY')}
          onCut={() => putClipboard(selectedArray, 'MOVE')}
          onDelete={() => setDeleteTargets(selectedArray)}
          onSend={() => setModals((m) => ({ ...m, sendToDevicePaths: selectedArray }))}
          onShare={() =>
            void platform.vfs
              .shareItems({ paths: selectedArray })
              .catch((err) => handleBridgeError(err, { pathHint: currentDir }))
          }
          moreItems={selectionMoreItems}
        />
      ) : (
        nav.clipboard && (
          <ClipboardBar
            clipboard={nav.clipboard}
            canPasteHere={!isReadOnly}
            disabledPasteReason={t('read_only_folder')}
            onPasteHere={async () => {
              try {
                await platform.vfs.transfer({
                  items: [...nav.clipboard!.items],
                  destDir: currentDir,
                  mode: nav.clipboard!.mode,
                });
                clearClipboard();
              } catch (err) {
                handleBridgeError(err, { pathHint: currentDir });
              }
            }}
            onPickFavorite={() =>
              setModals((m) => ({
                ...m,
                favoritePicker: {
                  items: nav.clipboard!.items,
                  initialMode: nav.clipboard!.mode,
                  sourceDir: currentDir,
                },
              }))
            }
            onClear={clearClipboard}
          />
        )
      )}

      <NewFolderDialog
        open={newFolderOpen}
        onClose={() => setNewFolderOpen(false)}
        onSubmit={async (name) => {
          await platform.vfs.createFolder({ dir: currentDir, name });
        }}
      />

      <NewFileDialog
        open={newFileOpen}
        onClose={() => setNewFileOpen(false)}
        onSubmit={async (name, shouldOpen) => {
          const { path } = await platform.vfs.createFile({ dir: currentDir, name });
          if (shouldOpen) openOverlay({ kind: 'TEXT_EDITOR', path });
        }}
      />

      <RenameDialog
        open={Boolean(renameTarget)}
        initialName={renameTarget?.name ?? ''}
        onClose={() => setRenameTarget(null)}
        onSubmit={async (newName) => {
          if (!renameTarget) return;
          await platform.vfs.rename({ path: renameTarget.path, newName });
        }}
      />

      <DeleteConfirmDialog
        open={Boolean(deleteTargets)}
        paths={deleteTargets ?? []}
        onClose={() => setDeleteTargets(null)}
        onConfirm={async () => {
          if (!deleteTargets) return;
          await platform.vfs.deleteItems({ items: deleteTargets });
          clearSelection();
        }}
      />

      <CompressZipDialog
        open={Boolean(compressTargets)}
        defaultArchiveName={
          compressTargets && compressTargets.length === 1
            ? `${displayNameOfVfsPath(compressTargets[0]!)}.zip`
            : `${displayNameOfVfsPath(currentDir)}.zip`
        }
        onClose={() => setCompressTargets(null)}
        onConfirm={async (archiveName, level) => {
          if (!compressTargets) return;
          try {
            await platform.vfs.compressToZip({
              items: compressTargets,
              destDir: currentDir,
              archiveName,
              level,
            });
            clearSelection();
          } catch (err) {
            handleBridgeError(err, { pathHint: currentDir });
          }
        }}
      />

      <SortAndViewSheet
        open={sortSheetOpen}
        sort={settings.sort}
        viewMode={settings.viewMode}
        showHidden={settings.showHidden}
        onClose={() => setSortSheetOpen(false)}
        onChangeSort={(sort) => void updateSettings({ sort })}
        onChangeViewMode={(viewMode) => void updateSettings({ viewMode })}
        onChangeShowHidden={(showHidden) => void updateSettings({ showHidden })}
      />

      <WorkspaceExportDialog
        node={workspaceExportNode}
        onClose={() => setWorkspaceExportNode(null)}
        onExport={async (fmt) => {
          if (!workspaceExportNode) return;
          try {
            await platform.vfs.exportRemoteDocument({
              path: workspaceExportNode.path,
              formatId: fmt.id,
              destDir: currentDir,
            });
          } catch (err) {
            handleBridgeError(err, { pathHint: workspaceExportNode.path });
          }
        }}
      />
    </div>
  );
}
