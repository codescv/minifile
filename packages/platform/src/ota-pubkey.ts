/**
 * Single source of truth for MiniFile v2.0.0 signed Web OTA verification metadata.
 *
 * SECURITY:
 * - Only the ECDSA P-256 SubjectPublicKeyInfo (SPKI) public key is stored in the repository.
 * - The private signing key resides exclusively outside the repository at
 *   ~/.config/vibe-ota/minifile-ota-private.pem.
 * - The `ota-latest` GitHub Release MUST always be published with `--prerelease` so deployed
 *   Android v1.2.3 APK updaters polling `/releases/latest` never see OTA web manifests.
 */

export const MINIFILE_OTA_APP_ID = 'com.minifile.explorer';

export const MINIFILE_OTA_PUBKEY_SPKI_BASE64 =
  'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEYu1wiEZPbNe+dub+DxAuBG1myCLOPOj8F17Chg7hDaKtn5ec7tWNAsyNBVC7H119/+j9dDI1BRRWYfGTMyUXfQ==';

export const MINIFILE_OTA_MANIFEST_URL =
  'https://github.com/codescv/minifile/releases/download/ota-latest/ota-manifest.json';

export const MINIFILE_NATIVE_BRIDGE_VERSION = 2;

export const MINIFILE_OTA_ALLOWED_BUNDLE_HOSTS = [
  'github.com',
  'objects.githubusercontent.com',
  'release-assets.githubusercontent.com',
] as const;
