import { useEffect, useState } from 'react';
import {
  NEARBY_COPY_EN,
  conflictPolicyDefaultLabel,
  nearbyHeaderStatus,
  transferEmptyState,
  type ConflictPolicy,
} from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import {
  BluetoothIcon,
  CopyIcon,
  ExpandLessIcon,
  ExpandMoreIcon,
  HotspotIcon,
  QrCodeIcon,
  RefreshIcon,
  SmartphoneIcon,
  VisibilityIcon,
  VisibilityOffIcon,
  WifiIcon,
} from '../components/Icons.js';
import { ModalDialog, OverflowMenu, SwitchControl, TopAppBar } from '../components/Primitives.js';
import { QrCodeSvg } from '../components/QrCodeSvg.js';

export function TransferScreen({ active }: { active: boolean }) {
  const {
    platform,
    capabilities,
    settings,
    transferSnapshot,
    setModals,
    updateSettings,
    showSnackbar,
    t,
  } = useApp();

  const [manualAddress, setManualAddress] = useState('');
  const [activityExpanded, setActivityExpanded] = useState(false);

  // Dialogs (all passwords kept in component-local state and cleared on close!)
  const [deviceNameOpen, setDeviceNameOpen] = useState(false);
  const [deviceNameDraft, setDeviceNameDraft] = useState(settings.peerDeviceName);
  const [conflictOpen, setConflictOpen] = useState(false);
  const [portDialog, setPortDialog] = useState<'http' | 'ftp' | null>(null);
  const [portDraft, setPortDraft] = useState('');
  const [ftpAuthOpen, setFtpAuthOpen] = useState(false);
  const [ftpAnonDraft, setFtpAnonDraft] = useState(settings.ftpAnonymous);
  const [ftpUserDraft, setFtpUserDraft] = useState(settings.ftpUsername);
  const [ftpPassDraft, setFtpPassDraft] = useState('');
  const [ftpPassRevealed, setFtpPassRevealed] = useState(false);
  const [httpPinOpen, setHttpPinOpen] = useState(false);
  const [httpPinDraft, setHttpPinDraft] = useState('');

  useEffect(() => {
    void platform.transfer.setPeerBrowsingActive({ active }).catch(() => {});
    return () => {
      if (active) {
        void platform.transfer.setPeerBrowsingActive({ active: false }).catch(() => {});
      }
    };
  }, [active, platform]);

  useEffect(() => {
    if (!ftpAuthOpen) {
      setFtpPassDraft('');
      setFtpPassRevealed(false);
    }
    return () => setFtpPassDraft('');
  }, [ftpAuthOpen]);

  useEffect(() => {
    if (!httpPinOpen) setHttpPinDraft('');
    return () => setHttpPinDraft('');
  }, [httpPinOpen]);

  const snap = transferSnapshot;
  const server = snap?.server;
  const peers = snap?.peers ?? [];
  const ble = snap?.bleAvailability ?? 'READY';
  const fileSharingOn = Boolean(server?.httpRunning || server?.ftpRunning);
  const sharedReadOnly = settings.httpReadOnly || settings.ftpReadOnly;
  const headerBadge = nearbyHeaderStatus(ble, Boolean(server?.httpRunning), sharedReadOnly);

  const handleAddPeer = async () => {
    if (!manualAddress.trim()) return;
    try {
      await platform.transfer.addPeerByAddress({ rawAddress: manualAddress.trim() });
      setManualAddress('');
    } catch (err) {
      showSnackbar(err instanceof Error ? err.message : String(err));
    }
  };

  return (
    <div className="mf-pager-page" data-testid="transfer-screen">
      <TopAppBar title={t('tab_transfer')} />

      <div className="mf-scroll">
        {/* 1. Nearby Devices */}
        <section className="mf-flex-col">
          <div className="mf-section-header">
            <h2 className="mf-section-label">{t('nearby_devices')}</h2>
            {headerBadge && (
              <span className="mf-badge">
                {headerBadge.bluetooth && <BluetoothIcon size={12} />}
                <span>{headerBadge.text}</span>
              </span>
            )}
          </div>
          <div className="mf-card mf-card-padded mf-flex-col">
            <div className="mf-flex-between">
              <strong>{t('discoverable')}</strong>
              <SwitchControl
                checked={settings.peerDiscoverable}
                onChange={(enabled) => void platform.transfer.setDiscoverable({ enabled })}
                label={t('discoverable')}
              />
            </div>

            {ble !== 'READY' && ble !== 'UNSUPPORTED' && (
              <div className="mf-banner">
                <span className="mf-flex-1">{snap?.bleBanner ?? ble}</span>
                <button
                  type="button"
                  className="mf-btn mf-btn-tonal mf-btn-sm"
                  onClick={() => void platform.transfer.requestNearbyPermissions()}
                >
                  {t('allow')}
                </button>
              </div>
            )}

            {/* Single-line Hotspot Direct & Scan QR buttons */}
            <div className="mf-flex-row">
              <button
                type="button"
                className="mf-btn mf-btn-tonal mf-flex-1"
                data-testid="hotspot-direct-btn"
                onClick={() => setModals((m) => ({ ...m, hotspotDirectOpen: true }))}
              >
                <HotspotIcon size={18} />
                <span className="mf-truncate">{NEARBY_COPY_EN.HOTSPOT_DIRECT_LABEL}</span>
              </button>
              <button
                type="button"
                className="mf-btn mf-btn-outlined mf-flex-1"
                data-testid="scan-qr-btn"
                onClick={async () => {
                  const res = await platform.transfer.scanQrCode({
                    title: NEARBY_COPY_EN.SCAN_QR_LABEL,
                  });
                  if (res.status === 'SCANNED' && res.rawText) {
                    const handled = await platform.transfer.handleQrPayload({ rawText: res.rawText });
                    if (handled.message) showSnackbar(handled.message);
                  } else if (res.status === 'MANUAL') {
                    setModals((m) => ({ ...m, qrManualFallbackOpen: true }));
                  }
                }}
              >
                <QrCodeIcon size={18} />
                <span className="mf-truncate">{NEARBY_COPY_EN.SCAN_QR_LABEL}</span>
              </button>
            </div>

            {peers.length === 0 ? (
              <div className="mf-text-muted">{transferEmptyState(settings.peerDiscoverable)}</div>
            ) : (
              <div>
                {peers.map((peer, idx) => (
                  <div key={peer.id}>
                    {idx > 0 && <hr className="mf-divider" />}
                    <div className="mf-row" data-testid={`peer-row-${peer.id}`}>
                      <span className="mf-row-leading">
                        {peer.bleDirectOnly ? <BluetoothIcon size={18} /> : <SmartphoneIcon size={18} />}
                      </span>
                      <div className="mf-row-body">
                        <span className="mf-row-title">{peer.name}</span>
                        <span className="mf-row-subtitle">
                          {peer.host}:{peer.port} · {peer.source}
                        </span>
                      </div>
                      <button
                        type="button"
                        className="mf-btn mf-btn-tonal mf-btn-sm"
                        onClick={() =>
                          void platform.transfer.pickAndSendToPeer({ peerId: peer.id, source: 'FILES' })
                        }
                      >
                        {t('send')}
                      </button>
                      <OverflowMenu
                        items={[
                          {
                            id: 'send-photos',
                            label: t('photos_and_videos'),
                            onClick: () =>
                              void platform.transfer.pickAndSendToPeer({
                                peerId: peer.id,
                                source: 'PHOTOS',
                              }),
                          },
                          {
                            id: 'forget',
                            label: t('forget_device'),
                            danger: true,
                            onClick: () => void platform.transfer.forgetPeer({ peerId: peer.id }),
                          },
                        ]}
                      />
                    </div>
                  </div>
                ))}
              </div>
            )}

            <div className="mf-flex-row">
              <input
                className="mf-input mf-flex-1"
                placeholder={NEARBY_COPY_EN.ADD_PEER_PLACEHOLDER}
                value={manualAddress}
                onChange={(e) => setManualAddress(e.target.value)}
                onKeyDown={(e) => {
                  if (e.key === 'Enter') void handleAddPeer();
                }}
              />
              <button
                type="button"
                className="mf-btn mf-btn-outlined mf-btn-sm"
                onClick={() => void handleAddPeer()}
              >
                {t('add')}
              </button>
              <button
                type="button"
                className="mf-icon-btn"
                aria-label={t('scan_this_network')}
                onClick={() => void platform.transfer.scanSubnet()}
              >
                <RefreshIcon size={18} />
              </button>
            </div>
          </div>
        </section>

        {/* 2. Unified HTTP & FTP Server */}
        <section className="mf-flex-col">
          <div className="mf-section-header">
            <h2 className="mf-section-label">{t('file_server_title')}</h2>
            {fileSharingOn && (
              <span className="mf-badge mf-badge-live">
                <WifiIcon size={12} />
                <span>{t('file_server_running')}</span>
              </span>
            )}
          </div>
          <div className="mf-card mf-card-padded mf-flex-col">
            <div className="mf-flex-between">
              <div className="mf-flex-col">
                <strong>{t('file_server_title')}</strong>
                <span className="mf-text-muted">
                  {fileSharingOn
                    ? `${server?.activeInterfaceBadge ?? 'Wi-Fi'} · HTTP :${server?.httpBoundPort ?? settings.httpPort} · FTP :${settings.ftpPort}`
                    : t('file_server_stopped')}
                </span>
              </div>
              <SwitchControl
                checked={fileSharingOn}
                onChange={(enabled) => void platform.transfer.setFileSharingEnabled({ enabled })}
                label={t('file_server_title')}
              />
            </div>

            {fileSharingOn && server && (
              <div className="mf-flex-col" data-testid="server-running-details">
                {server.httpUrls[0] && (
                  <div className="mf-flex-row" style={{ justifyContent: 'center' }}>
                    <QrCodeSvg text={server.httpUrls[0]} sizePx={168} label="HTTP Server QR" />
                  </div>
                )}
                {server.httpUrls.map((url) => (
                  <div key={url} className="mf-flex-between">
                    <span className="mf-mono mf-truncate">{url}</span>
                    <button
                      type="button"
                      className="mf-btn mf-btn-text mf-btn-sm"
                      onClick={() => {
                        void platform.system.copyToClipboard({ text: url, label: 'HTTP URL' });
                        showSnackbar(t('copied'));
                      }}
                    >
                      <CopyIcon size={14} />
                      <span>{t('copy_url')}</span>
                    </button>
                  </div>
                ))}
                {server.ftpUrls.map((url) => (
                  <div key={url} className="mf-flex-between">
                    <span className="mf-mono mf-truncate">{url}</span>
                    <button
                      type="button"
                      className="mf-btn mf-btn-text mf-btn-sm"
                      onClick={() => {
                        void platform.system.copyToClipboard({ text: url, label: 'FTP URL' });
                        showSnackbar(t('copied'));
                      }}
                    >
                      <CopyIcon size={14} />
                      <span>{t('copy_ftp_address')}</span>
                    </button>
                  </div>
                ))}
              </div>
            )}

            <hr className="mf-divider" />

            <div className="mf-flex-between">
              <span>{t('read_only')}</span>
              <SwitchControl
                checked={sharedReadOnly}
                onChange={(v) => void updateSettings({ httpReadOnly: v, ftpReadOnly: v })}
                label={t('read_only')}
              />
            </div>

            <div className="mf-flex-between">
              <span>{t('http_port')}</span>
              <button
                type="button"
                className="mf-btn mf-btn-text mf-btn-sm mf-mono"
                onClick={() => {
                  setPortDraft(String(settings.httpPort));
                  setPortDialog('http');
                }}
              >
                {settings.httpPort}
              </button>
            </div>

            {capabilities.hasHttpPinAuth && (
              <div className="mf-flex-between" data-testid="http-pin-row">
                <span>{t('http_pin')}</span>
                <button
                  type="button"
                  className="mf-btn mf-btn-text mf-btn-sm"
                  onClick={() => setHttpPinOpen(true)}
                >
                  {settings.hasHttpPin ? t('http_pin_set') : t('http_pin_none')}
                </button>
              </div>
            )}

            <div className="mf-flex-between">
              <span>{t('ftp_port')}</span>
              <button
                type="button"
                className="mf-btn mf-btn-text mf-btn-sm mf-mono"
                onClick={() => {
                  setPortDraft(String(settings.ftpPort));
                  setPortDialog('ftp');
                }}
              >
                {settings.ftpPort}
              </button>
            </div>

            <div className="mf-flex-between">
              <span>{t('ftp_auth')}</span>
              <button
                type="button"
                className="mf-btn mf-btn-text mf-btn-sm"
                onClick={() => {
                  setFtpAnonDraft(settings.ftpAnonymous);
                  setFtpUserDraft(settings.ftpUsername);
                  setFtpAuthOpen(true);
                }}
              >
                {settings.ftpAnonymous ? t('ftp_anon') : settings.ftpUsername}
              </button>
            </div>
          </div>
        </section>

        {/* 3. Transfer Settings */}
        <section className="mf-flex-col">
          <div className="mf-section-header">
            <h2 className="mf-section-label">{t('transfer_settings')}</h2>
          </div>
          <div className="mf-card mf-card-padded mf-flex-col">
            <div className="mf-flex-between">
              <span>{t('device_name')}</span>
              <button
                type="button"
                className="mf-btn mf-btn-text mf-btn-sm"
                onClick={() => {
                  setDeviceNameDraft(settings.peerDeviceName);
                  setDeviceNameOpen(true);
                }}
              >
                {settings.peerDeviceName}
              </button>
            </div>
            <div className="mf-flex-between">
              <span>{t('when_file_exists')}</span>
              <button
                type="button"
                className="mf-btn mf-btn-text mf-btn-sm"
                onClick={() => setConflictOpen(true)}
              >
                {conflictPolicyDefaultLabel(settings.peerConflictPolicy)}
              </button>
            </div>
            <div className="mf-flex-between">
              <span>{t('require_approval')}</span>
              <SwitchControl
                checked={settings.peerConfirmReceive}
                onChange={(v) => void updateSettings({ peerConfirmReceive: v })}
                label={t('require_approval')}
              />
            </div>
          </div>
        </section>

        {/* 4. Collapsible Activity Log (100 rows max) */}
        <section className="mf-flex-col">
          <div className="mf-section-header">
            <button
              type="button"
              className="mf-btn mf-btn-text mf-btn-sm"
              onClick={() => setActivityExpanded((v) => !v)}
            >
              <span>
                {t('activity')} ({snap?.activityLog.length ?? 0})
              </span>
              {activityExpanded ? <ExpandLessIcon size={16} /> : <ExpandMoreIcon size={16} />}
            </button>
            {(snap?.activityLog.length ?? 0) > 0 && (
              <button
                type="button"
                className="mf-btn mf-btn-text mf-btn-sm"
                onClick={() => void platform.transfer.clearActivityLog()}
              >
                {t('clear')}
              </button>
            )}
          </div>
          {activityExpanded && (
            <div className="mf-card mf-card-padded mf-flex-col">
              {(snap?.activityLog ?? []).slice(0, 100).map((row) => (
                <div key={row.id} className="mf-mono mf-text-muted">
                  {row.formattedTime} [{row.protocol}] {row.clientIp} · {row.summary}
                </div>
              ))}
            </div>
          )}
        </section>
      </div>

      {/* Modals */}
      <ModalDialog
        open={deviceNameOpen}
        title={t('device_name')}
        onClose={() => setDeviceNameOpen(false)}
        footer={
          <>
            <button type="button" className="mf-btn mf-btn-text" onClick={() => setDeviceNameOpen(false)}>
              {t('cancel')}
            </button>
            <button
              type="button"
              className="mf-btn mf-btn-primary"
              onClick={async () => {
                if (deviceNameDraft.trim()) {
                  await updateSettings({ peerDeviceName: deviceNameDraft.trim() });
                }
                setDeviceNameOpen(false);
              }}
            >
              {t('save')}
            </button>
          </>
        }
      >
        <input
          className="mf-input"
          value={deviceNameDraft}
          onChange={(e) => setDeviceNameDraft(e.target.value)}
        />
      </ModalDialog>

      <ModalDialog open={conflictOpen} title={t('when_file_exists')} onClose={() => setConflictOpen(false)}>
        <div className="mf-segmented">
          {(['RENAME', 'OVERWRITE', 'SKIP'] as ConflictPolicy[]).map((pol) => (
            <button
              key={pol}
              type="button"
              className={`mf-segmented-btn${settings.peerConflictPolicy === pol ? ' mf-active' : ''}`}
              onClick={async () => {
                await updateSettings({ peerConflictPolicy: pol });
                setConflictOpen(false);
              }}
            >
              {pol === 'RENAME' ? t('rename') : pol === 'OVERWRITE' ? t('overwrite') : t('skip')}
            </button>
          ))}
        </div>
      </ModalDialog>

      <ModalDialog
        open={Boolean(portDialog)}
        title={portDialog === 'http' ? t('http_port') : t('ftp_port')}
        onClose={() => setPortDialog(null)}
        footer={
          <>
            <button type="button" className="mf-btn mf-btn-text" onClick={() => setPortDialog(null)}>
              {t('cancel')}
            </button>
            <button
              type="button"
              className="mf-btn mf-btn-primary"
              onClick={async () => {
                const n = Number(portDraft);
                if (Number.isInteger(n) && n >= 1024 && n <= 65535) {
                  await updateSettings(portDialog === 'http' ? { httpPort: n } : { ftpPort: n });
                  setPortDialog(null);
                }
              }}
            >
              {t('save')}
            </button>
          </>
        }
      >
        <input
          className="mf-input mf-mono"
          inputMode="numeric"
          value={portDraft}
          onChange={(e) => setPortDraft(e.target.value)}
        />
      </ModalDialog>

      <ModalDialog
        open={ftpAuthOpen}
        title={t('ftp_auth')}
        onClose={() => setFtpAuthOpen(false)}
        footer={
          <>
            <button type="button" className="mf-btn mf-btn-text" onClick={() => setFtpAuthOpen(false)}>
              {t('cancel')}
            </button>
            <button
              type="button"
              className="mf-btn mf-btn-primary"
              onClick={async () => {
                await updateSettings(
                  { ftpAnonymous: ftpAnonDraft, ftpUsername: ftpUserDraft.trim() || 'minifile' },
                  ftpPassDraft ? { ftpPassword: ftpPassDraft } : undefined,
                );
                setFtpPassDraft('');
                setFtpAuthOpen(false);
              }}
            >
              {t('save')}
            </button>
          </>
        }
      >
        <div className="mf-flex-between">
          <span>{t('anonymous_login')}</span>
          <SwitchControl
            checked={ftpAnonDraft}
            onChange={setFtpAnonDraft}
            label={t('anonymous_login')}
          />
        </div>
        {!ftpAnonDraft && (
          <>
            <label className="mf-field">
              <span className="mf-field-label">{t('username')}</span>
              <input
                className="mf-input"
                value={ftpUserDraft}
                onChange={(e) => setFtpUserDraft(e.target.value)}
              />
            </label>
            <div className="mf-flex-row">
              <input
                className="mf-input mf-flex-1"
                type={ftpPassRevealed ? 'text' : 'password'}
                autoComplete="off"
                placeholder={settings.hasFtpPassword ? '•••••••• (saved)' : t('password')}
                value={ftpPassDraft}
                onChange={(e) => setFtpPassDraft(e.target.value)}
              />
              <button
                type="button"
                className="mf-icon-btn"
                aria-label={ftpPassRevealed ? t('hide_password') : t('show_password')}
                onClick={async () => {
                  if (ftpPassRevealed) {
                    setFtpPassRevealed(false);
                  } else {
                    if (!ftpPassDraft && settings.hasFtpPassword) {
                      const res = await platform.system.revealLocalFtpPassword();
                      setFtpPassDraft(res.password);
                    }
                    setFtpPassRevealed(true);
                  }
                }}
              >
                {ftpPassRevealed ? <VisibilityOffIcon size={18} /> : <VisibilityIcon size={18} />}
              </button>
            </div>
          </>
        )}
      </ModalDialog>

      <ModalDialog
        open={httpPinOpen}
        title={t('http_pin')}
        onClose={() => setHttpPinOpen(false)}
        footer={
          <>
            {settings.hasHttpPin && (
              <button
                type="button"
                className="mf-btn mf-btn-text"
                onClick={async () => {
                  await updateSettings({}, { clearHttpPin: true });
                  setHttpPinOpen(false);
                }}
              >
                {t('clear')}
              </button>
            )}
            <button
              type="button"
              className="mf-btn mf-btn-primary"
              onClick={async () => {
                if (httpPinDraft.trim()) {
                  await updateSettings({}, { httpPin: httpPinDraft.trim() });
                }
                setHttpPinDraft('');
                setHttpPinOpen(false);
              }}
            >
              {t('save')}
            </button>
          </>
        }
      >
        <input
          className="mf-input mf-mono"
          type="password"
          autoComplete="off"
          placeholder="4-8 digit PIN"
          value={httpPinDraft}
          onChange={(e) => setHttpPinDraft(e.target.value)}
        />
      </ModalDialog>
    </div>
  );
}
