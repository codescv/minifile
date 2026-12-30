import AVFoundation
import Combine
import Foundation
import Photos
import PhotosUI
import UIKit
import UniformTypeIdentifiers

/// Concrete PhotoKit media source backed by a lazy `PHFetchResult<PHAsset>` cursor,
/// `PHCachingImageManager` scroll preheating, and `PHPhotoLibraryChangeObserver` live updates.
///
/// Cold launch NEVER calls `requestAuthorization`; it only inspects current authorization status.
@MainActor
public final class PhotoLibrarySource: NSObject, ObservableObject, MediaSource {
  public static let shared = PhotoLibrarySource()

  @Published public private(set) var authState: PhotoAuthState = .notDetermined
  @Published public private(set) var totalCount: Int = 0
  @Published public private(set) var revision: UInt64 = 0
  @Published public private(set) var recentPreview: [GalleryItem] = []

  public private(set) var allAssetsResult: PHFetchResult<PHAsset>?
  private let cachingManager = PHCachingImageManager()
  private var assetByIdCache: [String: PHAsset] = [:]
  private var observing = false
  private var memoryWarningObserver: NSObjectProtocol?

  public override init() {
    super.init()
    cachingManager.allowsCachingHighQualityImages = false
    refreshAuthorizationStatus()
    memoryWarningObserver = NotificationCenter.default.addObserver(
      forName: UIApplication.didReceiveMemoryWarningNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor in
        self?.stopCachingAll()
      }
    }
  }

  deinit {
    if let obs = memoryWarningObserver {
      NotificationCenter.default.removeObserver(obs)
    }
    if observing {
      PHPhotoLibrary.shared().unregisterChangeObserver(self)
    }
  }

  // MARK: - Authorization State Machine

  /// Non-prompting status refresh (safe on cold launch and `scenePhase == .active`).
  public func refreshAuthorizationStatus() {
    let next = PhotoAuthState.from(PHPhotoLibrary.authorizationStatus(for: .readWrite))
    let changed = next != authState
    authState = next
    if next.canBrowseLibrary {
      registerObserverIfNeeded()
      if allAssetsResult == nil || changed {
        reload()
      }
    } else {
      allAssetsResult = nil
      assetByIdCache.removeAll()
      totalCount = 0
      recentPreview = []
      if changed { revision &+= 1 }
    }
  }

  public func requestReadWriteAccess() async -> PhotoAuthState {
    let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    let next = PhotoAuthState.from(status)
    authState = next
    if next.canBrowseLibrary {
      registerObserverIfNeeded()
      reload()
    } else {
      allAssetsResult = nil
      totalCount = 0
      recentPreview = []
      revision &+= 1
    }
    return next
  }

  public func requestAddOnlyAccess() async -> PhotoAuthState {
    let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
    return PhotoAuthState.from(status)
  }

  public func presentLimitedLibraryPicker(from presenter: UIViewController) {
    PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: presenter)
  }

  private func registerObserverIfNeeded() {
    guard !observing else { return }
    observing = true
    PHPhotoLibrary.shared().register(self)
  }

  // MARK: - Lazy Fetch & Projection

  public func reload() {
    guard authState.canBrowseLibrary else {
      allAssetsResult = nil
      totalCount = 0
      recentPreview = []
      return
    }
    let opts = PHFetchOptions()
    opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
    opts.predicate = NSPredicate(
      format: "mediaType == %d || mediaType == %d",
      PHAssetMediaType.image.rawValue,
      PHAssetMediaType.video.rawValue)
    let fetched = PHAsset.fetchAssets(with: opts)
    allAssetsResult = fetched
    totalCount = fetched.count
    assetByIdCache.removeAll(keepingCapacity: true)
    recentPreview = materializePrefix(from: fetched, limit: 8)
    revision &+= 1
  }

  /// Fast lazy index lookup without materializing the whole library.
  public func asset(at index: Int) -> PHAsset? {
    guard let result = allAssetsResult, index >= 0, index < result.count else { return nil }
    return result.object(at: index)
  }

  /// Resolves a `PHAsset` by its `localIdentifier` (cached for quick viewer/editor lookup).
  public func asset(forLocalIdentifier id: String) -> PHAsset? {
    if let cached = assetByIdCache[id] { return cached }
    let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil)
    if let first = fetched.firstObject {
      assetByIdCache[id] = first
      return first
    }
    return nil
  }

  /// Batch-resolves `PHAsset` objects preserving requested order.
  public func assets(for items: [GalleryItem]) -> [PHAsset] {
    let ids = items.compactMap { $0.origin.assetIdentifier }
    guard !ids.isEmpty else { return [] }
    let fetched = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
    var byId: [String: PHAsset] = [:]
    fetched.enumerateObjects { asset, _, _ in
      byId[asset.localIdentifier] = asset
    }
    return ids.compactMap { byId[$0] }
  }

  public func recentPreviewItems(limit: Int = 8) -> [GalleryItem] {
    guard let fetched = allAssetsResult else { return [] }
    return materializePrefix(from: fetched, limit: limit)
  }

  public func items(inAlbum albumId: String?) -> [GalleryItem] {
    guard authState.canBrowseLibrary else { return [] }
    return Self.fetchItemsSnapshot(inAlbum: albumId, allAssetsResult: allAssetsResult)
  }

  /// Exposes the current immutable `PHFetchResult` snapshot so views can build `GalleryItem` arrays
  /// off the main thread.
  public func fetchResultSnapshot() -> PHFetchResult<PHAsset>? {
    guard authState.canBrowseLibrary else { return nil }
    return allAssetsResult
  }

  /// Background-safe album enumeration (smart albums + user albums).
  public nonisolated static func fetchAlbumsSnapshot(
    photosTitle: String,
    albumTitle: String
  ) -> [GalleryAlbum] {
    var out: [GalleryAlbum] = []
    let smartSubtypes: [PHAssetCollectionSubtype] = [
      .smartAlbumUserLibrary,
      .smartAlbumFavorites,
      .smartAlbumVideos,
      .smartAlbumScreenshots,
      .smartAlbumLivePhotos,
      .smartAlbumSelfPortraits,
    ]
    let assetOpts = PHFetchOptions()
    assetOpts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
    assetOpts.predicate = NSPredicate(
      format: "mediaType == %d || mediaType == %d",
      PHAssetMediaType.image.rawValue,
      PHAssetMediaType.video.rawValue)

    for subtype in smartSubtypes {
      let cols = PHAssetCollection.fetchAssetCollections(
        with: .smartAlbum, subtype: subtype, options: nil)
      cols.enumerateObjects { col, _, _ in
        let assets = PHAsset.fetchAssets(in: col, options: assetOpts)
        guard assets.count > 0 else { return }
        out.append(
          GalleryAlbum(
            id: col.localIdentifier,
            title: col.localizedTitle ?? photosTitle,
            count: assets.count,
            coverAssetId: assets.firstObject?.localIdentifier,
            isSmartAlbum: true))
      }
    }

    let userCols = PHAssetCollection.fetchAssetCollections(
      with: .album, subtype: .any, options: nil)
    userCols.enumerateObjects { col, _, _ in
      let assets = PHAsset.fetchAssets(in: col, options: assetOpts)
      guard assets.count > 0 else { return }
      out.append(
        GalleryAlbum(
          id: col.localIdentifier,
          title: col.localizedTitle ?? albumTitle,
          count: assets.count,
          coverAssetId: assets.firstObject?.localIdentifier,
          isSmartAlbum: false))
    }

    return out
  }

  /// Lazily populates real video byte sizes off the main thread (used only for `Videos → Largest`).
  public nonisolated static func resolveVideoSizes(for items: [GalleryItem]) -> [GalleryItem] {
    let videoIds = TimelineBuilder.unresolvedVideoAssetIds(in: items)
    guard !videoIds.isEmpty else { return items }
    let fetched = PHAsset.fetchAssets(withLocalIdentifiers: videoIds, options: nil)
    var sizesById: [String: Int64] = [:]
    sizesById.reserveCapacity(fetched.count)
    fetched.enumerateObjects { asset, _, _ in
      let resources = PHAssetResource.assetResources(for: asset)
      let primary =
        resources.first(where: { $0.type == .fullSizeVideo })
        ?? resources.first(where: { $0.type == .video })
        ?? resources.first
      sizesById[asset.localIdentifier] =
        safeResourceFileSize(primary) ?? estimatedFallbackSize(for: asset)
    }
    return items.map { item in
      guard TimelineBuilder.needsVideoSizeResolution(item),
        let id = item.origin.assetIdentifier,
        let resolved = sizesById[id]
      else { return item }
      var copy = item
      copy.sizeBytes = resolved
      return copy
    }
  }

  /// Thread-safe snapshot builder intended for background `Task.detached` execution so large
  /// libraries (50k+ assets) NEVER block `@MainActor`.
  public nonisolated static func fetchItemsSnapshot(
    inAlbum albumId: String?,
    allAssetsResult: PHFetchResult<PHAsset>?
  ) -> [GalleryItem] {
    let fetchResult: PHFetchResult<PHAsset>
    if let aid = albumId, !aid.isEmpty {
      let collections = PHAssetCollection.fetchAssetCollections(
        withLocalIdentifiers: [aid], options: nil)
      guard let col = collections.firstObject else { return [] }
      let opts = PHFetchOptions()
      opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
      opts.predicate = NSPredicate(
        format: "mediaType == %d || mediaType == %d",
        PHAssetMediaType.image.rawValue,
        PHAssetMediaType.video.rawValue)
      fetchResult = PHAsset.fetchAssets(in: col, options: opts)
    } else if let all = allAssetsResult {
      fetchResult = all
    } else {
      return []
    }

    var out: [GalleryItem] = []
    out.reserveCapacity(fetchResult.count)
    fetchResult.enumerateObjects { asset, _, _ in
      out.append(Self.makeItem(from: asset, albumId: albumId))
    }
    return out
  }

  /// Lazily resolves real filename (preserving original stem for edited assets instead of
  /// `FullSizeRender`) and exact byte size off the hot path (for Details sheet / Videos Largest
  /// sort).
  public nonisolated static func resolveMetadata(for asset: PHAsset) -> (
    name: String, sizeBytes: Int64, isEdited: Bool
  ) {
    let kind: MediaKind = asset.mediaType == .video ? .video : .image
    let resources = PHAssetResource.assetResources(for: asset)
    let origRes = resources.first { $0.type == (kind == .video ? .video : .photo) }
    let fullRes = resources.first { $0.type == (kind == .video ? .fullSizeVideo : .fullSizePhoto) }
    let primaryRes = fullRes ?? origRes ?? resources.first
    let isEdited =
      fullRes != nil || resources.contains(where: { $0.type == .adjustmentData })

    let utiExt = primaryRes.flatMap { UTType($0.uniformTypeIdentifier)?.preferredFilenameExtension }
    let name: String
    if isEdited {
      name = ExportNaming.resolveEditedAssetFilename(
        originalAssetFilename: origRes?.originalFilename,
        renderedResourceFilename: fullRes?.originalFilename ?? primaryRes?.originalFilename,
        renderedUTIExtension: utiExt,
        kind: kind)
    } else {
      name =
        origRes?.originalFilename
        ?? primaryRes?.originalFilename
        ?? (kind == .video ? "VIDEO.mov" : "IMG.heic")
    }

    let sizeBytes = safeResourceFileSize(primaryRes) ?? estimatedFallbackSize(for: asset)
    return (name, sizeBytes, isEdited)
  }

  /// Safely reads `PHAssetResource` byte size without risking `NSUndefinedKeyException`.
  public nonisolated static func safeResourceFileSize(_ resource: PHAssetResource?) -> Int64? {
    guard let res = resource else { return nil }
    let sel = NSSelectorFromString("fileSize")
    guard res.responds(to: sel), let num = res.value(forKey: "fileSize") as? NSNumber else {
      return nil
    }
    return num.int64Value
  }

  private nonisolated static func estimatedFallbackSize(for asset: PHAsset) -> Int64 {
    if asset.mediaType == .video {
      return Int64(max(1.0, asset.duration) * 1_500_000)
    }
    return Int64(max(64_000, asset.pixelWidth * asset.pixelHeight / 4))
  }

  /// Enumerates non-empty smart albums (Recents, Favorites, Videos, Screenshots) and user albums.
  public func albums() -> [GalleryAlbum] {
    guard authState.canBrowseLibrary else { return [] }
    var out: [GalleryAlbum] = []
    let smartSubtypes: [PHAssetCollectionSubtype] = [
      .smartAlbumUserLibrary,
      .smartAlbumFavorites,
      .smartAlbumVideos,
      .smartAlbumScreenshots,
      .smartAlbumLivePhotos,
      .smartAlbumSelfPortraits,
    ]
    let assetOpts = PHFetchOptions()
    assetOpts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
    assetOpts.predicate = NSPredicate(
      format: "mediaType == %d || mediaType == %d",
      PHAssetMediaType.image.rawValue,
      PHAssetMediaType.video.rawValue)

    for subtype in smartSubtypes {
      let cols = PHAssetCollection.fetchAssetCollections(
        with: .smartAlbum, subtype: subtype, options: nil)
      cols.enumerateObjects { col, _, _ in
        let assets = PHAsset.fetchAssets(in: col, options: assetOpts)
        guard assets.count > 0 else { return }
        out.append(
          GalleryAlbum(
            id: col.localIdentifier,
            title: col.localizedTitle ?? L10n.tr(.galleryPhotos),
            count: assets.count,
            coverAssetId: assets.firstObject?.localIdentifier,
            isSmartAlbum: true))
      }
    }

    let userCols = PHAssetCollection.fetchAssetCollections(
      with: .album, subtype: .any, options: nil)
    userCols.enumerateObjects { col, _, _ in
      let assets = PHAsset.fetchAssets(in: col, options: assetOpts)
      guard assets.count > 0 else { return }
      out.append(
        GalleryAlbum(
          id: col.localIdentifier,
          title: col.localizedTitle ?? L10n.tr(.galleryGroupAlbum),
          count: assets.count,
          coverAssetId: assets.firstObject?.localIdentifier,
          isSmartAlbum: false))
    }

    return out
  }

  // MARK: - Caching & Image Requests

  /// Grid thumbnail request: strictly `isNetworkAccessAllowed = false` so scrolling never stalls on
  /// iCloud and no deceptive cloud badges are drawn.
  @discardableResult
  public func requestThumbnail(
    for item: GalleryItem,
    targetSize: CGSize,
    completion: @escaping @MainActor (UIImage?) -> Void
  ) -> Int32 {
    guard let assetId = item.origin.assetIdentifier, let asset = asset(forLocalIdentifier: assetId)
    else {
      completion(nil)
      return PHInvalidImageRequestID
    }
    return requestThumbnail(for: asset, targetSize: targetSize, completion: completion)
  }

  @discardableResult
  public func requestThumbnail(
    for asset: PHAsset,
    targetSize: CGSize,
    completion: @escaping @MainActor (UIImage?) -> Void
  ) -> Int32 {
    let opts = PHImageRequestOptions()
    opts.deliveryMode = .opportunistic
    opts.resizeMode = .fast
    opts.isNetworkAccessAllowed = false
    return cachingManager.requestImage(
      for: asset,
      targetSize: targetSize,
      contentMode: .aspectFill,
      options: opts
    ) { image, _ in
      Task { @MainActor in
        completion(image)
      }
    }
  }

  public func startCaching(assetIds: [String], targetSize: CGSize) {
    let list = assetIds.compactMap { asset(forLocalIdentifier: $0) }
    guard !list.isEmpty else { return }
    let opts = PHImageRequestOptions()
    opts.deliveryMode = .opportunistic
    opts.resizeMode = .fast
    opts.isNetworkAccessAllowed = false
    cachingManager.startCachingImages(
      for: list, targetSize: targetSize, contentMode: .aspectFill, options: opts)
  }

  public func stopCaching(assetIds: [String], targetSize: CGSize) {
    let list = assetIds.compactMap { asset(forLocalIdentifier: $0) }
    guard !list.isEmpty else { return }
    let opts = PHImageRequestOptions()
    opts.deliveryMode = .opportunistic
    opts.resizeMode = .fast
    opts.isNetworkAccessAllowed = false
    cachingManager.stopCachingImages(
      for: list, targetSize: targetSize, contentMode: .aspectFill, options: opts)
  }

  public func stopCachingAll() {
    cachingManager.stopCachingImagesForAllAssets()
  }

  public func cancelRequest(_ requestId: Int32) {
    if requestId != PHInvalidImageRequestID {
      cachingManager.cancelImageRequest(requestId)
    }
  }

  /// Loads a high-resolution image for the immersive viewer, downsampled safely via `ImageIO` and
  /// reporting iCloud download progress when `allowNetwork == true`.
  public func loadFullImage(
    for item: GalleryItem,
    maxPixelSize: Int,
    allowNetwork: Bool,
    onProgress: @escaping @MainActor (MediaDownloadProgress) -> Void
  ) async throws -> UIImage {
    guard let assetId = item.origin.assetIdentifier, let asset = asset(forLocalIdentifier: assetId)
    else {
      throw MediaSourceError.assetNotFound
    }
    return try await loadFullImage(
      for: asset, maxPixelSize: maxPixelSize, allowNetwork: allowNetwork, onProgress: onProgress)
  }

  public func loadFullImage(
    for asset: PHAsset,
    maxPixelSize: Int,
    allowNetwork: Bool,
    version: PHImageRequestOptionsVersion = .current,
    onProgress: @escaping @MainActor (MediaDownloadProgress) -> Void
  ) async throws -> UIImage {
    let clampedPx = min(4096, max(512, maxPixelSize))
    let requestBox = RequestIdBox()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { cont in
        var resumed = false
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.version = version
        opts.isNetworkAccessAllowed = allowNetwork
        opts.progressHandler = { progress, _, _, _ in
          Task { @MainActor in
            onProgress(MediaDownloadProgress(fraction: progress, isFromCloud: true))
          }
        }
        let reqId = PHImageManager.default().requestImageDataAndOrientation(
          for: asset, options: opts
        ) { data, _, _, info in
          guard !resumed else { return }
          if let cancelled = info?[PHImageCancelledKey] as? Bool, cancelled {
            resumed = true
            cont.resume(throwing: MediaSourceError.cancelled)
            return
          }
          if let err = info?[PHImageErrorKey] as? Error {
            resumed = true
            cont.resume(throwing: MediaSourceError.cloudDownloadFailed(err.localizedDescription))
            return
          }
          guard let data = data else {
            resumed = true
            cont.resume(
              throwing: MediaSourceError.cloudDownloadFailed(L10n.tr(.galleryCloudOffline)))
            return
          }
          resumed = true
          // Decode off the main thread so 48 MP HEIC downsampling never stalls UI
          // scrolling/swiping.
          DispatchQueue.global(qos: .userInitiated).async {
            if let img = ThumbnailPipeline.downsampleImage(data: data, maxPixelSize: clampedPx) {
              cont.resume(returning: img)
            } else {
              cont.resume(throwing: MediaSourceError.unsupportedMedia(L10n.tr(.imageUnsupported)))
            }
          }
        }
        requestBox.set(reqId)
      }
    } onCancel: {
      if let id = requestBox.take() {
        PHImageManager.default().cancelImageRequest(id)
      }
    }
  }

  /// Requests a `PHLivePhoto` for long-press playback in the immersive viewer.
  public func loadLivePhoto(
    for asset: PHAsset,
    targetSize: CGSize,
    allowNetwork: Bool = true
  ) async -> PHLivePhoto? {
    await withCheckedContinuation { cont in
      var resumed = false
      let opts = PHLivePhotoRequestOptions()
      opts.deliveryMode = .highQualityFormat
      opts.isNetworkAccessAllowed = allowNetwork
      PHImageManager.default().requestLivePhoto(
        for: asset, targetSize: targetSize, contentMode: .aspectFit, options: opts
      ) { livePhoto, info in
        let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
        if degraded { return }
        guard !resumed else { return }
        resumed = true
        cont.resume(returning: livePhoto)
      }
    }
  }

  /// Loads an `AVPlayerItem` (and underlying `AVAsset`) for video playback & editing.
  public func loadPlayerItem(
    for asset: PHAsset,
    allowNetwork: Bool = true,
    onProgress: @escaping @MainActor (MediaDownloadProgress) -> Void = { _ in }
  ) async throws -> AVPlayerItem {
    let requestBox = RequestIdBox()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { cont in
        var resumed = false
        let opts = PHVideoRequestOptions()
        opts.version = .current
        opts.deliveryMode = .highQualityFormat
        opts.isNetworkAccessAllowed = allowNetwork
        opts.progressHandler = { progress, _, _, _ in
          Task { @MainActor in
            onProgress(MediaDownloadProgress(fraction: progress, isFromCloud: true))
          }
        }
        let reqId = PHImageManager.default().requestPlayerItem(forVideo: asset, options: opts) {
          playerItem, info in
          guard !resumed else { return }
          if let cancelled = info?[PHImageCancelledKey] as? Bool, cancelled {
            resumed = true
            cont.resume(throwing: MediaSourceError.cancelled)
            return
          }
          if let err = info?[PHImageErrorKey] as? Error {
            resumed = true
            cont.resume(throwing: MediaSourceError.cloudDownloadFailed(err.localizedDescription))
            return
          }
          if let item = playerItem {
            resumed = true
            cont.resume(returning: item)
          } else {
            resumed = true
            cont.resume(
              throwing: MediaSourceError.cloudDownloadFailed(L10n.tr(.galleryCloudOffline)))
          }
        }
        requestBox.set(reqId)
      }
    } onCancel: {
      if let id = requestBox.take() {
        PHImageManager.default().cancelImageRequest(id)
      }
    }
  }

  /// Loads an `AVAsset` for video editing.
  public func loadAVAsset(
    for asset: PHAsset,
    allowNetwork: Bool = true,
    onProgress: @escaping @MainActor (MediaDownloadProgress) -> Void = { _ in }
  ) async throws -> AVAsset {
    let requestBox = RequestIdBox()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { cont in
        var resumed = false
        let opts = PHVideoRequestOptions()
        opts.version = .current
        opts.deliveryMode = .highQualityFormat
        opts.isNetworkAccessAllowed = allowNetwork
        opts.progressHandler = { progress, _, _, _ in
          Task { @MainActor in
            onProgress(MediaDownloadProgress(fraction: progress, isFromCloud: true))
          }
        }
        let reqId = PHImageManager.default().requestAVAsset(forVideo: asset, options: opts) {
          avAsset, _, info in
          guard !resumed else { return }
          if let cancelled = info?[PHImageCancelledKey] as? Bool, cancelled {
            resumed = true
            cont.resume(throwing: MediaSourceError.cancelled)
            return
          }
          if let err = info?[PHImageErrorKey] as? Error {
            resumed = true
            cont.resume(throwing: MediaSourceError.cloudDownloadFailed(err.localizedDescription))
            return
          }
          if let avAsset = avAsset {
            resumed = true
            cont.resume(returning: avAsset)
          } else {
            resumed = true
            cont.resume(
              throwing: MediaSourceError.cloudDownloadFailed(L10n.tr(.galleryCloudOffline)))
          }
        }
        requestBox.set(reqId)
      }
    } onCancel: {
      if let id = requestBox.take() {
        PHImageManager.default().cancelImageRequest(id)
      }
    }
  }

  // MARK: - Deletion (Single System Confirmation Prompt)

  public func deleteItems(_ items: [GalleryItem]) async throws {
    let targets = assets(for: items)
    guard !targets.isEmpty else { return }
    try await PHPhotoLibrary.shared().performChanges {
      PHAssetChangeRequest.deleteAssets(targets as NSFastEnumeration)
    }
  }

  // MARK: - Helpers

  private func materializePrefix(from fetched: PHFetchResult<PHAsset>, limit: Int) -> [GalleryItem]
  {
    let count = min(fetched.count, max(0, limit))
    guard count > 0 else { return [] }
    var out: [GalleryItem] = []
    out.reserveCapacity(count)
    for idx in 0..<count {
      let asset = fetched.object(at: idx)
      assetByIdCache[asset.localIdentifier] = asset
      out.append(Self.makeItem(from: asset))
    }
    return out
  }

  /// Zero-DB-hit lightweight projection from `PHAsset` direct properties (never calls
  /// `PHAssetResource.assetResources(for:)` on the hot path).
  public nonisolated static func makeItem(from asset: PHAsset, albumId: String? = nil)
    -> GalleryItem
  {
    let kind: MediaKind = asset.mediaType == .video ? .video : .image
    var flags: GalleryItemFlags = []
    if asset.mediaSubtypes.contains(.photoLive) { flags.insert(.livePhoto) }
    if asset.mediaSubtypes.contains(.photoHDR) { flags.insert(.hdr) }
    if asset.mediaSubtypes.contains(.videoHighFrameRate) { flags.insert(.slowMo) }
    if asset.isFavorite { flags.insert(.favorite) }

    var geo: GeoPoint?
    if let loc = asset.location {
      let pt = GeoPoint(lat: loc.coordinate.latitude, lon: loc.coordinate.longitude)
      if pt.isValid { geo = pt }
    }

    let shortId = String(asset.localIdentifier.prefix(8))
    let name = kind == .video ? "VID_\(shortId).mov" : "IMG_\(shortId).heic"
    // Leave `sizeBytes = 0` on the zero-DB-hit hot path so `Videos → Largest` knows to lazily
    // resolve real `PHAssetResource` byte sizes via `resolveVideoSizes(for:)`.
    let sizeBytes: Int64 = 0

    let bestDate = asset.creationDate ?? asset.modificationDate ?? Date(timeIntervalSince1970: 0)
    return GalleryItem(
      origin: .asset(localIdentifier: asset.localIdentifier),
      name: name,
      kind: kind,
      mime: kind == .video ? "video/quicktime" : "image/heic",
      sizeBytes: sizeBytes,
      bestDate: bestDate,
      modifiedDate: asset.modificationDate,
      width: asset.pixelWidth,
      height: asset.pixelHeight,
      orientation: 1,
      durationSeconds: asset.duration,
      geo: geo,
      flags: flags,
      albumId: albumId)
  }
}

extension PhotoLibrarySource: PHPhotoLibraryChangeObserver {
  public nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
    Task { @MainActor [weak self] in
      guard let self = self else { return }
      guard let current = self.allAssetsResult else { return }
      // No-op when unrelated library metadata changed (e.g. album edits outside our fetch result).
      guard let details = changeInstance.changeDetails(for: current) else { return }
      self.allAssetsResult = details.fetchResultAfterChanges
      self.totalCount = details.fetchResultAfterChanges.count
      self.assetByIdCache.removeAll(keepingCapacity: true)
      self.recentPreview = self.materializePrefix(from: details.fetchResultAfterChanges, limit: 8)
      self.revision &+= 1
    }
  }
}

private final class RequestIdBox: @unchecked Sendable {
  private let lock = NSLock()
  private var id: PHImageRequestID?

  func set(_ value: PHImageRequestID) {
    lock.lock()
    id = value
    lock.unlock()
  }

  func take() -> PHImageRequestID? {
    lock.lock()
    defer { lock.unlock() }
    let v = id
    id = nil
    return v
  }
}
