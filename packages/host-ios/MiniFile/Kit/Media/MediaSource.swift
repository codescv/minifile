import CoreLocation
import Foundation
import Photos
import UIKit

/// Platform-neutral PhotoKit authorization state modeled as a clean finite state machine.
public enum PhotoAuthState: String, Codable, Equatable, Sendable {
  case notDetermined
  case authorized
  case limited
  case denied
  case restricted

  public var canBrowseLibrary: Bool {
    self == .authorized || self == .limited
  }

  public static func from(_ status: PHAuthorizationStatus) -> PhotoAuthState {
    switch status {
    case .notDetermined: return .notDetermined
    case .authorized: return .authorized
    case .limited: return .limited
    case .denied: return .denied
    case .restricted: return .restricted
    @unknown default: return .denied
    }
  }
}

/// Progress update emitted while downloading a full-resolution photo or video from iCloud.
public struct MediaDownloadProgress: Equatable, Sendable {
  public let fraction: Double
  public let isFromCloud: Bool

  public init(fraction: Double, isFromCloud: Bool) {
    self.fraction = min(1.0, max(0.0, fraction))
    self.isFromCloud = isFromCloud
  }
}

/// Typed errors across PhotoKit browsing, iCloud download, staged export, import, and editing.
public enum MediaSourceError: Error, LocalizedError, Equatable, Sendable {
  case unauthorized
  case assetNotFound
  case cloudDownloadFailed(String)
  case insufficientSpace(required: Int64, available: Int64)
  case unsupportedMedia(String)
  case exportFailed(String)
  case clipTooShort
  case cancelled

  public var errorDescription: String? {
    switch self {
    case .unauthorized:
      return L10n.tr(.galleryPermDeniedTitle)
    case .assetNotFound:
      return L10n.tr(.galleryItemUnavailable)
    case .cloudDownloadFailed(let msg):
      return msg.isEmpty ? L10n.tr(.galleryCloudOffline) : msg
    case .insufficientSpace(let req, let avail):
      return L10n.fmt(
        .galleryNotEnoughSpaceFmt, ByteFormat.string(req), ByteFormat.string(avail))
    case .unsupportedMedia(let msg):
      return msg
    case .exportFailed(let msg):
      return msg
    case .clipTooShort:
      return L10n.tr(.galleryEditClipTooShort)
    case .cancelled:
      return L10n.tr(.cancelled)
    }
  }
}

/// Protocol abstracting PhotoKit library access so all permission transitions, fetching, deletion,
/// and iCloud error/cancellation paths are 100% unit-testable with fakes.
@MainActor
public protocol MediaSource: AnyObject {
  var authState: PhotoAuthState { get }
  var totalCount: Int { get }

  /// Refreshes authorization state without prompting (safe on cold launch and
  /// `scenePhase == .active`).
  func refreshAuthorizationStatus()

  /// Explicitly requests `.readWrite` photo library access (only called on user tap).
  func requestReadWriteAccess() async -> PhotoAuthState

  /// Explicitly requests `.addOnly` access (used by `Save to Photos`).
  func requestAddOnlyAccess() async -> PhotoAuthState

  /// Loads or refreshes the library snapshot / lazy fetch result.
  func reload()

  /// Returns items matching `albumId` (nil = whole library).
  func items(inAlbum albumId: String?) -> [GalleryItem]

  /// Returns up to `limit` most recent items for the Home Photos preview card.
  func recentPreviewItems(limit: Int) -> [GalleryItem]

  /// Returns available smart & user albums with non-zero counts.
  func albums() -> [GalleryAlbum]

  /// Fetches a thumbnail without network access (`isNetworkAccessAllowed = false`).
  func requestThumbnail(
    for item: GalleryItem,
    targetSize: CGSize,
    completion: @escaping @MainActor (UIImage?) -> Void
  ) -> Int32

  /// Cancels an in-flight thumbnail or full-image request.
  func cancelRequest(_ requestId: Int32)

  /// Fetches a screen-sized image with optional iCloud download and progress reporting.
  func loadFullImage(
    for item: GalleryItem,
    maxPixelSize: Int,
    allowNetwork: Bool,
    onProgress: @escaping @MainActor (MediaDownloadProgress) -> Void
  ) async throws -> UIImage

  /// Deletes items directly via PhotoKit (single system confirmation prompt).
  func deleteItems(_ items: [GalleryItem]) async throws
}

/// Offline-first place name resolver with bounded `places_cache.json` (<= 512 KB) and strictly
/// opt-in, rate-limited (`1 req/s`, `0.01°` rounded) Apple `CLGeocoder` enrichment.
public actor PlaceNameResolver {
  public static let shared = PlaceNameResolver()
  private static let maxCacheBytes = 512 * 1024

  private let cacheURL: URL
  private var cache: [String: String] = [:]
  private var lastOnlineLookupAt: Date = .distantPast
  private var loaded = false

  public init(directory: URL? = nil) {
    let baseDir =
      directory
      ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("MiniFile", isDirectory: true)
      .appendingPathComponent("gallery", isDirectory: true)
    try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
    cacheURL = baseDir.appendingPathComponent("places_cache.json")
  }

  private func ensureLoaded() {
    guard !loaded else { return }
    loaded = true
    if let data = try? Data(contentsOf: cacheURL),
      let decoded = try? JSONDecoder().decode([String: String].self, from: data)
    {
      cache = decoded
    }
  }

  private func persist() {
    let enc = JSONEncoder()
    enc.outputFormatting = [.sortedKeys]
    guard let data = try? enc.encode(cache) else { return }
    if data.count > Self.maxCacheBytes {
      // Evict half of the entries deterministically if cache approaches 512 KB.
      let keptKeys = Array(cache.keys.sorted().suffix(cache.count / 2))
      var trimmed: [String: String] = [:]
      for k in keptKeys { trimmed[k] = cache[k] }
      cache = trimmed
      guard let smaller = try? enc.encode(cache) else { return }
      try? smaller.write(to: cacheURL, options: [.atomic])
      return
    }
    try? data.write(to: cacheURL, options: [.atomic])
  }

  /// Resolves a display name for `point`. When `allowOnline == false` (the default), strictly zero
  /// network requests are made.
  public func resolve(
    point: GeoPoint,
    clusterId: String? = nil,
    customNames: [String: String] = [:],
    allowOnline: Bool = false,
    language: ResolvedLanguage? = nil
  ) async -> String {
    ensureLoaded()
    let lang = language ?? L10n.currentLanguage
    if let cid = clusterId, let custom = customNames[cid], !custom.isEmpty {
      return custom
    }
    let coordKey = Gazetteer.coordinateCacheKey(for: point)
    if let custom = customNames[coordKey], !custom.isEmpty {
      return custom
    }
    let langKey = "\(lang.rawValue):\(coordKey)"
    if let cached = cache[langKey], !cached.isEmpty {
      return cached
    }

    let offline = Gazetteer.resolveLabel(
      for: point,
      clusterId: clusterId,
      language: lang,
      customNames: customNames)

    guard allowOnline else { return offline }

    // Rate-limit online lookups to 1 request/second and round coordinates to 0.01° (~1.1 km).
    let elapsed = Date().timeIntervalSince(lastOnlineLookupAt)
    if elapsed < 1.0 {
      try? await Task.sleep(nanoseconds: UInt64((1.0 - elapsed) * 1_000_000_000))
    }
    lastOnlineLookupAt = Date()

    let roundedLat = (point.lat * 100.0).rounded() / 100.0
    let roundedLon = (point.lon * 100.0).rounded() / 100.0
    let loc = CLLocation(latitude: roundedLat, longitude: roundedLon)
    let geocoder = CLGeocoder()
    do {
      let placemarks = try await geocoder.reverseGeocodeLocation(loc, preferredLocale: lang.locale)
      if let p = placemarks.first {
        let parts = [p.subLocality, p.locality, p.administrativeArea]
          .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
          .filter { !$0.isEmpty }
        var deduped: [String] = []
        for part in parts where !deduped.contains(part) { deduped.append(part) }
        if !deduped.isEmpty {
          let label = deduped.prefix(2).joined(separator: ", ")
          cache[langKey] = label
          persist()
          return label
        }
      }
    } catch {
      // Fall back quietly to offline label on network/rate-limit failure.
    }
    return offline
  }

  public func clearCache() {
    ensureLoaded()
    cache.removeAll()
    try? FileManager.default.removeItem(at: cacheURL)
  }
}
