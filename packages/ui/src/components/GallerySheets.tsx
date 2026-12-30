import { useEffect, useState } from 'react';
import type {
  GalleryExportFormat,
  GalleryGridDensity,
  GalleryGroupBy,
  GalleryVideoSort,
} from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import { BottomSheet, ModalDialog, SwitchControl } from './Primitives.js';

export function GalleryGroupSheet({
  open,
  groupBy,
  density,
  videoSort,
  showVideoSort,
  showAlbumOption,
  onClose,
  onChangeGroupBy,
  onChangeDensity,
  onChangeVideoSort,
}: {
  open: boolean;
  groupBy: GalleryGroupBy;
  density: GalleryGridDensity;
  videoSort: GalleryVideoSort;
  showVideoSort: boolean;
  showAlbumOption: boolean;
  onClose: () => void;
  onChangeGroupBy: (g: GalleryGroupBy) => void;
  onChangeDensity: (d: GalleryGridDensity) => void;
  onChangeVideoSort: (s: GalleryVideoSort) => void;
}) {
  const { t } = useApp();
  const groups: ReadonlyArray<{ id: GalleryGroupBy; label: string }> = [
    { id: 'DAY', label: t('gallery_group_day') },
    { id: 'MONTH', label: t('gallery_group_month') },
    { id: 'YEAR', label: t('gallery_group_year') },
    { id: 'PLACE', label: t('gallery_group_place') },
    { id: 'FOLDER', label: t('gallery_group_folder') },
    ...(showAlbumOption ? [{ id: 'ALBUM' as const, label: t('gallery_group_album') }] : []),
  ];

  return (
    <BottomSheet open={open} title={t('gallery_group_by')} onClose={onClose} testId="gallery-group-sheet">
      <div className="mf-chip-row">
        {groups.map((g) => (
          <button
            key={g.id}
            type="button"
            className={`mf-chip${groupBy === g.id ? ' mf-active' : ''}`}
            onClick={() => onChangeGroupBy(g.id)}
          >
            {g.label}
          </button>
        ))}
      </div>

      <span className="mf-field-label">{t('gallery_density')}</span>
      <div className="mf-segmented">
        {(['LARGE', 'MEDIUM', 'SMALL'] as const).map((d) => (
          <button
            key={d}
            type="button"
            className={`mf-segmented-btn${density === d ? ' mf-active' : ''}`}
            onClick={() => onChangeDensity(d)}
          >
            {d === 'LARGE'
              ? t('gallery_density_large')
              : d === 'MEDIUM'
                ? t('gallery_density_medium')
                : t('gallery_density_small')}
          </button>
        ))}
      </div>

      {showVideoSort && (
        <>
          <span className="mf-field-label">{t('gallery_video_sort')}</span>
          <div className="mf-segmented">
            {(['RECENT', 'LARGEST', 'LONGEST'] as const).map((s) => (
              <button
                key={s}
                type="button"
                className={`mf-segmented-btn${videoSort === s ? ' mf-active' : ''}`}
                onClick={() => onChangeVideoSort(s)}
              >
                {s === 'RECENT'
                  ? t('gallery_video_recent')
                  : s === 'LARGEST'
                    ? t('gallery_video_largest')
                    : t('gallery_video_longest')}
              </button>
            ))}
          </div>
        </>
      )}
    </BottomSheet>
  );
}

export function MediaExportOptionsSheet({
  open,
  format,
  removeLocation,
  includeLivePhotoVideo,
  showLivePhotoOption,
  onClose,
  onChangeFormat,
  onChangeRemoveLocation,
  onChangeIncludeLivePhotoVideo,
}: {
  open: boolean;
  format: GalleryExportFormat;
  removeLocation: boolean;
  includeLivePhotoVideo: boolean;
  showLivePhotoOption: boolean;
  onClose: () => void;
  onChangeFormat: (f: GalleryExportFormat) => void;
  onChangeRemoveLocation: (v: boolean) => void;
  onChangeIncludeLivePhotoVideo: (v: boolean) => void;
}) {
  const { t } = useApp();
  return (
    <BottomSheet open={open} title={t('export_options')} onClose={onClose}>
      <span className="mf-field-label">{t('export_format')}</span>
      <div className="mf-segmented">
        <button
          type="button"
          className={`mf-segmented-btn${format === 'ORIGINAL' ? ' mf-active' : ''}`}
          onClick={() => onChangeFormat('ORIGINAL')}
        >
          {t('format_original')}
        </button>
        <button
          type="button"
          className={`mf-segmented-btn${format === 'MOST_COMPATIBLE' ? ' mf-active' : ''}`}
          onClick={() => onChangeFormat('MOST_COMPATIBLE')}
        >
          {t('format_compatible')}
        </button>
      </div>
      <div className="mf-flex-between">
        <span>{t('remove_location')}</span>
        <SwitchControl
          checked={removeLocation}
          onChange={onChangeRemoveLocation}
          label={t('remove_location')}
        />
      </div>
      {showLivePhotoOption && (
        <div className="mf-flex-between">
          <span>{t('include_live_photo_video')}</span>
          <SwitchControl
            checked={includeLivePhotoVideo}
            onChange={onChangeIncludeLivePhotoVideo}
            label={t('include_live_photo_video')}
          />
        </div>
      )}
    </BottomSheet>
  );
}

export function RenamePlaceDialog({
  open,
  initialName,
  onClose,
  onSubmit,
}: {
  open: boolean;
  initialName: string;
  onClose: () => void;
  onSubmit: (name: string) => Promise<void>;
}) {
  const { t } = useApp();
  const [name, setName] = useState(initialName);
  useEffect(() => {
    if (open) setName(initialName);
  }, [open, initialName]);

  return (
    <ModalDialog
      open={open}
      title={t('rename_place')}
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
              if (!name.trim()) return;
              void onSubmit(name.trim()).then(onClose);
            }}
          >
            {t('save')}
          </button>
        </>
      }
    >
      <input className="mf-input" value={name} onChange={(e) => setName(e.target.value)} autoFocus />
    </ModalDialog>
  );
}
