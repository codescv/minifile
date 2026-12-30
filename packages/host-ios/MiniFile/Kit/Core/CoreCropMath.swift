import Foundation

/// Aspect ratio presets for image and video cropping.
public enum AspectPreset: String, CaseIterable, Hashable, Sendable, Identifiable {
  case free
  case original
  case square
  case ratio4x3
  case ratio3x4
  case ratio16x9
  case ratio9x16

  public var id: String { rawValue }

  /// Target `width / height` ratio, or `nil` for `.free`.
  public func ratio(originalAspect: Double) -> Double? {
    switch self {
    case .free: return nil
    case .original: return max(0.05, originalAspect)
    case .square: return 1.0
    case .ratio4x3: return 4.0 / 3.0
    case .ratio3x4: return 3.0 / 4.0
    case .ratio16x9: return 16.0 / 9.0
    case .ratio9x16: return 9.0 / 16.0
    }
  }

  public var shortLabel: String {
    switch self {
    case .free: return L10n.tr(.galleryEditAspectFree)
    case .original: return L10n.tr(.galleryEditAspectOriginal)
    case .square: return "1:1"
    case .ratio4x3: return "4:3"
    case .ratio3x4: return "3:4"
    case .ratio16x9: return "16:9"
    case .ratio9x16: return "9:16"
    }
  }
}

/// Interactive crop corner handles for opposite-corner anchored resizing.
public enum CropCorner: Sendable {
  case topLeft
  case topRight
  case bottomLeft
  case bottomRight
}

/// Integer pixel crop rectangle with hardware-encoder-friendly even alignment.
public struct PixelRect: Equatable, Hashable, Sendable {
  public let x: Int
  public let y: Int
  public let width: Int
  public let height: Int

  public init(x: Int, y: Int, width: Int, height: Int) {
    self.x = x
    self.y = y
    self.width = width
    self.height = height
  }
}

/// Pure-Swift crop geometry, EXIF orientation inverse mapping (all 8 orientations), 2px even
/// alignment & >=64px floor protection, and aspect-locked corner resizing.
public enum CoreCropMath {
  /// Maps a normalized point `(u, v)` in raw sensor space `[0, 1]^2` into displayed orientation
  /// space according to EXIF orientation tags 1..8 (TIFF/EXIF 2.3 standard).
  ///
  /// - 1: Normal
  /// - 2: Flip horizontal
  /// - 3: Rotate 180°
  /// - 4: Flip vertical
  /// - 5: Transpose (swap x/y)
  /// - 6: Rotate 90° CW
  /// - 7: Transverse (swap x/y + flip both)
  /// - 8: Rotate 270° CW (90° CCW)
  public static func forwardMapSensorPoint(
    u: Double, v: Double, exifOrientation: Int
  ) -> (x: Double, y: Double) {
    switch exifOrientation {
    case 1: return (u, v)
    case 2: return (1.0 - u, v)
    case 3: return (1.0 - u, 1.0 - v)
    case 4: return (u, 1.0 - v)
    case 5: return (v, u)
    case 6: return (1.0 - v, u)
    case 7: return (1.0 - v, 1.0 - u)
    case 8: return (v, 1.0 - u)
    default: return (u, v)
    }
  }

  /// Exact inverse of `forwardMapSensorPoint`: maps a normalized point `(x, y)` in displayed space
  /// back into raw unrotated sensor space `(u, v)`.
  public static func inverseMapDisplayPoint(
    x: Double, y: Double, exifOrientation: Int
  ) -> (u: Double, v: Double) {
    switch exifOrientation {
    case 1: return (x, y)
    case 2: return (1.0 - x, y)
    case 3: return (1.0 - x, 1.0 - y)
    case 4: return (x, 1.0 - y)
    case 5: return (y, x)
    case 6: return (y, 1.0 - x)
    case 7: return (1.0 - y, 1.0 - x)
    case 8: return (1.0 - y, x)
    default: return (x, y)
    }
  }

  /// Maps a normalized crop rectangle seen in displayed orientation space back into raw sensor
  /// normalized coordinates, supporting all 8 EXIF orientation values.
  public static func inverseMapDisplayCrop(
    _ displayCrop: NormalizedRect,
    exifOrientation: Int
  ) -> NormalizedRect {
    let c = displayCrop.clamped(minExtent: 0.0001)
    let corners = [
      inverseMapDisplayPoint(x: c.x, y: c.y, exifOrientation: exifOrientation),
      inverseMapDisplayPoint(x: c.maxX, y: c.y, exifOrientation: exifOrientation),
      inverseMapDisplayPoint(x: c.x, y: c.maxY, exifOrientation: exifOrientation),
      inverseMapDisplayPoint(x: c.maxX, y: c.maxY, exifOrientation: exifOrientation),
    ]
    let minU = corners.map(\.u).min() ?? 0
    let maxU = corners.map(\.u).max() ?? 1
    let minV = corners.map(\.v).min() ?? 0
    let maxV = corners.map(\.v).max() ?? 1
    return NormalizedRect(
      x: max(0.0, min(1.0, minU)),
      y: max(0.0, min(1.0, minV)),
      w: max(0.0, min(1.0, maxU - minU)),
      h: max(0.0, min(1.0, maxV - minV)))
  }

  /// Composes an existing EXIF orientation (1..8) with a clockwise rotation (0/90/180/270) and
  /// horizontal flip, returning the new EXIF orientation (1..8) for lossless JPEG rotation.
  public static func composeExifOrientation(
    current: Int,
    rotateClockwiseDegrees: Int,
    flipH: Bool
  ) -> Int {
    // Represent each orientation as its action on a test point (u, v) = (0.2, 0.35).
    let testU = 0.2
    let testV = 0.35
    var (x, y) = forwardMapSensorPoint(u: testU, v: testV, exifOrientation: current)

    // Apply clockwise rotation in display space.
    switch EditRecipe.normalizeRotation(rotateClockwiseDegrees) {
    case 90: (x, y) = (1.0 - y, x)
    case 180: (x, y) = (1.0 - x, 1.0 - y)
    case 270: (x, y) = (y, 1.0 - x)
    default: break
    }
    if flipH {
      x = 1.0 - x
    }

    for candidate in 1...8 {
      let mapped = forwardMapSensorPoint(u: testU, v: testV, exifOrientation: candidate)
      if abs(mapped.x - x) < 1e-6 && abs(mapped.y - y) < 1e-6 {
        return candidate
      }
    }
    return 1
  }

  /// Converts a normalized crop rectangle into an integer `PixelRect` enforcing hardware-encoder
  /// 2px even alignment and `>= minDimension` (default 64px) floor whenever source dimensions
  /// allow.
  public static func pixelCropRect(
    normalized: NormalizedRect,
    imageWidth: Int,
    imageHeight: Int,
    minDimension: Int = 64,
    evenAlign: Bool = true
  ) -> PixelRect {
    let imgW = max(1, imageWidth)
    let imgH = max(1, imageHeight)
    let c = normalized.clamped(minExtent: 0.001)

    let effectiveMinW = min(imgW, max(2, minDimension))
    let effectiveMinH = min(imgH, max(2, minDimension))

    var rawW = Int((c.w * Double(imgW)).rounded())
    var rawH = Int((c.h * Double(imgH)).rounded())

    if evenAlign {
      rawW = max(effectiveMinW, rawW & ~1)
      rawH = max(effectiveMinH, rawH & ~1)
      if imgW >= 2 && rawW % 2 != 0 { rawW = min(imgW & ~1, rawW + 1) }
      if imgH >= 2 && rawH % 2 != 0 { rawH = min(imgH & ~1, rawH + 1) }
      let maxEvenW = imgW >= 2 ? (imgW & ~1) : imgW
      let maxEvenH = imgH >= 2 ? (imgH & ~1) : imgH
      rawW = min(maxEvenW, max(min(maxEvenW, effectiveMinW & ~1), rawW))
      rawH = min(maxEvenH, max(min(maxEvenH, effectiveMinH & ~1), rawH))
    } else {
      rawW = min(imgW, max(effectiveMinW, rawW))
      rawH = min(imgH, max(effectiveMinH, rawH))
    }

    var x = Int((c.x * Double(imgW)).rounded())
    var y = Int((c.y * Double(imgH)).rounded())
    if evenAlign && imgW >= 2 { x = x & ~1 }
    if evenAlign && imgH >= 2 { y = y & ~1 }

    x = min(max(0, x), max(0, imgW - rawW))
    y = min(max(0, y), max(0, imgH - rawH))
    if evenAlign && x % 2 != 0 && x > 0 { x -= 1 }
    if evenAlign && y % 2 != 0 && y > 0 { y -= 1 }

    return PixelRect(x: x, y: y, width: max(1, rawW), height: max(1, rawH))
  }

  /// Centers a largest-possible crop rectangle with `targetAspect` (`width/height`) inside `rect`,
  /// given the source image's displayed aspect ratio `imageAspect`.
  public static func constrainToAspect(
    rect: NormalizedRect,
    targetAspect: Double,
    imageAspect: Double
  ) -> NormalizedRect {
    let safeImgAspect = max(0.05, imageAspect)
    let safeTarget = max(0.05, targetAspect)
    // In normalized coordinates, `w_norm / h_norm = targetAspect / imageAspect`.
    let normRatio = safeTarget / safeImgAspect
    let cx = rect.x + rect.w * 0.5
    let cy = rect.y + rect.h * 0.5

    var newW = rect.w
    var newH = newW / normRatio
    if newH > rect.h {
      newH = rect.h
      newW = newH * normRatio
    }
    if newW > 1.0 {
      newW = 1.0
      newH = newW / normRatio
    }
    if newH > 1.0 {
      newH = 1.0
      newW = newH * normRatio
    }
    let nx = min(1.0 - newW, max(0.0, cx - newW * 0.5))
    let ny = min(1.0 - newH, max(0.0, cy - newH * 0.5))
    return NormalizedRect(x: nx, y: ny, w: newW, h: newH).clamped()
  }

  /// Resizes `rect` by dragging `corner` toward `(targetX, targetY)`, anchoring the opposite
  /// corner, optionally enforcing `targetAspect`, and clamping strictly inside `[0, 1]^2`.
  public static func resizeCorner(
    rect: NormalizedRect,
    corner: CropCorner,
    targetX: Double,
    targetY: Double,
    targetAspect: Double?,
    imageAspect: Double,
    minExtent: Double = 0.08
  ) -> NormalizedRect {
    let clampedX = min(1.0, max(0.0, targetX))
    let clampedY = min(1.0, max(0.0, targetY))

    let anchorX: Double
    let anchorY: Double
    let signX: Double
    let signY: Double
    switch corner {
    case .topLeft:
      anchorX = rect.maxX
      anchorY = rect.maxY
      signX = -1
      signY = -1
    case .topRight:
      anchorX = rect.x
      anchorY = rect.maxY
      signX = 1
      signY = -1
    case .bottomLeft:
      anchorX = rect.maxX
      anchorY = rect.y
      signX = -1
      signY = 1
    case .bottomRight:
      anchorX = rect.x
      anchorY = rect.y
      signX = 1
      signY = 1
    }

    let maxAvailW = signX > 0 ? (1.0 - anchorX) : anchorX
    let maxAvailH = signY > 0 ? (1.0 - anchorY) : anchorY

    var w = max(minExtent, min(maxAvailW, signX * (clampedX - anchorX)))
    var h = max(minExtent, min(maxAvailH, signY * (clampedY - anchorY)))

    if let aspect = targetAspect {
      let normRatio = max(0.05, aspect) / max(0.05, imageAspect)
      // Pick the dimension driven further, then clamp to available bounds from anchor.
      let hFromW = w / normRatio
      if hFromW <= maxAvailH {
        h = max(minExtent, hFromW)
        w = h * normRatio
      } else {
        h = maxAvailH
        w = h * normRatio
      }
      if w > maxAvailW {
        w = maxAvailW
        h = w / normRatio
      }
    }

    let x = signX > 0 ? anchorX : (anchorX - w)
    let y = signY > 0 ? anchorY : (anchorY - h)
    return NormalizedRect(x: x, y: y, w: w, h: h).clamped(minExtent: min(minExtent, min(w, h)))
  }
}
