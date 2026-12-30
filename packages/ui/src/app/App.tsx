import { useEffect, useRef, useState } from 'react';
import {
  attachCapacitorAppListeners,
  createCapacitorPlatform,
  createMockPlatform,
  isCapacitorNativeRuntime,
  type MiniFilePlatform,
} from '@minifile/platform';
import { AppProvider, useApp } from './AppContext.js';
import {
  MainTabPagerSync,
  type MainTabPagerSyncState,
} from './tab-pager-sync.js';
import { ActiveOperationsSheet } from '../components/ActiveOperationsSheet.js';
import { FeedbackDialog } from '../components/FeedbackDialog.js';
import { ConflictDialog } from '../components/FileDialogs.js';
import { FavoritePickerSheet } from '../components/FavoritePickerSheet.js';
import { HotspotDirectSheet } from '../components/HotspotDirectSheet.js';
import { FolderIcon, SettingsIcon, TransferIcon } from '../components/Icons.js';
import { JoinHotspotDialog } from '../components/JoinHotspotDialog.js';
import { NomediaOverviewDialog } from '../components/NomediaOverviewDialog.js';
import { BleLinkDialog, PeerConsentDialog } from '../components/PeerConsentDialog.js';
import { SnackbarHost } from '../components/Primitives.js';
import { PropertiesSheet } from '../components/PropertiesSheet.js';
import { QrManualFallbackDialog } from '../components/QrManualFallbackDialog.js';
import { SaveSharedFilesSheet } from '../components/SaveSharedFilesSheet.js';
import { SendToDeviceSheet } from '../components/SendToDeviceSheet.js';
import { ServerDialog } from '../components/ServerDialogs.js';
import { ArchivePreviewScreen } from '../screens/ArchivePreviewScreen.js';
import { BrowserScreen } from '../screens/BrowserScreen.js';
import { FavoritesScreen } from '../screens/FavoritesScreen.js';
import { GalleryScreen } from '../screens/GalleryScreen.js';
import { MediaEditorScreen } from '../screens/MediaEditorScreen.js';
import { MediaViewerScreen } from '../screens/MediaViewerScreen.js';
import { PdfViewerScreen } from '../screens/PdfViewerScreen.js';
import { SettingsScreen } from '../screens/SettingsScreen.js';
import { StorageHomeScreen } from '../screens/StorageHomeScreen.js';
import { StreamSpikeScreen } from '../screens/StreamSpikeScreen.js';
import { TextEditorScreen } from '../screens/TextEditorScreen.js';
import { TransferScreen } from '../screens/TransferScreen.js';

function isSpikeRoute(): boolean {
  if (typeof window === 'undefined' || !window.location?.search) return false;
  return new URLSearchParams(window.location.search).get('spike') === '1';
}

function MiniFileShell() {
  const {
    platform,
    capabilities,
    nav,
    activeOperations,
    failedOperations,
    transferSnapshot,
    incomingShare,
    apkUpdateState,
    modals,
    setModals,
    snackbar,
    dismissSnackbar,
    selectTab,
    closeOverlay,
    navigateUp,
    handleBack,
    t,
  } = useApp();

  // Horizontal tab pager sync state (1:1 port of MainTabPagerSync.kt)
  const [syncState, setSyncState] = useState<MainTabPagerSyncState>(() =>
    MainTabPagerSync.initialState(nav.activeTab),
  );
  const [pagerPage, setPagerPage] = useState(() => MainTabPagerSync.pageOf(nav.activeTab));
  const [animated, setAnimated] = useState(false);
  const [dragOffsetPx, setDragOffsetPx] = useState(0);
  const [dragging, setDragging] = useState(false);
  const [transferEverVisited, setTransferEverVisited] = useState(nav.activeTab === 'TRANSFER');

  const swipeRef = useRef<{ startX: number; startY: number; locked: boolean } | null>(null);
  const viewportRef = useRef<HTMLDivElement>(null);

  const pagerVisible = nav.overlay === null;

  // Drive pager from activeTab / overlay visibility changes
  useEffect(() => {
    if (nav.activeTab === 'TRANSFER') setTransferEverVisited(true);
    const change = MainTabPagerSync.onActiveTabChanged(
      syncState,
      nav.activeTab,
      pagerPage,
      dragging,
      pagerVisible,
    );
    setSyncState(change.state);
    if (change.command.type === 'ANIMATE_TO') {
      setAnimated(true);
      setPagerPage(change.command.page);
      if (viewportRef.current) viewportRef.current.scrollLeft = 0;
      const nextPage = change.command.page;
      setSyncState((prev) => MainTabPagerSync.onProgrammaticScrollFinished(prev, nextPage));
    } else if (change.command.type === 'SNAP_TO') {
      setAnimated(false);
      setPagerPage(change.command.page);
      if (viewportRef.current) viewportRef.current.scrollLeft = 0;
      const nextPage = change.command.page;
      setSyncState((prev) => MainTabPagerSync.onProgrammaticScrollFinished(prev, nextPage));
    }
  }, [nav.activeTab, pagerVisible]);

  // Attach native Capacitor hardware back button
  useEffect(() => {
    return attachCapacitorAppListeners({
      onBackButton: () => handleBack(),
    });
  }, [handleBack]);

  const highlightedTab = MainTabPagerSync.selectedTab(
    syncState,
    nav.activeTab,
    dragging,
    pagerPage,
    pagerPage,
  );

  const transferRunning = Boolean(
    transferSnapshot?.server.httpRunning ||
      transferSnapshot?.server.ftpRunning ||
      transferSnapshot?.hotspot.status === 'ACTIVE',
  );
  const hasApkUpdateBadge =
    capabilities.hasAndroidApkUpdater &&
    (apkUpdateState.phase === 'AVAILABLE' || apkUpdateState.phase === 'READY');

  const handlePointerDown = (e: React.PointerEvent<HTMLDivElement>) => {
    if (e.button !== 0 || nav.overlay !== null) return;
    swipeRef.current = { startX: e.clientX, startY: e.clientY, locked: false };
  };

  const handlePointerMove = (e: React.PointerEvent<HTMLDivElement>) => {
    const sw = swipeRef.current;
    if (!sw) return;
    const dx = e.clientX - sw.startX;
    const dy = e.clientY - sw.startY;
    if (!sw.locked) {
      if (Math.abs(dy) > 18 && Math.abs(dy) > Math.abs(dx)) {
        swipeRef.current = null;
        return;
      }
      if (Math.abs(dx) > 20 && Math.abs(dx) > Math.abs(dy) * 1.4) {
        sw.locked = true;
        setDragging(true);
        setAnimated(false);
        setSyncState((prev) => MainTabPagerSync.onUserDragStarted(prev));
      } else {
        return;
      }
    }
    setDragOffsetPx(dx);
  };

  const handlePointerEnd = () => {
    const sw = swipeRef.current;
    swipeRef.current = null;
    if (!sw?.locked) return;

    const width = viewportRef.current?.clientWidth || 360;
    let nextPage = pagerPage;
    if (dragOffsetPx <= -Math.min(72, width * 0.2) && pagerPage < 2) {
      nextPage = pagerPage + 1;
    } else if (dragOffsetPx >= Math.min(72, width * 0.2) && pagerPage > 0) {
      nextPage = pagerPage - 1;
    }
    setDragging(false);
    setDragOffsetPx(0);
    setAnimated(true);
    setPagerPage(nextPage);

    const settle = MainTabPagerSync.onPageSettled(syncState, nextPage, nav.activeTab);
    setSyncState(settle.state);
    if (settle.tabToSelect) {
      if (settle.tabToSelect === 'TRANSFER') setTransferEverVisited(true);
      selectTab(settle.tabToSelect);
    }
  };

  const trackTransform = `translate3d(calc(${-pagerPage * 33.333333}% + ${dragOffsetPx}px), 0, 0)`;

  return (
    <div className="mf-shell" id="minifile-app">
      <div
        ref={viewportRef}
        className="mf-pager-viewport"
        onPointerDown={handlePointerDown}
        onPointerMove={handlePointerMove}
        onPointerUp={handlePointerEnd}
        onPointerCancel={handlePointerEnd}
      >
        <div
          className={`mf-pager-track${animated ? ' mf-animated' : ''}`}
          style={{ transform: trackTransform }}
        >
          {/* Page 0: Browse */}
          {nav.galleryLibraryActive ? (
            <GalleryScreen
              scope={nav.galleryScope ?? { kind: 'LIBRARY' }}
              title={t('photos_and_videos')}
              canSwitchToFiles={false}
              onBack={navigateUp}
            />
          ) : nav.currentDir ? (
            <BrowserScreen />
          ) : (
            <StorageHomeScreen />
          )}

          {/* Page 1: Transfer (only mounts when Transfer is selected/visited; 0<->2 snaps bypass it) */}
          {transferEverVisited || nav.activeTab === 'TRANSFER' || pagerPage === 1 ? (
            <TransferScreen active={nav.activeTab === 'TRANSFER' && nav.overlay === null} />
          ) : (
            <div className="mf-pager-page" aria-hidden="true" />
          )}

          {/* Page 2: Settings */}
          <SettingsScreen />
        </div>
      </div>

      {/* Floating Active/Failed Operations Pill (suppressed while BLE link dialog is shown) */}
      {(() => {
        const activeIds = new Set(activeOperations.map((op) => op.id));
        const totalOps =
          activeOperations.length + failedOperations.filter((op) => !activeIds.has(op.id)).length;
        if (totalOps === 0 || transferSnapshot?.bleLinkUi) return null;
        return (
          <div style={{ padding: '4px 16px' }}>
            <button
              type="button"
              className="mf-btn mf-btn-tonal mf-btn-sm"
              data-testid="active-operations-pill"
              onClick={() => setModals((m) => ({ ...m, activeOperationsOpen: true }))}
            >
              {t('active_operations')} ({totalOps})
            </button>
          </div>
        );
      })()}

      {/* 3-Tab Material Navigation Bar */}
      <nav className="mf-navbar" aria-label="Main navigation" data-testid="bottom-nav">
        <button
          type="button"
          className={`mf-nav-item${highlightedTab === 'BROWSE' ? ' mf-active' : ''}`}
          aria-current={highlightedTab === 'BROWSE' ? 'page' : undefined}
          data-testid="nav-tab-browse"
          onClick={() => selectTab('BROWSE')}
        >
          <span className="mf-nav-pill">
            <FolderIcon size={20} />
          </span>
          <span>{t('tab_browse')}</span>
        </button>

        <button
          type="button"
          className={`mf-nav-item${highlightedTab === 'TRANSFER' ? ' mf-active' : ''}`}
          aria-current={highlightedTab === 'TRANSFER' ? 'page' : undefined}
          data-testid="nav-tab-transfer"
          onClick={() => selectTab('TRANSFER')}
        >
          <span className="mf-nav-pill">
            <TransferIcon size={20} />
            {transferRunning && <span className="mf-nav-dot" aria-label="Running" />}
          </span>
          <span>{t('tab_transfer')}</span>
        </button>

        <button
          type="button"
          className={`mf-nav-item${highlightedTab === 'SETTINGS' ? ' mf-active' : ''}`}
          aria-current={highlightedTab === 'SETTINGS' ? 'page' : undefined}
          data-testid="nav-tab-settings"
          onClick={() => selectTab('SETTINGS')}
        >
          <span className="mf-nav-pill">
            <SettingsIcon size={20} />
            {hasApkUpdateBadge && <span className="mf-nav-dot mf-dot-primary" aria-label="Update" />}
          </span>
          <span>{t('tab_settings')}</span>
        </button>
      </nav>

      {/* Full-Screen Overlays (6 routes) */}
      {nav.overlay?.kind === 'FAVORITES' && <FavoritesScreen onClose={closeOverlay} />}
      {nav.overlay?.kind === 'TEXT_EDITOR' && (
        <TextEditorScreen path={nav.overlay.path} onClose={closeOverlay} />
      )}
      {nav.overlay?.kind === 'ARCHIVE_PREVIEW' && (
        <ArchivePreviewScreen path={nav.overlay.path} onClose={closeOverlay} />
      )}
      {nav.overlay?.kind === 'PDF_VIEWER' && (
        <PdfViewerScreen path={nav.overlay.path} onClose={closeOverlay} />
      )}
      {nav.overlay?.kind === 'MEDIA_VIEWER' && (
        <MediaViewerScreen
          paths={nav.overlay.paths}
          initialIndex={nav.overlay.initialIndex}
          {...(nav.overlay.itemKinds ? { itemKinds: nav.overlay.itemKinds } : {})}
          {...(nav.overlay.itemNames ? { itemNames: nav.overlay.itemNames } : {})}
          onClose={closeOverlay}
        />
      )}
      {nav.overlay?.kind === 'MEDIA_EDITOR' && (
        <MediaEditorScreen
          path={nav.overlay.path}
          {...(nav.overlay.mediaKind ? { mediaKind: nav.overlay.mediaKind } : {})}
          {...(nav.overlay.displayName ? { displayName: nav.overlay.displayName } : {})}
          onClose={closeOverlay}
        />
      )}

      {/* Global Sheets & Dialogs */}
      <SaveSharedFilesSheet share={incomingShare} />
      <PeerConsentDialog consent={transferSnapshot?.pendingConsent ?? null} />
      <BleLinkDialog linkUi={transferSnapshot?.bleLinkUi ?? null} />
      <JoinHotspotDialog joinState={transferSnapshot?.joinState ?? null} />
      <HotspotDirectSheet
        open={modals.hotspotDirectOpen}
        onClose={() => setModals((m) => ({ ...m, hotspotDirectOpen: false }))}
      />
      <SendToDeviceSheet
        paths={modals.sendToDevicePaths}
        onClose={() => setModals((m) => ({ ...m, sendToDevicePaths: null }))}
      />
      <QrManualFallbackDialog
        open={modals.qrManualFallbackOpen}
        onClose={() => setModals((m) => ({ ...m, qrManualFallbackOpen: false }))}
      />
      <FavoritePickerSheet
        request={modals.favoritePicker}
        onClose={() => setModals((m) => ({ ...m, favoritePicker: null }))}
      />
      <PropertiesSheet
        node={modals.propertiesNode}
        onClose={() => setModals((m) => ({ ...m, propertiesNode: null }))}
      />
      <ConflictDialog
        conflict={modals.conflictPrompt}
        onResolve={async (resolution, applyToAll) => {
          if (!modals.conflictPrompt) return;
          const id = modals.conflictPrompt.conflictId;
          setModals((m) => ({ ...m, conflictPrompt: null }));
          await platform.vfs.resolveConflict({ conflictId: id, resolution, applyToAll });
        }}
      />
      <ActiveOperationsSheet
        open={modals.activeOperationsOpen && !transferSnapshot?.bleLinkUi}
        onClose={() => setModals((m) => ({ ...m, activeOperationsOpen: false }))}
      />
      <FeedbackDialog
        open={modals.feedbackDialogOpen}
        onClose={() => setModals((m) => ({ ...m, feedbackDialogOpen: false }))}
      />
      <NomediaOverviewDialog
        open={modals.nomediaOverviewOpen}
        onClose={() => setModals((m) => ({ ...m, nomediaOverviewOpen: false }))}
      />
      <ServerDialog
        open={Boolean(modals.serverDialog)}
        editing={modals.serverDialog?.editing ?? null}
        {...(modals.serverDialog?.reauthMode ? { reauthMode: true } : {})}
        {...(modals.serverDialog?.pcsRequest ? { pcsRequest: modals.serverDialog.pcsRequest } : {})}
        onClose={() => setModals((m) => ({ ...m, serverDialog: null }))}
      />

      {snackbar && (
        <SnackbarHost
          message={snackbar.message}
          {...(snackbar.actionLabel ? { actionLabel: snackbar.actionLabel } : {})}
          {...(snackbar.onAction ? { onAction: snackbar.onAction } : {})}
          onDismiss={dismissSnackbar}
        />
      )}
    </div>
  );
}

export interface MiniFileAppProps {
  platform?: MiniFilePlatform;
  onBootReady?: () => void;
}

export function MiniFileApp({ platform, onBootReady }: MiniFileAppProps) {
  if (isSpikeRoute()) {
    const resolvedPlatform =
      platform ?? (isCapacitorNativeRuntime() ? createCapacitorPlatform() : createMockPlatform());
    return <StreamSpikeScreen platform={resolvedPlatform} />;
  }
  return (
    <AppProvider
      {...(platform ? { platform } : {})}
      {...(onBootReady ? { onBootReady } : {})}
    >
      <MiniFileShell />
    </AppProvider>
  );
}
