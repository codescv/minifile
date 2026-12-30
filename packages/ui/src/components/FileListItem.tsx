import {
  formatBytes,
  formatShortDate,
  resolveThumbSrc,
  type VfsNodeDto,
} from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import {
  CheckIcon,
  FileTypeIcon,
  LockIcon,
  StarIcon,
  VisibilityOffIcon,
} from './Icons.js';
import { OverflowMenu, type DropdownMenuItemDef } from './Primitives.js';

export function FileListItem({
  node,
  viewMode,
  selected,
  isCut,
  isFavorite,
  showThumbnails,
  selectionMode,
  menuItems,
  onClick,
  onToggleSelect,
}: {
  node: VfsNodeDto;
  viewMode: 'LIST' | 'GRID';
  selected: boolean;
  isCut: boolean;
  isFavorite: boolean;
  showThumbnails: boolean;
  selectionMode: boolean;
  menuItems: readonly DropdownMenuItemDef[];
  onClick: () => void;
  onToggleSelect: (shiftKey: boolean) => void;
}) {
  const { platform, t } = useApp();
  const thumbUrl =
    showThumbnails && node.thumbToken
      ? resolveThumbSrc(platform, node.thumbToken, { px: 128, v: node.lastModifiedMs })
      : null;

  const metaLine = node.isDirectory
    ? `${node.childCount >= 0 ? t('items_count', node.childCount) : '—'} · ${formatShortDate(node.lastModifiedMs)}`
    : `${formatBytes(node.size)} · ${formatShortDate(node.lastModifiedMs)}`;

  if (viewMode === 'GRID') {
    return (
      <div
        className={`mf-grid-tile${selected ? ' mf-selected' : ''}${isCut ? ' mf-cut' : ''}`}
        role="button"
        tabIndex={0}
        onClick={(e) => {
          if (selectionMode || e.shiftKey) onToggleSelect(e.shiftKey);
          else onClick();
        }}
        onContextMenu={(e) => {
          e.preventDefault();
          onToggleSelect(e.shiftKey);
        }}
        onKeyDown={(e) => {
          if (e.key === 'Enter' || e.key === ' ') {
            e.preventDefault();
            if (selectionMode) onToggleSelect(e.shiftKey);
            else onClick();
          }
        }}
      >
        <div className="mf-grid-thumb">
          {thumbUrl ? (
            <img src={thumbUrl} alt={node.name} className="mf-row-thumb" loading="lazy" />
          ) : (
            <FileTypeIcon node={node} size={30} />
          )}
        </div>
        <div className="mf-grid-name">{node.name}</div>
        <div className="mf-row-subtitle">{node.isDirectory ? t('folder') : formatBytes(node.size)}</div>
      </div>
    );
  }

  return (
    <div
      className={`mf-row${selected ? ' mf-selected' : ''}${isCut ? ' mf-cut' : ''}${node.isHidden ? ' mf-hidden-entry' : ''}`}
      data-testid={`file-row-${node.name}`}
      role="button"
      tabIndex={0}
      onClick={(e) => {
        if (selectionMode || e.shiftKey) onToggleSelect(e.shiftKey);
        else onClick();
      }}
      onContextMenu={(e) => {
        e.preventDefault();
        onToggleSelect(e.shiftKey);
      }}
      onKeyDown={(e) => {
        if (e.key === 'Enter' || e.key === ' ') {
          e.preventDefault();
          if (selectionMode) onToggleSelect(e.shiftKey);
          else onClick();
        }
      }}
    >
      <button
        type="button"
        className={`mf-row-leading${node.isDirectory ? ' mf-folder' : ''}`}
        aria-label={selected ? 'Deselect' : `Select ${node.name}`}
        onClick={(e) => {
          e.stopPropagation();
          onToggleSelect(e.shiftKey);
        }}
      >
        {selected ? (
          <CheckIcon size={20} />
        ) : thumbUrl ? (
          <img src={thumbUrl} alt="" className="mf-row-thumb" loading="lazy" />
        ) : (
          <FileTypeIcon node={node} size={22} />
        )}
      </button>

      <div className="mf-row-body">
        <span className="mf-row-title">{node.name}</span>
        <span className="mf-row-subtitle">{metaLine}</span>
      </div>

      <div className="mf-row-trailing">
        {node.hasNomedia && (
          <span title={t('hidden_from_gallery')} aria-label={t('hidden_from_gallery')}>
            <VisibilityOffIcon size={16} />
          </span>
        )}
        {isFavorite && (
          <span title={t('favorite')} aria-label={t('favorite')}>
            <StarIcon size={15} />
          </span>
        )}
        {!node.canWrite && (
          <span title={t('read_only')} aria-label={t('read_only')}>
            <LockIcon size={15} />
          </span>
        )}
        {!selectionMode && menuItems.length > 0 && (
          <OverflowMenu items={menuItems} label={`${t('more')} ${node.name}`} />
        )}
      </div>
    </div>
  );
}
