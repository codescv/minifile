/**
 * Rich, deterministic in-memory `MiniFilePlatform` implementation for Vitest,
 * Vite dev preview (`pnpm dev:ui`), and Playwright E2E testing.
 *
 * Supports URL query overrides in browser environments:
 * - `?platform=android|ios`  (switches Android vs iOS `PlatformCapabilitiesDto` & storage tree)
 * - `?theme=dark|light|system`
 * - `?lang=en|zh|ja|system`
 * - `?share=1`               (seeds an active incoming share session)
 * - `?consent=1`             (seeds a pending incoming transfer consent prompt)
 * - `?dynamic=1`             (enables Android 12+ Material You dynamic color preview)
 * - `?photoAuth=notDetermined|authorized|limited|denied` (iOS PhotoKit permission state)
 * - `?apkUpdate=available`   (pre-populates an Android APK update notice)
 */

import type { PlatformCapabilitiesDto } from '../capabilities.js';
import {
  DIRECTORY_SNAPSHOT_DEFAULT_LIMIT,
  DIRECTORY_SNAPSHOT_MAX_ACTIVE,
  DIRECTORY_SNAPSHOT_MAX_LIMIT,
  GALLERY_SNAPSHOT_DEFAULT_LIMIT,
  GALLERY_SNAPSHOT_MAX_ACTIVE,
  GALLERY_SNAPSHOT_MAX_LIMIT,
  type ActivityLogRowDto,
  type ApkUpdateStateDto,
  type AppLanguageSetting,
  type BleAvailability,
  type BleLinkUiDto,
  type BomKind,
  type DirectorySortDto,
  type DynamicPaletteResponseDto,
  type FavoriteDto,
  type GalleryAlbumDto,
  type GalleryItemDto,
  type GallerySnapshotHeaderDto,
  type GDriveSignInStateDto,
  type HotspotJoinStateDto,
  type HotspotStateDto,
  type ICloudSignInStateDto,
  type ImageEditRecipeDto,
  type IncomingConsentDto,
  type IncomingShareStateDto,
  type LineEndingKind,
  type MiniFileGalleryEvents,
  type MiniFileGalleryPlugin,
  type MiniFileOtaPlugin,
  type MiniFilePlatform,
  type MiniFileSystemEvents,
  type MiniFileSystemPlugin,
  type MiniFileTransferEvents,
  type MiniFileTransferPlugin,
  type MiniFileVfsEvents,
  type MiniFileVfsPlugin,
  type OperationProgressEvent,
  type OtaStatusDto,
  type PeerInfoDto,
  type PersistedNavStateDto,
  type PhotoAuthStatus,
  type PluginListenerHandle,
  type ResolvedAppLanguage,
  type ServerBookmarkDto,
  type ServerStateDto,
  type SnapshotIndexRangeDto,
  type ThemeModeSetting,
  type TimelineSectionDto,
  type TransferSnapshotDto,
  type UnifiedSettingsDto,
  type VfsNodeDto,
  type VfsPathString,
  type VolumeDto,
  type ZipEntryDto,
} from '../contracts.js';
import {
  displayNameOfVfsPath,
  guessMimeType,
  isHiddenName,
  isImageOrVideoNode,
  isSameOrDescendantPath,
  joinVfsChild,
  parentOfVfsPath,
  sortVfsNodes,
  validateFileName,
} from '../formatters.js';
import { encodeTextToQrMatrixDto } from '../qr-svg.js';
import {
  buildImageStreamUrl,
  buildMediaStreamUrl,
  buildPdfPageStreamUrl,
  buildThumbStreamUrl,
  type ImageStreamUrlOptions,
  type PdfPageStreamUrlOptions,
  type ThumbStreamUrlOptions,
} from '../stream-urls.js';

export interface MockPlatformOptions {
  platform?: 'android' | 'ios';
  themeMode?: ThemeModeSetting;
  appLanguage?: AppLanguageSetting;
  dynamicColor?: boolean;
  seedIncomingShare?: boolean;
  seedPendingConsent?: boolean;
  photoAuthStatus?: PhotoAuthStatus;
  seedApkUpdateAvailable?: boolean;
}

class TypedEventBus<Events extends object> {
  private readonly listeners = new Map<keyof Events, Set<(payload: never) => void>>();

  addListener<K extends keyof Events>(
    event: K,
    cb: (payload: Events[K]) => void,
  ): Promise<PluginListenerHandle> {
    let set = this.listeners.get(event);
    if (!set) {
      set = new Set();
      this.listeners.set(event, set);
    }
    set.add(cb as (payload: never) => void);
    return Promise.resolve({
      remove: async () => {
        set?.delete(cb as (payload: never) => void);
      },
    });
  }

  emit<K extends keyof Events>(event: K, payload: Events[K]): void {
    const set = this.listeners.get(event);
    if (!set) return;
    for (const cb of [...set]) {
      (cb as (p: Events[K]) => void)(payload);
    }
  }
}

function makeOpaqueToken(seed: string): string {
  // Deterministic 48-char base64url-nopad token conforming to R2-3 wire pattern (>= 38 chars, no dots)
  const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
  let h1 = 0x811c9dc5;
  let h2 = 0x9e3779b9;
  for (let i = 0; i < seed.length; i++) {
    const c = seed.charCodeAt(i);
    h1 = Math.imul(h1 ^ c, 0x01000193) >>> 0;
    h2 = Math.imul(h2 ^ (c + i), 0x85ebca6b) >>> 0;
  }
  let out = '';
  for (let i = 0; i < 48; i++) {
    h1 = Math.imul(h1 ^ (h2 >>> 13), 0x27d4eb2d) >>> 0;
    h2 = (Math.imul(h2, 1664525) + 1013904223 + i) >>> 0;
    out += alphabet[(h1 ^ h2) & 63]!;
  }
  return out;
}

function svgToDataUri(svg: string): string {
  const bytes = new TextEncoder().encode(svg);
  let binary = '';
  for (let i = 0; i < bytes.length; i++) {
    binary += String.fromCharCode(bytes[i] ?? 0);
  }
  return `data:image/svg+xml;base64,${btoa(binary)}`;
}

const MOCK_PALETTES = [
  ['#1d3557', '#457b9d', '#a8dadc'],
  ['#2b2d42', '#5c6b9c', '#b0c6ff'],
  ['#1b4332', '#40916c', '#a5d0be'],
  ['#3d2c2e', '#9e4770', '#f2b5d4'],
  ['#232946', '#3d5a80', '#98c1d9'],
  ['#2f3e46', '#52796f', '#cad2c5'],
] as const;

function hashIndex(seed: string, mod: number): number {
  let h = 2166136261;
  for (let i = 0; i < seed.length; i++) {
    h ^= seed.charCodeAt(i);
    h = Math.imul(h, 16777619) >>> 0;
  }
  return h % mod;
}

/** Generates a crisp deterministic SVG preview image (strict CSP `img-src data:` compliant). */
export function buildMockMediaSvgDataUri(
  seed: string,
  _label: string,
  kind: 'IMAGE' | 'VIDEO' = 'IMAGE',
  width = 320,
  height = 320,
): string {
  const w = Math.max(64, Math.round(width));
  const h = Math.max(64, Math.round(height));
  const palette = MOCK_PALETTES[hashIndex(seed, MOCK_PALETTES.length)]!;
  const sunX = Math.round((85 + hashIndex(`${seed}:x`, 150)) * (w / 320));
  const sunY = Math.round((64 + hashIndex(`${seed}:y`, 64)) * (h / 320));
  const cx = Math.round(w / 2);
  const cy = Math.round(h / 2);
  const playOverlay =
    kind === 'VIDEO'
      ? `<circle cx="${cx}" cy="${cy}" r="30" fill="rgba(18,20,25,0.68)"/><polygon points="${cx - 9},${cy - 15} ${cx + 18},${cy} ${cx - 9},${cy + 15}" fill="#ffffff"/>`
      : '';
  const svg = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${w} ${h}" width="${w}" height="${h}">
  <defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1">
    <stop offset="0%" stop-color="${palette[0]}"/>
    <stop offset="55%" stop-color="${palette[1]}"/>
    <stop offset="100%" stop-color="${palette[2]}"/>
  </linearGradient></defs>
  <rect width="${w}" height="${h}" fill="url(#g)"/>
  <circle cx="${sunX}" cy="${sunY}" r="34" fill="rgba(255,255,255,0.24)"/>
  <path d="M0 ${Math.round(h * 0.77)} L${Math.round(w * 0.24)} ${Math.round(h * 0.49)} L${Math.round(w * 0.48)} ${Math.round(h * 0.7)} L${Math.round(w * 0.73)} ${Math.round(h * 0.44)} L${w} ${Math.round(h * 0.73)} L${w} ${h} L0 ${h} Z" fill="rgba(15,18,24,0.34)"/>
  <path d="M0 ${Math.round(h * 0.87)} L${Math.round(w * 0.35)} ${Math.round(h * 0.64)} L${Math.round(w * 0.67)} ${Math.round(h * 0.83)} L${Math.round(w * 0.89)} ${Math.round(h * 0.62)} L${w} ${Math.round(h * 0.77)} L${w} ${h} L0 ${h} Z" fill="rgba(15,18,24,0.48)"/>
  ${playOverlay}
</svg>`;
  return svgToDataUri(svg);
}

export function buildMockPdfPageSvgDataUri(pageIndex: number, title = 'MiniFile v2.0.0'): string {
  const safeTitle = title.replace(/[<>&"']/g, '').slice(0, 32);
  const svg = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 612 792" width="612" height="792">
  <rect width="612" height="792" fill="#faf9fd"/>
  <rect x="48" y="48" width="516" height="44" rx="8" fill="#2b5bbf"/>
  <text x="68" y="76" fill="#ffffff" font-family="system-ui,sans-serif" font-size="20" font-weight="700">${safeTitle} — Page ${pageIndex + 1}</text>
  <text x="56" y="132" fill="#1a1b20" font-family="system-ui,sans-serif" font-size="15" font-weight="600">Unified Capacitor 8 Architecture Overview</text>
  <rect x="56" y="152" width="480" height="10" rx="4" fill="#c5c6d0"/>
  <rect x="56" y="174" width="440" height="10" rx="4" fill="#d6d7e0"/>
  <rect x="56" y="196" width="465" height="10" rx="4" fill="#d6d7e0"/>
  <rect x="56" y="232" width="500" height="160" rx="12" fill="#eeeef3" stroke="#c5c6d0"/>
  <text x="76" y="270" fill="#2b5bbf" font-family="ui-monospace,monospace" font-size="13">/_minifile_stream_/pdf/session/page/${pageIndex}</text>
  <text x="76" y="302" fill="#44464f" font-family="system-ui,sans-serif" font-size="13">Native PdfRenderer (Android) &amp; PDFKit (iOS)</text>
  <text x="76" y="330" fill="#44464f" font-family="system-ui,sans-serif" font-size="13">Zero-copy streaming with AES-256-GCM opaque tokens</text>
  <rect x="56" y="424" width="490" height="10" rx="4" fill="#c5c6d0"/>
  <rect x="56" y="446" width="420" height="10" rx="4" fill="#d6d7e0"/>
  <rect x="56" y="468" width="460" height="10" rx="4" fill="#d6d7e0"/>
  <rect x="56" y="490" width="390" height="10" rx="4" fill="#d6d7e0"/>
  <text x="278" y="756" fill="#44464f" font-family="system-ui,sans-serif" font-size="12">Page ${pageIndex + 1}</text>
</svg>`;
  return svgToDataUri(svg);
}

const mockTokenPreviewRegistry = new Map<string, string>();

/**
 * Resolves a thumbnail image `src` for both native Capacitor and mock browser environments.
 * On native, builds the strict same-origin `/_minifile_stream_/thumb/<token>` URL.
 * On mock, returns a CSP-safe SVG `data:` URI so zero 404 console errors occur in E2E.
 */
export function resolveThumbSrc(
  platform: Pick<MiniFilePlatform, 'isNative'>,
  token: string,
  opts?: ThumbStreamUrlOptions,
): string {
  if (platform.isNative) {
    return buildThumbStreamUrl(token, opts);
  }
  return mockTokenPreviewRegistry.get(token) ?? buildMockMediaSvgDataUri(token, 'Preview', 'IMAGE');
}

export function resolveImageSrc(
  platform: Pick<MiniFilePlatform, 'isNative'>,
  token: string,
  opts?: ImageStreamUrlOptions,
): string {
  if (platform.isNative) {
    return buildImageStreamUrl(token, opts);
  }
  return mockTokenPreviewRegistry.get(token) ?? buildMockMediaSvgDataUri(token, 'Image', 'IMAGE');
}

export function resolvePdfPageSrc(
  platform: Pick<MiniFilePlatform, 'isNative'>,
  sessionId: string,
  pageIndex: number,
  opts?: PdfPageStreamUrlOptions,
): string {
  if (platform.isNative) {
    return buildPdfPageStreamUrl(sessionId, pageIndex, opts);
  }
  return buildMockPdfPageSvgDataUri(pageIndex);
}

interface MockFileEntry {
  node: VfsNodeDto;
  content?: string;
  zipEntries?: ZipEntryDto[];
  zipBomb?: boolean;
  pdfPages?: number;
}

interface DirSnapshot {
  id: string;
  dirPath: VfsPathString;
  items: VfsNodeDto[];
}

interface GallerySnapshot {
  id: string;
  items: GalleryItemDto[];
  sections: TimelineSectionDto[];
  header: GallerySnapshotHeaderDto;
}

function readBrowserQueryOptions(): MockPlatformOptions {
  if (typeof window === 'undefined' || !window.location?.search) return {};
  const params = new URLSearchParams(window.location.search);
  const opts: MockPlatformOptions = {};
  const platform = params.get('platform');
  if (platform === 'ios' || platform === 'android') opts.platform = platform;
  const theme = params.get('theme');
  if (theme === 'dark') opts.themeMode = 'DARK';
  else if (theme === 'light') opts.themeMode = 'LIGHT';
  else if (theme === 'system') opts.themeMode = 'SYSTEM';
  const lang = params.get('lang');
  if (lang === 'en' || lang === 'zh' || lang === 'ja' || lang === 'system') {
    opts.appLanguage = lang;
  }
  if (params.get('share') === '1') opts.seedIncomingShare = true;
  if (params.get('consent') === '1') opts.seedPendingConsent = true;
  if (params.get('dynamic') === '1') opts.dynamicColor = true;
  if (params.get('apkUpdate') === 'available') opts.seedApkUpdateAvailable = true;
  const photoAuth = params.get('photoAuth');
  if (
    photoAuth === 'notDetermined' ||
    photoAuth === 'authorized' ||
    photoAuth === 'limited' ||
    photoAuth === 'denied' ||
    photoAuth === 'restricted'
  ) {
    opts.photoAuthStatus = photoAuth;
  }
  return opts;
}

function resolveLang(setting: AppLanguageSetting): ResolvedAppLanguage {
  if (setting === 'en' || setting === 'zh' || setting === 'ja') return setting;
  if (typeof navigator !== 'undefined' && navigator.language) {
    const lower = navigator.language.toLowerCase();
    if (lower.startsWith('zh')) return 'zh';
    if (lower.startsWith('ja')) return 'ja';
  }
  return 'en';
}

function computeSimpleHash(input: string, length: number): string {
  let h1 = 0xdeadbeef;
  let h2 = 0x41c6ce57;
  for (let i = 0; i < input.length; i++) {
    const ch = input.charCodeAt(i);
    h1 = Math.imul(h1 ^ ch, 2654435761) >>> 0;
    h2 = Math.imul(h2 ^ ch, 1597334677) >>> 0;
  }
  let hex = '';
  for (let i = 0; i < length; i += 8) {
    h1 = (Math.imul(h1 ^ (h2 >>> 16), 2246822507) + i) >>> 0;
    h2 = (Math.imul(h2 ^ (h1 >>> 13), 3266489909) + i) >>> 0;
    hex += (h1 ^ h2).toString(16).padStart(8, '0');
  }
  return hex.slice(0, length);
}

export function createMockPlatform(explicitOpts?: MockPlatformOptions): MiniFilePlatform {
  const queryOpts = readBrowserQueryOptions();
  const opts: MockPlatformOptions = { ...queryOpts, ...explicitOpts };
  const targetPlatform = opts.platform ?? 'android';
  const isIos = targetPlatform === 'ios';

  const vfsBus = new TypedEventBus<MiniFileVfsEvents>();
  const galleryBus = new TypedEventBus<MiniFileGalleryEvents>();
  const transferBus = new TypedEventBus<MiniFileTransferEvents>();
  const systemBus = new TypedEventBus<MiniFileSystemEvents>();

  const primaryRoot: VfsPathString = isIos ? 'file:///Documents' : 'file:///storage/emulated/0';
  const baseTime = 1775044800000;

  const capabilities: PlatformCapabilitiesDto = isIos
    ? {
        platform: 'ios',
        appVersion: '2.0.0',
        buildNumber: 20000,
        hasAllFilesAccessFlow: false,
        hasSafVolumeMount: false,
        hasIosExternalFolderMount: true,
        hasPhotoKitLibrary: true,
        hasMediaStoreGallery: false,
        hasNomediaTools: false,
        hasAndroidApkUpdater: false,
        hasPassiveWebOta: true,
        hasNativeFeedbackSheet: true,
        hasAndroidAccountGDrive: false,
        hasIosPersonalHotspotSetup: true,
        hasAndroidLohsHotspot: false,
        hasHttpPinAuth: true,
        hasPdfTextSearch: true,
        hasNativePdfQuickLook: true,
        hasLivePhotoVideoOption: true,
        hasDynamicColor: false,
        useNativeVideoPlayer: false,
        packageName: 'com.minifile.explorer',
      }
    : {
        platform: 'android',
        appVersion: '2.0.0',
        buildNumber: 20000,
        hasAllFilesAccessFlow: true,
        hasSafVolumeMount: true,
        hasIosExternalFolderMount: false,
        hasPhotoKitLibrary: false,
        hasMediaStoreGallery: true,
        hasNomediaTools: true,
        hasAndroidApkUpdater: true,
        hasPassiveWebOta: true,
        hasNativeFeedbackSheet: false,
        hasAndroidAccountGDrive: true,
        hasIosPersonalHotspotSetup: false,
        hasAndroidLohsHotspot: true,
        hasHttpPinAuth: false,
        hasPdfTextSearch: false,
        hasNativePdfQuickLook: false,
        hasLivePhotoVideoOption: false,
        hasDynamicColor: true,
        useNativeVideoPlayer: false,
        signingSha1: 'F5:D0:CC:CF:DA:49:44:0B:BB:54:22:CB:88:0F:C8:C6:81:66:A6:54',
        packageName: 'com.minifile.explorer',
      };

  const initialLang = opts.appLanguage ?? 'en';
  let settings: UnifiedSettingsDto = {
    appLanguage: initialLang,
    resolvedLanguage: resolveLang(initialLang),
    themeMode: opts.themeMode ?? 'DARK',
    dynamicColor: opts.dynamicColor ?? false,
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
    httpRoot: primaryRoot,
    httpReadOnly: false,
    hasHttpPin: isIos,
    ftpPort: 2121,
    ftpRoot: primaryRoot,
    ftpAnonymous: true,
    ftpUsername: 'minifile',
    hasFtpPassword: true,
    ftpReadOnly: false,
    ftpPasvStart: 50000,
    ftpPasvEnd: 50100,
    ftpIdleTimeoutSec: 300,
    ftpKeepScreenOn: true,
    peerDeviceId: isIos ? 'dev-iphone-16' : 'dev-pixel-9',
    peerDeviceName: isIos ? 'iPhone 16 Pro' : 'Pixel 9 Pro',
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
    diagnosticLoggingEnabled: true,
    agentFeedbackEmail: '',
    updateAutoCheck: true,
    updateIncludePre: false,
  };

  let localFtpPasswordSecret = 'mf-lan-2026';
  let iosHotspotPasswordSecret: string | null = isIos ? '8492-5103' : null;
  let hostHotspotPasswordSecret: string | null = 'minifile-7391';
  let joinHotspotPasswordSecret: string | null = 'peer-wifi-4820';

  // Volumes
  let volumes: VolumeDto[] = isIos
    ? [
        {
          id: 'ios-local',
          name: 'On My iPhone',
          kind: 'IOS_LOCAL',
          rootPath: primaryRoot,
          totalBytes: 256_000_000_000,
          freeBytes: 112_400_000_000,
          localUsedBytes: 141_200_000_000,
          receivedBytes: 2_400_000_000,
          isMounted: true,
          needsGrant: false,
          subtitle: 'Documents',
        },
        {
          id: 'ext-ssd',
          name: 'Samsung T7 SSD',
          kind: 'IOS_EXTERNAL',
          rootPath: 'ext:ext-ssd/',
          totalBytes: 1_000_000_000_000,
          freeBytes: 620_000_000_000,
          isMounted: true,
          needsGrant: false,
          subtitle: 'External USB-C Drive',
        },
      ]
    : [
        {
          id: 'primary',
          name: 'Internal Storage',
          kind: 'PRIMARY',
          rootPath: primaryRoot,
          totalBytes: 256_000_000_000,
          freeBytes: 94_120_000_000,
          isMounted: true,
          needsGrant: false,
          subtitle: '/storage/emulated/0',
        },
        {
          id: 'sd-card',
          name: 'SD Card (SanDisk)',
          kind: 'SD_CARD',
          rootPath: 'saf:content://com.android.externalstorage.documents/tree/1234-5678#1234-5678:',
          totalBytes: 128_000_000_000,
          freeBytes: 71_500_000_000,
          isMounted: true,
          needsGrant: false,
          subtitle: '1234-5678',
        },
        {
          id: 'usb-otg',
          name: 'USB Drive (Kingston)',
          kind: 'USB_OTG',
          rootPath: null,
          totalBytes: 64_000_000_000,
          freeBytes: 48_000_000_000,
          isMounted: true,
          needsGrant: true,
          subtitle: 'Tap Mount to grant SAF access',
        },
      ];

  // Virtual Filesystem store
  const entries = new Map<VfsPathString, MockFileEntry>();

  const registerNode = (
    path: VfsPathString,
    optsNode: {
      isDirectory: boolean;
      size?: number;
      lastModifiedMs?: number;
      mimeType?: string;
      canWrite?: boolean;
      hasNomedia?: boolean;
      isSymlink?: boolean;
      symlinkTarget?: string;
      posixPermissions?: string;
      exportFormats?: VfsNodeDto['exportFormats'];
      content?: string;
      zipEntries?: ZipEntryDto[];
      zipBomb?: boolean;
      pdfPages?: number;
    },
  ): VfsNodeDto => {
    const name = displayNameOfVfsPath(path);
    const mimeType =
      optsNode.mimeType ?? (optsNode.isDirectory ? 'inode/directory' : guessMimeType(name));
    const isMedia = !optsNode.isDirectory && isImageOrVideoNode({ isDirectory: false, mimeType, name });
    const thumbToken = isMedia ? makeOpaqueToken(`thumb:${path}`) : undefined;
    if (thumbToken) {
      mockTokenPreviewRegistry.set(
        thumbToken,
        buildMockMediaSvgDataUri(path, name, mimeType.startsWith('video/') ? 'VIDEO' : 'IMAGE'),
      );
    }
    const node: VfsNodeDto = {
      path,
      name,
      isDirectory: optsNode.isDirectory,
      size: optsNode.isDirectory
        ? -1
        : optsNode.size ?? (optsNode.content ? new TextEncoder().encode(optsNode.content).length : 4096),
      lastModifiedMs: optsNode.lastModifiedMs ?? baseTime,
      mimeType,
      isHidden: isHiddenName(name),
      canRead: true,
      canWrite: optsNode.canWrite ?? true,
      isSymlink: optsNode.isSymlink ?? false,
      ...(optsNode.symlinkTarget ? { symlinkTarget: optsNode.symlinkTarget } : {}),
      childCount: -1,
      hasNomedia: optsNode.hasNomedia ?? false,
      ...(optsNode.posixPermissions ? { posixPermissions: optsNode.posixPermissions } : {}),
      ...(thumbToken ? { thumbToken } : {}),
      ...(optsNode.exportFormats ? { exportFormats: optsNode.exportFormats } : {}),
    };
    entries.set(path, {
      node,
      ...(optsNode.content !== undefined ? { content: optsNode.content } : {}),
      ...(optsNode.zipEntries ? { zipEntries: optsNode.zipEntries } : {}),
      ...(optsNode.zipBomb !== undefined ? { zipBomb: optsNode.zipBomb } : {}),
      ...(optsNode.pdfPages !== undefined ? { pdfPages: optsNode.pdfPages } : {}),
    });
    return node;
  };

  // Seed Primary Storage
  registerNode(primaryRoot, { isDirectory: true, posixPermissions: 'rwxr-xr-x' });
  const seedFolders = ['Download', 'DCIM', 'Pictures', 'Documents', 'Movies', 'Music', 'Received'];
  for (const folder of seedFolders) {
    registerNode(joinVfsChild(primaryRoot, folder), {
      isDirectory: true,
      lastModifiedMs: baseTime - 3600_000,
      posixPermissions: 'rwxr-xr-x',
    });
  }
  const cameraDir = joinVfsChild(joinVfsChild(primaryRoot, 'DCIM'), 'Camera');
  const screenshotsDir = joinVfsChild(joinVfsChild(primaryRoot, 'Pictures'), 'Screenshots');
  registerNode(cameraDir, { isDirectory: true, lastModifiedMs: baseTime - 1800_000 });
  registerNode(joinVfsChild(cameraDir, 'RAW'), { isDirectory: true, lastModifiedMs: baseTime - 7200_000 });
  registerNode(screenshotsDir, { isDirectory: true, hasNomedia: !isIos, lastModifiedMs: baseTime - 5400_000 });
  if (!isIos) {
    registerNode(joinVfsChild(screenshotsDir, '.nomedia'), { isDirectory: false, size: 0, content: '' });
  }
  registerNode(joinVfsChild(primaryRoot, '.hidden_config'), {
    isDirectory: false,
    content: 'debug=true\n',
    lastModifiedMs: baseTime - 86_400_000,
  });

  // Seed Documents files (Text, JSON, PDF, ZIP, APK, Large Log, Symlink)
  const docsDir = joinVfsChild(primaryRoot, 'Documents');
  registerNode(joinVfsChild(docsDir, 'notes.md'), {
    isDirectory: false,
    content: '# MiniFile v2.0.0 Notes\n\nUnified Capacitor 8 architecture with Material Charcoal Dark UI.\n- Fast windowed listings\n- Lossless media edits\n- Direct LAN & Hotspot transfer\n',
    lastModifiedMs: baseTime - 600_000,
    posixPermissions: 'rw-r--r--',
  });
  registerNode(joinVfsChild(docsDir, 'config.json'), {
    isDirectory: false,
    content: '{"app":"Files","version":"2.0.0","features":["vfs","gallery","transfer","ota"]}',
    lastModifiedMs: baseTime - 1200_000,
    posixPermissions: 'rw-r--r--',
  });
  registerNode(joinVfsChild(docsDir, 'manual.pdf'), {
    isDirectory: false,
    size: 1_842_120,
    lastModifiedMs: baseTime - 3_600_000,
    pdfPages: 5,
    posixPermissions: 'rw-r--r--',
  });
  registerNode(joinVfsChild(docsDir, 'spec-40pages.pdf'), {
    isDirectory: false,
    size: 6_420_000,
    lastModifiedMs: baseTime - 4_000_000,
    pdfPages: 40,
    posixPermissions: 'rw-r--r--',
  });
  registerNode(joinVfsChild(docsDir, 'project-backup.zip'), {
    isDirectory: false,
    size: 624_000,
    lastModifiedMs: baseTime - 7_200_000,
    zipEntries: [
      { name: 'README.md', isDirectory: false, size: 2048, compressedSize: 920, lastModifiedMs: baseTime - 7200_000, isSafe: true },
      { name: 'src/', isDirectory: true, size: 0, compressedSize: 0, lastModifiedMs: baseTime - 7200_000, isSafe: true },
      { name: 'src/index.ts', isDirectory: false, size: 14_320, compressedSize: 4120, lastModifiedMs: baseTime - 7200_000, isSafe: true },
      { name: '../../evil-slip.sh', isDirectory: false, size: 128, compressedSize: 96, lastModifiedMs: baseTime - 7200_000, isSafe: false },
    ],
  });
  registerNode(joinVfsChild(docsDir, 'huge-server.log'), {
    isDirectory: false,
    size: 3_500_000,
    content: Array.from({ length: 120 }, (_, i) => `[2026-04-01T12:00:${String(i % 60).padStart(2, '0')}Z] INFO Worker-${i % 4} processed batch ${i + 1}`).join('\n'),
    lastModifiedMs: baseTime - 14_400_000,
  });
  registerNode(joinVfsChild(docsDir, 'latest-notes.md'), {
    isDirectory: false,
    isSymlink: true,
    symlinkTarget: joinVfsChild(docsDir, 'notes.md'),
    content: '# Symlinked Notes\n',
    lastModifiedMs: baseTime - 500_000,
    posixPermissions: 'lrwxrwxrwx',
  });

  // Seed Download files
  const dlDir = joinVfsChild(primaryRoot, 'Download');
  registerNode(joinVfsChild(dlDir, 'report-2026.pdf'), {
    isDirectory: false,
    size: 2_450_112,
    lastModifiedMs: baseTime - 1800_000,
    pdfPages: 3,
  });
  registerNode(joinVfsChild(dlDir, 'minifile-v2.0.0.apk'), {
    isDirectory: false,
    size: 14_680_064,
    lastModifiedMs: baseTime - 3600_000,
    zipEntries: [
      { name: 'AndroidManifest.xml', isDirectory: false, size: 16384, compressedSize: 4200, lastModifiedMs: baseTime - 3600_000, isSafe: true },
      { name: 'classes.dex', isDirectory: false, size: 2_400_000, compressedSize: 980_000, lastModifiedMs: baseTime - 3600_000, isSafe: true },
    ],
  });
  registerNode(joinVfsChild(dlDir, 'file2.txt'), { isDirectory: false, size: 512, content: 'File two\n', lastModifiedMs: baseTime - 5000_000 });
  registerNode(joinVfsChild(dlDir, 'file10.txt'), { isDirectory: false, size: 1024, content: 'File ten\n', lastModifiedMs: baseTime - 4000_000 });
  registerNode(joinVfsChild(dlDir, 'massive-archive.zip'), {
    isDirectory: false,
    size: 1_200_000,
    lastModifiedMs: baseTime - 9000_000,
    zipBomb: true,
    zipEntries: [
      { name: 'zeros.bin', isDirectory: false, size: 2_500_000_000, compressedSize: 1_190_000, lastModifiedMs: baseTime - 9000_000, isSafe: true },
    ],
  });

  // Seed Media files in DCIM/Camera & Pictures/Screenshots
  const mediaSeeds = [
    { dir: cameraDir, name: 'IMG_20260401_142000.jpg', kind: 'IMAGE' as const, size: 4_821_904, dayOffset: 0, place: 'Tokyo', lat: 35.6762, lon: 139.6503, w: 4032, h: 3024, dur: 0, hdr: true, live: isIos, fav: true },
    { dir: cameraDir, name: 'IMG_20260401_110500.heic', kind: 'IMAGE' as const, size: 3_120_440, dayOffset: 0, place: 'Tokyo', lat: 35.6762, lon: 139.6503, w: 4032, h: 3024, dur: 0, hdr: false, live: isIos, fav: false },
    { dir: cameraDir, name: 'VID_20260401_093000.mp4', kind: 'VIDEO' as const, size: 48_900_210, dayOffset: 0, place: 'Tokyo', lat: 35.6762, lon: 139.6503, w: 1920, h: 1080, dur: 62_500, hdr: false, live: false, fav: true },
    { dir: cameraDir, name: 'IMG_20260331_181500.jpg', kind: 'IMAGE' as const, size: 5_102_000, dayOffset: 1, place: 'Kyoto', lat: 35.0116, lon: 135.7681, w: 4032, h: 3024, dur: 0, hdr: true, live: false, fav: false },
    { dir: cameraDir, name: 'VID_20260331_160000.mp4', kind: 'VIDEO' as const, size: 84_200_000, dayOffset: 1, place: 'Kyoto', lat: 35.0116, lon: 135.7681, w: 3840, h: 2160, dur: 128_000, hdr: false, live: false, fav: false },
    { dir: cameraDir, name: 'IMG_20260320_091200.jpg', kind: 'IMAGE' as const, size: 3_880_000, dayOffset: 12, place: 'San Francisco', lat: 37.7749, lon: -122.4194, w: 4032, h: 3024, dur: 0, hdr: false, live: false, fav: true },
    { dir: screenshotsDir, name: 'Screenshot_20260401.png', kind: 'IMAGE' as const, size: 840_220, dayOffset: 0, place: '', lat: 0, lon: 0, w: 1080, h: 2400, dur: 0, hdr: false, live: false, fav: false },
  ];

  const placeNames = new Map<string, string>([
    ['place-tokyo', 'Tokyo'],
    ['place-kyoto', 'Kyoto'],
    ['place-sf', 'San Francisco'],
  ]);

  const galleryItemsStore: GalleryItemDto[] = [];
  for (const m of mediaSeeds) {
    const filePath = joinVfsChild(m.dir, m.name);
    const mtime = baseTime - m.dayOffset * 86_400_000;
    const node = registerNode(filePath, {
      isDirectory: false,
      size: m.size,
      lastModifiedMs: mtime,
    });
    const galleryPath: VfsPathString = isIos ? `ph:asset-${galleryItemsStore.length + 1}` : filePath;
    const mediaId = node.thumbToken ?? makeOpaqueToken(`media:${galleryPath}`);
    mockTokenPreviewRegistry.set(mediaId, buildMockMediaSvgDataUri(filePath, m.name, m.kind));
    galleryItemsStore.push({
      mediaId,
      path: galleryPath,
      name: m.name,
      kind: m.kind,
      mime: node.mimeType,
      sizeBytes: m.size,
      bestDateMs: mtime,
      modifiedMs: mtime,
      width: m.w,
      height: m.h,
      orientation: 0,
      durationMs: m.dur,
      bucketDir: m.dir,
      ...(m.place ? { geo: { lat: m.lat, lon: m.lon } } : {}),
      flags: {
        livePhoto: m.live,
        hdr: m.hdr,
        slowMo: false,
        edited: false,
        favorite: m.fav,
        hiddenByNomedia: m.dir === screenshotsDir && !isIos,
      },
      canWrite: true,
    });
  }
  registerNode(joinVfsChild(cameraDir, 'camera-notes.txt'), {
    isDirectory: false,
    content: 'Lens calibration log\n',
    lastModifiedMs: baseTime - 3600_000,
  });

  // Seed SAF / External volume contents
  if (isIos) {
    registerNode('ext:ext-ssd/', { isDirectory: true });
    registerNode('ext:ext-ssd/Backups', { isDirectory: true });
    registerNode('ext:ext-ssd/README.txt', { isDirectory: false, content: 'External SSD backup volume.\n' });
  } else {
    const sdRoot = 'saf:content://com.android.externalstorage.documents/tree/1234-5678#1234-5678:';
    registerNode(sdRoot, { isDirectory: true });
    registerNode(`${sdRoot}Maps`, { isDirectory: true });
    registerNode(`${sdRoot}sd-notes.txt`, { isDirectory: false, content: 'Stored on SD Card via SAF.\n' });
  }

  // Seed Servers (FTP, Google Drive, iCloud)
  let servers: ServerBookmarkDto[] = [
    {
      id: 'ftp-nas',
      kind: 'ftp',
      name: 'Home NAS',
      displayUrl: 'ftp://192.168.1.20:2121/media',
      rootPath: 'ftp://ftp-nas/media',
      createdAtMs: baseTime - 200_000,
      host: '192.168.1.20',
      port: 2121,
      anonymous: false,
      username: 'media',
      hasPassword: true,
      useUTF8: true,
      initialPath: '/media',
    },
    {
      id: 'gdrive-1',
      kind: 'gdrive',
      name: 'Google Drive',
      displayUrl: 'gdrive://alex@example.com/',
      rootPath: 'gdrive://gdrive-1/',
      createdAtMs: baseTime - 150_000,
      initialPath: '/',
      email: 'alex@example.com',
      authMode: isIos ? 'BROWSER_PKCE' : 'SYSTEM_ACCOUNT',
      accountName: 'alex@example.com',
      hasClientSecret: false,
    },
    {
      id: 'icloud-1',
      kind: 'icloud',
      name: 'iCloud',
      displayUrl: 'icloud://alex@icloud.com/',
      rootPath: 'icloud://icloud-1/',
      createdAtMs: baseTime - 100_000,
      appleId: 'alex@icloud.com',
      region: 'AUTO',
      isChinaMainland: false,
    },
  ];

  // Seed Remote Server files
  registerNode('ftp://ftp-nas/media', { isDirectory: true });
  registerNode('ftp://ftp-nas/media/backups.zip', {
    isDirectory: false,
    size: 8_400_000,
    zipEntries: [{ name: 'db.sql', isDirectory: false, size: 120_000, compressedSize: 32_000, lastModifiedMs: baseTime, isSafe: true }],
  });
  registerNode('gdrive://gdrive-1/', { isDirectory: true });
  registerNode('gdrive://gdrive-1/Q2 Product Roadmap', {
    isDirectory: false,
    size: -1,
    mimeType: 'application/vnd.google-apps.document',
    exportFormats: [
      { id: 'pdf', label: 'PDF Document (.pdf)', mimeType: 'application/pdf', fileExtension: 'pdf' },
      { id: 'markdown', label: 'Markdown (.md)', mimeType: 'text/markdown', fileExtension: 'md' },
      { id: 'docx', label: 'Microsoft Word (.docx)', mimeType: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document', fileExtension: 'docx' },
    ],
  });
  registerNode('gdrive://gdrive-1/Budget 2026', {
    isDirectory: false,
    size: -1,
    mimeType: 'application/vnd.google-apps.spreadsheet',
    exportFormats: [
      { id: 'xlsx', label: 'Excel Workbook (.xlsx)', mimeType: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet', fileExtension: 'xlsx' },
      { id: 'csv', label: 'CSV (.csv)', mimeType: 'text/csv', fileExtension: 'csv' },
      { id: 'pdf', label: 'PDF Document (.pdf)', mimeType: 'application/pdf', fileExtension: 'pdf' },
    ],
  });
  registerNode('icloud://icloud-1/', { isDirectory: true, canWrite: false });
  registerNode('icloud://icloud-1/iCloud Drive', { isDirectory: true, canWrite: true });
  registerNode('icloud://icloud-1/iCloud Drive/Travel Plan.md', {
    isDirectory: false,
    content: '# Tokyo & Kyoto Itinerary\n\nDay 1: Shibuya & Shinjuku\n',
  });
  registerNode('icloud://icloud-1/Photos', { isDirectory: true, canWrite: false });

  // Seed Favorites
  const makeDefaultFavorites = (): FavoriteDto[] =>
    isIos
      ? [
          {
            id: 'fav-received',
            name: 'Received',
            path: joinVfsChild(primaryRoot, 'Received'),
            isDirectory: true,
            createdAtMs: baseTime - 300_000,
            lastUsedAtMs: baseTime - 10_000,
            order: 0,
          },
          {
            id: 'fav-docs',
            name: 'Documents',
            path: docsDir,
            isDirectory: true,
            createdAtMs: baseTime - 250_000,
            lastUsedAtMs: baseTime - 20_000,
            order: 1,
          },
        ]
      : [
          {
            id: 'fav-download',
            name: 'Download',
            path: dlDir,
            isDirectory: true,
            createdAtMs: baseTime - 300_000,
            lastUsedAtMs: baseTime - 10_000,
            order: 0,
          },
          {
            id: 'fav-camera',
            name: 'Camera',
            path: cameraDir,
            isDirectory: true,
            createdAtMs: baseTime - 250_000,
            lastUsedAtMs: baseTime - 20_000,
            order: 1,
          },
          {
            id: 'fav-docs',
            name: 'Documents',
            path: docsDir,
            isDirectory: true,
            createdAtMs: baseTime - 200_000,
            lastUsedAtMs: baseTime - 30_000,
            order: 2,
          },
        ];

  let favorites: FavoriteDto[] = makeDefaultFavorites();

  // Snapshots (LRU of 4)
  const dirSnapshots = new Map<string, DirSnapshot>();
  const gallerySnapshots = new Map<string, GallerySnapshot>();
  const folderLensOverrides = new Map<VfsPathString, 'FILES' | 'GALLERY'>();
  const pdfLastPage = new Map<VfsPathString, number>();
  const pdfSessions = new Map<string, { path: VfsPathString; pageCount: number }>();
  const savedImageRecipes = new Map<VfsPathString, ImageEditRecipeDto>();

  let nextId = 1;
  const genId = (prefix: string) => `${prefix}-${nextId++}`;

  const putDirSnapshot = (snap: DirSnapshot) => {
    if (dirSnapshots.has(snap.id)) dirSnapshots.delete(snap.id);
    dirSnapshots.set(snap.id, snap);
    while (dirSnapshots.size > DIRECTORY_SNAPSHOT_MAX_ACTIVE) {
      const oldest = dirSnapshots.keys().next().value;
      if (oldest) dirSnapshots.delete(oldest);
      else break;
    }
  };

  const putGallerySnapshot = (snap: GallerySnapshot) => {
    if (gallerySnapshots.has(snap.id)) gallerySnapshots.delete(snap.id);
    gallerySnapshots.set(snap.id, snap);
    while (gallerySnapshots.size > GALLERY_SNAPSHOT_MAX_ACTIVE) {
      const oldest = gallerySnapshots.keys().next().value;
      if (oldest) gallerySnapshots.delete(oldest);
      else break;
    }
  };

  const listChildrenOf = (dirPath: VfsPathString): VfsNodeDto[] => {
    const out: VfsNodeDto[] = [];
    for (const entry of entries.values()) {
      if (entry.node.path === dirPath) continue;
      if (parentOfVfsPath(entry.node.path) === dirPath) {
        out.push({
          ...entry.node,
          childCount: entry.node.isDirectory
            ? [...entries.values()].filter((e) => parentOfVfsPath(e.node.path) === entry.node.path).length
            : -1,
        });
      }
    }
    return out;
  };

  const resolveRanges = (
    items: readonly { path: VfsPathString }[],
    ranges: readonly SnapshotIndexRangeDto[],
  ): VfsPathString[] => {
    const seen = new Set<VfsPathString>();
    const paths: VfsPathString[] = [];
    for (const r of ranges) {
      const s = Math.max(0, Math.min(items.length, Math.floor(r.start)));
      const e = Math.max(s, Math.min(items.length, Math.floor(r.end)));
      for (let i = s; i < e; i++) {
        const p = items[i]?.path;
        if (p && !seen.has(p)) {
          seen.add(p);
          paths.push(p);
        }
      }
    }
    return paths;
  };

  // Sign-in state machines
  let gdriveSignInState: GDriveSignInStateDto = { phase: 'IDLE' };
  let icloudSignInState: ICloudSignInStateDto = { phase: 'IDLE' };
  let pendingICloudDraft: { appleId: string; displayName: string; region: 'AUTO' | 'GLOBAL' | 'CHINA'; existingId?: string } | null = null;

  // Incoming Share state
  let incomingShare: IncomingShareStateDto | null = opts.seedIncomingShare
    ? {
        sessionId: 'share-mock-1',
        items: [
          {
            id: 'share-1',
            name: 'shared-photo.jpg',
            editedName: 'shared-photo.jpg',
            size: 2_340_120,
            isDirectory: false,
            mimeType: 'image/jpeg',
          },
          {
            id: 'share-2',
            name: 'clip-note.txt',
            editedName: 'clip-note.txt',
            size: 512,
            isDirectory: false,
            mimeType: 'text/plain',
            isTextSnippet: true,
          },
        ],
        skippedUnsafeCount: 1,
        defaultDestinationPath: joinVfsChild(primaryRoot, isIos ? 'Received' : 'Download'),
        defaultDestinationLabel: isIos ? 'Received' : 'Download',
        quickDestinations: [
          {
            id: 'qd-rec',
            label: 'Received',
            path: joinVfsChild(primaryRoot, 'Received'),
            kind: 'RECEIVED',
          },
          {
            id: 'qd-dl',
            label: 'Download',
            path: dlDir,
            kind: 'DOWNLOADS',
          },
          {
            id: 'qd-docs',
            label: 'Documents',
            path: docsDir,
            kind: 'FAVORITE',
          },
        ],
      }
    : null;

  let activeOperations: OperationProgressEvent[] = [];
  let hasAllFilesAccess = !isIos;
  let hasMediaLocation = true;
  let persistedNavState: PersistedNavStateDto | null = null;
  let diagnosticBytes = 42_680;
  let apkUpdateState: ApkUpdateStateDto =
    !isIos && opts.seedApkUpdateAvailable
      ? {
          phase: 'AVAILABLE',
          tagName: 'v2.0.1',
          releaseName: 'Files v2.0.1',
          body: 'Minor fixes and performance improvements.',
          assetName: 'minifile-v2.0.1.apk',
          assetSizeBytes: 14_680_064,
          releasePageUrl: 'https://github.com/codescv/minifile/releases/tag/v2.0.1',
        }
      : { phase: 'IDLE' };

  const otaStatus: OtaStatusDto = {
    bundledVersion: '2.0.0',
    activeWebVersion: '2.0.0',
    pendingWebVersion: null,
    nativeBridgeVersion: 2,
    state: 'bundled',
    lastError: null,
  };

  // Gallery state
  let photoAuthStatus: PhotoAuthStatus = opts.photoAuthStatus ?? 'authorized';

  // Transfer state
  let peers: PeerInfoDto[] = [
    {
      id: 'peer-macbook',
      name: 'MacBook Pro',
      host: '192.168.1.42',
      port: 8080,
      source: 'LAN',
      platform: 'desktop',
      readOnly: false,
      isHotspotSubnet: false,
      bleDirectOnly: false,
    },
    {
      id: 'peer-other-phone',
      name: isIos ? 'Pixel 9 Pro' : 'iPhone 16',
      host: '192.168.1.68',
      port: 8080,
      source: 'BLE',
      platform: isIos ? 'android' : 'ios',
      readOnly: false,
      isHotspotSubnet: false,
      bleDirectOnly: true,
    },
  ];
  let isScanningPeers = false;
  let bleAvailability: BleAvailability = 'READY';
  let serverState: ServerStateDto = {
    httpRunning: false,
    httpStarting: false,
    httpUrls: [],
    httpBoundPort: settings.httpPort,
    httpUploads: 2,
    httpDownloads: 7,
    ftpRunning: false,
    ftpStarting: false,
    ftpUrls: [],
    ftpClients: 0,
    activeInterfaceBadge: 'Wi-Fi',
  };
  let hotspotState: HotspotStateDto = {
    status: 'IDLE',
    hasPassword: false,
    hasSavedHotspotPassword: Boolean(iosHotspotPasswordSecret),
    ...(isIos ? { savedSsidOverride: "Alex's iPhone" } : {}),
    joinedPeers: [],
  };
  let activityLog: ActivityLogRowDto[] = [
    {
      id: 'log-1',
      timestampMs: baseTime - 120_000,
      formattedTime: '12:00:05',
      protocol: 'HTTP',
      clientIp: '192.168.1.42',
      summary: 'GET /Documents/notes.md (200)',
    },
    {
      id: 'log-2',
      timestampMs: baseTime - 60_000,
      formattedTime: '12:01:05',
      protocol: 'FTP',
      clientIp: '192.168.1.42',
      summary: 'MLSD /Download (226)',
    },
  ];
  let pendingConsent: IncomingConsentDto | null = opts.seedPendingConsent
    ? {
        requestId: 'consent-mock-1',
        channel: 'BLE',
        peerName: isIos ? 'Pixel 9 Pro' : 'iPhone 16',
        platform: isIos ? 'android' : 'ios',
        fileCount: 3,
        totalBytes: 18_420_000,
        expiresInSeconds: 45,
      }
    : null;
  let bleLinkUi: BleLinkUiDto | null = null;
  let joinState: HotspotJoinStateDto | null = null;

  const isMediaRoot = (dirPath: VfsPathString): boolean => {
    const lower = dirPath.toLowerCase();
    return (
      lower.endsWith('/dcim') ||
      lower.endsWith('/dcim/camera') ||
      lower.endsWith('/pictures') ||
      lower.endsWith('/pictures/screenshots')
    );
  };

  // ============================================================================
  // Plugin 1: MiniFileVfs
  // ============================================================================
  const vfs: MiniFileVfsPlugin = {
    async listVolumes() {
      return { volumes: [...volumes], primaryBasePath: primaryRoot };
    },
    async mountFolder(mountOpts) {
      if (mountOpts.volumeId) {
        const idx = volumes.findIndex((v) => v.id === mountOpts.volumeId);
        if (idx >= 0) {
          const existing = volumes[idx]!;
          const mountedRoot = `saf:content://com.android.externalstorage.documents/tree/${existing.id}#${existing.id}:`;
          registerNode(mountedRoot, { isDirectory: true });
          const updated: VolumeDto = {
            ...existing,
            rootPath: mountedRoot,
            needsGrant: false,
            subtitle: 'Mounted via SAF',
          };
          volumes = volumes.map((v, i) => (i === idx ? updated : v));
          vfsBus.emit('volumesChanged', { volumes: [...volumes] });
          return { mounted: updated };
        }
      }
      const id = genId('mount');
      const rootPath: VfsPathString = isIos
        ? `ext:${id}/`
        : `saf:content://com.android.externalstorage.documents/tree/${id}#${id}:`;
      registerNode(rootPath, { isDirectory: true });
      const mounted: VolumeDto = {
        id,
        name: mountOpts.label || (isIos ? 'External Folder' : 'Mounted Folder'),
        kind: isIos ? 'IOS_EXTERNAL' : 'MOUNTED_TREE',
        rootPath,
        totalBytes: 64_000_000_000,
        freeBytes: 32_000_000_000,
        isMounted: true,
        needsGrant: false,
        subtitle: rootPath,
      };
      volumes = [...volumes, mounted];
      vfsBus.emit('volumesChanged', { volumes: [...volumes] });
      return { mounted };
    },
    async unmountFolder({ id }) {
      volumes = volumes.filter((v) => v.id !== id);
      vfsBus.emit('volumesChanged', { volumes: [...volumes] });
    },
    async importFilesToDir({ destDir }) {
      const target = joinVfsChild(destDir, `imported-${Date.now() % 10000}.txt`);
      registerNode(target, { isDirectory: false, content: 'Imported file content\n', lastModifiedMs: Date.now() });
      vfsBus.emit('directoryInvalidated', { dirPath: destDir });
      return { importedCount: 1 };
    },
    async stat({ path }) {
      const direct = entries.get(path)?.node;
      if (direct) return { node: direct };
      if (path.startsWith('ph:')) {
        const g = galleryItemsStore.find((it) => it.path === path);
        if (g) {
          return {
            node: {
              path: g.path,
              name: g.name,
              isDirectory: false,
              size: g.sizeBytes,
              lastModifiedMs: g.modifiedMs,
              mimeType: g.mime,
              isHidden: false,
              canRead: true,
              canWrite: g.canWrite,
              isSymlink: false,
              childCount: -1,
              hasNomedia: false,
              thumbToken: g.mediaId,
            },
          };
        }
      }
      return { node: null };
    },
    async listDirectory(listOpts) {
      const dirEntry = entries.get(listOpts.path);
      const sortSpec: DirectorySortDto = listOpts.sort ?? settings.sort;
      let children = listChildrenOf(listOpts.path);
      if (!listOpts.includeHidden) {
        children = children.filter((n) => !n.isHidden);
      }
      const filter = listOpts.filterQuery?.trim().toLowerCase();
      if (filter) {
        children = children.filter((n) => n.name.toLowerCase().includes(filter));
      }
      const sorted = sortVfsNodes(children, sortSpec);
      const offset = Math.max(0, Math.floor(listOpts.offset ?? 0));
      const limit = Math.max(
        1,
        Math.min(DIRECTORY_SNAPSHOT_MAX_LIMIT, Math.floor(listOpts.limit ?? DIRECTORY_SNAPSHOT_DEFAULT_LIMIT)),
      );
      const pageItems = sorted.slice(offset, offset + limit);
      const snapshotId = genId('dir-snap');
      putDirSnapshot({ id: snapshotId, dirPath: listOpts.path, items: sorted });
      const mediaCandidate = isMediaRoot(listOpts.path);
      const override = folderLensOverrides.get(listOpts.path);
      const resolvedLens: 'FILES' | 'GALLERY' =
        override ?? (mediaCandidate && settings.galleryAutoOpenMediaFolders ? 'GALLERY' : 'FILES');

      return {
        ...(listOpts.requestId ? { requestId: listOpts.requestId } : {}),
        snapshotId,
        dirNode: dirEntry?.node ?? null,
        items: pageItems,
        offset,
        totalCount: sorted.length,
        hasMore: offset + pageItems.length < sorted.length,
        isReadOnly: dirEntry ? !dirEntry.node.canWrite : false,
        isMediaRootCandidate: mediaCandidate,
        resolvedLens,
      };
    },
    async listDirectoryPage({ snapshotId, offset, limit }) {
      const snap = dirSnapshots.get(snapshotId);
      if (!snap) {
        return { items: [], offset, totalCount: 0, hasMore: false };
      }
      const safeOffset = Math.max(0, Math.floor(offset));
      const safeLimit = Math.max(1, Math.min(DIRECTORY_SNAPSHOT_MAX_LIMIT, Math.floor(limit)));
      const slice = snap.items.slice(safeOffset, safeOffset + safeLimit);
      return {
        items: slice,
        offset: safeOffset,
        totalCount: snap.items.length,
        hasMore: safeOffset + slice.length < snap.items.length,
      };
    },
    async releaseDirectorySnapshot({ snapshotId }) {
      dirSnapshots.delete(snapshotId);
    },
    async getSnapshotPaths({ snapshotId, ranges }) {
      const snap = dirSnapshots.get(snapshotId);
      if (!snap) return { paths: [] };
      return { paths: resolveRanges(snap.items, ranges) };
    },
    async getParent({ path }) {
      return { parentPath: parentOfVfsPath(path) };
    },
    async searchRecursive({ dir, query, includeHidden, requestId }) {
      const q = query.trim().toLowerCase();
      const hits: Array<{ relativePath: string; node: VfsNodeDto }> = [];
      for (const entry of entries.values()) {
        if (entry.node.path === dir) continue;
        if (!isSameOrDescendantPath(dir, entry.node.path)) continue;
        if (!includeHidden && entry.node.isHidden) continue;
        if (entry.node.name.toLowerCase().includes(q)) {
          const rel = entry.node.path.slice(dir.length).replace(/^\/+/, '');
          hits.push({ relativePath: rel || entry.node.name, node: entry.node });
        }
      }
      if (hits.length > 0) {
        vfsBus.emit('searchHits', { requestId, hits });
      }
      vfsBus.emit('searchDone', { requestId, totalHits: hits.length, cancelled: false });
    },
    async cancelRequest() {},

    async createFolder({ dir, name }) {
      const check = validateFileName(name);
      if (!check.valid) throw new Error(`Invalid folder name: ${check.code}`);
      const path = joinVfsChild(dir, name);
      if (entries.has(path)) throw new Error('Already exists');
      registerNode(path, { isDirectory: true, lastModifiedMs: Date.now() });
      vfsBus.emit('directoryInvalidated', { dirPath: dir });
      return { path };
    },
    async createFile({ dir, name }) {
      const check = validateFileName(name);
      if (!check.valid) throw new Error(`Invalid file name: ${check.code}`);
      const path = joinVfsChild(dir, name);
      if (entries.has(path)) throw new Error('Already exists');
      registerNode(path, { isDirectory: false, content: '', size: 0, lastModifiedMs: Date.now() });
      vfsBus.emit('directoryInvalidated', { dirPath: dir });
      return { path };
    },
    async rename({ path, newName }) {
      const check = validateFileName(newName);
      if (!check.valid) throw new Error(`Invalid name: ${check.code}`);
      const existing = entries.get(path);
      if (!existing) throw new Error('Not found');
      const parent = parentOfVfsPath(path);
      if (!parent) throw new Error('Cannot rename root');
      const nextPath = joinVfsChild(parent, newName);
      if (entries.has(nextPath) && nextPath !== path) throw new Error('Already exists');
      entries.delete(path);
      entries.set(nextPath, {
        ...existing,
        node: {
          ...existing.node,
          path: nextPath,
          name: newName,
          isHidden: isHiddenName(newName),
          mimeType: existing.node.isDirectory ? 'inode/directory' : guessMimeType(newName),
        },
      });
      vfsBus.emit('directoryInvalidated', { dirPath: parent });
      return { path: nextPath };
    },
    async transfer({ items, destDir, mode }) {
      const opId = genId('op');
      for (const src of items) {
        const entry = entries.get(src);
        if (entry) {
          const target = joinVfsChild(destDir, entry.node.name);
          entries.set(target, {
            ...entry,
            node: { ...entry.node, path: target, lastModifiedMs: Date.now() },
          });
          if (mode === 'MOVE' && target !== src) {
            entries.delete(src);
          }
          continue;
        }
        if (src.startsWith('ph:')) {
          const g = galleryItemsStore.find((it) => it.path === src);
          if (g) {
            const target = joinVfsChild(destDir, g.name);
            registerNode(target, {
              isDirectory: false,
              size: g.sizeBytes,
              mimeType: g.mime,
              lastModifiedMs: Date.now(),
            });
          }
        }
      }
      vfsBus.emit('directoryInvalidated', { dirPath: destDir });
      vfsBus.emit('operationCompleted', {
        id: opId,
        kind: mode,
        message: `${mode === 'COPY' ? 'Copied' : 'Moved'} ${items.length} item(s) to ${displayNameOfVfsPath(destDir)}`,
        destinationToOpen: destDir,
        openLabel: 'Open',
        canRetry: false,
      });
      return { operationId: opId };
    },
    async exportRemoteDocument({ path, formatId, destDir }) {
      const opId = genId('op');
      const src = entries.get(path)?.node;
      const ext = formatId === 'markdown' ? 'md' : formatId;
      const fileName = `${src?.name ?? 'document'}.${ext}`;
      const destPath = joinVfsChild(destDir, fileName);
      registerNode(destPath, {
        isDirectory: false,
        content: `Exported ${src?.name ?? path} as ${formatId}\n`,
        lastModifiedMs: Date.now(),
      });
      vfsBus.emit('directoryInvalidated', { dirPath: destDir });
      vfsBus.emit('operationCompleted', {
        id: opId,
        kind: 'EXPORT',
        message: `Exported ${fileName}`,
        destinationToOpen: destDir,
        openLabel: 'Open',
        canRetry: false,
      });
      return { operationId: opId };
    },
    async deleteItems({ items }) {
      const opId = genId('op');
      const parents = new Set<VfsPathString>();
      for (const p of items) {
        const parent = parentOfVfsPath(p);
        if (parent) parents.add(parent);
        for (const k of [...entries.keys()]) {
          if (isSameOrDescendantPath(p, k)) {
            entries.delete(k);
          }
        }
      }
      for (const parent of parents) {
        vfsBus.emit('directoryInvalidated', { dirPath: parent });
      }
      vfsBus.emit('operationCompleted', {
        id: opId,
        kind: 'DELETE',
        message: `Deleted ${items.length} item(s)`,
        canRetry: false,
      });
      return { operationId: opId };
    },
    async resolveConflict() {},
    async cancelOperation({ operationId }) {
      activeOperations = activeOperations.filter((op) => op.id !== operationId);
      vfsBus.emit('operationProgress', { active: [...activeOperations] });
    },
    async retryOperation({ operationId }) {
      vfsBus.emit('operationCompleted', {
        id: operationId,
        kind: 'COPY',
        message: `Retried operation ${operationId}`,
        canRetry: false,
      });
    },
    async getActiveOperations() {
      return { operations: [...activeOperations] };
    },

    async computeFolderStats({ path, requestId }) {
      let totalBytes = 0;
      let fileCount = 0;
      let dirCount = 0;
      for (const entry of entries.values()) {
        if (entry.node.path === path) continue;
        if (isSameOrDescendantPath(path, entry.node.path)) {
          if (entry.node.isDirectory) dirCount++;
          else {
            fileCount++;
            totalBytes += Math.max(0, entry.node.size);
          }
        }
      }
      vfsBus.emit('folderStatsProgress', {
        requestId,
        totalBytes,
        fileCount,
        dirCount,
        done: true,
      });
    },
    async computeChecksum({ path, algorithm, requestId }) {
      const entry = entries.get(path);
      const totalBytes = Math.max(1, entry?.node.size ?? 1024);
      vfsBus.emit('checksumProgress', { requestId, processedBytes: totalBytes, totalBytes });
      const hash = computeSimpleHash(`${algorithm}:${path}:${entry?.content ?? ''}`, algorithm === 'MD5' ? 32 : 64);
      return { hash };
    },
    async toggleNomedia({ dir, hidden }) {
      const existing = entries.get(dir);
      if (existing) {
        entries.set(dir, {
          ...existing,
          node: { ...existing.node, hasNomedia: hidden },
        });
      }
      const nomediaPath = joinVfsChild(dir, '.nomedia');
      if (hidden) {
        registerNode(nomediaPath, { isDirectory: false, size: 0, content: '' });
      } else {
        entries.delete(nomediaPath);
      }
      vfsBus.emit('directoryInvalidated', { dirPath: dir });
      return { hasNomedia: hidden };
    },
    async scanNomedia({ rootPath, requestId }) {
      const folders: VfsPathString[] = [];
      let scannedDirs = 0;
      for (const entry of entries.values()) {
        if (!entry.node.isDirectory) continue;
        if (rootPath && !isSameOrDescendantPath(rootPath, entry.node.path)) continue;
        scannedDirs++;
        if (entry.node.hasNomedia) folders.push(entry.node.path);
      }
      vfsBus.emit('nomediaScanProgress', { requestId, scannedDirs, foundCount: folders.length });
      return { folders };
    },

    async readTextFile({ path, overrideCharset, maxInlineBytes }) {
      const entry = entries.get(path);
      const content = entry?.content ?? `Sample content for ${displayNameOfVfsPath(path)}\n`;
      const sizeBytes = entry?.node.size && entry.node.size > 0 ? entry.node.size : new TextEncoder().encode(content).length;
      const limit = maxInlineBytes ?? 2 * 1024 * 1024;
      const charset = overrideCharset || 'UTF-8';
      const eol: LineEndingKind = content.includes('\r\n') ? 'CRLF' : 'LF';
      const bom: BomKind = 'NONE';
      if (sizeBytes > limit) {
        const blobUrl =
          typeof URL !== 'undefined' && typeof Blob !== 'undefined'
            ? URL.createObjectURL(new Blob([content], { type: 'text/plain;charset=utf-8' }))
            : undefined;
        return {
          ...(blobUrl ? { streamUrl: blobUrl } : { text: content }),
          charset,
          bom,
          eol,
          sizeBytes,
          canWrite: Boolean(entry?.node.canWrite),
          hardViewerOnly: sizeBytes > 20 * 1024 * 1024,
          truncated: sizeBytes > 20 * 1024 * 1024,
        };
      }
      return {
        text: content,
        charset,
        bom,
        eol,
        sizeBytes,
        canWrite: entry?.node.canWrite ?? true,
        hardViewerOnly: false,
        truncated: false,
      };
    },
    async saveTextFile({ path, text }) {
      const sizeBytes = new TextEncoder().encode(text).length;
      const existing = entries.get(path);
      if (existing) {
        entries.set(path, {
          ...existing,
          content: text,
          node: { ...existing.node, size: sizeBytes, lastModifiedMs: Date.now() },
        });
      } else {
        registerNode(path, { isDirectory: false, content: text, size: sizeBytes, lastModifiedMs: Date.now() });
      }
      const parent = parentOfVfsPath(path);
      if (parent) vfsBus.emit('directoryInvalidated', { dirPath: parent });
      return { sizeBytes };
    },
    async saveTextFileAs({ destDir, fileName, text }) {
      const path = joinVfsChild(destDir, fileName);
      const sizeBytes = new TextEncoder().encode(text).length;
      registerNode(path, { isDirectory: false, content: text, size: sizeBytes, lastModifiedMs: Date.now() });
      vfsBus.emit('directoryInvalidated', { dirPath: destDir });
      return { path, sizeBytes };
    },

    async listZipEntries({ path }) {
      const entry = entries.get(path);
      const list = entry?.zipEntries ?? [
        { name: 'archive-content.txt', isDirectory: false, size: 1024, compressedSize: 420, lastModifiedMs: baseTime, isSafe: true },
      ];
      return {
        entries: list,
        unsafeCount: list.filter((e) => !e.isSafe).length,
        exceedsBombThreshold: Boolean(entry?.zipBomb),
      };
    },
    async compressToZip({ items, destDir, archiveName }) {
      const opId = genId('op');
      const finalName = archiveName.endsWith('.zip') ? archiveName : `${archiveName}.zip`;
      const zipPath = joinVfsChild(destDir, finalName);
      registerNode(zipPath, {
        isDirectory: false,
        size: Math.max(512, items.length * 1024),
        lastModifiedMs: Date.now(),
        zipEntries: items.map((p) => ({
          name: displayNameOfVfsPath(p),
          isDirectory: Boolean(entries.get(p)?.node.isDirectory),
          size: Math.max(0, entries.get(p)?.node.size ?? 0),
          compressedSize: Math.max(0, Math.floor((entries.get(p)?.node.size ?? 0) * 0.5)),
          lastModifiedMs: Date.now(),
          isSafe: true,
        })),
      });
      vfsBus.emit('directoryInvalidated', { dirPath: destDir });
      vfsBus.emit('operationCompleted', {
        id: opId,
        kind: 'COMPRESS',
        message: `Created ${finalName}`,
        destinationToOpen: destDir,
        openLabel: 'Open',
        canRetry: false,
      });
      return { operationId: opId };
    },
    async extractZip({ zipPath, destDir, subfolderName, selectedEntries }) {
      const opId = genId('op');
      const targetDir = subfolderName ? joinVfsChild(destDir, subfolderName) : destDir;
      if (subfolderName && !entries.has(targetDir)) {
        registerNode(targetDir, { isDirectory: true, lastModifiedMs: Date.now() });
      }
      const list = entries.get(zipPath)?.zipEntries ?? [];
      const chosen = list.filter((e) => e.isSafe && (!selectedEntries || selectedEntries.includes(e.name)));
      for (const z of chosen) {
        if (!z.isDirectory) {
          const base = z.name.split('/').pop() ?? z.name;
          registerNode(joinVfsChild(targetDir, base), {
            isDirectory: false,
            size: z.size,
            content: `Extracted ${z.name}\n`,
            lastModifiedMs: Date.now(),
          });
        }
      }
      vfsBus.emit('directoryInvalidated', { dirPath: destDir });
      vfsBus.emit('operationCompleted', {
        id: opId,
        kind: 'EXTRACT',
        message: `Extracted ${chosen.length} item(s)`,
        destinationToOpen: targetDir,
        openLabel: 'Open',
        canRetry: false,
      });
      return { operationId: opId };
    },

    async pdfOpen({ path }) {
      const sessionId = `pdfsess_${makeOpaqueToken(path).slice(0, 24)}`;
      const pageCount = entries.get(path)?.pdfPages ?? 4;
      pdfSessions.set(sessionId, { path, pageCount });
      const pages = Array.from({ length: pageCount }, (_, index) => ({
        index,
        widthPt: 612,
        heightPt: 792,
      }));
      const saved = pdfLastPage.get(path);
      return {
        sessionId,
        pageCount,
        pages,
        ...(saved !== undefined ? { lastReadPage: saved } : {}),
      };
    },
    async pdfSaveLastPage({ path, page }) {
      pdfLastPage.set(path, page);
    },
    async pdfSearch({ sessionId, query }) {
      const q = query.trim();
      const sess = pdfSessions.get(sessionId);
      if (!q || !sess) return { matches: [] };
      const secondPage = sess.pageCount >= 20 ? 15 : Math.min(1, sess.pageCount - 1);
      return {
        matches: [
          {
            pageIndex: 0,
            snippet: `...${q} unified Capacitor 8 architecture...`,
            rects: [{ x: 72, y: 120, w: 306, h: 18 }],
          },
          ...(secondPage > 0
            ? [
                {
                  pageIndex: secondPage,
                  snippet: `...matched "${q}" on page ${secondPage + 1}...`,
                  rects: [{ x: 72, y: 260, w: 140, h: 18 }],
                },
              ]
            : []),
        ],
      };
    },
    async pdfClose({ sessionId }) {
      pdfSessions.delete(sessionId);
    },
    async presentNativePdfViewer({ path }) {
      systemBus.emit('toastMessage', { message: `Opened native PDF viewer for ${displayNameOfVfsPath(path)}` });
    },

    async createStreamUrl({ path, kind }) {
      const entry = entries.get(path);
      const galItem = !entry && path.startsWith('ph:') ? galleryItemsStore.find((g) => g.path === path) : undefined;
      const name = entry?.node.name ?? galItem?.name ?? displayNameOfVfsPath(path);
      const token = entry?.node.thumbToken ?? galItem?.mediaId ?? makeOpaqueToken(`${kind}:${path}`);
      const mimeType = entry?.node.mimeType ?? galItem?.mime ?? guessMimeType(name);
      const sizeBytes = Math.max(0, entry?.node.size ?? galItem?.sizeBytes ?? 0);
      const preview = buildMockMediaSvgDataUri(
        path,
        name,
        mimeType.startsWith('video/') ? 'VIDEO' : 'IMAGE',
      );
      mockTokenPreviewRegistry.set(token, preview);
      const url = kind === 'media' ? buildMediaStreamUrl(token) : preview;
      return { token, url, mimeType, sizeBytes };
    },
    async presentNativeVideoPlayer({ path }) {
      systemBus.emit('toastMessage', { message: `Native video player opened: ${displayNameOfVfsPath(path)}` });
    },
    async openExternally({ path }) {
      systemBus.emit('toastMessage', { message: `Opened externally: ${displayNameOfVfsPath(path)}` });
    },
    async shareItems({ paths }) {
      systemBus.emit('toastMessage', { message: `Shared ${paths.length} item(s)` });
    },
    async installApk({ path }) {
      systemBus.emit('toastMessage', { message: `Installing ${displayNameOfVfsPath(path)}…` });
    },

    async listFavorites() {
      return { favorites: [...favorites].sort((a, b) => a.order - b.order) };
    },
    async addFavorite({ name, path, isDirectory }) {
      const existing = favorites.find((f) => f.path === path);
      if (existing) return { favorite: existing };
      const fav: FavoriteDto = {
        id: genId('fav'),
        name,
        path,
        isDirectory,
        createdAtMs: Date.now(),
        lastUsedAtMs: Date.now(),
        order: favorites.length,
      };
      favorites = [...favorites, fav];
      return { favorite: fav };
    },
    async removeFavorite({ id }) {
      favorites = favorites.filter((f) => f.id !== id).map((f, idx) => ({ ...f, order: idx }));
    },
    async renameFavorite({ id, name }) {
      favorites = favorites.map((f) => (f.id === id ? { ...f, name } : f));
    },
    async reorderFavorites({ ids }) {
      const map = new Map(favorites.map((f) => [f.id, f]));
      const reordered: FavoriteDto[] = [];
      for (const id of ids) {
        const item = map.get(id);
        if (item) {
          reordered.push({ ...item, order: reordered.length });
          map.delete(id);
        }
      }
      for (const rest of map.values()) {
        reordered.push({ ...rest, order: reordered.length });
      }
      favorites = reordered;
    },
    async touchFavorite({ id }) {
      favorites = favorites.map((f) => (f.id === id ? { ...f, lastUsedAtMs: Date.now() } : f));
    },
    async restoreDefaultFavorites() {
      favorites = makeDefaultFavorites();
      return { favorites: [...favorites] };
    },
    async exportFavoritesJson() {
      return { json: JSON.stringify(favorites, null, 2) };
    },
    async importFavoritesJson({ json, merge }) {
      const parsed = JSON.parse(json) as FavoriteDto[];
      if (Array.isArray(parsed)) {
        favorites = merge ? [...favorites, ...parsed] : [...parsed];
      }
      return { favorites: [...favorites] };
    },

    async listServers() {
      return {
        servers: [...servers],
        hasGoogleAccountAuth: capabilities.hasAndroidAccountGDrive,
        defaultGDriveClientId: '304560912778-minifile.apps.googleusercontent.com',
        hasDefaultGDriveClientSecret: false,
      };
    },
    async testFtpConnection({ host, port }) {
      if (!host.trim()) return { ok: false, error: 'Host is required' };
      return { ok: true, welcomeBanner: `220 MiniFile FTP (${host}:${port}) Ready` };
    },
    async saveFtpServer(ftpOpts) {
      const id = ftpOpts.id || genId('ftp');
      const initPath = ftpOpts.initialPath.startsWith('/') ? ftpOpts.initialPath : `/${ftpOpts.initialPath || ''}`;
      const server: ServerBookmarkDto = {
        id,
        kind: 'ftp',
        name: ftpOpts.name.trim() || ftpOpts.host,
        displayUrl: `ftp://${ftpOpts.host}:${ftpOpts.port}${initPath}`,
        rootPath: `ftp://${id}${initPath}`,
        createdAtMs: Date.now(),
        host: ftpOpts.host,
        port: ftpOpts.port,
        anonymous: ftpOpts.anonymous,
        username: ftpOpts.username,
        hasPassword: Boolean(ftpOpts.password),
        useUTF8: ftpOpts.useUTF8 ?? true,
        initialPath: initPath,
      };
      servers = ftpOpts.id ? servers.map((s) => (s.id === id ? server : s)) : [...servers, server];
      if (!entries.has(server.rootPath)) {
        registerNode(server.rootPath, { isDirectory: true });
      }
      return { server };
    },
    async removeServer({ id }) {
      servers = servers.filter((s) => s.id !== id);
    },
    async updateGDriveMetadata({ id, name, initialPath }) {
      servers = servers.map((s) => (s.id === id ? { ...s, name, initialPath } : s));
    },
    async getGDriveSignInState() {
      return { state: gdriveSignInState };
    },
    async gdriveSignInSystemAccount({ displayName, initialPath, existingId }) {
      const id = existingId || genId('gdrive');
      const server: ServerBookmarkDto = {
        id,
        kind: 'gdrive',
        name: displayName || 'Google Drive',
        displayUrl: 'gdrive://user@example.com/',
        rootPath: `gdrive://${id}/`,
        createdAtMs: Date.now(),
        initialPath: initialPath || '/',
        email: 'user@example.com',
        authMode: 'SYSTEM_ACCOUNT',
        accountName: 'user@example.com',
        hasClientSecret: false,
      };
      servers = existingId ? servers.map((s) => (s.id === id ? server : s)) : [...servers, server];
      registerNode(server.rootPath, { isDirectory: true });
      gdriveSignInState = { phase: 'SUCCESS', server, isReauth: Boolean(existingId) };
      vfsBus.emit('gdriveSignInState', { state: gdriveSignInState });
      return { server };
    },
    async gdriveStartBrowserSignIn({ displayName, initialPath, existingId }) {
      gdriveSignInState = {
        phase: 'WAITING_FOR_BROWSER',
        authUrl: 'https://accounts.google.com/o/oauth2/v2/auth?client_id=minifile&response_type=code',
      };
      vfsBus.emit('gdriveSignInState', { state: gdriveSignInState });
      const id = existingId || genId('gdrive');
      const server: ServerBookmarkDto = {
        id,
        kind: 'gdrive',
        name: displayName || 'Google Drive',
        displayUrl: 'gdrive://browser@example.com/',
        rootPath: `gdrive://${id}/`,
        createdAtMs: Date.now(),
        initialPath: initialPath || '/',
        email: 'browser@example.com',
        authMode: 'BROWSER_PKCE',
        hasClientSecret: false,
      };
      servers = existingId ? servers.map((s) => (s.id === id ? server : s)) : [...servers, server];
      registerNode(server.rootPath, { isDirectory: true });
      gdriveSignInState = { phase: 'SUCCESS', server, isReauth: Boolean(existingId) };
      vfsBus.emit('gdriveSignInState', { state: gdriveSignInState });
      return { server };
    },
    async gdriveSubmitPastedToken({ displayName, initialPath, existingId }) {
      const id = existingId || genId('gdrive');
      const server: ServerBookmarkDto = {
        id,
        kind: 'gdrive',
        name: displayName || 'Google Drive (Token)',
        displayUrl: 'gdrive://token@example.com/',
        rootPath: `gdrive://${id}/`,
        createdAtMs: Date.now(),
        initialPath: initialPath || '/',
        email: 'token@example.com',
        authMode: 'PASTED_TOKEN',
        hasClientSecret: false,
      };
      servers = existingId ? servers.map((s) => (s.id === id ? server : s)) : [...servers, server];
      registerNode(server.rootPath, { isDirectory: true });
      gdriveSignInState = { phase: 'SUCCESS', server, isReauth: Boolean(existingId) };
      vfsBus.emit('gdriveSignInState', { state: gdriveSignInState });
      return { server };
    },
    async gdriveCancelSignIn() {
      gdriveSignInState = { phase: 'IDLE' };
      vfsBus.emit('gdriveSignInState', { state: gdriveSignInState });
    },
    async updateICloudMetadata({ id, name }) {
      servers = servers.map((s) => (s.id === id ? { ...s, name } : s));
    },
    async getICloudSignInState() {
      return { state: icloudSignInState };
    },
    async icloudStartSignIn({ appleId, password, displayName, region, existingId }) {
      if (password === 'wrong-password') {
        icloudSignInState = {
          phase: 'ERROR',
          code: 'AUTH_REQUIRED',
          message: 'Invalid Apple ID or password.',
        };
        vfsBus.emit('icloudSignInState', { state: icloudSignInState });
        return { state: icloudSignInState };
      }
      pendingICloudDraft = {
        appleId,
        displayName,
        region,
        ...(existingId ? { existingId } : {}),
      };
      icloudSignInState = {
        phase: 'NEED_2FA',
        mode: 'PUSH',
        chinaSwitched: region === 'CHINA',
        trustedPhones: [{ id: 1, numberWithDialCode: '+1 (•••) •••-0199', pushMode: 'sms' }],
      };
      vfsBus.emit('icloudSignInState', { state: icloudSignInState });
      return { state: icloudSignInState };
    },
    async icloudSubmit2FA({ code }) {
      if (code.trim().length !== 6) {
        icloudSignInState = {
          phase: 'NEED_2FA',
          mode: 'PUSH',
          chinaSwitched: false,
          trustedPhones: [{ id: 1, numberWithDialCode: '+1 (•••) •••-0199', pushMode: 'sms' }],
          error: 'Enter the 6-digit verification code.',
        };
        vfsBus.emit('icloudSignInState', { state: icloudSignInState });
        return { state: icloudSignInState };
      }
      const draft = pendingICloudDraft;
      const id = draft?.existingId || genId('icloud');
      const appleId = draft?.appleId || 'user@icloud.com';
      const server: ServerBookmarkDto = {
        id,
        kind: 'icloud',
        name: draft?.displayName || appleId,
        displayUrl: `icloud://${appleId}/`,
        rootPath: `icloud://${id}/`,
        createdAtMs: Date.now(),
        appleId,
        region: draft?.region ?? 'AUTO',
        isChinaMainland: draft?.region === 'CHINA',
      };
      servers = draft?.existingId ? servers.map((s) => (s.id === id ? server : s)) : [...servers, server];
      registerNode(server.rootPath, { isDirectory: true, canWrite: false });
      registerNode(`icloud://${id}/iCloud Drive`, { isDirectory: true });
      icloudSignInState = { phase: 'SUCCESS', server, isReauth: Boolean(draft?.existingId) };
      vfsBus.emit('icloudSignInState', { state: icloudSignInState });
      return { state: icloudSignInState };
    },
    async icloudResendPush() {},
    async icloudSwitchToSms() {
      icloudSignInState = {
        phase: 'SELECT_SMS_PHONE',
        trustedPhones: [{ id: 1, numberWithDialCode: '+1 (•••) •••-0199', pushMode: 'sms' }],
      };
      vfsBus.emit('icloudSignInState', { state: icloudSignInState });
      return { state: icloudSignInState };
    },
    async icloudSelectSmsPhone() {
      icloudSignInState = {
        phase: 'NEED_2FA',
        mode: 'SMS',
        smsTarget: '+1 (•••) •••-0199',
        chinaSwitched: false,
        trustedPhones: [{ id: 1, numberWithDialCode: '+1 (•••) •••-0199', pushMode: 'sms' }],
      };
      vfsBus.emit('icloudSignInState', { state: icloudSignInState });
      return { state: icloudSignInState };
    },
    async icloudApprovePcs({ serverId }) {
      const server = servers.find((s) => s.id === serverId);
      if (server) {
        icloudSignInState = {
          phase: 'SUCCESS',
          server,
          isReauth: true,
        };
      } else {
        icloudSignInState = {
          phase: 'ERROR',
          code: 'NOT_FOUND',
          message: `iCloud account ${serverId} not found.`,
        };
      }
      vfsBus.emit('icloudSignInState', { state: icloudSignInState });
      return { state: icloudSignInState };
    },
    async icloudCancelSignIn() {
      icloudSignInState = { phase: 'IDLE' };
      pendingICloudDraft = null;
      vfsBus.emit('icloudSignInState', { state: icloudSignInState });
    },

    async getPendingIncomingShare() {
      return { share: incomingShare };
    },
    async updateIncomingShareFileName({ itemId, name }) {
      if (!incomingShare) return;
      incomingShare = {
        ...incomingShare,
        items: incomingShare.items.map((it) => (it.id === itemId ? { ...it, editedName: name } : it)),
      };
      vfsBus.emit('incomingShareUpdated', { share: incomingShare });
    },
    async removeIncomingShareItem({ itemId }) {
      if (!incomingShare) return;
      const items = incomingShare.items.filter((it) => it.id !== itemId);
      incomingShare = items.length > 0 ? { ...incomingShare, items } : null;
      vfsBus.emit('incomingShareUpdated', { share: incomingShare });
    },
    async executeIncomingShareSave({ destDir }) {
      const saved = incomingShare?.items ?? [];
      for (const item of saved) {
        registerNode(joinVfsChild(destDir, item.editedName || item.name), {
          isDirectory: item.isDirectory,
          size: item.size,
          ...(item.isTextSnippet ? { content: 'Shared snippet\n' } : {}),
          lastModifiedMs: Date.now(),
        });
      }
      incomingShare = null;
      vfsBus.emit('incomingShareUpdated', { share: null });
      vfsBus.emit('directoryInvalidated', { dirPath: destDir });
      return {
        savedCount: saved.length,
        skippedCount: 0,
        failedCount: 0,
        destPath: destDir,
        message: `Saved ${saved.length} item(s) to ${displayNameOfVfsPath(destDir)}`,
      };
    },
    async cancelIncomingShare() {
      incomingShare = null;
      vfsBus.emit('incomingShareUpdated', { share: null });
    },

    addListener(eventName, listenerFunc) {
      return vfsBus.addListener(eventName, listenerFunc);
    },
  };

  // ============================================================================
  // Plugin 2: MiniFileGallery
  // ============================================================================
  const buildGallerySections = (
    items: GalleryItemDto[],
    groupBy: 'DAY' | 'MONTH' | 'YEAR' | 'PLACE' | 'FOLDER' | 'ALBUM',
  ): TimelineSectionDto[] => {
    const groups = new Map<string, { title: string; subtitle?: string; placeClusterId?: string; items: GalleryItemDto[] }>();
    for (const item of items) {
      let key = 'day-today';
      let title = 'Today';
      let subtitle: string | undefined;
      let placeClusterId: string | undefined;
      const d = new Date(item.bestDateMs);
      if (groupBy === 'DAY') {
        key = d.toISOString().slice(0, 10);
        title = key === '2026-04-01' ? 'Today' : key === '2026-03-31' ? 'Yesterday' : key;
        if (item.geo) {
          subtitle = item.geo.lat > 36 ? 'San Francisco' : item.geo.lon > 138 ? placeNames.get('place-tokyo') : placeNames.get('place-kyoto');
        }
      } else if (groupBy === 'MONTH') {
        key = d.toISOString().slice(0, 7);
        title = key === '2026-04' ? 'April 2026' : 'March 2026';
      } else if (groupBy === 'YEAR') {
        key = String(d.getFullYear());
        title = key;
      } else if (groupBy === 'PLACE') {
        if (!item.geo) {
          key = 'no-location';
          title = 'No Location';
        } else if (item.geo.lon > 138) {
          key = 'place-tokyo';
          title = placeNames.get('place-tokyo') ?? 'Tokyo';
          placeClusterId = 'place-tokyo';
        } else if (item.geo.lon > 130) {
          key = 'place-kyoto';
          title = placeNames.get('place-kyoto') ?? 'Kyoto';
          placeClusterId = 'place-kyoto';
        } else {
          key = 'place-sf';
          title = placeNames.get('place-sf') ?? 'San Francisco';
          placeClusterId = 'place-sf';
        }
      } else if (groupBy === 'FOLDER' || groupBy === 'ALBUM') {
        key = item.bucketDir ?? 'library';
        title = item.bucketDir ? displayNameOfVfsPath(item.bucketDir) : 'Library';
      }
      let grp = groups.get(key);
      if (!grp) {
        grp = {
          title,
          ...(subtitle ? { subtitle } : {}),
          ...(placeClusterId ? { placeClusterId } : {}),
          items: [],
        };
        groups.set(key, grp);
      }
      grp.items.push(item);
    }

    const sections: TimelineSectionDto[] = [];
    let cursor = 0;
    for (const [id, grp] of groups.entries()) {
      sections.push({
        id,
        title: grp.title,
        ...(grp.subtitle ? { subtitle: grp.subtitle } : {}),
        ...(grp.placeClusterId ? { placeClusterId: grp.placeClusterId } : {}),
        startIndex: cursor,
        count: grp.items.length,
        ...(grp.items[0]?.bestDateMs ? { dateMs: grp.items[0].bestDateMs } : {}),
      });
      cursor += grp.items.length;
    }
    return sections;
  };

  const gallery: MiniFileGalleryPlugin = {
    async getPhotoAuthStatus() {
      return { status: photoAuthStatus, totalCount: galleryItemsStore.length };
    },
    async requestPhotoAccess() {
      photoAuthStatus = 'authorized';
      return { status: 'authorized' };
    },
    async presentLimitedLibraryPicker() {
      systemBus.emit('toastMessage', { message: 'Updated selected Photos library items' });
    },
    async pickPhotosZeroPermission() {
      const picked = galleryItemsStore.slice(0, 2).map((g) => g.path);
      return { pickedPaths: picked };
    },
    async getRecentMedia({ limit }) {
      const count = Math.max(1, Math.min(20, limit ?? 8));
      return { items: galleryItemsStore.slice(0, count) };
    },
    async openGalleryScope(scopeOpts) {
      let filtered = [...galleryItemsStore];
      if (scopeOpts.scope.kind === 'FOLDER') {
        const dir = scopeOpts.scope.dir;
        const includeSub = scopeOpts.scope.includeSubtree ?? true;
        filtered = filtered.filter((item) => {
          if (!item.bucketDir) return true;
          return includeSub ? isSameOrDescendantPath(dir, item.bucketDir) : item.bucketDir === dir;
        });
      } else if (scopeOpts.scope.kind === 'ALBUM') {
        const aid = scopeOpts.scope.albumId;
        if (aid === 'album-favorites') {
          filtered = filtered.filter((item) => item.flags.favorite);
        } else if (aid === 'album-japan') {
          filtered = filtered.filter((item) => item.geo && item.geo.lon > 130);
        }
      } else if (scopeOpts.scope.kind === 'PLACE') {
        const cid = scopeOpts.scope.clusterId;
        filtered = filtered.filter((item) => {
          if (!item.geo) return false;
          if (cid === 'place-tokyo') return item.geo.lon > 138;
          if (cid === 'place-kyoto') return item.geo.lon > 130 && item.geo.lon <= 138;
          return item.geo.lon < 0;
        });
      }
      if (scopeOpts.filter === 'PHOTOS') {
        filtered = filtered.filter((i) => i.kind === 'IMAGE');
      } else if (scopeOpts.filter === 'VIDEOS') {
        filtered = filtered.filter((i) => i.kind === 'VIDEO');
      }
      if (scopeOpts.filter === 'VIDEOS') {
        if (scopeOpts.videoSort === 'LARGEST') {
          filtered.sort((a, b) => b.sizeBytes - a.sizeBytes);
        } else if (scopeOpts.videoSort === 'LONGEST') {
          filtered.sort((a, b) => b.durationMs - a.durationMs);
        } else {
          filtered.sort((a, b) => b.bestDateMs - a.bestDateMs);
        }
      } else {
        filtered.sort((a, b) => b.bestDateMs - a.bestDateMs);
      }

      const sections = buildGallerySections(filtered, scopeOpts.groupBy);
      const limit = Math.max(
        1,
        Math.min(GALLERY_SNAPSHOT_MAX_LIMIT, scopeOpts.initialLimit ?? GALLERY_SNAPSHOT_DEFAULT_LIMIT),
      );
      const albums: GalleryAlbumDto[] = [
        {
          id: 'album-recents',
          title: 'Recents',
          count: galleryItemsStore.length,
          ...(galleryItemsStore[0]?.mediaId ? { coverMediaId: galleryItemsStore[0].mediaId } : {}),
          isSmartAlbum: true,
        },
        {
          id: 'album-favorites',
          title: 'Favorites',
          count: galleryItemsStore.filter((i) => i.flags.favorite).length,
          ...(galleryItemsStore[0]?.mediaId ? { coverMediaId: galleryItemsStore[0].mediaId } : {}),
          isSmartAlbum: true,
        },
        {
          id: 'album-japan',
          title: 'Japan Trip',
          count: 5,
          ...(galleryItemsStore[3]?.mediaId ? { coverMediaId: galleryItemsStore[3].mediaId } : {}),
          isSmartAlbum: false,
        },
      ];
      const snapshotId = genId('gal-snap');
      const header: GallerySnapshotHeaderDto = {
        requestId: scopeOpts.requestId,
        snapshotId,
        stage: 'FULL',
        totalCount: filtered.length,
        photoCount: filtered.filter((i) => i.kind === 'IMAGE').length,
        videoCount: filtered.filter((i) => i.kind === 'VIDEO').length,
        sections,
        albums,
        directSubfolders:
          scopeOpts.scope.kind === 'FOLDER' && scopeOpts.scope.dir === cameraDir
            ? [{ name: 'RAW', path: joinVfsChild(cameraDir, 'RAW') }]
            : [],
        nonMediaDirectCount: scopeOpts.scope.kind === 'FOLDER' && scopeOpts.scope.dir === cameraDir ? 1 : 0,
        hiddenByNomedia:
          scopeOpts.scope.kind === 'FOLDER' && scopeOpts.scope.dir === screenshotsDir && !isIos,
        truncatedByBudget: false,
        isRefreshingGeo: false,
        initialItems: filtered.slice(0, limit),
      };
      putGallerySnapshot({ id: snapshotId, items: filtered, sections, header });
      return header;
    },
    async getGalleryItems({ snapshotId, offset, limit }) {
      const snap = gallerySnapshots.get(snapshotId);
      if (!snap) return { items: [], totalCount: 0 };
      const safeOffset = Math.max(0, Math.floor(offset));
      const safeLimit = Math.max(1, Math.min(GALLERY_SNAPSHOT_MAX_LIMIT, Math.floor(limit)));
      return {
        items: snap.items.slice(safeOffset, safeOffset + safeLimit),
        totalCount: snap.items.length,
      };
    },
    async getGallerySnapshotPaths({ snapshotId, ranges }) {
      const snap = gallerySnapshots.get(snapshotId);
      if (!snap) return { paths: [] };
      return { paths: resolveRanges(snap.items, ranges) };
    },
    async closeGalleryScope({ snapshotId }) {
      gallerySnapshots.delete(snapshotId);
    },
    async cancelRequest() {},
    async setFolderLensOverride({ dir, lens }) {
      folderLensOverrides.set(dir, lens);
    },
    async resetFolderLensPreferences() {
      folderLensOverrides.clear();
    },
    async renamePlaceCluster({ clusterId, customName }) {
      placeNames.set(clusterId, customName);
    },
    async probeImageEdit({ path }) {
      const item = galleryItemsStore.find((g) => g.path === path);
      const name = item?.name ?? displayNameOfVfsPath(path);
      const isHeic = name.toLowerCase().endsWith('.heic');
      const existingRecipe = savedImageRecipes.get(path);
      const w = item?.width ?? 4032;
      const h = item?.height ?? 3024;
      const previewScale = 400 / Math.max(w, h, 1);
      return {
        width: w,
        height: h,
        mime: isHeic ? 'image/heic' : 'image/jpeg',
        isHeic,
        isLivePhoto: Boolean(item?.flags.livePhoto),
        canReplaceOriginal: !isHeic,
        ...(existingRecipe ? { existingRecipe } : {}),
        previewUrl: buildMockMediaSvgDataUri(
          path,
          name,
          'IMAGE',
          Math.max(120, Math.round(w * previewScale)),
          Math.max(120, Math.round(h * previewScale)),
        ),
      };
    },
    async saveImageEdit({ path, recipe, replaceOriginal }) {
      if (replaceOriginal) {
        savedImageRecipes.set(path, recipe);
      }
      const item = galleryItemsStore.find((g) => g.path === path);
      const base = item?.name ?? displayNameOfVfsPath(path);
      const fileName = replaceOriginal ? base : `edited_${base.replace(/\.heic$/i, '.jpg')}`;
      return {
        savedPath: path,
        fileName,
        message: replaceOriginal ? `Replaced ${fileName}` : `Saved copy ${fileName}`,
      };
    },
    async probeVideoEdit({ path }) {
      const item = galleryItemsStore.find((g) => g.path === path);
      const name = item?.name ?? displayNameOfVfsPath(path);
      return {
        durationMs: item?.durationMs && item.durationMs > 0 ? item.durationMs : 62_500,
        width: item?.width ?? 1920,
        height: item?.height ?? 1080,
        rotationDegrees: 0,
        hasAudio: true,
        canLosslessEdit: true,
        canReplaceOriginal: true,
        mediaUrl: buildMockMediaSvgDataUri(path, name, 'VIDEO'),
        keyframesMs: [0, 2000, 4000, 6000, 10000, 20000, 30000, 45000, 60000],
      };
    },
    async previewVideoRemuxPlan({ trimStartMs, trimEndMs }) {
      const alignedStart = Math.floor(trimStartMs / 2000) * 2000;
      const alignedEnd = Math.ceil(trimEndMs / 2000) * 2000;
      return {
        valid: alignedEnd > alignedStart,
        actualStartMs: alignedStart,
        actualEndMs: alignedEnd,
        keyframesAligned: true,
      };
    },
    async saveVideoEdit({ path, replaceOriginal }) {
      const base = displayNameOfVfsPath(path);
      const fileName = replaceOriginal ? base : `trimmed_${base}`;
      return {
        savedPath: path,
        fileName,
        message: replaceOriginal ? `Replaced ${fileName}` : `Saved copy ${fileName}`,
      };
    },
    async prepareMediaForExport({ paths, format, removeLocation }) {
      const scratchBase = joinVfsChild(primaryRoot, '.export_scratch');
      if (!entries.has(scratchBase)) {
        registerNode(scratchBase, { isDirectory: true });
      }
      const preparedPaths = paths.map((p) => {
        if (p.startsWith('ph:') || removeLocation || format === 'MOST_COMPATIBLE') {
          const item = galleryItemsStore.find((g) => g.path === p);
          const rawName = item?.name ?? displayNameOfVfsPath(p);
          const outName =
            format === 'MOST_COMPATIBLE' ? rawName.replace(/\.heic$/i, '.jpg') : rawName;
          const staged = joinVfsChild(scratchBase, outName);
          registerNode(staged, {
            isDirectory: false,
            size: item?.sizeBytes ?? entries.get(p)?.node.size ?? 1024,
            lastModifiedMs: Date.now(),
          });
          return staged;
        }
        return p;
      });
      return { preparedPaths, scratchDir: scratchBase };
    },
    async saveToPhotosLibrary({ paths }) {
      return { savedCount: paths.length };
    },
    async deleteMediaItems({ paths }) {
      const set = new Set(paths);
      for (let i = galleryItemsStore.length - 1; i >= 0; i--) {
        if (set.has(galleryItemsStore[i]!.path)) {
          galleryItemsStore.splice(i, 1);
        }
      }
      galleryBus.emit('recentMediaUpdated', { items: galleryItemsStore.slice(0, 8) });
      return { deletedCount: paths.length };
    },
    addListener(eventName, listenerFunc) {
      return galleryBus.addListener(eventName, listenerFunc);
    },
  };

  // ============================================================================
  // Plugin 3: MiniFileTransfer
  // ============================================================================
  const emitTransferSnapshotUpdates = () => {
    transferBus.emit('peersChanged', { peers: [...peers], isScanning: isScanningPeers });
    transferBus.emit('serverStateChanged', { server: { ...serverState } });
    transferBus.emit('activityLogUpdated', { rows: [...activityLog] });
    transferBus.emit('hotspotStateChanged', { hotspot: { ...hotspotState } });
  };

  const transfer: MiniFileTransferPlugin = {
    async setPeerBrowsingActive() {},
    async getTransferSnapshot(): Promise<TransferSnapshotDto> {
      return {
        discoverable: settings.peerDiscoverable,
        bleAvailability,
        peers: [...peers],
        isScanning: isScanningPeers,
        server: { ...serverState },
        hotspot: { ...hotspotState },
        activityLog: [...activityLog],
        pendingConsent,
        bleLinkUi,
        joinState,
      };
    },
    async setDiscoverable({ enabled }) {
      settings = { ...settings, peerDiscoverable: enabled };
      systemBus.emit('settingsChanged', { settings: { ...settings } });
    },
    async scanSubnet() {
      isScanningPeers = true;
      transferBus.emit('peersChanged', { peers: [...peers], isScanning: true });
      isScanningPeers = false;
      transferBus.emit('peersChanged', { peers: [...peers], isScanning: false });
    },
    async probeHotspotGateway() {},
    async addPeerByAddress({ rawAddress }) {
      const cleaned = rawAddress.trim().replace(/^https?:\/\//i, '');
      const [hostPart, portPart] = cleaned.split(':');
      const host = hostPart || '192.168.1.99';
      const port = Number(portPart) || 8080;
      const peer: PeerInfoDto = {
        id: genId('peer'),
        name: `Files (${host})`,
        host,
        port,
        source: 'MANUAL',
        platform: 'unknown',
        readOnly: false,
        isHotspotSubnet: false,
        bleDirectOnly: false,
      };
      peers = [...peers, peer];
      transferBus.emit('peersChanged', { peers: [...peers], isScanning: isScanningPeers });
      return { peer };
    },
    async forgetPeer({ peerId }) {
      peers = peers.filter((p) => p.id !== peerId);
      transferBus.emit('peersChanged', { peers: [...peers], isScanning: isScanningPeers });
    },
    async setFileSharingEnabled({ enabled }) {
      serverState = {
        ...serverState,
        httpRunning: enabled,
        httpStarting: false,
        httpUrls: enabled ? [`http://192.168.1.15:${settings.httpPort}`] : [],
        httpBoundPort: settings.httpPort,
        ftpRunning: enabled,
        ftpStarting: false,
        ftpUrls: enabled ? [`ftp://192.168.1.15:${settings.ftpPort}`] : [],
        ftpClients: enabled ? 1 : 0,
      };
      const nextRow: ActivityLogRowDto = {
        id: genId('log'),
        timestampMs: Date.now(),
        formattedTime: new Date().toTimeString().slice(0, 8),
        protocol: 'HTTP',
        clientIp: '127.0.0.1',
        summary: enabled
          ? `Started HTTP :${settings.httpPort} & FTP :${settings.ftpPort}`
          : 'Stopped HTTP & FTP servers',
      };
      activityLog = [nextRow, ...activityLog].slice(0, 100);
      emitTransferSnapshotUpdates();
    },
    async clearActivityLog() {
      activityLog = [];
      transferBus.emit('activityLogUpdated', { rows: [] });
    },
    async sendPathsToPeer({ peerId, paths }) {
      const peer = peers.find((p) => p.id === peerId);
      const opId = genId('send');
      vfsBus.emit('operationCompleted', {
        id: opId,
        kind: 'SEND',
        message: `Sent ${paths.length} item(s) to ${peer?.name ?? peerId}`,
        canRetry: false,
      });
      return { operationId: opId };
    },
    async pickAndSendToPeer({ peerId }) {
      const peer = peers.find((p) => p.id === peerId);
      systemBus.emit('toastMessage', { message: `Sent selected files to ${peer?.name ?? peerId}` });
      return { started: true };
    },
    async cancelActiveTransfer() {},
    async respondToConsent({ accept }) {
      const peerName = pendingConsent?.peerName ?? 'Device';
      pendingConsent = null;
      transferBus.emit('pendingConsentChanged', { consent: null });
      systemBus.emit('toastMessage', {
        message: accept ? `Accepted transfer from ${peerName}` : `Declined transfer from ${peerName}`,
      });
    },
    async cancelBleLink() {
      bleLinkUi = null;
      transferBus.emit('bleLinkUiChanged', { linkUi: null });
    },
    async dismissBleLinkUi() {
      bleLinkUi = null;
      transferBus.emit('bleLinkUiChanged', { linkUi: null });
    },
    async startHotspotDirect({ filesOnlyQr }) {
      const ssid = isIos ? hotspotState.savedSsidOverride || "Alex's iPhone" : 'AndroidShare_4210';
      const pass = isIos ? iosHotspotPasswordSecret ?? '' : hostHotspotPasswordSecret ?? '';
      const hostIp = isIos ? '172.20.10.1' : '192.168.49.1';
      const browserUrl = `http://${hostIp}:${settings.httpPort}`;
      const wifiQrPayload = `WIFI:T:WPA;S:${ssid};P:${pass};;`;
      const filesQrPayload = `minifile://hotspot?ip=${hostIp}&port=${settings.httpPort}`;
      hotspotState = {
        status: 'ACTIVE',
        ssid,
        hasPassword: Boolean(pass),
        hostIp,
        httpPort: settings.httpPort,
        wifiQrMatrix: encodeTextToQrMatrixDto(wifiQrPayload),
        filesQrMatrix: encodeTextToQrMatrixDto(filesQrPayload),
        browserUrl,
        filesOnlyQr: Boolean(filesOnlyQr),
        bridgeActive: isIos,
        hasSavedHotspotPassword: Boolean(iosHotspotPasswordSecret),
        ...(hotspotState.savedSsidOverride ? { savedSsidOverride: hotspotState.savedSsidOverride } : {}),
        joinedPeers: [
          {
            id: 'peer-hotspot-guest',
            name: isIos ? 'Pixel 9 Pro' : 'iPhone 16',
            host: isIos ? '172.20.10.2' : '192.168.49.2',
            port: 8080,
            source: 'HOTSPOT',
            platform: isIos ? 'android' : 'ios',
            readOnly: false,
            isHotspotSubnet: true,
            bleDirectOnly: false,
          },
        ],
      };
      transferBus.emit('hotspotStateChanged', { hotspot: { ...hotspotState } });
      return { state: { ...hotspotState } };
    },
    async stopHotspotDirect() {
      hotspotState = {
        status: 'IDLE',
        hasPassword: false,
        hasSavedHotspotPassword: Boolean(iosHotspotPasswordSecret),
        ...(hotspotState.savedSsidOverride ? { savedSsidOverride: hotspotState.savedSsidOverride } : {}),
        joinedPeers: [],
      };
      transferBus.emit('hotspotStateChanged', { hotspot: { ...hotspotState } });
    },
    async setHotspotDirectPresented() {},
    async saveIosHotspotCredentials({ ssid, password }) {
      if (password.length < 8) {
        return { ok: false, issue: 'Hotspot password must be at least 8 characters.' };
      }
      iosHotspotPasswordSecret = password;
      hotspotState = {
        ...hotspotState,
        savedSsidOverride: ssid,
        hasSavedHotspotPassword: true,
      };
      transferBus.emit('hotspotStateChanged', { hotspot: { ...hotspotState } });
      return { ok: true };
    },
    async clearIosHotspotPassword() {
      iosHotspotPasswordSecret = null;
      hotspotState = { ...hotspotState, hasSavedHotspotPassword: false };
      transferBus.emit('hotspotStateChanged', { hotspot: { ...hotspotState } });
    },
    async copyHotspotPassword() {
      systemBus.emit('toastMessage', { message: 'Copied Wi-Fi password' });
    },
    async revealHotspotPassword({ source }) {
      if (source === 'JOIN') return { password: joinHotspotPasswordSecret };
      return { password: isIos ? iosHotspotPasswordSecret : hostHotspotPasswordSecret };
    },
    async scanQrCode() {
      return { status: 'MANUAL' };
    },
    async handleQrPayload({ rawText }) {
      const trimmed = rawText.trim();
      if (trimmed.toUpperCase().startsWith('WIFI:') || trimmed.startsWith('minifile://hotspot')) {
        joinState = {
          status: 'CONNECTED',
          role: 'QR_JOIN',
          ssid: 'AndroidShare_4210',
          hasPassword: true,
          ...(peers[0] ? { peer: peers[0] } : {}),
          message: 'Connected to AndroidShare_4210 hotspot.',
          canFallbackWifi: true,
        };
        transferBus.emit('joinStateChanged', { joinState });
        return { kind: 'HOTSPOT', message: 'Joining hotspot…' };
      }
      await transfer.addPeerByAddress({ rawAddress: trimmed });
      return { kind: 'PEER', message: `Added ${trimmed}` };
    },
    async cancelJoinHotspot() {
      joinState = null;
      transferBus.emit('joinStateChanged', { joinState: null });
    },
    async dismissJoinHotspot() {
      joinState = null;
      transferBus.emit('joinStateChanged', { joinState: null });
    },
    async openSystemWifiSettings() {
      systemBus.emit('toastMessage', { message: 'Opened system Wi-Fi settings' });
    },
    async openLocationSettings() {
      systemBus.emit('toastMessage', { message: 'Opened Location settings' });
    },
    async requestNearbyPermissions() {
      bleAvailability = 'READY';
      transferBus.emit('bleAvailabilityChanged', { availability: 'READY' });
      return { bleAvailability: 'READY' };
    },
    addListener(eventName, listenerFunc) {
      return transferBus.addListener(eventName, listenerFunc);
    },
  };

  // ============================================================================
  // Plugin 4: MiniFileSystem
  // ============================================================================
  const system: MiniFileSystemPlugin = {
    async getCapabilities() {
      return { ...capabilities };
    },
    async getSettings() {
      return { settings: { ...settings } };
    },
    async updateSettings({ patch, ftpPassword, httpPin, clearHttpPin }) {
      const nextLang = patch.appLanguage ?? settings.appLanguage;
      if (ftpPassword !== undefined) {
        localFtpPasswordSecret = ftpPassword;
      }
      settings = {
        ...settings,
        ...patch,
        resolvedLanguage: resolveLang(nextLang),
        ...(ftpPassword !== undefined ? { hasFtpPassword: ftpPassword.length > 0 } : {}),
        ...(httpPin !== undefined ? { hasHttpPin: httpPin.length > 0 } : {}),
        ...(clearHttpPin ? { hasHttpPin: false } : {}),
      };
      systemBus.emit('settingsChanged', { settings: { ...settings } });
      return { settings: { ...settings } };
    },
    async getDynamicPalette(): Promise<DynamicPaletteResponseDto> {
      if (!capabilities.hasDynamicColor) {
        return { supported: false };
      }
      return {
        supported: true,
        dark: {
          bg: '#1E1F24',
          surface: '#1E1F24',
          surfaceDim: '#16181D',
          surfaceBright: '#383B43',
          surfaceLowest: '#181A1F',
          surfaceLow: '#26282F',
          surfaceContainer: '#2B2E36',
          surfaceHigh: '#32353E',
          surfaceHighest: '#3B3E48',
          surfaceVariant: '#44464F',
          onSurface: '#E3E2E9',
          onSurfaceVariant: '#C5C6D0',
          outline: '#8F909A',
          outlineVariant: '#44464F',
          primary: '#A8C8FF',
          onPrimary: '#002F6C',
          primaryContainer: '#08459E',
          onPrimaryContainer: '#D7E3FF',
          secondary: '#BDC7DC',
          onSecondary: '#273141',
          secondaryContainer: '#3D4758',
          onSecondaryContainer: '#D9E3F8',
          tertiary: '#A7D0B7',
          onTertiary: '#103726',
          tertiaryContainer: '#284E3B',
          onTertiaryContainer: '#C2ECD2',
          error: '#FFB4AB',
          onError: '#690005',
          errorContainer: '#93000A',
          onErrorContainer: '#FFDAD6',
        },
        light: {
          bg: '#FAF9FD',
          surface: '#FAF9FD',
          surfaceDim: '#DAD9DF',
          surfaceBright: '#FAF9FD',
          surfaceLowest: '#FFFFFF',
          surfaceLow: '#F4F3F7',
          surfaceContainer: '#EEEEF3',
          surfaceHigh: '#E8E7EC',
          surfaceHighest: '#E2E1E7',
          surfaceVariant: '#E1E2EC',
          onSurface: '#1A1B20',
          onSurfaceVariant: '#44464F',
          outline: '#757780',
          outlineVariant: '#C5C6D0',
          primary: '#2B5BBF',
          onPrimary: '#FFFFFF',
          primaryContainer: '#D9E2FF',
          onPrimaryContainer: '#001945',
          secondary: '#575E71',
          onSecondary: '#FFFFFF',
          secondaryContainer: '#DBE2F9',
          onSecondaryContainer: '#141B2C',
          tertiary: '#3E6657',
          onTertiary: '#FFFFFF',
          tertiaryContainer: '#C0ECD9',
          onTertiaryContainer: '#002117',
          error: '#BA1A1A',
          onError: '#FFFFFF',
          errorContainer: '#FFDAD6',
          onErrorContainer: '#410002',
        },
      };
    },
    async revealLocalFtpPassword() {
      return { password: localFtpPasswordSecret };
    },
    async saveNavigationState({ state }) {
      persistedNavState = state;
    },
    async restoreNavigationState() {
      return { state: persistedNavState };
    },
    async getStoragePermissionState() {
      return { hasAllFilesAccess, hasMediaLocation };
    },
    async requestAllFilesAccess() {
      hasAllFilesAccess = true;
      systemBus.emit('storagePermissionChanged', { hasAllFilesAccess, hasMediaLocation });
      return { granted: true };
    },
    async requestMediaLocationPermission() {
      hasMediaLocation = true;
      systemBus.emit('storagePermissionChanged', { hasAllFilesAccess, hasMediaLocation });
      return { granted: true };
    },
    async copyToClipboard({ text }) {
      if (typeof navigator !== 'undefined' && navigator.clipboard?.writeText) {
        await navigator.clipboard.writeText(text).catch(() => {});
      }
    },
    async openExternalUrl() {},
    async setKeepScreenOn() {},
    async setSystemBarTheme() {},
    async getDiagnosticStats() {
      return { enabled: settings.diagnosticLoggingEnabled, totalBytes: diagnosticBytes };
    },
    async copyDiagnosticLogs() {
      return { ok: true };
    },
    async exportDiagnosticLogs() {
      return { ok: true };
    },
    async clearDiagnosticLogs() {
      diagnosticBytes = 0;
      systemBus.emit('diagnosticStatsChanged', {
        enabled: settings.diagnosticLoggingEnabled,
        totalBytes: 0,
      });
    },
    async presentNativeFeedbackSheet() {
      if (!capabilities.hasNativeFeedbackSheet) {
        throw Object.assign(new Error('Native feedback sheet is iOS-only'), { code: 'UNIMPLEMENTED' });
      }
      systemBus.emit('toastMessage', { message: 'Opened native VibeFeedbackKit sheet' });
    },
    async pickFeedbackImage() {
      return { uri: 'content://mock/screenshot.png', name: 'screenshot.png', sizeBytes: 184_320 };
    },
    async sendAndroidFeedbackEmail({ to }) {
      systemBus.emit('toastMessage', { message: `Opened email composer to ${to}` });
    },
    async getApkUpdateState() {
      if (!capabilities.hasAndroidApkUpdater) {
        throw Object.assign(new Error('APK updater is Android-only'), { code: 'UNIMPLEMENTED' });
      }
      return { state: apkUpdateState };
    },
    async checkApkUpdate() {
      if (!capabilities.hasAndroidApkUpdater) {
        throw Object.assign(new Error('APK updater is Android-only'), { code: 'UNIMPLEMENTED' });
      }
      apkUpdateState = { phase: 'UP_TO_DATE', checkedAtMs: Date.now() };
      systemBus.emit('apkUpdateStateChanged', { state: apkUpdateState });
    },
    async downloadAndInstallApk() {
      if (!capabilities.hasAndroidApkUpdater) {
        throw Object.assign(new Error('APK updater is Android-only'), { code: 'UNIMPLEMENTED' });
      }
      apkUpdateState = { phase: 'READY', tagName: 'v2.0.1' };
      systemBus.emit('apkUpdateStateChanged', { state: apkUpdateState });
    },
    async installReadyApk() {
      systemBus.emit('toastMessage', { message: 'Launched Android package installer' });
    },
    async cancelApkDownload() {
      apkUpdateState = { phase: 'IDLE' };
      systemBus.emit('apkUpdateStateChanged', { state: apkUpdateState });
    },
    async dismissSilentUpdateNotice() {},
    addListener(eventName, listenerFunc) {
      return systemBus.addListener(eventName, listenerFunc);
    },
  };

  // ============================================================================
  // Plugin 5: MiniFileOta (Passive-only)
  // ============================================================================
  const ota: MiniFileOtaPlugin = {
    async getStatus() {
      return { ...otaStatus };
    },
    async confirmBootHealthy() {},
    async applyPendingUpdate() {
      return { applied: false, pendingOnNextLaunch: false };
    },
    async resetToBundled() {},
  };

  return {
    isNative: false,
    vfs,
    gallery,
    transfer,
    system,
    ota,
  };
}
