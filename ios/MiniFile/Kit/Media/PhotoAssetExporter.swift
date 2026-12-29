import AVFoundation
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

/// Staged "materialize-before-send" exporter for PhotoKit assets.
///
/// Exports selected assets into `Caches/MiniFilePhotosOutbox/<session>/` with up to 2 concurrent
/// workers, resolves iCloud assets *before* the user switches to a no-internet Android LOHS
/// hotspot, applies optional `Most compatible` transcoding and `Remove location` metadata
/// stripping, and returns a temporary `LocalFileSystem` + `[VfsItem]` with exact known byte sizes.
public enum PhotoAssetExporter {
  public static let safetyMarginBytes: Int64 = 200 * 1024 * 1024  // 200 MB
  public static let maxConcurrentExports = 2

  /// Options controlling staged export format and privacy stripping.
  public struct Options: Equatable, Sendable {
    public var format: PhotoExportFormat
    public var removeLocation: Bool
    public var includeLivePhotoVideo: Bool

    public init(
      format: PhotoExportFormat = .original,
      removeLocation: Bool = false,
      includeLivePhotoVideo: Bool = false
    ) {
      self.format = format
      self.removeLocation = removeLocation
      self.includeLivePhotoVideo = includeLivePhotoVideo
    }
  }

  /// Holds a materialized temporary outbox directory wrapped as a `LocalFileSystem`.
  public final class ExportSession: @unchecked Sendable {
    public let sessionDir: URL
    public let fileSystem: LocalFileSystem
    public let items: [VfsItem]
    public let urls: [URL]
    public let failures: [String]
    private let lock = NSLock()
    private var cleaned = false

    public init(
      sessionDir: URL,
      fileSystem: LocalFileSystem,
      items: [VfsItem],
      urls: [URL],
      failures: [String]
    ) {
      self.sessionDir = sessionDir
      self.fileSystem = fileSystem
      self.items = items
      self.urls = urls
      self.failures = failures
    }

    public func cleanup() {
      lock.lock()
      let shouldClean = !cleaned
      cleaned = true
      lock.unlock()
      if shouldClean {
        try? FileManager.default.removeItem(at: sessionDir)
      }
    }
  }

  public static func defaultOutboxBaseURL() -> URL {
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("MiniFilePhotosOutbox", isDirectory: true)
  }

  /// Removes stale temporary outbox sessions older than `maxAge` (default 24 hours).
  @discardableResult
  public static func cleanupStaleSessions(
    baseURL: URL? = nil,
    olderThan maxAge: TimeInterval = 24 * 3600,
    now: Date = Date()
  ) -> Int {
    let dir = baseURL ?? defaultOutboxBaseURL()
    guard
      let entries = try? FileManager.default.contentsOfDirectory(
        at: dir,
        includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
        options: [])
    else { return 0 }

    var removed = 0
    for entry in entries {
      let values = try? entry.resourceValues(forKeys: [
        .contentModificationDateKey, .creationDateKey,
      ])
      let ts = values?.contentModificationDate ?? values?.creationDate ?? .distantPast
      if now.timeIntervalSince(ts) > maxAge {
        try? FileManager.default.removeItem(at: entry)
        removed += 1
      }
    }
    return removed
  }

  /// Verifies free disk space covers `estimatedBytes + safetyMarginBytes` before writing any bytes.
  public static func preflightFreeSpace(
    estimatedBytes: Int64,
    safetyMarginBytes: Int64 = PhotoAssetExporter.safetyMarginBytes,
    availableBytesOverride: Int64? = nil,
    volumeURL: URL? = nil
  ) throws {
    let required = max(0, estimatedBytes) + max(0, safetyMarginBytes)
    let available: Int64
    if let override = availableBytesOverride {
      available = override
    } else {
      let target = volumeURL ?? defaultOutboxBaseURL()
      try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
      let vals = try? target.resourceValues(forKeys: [
        .volumeAvailableCapacityForImportantUsageKey,
        .volumeAvailableCapacityKey,
      ])
      available =
        vals?.volumeAvailableCapacityForImportantUsage
        ?? Int64(vals?.volumeAvailableCapacity ?? 0)
    }
    if available < required {
      throw MediaSourceError.insufficientSpace(required: required, available: available)
    }
  }

  /// Estimates total outgoing bytes for preflight space verification.
  public static func estimatedSize(for assets: [PHAsset], includeLiveVideo: Bool) -> Int64 {
    var total: Int64 = 0
    for asset in assets {
      let resources = PHAssetResource.assetResources(for: asset)
      let primary = preferredPrimaryResource(in: resources, mediaType: asset.mediaType)
      if let bytes = PhotoLibrarySource.safeResourceFileSize(primary) {
        total += bytes
      } else {
        total +=
          asset.mediaType == .video
          ? Int64(max(1.0, asset.duration) * 2_000_000)
          : 4 * 1024 * 1024
      }
      if includeLiveVideo,
        let paired = preferredPairedVideoResource(in: resources),
        let bytes = PhotoLibrarySource.safeResourceFileSize(paired)
      {
        total += bytes
      }
    }
    return total
  }

  /// Materializes `assets` into a fresh `Caches/MiniFilePhotosOutbox/<session>/` folder using at
  /// most 2 concurrent workers, preserving `creationDate` as `mtime`.
  public static func export(
    assets: [PHAsset],
    options: Options = Options(),
    baseURL: URL? = nil,
    progress: FileOperations.ProgressHandler? = nil
  ) async throws -> ExportSession {
    guard !assets.isEmpty else {
      throw MediaSourceError.exportFailed(L10n.tr(.galleryErrNoItemsSelected))
    }
    let estBytes = estimatedSize(for: assets, includeLiveVideo: options.includeLivePhotoVideo)
    let base = baseURL ?? defaultOutboxBaseURL()
    try preflightFreeSpace(estimatedBytes: estBytes, volumeURL: base)

    let sessionDir = base.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
    try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)

    let totalCount = assets.count
    let title = L10n.fmt(.galleryPreparingItemsFmt, totalCount)
    let nameRegistry = NameRegistry()
    let counter = ProgressCounter(total: totalCount, title: title, handler: progress)

    var exportedURLs: [URL] = []
    var failures: [String] = []

    do {
      try await withThrowingTaskGroup(of: (Int, [URL], String?).self) { group in
        var nextIndex = 0
        func enqueueNext() {
          guard nextIndex < assets.count else { return }
          let idx = nextIndex
          let asset = assets[idx]
          nextIndex += 1
          group.addTask {
            try Task.checkCancellation()
            do {
              let urls = try await exportSingleAsset(
                asset,
                index: idx,
                total: totalCount,
                into: sessionDir,
                options: options,
                nameRegistry: nameRegistry,
                counter: counter)
              counter.markCompleted(itemName: urls.first?.lastPathComponent ?? "")
              return (idx, urls, nil)
            } catch is CancellationError {
              throw CancellationError()
            } catch {
              let label =
                preferredPrimaryResource(
                  in: PHAssetResource.assetResources(for: asset), mediaType: asset.mediaType)?
                .originalFilename ?? "Item \(idx + 1)"
              counter.markCompleted(itemName: label)
              return (idx, [], "\(label): \(error.localizedDescription)")
            }
          }
        }

        for _ in 0..<min(maxConcurrentExports, assets.count) {
          enqueueNext()
        }

        var ordered: [(Int, [URL], String?)] = []
        while let result = try await group.next() {
          ordered.append(result)
          enqueueNext()
        }
        ordered.sort { $0.0 < $1.0 }
        for (_, urls, fail) in ordered {
          exportedURLs.append(contentsOf: urls)
          if let f = fail { failures.append(f) }
        }
      }
    } catch {
      try? FileManager.default.removeItem(at: sessionDir)
      throw error
    }

    if exportedURLs.isEmpty {
      try? FileManager.default.removeItem(at: sessionDir)
      throw MediaSourceError.exportFailed(failures.first ?? L10n.tr(.galleryCloudOffline))
    }

    let fs = LocalFileSystem(
      id: "photos-outbox-\(sessionDir.lastPathComponent.prefix(8))",
      displayName: L10n.tr(.galleryPhotos),
      rootURL: sessionDir,
      readOnly: true)
    let vfsItems = exportedURLs.map { VfsItem(fs: fs, path: "/" + $0.lastPathComponent) }
    return ExportSession(
      sessionDir: sessionDir,
      fileSystem: fs,
      items: vfsItems,
      urls: exportedURLs,
      failures: failures)
  }

  /// Prefers `.fullSizePhoto` / `.fullSizeVideo` (current edited version) over unedited originals.
  public static func preferredPrimaryResource(
    in resources: [PHAssetResource],
    mediaType: PHAssetMediaType
  ) -> PHAssetResource? {
    if mediaType == .video {
      return resources.first { $0.type == .fullSizeVideo }
        ?? resources.first { $0.type == .video }
        ?? resources.first
    }
    return resources.first { $0.type == .fullSizePhoto }
      ?? resources.first { $0.type == .photo }
      ?? resources.first
  }

  public static func preferredPairedVideoResource(in resources: [PHAssetResource])
    -> PHAssetResource?
  {
    resources.first { $0.type == .fullSizePairedVideo }
      ?? resources.first { $0.type == .pairedVideo }
  }

  // MARK: - Single Asset Materialization

  private static func exportSingleAsset(
    _ asset: PHAsset,
    index: Int,
    total: Int,
    into sessionDir: URL,
    options: Options,
    nameRegistry: NameRegistry,
    counter: ProgressCounter
  ) async throws -> [URL] {
    try Task.checkCancellation()
    let resources = PHAssetResource.assetResources(for: asset)
    guard let primary = preferredPrimaryResource(in: resources, mediaType: asset.mediaType) else {
      throw MediaSourceError.assetNotFound
    }

    let kind: MediaKind = asset.mediaType == .video ? .video : .image
    let origRes = resources.first { $0.type == (kind == .video ? .video : .photo) }
    let fullRes = resources.first { $0.type == (kind == .video ? .fullSizeVideo : .fullSizePhoto) }
    let utiExt = UTType(primary.uniformTypeIdentifier)?.preferredFilenameExtension
    let resolvedSourceName: String =
      (fullRes != nil)
      ? ExportNaming.resolveEditedAssetFilename(
        originalAssetFilename: origRes?.originalFilename,
        renderedResourceFilename: fullRes?.originalFilename,
        renderedUTIExtension: utiExt,
        kind: kind)
      : (origRes?.originalFilename ?? primary.originalFilename)

    let rawName = ExportNaming.sanitizeFilename(resolvedSourceName)
    let rawTemp = sessionDir.appendingPathComponent(
      ".raw-\(UUID().uuidString.prefix(8))-\(rawName)")
    defer { try? FileManager.default.removeItem(at: rawTemp) }

    try await writeResource(primary, to: rawTemp) { fraction in
      if fraction > 0 && fraction < 1 {
        counter.reportCloudProgress(itemIndex: index + 1, itemName: rawName)
      }
    }

    let finalName = nameRegistry.reserve(
      originalName: resolvedSourceName,
      kind: kind,
      format: options.format)
    let destURL = sessionDir.appendingPathComponent(finalName)

    if kind == .image {
      let srcExt = VfsPath.fileExtension(rawName)
      let needsTranscode =
        (options.format == .compatible) && !["jpg", "jpeg", "png", "gif"].contains(srcExt)
      if needsTranscode || options.removeLocation {
        try processImageFile(
          from: rawTemp,
          to: destURL,
          convertToJpeg: needsTranscode,
          stripLocation: options.removeLocation)
      } else {
        try FileManager.default.moveItem(at: rawTemp, to: destURL)
      }
    } else {
      let srcExt = VfsPath.fileExtension(rawName)
      let needsTranscode = (options.format == .compatible) && srcExt != "mp4"
      if needsTranscode || options.removeLocation {
        try await processVideoFile(
          from: rawTemp,
          to: destURL,
          convertToMp4: needsTranscode,
          stripLocation: options.removeLocation)
      } else {
        try FileManager.default.moveItem(at: rawTemp, to: destURL)
      }
    }

    applyCreationDate(asset.creationDate, to: destURL)
    var results = [destURL]

    // Optional Live Photo paired .MOV alongside original still image.
    if kind == .image,
      options.format == .original,
      options.includeLivePhotoVideo,
      let paired = preferredPairedVideoResource(in: resources)
    {
      let stem = VfsPath.splitExtension(finalName).base
      let pairedName = nameRegistry.reserveExact("\(stem).mov")
      let pairedURL = sessionDir.appendingPathComponent(pairedName)
      let pairedRaw = sessionDir.appendingPathComponent(
        ".raw-lp-\(UUID().uuidString.prefix(8)).mov")
      defer { try? FileManager.default.removeItem(at: pairedRaw) }
      if (try? await writeResource(paired, to: pairedRaw, onProgress: { _ in })) != nil {
        if options.removeLocation {
          try? await processVideoFile(
            from: pairedRaw, to: pairedURL, convertToMp4: false, stripLocation: true)
        } else {
          try? FileManager.default.moveItem(at: pairedRaw, to: pairedURL)
        }
        if FileManager.default.fileExists(atPath: pairedURL.path) {
          applyCreationDate(asset.creationDate, to: pairedURL)
          results.append(pairedURL)
        }
      }
    }

    return results
  }

  /// Streams a `PHAssetResource` directly to disk via `requestData` + `FileHandle`, supporting
  /// immediate task cancellation via `PHAssetResourceManager.cancelDataRequest`.
  private static func writeResource(
    _ resource: PHAssetResource,
    to destURL: URL,
    onProgress: @escaping @Sendable (Double) -> Void
  ) async throws {
    FileManager.default.createFile(atPath: destURL.path, contents: nil)
    let handle = try FileHandle(forWritingTo: destURL)
    let reqBox = ResourceRequestBox()
    let writeErrBox = ErrorBox()
    do {
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
          let opts = PHAssetResourceRequestOptions()
          opts.isNetworkAccessAllowed = true
          opts.progressHandler = { progress in
            onProgress(progress)
          }
          let reqId = PHAssetResourceManager.default().requestData(
            for: resource,
            options: opts,
            dataReceivedHandler: { chunk in
              guard writeErrBox.get() == nil else { return }
              do {
                try handle.write(contentsOf: chunk)
              } catch {
                writeErrBox.set(error)
                if let id = reqBox.take() {
                  PHAssetResourceManager.default().cancelDataRequest(id)
                }
              }
            },
            completionHandler: { error in
              try? handle.close()
              if let wErr = writeErrBox.get() {
                cont.resume(throwing: wErr)
              } else if let err = error {
                cont.resume(throwing: err)
              } else {
                cont.resume()
              }
            })
          reqBox.set(reqId)
        }
      } onCancel: {
        if let id = reqBox.take() {
          PHAssetResourceManager.default().cancelDataRequest(id)
        }
        try? handle.close()
        try? FileManager.default.removeItem(at: destURL)
      }
    } catch {
      try? handle.close()
      try? FileManager.default.removeItem(at: destURL)
      throw error
    }
  }

  /// Losslessly strips GPS metadata via `CGImageDestinationCopyImageSource` (zero bitmap decode,
  /// preserves gain map / depth / aux data), or transcodes HEIC/RAW to sRGB JPEG (q=0.90) via
  /// `CGImageDestinationAddImageFromSource` while optionally excluding GPS.
  public static func processImageFile(
    from sourceURL: URL,
    to destURL: URL,
    convertToJpeg: Bool,
    stripLocation: Bool
  ) throws {
    try autoreleasepool {
      guard let src = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else {
        throw MediaSourceError.exportFailed(L10n.tr(.galleryErrDecodeFailed))
      }

      if !convertToJpeg && stripLocation {
        let outUTI = CGImageSourceGetType(src) ?? (UTType.jpeg.identifier as CFString)
        guard let dst = CGImageDestinationCreateWithURL(destURL as CFURL, outUTI, 1, nil) else {
          throw MediaSourceError.exportFailed(L10n.tr(.galleryErrEncodeFailed))
        }
        let copyOpts: [CFString: Any] = [
          kCGImageMetadataShouldExcludeGPS: true
        ]
        var copyError: Unmanaged<CFError>?
        if CGImageDestinationCopyImageSource(dst, src, copyOpts as CFDictionary, &copyError) {
          return
        }
        // Fallback for container formats where CopyImageSource isn't supported (e.g. PNG/BMP).
        try? FileManager.default.removeItem(at: destURL)
      }

      let outUTI: CFString =
        convertToJpeg
        ? (UTType.jpeg.identifier as CFString)
        : (CGImageSourceGetType(src) ?? (UTType.jpeg.identifier as CFString))
      guard let dst = CGImageDestinationCreateWithURL(destURL as CFURL, outUTI, 1, nil) else {
        throw MediaSourceError.exportFailed(L10n.tr(.galleryErrEncodeFailed))
      }
      var addProps: [CFString: Any] = [
        kCGImageDestinationLossyCompressionQuality: convertToJpeg ? 0.90 : 0.96
      ]
      if stripLocation {
        addProps[kCGImageMetadataShouldExcludeGPS] = true
        addProps[kCGImagePropertyGPSDictionary] = kCFNull
      }
      CGImageDestinationAddImageFromSource(dst, src, 0, addProps as CFDictionary)
      guard CGImageDestinationFinalize(dst) else {
        throw MediaSourceError.exportFailed(L10n.tr(.galleryErrEncodeFailed))
      }
    }
  }

  /// Remuxes or transcodes video via `AVAssetExportSession`, optionally dropping location metadata
  /// and honouring immediate task cancellation via `cancelExport()`.
  public static func processVideoFile(
    from sourceURL: URL,
    to destURL: URL,
    convertToMp4: Bool,
    stripLocation: Bool
  ) async throws {
    let avAsset = AVURLAsset(url: sourceURL)
    let preset = convertToMp4 ? AVAssetExportPresetHighestQuality : AVAssetExportPresetPassthrough
    let fileType: AVFileType =
      convertToMp4
      ? .mp4 : (VfsPath.fileExtension(destURL.lastPathComponent) == "mp4" ? .mp4 : .mov)

    guard
      let session = AVAssetExportSession(asset: avAsset, presetName: preset)
        ?? AVAssetExportSession(asset: avAsset, presetName: AVAssetExportPresetHighestQuality)
    else {
      throw MediaSourceError.exportFailed(L10n.tr(.galleryErrVideoExportUnavailable))
    }
    session.outputURL = destURL
    session.outputFileType =
      session.supportedFileTypes.contains(fileType)
      ? fileType : (session.supportedFileTypes.first ?? .mov)
    session.shouldOptimizeForNetworkUse = convertToMp4

    if stripLocation {
      let existing = (try? await avAsset.load(.metadata)) ?? []
      let filtered = existing.filter { item in
        item.commonKey != .commonKeyLocation
          && !(item.identifier?.rawValue.lowercased().contains("location") ?? false)
      }
      session.metadata = filtered
    }

    await withTaskCancellationHandler {
      await session.export()
    } onCancel: {
      session.cancelExport()
    }
    if Task.isCancelled || session.status == .cancelled {
      try? FileManager.default.removeItem(at: destURL)
      throw CancellationError()
    }
    if let err = session.error {
      throw err
    }
    guard session.status == .completed else {
      throw MediaSourceError.exportFailed(L10n.tr(.galleryErrVideoExportFailed))
    }
  }

  private static func applyCreationDate(_ date: Date?, to url: URL) {
    guard let date = date else { return }
    try? FileManager.default.setAttributes(
      [.modificationDate: date, .creationDate: date], ofItemAtPath: url.path)
  }
}

private final class NameRegistry: @unchecked Sendable {
  private let lock = NSLock()
  private var used = Set<String>()

  func reserve(originalName: String?, kind: MediaKind, format: PhotoExportFormat) -> String {
    lock.lock()
    defer { lock.unlock() }
    let name = ExportNaming.exportFilename(
      originalName: originalName, kind: kind, format: format, existingNames: used)
    used.insert(name.lowercased())
    return name
  }

  func reserveExact(_ candidate: String) -> String {
    lock.lock()
    defer { lock.unlock() }
    let unique = VfsPath.uniqueName(candidate) { used.contains($0.lowercased()) }
    used.insert(unique.lowercased())
    return unique
  }
}

private final class ProgressCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var completed = 0
  private let total: Int
  private let title: String
  private let handler: FileOperations.ProgressHandler?

  init(total: Int, title: String, handler: FileOperations.ProgressHandler?) {
    self.total = total
    self.title = title
    self.handler = handler
  }

  func reportCloudProgress(itemIndex: Int, itemName: String) {
    lock.lock()
    let done = completed
    lock.unlock()
    handler?(
      OperationProgress(
        title: title,
        currentItem: "\(L10n.fmt(.galleryDownloadingCloudFmt, itemIndex, total)) · \(itemName)",
        processedItems: done,
        totalItems: total))
  }

  func markCompleted(itemName: String) {
    lock.lock()
    completed += 1
    let done = completed
    lock.unlock()
    handler?(
      OperationProgress(
        title: title,
        currentItem: itemName,
        processedItems: done,
        totalItems: total))
  }
}

private final class ResourceRequestBox: @unchecked Sendable {
  private let lock = NSLock()
  private var id: PHAssetResourceDataRequestID?

  func set(_ value: PHAssetResourceDataRequestID) {
    lock.lock()
    id = value
    lock.unlock()
  }

  func take() -> PHAssetResourceDataRequestID? {
    lock.lock()
    defer { lock.unlock() }
    let v = id
    id = nil
    return v
  }
}

private final class ErrorBox: @unchecked Sendable {
  private let lock = NSLock()
  private var error: Error?

  func set(_ e: Error) {
    lock.lock()
    if error == nil { error = e }
    lock.unlock()
  }

  func get() -> Error? {
    lock.lock()
    defer { lock.unlock() }
    return error
  }
}
