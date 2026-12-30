import CryptoKit
import Foundation
import Combine
import UIKit

/// Where a browser is pointed: a backend id plus a virtual path.
public struct BrowseLocation: Hashable, Sendable {
  public var fsId: String
  public var path: String
  public init(fsId: String, path: String = "/") {
    self.fsId = fsId
    self.path = VfsPath.normalize(path)
  }
}

/// Copy/cut buffer for batch paste across backends.
public struct Clipboard {
  public var items: [VfsItem]
  public var move: Bool
}

/// Active batch of external files opened in Files via iOS share / "Open in Files".
public struct PendingIncomingShare: Identifiable {
  public let id: UUID
  public var items: [IncomingSharedItem]
  /// Per-item user-edited filename overrides keyed by `IncomingSharedItem.id`.
  public var editedNames: [UUID: String]

  public init(
    id: UUID = UUID(), items: [IncomingSharedItem], editedNames: [UUID: String] = [:]
  ) {
    self.id = id
    self.items = items
    self.editedNames = editedNames
  }

  /// Returns the user-edited filename for `item`, or `item.sanitizedName` if unedited.
  public func editableName(for item: IncomingSharedItem) -> String {
    editedNames[item.id] ?? item.sanitizedName
  }

  /// Effective filename when exactly one item is staged; `nil` for multi-item batches.
  public var singleItemEditableName: String? {
    guard items.count == 1, let only = items.first else { return nil }
    return editableName(for: only)
  }
}

@MainActor
private final class WeakTokenProviderBox {
  weak var provider: AccountTokenProvider?
}

/// App-wide state: mounted backends, persisted servers/accounts, settings, clipboard and
/// long-running batch operations.
@MainActor
public final class AppModel: ObservableObject {
  public let localFS: LocalFileSystem
  let bookmarks = BookmarkStore()
  private let settingsStore: JSONFileStore<AppSettings>
  private let ftpStore: JSONFileStore<[FtpServerConfig]>
  private let driveStore: JSONFileStore<[DriveAccountConfig]>
  private let icloudStore: JSONFileStore<[ICloudAccountConfig]>
  private let favoritesStore: JSONFileStore<[FavoriteItem]>
  public let driveSecretStore: DriveSecretStore
  public let icloudSecretStore: ICloudSecretStore
  private let driveTransport: DriveTransport

  @Published public var settings: AppSettings {
    didSet {
      if settings.appLanguage != oldValue.appLanguage {
        L10n.setLanguage(settings.appLanguage)
      }
      if settings != oldValue { persistSettings() }
    }
  }
  @Published public var favorites: [FavoriteItem] = []
  @Published public private(set) var mounts: [MountedFolder] = []
  @Published public private(set) var ftpServers: [FtpServerConfig] = []
  @Published public private(set) var driveAccounts: [DriveAccountConfig] = []
  @Published public private(set) var icloudAccounts: [ICloudAccountConfig] = []
  @Published public var clipboard: Clipboard?
  @Published public var operation: OperationProgress?
  @Published public var toast: String?
  @Published public var toastActionLabel: String?
  @Published public var localUsage: StorageUsage?
  /// Browse tab navigation stack.
  @Published public var browsePath: [BrowseLocation] = []
  /// Staged incoming file(s) awaiting destination selection in "Save to Files".
  @Published public var pendingIncomingShare: PendingIncomingShare?
  /// True while `SaveToFilesSheet` is actively streaming items to the chosen destination.
  @Published public var isSavingIncomingShare = false

  private var fsCache: [String: VirtualFileSystem] = [:]
  private var operationTask: Task<Void, Never>?
  private var toastActionHandler: (() -> Void)?
  private var toastGeneration: UInt64 = 0
  private var queuedIncomingItems: [IncomingSharedItem] = []
  private let isTestingInstance: Bool
  private nonisolated(unsafe) var memoryWarningObserver: NSObjectProtocol?

  public init() {
    isTestingInstance = false
    settingsStore = JSONFileStore<AppSettings>(name: "settings")
    ftpStore = JSONFileStore<[FtpServerConfig]>(name: "ftp-servers")
    driveStore = JSONFileStore<[DriveAccountConfig]>(name: "gdrive-accounts")
    icloudStore = JSONFileStore<[ICloudAccountConfig]>(name: "icloud-accounts")
    favoritesStore = JSONFileStore<[FavoriteItem]>(name: "favorites")
    driveSecretStore = KeychainDriveSecretStore()
    icloudSecretStore = KeychainICloudSecretStore()
    driveTransport = URLSessionDriveTransport()
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    localFS = LocalFileSystem(id: "local", displayName: "On My iPhone", rootURL: docs)
    var loaded = settingsStore.load() ?? AppSettings()
    let rawDeviceId = loaded.deviceId
    loaded.deviceId = AppSettings.normalizedDeviceId(loaded.deviceId)
    if loaded.httpPin.isEmpty { loaded.httpPin = KeychainStore.get("server.http.pin") }
    if loaded.ftpPassword.isEmpty { loaded.ftpPassword = KeychainStore.get("server.ftp.password") }
    settings = loaded
    L10n.setLanguage(loaded.appLanguage)
    DiagnosticLog.shared.setEnabled(loaded.diagnosticLoggingEnabled)
    if loaded.deviceId != rawDeviceId {
      persistSettings()
    }
    mounts = bookmarks.folders
    ftpServers = (ftpStore.load() ?? []).map { c in
      var c = c
      if c.password.isEmpty { c.password = KeychainStore.get("ftp.\(c.id).password") }
      return c.normalized()
    }
    driveAccounts = Self.loadDriveAccounts(from: driveStore, secrets: driveSecretStore)
    icloudAccounts = icloudStore.load() ?? []
    if !loadSavedFavorites() && !FileManager.default.fileExists(atPath: favoritesStore.url.path) {
      let defaults = FavoriteItem.defaultFavorites()
      favorites = defaults
      favoritesStore.save(defaults)
    }
    if settings.deviceName == "iPhone" {
      settings.deviceName = UIDevice.current.name
    }
    fsCache[localFS.id] = localFS
    seedWelcomeIfEmpty(docs)
    observeMemoryWarnings()
    Task { await refreshUsage() }
  }

  /// Isolated initializer for unit tests backed by a temporary sandbox root.
  public init(
    testingRootURL: URL,
    settings initialSettings: AppSettings = AppSettings(),
    driveTransport: DriveTransport = URLSessionDriveTransport()
  ) {
    isTestingInstance = true
    let metaDir = testingRootURL.appendingPathComponent(".minifile-test-meta", isDirectory: true)
    settingsStore = JSONFileStore<AppSettings>(name: "settings", directory: metaDir)
    ftpStore = JSONFileStore<[FtpServerConfig]>(name: "ftp-servers", directory: metaDir)
    driveStore = JSONFileStore<[DriveAccountConfig]>(name: "gdrive-accounts", directory: metaDir)
    icloudStore = JSONFileStore<[ICloudAccountConfig]>(name: "icloud-accounts", directory: metaDir)
    favoritesStore = JSONFileStore<[FavoriteItem]>(name: "favorites", directory: metaDir)
    let inMemoryDriveSecrets = InMemoryDriveSecretStore()
    driveSecretStore = inMemoryDriveSecrets
    icloudSecretStore = InMemoryICloudSecretStore()
    self.driveTransport = driveTransport
    localFS = LocalFileSystem(id: "local", displayName: "Test Root", rootURL: testingRootURL)
    driveAccounts = Self.loadDriveAccounts(from: driveStore, secrets: inMemoryDriveSecrets)
    icloudAccounts = icloudStore.load() ?? []
    var normalized = initialSettings
    normalized.deviceId = AppSettings.normalizedDeviceId(normalized.deviceId)
    settings = normalized
    L10n.setLanguage(normalized.appLanguage)
    if !loadSavedFavorites() {
      favorites = FavoriteItem.defaultFavorites()
    }
    fsCache[localFS.id] = localFS
    seedWelcomeIfEmpty(testingRootURL)
    observeMemoryWarnings()
  }

  deinit {
    if let obs = memoryWarningObserver {
      NotificationCenter.default.removeObserver(obs)
    }
  }

  private func observeMemoryWarnings() {
    memoryWarningObserver = NotificationCenter.default.addObserver(
      forName: UIApplication.didReceiveMemoryWarningNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.handleMemoryWarning()
      }
    }
  }

  public func handleMemoryWarning() {
    for fs in fsCache.values {
      (fs as? ICloudFileSystem)?.handleMemoryWarning()
    }
  }

  /// Loads persisted favorites (if any), pruning legacy (<= v1.1.4) seeded `Download` /
  /// `Documents` entries and re-saving when anything was removed. Returns `false` when no
  /// favorites file could be decoded.
  private func loadSavedFavorites() -> Bool {
    guard let savedFavorites = favoritesStore.load() else { return false }
    if let pruned = FavoriteItem.prunedLegacyDefaults(savedFavorites) {
      favorites = pruned
      favoritesStore.save(pruned)
    } else {
      favorites = savedFavorites.sorted { $0.order < $1.order }
    }
    return true
  }

  private func seedWelcomeIfEmpty(_ docs: URL) {
    // Remove empty legacy (<= v1.1.4) seeded folders on every launch so upgraded installs drop them.
    for legacy in ["Download", "Documents"] {
      let url = docs.appendingPathComponent(legacy, isDirectory: true)
      if let items = try? FileManager.default.contentsOfDirectory(atPath: url.path), items.isEmpty {
        try? FileManager.default.removeItem(at: url)
      }
    }
    let marker = docs.appendingPathComponent(".minifile-initialized")
    guard !FileManager.default.fileExists(atPath: marker.path) else { return }
    FileManager.default.createFile(atPath: marker.path, contents: Data())
    try? FileManager.default.createDirectory(
      at: docs.appendingPathComponent("Received"), withIntermediateDirectories: true)
  }

  /// Localized display name for a mounted backend (updates live when UI language switches).
  public func displayName(for fs: VirtualFileSystem) -> String {
    if !isTestingInstance && fs.id == localFS.id {
      return L10n.tr(.onMyIphone)
    }
    return fs.displayName
  }

  public var localDisplayName: String {
    displayName(for: localFS)
  }

  public func refreshUsage() async {
    localUsage = await localFS.storageUsage()
  }

  // MARK: Navigation

  public func navigate(to loc: BrowseLocation) {
    browsePath.append(loc)
  }

  /// Breadcrumb jump: pops back to `loc` if it is on the stack, else replaces the
  /// descendant tail with it.
  public func navigateUp(to loc: BrowseLocation) {
    if let i = browsePath.lastIndex(of: loc) {
      browsePath.removeSubrange((i + 1)...)
      return
    }
    while let last = browsePath.last, last.fsId == loc.fsId,
      VfsPath.isStrictDescendant(last.path, of: loc.path)
    {
      browsePath.removeLast()
    }
    browsePath.append(loc)
  }

  /// Navigates cleanly to `loc` (refreshing in place if already viewing it).
  public func openBrowseLocation(_ loc: BrowseLocation) {
    VibeDiagnosticLog.shared.log("APP", DiagnosticLogRedactor.redact("browse fs=\(loc.fsId)"))
    if browsePath.last == loc {
      NotificationCenter.default.post(name: .miniFileDidChange, object: nil)
      return
    }
    if let i = browsePath.lastIndex(of: loc) {
      browsePath.removeSubrange((i + 1)...)
      NotificationCenter.default.post(name: .miniFileDidChange, object: nil)
      return
    }
    browsePath = [loc]
  }

  // MARK: Incoming External Shares ("Save to Files")

  /// Stages an incoming `file://` URL (acquiring security-scoped access) and opens or appends to
  /// the "Save to Files" sheet. Deduplicates identical URLs within the active batch.
  @discardableResult
  public func enqueueIncomingURL(_ url: URL) -> Bool {
    let inboxURL = localFS.rootURL.appendingPathComponent("Inbox", isDirectory: true)
    guard let item = IncomingSharedItem.stage(url: url, inboxRootURL: inboxURL) else {
      let label = url.lastPathComponent.isEmpty ? L10n.tr(.file) : url.lastPathComponent
      show(L10n.fmt(.toastCouldntOpenFmt, label))
      return false
    }
    enqueueIncomingItem(item)
    return true
  }

  /// Appends a pre-staged incoming item (used by `enqueueIncomingURL` and unit tests).
  public func enqueueIncomingItem(_ item: IncomingSharedItem) {
    let stdURL = item.url.standardizedFileURL
    if isSavingIncomingShare {
      let inActive =
        pendingIncomingShare?.items.contains(where: { $0.url.standardizedFileURL == stdURL })
        ?? false
      let inQueue = queuedIncomingItems.contains(where: { $0.url.standardizedFileURL == stdURL })
      if inActive || inQueue {
        // Release only the duplicate security-scoped handle; never delete the active file on disk.
        item.releaseAccess()
        return
      }
      queuedIncomingItems.append(item)
      return
    }
    if var pending = pendingIncomingShare {
      if pending.items.contains(where: { $0.url.standardizedFileURL == stdURL }) {
        item.releaseAccess()
        return
      }
      pending.items.append(item)
      pendingIncomingShare = pending
    } else {
      pendingIncomingShare = PendingIncomingShare(items: [item])
    }
  }

  /// Updates the user-edited filename override for a staged item.
  public func setPendingIncomingItemName(_ name: String, for itemId: UUID) {
    guard var pending = pendingIncomingShare,
      pending.items.contains(where: { $0.id == itemId })
    else { return }
    pending.editedNames[itemId] = name
    pendingIncomingShare = pending
  }

  /// Removes one staged item from the open sheet, releases its security-scoped access, and cleans
  /// up temporary `Documents/Inbox` copies.
  public func removePendingIncomingItem(id: UUID) {
    guard var pending = pendingIncomingShare else { return }
    if let idx = pending.items.firstIndex(where: { $0.id == id }) {
      let removed = pending.items.remove(at: idx)
      pending.editedNames.removeValue(forKey: id)
      removed.releaseAndCleanupInboxCopy()
    }
    if pending.items.isEmpty {
      pendingIncomingShare = nil
      promoteQueuedIncomingItemsIfNeeded()
    } else {
      pendingIncomingShare = pending
    }
  }

  /// Marks an in-progress save as failed while preserving the staged items for retry, and merges
  /// any incoming items queued during the failed attempt into the active session.
  public func handleIncomingShareFailure() {
    isSavingIncomingShare = false
    guard !queuedIncomingItems.isEmpty else { return }
    let queued = queuedIncomingItems
    queuedIncomingItems = []
    if var pending = pendingIncomingShare {
      for item in queued {
        let stdURL = item.url.standardizedFileURL
        if pending.items.contains(where: { $0.url.standardizedFileURL == stdURL }) {
          item.releaseAccess()
        } else {
          pending.items.append(item)
        }
      }
      pendingIncomingShare = pending
    } else {
      pendingIncomingShare = PendingIncomingShare(items: queued)
    }
  }

  /// Cancels the current "Save to Files" sheet, releasing all staged security-scoped grants and
  /// cleaning up any temporary `Documents/Inbox` copies. If `sessionId` is provided, only cancels
  /// when it matches the active session (avoiding races with a newly promoted queued session).
  public func cancelPendingIncomingShare(sessionId: UUID? = nil) {
    if let expected = sessionId, pendingIncomingShare?.id != expected {
      return
    }
    if let pending = pendingIncomingShare {
      for item in pending.items { item.releaseAndCleanupInboxCopy() }
    }
    pendingIncomingShare = nil
    isSavingIncomingShare = false
    scheduleQueuedIncomingPromotion()
  }

  /// Completes the current "Save to Files" session, releasing security-scoped grants, cleaning up
  /// temporary `Documents/Inbox` copies, posting a refresh notification, and promoting any incoming
  /// URLs queued during the save.
  public func completePendingIncomingShare() {
    if let pending = pendingIncomingShare {
      for item in pending.items { item.releaseAndCleanupInboxCopy() }
    }
    pendingIncomingShare = nil
    isSavingIncomingShare = false
    NotificationCenter.default.post(name: .miniFileDidChange, object: nil)
    Task { await refreshUsage() }
    scheduleQueuedIncomingPromotion()
  }

  /// Synchronously promotes queued incoming items if no session is active (also used by tests).
  public func promoteQueuedIncomingItemsIfNeeded() {
    guard pendingIncomingShare == nil, !queuedIncomingItems.isEmpty else { return }
    let next = queuedIncomingItems
    queuedIncomingItems = []
    pendingIncomingShare = PendingIncomingShare(items: next)
  }

  private func scheduleQueuedIncomingPromotion() {
    guard !queuedIncomingItems.isEmpty else { return }
    if isTestingInstance {
      promoteQueuedIncomingItemsIfNeeded()
      return
    }
    Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 350_000_000)
      self?.promoteQueuedIncomingItemsIfNeeded()
    }
  }

  public func defaultIncomingShareDestination() -> IncomingShareDestination {
    IncomingShareDestination(
      fsId: localFS.id, path: "/Received", backendName: localDisplayName, kind: .local)
  }

  public func quickIncomingShareDestinations() -> [QuickDestination] {
    let currentLoc: (fs: VirtualFileSystem, path: String)?
    if let top = browsePath.last, let fs = fileSystem(top.fsId), !fs.isReadOnly(at: top.path) {
      currentLoc = (fs: fs, path: top.path)
    } else {
      currentLoc = nil
    }
    let resolvedFavorites: [(item: FavoriteItem, fs: VirtualFileSystem)] = favorites.compactMap {
      fav in
      guard fav.isDirectory, let fs = fileSystem(fav.fsId), !fs.isReadOnly(at: fav.path) else {
        return nil
      }
      return (item: fav, fs: fs)
    }
    return IncomingShareBatch.quickDestinations(
      localFS: localFS, currentLocation: currentLoc, favorites: resolvedFavorites)
  }

  public func incomingShareDestination(for fsId: String, path: String) -> IncomingShareDestination?
  {
    let norm = VfsPath.normalize(path)
    guard let fs = fileSystem(fsId), !fs.isReadOnly(at: norm) else { return nil }
    return IncomingShareDestination(
      fsId: fs.id, path: norm, backendName: displayName(for: fs), kind: fs.kind)
  }

  // MARK: Backends

  /// Side-effect-free list of already-loaded external mount roots in `fsCache`.
  /// Used by `MiniFileFileAccessGuard` so path checks never trigger bookmark resolution I/O
  /// or user-facing unavailable toasts for disconnected external drives.
  public var cachedExternalMountRoots: [URL] {
    var roots: [URL] = []
    for mount in mounts {
      if let extFS = fsCache["ext:\(mount.id)"] as? LocalFileSystem {
        roots.append(extFS.rootURL)
      }
    }
    return roots
  }

  /// Returns (and caches) the backend for an id.
  public func fileSystem(_ id: String) -> VirtualFileSystem? {
    if let fs = fsCache[id] { return fs }
    if id.hasPrefix("ext:"), let m = mounts.first(where: { "ext:\($0.id)" == id }) {
      do {
        let fs = try bookmarks.fileSystem(for: m)
        fsCache[id] = fs
        return fs
      } catch {
        show(L10n.fmt(.toastUnavailableFmt, m.name, error.localizedDescription))
        return nil
      }
    }
    if id.hasPrefix("ftp:"), let c = ftpServers.first(where: { "ftp:\($0.id)" == id }) {
      let fs = FtpClientFileSystem(config: c)
      fsCache[id] = fs
      return fs
    }
    if id.hasPrefix("gdrive:"), let a = driveAccounts.first(where: { "gdrive:\($0.id)" == id }) {
      let box = WeakTokenProviderBox()
      let tokens = AccountTokenProvider(config: a, transport: driveTransport) {
        [weak self, box] updated in
        Task { @MainActor in
          guard let self, let provider = box.provider, !provider.isInvalidated else { return }
          self.updateExistingDriveAccount(updated)
        }
      }
      box.provider = tokens
      let fs = GoogleDriveFileSystem(
        id: id, displayName: a.email ?? a.name,
        client: DriveClient(tokens: tokens, transport: driveTransport))
      fsCache[id] = fs
      return fs
    }
    if id.hasPrefix("icloud:"), let a = icloudAccounts.first(where: { "icloud:\($0.id)" == id }) {
      let fs = ICloudFileSystem(
        account: a,
        secretStore: icloudSecretStore
      ) { [weak self] updated in
        Task { @MainActor in self?.updateExistingICloudAccount(updated) }
      }
      fsCache[id] = fs
      return fs
    }
    return nil
  }

  public var allFileSystems: [VirtualFileSystem] {
    var out: [VirtualFileSystem] = [localFS]
    for m in mounts { if let fs = fileSystem("ext:\(m.id)") { out.append(fs) } }
    for a in icloudAccounts { if let fs = fileSystem("icloud:\(a.id)") { out.append(fs) } }
    for c in ftpServers { if let fs = fileSystem("ftp:\(c.id)") { out.append(fs) } }
    for a in driveAccounts { if let fs = fileSystem("gdrive:\(a.id)") { out.append(fs) } }
    return out
  }

  // MARK: Mounts

  public func addMount(_ url: URL) {
    do {
      let m = try bookmarks.add(url: url)
      mounts = bookmarks.folders
      show(L10n.fmt(.toastMountedFmt, m.name))
    } catch {
      show(L10n.fmt(.toastCouldNotMountFmt, error.localizedDescription))
    }
  }

  public func removeMount(_ m: MountedFolder) {
    bookmarks.remove(id: m.id)
    fsCache.removeValue(forKey: "ext:\(m.id)")
    mounts = bookmarks.folders
  }

  // MARK: FTP servers

  public func saveFtpServer(_ server: FtpServerConfig) {
    let c = server.normalized()
    if let i = ftpServers.firstIndex(where: { $0.id == c.id }) {
      ftpServers[i] = c
    } else {
      ftpServers.append(c)
    }
    fsCache.removeValue(forKey: "ftp:\(c.id)")
    persistFtp()
  }

  /// Writes settings with the HTTP PIN / FTP server password moved into the Keychain.
  private func persistSettings() {
    var copy = settings
    if !isTestingInstance {
      KeychainStore.set(settings.httpPin, for: "server.http.pin")
      KeychainStore.set(settings.ftpPassword, for: "server.ftp.password")
      copy.httpPin = ""
      copy.ftpPassword = ""
    }
    settingsStore.save(copy)
  }

  // MARK: Favorites

  private func persistFavorites() {
    for idx in favorites.indices {
      favorites[idx].order = idx
    }
    favoritesStore.save(favorites)
  }

  public func isFavorite(fsId: String, path: String) -> Bool {
    let norm = VfsPath.normalize(path)
    return favorites.contains { $0.fsId == fsId && $0.path == norm }
  }

  public func toggleFavorite(node: VfsNode, fsId: String) {
    let norm = VfsPath.normalize(node.path)
    if let existing = favorites.first(where: { $0.fsId == fsId && $0.path == norm }) {
      removeFavorite(id: existing.id)
      show(L10n.tr(.toastRemovedFromFavorites))
    } else {
      let label =
        node.name.isEmpty
        ? (VfsPath.isRoot(norm)
          ? (fileSystem(fsId).map { displayName(for: $0) } ?? L10n.tr(.folder))
          : VfsPath.name(norm))
        : node.name
      addFavorite(name: label, fsId: fsId, path: norm, isDirectory: node.isDirectory)
      show(L10n.tr(.toastAddedToFavorites))
    }
  }

  public func addFavorite(name: String, fsId: String, path: String, isDirectory: Bool) {
    let norm = VfsPath.normalize(path)
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let finalName =
      trimmed.isEmpty ? (VfsPath.name(norm).isEmpty ? L10n.tr(.root) : VfsPath.name(norm)) : trimmed
    let now = Date()
    if let idx = favorites.firstIndex(where: { $0.fsId == fsId && $0.path == norm }) {
      favorites[idx].name = finalName
      favorites[idx].isDirectory = isDirectory
      favorites[idx].lastUsedAt = now
    } else {
      favorites.append(
        FavoriteItem(
          name: finalName, fsId: fsId, path: norm, isDirectory: isDirectory,
          createdAt: now, lastUsedAt: now, order: favorites.count))
    }
    persistFavorites()
  }

  public func removeFavorite(id: String) {
    favorites.removeAll { $0.id == id }
    persistFavorites()
  }

  public func renameFavorite(id: String, newName: String) {
    let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, let idx = favorites.firstIndex(where: { $0.id == id }) else { return }
    favorites[idx].name = trimmed
    persistFavorites()
  }

  public func moveFavorite(id: String, delta: Int) {
    guard let idx = favorites.firstIndex(where: { $0.id == id }) else { return }
    let dest = idx + delta
    guard dest >= 0 && dest < favorites.count && dest != idx else { return }
    let item = favorites.remove(at: idx)
    favorites.insert(item, at: dest)
    persistFavorites()
  }

  public func touchFavorite(fsId: String, path: String) {
    let norm = VfsPath.normalize(path)
    guard let idx = favorites.firstIndex(where: { $0.fsId == fsId && $0.path == norm }) else {
      return
    }
    favorites[idx].lastUsedAt = Date()
    persistFavorites()
  }

  public func touchFavorite(id: String) {
    guard let idx = favorites.firstIndex(where: { $0.id == id }) else { return }
    favorites[idx].lastUsedAt = Date()
    persistFavorites()
  }

  public func reorderFavorites(ids: [String]) {
    var byId: [String: FavoriteItem] = [:]
    for fav in favorites { byId[fav.id] = fav }
    var reordered: [FavoriteItem] = []
    var seen = Set<String>()
    for id in ids where seen.insert(id).inserted {
      if let fav = byId[id] { reordered.append(fav) }
    }
    for fav in favorites where !seen.contains(fav.id) {
      reordered.append(fav)
    }
    favorites = reordered
    persistFavorites()
  }

  public func replaceFavorites(_ items: [FavoriteItem], merge: Bool) {
    if merge {
      for item in items {
        if let idx = favorites.firstIndex(where: {
          $0.fsId == item.fsId && $0.path == VfsPath.normalize(item.path)
        }) {
          favorites[idx].name = item.name
          favorites[idx].isDirectory = item.isDirectory
          favorites[idx].color = item.color ?? favorites[idx].color
        } else {
          favorites.append(item)
        }
      }
    } else {
      favorites = items
    }
    persistFavorites()
  }

  @discardableResult
  public func addMountReturning(_ url: URL) throws -> MountedFolder {
    let m = try bookmarks.add(url: url)
    mounts = bookmarks.folders
    show(L10n.fmt(.toastMountedFmt, m.name))
    return m
  }

  public func removeMount(id: String) {
    bookmarks.remove(id: id)
    fsCache.removeValue(forKey: "ext:\(id)")
    mounts = bookmarks.folders
  }

  public func restoreDefaultFavorites() {
    for def in FavoriteItem.defaultFavorites() where !isFavorite(fsId: def.fsId, path: def.path) {
      favorites.append(def)
    }
    persistFavorites()
  }

  /// Writes FTP configs with passwords moved into the Keychain.
  private func persistFtp() {
    if !isTestingInstance {
      for c in ftpServers { KeychainStore.set(c.password, for: "ftp.\(c.id).password") }
    }
    ftpStore.save(
      ftpServers.map { c in
        var c = c
        if !isTestingInstance { c.password = "" }
        return c
      })
  }

  private static func loadDriveAccounts(
    from store: JSONFileStore<[DriveAccountConfig]>, secrets: DriveSecretStore
  ) -> [DriveAccountConfig] {
    (store.load() ?? []).map { a in
      var a = a
      if a.accessToken.isEmpty {
        a.accessToken = secrets.value(forKey: "gdrive.\(a.id).access") ?? ""
      }
      if a.refreshToken.isEmpty {
        a.refreshToken = secrets.value(forKey: "gdrive.\(a.id).refresh") ?? ""
      }
      if a.clientSecret.isEmpty {
        a.clientSecret = secrets.value(forKey: "gdrive.\(a.id).secret") ?? ""
      }
      return a
    }
  }

  /// Writes Drive accounts with tokens/secrets moved into `driveSecretStore` (Keychain in prod,
  /// in-memory store in tests).
  private func persistDrive() {
    for a in driveAccounts {
      driveSecretStore.set(a.accessToken, forKey: "gdrive.\(a.id).access")
      driveSecretStore.set(a.refreshToken, forKey: "gdrive.\(a.id).refresh")
      driveSecretStore.set(a.clientSecret, forKey: "gdrive.\(a.id).secret")
    }
    driveStore.save(
      driveAccounts.map { a in
        var a = a
        a.accessToken = ""
        a.refreshToken = ""
        a.clientSecret = ""
        return a
      })
  }

  public func removeFtpServer(_ c: FtpServerConfig) {
    ftpServers.removeAll { $0.id == c.id }
    fsCache.removeValue(forKey: "ftp:\(c.id)")
    if !isTestingInstance {
      KeychainStore.set("", for: "ftp.\(c.id).password")
    }
    persistFtp()
  }

  // MARK: Drive accounts

  public func storeDriveAccount(_ a: DriveAccountConfig, invalidate: Bool = true) {
    if let i = driveAccounts.firstIndex(where: { $0.id == a.id }) {
      driveAccounts[i] = a
    } else {
      driveAccounts.append(a)
    }
    if invalidate {
      (fsCache.removeValue(forKey: "gdrive:\(a.id)") as? GoogleDriveFileSystem)?.invalidate()
    }
    persistDrive()
  }

  /// Background token update from a live `AccountTokenProvider`: updates only if the account still
  /// exists so a late refresh response can never resurrect a removed account or re-write deleted
  /// Keychain secrets.
  public func updateExistingDriveAccount(_ a: DriveAccountConfig) {
    guard let i = driveAccounts.firstIndex(where: { $0.id == a.id }) else { return }
    driveAccounts[i] = a
    persistDrive()
  }

  public func removeDriveAccount(_ a: DriveAccountConfig) {
    if let existing = fsCache.removeValue(forKey: "gdrive:\(a.id)") as? GoogleDriveFileSystem {
      existing.invalidate()
    }
    driveAccounts.removeAll { $0.id == a.id }
    driveSecretStore.removeSecrets(for: a.id)
    persistDrive()
  }

  // MARK: iCloud accounts

  public func storeICloudAccount(_ a: ICloudAccountConfig, invalidate: Bool = true) {
    if let i = icloudAccounts.firstIndex(where: { $0.id == a.id }) {
      icloudAccounts[i] = a
    } else {
      icloudAccounts.append(a)
    }
    if invalidate {
      (fsCache["icloud:\(a.id)"] as? ICloudFileSystem)?.session.invalidate()
      fsCache.removeValue(forKey: "icloud:\(a.id)")
    }
    icloudStore.save(icloudAccounts)
  }

  /// Background metadata update from a live `ICloudSessionClient`: updates only if the account
  /// still exists so a late response can never resurrect a removed account (Blocking #8).
  public func updateExistingICloudAccount(_ a: ICloudAccountConfig) {
    guard let i = icloudAccounts.firstIndex(where: { $0.id == a.id }) else { return }
    icloudAccounts[i] = a
    icloudStore.save(icloudAccounts)
  }

  public func removeICloudAccount(_ a: ICloudAccountConfig) {
    if let existing = fsCache.removeValue(forKey: "icloud:\(a.id)") as? ICloudFileSystem {
      existing.session.invalidate()
    }
    icloudAccounts.removeAll { $0.id == a.id }
    icloudSecretStore.deleteSecrets(for: a.id)
    icloudStore.save(icloudAccounts)
  }

  public func icloudAccount(for fsId: String) -> ICloudAccountConfig? {
    guard fsId.hasPrefix("icloud:") else { return nil }
    let rawId = String(fsId.dropFirst("icloud:".count))
    return icloudAccounts.first { $0.id == rawId }
  }

  // MARK: Operations

  public func show(_ message: String, actionLabel: String? = nil, action: (() -> Void)? = nil) {
    toastGeneration &+= 1
    let gen = toastGeneration
    toast = message
    toastActionLabel = actionLabel
    toastActionHandler = action
    let duration: UInt64 = actionLabel != nil ? 5_000_000_000 : 3_000_000_000
    Task { @MainActor in
      try? await Task.sleep(nanoseconds: duration)
      if self.toastGeneration == gen {
        self.dismissToast()
      }
    }
  }

  public func invokeToastAction() {
    let handler = toastActionHandler
    dismissToast()
    handler?()
  }

  public func dismissToast() {
    toast = nil
    toastActionLabel = nil
    toastActionHandler = nil
  }

  public var isBusy: Bool { operation != nil }

  /// Runs a long batch operation with a progress sheet and cancel support.
  public func runOperation(
    title: String,
    _ body: @escaping @Sendable (@escaping FileOperations.ProgressHandler) async throws -> String?
  ) {
    guard operationTask == nil else {
      show(L10n.tr(.toastAnotherOpRunning))
      return
    }
    operation = OperationProgress(title: title)
    operationTask = Task { [weak self] in
      let handler: FileOperations.ProgressHandler = { p in
        Task { @MainActor in
          var p2 = p
          p2.title = title
          self?.operation = p2
        }
      }
      do {
        let message = try await body(handler)
        await MainActor.run {
          if let m = message { self?.show(m) }
        }
      } catch is CancellationError {
        await MainActor.run { self?.show(L10n.tr(.cancelled)) }
      } catch VfsError.cancelled {
        await MainActor.run { self?.show(L10n.tr(.cancelled)) }
      } catch {
        VibeDiagnosticLog.shared.log(
          "VFS", DiagnosticLogRedactor.redact("op '\(title)' error=\(error.localizedDescription)"))
        await MainActor.run { self?.show(error.localizedDescription) }
      }
      await MainActor.run {
        self?.operation = nil
        self?.operationTask = nil
        NotificationCenter.default.post(name: .miniFileDidChange, object: nil)
      }
      await self?.refreshUsage()
    }
  }

  public func cancelOperation() {
    operationTask?.cancel()
  }

  /// Copies or moves items into a destination folder (any backend to any backend).
  public func transfer(_ items: [VfsItem], to dest: VirtualFileSystem, dir: String, move: Bool) {
    let verb = move ? L10n.tr(.opMovedVerb) : L10n.tr(.opCopiedVerb)
    runOperation(title: move ? L10n.tr(.opMoving) : L10n.tr(.opCopying)) { progress in
      let r = try await FileOperations.transfer(
        items, to: dest, destDir: dir, move: move, policy: .rename, progress: progress)
      return AppModel.summary(r, verb: verb)
    }
  }

  public func paste(into dest: VirtualFileSystem, dir: String) {
    guard let clip = clipboard else { return }
    clipboard = nil
    transfer(clip.items, to: dest, dir: dir, move: clip.move)
  }

  public func delete(_ items: [VfsItem]) {
    let verb = L10n.tr(.opDeletedVerb)
    runOperation(title: L10n.tr(.opDeleting)) { progress in
      let r = await FileOperations.delete(items, progress: progress)
      return AppModel.summary(r, verb: verb)
    }
  }

  public func createFile(
    in fs: VirtualFileSystem, parent: String, name: String, content: Data = Data()
  ) async -> VfsNode? {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard VfsPath.isValidName(trimmed) else {
      show(L10n.tr(.errInvalidFileName))
      return nil
    }
    let target = VfsPath.join(parent, trimmed)
    if await fs.exists(target) {
      show(L10n.fmt(.toastAlreadyExistsFmt, trimmed))
      return nil
    }
    do {
      try await fs.writeData(target, content)
      let node = try? await fs.stat(target)
      NotificationCenter.default.post(name: .miniFileDidChange, object: nil)
      return node
    } catch {
      VibeDiagnosticLog.shared.log(
        "VFS",
        DiagnosticLogRedactor.redact("createFile fs=\(fs.id) error=\(error.localizedDescription)"))
      show(error.localizedDescription)
      return nil
    }
  }

  public func compress(
    _ items: [VfsItem], into fs: VirtualFileSystem, dir: String, name customName: String? = nil
  ) {
    guard let first = items.first else { return }
    let defaultStem =
      items.count == 1 ? VfsPath.splitExtension(VfsPath.name(first.path)).base : "Archive"
    let rawName = customName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let desired: String
    if rawName.isEmpty {
      desired = "\(defaultStem).zip"
    } else if rawName.lowercased().hasSuffix(".zip") {
      desired = rawName
    } else {
      desired = "\(rawName).zip"
    }
    let title = L10n.tr(.opCompressing)
    runOperation(title: title) { progress in
      guard VfsPath.isValidName(desired) else { throw VfsError.invalidName(desired) }
      let existing = Set(((try? await fs.list(dir)) ?? []).map { $0.name.lowercased() })
      let name = VfsPath.uniqueName(desired) { existing.contains($0.lowercased()) }
      try await ZipArchiver.create(
        items: items.map { (fs: $0.fs, path: $0.path) }, destFS: fs,
        destPath: VfsPath.join(dir, name)
      ) { item in progress(OperationProgress(title: title, currentItem: item)) }
      return L10n.fmt(.toastCreatedFmt, name)
    }
  }

  public func extract(
    _ node: VfsNode, in fs: VirtualFileSystem, intoSubfolder: Bool = true,
    onlyEntries: Set<String>? = nil
  ) {
    extract(
      VfsItem(fs: fs, path: node.path), into: fs, dir: VfsPath.parent(node.path),
      intoSubfolder: intoSubfolder, onlyEntries: onlyEntries)
  }

  public func extract(
    _ item: VfsItem, into fs: VirtualFileSystem, dir: String, intoSubfolder: Bool = true,
    onlyEntries: Set<String>? = nil
  ) {
    runOperation(title: L10n.tr(.opExtracting)) { progress in
      let node = try await item.fs.stat(item.path)
      let destDir: String
      let label: String?
      if intoSubfolder {
        let existing = Set(((try? await fs.list(dir)) ?? []).map { $0.name.lowercased() })
        let folder = VfsPath.uniqueName(
          VfsPath.splitExtension(VfsPath.name(item.path)).base, isDirectory: true
        ) { existing.contains($0.lowercased()) }
        let target = VfsPath.join(dir, folder)
        try await fs.createDirectory(target)
        destDir = target
        label = folder
      } else {
        destDir = dir
        label = nil
      }
      let n = try await ZipArchiver.extract(
        from: node, sourceFS: item.fs, to: destDir, destinationFS: fs, onlyEntries: onlyEntries,
        progress: progress)
      if let folder = label {
        return L10n.fmt(.toastExtractedToFolderFmt, n, folder)
      }
      return L10n.fmt(.toastExtractedFmt, n)
    }
  }

  nonisolated static func summary(_ r: OperationResult, verb: String) -> String {
    var s = L10n.fmt(
      r.succeeded == 1 ? .opSummaryBaseOneFmt : .opSummaryBaseManyFmt, verb, r.succeeded)
    if r.skipped > 0 { s += L10n.fmt(.opSummarySkippedFmt, r.skipped) }
    if !r.failures.isEmpty {
      s += L10n.fmt(.opSummaryFailedFmt, r.failures.count, r.failures.first ?? "")
    } else if let firstWarn = r.warnings.first {
      s += " (\(firstWarn))"
    }
    return s
  }

  /// Deterministic cache folder name for a backend item (SHA-256 of `id \0 path`).
  public nonisolated static func cacheKey(_ item: VfsItem) -> String {
    let digest = SHA256.hash(data: Data("\(item.fs.id)\u{0}\(item.path)".utf8))
    return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
  }

  /// Returns a local file URL for any VFS file (remote files are downloaded to a cache).
  public nonisolated static func materialize(_ item: VfsItem) async throws -> URL {
    if let url = item.fs.localURL(for: item.path),
      FileManager.default.fileExists(atPath: url.path)
    {
      return url
    }
    let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("remote", isDirectory: true)
      .appendingPathComponent(
        AppModel.cacheKey(item), isDirectory: true)
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    let dest = cache.appendingPathComponent(VfsPath.name(item.path))
    let node = try await item.fs.stat(item.path)
    if let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path),
      (attrs[.size] as? NSNumber)?.int64Value == node.size, node.size > 0,
      let m = attrs[.modificationDate] as? Date, let nm = node.modified,
      abs(m.timeIntervalSince(nm)) < 2
    {
      return dest
    }
    let cacheFS = LocalFileSystem(id: "cache", displayName: "cache", rootURL: cache)
    let stream = try await item.fs.openRead(item.path, offset: 0)
    try await cacheFS.writeFile(
      "/" + VfsPath.name(item.path), from: stream, expectedSize: nil, progress: nil)
    if let nm = node.modified {
      try? FileManager.default.setAttributes([.modificationDate: nm], ofItemAtPath: dest.path)
    }
    return dest
  }
}

extension Notification.Name {
  public static let miniFileDidChange = Notification.Name("MiniFileDidChange")
}
