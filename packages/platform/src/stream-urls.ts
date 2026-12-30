/**
 * Frozen Same-Origin Streaming Protocol (`/_minifile_stream_/`) URL builders and wire constants.
 *
 * Served on:
 * - Android: `https://localhost/_minifile_stream_/...` (`MiniFileStreamHandler`)
 * - iOS:     `capacitor://localhost/_minifile_stream_/...` (`CapacitorSchemeHandler` + `MiniFileStreamResolver`)
 *
 * ============================================================================
 * R2-3: OPAQUE AES-256-GCM SEALED STREAM TOKENS (NEVER PLAINTEXT PATHS IN URLS)
 * ============================================================================
 * Every native process generates an ephemeral 256-bit CSPRNG key in RAM at startup (never persisted).
 * Tokens for `thumb`, `image`, `media`, and `text` routes MUST be sealed using AES-256-GCM:
 *   - Key:       256-bit per-launch CSPRNG key in RAM
 *   - Nonce:     12-byte random CSPRNG nonce per minted token
 *   - Plaintext: UTF-8 JSON `{ k: StreamTokenKind, p: canonicalPathOrPhId, m: mtimeMs }`
 *   - AAD:       UTF-8 bytes of the route kind `k` (`"thumb" | "image" | "media" | "text"`)
 *   - Wire form: `base64url_nopad(nonce[12] || ciphertext || gcmTag[16])`
 *
 * Security invariants enforced by both Android and iOS handlers:
 *   1. Plaintext JSON paths or `payload.hmac` tokens (containing `.`) are NEVER permitted in URLs.
 *   2. Decryption authenticates AAD == requested route kind `k`, preventing cross-route token replay.
 *   3. Canonical symlink jail & private-data denylist (`vibe_ota`, `shared_prefs`,
 *      `Application Support/MiniFile/*.json`, `Library/Preferences`, `cacheDir/updates`) run on open.
 *   4. All routes accept only `GET`/`HEAD` (`405` otherwise), NEVER emit `Access-Control-Allow-Origin: *`,
 *      and Android `ServiceWorkerClient` returns `403` for `/_minifile_stream_/`.
 *
 * ============================================================================
 * R2-2: ANDROID TWO-MODE REQUEST MATRIX (Chromium `input_stream_reader.cc`)
 * ============================================================================
 * Chromium's Android WebView `AndroidStreamReaderURLLoader` inspects `InputStream.available()`
 * as a signed 32-bit int and calls `InputStream.skip(firstByte)` when a `Range:` header is present.
 * Android `MiniFileStreamHandler` MUST implement three distinct modes:
 *
 *   - Mode A (`Range:` header present — `<video>`, `<audio>`, browser media seeking):
 *       * Returns `206 Partial Content` (or `416` if unsatisfiable) with 64-bit `Content-Range`,
 *         `Content-Length`, `Accept-Ranges: bytes`, exact MIME, `CSP: sandbox`, `nosniff`.
 *       * Returned `InputStream` starts at byte offset `0` (NOT pre-seeked).
 *       * `available()` MUST return `total` (entity size) when `total <= Int.MAX_VALUE` (`2_147_483_647`)
 *         and `0` ONLY when `total > Int.MAX_VALUE` (preserving Capacitor `WebViewLocalServer` behavior
 *         below 2 GiB while avoiding int32 overflow above 2 GiB).
 *       * `skip(n)` performs O(1) seek (`FileChannel.position` for Local/SAF seekable descriptors;
 *         read-discard fallback only for non-seekable SAF pipes; lazy cookie-free upstream
 *         `HttpURLConnection` with `Range: bytes=<pos>-` + `ICLOUD_USER_AGENT` for iCloud CDN).
 *       * `read()` is strictly capped at `rangeEnd + 1`.
 *
 *   - Mode B (`?start=<n>&end=<m>` query params, NO `Range:` header — JS `fetch` on Android for
 *     >2 GiB probe / binary / text streams):
 *       * Returns `206 Partial Content` (or `416` if unsatisfiable) with 64-bit `Content-Range`,
 *         `Content-Length`, `Accept-Ranges: bytes`.
 *       * Returned `InputStream` is a pre-positioned 64-bit slice `[start, end]` (Chromium sees no
 *         `Range:` header and does not invoke `skip()`).
 *
 *   - Mode C (Full `GET`/`HEAD` — neither `Range:` nor `?start=`):
 *       * Returns `200 OK`, `Content-Length: <total>`, `Accept-Ranges: bytes`, streaming `[0, total)`.
 *
 * On iOS (`capacitor://localhost/_minifile_stream_/`), `CapacitorSchemeHandler` handles 64-bit
 * `Int64` `Range:` requests natively off `@MainActor`, and also supports `?start=&end=` Mode B
 * for cross-platform spike parity.
 */

export const MINIFILE_STREAM_PREFIX = '/_minifile_stream_/';

/** Maximum signed 32-bit integer (`Int.MAX_VALUE`), threshold for Android Mode A `available()`. */
export const ANDROID_INT32_MAX = 0x7fffffff;

/** Frozen R2-3 opaque token specification shared across Web, Android, and iOS. */
export const MINIFILE_STREAM_TOKEN_SPEC = {
  algorithm: 'AES-256-GCM',
  keyBits: 256,
  nonceBytes: 12,
  tagBytes: 16,
  encoding: 'base64url-nopad',
  aadField: 'k',
  /** Minimum base64url characters for 12-byte nonce + 0-byte ciphertext + 16-byte tag (28 bytes = 38 chars). */
  minEncodedLength: 38,
} as const;

export type StreamTokenKind = 'thumb' | 'image' | 'media' | 'text';

export type StreamRouteKind = StreamTokenKind | 'pdf' | 'probe_5g';

export type AndroidStreamRequestMode = 'MODE_A_RANGE_HEADER' | 'MODE_B_QUERY_SLICE' | 'MODE_C_FULL';

/**
 * R2-2 normative rule for Android Mode A `InputStream.available()`:
 * returns `totalBytes` when `totalBytes <= Int.MAX_VALUE`, and `0` strictly above `Int.MAX_VALUE`.
 */
export function androidModeAAvailableHint(totalBytes: number): number {
  if (!Number.isFinite(totalBytes) || totalBytes <= 0) {
    return 0;
  }
  const normalized = Math.floor(totalBytes);
  return normalized <= ANDROID_INT32_MAX ? normalized : 0;
}

const OPAQUE_TOKEN_PATTERN = /^[A-Za-z0-9_-]{38,}$/;
const OPAQUE_SESSION_ID_PATTERN = /^[A-Za-z0-9_-]{16,}$/;

/**
 * Returns true iff `token` conforms to the R2-3 AES-256-GCM opaque token wire format:
 * unpadded base64url of at least 28 raw bytes (`nonce[12] || ciphertext || tag[16]`),
 * containing NO `.`, `/`, `:`, `?`, `#`, or whitespace.
 */
export function isOpaqueStreamToken(token: string): boolean {
  return OPAQUE_TOKEN_PATTERN.test(token);
}

/**
 * Returns true iff `sessionId` conforms to the opaque PDF session ID format (128-bit+ base64url).
 */
export function isOpaquePdfSessionId(sessionId: string): boolean {
  return OPAQUE_SESSION_ID_PATTERN.test(sessionId);
}

function assertOpaqueToken(token: string, label: string): string {
  if (!isOpaqueStreamToken(token)) {
    throw new Error(
      `Invalid ${label}: expected AES-256-GCM base64url token (>=${MINIFILE_STREAM_TOKEN_SPEC.minEncodedLength} chars, no dots or path chars)`,
    );
  }
  return token;
}

function assertOpaqueSessionId(sessionId: string): string {
  if (!isOpaquePdfSessionId(sessionId)) {
    throw new Error('Invalid PDF sessionId: expected opaque base64url identifier (>=16 chars)');
  }
  return sessionId;
}

function clampInt(value: number, min: number, max: number): number {
  if (!Number.isFinite(value)) return min;
  return Math.max(min, Math.min(max, Math.round(value)));
}

function joinOrigin(pathAndQuery: string, origin?: string): string {
  if (!origin) return pathAndQuery;
  return `${origin.replace(/\/+$/, '')}${pathAndQuery}`;
}

export interface ThumbStreamUrlOptions {
  /** Requested bounding box in pixels (`64..512`, default `256`). */
  px?: number;
  /** Optional cache-buster mtime version (`v`). */
  v?: number;
  /** Optional explicit origin (defaults to relative same-origin path). */
  origin?: string;
}

export function buildThumbStreamUrl(token: string, opts?: ThumbStreamUrlOptions): string {
  assertOpaqueToken(token, 'thumb stream token');
  const params = new URLSearchParams();
  params.set('px', String(clampInt(opts?.px ?? 256, 64, 512)));
  if (opts?.v !== undefined && Number.isFinite(opts.v)) {
    params.set('v', String(Math.floor(opts.v)));
  }
  return joinOrigin(`${MINIFILE_STREAM_PREFIX}thumb/${token}?${params.toString()}`, opts?.origin);
}

export interface ImageStreamUrlOptions {
  /** Requested max dimension in pixels (`512..4096`, default `2048`). */
  maxPx?: number;
  origin?: string;
}

export function buildImageStreamUrl(token: string, opts?: ImageStreamUrlOptions): string {
  assertOpaqueToken(token, 'image stream token');
  const params = new URLSearchParams();
  params.set('maxPx', String(clampInt(opts?.maxPx ?? 2048, 512, 4096)));
  return joinOrigin(`${MINIFILE_STREAM_PREFIX}image/${token}?${params.toString()}`, opts?.origin);
}

export interface MediaStreamUrlOptions {
  /**
   * Optional inclusive 64-bit byte start offset for Android Mode B (`?start=&end=`) JS `fetch`
   * without a `Range:` header. Omit for Mode A (`<video>`/`<audio>` native `Range:` seeking).
   */
  start?: number;
  /** Optional inclusive 64-bit byte end offset (only valid with `start`). */
  end?: number;
  origin?: string;
}

export function buildMediaStreamUrl(token: string, opts?: MediaStreamUrlOptions): string {
  assertOpaqueToken(token, 'media stream token');
  const params = new URLSearchParams();
  if (opts?.start !== undefined) {
    if (!Number.isSafeInteger(opts.start) || opts.start < 0) {
      throw new Error(`Invalid media stream start offset: ${opts.start}`);
    }
    params.set('start', String(opts.start));
    if (opts.end !== undefined) {
      if (!Number.isSafeInteger(opts.end) || opts.end < opts.start) {
        throw new Error(`Invalid media stream end offset: ${opts.end} (start=${opts.start})`);
      }
      params.set('end', String(opts.end));
    }
  } else if (opts?.end !== undefined) {
    throw new Error('Cannot specify media stream end offset without start offset');
  }
  const qs = params.toString();
  const path = `${MINIFILE_STREAM_PREFIX}media/${token}${qs ? `?${qs}` : ''}`;
  return joinOrigin(path, opts?.origin);
}

export interface PdfPageStreamUrlOptions {
  /** Rendered page width in pixels (`128..3072`, default `1200`). */
  width?: number;
  origin?: string;
}

export function buildPdfPageStreamUrl(
  sessionId: string,
  pageIndex: number,
  opts?: PdfPageStreamUrlOptions,
): string {
  assertOpaqueSessionId(sessionId);
  if (!Number.isSafeInteger(pageIndex) || pageIndex < 0) {
    throw new Error(`Invalid PDF pageIndex: ${pageIndex}`);
  }
  const params = new URLSearchParams();
  params.set('width', String(clampInt(opts?.width ?? 1200, 128, 3072)));
  return joinOrigin(
    `${MINIFILE_STREAM_PREFIX}pdf/${sessionId}/page/${pageIndex}?${params.toString()}`,
    opts?.origin,
  );
}

export interface TextStreamUrlOptions {
  charset?: string;
  maxBytes?: number;
  origin?: string;
}

export function buildTextStreamUrl(token: string, opts?: TextStreamUrlOptions): string {
  assertOpaqueToken(token, 'text stream token');
  const params = new URLSearchParams();
  if (opts?.charset) {
    params.set('charset', opts.charset);
  }
  if (opts?.maxBytes !== undefined) {
    if (!Number.isSafeInteger(opts.maxBytes) || opts.maxBytes <= 0) {
      throw new Error(`Invalid text stream maxBytes: ${opts.maxBytes}`);
    }
    params.set('maxBytes', String(opts.maxBytes));
  }
  const qs = params.toString();
  return joinOrigin(`${MINIFILE_STREAM_PREFIX}text/${token}${qs ? `?${qs}` : ''}`, opts?.origin);
}

export interface Probe5gStreamUrlOptions {
  start?: number;
  end?: number;
  origin?: string;
}

/** Test/Spike-only route used by iOS FoM `MiniFileStreamRangeTests` and Android M0 spike. */
export function buildProbe5gStreamUrl(opts?: Probe5gStreamUrlOptions): string {
  const params = new URLSearchParams();
  if (opts?.start !== undefined) {
    if (!Number.isSafeInteger(opts.start) || opts.start < 0) {
      throw new Error(`Invalid probe_5g start offset: ${opts.start}`);
    }
    params.set('start', String(opts.start));
    if (opts.end !== undefined) {
      if (!Number.isSafeInteger(opts.end) || opts.end < opts.start) {
        throw new Error(`Invalid probe_5g end offset: ${opts.end}`);
      }
      params.set('end', String(opts.end));
    }
  } else if (opts?.end !== undefined) {
    throw new Error('Cannot specify probe_5g end offset without start offset');
  }
  const qs = params.toString();
  return joinOrigin(`${MINIFILE_STREAM_PREFIX}probe_5g${qs ? `?${qs}` : ''}`, opts?.origin);
}
