import { useEffect, useState } from 'react';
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

export function PdfViewerScreen({
  path,
  onClose,
}: {
  path: VfsPathString;
  onClose: () => void;
}) {
  const { platform, capabilities, t } = useApp();
  const [pdf, setPdf] = useState<PdfOpenResultDto | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [currentPage, setCurrentPage] = useState(0);
  const [continuous, setContinuous] = useState(true);
  const [zoom, setZoom] = useState(1);
  const [jumpOpen, setJumpOpen] = useState(false);
  const [jumpInput, setJumpInput] = useState('1');
  const [searchOpen, setSearchOpen] = useState(false);
  const [searchQuery, setSearchQuery] = useState('');
  const [matches, setMatches] = useState<PdfSearchMatchDto[]>([]);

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
        setPdf(res);
        setCurrentPage(res.lastReadPage ?? 0);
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

  const runSearch = async () => {
    if (!pdf || !searchQuery.trim()) {
      setMatches([]);
      return;
    }
    const res = await platform.vfs.pdfSearch({ sessionId: pdf.sessionId, query: searchQuery.trim() });
    setMatches(res.matches);
    if (res.matches[0]) {
      setCurrentPage(res.matches[0].pageIndex);
    }
  };

  const renderedPages = pdf
    ? continuous
      ? pdf.pages
      : pdf.pages.filter((p) => p.index === currentPage)
    : [];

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
                onClick={() => setSearchOpen((v) => !v)}
              >
                <SearchIcon />
              </button>
            )}
            <button
              type="button"
              className="mf-icon-btn"
              aria-label={t('zoom_out')}
              onClick={() => setZoom((z) => Math.max(1, Number((z - 0.5).toFixed(1))))}
            >
              <ZoomOutIcon />
            </button>
            <button
              type="button"
              className="mf-icon-btn"
              aria-label={t('zoom_in')}
              onClick={() => setZoom((z) => Math.min(4, Number((z + 0.5).toFixed(1))))}
            >
              <ZoomInIcon />
            </button>
            {capabilities.hasNativePdfQuickLook && (
              <button
                type="button"
                className="mf-btn mf-btn-tonal mf-btn-sm"
                data-testid="pdf-native-view-btn"
                onClick={() => void platform.vfs.presentNativePdfViewer({ path })}
              >
                {t('native_view')}
              </button>
            )}
            <button
              type="button"
              className="mf-icon-btn"
              aria-label={t('open_with')}
              onClick={() => void platform.vfs.openExternally({ path, chooser: true })}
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
            placeholder={t('search_pdf')}
            value={searchQuery}
            onChange={(e) => setSearchQuery(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === 'Enter') void runSearch();
            }}
          />
          <button type="button" className="mf-btn mf-btn-primary mf-btn-sm" onClick={() => void runSearch()}>
            {t('search')}
          </button>
        </div>
      )}

      {pdf && (
        <div className="mf-flex-between" style={{ padding: '6px 14px', background: 'var(--mf-surface-container)' }}>
          <button
            type="button"
            className="mf-btn mf-btn-text mf-btn-sm"
            onClick={() => {
              setJumpInput(String(currentPage + 1));
              setJumpOpen(true);
            }}
          >
            {t('page_of', currentPage + 1, pdf.pageCount)}
          </button>
          <div className="mf-flex-row">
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
                  onClick={() => setCurrentPage((p) => Math.max(0, p - 1))}
                >
                  Prev
                </button>
                <button
                  type="button"
                  className="mf-btn mf-btn-tonal mf-btn-sm"
                  disabled={currentPage >= pdf.pageCount - 1}
                  onClick={() => setCurrentPage((p) => Math.min(pdf.pageCount - 1, p + 1))}
                >
                  Next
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
            onClick={() => void platform.vfs.openExternally({ path, chooser: true })}
          >
            {t('open_with')}
          </button>
        </div>
      ) : (
        <div className="mf-pdf-canvas">
          {renderedPages.map((pg) => {
            const pageMatches = matches.filter((m) => m.pageIndex === pg.index);
            const widthPx = Math.round(Math.min(540, 340 * zoom));
            return (
              <div
                key={pg.index}
                className="mf-pdf-page-box"
                style={{ width: `${widthPx}px` }}
                onClick={() => setCurrentPage(pg.index)}
              >
                <img
                  src={resolvePdfPageSrc(platform, pdf!.sessionId, pg.index, { width: 1200 })}
                  alt={`Page ${pg.index + 1}`}
                  style={{ width: '100%', display: 'block' }}
                />
                {pageMatches.flatMap((m, mi) =>
                  m.rects.map((r, ri) => (
                    <div
                      key={`${mi}-${ri}`}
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
              className={`mf-chip${currentPage === pg.index ? ' mf-active' : ''}`}
              onClick={() => setCurrentPage(pg.index)}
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
        footer={
          <>
            <button type="button" className="mf-btn mf-btn-text" onClick={() => setJumpOpen(false)}>
              {t('cancel')}
            </button>
            <button
              type="button"
              className="mf-btn mf-btn-primary"
              onClick={() => {
                const n = Number(jumpInput);
                if (pdf && Number.isInteger(n) && n >= 1 && n <= pdf.pageCount) {
                  setCurrentPage(n - 1);
                  setJumpOpen(false);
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
          inputMode="numeric"
          value={jumpInput}
          onChange={(e) => setJumpInput(e.target.value)}
        />
      </ModalDialog>
    </div>
  );
}
