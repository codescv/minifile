import { useEffect, useState } from 'react';
import {
  formatBytes,
  type ConflictPolicy,
  type IncomingShareStateDto,
  type VfsNodeDto,
  type VfsPathString,
} from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import { CloseIcon, FolderIcon, WarningIcon } from './Icons.js';
import { BottomSheet } from './Primitives.js';

export function SaveSharedFilesSheet({ share }: { share: IncomingShareStateDto | null }) {
  const { platform, settings, showSnackbar, navigateToDir, t } = useApp();
  const [destPath, setDestPath] = useState<VfsPathString>('');
  const [policy, setPolicy] = useState<ConflictPolicy>('RENAME');
  const [browsing, setBrowsing] = useState(false);
  const [subfolders, setSubfolders] = useState<VfsNodeDto[]>([]);
  const [newSubName, setNewSubName] = useState('');
  const [saving, setSaving] = useState(false);

  useEffect(() => {
    if (share) {
      setDestPath(share.defaultDestinationPath);
      setPolicy('RENAME');
      setBrowsing(false);
    }
  }, [share?.sessionId]);

  useEffect(() => {
    if (!browsing || !destPath) return;
    let active = true;
    void platform.vfs
      .listDirectory({ path: destPath, includeHidden: settings.showHidden, limit: 200, offset: 0 })
      .then((res) => {
        if (active) setSubfolders(res.items.filter((n) => n.isDirectory));
      })
      .catch(() => {});
    return () => {
      active = false;
    };
  }, [browsing, destPath, platform, settings.showHidden]);

  if (!share) return null;

  const handleSave = async () => {
    setSaving(true);
    try {
      const res = await platform.vfs.executeIncomingShareSave({
        sessionId: share.sessionId,
        destDir: destPath,
        conflictPolicy: policy,
      });
      showSnackbar(res.message, t('open'), () => navigateToDir(res.destPath));
    } finally {
      setSaving(false);
    }
  };

  return (
    <BottomSheet
      open
      title={t('save_to_files')}
      onClose={() => void platform.vfs.cancelIncomingShare({ sessionId: share.sessionId })}
      testId="save-shared-files-sheet"
      footer={
        <>
          <button
            type="button"
            className="mf-btn mf-btn-text"
            onClick={() => void platform.vfs.cancelIncomingShare({ sessionId: share.sessionId })}
          >
            {t('cancel')}
          </button>
          <button
            type="button"
            className="mf-btn mf-btn-primary"
            disabled={saving || share.items.length === 0}
            onClick={() => void handleSave()}
          >
            {t('save')} ({share.items.length})
          </button>
        </>
      }
    >
      {share.skippedUnsafeCount > 0 && (
        <div className="mf-banner mf-banner-warn">
          <WarningIcon size={18} />
          <span>{t('unsafe_items_skipped', share.skippedUnsafeCount)}</span>
        </div>
      )}

      <div className="mf-flex-col">
        {share.items.map((item) => (
          <div key={item.id} className="mf-flex-row">
            <input
              className="mf-input mf-flex-1"
              value={item.editedName}
              aria-label={item.name}
              onChange={(e) =>
                void platform.vfs.updateIncomingShareFileName({
                  sessionId: share.sessionId,
                  itemId: item.id,
                  name: e.target.value,
                })
              }
            />
            <span className="mf-text-muted mf-nowrap">{formatBytes(item.size)}</span>
            <button
              type="button"
              className="mf-icon-btn"
              aria-label={`${t('remove')} ${item.name}`}
              onClick={() =>
                void platform.vfs.removeIncomingShareItem({
                  sessionId: share.sessionId,
                  itemId: item.id,
                })
              }
            >
              <CloseIcon size={16} />
            </button>
          </div>
        ))}
      </div>

      <span className="mf-field-label">{t('choose_destination')}</span>
      <div className="mf-chip-row">
        {share.quickDestinations.map((qd) => (
          <button
            key={qd.id}
            type="button"
            className={`mf-chip${destPath === qd.path ? ' mf-active' : ''}`}
            onClick={() => {
              setDestPath(qd.path);
              setBrowsing(false);
            }}
          >
            {qd.label}
          </button>
        ))}
        <button type="button" className="mf-chip" onClick={() => setBrowsing((v) => !v)}>
          {t('choose_another_folder')}
        </button>
      </div>

      {browsing && (
        <div className="mf-card mf-card-padded mf-flex-col">
          <div className="mf-mono mf-text-muted mf-truncate">{destPath}</div>
          <div className="mf-flex-row">
            <input
              className="mf-input mf-flex-1"
              placeholder={t('create_subfolder')}
              value={newSubName}
              onChange={(e) => setNewSubName(e.target.value)}
            />
            <button
              type="button"
              className="mf-btn mf-btn-tonal mf-btn-sm"
              onClick={async () => {
                if (!newSubName.trim()) return;
                const created = await platform.vfs.createFolder({
                  dir: destPath,
                  name: newSubName.trim(),
                });
                setDestPath(created.path);
                setNewSubName('');
              }}
            >
              {t('create')}
            </button>
          </div>
          {subfolders.map((sub) => (
            <button key={sub.path} type="button" className="mf-row" onClick={() => setDestPath(sub.path)}>
              <FolderIcon size={18} />
              <span>{sub.name}</span>
            </button>
          ))}
        </div>
      )}

      <span className="mf-field-label">{t('conflict_policy_prompt')}</span>
      <div className="mf-segmented">
        {(['RENAME', 'OVERWRITE', 'SKIP'] as const).map((p) => (
          <button
            key={p}
            type="button"
            className={`mf-segmented-btn${policy === p ? ' mf-active' : ''}`}
            onClick={() => setPolicy(p)}
          >
            {p === 'RENAME' ? t('rename') : p === 'OVERWRITE' ? t('overwrite') : t('skip')}
          </button>
        ))}
      </div>
    </BottomSheet>
  );
}
