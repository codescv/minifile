import CoreImage
import Foundation
import ImageIO
import Photos
import UIKit
import UniformTypeIdentifiers

/// Lightweight CoreImage photo editor supporting atomic file export, Display P3 color preservation,
/// `Save copy` (`PHAssetCreationRequest`), and non-destructive `Save` (`PHContentEditingOutput` +
/// `PHAdjustmentData` with native 1-tap Revert in iOS Photos).
public enum PhotoEditEngine {
  public static let editSafetyMarginBytes: Int64 = 64 * 1024 * 1024  // 64 MB

  /// Shared GPU `CIContext` on device; software renderer on Simulator (avoids virtual-GPU stalls).
  public static let sharedContext: CIContext = {
    #if targetEnvironment(simulator)
      return CIContext(options: [
        .useSoftwareRenderer: true,
        .cacheIntermediates: false,
      ])
    #else
      return CIContext(options: [
        .useSoftwareRenderer: false,
        .cacheIntermediates: false,
      ])
    #endif
  }()

  private static let softwareContext = CIContext(options: [
    .useSoftwareRenderer: true,
    .cacheIntermediates: false,
  ])

  /// Applies `recipe` (rotate -> flipH -> pixel-aligned crop) to a `CIImage` already in upright
  /// display orientation.
  public static func applyRecipe(_ recipe: EditRecipe, to inputImage: CIImage) -> CIImage {
    var img = inputImage

    // Normalize origin to (0, 0).
    if img.extent.origin != .zero {
      img = img.transformed(
        by: CGAffineTransform(translationX: -img.extent.origin.x, y: -img.extent.origin.y))
    }

    // 1. Clockwise rotation (CoreImage Y-axis points up, so CW rotation is negative radians).
    let rot = EditRecipe.normalizeRotation(recipe.rotate)
    switch rot {
    case 90:
      img = img.oriented(.right)
    case 180:
      img = img.oriented(.down)
    case 270:
      img = img.oriented(.left)
    default:
      break
    }
    if img.extent.origin != .zero {
      img = img.transformed(
        by: CGAffineTransform(translationX: -img.extent.origin.x, y: -img.extent.origin.y))
    }

    // 2. Horizontal flip.
    if recipe.flipH {
      img = img.oriented(.upMirrored)
      if img.extent.origin != .zero {
        img = img.transformed(
          by: CGAffineTransform(translationX: -img.extent.origin.x, y: -img.extent.origin.y))
      }
    }

    // 3. Spatial crop (normalized display space -> top-left UI coordinates -> CI bottom-left Y).
    if let normCrop = recipe.crop, !normCrop.isFull {
      let imgW = Int(img.extent.width.rounded())
      let imgH = Int(img.extent.height.rounded())
      let px = CoreCropMath.pixelCropRect(
        normalized: normCrop, imageWidth: max(1, imgW), imageHeight: max(1, imgH))
      let ciY = max(0, imgH - px.y - px.height)
      let cropRect = CGRect(x: px.x, y: ciY, width: px.width, height: px.height)
        .intersection(img.extent)
      if !cropRect.isEmpty {
        img = img.cropped(to: cropRect)
        img = img.transformed(
          by: CGAffineTransform(translationX: -cropRect.origin.x, y: -cropRect.origin.y))
      }
    }

    return img
  }

  /// Renders an edited image file atomically (temp write -> decode verification -> move to
  /// `outputURL`).
  public static func renderFile(
    sourceURL: URL,
    recipe: EditRecipe,
    outputURL: URL,
    preferHEIF: Bool = false
  ) throws {
    try PhotoAssetExporter.preflightFreeSpace(
      estimatedBytes: 16 * 1024 * 1024,
      safetyMarginBytes: editSafetyMarginBytes,
      volumeURL: outputURL.deletingLastPathComponent())

    try autoreleasepool {
      guard let base = CIImage(contentsOf: sourceURL, options: [.applyOrientationProperty: true])
      else {
        throw MediaSourceError.unsupportedMedia(L10n.tr(.imageUnsupported))
      }
      let rendered = applyRecipe(recipe, to: base)
      let colorSpace: CGColorSpace
      if let cs = base.colorSpace, cs.model == .rgb {
        colorSpace = cs
      } else {
        colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
      }

      let ext = VfsPath.fileExtension(outputURL.lastPathComponent)
      let tmpExt = ext.isEmpty ? "jpg" : ext
      let tempURL = outputURL.deletingLastPathComponent()
        .appendingPathComponent("minifile-tmp-\(UUID().uuidString.prefix(8)).\(tmpExt)")
      defer {
        if FileManager.default.fileExists(atPath: tempURL.path) {
          try? FileManager.default.removeItem(at: tempURL)
        }
      }

      let encodedData: Data?
      #if targetEnvironment(simulator)
        encodedData = renderWithCoreGraphics(
          sourceURL: sourceURL, recipe: recipe, ext: ext, preferHEIF: preferHEIF)
      #else
        encodedData =
          encodeWithCoreImage(
            rendered: rendered, colorSpace: colorSpace, ext: ext, preferHEIF: preferHEIF)
          ?? renderWithCoreGraphics(
            sourceURL: sourceURL, recipe: recipe, ext: ext, preferHEIF: preferHEIF)
      #endif

      guard let data = encodedData, !data.isEmpty else {
        throw MediaSourceError.exportFailed(L10n.tr(.galleryErrEncodeFailed))
      }
      try data.write(to: tempURL)

      // Verify output is non-zero and decodable before committing.
      let attrs = try FileManager.default.attributesOfItem(atPath: tempURL.path)
      let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
      guard fileSize > 0, ThumbnailPipeline.downsampleImage(at: tempURL, maxPixelSize: 128) != nil
      else {
        throw MediaSourceError.exportFailed(L10n.tr(.galleryErrEncodeFailed))
      }

      if FileManager.default.fileExists(atPath: outputURL.path) {
        _ = try FileManager.default.replaceItemAt(outputURL, withItemAt: tempURL)
      } else {
        try FileManager.default.moveItem(at: tempURL, to: outputURL)
      }
    }
  }

  private static func encodeWithCoreImage(
    rendered: CIImage,
    colorSpace: CGColorSpace,
    ext: String,
    preferHEIF: Bool
  ) -> Data? {
    func run(_ ctx: CIContext) -> Data? {
      if ext == "png" {
        return ctx.pngRepresentation(of: rendered, format: .RGBA8, colorSpace: colorSpace)
      } else if preferHEIF || ext == "heic" || ext == "heif" {
        let heifOpts: [CIImageRepresentationOption: Any] = [
          kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92
        ]
        return ctx.heifRepresentation(
          of: rendered, format: .RGBA8, colorSpace: colorSpace, options: heifOpts)
          ?? ctx.jpegRepresentation(
            of: rendered, colorSpace: colorSpace,
            options: [
              kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.94
            ])
      } else {
        let jpgOpts: [CIImageRepresentationOption: Any] = [
          kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.94
        ]
        return ctx.jpegRepresentation(of: rendered, colorSpace: colorSpace, options: jpgOpts)
      }
    }
    return run(sharedContext) ?? run(softwareContext)
  }

  /// Pure CoreGraphics + ImageIO transform/crop/encode path (deterministic fallback on headless
  /// simulators and devices without Metal availability).
  private static func renderWithCoreGraphics(
    sourceURL: URL,
    recipe: EditRecipe,
    ext: String,
    preferHEIF: Bool
  ) -> Data? {
    guard let src = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else { return nil }
    let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
    let rawW = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
    let rawH = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
    let maxSide = max(1, max(rawW, rawH))

    let decodeOpts: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: maxSide,
    ]
    guard let upright = CGImageSourceCreateThumbnailAtIndex(src, 0, decodeOpts as CFDictionary)
    else { return nil }

    let rot = EditRecipe.normalizeRotation(recipe.rotate)
    let swapped = (rot == 90 || rot == 270)
    let outW = swapped ? upright.height : upright.width
    let outH = swapped ? upright.width : upright.height
    let cs =
      (upright.colorSpace?.model == .rgb ? upright.colorSpace : nil)
      ?? CGColorSpace(name: CGColorSpace.displayP3)
      ?? CGColorSpaceCreateDeviceRGB()

    guard
      let ctx = CGContext(
        data: nil,
        width: outW,
        height: outH,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }

    ctx.translateBy(x: CGFloat(outW) * 0.5, y: CGFloat(outH) * 0.5)
    if recipe.flipH {
      ctx.scaleBy(x: -1, y: 1)
    }
    // CGContext Y points up: clockwise rotation is negative radians.
    if rot != 0 {
      ctx.rotate(by: -CGFloat(rot) * .pi / 180.0)
    }
    ctx.draw(
      upright,
      in: CGRect(
        x: -CGFloat(upright.width) * 0.5,
        y: -CGFloat(upright.height) * 0.5,
        width: CGFloat(upright.width),
        height: CGFloat(upright.height)))

    guard var finalCG = ctx.makeImage() else { return nil }
    if let normCrop = recipe.crop, !normCrop.isFull {
      let px = CoreCropMath.pixelCropRect(
        normalized: normCrop, imageWidth: finalCG.width, imageHeight: finalCG.height)
      let rect = CGRect(x: px.x, y: px.y, width: px.width, height: px.height)
      if let cropped = finalCG.cropping(to: rect) {
        finalCG = cropped
      }
    }

    let outData = NSMutableData()
    let uti: CFString
    if ext == "png" {
      uti = UTType.png.identifier as CFString
    } else if preferHEIF || ext == "heic" || ext == "heif" {
      uti = UTType.heic.identifier as CFString
    } else {
      uti = UTType.jpeg.identifier as CFString
    }

    guard
      let dst = CGImageDestinationCreateWithData(outData, uti, 1, nil)
        ?? CGImageDestinationCreateWithData(outData, UTType.jpeg.identifier as CFString, 1, nil)
    else { return nil }
    let writeOpts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.94]
    CGImageDestinationAddImage(dst, finalCG, writeOpts as CFDictionary)
    guard CGImageDestinationFinalize(dst) else { return nil }
    return outData as Data
  }

  /// Loads any previously saved MiniFile `EditRecipe` from a `PHAsset`'s adjustment data.
  public static func loadExistingRecipe(for asset: PHAsset) async -> EditRecipe? {
    await withCheckedContinuation { cont in
      let opts = PHContentEditingInputRequestOptions()
      opts.isNetworkAccessAllowed = false
      opts.canHandleAdjustmentData = { adj in
        adj.formatIdentifier == EditRecipe.adjustmentFormatIdentifier
          && adj.formatVersion == EditRecipe.adjustmentFormatVersion
      }
      asset.requestContentEditingInput(with: opts) { input, _ in
        guard let data = input?.adjustmentData?.data,
          let recipe = try? EditRecipe.decodeAdjustmentData(data)
        else {
          cont.resume(returning: nil)
          return
        }
        cont.resume(returning: recipe)
      }
    }
  }

  /// Saves edits for a `PHAsset`:
  /// - `saveCopy == true`: renders to temp file and inserts a new asset preserving date & location.
  /// - `saveCopy == false`: writes via `PHContentEditingOutput` + `PHAdjustmentData`
  ///   (non-destructive, 1-tap Revert in iOS Photos).
  public static func saveToPhotoLibrary(
    asset: PHAsset,
    recipe: EditRecipe,
    saveCopy: Bool
  ) async throws {
    let input = try await requestEditingInput(for: asset)
    guard let sourceURL = input.fullSizeImageURL else {
      throw MediaSourceError.assetNotFound
    }

    if saveCopy {
      let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("minifile-edit-\(UUID().uuidString.prefix(8))", isDirectory: true)
      try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: tmpDir) }
      let outURL = tmpDir.appendingPathComponent("edited.jpg")
      try renderFile(sourceURL: sourceURL, recipe: recipe, outputURL: outURL, preferHEIF: false)

      try await PHPhotoLibrary.shared().performChanges {
        let req = PHAssetCreationRequest.forAsset()
        req.creationDate = asset.creationDate
        req.location = asset.location
        req.addResource(with: .photo, fileURL: outURL, options: nil)
      }
    } else {
      let output = PHContentEditingOutput(contentEditingInput: input)
      let adjBytes = try recipe.encodeAdjustmentData()
      output.adjustmentData = PHAdjustmentData(
        formatIdentifier: EditRecipe.adjustmentFormatIdentifier,
        formatVersion: EditRecipe.adjustmentFormatVersion,
        data: adjBytes)

      let renderURL = output.renderedContentURL
      try renderFile(sourceURL: sourceURL, recipe: recipe, outputURL: renderURL, preferHEIF: false)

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
}
