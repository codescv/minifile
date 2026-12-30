import { useState } from 'react';
import {
  formatBytes,
  joinVfsChild,
  type FavoriteDto,
  type VolumeDto,
} from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import { ClipboardBar } from '../components/ClipboardBar.js';
import { RenameDialog } from '../components/FileDialogs.js';
import {
  AudioIcon,
  CameraIcon,
  CloudIcon,
  DocIcon,
  DownloadIcon,
  FolderIcon,
  ImageIcon,
  PlusIcon,
  SdCardIcon,
  ServerIcon,
  SmartphoneIcon,
  StarIcon,
  UsbIcon,
  VideoIcon,
} from '../components/Icons.js';
import { OverflowMenu, TopAppBar } from '../components/Primitives.js';
import { RecentMediaStrip } from '../components/RecentMediaStrip.js';

function VolumeIcon({ kind }: { kind: VolumeDto['kind'] }) {
  switch (kind) {
    case 'SD_CARD':
      return <SdCardIcon size={22} />;
    case 'USB_OTG':
    case 'IOS_EXTERNAL':
      return <UsbIcon size={22} />;
    case 'MOUNTED_TREE':
      return <FolderIcon size={22} />;
    default:
      return <SmartphoneIcon size={22} />;
  }
}

export function StorageHomeScreen() {
  const {
    platform,
    capabilities,
    settings,
    volumes,
    primaryBasePath,
    favorites,
    servers,
    recentMedia,
    hasAllFilesAccess,
    nav,
    setModals,
    openVolume,
    navigateToDir,
    openFavoriteItem,
    openOverlay,
    openGalleryLibrary,
    updateSettings,
    refreshFavorites,
    refreshServers,
    refreshVolumes,
    clearClipboard,
    showSnackbar,
    handleBridgeError,
    t,
  } = useApp();

  const [renamingFav, setRenamingFav] = useState<FavoriteDto | null>(null);

  const isIos = capabilities.platform === 'ios';

  const quickAccessAndroid = [
    { id: 'dl', label: t('qa_download'), icon: <DownloadIcon size={16} />, path: joinVfsChild(primaryBasePath, 'Download') },
    { id: 'dcim', label: t('qa_dcim'), icon: <CameraIcon size={16} />, path: joinVfsChild(primaryBasePath, 'DCIM') },
    { id: 'pic', label: t('qa_pictures'), icon: <ImageIcon size={16} />, path: joinVfsChild(primaryBasePath, 'Pictures') },
    { id: 'doc', label: t('qa_documents'), icon: <DocIcon size={16} />, path: joinVfsChild(primaryBasePath, 'Documents') },
    { id: 'mov', label: t('qa_movies'), icon: <VideoIcon size={16} />, path: joinVfsChild(primaryBasePath, 'Movies') },
    { id: 'mus', label: t('qa_music'), icon: <AudioIcon size={16} />, path: joinVfsChild(primaryBasePath, 'Music') },
  ];

  const recentFavorites = favorites.slice(0, 4);

  return (
    <div className="mf-pager-page" data-testid="storage-home-screen">
      <TopAppBar title={t('app_name')} />

      <div className="mf-scroll">
        {/* Android All-Files Access Onboarding Card */}
        {capabilities.hasAllFilesAccessFlow && !hasAllFilesAccess && !settings.onboardingDone && (
          <div className="mf-card mf-card-padded mf-flex-col" data-testid="onboarding-card">
            <strong>{t('storage_access')}</strong>
            <span className="mf-text-muted">{t('grant_all_files_desc')}</span>
            <div className="mf-flex-row">
              <button
                type="button"
                className="mf-btn mf-btn-primary mf-btn-sm"
                onClick={() => void platform.system.requestAllFilesAccess()}
              >
                {t('grant_access')}
              </button>
              <button
                type="button"
                className="mf-btn mf-btn-outlined mf-btn-sm"
                onClick={async () => {
                  const res = await platform.vfs.mountFolder({});
                  if (res.mounted?.rootPath) {
                    await openVolume(res.mounted);
                  }
                }}
              >
                {t('mount_folder')}
              </button>
              <button
                type="button"
                className="mf-btn mf-btn-text mf-btn-sm"
                onClick={() => void updateSettings({ onboardingDone: true })}
              >
                {t('dismiss')}
              </button>
            </div>
          </div>
        )}

        {/* Storage Volumes & Mounts */}
        <section className="mf-flex-col">
          <div className="mf-section-header">
            <h2 className="mf-section-label">{t('storage')}</h2>
            {(capabilities.hasSafVolumeMount || capabilities.hasIosExternalFolderMount) && (
              <button
                type="button"
                className="mf-btn mf-btn-text mf-btn-sm"
                onClick={async () => {
                  const res = await platform.vfs.mountFolder({});
                  await refreshVolumes();
                  if (res.mounted?.rootPath) await openVolume(res.mounted);
                }}
              >
                <PlusIcon size={15} />
                <span>{t('mount_folder')}</span>
              </button>
            )}
          </div>
          <div className="mf-card">
            {volumes.map((vol, idx) => {
              const used = Math.max(0, vol.totalBytes - vol.freeBytes);
              const pct = vol.totalBytes > 0 ? Math.min(100, Math.round((used / vol.totalBytes) * 100)) : 0;
              return (
                <div key={vol.id}>
                  {idx > 0 && <hr className="mf-divider" />}
                  <div
                    className="mf-row"
                    role="button"
                    tabIndex={0}
                    data-testid={`volume-row-${vol.id}`}
                    onClick={() => void openVolume(vol)}
                    onKeyDown={(e) => {
                      if (e.key === 'Enter' || e.key === ' ') {
                        e.preventDefault();
                        void openVolume(vol);
                      }
                    }}
                  >
                    <span className="mf-row-leading mf-folder">
                      <VolumeIcon kind={vol.kind} />
                    </span>
                    <div className="mf-row-body">
                      <span className="mf-row-title">{vol.name}</span>
                      <span className="mf-row-subtitle">
                        {vol.totalBytes > 0
                          ? t('space_free_of', formatBytes(vol.freeBytes), formatBytes(vol.totalBytes))
                          : vol.subtitle || t('tap_to_browse')}
                      </span>
                      {vol.totalBytes > 0 && (
                        <div className="mf-progress-track">
                          <div
                            className={`mf-progress-fill${pct > 90 ? ' mf-warn' : ''}`}
                            style={{ width: `${pct}%` }}
                          />
                        </div>
                      )}
                      {vol.localUsedBytes !== undefined && vol.receivedBytes !== undefined && (
                        <span className="mf-row-subtitle">
                          {t('local_breakdown', formatBytes(vol.localUsedBytes))} ·{' '}
                          {t('received_breakdown', formatBytes(vol.receivedBytes))}
                        </span>
                      )}
                    </div>
                    <div className="mf-row-trailing">
                      {vol.needsGrant ? (
                        <button
                          type="button"
                          className="mf-btn mf-btn-tonal mf-btn-sm"
                          onClick={(e) => {
                            e.stopPropagation();
                            void openVolume(vol);
                          }}
                        >
                          {t('mount')}
                        </button>
                      ) : (vol.kind === 'MOUNTED_TREE' || vol.kind === 'IOS_EXTERNAL') && (
                        <OverflowMenu
                          items={[
                            {
                              id: 'unmount',
                              label: t('unmount'),
                              danger: true,
                              onClick: () => {
                                void platform.vfs.unmountFolder({ id: vol.id }).then(refreshVolumes);
                              },
                            },
                          ]}
                        />
                      )}
                    </div>
                  </div>
                </div>
              );
            })}
          </div>
        </section>

        {/* Recent Media Strip */}
        {settings.galleryShowRecentOnHome && (
          <RecentMediaStrip
            items={recentMedia}
            onOpenItem={(_item, idx) => {
              const itemKinds: Record<string, 'IMAGE' | 'VIDEO'> = {};
              const itemNames: Record<string, string> = {};
              for (const m of recentMedia) {
                itemKinds[m.path] = m.kind;
                itemNames[m.path] = m.name;
              }
              openOverlay({
                kind: 'MEDIA_VIEWER',
                paths: recentMedia.map((m) => m.path),
                initialIndex: idx,
                itemKinds,
                itemNames,
              });
            }}
            onSeeAll={() => openGalleryLibrary({ kind: 'LIBRARY' })}
          />
        )}

        {/* Unified Servers (FTP / Google Drive / iCloud) */}
        <section className="mf-flex-col">
          <div className="mf-section-header">
            <h2 className="mf-section-label">{t('servers')}</h2>
            <button
              type="button"
              className="mf-btn mf-btn-text mf-btn-sm"
              data-testid="add-server-btn"
              onClick={() => {
                setModals((m) => ({ ...m, serverDialog: { editing: null } }));
              }}
            >
              <PlusIcon size={15} />
              <span>{t('add_server')}</span>
            </button>
          </div>
          {servers.length === 0 ? (
            <div className="mf-card mf-card-padded mf-flex-col">
              <strong>{t('no_servers_configured')}</strong>
              <span className="mf-text-muted">{t('no_servers_hint')}</span>
            </div>
          ) : (
            <div className="mf-card">
              {servers.map((srv, idx) => (
                <div key={`${srv.kind}:${srv.id}`}>
                  {idx > 0 && <hr className="mf-divider" />}
                  <div
                    className="mf-row"
                    role="button"
                    tabIndex={0}
                    data-testid={`server-row-${srv.id}`}
                    onClick={() =>
                      navigateToDir(srv.rootPath, {
                        rootVolumeName: srv.name,
                        rootVolumeBase: srv.rootPath,
                      })
                    }
                    onKeyDown={(e) => {
                      if (e.key === 'Enter' || e.key === ' ') {
                        e.preventDefault();
                        navigateToDir(srv.rootPath, {
                          rootVolumeName: srv.name,
                          rootVolumeBase: srv.rootPath,
                        });
                      }
                    }}
                  >
                    <span className="mf-row-leading">
                      {srv.kind === 'ftp' ? <ServerIcon size={20} /> : <CloudIcon size={20} />}
                    </span>
                    <div className="mf-row-body">
                      <span className="mf-row-title">{srv.name}</span>
                      <span className="mf-row-subtitle">{srv.displayUrl}</span>
                    </div>
                    <div className="mf-row-trailing">
                      <span className="mf-badge">{srv.kind.toUpperCase()}</span>
                      <OverflowMenu
                        items={[
                          {
                            id: 'edit',
                            label: t('edit'),
                            onClick: () => {
                              setModals((m) => ({ ...m, serverDialog: { editing: srv } }));
                            },
                          },
                          ...(srv.kind !== 'ftp'
                            ? [
                                {
                                  id: 'reauth',
                                  label: t('reauthenticate'),
                                  onClick: () => {
                                    setModals((m) => ({
                                      ...m,
                                      serverDialog: { editing: srv, reauthMode: true },
                                    }));
                                  },
                                },
                              ]
                            : []),
                          {
                            id: 'remove',
                            label: t('remove_server'),
                            danger: true,
                            onClick: () => {
                              void platform.vfs
                                .removeServer({ kind: srv.kind, id: srv.id })
                                .then(refreshServers)
                                .catch((err) => handleBridgeError(err));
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
        </section>

        {/* Quick Access */}
        <section className="mf-flex-col">
          <div className="mf-section-header">
            <h2 className="mf-section-label">{t('quick_access')}</h2>
          </div>
          <div className="mf-chip-row">
            {isIos ? (
              <>
                <button
                  type="button"
                  className="mf-chip"
                  onClick={() =>
                    navigateToDir(joinVfsChild(primaryBasePath, 'Received'), {
                      rootVolumeName: t('on_my_iphone'),
                      rootVolumeBase: primaryBasePath,
                    })
                  }
                >
                  <DownloadIcon size={16} />
                  <span>{t('received')}</span>
                </button>
                <button
                  type="button"
                  className="mf-chip"
                  onClick={async () => {
                    const res = await platform.vfs.importFilesToDir({ destDir: primaryBasePath });
                    showSnackbar(`${t('import_files')}: ${res.importedCount}`);
                  }}
                >
                  <PlusIcon size={16} />
                  <span>{t('import_files')}</span>
                </button>
                <button
                  type="button"
                  className="mf-chip"
                  onClick={() => {
                    setModals((m) => ({ ...m, serverDialog: { editing: null } }));
                  }}
                >
                  <ServerIcon size={16} />
                  <span>{t('add_server')}</span>
                </button>
              </>
            ) : (
              quickAccessAndroid.map((qa) => (
                <button
                  key={qa.id}
                  type="button"
                  className="mf-chip"
                  data-testid={`quick-access-${qa.id}`}
                  onClick={() =>
                    navigateToDir(qa.path, {
                      rootVolumeName: t('internal'),
                      rootVolumeBase: primaryBasePath,
                    })
                  }
                >
                  {qa.icon}
                  <span>{qa.label}</span>
                </button>
              ))
            )}
          </div>
        </section>

        {/* Recent Favorites */}
        <section className="mf-flex-col">
          <div className="mf-section-header">
            <h2 className="mf-section-label">{t('recent_favorites')}</h2>
            <button
              type="button"
              className="mf-btn mf-btn-text mf-btn-sm"
              data-testid="see-all-favorites-btn"
              onClick={() => openOverlay({ kind: 'FAVORITES' })}
            >
              {t('see_all')}
            </button>
          </div>
          {recentFavorites.length === 0 ? (
            <div className="mf-card mf-card-padded mf-flex-col">
              <strong>{t('no_favorites_yet')}</strong>
              <span className="mf-text-muted">{t('no_favorites_hint')}</span>
            </div>
          ) : (
            <div className="mf-card">
              {recentFavorites.map((fav, idx) => (
                <div key={fav.id}>
                  {idx > 0 && <hr className="mf-divider" />}
                  <div
                    className="mf-row"
                    role="button"
                    tabIndex={0}
                    data-testid={`favorite-row-${fav.id}`}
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
                    <OverflowMenu
                      items={[
                        {
                          id: 'rename',
                          label: t('rename'),
                          onClick: () => setRenamingFav(fav),
                        },
                        {
                          id: 'up',
                          label: t('move_up'),
                          disabled: idx === 0,
                          onClick: () => {
                            const ids = favorites.map((f) => f.id);
                            const i = ids.indexOf(fav.id);
                            if (i > 0) {
                              [ids[i - 1], ids[i]] = [ids[i]!, ids[i - 1]!];
                              void platform.vfs.reorderFavorites({ ids }).then(refreshFavorites);
                            }
                          },
                        },
                        {
                          id: 'down',
                          label: t('move_down'),
                          disabled: idx === favorites.length - 1,
                          onClick: () => {
                            const ids = favorites.map((f) => f.id);
                            const i = ids.indexOf(fav.id);
                            if (i >= 0 && i < ids.length - 1) {
                              [ids[i], ids[i + 1]] = [ids[i + 1]!, ids[i]!];
                              void platform.vfs.reorderFavorites({ ids }).then(refreshFavorites);
                            }
                          },
                        },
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
              ))}
            </div>
          )}
        </section>
      </div>

      {nav.clipboard && (
        <ClipboardBar
          clipboard={nav.clipboard}
          canPasteHere={false}
          disabledPasteReason={t('open_folder_to_paste')}
          onPasteHere={() => {}}
          onPickFavorite={() =>
            setModals((m) => ({
              ...m,
              favoritePicker: {
                items: nav.clipboard!.items,
                initialMode: nav.clipboard!.mode,
                sourceDir: null,
              },
            }))
          }
          onClear={clearClipboard}
        />
      )}

      <RenameDialog
        open={Boolean(renamingFav)}
        initialName={renamingFav?.name ?? ''}
        onClose={() => setRenamingFav(null)}
        onSubmit={async (newName) => {
          if (!renamingFav) return;
          await platform.vfs.renameFavorite({ id: renamingFav.id, name: newName });
          await refreshFavorites();
        }}
      />
    </div>
  );
}
