import Foundation

/// Normalized crop rectangle in `[0, 1]^4` after applying rotation & horizontal flip.
public struct NormalizedRect: Codable, Hashable, Sendable {
  public var x: Double
  public var y: Double
  public var w: Double
  public var h: Double

  public static let full = NormalizedRect(x: 0, y: 0, w: 1, h: 1)

  public init(x: Double, y: Double, w: Double, h: Double) {
    self.x = x
    self.y = y
    self.w = w
    self.h = h
  }

  public var maxX: Double { x + w }
  public var maxY: Double { y + h }

  public var isFull: Bool {
    abs(x) < 1e-4 && abs(y) < 1e-4 && abs(w - 1.0) < 1e-4 && abs(h - 1.0) < 1e-4
  }

  /// Clamps origin and extents strictly within `[0, 1]`, preserving minimum size `minExtent`.
  public func clamped(minExtent: Double = 0.02) -> NormalizedRect {
    let minE = min(1.0, max(0.001, minExtent))
    let clampedW = min(1.0, max(minE, w.isFinite ? w : 1.0))
    let clampedH = min(1.0, max(minE, h.isFinite ? h : 1.0))
    let clampedX = min(1.0 - clampedW, max(0.0, x.isFinite ? x : 0.0))
    let clampedY = min(1.0 - clampedH, max(0.0, y.isFinite ? y : 0.0))
    return NormalizedRect(x: clampedX, y: clampedY, w: clampedW, h: clampedH)
  }
}

/// A retained video time segment `[startMs, endMs]` in source milliseconds.
public struct VideoKeepSegment: Codable, Hashable, Sendable {
  public var startMs: Int64
  public var endMs: Int64

  public init(startMs: Int64, endMs: Int64) {
    self.startMs = max(0, startMs)
    self.endMs = max(self.startMs, endMs)
  }

  public var durationMs: Int64 { max(0, endMs - startMs) }

  // Encodes as compact `[startMs, endMs]` pair matching cross-platform EditRecipe JSON schema.
  public init(from decoder: Decoder) throws {
    var c = try decoder.unkeyedContainer()
    let s = try c.decode(Int64.self)
    let e = try c.decode(Int64.self)
    self.init(startMs: s, endMs: e)
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.unkeyedContainer()
    try c.encode(startMs)
    try c.encode(endMs)
  }
}

/// Video-specific editing operations (1 kept range = trim, 2 kept ranges = trim + 1 middle cut).
public struct VideoEditSpec: Codable, Hashable, Sendable {
  public var keep: [VideoKeepSegment]
  public var mute: Bool

  public init(keep: [VideoKeepSegment], mute: Bool = false) {
    self.keep = keep
    self.mute = mute
  }
}

/// Pure, cross-platform non-destructive edit recipe serialized into `PHAdjustmentData`.
public struct EditRecipe: Codable, Hashable, Sendable {
  public static let currentVersion = 1
  public static let adjustmentFormatIdentifier =
    (Bundle.main.bundleIdentifier ?? "com.minifile.explorer") + ".edit"
  public static let adjustmentFormatVersion = "1.0"
  public static let minSegmentDurationMs: Int64 = 500
  public static let maxKeepSegments = 2

  public var v: Int
  public var kind: MediaKind
  /// Clockwise rotation in degrees; always normalized to `{0, 90, 180, 270}`.
  public var rotate: Int {
    didSet { rotate = Self.normalizeRotation(rotate) }
  }
  public var flipH: Bool
  /// Optional normalized crop rectangle applied *after* rotation and flip.
  public var crop: NormalizedRect?
  public var video: VideoEditSpec?

  public init(
    v: Int = EditRecipe.currentVersion,
    kind: MediaKind,
    rotate: Int = 0,
    flipH: Bool = false,
    crop: NormalizedRect? = nil,
    video: VideoEditSpec? = nil
  ) {
    self.v = v
    self.kind = kind
    self.rotate = Self.normalizeRotation(rotate)
    self.flipH = flipH
    self.crop = crop
    self.video = video
  }

  public static func normalizeRotation(_ degrees: Int) -> Int {
    let mod = ((degrees % 360) + 360) % 360
    let snapped = ((mod + 45) / 90) * 90
    return snapped % 360
  }

  public var hasSpatialCrop: Bool {
    guard let c = crop else { return false }
    return !c.isFull
  }

  public var isIdentity: Bool {
    if rotate != 0 || flipH || hasSpatialCrop { return false }
    if kind == .video, let v = video {
      if v.mute { return false }
      if v.keep.count > 1 { return false }
    }
    return true
  }

  /// Validates recipe invariants (`rotate`, `crop`, monotonic non-overlapping `keep` <= 2 segments,
  /// each >= 500 ms).
  public func isValid(videoDurationMs: Int64? = nil) -> Bool {
    guard v == Self.currentVersion else { return false }
    guard [0, 90, 180, 270].contains(rotate) else { return false }
    if let c = crop {
      guard c.x >= -1e-6, c.y >= -1e-6, c.w > 0, c.h > 0,
        c.maxX <= 1.0 + 1e-6, c.maxY <= 1.0 + 1e-6
      else { return false }
    }
    if let vid = video {
      guard !vid.keep.isEmpty, vid.keep.count <= Self.maxKeepSegments else { return false }
      var prevEnd: Int64 = -1
      for seg in vid.keep {
        guard seg.startMs >= 0, seg.endMs > seg.startMs else { return false }
        guard seg.durationMs >= Self.minSegmentDurationMs else { return false }
        if prevEnd >= 0 && seg.startMs <= prevEnd { return false }
        if let total = videoDurationMs, seg.endMs > total + 100 { return false }
        prevEnd = seg.endMs
      }
    }
    return true
  }

  public func encodeAdjustmentData() throws -> Data {
    let enc = JSONEncoder()
    enc.outputFormatting = [.sortedKeys]
    return try enc.encode(self)
  }

  public static func decodeAdjustmentData(_ data: Data) throws -> EditRecipe {
    var recipe = try JSONDecoder().decode(EditRecipe.self, from: data)
    recipe.rotate = normalizeRotation(recipe.rotate)
    return recipe
  }
}
