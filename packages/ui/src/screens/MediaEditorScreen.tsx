import { useEffect, useState } from 'react';
import {
  displayNameOfVfsPath,
  formatDuration,
  guessMimeType,
  type ImageEditProbeDto,
  type VideoEditProbeDto,
  type VideoRemuxPlanDto,
  type VfsPathString,
} from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import {
  CloseIcon,
  FlipIcon,
  RefreshIcon,
  RotateIcon,
  VolumeOffIcon,
  VolumeOnIcon,
} from '../components/Icons.js';
import { ModalDialog } from '../components/Primitives.js';

type AspectPreset = 'FREE' | 'ORIGINAL' | '1:1' | '4:3' | '16:9';

export function MediaEditorScreen({
  path,
  onClose,
}: {
  path: VfsPathString;
  onClose: () => void;
}) {
  const { platform, registerBackInterceptor, showSnackbar, t } = useApp();
  const isVideo = guessMimeType(displayNameOfVfsPath(path)).startsWith('video/');

  const [imgProbe, setImgProbe] = useState<ImageEditProbeDto | null>(null);
  const [vidProbe, setVidProbe] = useState<VideoEditProbeDto | null>(null);
  const [saving, setSaving] = useState(false);
  const [discardOpen, setDiscardOpen] = useState(false);

  // Image edit controls
  const [rotateDeg, setRotateDeg] = useState(0);
  const [flipH, setFlipH] = useState(false);
  const [aspect, setAspect] = useState<AspectPreset>('FREE');
  const [cropInset, setCropInset] = useState(0); // 0..0.35 normalized inset

  // Video lossless edit controls
  const [trimStartMs, setTrimStartMs] = useState(0);
  const [trimEndMs, setTrimEndMs] = useState(60_000);
  const [cutMiddle, setCutMiddle] = useState(false);
  const [cutStartMs, setCutStartMs] = useState(15_000);
  const [cutEndMs, setCutEndMs] = useState(30_000);
  const [mute, setMute] = useState(false);
  const [remuxPlan, setRemuxPlan] = useState<VideoRemuxPlanDto | null>(null);

  useEffect(() => {
    let active = true;
    if (isVideo) {
      void platform.gallery.probeVideoEdit({ path }).then((p) => {
        if (!active) return;
        setVidProbe(p);
        setTrimStartMs(0);
        setTrimEndMs(p.durationMs);
        setCutStartMs(Math.round(p.durationMs * 0.3));
        setCutEndMs(Math.round(p.durationMs * 0.6));
      });
    } else {
      void platform.gallery.probeImageEdit({ path }).then((p) => {
        if (!active) return;
        setImgProbe(p);
        setRotateDeg(p.existingRecipe?.rotateDegrees ?? 0);
        setFlipH(p.existingRecipe?.flipHorizontal ?? false);
      });
    }
    return () => {
      active = false;
    };
  }, [path, isVideo, platform]);

  useEffect(() => {
    if (!isVideo || !vidProbe) return;
    let active = true;
    void platform.gallery
      .previewVideoRemuxPlan({
        path,
        trimStartMs,
        trimEndMs,
        ...(cutMiddle ? { cutStartMs, cutEndMs } : {}),
        mute,
        rotateDeltaDegrees: rotateDeg,
      })
      .then((plan) => {
        if (active) setRemuxPlan(plan);
      })
      .catch(() => {});
    return () => {
      active = false;
    };
  }, [isVideo, vidProbe, path, trimStartMs, trimEndMs, cutMiddle, cutStartMs, cutEndMs, mute, rotateDeg, platform]);

  const hasChanges = isVideo
    ? Boolean(vidProbe && (trimStartMs > 0 || trimEndMs < vidProbe.durationMs || cutMiddle || mute || rotateDeg !== 0))
    : rotateDeg !== 0 || flipH || cropInset > 0 || aspect !== 'FREE';

  const requestClose = () => {
    if (hasChanges) setDiscardOpen(true);
    else onClose();
  };

  useEffect(() => {
    registerBackInterceptor(() => {
      if (hasChanges) {
        setDiscardOpen(true);
        return true;
      }
      return false;
    });
    return () => registerBackInterceptor(null);
  }, [hasChanges, registerBackInterceptor]);

  const handleSave = async (replaceOriginal: boolean) => {
    setSaving(true);
    try {
      if (isVideo) {
        const res = await platform.gallery.saveVideoEdit({
          path,
          trimStartMs,
          trimEndMs,
          ...(cutMiddle ? { cutStartMs, cutEndMs } : {}),
          mute,
          rotateDeltaDegrees: rotateDeg,
          replaceOriginal,
        });
        showSnackbar(res.message);
      } else {
        const res = await platform.gallery.saveImageEdit({
          path,
          recipe: {
            rotateDegrees: rotateDeg,
            flipHorizontal: flipH,
            ...(cropInset > 0
              ? { crop: { x: cropInset, y: cropInset, w: 1 - cropInset * 2, h: 1 - cropInset * 2 } }
              : {}),
          },
          replaceOriginal,
        });
        showSnackbar(res.message);
      }
      onClose();
    } finally {
      setSaving(false);
    }
  };

  return (
    <div className="mf-overlay-screen mf-immersive" data-testid="media-editor-screen">
      <header className="mf-topbar" style={{ background: '#0e0f12', color: '#ffffff' }}>
        <button type="button" className="mf-icon-btn" onClick={requestClose} aria-label={t('close')} style={{ color: '#ffffff' }}>
          <CloseIcon />
        </button>
        <h1 className="mf-topbar-title">{displayNameOfVfsPath(path)}</h1>
        <div className="mf-topbar-actions">
          <button
            type="button"
            className="mf-btn mf-btn-tonal mf-btn-sm"
            disabled={!hasChanges || saving}
            onClick={() => void handleSave(false)}
          >
            {t('editor_save_copy')}
          </button>
          {((!isVideo && imgProbe?.canReplaceOriginal) || (isVideo && vidProbe?.canReplaceOriginal)) && (
            <button
              type="button"
              className="mf-btn mf-btn-primary mf-btn-sm"
              disabled={!hasChanges || saving}
              onClick={() => void handleSave(true)}
            >
              {t('editor_replace_original')}
            </button>
          )}
        </div>
      </header>

      {/* Notices */}
      {!isVideo && imgProbe?.isHeic && (
        <div className="mf-banner" style={{ margin: '8px 16px 0' }}>
          <span>{t('editor_heic_notice')}</span>
        </div>
      )}
      {!isVideo && imgProbe?.isLivePhoto && (
        <div className="mf-banner" style={{ margin: '8px 16px 0' }}>
          <span>{t('editor_live_photo_notice')}</span>
        </div>
      )}

      {/* Preview Canvas with Rule-of-Thirds Overlay */}
      <div
        className="mf-flex-1"
        style={{ display: 'flex', alignItems: 'center', justifyContent: 'center', padding: 20, position: 'relative' }}
      >
        <div style={{ position: 'relative', maxWidth: '100%', maxHeight: '55vh' }}>
          {(imgProbe?.previewUrl || vidProbe?.mediaUrl) && (
            <img
              src={isVideo ? vidProbe?.mediaUrl : imgProbe?.previewUrl}
              alt={displayNameOfVfsPath(path)}
              style={{
                maxWidth: '100%',
                maxHeight: '52vh',
                borderRadius: 8,
                transform: `rotate(${rotateDeg}deg) scaleX(${flipH ? -1 : 1})`,
                transition: 'transform 160ms ease',
              }}
            />
          )}
          {/* Rule-of-thirds grid overlay for Photo crop */}
          {!isVideo && (
            <div
              aria-hidden="true"
              style={{
                position: 'absolute',
                inset: `${Math.round(cropInset * 100)}%`,
                border: '2px solid rgba(255,255,255,0.88)',
                pointerEvents: 'none',
                display: 'grid',
                gridTemplateColumns: 'repeat(3, 1fr)',
                gridTemplateRows: 'repeat(3, 1fr)',
              }}
            >
              {Array.from({ length: 9 }, (_, i) => (
                <div key={i} style={{ border: '1px solid rgba(255,255,255,0.28)' }} />
              ))}
            </div>
          )}
        </div>
      </div>

      {/* Controls */}
      <div className="mf-card-padded mf-flex-col" style={{ background: '#16181d', paddingBottom: 'calc(16px + var(--safe-area-inset-bottom))' }}>
        {isVideo && vidProbe ? (
          <>
            <div className="mf-flex-between">
              <span>
                {t('editor_trim')}: {formatDuration(trimStartMs)} – {formatDuration(trimEndMs)}
              </span>
              {remuxPlan?.keyframesAligned && (
                <span className="mf-badge mf-badge-live">{t('editor_keyframes_aligned')}</span>
              )}
            </div>
            <div className="mf-flex-row">
              <input
                type="range"
                aria-label="Trim start"
                className="mf-flex-1"
                min={0}
                max={Math.max(1000, trimEndMs - 1000)}
                step={500}
                value={trimStartMs}
                onChange={(e) => setTrimStartMs(Number(e.target.value))}
              />
              <input
                type="range"
                aria-label="Trim end"
                className="mf-flex-1"
                min={trimStartMs + 1000}
                max={vidProbe.durationMs}
                step={500}
                value={trimEndMs}
                onChange={(e) => setTrimEndMs(Number(e.target.value))}
              />
            </div>
            <div className="mf-chip-row">
              <button
                type="button"
                className={`mf-chip${cutMiddle ? ' mf-active' : ''}`}
                onClick={() => setCutMiddle((v) => !v)}
              >
                {cutMiddle ? t('editor_clear_cut') : t('editor_cut_middle')}
              </button>
              <button
                type="button"
                className={`mf-chip${mute ? ' mf-active' : ''}`}
                onClick={() => setMute((v) => !v)}
              >
                {mute ? <VolumeOffIcon size={15} /> : <VolumeOnIcon size={15} />}
                <span>{mute ? t('editor_unmute') : t('editor_mute')}</span>
              </button>
              <button
                type="button"
                className="mf-chip"
                onClick={() => setRotateDeg((d) => (d + 90) % 360)}
              >
                <RotateIcon size={15} />
                <span>{t('editor_rotate')}</span>
              </button>
            </div>
          </>
        ) : (
          <>
            <div className="mf-chip-row">
              {(['FREE', 'ORIGINAL', '1:1', '4:3', '16:9'] as const).map((preset) => (
                <button
                  key={preset}
                  type="button"
                  className={`mf-chip${aspect === preset ? ' mf-active' : ''}`}
                  onClick={() => {
                    setAspect(preset);
                    setCropInset(preset === 'FREE' ? 0 : 0.1);
                  }}
                >
                  {preset === 'FREE'
                    ? t('editor_crop_free')
                    : preset === 'ORIGINAL'
                      ? t('editor_crop_original')
                      : preset}
                </button>
              ))}
            </div>
            <div className="mf-flex-row">
              <button
                type="button"
                className="mf-btn mf-btn-tonal mf-btn-sm"
                onClick={() => setRotateDeg((d) => (d + 90) % 360)}
              >
                <RotateIcon size={16} />
                <span>{t('editor_rotate')}</span>
              </button>
              <button
                type="button"
                className="mf-btn mf-btn-tonal mf-btn-sm"
                onClick={() => setFlipH((v) => !v)}
              >
                <FlipIcon size={16} />
                <span>{t('editor_flip')}</span>
              </button>
              <button
                type="button"
                className="mf-btn mf-btn-text mf-btn-sm"
                onClick={() => {
                  setRotateDeg(0);
                  setFlipH(false);
                  setAspect('FREE');
                  setCropInset(0);
                }}
              >
                <RefreshIcon size={16} />
                <span>{t('editor_reset')}</span>
              </button>
            </div>
          </>
        )}
      </div>

      <ModalDialog
        open={discardOpen}
        title={t('editor_discard_title')}
        onClose={() => setDiscardOpen(false)}
        footer={
          <>
            <button type="button" className="mf-btn mf-btn-text" onClick={() => setDiscardOpen(false)}>
              {t('cancel')}
            </button>
            <button
              type="button"
              className="mf-btn mf-btn-danger"
              onClick={() => {
                setDiscardOpen(false);
                onClose();
              }}
            >
              {t('discard')}
            </button>
          </>
        }
      >
        <p className="mf-text-muted">{t('editor_discard_desc')}</p>
      </ModalDialog>
    </div>
  );
}
