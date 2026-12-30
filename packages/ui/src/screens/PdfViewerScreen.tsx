import { useCallback, useEffect, useRef, useState } from 'react';
import {
  displayNameOfVfsPath,
  resolvePdfPageSrc,
  type PdfOpenResultDto,
  type PdfSearchMatchDto,
  type VfsPathString,
} from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import {
  OpenExternalIcon,
  SearchIcon,
  ZoomInIcon,
  ZoomOutIcon,
} from '../components/Icons.js';
import { ModalDialog, TopAppBar } from '../components/Primitives.js';

const PAGE_PRELOAD_RADIUS = 2;

export function PdfViewerScreen({
  path,
  onClose,
}: {
  path: VfsPathString;
  onClose: () => void;
}) {
  const { platform, capabilities, handleBridgeError, t } = useApp();
  const [pdf, setPdf] = useState<PdfOpenResultDto | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [currentPage, setCurrentPage] = useState(0);
  const [continuous, setContinuous] = useState(true);
  const [zoom, setZoom] = useState(1);
  const [baseWidth, setBaseWidth] = useState(340);
  const [visiblePages, setVisiblePages] = useState<Set<number>>(() => new Set([0, 1, 2]));
  const [jumpOpen, setJumpOpen] = useState(false);
  const [jumpInput, setJumpInput] = useState('1');
  const [searchOpen, setSearchOpen] = useState(false);
  const [searchQuery, setSearchQuery] = useState('');
  const [matches, setMatches] = useState<PdfSearchMatchDto[]>([]);
  const [activeMatchIdx, setActiveMatchIdx] = useState(0);

  const canvasRef = useRef<HTMLDivElement>(null);
  const pageRefs = useRef<Map<number, HTMLDivElement>>(new Map());
  const programmaticScrollUntilRef = useRef(0);

  const ensurePagesVisibleAround = useCallback((center: number, pageCount: number) => {
    setVisiblePages((prev) => {
      const next = new Set(prev);
      const start = Math.max(0, center - PAGE_PRELOAD_RADIUS);
      const end = Math.min(pageCount - 1, center + PAGE_PRELOAD_RADIUS);
      let changed = false;
      for (let i = start; i <= end; i++) {
        if (!next.has(i)) {
          next.add(i);
          changed = true;
        }
      }
      return changed ? next : prev;
    });
  }, []);

  const navigateToPage = useCallback(
    (targetPage: number, opts?: { behavior?: ScrollBehavior; forceScroll?: boolean }) => {
      if (!pdf) return;
      const clamped = Math.max(0, Math.min(pdf.pageCount - 1, targetPage));
      setCurrentPage(clamped);
      ensurePagesVisibleAround(clamped, pdf.pageCount);
      if (continuous || opts?.forceScroll) {
        programmaticScrollUntilRef.current = Date.now() + 600;
        const doScroll = () => {
          const el = pageRefs.current.get(clamped);
          if (el && typeof el.scrollIntoView === 'function') {
            el.scrollIntoView({ behavior: opts?.behavior ?? 'smooth', block: 'start' });
          }
        };
        if (typeof requestAnimationFrame === 'function') {
          requestAnimationFrame(doScroll);
        } else {
          doScroll();
        }
      }
    },
    [pdf, continuous, ensurePagesVisibleAround],
  );

  // Measure canvas width so zoom scales 1x..4x proportionally without an artificial 540px cap
  useEffect(() => {
    const updateWidth = () => {
      const cw = canvasRef.current?.clientWidth ?? 372;
      if (cw > 64) {
        setBaseWidth(Math.max(260, Math.min(680, cw - 32)));
      }
    };
    updateWidth();
    window.addEventListener('resize', updateWidth);
    return () => window.removeEventListener('resize', updateWidth);
  }, []);

  useEffect(() => {
    let active = true;
    let openedSession: string | null = null;
    setError(null);
    void platform.vfs
      .pdfOpen({ path })
      .then((res) => {
        if (!active) {
          void platform.vfs.pdfClose({ sessionId: res.sessionId }).catch(() => {});
          return;
        }
        openedSession = res.sessionId;
        const initialPage = Math.max(0, Math.min(res.pageCount - 1, res.lastReadPage ?? 0));
        setPdf(res);
        setCurrentPage(initialPage);
        const initVis = new Set<number>();
        for (
          let i = Math.max(0, initialPage - PAGE_PRELOAD_RADIUS);
          i <= Math.min(res.pageCount - 1, initialPage + PAGE_PRELOAD_RADIUS);
          i++
        ) {
          initVis.add(i);
        }
        setVisiblePages(initVis);
        if (initialPage > 0) {
          programmaticScrollUntilRef.current = Date.now() + 800;
          setTimeout(() => {
            const el = pageRefs.current.get(initialPage);
            if (el && typeof el.scrollIntoView === 'function') {
              el.scrollIntoView({ behavior: 'auto', block: 'start' });
            }
          }, 0);
        }
      })
      .catch((err) => {
        if (active) setError(err instanceof Error ? err.message : t('pdf_protected_error'));
      });
    return () => {
      active = false;
      if (openedSession) {
        void platform.vfs.pdfClose({ sessionId: openedSession }).catch(() => {});
      }
    };
  }, [path, platform, t]);

  useEffect(() => {
    if (!pdf) return;
    void platform.vfs.pdfSaveLastPage({ path, page: currentPage }).catch(() => {});
  }, [pdf, path, currentPage, platform]);

  // P1-18: IntersectionObserver lazy page rendering + current-page scroll tracking in continuous mode
  useEffect(() => {
    if (!pdf || !continuous || typeof IntersectionObserver === 'undefined') return;
    const root = canvasRef.current;
    if (!root) return;

    const observer = new IntersectionObserver(
      (entries) => {
        const newlyVisible: number[] = [];
        let topIntersecting: { idx: number; ratio: number } | null = null;
        for (const entry of entries) {
          const rawIdx = (entry.target as HTMLElement).dataset.pageIndex;
          const idx = rawIdx !== undefined ? Number(rawIdx) : NaN;
          if (!Number.isInteger(idx)) continue;
          if (entry.isIntersecting) {
            newlyVisible.push(idx);
            if (!topIntersecting || entry.intersectionRatio > topIntersecting.ratio) {
              topIntersecting = { idx, ratio: entry.intersectionRatio };
            }
          }
        }
        if (newlyVisible.length > 0) {
          setVisiblePages((prev) => {
            const next = new Set(prev);
            let changed = false;
            for (const center of newlyVisible) {
              for (
                let i = Math.max(0, center - 1);
                i <= Math.min(pdf.pageCount - 1, center + 1);
                i++
              ) {
                if (!next.has(i)) {
                  next.add(i);
                  changed = true;
                }
              }
            }
            return changed ? next : prev;
          });
        }
        if (topIntersecting && Date.now() > programmaticScrollUntilRef.current) {
          setCurrentPage(topIntersecting.idx);
        }
      },
      { root, rootMargin: '240px 0px', threshold: [0.05, 0.5] },
    );

    for (const el of pageRefs.current.values()) {
      observer.observe(el);
    }

    return () => observer.disconnect();
  }, [pdf, continuous]);

  const runSearch = async () => {
    if (!pdf || !searchQuery.trim()) {
      setMatches([]);
      setActiveMatchIdx(0);
      return;
    }
    try {
      const res = await platform.vfs.pdfSearch({ sessionId: pdf.sessionId, query: searchQuery.trim() });
      setMatches(res.matches);
      setActiveMatchIdx(0);
      if (res.matches[0]) {
        navigateToPage(res.matches[0].pageIndex, { behavior: 'smooth', forceScroll: true });
      }
    } catch (err) {
      handleBridgeError(err, { pathHint: path });
    }
  };

  const stepMatch = (delta: number) => {
    if (matches.length === 0) return;
    const nextIdx = (activeMatchIdx + delta + matches.length) % matches.length;
    setActiveMatchIdx(nextIdx);
    const m = matches[nextIdx];
    if (m) {
      navigateToPage(m.pageIndex, { behavior: 'smooth', forceScroll: true });
    }
  };

  const renderedPages = pdf
    ? continuous
      ? pdf.pages
      : pdf.pages.filter((p) => p.index === currentPage)
    : [];

  const pageWidthPx = Math.round(baseWidth * zoom);

  return (
    <div className="mf-overlay-screen" data-testid="pdf-viewer-screen">
      <TopAppBar
        title={displayNameOfVfsPath(path)}
        onBack={onClose}
        backLabel={t('back')}
        actions={
          <>
            {capabilities.hasPdfTextSearch && (
              <button
                type="button"
                className="mf-icon-btn"
                aria-label={t('search')}
                data-testid="pdf-search-toggle-btn"
                onClick={() => setSearchOpen((v) => !v)}
              >
                <SearchIcon />
              </button>
            )}
            <button
              type="button"
              className="mf-icon-btn"
              aria-label={t('zoom_out')}
              data-testid="pdf-zoom-out-btn"
              onClick={() => setZoom((z) => Math.max(1, Number((z - 0.5).toFixed(1))))}
            >
              <ZoomOutIcon />
            </button>
            <button
              type="button"
              className="mf-icon-btn"
              aria-label={t('zoom_in')}
              data-testid="pdf-zoom-in-btn"
              onClick={() => setZoom((z) => Math.min(4, Number((z + 0.5).toFixed(1))))}
            >
              <ZoomInIcon />
            </button>
            {capabilities.hasNativePdfQuickLook && (
              <button
                type="button"
                className="mf-btn mf-btn-tonal mf-btn-sm"
                data-testid="pdf-native-view-btn"
                onClick={() =>
                  void platform.vfs
                    .presentNativePdfViewer({ path })
                    .catch((err) => handleBridgeError(err, { pathHint: path }))
                }
              >
                {t('native_view')}
              </button>
            )}
            <button
              type="button"
              className="mf-icon-btn"
              aria-label={t('open_with')}
              onClick={() =>
                void platform.vfs
                  .openExternally({ path, chooser: true })
                  .catch((err) => handleBridgeError(err, { pathHint: path }))
              }
            >
              <OpenExternalIcon />
            </button>
          </>
        }
      />

      {searchOpen && capabilities.hasPdfTextSearch && (
        <div className="mf-flex-row" style={{ padding: '8px 12px', background: 'var(--mf-surface-container)' }}>
          <input
            className="mf-input mf-flex-1"
            data-testid="pdf-search-input"
            placeholder={t('search_pdf')}
            value={searchQuery}
            onChange={(e) => setSearchQuery(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === 'Enter') void runSearch();
            }}
          />
          <button
            type="button"
            className="mf-btn mf-btn-primary mf-btn-sm"
            data-testid="pdf-search-submit-btn"
            onClick={() => void runSearch()}
          >
            {t('search')}
          </button>
          {matches.length > 0 && (
            <>
              <span className="mf-text-muted mf-nowrap">
                {activeMatchIdx + 1}/{matches.length}
              </span>
              <button
                type="button"
                className="mf-btn mf-btn-tonal mf-btn-sm"
                data-testid="pdf-search-prev-btn"
                onClick={() => stepMatch(-1)}
              >
                {t('prev')}
              </button>
              <button
                type="button"
                className="mf-btn mf-btn-tonal mf-btn-sm"
                data-testid="pdf-search-next-btn"
                onClick={() => stepMatch(1)}
              >
                {t('next')}
              </button>
            </>
          )}
        </div>
      )}

      {pdf && (
        <div className="mf-flex-between" style={{ padding: '6px 14px', background: 'var(--mf-surface-container)' }}>
          <button
            type="button"
            className="mf-btn mf-btn-text mf-btn-sm"
            data-testid="pdf-page-indicator-btn"
            onClick={() => {
              setJumpInput(String(currentPage + 1));
              setJumpOpen(true);
            }}
          >
            {t('page_of', currentPage + 1, pdf.pageCount)}
          </button>
          <div className="mf-flex-row">
            <span className="mf-text-muted mf-mono">{Math.round(zoom * 100)}%</span>
            <button
              type="button"
              className="mf-chip"
              onClick={() => setContinuous((v) => !v)}
            >
              {continuous ? t('continuous_mode') : t('single_page_mode')}
            </button>
            {!continuous && (
              <>
                <button
                  type="button"
                  className="mf-btn mf-btn-tonal mf-btn-sm"
                  disabled={currentPage <= 0}
                  onClick={() => navigateToPage(currentPage - 1)}
                >
                  {t('prev')}
                </button>
                <button
                  type="button"
                  className="mf-btn mf-btn-tonal mf-btn-sm"
                  disabled={currentPage >= pdf.pageCount - 1}
                  onClick={() => navigateToPage(currentPage + 1)}
                >
                  {t('next')}
                </button>
              </>
            )}
          </div>
        </div>
      )}

      {error ? (
        <div className="mf-empty">
          <p>{error}</p>
          <button
            type="button"
            className="mf-btn mf-btn-primary"
            onClick={() =>
              void platform.vfs
                .openExternally({ path, chooser: true })
                .catch((err) => handleBridgeError(err, { pathHint: path }))
            }
          >
            {t('open_with')}
          </button>
        </div>
      ) : (
        <div
          ref={canvasRef}
          className="mf-pdf-canvas"
          data-testid="pdf-canvas"
          style={{ alignItems: zoom > 1 ? 'flex-start' : 'center' }}
        >
          {renderedPages.map((pg) => {
            const pageMatches = matches.filter((m) => m.pageIndex === pg.index);
            const aspectRatio = pg.widthPt > 0 ? pg.heightPt / pg.widthPt : 792 / 612;
            const heightPx = Math.max(120, Math.round(pageWidthPx * aspectRatio));
            const shouldMountImg =
              !continuous ||
              visiblePages.has(pg.index) ||
              Math.abs(pg.index - currentPage) <= PAGE_PRELOAD_RADIUS;

            return (
              <div
                key={pg.index}
                ref={(el) => {
                  if (el) pageRefs.current.set(pg.index, el);
                  else pageRefs.current.delete(pg.index);
                }}
                data-page-index={pg.index}
                data-testid={`pdf-page-box-${pg.index}`}
                className="mf-pdf-page-box"
                style={{
                  width: `${pageWidthPx}px`,
                  minHeight: `${heightPx}px`,
                  flexShrink: 0,
                  margin: zoom > 1 ? '0 auto' : undefined,
                }}
                onClick={() => setCurrentPage(pg.index)}
              >
                {shouldMountImg ? (
                  <img
                    data-testid={`pdf-page-img-${pg.index}`}
                    src={resolvePdfPageSrc(platform, pdf!.sessionId, pg.index, {
                      width: Math.min(2400, Math.max(1200, Math.round(pageWidthPx * 2))),
                    })}
                    alt={`Page ${pg.index + 1}`}
                    style={{ width: '100%', height: `${heightPx}px`, display: 'block' }}
                  />
                ) : (
                  <div className="mf-pdf-placeholder" style={{ height: `${heightPx}px` }}>
                    {pg.index + 1}
                  </div>
                )}
                {pageMatches.flatMap((m, mi) =>
                  m.rects.map((r, ri) => (
                    <div
                      key={`${mi}-${ri}`}
                      data-testid={`pdf-highlight-${pg.index}-${mi}-${ri}`}
                      className="mf-pdf-highlight"
                      style={{
                        left: `${(r.x / pg.widthPt) * 100}%`,
                        top: `${(r.y / pg.heightPt) * 100}%`,
                        width: `${(r.w / pg.widthPt) * 100}%`,
                        height: `${(r.h / pg.heightPt) * 100}%`,
                      }}
                    />
                  )),
                )}
              </div>
            );
          })}
        </div>
      )}

      {/* Thumbnail strip */}
      {pdf && pdf.pageCount > 1 && (
        <div className="mf-chip-scroll" style={{ background: 'var(--mf-surface-container)', padding: '6px 12px' }}>
          {pdf.pages.map((pg) => (
            <button
              key={pg.index}
              type="button"
              data-testid={`pdf-thumb-chip-${pg.index}`}
              className={`mf-chip${currentPage === pg.index ? ' mf-active' : ''}`}
              onClick={() => navigateToPage(pg.index, { behavior: 'smooth', forceScroll: true })}
            >
              {pg.index + 1}
            </button>
          ))}
        </div>
      )}

      <ModalDialog
        open={jumpOpen}
        title={t('jump_to_page')}
        onClose={() => setJumpOpen(false)}
        testId="pdf-jump-dialog"
        footer={
          <>
            <button type="button" className="mf-btn mf-btn-text" onClick={() => setJumpOpen(false)}>
              {t('cancel')}
            </button>
            <button
              type="button"
              className="mf-btn mf-btn-primary"
              data-testid="pdf-jump-go-btn"
              onClick={() => {
                const n = Number(jumpInput);
                if (pdf && Number.isInteger(n) && n >= 1 && n <= pdf.pageCount) {
                  setJumpOpen(false);
                  navigateToPage(n - 1, { behavior: 'smooth', forceScroll: true });
                }
              }}
            >
              {t('go')}
            </button>
          </>
        }
      >
        <input
          className="mf-input"
          data-testid="pdf-jump-input"
          inputMode="numeric"
          value={jumpInput}
          onChange={(e) => setJumpInput(e.target.value)}
        />
      </ModalDialog>
    </div>
  );
}
