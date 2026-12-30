import { useEffect, useMemo, useState } from 'react';
import {
  displayNameOfVfsPath,
  validateTransferTarget,
  type VfsNodeDto,
  type VfsPathString,
} from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import { FolderIcon, GalleryIcon, StarIcon } from './Icons.js';
import { BottomSheet } from './Primitives.js';

export function FavoritePickerSheet({
  request,
  onClose,
}: {
  request: {
    items: readonly VfsPathString[];
    initialMode: 'COPY' | 'MOVE';
    sourceDir?: VfsPathString | null;
  } | null;
  onClose: () => void;
}) {
  const {
    platform,
    capabilities,
    settings,
    favorites,
    volumes,
    refreshFavorites,
    clearClipboard,
    showSnackbar,
    handleBridgeError,
    t,
  } = useApp();

  const [mode, setMode] = useState<'COPY' | 'MOVE'>('COPY');
  const [browsingDir, setBrowsingDir] = useState<VfsPathString | null>(null);
  const [subfolders, setSubfolders] = useState<VfsNodeDto[]>([]);

  useEffect(() => {
    if (request) {
      setMode(request.initialMode);
      setBrowsingDir(null);
      setSubfolders([]);
    }
  }, [request]);

  useEffect(() => {
    if (!browsingDir) return;
    let active = true;
    void platform.vfs
      .listDirectory({ path: browsingDir, includeHidden: settings.showHidden, limit: 200, offset: 0 })
      .then((res) => {
        if (active) setSubfolders(res.items.filter((n) => n.isDirectory));
      })
      .catch(() => {});
    return () => {
      active = false;
    };
  }, [browsingDir, platform, settings.showHidden]);

  const sortedFavs = useMemo(() => {
    const dirsOnly = favorites.filter((f) => f.isDirectory);
    if (settings.favoritePickerSortByRecency) {
      return [...dirsOnly].sort((a, b) => b.lastUsedAtMs - a.lastUsedAtMs);
    }
    return [...dirsOnly].sort((a, b) => a.order - b.order);
  }, [favorites, settings.favoritePickerSortByRecency]);

  if (!request) return null;

  const executeInto = async (destDir: VfsPathString, favId?: string) => {
    if (favId) {
      void platform.vfs.touchFavorite({ id: favId }).catch(() => {});
    }
    try {
      await platform.vfs.transfer({
        items: [...request.items],
        destDir,
        mode,
      });
      clearClipboard();
      onClose();
    } catch (err) {
      handleBridgeError(err, { pathHint: destDir });
    }
  };

  return (
    <BottomSheet
      open
      title={mode === 'COPY' ? t('copy_to_favorite') : t('move_to_favorite')}
      onClose={onClose}
      testId="favorite-picker-sheet"
    >
      <div className="mf-segmented">
        <button
          type="button"
          className={`mf-segmented-btn${mode === 'COPY' ? ' mf-active' : ''}`}
          onClick={() => setMode('COPY')}
        >
          {t('copy')}
        </button>
        <button
          type="button"
          className={`mf-segmented-btn${mode === 'MOVE' ? ' mf-active' : ''}`}
          onClick={() => setMode('MOVE')}
        >
          {t('move')}
        </button>
      </div>

      {browsingDir ? (
        <div className="mf-flex-col">
          <div className="mf-flex-between">
            <span className="mf-mono mf-text-muted mf-truncate">{browsingDir}</span>
            <button type="button" className="mf-btn mf-btn-text mf-btn-sm" onClick={() => setBrowsingDir(null)}>
              {t('favorites')}
            </button>
          </div>
          {subfolders.map((sub) => (
            <button
              key={sub.path}
              type="button"
              className="mf-row"
              onClick={() => setBrowsingDir(sub.path)}
            >
              <span className="mf-row-leading mf-folder">
                <FolderIcon size={20} />
              </span>
              <span className="mf-row-title">{sub.name}</span>
            </button>
          ))}
          <button
            type="button"
            className="mf-btn mf-btn-primary"
            onClick={() => void executeInto(browsingDir)}
          >
            {mode === 'COPY' ? t('copy_here') : t('move_here')}
          </button>
        </div>
      ) : (
        <div className="mf-flex-col">
          {sortedFavs.map((fav) => {
            const validation = validateTransferTarget({
              items: request.items,
              mode,
              target: fav.path,
              targetNode: { isDirectory: true, canWrite: true },
            });
            const reason =
              validation.allowed
                ? null
                : validation.reason === 'SAME_DIRECTORY'
                  ? t('same_folder')
                  : validation.reason === 'INSIDE_SOURCE'
                    ? t('cant_transfer_into_self')
                    : t('unavailable');

            return (
              <button
                key={fav.id}
                type="button"
                className="mf-row"
                disabled={!validation.allowed}
                onClick={() => void executeInto(fav.path, fav.id)}
              >
                <span className="mf-row-leading mf-folder">
                  <StarIcon size={18} />
                </span>
                <div className="mf-row-body">
                  <span className="mf-row-title">{fav.name}</span>
                  <span className="mf-row-subtitle">{reason ?? fav.path}</span>
                </div>
              </button>
            );
          })}

          <hr className="mf-divider" />

          {volumes
            .filter((v) => v.rootPath)
            .slice(0, 1)
            .map((vol) => (
              <button
                key={vol.id}
                type="button"
                className="mf-row"
                onClick={() => setBrowsingDir(vol.rootPath!)}
              >
                <span className="mf-row-leading">
                  <FolderIcon size={18} />
                </span>
                <span className="mf-row-title">{t('choose_another_folder')}</span>
              </button>
            ))}

          {request.sourceDir && (
            <button
              type="button"
              className="mf-row"
              onClick={async () => {
                try {
                  await platform.vfs.addFavorite({
                    name: displayNameOfVfsPath(request.sourceDir!),
                    path: request.sourceDir!,
                    isDirectory: true,
                  });
                  await refreshFavorites();
                  showSnackbar(t('add_to_favorites'));
                } catch (err) {
                  handleBridgeError(err, { pathHint: request.sourceDir ?? null });
                }
              }}
            >
              <span className="mf-row-leading">
                <StarIcon size={18} />
              </span>
              <span className="mf-row-title">{t('add_current_folder_favorites')}</span>
            </button>
          )}

          {capabilities.hasPhotoKitLibrary && (
            <button
              type="button"
              className="mf-row"
              onClick={async () => {
                try {
                  const res = await platform.gallery.saveToPhotosLibrary({
                    requestId: `photos-${Date.now()}`,
                    paths: [...request.items],
                  });
                  showSnackbar(`${t('save_to_photos')}: ${res.savedCount}`);
                  onClose();
                } catch (err) {
                  handleBridgeError(err);
                }
              }}
            >
              <span className="mf-row-leading">
                <GalleryIcon size={18} />
              </span>
              <span className="mf-row-title">{t('save_to_photos')}</span>
            </button>
          )}
        </div>
      )}
    </BottomSheet>
  );
}
