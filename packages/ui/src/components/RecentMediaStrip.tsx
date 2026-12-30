import { formatDuration, resolveThumbSrc, type GalleryItemDto } from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import { GalleryIcon } from './Icons.js';

export function RecentMediaStrip({
  items,
  onOpenItem,
  onSeeAll,
}: {
  items: readonly GalleryItemDto[];
  onOpenItem: (item: GalleryItemDto, index: number) => void;
  onSeeAll: () => void;
}) {
  const { platform, t } = useApp();
  if (items.length === 0) return null;

  return (
    <section className="mf-flex-col" data-testid="recent-media-strip">
      <div className="mf-section-header">
        <h2 className="mf-section-label">{t('photos_and_videos')}</h2>
        <button type="button" className="mf-btn mf-btn-text mf-btn-sm" onClick={onSeeAll}>
          {t('see_all')}
        </button>
      </div>
      <div className="mf-card mf-card-padded">
        <div className="mf-recent-strip">
          {items.map((item, idx) => (
            <button
              key={item.path}
              type="button"
              className="mf-recent-tile"
              aria-label={item.name}
              onClick={() => onOpenItem(item, idx)}
            >
              <img
                src={resolveThumbSrc(platform, item.mediaId, { px: 192, v: item.modifiedMs })}
                alt={item.name}
                className="mf-row-thumb"
                loading="lazy"
              />
              {item.kind === 'VIDEO' && (
                <span className="mf-media-badge">{formatDuration(item.durationMs)}</span>
              )}
            </button>
          ))}
          <button
            type="button"
            className="mf-recent-tile mf-flex-col"
            aria-label={t('see_all')}
            onClick={onSeeAll}
          >
            <div className="mf-row-leading">
              <GalleryIcon size={22} />
            </div>
          </button>
        </div>
      </div>
    </section>
  );
}
