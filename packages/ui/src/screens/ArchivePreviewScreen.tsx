import { useEffect, useState } from 'react';
import {
  displayNameOfVfsPath,
  formatBytes,
  parentOfVfsPath,
  splitBaseAndExtension,
  type ListZipEntriesResultDto,
  type VfsPathString,
} from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import { ExtractZipDialog } from '../components/FileDialogs.js';
import { CheckIcon, FileIcon, FolderIcon, WarningIcon } from '../components/Icons.js';
import { ModalDialog, TopAppBar } from '../components/Primitives.js';

export function ArchivePreviewScreen({
  path,
  onClose,
}: {
  path: VfsPathString;
  onClose: () => void;
}) {
  const { platform, handleBridgeError, t } = useApp();
  const [data, setData] = useState<ListZipEntriesResultDto | null>(null);
  const [selected, setSelected] = useState<Set<string>>(new Set());
  const [extractDialogOpen, setExtractDialogOpen] = useState(false);
  const [bombConfirm, setBombConfirm] = useState<{
    subfolderName?: string;
    overwrite: boolean;
    selectedEntries?: string[];
  } | null>(null);

  useEffect(() => {
    let active = true;
    void platform.vfs
      .listZipEntries({ path })
      .then((res) => {
        if (active) setData(res);
      })
      .catch((err) => {
        if (active) handleBridgeError(err, { pathHint: path });
      });
    return () => {
      active = false;
    };
  }, [path, platform, handleBridgeError]);

  const archiveName = displayNameOfVfsPath(path);
  const defaultSubfolder = splitBaseAndExtension(archiveName).base || 'extracted';
  const destDir = parentOfVfsPath(path) ?? 'file:///';

  const runExtract = async (opts: {
    subfolderName?: string;
    overwrite: boolean;
    selectedEntries?: string[];
    overrideBombGuard?: boolean;
  }) => {
    if (data?.exceedsBombThreshold && !opts.overrideBombGuard) {
      setBombConfirm({
        ...(opts.subfolderName ? { subfolderName: opts.subfolderName } : {}),
        overwrite: opts.overwrite,
        ...(opts.selectedEntries ? { selectedEntries: opts.selectedEntries } : {}),
      });
      return;
    }
    try {
      await platform.vfs.extractZip({
        zipPath: path,
        destDir,
        ...(opts.subfolderName ? { subfolderName: opts.subfolderName } : {}),
        ...(opts.selectedEntries ? { selectedEntries: opts.selectedEntries } : {}),
        overwrite: opts.overwrite,
        ...(opts.overrideBombGuard ? { overrideBombGuard: true } : {}),
      });
    } catch (err) {
      handleBridgeError(err, { pathHint: path });
    }
  };

  return (
    <div className="mf-overlay-screen" data-testid="archive-preview-screen">
      <TopAppBar
        title={archiveName}
        onBack={onClose}
        backLabel={t('back')}
        actions={
          <button
            type="button"
            className="mf-btn mf-btn-primary mf-btn-sm"
            onClick={() => setExtractDialogOpen(true)}
          >
            {t('extract')}
          </button>
        }
      />

      <div className="mf-scroll">
        {data && data.unsafeCount > 0 && (
          <div className="mf-banner mf-banner-warn" data-testid="zip-slip-banner">
            <WarningIcon size={18} />
            <span>{t('unsafe_entries_banner', data.unsafeCount)}</span>
          </div>
        )}

        <div className="mf-flex-row">
          <button
            type="button"
            className="mf-btn mf-btn-tonal mf-btn-sm"
            onClick={() => void runExtract({ overwrite: false })}
          >
            {t('extract_here')}
          </button>
          <button
            type="button"
            className="mf-btn mf-btn-outlined mf-btn-sm"
            onClick={() => void runExtract({ subfolderName: defaultSubfolder, overwrite: false })}
          >
            {t('extract_to_new_folder')}
          </button>
          {selected.size > 0 && (
            <button
              type="button"
              className="mf-btn mf-btn-primary mf-btn-sm"
              onClick={() =>
                void runExtract({
                  subfolderName: defaultSubfolder,
                  overwrite: false,
                  selectedEntries: [...selected],
                })
              }
            >
              {t('extract_selected')} ({selected.size})
            </button>
          )}
        </div>

        <div className="mf-card">
          {(data?.entries ?? []).map((entry, idx) => {
            const isSel = selected.has(entry.name);
            return (
              <div key={entry.name}>
                {idx > 0 && <hr className="mf-divider" />}
                <div
                  className={`mf-row${isSel ? ' mf-selected' : ''}`}
                  role="button"
                  tabIndex={0}
                  onClick={() => {
                    if (!entry.isSafe) return;
                    setSelected((prev) => {
                      const next = new Set(prev);
                      if (next.has(entry.name)) next.delete(entry.name);
                      else next.add(entry.name);
                      return next;
                    });
                  }}
                  onKeyDown={(e) => {
                    if (e.key === 'Enter' || e.key === ' ') {
                      e.preventDefault();
                      if (!entry.isSafe) return;
                      setSelected((prev) => {
                        const next = new Set(prev);
                        if (next.has(entry.name)) next.delete(entry.name);
                        else next.add(entry.name);
                        return next;
                      });
                    }
                  }}
                >
                  <span className="mf-row-leading">
                    {isSel ? (
                      <CheckIcon size={18} />
                    ) : entry.isDirectory ? (
                      <FolderIcon size={18} />
                    ) : (
                      <FileIcon size={18} />
                    )}
                  </span>
                  <div className="mf-row-body">
                    <span className="mf-row-title mf-mono">{entry.name}</span>
                    <span className="mf-row-subtitle">
                      {entry.isDirectory
                        ? t('folder')
                        : `${formatBytes(entry.size)} → ${formatBytes(entry.compressedSize)}`}
                    </span>
                  </div>
                  {!entry.isSafe && (
                    <span className="mf-badge mf-text-error">BLOCKED</span>
                  )}
                </div>
              </div>
            );
          })}
        </div>
      </div>

      <ExtractZipDialog
        open={extractDialogOpen}
        defaultSubfolder={defaultSubfolder}
        onClose={() => setExtractDialogOpen(false)}
        onConfirm={(opts) => runExtract(opts)}
      />

      <ModalDialog
        open={Boolean(bombConfirm)}
        title={t('large_archive_warning')}
        onClose={() => setBombConfirm(null)}
        footer={
          <>
            <button type="button" className="mf-btn mf-btn-text" onClick={() => setBombConfirm(null)}>
              {t('cancel')}
            </button>
            <button
              type="button"
              className="mf-btn mf-btn-danger"
              onClick={async () => {
                if (!bombConfirm) return;
                const payload = bombConfirm;
                setBombConfirm(null);
                await runExtract({ ...payload, overrideBombGuard: true });
              }}
            >
              {t('extract_anyway')}
            </button>
          </>
        }
      >
        <p className="mf-text-muted">{t('large_archive_warning_desc')}</p>
      </ModalDialog>
    </div>
  );
}
