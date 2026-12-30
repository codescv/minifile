import { useApp } from '../app/AppContext.js';
import {
  CloseIcon,
  CopyIcon,
  CutIcon,
  DeleteIcon,
  SendIcon,
  ShareIcon,
} from './Icons.js';
import { OverflowMenu, type DropdownMenuItemDef } from './Primitives.js';

export function SelectionTopBar({
  selectedCount,
  onClear,
  onSelectAll,
  onInvert,
}: {
  selectedCount: number;
  onClear: () => void;
  onSelectAll: () => void;
  onInvert: () => void;
}) {
  const { t } = useApp();
  return (
    <header className="mf-topbar mf-contextual" data-testid="selection-top-bar">
      <button type="button" className="mf-icon-btn" onClick={onClear} aria-label={t('close')}>
        <CloseIcon />
      </button>
      <h1 className="mf-topbar-title">{t('selected_count', selectedCount)}</h1>
      <div className="mf-topbar-actions">
        <button type="button" className="mf-btn mf-btn-text mf-btn-sm" onClick={onSelectAll}>
          {t('select_all')}
        </button>
        <button type="button" className="mf-btn mf-btn-text mf-btn-sm" onClick={onInvert}>
          {t('invert')}
        </button>
      </div>
    </header>
  );
}

export function SelectionBottomBar({
  onCopy,
  onCut,
  onDelete,
  onSend,
  onShare,
  moreItems,
}: {
  onCopy: () => void;
  onCut: () => void;
  onDelete: () => void;
  onSend: () => void;
  onShare: () => void;
  moreItems: readonly DropdownMenuItemDef[];
}) {
  const { t } = useApp();
  return (
    <div className="mf-selection-bar" data-testid="selection-bottom-bar">
      <button type="button" className="mf-action-col" onClick={onCopy}>
        <CopyIcon size={19} />
        <span>{t('copy')}</span>
      </button>
      <button type="button" className="mf-action-col" onClick={onCut}>
        <CutIcon size={19} />
        <span>{t('cut')}</span>
      </button>
      <button type="button" className="mf-action-col" onClick={onSend}>
        <SendIcon size={19} />
        <span>{t('send')}</span>
      </button>
      <button type="button" className="mf-action-col" onClick={onShare}>
        <ShareIcon size={19} />
        <span>{t('share')}</span>
      </button>
      <button type="button" className="mf-action-col mf-danger" onClick={onDelete}>
        <DeleteIcon size={19} />
        <span>{t('delete')}</span>
      </button>
      {moreItems.length > 0 && <OverflowMenu items={moreItems} label={t('more')} />}
    </div>
  );
}
