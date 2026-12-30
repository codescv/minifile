import { describe, expect, it } from 'vitest';
import {
  encodeQrText,
  encodeTextToQrMatrixDto,
  packQrMatrixDto,
  qrCharCountBits,
  qrComputeReedSolomonDivisor,
  qrComputeReedSolomonRemainder,
  qrEcCodewordsPerBlock,
  qrGetNumDataCodewords,
  qrGfMultiply,
  qrMaskBit,
  qrModulesToSvgGeometry,
  qrNumBlocks,
  unpackQrMatrixDto,
  type QrEccLevel,
  type QrMatrix,
} from './qr-svg.js';

function assertFinderAndDarkModuleInvariants(qr: QrMatrix): void {
  const n = qr.size;
  const centers: ReadonlyArray<readonly [number, number]> = [
    [3, 3],
    [n - 4, 3],
    [3, n - 4],
  ];
  for (const [cx, cy] of centers) {
    expect(qr.modules[cy]?.[cx]).toBe(true);
    for (let dy = -3; dy <= 3; dy++) {
      for (let dx = -3; dx <= 3; dx++) {
        const dist = Math.max(Math.abs(dx), Math.abs(dy));
        expect(qr.modules[cy + dy]?.[cx + dx]).toBe(dist !== 2);
      }
    }
  }
  for (let i = 0; i <= 7; i++) {
    expect(qr.modules[7]?.[i]).toBe(false);
    expect(qr.modules[i]?.[7]).toBe(false);
  }
  expect(qr.modules[4 * qr.version + 9]?.[8]).toBe(true);
}

/**
 * Independent ISO/IEC 18004 matrix extractor + BCH format verifier + Reed-Solomon syndrome
 * verifier + Byte-mode stream decoder (1:1 port of Android `QrCodeGeneratorTest.kt`).
 */
function decodeMatrixAndVerifyReedSolomon(qr: QrMatrix): string {
  const n = qr.size;
  const version = (n - 17) / 4;
  const at = (x: number, y: number): boolean => Boolean(qr.modules[y]?.[x]);

  // 1. Read both 15-bit Format Information copies and verify BCH(15, 5)
  let fmtCopy1 = 0;
  for (let i = 0; i <= 5; i++) if (at(8, i)) fmtCopy1 |= 1 << i;
  if (at(8, 7)) fmtCopy1 |= 1 << 6;
  if (at(8, 8)) fmtCopy1 |= 1 << 7;
  if (at(7, 8)) fmtCopy1 |= 1 << 8;
  for (let i = 9; i <= 14; i++) if (at(14 - i, 8)) fmtCopy1 |= 1 << i;

  let fmtCopy2 = 0;
  for (let i = 0; i <= 7; i++) if (at(n - 1 - i, 8)) fmtCopy2 |= 1 << i;
  for (let i = 8; i <= 14; i++) if (at(8, n - 15 + i)) fmtCopy2 |= 1 << i;

  expect(fmtCopy1).toBe(fmtCopy2);

  const unmaskedFmt = fmtCopy1 ^ 0x5412;
  let bchRem = unmaskedFmt;
  for (let bit = 14; bit >= 10; bit--) {
    if (((bchRem >>> bit) & 1) !== 0) {
      bchRem ^= 0x537 << (bit - 10);
    }
  }
  expect(bchRem).toBe(0);

  const data5 = unmaskedFmt >>> 10;
  const ecBits = (data5 >>> 3) & 0b11;
  const mask = data5 & 0b111;
  expect(mask).toBe(qr.mask);
  const ecc: QrEccLevel = ecBits === 0b01 ? 'L' : 'M';
  expect(ecc).toBe(qr.eccLevel);

  // 2. Independently mark function patterns and extract zigzag codeword bits
  const isFunc: boolean[][] = Array.from({ length: n }, () => Array<boolean>(n).fill(false));
  for (let i = 0; i < n; i++) {
    isFunc[i]![6] = true;
    isFunc[6]![i] = true;
  }
  for (const [cx, cy] of [
    [3, 3],
    [n - 4, 3],
    [3, n - 4],
  ] as const) {
    for (let dy = -4; dy <= 4; dy++) {
      for (let dx = -4; dx <= 4; dx++) {
        const xx = cx + dx;
        const yy = cy + dy;
        if (xx >= 0 && xx < n && yy >= 0 && yy < n) isFunc[yy]![xx] = true;
      }
    }
  }
  const alignCoords =
    version === 1
      ? []
      : version <= 6
        ? [6, 10 + 4 * version]
        : version === 7
          ? [6, 22, 38]
          : version === 8
            ? [6, 24, 42]
            : version === 9
              ? [6, 26, 46]
              : [6, 28, 50];
  for (let i = 0; i < alignCoords.length; i++) {
    for (let j = 0; j < alignCoords.length; j++) {
      if (
        (i === 0 && j === 0) ||
        (i === 0 && j === alignCoords.length - 1) ||
        (i === alignCoords.length - 1 && j === 0)
      ) {
        continue;
      }
      for (let dy = -2; dy <= 2; dy++) {
        for (let dx = -2; dx <= 2; dx++) {
          isFunc[alignCoords[j]! + dy]![alignCoords[i]! + dx] = true;
        }
      }
    }
  }
  for (let i = 0; i <= 8; i++) {
    isFunc[i]![8] = true;
    isFunc[8]![i] = true;
  }
  for (let i = 0; i <= 7; i++) {
    isFunc[8]![n - 1 - i] = true;
    isFunc[n - 1 - i]![8] = true;
  }
  if (version >= 7) {
    for (let i = 0; i < 6; i++) {
      for (let j = 0; j < 3; j++) {
        isFunc[i]![n - 11 + j] = true;
        isFunc[n - 11 + j]![i] = true;
      }
    }
  }

  const rawBits: number[] = [];
  let right = n - 1;
  let upward = true;
  while (right >= 1) {
    if (right === 6) right = 5;
    for (let step = 0; step < n; step++) {
      const y = upward ? n - 1 - step : step;
      for (let dx = 0; dx <= 1; dx++) {
        const x = right - dx;
        if (!isFunc[y]![x]) {
          const unmasked = at(x, y) !== qrMaskBit(mask, x, y);
          rawBits.push(unmasked ? 1 : 0);
        }
      }
    }
    upward = !upward;
    right -= 2;
  }

  const totalCodewords = Math.floor(rawBits.length / 8);
  const interleaved = new Uint8Array(totalCodewords);
  for (let i = 0; i < totalCodewords; i++) {
    let b = 0;
    for (let k = 0; k < 8; k++) b = (b << 1) | (rawBits[i * 8 + k] ?? 0);
    interleaved[i] = b;
  }

  // 3. De-interleave blocks & verify ALL Reed-Solomon syndromes == 0
  const blocks = qrNumBlocks(version, ecc);
  const ecLen = qrEcCodewordsPerBlock(version, ecc);
  const numShort = blocks - (totalCodewords % blocks);
  const shortDataLen = Math.floor(totalCodewords / blocks) - ecLen;

  const dataBlocks = Array.from(
    { length: blocks },
    (_, b) => new Uint8Array(shortDataLen + (b < numShort ? 0 : 1)),
  );
  const ecBlocks = Array.from({ length: blocks }, () => new Uint8Array(ecLen));

  let pos = 0;
  const maxDataLen = shortDataLen + (numShort < blocks ? 1 : 0);
  for (let col = 0; col < maxDataLen; col++) {
    for (let b = 0; b < blocks; b++) {
      if (col < dataBlocks[b]!.length) {
        dataBlocks[b]![col] = interleaved[pos++] ?? 0;
      }
    }
  }
  for (let col = 0; col < ecLen; col++) {
    for (let b = 0; b < blocks; b++) {
      ecBlocks[b]![col] = interleaved[pos++] ?? 0;
    }
  }
  expect(pos).toBe(totalCodewords);

  const fullData: number[] = [];
  for (let b = 0; b < blocks; b++) {
    const db = dataBlocks[b]!;
    const eb = ecBlocks[b]!;
    const cw = new Uint8Array(db.length + eb.length);
    cw.set(db, 0);
    cw.set(eb, db.length);

    let alphaR = 1;
    for (let r = 0; r < ecLen; r++) {
      let evalVal = 0;
      for (let i = 0; i < cw.length; i++) {
        evalVal = qrGfMultiply(evalVal, alphaR) ^ (cw[i] ?? 0);
      }
      expect(evalVal).toBe(0);
      alphaR = qrGfMultiply(alphaR, 0x02);
    }

    const expectedEc = qrComputeReedSolomonRemainder(db, qrComputeReedSolomonDivisor(ecLen));
    expect(Array.from(eb)).toEqual(Array.from(expectedEc));
    for (let i = 0; i < db.length; i++) fullData.push(db[i] ?? 0);
  }

  // 4. Parse Byte-mode bit stream
  const dataBits: number[] = [];
  for (const byteVal of fullData) {
    for (let k = 7; k >= 0; k--) dataBits.push((byteVal >>> k) & 1);
  }
  let bp = 0;
  const readBits = (count: number): number => {
    let acc = 0;
    for (let i = 0; i < count; i++) acc = (acc << 1) | (dataBits[bp++] ?? 0);
    return acc;
  };
  expect(readBits(4)).toBe(0b0100);
  const byteLen = readBits(qrCharCountBits(version));
  const payloadBytes = new Uint8Array(byteLen);
  for (let i = 0; i < byteLen; i++) {
    payloadBytes[i] = readBits(8);
  }
  return new TextDecoder().decode(payloadBytes);
}

describe('qr-svg (ISO/IEC 18004 QR Code Generator + QrMatrixDto)', () => {
  it('capacities match ISO 18004 Table 7 across versions 1..10', () => {
    const expectedByteCapM = [14, 26, 42, 62, 84, 106, 122, 152, 180, 213];
    const expectedByteCapL = [17, 32, 53, 78, 106, 134, 154, 192, 230, 271];

    for (let v = 1; v <= 10; v++) {
      const headerBits = 4 + qrCharCountBits(v);
      const actualM = Math.floor((qrGetNumDataCodewords(v, 'M') * 8 - headerBits) / 8);
      const actualL = Math.floor((qrGetNumDataCodewords(v, 'L') * 8 - headerBits) / 8);
      expect(actualM).toBe(expectedByteCapM[v - 1]);
      expect(actualL).toBe(expectedByteCapL[v - 1]);
    }
  });

  it('encodes FTP URLs up to 130+ chars with valid structure, RS syndromes, and round-trip decode', () => {
    const samples = [
      '',
      'ftp://127.0.0.1:2121/',
      'ftp://192.168.1.42:2121/',
      'ftp://minifile:s3cr3t%40pass@192.168.1.108:2121/',
      'ftp://user:VeryLongPassword_0123456789_ABCDEFGHIJKLMNOPQRSTUVWXYZ@100.64.12.34:2121/storage/emulated/0/Download/shared-files-2026/',
      'ftp://用户:密码@192.168.43.1:2121/',
      'A'.repeat(130),
    ];

    for (const payload of samples) {
      const qr = encodeQrText(payload);
      expect(qr.size).toBe(17 + 4 * qr.version);
      assertFinderAndDarkModuleInvariants(qr);
      expect(decodeMatrixAndVerifyReedSolomon(qr)).toBe(payload);
    }
  });

  it('every version 1..6 round-trips at exact boundary length + V6-L 132-byte payload', () => {
    const boundaryLengthsM = [14, 26, 42, 62, 84, 106];
    for (let idx = 0; idx < boundaryLengthsM.length; idx++) {
      const len = boundaryLengthsM[idx]!;
      const expectedVer = idx + 1;
      let text = '';
      for (let i = 0; i < len; i++) text += '0123456789abcdef'[i % 16];
      const qr = encodeQrText(text, 'M');
      expect(qr.version).toBe(expectedVer);
      expect(qr.eccLevel).toBe('M');
      assertFinderAndDarkModuleInvariants(qr);
      expect(decodeMatrixAndVerifyReedSolomon(qr)).toBe(text);
    }

    const v6Long = `ftp://minifile:${'x'.repeat(98)}@192.168.1.42:2121/`;
    expect(v6Long.length).toBe(132);
    const qrV6 = encodeQrText(v6Long, 'L');
    expect(qrV6.version).toBe(6);
    expect(qrV6.size).toBe(41);
    expect(decodeMatrixAndVerifyReedSolomon(qrV6)).toBe(v6Long);
  });

  it('rejects oversized payload beyond max supported version', () => {
    expect(() => encodeQrText('X'.repeat(300))).toThrow(/Payload too large/);
  });

  it('packs & unpacks QrMatrixDto and generates compact SVG path geometry', () => {
    const qr = encodeQrText('http://192.168.1.42:8080');
    const dto = packQrMatrixDto(qr);
    expect(dto.size).toBe(qr.size);
    const unpacked = unpackQrMatrixDto(dto);
    expect(unpacked).toEqual(qr.modules);

    const dto2 = encodeTextToQrMatrixDto('http://192.168.1.42:8080');
    expect(dto2).toEqual(dto);

    const svg = qrModulesToSvgGeometry(unpacked, 4);
    expect(svg.viewBox).toBe(`0 0 ${qr.size + 8} ${qr.size + 8}`);
    expect(svg.path.startsWith('M')).toBe(true);
    expect(svg.path).toContain('h');
  });
});
