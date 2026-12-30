import Foundation
import Photos

/// Imports local or VFS media files into the iOS system Photo Library using minimal `.addOnly`
/// authorization, batched in chunks of 20, preserving `mtime` as `creationDate`, and restoring
/// same-stem `.HEIC/.JPG + .MOV` pairs as native Live Photos.
public enum PhotosImporter {
  public static let batchSize = 20

  public struct ImportResult: Equatable, Sendable {
    public var savedCount: Int = 0
    public var rejectedNonMedia: Int = 0
    public var failures: [String] = []

    public init(savedCount: Int = 0, rejectedNonMedia: Int = 0, failures: [String] = []) {
      self.savedCount = savedCount
      self.rejectedNonMedia = rejectedNonMedia
      self.failures = failures
    }
  }

  /// Requests minimal `.addOnly` authorization (never requests `.readWrite`).
  public static func ensureAddOnlyPermission() async throws {
    let current = PHPhotoLibrary.authorizationStatus(for: .addOnly)
    switch current {
    case .authorized, .limited:
      return
    case .notDetermined:
      let granted = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
      guard granted == .authorized || granted == .limited else {
        throw MediaSourceError.unauthorized
      }
    default:
      throw MediaSourceError.unauthorized
    }
  }

  /// Saves local file URLs into the system Photo Library.
  public static func importFileURLs(
    _ urls: [URL],
    progress: FileOperations.ProgressHandler? = nil
  ) async throws -> ImportResult {
    let mediaURLs = urls.filter { ExportNaming.isSupportedMediaFilename($0.lastPathComponent) }
    let rejected = urls.count - mediaURLs.count
    guard !mediaURLs.isEmpty else {
      throw MediaSourceError.unsupportedMedia(L10n.tr(.galleryOnlyMediaCanSave))
    }

    try await ensureAddOnlyPermission()

    let pathByURL = Dictionary(uniqueKeysWithValues: mediaURLs.map { ($0.path, $0) })
    let pairs = ExportNaming.pairLivePhotoFiles(mediaURLs.map(\.path))
    var result = ImportResult(savedCount: 0, rejectedNonMedia: rejected)
    let title = L10n.tr(.gallerySaveToPhotos)
    var processed = 0

    for batchStart in stride(from: 0, to: pairs.count, by: batchSize) {
      try Task.checkCancellation()
      let batchEnd = min(pairs.count, batchStart + batchSize)
      let slice = Array(pairs[batchStart..<batchEnd])

      do {
        try await PHPhotoLibrary.shared().performChanges {
          for pair in slice {
            guard let primaryURL = pathByURL[pair.primaryPath] else { continue }
            let creationDate =
              (try? FileManager.default.attributesOfItem(atPath: primaryURL.path)[.modificationDate]
                as? Date)
            let req = PHAssetCreationRequest.forAsset()
            req.creationDate = creationDate
            let opts = PHAssetResourceCreationOptions()
            opts.originalFilename = primaryURL.lastPathComponent

            if pair.kind == .video {
              req.addResource(with: .video, fileURL: primaryURL, options: opts)
            } else if let pairedPath = pair.pairedVideoPath, let pairedURL = pathByURL[pairedPath] {
              // Restore native Live Photo from paired photo + .MOV!
              req.addResource(with: .photo, fileURL: primaryURL, options: opts)
              let vidOpts = PHAssetResourceCreationOptions()
              vidOpts.originalFilename = pairedURL.lastPathComponent
              req.addResource(with: .pairedVideo, fileURL: pairedURL, options: vidOpts)
            } else {
              req.addResource(with: .photo, fileURL: primaryURL, options: opts)
            }
          }
        }
        result.savedCount += slice.count
      } catch {
        // Fallback per-item within failed batch so one bad file never aborts the rest.
        for pair in slice {
          guard let primaryURL = pathByURL[pair.primaryPath] else { continue }
          do {
            try await PHPhotoLibrary.shared().performChanges {
              let creationDate =
                (try? FileManager.default.attributesOfItem(atPath: primaryURL.path)[
                  .modificationDate] as? Date)
              let req = PHAssetCreationRequest.forAsset()
              req.creationDate = creationDate
              let opts = PHAssetResourceCreationOptions()
              opts.originalFilename = primaryURL.lastPathComponent
              if pair.kind == .video {
                req.addResource(with: .video, fileURL: primaryURL, options: opts)
              } else if let pairedPath = pair.pairedVideoPath,
                let pairedURL = pathByURL[pairedPath]
              {
                req.addResource(with: .photo, fileURL: primaryURL, options: opts)
                let vidOpts = PHAssetResourceCreationOptions()
                vidOpts.originalFilename = pairedURL.lastPathComponent
                req.addResource(with: .pairedVideo, fileURL: pairedURL, options: vidOpts)
              } else {
                req.addResource(with: .photo, fileURL: primaryURL, options: opts)
              }
            }
            result.savedCount += 1
          } catch let itemErr {
            // If a Live Photo pair failed (e.g. mismatched asset identifier metadata), fall back
            // to saving the still photo and paired video as separate assets so neither is lost.
            if let pairedPath = pair.pairedVideoPath, let pairedURL = pathByURL[pairedPath] {
              var anySaved = false
              do {
                try await PHPhotoLibrary.shared().performChanges {
                  let req = PHAssetCreationRequest.forAsset()
                  let opts = PHAssetResourceCreationOptions()
                  opts.originalFilename = primaryURL.lastPathComponent
                  req.addResource(with: .photo, fileURL: primaryURL, options: opts)
                }
                result.savedCount += 1
                anySaved = true
              } catch {}
              do {
                try await PHPhotoLibrary.shared().performChanges {
                  let req = PHAssetCreationRequest.forAsset()
                  let opts = PHAssetResourceCreationOptions()
                  opts.originalFilename = pairedURL.lastPathComponent
                  req.addResource(with: .video, fileURL: pairedURL, options: opts)
                }
                result.savedCount += 1
                anySaved = true
              } catch {}
              if !anySaved {
                result.failures.append(
                  "\(primaryURL.lastPathComponent): \(itemErr.localizedDescription)")
              }
            } else {
              result.failures.append(
                "\(primaryURL.lastPathComponent): \(itemErr.localizedDescription)")
            }
          }
        }
      }

      processed += slice.count
      progress?(
        OperationProgress(
          title: title,
          currentItem: slice.last.map { VfsPath.name($0.primaryPath) } ?? "",
          processedItems: processed,
          totalItems: pairs.count))
    }

    return result
  }

  /// Materializes VFS items (local or remote) to disk if needed, then saves all media items to
  /// Photos.
  public static func importVfsItems(
    _ items: [VfsItem],
    materialize: @Sendable (VfsItem) async throws -> URL,
    progress: FileOperations.ProgressHandler? = nil
  ) async throws -> ImportResult {
    var urls: [URL] = []
    var nonMedia = 0
    for item in items {
      try Task.checkCancellation()
      let node = try await item.fs.stat(item.path)
      if node.isDirectory { continue }
      guard ExportNaming.isSupportedMediaFilename(node.name) else {
        nonMedia += 1
        continue
      }
      let url = try await materialize(item)
      urls.append(url)
    }
    guard !urls.isEmpty else {
      throw MediaSourceError.unsupportedMedia(L10n.tr(.galleryOnlyMediaCanSave))
    }
    var res = try await importFileURLs(urls, progress: progress)
    res.rejectedNonMedia += nonMedia
    return res
  }
}
