import Foundation

/// Deterministic, FAT32-safe filename generation and Live Photo pairing for gallery exports &
/// imports.
public enum ExportNaming {
  public static let supportedImageExtensions: Set<String> = [
    "jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "tif", "tiff", "bmp", "dng",
  ]
  public static let supportedVideoExtensions: Set<String> = [
    "mp4", "m4v", "mov", "3gp", "avi", "mkv", "webm",
  ]

  public static func mediaKind(forFilename name: String) -> MediaKind? {
    let ext = VfsPath.fileExtension(name)
    if supportedImageExtensions.contains(ext) { return .image }
    if supportedVideoExtensions.contains(ext) { return .video }
    return nil
  }

  public static func isSupportedMediaFilename(_ name: String) -> Bool {
    mediaKind(forFilename: name) != nil
  }

  /// Strips filesystem-unsafe characters (`/`, `\`, `:`, `*`, `?`, `"`, `<`, `>`, `|`, controls).
  public static func sanitizeFilename(_ raw: String, fallbackStem: String = "Media") -> String {
    let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|\0")
    var out = ""
    out.reserveCapacity(raw.count)
    for scalar in raw.unicodeScalars {
      if forbidden.contains(scalar) || scalar.value < 0x20 || scalar.value == 0x7F {
        out.append("_")
      } else {
        out.unicodeScalars.append(scalar)
      }
    }
    let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty || trimmed == "." || trimmed == ".." {
      return fallbackStem
    }
    return trimmed
  }

  /// Computes the outgoing filename for an exported PhotoKit asset, rewriting extensions when
  /// `format == .compatible` (`.heic` -> `.jpg`, `.mov` -> `.mp4`) and avoiding name collisions.
  public static func exportFilename(
    originalName: String?,
    kind: MediaKind,
    format: PhotoExportFormat,
    existingNames: Set<String> = []
  ) -> String {
    let defaultName = kind == .video ? "VIDEO.mov" : "IMG.heic"
    let clean = sanitizeFilename(originalName?.isEmpty == false ? originalName! : defaultName)
    let (rawBase, rawExt) = VfsPath.splitExtension(clean)
    let base = rawBase.isEmpty ? (kind == .video ? "VIDEO" : "IMG") : rawBase
    let lowerExt = rawExt.hasPrefix(".") ? String(rawExt.dropFirst()).lowercased() : ""

    let targetExt: String
    switch (kind, format) {
    case (.image, .compatible):
      targetExt = (lowerExt == "png" || lowerExt == "gif") ? lowerExt : "jpg"
    case (.video, .compatible):
      targetExt = "mp4"
    case (.image, .original):
      targetExt = lowerExt.isEmpty ? "jpg" : lowerExt
    case (.video, .original):
      targetExt = lowerExt.isEmpty ? "mov" : lowerExt
    }

    let candidate = "\(base).\(targetExt)"
    let lowerExisting = Set(existingNames.map { $0.lowercased() })
    return VfsPath.uniqueName(candidate) { lowerExisting.contains($0.lowercased()) }
  }

  /// Resolves a user-meaningful filename for an edited PhotoKit asset: takes the stem from the
  /// original `.photo`/`.video` resource (e.g., `IMG_4321.HEIC` -> `IMG_4321`) and combines it with
  /// the rendered `.fullSizePhoto`/`.fullSizeVideo` extension, avoiding generic
  /// `FullSizeRender.jpg/.mov` names.
  public static func resolveEditedAssetFilename(
    originalAssetFilename: String?,
    renderedResourceFilename: String?,
    renderedUTIExtension: String?,
    kind: MediaKind
  ) -> String {
    let defaultStem = kind == .video ? "VIDEO" : "IMG"
    let defaultExt = kind == .video ? "mov" : "jpg"

    let origClean = originalAssetFilename.map { sanitizeFilename($0, fallbackStem: defaultStem) }
    let rendClean = renderedResourceFilename.map { sanitizeFilename($0, fallbackStem: defaultStem) }

    let origStem: String? = origClean.flatMap {
      let stem = VfsPath.splitExtension($0).base
      return stem.isEmpty ? nil : stem
    }
    let rendStem: String? = rendClean.flatMap {
      let stem = VfsPath.splitExtension($0).base
      return stem.isEmpty ? nil : stem
    }
    let stem = origStem ?? rendStem ?? defaultStem

    let utiExt = renderedUTIExtension?
      .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
      .lowercased()
    let rendExt = rendClean.map { VfsPath.fileExtension($0) }
    let origExt = origClean.map { VfsPath.fileExtension($0) }
    let ext =
      (utiExt?.isEmpty == false ? utiExt! : nil)
      ?? (rendExt?.isEmpty == false ? rendExt! : nil)
      ?? (origExt?.isEmpty == false ? origExt! : nil)
      ?? defaultExt

    return "\(stem).\(ext)"
  }

  /// Computes a collision-free filename for an edited copy (e.g., `IMG_1024_edited.jpg`).
  public static func editedCopyFilename(
    originalName: String,
    preferredExtension: String,
    existingNames: Set<String> = []
  ) -> String {
    let clean = sanitizeFilename(originalName)
    let (base, _) = VfsPath.splitExtension(clean)
    let stem = base.isEmpty ? "Edited" : base
    let ext = preferredExtension.trimmingCharacters(in: CharacterSet(charactersIn: "."))
      .lowercased()
    let candidate = ext.isEmpty ? "\(stem)_edited" : "\(stem)_edited.\(ext)"
    let lowerExisting = Set(existingNames.map { $0.lowercased() })
    return VfsPath.uniqueName(candidate) { lowerExisting.contains($0.lowercased()) }
  }

  /// Represents either a single photo/video or a Live Photo pair (`.heic`/`.jpg` + same-stem
  /// `.mov`).
  public struct ImportPair: Equatable, Sendable {
    public let primaryPath: String
    public let pairedVideoPath: String?
    public let kind: MediaKind

    public init(primaryPath: String, pairedVideoPath: String? = nil, kind: MediaKind) {
      self.primaryPath = primaryPath
      self.pairedVideoPath = pairedVideoPath
      self.kind = kind
    }
  }

  /// Groups same-directory same-stem image (`.heic`/`.heif`/`.jpg`/`.jpeg`) + `.mov` files into
  /// Live Photo pairs for `PHAssetCreationRequest`, keeping unpaired files intact in original
  /// order.
  public static func pairLivePhotoFiles(_ paths: [String]) -> [ImportPair] {
    struct Key: Hashable {
      let dir: String
      let stemLower: String
    }

    var movByKey: [Key: String] = [:]
    var photoKeys = Set<Key>()

    for path in paths {
      let dir = VfsPath.parent(path)
      let name = VfsPath.name(path)
      let (stem, ext) = VfsPath.splitExtension(name)
      let extLower = ext.dropFirst().lowercased()
      let key = Key(dir: dir, stemLower: stem.lowercased())
      if extLower == "mov" {
        if movByKey[key] == nil { movByKey[key] = path }
      } else if ["heic", "heif", "jpg", "jpeg"].contains(extLower) {
        photoKeys.insert(key)
      }
    }

    var consumedMovs = Set<String>()
    var pairs: [ImportPair] = []
    for path in paths {
      guard let kind = mediaKind(forFilename: VfsPath.name(path)) else { continue }
      let dir = VfsPath.parent(path)
      let name = VfsPath.name(path)
      let (stem, ext) = VfsPath.splitExtension(name)
      let extLower = ext.dropFirst().lowercased()
      let key = Key(dir: dir, stemLower: stem.lowercased())

      if extLower == "mov", photoKeys.contains(key), movByKey[key] == path {
        // Will be paired with its photo sibling.
        continue
      }

      if kind == .image, ["heic", "heif", "jpg", "jpeg"].contains(extLower),
        let movPath = movByKey[key], !consumedMovs.contains(movPath)
      {
        consumedMovs.insert(movPath)
        pairs.append(ImportPair(primaryPath: path, pairedVideoPath: movPath, kind: .image))
      } else {
        pairs.append(ImportPair(primaryPath: path, pairedVideoPath: nil, kind: kind))
      }
    }
    return pairs
  }
}
