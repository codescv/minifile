import { describe, expect, it, vi } from 'vitest';
import {
  FULL_CROP_RECT,
  ORIENTATION_NORMAL,
  ORIENTATION_ROTATE_90,
  aspectRatioForPreset,
  centeredCropForAspectRatio,
  clampCropRect,
  composeExifOrientation,
  computeRawCropRect,
  constrainCropRect,
  displayAspectRatioForImage,
  displayPointToRawNormalized,
  dragCropHandle,
  isFullCropRect,
  rawPointToDisplayNormalized,
  wrapSystemPluginForPlatform,
  type MiniFileSystemPlugin,
} from './index.js';

describe('CoreCropMath (crop-math.ts)', () => {
  it('computes distinct centered crop rects for 1:1, 16:9, 3:4, 9:16 on a 4:3 photo', () => {
    const dispAspect = displayAspectRatioForImage(4032, 3024, 0);
    expect(dispAspect).toBeCloseTo(4 / 3, 5);

    const square = centeredCropForAspectRatio(aspectRatioForPreset('1:1', dispAspect), dispAspect);
    const wide = centeredCropForAspectRatio(aspectRatioForPreset('16:9', dispAspect), dispAspect);
    const portrait = centeredCropForAspectRatio(aspectRatioForPreset('3:4', dispAspect), dispAspect);
    const tall = centeredCropForAspectRatio(aspectRatioForPreset('9:16', dispAspect), dispAspect);

    expect(square.w).toBeCloseTo(0.75, 4);
    expect(square.h).toBeCloseTo(1, 4);
    expect(square.x).toBeCloseTo(0.125, 4);
    expect(square.y).toBeCloseTo(0, 4);

    expect(wide.w).toBeCloseTo(1, 4);
    expect(wide.h).toBeCloseTo(0.75, 4);
    expect(wide.x).toBeCloseTo(0, 4);
    expect(wide.y).toBeCloseTo(0.125, 4);

    expect(portrait.w).toBeCloseTo(0.5625, 4);
    expect(portrait.h).toBeCloseTo(1, 4);

    expect(tall.w).toBeCloseTo(0.421875, 4);
    expect(tall.h).toBeCloseTo(1, 4);

    expect(square).not.toEqual(wide);
    expect(isFullCropRect(square)).toBe(false);
    expect(isFullCropRect(FULL_CROP_RECT)).toBe(true);
  });

  it('anchors opposite corner and clamps within [0, 1]^4 when constraining aspect ratio', () => {
    const dispAspect = 4 / 3;
    const rect = { x: 0.2, y: 0.2, w: 0.5, h: 0.5 };
    const constrained = constrainCropRect(rect, 1, dispAspect, 'BOTTOM_RIGHT');
    // Left/top anchored at (0.2, 0.2)
    expect(constrained.x).toBeCloseTo(0.2, 4);
    expect(constrained.y).toBeCloseTo(0.2, 4);
    // Display aspect of constrained rect must be 1:1 -> (w * 4) / (h * 3) == 1
    expect((constrained.w * dispAspect) / constrained.h).toBeCloseTo(1, 3);
    expect(constrained.x + constrained.w).toBeLessThanOrEqual(1.0001);
    expect(constrained.y + constrained.h).toBeLessThanOrEqual(1.0001);
  });

  it('supports dragging all 8 handles plus MOVE in free and aspect-locked modes', () => {
    const dispAspect = 4 / 3;
    const start = { x: 0.1, y: 0.1, w: 0.6, h: 0.6 };

    const moved = dragCropHandle(start, 'MOVE', 0.5, -0.5, null, dispAspect);
    expect(moved.x).toBeCloseTo(0.4, 4);
    expect(moved.y).toBeCloseTo(0, 4);
    expect(moved.w).toBeCloseTo(0.6, 4);
    expect(moved.h).toBeCloseTo(0.6, 4);

    const freeBR = dragCropHandle(start, 'BR', -0.2, -0.1, null, dispAspect);
    expect(freeBR.w).toBeCloseTo(0.4, 4);
    expect(freeBR.h).toBeCloseTo(0.5, 4);

    const lockedTL = dragCropHandle(start, 'TL', 0.1, 0.1, 16 / 9, dispAspect);
    expect((lockedTL.w * dispAspect) / lockedTL.h).toBeCloseTo(16 / 9, 2);

    const edgeR = dragCropHandle(start, 'R', -0.2, 0, 1, dispAspect);
    expect((edgeR.w * dispAspect) / edgeR.h).toBeCloseTo(1, 2);

    const clampedTiny = clampCropRect({ x: 0.95, y: 0.95, w: 0.01, h: 0.01 });
    expect(clampedTiny.w).toBeGreaterThanOrEqual(0.08);
    expect(clampedTiny.h).toBeGreaterThanOrEqual(0.08);
    expect(clampedTiny.x + clampedTiny.w).toBeLessThanOrEqual(1.0001);
  });

  it('satisfies exact EXIF inverse roundtrip, D4 composition, and 2px even raw pixel alignment', () => {
    for (let ori = 1; ori <= 8; ori++) {
      const [u, v] = rawPointToDisplayNormalized(0.23, 0.67, ori);
      const [x, y] = displayPointToRawNormalized(u, v, ori);
      expect(x).toBeCloseTo(0.23, 5);
      expect(y).toBeCloseTo(0.67, 5);
    }

    expect(composeExifOrientation(ORIENTATION_NORMAL, 90, false)).toBe(ORIENTATION_ROTATE_90);
    expect(composeExifOrientation(ORIENTATION_ROTATE_90, 270, false)).toBe(ORIENTATION_NORMAL);

    const px = computeRawCropRect({ x: 0.125, y: 0.1, w: 0.75, h: 0.8 }, 4032, 3024);
    expect(px.width % 2).toBe(0);
    expect(px.height % 2).toBe(0);
    expect(px.left % 2).toBe(0);
    expect(px.top % 2).toBe(0);
    expect(px.width).toBeGreaterThanOrEqual(64);
    expect(px.height).toBeGreaterThanOrEqual(64);
  });
});

describe('cap-platform wrapSystemPluginForPlatform pickFeedbackImage normalization (P2)', () => {
  it('normalizes empty {} or missing uri from native Android cancel to null', async () => {
    const rawMock = {
      pickFeedbackImage: vi
        .fn()
        .mockResolvedValueOnce({} as unknown as { uri: string; name: string; sizeBytes: number })
        .mockResolvedValueOnce({ uri: '   ', name: '', sizeBytes: 0 })
        .mockResolvedValueOnce({ uri: 'content://ok/img.png', name: 'img.png', sizeBytes: 1024 }),
    } as unknown as MiniFileSystemPlugin;

    const wrapped = wrapSystemPluginForPlatform(rawMock);
    expect(await wrapped.pickFeedbackImage()).toBeNull();
    expect(await wrapped.pickFeedbackImage()).toBeNull();
    expect(await wrapped.pickFeedbackImage()).toEqual({
      uri: 'content://ok/img.png',
      name: 'img.png',
      sizeBytes: 1024,
    });
  });
});
