import AVFoundation
import Foundation
import ImageIO
import UIKit

/// Memory-bounded ImageIO downsampling and `NSCache` (<= 48 MiB) thumbnail pipeline.
///
/// Prevents Jetsam crashes when opening 48 MP / 108 MP images by decoding directly to the target
/// pixel budget via `CGImageSourceCreateThumbnailAtIndex`.
public final class ThumbnailPipeline: @unchecked Sendable {
  public static let shared = ThumbnailPipeline()
  public static let maxCacheBytes = 48 * 1024 * 1024  // 48 MiB

  private let cache = NSCache<NSString, UIImage>()
  private var memoryWarningObserver: NSObjectProtocol?

  public init(totalCostLimit: Int = ThumbnailPipeline.maxCacheBytes) {
    cache.totalCostLimit = totalCostLimit
    memoryWarningObserver = NotificationCenter.default.addObserver(
      forName: UIApplication.didReceiveMemoryWarningNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.clearMemoryCache()
    }
  }

  deinit {
    if let obs = memoryWarningObserver {
      NotificationCenter.default.removeObserver(obs)
    }
  }

  public func clearMemoryCache() {
    cache.removeAllObjects()
  }

  public func cachedImage(forKey key: String) -> UIImage? {
    cache.object(forKey: key as NSString)
  }

  public func store(_ image: UIImage, forKey key: String) {
    let cost = Self.estimatedByteCost(of: image)
    cache.setObject(image, forKey: key as NSString, cost: cost)
  }

  public static func estimatedByteCost(of image: UIImage) -> Int {
    if let cg = image.cgImage {
      return max(1, cg.bytesPerRow * cg.height)
    }
    let w = Int(image.size.width * image.scale)
    let h = Int(image.size.height * image.scale)
    return max(1, w * h * 4)
  }

  /// Computes a safe screen-aware max pixel dimension (`<= max(screenPx) * 2`, capped at `4096px`).
  @MainActor
  public static func screenMaxPixelSize() -> Int {
    let bounds = UIScreen.main.bounds
    let scale = UIScreen.main.scale
    let longestPx = Int((max(bounds.width, bounds.height) * scale * 2.0).rounded())
    return min(4096, max(1024, longestPx))
  }

  /// Downsamples an image file on disk via `CGImageSourceCreateThumbnailAtIndex` without allocating
  /// the full decoded bitmap in memory.
  public static func downsampleImage(at url: URL, maxPixelSize: Int) -> UIImage? {
    let clamped = max(64, min(4096, maxPixelSize))
    return autoreleasepool {
      let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
      guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOpts as CFDictionary) else {
        return nil
      }
      return downsample(from: source, maxPixelSize: clamped)
    }
  }

  /// Downsamples encoded image `Data` via `CGImageSourceCreateThumbnailAtIndex`.
  public static func downsampleImage(data: Data, maxPixelSize: Int) -> UIImage? {
    let clamped = max(64, min(4096, maxPixelSize))
    return autoreleasepool {
      let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
      guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts as CFDictionary)
      else {
        return nil
      }
      return downsample(from: source, maxPixelSize: clamped)
    }
  }

  private static func downsample(from source: CGImageSource, maxPixelSize: Int) -> UIImage? {
    let opts: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
    ]
    guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) else {
      return nil
    }
    return UIImage(cgImage: cg)
  }

  /// Loads and caches a downsampled image for a local file URL.
  public func loadDownsampledImage(at url: URL, maxPixelSize: Int) -> UIImage? {
    let key = "\(url.path)#\(maxPixelSize)"
    if let hit = cachedImage(forKey: key) { return hit }
    guard let img = Self.downsampleImage(at: url, maxPixelSize: maxPixelSize) else { return nil }
    store(img, forKey: key)
    return img
  }

  /// Generates a poster frame thumbnail for a local video file.
  public static func videoThumbnail(at url: URL, maxPixelSize: Int = 512) async -> UIImage? {
    let asset = AVURLAsset(url: url)
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
    let time = CMTime(seconds: 0.1, preferredTimescale: 600)
    return await withCheckedContinuation { cont in
      generator.generateCGImageAsynchronously(for: time) { cgImage, _, _ in
        if let cg = cgImage {
          cont.resume(returning: UIImage(cgImage: cg))
        } else {
          cont.resume(returning: nil)
        }
      }
    }
  }
}
