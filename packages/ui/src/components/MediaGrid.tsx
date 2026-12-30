import { useEffect, useRef, useState } from 'react';
import {
  formatDuration,
  resolveThumbSrc,
  type GalleryGridDensity,
  type GalleryItemDto,
  type TimelineSectionDto,
  type VfsPathString,
} from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import { CheckIcon, EditIcon } from './Icons.js';

const LONG_PRESS_MS = 450;
const LONG_PRESS_MOVE_TOLERANCE_PX = 8;

export function MediaGrid({
  sections,
  itemsByIndex,
  totalCount,
  density,
  selectedPaths,
  selectionMode,
  onItemClick,
  onToggleSelect,
  onSelectRange,
  onToggleSectionSelect,
  onRenamePlace,
  onLoadMore,
  hasMore,
}: {
  sections: readonly TimelineSectionDto[];
  itemsByIndex: ReadonlyMap<number, GalleryItemDto>;
  totalCount: number;
  density: GalleryGridDensity;
  selectedPaths: ReadonlySet<VfsPathString>;
  selectionMode: boolean;
  onItemClick: (item: GalleryItemDto, flatIndex: number) => void;
  onToggleSelect: (path: VfsPathString) => void;
  onSelectRange: (startIndex: number, endIndexInclusive: number) => void;
  onToggleSectionSelect: (section: TimelineSectionDto) => void;
  onRenamePlace?: (clusterId: string, currentTitle: string) => void;
  onLoadMore?: () => void;
  hasMore: boolean;
}) {
  const { platform, t } = useApp();
  const [scrubberLabel, setScrubberLabel] = useState<string | null>(null);
  const dragStartRef = useRef<number | null>(null);
  const scrubTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);

  // P0-5 & P2-B: Pointer long-press timer for iOS WebKit + double-fire guard against trailing contextmenu
  const lpTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const lpOriginRef = useRef<{ x: number; y: number } | null>(null);
  const suppressNextClickRef = useRef(false);
  const lpFiredAtRef = useRef<number>(0);

  const clearLongPress = () => {
    if (lpTimerRef.current) {
      clearTimeout(lpTimerRef.current);
      lpTimerRef.current = null;
    }
    lpOriginRef.current = null;
  };

  useEffect(() => {
    return () => {
      clearLongPress();
      if (scrubTimerRef.current) clearTimeout(scrubTimerRef.current);
    };
  }, []);

  const densityClass =
    density === 'LARGE'
      ? 'mf-density-large'
      : density === 'SMALL'
        ? 'mf-density-small'
        : 'mf-density-medium';

  const handleScroll = (e: React.UIEvent<HTMLDivElement>) => {
    clearLongPress();
    const el = e.currentTarget;
    if (sections.length > 0) {
      const ratio = el.scrollHeight > el.clientHeight ? el.scrollTop / (el.scrollHeight - el.clientHeight) : 0;
      const idx = Math.min(sections.length - 1, Math.max(0, Math.floor(ratio * sections.length)));
      const sec = sections[idx];
      if (sec) {
        setScrubberLabel(sec.title);
        if (scrubTimerRef.current) clearTimeout(scrubTimerRef.current);
        scrubTimerRef.current = setTimeout(() => setScrubberLabel(null), 900);
      }
    }
    if (hasMore && onLoadMore && el.scrollTop + el.clientHeight >= el.scrollHeight - 240) {
      onLoadMore();
    }
  };

  return (
    <div
      className="mf-scroll-flush"
      onScroll={handleScroll}
      onPointerUp={() => {
        clearLongPress();
        dragStartRef.current = null;
      }}
      onPointerCancel={() => {
        clearLongPress();
        dragStartRef.current = null;
      }}
      data-testid="media-grid"
    >
      {sections.map((section) => {
        const indices: number[] = [];
        for (let i = 0; i < section.count; i++) {
          const globalIdx = section.startIndex + i;
          if (itemsByIndex.has(globalIdx)) {
            indices.push(globalIdx);
          }
        }
        return (
          <section key={section.id} className="mf-flex-col">
            <div className="mf-section-header" style={{ padding: '10px 14px 2px' }}>
              <div className="mf-flex-row">
                {selectionMode && (
                  <button
                    type="button"
                    className="mf-icon-btn"
                    aria-label={`${t('select')} ${section.title}`}
                    onClick={() => onToggleSectionSelect(section)}
                  >
                    <CheckIcon size={16} />
                  </button>
                )}
                <strong>{section.title}</strong>
                {section.subtitle && <span className="mf-text-muted">{section.subtitle}</span>}
              </div>
              {section.placeClusterId && onRenamePlace && (
                <button
                  type="button"
                  className="mf-icon-btn"
                  aria-label={t('rename_place')}
                  onClick={() => onRenamePlace(section.placeClusterId!, section.title)}
                >
                  <EditIcon size={16} />
                </button>
              )}
            </div>

            <div className={`mf-media-grid ${densityClass}`}>
              {indices.map((globalIdx) => {
                const item = itemsByIndex.get(globalIdx)!;
                const isSelected = selectedPaths.has(item.path);
                return (
                  <button
                    key={item.path}
                    type="button"
                    className={`mf-media-cell${isSelected ? ' mf-selected' : ''}`}
                    aria-label={item.name}
                    onPointerDown={(e) => {
                      if (e.button !== 0 && e.pointerType === 'mouse') return;
                      clearLongPress();
                      suppressNextClickRef.current = false;
                      lpOriginRef.current = { x: e.clientX, y: e.clientY };
                      lpTimerRef.current = setTimeout(() => {
                        lpTimerRef.current = null;
                        suppressNextClickRef.current = true;
                        lpFiredAtRef.current = Date.now();
                        dragStartRef.current = globalIdx;
                        onToggleSelect(item.path);
                      }, LONG_PRESS_MS);
                    }}
                    onPointerMove={(e) => {
                      const orig = lpOriginRef.current;
                      if (orig && lpTimerRef.current) {
                        if (
                          Math.hypot(e.clientX - orig.x, e.clientY - orig.y) >
                          LONG_PRESS_MOVE_TOLERANCE_PX
                        ) {
                          clearLongPress();
                        }
                      }
                    }}
                    onPointerUp={() => clearLongPress()}
                    onPointerCancel={() => clearLongPress()}
                    onClick={(e) => {
                      if (suppressNextClickRef.current) {
                        suppressNextClickRef.current = false;
                        e.preventDefault();
                        return;
                      }
                      if (selectionMode || e.shiftKey) {
                        onToggleSelect(item.path);
                      } else {
                        onItemClick(item, globalIdx);
                      }
                    }}
                    onContextMenu={(e) => {
                      e.preventDefault();
                      clearLongPress();
                      // P2-B: Prevent trailing contextmenu after long-press timer from deselecting item
                      if (Date.now() - lpFiredAtRef.current < 800) {
                        return;
                      }
                      dragStartRef.current = globalIdx;
                      onToggleSelect(item.path);
                    }}
                    onPointerEnter={() => {
                      if (dragStartRef.current !== null) {
                        const a = Math.min(dragStartRef.current, globalIdx);
                        const b = Math.max(dragStartRef.current, globalIdx);
                        onSelectRange(a, b);
                      }
                    }}
                  >
                    <img
                      src={resolveThumbSrc(platform, item.mediaId, { px: 256, v: item.modifiedMs })}
                      alt={item.name}
                      className="mf-row-thumb"
                      loading="lazy"
                    />
                    {selectionMode && (
                      <span className={`mf-media-check${isSelected ? ' mf-checked' : ''}`}>
                        {isSelected && <CheckIcon size={13} />}
                      </span>
                    )}
                    {item.kind === 'VIDEO' && (
                      <span className="mf-media-badge">{formatDuration(item.durationMs)}</span>
                    )}
                    {item.kind === 'IMAGE' && item.flags.livePhoto && (
                      <span className="mf-media-badge">LIVE</span>
                    )}
                  </button>
                );
              })}
            </div>
          </section>
        );
      })}

      {hasMore && onLoadMore && (
        <div className="mf-card-padded mf-flex-row">
          <button type="button" className="mf-btn mf-btn-tonal mf-flex-1" onClick={onLoadMore}>
            {t('load_more')} ({itemsByIndex.size} / {totalCount})
          </button>
        </div>
      )}

      {scrubberLabel && (
        <div className="mf-scrubber-pill" aria-hidden="true">
          {scrubberLabel}
        </div>
      )}
    </div>
  );
}
