/**
 * Pure-TypeScript, zero-dependency ISO/IEC 18004 QR Code (Model 2) encoder and
 * `QrMatrixDto` decoder/SVG-path helper.
 *
 * 1:1 port of Android `QrCodeGenerator.kt`: encodes UTF-8 strings in Byte mode
 * (`0100`) with Reed-Solomon error correction across Versions 1..10 (21x21 up to
 * 57x57 modules, supporting up to 213 bytes at EC Level M and 271 bytes at EC Level L).
 */

import type { QrMatrixDto } from './contracts.js';

export type QrEccLevel = 'L' | 'M';

export interface QrMatrix {
  readonly size: number;
  readonly version: number;
  readonly eccLevel: QrEccLevel;
  readonly mask: number;
  readonly modules: readonly (readonly boolean[])[];
}

export const QR_MIN_VERSION = 1;
export const QR_MAX_VERSION = 10;

const FORMAT_BITS: Record<QrEccLevel, number> = {
  L: 0b01,
  M: 0b00,
};

// ISO/IEC 18004 Table 9 — EC codewords per block for Versions 1..10 (index 0 unused)
const EC_CODEWORDS_PER_BLOCK_L = [0, 7, 10, 15, 20, 26, 18, 20, 24, 30, 18] as const;
const NUM_BLOCKS_L = [0, 1, 1, 1, 1, 1, 2, 2, 2, 2, 4] as const;

const EC_CODEWORDS_PER_BLOCK_M = [0, 10, 16, 26, 18, 24, 16, 18, 22, 22, 26] as const;
const NUM_BLOCKS_M = [0, 1, 1, 1, 2, 2, 4, 4, 4, 5, 5] as const;

// ISO/IEC 18004 Annex E Table E.1 — Alignment pattern center coordinates for Versions 1..10
const ALIGNMENT_COORDS: readonly (readonly number[])[] = [
  [],
  [],
  [6, 18],
  [6, 22],
  [6, 26],
  [6, 30],
  [6, 34],
  [6, 22, 38],
  [6, 24, 42],
  [6, 26, 46],
  [6, 28, 50],
];

export function qrDimensionForVersion(version: number): number {
  return 17 + 4 * version;
}

export function qrCharCountBits(version: number): number {
  return version <= 9 ? 8 : 16;
}

export function qrEcCodewordsPerBlock(version: number, ecc: QrEccLevel): number {
  return (ecc === 'L' ? EC_CODEWORDS_PER_BLOCK_L[version] : EC_CODEWORDS_PER_BLOCK_M[version]) ?? 0;
}

export function qrNumBlocks(version: number, ecc: QrEccLevel): number {
  return (ecc === 'L' ? NUM_BLOCKS_L[version] : NUM_BLOCKS_M[version]) ?? 1;
}

export function qrGetNumRawDataModules(version: number): number {
  const size = qrDimensionForVersion(version);
  let result = size * size;
  // 3 finder patterns + separators (8x8 each = 192) + format info + dark module (31) - timing lines
  result -= 3 * 64;
  result -= 2 * (size - 16);
  result -= 31;

  const alignCount = (ALIGNMENT_COORDS[version] ?? []).length;
  if (alignCount > 0) {
    const numAlignBoxes = alignCount * alignCount - 3;
    result -= numAlignBoxes * 25;
    if (alignCount > 2) {
      result += 2 * (alignCount - 2) * 5;
    }
  }
  if (version >= 7) {
    result -= 36;
  }
  return result;
}

export function qrGetNumDataCodewords(version: number, ecc: QrEccLevel): number {
  const totalCodewords = Math.floor(qrGetNumRawDataModules(version) / 8);
  return totalCodewords - qrEcCodewordsPerBlock(version, ecc) * qrNumBlocks(version, ecc);
}

export function qrComputeFormatBits(ecc: QrEccLevel, mask: number): number {
  const data = (FORMAT_BITS[ecc] << 3) | mask;
  let rem = data;
  for (let i = 0; i < 10; i++) {
    rem = (rem << 1) ^ ((rem >>> 9) * 0x537);
  }
  return ((data << 10) | rem) ^ 0x5412;
}

export function qrMaskBit(mask: number, x: number, y: number): boolean {
  switch (mask) {
    case 0:
      return (y + x) % 2 === 0;
    case 1:
      return y % 2 === 0;
    case 2:
      return x % 3 === 0;
    case 3:
      return (y + x) % 3 === 0;
    case 4:
      return (Math.floor(y / 2) + Math.floor(x / 3)) % 2 === 0;
    case 5:
      return ((y * x) % 2) + ((y * x) % 3) === 0;
    case 6:
      return (((y * x) % 2) + ((y * x) % 3)) % 2 === 0;
    case 7:
      return (((y + x) % 2) + ((y * x) % 3)) % 2 === 0;
    default:
      throw new Error(`Invalid QR mask ${mask}`);
  }
}

export function qrGfMultiply(x: number, y: number): number {
  let z = 0;
  for (let i = 7; i >= 0; i--) {
    z = (z << 1) ^ ((z >>> 7) * 0x11d);
    z ^= ((y >>> i) & 1) * x;
  }
  return z & 0xff;
}

export function qrComputeReedSolomonDivisor(degree: number): Uint8Array {
  const result = new Uint8Array(degree);
  result[degree - 1] = 1;
  let root = 1;
  for (let i = 0; i < degree; i++) {
    for (let j = 0; j < degree; j++) {
      result[j] = qrGfMultiply(result[j] ?? 0, root);
      if (j + 1 < degree) {
        result[j] = (result[j] ?? 0) ^ (result[j + 1] ?? 0);
      }
    }
    root = qrGfMultiply(root, 0x02);
  }
  return result;
}

export function qrComputeReedSolomonRemainder(data: Uint8Array, divisor: Uint8Array): Uint8Array {
  const result = new Uint8Array(divisor.length);
  for (let i = 0; i < data.length; i++) {
    const b = data[i] ?? 0;
    const factor = (b ^ (result[0] ?? 0)) & 0xff;
    result.copyWithin(0, 1);
    result[result.length - 1] = 0;
    for (let j = 0; j < divisor.length; j++) {
      result[j] = (result[j] ?? 0) ^ qrGfMultiply(divisor[j] ?? 0, factor);
    }
  }
  return result;
}

class BitBuffer {
  private readonly bytes: Uint8Array;
  public bitLength = 0;

  constructor(capacityBits: number) {
    this.bytes = new Uint8Array(Math.ceil(capacityBits / 8));
  }

  appendBits(value: number, numBits: number): void {
    for (let i = numBits - 1; i >= 0; i--) {
      const bit = (value >>> i) & 1;
      if (bit !== 0) {
        const idx = this.bitLength >>> 3;
        this.bytes[idx] = (this.bytes[idx] ?? 0) | (1 << (7 - (this.bitLength & 7)));
      }
      this.bitLength++;
    }
  }

  toUint8Array(): Uint8Array {
    return this.bytes.slice(0, Math.ceil(this.bitLength / 8));
  }
}

function buildDataCodewords(data: Uint8Array, version: number, ecc: QrEccLevel): Uint8Array {
  const dataCapacityBytes = qrGetNumDataCodewords(version, ecc);
  const capacityBits = dataCapacityBytes * 8;
  const bitBuf = new BitBuffer(capacityBits);

  // Byte mode indicator: 0100
  bitBuf.appendBits(0b0100, 4);
  bitBuf.appendBits(data.length, qrCharCountBits(version));
  for (let i = 0; i < data.length; i++) {
    bitBuf.appendBits((data[i] ?? 0) & 0xff, 8);
  }

  // Terminator (up to 4 zero bits)
  const terminatorBits = Math.min(4, capacityBits - bitBuf.bitLength);
  bitBuf.appendBits(0, terminatorBits);

  // Pad to byte boundary
  const remBits = (8 - (bitBuf.bitLength % 8)) % 8;
  bitBuf.appendBits(0, remBits);

  // Pad bytes 0xEC, 0x11 alternating
  let padToggle = true;
  while (bitBuf.bitLength < capacityBits) {
    bitBuf.appendBits(padToggle ? 0xec : 0x11, 8);
    padToggle = !padToggle;
  }

  return bitBuf.toUint8Array();
}

function addEccAndInterleave(data: Uint8Array, version: number, ecc: QrEccLevel): Uint8Array {
  const totalCodewords = Math.floor(qrGetNumRawDataModules(version) / 8);
  const blocksCount = qrNumBlocks(version, ecc);
  const blockEcLen = qrEcCodewordsPerBlock(version, ecc);

  const numShortBlocks = blocksCount - (totalCodewords % blocksCount);
  const shortBlockLen = Math.floor(totalCodewords / blocksCount);
  const shortDataLen = shortBlockLen - blockEcLen;

  const rsDivisor = qrComputeReedSolomonDivisor(blockEcLen);
  const dataBlocks: Uint8Array[] = [];
  const ecBlocks: Uint8Array[] = [];

  let offset = 0;
  for (let b = 0; b < blocksCount; b++) {
    const dataLen = shortDataLen + (b < numShortBlocks ? 0 : 1);
    const blockData = data.slice(offset, offset + dataLen);
    offset += dataLen;
    dataBlocks.push(blockData);
    ecBlocks.push(qrComputeReedSolomonRemainder(blockData, rsDivisor));
  }
  if (offset !== data.length) {
    throw new Error(`Consumed ${offset} of ${data.length} data codewords`);
  }

  const out = new Uint8Array(totalCodewords);
  let pos = 0;
  const maxDataLen = shortDataLen + (numShortBlocks < blocksCount ? 1 : 0);
  for (let col = 0; col < maxDataLen; col++) {
    for (let b = 0; b < blocksCount; b++) {
      const blk = dataBlocks[b]!;
      if (col < blk.length) {
        out[pos++] = blk[col] ?? 0;
      }
    }
  }
  for (let col = 0; col < blockEcLen; col++) {
    for (let b = 0; b < blocksCount; b++) {
      out[pos++] = ecBlocks[b]?.[col] ?? 0;
    }
  }
  if (pos !== totalCodewords) {
    throw new Error(`Interleaved ${pos} of ${totalCodewords} codewords`);
  }
  return out;
}

function drawFormatBits(
  ecc: QrEccLevel,
  mask: number,
  size: number,
  modules: boolean[][],
  isFunction: boolean[][] | null,
): void {
  const bits = qrComputeFormatBits(ecc, mask);
  const put = (x: number, y: number, isDark: boolean) => {
    modules[y]![x] = isDark;
    if (isFunction) isFunction[y]![x] = true;
  };
  const bit = (i: number): boolean => ((bits >>> i) & 1) !== 0;

  // Copy 1: around top-left finder
  for (let i = 0; i <= 5; i++) put(8, i, bit(i));
  put(8, 7, bit(6));
  put(8, 8, bit(7));
  put(7, 8, bit(8));
  for (let i = 9; i <= 14; i++) put(14 - i, 8, bit(i));

  // Copy 2: top-right horizontal + bottom-left vertical
  for (let i = 0; i <= 7; i++) put(size - 1 - i, 8, bit(i));
  for (let i = 8; i <= 14; i++) put(8, size - 15 + i, bit(i));

  // Always-dark module
  put(8, size - 8, true);
}

function drawFunctionPatterns(
  version: number,
  size: number,
  ecc: QrEccLevel,
  modules: boolean[][],
  isFunction: boolean[][],
): void {
  const setFunc = (x: number, y: number, isDark: boolean) => {
    modules[y]![x] = isDark;
    isFunction[y]![x] = true;
  };

  // Timing patterns
  for (let i = 0; i < size; i++) {
    setFunc(6, i, i % 2 === 0);
    setFunc(i, 6, i % 2 === 0);
  }

  // 3 Finder patterns + 1-module white separators
  const drawFinder = (cx: number, cy: number) => {
    for (let dy = -4; dy <= 4; dy++) {
      for (let dx = -4; dx <= 4; dx++) {
        const xx = cx + dx;
        const yy = cy + dy;
        if (xx >= 0 && xx < size && yy >= 0 && yy < size) {
          const dist = Math.max(Math.abs(dx), Math.abs(dy));
          setFunc(xx, yy, dist !== 2 && dist !== 4);
        }
      }
    }
  };
  drawFinder(3, 3);
  drawFinder(size - 4, 3);
  drawFinder(3, size - 4);

  // Alignment patterns
  const coords = ALIGNMENT_COORDS[version] ?? [];
  const nCoords = coords.length;
  for (let i = 0; i < nCoords; i++) {
    for (let j = 0; j < nCoords; j++) {
      const overlapsFinder =
        (i === 0 && j === 0) ||
        (i === 0 && j === nCoords - 1) ||
        (i === nCoords - 1 && j === 0);
      if (overlapsFinder) continue;
      const cx = coords[i]!;
      const cy = coords[j]!;
      for (let dy = -2; dy <= 2; dy++) {
        for (let dx = -2; dx <= 2; dx++) {
          const dist = Math.max(Math.abs(dx), Math.abs(dy));
          setFunc(cx + dx, cy + dy, dist !== 1);
        }
      }
    }
  }

  // Reserve Format Information & Dark Module
  drawFormatBits(ecc, 0, size, modules, isFunction);

  // Version Information (for version >= 7)
  if (version >= 7) {
    let rem = version;
    for (let i = 0; i < 12; i++) {
      rem = (rem << 1) ^ ((rem >>> 11) * 0x1f25);
    }
    const bits = (version << 12) | rem;
    for (let i = 0; i < 18; i++) {
      const bit = ((bits >>> i) & 1) !== 0;
      const a = size - 11 + (i % 3);
      const b = Math.floor(i / 3);
      setFunc(a, b, bit);
      setFunc(b, a, bit);
    }
  }
}

function drawCodewords(
  codewords: Uint8Array,
  size: number,
  modules: boolean[][],
  isFunction: boolean[][],
): void {
  let bitIdx = 0;
  const totalBits = codewords.length * 8;
  let right = size - 1;
  let upward = true;
  while (right >= 1) {
    if (right === 6) right = 5;
    for (let step = 0; step < size; step++) {
      const y = upward ? size - 1 - step : step;
      for (let dx = 0; dx <= 1; dx++) {
        const x = right - dx;
        if (!isFunction[y]![x]) {
          const isDark =
            bitIdx < totalBits
              ? (((codewords[bitIdx >>> 3] ?? 0) >>> (7 - (bitIdx & 7))) & 1) !== 0
              : false;
          modules[y]![x] = isDark;
          bitIdx++;
        }
      }
    }
    upward = !upward;
    right -= 2;
  }
}

function applyMask(
  mask: number,
  size: number,
  modules: boolean[][],
  isFunction: boolean[][],
): void {
  for (let y = 0; y < size; y++) {
    for (let x = 0; x < size; x++) {
      if (!isFunction[y]![x] && qrMaskBit(mask, x, y)) {
        modules[y]![x] = !modules[y]![x];
      }
    }
  }
}

function matchesFinderLikeRow(row: boolean[], start: number): boolean {
  const p1 =
    row[start] &&
    !row[start + 1] &&
    row[start + 2] &&
    row[start + 3] &&
    row[start + 4] &&
    !row[start + 5] &&
    row[start + 6] &&
    !row[start + 7] &&
    !row[start + 8] &&
    !row[start + 9] &&
    !row[start + 10];
  if (p1) return true;
  return Boolean(
    !row[start] &&
      !row[start + 1] &&
      !row[start + 2] &&
      !row[start + 3] &&
      row[start + 4] &&
      !row[start + 5] &&
      row[start + 6] &&
      row[start + 7] &&
      row[start + 8] &&
      !row[start + 9] &&
      row[start + 10],
  );
}

function matchesFinderLikeCol(grid: boolean[][], x: number, start: number): boolean {
  const p1 =
    grid[start]![x] &&
    !grid[start + 1]![x] &&
    grid[start + 2]![x] &&
    grid[start + 3]![x] &&
    grid[start + 4]![x] &&
    !grid[start + 5]![x] &&
    grid[start + 6]![x] &&
    !grid[start + 7]![x] &&
    !grid[start + 8]![x] &&
    !grid[start + 9]![x] &&
    !grid[start + 10]![x];
  if (p1) return true;
  return Boolean(
    !grid[start]![x] &&
      !grid[start + 1]![x] &&
      !grid[start + 2]![x] &&
      !grid[start + 3]![x] &&
      grid[start + 4]![x] &&
      !grid[start + 5]![x] &&
      grid[start + 6]![x] &&
      grid[start + 7]![x] &&
      grid[start + 8]![x] &&
      !grid[start + 9]![x] &&
      grid[start + 10]![x],
  );
}

function computePenalty(size: number, modules: boolean[][]): number {
  let score = 0;

  // Rule N1 & N3 along rows
  for (let y = 0; y < size; y++) {
    const row = modules[y]!;
    let runColor = false;
    let runLen = 0;
    for (let x = 0; x < size; x++) {
      const c = Boolean(row[x]);
      if (x === 0 || c !== runColor) {
        if (runLen >= 5) score += 3 + (runLen - 5);
        runColor = c;
        runLen = 1;
      } else {
        runLen++;
      }
    }
    if (runLen >= 5) score += 3 + (runLen - 5);
    for (let x = 0; x <= size - 11; x++) {
      if (matchesFinderLikeRow(row, x)) score += 40;
    }
  }

  // Rule N1 & N3 along columns
  for (let x = 0; x < size; x++) {
    let runColor = false;
    let runLen = 0;
    for (let y = 0; y < size; y++) {
      const c = Boolean(modules[y]![x]);
      if (y === 0 || c !== runColor) {
        if (runLen >= 5) score += 3 + (runLen - 5);
        runColor = c;
        runLen = 1;
      } else {
        runLen++;
      }
    }
    if (runLen >= 5) score += 3 + (runLen - 5);
    for (let y = 0; y <= size - 11; y++) {
      if (matchesFinderLikeCol(modules, x, y)) score += 40;
    }
  }

  // Rule N2: 2x2 same-color blocks
  for (let y = 0; y < size - 1; y++) {
    for (let x = 0; x < size - 1; x++) {
      const c = modules[y]![x];
      if (c === modules[y]![x + 1] && c === modules[y + 1]![x] && c === modules[y + 1]![x + 1]) {
        score += 3;
      }
    }
  }

  // Rule N4: dark/light module ratio
  let dark = 0;
  for (let y = 0; y < size; y++) {
    for (let x = 0; x < size; x++) {
      if (modules[y]![x]) dark++;
    }
  }
  const total = size * size;
  const k = Math.max(0, Math.floor((Math.abs(dark * 20 - total * 10) + total - 1) / total) - 1);
  score += k * 10;

  return score;
}

function buildBestMaskedMatrix(codewords: Uint8Array, version: number, ecc: QrEccLevel): QrMatrix {
  const size = qrDimensionForVersion(version);
  const baseModules: boolean[][] = Array.from({ length: size }, () =>
    Array<boolean>(size).fill(false),
  );
  const isFunction: boolean[][] = Array.from({ length: size }, () =>
    Array<boolean>(size).fill(false),
  );

  drawFunctionPatterns(version, size, ecc, baseModules, isFunction);
  drawCodewords(codewords, size, baseModules, isFunction);

  let bestMask = 0;
  let bestPenalty = Number.MAX_SAFE_INTEGER;
  let bestGrid: boolean[][] = baseModules;

  for (let mask = 0; mask <= 7; mask++) {
    const candidate = baseModules.map((row) => row.slice());
    applyMask(mask, size, candidate, isFunction);
    drawFormatBits(ecc, mask, size, candidate, null);
    const penalty = computePenalty(size, candidate);
    if (penalty < bestPenalty) {
      bestPenalty = penalty;
      bestMask = mask;
      bestGrid = candidate;
    }
  }

  return {
    size,
    version,
    eccLevel: ecc,
    mask: bestMask,
    modules: bestGrid,
  };
}

export function encodeQrBytes(data: Uint8Array, preferredEcc: QrEccLevel = 'M'): QrMatrix {
  const candidateLevels: QrEccLevel[] = preferredEcc === 'M' ? ['M', 'L'] : ['L'];

  let chosenVersion = -1;
  let chosenEcc: QrEccLevel = preferredEcc;
  outer: for (const ecc of candidateLevels) {
    for (let ver = QR_MIN_VERSION; ver <= QR_MAX_VERSION; ver++) {
      const capBits = qrGetNumDataCodewords(ver, ecc) * 8;
      const neededBits = 4 + qrCharCountBits(ver) + data.length * 8;
      if (neededBits <= capBits) {
        chosenVersion = ver;
        chosenEcc = ecc;
        break outer;
      }
    }
  }
  if (chosenVersion < QR_MIN_VERSION || chosenVersion > QR_MAX_VERSION) {
    throw new Error(
      `Payload too large for QR versions ${QR_MIN_VERSION}..${QR_MAX_VERSION} (${data.length} bytes)`,
    );
  }

  const dataCodewords = buildDataCodewords(data, chosenVersion, chosenEcc);
  const allCodewords = addEccAndInterleave(dataCodewords, chosenVersion, chosenEcc);
  return buildBestMaskedMatrix(allCodewords, chosenVersion, chosenEcc);
}

export function encodeQrText(text: string, preferredEcc: QrEccLevel = 'M'): QrMatrix {
  const bytes = new TextEncoder().encode(text);
  return encodeQrBytes(bytes, preferredEcc);
}

function bytesToBase64(bytes: Uint8Array): string {
  let binary = '';
  for (let i = 0; i < bytes.length; i++) {
    binary += String.fromCharCode(bytes[i] ?? 0);
  }
  return btoa(binary);
}

function base64ToBytes(base64: string): Uint8Array {
  const binary = atob(base64);
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    out[i] = binary.charCodeAt(i);
  }
  return out;
}

/** Packs a QR matrix into the bridge `QrMatrixDto` wire format (row-major MSB-first base64). */
export function packQrMatrixDto(matrix: Pick<QrMatrix, 'size' | 'modules'>): QrMatrixDto {
  const n = matrix.size;
  const totalBits = n * n;
  const bytes = new Uint8Array(Math.ceil(totalBits / 8));
  let bitIdx = 0;
  for (let y = 0; y < n; y++) {
    const row = matrix.modules[y];
    for (let x = 0; x < n; x++) {
      if (row?.[x]) {
        bytes[bitIdx >>> 3] = (bytes[bitIdx >>> 3] ?? 0) | (1 << (7 - (bitIdx & 7)));
      }
      bitIdx++;
    }
  }
  return {
    size: n,
    bitsBase64: bytesToBase64(bytes),
  };
}

/** Unpacks a bridge `QrMatrixDto` into a 2D boolean module grid (`[y][x]`). */
export function unpackQrMatrixDto(dto: QrMatrixDto): boolean[][] {
  const n = dto.size;
  if (!Number.isInteger(n) || n < 1 || n > 177) {
    throw new Error(`Invalid QrMatrixDto size: ${dto.size}`);
  }
  const bytes = base64ToBytes(dto.bitsBase64);
  const neededBytes = Math.ceil((n * n) / 8);
  if (bytes.length < neededBytes) {
    throw new Error(
      `Truncated QrMatrixDto bitmap: got ${bytes.length} bytes, expected >= ${neededBytes}`,
    );
  }
  const grid: boolean[][] = Array.from({ length: n }, () => Array<boolean>(n).fill(false));
  let bitIdx = 0;
  for (let y = 0; y < n; y++) {
    const row = grid[y]!;
    for (let x = 0; x < n; x++) {
      const byteVal = bytes[bitIdx >>> 3] ?? 0;
      row[x] = ((byteVal >>> (7 - (bitIdx & 7))) & 1) !== 0;
      bitIdx++;
    }
  }
  return grid;
}

export interface QrSvgGeometry {
  readonly viewBox: string;
  readonly viewBoxSize: number;
  readonly path: string;
  readonly moduleCount: number;
}

/**
 * Converts a 2D boolean QR module matrix into a single compact SVG `<path d="...">` string
 * (merging horizontal dark runs per row for tiny DOM trees and crisp integer coordinates).
 */
export function qrModulesToSvgGeometry(
  modules: readonly (readonly boolean[])[],
  quietZone = 4,
): QrSvgGeometry {
  const n = modules.length;
  const qz = Math.max(0, Math.floor(quietZone));
  const total = n + qz * 2;
  const parts: string[] = [];

  for (let y = 0; y < n; y++) {
    const row = modules[y];
    if (!row) continue;
    let x = 0;
    while (x < n) {
      if (!row[x]) {
        x++;
        continue;
      }
      const start = x;
      while (x < n && row[x]) {
        x++;
      }
      const runLen = x - start;
      parts.push(`M${start + qz} ${y + qz}h${runLen}v1h-${runLen}z`);
    }
  }

  return {
    viewBox: `0 0 ${total} ${total}`,
    viewBoxSize: total,
    path: parts.join(''),
    moduleCount: n,
  };
}

export function encodeTextToQrMatrixDto(text: string, preferredEcc: QrEccLevel = 'M'): QrMatrixDto {
  return packQrMatrixDto(encodeQrText(text, preferredEcc));
}
