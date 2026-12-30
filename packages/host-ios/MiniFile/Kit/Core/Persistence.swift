import Foundation

/// Tiny Codable JSON persistence under Application Support (settings, mounts, servers).
public final class JSONFileStore<Value: Codable>: @unchecked Sendable {
  public let url: URL
  private let lock = NSLock()

  public init(name: String, directory: URL? = nil) {
    let dir =
      directory
      ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("MiniFile", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    url = dir.appendingPathComponent("\(name).json")
  }

  public func load() -> Value? {
    lock.lock()
    defer { lock.unlock() }
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(Value.self, from: data)
  }

  public func save(_ value: Value) {
    lock.lock()
    defer { lock.unlock() }
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? enc.encode(value) else { return }
    try? data.write(
      to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
  }
}

/// An external folder / USB OTG drive granted through the document picker.
public struct MountedFolder: Codable, Identifiable, Hashable, Sendable {
  public var id: String
  public var name: String
  public var bookmark: Data
  public var addedAt: Date

  public init(id: String = UUID().uuidString, name: String, bookmark: Data, addedAt: Date = Date())
  {
    self.id = id
    self.name = name
    self.bookmark = bookmark
    self.addedAt = addedAt
  }
}

/// Persists security-scoped bookmarks so mounted folders survive relaunches.
public final class BookmarkStore: @unchecked Sendable {
  private let store: JSONFileStore<[MountedFolder]>
  private let lock = NSLock()
  private var cache: [MountedFolder]

  public init(store: JSONFileStore<[MountedFolder]> = JSONFileStore(name: "mounts")) {
    self.store = store
    self.cache = store.load() ?? []
  }

  public var folders: [MountedFolder] {
    lock.lock()
    defer { lock.unlock() }
    return cache
  }

  /// Creates a bookmark for a picker URL (call while the picker grant is active).
  @discardableResult
  public func add(url: URL) throws -> MountedFolder {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    let data = try url.bookmarkData(
      options: [], includingResourceValuesForKeys: [.nameKey, .volumeNameKey], relativeTo: nil)
    let volume = (try? url.resourceValues(forKeys: [.volumeNameKey]))?.volumeName
    let name = url.lastPathComponent.isEmpty ? (volume ?? "External") : url.lastPathComponent
    let folder = MountedFolder(name: name, bookmark: data)
    lock.lock()
    cache.removeAll { existing in
      (try? BookmarkStore.resolveURL(existing.bookmark).url.standardizedFileURL)
        == url.standardizedFileURL
    }
    cache.append(folder)
    let snapshot = cache
    lock.unlock()
    store.save(snapshot)
    return folder
  }

  public func remove(id: String) {
    lock.lock()
    cache.removeAll { $0.id == id }
    let snapshot = cache
    lock.unlock()
    store.save(snapshot)
  }

  public func rename(id: String, to name: String) {
    lock.lock()
    if let i = cache.firstIndex(where: { $0.id == id }) { cache[i].name = name }
    let snapshot = cache
    lock.unlock()
    store.save(snapshot)
  }

  static func resolveURL(_ bookmark: Data) throws -> (url: URL, stale: Bool) {
    var stale = false
    let url = try URL(
      resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
    return (url, stale)
  }

  /// Resolves a mount into a jailed, security-scoped `LocalFileSystem` (refreshing stale
  /// bookmarks). Throws when the drive is unplugged or access was revoked.
  public func fileSystem(for folder: MountedFolder) throws -> LocalFileSystem {
    let (url, stale) = try BookmarkStore.resolveURL(folder.bookmark)
    if stale {
      let scoped = url.startAccessingSecurityScopedResource()
      if let fresh = try? url.bookmarkData(
        options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
      {
        lock.lock()
        if let i = cache.firstIndex(where: { $0.id == folder.id }) { cache[i].bookmark = fresh }
        let snapshot = cache
        lock.unlock()
        store.save(snapshot)
      }
      if scoped { url.stopAccessingSecurityScopedResource() }
    }
    let fs = LocalFileSystem(
      id: "ext:\(folder.id)", displayName: folder.name, rootURL: url, kind: .external,
      securityScoped: true)
    guard FileManager.default.fileExists(atPath: url.path) else {
      throw VfsError.notFound(folder.name)
    }
    return fs
  }
}

/// User preferences (persisted as JSON in Application Support).
public struct AppSettings: Codable, Equatable, Sendable {
  public var sortField: SortField = .name
  public var sortAscending = true
  public var gridMode = false
  public var showHidden = false
  public var foldersFirst = true
  public var deviceName = "iPhone"
  public var httpPort: UInt16 = 8080
  public var httpPin = ""
  public var httpReadOnly = false
  public var ftpPort: UInt16 = 2121
  public var ftpAnonymous = true
  public var ftpUsername = "minifile"
  public var ftpPassword = ""
  public var ftpReadOnly = false
  public var peerConflict: ConflictPolicy = .rename
  public var peerConfirmReceive = true
  public var deviceId = UUID().uuidString.lowercased()
  public var confirmOverwrite = true
  public var rememberLastFolder = false
  public var lastFolder = "/"
  public var editorFontSize = 14
  public var editorWrap = true
  public var editorLineNumbers = true
  public var agentFeedbackEmail = ""
  public var httpShareRootPath = "/"
  /// Transfer ▸ Nearby Devices ▸ "Discoverable": advertise this device to nearby peers.
  public var nearbyDiscoverable = true
  /// Settings ▸ Diagnostics ▸ "Diagnostic Logging": record redacted transfer/network logs to disk.
  public var diagnosticLoggingEnabled = false
  /// Settings ▸ Language: user-selected UI language (defaults to `.system`).
  public var appLanguage: AppLanguage = .system

  // MARK: Photos / Gallery Preferences
  public var galleryShowOnHome = true
  public var galleryGroupMode: GalleryGroupMode = .day
  public var galleryGridDensity: GridDensity = .medium
  public var galleryVideoSort: VideoSort = .recent
  public var galleryExportFormat: PhotoExportFormat = .original
  public var galleryRemoveLocation = false
  public var galleryIncludeLivePhotoVideo = false
  /// Default OFF: offline city gazetteer only unless the user explicitly opts in.
  public var galleryUseOnlinePlaceNames = false
  /// User custom place renames keyed by cluster ID or rounded `0.01°` coordinate key.
  public var galleryCustomPlaceNames: [String: String] = [:]

  // MARK: v2.0.0 Unified Web UI Preferences (defaulted for seamless v1.3.5 upgrade)
  public var themeMode: String = "SYSTEM"
  public var showThumbnails: Bool = true
  public var openTextInBuiltInEditor: Bool = true
  public var onboardingDone: Bool = true
  public var favoritePickerSortByRecency: Bool = true
  public var galleryAutoOpenMediaFolders: Bool = true
  public var ftpShareRootPath: String? = nil
  public var ftpPasvStart: Int = 50000
  public var ftpPasvEnd: Int = 50100
  public var ftpIdleTimeoutSec: Int = 300
  public var ftpKeepScreenOn: Bool = true

  public init() {}

  private enum CodingKeys: String, CodingKey {
    case sortField, sortAscending, gridMode, showHidden, foldersFirst, deviceName
    case httpPort, httpPin, httpReadOnly
    case ftpPort, ftpAnonymous, ftpUsername, ftpPassword, ftpReadOnly
    case peerConflict, peerConfirmReceive, deviceId
    case confirmOverwrite, rememberLastFolder, lastFolder
    case editorFontSize, editorWrap, editorLineNumbers
    case agentFeedbackEmail, httpShareRootPath
    case nearbyDiscoverable, diagnosticLoggingEnabled, appLanguage
    case galleryShowOnHome, galleryGroupMode, galleryGridDensity, galleryVideoSort
    case galleryExportFormat, galleryRemoveLocation, galleryIncludeLivePhotoVideo
    case galleryUseOnlinePlaceNames, galleryCustomPlaceNames
    case themeMode, showThumbnails, openTextInBuiltInEditor, onboardingDone
    case favoritePickerSortByRecency, galleryAutoOpenMediaFolders
    case ftpShareRootPath, ftpPasvStart, ftpPasvEnd, ftpIdleTimeoutSec, ftpKeepScreenOn
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let defaults = AppSettings()
    sortField = try c.decodeIfPresent(SortField.self, forKey: .sortField) ?? defaults.sortField
    sortAscending =
      try c.decodeIfPresent(Bool.self, forKey: .sortAscending) ?? defaults.sortAscending
    gridMode = try c.decodeIfPresent(Bool.self, forKey: .gridMode) ?? defaults.gridMode
    showHidden = try c.decodeIfPresent(Bool.self, forKey: .showHidden) ?? defaults.showHidden
    foldersFirst = try c.decodeIfPresent(Bool.self, forKey: .foldersFirst) ?? defaults.foldersFirst
    deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName) ?? defaults.deviceName
    httpPort = try c.decodeIfPresent(UInt16.self, forKey: .httpPort) ?? defaults.httpPort
    httpPin = try c.decodeIfPresent(String.self, forKey: .httpPin) ?? defaults.httpPin
    httpReadOnly = try c.decodeIfPresent(Bool.self, forKey: .httpReadOnly) ?? defaults.httpReadOnly
    ftpPort = try c.decodeIfPresent(UInt16.self, forKey: .ftpPort) ?? defaults.ftpPort
    ftpAnonymous = try c.decodeIfPresent(Bool.self, forKey: .ftpAnonymous) ?? defaults.ftpAnonymous
    ftpUsername = try c.decodeIfPresent(String.self, forKey: .ftpUsername) ?? defaults.ftpUsername
    ftpPassword = try c.decodeIfPresent(String.self, forKey: .ftpPassword) ?? defaults.ftpPassword
    ftpReadOnly = try c.decodeIfPresent(Bool.self, forKey: .ftpReadOnly) ?? defaults.ftpReadOnly
    peerConflict =
      try c.decodeIfPresent(ConflictPolicy.self, forKey: .peerConflict) ?? defaults.peerConflict
    peerConfirmReceive =
      try c.decodeIfPresent(Bool.self, forKey: .peerConfirmReceive) ?? defaults.peerConfirmReceive
    deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId) ?? defaults.deviceId
    confirmOverwrite =
      try c.decodeIfPresent(Bool.self, forKey: .confirmOverwrite) ?? defaults.confirmOverwrite
    rememberLastFolder =
      try c.decodeIfPresent(Bool.self, forKey: .rememberLastFolder) ?? defaults.rememberLastFolder
    lastFolder = try c.decodeIfPresent(String.self, forKey: .lastFolder) ?? defaults.lastFolder
    editorFontSize =
      try c.decodeIfPresent(Int.self, forKey: .editorFontSize) ?? defaults.editorFontSize
    editorWrap = try c.decodeIfPresent(Bool.self, forKey: .editorWrap) ?? defaults.editorWrap
    editorLineNumbers =
      try c.decodeIfPresent(Bool.self, forKey: .editorLineNumbers) ?? defaults.editorLineNumbers
    agentFeedbackEmail =
      try c.decodeIfPresent(String.self, forKey: .agentFeedbackEmail) ?? defaults.agentFeedbackEmail
    httpShareRootPath =
      try c.decodeIfPresent(String.self, forKey: .httpShareRootPath) ?? defaults.httpShareRootPath
    nearbyDiscoverable =
      try c.decodeIfPresent(Bool.self, forKey: .nearbyDiscoverable) ?? defaults.nearbyDiscoverable
    diagnosticLoggingEnabled =
      try c.decodeIfPresent(Bool.self, forKey: .diagnosticLoggingEnabled)
      ?? defaults.diagnosticLoggingEnabled
    appLanguage =
      try c.decodeIfPresent(AppLanguage.self, forKey: .appLanguage) ?? defaults.appLanguage
    galleryShowOnHome =
      try c.decodeIfPresent(Bool.self, forKey: .galleryShowOnHome) ?? defaults.galleryShowOnHome
    galleryGroupMode =
      try c.decodeIfPresent(GalleryGroupMode.self, forKey: .galleryGroupMode)
      ?? defaults.galleryGroupMode
    galleryGridDensity =
      try c.decodeIfPresent(GridDensity.self, forKey: .galleryGridDensity)
      ?? defaults.galleryGridDensity
    galleryVideoSort =
      try c.decodeIfPresent(VideoSort.self, forKey: .galleryVideoSort) ?? defaults.galleryVideoSort
    galleryExportFormat =
      try c.decodeIfPresent(PhotoExportFormat.self, forKey: .galleryExportFormat)
      ?? defaults.galleryExportFormat
    galleryRemoveLocation =
      try c.decodeIfPresent(Bool.self, forKey: .galleryRemoveLocation)
      ?? defaults.galleryRemoveLocation
    galleryIncludeLivePhotoVideo =
      try c.decodeIfPresent(Bool.self, forKey: .galleryIncludeLivePhotoVideo)
      ?? defaults.galleryIncludeLivePhotoVideo
    galleryUseOnlinePlaceNames =
      try c.decodeIfPresent(Bool.self, forKey: .galleryUseOnlinePlaceNames)
      ?? defaults.galleryUseOnlinePlaceNames
    galleryCustomPlaceNames =
      try c.decodeIfPresent([String: String].self, forKey: .galleryCustomPlaceNames)
      ?? defaults.galleryCustomPlaceNames
    themeMode = try c.decodeIfPresent(String.self, forKey: .themeMode) ?? defaults.themeMode
    showThumbnails =
      try c.decodeIfPresent(Bool.self, forKey: .showThumbnails) ?? defaults.showThumbnails
    openTextInBuiltInEditor =
      try c.decodeIfPresent(Bool.self, forKey: .openTextInBuiltInEditor)
      ?? defaults.openTextInBuiltInEditor
    onboardingDone =
      try c.decodeIfPresent(Bool.self, forKey: .onboardingDone) ?? defaults.onboardingDone
    favoritePickerSortByRecency =
      try c.decodeIfPresent(Bool.self, forKey: .favoritePickerSortByRecency)
      ?? defaults.favoritePickerSortByRecency
    galleryAutoOpenMediaFolders =
      try c.decodeIfPresent(Bool.self, forKey: .galleryAutoOpenMediaFolders)
      ?? defaults.galleryAutoOpenMediaFolders
    ftpShareRootPath =
      try c.decodeIfPresent(String.self, forKey: .ftpShareRootPath) ?? defaults.ftpShareRootPath
    ftpPasvStart =
      try c.decodeIfPresent(Int.self, forKey: .ftpPasvStart) ?? defaults.ftpPasvStart
    ftpPasvEnd = try c.decodeIfPresent(Int.self, forKey: .ftpPasvEnd) ?? defaults.ftpPasvEnd
    ftpIdleTimeoutSec =
      try c.decodeIfPresent(Int.self, forKey: .ftpIdleTimeoutSec) ?? defaults.ftpIdleTimeoutSec
    ftpKeepScreenOn =
      try c.decodeIfPresent(Bool.self, forKey: .ftpKeepScreenOn) ?? defaults.ftpKeepScreenOn
  }

  /// Normalizes any persisted or generated device identifier to lowercase so cross-OS 6-char `id6`
  /// deduplication matches `MF:<id6>:<name>` and Android `PeerMerge` exact-case sets.
  public static func normalizedDeviceId(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return trimmed.isEmpty ? UUID().uuidString.lowercased() : trimmed
  }
}

/// A bookmarked folder or file across any mounted VFS backend.
public struct FavoriteItem: Codable, Identifiable, Hashable, Sendable {
  public var id: String
  public var name: String
  public var fsId: String
  public var path: String
  public var isDirectory: Bool
  public var createdAt: Date
  public var lastUsedAt: Date
  public var order: Int
  public var color: Int?

  public init(
    id: String = UUID().uuidString.lowercased(),
    name: String,
    fsId: String = "local",
    path: String,
    isDirectory: Bool = true,
    createdAt: Date = Date(),
    lastUsedAt: Date = Date(),
    order: Int = 0,
    color: Int? = nil
  ) {
    self.id = id
    self.name = name
    self.fsId = fsId
    self.path = VfsPath.normalize(path)
    self.isDirectory = isDirectory
    self.createdAt = createdAt
    self.lastUsedAt = lastUsedAt
    self.order = order
    self.color = color
  }

  public static func defaultFavorites() -> [FavoriteItem] {
    let now = Date()
    return [
      FavoriteItem(
        id: "default-received", name: "Received", fsId: "local", path: "/Received",
        isDirectory: true, createdAt: now, lastUsedAt: now, order: 0)
    ]
  }

  /// Whether `fav` is one of the legacy (<= v1.1.4) seeded `Download` / `Documents` favorites.
  public static func isLegacyDefault(_ fav: FavoriteItem) -> Bool {
    fav.id == "default-download" || fav.id == "default-documents"
      || (fav.fsId == "local" && (fav.path == "/Download" || fav.path == "/Documents"))
  }

  /// Removes legacy seeded `Download` / `Documents` favorites, sorting by `order` and re-indexing
  /// `order` when anything was removed. Returns `nil` when nothing needed pruning.
  public static func prunedLegacyDefaults(_ items: [FavoriteItem]) -> [FavoriteItem]? {
    guard items.contains(where: isLegacyDefault) else { return nil }
    let kept = items.sorted { $0.order < $1.order }.filter { !isLegacyDefault($0) }
    return kept.enumerated().map { i, fav in
      var fav = fav
      fav.order = i
      return fav
    }
  }
}

/// Pure-Swift builder for Agent Feedback emails (`minifile: [vX.Y.Z] <summary>`), matching
/// Android `AgentFeedbackBuilder.kt`.
public enum AgentFeedbackBuilder {
  public struct Payload: Equatable, Sendable {
    public let to: String
    public let subject: String
    public let body: String
    public let mailtoUri: String

    public init(to: String, subject: String, body: String, mailtoUri: String) {
      self.to = to
      self.subject = subject
      self.body = body
      self.mailtoUri = mailtoUri
    }
  }

  public static let appId = "minifile"
  private static let maxSummaryLength = 80
  private static let allowedLocalSpecials: Set<UInt8> = Set(
    Array(".!#$%&'*+-/=?^_`{|}~".utf8))

  public static func normalizeEmail(_ raw: String) -> String {
    raw.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  public static func isValidEmail(_ raw: String) -> Bool {
    let email = normalizeEmail(raw)
    guard !email.isEmpty, email.count <= 254 else { return false }
    let forbidden: Set<Character> = [",", ";", "<", ">", "\"", "\\"]
    for ch in email {
      guard let ascii = ch.asciiValue, ascii > 0x20, ascii < 0x7F else { return false }
      if forbidden.contains(ch) { return false }
    }
    guard let firstAt = email.firstIndex(of: "@"),
      let lastAt = email.lastIndex(of: "@"),
      firstAt == lastAt,
      firstAt != email.startIndex,
      firstAt != email.index(before: email.endIndex)
    else { return false }

    let local = String(email[..<firstAt])
    let domain = String(email[email.index(after: firstAt)...])
    guard local.count <= 64, domain.count >= 3, domain.count <= 253 else { return false }
    if local.hasPrefix(".") || local.hasSuffix(".") || local.contains("..") { return false }
    for b in local.utf8 {
      let isAlnum = (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
      if !isAlnum && !allowedLocalSpecials.contains(b) { return false }
    }
    let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
    guard labels.count >= 2 else { return false }
    func isAsciiAlnum(_ b: UInt8) -> Bool {
      (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }
    for label in labels {
      guard !label.isEmpty, label.count <= 63 else { return false }
      let bytes = Array(label.utf8)
      guard isAsciiAlnum(bytes.first!), isAsciiAlnum(bytes.last!) else { return false }
      for b in bytes where !isAsciiAlnum(b) && b != 0x2D { return false }
    }
    let tld = labels.last!
    guard tld.count >= 2,
      tld.utf8.allSatisfy({ ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) })
    else { return false }
    return true
  }

  public static func normalizeVersionTag(_ versionName: String) -> String {
    var s = versionName.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.lowercased().hasSuffix("-debug") {
      s = String(s.dropLast(6))
    }
    s = s.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasPrefix("v") || s.hasPrefix("V") {
      s = String(s.dropFirst())
    }
    s = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return "v\(s.isEmpty ? "0.0.0" : s)"
  }

  public static func buildSubject(
    versionName: String,
    title: String,
    feedbackText: String,
    attachmentNames: [String] = []
  ) -> String {
    let tag = normalizeVersionTag(versionName)
    let explicit = sanitizeSingleLine(title)
    let candidate: String
    if !explicit.isEmpty {
      candidate = explicit
    } else if let firstLine = feedbackText.split(whereSeparator: \.isNewline)
      .map({ sanitizeSingleLine(String($0)) })
      .first(where: { !$0.isEmpty })
    {
      candidate = firstLine
    } else if !attachmentNames.isEmpty {
      candidate = "Image attachment"
    } else {
      candidate = "App feedback"
    }
    let summary: String
    if candidate.count <= maxSummaryLength {
      summary = candidate
    } else {
      let cut = String(candidate.prefix(maxSummaryLength - 1))
        .trimmingCharacters(in: .whitespacesAndNewlines)
      summary = cut + "…"
    }
    return "\(appId): [\(tag)] \(summary)"
  }

  public static func buildBody(
    appName: String = "Files",
    packageName: String = Bundle.main.bundleIdentifier ?? "com.minifile.explorer",
    versionName: String,
    versionCode: Int,
    title: String = "",
    feedbackText: String,
    attachmentNames: [String] = [],
    deviceModel: String = "iPhone",
    osRelease: String = "iOS 17"
  ) -> String {
    let cleanTitle = sanitizeSingleLine(title)
    let normalizedMsg =
      feedbackText
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanAttachments = attachmentNames.map { sanitizeSingleLine($0) }.filter { !$0.isEmpty }
    let messageSection: String
    if !normalizedMsg.isEmpty {
      messageSection = normalizedMsg
    } else if !cleanAttachments.isEmpty {
      messageSection = "(See attached: \(cleanAttachments.joined(separator: ", ")))"
    } else {
      messageSection = "(No description provided)"
    }

    var lines: [String] = []
    if !cleanTitle.isEmpty {
      lines.append("Title: \(cleanTitle)")
      lines.append("")
      lines.append("Issue Description:")
    }
    lines.append(messageSection)
    lines.append("")
    lines.append("---")
    lines.append("Project: \(appId)")
    let appLabel = appName.trimmingCharacters(in: .whitespacesAndNewlines)
    let pkgLabel = packageName.trimmingCharacters(in: .whitespacesAndNewlines)
    lines.append(
      "App: \(appLabel.isEmpty ? "Files" : appLabel)"
        + (pkgLabel.isEmpty ? "" : " (\(pkgLabel))"))
    let verLabel = versionName.trimmingCharacters(in: .whitespacesAndNewlines)
    lines.append("Version: \(verLabel.isEmpty ? "unknown" : verLabel) (build \(versionCode))")
    let devLabel = sanitizeSingleLine(deviceModel)
    if !devLabel.isEmpty { lines.append("Device: \(devLabel)") }
    let osLabel = sanitizeSingleLine(osRelease)
    if !osLabel.isEmpty { lines.append("OS: \(osLabel)") }
    if !cleanAttachments.isEmpty {
      lines.append("Attachments: \(cleanAttachments.joined(separator: ", "))")
    }
    return lines.joined(separator: "\n")
  }

  public static func buildMailtoUri(to: String, subject: String, body: String) -> String {
    let email = normalizeEmail(to)
    let encodedRecipient = encodeMailtoRecipient(email)
    let encodedSubject = encodeQueryComponent(subject)
    let encodedBody = encodeQueryComponent(body)
    return "mailto:\(encodedRecipient)?subject=\(encodedSubject)&body=\(encodedBody)"
  }

  public static func build(
    to: String,
    versionName: String,
    versionCode: Int,
    title: String = "",
    feedbackText: String,
    attachmentNames: [String] = [],
    appName: String = "Files",
    packageName: String = Bundle.main.bundleIdentifier ?? "com.minifile.explorer",
    deviceModel: String = "iPhone",
    osRelease: String = "iOS 17"
  ) -> Payload {
    let email = normalizeEmail(to)
    let subject = buildSubject(
      versionName: versionName, title: title, feedbackText: feedbackText,
      attachmentNames: attachmentNames)
    let body = buildBody(
      appName: appName, packageName: packageName, versionName: versionName,
      versionCode: versionCode, title: title, feedbackText: feedbackText,
      attachmentNames: attachmentNames, deviceModel: deviceModel, osRelease: osRelease)
    let mailtoUri = buildMailtoUri(to: email, subject: subject, body: body)
    return Payload(to: email, subject: subject, body: body, mailtoUri: mailtoUri)
  }

  private static func sanitizeSingleLine(_ raw: String) -> String {
    var out = ""
    out.reserveCapacity(raw.count)
    var prevSpace = true
    for scalar in raw.unicodeScalars {
      if CharacterSet.whitespacesAndNewlines.contains(scalar) || scalar.value < 0x20
        || scalar.value == 0x7F
      {
        if !prevSpace {
          out.append(" ")
          prevSpace = true
        }
      } else {
        out.unicodeScalars.append(scalar)
        prevSpace = false
      }
    }
    return out.trimmingCharacters(in: .whitespaces)
  }

  private static func encodeMailtoRecipient(_ email: String) -> String {
    guard let at = email.firstIndex(of: "@") else { return encodeQueryComponent(email) }
    let local = String(email[..<at])
    let domain = String(email[email.index(after: at)...])
    let hex = Array("0123456789ABCDEF".utf8)
    var out = ""
    for b in local.utf8 {
      let isSafe =
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
        || b == 0x2E || b == 0x5F || b == 0x2D || b == 0x2B
      if isSafe {
        out.append(Character(UnicodeScalar(b)))
      } else {
        out.append("%")
        out.append(Character(UnicodeScalar(hex[Int(b >> 4)])))
        out.append(Character(UnicodeScalar(hex[Int(b & 0x0F)])))
      }
    }
    return "\(out)@\(domain)"
  }

  private static func encodeQueryComponent(_ value: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
  }
}
