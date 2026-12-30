import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  displayNameOfVfsPath,
  extensionOf,
  formatBytes,
  parentOfVfsPath,
  splitBaseAndExtension,
  type BomKind,
  type LineEndingKind,
  type VfsPathString,
} from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import {
  CloseIcon,
  RedoIcon,
  SaveIcon,
  SearchIcon,
  UndoIcon,
  WarningIcon,
} from '../components/Icons.js';
import { ModalDialog, OverflowMenu, TopAppBar } from '../components/Primitives.js';

const CHARSETS = ['UTF-8', 'UTF-16LE', 'UTF-16BE', 'ISO-8859-1', 'windows-1252', 'GBK', 'Shift_JIS'] as const;

function defaultCopyFileName(fileName: string): string {
  const { base, ext } = splitBaseAndExtension(fileName);
  return `${base} (copy)${ext}`;
}

export function TextEditorScreen({
  path,
  onClose,
}: {
  path: VfsPathString;
  onClose: () => void;
}) {
  const {
    platform,
    settings,
    updateSettings,
    registerBackInterceptor,
    showSnackbar,
    handleBridgeError,
    t,
  } = useApp();

  const [text, setText] = useState('');
  const [originalText, setOriginalText] = useState('');
  const [undoStack, setUndoStack] = useState<string[]>([]);
  const [redoStack, setRedoStack] = useState<string[]>([]);
  const [charset, setCharset] = useState('UTF-8');
  const [bom, setBom] = useState<BomKind>('NONE');
  const [eol, setEol] = useState<LineEndingKind>('LF');
  const [sizeBytes, setSizeBytes] = useState(0);
  const [canWrite, setCanWrite] = useState(true);
  const [viewerMode, setViewerMode] = useState(false);
  const [hardViewerOnly, setHardViewerOnly] = useState(false);
  const [truncated, setTruncated] = useState(false);
  const [loading, setLoading] = useState(true);
  const [loadError, setLoadError] = useState<string | null>(null);

  const [findOpen, setFindOpen] = useState(false);
  const [findQuery, setFindQuery] = useState('');
  const [replaceQuery, setReplaceQuery] = useState('');
  const [encodingOpen, setEncodingOpen] = useState(false);
  const [saveAsOpen, setSaveAsOpen] = useState(false);
  const [saveAsName, setSaveAsName] = useState(displayNameOfVfsPath(path));
  const [unsavedDialogOpen, setUnsavedDialogOpen] = useState(false);

  const loadSeqRef = useRef(0);

  const loadFile = useCallback(
    async (overrideCharset?: string) => {
      const seq = ++loadSeqRef.current;
      setLoading(true);
      setLoadError(null);
      try {
        const res = await platform.vfs.readTextFile({
          path,
          ...(overrideCharset ? { overrideCharset } : {}),
        });
        let content = res.text ?? '';
        let isLargeStream = false;
        if (res.streamUrl) {
          isLargeStream = true;
          const resp = await fetch(res.streamUrl);
          if (!resp.ok) {
            throw new Error(`HTTP ${resp.status} ${resp.statusText || 'Stream load failed'}`.trim());
          }
          content = await resp.text();
        }
        if (seq !== loadSeqRef.current) return;
        setText(content);
        setOriginalText(content);
        setUndoStack([]);
        setRedoStack([]);
        setCharset(res.charset);
        setBom(res.bom);
        setEol(res.eol);
        setSizeBytes(res.sizeBytes);
        setCanWrite(res.canWrite);
        setHardViewerOnly(res.hardViewerOnly);
        setTruncated(res.truncated);
        setViewerMode(res.hardViewerOnly || isLargeStream || !res.canWrite);
        const fileName = displayNameOfVfsPath(path);
        setSaveAsName(
          res.hardViewerOnly || res.truncated ? defaultCopyFileName(fileName) : fileName,
        );
      } catch (err) {
        if (seq !== loadSeqRef.current) return;
        const info = handleBridgeError(err, { pathHint: path, silent: true });
        setLoadError(info.message);
        setText('');
        setOriginalText('');
        setUndoStack([]);
        setRedoStack([]);
        setViewerMode(true);
      } finally {
        if (seq === loadSeqRef.current) {
          setLoading(false);
        }
      }
    },
    [path, platform, handleBridgeError],
  );

  useEffect(() => {
    void loadFile();
  }, [loadFile]);

  const dirty = loadError === null && !loading && text !== originalText;
  const actionsDisabled = loading || loadError !== null;

  const requestClose = () => {
    if (dirty) setUnsavedDialogOpen(true);
    else onClose();
  };

  useEffect(() => {
    registerBackInterceptor(() => {
      if (dirty) {
        setUnsavedDialogOpen(true);
        return true;
      }
      return false;
    });
    return () => registerBackInterceptor(null);
  }, [dirty, registerBackInterceptor]);

  const pushEdit = (nextText: string) => {
    if (actionsDisabled || viewerMode) return;
    setUndoStack((s) => [...s.slice(-99), text]);
    setRedoStack([]);
    setText(nextText);
  };

  const handleUndo = () => {
    if (actionsDisabled || viewerMode || undoStack.length === 0) return;
    const prev = undoStack[undoStack.length - 1]!;
    setUndoStack((s) => s.slice(0, -1));
    setRedoStack((s) => [...s, text]);
    setText(prev);
  };

  const handleRedo = () => {
    if (actionsDisabled || viewerMode || redoStack.length === 0) return;
    const next = redoStack[redoStack.length - 1]!;
    setRedoStack((s) => s.slice(0, -1));
    setUndoStack((s) => [...s, text]);
    setText(next);
  };

  const openSaveAsDialog = () => {
    if (actionsDisabled) return;
    const fileName = displayNameOfVfsPath(path);
    setSaveAsName(hardViewerOnly || truncated ? defaultCopyFileName(fileName) : fileName);
    setSaveAsOpen(true);
  };

  const handleSave = async (): Promise<boolean> => {
    if (actionsDisabled) return false;
    if (!canWrite || viewerMode) {
      openSaveAsDialog();
      return false;
    }
    try {
      const res = await platform.vfs.saveTextFile({ path, text, charset, eol, bom });
      setOriginalText(text);
      setSizeBytes(res.sizeBytes);
      showSnackbar(`${t('save')}: ${displayNameOfVfsPath(path)}`);
      return true;
    } catch (err) {
      handleBridgeError(err, { pathHint: path });
      return false;
    }
  };

  const handleSaveAs = async (): Promise<boolean> => {
    if (actionsDisabled) return false;
    const destDir = parentOfVfsPath(path) ?? 'file:///';
    const fileName = displayNameOfVfsPath(path);
    const chosenName =
      saveAsName.trim() || (hardViewerOnly || truncated ? defaultCopyFileName(fileName) : fileName);
    try {
      const res = await platform.vfs.saveTextFileAs({
        destDir,
        fileName: chosenName,
        text,
        charset,
        eol,
        bom,
      });
      setOriginalText(text);
      setSizeBytes(res.sizeBytes);
      setSaveAsOpen(false);
      showSnackbar(`${t('save')}: ${chosenName}`);
      return true;
    } catch (err) {
      handleBridgeError(err, { pathHint: destDir });
      return false;
    }
  };

  const matchCount = useMemo(() => {
    if (!findQuery) return 0;
    const escaped = findQuery.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    return (text.match(new RegExp(escaped, 'gi')) ?? []).length;
  }, [text, findQuery]);

  const lines = useMemo(() => text.split('\n'), [text]);
  const isJson = extensionOf(displayNameOfVfsPath(path)) === 'json';

  return (
    <div className="mf-overlay-screen" data-testid="text-editor-screen">
      <TopAppBar
        title={`${displayNameOfVfsPath(path)}${dirty ? ' *' : ''}`}
        onBack={requestClose}
        backLabel={t('back')}
        actions={
          <>
            <button
              type="button"
              className="mf-icon-btn"
              aria-label={t('find')}
              disabled={actionsDisabled}
              onClick={() => setFindOpen((v) => !v)}
            >
              <SearchIcon />
            </button>
            <button
              type="button"
              className="mf-icon-btn"
              aria-label={t('undo_action')}
              disabled={actionsDisabled || undoStack.length === 0 || viewerMode}
              onClick={handleUndo}
            >
              <UndoIcon />
            </button>
            <button
              type="button"
              className="mf-icon-btn"
              aria-label={t('redo_action')}
              disabled={actionsDisabled || redoStack.length === 0 || viewerMode}
              onClick={handleRedo}
            >
              <RedoIcon />
            </button>
            <button
              type="button"
              className="mf-icon-btn"
              aria-label={t('save')}
              data-testid="text-editor-save-btn"
              disabled={actionsDisabled}
              onClick={() => void handleSave()}
            >
              <SaveIcon />
            </button>
            <OverflowMenu
              items={[
                {
                  id: 'save-as',
                  label: t('save_as'),
                  disabled: actionsDisabled,
                  onClick: openSaveAsDialog,
                },
                {
                  id: 'wrap',
                  label: `${t('word_wrap')}: ${settings.editorWrap ? 'ON' : 'OFF'}`,
                  onClick: () => void updateSettings({ editorWrap: !settings.editorWrap }),
                },
                {
                  id: 'lines',
                  label: `${t('line_numbers')}: ${settings.editorLineNumbers ? 'ON' : 'OFF'}`,
                  onClick: () =>
                    void updateSettings({ editorLineNumbers: !settings.editorLineNumbers }),
                },
                {
                  id: 'font-inc',
                  label: t('font_size_inc'),
                  onClick: () =>
                    void updateSettings({ editorFontSp: Math.min(26, settings.editorFontSp + 2) }),
                },
                {
                  id: 'font-dec',
                  label: t('font_size_dec'),
                  onClick: () =>
                    void updateSettings({ editorFontSp: Math.max(10, settings.editorFontSp - 2) }),
                },
                {
                  id: 'encoding',
                  label: t('encoding_and_eol'),
                  disabled: loading,
                  onClick: () => setEncodingOpen(true),
                },
                ...(isJson && !viewerMode && !actionsDisabled
                  ? [
                      {
                        id: 'pretty-json',
                        label: t('pretty_print_json'),
                        onClick: () => {
                          try {
                            const formatted = JSON.stringify(JSON.parse(text), null, 2);
                            pushEdit(formatted);
                          } catch {
                            showSnackbar(t('invalid_json'));
                          }
                        },
                      },
                    ]
                  : []),
              ]}
            />
          </>
        }
      />

      {loadError === null && viewerMode && !loading && (
        <div className="mf-banner" style={{ margin: '6px 12px' }}>
          <span className="mf-flex-1">
            {sizeBytes > 2 * 1024 * 1024
              ? t('large_file_viewer_banner')
              : t('read_only_viewer_banner')}
          </span>
          {!hardViewerOnly && canWrite && (
            <button
              type="button"
              className="mf-btn mf-btn-tonal mf-btn-sm"
              data-testid="text-editor-edit-anyway-btn"
              onClick={() => setViewerMode(false)}
            >
              {t('edit_anyway')}
            </button>
          )}
        </div>
      )}

      {findOpen && !actionsDisabled && (
        <div className="mf-card-padded mf-flex-col" style={{ background: 'var(--mf-surface-container)' }}>
          <div className="mf-flex-row">
            <input
              className="mf-input mf-flex-1"
              placeholder={t('find')}
              value={findQuery}
              onChange={(e) => setFindQuery(e.target.value)}
            />
            <span className="mf-text-muted">{matchCount}</span>
            <button
              type="button"
              className="mf-icon-btn"
              aria-label={t('close')}
              onClick={() => setFindOpen(false)}
            >
              <CloseIcon size={18} />
            </button>
          </div>
          {!viewerMode && (
            <div className="mf-flex-row">
              <input
                className="mf-input mf-flex-1"
                placeholder={t('replace_with')}
                value={replaceQuery}
                onChange={(e) => setReplaceQuery(e.target.value)}
              />
              <button
                type="button"
                className="mf-btn mf-btn-tonal mf-btn-sm"
                disabled={!findQuery}
                onClick={() => {
                  const idx = text.toLowerCase().indexOf(findQuery.toLowerCase());
                  if (idx >= 0) {
                    pushEdit(text.slice(0, idx) + replaceQuery + text.slice(idx + findQuery.length));
                  }
                }}
              >
                {t('replace')}
              </button>
              <button
                type="button"
                className="mf-btn mf-btn-primary mf-btn-sm"
                disabled={!findQuery}
                onClick={() => {
                  const escaped = findQuery.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
                  pushEdit(text.replace(new RegExp(escaped, 'gi'), replaceQuery));
                }}
              >
                {t('replace_all')}
              </button>
            </div>
          )}
        </div>
      )}

      {loadError !== null ? (
        <div className="mf-empty mf-flex-1" data-testid="text-editor-load-error">
          <WarningIcon size={40} />
          <h3 className="mf-empty-title">{t('load_failed')}</h3>
          <span className="mf-text-error">{loadError}</span>
          <button
            type="button"
            className="mf-btn mf-btn-primary"
            data-testid="text-editor-retry-btn"
            onClick={() => void loadFile()}
          >
            {t('retry')}
          </button>
        </div>
      ) : (
        <div className="mf-editor-wrap">
          {settings.editorLineNumbers && (
            <div
              className="mf-editor-gutter"
              aria-hidden="true"
              style={{ fontSize: `${settings.editorFontSp}px`, lineHeight: 1.5 }}
            >
              {lines.map((_, i) => (
                <div key={i}>{i + 1}</div>
              ))}
            </div>
          )}
          <textarea
            className="mf-editor-textarea"
            aria-label={displayNameOfVfsPath(path)}
            data-testid="text-editor-textarea"
            readOnly={viewerMode || loading}
            value={loading ? '' : text}
            onChange={(e) => pushEdit(e.target.value)}
            style={{
              fontSize: `${settings.editorFontSp}px`,
              whiteSpace: settings.editorWrap ? 'pre-wrap' : 'pre',
            }}
          />
        </div>
      )}

      <div className="mf-editor-status">
        <button
          type="button"
          className="mf-btn mf-btn-text mf-btn-sm"
          disabled={loading}
          onClick={() => setEncodingOpen(true)}
        >
          {charset}
          {bom !== 'NONE' ? ` (${bom})` : ''} · {eol}
        </button>
        <span>
          {lines.length} ln · {formatBytes(sizeBytes)}
          {viewerMode ? ` · ${t('read_only')}` : ''}
        </span>
      </div>

      <ModalDialog open={encodingOpen} title={t('encoding_and_eol')} onClose={() => setEncodingOpen(false)}>
        <div className="mf-segmented">
          {(['LF', 'CRLF'] as const).map((ending) => (
            <button
              key={ending}
              type="button"
              className={`mf-segmented-btn${eol === ending ? ' mf-active' : ''}`}
              onClick={() => setEol(ending)}
            >
              {ending}
            </button>
          ))}
        </div>
        <div className="mf-chip-row">
          {CHARSETS.map((cs) => (
            <button
              key={cs}
              type="button"
              className={`mf-chip${charset === cs ? ' mf-active' : ''}`}
              onClick={() => {
                setEncodingOpen(false);
                void loadFile(cs);
              }}
            >
              {cs}
            </button>
          ))}
        </div>
      </ModalDialog>

      <ModalDialog
        open={saveAsOpen}
        title={t('save_as')}
        onClose={() => setSaveAsOpen(false)}
        testId="text-editor-save-as-dialog"
        footer={
          <>
            <button type="button" className="mf-btn mf-btn-text" onClick={() => setSaveAsOpen(false)}>
              {t('cancel')}
            </button>
            <button
              type="button"
              className="mf-btn mf-btn-primary"
              disabled={actionsDisabled}
              onClick={() => void handleSaveAs()}
            >
              {t('save')}
            </button>
          </>
        }
      >
        <input
          className="mf-input"
          data-testid="text-editor-save-as-input"
          value={saveAsName}
          onChange={(e) => setSaveAsName(e.target.value)}
        />
      </ModalDialog>

      <ModalDialog
        open={unsavedDialogOpen}
        title={t('unsaved_changes')}
        onClose={() => setUnsavedDialogOpen(false)}
        footer={
          <>
            <button type="button" className="mf-btn mf-btn-text" onClick={() => setUnsavedDialogOpen(false)}>
              {t('cancel')}
            </button>
            <button
              type="button"
              className="mf-btn mf-btn-danger"
              onClick={() => {
                setUnsavedDialogOpen(false);
                onClose();
              }}
            >
              {t('discard')}
            </button>
            <button
              type="button"
              className="mf-btn mf-btn-primary"
              onClick={async () => {
                const ok = await handleSave();
                if (ok) {
                  setUnsavedDialogOpen(false);
                  onClose();
                }
              }}
            >
              {t('save')}
            </button>
          </>
        }
      >
        <p className="mf-text-muted">{t('unsaved_changes_desc')}</p>
      </ModalDialog>
    </div>
  );
}
