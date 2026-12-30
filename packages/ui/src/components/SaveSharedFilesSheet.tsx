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
  const { platform, settings, showSnackbar, handleBridgeError, navigateToDir, t } = useApp();
  const [destPath, setDestPath] = useState<VfsPathString>('');
  const [policy, setPolicy] = useState<ConflictPolicy>('RENAME');
  const [browsing, setBrowsing] = useState(false);
  const [subfolders, setSubfolders] = useState<VfsNodeDto[]>([]);
  const [newSubName, setNewSubName] = useState('');
  const [saving, setSaving] = useState(false);
  // P1-28: Local rename drafts prevent async bridge round trips from clobbering CJK IME composition
  const [draftNames, setDraftNames] = useState<Record<string, string>>({});

  useEffect(() => {
    if (share) {
      setDestPath(share.defaultDestinationPath);
      setPolicy('RENAME');
      setBrowsing(false);
      const nextDrafts: Record<string, string> = {};
      for (const item of share.items) {
        nextDrafts[item.id] = item.editedName;
      }
      setDraftNames(nextDrafts);
    } else {
      setDraftNames({});
    }
  }, [share?.sessionId]);

  // Keep draft map in sync when items are added/removed without clobbering in-progress edits
  useEffect(() => {
    if (!share) return;
    setDraftNames((prev) => {
      const next: Record<string, string> = {};
      for (const item of share.items) {
        next[item.id] = prev[item.id] !== undefined ? prev[item.id]! : item.editedName;
      }
      return next;
    });
  }, [share?.items]);

  useEffect(() => {
    if (!browsing || !destPath) return;
    let active = true;
    void platform.vfs
      .listDirectory({ path: destPath, includeHidden: settings.showHidden, limit: 200, offset: 0 })
      .then((res) => {
        if (active) setSubfolders(res.items.filter((n) => n.isDirectory));
      })
      .catch((err) => {
        if (active) handleBridgeError(err, { pathHint: destPath });
      });
    return () => {
      active = false;
    };
  }, [browsing, destPath, platform, settings.showHidden, handleBridgeError]);

  if (!share) return null;

  const commitDraftName = async (itemId: string, name: string) => {
    const item = share.items.find((it) => it.id === itemId);
    if (!item || item.editedName === name) return;
    try {
      await platform.vfs.updateIncomingShareFileName({
        sessionId: share.sessionId,
        itemId,
        name,
      });
    } catch (err) {
      handleBridgeError(err);
    }
  };

  const handleSave = async () => {
    setSaving(true);
    try {
      // Flush all pending local rename drafts before executing save
      for (const item of share.items) {
        const draft = draftNames[item.id];
        if (draft !== undefined && draft !== item.editedName) {
          await platform.vfs.updateIncomingShareFileName({
            sessionId: share.sessionId,
            itemId: item.id,
            name: draft,
          });
        }
      }
      const res = await platform.vfs.executeIncomingShareSave({
        sessionId: share.sessionId,
        destDir: destPath,
        conflictPolicy: policy,
      });
      showSnackbar(res.message, t('open'), () => navigateToDir(res.destPath));
    } catch (err) {
      handleBridgeError(err, { pathHint: destPath });
    } finally {
      setSaving(false);
    }
  };

  const handleCancel = () => {
    void platform.vfs
      .cancelIncomingShare({ sessionId: share.sessionId })
      .catch((err) => handleBridgeError(err));
  };

  return (
    <BottomSheet
      open
      title={t('save_to_files')}
      onClose={handleCancel}
      testId="save-shared-files-sheet"
      footer={
        <>
          <button type="button" className="mf-btn mf-btn-text" onClick={handleCancel}>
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
              data-testid={`incoming-share-name-${item.id}`}
              value={draftNames[item.id] ?? item.editedName}
              aria-label={item.name}
              onChange={(e) => {
                const val = e.target.value;
                setDraftNames((prev) => ({ ...prev, [item.id]: val }));
              }}
              onBlur={(e) => void commitDraftName(item.id, e.target.value)}
            />
            <span className="mf-text-muted mf-nowrap">{formatBytes(item.size)}</span>
            <button
              type="button"
              className="mf-icon-btn"
              aria-label={`${t('remove')} ${item.name}`}
              onClick={() =>
                void platform.vfs
                  .removeIncomingShareItem({
                    sessionId: share.sessionId,
                    itemId: item.id,
                  })
                  .catch((err) => handleBridgeError(err))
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
                try {
                  const created = await platform.vfs.createFolder({
                    dir: destPath,
                    name: newSubName.trim(),
                  });
                  setDestPath(created.path);
                  setNewSubName('');
                } catch (err) {
                  handleBridgeError(err, { pathHint: destPath });
                }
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
