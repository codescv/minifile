import { useEffect, useState } from 'react';
import {
  NEARBY_COPY_EN,
  nearbyEmptyState,
  type VfsPathString,
} from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import { BluetoothIcon, HotspotIcon, QrCodeIcon, SmartphoneIcon, WifiIcon } from './Icons.js';
import { BottomSheet } from './Primitives.js';

export function SendToDeviceSheet({
  paths,
  onClose,
}: {
  paths: readonly VfsPathString[] | null;
  onClose: () => void;
}) {
  const { platform, transferSnapshot, setModals, handleBridgeError, t } = useApp();
  const [manualAddress, setManualAddress] = useState('');
  const [busy, setBusy] = useState(false);

  const isOpen = Boolean(paths && paths.length > 0);
  useEffect(() => {
    if (!isOpen) return;
    void platform.transfer.setPeerBrowsingActive({ active: true }).catch(() => {});
    return () => {
      void platform.transfer.setPeerBrowsingActive({ active: false }).catch(() => {});
    };
  }, [isOpen, platform]);

  if (!paths || paths.length === 0) return null;

  const peers = transferSnapshot?.peers ?? [];
  const ble = transferSnapshot?.bleAvailability ?? 'READY';

  const handleSendToPeer = async (peerId: string) => {
    setBusy(true);
    try {
      await platform.transfer.sendPathsToPeer({ peerId, paths: [...paths] });
      onClose();
    } catch (err) {
      handleBridgeError(err);
    } finally {
      setBusy(false);
    }
  };

  const handleAddAndSend = async () => {
    if (!manualAddress.trim()) return;
    setBusy(true);
    try {
      const { peer } = await platform.transfer.addPeerByAddress({ rawAddress: manualAddress.trim() });
      setManualAddress('');
      await handleSendToPeer(peer.id);
    } catch (err) {
      handleBridgeError(err);
      setBusy(false);
    }
  };

  return (
    <BottomSheet
      open
      title={`${t('send')} (${paths.length})`}
      onClose={onClose}
      testId="send-to-device-sheet"
    >
      {/* Single-line Hotspot Direct & Scan QR buttons (NearbyStatusCopyTest invariant) */}
      <div className="mf-flex-row">
        <button
          type="button"
          className="mf-btn mf-btn-tonal mf-flex-1"
          data-testid="hotspot-direct-btn"
          onClick={() => {
            onClose();
            setModals((m) => ({ ...m, hotspotDirectOpen: true }));
          }}
        >
          <HotspotIcon size={18} />
          <span className="mf-truncate">{NEARBY_COPY_EN.HOTSPOT_DIRECT_LABEL}</span>
        </button>
        <button
          type="button"
          className="mf-btn mf-btn-outlined mf-flex-1"
          data-testid="scan-qr-btn"
          onClick={async () => {
            try {
              const res = await platform.transfer.scanQrCode({ title: NEARBY_COPY_EN.SCAN_QR_LABEL });
              if (res.status === 'SCANNED' && res.rawText) {
                await platform.transfer.handleQrPayload({ rawText: res.rawText });
                onClose();
              } else if (res.status === 'MANUAL') {
                onClose();
                setModals((m) => ({ ...m, qrManualFallbackOpen: true }));
              }
            } catch (err) {
              handleBridgeError(err);
            }
          }}
        >
          <QrCodeIcon size={18} />
          <span className="mf-truncate">{NEARBY_COPY_EN.SCAN_QR_LABEL}</span>
        </button>
      </div>

      {peers.length === 0 ? (
        <div className="mf-card mf-card-padded mf-text-muted">
          {nearbyEmptyState(ble, true)}
        </div>
      ) : (
        <div className="mf-card">
          {peers.map((peer) => (
            <button
              key={peer.id}
              type="button"
              className="mf-row"
              disabled={busy || peer.readOnly}
              onClick={() => void handleSendToPeer(peer.id)}
            >
              <span className="mf-row-leading">
                {peer.bleDirectOnly ? <BluetoothIcon size={18} /> : peer.isHotspotSubnet ? <HotspotIcon size={18} /> : <SmartphoneIcon size={18} />}
              </span>
              <div className="mf-row-body">
                <span className="mf-row-title">{peer.name}</span>
                <span className="mf-row-subtitle">
                  {peer.host}:{peer.port} · {peer.source}
                </span>
              </div>
              <WifiIcon size={16} />
            </button>
          ))}
        </div>
      )}

      <div className="mf-flex-row">
        <input
          className="mf-input mf-flex-1"
          placeholder={NEARBY_COPY_EN.ADD_PEER_PLACEHOLDER}
          value={manualAddress}
          onChange={(e) => setManualAddress(e.target.value)}
        />
        <button
          type="button"
          className="mf-btn mf-btn-primary mf-btn-sm"
          disabled={busy || !manualAddress.trim()}
          onClick={() => void handleAddAndSend()}
        >
          {t('send')}
        </button>
      </div>
    </BottomSheet>
  );
}
