import { useEffect, useState } from 'react';
import type {
  GDriveSignInStateDto,
  ICloudRegion,
  ICloudSignInStateDto,
  ServerBookmarkDto,
  ServerBookmarkKind,
} from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import { ModalDialog, SwitchControl } from './Primitives.js';

export function ServerDialog({
  open,
  editing,
  onClose,
}: {
  open: boolean;
  editing: ServerBookmarkDto | null;
  onClose: () => void;
}) {
  const {
    platform,
    capabilities,
    hasGoogleAccountAuth,
    defaultGDriveClientId,
    refreshServers,
    showSnackbar,
    t,
  } = useApp();

  const [tab, setTab] = useState<ServerBookmarkKind>('ftp');

  // FTP local state (passwords cleared on submit/close/unmount)
  const [ftpName, setFtpName] = useState('');
  const [ftpHost, setFtpHost] = useState('');
  const [ftpPort, setFtpPort] = useState('2121');
  const [ftpAnon, setFtpAnon] = useState(true);
  const [ftpUser, setFtpUser] = useState('');
  const [ftpPass, setFtpPass] = useState('');
  const [ftpPath, setFtpPath] = useState('/');
  const [ftpUtf8, setFtpUtf8] = useState(true);
  const [ftpTestStatus, setFtpTestStatus] = useState<string | null>(null);

  // Google Drive local state
  const [gdName, setGdName] = useState('');
  const [gdPath, setGdPath] = useState('/');
  const [gdMode, setGdMode] = useState<'ACCOUNT' | 'BROWSER' | 'TOKEN'>('BROWSER');
  const [gdClientId, setGdClientId] = useState('');
  const [gdClientSecret, setGdClientSecret] = useState('');
  const [gdRawToken, setGdRawToken] = useState('');
  const [gdShowSetupHelp, setGdShowSetupHelp] = useState(false);
  const [gdState, setGdState] = useState<GDriveSignInStateDto>({ phase: 'IDLE' });

  // iCloud local state
  const [icName, setIcName] = useState('');
  const [icAppleId, setIcAppleId] = useState('');
  const [icPassword, setIcPassword] = useState('');
  const [icRegion, setIcRegion] = useState<ICloudRegion>('AUTO');
  const [ic2faCode, setIc2faCode] = useState('');
  const [icState, setIcState] = useState<ICloudSignInStateDto>({ phase: 'IDLE' });

  const [error, setError] = useState<string | null>(null);

  const clearSecrets = () => {
    setFtpPass('');
    setGdClientSecret('');
    setGdRawToken('');
    setIcPassword('');
    setIc2faCode('');
  };

  useEffect(() => {
    if (!open) {
      clearSecrets();
      return;
    }
    setError(null);
    setFtpTestStatus(null);
    setGdState({ phase: 'IDLE' });
    setIcState({ phase: 'IDLE' });
    if (editing) {
      setTab(editing.kind);
      if (editing.kind === 'ftp') {
        setFtpName(editing.name);
        setFtpHost(editing.host ?? '');
        setFtpPort(String(editing.port ?? 2121));
        setFtpAnon(editing.anonymous ?? true);
        setFtpUser(editing.username ?? '');
        setFtpPath(editing.initialPath ?? '/');
        setFtpUtf8(editing.useUTF8 ?? true);
      } else if (editing.kind === 'gdrive') {
        setGdName(editing.name);
        setGdPath(editing.initialPath ?? '/');
        setGdClientId(editing.clientId ?? defaultGDriveClientId);
      } else if (editing.kind === 'icloud') {
        setIcName(editing.name);
        setIcAppleId(editing.appleId ?? '');
        setIcRegion(editing.region ?? 'AUTO');
      }
    } else {
      setTab('ftp');
      setFtpName('');
      setFtpHost('');
      setFtpPort('2121');
      setFtpAnon(true);
      setFtpUser('');
      setFtpPath('/');
      setFtpUtf8(true);
      setGdName('');
      setGdPath('/');
      setGdMode(hasGoogleAccountAuth ? 'ACCOUNT' : 'BROWSER');
      setGdClientId(defaultGDriveClientId);
      setIcName('');
      setIcAppleId('');
      setIcRegion('AUTO');
    }
    return () => {
      clearSecrets();
    };
  }, [open, editing, defaultGDriveClientId, hasGoogleAccountAuth]);

  useEffect(() => {
    if (!open) return;
    const h1 = platform.vfs.addListener('gdriveSignInState', ({ state }) => setGdState(state));
    const h2 = platform.vfs.addListener('icloudSignInState', ({ state }) => setIcState(state));
    return () => {
      void h1.then((h) => h.remove());
      void h2.then((h) => h.remove());
    };
  }, [open, platform]);

  const handleClose = () => {
    clearSecrets();
    onClose();
  };

  const handleTestFtp = async () => {
    setError(null);
    const portNum = Number(ftpPort) || 2121;
    const res = await platform.vfs.testFtpConnection({
      host: ftpHost.trim(),
      port: portNum,
      anonymous: ftpAnon,
      username: ftpUser.trim(),
      ...(ftpPass ? { password: ftpPass } : {}),
      initialPath: ftpPath.trim() || '/',
      useUTF8: ftpUtf8,
      ...(editing?.kind === 'ftp' ? { existingId: editing.id } : {}),
    });
    if (res.ok) {
      setFtpTestStatus(res.welcomeBanner ?? t('connection_ok'));
    } else {
      setError(res.error ?? 'Connection failed');
    }
  };

  const handleSaveFtp = async () => {
    const portNum = Number(ftpPort);
    if (!ftpHost.trim()) {
      setError('Enter a valid host or IP');
      return;
    }
    if (!Number.isInteger(portNum) || portNum < 1 || portNum > 65535) {
      setError('Port must be 1..65535');
      return;
    }
    await platform.vfs.saveFtpServer({
      ...(editing?.kind === 'ftp' ? { id: editing.id } : {}),
      name: ftpName.trim() || ftpHost.trim(),
      host: ftpHost.trim(),
      port: portNum,
      anonymous: ftpAnon,
      username: ftpUser.trim(),
      ...(ftpPass ? { password: ftpPass } : {}),
      initialPath: ftpPath.trim() || '/',
      useUTF8: ftpUtf8,
    });
    clearSecrets();
    await refreshServers();
    showSnackbar(editing ? t('edit_ftp_server') : t('ftp_server'));
    onClose();
  };

  const handleGDriveSubmit = async () => {
    setError(null);
    try {
      if (editing?.kind === 'gdrive') {
        await platform.vfs.updateGDriveMetadata({
          id: editing.id,
          name: gdName.trim() || editing.name,
          initialPath: gdPath.trim() || '/',
        });
      } else if (gdMode === 'ACCOUNT') {
        await platform.vfs.gdriveSignInSystemAccount({
          displayName: gdName.trim(),
          initialPath: gdPath.trim() || '/',
        });
      } else if (gdMode === 'BROWSER') {
        await platform.vfs.gdriveStartBrowserSignIn({
          ...(gdClientId.trim() ? { clientId: gdClientId.trim() } : {}),
          ...(gdClientSecret.trim() ? { clientSecret: gdClientSecret.trim() } : {}),
          displayName: gdName.trim(),
          initialPath: gdPath.trim() || '/',
        });
      } else {
        await platform.vfs.gdriveSubmitPastedToken({
          rawText: gdRawToken.trim(),
          ...(gdClientId.trim() ? { clientId: gdClientId.trim() } : {}),
          ...(gdClientSecret.trim() ? { clientSecret: gdClientSecret.trim() } : {}),
          displayName: gdName.trim(),
          initialPath: gdPath.trim() || '/',
        });
      }
      clearSecrets();
      await refreshServers();
      onClose();
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  };

  const handleICloudStart = async () => {
    setError(null);
    if (editing?.kind === 'icloud' && !icPassword) {
      await platform.vfs.updateICloudMetadata({ id: editing.id, name: icName.trim() || editing.name });
      await refreshServers();
      onClose();
      return;
    }
    const res = await platform.vfs.icloudStartSignIn({
      appleId: icAppleId.trim(),
      password: icPassword,
      displayName: icName.trim(),
      region: icRegion,
      ...(editing?.kind === 'icloud' ? { existingId: editing.id } : {}),
    });
    setIcPassword('');
    setIcState(res.state);
    if (res.state.phase === 'SUCCESS') {
      await refreshServers();
      onClose();
    }
  };

  const handleICloud2FA = async () => {
    const res = await platform.vfs.icloudSubmit2FA({ code: ic2faCode.trim() });
    setIc2faCode('');
    setIcState(res.state);
    if (res.state.phase === 'SUCCESS') {
      await refreshServers();
      onClose();
    }
  };

  const title = editing
    ? editing.kind === 'ftp'
      ? t('edit_ftp_server')
      : editing.kind === 'gdrive'
        ? t('edit_gdrive_server')
        : t('edit_icloud_server')
    : t('add_server');

  return (
    <ModalDialog open={open} title={title} onClose={handleClose} testId="server-dialog">
      {!editing && (
        <div className="mf-segmented">
          <button
            type="button"
            className={`mf-segmented-btn${tab === 'ftp' ? ' mf-active' : ''}`}
            onClick={() => setTab('ftp')}
          >
            {t('ftp_server')}
          </button>
          <button
            type="button"
            className={`mf-segmented-btn${tab === 'gdrive' ? ' mf-active' : ''}`}
            onClick={() => setTab('gdrive')}
          >
            {t('gdrive_server')}
          </button>
          <button
            type="button"
            className={`mf-segmented-btn${tab === 'icloud' ? ' mf-active' : ''}`}
            onClick={() => setTab('icloud')}
          >
            {t('icloud_server')}
          </button>
        </div>
      )}

      {tab === 'ftp' && (
        <div className="mf-flex-col">
          <label className="mf-field">
            <span className="mf-field-label">{t('display_name')}</span>
            <input className="mf-input" value={ftpName} onChange={(e) => setFtpName(e.target.value)} placeholder="Home NAS" />
          </label>
          <div className="mf-flex-row">
            <label className="mf-field mf-flex-1">
              <span className="mf-field-label">{t('host_ip')}</span>
              <input className="mf-input" value={ftpHost} onChange={(e) => setFtpHost(e.target.value)} placeholder="192.168.1.20" />
            </label>
            <label className="mf-field">
              <span className="mf-field-label">{t('port')}</span>
              <input className="mf-input" value={ftpPort} onChange={(e) => setFtpPort(e.target.value)} />
            </label>
          </div>
          <label className="mf-field">
            <span className="mf-field-label">{t('remote_path')}</span>
            <input className="mf-input" value={ftpPath} onChange={(e) => setFtpPath(e.target.value)} />
          </label>
          <div className="mf-flex-between">
            <span>{t('anonymous_login')}</span>
            <SwitchControl checked={ftpAnon} onChange={setFtpAnon} label={t('anonymous_login')} />
          </div>
          {!ftpAnon && (
            <>
              <label className="mf-field">
                <span className="mf-field-label">{t('username')}</span>
                <input className="mf-input" value={ftpUser} onChange={(e) => setFtpUser(e.target.value)} autoComplete="off" />
              </label>
              <label className="mf-field">
                <span className="mf-field-label">{t('password')}</span>
                <input
                  className="mf-input"
                  type="password"
                  autoComplete="off"
                  value={ftpPass}
                  onChange={(e) => setFtpPass(e.target.value)}
                />
              </label>
            </>
          )}
          <div className="mf-flex-between">
            <span>{t('utf8_filenames')}</span>
            <SwitchControl checked={ftpUtf8} onChange={setFtpUtf8} label={t('utf8_filenames')} />
          </div>
          {ftpTestStatus && <div className="mf-badge mf-badge-live">{ftpTestStatus}</div>}
          {error && <div className="mf-text-error">{error}</div>}
          <div className="mf-flex-between">
            <button type="button" className="mf-btn mf-btn-outlined mf-btn-sm" onClick={() => void handleTestFtp()}>
              {t('test_connection')}
            </button>
            <button type="button" className="mf-btn mf-btn-primary" onClick={() => void handleSaveFtp()}>
              {t('save')}
            </button>
          </div>
        </div>
      )}

      {tab === 'gdrive' && (
        <div className="mf-flex-col">
          {!editing && (
            <div className="mf-segmented">
              {hasGoogleAccountAuth && (
                <button
                  type="button"
                  className={`mf-segmented-btn${gdMode === 'ACCOUNT' ? ' mf-active' : ''}`}
                  onClick={() => setGdMode('ACCOUNT')}
                >
                  {t('gdrive_auth_android')}
                </button>
              )}
              <button
                type="button"
                className={`mf-segmented-btn${gdMode === 'BROWSER' ? ' mf-active' : ''}`}
                onClick={() => setGdMode('BROWSER')}
              >
                {t('gdrive_auth_browser')}
              </button>
              <button
                type="button"
                className={`mf-segmented-btn${gdMode === 'TOKEN' ? ' mf-active' : ''}`}
                onClick={() => setGdMode('TOKEN')}
              >
                {t('gdrive_auth_token')}
              </button>
            </div>
          )}
          <label className="mf-field">
            <span className="mf-field-label">{t('display_name')}</span>
            <input className="mf-input" value={gdName} onChange={(e) => setGdName(e.target.value)} placeholder="Google Drive" />
          </label>
          <label className="mf-field">
            <span className="mf-field-label">{t('start_folder')}</span>
            <input className="mf-input" value={gdPath} onChange={(e) => setGdPath(e.target.value)} />
          </label>
          {!editing && gdMode !== 'ACCOUNT' && (
            <>
              <label className="mf-field">
                <span className="mf-field-label">OAuth Client ID</span>
                <input className="mf-input mf-mono" value={gdClientId} onChange={(e) => setGdClientId(e.target.value)} />
              </label>
              <label className="mf-field">
                <span className="mf-field-label">Client Secret</span>
                <input
                  className="mf-input"
                  type="password"
                  autoComplete="off"
                  value={gdClientSecret}
                  onChange={(e) => setGdClientSecret(e.target.value)}
                />
              </label>
            </>
          )}
          {!editing && gdMode === 'TOKEN' && (
            <label className="mf-field">
              <span className="mf-field-label">{t('paste_token_json')}</span>
              <textarea
                className="mf-input mf-mono"
                rows={3}
                value={gdRawToken}
                onChange={(e) => setGdRawToken(e.target.value)}
              />
            </label>
          )}
          {capabilities.signingSha1 && (
            <div>
              <button
                type="button"
                className="mf-btn mf-btn-text mf-btn-sm"
                onClick={() => setGdShowSetupHelp((v) => !v)}
              >
                {t('oauth_setup_help')}
              </button>
              {gdShowSetupHelp && (
                <div className="mf-card mf-card-padded mf-mono mf-text-muted">
                  <div>Package: {capabilities.packageName}</div>
                  <div>SHA-1: {capabilities.signingSha1}</div>
                </div>
              )}
            </div>
          )}
          {gdState.phase === 'WAITING_FOR_BROWSER' && (
            <div className="mf-banner">
              <span>{t('waiting_for_browser')}</span>
              <button
                type="button"
                className="mf-btn mf-btn-text mf-btn-sm"
                onClick={() => {
                  void platform.system.copyToClipboard({ text: gdState.authUrl, label: 'Auth URL' });
                  showSnackbar(t('copied'));
                }}
              >
                {t('copy_link')}
              </button>
            </div>
          )}
          {error && <div className="mf-text-error">{error}</div>}
          <div className="mf-flex-between">
            <button type="button" className="mf-btn mf-btn-text" onClick={handleClose}>
              {t('cancel')}
            </button>
            <button type="button" className="mf-btn mf-btn-primary" onClick={() => void handleGDriveSubmit()}>
              {editing ? t('save') : gdMode === 'TOKEN' ? t('verify_and_connect') : t('sign_in')}
            </button>
          </div>
        </div>
      )}

      {tab === 'icloud' && (
        <div className="mf-flex-col">
          {icState.phase === 'NEED_2FA' ? (
            <>
              <strong>{t('icloud_2fa_title')}</strong>
              <p className="mf-text-muted">{t('icloud_2fa_push_hint')}</p>
              <label className="mf-field">
                <span className="mf-field-label">{t('icloud_2fa_code')}</span>
                <input
                  className="mf-input mf-mono"
                  inputMode="numeric"
                  maxLength={6}
                  autoComplete="one-time-code"
                  value={ic2faCode}
                  onChange={(e) => setIc2faCode(e.target.value)}
                />
              </label>
              {icState.error && <div className="mf-text-error">{icState.error}</div>}
              <div className="mf-flex-row">
                <button
                  type="button"
                  className="mf-btn mf-btn-text mf-btn-sm"
                  onClick={() => void platform.vfs.icloudResendPush()}
                >
                  {t('icloud_resend_push')}
                </button>
                <button
                  type="button"
                  className="mf-btn mf-btn-text mf-btn-sm"
                  onClick={async () => {
                    const res = await platform.vfs.icloudSwitchToSms();
                    setIcState(res.state);
                  }}
                >
                  {t('icloud_use_sms')}
                </button>
              </div>
              <button type="button" className="mf-btn mf-btn-primary" onClick={() => void handleICloud2FA()}>
                {t('icloud_verify')}
              </button>
            </>
          ) : icState.phase === 'SELECT_SMS_PHONE' ? (
            <>
              <strong>{t('icloud_select_phone')}</strong>
              {icState.trustedPhones.map((ph) => (
                <button
                  key={ph.id}
                  type="button"
                  className="mf-row"
                  onClick={async () => {
                    const res = await platform.vfs.icloudSelectSmsPhone({ phoneId: ph.id });
                    setIcState(res.state);
                  }}
                >
                  <span>{ph.numberWithDialCode}</span>
                </button>
              ))}
            </>
          ) : icState.phase === 'NEED_PCS_APPROVAL' ? (
            <>
              <strong>{t('icloud_adp_title')}</strong>
              <p className="mf-text-muted">{icState.message ?? t('icloud_adp_desc')}</p>
              <button
                type="button"
                className="mf-btn mf-btn-primary"
                onClick={async () => {
                  const res = await platform.vfs.icloudApprovePcs({
                    serverId: icState.serverId,
                    service: icState.service,
                  });
                  setIcState(res.state);
                }}
              >
                {t('icloud_approve_pcs')}
              </button>
            </>
          ) : (
            <>
              <label className="mf-field">
                <span className="mf-field-label">{t('display_name')}</span>
                <input className="mf-input" value={icName} onChange={(e) => setIcName(e.target.value)} placeholder="iCloud" />
              </label>
              <label className="mf-field">
                <span className="mf-field-label">{t('icloud_apple_id')}</span>
                <input
                  className="mf-input"
                  value={icAppleId}
                  disabled={Boolean(editing)}
                  onChange={(e) => setIcAppleId(e.target.value)}
                  placeholder="name@icloud.com"
                />
              </label>
              {!editing && (
                <>
                  <label className="mf-field">
                    <span className="mf-field-label">{t('icloud_password')}</span>
                    <input
                      className="mf-input"
                      type="password"
                      autoComplete="off"
                      value={icPassword}
                      onChange={(e) => setIcPassword(e.target.value)}
                    />
                  </label>
                  <div className="mf-text-muted">{t('icloud_password_not_saved')}</div>
                  <div className="mf-segmented">
                    {(['AUTO', 'GLOBAL', 'CHINA'] as const).map((r) => (
                      <button
                        key={r}
                        type="button"
                        className={`mf-segmented-btn${icRegion === r ? ' mf-active' : ''}`}
                        onClick={() => setIcRegion(r)}
                      >
                        {r === 'AUTO'
                          ? t('icloud_region_auto')
                          : r === 'GLOBAL'
                            ? t('icloud_region_global')
                            : t('icloud_region_china')}
                      </button>
                    ))}
                  </div>
                </>
              )}
              <div className="mf-flex-between">
                <button type="button" className="mf-btn mf-btn-text" onClick={handleClose}>
                  {t('cancel')}
                </button>
                <button type="button" className="mf-btn mf-btn-primary" onClick={() => void handleICloudStart()}>
                  {editing ? t('save') : t('sign_in')}
                </button>
              </div>
            </>
          )}
        </div>
      )}
    </ModalDialog>
  );
}
