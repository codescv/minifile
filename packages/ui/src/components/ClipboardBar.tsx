import { useState } from 'react';
import { displayNameOfVfsPath } from '@minifile/platform';
import type { ClipboardState } from '../app/navigation-store.js';
import { useApp } from '../app/AppContext.js';
import { CloseIcon, CopyIcon, CutIcon } from './Icons.js';
import { ModalDialog } from './Primitives.js';

export function ClipboardBar({
  clipboard,
  canPasteHere,
  disabledPasteReason,
  onPasteHere,
  onPickFavorite,
  onClear,
}: {
  clipboard: ClipboardState;
  canPasteHere: boolean;
  disabledPasteReason?: string;
  onPasteHere: () => void;
  onPickFavorite: () => void;
  onClear: () => void;
}) {
  const { t } = useApp();
  const [inspectOpen, setInspectOpen] = useState(false);

  const label =
    clipboard.mode === 'COPY'
      ? t('clipboard_copy_count', clipboard.items.length)
      : t('clipboard_move_count', clipboard.items.length);

  return (
    <>
      <div className="mf-clipboard-bar" data-testid="clipboard-bar">
        <button
          type="button"
          className="mf-btn mf-btn-text mf-btn-sm mf-flex-1"
          onClick={() => setInspectOpen(true)}
        >
          {clipboard.mode === 'COPY' ? <CopyIcon size={16} /> : <CutIcon size={16} />}
          <span className="mf-truncate">{label}</span>
        </button>
        <button type="button" className="mf-btn mf-btn-tonal mf-btn-sm" onClick={onPickFavorite}>
          {t('to_favorite')}
        </button>
        <button
          type="button"
          className="mf-btn mf-btn-primary mf-btn-sm"
          disabled={!canPasteHere}
          title={canPasteHere ? t('paste_here') : disabledPasteReason}
          onClick={onPasteHere}
        >
          {t('paste_here')}
        </button>
        <button type="button" className="mf-icon-btn" aria-label={t('clear')} onClick={onClear}>
          <CloseIcon size={18} />
        </button>
      </div>

      <ModalDialog
        open={inspectOpen}
        title={label}
        onClose={() => setInspectOpen(false)}
        footer={
          <button type="button" className="mf-btn mf-btn-text" onClick={() => setInspectOpen(false)}>
            {t('close')}
          </button>
        }
      >
        <div className="mf-flex-col">
          {clipboard.items.map((p) => (
            <div key={p} className="mf-row-subtitle mf-mono mf-truncate">
              {displayNameOfVfsPath(p)}
            </div>
          ))}
        </div>
      </ModalDialog>
    </>
  );
}
