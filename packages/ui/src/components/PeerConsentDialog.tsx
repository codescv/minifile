import { useEffect, useState } from 'react';
import { formatBytes, type BleLinkUiDto, type IncomingConsentDto } from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import { ModalDialog } from './Primitives.js';
import { QrCodeSvg } from './QrCodeSvg.js';

export function PeerConsentDialog({ consent }: { consent: IncomingConsentDto | null }) {
  const { platform, handleBridgeError, t } = useApp();
  const [remainingSec, setRemainingSec] = useState(consent?.expiresInSeconds ?? 0);

  useEffect(() => {
    if (!consent) return;
    setRemainingSec(Math.max(0, Math.floor(consent.expiresInSeconds)));
    const timer = setInterval(() => {
      setRemainingSec((s) => (s > 0 ? s - 1 : 0));
    }, 1000);
    return () => clearInterval(timer);
  }, [consent?.requestId, consent?.expiresInSeconds]);

  if (!consent) return null;

  const respond = (accept: boolean) => {
    void platform.transfer
      .respondToConsent({ requestId: consent.requestId, accept })
      .catch((err) => handleBridgeError(err));
  };

  return (
    <ModalDialog
      open
      title={consent.peerName}
      onClose={() => respond(false)}
      testId="peer-consent-dialog"
      footer={
        <>
          <button type="button" className="mf-btn mf-btn-outlined" onClick={() => respond(false)}>
            {t('decline')}
          </button>
          <button type="button" className="mf-btn mf-btn-primary" onClick={() => respond(true)}>
            {t('accept')}
          </button>
        </>
      }
    >
      <div>
        {t('peer_wants_to_send', consent.peerName, consent.fileCount, formatBytes(consent.totalBytes))}
      </div>
      <div className="mf-text-muted" data-testid="consent-countdown">
        {consent.channel}
        {consent.platform ? ` · ${consent.platform}` : ''} · {t('auto_declines_in', remainingSec)}
      </div>
    </ModalDialog>
  );
}

export function BleLinkDialog({ linkUi }: { linkUi: BleLinkUiDto | null }) {
  const { platform, handleBridgeError, t } = useApp();
  if (!linkUi) return null;

  const done = linkUi.canDismiss && !linkUi.canCancel;

  return (
    <ModalDialog
      open
      disableBackClose={!done}
      title={linkUi.peerName}
      onClose={() => {
        if (done) {
          void platform.transfer.dismissBleLinkUi().catch((err) => handleBridgeError(err));
        }
      }}
      testId="ble-link-dialog"
      footer={
        done ? (
          <button
            type="button"
            className="mf-btn mf-btn-primary"
            onClick={() =>
              void platform.transfer.dismissBleLinkUi().catch((err) => handleBridgeError(err))
            }
          >
            {t('close')}
          </button>
        ) : (
          <button
            type="button"
            className="mf-btn mf-btn-text"
            onClick={() =>
              void platform.transfer.cancelBleLink().catch((err) => handleBridgeError(err))
            }
          >
            {t('cancel')}
          </button>
        )
      }
    >
      <div className={linkUi.error ? 'mf-text-error' : ''}>
        {linkUi.error ?? linkUi.phase}
      </div>
      {typeof linkUi.progressFraction === 'number' && !done && (
        <div className="mf-progress-track">
          <div
            className="mf-progress-fill"
            style={{ width: `${Math.min(100, Math.max(0, Math.round(linkUi.progressFraction * 100)))}%` }}
          />
        </div>
      )}
      {linkUi.qrMatrix && (
        <div className="mf-flex-col" style={{ alignItems: 'center' }}>
          <QrCodeSvg matrix={linkUi.qrMatrix} sizePx={200} />
        </div>
      )}
    </ModalDialog>
  );
}
