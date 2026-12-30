import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';
import {
  ANDROID_INT32_MAX,
  DIRECTORY_SNAPSHOT_DEFAULT_LIMIT,
  DIRECTORY_SNAPSHOT_MAX_ACTIVE,
  DIRECTORY_SNAPSHOT_MAX_LIMIT,
  MINIFILE_ERROR_CODES,
  MINIFILE_NATIVE_BRIDGE_VERSION,
  MINIFILE_OTA_ALLOWED_BUNDLE_HOSTS,
  MINIFILE_OTA_APP_ID,
  MINIFILE_OTA_MANIFEST_URL,
  MINIFILE_OTA_PUBKEY_SPKI_BASE64,
  MINIFILE_SENSITIVE_EVENTS,
  MINIFILE_SENSITIVE_METHODS,
  MINIFILE_STREAM_TOKEN_SPEC,
  androidModeAAvailableHint,
  buildImageStreamUrl,
  buildMediaStreamUrl,
  buildPdfPageStreamUrl,
  buildProbe5gStreamUrl,
  buildTextStreamUrl,
  buildThumbStreamUrl,
  isOpaquePdfSessionId,
  isOpaqueStreamToken,
  type ActivityLogRowDto,
  type ApkUpdateStateDto,
  type BleLinkUiDto,
  type DirectorySortDto,
  type DynamicPaletteResponseDto,
  type DynamicPaletteTokensDto,
  type FavoriteDto,
  type GalleryAlbumDto,
  type GalleryItemDto,
  type GallerySnapshotHeaderDto,
  type GDriveSignInStateDto,
  type HotspotJoinStateDto,
  type HotspotStateDto,
  type ICloudSignInStateDto,
  type ImageEditProbeDto,
  type ImageEditRecipeDto,
  type IncomingConsentDto,
  type IncomingShareStateDto,
  type ListDirectoryOptionsDto,
  type ListDirectoryPageResultDto,
  type ListDirectoryResultDto,
  type ListZipEntriesResultDto,
  type MiniFileBridgeErrorDto,
  type MiniFileGalleryEvents,
  type MiniFileGalleryPlugin,
  type MiniFileOtaPlugin,
  type MiniFileSystemEvents,
  type MiniFileTransferEvents,
  type MiniFileVfsEvents,
  type MiniFileVfsPlugin,
  type OtaStatusDto,
  type PdfOpenResultDto,
  type PdfSearchResultDto,
  type PeerInfoDto,
  type PersistedNavStateDto,
  type PlatformCapabilitiesDto,
  type QrMatrixDto,
  type ReadTextFileResultDto,
  type ServerBookmarkDto,
  type ServerStateDto,
  type SnapshotIndexRangeDto,
  type SnapshotPathsResultDto,
  type StreamUrlResultDto,
  type TimelineSectionDto,
  type TransferSnapshotDto,
  type TrustedPhoneDto,
  type UnifiedSettingsDto,
  type VfsNodeDto,
  type VideoEditProbeDto,
  type VideoRemuxPlanDto,
  type VolumeDto,
  type WorkspaceExportFormatDto,
} from './index.js';

interface BridgeGoldenFixture {
  schemaVersion: number;
  dtos: {
    bridgeError: MiniFileBridgeErrorDto;
    workspaceExportFormat: WorkspaceExportFormatDto;
    vfsNode: VfsNodeDto;
    vfsNodeSymlink: VfsNodeDto;
    volume: VolumeDto;
    favorite: FavoriteDto;
    serverBookmarkFtp: ServerBookmarkDto;
    serverBookmarkGDrive: ServerBookmarkDto;
    serverBookmarkICloud: ServerBookmarkDto;
    trustedPhone: TrustedPhoneDto;
    gdriveSignInStates: GDriveSignInStateDto[];
    icloudSignInStates: ICloudSignInStateDto[];
    incomingShareState: IncomingShareStateDto;
    directorySort: DirectorySortDto;
    listDirectoryOptions: ListDirectoryOptionsDto;
    listDirectoryResult: ListDirectoryResultDto;
    listDirectoryPageResult: ListDirectoryPageResultDto;
    snapshotIndexRanges: SnapshotIndexRangeDto[];
    snapshotPathsResult: SnapshotPathsResultDto;
    readTextFileResult: ReadTextFileResultDto;
    readTextFileStreamResult: ReadTextFileResultDto;
    listZipEntriesResult: ListZipEntriesResultDto;
    pdfOpenResult: PdfOpenResultDto;
    pdfSearchResult: PdfSearchResultDto;
    streamUrlResult: StreamUrlResultDto;
    galleryItem: GalleryItemDto;
    timelineSection: TimelineSectionDto;
    galleryAlbum: GalleryAlbumDto;
    gallerySnapshotHeader: GallerySnapshotHeaderDto;
    imageEditRecipe: ImageEditRecipeDto;
    imageEditProbe: ImageEditProbeDto;
    videoEditProbe: VideoEditProbeDto;
    videoRemuxPlan: VideoRemuxPlanDto;
    peerInfo: PeerInfoDto;
    serverState: ServerStateDto;
    qrMatrix: QrMatrixDto;
    hotspotState: HotspotStateDto;
    incomingConsent: IncomingConsentDto;
    bleLinkUi: BleLinkUiDto;
    hotspotJoinState: HotspotJoinStateDto;
    activityLogRow: ActivityLogRowDto;
    transferSnapshot: TransferSnapshotDto;
    apkUpdateStates: ApkUpdateStateDto[];
    platformCapabilitiesAndroid: PlatformCapabilitiesDto;
    platformCapabilitiesIos: PlatformCapabilitiesDto;
    dynamicPaletteTokensDark: DynamicPaletteTokensDto;
    dynamicPaletteTokensLight: DynamicPaletteTokensDto;
    dynamicPaletteResponse: DynamicPaletteResponseDto;
    unifiedSettings: UnifiedSettingsDto;
    persistedNavState: PersistedNavStateDto;
    otaStatus: OtaStatusDto;
  };
  events: {
    vfs: MiniFileVfsEvents;
    gallery: MiniFileGalleryEvents;
    transfer: MiniFileTransferEvents;
    system: MiniFileSystemEvents;
  };
}

const FIXTURE_PATH = resolve(import.meta.dirname, '../test/fixtures/bridge-golden.json');
const fixture = JSON.parse(readFileSync(FIXTURE_PATH, 'utf8')) as BridgeGoldenFixture;

const EXPECTED_DYNAMIC_PALETTE_KEYS: ReadonlyArray<keyof DynamicPaletteTokensDto> = [
  'bg',
  'surface',
  'surfaceDim',
  'surfaceBright',
  'surfaceLowest',
  'surfaceLow',
  'surfaceContainer',
  'surfaceHigh',
  'surfaceHighest',
  'surfaceVariant',
  'onSurface',
  'onSurfaceVariant',
  'outline',
  'outlineVariant',
  'primary',
  'onPrimary',
  'primaryContainer',
  'onPrimaryContainer',
  'secondary',
  'onSecondary',
  'secondaryContainer',
  'onSecondaryContainer',
  'tertiary',
  'onTertiary',
  'tertiaryContainer',
  'onTertiaryContainer',
  'error',
  'onError',
  'errorContainer',
  'onErrorContainer',
];

const EXPECTED_VFS_EVENTS: ReadonlyArray<keyof MiniFileVfsEvents> = [
  'volumesChanged',
  'directoryInvalidated',
  'searchHits',
  'searchDone',
  'operationProgress',
  'operationCompleted',
  'conflictPrompt',
  'folderStatsProgress',
  'checksumProgress',
  'nomediaScanProgress',
  'gdriveSignInState',
  'icloudSignInState',
  'incomingShareUpdated',
  'incomingShareSaveProgress',
];

const EXPECTED_GALLERY_EVENTS: ReadonlyArray<keyof MiniFileGalleryEvents> = [
  'gallerySnapshotUpdated',
  'recentMediaUpdated',
  'geoRefreshDone',
  'mediaExportProgress',
  'photosImportProgress',
];

const EXPECTED_TRANSFER_EVENTS: ReadonlyArray<keyof MiniFileTransferEvents> = [
  'peersChanged',
  'serverStateChanged',
  'activityLogUpdated',
  'hotspotStateChanged',
  'pendingConsentChanged',
  'bleLinkUiChanged',
  'joinStateChanged',
  'bleAvailabilityChanged',
  'deepLinkTransferTab',
];

const EXPECTED_SYSTEM_EVENTS: ReadonlyArray<keyof MiniFileSystemEvents> = [
  'settingsChanged',
  'dynamicPaletteChanged',
  'storagePermissionChanged',
  'diagnosticStatsChanged',
  'apkUpdateStateChanged',
  'silentApkUpdateAvailable',
  'openTabIntent',
  'toastMessage',
];

describe('@minifile/platform frozen contracts & golden JSON wire fixtures', () => {
  it('validates schema version, error codes, and every event map key', () => {
    expect(fixture.schemaVersion).toBe(1);
    expect(MINIFILE_ERROR_CODES).toContain(fixture.dtos.bridgeError.code);
    expect(fixture.dtos.bridgeError.data).toEqual({ kind: 'gdrive', serverId: 'gdrive-01' });

    expect(Object.keys(fixture.events.vfs).sort()).toEqual([...EXPECTED_VFS_EVENTS].sort());
    expect(Object.keys(fixture.events.gallery).sort()).toEqual([...EXPECTED_GALLERY_EVENTS].sort());
    expect(Object.keys(fixture.events.transfer).sort()).toEqual(
      [...EXPECTED_TRANSFER_EVENTS].sort(),
    );
    expect(Object.keys(fixture.events.system).sort()).toEqual([...EXPECTED_SYSTEM_EVENTS].sort());

    // R2-4: single-hit `searchHit` is replaced by batched `searchHits`.
    expect('searchHit' in (fixture.events.vfs as unknown as Record<string, unknown>)).toBe(false);
    expect(fixture.events.vfs.searchHits.hits.length).toBeGreaterThan(0);
  });

  it('enforces R2-1 native video player fallback capability & plugin method contract', () => {
    expect(fixture.dtos.platformCapabilitiesAndroid.useNativeVideoPlayer).toBe(false);
    expect(fixture.dtos.platformCapabilitiesIos.useNativeVideoPlayer).toBe(false);
    expect(fixture.dtos.platformCapabilitiesIos.hasAndroidApkUpdater).toBe(false);
    expect(fixture.dtos.platformCapabilitiesAndroid.hasAndroidApkUpdater).toBe(true);

    // Compile-time check that MiniFileVfsPlugin exposes presentNativeVideoPlayer.
    type AssertMethod = MiniFileVfsPlugin['presentNativeVideoPlayer'];
    const signatureCheck: AssertMethod = async (_opts: { path: string }) => {};
    expect(typeof signatureCheck).toBe('function');
  });

  it('enforces R2-2 Android Mode A available() rule and Mode B ?start=&end= URL builder', () => {
    expect(ANDROID_INT32_MAX).toBe(2_147_483_647);
    expect(androidModeAAvailableHint(0)).toBe(0);
    expect(androidModeAAvailableHint(1024)).toBe(1024);
    expect(androidModeAAvailableHint(ANDROID_INT32_MAX)).toBe(ANDROID_INT32_MAX);
    expect(androidModeAAvailableHint(ANDROID_INT32_MAX + 1)).toBe(0);
    expect(androidModeAAvailableHint(5 * 1024 ** 3)).toBe(0);

    const token = fixture.dtos.streamUrlResult.token;
    expect(buildMediaStreamUrl(token)).toBe(`/_minifile_stream_/media/${token}`);
    expect(buildMediaStreamUrl(token, { start: 2_147_483_648, end: 2_147_549_183 })).toBe(
      `/_minifile_stream_/media/${token}?start=2147483648&end=2147549183`,
    );
    expect(buildProbe5gStreamUrl({ start: 4_294_967_296, end: 4_294_967_359 })).toBe(
      '/_minifile_stream_/probe_5g?start=4294967296&end=4294967359',
    );
    expect(() => buildMediaStreamUrl(token, { end: 100 })).toThrow();
    expect(() => buildMediaStreamUrl(token, { start: 200, end: 100 })).toThrow();
  });

  it('enforces R2-3 AES-256-GCM opaque stream tokens (zero plaintext paths or dotted HMAC tokens)', () => {
    expect(MINIFILE_STREAM_TOKEN_SPEC).toEqual({
      algorithm: 'AES-256-GCM',
      keyBits: 256,
      nonceBytes: 12,
      tagBytes: 16,
      encoding: 'base64url-nopad',
      aadField: 'k',
      minEncodedLength: 38,
    });

    const tokens = [
      fixture.dtos.vfsNode.thumbToken!,
      fixture.dtos.streamUrlResult.token,
      fixture.dtos.galleryItem.mediaId,
      fixture.dtos.galleryAlbum.coverMediaId!,
    ];
    for (const tok of tokens) {
      expect(isOpaqueStreamToken(tok)).toBe(true);
      expect(tok).not.toContain('.');
      expect(tok).not.toContain('/');
      expect(tok).not.toContain('file:');
    }

    // Reject legacy payload.hmac format, raw paths, traversal, and short tokens.
    expect(isOpaqueStreamToken('eyJrIjoibWVkaWEiLCJwIjoiL2ZvbzEifQ.abcdef1234567890')).toBe(
      false,
    );
    expect(isOpaqueStreamToken('file:///storage/emulated/0/DCIM/a.jpg')).toBe(false);
    expect(isOpaqueStreamToken('../../../etc/passwd')).toBe(false);
    expect(isOpaqueStreamToken('too_short_token')).toBe(false);

    expect(() => buildThumbStreamUrl('eyJrIjoidGh1bWIifQ.hmacsig')).toThrow();
    expect(() => buildImageStreamUrl('/storage/emulated/0/a.jpg')).toThrow();
    expect(() => buildTextStreamUrl('short')).toThrow();

    const validToken = fixture.dtos.vfsNode.thumbToken!;
    expect(buildThumbStreamUrl(validToken, { px: 1024, v: 12345 })).toBe(
      `/_minifile_stream_/thumb/${validToken}?px=512&v=12345`,
    );
    expect(buildImageStreamUrl(validToken, { maxPx: 100 })).toBe(
      `/_minifile_stream_/image/${validToken}?maxPx=512`,
    );
    expect(buildTextStreamUrl(validToken, { charset: 'UTF-8', maxBytes: 2097152 })).toBe(
      `/_minifile_stream_/text/${validToken}?charset=UTF-8&maxBytes=2097152`,
    );

    expect(isOpaquePdfSessionId(fixture.dtos.pdfOpenResult.sessionId)).toBe(true);
    expect(buildPdfPageStreamUrl(fixture.dtos.pdfOpenResult.sessionId, 0, { width: 1200 })).toBe(
      `/_minifile_stream_/pdf/${fixture.dtos.pdfOpenResult.sessionId}/page/0?width=1200`,
    );
  });

  it('enforces R2-4 directory & gallery windowing, snapshot LRU constants, and range path queries', () => {
    expect(DIRECTORY_SNAPSHOT_DEFAULT_LIMIT).toBe(500);
    expect(DIRECTORY_SNAPSHOT_MAX_LIMIT).toBe(2000);
    expect(DIRECTORY_SNAPSHOT_MAX_ACTIVE).toBe(4);

    const opts = fixture.dtos.listDirectoryOptions;
    expect(opts.sort).toEqual({ by: 'DATE', ascending: false, foldersFirst: true });
    expect(opts.filterQuery).toBe('IMG_');
    expect(opts.limit).toBe(500);
    expect(opts.offset).toBe(0);

    const res = fixture.dtos.listDirectoryResult;
    expect(res.snapshotId).toBeTruthy();
    expect(res.totalCount).toBe(1200);
    expect(res.offset).toBe(0);
    expect(Array.isArray(res.items)).toBe(true);
    expect(res.items.length).toBeGreaterThan(0);
    expect(res.hasMore).toBe(true);
    expect(res.dirNode?.isDirectory).toBe(true);
    expect(res.isMediaRootCandidate).toBe(true);
    expect(res.resolvedLens).toBe('GALLERY');

    const page = fixture.dtos.listDirectoryPageResult;
    expect(page.offset).toBe(500);
    expect(page.totalCount).toBe(1200);
    expect(page.items.length).toBeGreaterThan(0);

    expect(fixture.dtos.snapshotIndexRanges).toEqual([
      { start: 0, end: 500 },
      { start: 1000, end: 1200 },
    ]);
    expect(fixture.dtos.snapshotPathsResult.paths.length).toBe(2);

    // Compile-time checks for R2-4 methods on both MiniFileVfsPlugin and MiniFileGalleryPlugin.
    const releaseCheck: MiniFileVfsPlugin['releaseDirectorySnapshot'] = async () => {};
    const vfsRangeCheck: MiniFileVfsPlugin['getSnapshotPaths'] = async () => ({ paths: [] });
    const galleryRangeCheck: MiniFileGalleryPlugin['getGallerySnapshotPaths'] = async () => ({
      paths: [],
    });
    expect(typeof releaseCheck).toBe('function');
    expect(typeof vfsRangeCheck).toBe('function');
    expect(typeof galleryRangeCheck).toBe('function');
  });

  it('enforces P2 DynamicPaletteTokensDto completeness (all 30 Material 3 tokens)', () => {
    const hexColor = /^#[0-9A-Fa-f]{6}$/;
    for (const palette of [
      fixture.dtos.dynamicPaletteTokensDark,
      fixture.dtos.dynamicPaletteTokensLight,
    ]) {
      expect(Object.keys(palette).sort()).toEqual([...EXPECTED_DYNAMIC_PALETTE_KEYS].sort());
      for (const key of EXPECTED_DYNAMIC_PALETTE_KEYS) {
        expect(palette[key]).toMatch(hexColor);
      }
      expect(palette.outline).toMatch(hexColor);
      expect(palette.outlineVariant).toMatch(hexColor);
      expect(palette.errorContainer).toMatch(hexColor);
      expect(palette.onErrorContainer).toMatch(hexColor);
    }
  });

  it('covers every discriminated union variant for GDrive, iCloud, and Android APK update states', () => {
    expect(fixture.dtos.gdriveSignInStates.map((s) => s.phase)).toEqual([
      'IDLE',
      'WAITING_FOR_BROWSER',
      'VERIFYING',
      'SUCCESS',
      'ERROR',
    ]);
    expect(fixture.dtos.icloudSignInStates.map((s) => s.phase)).toEqual([
      'IDLE',
      'SIGNING_IN',
      'NEED_2FA',
      'SELECT_SMS_PHONE',
      'NEED_PCS_APPROVAL',
      'SUCCESS',
      'ERROR',
    ]);
    expect(fixture.dtos.apkUpdateStates.map((s) => s.phase)).toEqual([
      'IDLE',
      'CHECKING',
      'UP_TO_DATE',
      'AVAILABLE',
      'DOWNLOADING',
      'VERIFYING',
      'READY',
      'ERROR',
    ]);
  });

  it('enforces security invariants: zero raw secrets in DTOs, passive-only OTA, matching SPKI & CSP', () => {
    // No raw passwords / PINs / OAuth tokens in bookmark, hotspot, or settings DTOs.
    const forbiddenSecretKeys = [
      'password',
      'ftpPassword',
      'httpPin',
      'accessToken',
      'refreshToken',
      'clientSecret',
    ];
    for (const obj of [
      fixture.dtos.serverBookmarkFtp,
      fixture.dtos.serverBookmarkGDrive,
      fixture.dtos.serverBookmarkICloud,
      fixture.dtos.hotspotState,
      fixture.dtos.hotspotJoinState,
      fixture.dtos.unifiedSettings,
    ] as unknown as Array<Record<string, unknown>>) {
      for (const secretKey of forbiddenSecretKeys) {
        expect(secretKey in obj).toBe(false);
      }
    }

    // Bridge redaction lists include sensitive pull-only methods and events.
    expect(MINIFILE_SENSITIVE_METHODS).toContain('revealLocalFtpPassword');
    expect(MINIFILE_SENSITIVE_METHODS).toContain('revealHotspotPassword');
    expect(MINIFILE_SENSITIVE_EVENTS).toContain('hotspotStateChanged');
    expect(MINIFILE_SENSITIVE_EVENTS).toContain('icloudSignInState');

    // Passive-only OTA contract: verify expected 4 methods only.
    const otaStub: MiniFileOtaPlugin = {
      getStatus: async () => fixture.dtos.otaStatus,
      confirmBootHealthy: async () => {},
      applyPendingUpdate: async () => ({ applied: false, pendingOnNextLaunch: false }),
      resetToBundled: async () => {},
    };
    expect(Object.keys(otaStub).sort()).toEqual([
      'applyPendingUpdate',
      'confirmBootHealthy',
      'getStatus',
      'resetToBundled',
    ]);

    // Verify ota-pubkey.ts stays in lockstep with packages/host-android/ota-config.json.
    const otaConfigPath = resolve(import.meta.dirname, '../../host-android/ota-config.json');
    const otaConfig = JSON.parse(readFileSync(otaConfigPath, 'utf8')) as {
      schema: number;
      appId: string;
      nativeBridgeVersion: number;
      manifestUrl: string;
      allowedBundleHosts: string[];
      publicKeySpkiBase64: string;
    };
    expect(otaConfig.schema).toBe(1);
    expect(otaConfig.appId).toBe(MINIFILE_OTA_APP_ID);
    expect(otaConfig.nativeBridgeVersion).toBe(MINIFILE_NATIVE_BRIDGE_VERSION);
    expect(otaConfig.manifestUrl).toBe(MINIFILE_OTA_MANIFEST_URL);
    expect(otaConfig.allowedBundleHosts).toEqual([...MINIFILE_OTA_ALLOWED_BUNDLE_HOSTS]);
    expect(otaConfig.publicKeySpkiBase64).toBe(MINIFILE_OTA_PUBKEY_SPKI_BASE64);

    // Verify strict CSP in packages/host-android/web/index.html (style-src 'self', zero unsafe-inline).
    const hostIndexHtml = readFileSync(
      resolve(import.meta.dirname, '../../host-android/web/index.html'),
      'utf8',
    );
    expect(hostIndexHtml).toContain("style-src 'self'");
    expect(hostIndexHtml).toContain("script-src 'self'");
    expect(hostIndexHtml).not.toContain('unsafe-inline');
    expect(hostIndexHtml).not.toContain('unsafe-eval');
  });
});
