import { useEffect, useRef, useState } from 'react';
import {
  displayNameOfVfsPath,
  guessMimeType,
  type StreamUrlResultDto,
  type VfsPathString,
} from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import { DeleteConfirmDialog } from '../components/FileDialogs.js';
import {
  BackIcon,
  DeleteIcon,
  EditIcon,
  OpenExternalIcon,
  PlayIcon,
  SendIcon,
  ShareIcon,
  ZoomInIcon,
  ZoomOutIcon,
} from '../components/Icons.js';

interface LoadedStream {
  readonly path: VfsPathString;
  readonly dto: StreamUrlResultDto;
}

export function MediaViewerScreen({
  paths,
  initialIndex,
  itemKinds,
  itemNames,
  onClose,
}: {
  paths: readonly VfsPathString[];
  initialIndex: number;
  itemKinds?: Readonly<Record<string, 'IMAGE' | 'VIDEO'>>;
  itemNames?: Readonly<Record<string, string>>;
  onClose: () => void;
}) {
  const {
    platform,
    capabilities,
    settings,
    openOverlay,
    syncMediaViewerIndex,
    setModals,
    showSnackbar,
    handleBridgeError,
    invalidateDirectory,
    t,
  } = useApp();

  const [index, setIndex] = useState(Math.max(0, Math.min(paths.length - 1, initialIndex)));
  const [zoom, setZoom] = useState(1);
  const [pan, setPan] = useState<{ x: number; y: number }>({ x: 0, y: 0 });
  const [loadedStream, setLoadedStream] = useState<LoadedStream | null>(null);
  const [resolvedNames, setResolvedNames] = useState<Record<string, string>>({});
  const [videoError, setVideoError] = useState(false);
  const [deleteConfirmOpen, setDeleteConfirmOpen] = useState(false);

  const pointersRef = useRef<Map<number, { x: number; y: number }>>(new Map());
  const pinchRef = useRef<{ dist: number; startZoom: number } | null>(null);
  const dragRef = useRef<{
    pointerId: number;
    startX: number;
    startY: number;
    startPanX: number;
    startPanY: number;
    mode: 'swipe' | 'pan';
  } | null>(null);
  // P1-4: Separate touch/pen double-tap handling from mouse onDoubleClick so touch never self-cancels
  const lastTouchTapRef = useRef<{ time: number; x: number; y: number } | null>(null);
  const lastTouchDoubleTapAtRef = useRef<number>(0);
  const lastPointerTypeRef = useRef<string>('mouse');

  const currentPath = paths[index];
  const displayTitle = currentPath
    ? (itemNames?.[currentPath] ?? resolvedNames[currentPath] ?? displayNameOfVfsPath(currentPath))
    : '';
  const knownKind = currentPath ? itemKinds?.[currentPath] : undefined;
  // Match loaded stream strictly to currentPath so Image->Video never reuses an old /image/ stream or mimeType!
  const stream = loadedStream && loadedStream.path === currentPath ? loadedStream.dto : null;
  const inferredMime = guessMimeType(displayTitle);
  const mime = stream?.mimeType ?? (knownKind === 'VIDEO' ? 'video/mp4' : inferredMime);
  const isVideo = knownKind === 'VIDEO' || mime.startsWith('video/');
  const isAudio = !isVideo && mime.startsWith('audio/');
  const initialRequestKind: 'media' | 'image' =
    knownKind === 'VIDEO' ||
    inferredMime.startsWith('video/') ||
    inferredMime.startsWith('audio/')
      ? 'media'
      : 'image';

  useEffect(() => {
    syncMediaViewerIndex(index);
  }, [index, syncMediaViewerIndex]);

  useEffect(() => {
    if (!currentPath) return;
    let active = true;
    // Atomically clear stream, zoom, pan, and videoError whenever currentPath changes
    setLoadedStream(null);
    setZoom(1);
    setPan({ x: 0, y: 0 });
    setVideoError(false);

    // P2-E: Resolve human filename for raw `ph:` asset paths when itemNames wasn't supplied
    if (currentPath.startsWith('ph:') && !itemNames?.[currentPath] && !resolvedNames[currentPath]) {
      void platform.vfs
        .stat({ path: currentPath })
        .then(({ node }) => {
          if (active && node?.name) {
            setResolvedNames((prev) => ({ ...prev, [currentPath]: node.name }));
          }
        })
        .catch(() => {});
    }

    const loadStream = async () => {
      try {
        const res = await platform.vfs.createStreamUrl({
          path: currentPath,
          kind: initialRequestKind,
        });
        if (!active) return;
        // P0-2: If an extensionless path (e.g. iOS `ph:` asset) returned video/audio MIME when
        // initially probed as `image`, immediately refetch as `media` so <video> NEVER gets an /image/ URL!
        if (
          initialRequestKind === 'image' &&
          (res.mimeType.startsWith('video/') || res.mimeType.startsWith('audio/'))
        ) {
          const mediaRes = await platform.vfs.createStreamUrl({
            path: currentPath,
            kind: 'media',
          });
          if (active) setLoadedStream({ path: currentPath, dto: mediaRes });
          return;
        }
        setLoadedStream({ path: currentPath, dto: res });
      } catch (err) {
        if (active) {
          setLoadedStream(null);
          handleBridgeError(err, { pathHint: currentPath });
        }
      }
    };

    void loadStream();
    return () => {
      active = false;
    };
  }, [currentPath, initialRequestKind, platform, handleBridgeError, itemNames]);

  if (!currentPath) return null;

  const setClampedZoom = (next: number) => {
    const clamped = Math.max(1, Math.min(4, Number(next.toFixed(2))));
    setZoom(clamped);
    if (clamped <= 1) {
      setPan({ x: 0, y: 0 });
    }
  };

  const clampPan = (x: number, y: number, z: number) => {
    const maxOffset = Math.max(0, (z - 1) * 220);
    return {
      x: Math.max(-maxOffset, Math.min(maxOffset, x)),
      y: Math.max(-maxOffset, Math.min(maxOffset, y)),
    };
  };

  const goPrev = () => setIndex((i) => Math.max(0, i - 1));
  const goNext = () => setIndex((i) => Math.min(paths.length - 1, i + 1));

  const handleStagePointerDown = (e: React.PointerEvent<HTMLDivElement>) => {
    if (e.button !== 0 && e.pointerType === 'mouse') return;
    if ((e.target as HTMLElement | null)?.closest('button, video, audio')) return;

    lastPointerTypeRef.current = e.pointerType || 'mouse';
    pointersRef.current.set(e.pointerId, { x: e.clientX, y: e.clientY });

    if (!isVideo && !isAudio && pointersRef.current.size === 2) {
      const pts = [...pointersRef.current.values()];
      const dist = Math.hypot(pts[0]!.x - pts[1]!.x, pts[0]!.y - pts[1]!.y);
      pinchRef.current = { dist: Math.max(1, dist), startZoom: zoom };
      dragRef.current = null;
      lastTouchTapRef.current = null;
      return;
    }

    if (pointersRef.current.size === 1) {
      if (!isVideo && !isAudio && e.pointerType !== 'mouse') {
        const now = Date.now();
        const prev = lastTouchTapRef.current;
        if (prev && now - prev.time < 300 && Math.hypot(e.clientX - prev.x, e.clientY - prev.y) < 44) {
          lastTouchTapRef.current = null;
          lastTouchDoubleTapAtRef.current = now;
          setClampedZoom(zoom > 1 ? 1 : 2.5);
          return;
        }
        lastTouchTapRef.current = { time: now, x: e.clientX, y: e.clientY };
      }
      dragRef.current = {
        pointerId: e.pointerId,
        startX: e.clientX,
        startY: e.clientY,
        startPanX: pan.x,
        startPanY: pan.y,
        mode: !isVideo && !isAudio && zoom > 1 ? 'pan' : 'swipe',
      };
    }
  };

  const handleStagePointerMove = (e: React.PointerEvent<HTMLDivElement>) => {
    if (!pointersRef.current.has(e.pointerId)) return;
    pointersRef.current.set(e.pointerId, { x: e.clientX, y: e.clientY });

    if (pinchRef.current && pointersRef.current.size === 2) {
      const pts = [...pointersRef.current.values()];
      const dist = Math.hypot(pts[0]!.x - pts[1]!.x, pts[0]!.y - pts[1]!.y);
      const scale = dist / pinchRef.current.dist;
      setClampedZoom(pinchRef.current.startZoom * scale);
      return;
    }

    const drag = dragRef.current;
    if (drag && drag.pointerId === e.pointerId && drag.mode === 'pan') {
      const dx = e.clientX - drag.startX;
      const dy = e.clientY - drag.startY;
      setPan(clampPan(drag.startPanX + dx, drag.startPanY + dy, zoom));
    }
  };

  const handleStagePointerUp = (e: React.PointerEvent<HTMLDivElement>) => {
    pointersRef.current.delete(e.pointerId);
    if (pointersRef.current.size < 2) {
      pinchRef.current = null;
    }
    const drag = dragRef.current;
    if (drag && drag.pointerId === e.pointerId) {
      dragRef.current = null;
      if (drag.mode === 'swipe' && paths.length > 1) {
        const dx = e.clientX - drag.startX;
        const dy = e.clientY - drag.startY;
        if (Math.abs(dx) >= 56 && Math.abs(dx) > Math.abs(dy) * 1.2) {
          if (dx < 0) goNext();
          else goPrev();
        }
      }
    }
  };

  // P0-1: On iOS, pass `ph:` directly to shareItems (native shareItems exports `ph:` with user settings).
  // On Android (and non-`ph:` local files), export first when Remove Location or Most Compatible is enabled.
  const handleShare = async () => {
    try {
      const isPhotoKitPath = currentPath.startsWith('ph:');
      const needsExport =
        !isPhotoKitPath &&
        (settings.galleryRemoveLocationOnExport ||
          settings.galleryExportFormat === 'MOST_COMPATIBLE');
      let pathsToShare: VfsPathString[] = [currentPath];
      if (needsExport) {
        const exported = await platform.gallery.prepareMediaForExport({
          requestId: `share-${Date.now()}`,
          paths: [currentPath],
          format: settings.galleryExportFormat,
          removeLocation: settings.galleryRemoveLocationOnExport,
          includeLivePhotoVideo: settings.galleryIncludeLivePhotoVideo,
        });
        pathsToShare = exported.preparedPaths;
      }
      await platform.vfs.shareItems({ paths: pathsToShare });
    } catch (err) {
      handleBridgeError(err, { pathHint: currentPath });
    }
  };

  const executeDelete = async () => {
    await platform.gallery.deleteMediaItems({ paths: [currentPath] });
    invalidateDirectory();
    showSnackbar(t('delete'));
    onClose();
  };

  const handleDeleteClick = () => {
    const isPhotoKitOnly = capabilities.hasPhotoKitLibrary && currentPath.startsWith('ph:');
    if (isPhotoKitOnly) {
      void executeDelete().catch((err) => handleBridgeError(err, { pathHint: currentPath }));
    } else {
      setDeleteConfirmOpen(true);
    }
  };

  const handleSend = async () => {
    try {
      const needsExport =
        settings.galleryRemoveLocationOnExport ||
        settings.galleryExportFormat === 'MOST_COMPATIBLE' ||
        (capabilities.hasLivePhotoVideoOption && settings.galleryIncludeLivePhotoVideo) ||
        currentPath.startsWith('ph:');
      if (needsExport) {
        const exported = await platform.gallery.prepareMediaForExport({
          requestId: `send-${Date.now()}`,
          paths: [currentPath],
          format: settings.galleryExportFormat,
          removeLocation: settings.galleryRemoveLocationOnExport,
          includeLivePhotoVideo: settings.galleryIncludeLivePhotoVideo,
        });
        setModals((m) => ({ ...m, sendToDevicePaths: exported.preparedPaths }));
      } else {
        setModals((m) => ({ ...m, sendToDevicePaths: [currentPath] }));
      }
    } catch (err) {
      handleBridgeError(err, { pathHint: currentPath });
    }
  };

  return (
    <div className="mf-overlay-screen mf-immersive" data-testid="media-viewer-screen">
      <header className="mf-topbar" style={{ background: 'rgba(0,0,0,0.68)', color: '#ffffff' }}>
        <button type="button" className="mf-icon-btn" onClick={onClose} aria-label={t('back')} style={{ color: '#ffffff' }}>
          <BackIcon />
        </button>
        <div className="mf-topbar-title" data-testid="media-viewer-title">
          {displayTitle} ({index + 1}/{paths.length})
        </div>
        <div className="mf-topbar-actions">
          {!isVideo && !isAudio && (
            <>
              <button
                type="button"
                className="mf-icon-btn"
                aria-label={t('zoom_out')}
                style={{ color: '#ffffff' }}
                onClick={() => setClampedZoom(zoom - 0.5)}
              >
                <ZoomOutIcon />
              </button>
              <button
                type="button"
                className="mf-icon-btn"
                aria-label={t('zoom_in')}
                style={{ color: '#ffffff' }}
                onClick={() => setClampedZoom(zoom + 0.5)}
              >
                <ZoomInIcon />
              </button>
            </>
          )}
          <button
            type="button"
            className="mf-icon-btn"
            aria-label={t('open_with')}
            style={{ color: '#ffffff' }}
            onClick={() =>
              void platform.vfs
                .openExternally({ path: currentPath, chooser: true })
                .catch((err) => handleBridgeError(err, { pathHint: currentPath }))
            }
          >
            <OpenExternalIcon />
          </button>
        </div>
      </header>

      <div
        className="mf-flex-1"
        data-testid="media-viewer-stage"
        data-zoom={String(zoom)}
        style={{
          display: 'flex',
          alignItems: 'center',
          justifyContent: 'center',
          overflow: 'hidden',
          position: 'relative',
          padding: 16,
          touchAction: 'none',
        }}
        onPointerDown={handleStagePointerDown}
        onPointerMove={handleStagePointerMove}
        onPointerUp={handleStagePointerUp}
        onPointerCancel={handleStagePointerUp}
        onDoubleClick={() => {
          // P1-4: Only run onDoubleClick for mouse; touch/pen double-tap is handled in pointerDown
          if (
            !isVideo &&
            !isAudio &&
            lastPointerTypeRef.current === 'mouse' &&
            Date.now() - lastTouchDoubleTapAtRef.current > 600
          ) {
            setClampedZoom(zoom > 1 ? 1 : 2.5);
          }
        }}
      >
        {isVideo ? (
          !stream ? (
            <div className="mf-text-muted">{t('refresh')}…</div>
          ) : capabilities.useNativeVideoPlayer ||
            (capabilities.platform === 'android' && stream.sizeBytes > 2_147_483_647) ||
            videoError ||
            !platform.isNative ? (
            <div className="mf-flex-col" style={{ alignItems: 'center', textAlign: 'center', maxWidth: 420 }}>
              {!platform.isNative && stream.url.startsWith('data:image/') && (
                <img
                  src={stream.url}
                  alt={displayTitle}
                  style={{ maxWidth: '100%', maxHeight: '55vh', borderRadius: 12 }}
                />
              )}
              {videoError && (
                <span className="mf-text-muted" data-testid="media-viewer-video-error">
                  {t('video_playback_error')}
                </span>
              )}
              <div className="mf-flex-row">
                <button
                  type="button"
                  className="mf-btn mf-btn-primary"
                  onClick={() =>
                    void platform.vfs
                      .presentNativeVideoPlayer({ path: currentPath })
                      .catch((err) => handleBridgeError(err, { pathHint: currentPath }))
                  }
                >
                  <PlayIcon size={16} />
                  <span>{t('native_video_player')}</span>
                </button>
                <button
                  type="button"
                  className="mf-btn mf-btn-outlined"
                  onClick={() =>
                    void platform.vfs
                      .openExternally({ path: currentPath, chooser: true })
                      .catch((err) => handleBridgeError(err, { pathHint: currentPath }))
                  }
                >
                  {t('open_with')}
                </button>
              </div>
            </div>
          ) : (
            <video
              key={`${currentPath}:${stream.url}`}
              data-testid="media-viewer-video"
              src={stream.url}
              controls
              playsInline
              style={{ maxWidth: '100%', maxHeight: '100%' }}
              onError={() => setVideoError(true)}
            />
          )
        ) : isAudio ? (
          stream ? (
            <audio key={`${currentPath}:${stream.url}`} src={stream.url} controls />
          ) : null
        ) : (
          stream && (
            <img
              data-testid="media-viewer-image"
              src={stream.url}
              alt={displayTitle}
              draggable={false}
              style={{
                maxWidth: '100%',
                maxHeight: '100%',
                objectFit: 'contain',
                transform: `translate3d(${pan.x}px, ${pan.y}px, 0) scale(${zoom})`,
                transition: dragRef.current ? 'none' : 'transform 160ms ease',
              }}
            />
          )
        )}

        {paths.length > 1 && (
          <>
            <button
              type="button"
              className="mf-btn mf-btn-tonal mf-btn-sm"
              data-testid="media-viewer-prev-btn"
              disabled={index === 0}
              style={{ position: 'absolute', left: 12 }}
              onClick={goPrev}
            >
              {t('prev')}
            </button>
            <button
              type="button"
              className="mf-btn mf-btn-tonal mf-btn-sm"
              data-testid="media-viewer-next-btn"
              disabled={index >= paths.length - 1}
              style={{ position: 'absolute', right: 12 }}
              onClick={goNext}
            >
              {t('next')}
            </button>
          </>
        )}
      </div>

      <div className="mf-selection-bar" style={{ background: 'rgba(18,20,25,0.88)', borderColor: '#2b2e36' }}>
        <button
          type="button"
          className="mf-action-col"
          style={{ color: '#ffffff' }}
          onClick={() => void handleSend()}
        >
          <SendIcon size={19} />
          <span>{t('send')}</span>
        </button>
        <button
          type="button"
          className="mf-action-col"
          style={{ color: '#ffffff' }}
          data-testid="media-viewer-share-btn"
          onClick={() => void handleShare()}
        >
          <ShareIcon size={19} />
          <span>{t('share')}</span>
        </button>
        <button
          type="button"
          className="mf-action-col"
          style={{ color: '#ffffff' }}
          data-testid="media-viewer-edit-btn"
          onClick={() =>
            openOverlay({
              kind: 'MEDIA_EDITOR',
              path: currentPath,
              mediaKind: isVideo ? 'VIDEO' : 'IMAGE',
              displayName: displayTitle,
            })
          }
        >
          <EditIcon size={19} />
          <span>{t('edit')}</span>
        </button>
        <button
          type="button"
          className="mf-action-col mf-danger"
          data-testid="media-viewer-delete-btn"
          onClick={handleDeleteClick}
        >
          <DeleteIcon size={19} />
          <span>{t('delete')}</span>
        </button>
      </div>

      <DeleteConfirmDialog
        open={deleteConfirmOpen}
        paths={[currentPath]}
        onClose={() => setDeleteConfirmOpen(false)}
        onConfirm={executeDelete}
      />
    </div>
  );
}
