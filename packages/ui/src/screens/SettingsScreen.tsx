import { useEffect, useState } from 'react';
import {
  formatBytes,
  type AppLanguageSetting,
  type ThemeModeSetting,
} from '@minifile/platform';
import { useApp } from '../app/AppContext.js';
import { NATIVE_LANGUAGE_NAME } from '../i18n/index.js';
import { SwitchControl, TopAppBar } from '../components/Primitives.js';

export function SettingsScreen() {
  const {
    platform,
    capabilities,
    settings,
    lang,
    hasAllFilesAccess,
    apkUpdateState,
    otaStatus,
    setModals,
    updateSettings,
    showSnackbar,
    handleBridgeError,
    t,
  } = useApp();

  const [diagBytes, setDiagBytes] = useState(0);

  useEffect(() => {
    void platform.system
      .getDiagnosticStats()
      .then((s) => setDiagBytes(s.totalBytes))
      .catch(() => {});
    const h = platform.system.addListener('diagnosticStatsChanged', (ev) => {
      setDiagBytes(ev.totalBytes);
    });
    return () => {
      void h.then((handle) => handle.remove());
    };
  }, [platform]);

  const langOptions: ReadonlyArray<{ id: AppLanguageSetting; label: string }> = [
    { id: 'system', label: t('language_system_default') },
    { id: 'zh', label: t('language_zh') },
    { id: 'en', label: t('language_en') },
    { id: 'ja', label: t('language_ja') },
  ];

  const themeOptions: ReadonlyArray<{ id: ThemeModeSetting; label: string }> = [
    { id: 'SYSTEM', label: t('theme_system') },
    { id: 'DARK', label: t('theme_dark') },
    { id: 'LIGHT', label: t('theme_light') },
  ];

  const otaLabel = !otaStatus
    ? t('web_ota_bundled', capabilities.appVersion)
    : otaStatus.state === 'active-ota'
      ? t('web_ota_active', otaStatus.activeWebVersion)
      : otaStatus.state === 'pending-restart' && otaStatus.pendingWebVersion
        ? t('web_ota_pending', otaStatus.pendingWebVersion)
        : t('web_ota_bundled', otaStatus.bundledVersion);

  const apkBusy =
    apkUpdateState.phase === 'CHECKING' ||
    apkUpdateState.phase === 'DOWNLOADING' ||
    apkUpdateState.phase === 'VERIFYING';

  return (
    <div className="mf-pager-page" data-testid="settings-screen">
      <TopAppBar title={t('tab_settings')} />

      <div className="mf-scroll">
        {/* 1. Language */}
        <section className="mf-flex-col">
          <div className="mf-section-header">
            <h2 className="mf-section-label">{t('settings_language')}</h2>
          </div>
          <div className="mf-card mf-card-padded mf-flex-col">
            <span className="mf-text-muted">
              {settings.appLanguage === 'system'
                ? t('language_following_system', NATIVE_LANGUAGE_NAME[lang])
                : t('language_current_hint')}
            </span>
            <div className="mf-chip-row">
              {langOptions.map((opt) => (
                <button
                  key={opt.id}
                  type="button"
                  data-testid={`lang-chip-${opt.id}`}
                  className={`mf-chip${settings.appLanguage === opt.id ? ' mf-active' : ''}`}
                  onClick={() =>
                    void updateSettings({ appLanguage: opt.id }).catch((err) =>
                      handleBridgeError(err),
                    )
                  }
                >
                  {opt.label}
                </button>
              ))}
            </div>
          </div>
        </section>

        {/* 2. Appearance (Theme + Android 12+ Dynamic Color) */}
        <section className="mf-flex-col">
          <div className="mf-section-header">
            <h2 className="mf-section-label">{t('settings_appearance')}</h2>
          </div>
          <div className="mf-card mf-card-padded mf-flex-col">
            <span className="mf-field-label">{t('theme_mode')}</span>
            <div className="mf-segmented">
              {themeOptions.map((opt) => (
                <button
                  key={opt.id}
                  type="button"
                  data-testid={`theme-btn-${opt.id.toLowerCase()}`}
                  className={`mf-segmented-btn${settings.themeMode === opt.id ? ' mf-active' : ''}`}
                  onClick={() =>
                    void updateSettings({ themeMode: opt.id }).catch((err) =>
                      handleBridgeError(err),
                    )
                  }
                >
                  {opt.label}
                </button>
              ))}
            </div>
            {capabilities.hasDynamicColor && (
              <div className="mf-flex-between">
                <div className="mf-flex-col">
                  <strong>{t('dynamic_color')}</strong>
                  <span className="mf-text-muted">{t('dynamic_color_desc')}</span>
                </div>
                <SwitchControl
                  checked={settings.dynamicColor}
                  onChange={(dynamicColor) =>
                    void updateSettings({ dynamicColor }).catch((err) => handleBridgeError(err))
                  }
                  label={t('dynamic_color')}
                />
              </div>
            )}
          </div>
        </section>

        {/* 3. Storage Access (Android All-Files Access) */}
        {capabilities.hasAllFilesAccessFlow && (
          <section className="mf-flex-col">
            <div className="mf-section-header">
              <h2 className="mf-section-label">{t('storage_access')}</h2>
            </div>
            <div className="mf-card mf-card-padded mf-flex-between">
              <div className="mf-flex-col">
                <strong>{t('all_files_access')}</strong>
                <span className="mf-text-muted">
                  {hasAllFilesAccess ? t('granted') : t('not_granted')}
                </span>
              </div>
              <button
                type="button"
                className="mf-btn mf-btn-outlined mf-btn-sm"
                onClick={() =>
                  void platform.system
                    .requestAllFilesAccess()
                    .catch((err) => handleBridgeError(err))
                }
              >
                {hasAllFilesAccess ? t('manage') : t('grant')}
              </button>
            </div>
          </section>
        )}

        {/* 4. Photos & Gallery */}
        <section className="mf-flex-col">
          <div className="mf-section-header">
            <h2 className="mf-section-label">{t('settings_photos')}</h2>
          </div>
          <div className="mf-card mf-card-padded mf-flex-col">
            <div className="mf-flex-between">
              <div className="mf-flex-col">
                <strong>{t('show_recent_on_home')}</strong>
                <span className="mf-text-muted">{t('show_recent_on_home_desc')}</span>
              </div>
              <SwitchControl
                checked={settings.galleryShowRecentOnHome}
                onChange={(v) =>
                  void updateSettings({ galleryShowRecentOnHome: v }).catch((err) =>
                    handleBridgeError(err),
                  )
                }
                label={t('show_recent_on_home')}
              />
            </div>
            <div className="mf-flex-between">
              <div className="mf-flex-col">
                <strong>{t('auto_open_media_folders')}</strong>
                <span className="mf-text-muted">{t('auto_open_media_folders_desc')}</span>
              </div>
              <SwitchControl
                checked={settings.galleryAutoOpenMediaFolders}
                onChange={(v) =>
                  void updateSettings({ galleryAutoOpenMediaFolders: v }).catch((err) =>
                    handleBridgeError(err),
                  )
                }
                label={t('auto_open_media_folders')}
              />
            </div>
            <div className="mf-flex-between">
              <div className="mf-flex-col">
                <strong>{t('online_place_names')}</strong>
                <span className="mf-text-muted">{t('online_place_names_desc')}</span>
              </div>
              <SwitchControl
                checked={settings.galleryOnlinePlaceNames}
                onChange={(v) =>
                  void updateSettings({ galleryOnlinePlaceNames: v }).catch((err) =>
                    handleBridgeError(err),
                  )
                }
                label={t('online_place_names')}
              />
            </div>
            <button
              type="button"
              className="mf-btn mf-btn-outlined mf-btn-sm"
              onClick={async () => {
                try {
                  await platform.gallery.resetFolderLensPreferences();
                  showSnackbar(t('reset_folder_prefs_done'));
                } catch (err) {
                  handleBridgeError(err);
                }
              }}
            >
              {t('reset_folder_prefs')}
            </button>
          </div>
        </section>

        {/* 5. Utilities */}
        <section className="mf-flex-col">
          <div className="mf-section-header">
            <h2 className="mf-section-label">{t('utilities')}</h2>
          </div>
          <div className="mf-card mf-card-padded mf-flex-col">
            {capabilities.hasNomediaTools && (
              <div className="mf-flex-between">
                <div className="mf-flex-col">
                  <strong>{t('nomedia_overview')}</strong>
                  <span className="mf-text-muted">{t('nomedia_overview_desc')}</span>
                </div>
                <button
                  type="button"
                  className="mf-btn mf-btn-outlined mf-btn-sm"
                  data-testid="nomedia-overview-btn"
                  onClick={() => setModals((m) => ({ ...m, nomediaOverviewOpen: true }))}
                >
                  {t('scan')}
                </button>
              </div>
            )}
            <div className="mf-flex-row">
              <button
                type="button"
                className="mf-btn mf-btn-outlined mf-btn-sm"
                onClick={async () => {
                  try {
                    const { json } = await platform.vfs.exportFavoritesJson();
                    await platform.system.copyToClipboard({ text: json, label: 'Favorites JSON' });
                    showSnackbar(t('copied'));
                  } catch (err) {
                    handleBridgeError(err);
                  }
                }}
              >
                {t('export_favorites')}
              </button>
            </div>
          </div>
        </section>

        {/* 6. Diagnostics */}
        <section className="mf-flex-col">
          <div className="mf-section-header">
            <h2 className="mf-section-label">{t('diagnostics')}</h2>
          </div>
          <div className="mf-card mf-card-padded mf-flex-col">
            <div className="mf-flex-between">
              <div className="mf-flex-col">
                <strong>{t('diagnostic_logging')}</strong>
                <span className="mf-text-muted">{formatBytes(diagBytes)}</span>
              </div>
              <SwitchControl
                checked={settings.diagnosticLoggingEnabled}
                onChange={(v) =>
                  void updateSettings({ diagnosticLoggingEnabled: v }).catch((err) =>
                    handleBridgeError(err),
                  )
                }
                label={t('diagnostic_logging')}
              />
            </div>
            <div className="mf-chip-row">
              <button
                type="button"
                className="mf-btn mf-btn-outlined mf-btn-sm"
                onClick={async () => {
                  try {
                    await platform.system.copyDiagnosticLogs();
                    showSnackbar(t('copied'));
                  } catch (err) {
                    handleBridgeError(err);
                  }
                }}
              >
                {t('copy_logs')}
              </button>
              <button
                type="button"
                className="mf-btn mf-btn-outlined mf-btn-sm"
                onClick={() =>
                  void platform.system
                    .exportDiagnosticLogs()
                    .catch((err) => handleBridgeError(err))
                }
              >
                {t('export_logs')}
              </button>
              <button
                type="button"
                className="mf-btn mf-btn-text mf-btn-sm"
                onClick={() =>
                  void platform.system
                    .clearDiagnosticLogs()
                    .catch((err) => handleBridgeError(err))
                }
              >
                {t('clear_logs')}
              </button>
            </div>
          </div>
        </section>

        {/* 7. Agent Feedback (Android dialog vs iOS native VibeFeedbackKit sheet) */}
        <section className="mf-flex-col">
          <div className="mf-section-header">
            <h2 className="mf-section-label">{t('agent_feedback')}</h2>
          </div>
          <div className="mf-card mf-card-padded mf-flex-between">
            <div className="mf-flex-col">
              <strong>{t('agent_feedback')}</strong>
              <span className="mf-text-muted">{t('agent_feedback_subtitle')}</span>
            </div>
            <button
              type="button"
              className="mf-btn mf-btn-tonal mf-btn-sm"
              data-testid="feedback-btn"
              onClick={() => {
                if (capabilities.hasNativeFeedbackSheet) {
                  void platform.system
                    .presentNativeFeedbackSheet()
                    .catch((err) => handleBridgeError(err));
                } else {
                  setModals((m) => ({ ...m, feedbackDialogOpen: true }));
                }
              }}
            >
              {t('agent_feedback_compose')}
            </button>
          </div>
        </section>

        {/* 8. About & Updates (Android manual APK updater ONLY when hasAndroidApkUpdater; iOS passive Web OTA ONLY!) */}
        <section className="mf-flex-col">
          <div className="mf-section-header">
            <h2 className="mf-section-label">{t('about')}</h2>
          </div>
          <div className="mf-card mf-card-padded mf-flex-col" data-testid="about-card">
            <strong>{t('app_name')}</strong>
            <span className="mf-text-muted">{t('about_description')}</span>
            <span className="mf-mono mf-text-muted">
              {t('version_label', capabilities.appVersion, capabilities.buildNumber)}
            </span>

            {capabilities.hasPassiveWebOta && (
              <span className="mf-text-muted" data-testid="web-ota-status-line">
                {t('web_ota_status', otaLabel)}
              </span>
            )}

            {capabilities.hasAndroidApkUpdater && (
              <div className="mf-flex-col" data-testid="android-apk-updater-section">
                <hr className="mf-divider" />
                {apkUpdateState.phase === 'AVAILABLE' && (
                  <div className="mf-flex-between" data-testid="apk-update-available">
                    <div className="mf-flex-col">
                      <strong>{t('new_version_available', apkUpdateState.tagName)}</strong>
                      {apkUpdateState.assetSizeBytes > 0 && (
                        <span className="mf-text-muted">
                          {apkUpdateState.assetName} · {formatBytes(apkUpdateState.assetSizeBytes)}
                        </span>
                      )}
                    </div>
                    <button
                      type="button"
                      className="mf-btn mf-btn-primary mf-btn-sm"
                      onClick={() =>
                        void platform.system
                          .downloadAndInstallApk()
                          .catch((err) => handleBridgeError(err))
                      }
                    >
                      {t('download_and_install')}
                    </button>
                  </div>
                )}

                {apkUpdateState.phase === 'DOWNLOADING' && (
                  <div className="mf-flex-col" data-testid="apk-update-downloading">
                    <div className="mf-flex-between">
                      <strong>{t('apk_downloading', apkUpdateState.tagName)}</strong>
                      <span className="mf-text-muted mf-mono">
                        {apkUpdateState.totalBytes > 0
                          ? `${Math.min(100, Math.round((apkUpdateState.downloadedBytes / apkUpdateState.totalBytes) * 100))}%`
                          : '…'}
                      </span>
                    </div>
                    <div className="mf-progress-track">
                      <div
                        className="mf-progress-fill"
                        style={{
                          width: `${
                            apkUpdateState.totalBytes > 0
                              ? Math.min(
                                  100,
                                  Math.round(
                                    (apkUpdateState.downloadedBytes / apkUpdateState.totalBytes) * 100,
                                  ),
                                )
                              : 10
                          }%`,
                        }}
                      />
                    </div>
                    <div className="mf-flex-between">
                      <span className="mf-text-muted">
                        {formatBytes(apkUpdateState.downloadedBytes)} /{' '}
                        {formatBytes(apkUpdateState.totalBytes)}
                        {apkUpdateState.speedBytesPerSec > 0
                          ? ` · ${formatBytes(apkUpdateState.speedBytesPerSec)}/s`
                          : ''}
                      </span>
                      <button
                        type="button"
                        className="mf-btn mf-btn-text mf-btn-sm"
                        data-testid="cancel-apk-download-btn"
                        onClick={() =>
                          void platform.system
                            .cancelApkDownload()
                            .catch((err) => handleBridgeError(err))
                        }
                      >
                        {t('cancel_download')}
                      </button>
                    </div>
                  </div>
                )}

                {apkUpdateState.phase === 'VERIFYING' && (
                  <div className="mf-banner" data-testid="apk-update-verifying">
                    <span>{t('apk_verifying', apkUpdateState.tagName)}</span>
                  </div>
                )}

                {apkUpdateState.phase === 'READY' && (
                  <button
                    type="button"
                    className="mf-btn mf-btn-primary mf-btn-sm"
                    data-testid="apk-update-ready"
                    onClick={() =>
                      void platform.system
                        .installReadyApk()
                        .catch((err) => handleBridgeError(err))
                    }
                  >
                    {t('install_update')} ({apkUpdateState.tagName})
                  </button>
                )}

                {apkUpdateState.phase === 'UP_TO_DATE' && (
                  <span className="mf-badge mf-badge-live" data-testid="apk-update-up-to-date">
                    {t('up_to_date')}
                  </span>
                )}

                {apkUpdateState.phase === 'ERROR' && (
                  <div className="mf-banner mf-banner-warn" data-testid="apk-update-error">
                    <span className="mf-flex-1">
                      {t('apk_update_failed', apkUpdateState.message)}
                    </span>
                    <button
                      type="button"
                      className="mf-btn mf-btn-tonal mf-btn-sm"
                      onClick={() =>
                        void platform.system
                          .checkApkUpdate({ force: true })
                          .catch((err) => handleBridgeError(err))
                      }
                    >
                      {t('retry')}
                    </button>
                  </div>
                )}

                <div className="mf-flex-between">
                  <span>{t('update_auto_check')}</span>
                  <SwitchControl
                    checked={settings.updateAutoCheck}
                    onChange={(v) =>
                      void updateSettings({ updateAutoCheck: v }).catch((err) =>
                        handleBridgeError(err),
                      )
                    }
                    label={t('update_auto_check')}
                  />
                </div>
                <div className="mf-flex-between">
                  <span>{t('update_include_pre')}</span>
                  <SwitchControl
                    checked={settings.updateIncludePre}
                    onChange={(v) =>
                      void updateSettings({ updateIncludePre: v }).catch((err) =>
                        handleBridgeError(err),
                      )
                    }
                    label={t('update_include_pre')}
                  />
                </div>
                <button
                  type="button"
                  className="mf-btn mf-btn-outlined mf-btn-sm"
                  data-testid="check-apk-update-btn"
                  disabled={apkBusy}
                  onClick={() =>
                    void platform.system
                      .checkApkUpdate({ force: true })
                      .catch((err) => handleBridgeError(err))
                  }
                >
                  {apkUpdateState.phase === 'CHECKING'
                    ? t('checking_updates')
                    : t('check_for_updates')}
                </button>
              </div>
            )}
          </div>
        </section>
      </div>
    </div>
  );
}
