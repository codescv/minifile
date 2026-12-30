import { formatBytes, type IncomingConsentDto } from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import { ModalDialog } from './Primitives.js';

export function PeerConsentDialog({ consent }: { consent: IncomingConsentDto | null }) {
  const { platform, t } = useApp();
  if (!consent) return null;

  return (
    <ModalDialog
      open
      title={consent.peerName}
      onClose={() => void platform.transfer.respondToConsent({ requestId: consent.requestId, accept: false })}
      testId="peer-consent-dialog"
      footer={
        <>
          <button
            type="button"
            className="mf-btn mf-btn-outlined"
            onClick={() =>
              void platform.transfer.respondToConsent({ requestId: consent.requestId, accept: false })
            }
          >
            {t('decline')}
          </button>
          <button
            type="button"
            className="mf-btn mf-btn-primary"
            onClick={() =>
              void platform.transfer.respondToConsent({ requestId: consent.requestId, accept: true })
            }
          >
            {t('accept')}
          </button>
        </>
      }
    >
      <div>
        {t('peer_wants_to_send', consent.peerName, consent.fileCount, formatBytes(consent.totalBytes))}
      </div>
      <div className="mf-text-muted">
        {consent.channel}
        {consent.platform ? ` · ${consent.platform}` : ''} ·{' '}
        {t('auto_declines_in', consent.expiresInSeconds)}
      </div>
    </ModalDialog>
  );
}
