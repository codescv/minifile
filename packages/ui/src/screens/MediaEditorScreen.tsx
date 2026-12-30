import { useEffect, useRef, useState } from 'react';
import {
  FULL_CROP_RECT,
  aspectRatioForPreset,
  centeredCropForAspectRatio,
  clampCropRect,
  cropRectsEqual,
  displayAspectRatioForImage,
  displayDimensionsForImage,
  displayNameOfVfsPath,
  dragCropHandle,
  formatDuration,
  guessMimeType,
  isFullCropRect,
  type CropAspectPreset,
  type CropHandle,
  type ImageCropRectDto,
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

const ASPECT_PRESETS: readonly CropAspectPreset[] = [
  'FREE',
  'ORIGINAL',
  '1:1',
  '4:3',
  '3:4',
  '16:9',
  '9:16',
];

const CROP_HANDLES: ReadonlyArray<{ id: Exclude<CropHandle, 'MOVE'>; cls: string; label: string }> = [
  { id: 'TL', cls: 'mf-crop-handle-tl', label: 'Crop top-left' },
  { id: 'TR', cls: 'mf-crop-handle-tr', label: 'Crop top-right' },
  { id: 'BL', cls: 'mf-crop-handle-bl', label: 'Crop bottom-left' },
  { id: 'BR', cls: 'mf-crop-handle-br', label: 'Crop bottom-right' },
  { id: 'T', cls: 'mf-crop-handle-t', label: 'Crop top edge' },
  { id: 'B', cls: 'mf-crop-handle-b', label: 'Crop bottom edge' },
  { id: 'L', cls: 'mf-crop-handle-l', label: 'Crop left edge' },
  { id: 'R', cls: 'mf-crop-handle-r', label: 'Crop right edge' },
];

export function MediaEditorScreen({
  path,
  mediaKind,
  displayName,
  onClose,
}: {
  path: VfsPathString;
  mediaKind?: 'IMAGE' | 'VIDEO';
  displayName?: string;
  onClose: () => void;
}) {
  const { platform, registerBackInterceptor, showSnackbar, handleBridgeError, t } = useApp();

  // P0-2: Determine VIDEO vs IMAGE from explicit mediaKind, filename extension, or vfs.stat() MIME for `ph:` assets
  const initialGuessedKind: 'IMAGE' | 'VIDEO' | null =
    mediaKind ??
    (guessMimeType(displayName || displayNameOfVfsPath(path)).startsWith('video/')
      ? 'VIDEO'
      : path.startsWith('ph:')
        ? null
        : 'IMAGE');

  const [resolvedKind, setResolvedKind] = useState<'IMAGE' | 'VIDEO' | null>(initialGuessedKind);
  const [resolvedTitle, setResolvedTitle] = useState<string>(
    displayName || displayNameOfVfsPath(path),
  );

  const [imgProbe, setImgProbe] = useState<ImageEditProbeDto | null>(null);
  const [loadedPreviewDims, setLoadedPreviewDims] = useState<{ w: number; h: number } | null>(null);
  const [vidProbe, setVidProbe] = useState<VideoEditProbeDto | null>(null);
  const [saving, setSaving] = useState(false);
  const [discardOpen, setDiscardOpen] = useState(false);

  // Canvas available viewport measurement so rotated crop stage fits pixel-accurately (P0-3)
  const canvasBoxRef = useRef<HTMLDivElement>(null);
  const [canvasBounds, setCanvasBounds] = useState<{ w: number; h: number }>({ w: 350, h: 350 });

  // Image edit controls (hydrated from existingRecipe so Replace preserves prior crop/transforms)
  const [rotateDeg, setRotateDeg] = useState(0);
  const [flipH, setFlipH] = useState(false);
  const [aspect, setAspect] = useState<CropAspectPreset>('FREE');
  const [crop, setCrop] = useState<ImageCropRectDto>({ ...FULL_CROP_RECT });
  const initialRecipeRef = useRef<{
    rotateDegrees: number;
    flipHorizontal: boolean;
    crop: ImageCropRectDto;
  }>({
    rotateDegrees: 0,
    flipHorizontal: false,
    crop: { ...FULL_CROP_RECT },
  });

  const stageRef = useRef<HTMLDivElement>(null);
  const cropDragRef = useRef<{
    pointerId: number;
    handle: CropHandle;
    startX: number;
    startY: number;
    startRect: ImageCropRectDto;
    stageWidth: number;
    stageHeight: number;
  } | null>(null);

  // Video lossless edit controls
  const videoRef = useRef<HTMLVideoElement>(null);
  const [trimStartMs, setTrimStartMs] = useState(0);
  const [trimEndMs, setTrimEndMs] = useState(60_000);
  const [cutMiddle, setCutMiddle] = useState(false);
  const [cutStartMs, setCutStartMs] = useState(15_000);
  const [cutEndMs, setCutEndMs] = useState(30_000);
  const [mute, setMute] = useState(false);
  const [remuxPlan, setRemuxPlan] = useState<VideoRemuxPlanDto | null>(null);

  useEffect(() => {
    const measure = () => {
      const el = canvasBoxRef.current;
      if (!el) return;
      const rect = el.getBoundingClientRect();
      const w = Math.max(120, Math.floor(rect.width - 40));
      const h = Math.max(120, Math.floor(rect.height - 40));
      if (w > 120 && h > 120) {
        setCanvasBounds({ w, h });
      }
    };
    measure();
    let ro: ResizeObserver | null = null;
    if (typeof ResizeObserver !== 'undefined' && canvasBoxRef.current) {
      ro = new ResizeObserver(measure);
      ro.observe(canvasBoxRef.current);
    }
    window.addEventListener('resize', measure);
    return () => {
      ro?.disconnect();
      window.removeEventListener('resize', measure);
    };
  }, []);

  // Resolve `ph:` / unknown media kind via stat() before probing image vs video editor
  useEffect(() => {
    let active = true;
    const nextGuess: 'IMAGE' | 'VIDEO' | null =
      mediaKind ??
      (guessMimeType(displayName || displayNameOfVfsPath(path)).startsWith('video/')
        ? 'VIDEO'
        : path.startsWith('ph:')
          ? null
          : 'IMAGE');
    setResolvedKind(nextGuess);
    setResolvedTitle(displayName || displayNameOfVfsPath(path));

    if (nextGuess === null || (path.startsWith('ph:') && !displayName)) {
      void platform.vfs
        .stat({ path })
        .then(({ node }) => {
          if (!active) return;
          if (node?.name && !displayName) setResolvedTitle(node.name);
          if (nextGuess === null) {
            setResolvedKind(node?.mimeType.startsWith('video/') ? 'VIDEO' : 'IMAGE');
          }
        })
        .catch(() => {
          if (active && nextGuess === null) setResolvedKind('IMAGE');
        });
    }
    return () => {
      active = false;
    };
  }, [path, mediaKind, displayName, platform]);

  const isVideo = resolvedKind === 'VIDEO';

  useEffect(() => {
    if (resolvedKind === null) return;
    let active = true;
    if (resolvedKind === 'VIDEO') {
      void platform.gallery
        .probeVideoEdit({ path })
        .then((p) => {
          if (!active) return;
          setVidProbe(p);
          setTrimStartMs(0);
          setTrimEndMs(p.durationMs);
          setCutStartMs(Math.round(p.durationMs * 0.3));
          setCutEndMs(Math.round(p.durationMs * 0.6));
        })
        .catch((err) => {
          if (active) handleBridgeError(err, { pathHint: path });
        });
    } else {
      setLoadedPreviewDims(null);
      void platform.gallery
        .probeImageEdit({ path })
        .then((p) => {
          if (!active) return;
          setImgProbe(p);
          const initRot = p.existingRecipe?.rotateDegrees ?? 0;
          const initFlip = p.existingRecipe?.flipHorizontal ?? false;
          const initCrop = p.existingRecipe?.crop
            ? clampCropRect(p.existingRecipe.crop)
            : { ...FULL_CROP_RECT };
          initialRecipeRef.current = {
            rotateDegrees: initRot,
            flipHorizontal: initFlip,
            crop: initCrop,
          };
          setRotateDeg(initRot);
          setFlipH(initFlip);
          setCrop(initCrop);
          setAspect('FREE');
        })
        .catch((err) => {
          if (active) handleBridgeError(err, { pathHint: path });
        });
    }
    return () => {
      active = false;
    };
  }, [path, resolvedKind, platform, handleBridgeError]);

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
  }, [
    isVideo,
    vidProbe,
    path,
    trimStartMs,
    trimEndMs,
    cutMiddle,
    cutStartMs,
    cutEndMs,
    mute,
    rotateDeg,
    platform,
  ]);

  // P0-1: Prefer the loaded preview image's oriented naturalWidth/naturalHeight so EXIF-rotated
  // portrait photos and edited PhotoKit items never stretch or compute wrong crop ratios.
  const baseImgW = loadedPreviewDims?.w ?? imgProbe?.width ?? 4;
  const baseImgH = loadedPreviewDims?.h ?? imgProbe?.height ?? 3;
  const displayAspect = imgProbe
    ? displayAspectRatioForImage(baseImgW, baseImgH, rotateDeg)
    : 4 / 3;
  const targetRatio = aspectRatioForPreset(aspect, displayAspect);

  // P0-3: Exact rotated stage sizing so crop overlay [0..1]^2 matches the rotated visual image pixel-for-pixel
  const rotNorm = ((rotateDeg % 360) + 360) % 360;
  const axesSwapped = rotNorm === 90 || rotNorm === 270;
  const rotatedVisDims = imgProbe
    ? displayDimensionsForImage(baseImgW, baseImgH, rotateDeg)
    : { width: 4, height: 3 };
  const stageScale = Math.min(
    canvasBounds.w / rotatedVisDims.width,
    canvasBounds.h / rotatedVisDims.height,
  );
  const stageWidthPx = Math.max(48, Math.round(rotatedVisDims.width * stageScale));
  const stageHeightPx = Math.max(48, Math.round(rotatedVisDims.height * stageScale));
  const imgLayoutWidthPx = axesSwapped ? stageHeightPx : stageWidthPx;
  const imgLayoutHeightPx = axesSwapped ? stageWidthPx : stageHeightPx;

  const hasChanges = isVideo
    ? Boolean(
        vidProbe &&
          (trimStartMs > 0 || trimEndMs < vidProbe.durationMs || cutMiddle || mute || rotateDeg !== 0),
      )
    : rotateDeg !== initialRecipeRef.current.rotateDegrees ||
      flipH !== initialRecipeRef.current.flipHorizontal ||
      !cropRectsEqual(crop, initialRecipeRef.current.crop) ||
      aspect !== 'FREE';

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

  const seekVideoPreview = (ms: number) => {
    const vid = videoRef.current;
    if (vid && vid.src && Number.isFinite(ms)) {
      try {
        vid.currentTime = Math.max(0, ms / 1000);
      } catch {
        // Ignore seek error before metadata loads
      }
    }
  };

  const handleTrimStartChange = (nextStart: number) => {
    const clampedStart = Math.max(0, Math.min(nextStart, trimEndMs - 1000));
    setTrimStartMs(clampedStart);
    if (cutMiddle) {
      const nextCutStart = Math.max(clampedStart + 500, cutStartMs);
      const nextCutEnd = Math.max(nextCutStart + 500, Math.min(trimEndMs - 500, cutEndMs));
      setCutStartMs(Math.min(nextCutStart, Math.max(clampedStart, nextCutEnd - 500)));
      setCutEndMs(nextCutEnd);
    }
    seekVideoPreview(clampedStart);
  };

  const handleTrimEndChange = (nextEnd: number) => {
    const maxDur = vidProbe?.durationMs ?? 60_000;
    const clampedEnd = Math.min(maxDur, Math.max(trimStartMs + 1000, nextEnd));
    setTrimEndMs(clampedEnd);
    if (cutMiddle) {
      const nextCutEnd = Math.min(clampedEnd - 500, cutEndMs);
      const nextCutStart = Math.min(nextCutEnd - 500, Math.max(trimStartMs + 500, cutStartMs));
      setCutStartMs(Math.max(trimStartMs, nextCutStart));
      setCutEndMs(Math.max(nextCutStart + 500, nextCutEnd));
    }
    seekVideoPreview(clampedEnd);
  };

  const startCropDrag = (handle: CropHandle, e: React.PointerEvent<HTMLElement>) => {
    e.stopPropagation();
    const stageEl = stageRef.current;
    if (!stageEl) return;
    const bounds = stageEl.getBoundingClientRect();
    const stageWidth = Math.max(1, bounds.width);
    const stageHeight = Math.max(1, bounds.height);
    e.currentTarget.setPointerCapture?.(e.pointerId);
    cropDragRef.current = {
      pointerId: e.pointerId,
      handle,
      startX: e.clientX,
      startY: e.clientY,
      startRect: { ...crop },
      stageWidth,
      stageHeight,
    };
  };

  const moveCropDrag = (e: React.PointerEvent<HTMLElement>) => {
    const drag = cropDragRef.current;
    if (!drag || drag.pointerId !== e.pointerId) return;
    e.stopPropagation();
    const dx = (e.clientX - drag.startX) / drag.stageWidth;
    const dy = (e.clientY - drag.startY) / drag.stageHeight;
    setCrop(dragCropHandle(drag.startRect, drag.handle, dx, dy, targetRatio, displayAspect));
  };

  const endCropDrag = (e: React.PointerEvent<HTMLElement>) => {
    const drag = cropDragRef.current;
    if (!drag || drag.pointerId !== e.pointerId) return;
    cropDragRef.current = null;
  };

  const handleSelectAspect = (preset: CropAspectPreset) => {
    setAspect(preset);
    if (preset === 'FREE') return;
    const ratio = aspectRatioForPreset(preset, displayAspect);
    setCrop(centeredCropForAspectRatio(ratio, displayAspect));
  };

  const handleRotate = () => {
    const nextRot = (rotateDeg + 90) % 360;
    setRotateDeg(nextRot);
    if (!isVideo && imgProbe) {
      const nextDisplayAspect = displayAspectRatioForImage(baseImgW, baseImgH, nextRot);
      if (aspect !== 'FREE') {
        const ratio = aspectRatioForPreset(aspect, nextDisplayAspect);
        setCrop(centeredCropForAspectRatio(ratio, nextDisplayAspect));
      } else if (!isFullCropRect(crop)) {
        // Rotate normalized crop box to follow display transform: CW normally, CCW when horizontally flipped
        setCrop((c) =>
          flipH
            ? clampCropRect({
                x: c.y,
                y: 1 - (c.x + c.w),
                w: c.h,
                h: c.w,
              })
            : clampCropRect({
                x: 1 - (c.y + c.h),
                y: c.x,
                w: c.h,
                h: c.w,
              }),
        );
      }
    }
  };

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
        const clamped = clampCropRect(crop, 0.0001);
        const res = await platform.gallery.saveImageEdit({
          path,
          recipe: {
            rotateDegrees: rotateDeg,
            flipHorizontal: flipH,
            ...(!isFullCropRect(clamped) ? { crop: clamped } : {}),
          },
          replaceOriginal,
        });
        showSnackbar(res.message);
      }
      onClose();
    } catch (err) {
      handleBridgeError(err, { pathHint: path });
    } finally {
      setSaving(false);
    }
  };

  const videoIsMockSvg = Boolean(vidProbe?.mediaUrl.startsWith('data:image/'));
  const saveBlockedByPlan = Boolean(isVideo && remuxPlan && !remuxPlan.valid);

  return (
    <div className="mf-overlay-screen mf-immersive" data-testid="media-editor-screen">
      <header className="mf-topbar" style={{ background: '#0e0f12', color: '#ffffff' }}>
        <button type="button" className="mf-icon-btn" onClick={requestClose} aria-label={t('close')} style={{ color: '#ffffff' }}>
          <CloseIcon />
        </button>
        <h1 className="mf-topbar-title" data-testid="media-editor-title">
          {resolvedTitle}
        </h1>
        <div className="mf-topbar-actions">
          <button
            type="button"
            className="mf-btn mf-btn-tonal mf-btn-sm"
            disabled={!hasChanges || saving || saveBlockedByPlan}
            onClick={() => void handleSave(false)}
          >
            {t('editor_save_copy')}
          </button>
          {((!isVideo && imgProbe?.canReplaceOriginal) || (isVideo && vidProbe?.canReplaceOriginal)) && (
            <button
              type="button"
              className="mf-btn mf-btn-primary mf-btn-sm"
              disabled={!hasChanges || saving || saveBlockedByPlan}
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

      {/* Preview Canvas */}
      <div
        ref={canvasBoxRef}
        className="mf-flex-1"
        style={{
          display: 'flex',
          alignItems: 'center',
          justifyContent: 'center',
          padding: 20,
          position: 'relative',
          overflow: 'hidden',
          minHeight: 0,
        }}
      >
        {isVideo ? (
          vidProbe && (
            <video
              ref={videoRef}
              data-testid="video-editor-preview"
              src={videoIsMockSvg ? undefined : vidProbe.mediaUrl}
              poster={videoIsMockSvg ? vidProbe.mediaUrl : undefined}
              controls
              playsInline
              muted={mute}
              style={{
                maxWidth: '100%',
                maxHeight: '50vh',
                borderRadius: 8,
                transform: `rotate(${rotateDeg}deg)`,
                transition: 'transform 160ms ease',
              }}
            />
          )
        ) : (
          imgProbe && (
            <div
              ref={stageRef}
              className="mf-crop-stage"
              data-testid="photo-crop-stage"
              style={{ width: `${stageWidthPx}px`, height: `${stageHeightPx}px` }}
            >
              <div className="mf-crop-clip">
                <img
                  data-testid="photo-editor-image"
                  src={imgProbe.previewUrl}
                  alt={resolvedTitle}
                  draggable={false}
                  onLoad={(e) => {
                    const nw = e.currentTarget.naturalWidth;
                    const nh = e.currentTarget.naturalHeight;
                    if (nw > 0 && nh > 0) {
                      setLoadedPreviewDims((prev) =>
                        prev && prev.w === nw && prev.h === nh ? prev : { w: nw, h: nh },
                      );
                    }
                  }}
                  style={{
                    position: 'absolute',
                    left: '50%',
                    top: '50%',
                    width: `${imgLayoutWidthPx}px`,
                    height: `${imgLayoutHeightPx}px`,
                    objectFit: 'fill',
                    // Exact CoreCropMath order: rotate CW first, then horizontal flip in display space
                    transform: `translate(-50%, -50%) scaleX(${flipH ? -1 : 1}) rotate(${rotateDeg}deg)`,
                  }}
                />
                {/* 4 clipped dimming scrim bars outside crop rect */}
                <div
                  className="mf-crop-scrim"
                  style={{ left: 0, top: 0, width: '100%', height: `${crop.y * 100}%` }}
                />
                <div
                  className="mf-crop-scrim"
                  style={{
                    left: 0,
                    top: `${(crop.y + crop.h) * 100}%`,
                    width: '100%',
                    height: `${Math.max(0, (1 - crop.y - crop.h) * 100)}%`,
                  }}
                />
                <div
                  className="mf-crop-scrim"
                  style={{
                    left: 0,
                    top: `${crop.y * 100}%`,
                    width: `${crop.x * 100}%`,
                    height: `${crop.h * 100}%`,
                  }}
                />
                <div
                  className="mf-crop-scrim"
                  style={{
                    left: `${(crop.x + crop.w) * 100}%`,
                    top: `${crop.y * 100}%`,
                    width: `${Math.max(0, (1 - crop.x - crop.w) * 100)}%`,
                    height: `${crop.h * 100}%`,
                  }}
                />
              </div>

              <div
                className="mf-crop-box"
                data-testid="crop-box"
                data-crop-rect={`${crop.x.toFixed(4)},${crop.y.toFixed(4)},${crop.w.toFixed(4)},${crop.h.toFixed(4)}`}
                style={{
                  left: `${crop.x * 100}%`,
                  top: `${crop.y * 100}%`,
                  width: `${crop.w * 100}%`,
                  height: `${crop.h * 100}%`,
                }}
                onPointerDown={(e) => startCropDrag('MOVE', e)}
                onPointerMove={moveCropDrag}
                onPointerUp={endCropDrag}
                onPointerCancel={endCropDrag}
              >
                <div className="mf-crop-grid" aria-hidden="true">
                  {Array.from({ length: 9 }, (_, i) => (
                    <div key={i} className="mf-crop-grid-cell" />
                  ))}
                </div>
                {CROP_HANDLES.map((h) => (
                  <button
                    key={h.id}
                    type="button"
                    aria-label={h.label}
                    data-testid={`crop-handle-${h.id.toLowerCase()}`}
                    className={`mf-crop-handle ${h.cls}`}
                    onPointerDown={(e) => startCropDrag(h.id, e)}
                    onPointerMove={moveCropDrag}
                    onPointerUp={endCropDrag}
                    onPointerCancel={endCropDrag}
                  />
                ))}
              </div>
            </div>
          )
        )}
      </div>

      {/* Controls */}
      <div
        className="mf-card-padded mf-flex-col"
        style={{ background: '#16181d', paddingBottom: 'calc(16px + var(--safe-area-inset-bottom))' }}
      >
        {isVideo && vidProbe ? (
          <>
            <div className="mf-flex-between">
              <span>
                {t('editor_trim')}: {formatDuration(trimStartMs)} – {formatDuration(trimEndMs)}
              </span>
              {remuxPlan?.keyframesAligned && (
                <span className="mf-badge mf-badge-live">
                  {t('editor_keyframes_aligned')} ({formatDuration(remuxPlan.actualStartMs)}–
                  {formatDuration(remuxPlan.actualEndMs)})
                </span>
              )}
            </div>
            {remuxPlan && !remuxPlan.valid && remuxPlan.error && (
              <div className="mf-text-error">{remuxPlan.error}</div>
            )}
            <div className="mf-flex-row">
              <input
                type="range"
                aria-label="Trim start"
                data-testid="trim-start-slider"
                className="mf-flex-1"
                min={0}
                max={Math.max(1000, trimEndMs - 1000)}
                step={500}
                value={trimStartMs}
                onChange={(e) => handleTrimStartChange(Number(e.target.value))}
              />
              <input
                type="range"
                aria-label="Trim end"
                data-testid="trim-end-slider"
                className="mf-flex-1"
                min={trimStartMs + 1000}
                max={vidProbe.durationMs}
                step={500}
                value={trimEndMs}
                onChange={(e) => handleTrimEndChange(Number(e.target.value))}
              />
            </div>

            {cutMiddle && (
              <div className="mf-flex-col" data-testid="cut-middle-controls">
                <div className="mf-flex-between">
                  <span className="mf-text-muted">
                    {t('cut_start')}: {formatDuration(cutStartMs)}
                  </span>
                  <span className="mf-text-muted">
                    {t('cut_end')}: {formatDuration(cutEndMs)}
                  </span>
                </div>
                <div className="mf-flex-row">
                  <input
                    type="range"
                    aria-label={t('cut_start')}
                    data-testid="cut-start-slider"
                    className="mf-flex-1"
                    min={trimStartMs}
                    max={Math.max(trimStartMs + 500, cutEndMs - 500)}
                    step={500}
                    value={cutStartMs}
                    onChange={(e) => {
                      const next = Number(e.target.value);
                      setCutStartMs(next);
                      seekVideoPreview(next);
                    }}
                  />
                  <input
                    type="range"
                    aria-label={t('cut_end')}
                    data-testid="cut-end-slider"
                    className="mf-flex-1"
                    min={Math.min(trimEndMs, cutStartMs + 500)}
                    max={trimEndMs}
                    step={500}
                    value={cutEndMs}
                    onChange={(e) => {
                      const next = Number(e.target.value);
                      setCutEndMs(next);
                      seekVideoPreview(next);
                    }}
                  />
                </div>
              </div>
            )}

            <div className="mf-chip-row">
              <button
                type="button"
                data-testid="cut-middle-toggle-btn"
                className={`mf-chip${cutMiddle ? ' mf-active' : ''}`}
                onClick={() => {
                  setCutMiddle((v) => {
                    const next = !v;
                    if (next) {
                      const span = Math.max(2000, trimEndMs - trimStartMs);
                      setCutStartMs(Math.round(trimStartMs + span * 0.3));
                      setCutEndMs(Math.round(trimStartMs + span * 0.6));
                    }
                    return next;
                  });
                }}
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
              <button type="button" className="mf-chip" onClick={handleRotate}>
                <RotateIcon size={15} />
                <span>{t('editor_rotate')}</span>
              </button>
            </div>
          </>
        ) : (
          <>
            <div className="mf-chip-row">
              {ASPECT_PRESETS.map((preset) => (
                <button
                  key={preset}
                  type="button"
                  data-testid={`aspect-preset-${preset}`}
                  className={`mf-chip${aspect === preset ? ' mf-active' : ''}`}
                  onClick={() => handleSelectAspect(preset)}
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
                data-testid="editor-rotate-btn"
                onClick={handleRotate}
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
                  setCrop({ ...FULL_CROP_RECT });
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
