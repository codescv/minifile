import { useEffect, useState } from 'react';
import { extractBridgeErrorInfo, useApp } from '../app/AppContext.js';
import { CopyIcon, HotspotIcon, SmartphoneIcon, VisibilityIcon, VisibilityOffIcon } from './Icons.js';
import { BottomSheet, SwitchControl } from './Primitives.js';
import { QrCodeSvg } from './QrCodeSvg.js';

export function HotspotDirectSheet({ open, onClose }: { open: boolean; onClose: () => void }) {
  const { platform, capabilities, transferSnapshot, showSnackbar, handleBridgeError, t } = useApp();
  const [filesOnlyQr, setFilesOnlyQr] = useState(false);
  const [qrTab, setQrTab] = useState<'WIFI' | 'FILES' | 'BROWSER'>('WIFI');
  // Pull-only password state: ALWAYS cleared on unmount / sheet close!
  const [revealedPassword, setRevealedPassword] = useState<string | null>(null);
  // iOS Personal Hotspot setup fields (cleared on submit/close)
  const [iosSsid, setIosSsid] = useState('');
  const [iosPassDraft, setIosPassDraft] = useState('');
  const [credError, setCredError] = useState<string | null>(null);
  const [startError, setStartError] = useState<string | null>(null);
  const [starting, setStarting] = useState(false);

  const hotspot = transferSnapshot?.hotspot;

  useEffect(() => {
    if (!open) {
      setRevealedPassword(null);
      setIosPassDraft('');
      setCredError(null);
      setStartError(null);
      setStarting(false);
      return;
    }
    setIosSsid(hotspot?.savedSsidOverride ?? '');
    void platform.transfer.setHotspotDirectPresented({ presented: true }).catch(() => {});
    return () => {
      setRevealedPassword(null);
      setIosPassDraft('');
      void platform.transfer.setHotspotDirectPresented({ presented: false }).catch(() => {});
    };
  }, [open, platform]);

  if (!open) return null;

  const isActive = hotspot?.status === 'ACTIVE';

  const handleRevealToggle = async () => {
    if (revealedPassword !== null) {
      setRevealedPassword(null);
      return;
    }
    try {
      const res = await platform.transfer.revealHotspotPassword({ source: 'HOST' });
      setRevealedPassword(res.password ?? '');
    } catch (err) {
      handleBridgeError(err);
    }
  };

  const handleStart = async () => {
    setStartError(null);
    setStarting(true);
    try {
      // P1-15: Request Android Nearby/Hotspot permissions before starting LOHS hotspot if needed
      if (
        capabilities.hasAndroidLohsHotspot &&
        transferSnapshot &&
        transferSnapshot.bleAvailability !== 'READY' &&
        transferSnapshot.bleAvailability !== 'UNSUPPORTED'
      ) {
        const permRes = await platform.transfer.requestNearbyPermissions();
        if (permRes.bleAvailability === 'NO_PERMISSION') {
          const msg = 'Nearby Wi-Fi / Location permission is required to start Hotspot Direct.';
          setStartError(msg);
          showSnackbar(msg);
          return;
        }
      }
      await platform.transfer.startHotspotDirect({ filesOnlyQr });
    } catch (err) {
      const info = extractBridgeErrorInfo(err);
      setStartError(info.message);
      handleBridgeError(err);
    } finally {
      setStarting(false);
    }
  };

  const handleStop = async () => {
    setRevealedPassword(null);
    try {
      await platform.transfer.stopHotspotDirect();
    } catch (err) {
      handleBridgeError(err);
    }
  };

  const handleSaveIosCreds = async () => {
    setCredError(null);
    try {
      const res = await platform.transfer.saveIosHotspotCredentials({
        ssid: iosSsid.trim(),
        password: iosPassDraft,
      });
      setIosPassDraft('');
      if (!res.ok) {
        setCredError(res.issue ?? 'Invalid credentials');
      } else {
        showSnackbar(t('save_credentials'));
      }
    } catch (err) {
      setCredError(extractBridgeErrorInfo(err).message);
    }
  };

  const errorText = startError || (hotspot?.status === 'ERROR' ? hotspot.error : null);

  return (
    <BottomSheet open title={t('hotspot_direct')} onClose={onClose} testId="hotspot-direct-sheet">
      {capabilities.hasIosPersonalHotspotSetup && (
        <div className="mf-card mf-card-padded mf-flex-col">
          <strong>{t('ios_hotspot_setup_title')}</strong>
          <span className="mf-text-muted">{t('ios_hotspot_setup_hint')}</span>
          <input
            className="mf-input"
            placeholder={t('wifi_name')}
            value={iosSsid}
            onChange={(e) => setIosSsid(e.target.value)}
          />
          <input
            className="mf-input"
            type="password"
            autoComplete="off"
            placeholder={hotspot?.hasSavedHotspotPassword ? '•••••••• (saved)' : t('wifi_password')}
            value={iosPassDraft}
            onChange={(e) => setIosPassDraft(e.target.value)}
          />
          {credError && <span className="mf-text-error">{credError}</span>}
          <div className="mf-flex-row">
            <button
              type="button"
              className="mf-btn mf-btn-tonal mf-btn-sm"
              onClick={() => void handleSaveIosCreds()}
            >
              {t('save_credentials')}
            </button>
            {hotspot?.hasSavedHotspotPassword && (
              <button
                type="button"
                className="mf-btn mf-btn-text mf-btn-sm"
                onClick={() =>
                  void platform.transfer
                    .clearIosHotspotPassword()
                    .catch((err) => handleBridgeError(err))
                }
              >
                {t('clear')}
              </button>
            )}
          </div>
        </div>
      )}

      {!isActive ? (
        <div className="mf-flex-col">
          <div className="mf-flex-between">
            <span>{t('files_only_qr')}</span>
            <SwitchControl
              checked={filesOnlyQr}
              onChange={setFilesOnlyQr}
              label={t('files_only_qr')}
            />
          </div>
          {errorText && (
            <div className="mf-banner mf-banner-warn" data-testid="hotspot-error-banner">
              <span>{errorText}</span>
            </div>
          )}
          <button
            type="button"
            className="mf-btn mf-btn-primary"
            disabled={starting}
            onClick={() => void handleStart()}
          >
            <HotspotIcon size={18} />
            <span>{t('start_hotspot')}</span>
          </button>
        </div>
      ) : (
        <div className="mf-flex-col">
          <div className="mf-segmented">
            <button
              type="button"
              className={`mf-segmented-btn${qrTab === 'WIFI' ? ' mf-active' : ''}`}
              onClick={() => setQrTab('WIFI')}
            >
              {t('wifi_qr_tab')}
            </button>
            <button
              type="button"
              className={`mf-segmented-btn${qrTab === 'FILES' ? ' mf-active' : ''}`}
              onClick={() => setQrTab('FILES')}
            >
              {t('files_qr_tab')}
            </button>
            <button
              type="button"
              className={`mf-segmented-btn${qrTab === 'BROWSER' ? ' mf-active' : ''}`}
              onClick={() => setQrTab('BROWSER')}
            >
              {t('browser_qr_tab')}
            </button>
          </div>

          <div className="mf-flex-row" style={{ justifyContent: 'center' }}>
            {qrTab === 'WIFI' && hotspot.wifiQrMatrix && (
              <QrCodeSvg matrix={hotspot.wifiQrMatrix} label="Hotspot Wi-Fi QR" />
            )}
            {qrTab === 'FILES' && hotspot.filesQrMatrix && (
              <QrCodeSvg matrix={hotspot.filesQrMatrix} label="Files Hotspot QR" />
            )}
            {qrTab === 'BROWSER' && hotspot.browserUrl && (
              <QrCodeSvg text={hotspot.browserUrl} label="Browser URL QR" />
            )}
          </div>

          <div className="mf-card mf-card-padded mf-flex-col">
            {hotspot.ssid && (
              <div className="mf-flex-between">
                <span className="mf-text-muted">{t('wifi_name')}</span>
                <strong className="mf-mono">{hotspot.ssid}</strong>
              </div>
            )}
            {hotspot.hasPassword && (
              <div className="mf-flex-between">
                <span className="mf-text-muted">{t('wifi_password')}</span>
                <div className="mf-flex-row">
                  <span className="mf-mono" data-testid="hotspot-password-value">
                    {revealedPassword !== null ? revealedPassword : '••••••••'}
                  </span>
                  <button
                    type="button"
                    className="mf-icon-btn"
                    aria-label={revealedPassword !== null ? t('hide_password') : t('show_password')}
                    onClick={() => void handleRevealToggle()}
                  >
                    {revealedPassword !== null ? <VisibilityOffIcon size={18} /> : <VisibilityIcon size={18} />}
                  </button>
                  <button
                    type="button"
                    className="mf-icon-btn"
                    aria-label={t('copy_password')}
                    onClick={() =>
                      void platform.transfer
                        .copyHotspotPassword({ source: 'HOST' })
                        .catch((err) => handleBridgeError(err))
                    }
                  >
                    <CopyIcon size={18} />
                  </button>
                </div>
              </div>
            )}
            {hotspot.browserUrl && (
              <div className="mf-flex-between">
                <span className="mf-text-muted">{t('browser_qr_tab')}</span>
                <span className="mf-mono">{hotspot.browserUrl}</span>
              </div>
            )}
          </div>

          <div className="mf-section-header">
            <h3 className="mf-section-label">{t('joined_devices')}</h3>
          </div>
          {hotspot.joinedPeers.length === 0 ? (
            <span className="mf-text-muted">{t('waiting_for_devices_join')}</span>
          ) : (
            <div className="mf-card">
              {hotspot.joinedPeers.map((peer) => (
                <div key={peer.id} className="mf-row">
                  <span className="mf-row-leading">
                    <SmartphoneIcon size={18} />
                  </span>
                  <div className="mf-row-body">
                    <span className="mf-row-title">{peer.name}</span>
                    <span className="mf-row-subtitle">{peer.host}</span>
                  </div>
                </div>
              ))}
            </div>
          )}

          <button type="button" className="mf-btn mf-btn-danger" onClick={() => void handleStop()}>
            {t('stop_hotspot')}
          </button>
        </div>
      )}
    </BottomSheet>
  );
}
