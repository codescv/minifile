import { useEffect, useRef, useState } from 'react';
import {
  extensionOf,
  formatBytes,
  formatExactSize,
  formatFullDate,
  formatIsoDate,
  type VfsNodeDto,
} from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import { CopyIcon, StarIcon, StarOutlineIcon } from './Icons.js';
import { BottomSheet, SwitchControl } from './Primitives.js';

export function PropertiesSheet({
  node,
  onClose,
}: {
  node: VfsNodeDto | null;
  onClose: () => void;
}) {
  const { platform, capabilities, favorites, refreshFavorites, showSnackbar, t } = useApp();
  const [nameDraft, setNameDraft] = useState('');
  const [folderStats, setFolderStats] = useState<{
    totalBytes: number;
    fileCount: number;
    dirCount: number;
    done: boolean;
  } | null>(null);
  const [md5, setMd5] = useState<string | null>(null);
  const [sha256, setSha256] = useState<string | null>(null);
  const [busyHash, setBusyHash] = useState<'MD5' | 'SHA-256' | null>(null);
  const [expectedHash, setExpectedHash] = useState('');
  const [hasNomedia, setHasNomedia] = useState(false);
  const reqIdRef = useRef<string | null>(null);

  useEffect(() => {
    if (!node) return;
    setNameDraft(node.name);
    setHasNomedia(node.hasNomedia);
    setMd5(null);
    setSha256(null);
    setExpectedHash('');
    setFolderStats(null);

    if (!node.isDirectory) return;
    const reqId = `stats-${Date.now()}`;
    reqIdRef.current = reqId;
    let active = true;
    const listenerPromise = platform.vfs.addListener('folderStatsProgress', (ev) => {
      if (active && ev.requestId === reqId) {
        setFolderStats({
          totalBytes: ev.totalBytes,
          fileCount: ev.fileCount,
          dirCount: ev.dirCount,
          done: ev.done,
        });
      }
    });
    void platform.vfs.computeFolderStats({ path: node.path, requestId: reqId }).catch(() => {});

    return () => {
      active = false;
      void platform.vfs.cancelRequest({ requestId: reqId }).catch(() => {});
      void listenerPromise.then((h) => h.remove()).catch(() => {});
    };
  }, [node, platform]);

  if (!node) return null;

  const isFav = favorites.some((f) => f.path === node.path);
  const isApk = !node.isDirectory && extensionOf(node.name) === 'apk' && capabilities.platform === 'android';

  const handleRename = async () => {
    const trimmed = nameDraft.trim();
    if (!trimmed || trimmed === node.name) return;
    await platform.vfs.rename({ path: node.path, newName: trimmed });
    showSnackbar(`${t('rename')}: ${trimmed}`);
  };

  const computeHash = async (alg: 'MD5' | 'SHA-256') => {
    setBusyHash(alg);
    try {
      const res = await platform.vfs.computeChecksum({
        path: node.path,
        algorithm: alg,
        requestId: `hash-${alg}-${Date.now()}`,
      });
      if (alg === 'MD5') setMd5(res.hash);
      else setSha256(res.hash);
    } finally {
      setBusyHash(null);
    }
  };

  const normalizedExpected = expectedHash.trim().toLowerCase();
  const hashMatch =
    normalizedExpected.length > 0 &&
    ((md5 && md5.toLowerCase() === normalizedExpected) ||
      (sha256 && sha256.toLowerCase() === normalizedExpected));

  return (
    <BottomSheet open title={t('properties')} onClose={onClose} testId="properties-sheet">
      <div className="mf-flex-row">
        <input
          className="mf-input mf-flex-1"
          value={nameDraft}
          disabled={!node.canWrite}
          onChange={(e) => setNameDraft(e.target.value)}
          aria-label={t('name')}
        />
        {node.canWrite && nameDraft.trim() !== node.name && (
          <button type="button" className="mf-btn mf-btn-primary mf-btn-sm" onClick={() => void handleRename()}>
            {t('rename')}
          </button>
        )}
      </div>

      <div className="mf-card mf-card-padded mf-flex-col">
        <div className="mf-flex-between">
          <span className="mf-text-muted">{t('type')}</span>
          <span>{node.mimeType}</span>
        </div>
        <div className="mf-flex-between">
          <span className="mf-text-muted">{t('size')}</span>
          <span>
            {node.isDirectory
              ? folderStats
                ? `${formatBytes(folderStats.totalBytes)} (${t('files_count', folderStats.fileCount)}, ${t('folders_count', folderStats.dirCount)})`
                : t('calculating_folder_size')
              : formatExactSize(node.size)}
          </span>
        </div>
        <div className="mf-flex-between">
          <span className="mf-text-muted">{t('last_modified')}</span>
          <span title={formatIsoDate(node.lastModifiedMs)}>{formatFullDate(node.lastModifiedMs)}</span>
        </div>
        {node.posixPermissions && (
          <div className="mf-flex-between">
            <span className="mf-text-muted">{t('permissions')}</span>
            <span className="mf-mono">{node.posixPermissions}</span>
          </div>
        )}
        {node.isSymlink && node.symlinkTarget && (
          <div className="mf-flex-col">
            <span className="mf-text-muted">Symlink target</span>
            <span className="mf-mono mf-text-muted mf-truncate">{node.symlinkTarget}</span>
          </div>
        )}
        <div className="mf-flex-between">
          <span className="mf-text-muted">{t('location')}</span>
          <button
            type="button"
            className="mf-btn mf-btn-text mf-btn-sm"
            onClick={() => {
              void platform.system.copyToClipboard({ text: node.path, label: 'Path' });
              showSnackbar(t('copied'));
            }}
          >
            <CopyIcon size={14} />
            <span>{t('copy_path')}</span>
          </button>
        </div>
        <div className="mf-mono mf-text-muted mf-truncate">{node.path}</div>
      </div>

      <div className="mf-flex-between">
        <span>{t('favorite')}</span>
        <button
          type="button"
          className="mf-btn mf-btn-tonal mf-btn-sm"
          onClick={async () => {
            const existing = favorites.find((f) => f.path === node.path);
            if (existing) {
              await platform.vfs.removeFavorite({ id: existing.id });
            } else {
              await platform.vfs.addFavorite({
                name: node.name,
                path: node.path,
                isDirectory: node.isDirectory,
              });
            }
            await refreshFavorites();
          }}
        >
          {isFav ? <StarIcon size={16} /> : <StarOutlineIcon size={16} />}
          <span>{isFav ? t('remove_from_favorites') : t('add_to_favorites')}</span>
        </button>
      </div>

      {node.isDirectory && capabilities.hasNomediaTools && (
        <div className="mf-flex-between">
          <span>{t('hide_from_gallery')}</span>
          <SwitchControl
            checked={hasNomedia}
            onChange={async (next) => {
              const res = await platform.vfs.toggleNomedia({ dir: node.path, hidden: next });
              setHasNomedia(res.hasNomedia);
            }}
            label={t('hide_from_gallery')}
          />
        </div>
      )}

      {isApk && (
        <button
          type="button"
          className="mf-btn mf-btn-primary"
          onClick={() => void platform.vfs.installApk({ path: node.path })}
        >
          {t('install_apk')}
        </button>
      )}

      {!node.isDirectory && (
        <div className="mf-card mf-card-padded mf-flex-col">
          <strong>{t('checksums')}</strong>
          <div className="mf-flex-between">
            <span className="mf-mono">MD5</span>
            {md5 ? (
              <button
                type="button"
                className="mf-btn mf-btn-text mf-btn-sm mf-mono"
                onClick={() => {
                  void platform.system.copyToClipboard({ text: md5, label: 'MD5' });
                  showSnackbar(t('copied'));
                }}
              >
                {md5.slice(0, 16)}…
              </button>
            ) : (
              <button
                type="button"
                className="mf-btn mf-btn-outlined mf-btn-sm"
                disabled={busyHash === 'MD5'}
                onClick={() => void computeHash('MD5')}
              >
                {t('compute')}
              </button>
            )}
          </div>
          <div className="mf-flex-between">
            <span className="mf-mono">SHA-256</span>
            {sha256 ? (
              <button
                type="button"
                className="mf-btn mf-btn-text mf-btn-sm mf-mono"
                onClick={() => {
                  void platform.system.copyToClipboard({ text: sha256, label: 'SHA-256' });
                  showSnackbar(t('copied'));
                }}
              >
                {sha256.slice(0, 16)}…
              </button>
            ) : (
              <button
                type="button"
                className="mf-btn mf-btn-outlined mf-btn-sm"
                disabled={busyHash === 'SHA-256'}
                onClick={() => void computeHash('SHA-256')}
              >
                {t('compute')}
              </button>
            )}
          </div>
          {(md5 || sha256) && (
            <>
              <input
                className="mf-input mf-mono"
                placeholder={t('verify_expected_hash')}
                value={expectedHash}
                onChange={(e) => setExpectedHash(e.target.value)}
              />
              {normalizedExpected.length > 0 && (
                <span className={hashMatch ? 'mf-badge mf-badge-live' : 'mf-text-error'}>
                  {hashMatch ? t('checksum_matches') : t('checksum_mismatch')}
                </span>
              )}
            </>
          )}
        </div>
      )}
    </BottomSheet>
  );
}
