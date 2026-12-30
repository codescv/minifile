import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from 'react';
import {
  DEFAULT_MOCK_CAPABILITIES,
  createCapacitorPlatform,
  createMockPlatform,
  isCapacitorNativeRuntime,
  type ApkUpdateStateDto,
  type DynamicPaletteResponseDto,
  type DynamicPaletteTokensDto,
  type FavoriteDto,
  type GalleryItemDto,
  type IncomingShareStateDto,
  type MainTabId,
  type MiniFilePlatform,
  type MiniFileVfsEvents,
  type OperationKind,
  type OperationProgressEvent,
  type OtaStatusDto,
  type PlatformCapabilitiesDto,
  type PluginListenerHandle,
  type ResolvedAppLanguage,
  type ServerBookmarkDto,
  type TransferSnapshotDto,
  type UnifiedSettingsDto,
  type VfsNodeDto,
  type VfsPathString,
  type VolumeDto,
  parseVfsPath,
} from '@minifile/platform';
import { translate, type I18nKey } from '../i18n/index.js';
import {
  canHandleBack,
  clearClipboard as navClearClipboard,
  clearSelection as navClearSelection,
  closeOverlay as navCloseOverlay,
  createInitialNavigationState,
  handleBackNavigation,
  navigateToDirectory as navToDir,
  navigateUpOrHome as navUpOrHome,
  openFavorite as navOpenFavorite,
  openGalleryLibrary as navOpenGalleryLibrary,
  openOverlay as navOpenOverlay,
  openVolumeRoot as navOpenVolumeRoot,
  overlayForFilePath,
  selectTab as navSelectTab,
  setClipboard as navSetClipboard,
  setSearchState as navSetSearchState,
  setSelection as navSetSelection,
  toPersistedNavState,
  toggleSelection as navToggleSelection,
  type NavigationState,
  type OverlayRoute,
} from './navigation-store.js';

export type ConflictPromptState = MiniFileVfsEvents['conflictPrompt'];

export interface SnackbarItem {
  readonly id: number;
  readonly message: string;
  readonly actionLabel?: string;
  readonly onAction?: () => void;
}

export interface FailedOperationItem {
  readonly id: string;
  readonly kind: OperationKind;
  readonly message: string;
  readonly error: string;
  readonly timestampMs: number;
}

export interface ServerDialogRequest {
  readonly editing: ServerBookmarkDto | null;
  readonly reauthMode?: boolean;
  readonly pcsRequest?: {
    readonly serverId: string;
    readonly service: 'drive' | 'photos';
  };
}

export interface BridgeErrorSummary {
  readonly message: string;
  readonly code?: string;
  readonly authServerId?: string;
  readonly pcsRequest?: { readonly serverId: string; readonly service: 'drive' | 'photos' };
}

export function extractBridgeErrorInfo(err: unknown): {
  message: string;
  code?: string;
  data?: Record<string, unknown>;
} {
  if (err && typeof err === 'object') {
    const rec = err as Record<string, unknown>;
    const msg =
      typeof rec.message === 'string' && rec.message.trim().length > 0
        ? rec.message
        : err instanceof Error
          ? err.message
          : String(err);
    const code = typeof rec.code === 'string' ? rec.code : undefined;
    const data =
      rec.data && typeof rec.data === 'object' && !Array.isArray(rec.data)
        ? (rec.data as Record<string, unknown>)
        : undefined;
    return {
      message: msg,
      ...(code ? { code } : {}),
      ...(data ? { data } : {}),
    };
  }
  return { message: typeof err === 'string' && err.trim() ? err : 'Unknown error' };
}

export interface GlobalModalsState {
  propertiesNode: VfsNodeDto | null;
  favoritePicker: {
    items: readonly VfsPathString[];
    initialMode: 'COPY' | 'MOVE';
    sourceDir?: VfsPathString | null;
  } | null;
  sendToDevicePaths: readonly VfsPathString[] | null;
  hotspotDirectOpen: boolean;
  qrManualFallbackOpen: boolean;
  activeOperationsOpen: boolean;
  conflictPrompt: ConflictPromptState | null;
  nomediaOverviewOpen: boolean;
  feedbackDialogOpen: boolean;
  serverDialog: ServerDialogRequest | null;
}

const DYNAMIC_TOKEN_CSS_MAP: ReadonlyArray<readonly [keyof DynamicPaletteTokensDto, string]> = [
  ['bg', '--mf-bg'],
  ['surface', '--mf-surface'],
  ['surfaceDim', '--mf-surface-dim'],
  ['surfaceBright', '--mf-surface-bright'],
  ['surfaceLowest', '--mf-surface-lowest'],
  ['surfaceLow', '--mf-surface-low'],
  ['surfaceContainer', '--mf-surface-container'],
  ['surfaceHigh', '--mf-surface-high'],
  ['surfaceHighest', '--mf-surface-highest'],
  ['surfaceVariant', '--mf-surface-variant'],
  ['onSurface', '--mf-on-surface'],
  ['onSurfaceVariant', '--mf-on-surface-variant'],
  ['outline', '--mf-outline'],
  ['outlineVariant', '--mf-outline-variant'],
  ['primary', '--mf-primary'],
  ['onPrimary', '--mf-on-primary'],
  ['primaryContainer', '--mf-primary-container'],
  ['onPrimaryContainer', '--mf-on-primary-container'],
  ['secondary', '--mf-secondary'],
  ['onSecondary', '--mf-on-secondary'],
  ['secondaryContainer', '--mf-secondary-container'],
  ['onSecondaryContainer', '--mf-on-secondary-container'],
  ['tertiary', '--mf-tertiary'],
  ['onTertiary', '--mf-on-tertiary'],
  ['tertiaryContainer', '--mf-tertiary-container'],
  ['onTertiaryContainer', '--mf-on-tertiary-container'],
  ['error', '--mf-error'],
  ['onError', '--mf-on-error'],
  ['errorContainer', '--mf-error-container'],
  ['onErrorContainer', '--mf-on-error-container'],
];

export function applyDynamicPaletteToRoot(tokens: DynamicPaletteTokensDto | null): void {
  if (typeof document === 'undefined') return;
  const style = document.documentElement.style;
  if (!tokens) {
    for (const [, cssVar] of DYNAMIC_TOKEN_CSS_MAP) {
      style.removeProperty(cssVar);
    }
    return;
  }
  for (const [key, cssVar] of DYNAMIC_TOKEN_CSS_MAP) {
    style.setProperty(cssVar, tokens[key]);
  }
}

const DEFAULT_SETTINGS: UnifiedSettingsDto = {
  appLanguage: 'en',
  resolvedLanguage: 'en',
  themeMode: 'SYSTEM',
  dynamicColor: false,
  showHidden: false,
  viewMode: 'LIST',
  sort: { by: 'NAME', ascending: true, foldersFirst: true },
  showThumbnails: true,
  confirmOverwrite: true,
  openTextInBuiltInEditor: true,
  editorFontSp: 14,
  editorWrap: true,
  editorLineNumbers: true,
  rememberLastFolder: false,
  lastFolder: null,
  onboardingDone: false,
  favoritePickerSortByRecency: true,
  httpPort: 8080,
  httpRoot: null,
  httpReadOnly: false,
  hasHttpPin: false,
  ftpPort: 2121,
  ftpRoot: null,
  ftpAnonymous: true,
  ftpUsername: 'minifile',
  hasFtpPassword: false,
  ftpReadOnly: false,
  ftpPasvStart: 50000,
  ftpPasvEnd: 50100,
  ftpIdleTimeoutSec: 300,
  ftpKeepScreenOn: true,
  peerDeviceId: 'dev-local',
  peerDeviceName: 'Files',
  peerDiscoverable: true,
  peerConflictPolicy: 'RENAME',
  peerConfirmReceive: true,
  galleryAutoOpenMediaFolders: true,
  galleryShowRecentOnHome: true,
  galleryGroupBy: 'DAY',
  galleryGridDensity: 'MEDIUM',
  galleryVideoSort: 'RECENT',
  galleryExportFormat: 'ORIGINAL',
  galleryRemoveLocationOnExport: false,
  galleryIncludeLivePhotoVideo: true,
  galleryOnlinePlaceNames: false,
  diagnosticLoggingEnabled: false,
  agentFeedbackEmail: '',
  updateAutoCheck: true,
  updateIncludePre: false,
};

export interface AppContextValue {
  readonly platform: MiniFilePlatform;
  readonly ready: boolean;
  readonly capabilities: PlatformCapabilitiesDto;
  readonly settings: UnifiedSettingsDto;
  readonly resolvedDark: boolean;
  readonly lang: ResolvedAppLanguage;
  readonly t: (key: I18nKey, ...args: Array<string | number>) => string;

  readonly nav: NavigationState;
  readonly volumes: readonly VolumeDto[];
  readonly primaryBasePath: VfsPathString;
  readonly favorites: readonly FavoriteDto[];
  readonly servers: readonly ServerBookmarkDto[];
  readonly hasGoogleAccountAuth: boolean;
  readonly defaultGDriveClientId: string;
  readonly recentMedia: readonly GalleryItemDto[];
  readonly hasAllFilesAccess: boolean;
  readonly hasMediaLocation: boolean;
  readonly activeOperations: readonly OperationProgressEvent[];
  readonly failedOperations: readonly FailedOperationItem[];
  readonly transferSnapshot: TransferSnapshotDto | null;
  readonly incomingShare: IncomingShareStateDto | null;
  readonly apkUpdateState: ApkUpdateStateDto;
  readonly otaStatus: OtaStatusDto | null;
  readonly directoryEpoch: number;

  readonly modals: GlobalModalsState;
  readonly setModals: React.Dispatch<React.SetStateAction<GlobalModalsState>>;
  readonly snackbar: SnackbarItem | null;
  readonly showSnackbar: (message: string, actionLabel?: string, onAction?: () => void) => void;
  readonly dismissSnackbar: () => void;
  readonly handleBridgeError: (
    err: unknown,
    opts?: { pathHint?: VfsPathString | null; silent?: boolean },
  ) => BridgeErrorSummary;
  readonly openServerReauth: (serverId?: string, pathHint?: VfsPathString | null) => boolean;
  readonly openICloudPcsDialog: (req: { serverId: string; service: 'drive' | 'photos' }) => boolean;
  readonly retryFailedOperation: (operationId: string) => Promise<void>;
  readonly dismissFailedOperation: (operationId: string) => void;
  readonly invalidateDirectory: () => void;
  readonly requestMediaLocation: () => Promise<boolean>;

  // Data refreshers
  readonly refreshVolumes: () => Promise<void>;
  readonly refreshFavorites: () => Promise<void>;
  readonly refreshServers: () => Promise<void>;
  readonly refreshRecentMedia: () => Promise<void>;
  readonly refreshTransferSnapshot: () => Promise<void>;
  readonly updateSettings: (
    patch: Partial<UnifiedSettingsDto>,
    secrets?: { ftpPassword?: string; httpPin?: string; clearHttpPin?: boolean },
  ) => Promise<void>;

  // Navigation & actions
  readonly selectTab: (tab: MainTabId) => void;
  readonly openOverlay: (route: OverlayRoute) => void;
  readonly closeOverlay: () => void;
  readonly syncMediaViewerIndex: (index: number) => void;
  readonly openVolume: (volume: VolumeDto) => Promise<void>;
  readonly navigateToDir: (
    dir: VfsPathString,
    opts?: { rootVolumeName?: string; rootVolumeBase?: VfsPathString; lens?: 'FILES' | 'GALLERY' },
  ) => void;
  readonly navigateUp: () => void;
  readonly openFavoriteItem: (fav: FavoriteDto) => void;
  readonly openNode: (node: VfsNodeDto, mediaSiblings?: readonly VfsNodeDto[]) => Promise<void>;
  readonly openGalleryLibrary: (scope?: NavigationState['galleryScope']) => void;
  readonly setLens: (lens: 'FILES' | 'GALLERY') => void;
  readonly toggleSelect: (path: VfsPathString) => void;
  readonly setSelection: (paths: Iterable<VfsPathString>) => void;
  readonly clearSelection: () => void;
  readonly setSearch: (active: boolean, query?: string) => void;
  readonly putClipboard: (items: readonly VfsPathString[], mode: 'COPY' | 'MOVE') => void;
  readonly clearClipboard: () => void;
  readonly handleBack: () => boolean;
  readonly registerBackInterceptor: (fn: (() => boolean) | null) => void;
  readonly registerBackHandler: (fn: () => boolean) => () => void;
}

const AppContext = createContext<AppContextValue | null>(null);

export function useOptionalApp(): AppContextValue | null {
  return useContext(AppContext);
}

export function useApp(): AppContextValue {
  const ctx = useContext(AppContext);
  if (!ctx) throw new Error('useApp() must be used inside <AppProvider>');
  return ctx;
}

declare global {
  interface Window {
    __minifileHandleBack?: () => boolean;
    __minifilePlatform?: MiniFilePlatform;
    __minifileNativeSystemDark?: boolean;
    __minifileOnNativeSystemDarkChange?: (dark: boolean) => void;
  }
}

export function AppProvider({
  platform: explicitPlatform,
  onBootReady,
  children,
}: {
  platform?: MiniFilePlatform;
  onBootReady?: () => void;
  children: ReactNode;
}) {
  const platform = useMemo<MiniFilePlatform>(() => {
    if (explicitPlatform) return explicitPlatform;
    if (isCapacitorNativeRuntime()) return createCapacitorPlatform();
    return createMockPlatform();
  }, [explicitPlatform]);

  const [ready, setReady] = useState(false);
  const [capabilities, setCapabilities] = useState<PlatformCapabilitiesDto>(DEFAULT_MOCK_CAPABILITIES);
  const [settings, setSettings] = useState<UnifiedSettingsDto>(DEFAULT_SETTINGS);
  const [systemPrefersDark, setSystemPrefersDark] = useState<boolean>(() => {
    if (typeof window === 'undefined') return true;
    if (typeof window.__minifileNativeSystemDark === 'boolean') {
      return window.__minifileNativeSystemDark;
    }
    if (!window.matchMedia) return true;
    return window.matchMedia('(prefers-color-scheme: dark)').matches;
  });
  const [dynamicPalette, setDynamicPalette] = useState<DynamicPaletteResponseDto>({ supported: false });

  const [nav, setNav] = useState<NavigationState>(() => createInitialNavigationState());
  const [volumes, setVolumes] = useState<VolumeDto[]>([]);
  const [primaryBasePath, setPrimaryBasePath] = useState<VfsPathString>('file:///storage/emulated/0');
  const [favorites, setFavorites] = useState<FavoriteDto[]>([]);
  const [servers, setServers] = useState<ServerBookmarkDto[]>([]);
  const [hasGoogleAccountAuth, setHasGoogleAccountAuth] = useState(false);
  const [defaultGDriveClientId, setDefaultGDriveClientId] = useState('');
  const [recentMedia, setRecentMedia] = useState<GalleryItemDto[]>([]);
  const [hasAllFilesAccess, setHasAllFilesAccess] = useState(true);
  const [hasMediaLocation, setHasMediaLocation] = useState(true);
  const [activeOperations, setActiveOperations] = useState<OperationProgressEvent[]>([]);
  const [failedOperations, setFailedOperations] = useState<FailedOperationItem[]>([]);
  const [transferSnapshot, setTransferSnapshot] = useState<TransferSnapshotDto | null>(null);
  const [incomingShare, setIncomingShare] = useState<IncomingShareStateDto | null>(null);
  const [apkUpdateState, setApkUpdateState] = useState<ApkUpdateStateDto>({ phase: 'IDLE' });
  const [otaStatus, setOtaStatus] = useState<OtaStatusDto | null>(null);
  const [directoryEpoch, setDirectoryEpoch] = useState(0);

  const [modals, setModals] = useState<GlobalModalsState>({
    propertiesNode: null,
    favoritePicker: null,
    sendToDevicePaths: null,
    hotspotDirectOpen: false,
    qrManualFallbackOpen: false,
    activeOperationsOpen: false,
    conflictPrompt: null,
    nomediaOverviewOpen: false,
    feedbackDialogOpen: false,
    serverDialog: null,
  });

  const snackIdRef = useRef(1);
  const snackTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const [snackbar, setSnackbar] = useState<SnackbarItem | null>(null);
  const backInterceptorRef = useRef<(() => boolean) | null>(null);
  const backHandlersRef = useRef<Array<{ id: number; fn: () => boolean }>>([]);
  const backHandlerSeqRef = useRef(1);
  const navRef = useRef(nav);
  navRef.current = nav;
  const modalsRef = useRef(modals);
  modalsRef.current = modals;
  const serversRef = useRef(servers);
  serversRef.current = servers;

  const showSnackbar = useCallback(
    (message: string, actionLabel?: string, onAction?: () => void) => {
      if (snackTimerRef.current) clearTimeout(snackTimerRef.current);
      const id = snackIdRef.current++;
      setSnackbar({
        id,
        message,
        ...(actionLabel ? { actionLabel } : {}),
        ...(onAction ? { onAction } : {}),
      });
      snackTimerRef.current = setTimeout(() => {
        setSnackbar((curr) => (curr?.id === id ? null : curr));
      }, 4200);
    },
    [],
  );

  const dismissSnackbar = useCallback(() => {
    if (snackTimerRef.current) clearTimeout(snackTimerRef.current);
    setSnackbar(null);
  }, []);

  const resolvedDark = useMemo(() => {
    if (settings.themeMode === 'DARK') return true;
    if (settings.themeMode === 'LIGHT') return false;
    return systemPrefersDark;
  }, [settings.themeMode, systemPrefersDark]);

  const lang: ResolvedAppLanguage = settings.resolvedLanguage;

  const t = useCallback(
    (key: I18nKey, ...args: Array<string | number>) => translate(lang, key, ...args),
    [lang],
  );
  const tRef = useRef(t);
  tRef.current = t;

  const findServerByIdOrPath = useCallback(
    (serverId?: string, pathHint?: VfsPathString | null): ServerBookmarkDto | null => {
      if (serverId) {
        const direct = serversRef.current.find((s) => s.id === serverId);
        if (direct) return direct;
      }
      const candidatePath = pathHint ?? navRef.current.currentDir;
      if (candidatePath) {
        const parsed = parseVfsPath(candidatePath);
        if (
          parsed &&
          (parsed.scheme === 'gdrive' || parsed.scheme === 'icloud' || parsed.scheme === 'ftp')
        ) {
          const byPath = serversRef.current.find((s) => s.id === parsed.serverId);
          if (byPath) return byPath;
        }
      }
      return null;
    },
    [],
  );

  const openServerReauth = useCallback(
    (serverId?: string, pathHint?: VfsPathString | null): boolean => {
      const srv = findServerByIdOrPath(serverId, pathHint);
      if (!srv) return false;
      setModals((m) => ({
        ...m,
        serverDialog: { editing: srv, reauthMode: true },
      }));
      return true;
    },
    [findServerByIdOrPath],
  );

  const openICloudPcsDialog = useCallback(
    (req: { serverId: string; service: 'drive' | 'photos' }): boolean => {
      const srv = findServerByIdOrPath(req.serverId);
      setModals((m) => ({
        ...m,
        serverDialog: {
          editing: srv,
          pcsRequest: { serverId: req.serverId, service: req.service },
        },
      }));
      return true;
    },
    [findServerByIdOrPath],
  );

  const handleBridgeError = useCallback(
    (
      err: unknown,
      opts?: { pathHint?: VfsPathString | null; silent?: boolean },
    ): BridgeErrorSummary => {
      const info = extractBridgeErrorInfo(err);
      const dataServerId =
        typeof info.data?.serverId === 'string' ? info.data.serverId : undefined;
      const srv = findServerByIdOrPath(dataServerId, opts?.pathHint);
      const resolvedServerId = dataServerId ?? srv?.id;

      if (info.code === 'ICLOUD_PCS_REQUIRED' && resolvedServerId) {
        const service: 'drive' | 'photos' =
          info.data?.service === 'photos' ? 'photos' : 'drive';
        const pcsRequest = { serverId: resolvedServerId, service };
        openICloudPcsDialog(pcsRequest);
        if (!opts?.silent) {
          showSnackbar(
            tRef.current('icloud_pcs_prompt', srv?.name ?? resolvedServerId),
            tRef.current('icloud_approve_pcs'),
            () => openICloudPcsDialog(pcsRequest),
          );
        }
        return { message: info.message, code: info.code, pcsRequest };
      }

      if (info.code === 'AUTH_REQUIRED' && resolvedServerId) {
        if (!opts?.silent) {
          showSnackbar(
            tRef.current('auth_expired_prompt', srv?.name ?? resolvedServerId),
            tRef.current('reauthenticate'),
            () => {
              openServerReauth(resolvedServerId, opts?.pathHint);
            },
          );
        }
        return { message: info.message, code: info.code, authServerId: resolvedServerId };
      }

      if (!opts?.silent) {
        showSnackbar(info.message);
      }
      return {
        message: info.message,
        ...(info.code ? { code: info.code } : {}),
      };
    },
    [findServerByIdOrPath, openICloudPcsDialog, openServerReauth, showSnackbar],
  );

  const invalidateDirectory = useCallback(() => {
    setDirectoryEpoch((e) => e + 1);
  }, []);

  const retryFailedOperation = useCallback(
    async (operationId: string) => {
      setFailedOperations((prev) => prev.filter((op) => op.id !== operationId));
      try {
        await platform.vfs.retryOperation({ operationId });
      } catch (err) {
        handleBridgeError(err);
      }
    },
    [platform, handleBridgeError],
  );

  const dismissFailedOperation = useCallback((operationId: string) => {
    setFailedOperations((prev) => prev.filter((op) => op.id !== operationId));
  }, []);

  const requestMediaLocation = useCallback(async (): Promise<boolean> => {
    try {
      const res = await platform.system.requestMediaLocationPermission();
      setHasMediaLocation(res.granted);
      return res.granted;
    } catch (err) {
      handleBridgeError(err);
      return false;
    }
  }, [platform, handleBridgeError]);

  // Track OS prefers-color-scheme (with authoritative native host override on Android)
  useEffect(() => {
    if (typeof window === 'undefined') return;
    const onNativeChange = (dark: boolean) => {
      setSystemPrefersDark(Boolean(dark));
    };
    window.__minifileOnNativeSystemDarkChange = onNativeChange;
    if (typeof window.__minifileNativeSystemDark === 'boolean') {
      setSystemPrefersDark(window.__minifileNativeSystemDark);
    }
    if (!window.matchMedia) {
      return () => {
        if (window.__minifileOnNativeSystemDarkChange === onNativeChange) {
          delete window.__minifileOnNativeSystemDarkChange;
        }
      };
    }
    const mq = window.matchMedia('(prefers-color-scheme: dark)');
    const handler = (ev: MediaQueryListEvent) => {
      // On hosts that push authoritative OS night-mode state (Android Configuration.UI_MODE_NIGHT_MASK),
      // ignore potentially stale WebView prefers-color-scheme events.
      if (typeof window.__minifileNativeSystemDark === 'boolean') return;
      setSystemPrefersDark(ev.matches);
    };
    mq.addEventListener('change', handler);
    return () => {
      mq.removeEventListener('change', handler);
      if (window.__minifileOnNativeSystemDarkChange === onNativeChange) {
        delete window.__minifileOnNativeSystemDarkChange;
      }
    };
  }, []);

  // Apply data-theme, <html lang>, system bars, and Android 12+ Material You CSSOM tokens
  useLayoutEffect(() => {
    if (typeof document !== 'undefined') {
      document.documentElement.dataset.theme = resolvedDark ? 'dark' : 'light';
      document.documentElement.lang = lang === 'zh' ? 'zh-CN' : lang;
    }
    if (ready) {
      void platform.system.setSystemBarTheme({ dark: resolvedDark }).catch(() => {});
    }

    if (capabilities.hasDynamicColor && settings.dynamicColor && dynamicPalette.supported) {
      applyDynamicPaletteToRoot(
        resolvedDark ? dynamicPalette.dark ?? null : dynamicPalette.light ?? null,
      );
    } else {
      applyDynamicPaletteToRoot(null);
    }
  }, [
    ready,
    resolvedDark,
    lang,
    platform,
    capabilities.hasDynamicColor,
    settings.dynamicColor,
    dynamicPalette,
  ]);

  const refreshVolumes = useCallback(async () => {
    const res = await platform.vfs.listVolumes();
    setVolumes(res.volumes);
    setPrimaryBasePath(res.primaryBasePath);
  }, [platform]);

  const refreshFavorites = useCallback(async () => {
    const res = await platform.vfs.listFavorites();
    setFavorites(res.favorites);
  }, [platform]);

  const refreshServers = useCallback(async () => {
    const res = await platform.vfs.listServers();
    setServers(res.servers);
    setHasGoogleAccountAuth(res.hasGoogleAccountAuth);
    setDefaultGDriveClientId(res.defaultGDriveClientId);
  }, [platform]);

  const refreshRecentMedia = useCallback(async () => {
    const res = await platform.gallery.getRecentMedia({ limit: 8 });
    setRecentMedia(res.items);
  }, [platform]);

  const refreshTransferSnapshot = useCallback(async () => {
    const snap = await platform.transfer.getTransferSnapshot();
    setTransferSnapshot(snap);
  }, [platform]);

  const updateSettings = useCallback(
    async (
      patch: Partial<UnifiedSettingsDto>,
      secrets?: { ftpPassword?: string; httpPin?: string; clearHttpPin?: boolean },
    ) => {
      const res = await platform.system.updateSettings({
        patch,
        ...(secrets?.ftpPassword !== undefined ? { ftpPassword: secrets.ftpPassword } : {}),
        ...(secrets?.httpPin !== undefined ? { httpPin: secrets.httpPin } : {}),
        ...(secrets?.clearHttpPin !== undefined ? { clearHttpPin: secrets.clearHttpPin } : {}),
      });
      setSettings(res.settings);
    },
    [platform],
  );

  // Initial boot sequence + event listeners
  useEffect(() => {
    let cancelled = false;
    const handles: PluginListenerHandle[] = [];
    if (typeof window !== 'undefined') {
      window.__minifilePlatform = platform;
    }

    const boot = async () => {
      try {
        const [caps, settingsRes, vols, favs, srvs, perms, shareRes, opsRes, tSnap, otaRes, restored] =
          await Promise.all([
            platform.system.getCapabilities(),
            platform.system.getSettings(),
            platform.vfs.listVolumes(),
            platform.vfs.listFavorites(),
            platform.vfs.listServers(),
            platform.system.getStoragePermissionState(),
            platform.vfs.getPendingIncomingShare(),
            platform.vfs.getActiveOperations(),
            platform.transfer.getTransferSnapshot(),
            platform.ota.getStatus().catch(() => null),
            platform.system.restoreNavigationState().catch(
              (): {
                state: null;
                openTab?: MainTabId;
                openOverlay?: 'FAVORITES';
              } => ({ state: null }),
            ),
          ]);
        if (cancelled) return;

        setCapabilities(caps);
        setSettings(settingsRes.settings);
        setVolumes(vols.volumes);
        setPrimaryBasePath(vols.primaryBasePath);
        setFavorites(favs.favorites);
        setServers(srvs.servers);
        setHasGoogleAccountAuth(srvs.hasGoogleAccountAuth);
        setDefaultGDriveClientId(srvs.defaultGDriveClientId);
        setHasAllFilesAccess(perms.hasAllFilesAccess);
        setHasMediaLocation(perms.hasMediaLocation);
        setIncomingShare(shareRes.share);
        setActiveOperations(opsRes.operations);
        setTransferSnapshot(tSnap);
        setOtaStatus(otaRes);

        if (caps.hasDynamicColor) {
          platform.system
            .getDynamicPalette()
            .then((pal) => {
              if (!cancelled) setDynamicPalette(pal);
            })
            .catch(() => {});
        }
        if (caps.hasAndroidApkUpdater) {
          platform.system
            .getApkUpdateState()
            .then((u) => {
              if (!cancelled) setApkUpdateState(u.state);
            })
            .catch(() => {});
        }
        if (settingsRes.settings.galleryShowRecentOnHome) {
          platform.gallery
            .getRecentMedia({ limit: 8 })
            .then((r) => {
              if (!cancelled) setRecentMedia(r.items);
            })
            .catch(() => {});
        }

        if (restored.state || restored.openTab || restored.openOverlay) {
          setNav(() => {
            let next = createInitialNavigationState(restored.state);
            if (restored.openTab) next = navSelectTab(next, restored.openTab);
            if (restored.openOverlay === 'FAVORITES') next = navOpenOverlay(next, { kind: 'FAVORITES' });
            return next;
          });
        } else if (settingsRes.settings.rememberLastFolder && settingsRes.settings.lastFolder) {
          setNav((curr) => navToDir(curr, settingsRes.settings.lastFolder!));
        }

        setReady(true);
        void platform.ota.confirmBootHealthy().catch(() => {});
        onBootReady?.();
      } catch {
        if (!cancelled) setReady(true);
      }
    };

    const addL = (p: Promise<PluginListenerHandle>) => {
      void p
        .then((h) => {
          if (cancelled) void h.remove();
          else handles.push(h);
        })
        .catch(() => {});
    };

    addL(platform.vfs.addListener('volumesChanged', ({ volumes: v }) => setVolumes(v)));
    addL(
      platform.vfs.addListener('directoryInvalidated', () => setDirectoryEpoch((e) => e + 1)),
    );
    addL(platform.vfs.addListener('operationProgress', ({ active }) => setActiveOperations(active)));
    addL(
      platform.vfs.addListener('operationCompleted', (ev) => {
        setDirectoryEpoch((e) => e + 1);
        if (ev.error && ev.canRetry) {
          setFailedOperations((prev) => [
            {
              id: ev.id,
              kind: ev.kind,
              message: ev.message,
              error: ev.error!,
              timestampMs: Date.now(),
            },
            ...prev.filter((item) => item.id !== ev.id),
          ].slice(0, 20));
        } else if (!ev.error) {
          setFailedOperations((prev) => prev.filter((item) => item.id !== ev.id));
        }

        if (ev.pcsICloudRequest) {
          const pcs = ev.pcsICloudRequest;
          const srv = serversRef.current.find((s) => s.id === pcs.serverId);
          showSnackbar(
            ev.error || tRef.current('icloud_pcs_prompt', srv?.name ?? pcs.serverId),
            tRef.current('icloud_approve_pcs'),
            () => openICloudPcsDialog(pcs),
          );
          return;
        }
        const reauthId = ev.reauthGDriveServerId || ev.reauthICloudServerId;
        if (reauthId) {
          const srv = serversRef.current.find((s) => s.id === reauthId);
          showSnackbar(
            ev.error || tRef.current('auth_expired_prompt', srv?.name ?? reauthId),
            tRef.current('reauthenticate'),
            () => {
              openServerReauth(reauthId);
            },
          );
          return;
        }
        if (ev.error && ev.canRetry) {
          showSnackbar(ev.error, tRef.current('retry'), () => {
            void retryFailedOperation(ev.id);
          });
          return;
        }
        showSnackbar(
          ev.error ? ev.error : ev.message,
          ev.destinationToOpen ? ev.openLabel || tRef.current('open') : undefined,
          ev.destinationToOpen
            ? () => setNav((curr) => navToDir(curr, ev.destinationToOpen!))
            : undefined,
        );
      }),
    );
    addL(
      platform.vfs.addListener('conflictPrompt', (ev) => {
        setModals((m) => ({ ...m, conflictPrompt: ev }));
      }),
    );
    addL(platform.vfs.addListener('incomingShareUpdated', ({ share }) => setIncomingShare(share)));

    addL(platform.gallery.addListener('recentMediaUpdated', ({ items }) => setRecentMedia(items)));

    addL(
      platform.transfer.addListener('peersChanged', ({ peers, isScanning }) => {
        setTransferSnapshot((s) => (s ? { ...s, peers, isScanning } : s));
      }),
    );
    addL(
      platform.transfer.addListener('serverStateChanged', ({ server }) => {
        setTransferSnapshot((s) => (s ? { ...s, server } : s));
      }),
    );
    addL(
      platform.transfer.addListener('activityLogUpdated', ({ rows }) => {
        setTransferSnapshot((s) => (s ? { ...s, activityLog: rows } : s));
      }),
    );
    addL(
      platform.transfer.addListener('hotspotStateChanged', ({ hotspot }) => {
        setTransferSnapshot((s) => (s ? { ...s, hotspot } : s));
      }),
    );
    addL(
      platform.transfer.addListener('pendingConsentChanged', ({ consent }) => {
        setTransferSnapshot((s) => (s ? { ...s, pendingConsent: consent } : s));
      }),
    );
    addL(
      platform.transfer.addListener('bleLinkUiChanged', ({ linkUi }) => {
        setTransferSnapshot((s) => (s ? { ...s, bleLinkUi: linkUi } : s));
      }),
    );
    addL(
      platform.transfer.addListener('joinStateChanged', ({ joinState }) => {
        setTransferSnapshot((s) => (s ? { ...s, joinState } : s));
      }),
    );
    addL(
      platform.transfer.addListener('bleAvailabilityChanged', ({ availability, banner }) => {
        setTransferSnapshot((s) =>
          s
            ? {
                ...s,
                bleAvailability: availability,
                ...(banner ? { bleBanner: banner } : {}),
              }
            : s,
        );
      }),
    );
    addL(
      platform.transfer.addListener('deepLinkTransferTab', ({ message }) => {
        setNav((curr) => navSelectTab(curr, 'TRANSFER'));
        if (message) showSnackbar(message);
      }),
    );

    addL(platform.system.addListener('settingsChanged', ({ settings: s }) => setSettings(s)));
    addL(platform.system.addListener('dynamicPaletteChanged', (pal) => setDynamicPalette(pal)));
    addL(
      platform.system.addListener('storagePermissionChanged', ({ hasAllFilesAccess: ok, hasMediaLocation: loc }) => {
        setHasAllFilesAccess(ok);
        setHasMediaLocation(loc);
      }),
    );
    addL(platform.system.addListener('apkUpdateStateChanged', ({ state }) => setApkUpdateState(state)));
    addL(
      platform.system.addListener('silentApkUpdateAvailable', ({ tagName }) => {
        showSnackbar(`Update ${tagName} available`, 'View', () =>
          setNav((curr) => navSelectTab(curr, 'SETTINGS')),
        );
      }),
    );
    addL(
      platform.system.addListener('openTabIntent', ({ openTab, openOverlay: ov }) => {
        setNav((curr) => {
          let next = curr;
          if (openTab) next = navSelectTab(next, openTab);
          if (ov === 'FAVORITES') next = navOpenOverlay(next, { kind: 'FAVORITES' });
          return next;
        });
      }),
    );
    addL(
      platform.system.addListener('toastMessage', ({ message, actionLabel, actionPath }) => {
        showSnackbar(
          message,
          actionLabel,
          actionPath ? () => setNav((curr) => navToDir(curr, actionPath)) : undefined,
        );
      }),
    );

    void boot();

    return () => {
      cancelled = true;
      for (const h of handles) void h.remove();
    };
  }, [platform, onBootReady, showSnackbar, openICloudPcsDialog, openServerReauth, retryFailedOperation]);

  // Persist navigation state across process death
  useEffect(() => {
    if (!ready) return;
    void platform.system.saveNavigationState({ state: toPersistedNavState(nav) }).catch(() => {});
  }, [ready, nav.activeTab, nav.currentDir, nav.rootVolumeBase, nav.rootVolumeName, nav.lens, nav.galleryScope, platform]);

  // P1-19: Persist lastFolder when rememberLastFolder is enabled
  useEffect(() => {
    if (!ready || !settings.rememberLastFolder || !nav.currentDir) return;
    if (nav.currentDir === settings.lastFolder) return;
    void updateSettings({ lastFolder: nav.currentDir }).catch(() => {});
  }, [ready, settings.rememberLastFolder, settings.lastFolder, nav.currentDir, updateSettings]);

  // Navigation actions
  const selectTab = useCallback((tab: MainTabId) => setNav((c) => navSelectTab(c, tab)), []);
  const openOverlay = useCallback((route: OverlayRoute) => setNav((c) => navOpenOverlay(c, route)), []);
  const closeOverlay = useCallback(() => setNav((c) => navCloseOverlay(c)), []);
  const syncMediaViewerIndex = useCallback((index: number) => {
    setNav((c) => {
      if (c.overlay?.kind !== 'MEDIA_VIEWER' || c.overlay.initialIndex === index) return c;
      return { ...c, overlay: { ...c.overlay, initialIndex: index } };
    });
  }, []);

  const openVolume = useCallback(
    async (vol: VolumeDto) => {
      if (vol.needsGrant || !vol.rootPath) {
        const res = await platform.vfs.mountFolder({ volumeId: vol.id });
        if (res.mounted?.rootPath) {
          setNav((c) => navOpenVolumeRoot(c, res.mounted!.rootPath!, res.mounted!.name));
        }
        return;
      }
      setNav((c) => navOpenVolumeRoot(c, vol.rootPath!, vol.name));
    },
    [platform],
  );

  const navigateToDir = useCallback(
    (
      dir: VfsPathString,
      opts?: { rootVolumeName?: string; rootVolumeBase?: VfsPathString; lens?: 'FILES' | 'GALLERY' },
    ) => {
      setNav((c) => navToDir(c, dir, opts));
    },
    [],
  );

  const navigateUp = useCallback(() => setNav((c) => navUpOrHome(c)), []);

  const openFavoriteItem = useCallback(
    (fav: FavoriteDto) => {
      void platform.vfs.touchFavorite({ id: fav.id }).catch(() => {});
      setNav((c) => navOpenFavorite(c, fav));
    },
    [platform],
  );

  const openNode = useCallback(
    async (node: VfsNodeDto, mediaSiblings?: readonly VfsNodeDto[]) => {
      if (node.isDirectory) {
        setNav((c) => navToDir(c, node.path));
        return;
      }
      const route = overlayForFilePath(node.path, node.mimeType);
      if (route?.kind === 'MEDIA_VIEWER' && mediaSiblings && mediaSiblings.length > 0) {
        const paths = mediaSiblings.map((n) => n.path);
        const itemKinds: Record<string, 'IMAGE' | 'VIDEO'> = {};
        const itemNames: Record<string, string> = {};
        for (const sib of mediaSiblings) {
          itemNames[sib.path] = sib.name;
          itemKinds[sib.path] = sib.mimeType.startsWith('video/') ? 'VIDEO' : 'IMAGE';
        }
        const idx = Math.max(0, paths.indexOf(node.path));
        setNav((c) =>
          navOpenOverlay(c, {
            kind: 'MEDIA_VIEWER',
            paths,
            initialIndex: idx,
            itemKinds,
            itemNames,
          }),
        );
        return;
      }
      if (route?.kind === 'MEDIA_VIEWER') {
        setNav((c) =>
          navOpenOverlay(c, {
            ...route,
            itemKinds: { [node.path]: node.mimeType.startsWith('video/') ? 'VIDEO' : 'IMAGE' },
            itemNames: { [node.path]: node.name },
          }),
        );
        return;
      }
      if (route) {
        setNav((c) => navOpenOverlay(c, route));
        return;
      }
      await platform.vfs.openExternally({ path: node.path, chooser: false });
    },
    [platform],
  );

  const openGalleryLibrary = useCallback((scope?: NavigationState['galleryScope']) => {
    setNav((c) => navOpenGalleryLibrary(c, scope ?? { kind: 'LIBRARY' }));
  }, []);

  const setLens = useCallback((lens: 'FILES' | 'GALLERY') => {
    setNav((c) => ({ ...c, lens }));
  }, []);

  const toggleSelect = useCallback((path: VfsPathString) => setNav((c) => navToggleSelection(c, path)), []);
  const setSelection = useCallback((paths: Iterable<VfsPathString>) => setNav((c) => navSetSelection(c, paths)), []);
  const clearSelection = useCallback(() => setNav((c) => navClearSelection(c)), []);
  const setSearch = useCallback((active: boolean, query?: string) => {
    setNav((c) => navSetSearchState(c, active, query));
  }, []);
  const putClipboard = useCallback((items: readonly VfsPathString[], mode: 'COPY' | 'MOVE') => {
    setNav((c) => navSetClipboard(c, items, mode));
  }, []);
  const clearClipboard = useCallback(() => setNav((c) => navClearClipboard(c)), []);

  const registerBackInterceptor = useCallback((fn: (() => boolean) | null) => {
    backInterceptorRef.current = fn;
  }, []);

  const registerBackHandler = useCallback((fn: () => boolean) => {
    const id = backHandlerSeqRef.current++;
    backHandlersRef.current.push({ id, fn });
    return () => {
      backHandlersRef.current = backHandlersRef.current.filter((entry) => entry.id !== id);
    };
  }, []);

  const handleBack = useCallback((): boolean => {
    // LIFO modal/sheet back stack checked FIRST so local dialogs ALWAYS close before leaving folder
    const stack = backHandlersRef.current;
    for (let i = stack.length - 1; i >= 0; i--) {
      const entry = stack[i];
      if (entry && entry.fn()) {
        return true;
      }
    }
    if (backInterceptorRef.current?.()) {
      return true;
    }
    const m = modalsRef.current;
    if (m.conflictPrompt) return true;
    if (
      m.serverDialog ||
      m.propertiesNode ||
      m.favoritePicker ||
      m.sendToDevicePaths ||
      m.hotspotDirectOpen ||
      m.qrManualFallbackOpen ||
      m.activeOperationsOpen ||
      m.nomediaOverviewOpen ||
      m.feedbackDialogOpen
    ) {
      setModals((prev) => ({
        ...prev,
        serverDialog: null,
        propertiesNode: null,
        favoritePicker: null,
        sendToDevicePaths: null,
        hotspotDirectOpen: false,
        qrManualFallbackOpen: false,
        activeOperationsOpen: false,
        nomediaOverviewOpen: false,
        feedbackDialogOpen: false,
      }));
      return true;
    }
    const curr = navRef.current;
    if (!canHandleBack(curr)) return false;
    const result = handleBackNavigation(curr);
    setNav(result.state);
    return result.handled;
  }, []);

  useEffect(() => {
    if (typeof window === 'undefined') return;
    window.__minifileHandleBack = handleBack;
    return () => {
      delete window.__minifileHandleBack;
    };
  }, [handleBack]);

  const value: AppContextValue = {
    platform,
    ready,
    capabilities,
    settings,
    resolvedDark,
    lang,
    t,
    nav,
    volumes,
    primaryBasePath,
    favorites,
    servers,
    hasGoogleAccountAuth,
    defaultGDriveClientId,
    recentMedia,
    hasAllFilesAccess,
    hasMediaLocation,
    activeOperations,
    failedOperations,
    transferSnapshot,
    incomingShare,
    apkUpdateState,
    otaStatus,
    directoryEpoch,
    modals,
    setModals,
    snackbar,
    showSnackbar,
    dismissSnackbar,
    handleBridgeError,
    openServerReauth,
    openICloudPcsDialog,
    retryFailedOperation,
    dismissFailedOperation,
    invalidateDirectory,
    requestMediaLocation,
    refreshVolumes,
    refreshFavorites,
    refreshServers,
    refreshRecentMedia,
    refreshTransferSnapshot,
    updateSettings,
    selectTab,
    openOverlay,
    closeOverlay,
    syncMediaViewerIndex,
    openVolume,
    navigateToDir,
    navigateUp,
    openFavoriteItem,
    openNode,
    openGalleryLibrary,
    setLens,
    toggleSelect,
    setSelection,
    clearSelection,
    setSearch,
    putClipboard,
    clearClipboard,
    handleBack,
    registerBackInterceptor,
    registerBackHandler,
  };

  return <AppContext.Provider value={value}>{children}</AppContext.Provider>;
}
