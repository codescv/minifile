/**
 * Pure-TS port of Android `CoreCropMath.kt` + interactive 8-handle crop math.
 *
 * Enforces:
 * 1. Exact inverse mapping across all 8 EXIF orientations (1..8).
 * 2. Hardware-encoder-friendly 2px even alignment with >= 64px floor.
 * 3. Aspect ratio constraint with opposite-corner anchoring clamped inside [0, 1]^4.
 * 4. Exact dihedral group D4 composition for lossless JPEG EXIF orientation updates.
 * 5. Smooth 8-handle (4 corners + 4 edges) + interior move dragging for Web UI.
 */

import type { ImageCropRectDto } from './contracts.js';

export type CropAspectPreset = 'FREE' | 'ORIGINAL' | '1:1' | '4:3' | '3:4' | '16:9' | '9:16';

export type CropCorner = 'TOP_LEFT' | 'TOP_RIGHT' | 'BOTTOM_LEFT' | 'BOTTOM_RIGHT';

export type CropHandle = 'TL' | 'TR' | 'BL' | 'BR' | 'T' | 'B' | 'L' | 'R' | 'MOVE';

export interface PixelRect {
  readonly left: number;
  readonly top: number;
  readonly right: number;
  readonly bottom: number;
  readonly width: number;
  readonly height: number;
}

export const ORIENTATION_NORMAL = 1;
export const ORIENTATION_FLIP_HORIZONTAL = 2;
export const ORIENTATION_ROTATE_180 = 3;
export const ORIENTATION_FLIP_VERTICAL = 4;
export const ORIENTATION_TRANSPOSE = 5;
export const ORIENTATION_ROTATE_90 = 6;
export const ORIENTATION_TRANSVERSE = 7;
export const ORIENTATION_ROTATE_270 = 8;

export const MIN_CROP_SIZE_PX = 64;
export const DEFAULT_MIN_CROP_EXTENT = 0.08;

export const FULL_CROP_RECT: Readonly<ImageCropRectDto> = Object.freeze({
  x: 0,
  y: 0,
  w: 1,
  h: 1,
});

function clamp01(v: number): number {
  if (!Number.isFinite(v)) return 0;
  return Math.max(0, Math.min(1, v));
}

function coerceIn(v: number, min: number, max: number): number {
  if (!Number.isFinite(v)) return min;
  if (min > max) return min;
  return Math.max(min, Math.min(max, v));
}

export function normalizeExifOrientation(exifOrientation: number): number {
  return exifOrientation >= 1 && exifOrientation <= 8 ? exifOrientation : ORIENTATION_NORMAL;
}

export function swapsExifAxes(exifOrientation: number): boolean {
  const n = normalizeExifOrientation(exifOrientation);
  return (
    n === ORIENTATION_TRANSPOSE ||
    n === ORIENTATION_ROTATE_90 ||
    n === ORIENTATION_TRANSVERSE ||
    n === ORIENTATION_ROTATE_270
  );
}

export function displayDimensionsForImage(
  rawWidth: number,
  rawHeight: number,
  rotateDegrees = 0,
  exifOrientation = ORIENTATION_NORMAL,
): { width: number; height: number } {
  let w = Math.max(1, rawWidth);
  let h = Math.max(1, rawHeight);
  if (swapsExifAxes(exifOrientation)) {
    [w, h] = [h, w];
  }
  const rot = ((rotateDegrees % 360) + 360) % 360;
  if (rot === 90 || rot === 270) {
    [w, h] = [h, w];
  }
  return { width: w, height: h };
}

export function displayAspectRatioForImage(
  rawWidth: number,
  rawHeight: number,
  rotateDegrees = 0,
  exifOrientation = ORIENTATION_NORMAL,
): number {
  const { width, height } = displayDimensionsForImage(
    rawWidth,
    rawHeight,
    rotateDegrees,
    exifOrientation,
  );
  return width / height;
}

export function aspectRatioForPreset(
  preset: CropAspectPreset,
  originalDisplayAspectRatio: number,
): number | null {
  switch (preset) {
    case 'FREE':
      return null;
    case 'ORIGINAL':
      return originalDisplayAspectRatio > 0 ? originalDisplayAspectRatio : 1;
    case '1:1':
      return 1;
    case '4:3':
      return 4 / 3;
    case '3:4':
      return 3 / 4;
    case '16:9':
      return 16 / 9;
    case '9:16':
      return 9 / 16;
  }
}

export function clampCropRect(
  rect: ImageCropRectDto,
  minExtent = DEFAULT_MIN_CROP_EXTENT,
): ImageCropRectDto {
  const effMin = coerceIn(minExtent, 0.0001, 1);
  let x = clamp01(rect.x);
  let y = clamp01(rect.y);
  let right = clamp01(rect.x + rect.w);
  let bottom = clamp01(rect.y + rect.h);

  if (right < x) [x, right] = [right, x];
  if (bottom < y) [y, bottom] = [bottom, y];

  let w = right - x;
  let h = bottom - y;

  if (w < effMin) {
    w = effMin;
    if (x + w > 1) x = Math.max(0, 1 - w);
  }
  if (h < effMin) {
    h = effMin;
    if (y + h > 1) y = Math.max(0, 1 - h);
  }
  if (x + w > 1) w = 1 - x;
  if (y + h > 1) h = 1 - y;

  return {
    x: clamp01(x),
    y: clamp01(y),
    w: coerceIn(w, Math.min(effMin, 1), 1),
    h: coerceIn(h, Math.min(effMin, 1), 1),
  };
}

export function isFullCropRect(
  rect: ImageCropRectDto | null | undefined,
  eps = 0.002,
): boolean {
  if (!rect) return true;
  return (
    Math.abs(rect.x) <= eps &&
    Math.abs(rect.y) <= eps &&
    Math.abs(rect.w - 1) <= eps &&
    Math.abs(rect.h - 1) <= eps
  );
}

export function cropRectsEqual(
  a: ImageCropRectDto | null | undefined,
  b: ImageCropRectDto | null | undefined,
  eps = 0.002,
): boolean {
  const ra = a ?? FULL_CROP_RECT;
  const rb = b ?? FULL_CROP_RECT;
  return (
    Math.abs(ra.x - rb.x) <= eps &&
    Math.abs(ra.y - rb.y) <= eps &&
    Math.abs(ra.w - rb.w) <= eps &&
    Math.abs(ra.h - rb.h) <= eps
  );
}

/**
 * Computes a centered normalized crop rectangle with `targetAspectRatio` inside `displayAspectRatio`.
 * Exact port of `CoreCropMath.centeredCropForAspectRatio`.
 */
export function centeredCropForAspectRatio(
  targetAspectRatio: number | null,
  displayAspectRatio: number,
): ImageCropRectDto {
  if (targetAspectRatio === null || targetAspectRatio <= 0 || displayAspectRatio <= 0) {
    return { ...FULL_CROP_RECT };
  }
  const normRatio = targetAspectRatio / displayAspectRatio;
  const w = normRatio >= 1 ? 1 : normRatio;
  const h = normRatio >= 1 ? 1 / normRatio : 1;
  const x = (1 - w) / 2;
  const y = (1 - h) / 2;
  return clampCropRect({ x, y, w, h }, 0.0001);
}

/**
 * Constrains a normalized crop rectangle to `targetAspectRatio` (width / height in display pixels),
 * anchoring the corner opposite to `draggedCorner` and clamping within `[0, 1]^4`.
 * Exact port of `CoreCropMath.constrainCropRect`.
 */
export function constrainCropRect(
  rect: ImageCropRectDto,
  targetAspectRatio: number | null,
  displayAspectRatio: number,
  draggedCorner: CropCorner = 'BOTTOM_RIGHT',
  minExtent = DEFAULT_MIN_CROP_EXTENT,
): ImageCropRectDto {
  const clamped = clampCropRect(rect, minExtent);
  if (targetAspectRatio === null || targetAspectRatio <= 0 || displayAspectRatio <= 0) {
    return clamped;
  }

  const normRatio = targetAspectRatio / displayAspectRatio;
  const left = clamped.x;
  const top = clamped.y;
  const right = clamped.x + clamped.w;
  const bottom = clamped.y + clamped.h;

  const anchorX =
    draggedCorner === 'TOP_LEFT' || draggedCorner === 'BOTTOM_LEFT' ? right : left;
  const anchorY =
    draggedCorner === 'TOP_LEFT' || draggedCorner === 'TOP_RIGHT' ? bottom : top;

  const maxAvailW =
    draggedCorner === 'TOP_LEFT' || draggedCorner === 'BOTTOM_LEFT' ? anchorX : 1 - anchorX;
  const maxAvailH =
    draggedCorner === 'TOP_LEFT' || draggedCorner === 'TOP_RIGHT' ? anchorY : 1 - anchorY;

  let w = coerceIn(clamped.w, minExtent, Math.max(minExtent, maxAvailW));
  let h = w / normRatio;
  if (h > maxAvailH) {
    h = maxAvailH;
    w = h * normRatio;
  }
  if (w > maxAvailW) {
    w = maxAvailW;
    h = w / normRatio;
  }
  if (h < minExtent && minExtent * normRatio <= maxAvailW) {
    h = minExtent;
    w = h * normRatio;
  }

  const l =
    draggedCorner === 'TOP_LEFT' || draggedCorner === 'BOTTOM_LEFT'
      ? Math.max(0, anchorX - w)
      : anchorX;
  const t =
    draggedCorner === 'TOP_LEFT' || draggedCorner === 'TOP_RIGHT'
      ? Math.max(0, anchorY - h)
      : anchorY;

  const finalL = clamp01(l);
  const finalT = clamp01(t);
  const finalR = clamp01(l + w);
  const finalB = clamp01(t + h);
  return {
    x: finalL,
    y: finalT,
    w: Math.max(0, finalR - finalL),
    h: Math.max(0, finalB - finalT),
  };
}

/**
 * Interactive drag step for all 8 handles (4 corners + 4 edges) plus interior MOVE.
 * `dx` and `dy` are deltas in normalized `[0, 1]` display coordinates relative to `startRect`.
 */
export function dragCropHandle(
  startRect: ImageCropRectDto,
  handle: CropHandle,
  dx: number,
  dy: number,
  targetAspectRatio: number | null,
  displayAspectRatio: number,
  minExtent = DEFAULT_MIN_CROP_EXTENT,
): ImageCropRectDto {
  const base = clampCropRect(startRect, minExtent);
  if (handle === 'MOVE') {
    const nx = coerceIn(base.x + dx, 0, Math.max(0, 1 - base.w));
    const ny = coerceIn(base.y + dy, 0, Math.max(0, 1 - base.h));
    return { x: nx, y: ny, w: base.w, h: base.h };
  }

  let l = base.x;
  let t = base.y;
  let r = base.x + base.w;
  let b = base.y + base.h;

  if (handle === 'TL' || handle === 'BL' || handle === 'L') {
    l = coerceIn(l + dx, 0, r - minExtent);
  }
  if (handle === 'TR' || handle === 'BR' || handle === 'R') {
    r = coerceIn(r + dx, l + minExtent, 1);
  }
  if (handle === 'TL' || handle === 'TR' || handle === 'T') {
    t = coerceIn(t + dy, 0, b - minExtent);
  }
  if (handle === 'BL' || handle === 'BR' || handle === 'B') {
    b = coerceIn(b + dy, t + minExtent, 1);
  }

  const candidate: ImageCropRectDto = {
    x: l,
    y: t,
    w: Math.max(minExtent, r - l),
    h: Math.max(minExtent, b - t),
  };

  if (targetAspectRatio === null || targetAspectRatio <= 0 || displayAspectRatio <= 0) {
    return clampCropRect(candidate, minExtent);
  }

  const normRatio = targetAspectRatio / displayAspectRatio;

  if (handle === 'T' || handle === 'B') {
    const newH = candidate.h;
    const centerX = base.x + base.w / 2;
    let newW = newH * normRatio;
    let effH = newH;
    if (newW > 1) {
      newW = 1;
      effH = newW / normRatio;
    }
    const maxAvailH = handle === 'T' ? b : 1 - t;
    if (effH > maxAvailH) {
      effH = maxAvailH;
      newW = effH * normRatio;
    }
    const nx = coerceIn(centerX - newW / 2, 0, Math.max(0, 1 - newW));
    const ny = handle === 'T' ? Math.max(0, b - effH) : t;
    return clampCropRect({ x: nx, y: ny, w: newW, h: effH }, minExtent);
  }

  if (handle === 'L' || handle === 'R') {
    const newW = candidate.w;
    const centerY = base.y + base.h / 2;
    let newH = newW / normRatio;
    let effW = newW;
    if (newH > 1) {
      newH = 1;
      effW = newH * normRatio;
    }
    const maxAvailW = handle === 'L' ? r : 1 - l;
    if (effW > maxAvailW) {
      effW = maxAvailW;
      newH = effW / normRatio;
    }
    const ny = coerceIn(centerY - newH / 2, 0, Math.max(0, 1 - newH));
    const nx = handle === 'L' ? Math.max(0, r - effW) : l;
    return clampCropRect({ x: nx, y: ny, w: effW, h: newH }, minExtent);
  }

  const cornerMap: Record<'TL' | 'TR' | 'BL' | 'BR', CropCorner> = {
    TL: 'TOP_LEFT',
    TR: 'TOP_RIGHT',
    BL: 'BOTTOM_LEFT',
    BR: 'BOTTOM_RIGHT',
  };
  return constrainCropRect(candidate, targetAspectRatio, displayAspectRatio, cornerMap[handle], minExtent);
}

export function rawPointToDisplayNormalized(
  x: number,
  y: number,
  exifOrientation: number,
): readonly [number, number] {
  switch (normalizeExifOrientation(exifOrientation)) {
    case ORIENTATION_FLIP_HORIZONTAL:
      return [1 - x, y];
    case ORIENTATION_ROTATE_180:
      return [1 - x, 1 - y];
    case ORIENTATION_FLIP_VERTICAL:
      return [x, 1 - y];
    case ORIENTATION_TRANSPOSE:
      return [y, x];
    case ORIENTATION_ROTATE_90:
      return [1 - y, x];
    case ORIENTATION_TRANSVERSE:
      return [1 - y, 1 - x];
    case ORIENTATION_ROTATE_270:
      return [y, 1 - x];
    default:
      return [x, y];
  }
}

export function displayPointToRawNormalized(
  u: number,
  v: number,
  exifOrientation: number,
): readonly [number, number] {
  switch (normalizeExifOrientation(exifOrientation)) {
    case ORIENTATION_FLIP_HORIZONTAL:
      return [1 - u, v];
    case ORIENTATION_ROTATE_180:
      return [1 - u, 1 - v];
    case ORIENTATION_FLIP_VERTICAL:
      return [u, 1 - v];
    case ORIENTATION_TRANSPOSE:
      return [v, u];
    case ORIENTATION_ROTATE_90:
      return [v, 1 - u];
    case ORIENTATION_TRANSVERSE:
      return [1 - v, 1 - u];
    case ORIENTATION_ROTATE_270:
      return [1 - v, u];
    default:
      return [u, v];
  }
}

export function editedPointToDisplayNormalized(
  u: number,
  v: number,
  userRotateCwDegrees: number,
  userFlipHorizontal: boolean,
): readonly [number, number] {
  const u1 = userFlipHorizontal ? 1 - u : u;
  const v1 = v;
  const rot = ((userRotateCwDegrees % 360) + 360) % 360;
  switch (rot) {
    case 90:
      return [v1, 1 - u1];
    case 180:
      return [1 - u1, 1 - v1];
    case 270:
      return [1 - v1, u1];
    default:
      return [u1, v1];
  }
}

export function composeExifOrientation(
  existingExif: number,
  userRotateCwDegrees: number,
  userFlipHorizontal: boolean,
): number {
  const applyForward = (x: number, y: number): readonly [number, number] => {
    const [du, dv] = rawPointToDisplayNormalized(x, y, existingExif);
    const rot = ((userRotateCwDegrees % 360) + 360) % 360;
    let ru = du;
    let rv = dv;
    if (rot === 90) {
      ru = 1 - dv;
      rv = du;
    } else if (rot === 180) {
      ru = 1 - du;
      rv = 1 - dv;
    } else if (rot === 270) {
      ru = dv;
      rv = 1 - du;
    }
    return userFlipHorizontal ? [1 - ru, rv] : [ru, rv];
  };

  const p1 = applyForward(0.2, 0.3);
  const p2 = applyForward(0.8, 0.4);
  for (let candidate = 1; candidate <= 8; candidate++) {
    const c1 = rawPointToDisplayNormalized(0.2, 0.3, candidate);
    const c2 = rawPointToDisplayNormalized(0.8, 0.4, candidate);
    if (
      Math.abs(p1[0] - c1[0]) < 1e-4 &&
      Math.abs(p1[1] - c1[1]) < 1e-4 &&
      Math.abs(p2[0] - c2[0]) < 1e-4 &&
      Math.abs(p2[1] - c2[1]) < 1e-4
    ) {
      return candidate;
    }
  }
  return ORIENTATION_NORMAL;
}

export function alignPixelRect(
  leftF: number,
  topF: number,
  widthF: number,
  heightF: number,
  boundsWidth: number,
  boundsHeight: number,
  enforceEven2Px = true,
  minSizePx = MIN_CROP_SIZE_PX,
): PixelRect {
  const even = (n: number) => n & ~1;
  const maxW = enforceEven2Px && boundsWidth >= 2 ? even(boundsWidth) : Math.max(1, boundsWidth);
  const maxH = enforceEven2Px && boundsHeight >= 2 ? even(boundsHeight) : Math.max(1, boundsHeight);
  const baseMinW = Math.min(minSizePx, maxW);
  const baseMinH = Math.min(minSizePx, maxH);
  const effMinW =
    enforceEven2Px && maxW >= 2 ? Math.max(2, even(baseMinW)) : Math.max(1, baseMinW);
  const effMinH =
    enforceEven2Px && maxH >= 2 ? Math.max(2, even(baseMinH)) : Math.max(1, baseMinH);

  const rawTargetW = enforceEven2Px ? even(Math.round(widthF)) : Math.round(widthF);
  const rawTargetH = enforceEven2Px ? even(Math.round(heightF)) : Math.round(heightF);
  const targetW = coerceIn(rawTargetW, effMinW, maxW);
  const targetH = coerceIn(rawTargetH, effMinH, maxH);

  const maxLeft = Math.max(0, boundsWidth - targetW);
  const maxTop = Math.max(0, boundsHeight - targetH);
  let left = coerceIn(Math.round(leftF), 0, maxLeft);
  let top = coerceIn(Math.round(topF), 0, maxTop);
  if (enforceEven2Px) {
    left = coerceIn(even(left), 0, maxLeft);
    top = coerceIn(even(top), 0, maxTop);
  }
  return {
    left,
    top,
    right: left + targetW,
    bottom: top + targetH,
    width: targetW,
    height: targetH,
  };
}

export function computeRawCropRect(
  displayCrop: ImageCropRectDto,
  rawWidth: number,
  rawHeight: number,
  exifOrientation = ORIENTATION_NORMAL,
  userRotateCwDegrees = 0,
  userFlipHorizontal = false,
  enforceEven2Px = true,
  minSizePx = MIN_CROP_SIZE_PX,
): PixelRect {
  if (rawWidth <= 0 || rawHeight <= 0) {
    throw new Error(`Invalid raw dimensions: ${rawWidth}x${rawHeight}`);
  }
  const c = clampCropRect(displayCrop, 0.0001);
  const corners = [
    [c.x, c.y],
    [c.x + c.w, c.y],
    [c.x, c.y + c.h],
    [c.x + c.w, c.y + c.h],
  ].map(([u, v]) => {
    const [du, dv] = editedPointToDisplayNormalized(
      u!,
      v!,
      userRotateCwDegrees,
      userFlipHorizontal,
    );
    return displayPointToRawNormalized(du, dv, exifOrientation);
  });

  const minX = clamp01(Math.min(...corners.map((p) => p[0])));
  const maxX = clamp01(Math.max(...corners.map((p) => p[0])));
  const minY = clamp01(Math.min(...corners.map((p) => p[1])));
  const maxY = clamp01(Math.max(...corners.map((p) => p[1])));

  return alignPixelRect(
    minX * rawWidth,
    minY * rawHeight,
    (maxX - minX) * rawWidth,
    (maxY - minY) * rawHeight,
    rawWidth,
    rawHeight,
    enforceEven2Px,
    minSizePx,
  );
}
