import { useState } from 'react';
import type { FavoriteDto } from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import { RenameDialog } from '../components/FileDialogs.js';
import { MoveDownIcon, MoveUpIcon, StarIcon } from '../components/Icons.js';
import { OverflowMenu, TopAppBar } from '../components/Primitives.js';

export function FavoritesScreen({ onClose }: { onClose: () => void }) {
  const {
    platform,
    favorites,
    openFavoriteItem,
    refreshFavorites,
    setModals,
    showSnackbar,
    t,
  } = useApp();

  const [renaming, setRenaming] = useState<FavoriteDto | null>(null);

  const moveItem = async (idx: number, delta: -1 | 1) => {
    const nextIdx = idx + delta;
    if (nextIdx < 0 || nextIdx >= favorites.length) return;
    const ids = favorites.map((f) => f.id);
    [ids[idx], ids[nextIdx]] = [ids[nextIdx]!, ids[idx]!];
    await platform.vfs.reorderFavorites({ ids });
    await refreshFavorites();
  };

  return (
    <div className="mf-overlay-screen" data-testid="favorites-screen">
      <TopAppBar
        title={t('favorites')}
        onBack={onClose}
        backLabel={t('back')}
        actions={
          <button
            type="button"
            className="mf-btn mf-btn-text mf-btn-sm"
            onClick={async () => {
              await platform.vfs.restoreDefaultFavorites();
              await refreshFavorites();
              showSnackbar(t('restore_defaults'));
            }}
          >
            {t('restore_defaults')}
          </button>
        }
      />

      <div className="mf-scroll">
        {favorites.length === 0 ? (
          <div className="mf-empty">
            <StarIcon size={40} />
            <h3 className="mf-empty-title">{t('no_favorites_yet')}</h3>
            <span>{t('no_favorites_hint')}</span>
          </div>
        ) : (
          <div className="mf-card">
            {favorites.map((fav, idx) => (
              <div key={fav.id}>
                {idx > 0 && <hr className="mf-divider" />}
                <div
                  className="mf-row"
                  role="button"
                  tabIndex={0}
                  onClick={() => openFavoriteItem(fav)}
                  onKeyDown={(e) => {
                    if (e.key === 'Enter' || e.key === ' ') {
                      e.preventDefault();
                      openFavoriteItem(fav);
                    }
                  }}
                >
                  <span className="mf-row-leading mf-folder">
                    <StarIcon size={18} />
                  </span>
                  <div className="mf-row-body">
                    <span className="mf-row-title">{fav.name}</span>
                    <span className="mf-row-subtitle">{fav.path}</span>
                  </div>
                  <div className="mf-row-trailing">
                    <button
                      type="button"
                      className="mf-icon-btn"
                      disabled={idx === 0}
                      aria-label={t('move_up')}
                      onClick={(e) => {
                        e.stopPropagation();
                        void moveItem(idx, -1);
                      }}
                    >
                      <MoveUpIcon size={18} />
                    </button>
                    <button
                      type="button"
                      className="mf-icon-btn"
                      disabled={idx === favorites.length - 1}
                      aria-label={t('move_down')}
                      onClick={(e) => {
                        e.stopPropagation();
                        void moveItem(idx, 1);
                      }}
                    >
                      <MoveDownIcon size={18} />
                    </button>
                    <OverflowMenu
                      items={[
                        { id: 'rename', label: t('rename'), onClick: () => setRenaming(fav) },
                        {
                          id: 'props',
                          label: t('properties'),
                          onClick: async () => {
                            const { node } = await platform.vfs.stat({ path: fav.path });
                            if (node) setModals((m) => ({ ...m, propertiesNode: node }));
                          },
                        },
                        {
                          id: 'remove',
                          label: t('remove'),
                          danger: true,
                          onClick: async () => {
                            await platform.vfs.removeFavorite({ id: fav.id });
                            await refreshFavorites();
                            showSnackbar(t('remove_from_favorites'), t('undo'), async () => {
                              await platform.vfs.addFavorite({
                                name: fav.name,
                                path: fav.path,
                                isDirectory: fav.isDirectory,
                              });
                              await refreshFavorites();
                            });
                          },
                        },
                      ]}
                    />
                  </div>
                </div>
              </div>
            ))}
          </div>
        )}
      </div>

      <RenameDialog
        open={Boolean(renaming)}
        initialName={renaming?.name ?? ''}
        onClose={() => setRenaming(null)}
        onSubmit={async (newName) => {
          if (!renaming) return;
          await platform.vfs.renameFavorite({ id: renaming.id, name: newName });
          await refreshFavorites();
        }}
      />
    </div>
  );
}
