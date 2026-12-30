import AVFoundation
import CoreImage
import Foundation
import Photos
import UIKit

/// Lightweight video editor supporting:
/// - Lossless `AVMutableComposition` + `AVAssetExportPresetPassthrough` (Trim, single middle Cut
///   with outward-expanding keyframe snapping, Mute, Rotate 90°).
/// - Native `AVMutableVideoComposition` + `CoreImage` hardware-accelerated spatial crop when
///   `recipe.hasSpatialCrop == true`.
/// - Atomic temp write + verification + `Save copy` / non-destructive `PHContentEditingOutput`.
public enum VideoEditEngine {
  public static let editSafetyMarginBytes: Int64 = 64 * 1024 * 1024  // 64 MB

  /// Extracts 8–12 evenly spaced preview thumbnails for the editor filmstrip.
  public static func extractFilmstrip(
    asset: AVAsset,
    frameCount: Int = 10,
    maxPixelSize: Int = 180
  ) async -> [UIImage] {
    let duration = (try? await asset.load(.duration)) ?? .zero
    let secs = CMTimeGetSeconds(duration)
    guard secs.isFinite && secs > 0 else { return [] }
    let count = max(1, min(16, frameCount))

    let gen = AVAssetImageGenerator(asset: asset)
    gen.appliesPreferredTrackTransform = true
    gen.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
    gen.requestedTimeToleranceBefore = CMTime(seconds: 0.35, preferredTimescale: 600)
    gen.requestedTimeToleranceAfter = CMTime(seconds: 0.35, preferredTimescale: 600)

    var images: [UIImage] = []
    images.reserveCapacity(count)
    for i in 0..<count {
      let t = secs * (Double(i) + 0.5) / Double(count)
      let cm = CMTime(seconds: t, preferredTimescale: 600)
      if let cg = try? await gen.image(at: cm).image {
        images.append(UIImage(cgImage: cg))
      }
    }
    return images
  }

  /// Ceiling-rounds a keyframe timestamp (in seconds) to integer milliseconds so `snapForward`
  /// NEVER lands before the actual sync sample (which would pull in the entire preceding GOP).
  public static func keyframeMillisecondsCeil(from seconds: Double) -> Int64 {
    guard seconds.isFinite && seconds >= 0 else { return 0 }
    return Int64((seconds * 1000.0).rounded(.up))
  }

  /// Extracts sync/keyframe timestamps (ms, ceiling-rounded) inside bounded time windows around
  /// `targetTimesMs`, avoiding multi-GB full-file scans and 60k-sample truncation on long videos.
  public static func extractKeyframeTimesMs(
    asset: AVAsset,
    aroundTargetsMs targetTimesMs: [Int64]? = nil,
    windowSeconds: Double = 6.0
  ) async -> [Int64] {
    guard let videoTrack = try? await asset.loadTracks(withMediaType: .video).first else {
      return []
    }
    let duration = (try? await asset.load(.duration)) ?? .zero
    let totalSecs = max(0, CMTimeGetSeconds(duration))
    guard totalSecs > 0 else { return [] }

    // Build merged read windows (or full range for short clips <= 60s when no targets supplied).
    let ranges: [CMTimeRange]
    if let targets = targetTimesMs, !targets.isEmpty {
      var intervals: [(Double, Double)] = targets.map { ms in
        let center = Double(ms) / 1000.0
        return (max(0, center - windowSeconds), min(totalSecs, center + windowSeconds))
      }.sorted { $0.0 < $1.0 }
      var merged: [(Double, Double)] = []
      for iv in intervals {
        if let last = merged.last, iv.0 <= last.1 + 0.5 {
          merged[merged.count - 1] = (last.0, max(last.1, iv.1))
        } else {
          merged.append(iv)
        }
      }
      ranges = merged.map { (s, e) in
        CMTimeRange(
          start: CMTime(seconds: s, preferredTimescale: 600),
          duration: CMTime(seconds: max(0.1, e - s), preferredTimescale: 600))
      }
    } else if totalSecs <= 90.0 {
      ranges = [CMTimeRange(start: .zero, duration: duration)]
    } else {
      // Sample evenly across long clips for UI preview; export always uses exact target windows.
      var sampleRanges: [CMTimeRange] = []
      let step = totalSecs / 12.0
      for i in 0..<12 {
        let s = max(0, Double(i) * step)
        let d = min(4.0, totalSecs - s)
        if d > 0.1 {
          sampleRanges.append(
            CMTimeRange(
              start: CMTime(seconds: s, preferredTimescale: 600),
              duration: CMTime(seconds: d, preferredTimescale: 600)))
        }
      }
      ranges = sampleRanges
    }

    var keySet = Set<Int64>()
    for range in ranges {
      if Task.isCancelled { break }
      guard let reader = try? AVAssetReader(asset: asset) else { continue }
      reader.timeRange = range
      let output = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
      output.alwaysCopiesSampleData = false
      guard reader.canAdd(output) else { continue }
      reader.add(output)
      guard reader.startReading() else { continue }

      while reader.status == .reading {
        if Task.isCancelled { break }
        guard let sample = output.copyNextSampleBuffer() else { break }
        var isSync = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
          sample, createIfNecessary: false)
          as? [[CFString: Any]],
          let first = attachments.first,
          let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool
        {
          isSync = !notSync
        }
        if isSync {
          let pts = CMSampleBufferGetPresentationTimeStamp(sample)
          let ms = keyframeMillisecondsCeil(from: CMTimeGetSeconds(pts))
          if ms >= 0 { keySet.insert(ms) }
        }
      }
      reader.cancelReading()
    }
    return keySet.sorted()
  }

  /// Progressively expands keyframe read windows (`±6s → ±24s → ±90s → full clip`) until every trim
  /// head (`> 50ms`) has a verified sync frame `<= startMs` and any middle-cut resume point has a
  /// verified sync frame `>= seg2.startMs` (or the full clip has been scanned).
  public static func extractCoveredKeyframes(
    asset: AVAsset,
    recipe: EditRecipe,
    durationMs: Int64
  ) async -> (keys: [Int64], complete: Bool) {
    let keep = recipe.video?.keep ?? []
    let targets = keep.flatMap { [$0.startMs, $0.endMs] }
    let headStart = keep.first?.startMs ?? 0
    let needsHeadKey = headStart > 50
    let cutResumeStart = keep.count >= 2 ? keep[1].startMs : nil

    func isCovered(_ keys: [Int64]) -> Bool {
      if needsHeadKey && EditPlanner.snapBackward(headStart, keys: keys) == nil {
        return false
      }
      if let resume = cutResumeStart,
        EditPlanner.snapForward(resume, keys: keys, durationMs: durationMs) == nil
      {
        return false
      }
      return !keys.isEmpty || (!needsHeadKey && cutResumeStart == nil)
    }

    var accumulated = Set<Int64>()
    for window in [6.0, 24.0, 90.0] {
      if Task.isCancelled { return (accumulated.sorted(), false) }
      let batch = await extractKeyframeTimesMs(
        asset: asset, aroundTargetsMs: targets, windowSeconds: window)
      accumulated.formUnion(batch)
      let sorted = accumulated.sorted()
      if isCovered(sorted) {
        return (sorted, true)
      }
    }

    if Task.isCancelled { return (accumulated.sorted(), false) }
    let fullSecs = max(1.0, Double(durationMs) / 1000.0)
    let fullBatch = await extractKeyframeTimesMs(
      asset: asset, aroundTargetsMs: [durationMs / 2], windowSeconds: fullSecs)
    accumulated.formUnion(fullBatch)
    return (accumulated.sorted(), true)
  }

  /// Reads the natural rotation degrees (0/90/180/270) from a video track's `preferredTransform`.
  public static func sourceRotationDegrees(of track: AVAssetTrack) async -> Int {
    let t = (try? await track.load(.preferredTransform)) ?? .identity
    let angle = atan2(t.b, t.a) * 180.0 / .pi
    return EditRecipe.normalizeRotation(Int(angle.rounded()))
  }

  /// Exports `avAsset` using `recipe` to `outputURL` atomically, returning the executed
  /// `VideoEditPlan`.
  @discardableResult
  public static func export(
    avAsset: AVAsset,
    recipe: EditRecipe,
    outputURL: URL,
    keyframesMs: [Int64]? = nil,
    progress: (@Sendable (Double) -> Void)? = nil
  ) async throws -> VideoEditPlan {
    let duration = try await avAsset.load(.duration)
    let durationMs = Int64((CMTimeGetSeconds(duration) * 1000.0).rounded())
    guard let videoTrack = try await avAsset.loadTracks(withMediaType: .video).first else {
      throw MediaSourceError.unsupportedMedia(L10n.tr(.galleryEditVideoUnsupported))
    }
    let srcRotation = await sourceRotationDegrees(of: videoTrack)
    let keys: [Int64]
    let keysComplete: Bool
    if let provided = keyframesMs, !provided.isEmpty {
      keys = provided
      keysComplete = true
    } else {
      let resolved = await extractCoveredKeyframes(
        asset: avAsset, recipe: recipe, durationMs: durationMs)
      keys = resolved.keys
      keysComplete = resolved.complete
    }

    let plan = EditPlanner.planVideo(
      recipe: recipe,
      durationMs: durationMs,
      sourceRotation: srcRotation,
      keyframeMs: keys,
      keysComplete: keysComplete,
      containerSupported: true)

    switch plan.mode {
    case .noOp:
      throw MediaSourceError.exportFailed(L10n.tr(.galleryErrNoEditsToApply))
    case .clipTooShort:
      throw MediaSourceError.clipTooShort
    case .unsupported(let reason):
      throw MediaSourceError.unsupportedMedia(reason)
    case .losslessPassthrough, .renderWithVideoComposition:
      break
    }

    try PhotoAssetExporter.preflightFreeSpace(
      estimatedBytes: 32 * 1024 * 1024,
      safetyMarginBytes: editSafetyMarginBytes,
      volumeURL: outputURL.deletingLastPathComponent())

    let composition = AVMutableComposition()
    guard
      let compVideo = composition.addMutableTrack(
        withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
    else {
      throw MediaSourceError.exportFailed(L10n.tr(.galleryErrVideoExportUnavailable))
    }

    let audioTrack = try? await avAsset.loadTracks(withMediaType: .audio).first
    let compAudio: AVMutableCompositionTrack? =
      (!plan.mute && audioTrack != nil)
      ? composition.addMutableTrack(
        withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
      : nil

    var cursor = CMTime.zero
    for seg in plan.segments {
      try Task.checkCancellation()
      let start = CMTime(value: seg.startMs, timescale: 1000)
      let dur = CMTime(value: seg.durationMs, timescale: 1000)
      let range = CMTimeRange(start: start, duration: dur)
      try compVideo.insertTimeRange(range, of: videoTrack, at: cursor)
      if let srcAudio = audioTrack, let dstAudio = compAudio {
        try? dstAudio.insertTimeRange(range, of: srcAudio, at: cursor)
      }
      cursor = CMTimeAdd(cursor, dur)
    }

    let naturalSize = try await videoTrack.load(.naturalSize)
    let sourceTransform = try await videoTrack.load(.preferredTransform)
    let deltaRotation = EditRecipe.normalizeRotation(recipe.rotate)

    let tempURL = outputURL.deletingLastPathComponent()
      .appendingPathComponent(".\(UUID().uuidString.prefix(8)).minifile-tmp.mov")
    defer { try? FileManager.default.removeItem(at: tempURL) }

    let useVideoComposition = (plan.mode == .renderWithVideoComposition)
    let preset =
      useVideoComposition ? AVAssetExportPresetHighestQuality : AVAssetExportPresetPassthrough
    guard
      let session = AVAssetExportSession(asset: composition, presetName: preset)
        ?? AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality)
    else {
      throw MediaSourceError.exportFailed(L10n.tr(.galleryErrVideoExportUnavailable))
    }

    if useVideoComposition {
      // Hardware-accelerated CoreImage spatial crop + rotation + flip composition.
      compVideo.preferredTransform = sourceTransform
      let displaySize = transformedBoundsSize(naturalSize: naturalSize, transform: sourceTransform)
      let rotSwapped = (deltaRotation == 90 || deltaRotation == 270)
      let postRotW = Int((rotSwapped ? displaySize.height : displaySize.width).rounded())
      let postRotH = Int((rotSwapped ? displaySize.width : displaySize.height).rounded())
      let cropPx: PixelRect =
        plan.crop.map {
          CoreCropMath.pixelCropRect(
            normalized: $0, imageWidth: max(2, postRotW), imageHeight: max(2, postRotH))
        } ?? PixelRect(x: 0, y: 0, width: max(2, postRotW & ~1), height: max(2, postRotH & ~1))

      let ciRecipe = EditRecipe(
        kind: .image,
        rotate: deltaRotation,
        flipH: recipe.flipH,
        crop: plan.crop)

      let videoComp = AVMutableVideoComposition(
        asset: composition,
        applyingCIFiltersWithHandler: { request in
          let srcImg = request.sourceImage
          let outImg = PhotoEditEngine.applyRecipe(ciRecipe, to: srcImg)
          request.finish(with: outImg, context: PhotoEditEngine.sharedContext)
        })
      videoComp.renderSize = CGSize(width: cropPx.width, height: cropPx.height)
      let fps = (try? await videoTrack.load(.nominalFrameRate)) ?? 30
      let clampedFps = max(1, min(120, Int32(fps.rounded())))
      videoComp.frameDuration = CMTime(value: 1, timescale: clampedFps)
      session.videoComposition = videoComp
    } else {
      // Lossless passthrough: apply combined preferredTransform with zero re-encoding.
      compVideo.preferredTransform = combinedPreferredTransform(
        naturalSize: naturalSize,
        sourceTransform: sourceTransform,
        deltaRotationDegrees: deltaRotation)
    }

    session.outputURL = tempURL
    let desiredType: AVFileType =
      VfsPath.fileExtension(outputURL.lastPathComponent) == "mp4" ? .mp4 : .mov
    session.outputFileType =
      session.supportedFileTypes.contains(desiredType)
      ? desiredType : (session.supportedFileTypes.first ?? .mov)

    // Poll progress cleanly while export runs, and honour immediate task cancellation.
    let progressTask = Task {
      while !Task.isCancelled && session.status == .exporting {
        progress?(Double(session.progress))
        try? await Task.sleep(nanoseconds: 100_000_000)
      }
    }
    await withTaskCancellationHandler {
      await session.export()
    } onCancel: {
      session.cancelExport()
    }
    progressTask.cancel()
    progress?(1.0)

    if Task.isCancelled || session.status == .cancelled {
      try? FileManager.default.removeItem(at: tempURL)
      throw CancellationError()
    }
    if let err = session.error {
      throw err
    }
    guard session.status == .completed else {
      throw MediaSourceError.exportFailed(L10n.tr(.galleryErrVideoExportFailed))
    }

    // Verify exported file is non-zero and readable before committing.
    let attrs = try FileManager.default.attributesOfItem(atPath: tempURL.path)
    let bytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
    guard bytes > 0 else {
      throw MediaSourceError.exportFailed(L10n.tr(.galleryErrVideoExportFailed))
    }
    let verifyAsset = AVURLAsset(url: tempURL)
    let verifyTracks = (try? await verifyAsset.loadTracks(withMediaType: .video)) ?? []
    guard !verifyTracks.isEmpty else {
      throw MediaSourceError.exportFailed(L10n.tr(.galleryErrVideoExportFailed))
    }

    if FileManager.default.fileExists(atPath: outputURL.path) {
      _ = try FileManager.default.replaceItemAt(outputURL, withItemAt: tempURL)
    } else {
      try FileManager.default.moveItem(at: tempURL, to: outputURL)
    }
    return plan
  }

  /// Saves edited video to PhotoKit (`saveCopy == true` creates new asset; `false` writes
  /// non-destructive `PHContentEditingOutput` + `PHAdjustmentData`).
  public static func saveToPhotoLibrary(
    asset: PHAsset,
    avAsset: AVAsset,
    recipe: EditRecipe,
    saveCopy: Bool,
    keyframesMs: [Int64]? = nil,
    progress: (@Sendable (Double) -> Void)? = nil
  ) async throws {
    if saveCopy {
      let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("minifile-vedit-\(UUID().uuidString.prefix(8))", isDirectory: true)
      try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: tmpDir) }
      let outURL = tmpDir.appendingPathComponent("edited.mov")
      _ = try await export(
        avAsset: avAsset, recipe: recipe, outputURL: outURL, keyframesMs: keyframesMs,
        progress: progress)

      try await PHPhotoLibrary.shared().performChanges {
        let req = PHAssetCreationRequest.forAsset()
        req.creationDate = asset.creationDate
        req.location = asset.location
        req.addResource(with: .video, fileURL: outURL, options: nil)
      }
    } else {
      let input = try await requestEditingInput(for: asset)
      let output = PHContentEditingOutput(contentEditingInput: input)
      let adjData = try recipe.encodeAdjustmentData()
      output.adjustmentData = PHAdjustmentData(
        formatIdentifier: EditRecipe.adjustmentFormatIdentifier,
        formatVersion: EditRecipe.adjustmentFormatVersion,
        data: adjData)

      _ = try await export(
        avAsset: input.audiovisualAsset ?? avAsset,
        recipe: recipe,
        outputURL: output.renderedContentURL,
        keyframesMs: keyframesMs,
        progress: progress)

      try await PHPhotoLibrary.shared().performChanges {
        let req = PHAssetChangeRequest(for: asset)
        req.contentEditingOutput = output
      }
    }
  }

  private static func requestEditingInput(for asset: PHAsset) async throws -> PHContentEditingInput
  {
    try await withCheckedThrowingContinuation { cont in
      let opts = PHContentEditingInputRequestOptions()
      opts.isNetworkAccessAllowed = true
      opts.canHandleAdjustmentData = { adj in
        adj.formatIdentifier == EditRecipe.adjustmentFormatIdentifier
          && adj.formatVersion == EditRecipe.adjustmentFormatVersion
      }
      asset.requestContentEditingInput(with: opts) { input, info in
        if let err = info[PHContentEditingInputErrorKey] as? Error {
          cont.resume(throwing: err)
        } else if let input = input {
          cont.resume(returning: input)
        } else {
          cont.resume(throwing: MediaSourceError.assetNotFound)
        }
      }
    }
  }

  private static func transformedBoundsSize(naturalSize: CGSize, transform: CGAffineTransform)
    -> CGSize
  {
    let rect = CGRect(origin: .zero, size: naturalSize).applying(transform)
    return CGSize(width: abs(rect.width), height: abs(rect.height))
  }

  private static func combinedPreferredTransform(
    naturalSize: CGSize,
    sourceTransform: CGAffineTransform,
    deltaRotationDegrees: Int
  ) -> CGAffineTransform {
    let delta = EditRecipe.normalizeRotation(deltaRotationDegrees)
    guard delta != 0 else { return sourceTransform }
    let rad = CGFloat(delta) * .pi / 180.0
    let combined = sourceTransform.concatenating(CGAffineTransform(rotationAngle: rad))
    let rect = CGRect(origin: .zero, size: naturalSize).applying(combined)
    return combined.concatenating(CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
  }
}
