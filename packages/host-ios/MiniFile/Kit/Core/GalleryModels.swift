import Foundation

/// High-level media classification for gallery items.
public enum MediaKind: String, Codable, Hashable, Sendable, CaseIterable {
  case image
  case video
}

/// Top-level media type filter in the gallery (not persisted across cold launches).
public enum MediaFilter: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
  case all
  case photos
  case videos

  public var id: String { rawValue }
}

/// Time bucketing granularity for timeline views.
public enum TimeGranularity: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
  case day
  case month
  case year

  public var id: String { rawValue }
}

/// Grouping dimension selectable from the gallery Group By panel.
public enum GalleryGroupMode: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
  case day
  case month
  case year
  case place
  case album

  public var id: String { rawValue }

  public var timeGranularity: TimeGranularity? {
    switch self {
    case .day: return .day
    case .month: return .month
    case .year: return .year
    case .place, .album: return nil
    }
  }
}

/// Thumbnail grid density independent of time granularity.
public enum GridDensity: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
  case large
  case medium
  case small

  public var id: String { rawValue }

  /// Target minimum cell width in points for adaptive landscape / iPad layouts.
  public var minCellPoints: Double {
    switch self {
    case .large: return 120
    case .medium: return 88
    case .small: return 60
    }
  }

  /// Default portrait column count on standard iPhone widths.
  public var portraitColumns: Int {
    switch self {
    case .large: return 3
    case .medium: return 4
    case .small: return 6
    }
  }

  /// Adaptive column count for any container width (portrait, landscape, or iPad).
  public func columns(forWidth width: Double, spacing: Double = 2) -> Int {
    guard width > 0 else { return portraitColumns }
    if width <= 430 {
      return portraitColumns
    }
    let cols = Int(((width + spacing) / (minCellPoints + spacing)).rounded(.down))
    return max(portraitColumns, min(12, cols))
  }
}

/// Sort mode available when the `Videos` filter is active.
public enum VideoSort: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
  case recent
  case largest
  case longest

  public var id: String { rawValue }
}

/// Export transcoding preference for outgoing PhotoKit assets.
public enum PhotoExportFormat: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
  case original
  case compatible

  public var id: String { rawValue }
}

/// WGS-84 geographic coordinate pair with Haversine distance utility.
public struct GeoPoint: Codable, Hashable, Sendable {
  public var lat: Double
  public var lon: Double

  public init(lat: Double, lon: Double) {
    self.lat = lat
    self.lon = lon
  }

  public var isValid: Bool {
    lat.isFinite && lon.isFinite && lat >= -90.0 && lat <= 90.0 && lon >= -180.0 && lon <= 180.0
      && !(abs(lat) < 1e-7 && abs(lon) < 1e-7)
  }

  /// Great-circle distance in kilometers between two coordinates.
  public func distanceKm(to other: GeoPoint) -> Double {
    let earthRadiusKm = 6371.0088
    let dLat = (other.lat - lat) * .pi / 180.0
    let dLon = (other.lon - lon) * .pi / 180.0
    let rLat1 = lat * .pi / 180.0
    let rLat2 = other.lat * .pi / 180.0
    let sinLat = sin(dLat * 0.5)
    let sinLon = sin(dLon * 0.5)
    let a = sinLat * sinLat + cos(rLat1) * cos(rLat2) * sinLon * sinLon
    let c = 2.0 * atan2(sqrt(min(1.0, a)), sqrt(max(0.0, 1.0 - a)))
    return earthRadiusKm * c
  }
}

/// Underlying backing identity of a gallery item.
public enum MediaOrigin: Hashable, Sendable {
  case asset(localIdentifier: String)
  case file(fsId: String, path: String)

  public var stableId: String {
    switch self {
    case .asset(let id): return "ph:\(id)"
    case .file(let fsId, let path): return "vfs:\(fsId):\(VfsPath.normalize(path))"
    }
  }

  public var assetIdentifier: String? {
    if case .asset(let id) = self { return id }
    return nil
  }
}

/// Bitmask describing special media characteristics.
public struct GalleryItemFlags: OptionSet, Hashable, Sendable {
  public let rawValue: Int

  public init(rawValue: Int) {
    self.rawValue = rawValue
  }

  public static let livePhoto = GalleryItemFlags(rawValue: 1 << 0)
  public static let hdr = GalleryItemFlags(rawValue: 1 << 1)
  public static let slowMo = GalleryItemFlags(rawValue: 1 << 2)
  public static let edited = GalleryItemFlags(rawValue: 1 << 3)
  public static let favorite = GalleryItemFlags(rawValue: 1 << 4)
}

/// Lightweight, thread-safe value model representing a photo or video in the gallery.
public struct GalleryItem: Identifiable, Hashable, Sendable {
  public var id: String { origin.stableId }
  public var origin: MediaOrigin
  public var name: String
  public var kind: MediaKind
  public var mime: String
  public var sizeBytes: Int64
  public var bestDate: Date
  public var modifiedDate: Date?
  public var width: Int
  public var height: Int
  public var orientation: Int
  public var durationSeconds: Double
  public var geo: GeoPoint?
  public var flags: GalleryItemFlags
  public var albumId: String?

  public init(
    origin: MediaOrigin,
    name: String,
    kind: MediaKind,
    mime: String = "",
    sizeBytes: Int64 = 0,
    bestDate: Date,
    modifiedDate: Date? = nil,
    width: Int = 0,
    height: Int = 0,
    orientation: Int = 1,
    durationSeconds: Double = 0,
    geo: GeoPoint? = nil,
    flags: GalleryItemFlags = [],
    albumId: String? = nil
  ) {
    self.origin = origin
    self.name = name
    self.kind = kind
    self.mime = mime.isEmpty ? (kind == .video ? "video/mp4" : "image/jpeg") : mime
    self.sizeBytes = max(0, sizeBytes)
    self.bestDate = bestDate
    self.modifiedDate = modifiedDate
    self.width = max(0, width)
    self.height = max(0, height)
    self.orientation = orientation
    self.durationSeconds = max(0, durationSeconds)
    self.geo = geo
    self.flags = flags
    self.albumId = albumId
  }

  public var bestDateMs: Int64 {
    Int64((bestDate.timeIntervalSince1970 * 1000.0).rounded())
  }

  public var durationMs: Int64 {
    Int64((durationSeconds * 1000.0).rounded())
  }

  /// Formatted video duration (`0:42` or `1:02:15`).
  public static func formatDuration(_ seconds: Double) -> String {
    let total = max(0, Int(seconds.rounded(.down)))
    let hours = total / 3600
    let mins = (total % 3600) / 60
    let secs = total % 60
    if hours > 0 {
      return String(format: "%d:%02d:%02d", hours, mins, secs)
    }
    return String(format: "%d:%02d", mins, secs)
  }

  public var formattedDuration: String {
    Self.formatDuration(durationSeconds)
  }
}

/// Summary descriptor for a PhotoKit album / smart album.
public struct GalleryAlbum: Identifiable, Hashable, Sendable {
  public var id: String
  public var title: String
  public var count: Int
  public var coverAssetId: String?
  public var isSmartAlbum: Bool

  public init(
    id: String,
    title: String,
    count: Int,
    coverAssetId: String? = nil,
    isSmartAlbum: Bool = false
  ) {
    self.id = id
    self.title = title
    self.count = count
    self.coverAssetId = coverAssetId
    self.isSmartAlbum = isSmartAlbum
  }
}
