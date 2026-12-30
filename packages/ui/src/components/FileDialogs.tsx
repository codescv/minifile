import { useEffect, useState } from 'react';
import {
  displayNameOfVfsPath,
  formatBytes,
  validateFileName,
  type ConflictResolution,
  type DirectorySortBy,
  type DirectorySortDto,
  type VfsNodeDto,
  type VfsPathString,
  type WorkspaceExportFormatDto,
  type ZipCompressionLevel,
} from '@minifile/platform';
import { useApp, type ConflictPromptState } from '../app/AppContext.js';
import { BottomSheet, ModalDialog, SwitchControl } from './Primitives.js';

export function NewFolderDialog({
  open,
  defaultName = 'New folder',
  onClose,
  onSubmit,
}: {
  open: boolean;
  defaultName?: string;
  onClose: () => void;
  onSubmit: (name: string) => Promise<void>;
}) {
  const { t } = useApp();
  const [name, setName] = useState(defaultName);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (open) {
      setName(defaultName);
      setError(null);
    }
  }, [open, defaultName]);

  const handleConfirm = async () => {
    const check = validateFileName(name.trim());
    if (!check.valid) {
      setError(`Invalid name (${check.code})`);
      return;
    }
    try {
      await onSubmit(name.trim());
      onClose();
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  };

  return (
    <ModalDialog
      open={open}
      title={t('new_folder')}
      onClose={onClose}
      testId="new-folder-dialog"
      footer={
        <>
          <button type="button" className="mf-btn mf-btn-text" onClick={onClose}>
            {t('cancel')}
          </button>
          <button type="button" className="mf-btn mf-btn-primary" onClick={() => void handleConfirm()}>
            {t('create')}
          </button>
        </>
      }
    >
      <label className="mf-field">
        <span className="mf-field-label">{t('folder_name')}</span>
        <input
          className="mf-input"
          value={name}
          onChange={(e) => {
            setName(e.target.value);
            setError(null);
          }}
          autoFocus
        />
      </label>
      {error && <div className="mf-text-error">{error}</div>}
    </ModalDialog>
  );
}

export function NewFileDialog({
  open,
  defaultName = 'untitled.txt',
  onClose,
  onSubmit,
}: {
  open: boolean;
  defaultName?: string;
  onClose: () => void;
  onSubmit: (name: string, openInEditor: boolean) => Promise<void>;
}) {
  const { t } = useApp();
  const [name, setName] = useState(defaultName);
  const [openInEditor, setOpenInEditor] = useState(true);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (open) {
      setName(defaultName);
      setOpenInEditor(true);
      setError(null);
    }
  }, [open, defaultName]);

  const handleConfirm = async () => {
    const check = validateFileName(name.trim());
    if (!check.valid) {
      setError(`Invalid name (${check.code})`);
      return;
    }
    try {
      await onSubmit(name.trim(), openInEditor);
      onClose();
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  };

  return (
    <ModalDialog
      open={open}
      title={t('new_file')}
      onClose={onClose}
      testId="new-file-dialog"
      footer={
        <>
          <button type="button" className="mf-btn mf-btn-text" onClick={onClose}>
            {t('cancel')}
          </button>
          <button type="button" className="mf-btn mf-btn-primary" onClick={() => void handleConfirm()}>
            {t('create')}
          </button>
        </>
      }
    >
      <label className="mf-field">
        <span className="mf-field-label">{t('file_name')}</span>
        <input
          className="mf-input"
          value={name}
          onChange={(e) => {
            setName(e.target.value);
            setError(null);
          }}
          autoFocus
        />
      </label>
      <div className="mf-flex-between">
        <span>{t('open_in_editor')}</span>
        <SwitchControl checked={openInEditor} onChange={setOpenInEditor} label={t('open_in_editor')} />
      </div>
      {error && <div className="mf-text-error">{error}</div>}
    </ModalDialog>
  );
}

export function RenameDialog({
  open,
  initialName,
  onClose,
  onSubmit,
}: {
  open: boolean;
  initialName: string;
  onClose: () => void;
  onSubmit: (newName: string) => Promise<void>;
}) {
  const { t } = useApp();
  const [name, setName] = useState(initialName);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (open) {
      setName(initialName);
      setError(null);
    }
  }, [open, initialName]);

  const handleConfirm = async () => {
    const check = validateFileName(name.trim());
    if (!check.valid) {
      setError(`Invalid name (${check.code})`);
      return;
    }
    try {
      await onSubmit(name.trim());
      onClose();
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  };

  return (
    <ModalDialog
      open={open}
      title={t('rename')}
      onClose={onClose}
      footer={
        <>
          <button type="button" className="mf-btn mf-btn-text" onClick={onClose}>
            {t('cancel')}
          </button>
          <button type="button" className="mf-btn mf-btn-primary" onClick={() => void handleConfirm()}>
            {t('save')}
          </button>
        </>
      }
    >
      <label className="mf-field">
        <span className="mf-field-label">{t('name')}</span>
        <input className="mf-input" value={name} onChange={(e) => setName(e.target.value)} autoFocus />
      </label>
      {error && <div className="mf-text-error">{error}</div>}
    </ModalDialog>
  );
}

export function DeleteConfirmDialog({
  open,
  paths,
  onClose,
  onConfirm,
}: {
  open: boolean;
  paths: readonly VfsPathString[];
  onClose: () => void;
  onConfirm: () => Promise<void>;
}) {
  const { handleBridgeError, t } = useApp();
  const [busy, setBusy] = useState(false);
  const isCloud = paths.some((p) => p.startsWith('gdrive://') || p.startsWith('icloud://'));
  const preview = paths.slice(0, 5);
  const extra = Math.max(0, paths.length - preview.length);

  return (
    <ModalDialog
      open={open}
      title={t('delete_confirm_title', paths.length)}
      onClose={onClose}
      testId="delete-confirm-dialog"
      footer={
        <>
          <button type="button" className="mf-btn mf-btn-text" disabled={busy} onClick={onClose}>
            {t('cancel')}
          </button>
          <button
            type="button"
            className="mf-btn mf-btn-danger"
            disabled={busy}
            data-testid="delete-confirm-btn"
            onClick={async () => {
              setBusy(true);
              try {
                await onConfirm();
                onClose();
              } catch (err) {
                handleBridgeError(err);
              } finally {
                setBusy(false);
              }
            }}
          >
            {t('delete')}
          </button>
        </>
      }
    >
      <p className="mf-text-muted">{isCloud ? t('delete_cloud_trash_note') : t('delete_permanent_note')}</p>
      <div className="mf-flex-col">
        {preview.map((p) => (
          <div key={p} className="mf-truncate">
            {displayNameOfVfsPath(p)}
          </div>
        ))}
        {extra > 0 && <div className="mf-text-muted">+{extra} more</div>}
      </div>
    </ModalDialog>
  );
}

export function ConflictDialog({
  conflict,
  onResolve,
}: {
  conflict: ConflictPromptState | null;
  onResolve: (resolution: ConflictResolution, applyToAll: boolean) => Promise<void>;
}) {
  const { t } = useApp();
  const [applyToAll, setApplyToAll] = useState(false);

  useEffect(() => {
    setApplyToAll(false);
  }, [conflict?.conflictId]);

  if (!conflict) return null;

  return (
    <ModalDialog
      open
      disableBackClose
      title={t('item_already_exists')}
      onClose={() => void onResolve('SKIP', applyToAll)}
      footer={
        <>
          <button type="button" className="mf-btn mf-btn-text" onClick={() => void onResolve('SKIP', applyToAll)}>
            {t('skip')}
          </button>
          <button type="button" className="mf-btn mf-btn-tonal" onClick={() => void onResolve('KEEP_BOTH', applyToAll)}>
            {t('keep_both')}
          </button>
          <button type="button" className="mf-btn mf-btn-primary" onClick={() => void onResolve('OVERWRITE', applyToAll)}>
            {t('overwrite')}
          </button>
        </>
      }
    >
      <div>
        <strong>{conflict.source.name}</strong>
      </div>
      <div className="mf-text-muted">
        Source: {formatBytes(conflict.source.size)} · Existing: {formatBytes(conflict.existing.size)}
      </div>
      <div className="mf-flex-between">
        <span>{t('apply_to_all_conflicts')}</span>
        <SwitchControl
          checked={applyToAll}
          onChange={setApplyToAll}
          label={t('apply_to_all_conflicts')}
        />
      </div>
    </ModalDialog>
  );
}

export function SortAndViewSheet({
  open,
  sort,
  viewMode,
  showHidden,
  onClose,
  onChangeSort,
  onChangeViewMode,
  onChangeShowHidden,
}: {
  open: boolean;
  sort: DirectorySortDto;
  viewMode: 'LIST' | 'GRID';
  showHidden: boolean;
  onClose: () => void;
  onChangeSort: (next: DirectorySortDto) => void;
  onChangeViewMode: (next: 'LIST' | 'GRID') => void;
  onChangeShowHidden: (next: boolean) => void;
}) {
  const { t } = useApp();
  const fields: ReadonlyArray<{ by: DirectorySortBy; label: string }> = [
    { by: 'NAME', label: t('sort_name') },
    { by: 'SIZE', label: t('sort_size') },
    { by: 'DATE', label: t('sort_date') },
    { by: 'TYPE', label: t('sort_type') },
  ];

  return (
    <BottomSheet open={open} title={t('sort_and_view')} onClose={onClose} testId="sort-view-sheet">
      <div className="mf-segmented">
        <button
          type="button"
          className={`mf-segmented-btn${viewMode === 'LIST' ? ' mf-active' : ''}`}
          onClick={() => onChangeViewMode('LIST')}
        >
          {t('list_view')}
        </button>
        <button
          type="button"
          className={`mf-segmented-btn${viewMode === 'GRID' ? ' mf-active' : ''}`}
          onClick={() => onChangeViewMode('GRID')}
        >
          {t('grid_view')}
        </button>
      </div>

      <div className="mf-chip-row">
        {fields.map((f) => (
          <button
            key={f.by}
            type="button"
            className={`mf-chip${sort.by === f.by ? ' mf-active' : ''}`}
            onClick={() => onChangeSort({ ...sort, by: f.by })}
          >
            {f.label}
          </button>
        ))}
      </div>

      <div className="mf-segmented">
        <button
          type="button"
          className={`mf-segmented-btn${sort.ascending ? ' mf-active' : ''}`}
          onClick={() => onChangeSort({ ...sort, ascending: true })}
        >
          {t('ascending')}
        </button>
        <button
          type="button"
          className={`mf-segmented-btn${!sort.ascending ? ' mf-active' : ''}`}
          onClick={() => onChangeSort({ ...sort, ascending: false })}
        >
          {t('descending')}
        </button>
      </div>

      <div className="mf-flex-between">
        <span>{t('folders_first')}</span>
        <SwitchControl
          checked={sort.foldersFirst}
          onChange={(v) => onChangeSort({ ...sort, foldersFirst: v })}
          label={t('folders_first')}
        />
      </div>

      <div className="mf-flex-between">
        <span>{t('show_hidden_files')}</span>
        <SwitchControl checked={showHidden} onChange={onChangeShowHidden} label={t('show_hidden_files')} />
      </div>
    </BottomSheet>
  );
}

export function CompressZipDialog({
  open,
  defaultArchiveName,
  onClose,
  onConfirm,
}: {
  open: boolean;
  defaultArchiveName: string;
  onClose: () => void;
  onConfirm: (archiveName: string, level: ZipCompressionLevel) => Promise<void>;
}) {
  const { t } = useApp();
  const [archiveName, setArchiveName] = useState(defaultArchiveName);
  const [level, setLevel] = useState<ZipCompressionLevel>('NORMAL');

  useEffect(() => {
    if (open) {
      setArchiveName(defaultArchiveName);
      setLevel('NORMAL');
    }
  }, [open, defaultArchiveName]);

  const levels: ReadonlyArray<{ id: ZipCompressionLevel; label: string }> = [
    { id: 'STORE', label: t('comp_store') },
    { id: 'FAST', label: t('comp_fast') },
    { id: 'NORMAL', label: t('comp_normal') },
    { id: 'BEST', label: t('comp_best') },
  ];

  return (
    <ModalDialog
      open={open}
      title={t('compress_to_zip')}
      onClose={onClose}
      footer={
        <>
          <button type="button" className="mf-btn mf-btn-text" onClick={onClose}>
            {t('cancel')}
          </button>
          <button
            type="button"
            className="mf-btn mf-btn-primary"
            onClick={() => {
              void onConfirm(archiveName.trim() || 'archive.zip', level).then(onClose);
            }}
          >
            {t('compress')}
          </button>
        </>
      }
    >
      <label className="mf-field">
        <span className="mf-field-label">{t('archive_name')}</span>
        <input className="mf-input" value={archiveName} onChange={(e) => setArchiveName(e.target.value)} />
      </label>
      <span className="mf-field-label">{t('compression_level')}</span>
      <div className="mf-segmented">
        {levels.map((l) => (
          <button
            key={l.id}
            type="button"
            className={`mf-segmented-btn${level === l.id ? ' mf-active' : ''}`}
            onClick={() => setLevel(l.id)}
          >
            {l.label}
          </button>
        ))}
      </div>
    </ModalDialog>
  );
}

export function ExtractZipDialog({
  open,
  defaultSubfolder,
  onClose,
  onConfirm,
}: {
  open: boolean;
  defaultSubfolder: string;
  onClose: () => void;
  onConfirm: (opts: { subfolderName?: string; overwrite: boolean }) => Promise<void>;
}) {
  const { t } = useApp();
  const [intoSubfolder, setIntoSubfolder] = useState(true);
  const [subfolderName, setSubfolderName] = useState(defaultSubfolder);
  const [overwrite, setOverwrite] = useState(false);

  useEffect(() => {
    if (open) {
      setIntoSubfolder(true);
      setSubfolderName(defaultSubfolder);
      setOverwrite(false);
    }
  }, [open, defaultSubfolder]);

  return (
    <ModalDialog
      open={open}
      title={t('extract_title')}
      onClose={onClose}
      footer={
        <>
          <button type="button" className="mf-btn mf-btn-text" onClick={onClose}>
            {t('cancel')}
          </button>
          <button
            type="button"
            className="mf-btn mf-btn-primary"
            onClick={() => {
              void onConfirm({
                ...(intoSubfolder && subfolderName.trim()
                  ? { subfolderName: subfolderName.trim() }
                  : {}),
                overwrite,
              }).then(onClose);
            }}
          >
            {t('extract')}
          </button>
        </>
      }
    >
      <div className="mf-flex-between">
        <span>{t('extract_to_new_folder')}</span>
        <SwitchControl
          checked={intoSubfolder}
          onChange={setIntoSubfolder}
          label={t('extract_to_new_folder')}
        />
      </div>
      {intoSubfolder && (
        <label className="mf-field">
          <span className="mf-field-label">{t('folder_name')}</span>
          <input
            className="mf-input"
            value={subfolderName}
            onChange={(e) => setSubfolderName(e.target.value)}
          />
        </label>
      )}
      <div className="mf-flex-between">
        <span>{t('overwrite_existing_files')}</span>
        <SwitchControl
          checked={overwrite}
          onChange={setOverwrite}
          label={t('overwrite_existing_files')}
        />
      </div>
    </ModalDialog>
  );
}

export function WorkspaceExportDialog({
  node,
  onClose,
  onExport,
}: {
  node: VfsNodeDto | null;
  onClose: () => void;
  onExport: (format: WorkspaceExportFormatDto) => Promise<void>;
}) {
  const { t } = useApp();
  if (!node || !node.exportFormats?.length) return null;

  return (
    <BottomSheet open title={`${t('export_as')} ${node.name}`} onClose={onClose}>
      <div className="mf-flex-col">
        {node.exportFormats.map((fmt) => (
          <button
            key={fmt.id}
            type="button"
            className="mf-row"
            onClick={() => {
              void onExport(fmt).then(onClose);
            }}
          >
            <div className="mf-row-body">
              <span className="mf-row-title">{fmt.label}</span>
              <span className="mf-row-subtitle">{fmt.mimeType}</span>
            </div>
          </button>
        ))}
      </div>
    </BottomSheet>
  );
}
