import { useEffect, useState } from 'react';
import {
  displayNameOfVfsPath,
  guessMimeType,
  type StreamUrlResultDto,
  type VfsPathString,
} from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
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

export function MediaViewerScreen({
  paths,
  initialIndex,
  onClose,
}: {
  paths: readonly VfsPathString[];
  initialIndex: number;
  onClose: () => void;
}) {
  const { platform, capabilities, openOverlay, setModals, showSnackbar, t } = useApp();
  const [index, setIndex] = useState(Math.max(0, Math.min(paths.length - 1, initialIndex)));
  const [zoom, setZoom] = useState(1);
  const [stream, setStream] = useState<StreamUrlResultDto | null>(null);
  const [videoError, setVideoError] = useState(false);

  const currentPath = paths[index];
  const fileName = currentPath ? displayNameOfVfsPath(currentPath) : '';
  const mime = stream?.mimeType ?? guessMimeType(fileName);
  const isVideo = mime.startsWith('video/');
  const isAudio = mime.startsWith('audio/');

  useEffect(() => {
    if (!currentPath) return;
    let active = true;
    setZoom(1);
    setVideoError(false);
    const kind = isVideo || isAudio ? 'media' : 'image';
    void platform.vfs
      .createStreamUrl({ path: currentPath, kind })
      .then((res) => {
        if (active) setStream(res);
      })
      .catch(() => {
        if (active) setStream(null);
      });
    return () => {
      active = false;
    };
  }, [currentPath, isVideo, isAudio, platform]);

  if (!currentPath) return null;

  return (
    <div className="mf-overlay-screen mf-immersive" data-testid="media-viewer-screen">
      <header className="mf-topbar" style={{ background: 'rgba(0,0,0,0.68)', color: '#ffffff' }}>
        <button type="button" className="mf-icon-btn" onClick={onClose} aria-label={t('back')} style={{ color: '#ffffff' }}>
          <BackIcon />
        </button>
        <div className="mf-topbar-title">
          {fileName} ({index + 1}/{paths.length})
        </div>
        <div className="mf-topbar-actions">
          {!isVideo && !isAudio && (
            <>
              <button
                type="button"
                className="mf-icon-btn"
                aria-label={t('zoom_out')}
                style={{ color: '#ffffff' }}
                onClick={() => setZoom((z) => Math.max(1, Number((z - 0.5).toFixed(1))))}
              >
                <ZoomOutIcon />
              </button>
              <button
                type="button"
                className="mf-icon-btn"
                aria-label={t('zoom_in')}
                style={{ color: '#ffffff' }}
                onClick={() => setZoom((z) => Math.min(4, Number((z + 0.5).toFixed(1))))}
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
            onClick={() => void platform.vfs.openExternally({ path: currentPath, chooser: true })}
          >
            <OpenExternalIcon />
          </button>
        </div>
      </header>

      <div
        className="mf-flex-1"
        style={{
          display: 'flex',
          alignItems: 'center',
          justifyContent: 'center',
          overflow: 'hidden',
          position: 'relative',
          padding: 16,
        }}
        onDoubleClick={() => {
          if (!isVideo && !isAudio) setZoom((z) => (z > 1 ? 1 : 2.5));
        }}
      >
        {isVideo ? (
          capabilities.useNativeVideoPlayer || videoError || !platform.isNative ? (
            <div className="mf-flex-col" style={{ alignItems: 'center', textAlign: 'center', maxWidth: 420 }}>
              {stream && !platform.isNative && (
                <img
                  src={stream.url}
                  alt={fileName}
                  style={{ maxWidth: '100%', maxHeight: '55vh', borderRadius: 12 }}
                />
              )}
              {videoError && <span className="mf-text-muted">{t('video_playback_error')}</span>}
              <div className="mf-flex-row">
                <button
                  type="button"
                  className="mf-btn mf-btn-primary"
                  onClick={() => void platform.vfs.presentNativeVideoPlayer({ path: currentPath })}
                >
                  <PlayIcon size={16} />
                  <span>{t('native_video_player')}</span>
                </button>
                <button
                  type="button"
                  className="mf-btn mf-btn-outlined"
                  onClick={() => void platform.vfs.openExternally({ path: currentPath, chooser: true })}
                >
                  {t('open_with')}
                </button>
              </div>
            </div>
          ) : (
            <video
              key={stream?.url}
              src={stream?.url}
              controls
              playsInline
              style={{ maxWidth: '100%', maxHeight: '100%' }}
              onError={() => setVideoError(true)}
            />
          )
        ) : isAudio ? (
          <audio key={stream?.url} src={stream?.url} controls />
        ) : (
          stream && (
            <img
              src={stream.url}
              alt={fileName}
              style={{
                maxWidth: '100%',
                maxHeight: '100%',
                objectFit: 'contain',
                transform: `scale(${zoom})`,
                transition: 'transform 160ms ease',
              }}
            />
          )
        )}

        {paths.length > 1 && (
          <>
            <button
              type="button"
              className="mf-btn mf-btn-tonal mf-btn-sm"
              disabled={index === 0}
              style={{ position: 'absolute', left: 12 }}
              onClick={() => setIndex((i) => Math.max(0, i - 1))}
            >
              Prev
            </button>
            <button
              type="button"
              className="mf-btn mf-btn-tonal mf-btn-sm"
              disabled={index >= paths.length - 1}
              style={{ position: 'absolute', right: 12 }}
              onClick={() => setIndex((i) => Math.min(paths.length - 1, i + 1))}
            >
              Next
            </button>
          </>
        )}
      </div>

      <div className="mf-selection-bar" style={{ background: 'rgba(18,20,25,0.88)', borderColor: '#2b2e36' }}>
        <button
          type="button"
          className="mf-action-col"
          style={{ color: '#ffffff' }}
          onClick={() => setModals((m) => ({ ...m, sendToDevicePaths: [currentPath] }))}
        >
          <SendIcon size={19} />
          <span>{t('send')}</span>
        </button>
        <button
          type="button"
          className="mf-action-col"
          style={{ color: '#ffffff' }}
          onClick={() => void platform.vfs.shareItems({ paths: [currentPath] })}
        >
          <ShareIcon size={19} />
          <span>{t('share')}</span>
        </button>
        <button
          type="button"
          className="mf-action-col"
          style={{ color: '#ffffff' }}
          data-testid="media-viewer-edit-btn"
          onClick={() => openOverlay({ kind: 'MEDIA_EDITOR', path: currentPath })}
        >
          <EditIcon size={19} />
          <span>{t('edit')}</span>
        </button>
        <button
          type="button"
          className="mf-action-col mf-danger"
          onClick={async () => {
            await platform.gallery.deleteMediaItems({ paths: [currentPath] });
            showSnackbar(t('delete'));
            onClose();
          }}
        >
          <DeleteIcon size={19} />
          <span>{t('delete')}</span>
        </button>
      </div>
    </div>
  );
}
