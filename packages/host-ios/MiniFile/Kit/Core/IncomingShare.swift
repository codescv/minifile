import Foundation

/// Pure filename sanitization & validation for incoming external shares ("Open in Files").
public enum IncomingShareName {
  public static let maxByteLength = 255
  private static let maxPreservedExtensionBytes = 32

  /// Returns `true` when `scalar` is an ASCII control character, Unicode Format character
  /// (including bidi overrides/isolates/marks U+202A–202E, U+2066–2069, U+200E–200F, U+061C,
  /// zero-width spaces U+200B, BOM U+FEFF), or Unicode line/paragraph separator.
  public static func isForbiddenScalar(_ scalar: Unicode.Scalar) -> Bool {
    if scalar.value < 0x20 || scalar.value == 0x7F { return true }
    switch scalar.properties.generalCategory {
    case .format, .lineSeparator, .paragraphSeparator:
      return true
    default:
      return false
    }
  }

  /// Sanitizes an untrusted external filename into a safe single-component VFS entry name.
  ///
  /// Strips NUL, ASCII control characters, and Unicode bidi/format spoofing characters, neutralizes
  /// path separators (`/`, `\`) and traversal segments (`.`, `..`), trims whitespace, falls back to
  /// `shared_file` / `shared_folder` when empty or all dots, and caps UTF-8 byte length to 255
  /// while preserving the file extension for non-directories.
  ///
  /// The returned name is guaranteed to satisfy `VfsPath.isValidName`.
  public static func sanitize(_ raw: String, isDirectory: Bool = false, fallback: String? = nil)
    -> String
  {
    let cleanedScalars = raw.unicodeScalars.filter { !isForbiddenScalar($0) }
    let withoutControl = String(String.UnicodeScalarView(cleanedScalars))
      .trimmingCharacters(in: .whitespacesAndNewlines)

    // Split on POSIX and Windows path separators and discard empty / traversal components.
    let segments =
      withoutControl
      .replacingOccurrences(of: "\\", with: "/")
      .split(separator: "/", omittingEmptySubsequences: true)
      .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty && $0 != "." && $0 != ".." }

    var candidate = segments.joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)

    if candidate.isEmpty || candidate.allSatisfy({ $0 == "." }) {
      let defaultFallback = isDirectory ? "shared_folder" : "shared_file"
      if let fb = fallback?.trimmingCharacters(in: .whitespacesAndNewlines),
        VfsPath.isValidName(fb), !fb.allSatisfy({ $0 == "." })
      {
        candidate = fb
      } else {
        candidate = defaultFallback
      }
    }

    candidate = truncateUTF8(candidate, maxBytes: maxByteLength, preserveExtension: !isDirectory)
    if !VfsPath.isValidName(candidate) || candidate.allSatisfy({ $0 == "." }) {
      return isDirectory ? "shared_folder" : "shared_file"
    }
    return candidate
  }

  /// Validates a user-entered filename from the "Save to Files" rename text field. Returns the
  /// trimmed valid name, or `nil` when invalid.
  public static func validateUserInput(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard VfsPath.isValidName(trimmed),
      !trimmed.allSatisfy({ $0 == "." }),
      !trimmed.unicodeScalars.contains(where: isForbiddenScalar)
    else { return nil }
    return trimmed
  }

  /// Returns a concise inline validation error for a user-entered filename, or `nil` when valid.
  public static func validationError(for raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return L10n.tr(.errFileNameEmpty) }
    if trimmed == "." || trimmed == ".." || trimmed.allSatisfy({ $0 == "." }) {
      return L10n.tr(.errInvalidFileName)
    }
    if trimmed.contains("/") || trimmed.contains("\\") {
      return L10n.tr(.errFileNameSlashes)
    }
    if trimmed.contains("\0") || trimmed.unicodeScalars.contains(where: isForbiddenScalar) {
      return L10n.tr(.errFileNameInvalidChars)
    }
    if trimmed.utf8.count > maxByteLength {
      return L10n.fmt(.errFileNameTooLongFmt, maxByteLength)
    }
    return nil
  }

  private static func truncateUTF8(_ value: String, maxBytes: Int, preserveExtension: Bool)
    -> String
  {
    guard value.utf8.count > maxBytes else { return value }
    if preserveExtension {
      let (base, ext) = VfsPath.splitExtension(value)
      if !ext.isEmpty && ext.utf8.count <= maxPreservedExtensionBytes
        && ext.utf8.count < maxBytes - 1
      {
        let budget = maxBytes - ext.utf8.count
        let trimmedBase = utf8Prefix(base, maxBytes: budget)
        if !trimmedBase.isEmpty {
          return trimmedBase + ext
        }
      }
    }
    return utf8Prefix(value, maxBytes: maxBytes)
  }

  private static func utf8Prefix(_ value: String, maxBytes: Int) -> String {
    var out = ""
    var used = 0
    for ch in value {
      let len = ch.utf8.count
      if used + len > maxBytes { break }
      out.append(ch)
      used += len
    }
    return out.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

/// Thread-safe RAII holder for an iOS security-scoped file URL grant.
///
/// Guarantees `stopAccessingSecurityScopedResource()` is called at most once, on explicit
/// `release()` (cancel / completion) or automatically in `deinit`.
public final class SecurityScopedResource: @unchecked Sendable {
  public let url: URL
  private let lock = NSLock()
  private var active: Bool
  private let stopHandler: @Sendable () -> Void

  public init(url: URL) {
    self.url = url
    let started = url.startAccessingSecurityScopedResource()
    self.active = started
    self.stopHandler = { url.stopAccessingSecurityScopedResource() }
  }

  /// Deterministic initializer for unit tests verifying exact release semantics.
  public init(url: URL, started: Bool, onStop: @escaping @Sendable () -> Void) {
    self.url = url
    self.active = started
    self.stopHandler = onStop
  }

  public var isActive: Bool {
    lock.withLock { active }
  }

  public func release() {
    let shouldStop: Bool = lock.withLock {
      guard active else { return false }
      active = false
      return true
    }
    if shouldStop {
      stopHandler()
    }
  }

  deinit {
    release()
  }
}

/// An incoming external file or folder staged for the "Save to Files" picker sheet.
public struct IncomingSharedItem: Identifiable, Sendable {
  public let id: UUID
  public let url: URL
  public let resource: SecurityScopedResource
  /// Exact on-disk filename component (`url.lastPathComponent`) used to read from the parent
  /// folder.
  public let sourceComponentName: String
  public let originalName: String
  public let sanitizedName: String
  public let isDirectory: Bool
  /// File byte size, or `-1` for directories / unknown sizes.
  public let size: Int64
  /// True when iOS copied this shared file into the app's `Documents/Inbox` staging folder.
  public let isInboxCopy: Bool

  public init(
    id: UUID = UUID(),
    url: URL,
    resource: SecurityScopedResource,
    sourceComponentName: String,
    originalName: String,
    sanitizedName: String,
    isDirectory: Bool,
    size: Int64,
    isInboxCopy: Bool = false
  ) {
    self.id = id
    self.url = url
    self.resource = resource
    self.sourceComponentName = sourceComponentName
    self.originalName = originalName
    self.sanitizedName = sanitizedName
    self.isDirectory = isDirectory
    self.size = size
    self.isInboxCopy = isInboxCopy
  }

  public var kind: FileKind {
    FileKind.classify(name: sanitizedName, isDirectory: isDirectory)
  }

  public var knownSize: Int64 { max(0, size) }

  public func releaseAccess() {
    resource.release()
  }

  /// Releases security-scoped access and, if this item was an iOS `Documents/Inbox` copy, removes
  /// the temporary Inbox copy so stale files don't accumulate under `On My iPhone/Inbox`.
  public func releaseAndCleanupInboxCopy() {
    resource.release()
    if isInboxCopy {
      try? FileManager.default.removeItem(at: url)
    }
  }

  /// Acquires security-scoped access to `url`, inspects metadata (directory vs file, name, size),
  /// and returns a staged item. Releases access and returns `nil` if `url` is non-file or missing.
  public static func stage(url: URL, inboxRootURL: URL? = nil) -> IncomingSharedItem? {
    guard url.isFileURL else { return nil }
    let resource = SecurityScopedResource(url: url)
    return stage(url: url, resource: resource, inboxRootURL: inboxRootURL)
  }

  /// Internal/testable staging entry point accepting a pre-constructed `SecurityScopedResource`.
  public static func stage(
    url: URL, resource: SecurityScopedResource, inboxRootURL: URL? = nil
  ) -> IncomingSharedItem? {
    guard url.isFileURL else {
      resource.release()
      return nil
    }
    var isDirObjC: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirObjC) else {
      resource.release()
      return nil
    }
    let component = url.lastPathComponent
    guard !component.isEmpty, component != "/" else {
      resource.release()
      return nil
    }
    let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .nameKey])
    let isDir = values?.isDirectory ?? isDirObjC.boolValue
    let rawName = values?.name ?? component
    let sanitized = IncomingShareName.sanitize(rawName, isDirectory: isDir)
    let fileSize: Int64
    if isDir {
      fileSize = -1
    } else if let sz = values?.fileSize {
      fileSize = Int64(sz)
    } else if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
      let n = attrs[.size] as? NSNumber
    {
      fileSize = n.int64Value
    } else {
      fileSize = -1
    }
    let isInbox = inboxRootURL.map { IncomingShareBatch.isStrictlyInside(url, of: $0) } ?? false
    return IncomingSharedItem(
      url: url,
      resource: resource,
      sourceComponentName: component,
      originalName: rawName,
      sanitizedName: sanitized,
      isDirectory: isDir,
      size: fileSize,
      isInboxCopy: isInbox)
  }
}

/// Target folder on any VFS backend (`local`, `ext:*`, `ftp:*`, `gdrive:*`).
public struct IncomingShareDestination: Hashable, Sendable, Identifiable {
  public let fsId: String
  public let path: String
  public let backendName: String
  public let kind: VfsKind

  public init(fsId: String, path: String, backendName: String, kind: VfsKind) {
    self.fsId = fsId
    self.path = VfsPath.normalize(path)
    self.backendName = backendName
    self.kind = kind
  }

  public var id: String { "\(fsId):\(path)" }

  public var folderDisplayName: String {
    VfsPath.isRoot(path) ? backendName : VfsPath.name(path)
  }

  public var fullDisplayPath: String {
    VfsPath.isRoot(path) ? backendName : "\(backendName)\(path)"
  }

  /// Concise destination name for completion toasts (e.g. `Received`, `NAS FTP/Uploads`).
  public var shortToastLabel: String {
    if kind == .local && fsId == "local" && path == "/Received" {
      return "Received"
    }
    return fullDisplayPath
  }

  public var systemImage: String {
    switch kind {
    case .local:
      return path == "/Received" ? "tray.and.arrow.down" : "iphone"
    case .external:
      return "externaldrive"
    case .ftp:
      return "server.rack"
    case .gdrive:
      return "icloud"
    case .icloud:
      return "icloud.fill"
    }
  }
}

/// One-tap destination chip shown in the "Save to Files" sheet (Received, Current Folder,
/// Favorites).
public struct QuickDestination: Identifiable, Hashable, Sendable {
  public let id: String
  public let label: String
  public let systemImage: String
  public let destination: IncomingShareDestination
  public let isFavorite: Bool
  public let favoriteId: String?

  public init(
    id: String,
    label: String,
    systemImage: String,
    destination: IncomingShareDestination,
    isFavorite: Bool = false,
    favoriteId: String? = nil
  ) {
    self.id = id
    self.label = label
    self.systemImage = systemImage
    self.destination = destination
    self.isFavorite = isFavorite
    self.favoriteId = favoriteId
  }
}

/// Aggregate summary of a batch of incoming shared items.
public struct IncomingShareSummary: Equatable, Sendable {
  public let count: Int
  public let folderCount: Int
  public let totalBytes: Int64
  public let hasUnknownSize: Bool

  public static func from(_ items: [IncomingSharedItem]) -> IncomingShareSummary {
    var folders = 0
    var bytes: Int64 = 0
    var unknown = false
    for item in items {
      if item.isDirectory {
        folders += 1
      } else if item.size >= 0 {
        bytes += item.size
      } else {
        unknown = true
      }
    }
    return IncomingShareSummary(
      count: items.count, folderCount: folders, totalBytes: bytes, hasUnknownSize: unknown)
  }

  public var formattedSubtitle: String {
    let itemLabel =
      count == 1 ? L10n.tr(.incomingSummaryItemOne) : L10n.fmt(.incomingSummaryItemsFmt, count)
    var parts = [itemLabel]
    if totalBytes > 0 || (folderCount == 0 && !hasUnknownSize) {
      parts.append(ByteFormat.string(totalBytes))
    }
    if folderCount > 0 {
      parts.append(
        folderCount == 1
          ? L10n.tr(.incomingSummaryFolderOne)
          : L10n.fmt(.incomingSummaryFoldersFmt, folderCount))
    }
    return parts.joined(separator: " · ")
  }
}

/// Coordinates destination resolution and streaming transfer of staged incoming items to any VFS.
public enum IncomingShareBatch {
  /// Builds deduplicated quick-pick chips (`Received`, current writable folder, writable
  /// favorites).
  public static func quickDestinations(
    localFS: VirtualFileSystem,
    currentLocation: (fs: VirtualFileSystem, path: String)?,
    favorites: [(item: FavoriteItem, fs: VirtualFileSystem)]
  ) -> [QuickDestination] {
    var out: [QuickDestination] = []
    var seen = Set<String>()

    let receivedDest = IncomingShareDestination(
      fsId: localFS.id, path: "/Received", backendName: localFS.displayName, kind: localFS.kind)
    out.append(
      QuickDestination(
        id: "received", label: "Received", systemImage: "tray.and.arrow.down",
        destination: receivedDest))
    seen.insert(receivedDest.id)

    if let cur = currentLocation, !cur.fs.isReadOnly(at: cur.path) {
      let norm = VfsPath.normalize(cur.path)
      let dest = IncomingShareDestination(
        fsId: cur.fs.id, path: norm, backendName: cur.fs.displayName, kind: cur.fs.kind)
      if !seen.contains(dest.id) {
        let name = VfsPath.isRoot(norm) ? cur.fs.displayName : VfsPath.name(norm)
        out.append(
          QuickDestination(
            id: "current", label: L10n.fmt(.incomingQuickCurrentFmt, name),
            systemImage: dest.systemImage,
            destination: dest))
        seen.insert(dest.id)
      }
    }

    for (fav, fs) in favorites where fav.isDirectory && !fs.isReadOnly(at: fav.path) {
      let dest = IncomingShareDestination(
        fsId: fs.id, path: fav.path, backendName: fs.displayName, kind: fs.kind)
      if !seen.contains(dest.id) {
        out.append(
          QuickDestination(
            id: "fav:\(fav.id)", label: fav.name, systemImage: "star.fill",
            destination: dest, isFavorite: true, favoriteId: fav.id))
        seen.insert(dest.id)
      }
    }

    return out
  }

  /// Builds `VfsItem` entries ready for `FileOperations.transfer`, enforcing validated filenames.
  public static func buildVfsItems(
    from items: [IncomingSharedItem],
    singleItemCustomName: String? = nil
  ) throws -> [VfsItem] {
    guard !items.isEmpty else { return [] }
    return try items.map { item in
      let destName: String
      if items.count == 1, let custom = singleItemCustomName {
        guard let validated = IncomingShareName.validateUserInput(custom) else {
          throw VfsError.invalidName(custom)
        }
        destName = validated
      } else {
        destName = IncomingShareName.sanitize(item.sanitizedName, isDirectory: item.isDirectory)
      }
      let srcFS = LocalFileSystem(
        id: "incoming-\(item.id.uuidString)",
        displayName: "Incoming",
        rootURL: item.url.deletingLastPathComponent(),
        readOnly: true)
      return VfsItem(fs: srcFS, path: "/" + item.sourceComponentName, destinationName: destName)
    }
  }

  /// Streams staged incoming items into `destDir` on `destFS` via `FileOperations.transfer`.
  ///
  /// Never buffers entire files in memory; preserves `autoreleasepool` streaming across Local,
  /// External, FTP, and Google Drive backends. Callers remain responsible for calling
  /// `releaseAccess()` on items after completion or cancellation (allowing retry on transient
  /// remote errors).
  public static func transfer(
    _ items: [IncomingSharedItem],
    to destFS: VirtualFileSystem,
    destDir: String,
    singleItemCustomName: String? = nil,
    policy: ConflictPolicy = .rename,
    ensureLocalReceived: Bool = true,
    progress: FileOperations.ProgressHandler? = nil
  ) async throws -> OperationResult {
    guard !items.isEmpty else { return OperationResult() }
    let normDir = VfsPath.normalize(destDir)
    if destFS.isReadOnly(at: normDir) { throw VfsError.readOnly }

    // Guard against copying a local directory into itself when source and dest are separate
    // LocalFileSystem instances pointing at overlapping disk paths.
    if let destLocalURL = destFS.localURL(for: normDir) {
      let destReal = realPath(destLocalURL)
      for item in items where item.isDirectory {
        let srcReal = realPath(item.url)
        if destReal == srcReal || destReal.hasPrefix(srcReal == "/" ? "/" : srcReal + "/") {
          throw VfsError.accessDenied(L10n.fmt(.errCannotCopyIntoSelfFmt, item.sanitizedName))
        }
      }
    }

    if ensureLocalReceived && destFS.kind == .local && normDir == "/Received" {
      if !(await destFS.exists("/Received")) {
        try await destFS.createDirectory("/Received")
      }
    }

    let vfsItems = try buildVfsItems(from: items, singleItemCustomName: singleItemCustomName)
    return try await FileOperations.transfer(
      vfsItems, to: destFS, destDir: normDir, move: false, policy: policy, progress: progress)
  }

  /// Formats the post-save toast string (`Saved <name> to <destination>`).
  public static func completionToastMessage(
    result: OperationResult,
    items: [IncomingSharedItem],
    destination: IncomingShareDestination
  ) -> String {
    if result.succeeded == 1 {
      let name =
        result.savedPaths.first.map(VfsPath.name) ?? items.first?.sanitizedName ?? L10n.tr(.file)
      if result.failures.isEmpty {
        return L10n.fmt(.incomingSavedSingleFmt, name, destination.shortToastLabel)
      }
      return L10n.fmt(
        .incomingSavedSingleFailedFmt, name, destination.shortToastLabel, result.failures.count)
    }
    if result.succeeded > 1 {
      if result.failures.isEmpty {
        return L10n.fmt(.incomingSavedMultiFmt, result.succeeded, destination.shortToastLabel)
      }
      return L10n.fmt(
        .incomingSavedMultiFailedFmt, result.succeeded, destination.shortToastLabel,
        result.failures.count)
    }
    if let err = result.failures.first {
      return L10n.fmt(.incomingSaveFailedFmt, err)
    }
    return L10n.tr(.incomingNothingSaved)
  }

  /// Returns true if `url` resolves strictly inside `directoryURL` (symlink-safe).
  public static func isStrictlyInside(_ url: URL, of directoryURL: URL) -> Bool {
    let itemReal = realPath(url)
    let dirReal = realPath(directoryURL)
    let prefix = dirReal == "/" ? "/" : dirReal + "/"
    return itemReal != dirReal && itemReal.hasPrefix(prefix)
  }

  private static func realPath(_ url: URL) -> String {
    var p = url.standardizedFileURL.resolvingSymlinksInPath().path
    while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
    return p
  }
}
