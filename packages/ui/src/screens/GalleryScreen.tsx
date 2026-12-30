import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  GALLERY_SNAPSHOT_DEFAULT_LIMIT,
  resolveThumbSrc,
  type GalleryAlbumDto,
  type GalleryFilterKind,
  type GalleryItemDto,
  type GalleryScopeDto,
  type GallerySnapshotHeaderDto,
  type PhotoAuthStatus,
  type TimelineSectionDto,
  type VfsPathString,
} from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import { DeleteConfirmDialog } from '../components/FileDialogs.js';
import {
  GalleryGroupSheet,
  MediaExportOptionsSheet,
  RenamePlaceDialog,
} from '../components/GallerySheets.js';
import {
  FolderIcon,
  GalleryIcon,
  ListIcon,
  TuneIcon,
  VisibilityOffIcon,
} from '../components/Icons.js';
import { MediaGrid } from '../components/MediaGrid.js';
import { OverflowMenu, TopAppBar, type DropdownMenuItemDef } from '../components/Primitives.js';
import { SelectionBottomBar, SelectionTopBar } from '../components/SelectionBars.js';

export function GalleryScreen({
  scope,
  title,
  canSwitchToFiles,
  onSwitchToFiles,
  onBack,
}: {
  scope: GalleryScopeDto;
  title: string;
  canSwitchToFiles: boolean;
  onSwitchToFiles?: (alwaysFiles: boolean) => void | Promise<void>;
  onBack: () => void;
}) {
  const {
    platform,
    capabilities,
    settings,
    hasMediaLocation,
    requestMediaLocation,
    nav,
    setModals,
    updateSettings,
    navigateToDir,
    openOverlay,
    toggleSelect,
    setSelection,
    clearSelection,
    putClipboard,
    handleBridgeError,
    registerBackHandler,
    t,
  } = useApp();

  const [filter, setFilter] = useState<GalleryFilterKind>('ALL');
  const [photoAuth, setPhotoAuth] = useState<PhotoAuthStatus>('authorized');
  const [header, setHeader] = useState<GallerySnapshotHeaderDto | null>(null);
  const [itemsByIndex, setItemsByIndex] = useState<Map<number, GalleryItemDto>>(new Map());
  const [loading, setLoading] = useState(true);
  const [groupSheetOpen, setGroupSheetOpen] = useState(false);
  const [exportSheetOpen, setExportSheetOpen] = useState(false);
  const [renamingPlace, setRenamingPlace] = useState<{ clusterId: string; title: string } | null>(null);
  const [deleteConfirmOpen, setDeleteConfirmOpen] = useState(false);
  const [activeAlbum, setActiveAlbum] = useState<GalleryAlbumDto | null>(null);

  const prevSnapRef = useRef<string | null>(null);

  // Reset album drill-in when leaving ALBUM group mode
  useEffect(() => {
    if (settings.galleryGroupBy !== 'ALBUM') {
      setActiveAlbum(null);
    }
  }, [settings.galleryGroupBy]);

  // Back button exits album drill-in before leaving Gallery
  useEffect(() => {
    if (!activeAlbum) return;
    return registerBackHandler(() => {
      setActiveAlbum(null);
      return true;
    });
  }, [activeAlbum, registerBackHandler]);

  const effectiveScope = useMemo<GalleryScopeDto>(
    () =>
      settings.galleryGroupBy === 'ALBUM' && activeAlbum
        ? { kind: 'ALBUM', albumId: activeAlbum.id }
        : scope,
    [settings.galleryGroupBy, activeAlbum, scope],
  );

  const loadScope = useCallback(async () => {
    setLoading(true);
    try {
      if (capabilities.hasPhotoKitLibrary && effectiveScope.kind === 'LIBRARY') {
        const auth = await platform.gallery.getPhotoAuthStatus();
        setPhotoAuth(auth.status);
        if (auth.status === 'notDetermined' || auth.status === 'denied' || auth.status === 'restricted') {
          setHeader(null);
          setItemsByIndex(new Map());
          return;
        }
      }

      const reqId = `gal-${Date.now()}`;
      const res = await platform.gallery.openGalleryScope({
        requestId: reqId,
        scope: effectiveScope,
        filter,
        groupBy: activeAlbum ? 'DAY' : settings.galleryGroupBy,
        videoSort: settings.galleryVideoSort,
        includeHidden: settings.showHidden,
        initialLimit: GALLERY_SNAPSHOT_DEFAULT_LIMIT,
      });

      if (prevSnapRef.current && prevSnapRef.current !== res.snapshotId) {
        void platform.gallery.closeGalleryScope({ snapshotId: prevSnapRef.current }).catch(() => {});
      }
      prevSnapRef.current = res.snapshotId;
      setHeader(res);
      const map = new Map<number, GalleryItemDto>();
      res.initialItems.forEach((item, idx) => map.set(idx, item));
      setItemsByIndex(map);
    } catch (err) {
      handleBridgeError(err);
    } finally {
      setLoading(false);
    }
  }, [
    capabilities.hasPhotoKitLibrary,
    effectiveScope,
    activeAlbum,
    filter,
    settings.galleryGroupBy,
    settings.galleryVideoSort,
    settings.showHidden,
    platform,
    handleBridgeError,
  ]);

  useEffect(() => {
    void loadScope();
  }, [loadScope]);

  useEffect(() => {
    const h = platform.gallery.addListener('gallerySnapshotUpdated', (updated) => {
      if (prevSnapRef.current && updated.snapshotId === prevSnapRef.current) {
        setHeader(updated);
        const map = new Map<number, GalleryItemDto>();
        updated.initialItems.forEach((item, idx) => map.set(idx, item));
        setItemsByIndex(map);
      }
    });
    return () => {
      void h.then((handle) => handle.remove());
      if (prevSnapRef.current) {
        void platform.gallery.closeGalleryScope({ snapshotId: prevSnapRef.current }).catch(() => {});
      }
    };
  }, [platform]);

  const loadMore = async () => {
    if (!header || itemsByIndex.size >= header.totalCount) return;
    try {
      const res = await platform.gallery.getGalleryItems({
        snapshotId: header.snapshotId,
        offset: itemsByIndex.size,
        limit: GALLERY_SNAPSHOT_DEFAULT_LIMIT,
      });
      setItemsByIndex((prev) => {
        const next = new Map(prev);
        res.items.forEach((item, i) => next.set(prev.size + i, item));
        return next;
      });
    } catch (err) {
      handleBridgeError(err);
    }
  };

  const selectRange = async (start: number, endInclusive: number) => {
    if (!header) return;
    try {
      const { paths } = await platform.gallery.getGallerySnapshotPaths({
        snapshotId: header.snapshotId,
        ranges: [{ start, end: endInclusive + 1 }],
      });
      const next = new Set(nav.selectedPaths);
      for (const p of paths) next.add(p);
      setSelection(next);
    } catch (err) {
      handleBridgeError(err);
    }
  };

  const toggleSectionSelect = async (section: TimelineSectionDto) => {
    if (!header) return;
    try {
      const { paths } = await platform.gallery.getGallerySnapshotPaths({
        snapshotId: header.snapshotId,
        ranges: [{ start: section.startIndex, end: section.startIndex + section.count }],
      });
      const allSelected = paths.every((p) => nav.selectedPaths.has(p));
      const next = new Set(nav.selectedPaths);
      for (const p of paths) {
        if (allSelected) next.delete(p);
        else next.add(p);
      }
      setSelection(next);
    } catch (err) {
      handleBridgeError(err);
    }
  };

  const selectionMode = nav.selectedPaths.size > 0;
  const selectedArray = [...nav.selectedPaths];

  const handleSelectAll = async () => {
    if (!header) return;
    try {
      const { paths } = await platform.gallery.getGallerySnapshotPaths({
        snapshotId: header.snapshotId,
        ranges: [{ start: 0, end: header.totalCount }],
      });
      setSelection(paths);
    } catch (err) {
      handleBridgeError(err);
    }
  };

  const handleInvert = async () => {
    if (!header) return;
    try {
      const { paths } = await platform.gallery.getGallerySnapshotPaths({
        snapshotId: header.snapshotId,
        ranges: [{ start: 0, end: header.totalCount }],
      });
      setSelection(paths.filter((p) => !nav.selectedPaths.has(p)));
    } catch (err) {
      handleBridgeError(err);
    }
  };

  const prepareForAndroidOrSend = async (
    paths: readonly VfsPathString[],
    opts: { allowPhotoKitExport: boolean },
  ) => {
    // P0-1: On iOS, native shareItems & transfer handle `ph:` directly with user export settings.
    // Only pre-export `ph:` when sending to a peer (sendPathsToPeer expects staged files).
    const nonPhotoKit = paths.filter((p) => !p.startsWith('ph:'));
    const hasPhotoKit = paths.length !== nonPhotoKit.length;
    const exportPrefsActive =
      settings.galleryRemoveLocationOnExport ||
      settings.galleryExportFormat === 'MOST_COMPATIBLE' ||
      (capabilities.hasLivePhotoVideoOption && settings.galleryIncludeLivePhotoVideo);

    if (opts.allowPhotoKitExport) {
      if (!hasPhotoKit && !exportPrefsActive) return [...paths];
      const exported = await platform.gallery.prepareMediaForExport({
        requestId: `exp-${Date.now()}`,
        paths: [...paths],
        format: settings.galleryExportFormat,
        removeLocation: settings.galleryRemoveLocationOnExport,
        includeLivePhotoVideo: settings.galleryIncludeLivePhotoVideo,
      });
      return exported.preparedPaths;
    }

    // Share path: keep iOS `ph:` paths untouched; export non-`ph:` items only when privacy/format options are active
    const needsNonPhExport =
      nonPhotoKit.length > 0 &&
      (settings.galleryRemoveLocationOnExport ||
        settings.galleryExportFormat === 'MOST_COMPATIBLE');
    if (!needsNonPhExport) {
      return [...paths];
    }
    const exported = await platform.gallery.prepareMediaForExport({
      requestId: `exp-${Date.now()}`,
      paths: nonPhotoKit,
      format: settings.galleryExportFormat,
      removeLocation: settings.galleryRemoveLocationOnExport,
      includeLivePhotoVideo: settings.galleryIncludeLivePhotoVideo,
    });
    if (!hasPhotoKit) return exported.preparedPaths;
    let idx = 0;
    return paths.map((p) => (p.startsWith('ph:') ? p : (exported.preparedPaths[idx++] ?? p)));
  };

  // P0-1 & P1-5: Copy/Cut ALWAYS puts original paths on clipboard (no export copy on Android Cut;
  // iOS native `transfer` handles `ph:` PhotoKit items directly with export + scratch cleanup).
  const handleClipboardTransfer = (mode: 'COPY' | 'MOVE') => {
    putClipboard(selectedArray, mode);
  };

  const handleShare = async () => {
    try {
      const pathsToShare = await prepareForAndroidOrSend(selectedArray, {
        allowPhotoKitExport: false,
      });
      await platform.vfs.shareItems({ paths: pathsToShare });
    } catch (err) {
      handleBridgeError(err);
    }
  };

  const handleSend = async () => {
    try {
      const pathsToSend = await prepareForAndroidOrSend(selectedArray, {
        allowPhotoKitExport: true,
      });
      setModals((m) => ({ ...m, sendToDevicePaths: pathsToSend }));
    } catch (err) {
      handleBridgeError(err);
    }
  };

  const executeDelete = async () => {
    await platform.gallery.deleteMediaItems({ paths: selectedArray });
    clearSelection();
    void loadScope();
  };

  const handleDeleteClick = () => {
    const allPhotoKit =
      capabilities.hasPhotoKitLibrary &&
      selectedArray.length > 0 &&
      selectedArray.every((p) => p.startsWith('ph:'));
    if (allPhotoKit) {
      void executeDelete().catch((err) => handleBridgeError(err));
    } else {
      setDeleteConfirmOpen(true);
    }
  };

  const groupLabel =
    settings.galleryGroupBy === 'DAY'
      ? t('gallery_group_day')
      : settings.galleryGroupBy === 'MONTH'
        ? t('gallery_group_month')
        : settings.galleryGroupBy === 'YEAR'
          ? t('gallery_group_year')
          : settings.galleryGroupBy === 'PLACE'
            ? t('gallery_group_place')
            : settings.galleryGroupBy === 'ALBUM'
              ? t('gallery_group_album')
              : t('gallery_group_folder');

  const showAlbumsGrid =
    settings.galleryGroupBy === 'ALBUM' &&
    !activeAlbum &&
    Boolean(header?.albums && header.albums.length > 0);

  const firstItem = itemsByIndex.get(0);
  const topBarMenuItems: DropdownMenuItemDef[] = [
    {
      id: 'select-items',
      label: t('select_items'),
      disabled: !firstItem || showAlbumsGrid,
      onClick: () => {
        if (firstItem) toggleSelect(firstItem.path);
      },
    },
    {
      id: 'select-all',
      label: t('select_all'),
      disabled: !header || header.totalCount === 0 || showAlbumsGrid,
      onClick: () => void handleSelectAll(),
    },
    ...(canSwitchToFiles && onSwitchToFiles
      ? [
          {
            id: 'files-once',
            label: t('view_as_files'),
            onClick: () => void onSwitchToFiles(false),
          },
          {
            id: 'always-files',
            label: t('always_open_as_files'),
            onClick: () => void onSwitchToFiles(true),
          },
        ]
      : []),
  ];

  const handleBackAction = () => {
    if (activeAlbum) {
      setActiveAlbum(null);
      return;
    }
    onBack();
  };

  return (
    <div className="mf-pager-page" data-testid="gallery-screen">
      {selectionMode ? (
        <SelectionTopBar
          selectedCount={nav.selectedPaths.size}
          onClear={clearSelection}
          onSelectAll={() => void handleSelectAll()}
          onInvert={() => void handleInvert()}
        />
      ) : (
        <TopAppBar
          title={activeAlbum ? activeAlbum.title : title}
          onBack={handleBackAction}
          backLabel={t('back')}
          actions={
            <>
              {!showAlbumsGrid && firstItem && (
                <button
                  type="button"
                  className="mf-btn mf-btn-text mf-btn-sm"
                  data-testid="gallery-select-btn"
                  onClick={() => toggleSelect(firstItem.path)}
                >
                  {t('select')}
                </button>
              )}
              {canSwitchToFiles && onSwitchToFiles && (
                <button
                  type="button"
                  className="mf-icon-btn"
                  aria-label={t('view_as_files')}
                  onClick={() => void onSwitchToFiles(false)}
                >
                  <ListIcon />
                </button>
              )}
              <OverflowMenu items={topBarMenuItems} label={t('more')} />
            </>
          }
        />
      )}

      {/* Filter & Group Bar */}
      <div className="mf-flex-between" style={{ padding: '6px 12px' }}>
        <div className="mf-chip-row">
          {(['ALL', 'PHOTOS', 'VIDEOS'] as const).map((f) => (
            <button
              key={f}
              type="button"
              className={`mf-chip${filter === f ? ' mf-active' : ''}`}
              onClick={() => setFilter(f)}
            >
              {f === 'ALL'
                ? t('gallery_filter_all')
                : f === 'PHOTOS'
                  ? t('gallery_filter_photos')
                  : t('gallery_filter_videos')}
            </button>
          ))}
        </div>
        <button
          type="button"
          className="mf-btn mf-btn-text mf-btn-sm"
          data-testid="gallery-group-btn"
          onClick={() => setGroupSheetOpen(true)}
        >
          {groupLabel}
        </button>
      </div>

      {/* iOS PhotoKit Permission States */}
      {capabilities.hasPhotoKitLibrary && effectiveScope.kind === 'LIBRARY' && photoAuth === 'limited' && (
        <div className="mf-banner" style={{ margin: '0 12px 6px' }}>
          <span className="mf-flex-1">{t('photo_access_limited_banner')}</span>
          <button
            type="button"
            className="mf-btn mf-btn-tonal mf-btn-sm"
            onClick={() =>
              void platform.gallery
                .presentLimitedLibraryPicker()
                .catch((err) => handleBridgeError(err))
            }
          >
            {t('select_more_photos')}
          </button>
        </div>
      )}

      {/* Direct Subfolders */}
      {header && header.directSubfolders.length > 0 && !showAlbumsGrid && (
        <div className="mf-chip-scroll">
          {header.directSubfolders.map((sub) => (
            <button
              key={sub.path}
              type="button"
              className="mf-chip"
              onClick={() => navigateToDir(sub.path)}
            >
              <FolderIcon size={15} />
              <span>{sub.name}</span>
            </button>
          ))}
        </div>
      )}

      {/* Android .nomedia banner */}
      {header?.hiddenByNomedia && (
        <div className="mf-banner" style={{ margin: '4px 12px' }}>
          <VisibilityOffIcon size={16} />
          <span>{t('hidden_from_gallery')}</span>
        </div>
      )}

      {/* Export options strip during selection */}
      {selectionMode && (
        <button
          type="button"
          className="mf-row"
          onClick={() => setExportSheetOpen(true)}
          data-testid="gallery-export-options-strip"
        >
          <TuneIcon size={18} />
          <span className="mf-row-subtitle">
            {settings.galleryExportFormat === 'ORIGINAL'
              ? t('format_original')
              : t('format_compatible')}{' '}
            ·{' '}
            {settings.galleryRemoveLocationOnExport ? t('location_removed') : t('location_kept')}
            {capabilities.hasLivePhotoVideoOption && settings.galleryIncludeLivePhotoVideo
              ? ' · Live Video'
              : ''}
          </span>
        </button>
      )}

      {/* Body */}
      {capabilities.hasPhotoKitLibrary &&
      effectiveScope.kind === 'LIBRARY' &&
      (photoAuth === 'notDetermined' || photoAuth === 'denied' || photoAuth === 'restricted') ? (
        <div className="mf-empty" data-testid="photokit-permission-card">
          <GalleryIcon size={44} />
          <h3 className="mf-empty-title">{t('photo_access_prompt_title')}</h3>
          <span>
            {photoAuth === 'notDetermined'
              ? t('photo_access_prompt_desc')
              : t('photo_access_denied_desc')}
          </span>
          <div className="mf-flex-row">
            {photoAuth === 'notDetermined' && (
              <button
                type="button"
                className="mf-btn mf-btn-primary"
                onClick={async () => {
                  try {
                    const res = await platform.gallery.requestPhotoAccess();
                    setPhotoAuth(res.status);
                    void loadScope();
                  } catch (err) {
                    handleBridgeError(err);
                  }
                }}
              >
                {t('grant_access')}
              </button>
            )}
            <button
              type="button"
              className="mf-btn mf-btn-tonal"
              data-testid="zero-perm-picker-btn"
              onClick={async () => {
                try {
                  const res = await platform.gallery.pickPhotosZeroPermission({});
                  if (res.pickedPaths.length > 0) {
                    setModals((m) => ({ ...m, sendToDevicePaths: res.pickedPaths }));
                  }
                } catch (err) {
                  handleBridgeError(err);
                }
              }}
            >
              {t('pick_photos_zero_perm')}
            </button>
          </div>
        </div>
      ) : loading && itemsByIndex.size === 0 ? (
        <div className="mf-empty">{t('refresh')}…</div>
      ) : showAlbumsGrid && header?.albums ? (
        <div className="mf-scroll-flush">
          <div className="mf-album-grid" data-testid="gallery-albums-grid">
            {header.albums.map((album) => (
              <button
                key={album.id}
                type="button"
                className="mf-album-card"
                data-testid={`album-card-${album.id}`}
                onClick={() => setActiveAlbum(album)}
              >
                <div className="mf-album-cover">
                  {album.coverMediaId ? (
                    <img
                      src={resolveThumbSrc(platform, album.coverMediaId, { px: 256 })}
                      alt={album.title}
                      className="mf-row-thumb"
                    />
                  ) : (
                    <GalleryIcon size={32} />
                  )}
                </div>
                <div className="mf-album-meta">
                  <strong className="mf-truncate">{album.title}</strong>
                  <span className="mf-text-muted">{t('items_count', album.count)}</span>
                </div>
              </button>
            ))}
          </div>
        </div>
      ) : !header || header.totalCount === 0 ? (
        <div className="mf-empty">
          <GalleryIcon size={44} />
          <h3 className="mf-empty-title">{t('gallery_empty_title')}</h3>
          <span>{t('gallery_empty_subtitle')}</span>
        </div>
      ) : (
        <MediaGrid
          sections={header.sections}
          itemsByIndex={itemsByIndex}
          totalCount={header.totalCount}
          density={settings.galleryGridDensity}
          selectedPaths={nav.selectedPaths}
          selectionMode={selectionMode}
          onItemClick={(_item, flatIdx) => {
            const orderedPaths: string[] = [];
            const itemKinds: Record<string, 'IMAGE' | 'VIDEO'> = {};
            const itemNames: Record<string, string> = {};
            for (let i = 0; i < itemsByIndex.size; i++) {
              const it = itemsByIndex.get(i);
              if (it) {
                orderedPaths.push(it.path);
                itemKinds[it.path] = it.kind;
                itemNames[it.path] = it.name;
              }
            }
            openOverlay({
              kind: 'MEDIA_VIEWER',
              paths: orderedPaths,
              initialIndex: Math.min(flatIdx, Math.max(0, orderedPaths.length - 1)),
              itemKinds,
              itemNames,
            });
          }}
          onToggleSelect={toggleSelect}
          onSelectRange={(a, b) => void selectRange(a, b)}
          onToggleSectionSelect={(sec) => void toggleSectionSelect(sec)}
          onRenamePlace={(clusterId, currentTitle) => setRenamingPlace({ clusterId, title: currentTitle })}
          onLoadMore={() => void loadMore()}
          hasMore={itemsByIndex.size < header.totalCount}
        />
      )}

      {header && header.nonMediaDirectCount > 0 && canSwitchToFiles && onSwitchToFiles && !showAlbumsGrid && (
        <button type="button" className="mf-row" onClick={() => void onSwitchToFiles(false)}>
          <ListIcon size={18} />
          <span className="mf-row-subtitle">{t('other_items_not_shown', header.nonMediaDirectCount)}</span>
        </button>
      )}

      {selectionMode && (
        <SelectionBottomBar
          onCopy={() => handleClipboardTransfer('COPY')}
          onCut={() => handleClipboardTransfer('MOVE')}
          onDelete={handleDeleteClick}
          onSend={() => void handleSend()}
          onShare={() => void handleShare()}
          moreItems={[]}
        />
      )}

      <DeleteConfirmDialog
        open={deleteConfirmOpen}
        paths={selectedArray}
        onClose={() => setDeleteConfirmOpen(false)}
        onConfirm={executeDelete}
      />

      <GalleryGroupSheet
        open={groupSheetOpen}
        groupBy={settings.galleryGroupBy}
        density={settings.galleryGridDensity}
        videoSort={settings.galleryVideoSort}
        showVideoSort={filter === 'VIDEOS'}
        showAlbumOption={capabilities.hasPhotoKitLibrary}
        onClose={() => setGroupSheetOpen(false)}
        onChangeGroupBy={(galleryGroupBy) => {
          if (galleryGroupBy === 'PLACE' && capabilities.platform === 'android' && !hasMediaLocation) {
            void requestMediaLocation();
          }
          void updateSettings({ galleryGroupBy });
        }}
        onChangeDensity={(galleryGridDensity) => void updateSettings({ galleryGridDensity })}
        onChangeVideoSort={(galleryVideoSort) => void updateSettings({ galleryVideoSort })}
      />

      <MediaExportOptionsSheet
        open={exportSheetOpen}
        format={settings.galleryExportFormat}
        removeLocation={settings.galleryRemoveLocationOnExport}
        includeLivePhotoVideo={settings.galleryIncludeLivePhotoVideo}
        showLivePhotoOption={capabilities.hasLivePhotoVideoOption}
        onClose={() => setExportSheetOpen(false)}
        onChangeFormat={(galleryExportFormat) => void updateSettings({ galleryExportFormat })}
        onChangeRemoveLocation={(galleryRemoveLocationOnExport) =>
          void updateSettings({ galleryRemoveLocationOnExport })
        }
        onChangeIncludeLivePhotoVideo={(galleryIncludeLivePhotoVideo) =>
          void updateSettings({ galleryIncludeLivePhotoVideo })
        }
      />

      <RenamePlaceDialog
        open={Boolean(renamingPlace)}
        initialName={renamingPlace?.title ?? ''}
        onClose={() => setRenamingPlace(null)}
        onSubmit={async (customName) => {
          if (!renamingPlace) return;
          try {
            await platform.gallery.renamePlaceCluster({
              clusterId: renamingPlace.clusterId,
              customName,
            });
            void loadScope();
          } catch (err) {
            handleBridgeError(err);
          }
        }}
      />
    </div>
  );
}
