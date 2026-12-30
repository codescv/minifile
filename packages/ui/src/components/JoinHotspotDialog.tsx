import { useEffect, useState } from 'react';
import type { HotspotJoinStateDto } from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import { CopyIcon, VisibilityIcon, VisibilityOffIcon } from './Icons.js';
import { ModalDialog } from './Primitives.js';

export function JoinHotspotDialog({ joinState }: { joinState: HotspotJoinStateDto | null }) {
  const { platform, t } = useApp();
  const [revealedPass, setRevealedPass] = useState<string | null>(null);

  useEffect(() => {
    if (!joinState) setRevealedPass(null);
    return () => setRevealedPass(null);
  }, [joinState]);

  if (!joinState) return null;

  const isDone = joinState.status === 'CONNECTED' || joinState.status === 'FAILED';

  return (
    <ModalDialog
      open
      title={joinState.ssid ? `${t('join')} ${joinState.ssid}` : t('hotspot_direct')}
      onClose={() => {
        setRevealedPass(null);
        if (isDone) void platform.transfer.dismissJoinHotspot();
        else void platform.transfer.cancelJoinHotspot();
      }}
      testId="join-hotspot-dialog"
      footer={
        <>
          {joinState.canFallbackWifi && (
            <button
              type="button"
              className="mf-btn mf-btn-outlined mf-btn-sm"
              onClick={() => void platform.transfer.openSystemWifiSettings()}
            >
              {t('open_wifi_settings')}
            </button>
          )}
          <button
            type="button"
            className="mf-btn mf-btn-primary mf-btn-sm"
            onClick={() => {
              setRevealedPass(null);
              if (isDone) void platform.transfer.dismissJoinHotspot();
              else void platform.transfer.cancelJoinHotspot();
            }}
          >
            {isDone ? t('done') : t('cancel')}
          </button>
        </>
      }
    >
      <div>{joinState.message}</div>
      {joinState.hasPassword && (
        <div className="mf-card mf-card-padded mf-flex-between">
          <span className="mf-mono">{revealedPass ?? '••••••••'}</span>
          <div className="mf-flex-row">
            <button
              type="button"
              className="mf-icon-btn"
              aria-label={revealedPass ? t('hide_password') : t('show_password')}
              onClick={async () => {
                if (revealedPass !== null) {
                  setRevealedPass(null);
                } else {
                  const res = await platform.transfer.revealHotspotPassword({ source: 'JOIN' });
                  setRevealedPass(res.password ?? '');
                }
              }}
            >
              {revealedPass ? <VisibilityOffIcon size={18} /> : <VisibilityIcon size={18} />}
            </button>
            <button
              type="button"
              className="mf-icon-btn"
              aria-label={t('copy_password')}
              onClick={() => void platform.transfer.copyHotspotPassword({ source: 'JOIN' })}
            >
              <CopyIcon size={18} />
            </button>
          </div>
        </div>
      )}
    </ModalDialog>
  );
}
