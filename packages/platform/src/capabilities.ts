/**
 * Frozen platform capability matrix returned by `MiniFileSystem.getCapabilities()`.
 *
 * Every platform-divergent UI feature is gated explicitly via this DTO so Android,
 * iOS, and browser mock environments share one codebase without UA sniffing.
 */

export type MiniFilePlatformKind = 'android' | 'ios' | 'mock';

export interface PlatformCapabilitiesDto {
  platform: MiniFilePlatformKind;
  appVersion: string;
  buildNumber: number;
  /** Android MANAGE_EXTERNAL_STORAGE onboarding & settings flow. */
  hasAllFilesAccessFlow: boolean;
  /** Android Storage Access Framework (SD card / USB OTG / folder tree grants). */
  hasSafVolumeMount: boolean;
  /** iOS security-scoped external folder bookmarks (`UIDocumentPicker`). */
  hasIosExternalFolderMount: boolean;
  /** iOS PhotoKit library integration (`PHPhotoLibrary`). */
  hasPhotoKitLibrary: boolean;
  /** Android MediaStore-indexed gallery lens. */
  hasMediaStoreGallery: boolean;
  /** Android `.nomedia` toggle and overview scan tools. */
  hasNomediaTools: boolean;
  /** Android manual GitHub APK updater (MUST ALWAYS be `false` on iOS!). */
  hasAndroidApkUpdater: boolean;
  /** Passive background signed Web OTA (`VibeOtaKit` / `VibeOta`). */
  hasPassiveWebOta: boolean;
  /** iOS native `VibeFeedbackKit` sheet (Android uses email composer fallback). */
  hasNativeFeedbackSheet: boolean;
  /** Android `AccountManager` Google Drive OAuth sign-in. */
  hasAndroidAccountGDrive: boolean;
  /** iOS Personal Hotspot (`bridge100`) setup & saved credentials UI. */
  hasIosPersonalHotspotSetup: boolean;
  /** Android Local-Only Hotspot (LOHS) direct transfer host. */
  hasAndroidLohsHotspot: boolean;
  /** iOS HTTP server PIN authentication support. */
  hasHttpPinAuth: boolean;
  /** iOS PDFKit native full-text search with bounding rects. */
  hasPdfTextSearch: boolean;
  /** iOS native PDFKit / QLPreviewController handoff for text selection & links. */
  hasNativePdfQuickLook: boolean;
  /** iOS Live Photo companion video export toggle. */
  hasLivePhotoVideoOption: boolean;
  /** Android API 31+ Material You dynamic color palette support. */
  hasDynamicColor: boolean;
  /**
   * R2-1 fallback gate (default `false`).
   * When `true` (e.g., if an Android WebView fails the M0 >2 GiB `<video>` Range seek gate),
   * `MediaViewerScreen` routes video playback to `MiniFileVfs.presentNativeVideoPlayer({ path })`
   * (pure-View `MediaPlayer` + `SurfaceView`, zero Compose) without altering bridge contracts.
   */
  useNativeVideoPlayer: boolean;
  /** Optional Android APK signing SHA-1 fingerprint for GCP OAuth setup instructions. */
  signingSha1?: string;
  /** Application package / bundle identifier (e.g., `com.minifile.explorer`). */
  packageName: string;
}

export const DEFAULT_MOCK_CAPABILITIES: PlatformCapabilitiesDto = {
  platform: 'mock',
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
  hasDynamicColor: false,
  useNativeVideoPlayer: false,
  packageName: 'com.minifile.explorer',
};
