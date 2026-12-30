import { useEffect, useState } from 'react';
import { useApp } from '../app/AppContext.js';
import { ModalDialog } from './Primitives.js';

export function QrManualFallbackDialog({ open, onClose }: { open: boolean; onClose: () => void }) {
  const { platform, showSnackbar, handleBridgeError, t } = useApp();
  const [mode, setMode] = useState<'ADDRESS' | 'WIFI'>('ADDRESS');
  const [rawText, setRawText] = useState('');
  const [ssid, setSsid] = useState('');
  const [wifiPass, setWifiPass] = useState('');

  useEffect(() => {
    if (!open) {
      setRawText('');
      setSsid('');
      setWifiPass('');
    }
    return () => setWifiPass('');
  }, [open]);

  const handleSubmit = async () => {
    const payload =
      mode === 'ADDRESS'
        ? rawText.trim()
        : `WIFI:T:${wifiPass ? 'WPA' : 'nopass'};S:${ssid.trim()};P:${wifiPass};;`;
    if (!payload) return;
    setWifiPass('');
    try {
      const res = await platform.transfer.handleQrPayload({ rawText: payload });
      if (res.message) showSnackbar(res.message);
      onClose();
    } catch (err) {
      handleBridgeError(err);
    }
  };

  return (
    <ModalDialog
      open={open}
      title={t('enter_manually')}
      onClose={onClose}
      testId="qr-manual-fallback-dialog"
      footer={
        <>
          <button type="button" className="mf-btn mf-btn-text" onClick={onClose}>
            {t('cancel')}
          </button>
          <button type="button" className="mf-btn mf-btn-primary" onClick={() => void handleSubmit()}>
            {t('connect')}
          </button>
        </>
      }
    >
      <div className="mf-segmented">
        <button
          type="button"
          className={`mf-segmented-btn${mode === 'ADDRESS' ? ' mf-active' : ''}`}
          onClick={() => setMode('ADDRESS')}
        >
          {t('add_by_address')}
        </button>
        <button
          type="button"
          className={`mf-segmented-btn${mode === 'WIFI' ? ' mf-active' : ''}`}
          onClick={() => setMode('WIFI')}
        >
          {t('wifi_qr_tab')}
        </button>
      </div>

      {mode === 'ADDRESS' ? (
        <label className="mf-field">
          <span className="mf-field-label">URL / IP / QR payload</span>
          <input
            className="mf-input mf-mono"
            placeholder="http://192.168.1.42:8080"
            value={rawText}
            onChange={(e) => setRawText(e.target.value)}
            autoFocus
          />
        </label>
      ) : (
        <>
          <label className="mf-field">
            <span className="mf-field-label">{t('wifi_name')}</span>
            <input className="mf-input" value={ssid} onChange={(e) => setSsid(e.target.value)} />
          </label>
          <label className="mf-field">
            <span className="mf-field-label">{t('wifi_password')}</span>
            <input
              className="mf-input"
              type="password"
              autoComplete="off"
              value={wifiPass}
              onChange={(e) => setWifiPass(e.target.value)}
            />
          </label>
        </>
      )}
    </ModalDialog>
  );
}
