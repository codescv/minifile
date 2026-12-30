import Foundation

/// Execution strategy planned for an image `EditRecipe`.
public enum ImageEditPlan: Equatable, Sendable {
  case noOp
  /// Instant, 0-generation-loss JPEG EXIF Orientation rewrite (rotate/flip only, no crop).
  case losslessExifOrientation(newExifOrientation: Int)
  /// CoreImage GPU crop / rotate / flip render.
  case renderCoreImage(
    outputFormat: String,
    cropPixels: PixelRect?,
    rotateDegrees: Int,
    flipH: Bool)
}

/// Keyframe-aligned video segment with monotonic output presentation start time.
public struct SnappedVideoSegment: Equatable, Sendable {
  public let startMs: Int64
  public let endMs: Int64
  public let outputStartMs: Int64

  public init(startMs: Int64, endMs: Int64, outputStartMs: Int64) {
    self.startMs = startMs
    self.endMs = endMs
    self.outputStartMs = outputStartMs
  }

  public var durationMs: Int64 { max(0, endMs - startMs) }
}

/// Execution strategy planned for a video `EditRecipe`.
public struct VideoEditPlan: Equatable, Sendable {
  public enum Mode: Equatable, Sendable {
    case noOp
    case losslessPassthrough
    case renderWithVideoComposition
    case clipTooShort
    case unsupported(reason: String)
  }

  public let mode: Mode
  public let segments: [SnappedVideoSegment]
  /// Effective deleted middle interval `[start, end]` after outward-expanding keyframe alignment.
  public let actualCutStartMs: Int64?
  public let actualCutEndMs: Int64?
  public let mute: Bool
  public let finalRotationDegrees: Int
  public let crop: NormalizedRect?

  public init(
    mode: Mode,
    segments: [SnappedVideoSegment] = [],
    actualCutStartMs: Int64? = nil,
    actualCutEndMs: Int64? = nil,
    mute: Bool = false,
    finalRotationDegrees: Int = 0,
    crop: NormalizedRect? = nil
  ) {
    self.mode = mode
    self.segments = segments
    self.actualCutStartMs = actualCutStartMs
    self.actualCutEndMs = actualCutEndMs
    self.mute = mute
    self.finalRotationDegrees = finalRotationDegrees
    self.crop = crop
  }

  public var totalOutputDurationMs: Int64 {
    segments.reduce(0) { $0 + $1.durationMs }
  }
}

/// Pure-Swift edit execution planner shared across UI previews, engines, and unit tests.
public enum EditPlanner {
  public static let supportedVideoExtensions: Set<String> = ["mp4", "m4v", "mov", "3gp"]

  /// Plans execution for a still image recipe.
  public static func planImage(
    recipe: EditRecipe,
    sourceExtension: String,
    sourceWidth: Int,
    sourceHeight: Int,
    sourceExifOrientation: Int = 1
  ) -> ImageEditPlan {
    if recipe.isIdentity { return .noOp }

    let ext = sourceExtension.lowercased()
    let isJpeg = (ext == "jpg" || ext == "jpeg")
    if isJpeg && !recipe.hasSpatialCrop {
      let nextOrientation = CoreCropMath.composeExifOrientation(
        current: sourceExifOrientation,
        rotateClockwiseDegrees: recipe.rotate,
        flipH: recipe.flipH)
      return .losslessExifOrientation(newExifOrientation: nextOrientation)
    }

    // Compute rotated display dimensions so PixelRect matches post-rotate/flip output.
    let swapped = (recipe.rotate == 90 || recipe.rotate == 270)
    let displayW = swapped ? sourceHeight : sourceWidth
    let displayH = swapped ? sourceWidth : sourceHeight
    let cropPx: PixelRect? =
      recipe.hasSpatialCrop && recipe.crop != nil
      ? CoreCropMath.pixelCropRect(
        normalized: recipe.crop!,
        imageWidth: max(1, displayW),
        imageHeight: max(1, displayH))
      : nil

    let outFmt: String
    switch ext {
    case "png": outFmt = "png"
    case "heic", "heif": outFmt = "heic"
    default: outFmt = "jpg"
    }

    return .renderCoreImage(
      outputFormat: outFmt,
      cropPixels: cropPx,
      rotateDegrees: recipe.rotate,
      flipH: recipe.flipH)
  }

  /// Plans execution for a video recipe using privacy-safe outward-expanding keyframe snapping:
  /// - Trim start snaps backward (`<= startMs`) to the nearest verified sync frame (NEVER silently
  ///   falling back to `0` when `keyframeMs` only covers timestamps after `startMs`).
  /// - Middle Cut `[cutStart, cutEnd]` snaps segment 1 end `<= cutStart` and segment 2 start
  ///   **forward** (`>= cutEnd`) so deleted frames can NEVER leak back into the exported clip.
  public static func planVideo(
    recipe: EditRecipe,
    durationMs: Int64,
    sourceRotation: Int = 0,
    keyframeMs: [Int64] = [],
    keysComplete: Bool = true,
    containerSupported: Bool = true
  ) -> VideoEditPlan {
    guard containerSupported else {
      return VideoEditPlan(mode: .unsupported(reason: L10n.tr(.galleryEditVideoUnsupported)))
    }
    guard durationMs >= EditRecipe.minSegmentDurationMs else {
      return VideoEditPlan(mode: .clipTooShort)
    }

    let finalRot = EditRecipe.normalizeRotation(sourceRotation + recipe.rotate)
    let spec =
      recipe.video
      ?? VideoEditSpec(keep: [VideoKeepSegment(startMs: 0, endMs: durationMs)], mute: false)
    let rawKeep = spec.keep.isEmpty ? [VideoKeepSegment(startMs: 0, endMs: durationMs)] : spec.keep

    // Identity check: full range, not muted, no rotate/flip/crop.
    let isFullRange =
      rawKeep.count == 1 && rawKeep[0].startMs <= 50 && rawKeep[0].endMs >= durationMs - 50
    if isFullRange && !spec.mute && recipe.rotate == 0 && !recipe.flipH && !recipe.hasSpatialCrop {
      return VideoEditPlan(mode: .noOp, finalRotationDegrees: finalRot)
    }

    let sortedKeys = keyframeMs.filter { $0 >= 0 && $0 <= durationMs }.sorted()
    let hasCrop = recipe.hasSpatialCrop
    let willUsePassthrough = !hasCrop && !recipe.flipH

    var snapped: [SnappedVideoSegment] = []
    var actualCutStart: Int64?
    var actualCutEnd: Int64?
    var cursorOutMs: Int64 = 0

    func resolveHeadStart(_ rawStartMs: Int64) -> Int64? {
      let clamped = max(0, rawStartMs)
      if hasCrop || clamped <= 50 { return clamped }
      if sortedKeys.isEmpty {
        return keysComplete ? clamped : nil
      }
      return snapBackward(clamped, keys: sortedKeys)
    }

    if rawKeep.count == 1 {
      let seg = rawKeep[0]
      guard let s0 = resolveHeadStart(seg.startMs) else {
        return VideoEditPlan(
          mode: .unsupported(reason: L10n.tr(.galleryEditKeyframesUnavailable)))
      }
      let e0 = min(durationMs, seg.endMs)
      guard e0 - s0 >= EditRecipe.minSegmentDurationMs else {
        return VideoEditPlan(mode: .clipTooShort)
      }
      snapped.append(SnappedVideoSegment(startMs: s0, endMs: e0, outputStartMs: 0))
    } else {
      // Privacy guard: a passthrough middle cut MUST have verified sync keyframes so segment 2
      // snaps forward (>= cutEnd) and can NEVER leak deleted frames from the preceding GOP.
      if willUsePassthrough && sortedKeys.isEmpty {
        return VideoEditPlan(
          mode: .unsupported(reason: L10n.tr(.galleryEditKeyframesUnavailable)))
      }
      let seg1 = rawKeep[0]
      let seg2 = rawKeep[1]
      // First segment: start snaps backward (<= start), end stays <= cutStart (never extends into
      // cut).
      guard let s1 = resolveHeadStart(seg1.startMs) else {
        return VideoEditPlan(
          mode: .unsupported(reason: L10n.tr(.galleryEditKeyframesUnavailable)))
      }
      let e1 = min(durationMs, seg1.endMs)
      // Second segment: start snaps FORWARD (>= cutEnd) to guarantee zero frame leak from deleted
      // middle!
      let s2: Int64
      if hasCrop {
        s2 = min(durationMs, seg2.startMs)
      } else if let forward = snapForward(seg2.startMs, keys: sortedKeys, durationMs: durationMs) {
        s2 = forward
      } else if keysComplete {
        s2 = durationMs
      } else {
        return VideoEditPlan(
          mode: .unsupported(reason: L10n.tr(.galleryEditKeyframesUnavailable)))
      }
      let e2 = min(durationMs, seg2.endMs)

      guard e1 - s1 >= EditRecipe.minSegmentDurationMs,
        e2 - s2 >= EditRecipe.minSegmentDurationMs,
        s2 >= e1
      else {
        return VideoEditPlan(mode: .clipTooShort)
      }

      snapped.append(SnappedVideoSegment(startMs: s1, endMs: e1, outputStartMs: cursorOutMs))
      cursorOutMs += (e1 - s1)
      snapped.append(SnappedVideoSegment(startMs: s2, endMs: e2, outputStartMs: cursorOutMs))
      actualCutStart = e1
      actualCutEnd = s2
    }

    let mode: VideoEditPlan.Mode =
      willUsePassthrough ? .losslessPassthrough : .renderWithVideoComposition

    return VideoEditPlan(
      mode: mode,
      segments: snapped,
      actualCutStartMs: actualCutStart,
      actualCutEndMs: actualCutEnd,
      mute: spec.mute,
      finalRotationDegrees: finalRot,
      crop: hasCrop ? recipe.crop : nil)
  }

  /// Largest keyframe `<= targetMs`, or `nil` when `keys` contains no sync frame at or before
  /// `targetMs` (NEVER silently returns `0`, which would undo a head trim on windowed keyframe
  /// scans).
  public static func snapBackward(_ targetMs: Int64, keys: [Int64]) -> Int64? {
    let clamped = max(0, targetMs)
    if clamped == 0 { return 0 }
    var best: Int64? = nil
    for k in keys {
      if k <= clamped {
        best = k
      } else {
        break
      }
    }
    return best
  }

  /// Smallest keyframe `>= targetMs` (outward expansion — NEVER snaps backward into a cut region!),
  /// or `nil` if no keyframe in `keys` is at or after `targetMs`.
  public static func snapForward(_ targetMs: Int64, keys: [Int64], durationMs: Int64) -> Int64? {
    let clamped = min(durationMs, max(0, targetMs))
    for k in keys {
      if k >= clamped {
        return k
      }
    }
    return nil
  }
}
