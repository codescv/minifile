import { useEffect, useState } from 'react';
import { displayNameOfVfsPath, type VfsPathString } from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import { VisibilityOffIcon } from './Icons.js';
import { ModalDialog } from './Primitives.js';

export function NomediaOverviewDialog({ open, onClose }: { open: boolean; onClose: () => void }) {
  const { platform, primaryBasePath, t } = useApp();
  const [scanning, setScanning] = useState(false);
  const [folders, setFolders] = useState<VfsPathString[]>([]);

  useEffect(() => {
    if (!open) return;
    let active = true;
    const reqId = `nomedia-${Date.now()}`;
    setScanning(true);
    void platform.vfs
      .scanNomedia({ rootPath: primaryBasePath, requestId: reqId })
      .then((res) => {
        if (active) setFolders(res.folders);
      })
      .finally(() => {
        if (active) setScanning(false);
      });
    return () => {
      active = false;
      void platform.vfs.cancelRequest({ requestId: reqId }).catch(() => {});
    };
  }, [open, platform, primaryBasePath]);

  return (
    <ModalDialog
      open={open}
      title={t('nomedia_overview')}
      onClose={onClose}
      testId="nomedia-overview-dialog"
      footer={
        <button type="button" className="mf-btn mf-btn-text" onClick={onClose}>
          {t('close')}
        </button>
      }
    >
      {scanning ? (
        <div className="mf-text-muted">{t('scan')}…</div>
      ) : folders.length === 0 ? (
        <div className="mf-text-muted">{t('no_nomedia_found')}</div>
      ) : (
        <div className="mf-flex-col">
          {folders.map((dir) => (
            <div key={dir} className="mf-row">
              <span className="mf-row-leading">
                <VisibilityOffIcon size={18} />
              </span>
              <div className="mf-row-body">
                <span className="mf-row-title">{displayNameOfVfsPath(dir)}</span>
                <span className="mf-row-subtitle mf-mono">{dir}</span>
              </div>
              <button
                type="button"
                className="mf-btn mf-btn-outlined mf-btn-sm"
                onClick={async () => {
                  await platform.vfs.toggleNomedia({ dir, hidden: false });
                  setFolders((curr) => curr.filter((p) => p !== dir));
                }}
              >
                {t('unhide')}
              </button>
            </div>
          ))}
        </div>
      )}
    </ModalDialog>
  );
}
