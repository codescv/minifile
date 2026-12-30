/**
 * Frozen Phase 0 Capacitor 8 Bridge Contracts for MiniFile (`Files`) v2.0.0.
 *
 * All three Phase 1 workers (`coder-web`, `coder-android`, `coder-ios`) build strictly
 * against these interfaces and verify JSON wire compatibility against
 * `packages/platform/test/fixtures/bridge-golden.json`.
 *
 * Incorporates all PLAN.md Rev 2 specifications plus CRITIQUE_R2.md residuals R2-1..R2-4 & P2:
 * - R2-1: `MiniFileVfsPlugin.presentNativeVideoPlayer` + `PlatformCapabilitiesDto.useNativeVideoPlayer`
 * - R2-2: Android Mode A (`available() == total` <= Int.MAX_VALUE else `0`, O(1) `skip()`,
 *         capped at `rangeEnd + 1`) vs Mode B (`?start=&end=`) documented in `stream-urls.ts`
 * - R2-3: AES-256-GCM sealed opaque stream tokens (per-launch 256-bit key, 12-byte nonce, AAD = `k`)
 * - R2-4: Complete directory & gallery windowing (`sort`, `filterQuery`, `limit` default 500 / max 2000,
 *         `offset`, `releaseDirectorySnapshot`, LRU-of-4 snapshots, `getSnapshotPaths`,
 *         `getGallerySnapshotPaths`, and batched `searchHits` event)
 * - P2:   `outline`, `outlineVariant`, `errorContainer`, `onErrorContainer` on `DynamicPaletteTokensDto`
 */

import type { PlatformCapabilitiesDto } from './capabilities.js';

// ============================================================================
// §2.1 Error Codes & Rejection Transport Contract
// ============================================================================

export const MINIFILE_ERROR_CODES = [
  'INVALID_ARGUMENT',
  'NOT_FOUND',
  'ALREADY_EXISTS',
  'PERMISSION_DENIED',
  'READ_ONLY',
  'PATH_TRAVERSAL',
  'UNAVAILABLE',
  'CANCELLED',
  'CONFLICT',
  'NO_SPACE',
  'AUTH_REQUIRED',
  'ICLOUD_PCS_REQUIRED',
  'ICLOUD_2FA_REQUIRED',
  'ICLOUD_EMPTY_FILE',
  'ZIP_ENCRYPTED',
  'ZIP_BOMB_GUARD',
  'PDF_PROTECTED',
  'UNSUPPORTED_FORMAT',
  'PORT_IN_USE',
  'NETWORK_ERROR',
  'INTERNAL_ERROR',
  'UNIMPLEMENTED',
] as const;

export type MiniFileErrorCode = (typeof MINIFILE_ERROR_CODES)[number];

/**
 * Canonical rejection payload emitted by Android `call.reject(msg, code, null, data)`
 * and iOS `call.reject(msg, code: code, data: data)`.
 */
export interface MiniFileBridgeErrorDto {
  message: string;
  code: MiniFileErrorCode;
  data?: Record<string, unknown>;
}

// ============================================================================
// §2.2 Canonical Cross-Platform VFS Path Encoding & Shared Constants
// ============================================================================

/**
 * Canonical cross-platform VFS path string:
 * - Local Primary:        `file://<absoluteOrVirtualPath>`
 * - Android SAF / OTG:    `saf:<treeUri>#<documentId>`
 * - iOS External Mount:   `ext:<mountId><virtualPath>`
 * - FTP Bookmark:         `ftp://<serverId><remotePath>`
 * - Google Drive:         `gdrive://<serverId><remotePath>`
 * - iCloud:               `icloud://<serverId><remotePath>`
 * - iOS PhotoKit Item:    `ph:<localIdentifier>`
 */
export type VfsPathString = string;

export type BomKind = 'NONE' | 'UTF8' | 'UTF16_LE' | 'UTF16_BE';
export type LineEndingKind = 'LF' | 'CRLF';
export type ConflictPolicy = 'RENAME' | 'OVERWRITE' | 'SKIP';
export type ConflictResolution = 'SKIP' | 'OVERWRITE' | 'KEEP_BOTH';
export type OperationKind =
  | 'COPY'
  | 'MOVE'
  | 'DELETE'
  | 'COMPRESS'
  | 'EXTRACT'
  | 'COMPUTE_SIZE'
  | 'SEND'
  | 'RECEIVE'
  | 'EDIT'
  | 'EXPORT';

export type DirectorySortBy = 'NAME' | 'SIZE' | 'DATE' | 'TYPE';

export interface DirectorySortDto {
  by: DirectorySortBy;
  ascending: boolean;
  foldersFirst: boolean;
}

/**
 * Half-open 0-based index range `[start, end)` (`0 <= start <= end <= totalCount`)
 * used by `getSnapshotPaths` and `getGallerySnapshotPaths` to resolve Select All,
 * Invert Selection, Shift-range, and drag-select across unloaded pages.
 */
export interface SnapshotIndexRangeDto {
  start: number;
  end: number;
}

export interface SnapshotPathsResultDto {
  paths: VfsPathString[];
}

/** R2-4 directory snapshot windowing constants (enforced natively on Android & iOS). */
export const DIRECTORY_SNAPSHOT_DEFAULT_LIMIT = 500;
export const DIRECTORY_SNAPSHOT_MAX_LIMIT = 2000;
/** Per-session LRU capacity for active directory snapshots (`releaseDirectorySnapshot` frees early). */
export const DIRECTORY_SNAPSHOT_MAX_ACTIVE = 4;

/** Gallery snapshot windowing constants (enforced natively on Android & iOS). */
export const GALLERY_SNAPSHOT_DEFAULT_LIMIT = 120;
export const GALLERY_SNAPSHOT_MAX_LIMIT = 500;
/** Per-session LRU capacity for active gallery snapshots (`closeGalleryScope` frees early). */
export const GALLERY_SNAPSHOT_MAX_ACTIVE = 4;

/**
 * §5.2 Bridge redaction lists: native bridge loggers MUST NEVER log arguments/results
 * of these methods or payloads of these events.
 */
export const MINIFILE_SENSITIVE_METHODS = [
  'saveFtpServer',
  'testFtpConnection',
  'gdriveStartBrowserSignIn',
  'gdriveSubmitPastedToken',
  'icloudStartSignIn',
  'icloudSubmit2FA',
  'updateSettings',
  'saveIosHotspotCredentials',
  'startHotspotDirect',
  'getTransferSnapshot',
  'handleQrPayload',
  'scanQrCode',
  'addPeerByAddress',
  'readTextFile',
  'saveTextFile',
  'saveTextFileAs',
  'sendAndroidFeedbackEmail',
  'revealLocalFtpPassword',
  'revealHotspotPassword',
] as const;

export const MINIFILE_SENSITIVE_EVENTS = [
  'hotspotStateChanged',
  'joinStateChanged',
  'bleLinkUiChanged',
  'gdriveSignInState',
  'icloudSignInState',
] as const;

export interface PluginListenerHandle {
  remove: () => Promise<void>;
}

// ============================================================================
// §2.4 Plugin 1: MiniFileVfs
// ============================================================================

export type WorkspaceExportFormatId =
  | 'pdf'
  | 'markdown'
  | 'docx'
  | 'xlsx'
  | 'csv'
  | 'pptx'
  | 'txt'
  | 'png';

export interface WorkspaceExportFormatDto {
  id: WorkspaceExportFormatId;
  label: string;
  mimeType: string;
  fileExtension: string;
}

export interface VfsNodeDto {
  path: VfsPathString;
  name: string;
  isDirectory: boolean;
  /** File byte size, or `-1` if unknown / directory. */
  size: number;
  /** Epoch milliseconds, or `0` if unknown. */
  lastModifiedMs: number;
  mimeType: string;
  isHidden: boolean;
  canRead: boolean;
  canWrite: boolean;
  isSymlink: boolean;
  symlinkTarget?: string;
  /** Direct child count if known, otherwise `-1`. */
  childCount: number;
  hasNomedia: boolean;
  posixPermissions?: string;
  /** R2-3 AES-256-GCM sealed opaque stream token (AAD = `"thumb"`) for `/_minifile_stream_/thumb/<token>`. */
  thumbToken?: string;
  /** Present for Google Workspace Docs/Sheets/Slides/Drawings remote nodes. */
  exportFormats?: WorkspaceExportFormatDto[];
}

export type VolumeKind =
  | 'PRIMARY'
  | 'SD_CARD'
  | 'USB_OTG'
  | 'APP_DATA'
  | 'APP_OBB'
  | 'MOUNTED_TREE'
  | 'IOS_LOCAL'
  | 'IOS_EXTERNAL';

export interface VolumeDto {
  id: string;
  name: string;
  kind: VolumeKind;
  rootPath: VfsPathString | null;
  totalBytes: number;
  freeBytes: number;
  /** Optional iOS local Documents breakdown. */
  localUsedBytes?: number;
  /** Optional iOS Received breakdown. */
  receivedBytes?: number;
  isMounted: boolean;
  needsGrant: boolean;
  subtitle?: string;
}

export interface FavoriteDto {
  id: string;
  name: string;
  path: VfsPathString;
  isDirectory: boolean;
  createdAtMs: number;
  lastUsedAtMs: number;
  order: number;
  color?: number;
}

export type ServerBookmarkKind = 'ftp' | 'gdrive' | 'icloud';
export type GDriveAuthMode = 'SYSTEM_ACCOUNT' | 'BROWSER_PKCE' | 'PASTED_TOKEN';
export type ICloudRegion = 'AUTO' | 'GLOBAL' | 'CHINA';

export interface ServerBookmarkDto {
  id: string;
  kind: ServerBookmarkKind;
  name: string;
  displayUrl: string;
  rootPath: VfsPathString;
  createdAtMs: number;
  // FTP (password NEVER returned)
  host?: string;
  port?: number;
  anonymous?: boolean;
  username?: string;
  hasPassword?: boolean;
  /** Preserves iOS `FtpServerConfig.useUTF8` (default `true`). */
  useUTF8?: boolean;
  initialPath?: string;
  // Google Drive (OAuth tokens & clientSecret NEVER returned)
  email?: string;
  authMode?: GDriveAuthMode;
  accountName?: string;
  clientId?: string;
  hasClientSecret?: boolean;
  // iCloud (session secrets & password NEVER returned)
  appleId?: string;
  region?: ICloudRegion;
  isChinaMainland?: boolean;
}

export interface TrustedPhoneDto {
  id: number;
  numberWithDialCode: string;
  pushMode?: string;
}

export type GDriveSignInStateDto =
  | { phase: 'IDLE' }
  | { phase: 'WAITING_FOR_BROWSER'; authUrl: string }
  | { phase: 'VERIFYING' }
  | { phase: 'SUCCESS'; server: ServerBookmarkDto; isReauth: boolean }
  | { phase: 'ERROR'; code: MiniFileErrorCode; message: string };

export type ICloudSignInStateDto =
  | { phase: 'IDLE' }
  | { phase: 'SIGNING_IN' }
  | {
      phase: 'NEED_2FA';
      mode: 'PUSH' | 'SMS';
      smsTarget?: string;
      chinaSwitched: boolean;
      trustedPhones: TrustedPhoneDto[];
      error?: string;
    }
  | { phase: 'SELECT_SMS_PHONE'; trustedPhones: TrustedPhoneDto[] }
  | { phase: 'NEED_PCS_APPROVAL'; serverId: string; service: 'drive' | 'photos'; message?: string }
  | { phase: 'SUCCESS'; server: ServerBookmarkDto; isReauth: boolean }
  | { phase: 'ERROR'; code: MiniFileErrorCode; message: string };

export type QuickDestinationKind =
  | 'RECEIVED'
  | 'DOWNLOADS'
  | 'CURRENT'
  | 'VOLUME'
  | 'FTP'
  | 'GDRIVE'
  | 'ICLOUD'
  | 'FAVORITE';

export interface IncomingShareItemDto {
  id: string;
  name: string;
  editedName: string;
  size: number;
  isDirectory: boolean;
  mimeType: string;
  isTextSnippet?: boolean;
}

export interface IncomingShareQuickDestinationDto {
  id: string;
  label: string;
  path: VfsPathString;
  kind: QuickDestinationKind;
}

export interface IncomingShareStateDto {
  sessionId: string;
  items: IncomingShareItemDto[];
  skippedUnsafeCount: number;
  defaultDestinationPath: VfsPathString;
  defaultDestinationLabel: string;
  quickDestinations: IncomingShareQuickDestinationDto[];
}

export interface ListDirectoryOptionsDto {
  path: VfsPathString;
  includeHidden: boolean;
  /** R2-4: Native sort specification (defaults to persisted user sort setting when omitted). */
  sort?: DirectorySortDto;
  /** R2-4: Optional inline case-insensitive filter query applied before windowing. */
  filterQuery?: string;
  /** R2-4: Page size (`default 500`, clamped to `max 2000`). */
  limit?: number;
  /** R2-4: Zero-based row offset (`default 0`). */
  offset?: number;
  requestId?: string;
}

export interface ListDirectoryResultDto {
  requestId?: string;
  /** Opaque directory snapshot handle (native LRU of 4 active snapshots per session). */
  snapshotId: string;
  dirNode: VfsNodeDto | null;
  items: VfsNodeDto[];
  offset: number;
  totalCount: number;
  hasMore: boolean;
  isReadOnly: boolean;
  softNotice?: string;
  isMediaRootCandidate: boolean;
  resolvedLens: 'FILES' | 'GALLERY';
}

export interface ListDirectoryPageResultDto {
  items: VfsNodeDto[];
  offset: number;
  totalCount: number;
  hasMore: boolean;
}

export interface ReadTextFileResultDto {
  text?: string;
  /**
   * Set when `sizeBytes > maxInlineBytes` (default 2 MiB): same-origin
   * `/_minifile_stream_/text/<opaqueToken>` URL (R2-3 AES-256-GCM sealed token).
   */
  streamUrl?: string;
  charset: string;
  bom: BomKind;
  eol: LineEndingKind;
  sizeBytes: number;
  canWrite: boolean;
  /** True when file exceeds the 20 MiB edit ceiling and opens read-only. */
  hardViewerOnly: boolean;
  truncated: boolean;
}

export type ZipCompressionLevel = 'STORE' | 'FAST' | 'NORMAL' | 'BEST';

export interface ZipEntryDto {
  name: string;
  isDirectory: boolean;
  size: number;
  compressedSize: number;
  lastModifiedMs: number;
  isSafe: boolean;
}

export interface ListZipEntriesResultDto {
  entries: ZipEntryDto[];
  unsafeCount: number;
  exceedsBombThreshold: boolean;
}

export interface PdfPageMetricDto {
  index: number;
  widthPt: number;
  heightPt: number;
}

export interface PdfOpenResultDto {
  /** 128-bit+ opaque session ID for `/_minifile_stream_/pdf/<sessionId>/page/<index>`. */
  sessionId: string;
  pageCount: number;
  pages: PdfPageMetricDto[];
  lastReadPage?: number;
}

export interface PdfMatchRectDto {
  x: number;
  y: number;
  w: number;
  h: number;
}

export interface PdfSearchMatchDto {
  pageIndex: number;
  snippet: string;
  rects: PdfMatchRectDto[];
}

export interface PdfSearchResultDto {
  matches: PdfSearchMatchDto[];
}

export interface StreamUrlResultDto {
  /** R2-3 AES-256-GCM sealed opaque stream token (`base64url(nonce || ciphertext || tag)`). */
  token: string;
  /** Same-origin `/_minifile_stream_/<kind>/<token>` URL. */
  url: string;
  mimeType: string;
  sizeBytes: number;
}

export interface MiniFileVfsPlugin {
  // Volumes & Mounts
  listVolumes(): Promise<{ volumes: VolumeDto[]; primaryBasePath: VfsPathString }>;
  mountFolder(opts: {
    volumeId?: string;
    initialDocId?: string;
    label?: string;
  }): Promise<{ mounted: VolumeDto | null }>;
  unmountFolder(opts: { id: string }): Promise<void>;
  importFilesToDir(opts: {
    destDir: VfsPathString;
  }): Promise<{ operationId?: string; importedCount: number }>;

  // Browsing & Windowed Listing / Search (R2-4)
  stat(opts: { path: VfsPathString }): Promise<{ node: VfsNodeDto | null }>;
  listDirectory(opts: ListDirectoryOptionsDto): Promise<ListDirectoryResultDto>;
  listDirectoryPage(opts: {
    snapshotId: string;
    offset: number;
    limit: number;
  }): Promise<ListDirectoryPageResultDto>;
  /** Releases a directory snapshot ahead of the native LRU-of-4 eviction limit. */
  releaseDirectorySnapshot(opts: { snapshotId: string }): Promise<void>;
  /**
   * Resolves canonical paths for half-open `[start, end)` row ranges in an active directory
   * snapshot (supports Select All, Invert Selection, and Shift-range across unloaded pages).
   */
  getSnapshotPaths(opts: {
    snapshotId: string;
    ranges: SnapshotIndexRangeDto[];
  }): Promise<SnapshotPathsResultDto>;
  getParent(opts: { path: VfsPathString }): Promise<{ parentPath: VfsPathString | null }>;
  searchRecursive(opts: {
    dir: VfsPathString;
    query: string;
    includeHidden: boolean;
    maxDepth?: number;
    requestId: string;
  }): Promise<void>;
  cancelRequest(opts: { requestId: string }): Promise<void>;

  // Core File Operations
  createFolder(opts: { dir: VfsPathString; name: string }): Promise<{ path: VfsPathString }>;
  createFile(opts: { dir: VfsPathString; name: string }): Promise<{ path: VfsPathString }>;
  rename(opts: { path: VfsPathString; newName: string }): Promise<{ path: VfsPathString }>;
  transfer(opts: {
    items: VfsPathString[];
    destDir: VfsPathString;
    mode: 'COPY' | 'MOVE';
  }): Promise<{ operationId: string }>;
  /** Google Workspace "Export As..." (Docs/Sheets/Slides/Drawings). */
  exportRemoteDocument(opts: {
    path: VfsPathString;
    formatId: WorkspaceExportFormatId;
    destDir: VfsPathString;
  }): Promise<{ operationId: string }>;
  deleteItems(opts: { items: VfsPathString[] }): Promise<{ operationId: string }>;
  resolveConflict(opts: {
    conflictId: string;
    resolution: ConflictResolution;
    applyToAll: boolean;
  }): Promise<void>;
  cancelOperation(opts: { operationId: string }): Promise<void>;
  retryOperation(opts: { operationId: string }): Promise<void>;
  getActiveOperations(): Promise<{ operations: OperationProgressEvent[] }>;

  // Properties, Checksums, .nomedia (all cancellable via requestId)
  computeFolderStats(opts: { path: VfsPathString; requestId: string }): Promise<void>;
  computeChecksum(opts: {
    path: VfsPathString;
    algorithm: 'MD5' | 'SHA-256';
    requestId: string;
  }): Promise<{ hash: string }>;
  toggleNomedia(opts: { dir: VfsPathString; hidden: boolean }): Promise<{ hasNomedia: boolean }>;
  scanNomedia(opts: {
    rootPath?: VfsPathString;
    requestId: string;
  }): Promise<{ folders: VfsPathString[] }>;

  // Text Editor Codec (<= 2 MiB inline; > 2 MiB..20 MiB streams over /_minifile_stream_/text/<token>)
  readTextFile(opts: {
    path: VfsPathString;
    overrideCharset?: string;
    maxInlineBytes?: number;
  }): Promise<ReadTextFileResultDto>;
  saveTextFile(opts: {
    path: VfsPathString;
    text: string;
    charset: string;
    eol: LineEndingKind;
    bom: BomKind;
  }): Promise<{ sizeBytes: number }>;
  saveTextFileAs(opts: {
    destDir: VfsPathString;
    fileName: string;
    text: string;
    charset: string;
    eol: LineEndingKind;
    bom: BomKind;
  }): Promise<{ path: VfsPathString; sizeBytes: number }>;

  // ZIP Archive
  listZipEntries(opts: { path: VfsPathString }): Promise<ListZipEntriesResultDto>;
  compressToZip(opts: {
    items: VfsPathString[];
    destDir: VfsPathString;
    archiveName: string;
    level: ZipCompressionLevel;
  }): Promise<{ operationId: string }>;
  extractZip(opts: {
    zipPath: VfsPathString;
    destDir: VfsPathString;
    subfolderName?: string;
    selectedEntries?: string[];
    overwrite: boolean;
    overrideBombGuard?: boolean;
  }): Promise<{ operationId: string }>;

  // PDF Native Render Sessions
  pdfOpen(opts: { path: VfsPathString }): Promise<PdfOpenResultDto>;
  pdfSaveLastPage(opts: { path: VfsPathString; page: number }): Promise<void>;
  pdfSearch(opts: { sessionId: string; query: string }): Promise<PdfSearchResultDto>;
  pdfClose(opts: { sessionId: string }): Promise<void>;
  /** iOS native PDFKit / QLPreviewController handoff for text selection & interactive links. */
  presentNativePdfViewer(opts: { path: VfsPathString }): Promise<void>;

  // Streaming & Native Open / Share / Video Fallback
  createStreamUrl(opts: {
    path: VfsPathString;
    kind: 'image' | 'media' | 'thumb' | 'text';
  }): Promise<StreamUrlResultDto>;
  /**
   * R2-1 pure-View native video player fallback (`MediaPlayer` + `SurfaceView` on Android,
   * `AVPlayerViewController` on iOS). Invoked when `capabilities.useNativeVideoPlayer === true`
   * or as a fallback on `<video>` playback error.
   */
  presentNativeVideoPlayer(opts: { path: VfsPathString }): Promise<void>;
  openExternally(opts: { path: VfsPathString; chooser?: boolean }): Promise<void>;
  shareItems(opts: { paths: VfsPathString[] }): Promise<void>;
  /** Android-only APK installer (`UNIMPLEMENTED` on iOS). */
  installApk(opts: { path: VfsPathString }): Promise<void>;

  // Favorites
  listFavorites(): Promise<{ favorites: FavoriteDto[] }>;
  addFavorite(opts: {
    name: string;
    path: VfsPathString;
    isDirectory: boolean;
  }): Promise<{ favorite: FavoriteDto }>;
  removeFavorite(opts: { id: string }): Promise<void>;
  renameFavorite(opts: { id: string; name: string }): Promise<void>;
  reorderFavorites(opts: { ids: string[] }): Promise<void>;
  touchFavorite(opts: { id: string }): Promise<void>;
  restoreDefaultFavorites(): Promise<{ favorites: FavoriteDto[] }>;
  exportFavoritesJson(): Promise<{ json: string }>;
  importFavoritesJson(opts: { json: string; merge: boolean }): Promise<{ favorites: FavoriteDto[] }>;

  // Remote Servers (FTP, Google Drive, iCloud)
  listServers(): Promise<{
    servers: ServerBookmarkDto[];
    hasGoogleAccountAuth: boolean;
    defaultGDriveClientId: string;
    hasDefaultGDriveClientSecret: boolean;
  }>;
  testFtpConnection(opts: {
    host: string;
    port: number;
    anonymous: boolean;
    username: string;
    password?: string;
    initialPath: string;
    useUTF8?: boolean;
    existingId?: string;
  }): Promise<{ ok: boolean; welcomeBanner?: string; error?: string }>;
  saveFtpServer(opts: {
    id?: string;
    name: string;
    host: string;
    port: number;
    anonymous: boolean;
    username: string;
    password?: string;
    initialPath: string;
    useUTF8?: boolean;
  }): Promise<{ server: ServerBookmarkDto }>;
  removeServer(opts: { kind: ServerBookmarkKind; id: string }): Promise<void>;
  updateGDriveMetadata(opts: { id: string; name: string; initialPath: string }): Promise<void>;
  getGDriveSignInState(): Promise<{ state: GDriveSignInStateDto }>;
  gdriveSignInSystemAccount(opts: {
    displayName: string;
    initialPath: string;
    existingId?: string;
  }): Promise<{ server: ServerBookmarkDto }>;
  gdriveStartBrowserSignIn(opts: {
    clientId?: string;
    clientSecret?: string;
    displayName: string;
    initialPath: string;
    existingId?: string;
  }): Promise<{ server: ServerBookmarkDto }>;
  gdriveSubmitPastedToken(opts: {
    rawText: string;
    clientId?: string;
    clientSecret?: string;
    displayName: string;
    initialPath: string;
    existingId?: string;
  }): Promise<{ server: ServerBookmarkDto }>;
  gdriveCancelSignIn(): Promise<void>;
  updateICloudMetadata(opts: { id: string; name: string }): Promise<void>;
  getICloudSignInState(): Promise<{ state: ICloudSignInStateDto }>;
  icloudStartSignIn(opts: {
    appleId: string;
    password: string;
    displayName: string;
    region: ICloudRegion;
    existingId?: string;
  }): Promise<{ state: ICloudSignInStateDto }>;
  icloudSubmit2FA(opts: { code: string }): Promise<{ state: ICloudSignInStateDto }>;
  icloudResendPush(): Promise<void>;
  icloudSwitchToSms(): Promise<{ state: ICloudSignInStateDto }>;
  icloudSelectSmsPhone(opts: { phoneId: number }): Promise<{ state: ICloudSignInStateDto }>;
  icloudApprovePcs(opts: {
    serverId: string;
    service: 'drive' | 'photos';
  }): Promise<{ state: ICloudSignInStateDto }>;
  icloudCancelSignIn(): Promise<void>;

  // Incoming External Shares ("Save to Files")
  getPendingIncomingShare(): Promise<{ share: IncomingShareStateDto | null }>;
  updateIncomingShareFileName(opts: {
    sessionId: string;
    itemId: string;
    name: string;
  }): Promise<void>;
  removeIncomingShareItem(opts: { sessionId: string; itemId: string }): Promise<void>;
  executeIncomingShareSave(opts: {
    sessionId: string;
    destDir: VfsPathString;
    conflictPolicy: ConflictPolicy;
  }): Promise<{
    savedCount: number;
    skippedCount: number;
    failedCount: number;
    destPath: VfsPathString;
    message: string;
  }>;
  cancelIncomingShare(opts: { sessionId: string }): Promise<void>;

  addListener<K extends keyof MiniFileVfsEvents>(
    eventName: K,
    listenerFunc: (event: MiniFileVfsEvents[K]) => void,
  ): Promise<PluginListenerHandle>;
}

// ============================================================================
// §2.5 Plugin 2: MiniFileGallery
// ============================================================================

export type PhotoAuthStatus =
  | 'notDetermined'
  | 'authorized'
  | 'limited'
  | 'denied'
  | 'restricted';

export type GalleryFilterKind = 'ALL' | 'PHOTOS' | 'VIDEOS';
export type GalleryGroupBy = 'DAY' | 'MONTH' | 'YEAR' | 'PLACE' | 'FOLDER' | 'ALBUM';
export type GalleryGridDensity = 'LARGE' | 'MEDIUM' | 'SMALL';
export type GalleryVideoSort = 'RECENT' | 'LARGEST' | 'LONGEST';
export type GalleryExportFormat = 'ORIGINAL' | 'MOST_COMPATIBLE';

export type GalleryScopeDto =
  | { kind: 'LIBRARY' }
  | { kind: 'FOLDER'; dir: VfsPathString; includeSubtree?: boolean }
  | { kind: 'ALBUM'; albumId: string }
  | { kind: 'PLACE'; clusterId: string };

export interface GalleryItemFlagsDto {
  livePhoto: boolean;
  hdr: boolean;
  slowMo: boolean;
  edited: boolean;
  favorite: boolean;
  hiddenByNomedia: boolean;
}

export interface GalleryItemDto {
  /** R2-3 AES-256-GCM sealed opaque stream token (AAD = `"thumb"`) for `/_minifile_stream_/thumb/<mediaId>`. */
  mediaId: string;
  /** Canonical VFS path (or `ph:<localIdentifier>` on iOS PhotoKit). */
  path: VfsPathString;
  name: string;
  kind: 'IMAGE' | 'VIDEO';
  mime: string;
  sizeBytes: number;
  bestDateMs: number;
  modifiedMs: number;
  width: number;
  height: number;
  orientation: number;
  durationMs: number;
  bucketDir?: string;
  geo?: { lat: number; lon: number };
  flags: GalleryItemFlagsDto;
  canWrite: boolean;
}

export interface TimelineSectionDto {
  id: string;
  title: string;
  subtitle?: string;
  placeClusterId?: string;
  /** Inclusive 0-based start index into the snapshot's flat item array. */
  startIndex: number;
  /** Number of items in this section (enables virtualized grids without shipping 50k items at once). */
  count: number;
  dateMs?: number;
}

export interface GalleryAlbumDto {
  id: string;
  title: string;
  count: number;
  /** R2-3 AES-256-GCM sealed opaque stream token (AAD = `"thumb"`). */
  coverMediaId?: string;
  isSmartAlbum: boolean;
}

export interface GallerySnapshotHeaderDto {
  requestId?: string;
  /** Opaque gallery snapshot handle (native LRU of 4 active gallery snapshots per session). */
  snapshotId: string;
  stage: 'HEAD' | 'FULL';
  totalCount: number;
  photoCount: number;
  videoCount: number;
  sections: TimelineSectionDto[];
  albums?: GalleryAlbumDto[];
  directSubfolders: Array<{ name: string; path: VfsPathString }>;
  nonMediaDirectCount: number;
  hiddenByNomedia: boolean;
  truncatedByBudget: boolean;
  isRefreshingGeo: boolean;
  /** Initial window (`offset 0`, `limit <= 120`). */
  initialItems: GalleryItemDto[];
}

export interface ImageCropRectDto {
  x: number;
  y: number;
  w: number;
  h: number;
}

export interface ImageEditRecipeDto {
  rotateDegrees: number;
  flipHorizontal: boolean;
  crop?: ImageCropRectDto;
}

export interface ImageEditProbeDto {
  width: number;
  height: number;
  mime: string;
  isHeic: boolean;
  isLivePhoto: boolean;
  canReplaceOriginal: boolean;
  existingRecipe?: ImageEditRecipeDto;
  previewUrl: string;
}

export interface VideoEditProbeDto {
  durationMs: number;
  width: number;
  height: number;
  rotationDegrees: number;
  hasAudio: boolean;
  canLosslessEdit: boolean;
  canReplaceOriginal: boolean;
  unsupportedReason?: string;
  mediaUrl: string;
  keyframesMs?: number[];
}

export interface VideoRemuxPlanDto {
  valid: boolean;
  actualStartMs: number;
  actualEndMs: number;
  keyframesAligned: boolean;
  error?: string;
}

export interface MiniFileGalleryPlugin {
  getPhotoAuthStatus(): Promise<{ status: PhotoAuthStatus; totalCount: number }>;
  requestPhotoAccess(): Promise<{ status: Exclude<PhotoAuthStatus, 'notDetermined'> }>;
  presentLimitedLibraryPicker(): Promise<void>;
  pickPhotosZeroPermission(opts: {
    destDir?: VfsPathString;
    peerId?: string;
  }): Promise<{ pickedPaths: VfsPathString[]; scratchDir?: VfsPathString }>;

  getRecentMedia(opts: { limit?: number }): Promise<{ items: GalleryItemDto[] }>;
  openGalleryScope(opts: {
    requestId: string;
    scope: GalleryScopeDto;
    filter: GalleryFilterKind;
    groupBy: GalleryGroupBy;
    videoSort: GalleryVideoSort;
    includeHidden: boolean;
    /** Default 120, max 500. */
    initialLimit?: number;
  }): Promise<GallerySnapshotHeaderDto>;
  getGalleryItems(opts: {
    snapshotId: string;
    offset: number;
    limit: number;
  }): Promise<{ items: GalleryItemDto[]; totalCount: number }>;
  /**
   * R2-4: Resolves canonical paths for half-open `[start, end)` index ranges in an active
   * gallery snapshot (supports drag-select, Select All, and Invert Selection across unloaded rows).
   */
  getGallerySnapshotPaths(opts: {
    snapshotId: string;
    ranges: SnapshotIndexRangeDto[];
  }): Promise<SnapshotPathsResultDto>;
  closeGalleryScope(opts: { snapshotId: string }): Promise<void>;
  cancelRequest(opts: { requestId: string }): Promise<void>;

  setFolderLensOverride(opts: {
    dir: VfsPathString;
    lens: 'FILES' | 'GALLERY';
    alwaysFiles?: boolean;
  }): Promise<void>;
  resetFolderLensPreferences(): Promise<void>;
  renamePlaceCluster(opts: { clusterId: string; customName: string }): Promise<void>;

  probeImageEdit(opts: { path: VfsPathString }): Promise<ImageEditProbeDto>;
  saveImageEdit(opts: {
    path: VfsPathString;
    recipe: ImageEditRecipeDto;
    replaceOriginal: boolean;
  }): Promise<{
    operationId?: string;
    savedPath?: VfsPathString;
    fileName?: string;
    reducedResolution?: boolean;
    message: string;
  }>;

  probeVideoEdit(opts: { path: VfsPathString }): Promise<VideoEditProbeDto>;
  previewVideoRemuxPlan(opts: {
    path: VfsPathString;
    trimStartMs: number;
    trimEndMs: number;
    cutStartMs?: number;
    cutEndMs?: number;
    mute: boolean;
    rotateDeltaDegrees: number;
  }): Promise<VideoRemuxPlanDto>;
  saveVideoEdit(opts: {
    path: VfsPathString;
    trimStartMs: number;
    trimEndMs: number;
    cutStartMs?: number;
    cutEndMs?: number;
    mute: boolean;
    rotateDeltaDegrees: number;
    replaceOriginal: boolean;
  }): Promise<{
    operationId?: string;
    savedPath?: VfsPathString;
    fileName?: string;
    message: string;
  }>;

  prepareMediaForExport(opts: {
    requestId: string;
    paths: VfsPathString[];
    format: GalleryExportFormat;
    removeLocation: boolean;
    includeLivePhotoVideo?: boolean;
  }): Promise<{ preparedPaths: VfsPathString[]; scratchDir?: VfsPathString }>;
  saveToPhotosLibrary(opts: {
    requestId: string;
    paths: VfsPathString[];
  }): Promise<{ savedCount: number }>;
  deleteMediaItems(opts: { paths: VfsPathString[] }): Promise<{ deletedCount: number }>;

  addListener<K extends keyof MiniFileGalleryEvents>(
    eventName: K,
    listenerFunc: (event: MiniFileGalleryEvents[K]) => void,
  ): Promise<PluginListenerHandle>;
}

// ============================================================================
// §2.6 Plugin 3: MiniFileTransfer
// ============================================================================

export type PeerSourceKind = 'LAN' | 'NSD' | 'BLE' | 'QR' | 'MANUAL' | 'HOTSPOT';
export type BleAvailability =
  | 'READY'
  | 'NO_PERMISSION'
  | 'BT_OFF'
  | 'LOCATION_OFF'
  | 'UNSUPPORTED';

export interface PeerInfoDto {
  id: string;
  name: string;
  host: string;
  port: number;
  source: PeerSourceKind;
  platform?: string;
  readOnly: boolean;
  isHotspotSubnet: boolean;
  bleDirectOnly: boolean;
}

export interface ServerStateDto {
  httpRunning: boolean;
  httpStarting: boolean;
  httpUrls: string[];
  httpBoundPort: number;
  httpUploads: number;
  httpDownloads: number;
  ftpRunning: boolean;
  ftpStarting: boolean;
  ftpUrls: string[];
  ftpClients: number;
  lastError?: string;
  activeInterfaceBadge: string;
}

/** Packed 1-bit-per-module QR bitmap so hotspot passwords NEVER cross the bridge as plaintext. */
export interface QrMatrixDto {
  /** Matrix dimension N (e.g., 21..177). */
  size: number;
  /** Row-major MSB-first packed module bits, base64-encoded. */
  bitsBase64: string;
}

export interface HotspotStateDto {
  status: 'IDLE' | 'STARTING' | 'ACTIVE' | 'ERROR';
  ssid?: string;
  /** Password is NEVER included in snapshots or events; use `copyHotspotPassword` / `revealHotspotPassword`. */
  hasPassword: boolean;
  hostIp?: string;
  httpPort?: number;
  wifiQrMatrix?: QrMatrixDto;
  filesQrMatrix?: QrMatrixDto;
  browserUrl?: string;
  filesOnlyQr?: boolean;
  bridgeActive?: boolean;
  hasSavedHotspotPassword?: boolean;
  savedSsidOverride?: string;
  joinedPeers: PeerInfoDto[];
  error?: string;
}

export interface IncomingConsentDto {
  requestId: string;
  channel: 'BLE' | 'LAN';
  peerName: string;
  platform?: string;
  fileCount: number;
  totalBytes: number;
  expiresInSeconds: number;
}

export interface BleLinkUiDto {
  peerName: string;
  phase: string;
  qrMatrix?: QrMatrixDto;
  progressFraction?: number;
  error?: string;
  canCancel: boolean;
  canDismiss: boolean;
}

export interface HotspotJoinStateDto {
  status: 'WAITING_WIFI' | 'JOINING' | 'FINDING' | 'ANNOUNCED' | 'CONNECTED' | 'FAILED';
  role?: 'SENDER_TO_ANDROID' | 'RECEIVER_FROM_ANDROID' | 'QR_JOIN';
  ssid?: string;
  /** Password is NEVER included in join state snapshots/events. */
  hasPassword: boolean;
  peer?: PeerInfoDto;
  message: string;
  canFallbackWifi: boolean;
}

export interface ActivityLogRowDto {
  id: string;
  timestampMs: number;
  formattedTime: string;
  protocol: 'HTTP' | 'FTP';
  clientIp: string;
  summary: string;
}

export interface TransferSnapshotDto {
  discoverable: boolean;
  bleAvailability: BleAvailability;
  bleBanner?: string;
  peers: PeerInfoDto[];
  isScanning: boolean;
  server: ServerStateDto;
  hotspot: HotspotStateDto;
  activityLog: ActivityLogRowDto[];
  pendingConsent: IncomingConsentDto | null;
  bleLinkUi: BleLinkUiDto | null;
  joinState: HotspotJoinStateDto | null;
}

export interface MiniFileTransferPlugin {
  setPeerBrowsingActive(opts: { active: boolean }): Promise<void>;
  getTransferSnapshot(): Promise<TransferSnapshotDto>;
  setDiscoverable(opts: { enabled: boolean }): Promise<void>;
  scanSubnet(): Promise<void>;
  probeHotspotGateway(opts: { userInitiated: boolean }): Promise<void>;
  addPeerByAddress(opts: { rawAddress: string }): Promise<{ peer: PeerInfoDto }>;
  forgetPeer(opts: { peerId: string }): Promise<void>;

  setFileSharingEnabled(opts: { enabled: boolean }): Promise<void>;
  clearActivityLog(): Promise<void>;

  sendPathsToPeer(opts: {
    peerId: string;
    paths: VfsPathString[];
    applyMediaExportOptions?: boolean;
    scratchDir?: VfsPathString;
  }): Promise<{ operationId: string }>;
  pickAndSendToPeer(opts: {
    peerId: string;
    source: 'FILES' | 'PHOTOS';
  }): Promise<{ started: boolean }>;
  cancelActiveTransfer(opts: { direction: 'SEND' | 'RECEIVE' }): Promise<void>;
  respondToConsent(opts: { requestId: string; accept: boolean }): Promise<void>;
  cancelBleLink(): Promise<void>;
  dismissBleLinkUi(): Promise<void>;

  startHotspotDirect(opts: { filesOnlyQr?: boolean }): Promise<{ state: HotspotStateDto }>;
  stopHotspotDirect(): Promise<void>;
  setHotspotDirectPresented(opts: { presented: boolean }): Promise<void>;
  saveIosHotspotCredentials(opts: {
    ssid: string;
    password: string;
  }): Promise<{ ok: boolean; issue?: string }>;
  clearIosHotspotPassword(): Promise<void>;
  /** Copies hotspot password directly to OS clipboard without exposing it to JS. */
  copyHotspotPassword(opts: { source: 'HOST' | 'JOIN' }): Promise<void>;
  /** Sensitive, on-demand component-local password reveal (cleared on unmount/close). */
  revealHotspotPassword(opts: { source: 'HOST' | 'JOIN' }): Promise<{ password: string | null }>;

  scanQrCode(opts: {
    title?: string;
  }): Promise<{ status: 'SCANNED' | 'MANUAL' | 'CANCELLED'; rawText?: string }>;
  handleQrPayload(opts: {
    rawText: string;
  }): Promise<{ kind: 'HOTSPOT' | 'PEER' | 'WIFI' | 'URL'; message?: string }>;
  cancelJoinHotspot(): Promise<void>;
  dismissJoinHotspot(): Promise<void>;
  openSystemWifiSettings(): Promise<void>;
  openLocationSettings(): Promise<void>;
  requestNearbyPermissions(): Promise<{ bleAvailability: BleAvailability }>;

  addListener<K extends keyof MiniFileTransferEvents>(
    eventName: K,
    listenerFunc: (event: MiniFileTransferEvents[K]) => void,
  ): Promise<PluginListenerHandle>;
}

// ============================================================================
// §2.7 Plugin 4: MiniFileSystem
// ============================================================================

export type ApkUpdateStateDto =
  | { phase: 'IDLE' }
  | { phase: 'CHECKING' }
  | { phase: 'UP_TO_DATE'; checkedAtMs: number }
  | {
      phase: 'AVAILABLE';
      tagName: string;
      releaseName?: string;
      body?: string;
      assetName: string;
      assetSizeBytes: number;
      releasePageUrl: string;
    }
  | {
      phase: 'DOWNLOADING';
      tagName: string;
      downloadedBytes: number;
      totalBytes: number;
      speedBytesPerSec: number;
    }
  | { phase: 'VERIFYING'; tagName: string }
  | { phase: 'READY'; tagName: string }
  | { phase: 'ERROR'; code: string; message: string; releasePageUrl: string };

/**
 * Android 12+ Material You dynamic color tokens (elevated dark surfaces via
 * `DynamicPaletteResolver.kt`), including P2 additions `outline`, `outlineVariant`,
 * `errorContainer`, and `onErrorContainer`.
 */
export interface DynamicPaletteTokensDto {
  bg: string;
  surface: string;
  surfaceDim: string;
  surfaceBright: string;
  surfaceLowest: string;
  surfaceLow: string;
  surfaceContainer: string;
  surfaceHigh: string;
  surfaceHighest: string;
  surfaceVariant: string;
  onSurface: string;
  onSurfaceVariant: string;
  outline: string;
  outlineVariant: string;
  primary: string;
  onPrimary: string;
  primaryContainer: string;
  onPrimaryContainer: string;
  secondary: string;
  onSecondary: string;
  secondaryContainer: string;
  onSecondaryContainer: string;
  tertiary: string;
  onTertiary: string;
  tertiaryContainer: string;
  onTertiaryContainer: string;
  error: string;
  onError: string;
  errorContainer: string;
  onErrorContainer: string;
}

export interface DynamicPaletteResponseDto {
  supported: boolean;
  dark?: DynamicPaletteTokensDto;
  light?: DynamicPaletteTokensDto;
}

export type AppLanguageSetting = 'system' | 'zh' | 'en' | 'ja';
export type ResolvedAppLanguage = 'en' | 'zh' | 'ja';
export type ThemeModeSetting = 'SYSTEM' | 'LIGHT' | 'DARK';
export type MainTabId = 'BROWSE' | 'TRANSFER' | 'SETTINGS';

export interface UnifiedSettingsDto {
  appLanguage: AppLanguageSetting;
  resolvedLanguage: ResolvedAppLanguage;
  themeMode: ThemeModeSetting;
  /** Android 12+ Material You dynamic color toggle (default `true` on Android, ignored when `!hasDynamicColor`). */
  dynamicColor: boolean;
  showHidden: boolean;
  viewMode: 'LIST' | 'GRID';
  sort: DirectorySortDto;
  showThumbnails: boolean;
  confirmOverwrite: boolean;
  openTextInBuiltInEditor: boolean;
  editorFontSp: number;
  editorWrap: boolean;
  editorLineNumbers: boolean;
  rememberLastFolder: boolean;
  lastFolder: VfsPathString | null;
  onboardingDone: boolean;
  favoritePickerSortByRecency: boolean;
  // Transfer & Servers (ZERO raw secrets returned!)
  httpPort: number;
  httpRoot: VfsPathString | null;
  httpReadOnly: boolean;
  /** iOS HTTP server PIN configured flag (PIN value is NEVER returned). */
  hasHttpPin: boolean;
  ftpPort: number;
  ftpRoot: VfsPathString | null;
  ftpAnonymous: boolean;
  ftpUsername: string;
  /** FTP server password configured flag (use `revealLocalFtpPassword` on demand). */
  hasFtpPassword: boolean;
  ftpReadOnly: boolean;
  ftpPasvStart: number;
  ftpPasvEnd: number;
  ftpIdleTimeoutSec: number;
  ftpKeepScreenOn: boolean;
  peerDeviceId: string;
  peerDeviceName: string;
  peerDiscoverable: boolean;
  peerConflictPolicy: ConflictPolicy;
  peerConfirmReceive: boolean;
  // Gallery / Photos
  galleryAutoOpenMediaFolders: boolean;
  galleryShowRecentOnHome: boolean;
  galleryGroupBy: GalleryGroupBy;
  galleryGridDensity: GalleryGridDensity;
  galleryVideoSort: GalleryVideoSort;
  galleryExportFormat: GalleryExportFormat;
  galleryRemoveLocationOnExport: boolean;
  galleryIncludeLivePhotoVideo: boolean;
  galleryOnlinePlaceNames: boolean;
  // Diagnostics, Feedback, Android Updates
  diagnosticLoggingEnabled: boolean;
  agentFeedbackEmail: string;
  updateAutoCheck: boolean;
  updateIncludePre: boolean;
}

export interface PersistedNavStateDto {
  tab: MainTabId;
  dir?: VfsPathString | null;
  rootVolumeName?: string | null;
  rootVolumeBase?: VfsPathString | null;
  lens?: 'FILES' | 'GALLERY';
  galleryScopeJson?: string | null;
}

export interface MiniFileSystemPlugin {
  getCapabilities(): Promise<PlatformCapabilitiesDto>;
  getSettings(): Promise<{ settings: UnifiedSettingsDto }>;
  updateSettings(opts: {
    patch: Partial<UnifiedSettingsDto>;
    ftpPassword?: string;
    httpPin?: string;
    clearHttpPin?: boolean;
  }): Promise<{ settings: UnifiedSettingsDto }>;
  /** Android 12+ Material You palette (`{ supported: false }` on iOS / Android <12). */
  getDynamicPalette(): Promise<DynamicPaletteResponseDto>;
  /** Sensitive, on-demand reveal in local FTP Auth dialog only. */
  revealLocalFtpPassword(): Promise<{ password: string }>;

  // Navigation state persistence (Android process-death parity with SavedStateHandle)
  saveNavigationState(opts: { state: PersistedNavStateDto }): Promise<void>;
  restoreNavigationState(): Promise<{
    state: PersistedNavStateDto | null;
    openTab?: MainTabId;
    openOverlay?: 'FAVORITES';
  }>;

  // Permissions & OS helpers
  getStoragePermissionState(): Promise<{ hasAllFilesAccess: boolean; hasMediaLocation: boolean }>;
  requestAllFilesAccess(): Promise<{ granted: boolean }>;
  requestMediaLocationPermission(): Promise<{ granted: boolean }>;
  copyToClipboard(opts: { text: string; label?: string }): Promise<void>;
  openExternalUrl(opts: { url: string }): Promise<void>;
  setKeepScreenOn(opts: { enabled: boolean }): Promise<void>;
  setSystemBarTheme(opts: { dark: boolean }): Promise<void>;

  // Diagnostics
  getDiagnosticStats(): Promise<{ enabled: boolean; totalBytes: number }>;
  copyDiagnosticLogs(): Promise<{ ok: boolean }>;
  exportDiagnosticLogs(): Promise<{ ok: boolean }>;
  clearDiagnosticLogs(): Promise<void>;

  // Feedback
  /** iOS native `VibeFeedbackKit` sheet (`UNIMPLEMENTED` on Android). */
  presentNativeFeedbackSheet(): Promise<void>;
  pickFeedbackImage(): Promise<{ uri: string; name: string; sizeBytes: number } | null>;
  sendAndroidFeedbackEmail(opts: {
    to: string;
    title: string;
    description: string;
    imageUri?: string;
    includeRecentLogs: boolean;
  }): Promise<void>;

  // Android APK Updater (Android-only; `UNIMPLEMENTED` on iOS!)
  getApkUpdateState(): Promise<{ state: ApkUpdateStateDto }>;
  checkApkUpdate(opts: { force: boolean }): Promise<void>;
  downloadAndInstallApk(): Promise<void>;
  installReadyApk(): Promise<void>;
  cancelApkDownload(): Promise<void>;
  dismissSilentUpdateNotice(opts: { tagName: string }): Promise<void>;

  addListener<K extends keyof MiniFileSystemEvents>(
    eventName: K,
    listenerFunc: (event: MiniFileSystemEvents[K]) => void,
  ): Promise<PluginListenerHandle>;
}

// ============================================================================
// §2.8 Plugin 5: MiniFileOta (Passive-Only Signed Web OTA)
// ============================================================================

export type OtaStateKind = 'bundled' | 'active-ota' | 'pending-restart';

export interface OtaStatusDto {
  bundledVersion: string;
  activeWebVersion: string;
  pendingWebVersion: string | null;
  nativeBridgeVersion: number;
  state: OtaStateKind;
  lastError: string | null;
}

/**
 * Passive-only signed Web OTA plugin.
 *
 * SECURITY / APP STORE POLICY:
 * No manual `checkForOtaUpdate` method exists on this contract, structurally preventing
 * any manual web OTA check button on iOS.
 */
export interface MiniFileOtaPlugin {
  getStatus(): Promise<OtaStatusDto>;
  confirmBootHealthy(): Promise<void>;
  applyPendingUpdate(): Promise<{ applied: boolean; pendingOnNextLaunch: boolean }>;
  resetToBundled(): Promise<void>;
}

// ============================================================================
// §2.9 Complete Typed Event Map (Zero `any` Payloads, <= 10 Hz Throttled)
// ============================================================================

export interface OperationProgressEvent {
  id: string;
  kind: OperationKind;
  title: string;
  currentItem: string;
  processedItems: number;
  totalItems: number;
  processedBytes: number;
  totalBytes: number;
  bytesPerSecond: number;
  finished: boolean;
  cancelled: boolean;
  errorSummary?: string;
  unsafeSkipped: number;
}

export interface OperationCompletedEvent {
  id: string;
  kind: OperationKind;
  message: string;
  destinationToOpen?: VfsPathString;
  openLabel?: string;
  error?: string;
  canRetry: boolean;
  reauthGDriveServerId?: string;
  reauthICloudServerId?: string;
  pcsICloudRequest?: { serverId: string; service: 'drive' | 'photos' };
}

export interface SearchHitDto {
  relativePath: string;
  node: VfsNodeDto;
}

export interface MiniFileVfsEvents {
  volumesChanged: { volumes: VolumeDto[] };
  directoryInvalidated: { dirPath?: VfsPathString };
  /** R2-4: Batched search results (replaces single-hit `searchHit` so 10 Hz throttling never drops hits). */
  searchHits: { requestId: string; hits: SearchHitDto[] };
  searchDone: { requestId: string; totalHits: number; cancelled: boolean; error?: string };
  operationProgress: { active: OperationProgressEvent[] };
  operationCompleted: OperationCompletedEvent;
  conflictPrompt: { conflictId: string; source: VfsNodeDto; existing: VfsNodeDto };
  folderStatsProgress: {
    requestId: string;
    totalBytes: number;
    fileCount: number;
    dirCount: number;
    done: boolean;
    error?: string;
  };
  checksumProgress: { requestId: string; processedBytes: number; totalBytes: number };
  nomediaScanProgress: { requestId: string; scannedDirs: number; foundCount: number };
  gdriveSignInState: { state: GDriveSignInStateDto };
  icloudSignInState: { state: ICloudSignInStateDto };
  incomingShareUpdated: { share: IncomingShareStateDto | null };
  incomingShareSaveProgress: {
    sessionId: string;
    currentItem: string;
    processedItems: number;
    totalItems: number;
    processedBytes: number;
    totalBytes: number;
  };
}

export interface MiniFileGalleryEvents {
  /** Fires when FULL reconciliation upgrades a HEAD snapshot or on external library mutation. */
  gallerySnapshotUpdated: GallerySnapshotHeaderDto;
  recentMediaUpdated: { items: GalleryItemDto[] };
  geoRefreshDone: { snapshotId: string };
  mediaExportProgress: {
    requestId: string;
    processedItems: number;
    totalItems: number;
    currentItem: string;
  };
  photosImportProgress: { requestId: string; processedItems: number; totalItems: number };
}

export interface MiniFileTransferEvents {
  peersChanged: { peers: PeerInfoDto[]; isScanning: boolean };
  serverStateChanged: { server: ServerStateDto };
  activityLogUpdated: { rows: ActivityLogRowDto[] };
  hotspotStateChanged: { hotspot: HotspotStateDto };
  pendingConsentChanged: { consent: IncomingConsentDto | null };
  bleLinkUiChanged: { linkUi: BleLinkUiDto | null };
  joinStateChanged: { joinState: HotspotJoinStateDto | null };
  bleAvailabilityChanged: { availability: BleAvailability; banner?: string };
  deepLinkTransferTab: { qrHandled: boolean; message?: string };
}

export interface MiniFileSystemEvents {
  settingsChanged: { settings: UnifiedSettingsDto };
  dynamicPaletteChanged: DynamicPaletteResponseDto;
  storagePermissionChanged: { hasAllFilesAccess: boolean; hasMediaLocation: boolean };
  diagnosticStatsChanged: { enabled: boolean; totalBytes: number };
  apkUpdateStateChanged: { state: ApkUpdateStateDto };
  silentApkUpdateAvailable: { tagName: string };
  openTabIntent: { openTab?: MainTabId; openOverlay?: 'FAVORITES' };
  toastMessage: { message: string; actionLabel?: string; actionPath?: VfsPathString };
}

// ============================================================================
// Unified Platform Facade (Implemented by Capacitor & Mock adapters in Phase 1)
// ============================================================================

export interface MiniFilePlatform {
  readonly isNative: boolean;
  readonly vfs: MiniFileVfsPlugin;
  readonly gallery: MiniFileGalleryPlugin;
  readonly transfer: MiniFileTransferPlugin;
  readonly system: MiniFileSystemPlugin;
  readonly ota: MiniFileOtaPlugin;
}
