/**
 * Pure-TS formatters, path utilities, natural sorting, filename validation,
 * transfer target cycle/self-move validation, and Nearby status copy logic.
 *
 * Ports Android `PathUtils.kt`, `UiFormatters.kt`, `TransferTargetValidator.kt`,
 * `SortSpec.comparator()`, and `NearbyStatusCopy.kt` with zero native deps.
 */

import type {
  BleAvailability,
  ConflictPolicy,
  DirectorySortDto,
  VfsNodeDto,
  VfsPathString,
} from './contracts.js';

export const TEXT_EXTENSIONS = new Set([
  'txt',
  'md',
  'markdown',
  'json',
  'xml',
  'yml',
  'yaml',
  'log',
  'csv',
  'tsv',
  'ini',
  'conf',
  'cfg',
  'properties',
  'env',
  'py',
  'sh',
  'bash',
  'zsh',
  'bat',
  'js',
  'mjs',
  'cjs',
  'ts',
  'tsx',
  'jsx',
  'kt',
  'kts',
  'java',
  'c',
  'cpp',
  'cc',
  'h',
  'hpp',
  'rs',
  'go',
  'rb',
  'php',
  'html',
  'htm',
  'css',
  'scss',
  'gradle',
  'toml',
  'nomedia',
  'gitignore',
  'gitattributes',
  'sql',
]);

export const ARCHIVE_EXTENSIONS = new Set(['zip', 'jar', 'apk', 'rar']);

export const IMAGE_EXTENSIONS = new Set([
  'jpg',
  'jpeg',
  'png',
  'gif',
  'webp',
  'bmp',
  'heic',
  'heif',
  'avif',
  'svg',
]);

export const VIDEO_EXTENSIONS = new Set(['mp4', 'm4v', 'mov', 'mkv', 'webm', 'avi', '3gp']);

export const AUDIO_EXTENSIONS = new Set(['mp3', 'flac', 'wav', 'ogg', 'opus', 'm4a', 'aac']);

const FAT_ILLEGAL_CHARS = new Set(['\\', ':', '*', '?', '"', '<', '>', '|']);

export function formatBytes(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes < 0) return '—';
  if (bytes < 1024) return `${Math.floor(bytes)} B`;
  const units = ['KB', 'MB', 'GB', 'TB'] as const;
  let value = bytes / 1024;
  let unitIdx = 0;
  while (value >= 1024 && unitIdx < units.length - 1) {
    value /= 1024;
    unitIdx++;
  }
  return `${value.toFixed(1)} ${units[unitIdx]}`;
}

export function formatExactSize(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes < 0) return '—';
  return `${formatBytes(bytes)} (${Math.floor(bytes).toLocaleString('en-US')} bytes)`;
}

export function formatDuration(ms: number): string {
  if (!Number.isFinite(ms) || ms <= 0) return '0:00';
  const totalSec = Math.floor(ms / 1000);
  const hours = Math.floor(totalSec / 3600);
  const minutes = Math.floor((totalSec % 3600) / 60);
  const seconds = totalSec % 60;
  const secStr = String(seconds).padStart(2, '0');
  if (hours > 0) {
    return `${hours}:${String(minutes).padStart(2, '0')}:${secStr}`;
  }
  return `${minutes}:${secStr}`;
}

export function formatShortDate(epochMs: number, nowMs = Date.now(), locale = 'en-US'): string {
  if (!Number.isFinite(epochMs) || epochMs <= 0) return '—';
  const diffMs = nowMs - epochMs;
  const absMs = Math.abs(diffMs);
  if (absMs < 60_000) return 'Just now';
  if (absMs < 3_600_000) {
    const mins = Math.max(1, Math.round(absMs / 60_000));
    return diffMs >= 0 ? `${mins}m ago` : `in ${mins}m`;
  }
  if (absMs < 86_400_000) {
    const hrs = Math.max(1, Math.round(absMs / 3_600_000));
    return diffMs >= 0 ? `${hrs}h ago` : `in ${hrs}h`;
  }
  if (absMs < 7 * 86_400_000) {
    const days = Math.max(1, Math.round(absMs / 86_400_000));
    return diffMs >= 0 ? `${days}d ago` : `in ${days}d`;
  }
  try {
    return new Intl.DateTimeFormat(locale, {
      month: 'short',
      day: 'numeric',
      year: 'numeric',
    }).format(new Date(epochMs));
  } catch {
    return formatFullDate(epochMs).slice(0, 10);
  }
}

export function formatFullDate(epochMs: number): string {
  if (!Number.isFinite(epochMs) || epochMs <= 0) return '—';
  const d = new Date(epochMs);
  const pad = (n: number) => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
}

export function formatIsoDate(epochMs: number): string {
  if (!Number.isFinite(epochMs) || epochMs <= 0) return '—';
  return new Date(epochMs).toISOString();
}

export function normalizePosixPath(raw: string): string {
  if (!raw) return '/';
  const replaced = raw.replace(/\\/g, '/');
  const segments: string[] = [];
  for (const part of replaced.split('/')) {
    if (!part || part === '.') continue;
    if (part === '..') {
      segments.pop();
    } else {
      segments.push(part);
    }
  }
  return segments.length === 0 ? '/' : `/${segments.join('/')}`;
}

export function isHiddenName(name: string): boolean {
  return name.startsWith('.') && name !== '.' && name !== '..';
}

export function extensionOf(name: string): string {
  const trimmed = name.replace(/^\.+/, '');
  if (name.startsWith('.') && !trimmed.includes('.')) {
    return trimmed.toLowerCase();
  }
  const dot = name.lastIndexOf('.');
  if (dot <= 0 || dot === name.length - 1) return '';
  return name.slice(dot + 1).toLowerCase();
}

export function splitBaseAndExtension(
  name: string,
  isDirectory = false,
): { base: string; ext: string } {
  if (isDirectory) return { base: name, ext: '' };
  const lastDot = name.lastIndexOf('.');
  if (lastDot <= 0 || lastDot === name.length - 1) {
    return { base: name, ext: '' };
  }
  return { base: name.slice(0, lastDot), ext: name.slice(lastDot) };
}

export function uniqueName(
  desired: string,
  existingNames: Iterable<string>,
  isDirectory = false,
  caseInsensitive = false,
): string {
  const key = (s: string) => (caseInsensitive ? s.normalize('NFC').toLowerCase() : s);
  const lookup = new Set<string>();
  for (const existing of existingNames) {
    lookup.add(key(existing));
  }
  if (!lookup.has(key(desired))) return desired;
  const { base, ext } = splitBaseAndExtension(desired, isDirectory);
  let counter = 1;
  while (true) {
    const candidate = `${base} (${counter})${ext}`;
    if (!lookup.has(key(candidate))) return candidate;
    counter++;
  }
}

export type NameValidationCode =
  | 'EMPTY'
  | 'BLANK'
  | 'RESERVED'
  | 'ILLEGAL_CHAR'
  | 'TOO_LONG'
  | 'FAT_CHAR'
  | 'FAT_TRAILING';

export type NameValidationResult =
  | { valid: true }
  | { valid: false; code: NameValidationCode; badChar?: string };

export function validateFileName(name: string, fatSafe = false): NameValidationResult {
  if (name.length === 0) return { valid: false, code: 'EMPTY' };
  if (name.trim().length === 0) return { valid: false, code: 'BLANK' };
  if (name === '.' || name === '..') return { valid: false, code: 'RESERVED' };
  if (name.includes('/') || name.includes('\u0000')) {
    return { valid: false, code: 'ILLEGAL_CHAR' };
  }
  if (new TextEncoder().encode(name).length > 255) {
    return { valid: false, code: 'TOO_LONG' };
  }
  if (fatSafe) {
    for (const ch of name) {
      if (FAT_ILLEGAL_CHARS.has(ch) || ch.charCodeAt(0) < 0x20) {
        return { valid: false, code: 'FAT_CHAR', badChar: ch };
      }
    }
    if (name.endsWith('.') || name.endsWith(' ')) {
      return { valid: false, code: 'FAT_TRAILING' };
    }
  }
  return { valid: true };
}

export function isKnownTextFileName(name: string): boolean {
  if (name === '.nomedia' || name.startsWith('.git')) return true;
  return TEXT_EXTENSIONS.has(extensionOf(name));
}

export function isArchiveFileName(name: string): boolean {
  return ARCHIVE_EXTENSIONS.has(extensionOf(name));
}

export function isPdfFileName(name: string): boolean {
  return extensionOf(name) === 'pdf';
}

export function isImageOrVideoNode(
  node: Pick<VfsNodeDto, 'isDirectory' | 'mimeType' | 'name'>,
): boolean {
  if (node.isDirectory) return false;
  if (node.mimeType.startsWith('image/') || node.mimeType.startsWith('video/')) return true;
  const ext = extensionOf(node.name);
  return IMAGE_EXTENSIONS.has(ext) || VIDEO_EXTENSIONS.has(ext);
}

export function isAudioNode(node: Pick<VfsNodeDto, 'isDirectory' | 'mimeType' | 'name'>): boolean {
  if (node.isDirectory) return false;
  return node.mimeType.startsWith('audio/') || AUDIO_EXTENSIONS.has(extensionOf(node.name));
}

export function guessMimeType(name: string): string {
  switch (extensionOf(name)) {
    case 'txt':
    case 'log':
    case 'ini':
    case 'conf':
    case 'cfg':
    case 'properties':
    case 'env':
    case 'gitignore':
    case 'py':
    case 'sh':
    case 'bash':
    case 'kt':
    case 'kts':
    case 'java':
    case 'c':
    case 'cpp':
    case 'h':
    case 'hpp':
    case 'rs':
    case 'go':
    case 'toml':
    case 'gradle':
      return 'text/plain';
    case 'md':
    case 'markdown':
      return 'text/markdown';
    case 'json':
      return 'application/json';
    case 'xml':
      return 'text/xml';
    case 'html':
    case 'htm':
      return 'text/html';
    case 'css':
    case 'scss':
      return 'text/css';
    case 'csv':
      return 'text/csv';
    case 'yml':
    case 'yaml':
      return 'text/yaml';
    case 'js':
    case 'mjs':
    case 'cjs':
    case 'ts':
    case 'tsx':
    case 'jsx':
      return 'text/javascript';
    case 'jpg':
    case 'jpeg':
      return 'image/jpeg';
    case 'png':
      return 'image/png';
    case 'gif':
      return 'image/gif';
    case 'webp':
      return 'image/webp';
    case 'svg':
      return 'image/svg+xml';
    case 'bmp':
      return 'image/bmp';
    case 'heic':
    case 'heif':
      return 'image/heic';
    case 'mp4':
    case 'm4v':
      return 'video/mp4';
    case 'mkv':
      return 'video/x-matroska';
    case 'webm':
      return 'video/webm';
    case 'avi':
      return 'video/x-msvideo';
    case 'mov':
      return 'video/quicktime';
    case 'mp3':
      return 'audio/mpeg';
    case 'flac':
      return 'audio/flac';
    case 'wav':
      return 'audio/wav';
    case 'ogg':
    case 'opus':
      return 'audio/ogg';
    case 'm4a':
    case 'aac':
      return 'audio/mp4';
    case 'pdf':
      return 'application/pdf';
    case 'zip':
      return 'application/zip';
    case 'jar':
      return 'application/java-archive';
    case 'gz':
    case 'tgz':
      return 'application/gzip';
    case '7z':
      return 'application/x-7z-compressed';
    case 'rar':
      return 'application/vnd.rar';
    case 'apk':
      return 'application/vnd.android.package-archive';
    default:
      return 'application/octet-stream';
  }
}

function isAsciiDigit(code: number): boolean {
  return code >= 48 && code <= 57;
}

/**
 * Natural case-insensitive comparator ("file2" < "file10") with deterministic tie-breaker.
 * Exact port of Android `PathUtils.naturalCompare`.
 */
export function naturalCompare(a: string, b: string): number {
  if (a === b) return 0;
  let ia = 0;
  let ib = 0;
  const na = a.length;
  const nb = b.length;

  while (ia < na && ib < nb) {
    const ca = a.charCodeAt(ia);
    const cb = b.charCodeAt(ib);
    if (isAsciiDigit(ca) && isAsciiDigit(cb)) {
      const startA = ia;
      while (ia < na && isAsciiDigit(a.charCodeAt(ia))) ia++;
      const startB = ib;
      while (ib < nb && isAsciiDigit(b.charCodeAt(ib))) ib++;

      const numA = a.slice(startA, ia).replace(/^0+/, '');
      const numB = b.slice(startB, ib).replace(/^0+/, '');
      if (numA.length !== numB.length) {
        return numA.length - numB.length;
      }
      if (numA !== numB) {
        return numA < numB ? -1 : 1;
      }
      const lenDiff = ia - startA - (ib - startB);
      if (lenDiff !== 0) return lenDiff;
    } else {
      const la = a[ia]!.toLowerCase();
      const lb = b[ib]!.toLowerCase();
      if (la !== lb) return la < lb ? -1 : 1;
      ia++;
      ib++;
    }
  }
  if (ia < na) return 1;
  if (ib < nb) return -1;
  return a < b ? -1 : a > b ? 1 : 0;
}

/**
 * Exact port of Android `SortSpec.comparator()`.
 */
export function compareVfsNodes(a: VfsNodeDto, b: VfsNodeDto, sort: DirectorySortDto): number {
  if (sort.foldersFirst && a.isDirectory !== b.isDirectory) {
    return a.isDirectory ? -1 : 1;
  }
  let cmp = 0;
  switch (sort.by) {
    case 'NAME':
      cmp = naturalCompare(a.name, b.name);
      break;
    case 'SIZE': {
      if (a.isDirectory && b.isDirectory) {
        cmp = naturalCompare(a.name, b.name);
      } else {
        cmp = a.size - b.size;
        if (cmp === 0) cmp = naturalCompare(a.name, b.name);
      }
      break;
    }
    case 'DATE':
      cmp = a.lastModifiedMs - b.lastModifiedMs;
      if (cmp === 0) cmp = naturalCompare(a.name, b.name);
      break;
    case 'TYPE': {
      const extA = a.isDirectory ? '' : extensionOf(a.name);
      const extB = b.isDirectory ? '' : extensionOf(b.name);
      cmp = extA < extB ? -1 : extA > extB ? 1 : 0;
      if (cmp === 0) cmp = naturalCompare(a.name, b.name);
      break;
    }
  }
  return sort.ascending ? cmp : -cmp;
}

export function sortVfsNodes(nodes: readonly VfsNodeDto[], sort: DirectorySortDto): VfsNodeDto[] {
  return [...nodes].sort((a, b) => compareVfsNodes(a, b, sort));
}

// ============================================================================
// Canonical VfsPathString Parsing, Ancestor / Descendant & Breadcrumbs
// ============================================================================

export type ParsedVfsPath =
  | { scheme: 'file'; path: string }
  | { scheme: 'saf'; treeUri: string; documentId: string }
  | { scheme: 'ext'; mountId: string; path: string }
  | { scheme: 'ftp' | 'gdrive' | 'icloud'; serverId: string; path: string }
  | { scheme: 'ph'; localId: string };

export function parseVfsPath(raw: VfsPathString): ParsedVfsPath | null {
  if (raw.startsWith('file://')) {
    return { scheme: 'file', path: normalizePosixPath(raw.slice('file://'.length)) };
  }
  if (raw.startsWith('saf:')) {
    const body = raw.slice('saf:'.length);
    const hash = body.indexOf('#');
    if (hash < 0) return { scheme: 'saf', treeUri: body, documentId: '' };
    return { scheme: 'saf', treeUri: body.slice(0, hash), documentId: body.slice(hash + 1) };
  }
  if (raw.startsWith('ext:')) {
    const body = raw.slice('ext:'.length);
    const slash = body.indexOf('/');
    if (slash < 0) return { scheme: 'ext', mountId: body, path: '/' };
    return {
      scheme: 'ext',
      mountId: body.slice(0, slash),
      path: normalizePosixPath(body.slice(slash)),
    };
  }
  for (const scheme of ['ftp', 'gdrive', 'icloud'] as const) {
    const prefix = `${scheme}://`;
    if (raw.startsWith(prefix)) {
      const rest = raw.slice(prefix.length);
      const slash = rest.indexOf('/');
      if (slash < 0) return { scheme, serverId: rest, path: '/' };
      return {
        scheme,
        serverId: rest.slice(0, slash),
        path: normalizePosixPath(rest.slice(slash)),
      };
    }
  }
  if (raw.startsWith('ph:')) {
    return { scheme: 'ph', localId: raw.slice('ph:'.length) };
  }
  return null;
}

export function joinVfsChild(dirPath: VfsPathString, childName: string): VfsPathString {
  const parsed = parseVfsPath(dirPath);
  if (!parsed) return `${dirPath.replace(/\/+$/, '')}/${childName}`;
  switch (parsed.scheme) {
    case 'file': {
      const joined = parsed.path === '/' ? `/${childName}` : `${parsed.path}/${childName}`;
      return `file://${normalizePosixPath(joined)}`;
    }
    case 'saf': {
      const base = parsed.documentId;
      const nextDoc =
        !base || base === '/'
          ? childName
          : base.endsWith(':')
            ? `${base}${childName}`
            : `${base.replace(/\/+$/, '')}/${childName}`;
      return `saf:${parsed.treeUri}#${nextDoc}`;
    }
    case 'ext': {
      const joined = parsed.path === '/' ? `/${childName}` : `${parsed.path}/${childName}`;
      return `ext:${parsed.mountId}${normalizePosixPath(joined)}`;
    }
    case 'ftp':
    case 'gdrive':
    case 'icloud': {
      const joined = parsed.path === '/' ? `/${childName}` : `${parsed.path}/${childName}`;
      return `${parsed.scheme}://${parsed.serverId}${normalizePosixPath(joined)}`;
    }
    case 'ph':
      return `ph:${parsed.localId}/${childName}`;
  }
}

export function parentOfVfsPath(raw: VfsPathString): VfsPathString | null {
  const parsed = parseVfsPath(raw);
  if (!parsed) return null;
  switch (parsed.scheme) {
    case 'file': {
      if (parsed.path === '/') return null;
      const idx = parsed.path.lastIndexOf('/');
      const parent = idx <= 0 ? '/' : parsed.path.slice(0, idx);
      return `file://${parent}`;
    }
    case 'saf': {
      const doc = parsed.documentId;
      if (!doc || doc === '/' || doc.endsWith(':')) return null;
      const slash = doc.lastIndexOf('/');
      if (slash >= 0) {
        return `saf:${parsed.treeUri}#${doc.slice(0, slash)}`;
      }
      const colon = doc.indexOf(':');
      if (colon >= 0 && colon < doc.length - 1) {
        return `saf:${parsed.treeUri}#${doc.slice(0, colon + 1)}`;
      }
      return null;
    }
    case 'ext': {
      if (parsed.path === '/') return null;
      const idx = parsed.path.lastIndexOf('/');
      const parent = idx <= 0 ? '/' : parsed.path.slice(0, idx);
      return `ext:${parsed.mountId}${parent}`;
    }
    case 'ftp':
    case 'gdrive':
    case 'icloud': {
      if (parsed.path === '/') return null;
      const idx = parsed.path.lastIndexOf('/');
      const parent = idx <= 0 ? '/' : parsed.path.slice(0, idx);
      return `${parsed.scheme}://${parsed.serverId}${parent}`;
    }
    case 'ph':
      return null;
  }
}

export function displayNameOfVfsPath(raw: VfsPathString): string {
  const parsed = parseVfsPath(raw);
  if (!parsed) return raw;
  switch (parsed.scheme) {
    case 'file':
    case 'ext':
    case 'ftp':
    case 'gdrive':
    case 'icloud': {
      if (parsed.path === '/') {
        if (parsed.scheme === 'file') return '/';
        if (parsed.scheme === 'ext') return parsed.mountId;
        return parsed.serverId;
      }
      const parts = parsed.path.split('/').filter(Boolean);
      return parts[parts.length - 1] ?? '/';
    }
    case 'saf': {
      const doc = parsed.documentId;
      if (!doc) return 'External';
      const cleaned = doc.replace(/\/+$/, '');
      const slash = cleaned.lastIndexOf('/');
      if (slash >= 0) return cleaned.slice(slash + 1);
      const colon = cleaned.lastIndexOf(':');
      return colon >= 0 && colon < cleaned.length - 1 ? cleaned.slice(colon + 1) : cleaned;
    }
    case 'ph':
      return parsed.localId;
  }
}

export function isStrictDescendantPath(ancestor: VfsPathString, candidate: VfsPathString): boolean {
  const a = parseVfsPath(ancestor);
  const c = parseVfsPath(candidate);
  if (!a || !c || a.scheme !== c.scheme) return false;
  switch (a.scheme) {
    case 'file': {
      const cp = (c as Extract<ParsedVfsPath, { scheme: 'file' }>).path;
      if (a.path === cp) return false;
      return a.path === '/' ? cp.startsWith('/') && cp !== '/' : cp.startsWith(`${a.path}/`);
    }
    case 'saf': {
      const cs = c as Extract<ParsedVfsPath, { scheme: 'saf' }>;
      if (a.treeUri !== cs.treeUri) return false;
      if (a.documentId === cs.documentId) return false;
      if (!a.documentId || a.documentId === '/') return cs.documentId.length > 0 && cs.documentId !== '/';
      if (a.documentId.endsWith(':')) {
        return cs.documentId.startsWith(a.documentId) && cs.documentId.length > a.documentId.length;
      }
      const prefix = `${a.documentId.replace(/\/+$/, '')}/`;
      return cs.documentId.startsWith(prefix);
    }
    case 'ext': {
      const ce = c as Extract<ParsedVfsPath, { scheme: 'ext' }>;
      if (a.mountId !== ce.mountId || a.path === ce.path) return false;
      return a.path === '/' ? ce.path.startsWith('/') && ce.path !== '/' : ce.path.startsWith(`${a.path}/`);
    }
    case 'ftp':
    case 'gdrive':
    case 'icloud': {
      const cr = c as Extract<ParsedVfsPath, { scheme: 'ftp' | 'gdrive' | 'icloud' }>;
      if (a.serverId !== cr.serverId || a.path === cr.path) return false;
      return a.path === '/' ? cr.path.startsWith('/') && cr.path !== '/' : cr.path.startsWith(`${a.path}/`);
    }
    case 'ph':
      return false;
  }
}

export function isSameOrDescendantPath(ancestor: VfsPathString, candidate: VfsPathString): boolean {
  if (ancestor === candidate) return true;
  const a = parseVfsPath(ancestor);
  const c = parseVfsPath(candidate);
  if (a && c && a.scheme === c.scheme) {
    if (a.scheme === 'file' && (c as typeof a).path === a.path) return true;
    if (a.scheme === 'ext' && (c as typeof a).mountId === a.mountId && (c as typeof a).path === a.path) {
      return true;
    }
    if (
      (a.scheme === 'ftp' || a.scheme === 'gdrive' || a.scheme === 'icloud') &&
      (c as typeof a).serverId === a.serverId &&
      (c as typeof a).path === a.path
    ) {
      return true;
    }
  }
  return isStrictDescendantPath(ancestor, candidate);
}

export interface BreadcrumbSegment {
  readonly label: string;
  readonly path: VfsPathString;
}

export function buildBreadcrumbs(
  currentDir: VfsPathString,
  rootBase?: VfsPathString | null,
  rootLabel?: string | null,
): BreadcrumbSegment[] {
  const effectiveRoot = rootBase && isSameOrDescendantPath(rootBase, currentDir) ? rootBase : null;
  const segments: BreadcrumbSegment[] = [];
  let cursor: VfsPathString | null = currentDir;
  let guard = 0;

  while (cursor && guard < 64) {
    guard++;
    if (effectiveRoot && cursor === effectiveRoot) {
      segments.push({ label: rootLabel || displayNameOfVfsPath(cursor), path: cursor });
      break;
    }
    segments.push({ label: displayNameOfVfsPath(cursor), path: cursor });
    const parent = parentOfVfsPath(cursor);
    if (!parent || parent === cursor) break;
    if (effectiveRoot && !isSameOrDescendantPath(effectiveRoot, parent)) {
      segments.push({ label: rootLabel || displayNameOfVfsPath(effectiveRoot), path: effectiveRoot });
      break;
    }
    cursor = parent;
  }

  return segments.reverse();
}

// ============================================================================
// TransferTargetValidator (exact port of Android TransferTargetValidator.kt)
// ============================================================================

export type TargetValidationResult =
  | { allowed: true; reason: 'ALLOWED' }
  | { allowed: false; reason: 'SAME_DIRECTORY' }
  | { allowed: false; reason: 'INSIDE_SOURCE' }
  | { allowed: false; reason: 'READ_ONLY_TARGET' }
  | { allowed: false; reason: 'TARGET_UNAVAILABLE'; detail?: string };

export function validateTransferTarget(opts: {
  items: readonly VfsPathString[];
  mode: 'COPY' | 'MOVE';
  target: VfsPathString;
  targetNode: Pick<VfsNodeDto, 'isDirectory' | 'canWrite'> | null;
}): TargetValidationResult {
  const { items, target, targetNode } = opts;
  if (!targetNode) {
    return { allowed: false, reason: 'TARGET_UNAVAILABLE', detail: 'Unavailable or unmounted' };
  }
  if (!targetNode.isDirectory) {
    return { allowed: false, reason: 'TARGET_UNAVAILABLE', detail: 'Not a folder' };
  }
  if (!targetNode.canWrite) {
    return { allowed: false, reason: 'READ_ONLY_TARGET' };
  }
  if (items.length === 0) {
    return { allowed: true, reason: 'ALLOWED' };
  }

  for (const src of items) {
    if (isSameOrDescendantPath(src, target)) {
      return { allowed: false, reason: 'INSIDE_SOURCE' };
    }
  }

  const allInSameParent = items.every((src) => parentOfVfsPath(src) === target);
  if (allInSameParent) {
    return { allowed: false, reason: 'SAME_DIRECTORY' };
  }

  return { allowed: true, reason: 'ALLOWED' };
}

// ============================================================================
// NearbyStatusCopy (1:1 port of Android NearbyStatusCopy.kt)
// ============================================================================

export type NearbyAccessIssue = 'PERMISSIONS' | 'BLUETOOTH_OFF' | 'LOCATION_OFF';

export interface NearbyHeaderStatus {
  readonly text: string;
  readonly bluetooth: boolean;
}

export const NEARBY_COPY_EN = {
  HOTSPOT_DIRECT_LABEL: 'Hotspot Direct',
  SCAN_QR_LABEL: 'Scan QR',
  HOTSPOT_DIRECT_SUBTITLE: 'Create a temporary local hotspot for fast offline transfer',
  SHOW_QR_INSTEAD: 'Show QR instead',
  DISCOVERABLE_LABEL: 'Discoverable',
  TRANSFER_EMPTY_DISCOVERABLE:
    'Looking for nearby devices over Bluetooth, Wi-Fi and Nearby P2P… Open Files on the other phone — no QR or password needed.',
  TRANSFER_EMPTY_HIDDEN:
    'Turn on Discoverable above so nearby devices can find and send files to this device.',
  ADD_PEER_PLACEHOLDER: 'IP address or URL (e.g. 192.168.1.42:8080)',
  NEARBY_FOOTER:
    'Send files from Browse → Select → Send. While Discoverable is on, nearby devices can find this phone over Bluetooth or Wi-Fi. Incoming transfers land in Received/.',
  FILE_SERVER_TITLE: 'HTTP & FTP Server',
  FILE_SERVER_RUNNING: 'Running',
  FILE_SERVER_FOOTER:
    'Open the HTTP address in any browser to upload or download files. Use the FTP address with Finder, Windows Explorer or FileZilla.',
  NEARBY_HINT_PERMISSIONS: 'Allow Bluetooth & Nearby Wi-Fi for QR-free nearby transfer',
  NEARBY_HINT_BT_OFF: 'Turn on Bluetooth for QR-free nearby discovery',
  NEARBY_HINT_LOCATION_OFF: 'Turn on Location for Bluetooth & hotspot discovery',
  ALLOW: 'Allow',
  TURN_ON: 'Turn on',
  SETTINGS_LABEL: 'Settings',
  NEARBY_HEADER_RO: 'Read-only on',
  NEARBY_HEADER_BT_WIFI: 'Bluetooth + Wi-Fi ready',
  NEARBY_HEADER_BT_NO_QR: 'Bluetooth ready · No QR',
  NEARBY_HEADER_WIFI: 'Wi-Fi ready',
  NEARBY_HEADER_START_HTTP: 'Start HTTP Share to be discoverable',
  NEARBY_EMPTY_READY_SEND:
    'No devices found yet — open Files on the other phone to discover via Bluetooth (no QR needed) or connect over shared Wi-Fi.',
  NEARBY_EMPTY_READY_TAB:
    'No devices yet — open Files on the other phone to discover via Bluetooth (no QR or shared Wi-Fi needed), or start HTTP Share for LAN.',
  NEARBY_EMPTY_UNSUPPORTED_SEND:
    'No devices found on local Wi-Fi — start HTTP Share on the receiving phone or add by address.',
  NEARBY_EMPTY_UNSUPPORTED_TAB:
    'Bluetooth discovery unavailable — start HTTP Share for LAN discovery or use Hotspot Direct.',
  NEARBY_EMPTY_OTHER_SEND:
    'No devices found yet — enable Bluetooth for automatic discovery or join the same Wi-Fi network.',
  NEARBY_EMPTY_OTHER_TAB:
    'No devices yet — enable Bluetooth for QR-free discovery, or start HTTP Share on shared Wi-Fi.',
  NEARBY_SEARCHING_LAN: 'Scanning local network…',
  NEARBY_SEARCHING_BT_WIFI: 'Searching via Bluetooth & Wi-Fi…',
  NEARBY_SEARCHING_DEFAULT: 'Searching for nearby devices…',
} as const;

export function nearbyAccessIssue(opts: {
  hasBleHardware: boolean;
  hasAllNearbyPermissions: boolean;
  bluetoothOn: boolean;
  needsLocationServices: boolean;
}): NearbyAccessIssue | null {
  if (!opts.hasBleHardware) return null;
  if (!opts.hasAllNearbyPermissions) return 'PERMISSIONS';
  if (!opts.bluetoothOn) return 'BLUETOOTH_OFF';
  if (opts.needsLocationServices) return 'LOCATION_OFF';
  return null;
}

export function nearbyIssueHint(issue: NearbyAccessIssue): string {
  switch (issue) {
    case 'PERMISSIONS':
      return NEARBY_COPY_EN.NEARBY_HINT_PERMISSIONS;
    case 'BLUETOOTH_OFF':
      return NEARBY_COPY_EN.NEARBY_HINT_BT_OFF;
    case 'LOCATION_OFF':
      return NEARBY_COPY_EN.NEARBY_HINT_LOCATION_OFF;
  }
}

export function nearbyIssueActionLabel(issue: NearbyAccessIssue): string {
  switch (issue) {
    case 'PERMISSIONS':
      return NEARBY_COPY_EN.ALLOW;
    case 'BLUETOOTH_OFF':
      return NEARBY_COPY_EN.TURN_ON;
    case 'LOCATION_OFF':
      return NEARBY_COPY_EN.SETTINGS_LABEL;
  }
}

export function nearbyHeaderStatus(
  ble: BleAvailability,
  httpRunning: boolean,
  readOnly: boolean,
): NearbyHeaderStatus | null {
  if (readOnly) {
    return { text: NEARBY_COPY_EN.NEARBY_HEADER_RO, bluetooth: false };
  }
  if (ble === 'READY') {
    return {
      text: httpRunning ? NEARBY_COPY_EN.NEARBY_HEADER_BT_WIFI : NEARBY_COPY_EN.NEARBY_HEADER_BT_NO_QR,
      bluetooth: true,
    };
  }
  if (httpRunning) {
    return { text: NEARBY_COPY_EN.NEARBY_HEADER_WIFI, bluetooth: false };
  }
  if (ble === 'UNSUPPORTED') {
    return { text: NEARBY_COPY_EN.NEARBY_HEADER_START_HTTP, bluetooth: false };
  }
  return null;
}

export function nearbyEmptyState(ble: BleAvailability, forSendSheet: boolean): string {
  if (ble === 'READY') {
    return forSendSheet ? NEARBY_COPY_EN.NEARBY_EMPTY_READY_SEND : NEARBY_COPY_EN.NEARBY_EMPTY_READY_TAB;
  }
  if (ble === 'UNSUPPORTED') {
    return forSendSheet
      ? NEARBY_COPY_EN.NEARBY_EMPTY_UNSUPPORTED_SEND
      : NEARBY_COPY_EN.NEARBY_EMPTY_UNSUPPORTED_TAB;
  }
  return forSendSheet ? NEARBY_COPY_EN.NEARBY_EMPTY_OTHER_SEND : NEARBY_COPY_EN.NEARBY_EMPTY_OTHER_TAB;
}

export function nearbySearchingLabel(ble: BleAvailability, lanScanRunning: boolean): string {
  if (lanScanRunning) return NEARBY_COPY_EN.NEARBY_SEARCHING_LAN;
  if (ble === 'READY') return NEARBY_COPY_EN.NEARBY_SEARCHING_BT_WIFI;
  return NEARBY_COPY_EN.NEARBY_SEARCHING_DEFAULT;
}

export function transferEmptyState(discoverable: boolean): string {
  return discoverable
    ? NEARBY_COPY_EN.TRANSFER_EMPTY_DISCOVERABLE
    : NEARBY_COPY_EN.TRANSFER_EMPTY_HIDDEN;
}

export function conflictPolicyDefaultLabel(policy: ConflictPolicy): string {
  switch (policy) {
    case 'RENAME':
      return 'Rename';
    case 'OVERWRITE':
      return 'Overwrite';
    case 'SKIP':
      return 'Skip';
  }
}
