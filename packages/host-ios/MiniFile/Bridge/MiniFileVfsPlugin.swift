import AVFoundation
import AVKit
import Combine
import CryptoKit
import Foundation
import PDFKit
import Photos
import QuickLook
import UIKit

/// Directory snapshot entry cached in an LRU of 4 active snapshots (CRITIQUE_R2 R2-4).
private struct DirectorySnapshot {
  let id: String
  let fsId: String
  let dirPath: String
  let sortedItems: [(node: VfsNode, canonicalPath: String)]
  let fs: VirtualFileSystem
}

/// Active long-running operation record emitted via `operationProgress` & `getActiveOperations`.
private struct TrackedOperation {
  var id: String
  var kind: String
  var title: String
  var currentItem: String
  var processedItems: Int
  var totalItems: Int
  var processedBytes: Int64
  var totalBytes: Int64
  var bytesPerSecond: Int64
  var finished: Bool
  var cancelled: Bool
  var errorSummary: String?
  var unsafeSkipped: Int
  var task: Task<Void, Never>?
  var retryClosure: (@MainActor () -> Void)?

  func toDto() -> [String: Any] {
    var d: [String: Any] = [
      "id": id,
      "kind": kind,
      "title": title,
      "currentItem": currentItem,
      "processedItems": processedItems,
      "totalItems": totalItems,
      "processedBytes": processedBytes,
      "totalBytes": totalBytes,
      "bytesPerSecond": bytesPerSecond,
      "finished": finished,
      "cancelled": cancelled,
      "unsafeSkipped": unsafeSkipped,
    ]
    if let err = errorSummary { d["errorSummary"] = err }
    return d
  }
}

/// Pure UIKit QuickLook modal wrapper for native PDF viewer & external preview handoff.
@MainActor
private final class QuickLookModalPresenter: NSObject, QLPreviewControllerDataSource {
  private let urls: [URL]
  private var retainSelf: QuickLookModalPresenter?

  init(urls: [URL]) {
    self.urls = urls
    super.init()
  }

  func present(from presenter: UIViewController) {
    let ql = QLPreviewController()
    ql.dataSource = self
    retainSelf = self
    presenter.present(ql, animated: true)
  }

  func numberOfPreviewItems(in controller: QLPreviewController) -> Int { urls.count }
  func previewController(_ controller: QLPreviewController, previewItemAt index: Int)
    -> any QLPreviewItem
  {
    urls[index] as NSURL
  }
}

/// `MiniFileVfs`: Complete Capacitor 8 VFS, windowed directory listing, recursive search, file
/// operations, text codec, ZIP archive, PDFKit, native video fallback, favorites, FTP/GDrive/iCloud
/// bookmarks & sign-in flows, and incoming share staging plugin.
@MainActor
public final class MiniFileVfsPlugin: CapacitorPlugin {
  private static let maxDirectorySnapshots = 4
  private static let maxRetainedRetryableOps = 20
  private static let defaultDirectoryLimit = 500
  private static let maxDirectoryLimit = 2000
  private static let defaultMaxInlineTextBytes = 2 * 1024 * 1024
  private static let hardTextViewerCeilingBytes = 20 * 1024 * 1024
  private static let pdfLastPageDefaultsKey = "minifile.pdfLastPages"

  public let appModel: AppModel
  public let streamResolver: MiniFileStreamResolver

  private var dirSnapshots: [String: DirectorySnapshot] = [:]
  private var dirSnapshotOrder: [String] = []
  private var activeRequests: [String: Task<Void, Never>] = [:]
  private var operations: [String: TrackedOperation] = [:]
  private var operationOrder: [String] = []
  private var recentFailedRetryable: [String: TrackedOperation] = [:]
  private var retryableOrder: [String] = []
  private var lastOpEmitTime: Date = .distantPast
  private var conflictContinuations:
    [String: CheckedContinuation<(resolution: String, applyToAll: Bool), Never>] = [:]

  // Google Drive sign-in state
  private var gdriveState: [String: Any] = ["phase": "IDLE"]
  private let webAuthPresenter = WebAuthPresenter()

  // iCloud sign-in state
  private var icloudState: [String: Any] = ["phase": "IDLE"]
  private var activeICloudSession: ICloudSessionClient?
  private var activeICloudChallenge: ICloudTwoFactorChallenge?
  private var activeICloudExistingId: String?
  private var activeICloudDisplayName: String = "iCloud"
  private var icloudSignInTask: Task<Void, Never>?

  private var cancellables = Set<AnyCancellable>()
  private var didChangeObserver: NSObjectProtocol?

  public init(appModel: AppModel, streamResolver: MiniFileStreamResolver) {
    self.appModel = appModel
    self.streamResolver = streamResolver
    super.init(pluginId: "MiniFileVfs")
  }

  public override var promiseMethods: [String] {
    [
      "listVolumes", "mountFolder", "unmountFolder", "importFilesToDir",
      "stat", "listDirectory", "listDirectoryPage", "releaseDirectorySnapshot", "getSnapshotPaths",
      "getParent", "searchRecursive", "cancelRequest",
      "createFolder", "createFile", "rename", "transfer", "exportRemoteDocument", "deleteItems",
      "resolveConflict", "cancelOperation", "retryOperation", "getActiveOperations",
      "computeFolderStats", "computeChecksum", "toggleNomedia", "scanNomedia",
      "readTextFile", "saveTextFile", "saveTextFileAs",
      "listZipEntries", "compressToZip", "extractZip",
      "pdfOpen", "pdfSaveLastPage", "pdfSearch", "pdfClose", "presentNativePdfViewer",
      "createStreamUrl", "presentNativeVideoPlayer", "openExternally", "shareItems", "installApk",
      "listFavorites", "addFavorite", "removeFavorite", "renameFavorite", "reorderFavorites",
      "touchFavorite", "restoreDefaultFavorites", "exportFavoritesJson", "importFavoritesJson",
      "listServers", "testFtpConnection", "saveFtpServer", "removeServer",
      "updateGDriveMetadata", "getGDriveSignInState", "gdriveSignInSystemAccount",
      "gdriveStartBrowserSignIn", "gdriveSubmitPastedToken", "gdriveCancelSignIn",
      "updateICloudMetadata", "getICloudSignInState", "icloudStartSignIn", "icloudSubmit2FA",
      "icloudResendPush", "icloudSwitchToSms", "icloudSelectSmsPhone", "icloudApprovePcs",
      "icloudCancelSignIn",
      "getPendingIncomingShare", "updateIncomingShareFileName", "removeIncomingShareItem",
      "executeIncomingShareSave", "cancelIncomingShare",
    ]
  }

  public override func load() {
    appModel.$mounts
      .dropFirst()
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in
        Task { @MainActor [weak self] in
          guard let self else { return }
          let vols = await self.buildVolumesList()
          self.notifyListeners("volumesChanged", data: ["volumes": vols])
        }
      }
      .store(in: &cancellables)

    appModel.$pendingIncomingShare
      .dropFirst()
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in
        self?.emitIncomingShareState()
      }
      .store(in: &cancellables)

    didChangeObserver = NotificationCenter.default.addObserver(
      forName: .miniFileDidChange, object: nil, queue: .main
    ) { [weak self] _ in
      self?.notifyListeners("directoryInvalidated", data: [:])
    }
  }

  deinit {
    if let obs = didChangeObserver { NotificationCenter.default.removeObserver(obs) }
  }

  public func emitIncomingShareState() {
    let dto = buildIncomingShareDto()
    notifyListeners("incomingShareUpdated", data: ["share": dto ?? NSNull()])
  }

  public override func handle(_ call: CapacitorPluginCall) {
    switch call.methodName {
    // Volumes & Mounts
    case "listVolumes": handleListVolumes(call)
    case "mountFolder": handleMountFolder(call)
    case "unmountFolder": handleUnmountFolder(call)
    case "importFilesToDir": handleImportFilesToDir(call)

    // Browsing & Windowed Listing
    case "stat": handleStat(call)
    case "listDirectory": handleListDirectory(call)
    case "listDirectoryPage": handleListDirectoryPage(call)
    case "releaseDirectorySnapshot": handleReleaseDirectorySnapshot(call)
    case "getSnapshotPaths": handleGetSnapshotPaths(call)
    case "getParent": handleGetParent(call)
    case "searchRecursive": handleSearchRecursive(call)
    case "cancelRequest": handleCancelRequest(call)

    // Core File Operations
    case "createFolder": handleCreateFolder(call)
    case "createFile": handleCreateFile(call)
    case "rename": handleRename(call)
    case "transfer": handleTransfer(call)
    case "exportRemoteDocument": handleExportRemoteDocument(call)
    case "deleteItems": handleDeleteItems(call)
    case "resolveConflict": handleResolveConflict(call)
    case "cancelOperation": handleCancelOperation(call)
    case "retryOperation": handleRetryOperation(call)
    case "getActiveOperations":
      call.resolve(["operations": currentVisibleOperationsDto()])

    // Properties & Checksums
    case "computeFolderStats": handleComputeFolderStats(call)
    case "computeChecksum": handleComputeChecksum(call)
    case "toggleNomedia", "scanNomedia": call.unimplemented()

    // Text Editor
    case "readTextFile": handleReadTextFile(call)
    case "saveTextFile": handleSaveTextFile(call)
    case "saveTextFileAs": handleSaveTextFileAs(call)

    // ZIP Archive
    case "listZipEntries": handleListZipEntries(call)
    case "compressToZip": handleCompressToZip(call)
    case "extractZip": handleExtractZip(call)

    // PDF
    case "pdfOpen": handlePdfOpen(call)
    case "pdfSaveLastPage": handlePdfSaveLastPage(call)
    case "pdfSearch": handlePdfSearch(call)
    case "pdfClose": handlePdfClose(call)
    case "presentNativePdfViewer": handlePresentNativePdfViewer(call)

    // Streaming & Native Open / Share / Video Fallback
    case "createStreamUrl": handleCreateStreamUrl(call)
    case "presentNativeVideoPlayer": handlePresentNativeVideoPlayer(call)
    case "openExternally": handleOpenExternally(call)
    case "shareItems": handleShareItems(call)
    case "installApk": call.unimplemented()

    // Favorites
    case "listFavorites":
      call.resolve(["favorites": appModel.favorites.map(BridgeJson.favoriteDto)])
    case "addFavorite": handleAddFavorite(call)
    case "removeFavorite": handleRemoveFavorite(call)
    case "renameFavorite": handleRenameFavorite(call)
    case "reorderFavorites": handleReorderFavorites(call)
    case "touchFavorite": handleTouchFavorite(call)
    case "restoreDefaultFavorites":
      appModel.restoreDefaultFavorites()
      call.resolve(["favorites": appModel.favorites.map(BridgeJson.favoriteDto)])
    case "exportFavoritesJson": handleExportFavoritesJson(call)
    case "importFavoritesJson": handleImportFavoritesJson(call)

    // Remote Servers
    case "listServers": handleListServers(call)
    case "testFtpConnection": handleTestFtpConnection(call)
    case "saveFtpServer": handleSaveFtpServer(call)
    case "removeServer": handleRemoveServer(call)
    case "updateGDriveMetadata": handleUpdateGDriveMetadata(call)
    case "getGDriveSignInState": call.resolve(["state": gdriveState])
    case "gdriveSignInSystemAccount": call.unimplemented()
    case "gdriveStartBrowserSignIn": handleGDriveStartBrowserSignIn(call)
    case "gdriveSubmitPastedToken": handleGDriveSubmitPastedToken(call)
    case "gdriveCancelSignIn":
      webAuthPresenter.cancel()
      updateGDriveState(["phase": "IDLE"])
      call.resolve()
    case "updateICloudMetadata": handleUpdateICloudMetadata(call)
    case "getICloudSignInState": call.resolve(["state": icloudState])
    case "icloudStartSignIn": handleICloudStartSignIn(call)
    case "icloudSubmit2FA": handleICloudSubmit2FA(call)
    case "icloudResendPush": handleICloudResendPush(call)
    case "icloudSwitchToSms": handleICloudSwitchToSms(call)
    case "icloudSelectSmsPhone": handleICloudSelectSmsPhone(call)
    case "icloudApprovePcs": handleICloudApprovePcs(call)
    case "icloudCancelSignIn": handleICloudCancelSignIn(call)

    // Incoming Shares
    case "getPendingIncomingShare":
      call.resolve(["share": buildIncomingShareDto() ?? NSNull()])
    case "updateIncomingShareFileName": handleUpdateIncomingShareFileName(call)
    case "removeIncomingShareItem": handleRemoveIncomingShareItem(call)
    case "executeIncomingShareSave": handleExecuteIncomingShareSave(call)
    case "cancelIncomingShare": handleCancelIncomingShare(call)

    default:
      call.unimplemented()
    }
  }

  // MARK: - Path & Backend Helpers

  public nonisolated static func serverId(for error: Error, candidateFsIds: [String]) -> String? {
    func id(withPrefix prefix: String) -> String? {
      for fsId in candidateFsIds where fsId.hasPrefix(prefix) {
        let rest = String(fsId.dropFirst(prefix.count))
        if !rest.isEmpty { return rest }
      }
      return nil
    }
    if error is DriveError {
      return id(withPrefix: "gdrive:") ?? id(withPrefix: "icloud:")
    }
    if error is ICloudError {
      return id(withPrefix: "icloud:") ?? id(withPrefix: "gdrive:")
    }
    return id(withPrefix: "gdrive:") ?? id(withPrefix: "icloud:") ?? id(withPrefix: "ftp:")
  }

  private func runVfsTask(
    _ call: CapacitorPluginCall,
    fsIds: [String],
    priority: TaskPriority = .userInitiated,
    _ work: @escaping @Sendable () async throws -> [String: Any]
  ) {
    Task.detached(priority: priority) {
      do {
        let out = try await work()
        call.resolve(out)
      } catch {
        let sid = Self.serverId(for: error, candidateFsIds: fsIds)
        let mapped = BridgeErrorMapper.map(error, serverId: sid)
        call.reject(mapped.message, code: mapped.code, data: mapped.data)
      }
    }
  }

  /// Resolves a staged `file://` URL strictly inside `Caches/MiniFilePhotosOutbox/` (P0-1
  /// defense-in-depth so both direct `ph:` paths and staged outbox paths work cleanly in
  /// `resolveVfs`, `transfer`, and `shareItems`).
  private func resolveOutboxFileURL(_ rawPath: String) -> URL? {
    MiniFileFileAccessGuard.resolveOutboxFileURL(rawPath, appModel: appModel)
  }

  private func resolveVfs(_ rawPath: String) throws -> (
    fs: VirtualFileSystem, fsId: String, path: String
  ) {
    // Allow staged outbox files strictly inside Caches/MiniFilePhotosOutbox/ (P0-1).
    if let stagedURL = resolveOutboxFileURL(rawPath) {
      let stagedFS = LocalFileSystem(
        id: "staged-outbox",
        displayName: "Staged",
        rootURL: stagedURL.deletingLastPathComponent(),
        readOnly: true)
      return (stagedFS, "staged-outbox", "/" + stagedURL.lastPathComponent)
    }
    // Reject raw sandbox paths pointing outside allowed roots (e.g., Application Support / Library),
    // while always permitting canonical virtual paths like `file:///` or `file:///Library`.
    if MiniFileFileAccessGuard.isDisallowedRawFilePath(rawPath, appModel: appModel) {
      throw CapacitorPluginError("Access denied for private path", code: "PERMISSION_DENIED")
    }
    guard
      let parsed = MiniFileCanonicalPath.parse(rawPath, localRootURL: appModel.localFS.rootURL),
      case .vfs(let fsId, let vPath) = parsed
    else {
      throw CapacitorPluginError("Invalid VFS path: \(rawPath)", code: "INVALID_ARGUMENT")
    }
    guard let fs = appModel.fileSystem(fsId) else {
      throw CapacitorPluginError("Storage backend unavailable: \(fsId)", code: "UNAVAILABLE")
    }
    guard MiniFileFileAccessGuard.validateResolvedVfs(fs, path: vPath, appModel: appModel) else {
      throw CapacitorPluginError("Access denied for path outside allowed roots", code: "PERMISSION_DENIED")
    }
    return (fs, fsId, vPath)
  }

  private func resolveVfsItems(_ rawPaths: [String]) throws -> [VfsItem] {
    try rawPaths.map { raw in
      let (fs, _, path) = try resolveVfs(raw)
      return VfsItem(fs: fs, path: path)
    }
  }

  // MARK: - Volumes & Mounts

  private func buildVolumesList() async -> [[String: Any]] {
    let localFS = appModel.localFS
    let localName = appModel.localDisplayName
    let usage = await localFS.storageUsage() ?? StorageUsage(total: 0, free: 0)
    let breakdown = await Task.detached(priority: .utility) {
      let totalLocal = localFS.directorySize("/")
      let received = localFS.directorySize("/Received")
      return (max(0, totalLocal - received), received)
    }.value

    var volumes: [[String: Any]] = [
      BridgeJson.volumeDto(
        id: "local",
        name: localName,
        kind: "IOS_LOCAL",
        rootPath: "file:///",
        totalBytes: usage.total,
        freeBytes: usage.free,
        localUsedBytes: breakdown.0,
        receivedBytes: breakdown.1,
        isMounted: true,
        needsGrant: false,
        subtitle: "Documents")
    ]

    for mount in appModel.mounts {
      let fsId = "ext:\(mount.id)"
      let extUsage = await appModel.fileSystem(fsId)?.storageUsage()
      volumes.append(
        BridgeJson.volumeDto(
          id: mount.id,
          name: mount.name,
          kind: "IOS_EXTERNAL",
          rootPath: MiniFileCanonicalPath.format(fsId: fsId, path: "/"),
          totalBytes: extUsage?.total ?? 0,
          freeBytes: extUsage?.free ?? 0,
          isMounted: extUsage != nil,
          needsGrant: false,
          subtitle: L10n.tr(.externalMountedSubtitle)))
    }
    return volumes
  }

  private func handleListVolumes(_ call: CapacitorPluginCall) {
    Task { @MainActor in
      let volumes = await buildVolumesList()
      call.resolve(["volumes": volumes, "primaryBasePath": "file:///"])
    }
  }

  private func handleMountFolder(_ call: CapacitorPluginCall) {
    guard let presenter = bridge?.presentingViewController() else {
      call.reject("No presenting view controller", code: "UNAVAILABLE")
      return
    }
    Task { @MainActor in
      let picker = DocumentFilePicker()
      guard let url = await picker.pickFolder(from: presenter) else {
        call.resolve(["mounted": NSNull()])
        return
      }
      do {
        let mount = try appModel.addMountReturning(url)
        let fsId = "ext:\(mount.id)"
        let extUsage = await appModel.fileSystem(fsId)?.storageUsage()
        let dto = BridgeJson.volumeDto(
          id: mount.id,
          name: mount.name,
          kind: "IOS_EXTERNAL",
          rootPath: MiniFileCanonicalPath.format(fsId: fsId, path: "/"),
          totalBytes: extUsage?.total ?? 0,
          freeBytes: extUsage?.free ?? 0,
          isMounted: true,
          needsGrant: false,
          subtitle: L10n.tr(.externalMountedSubtitle))
        call.resolve(["mounted": dto])
      } catch {
        call.reject(error)
      }
    }
  }

  private func handleUnmountFolder(_ call: CapacitorPluginCall) {
    guard let id = call.string("id"), !id.isEmpty else {
      call.reject("Missing volume id", code: "INVALID_ARGUMENT")
      return
    }
    let cleanId = id.hasPrefix("ext:") ? String(id.dropFirst(4)) : id
    appModel.removeMount(id: cleanId)
    call.resolve()
  }

  private func handleImportFilesToDir(_ call: CapacitorPluginCall) {
    guard let destRaw = call.string("destDir"),
      let presenter = bridge?.presentingViewController()
    else {
      call.reject("Missing destDir or presenter", code: "INVALID_ARGUMENT")
      return
    }
    let dest: (fs: VirtualFileSystem, fsId: String, path: String)
    do {
      dest = try resolveVfs(destRaw)
    } catch {
      call.reject(error)
      return
    }
    Task { @MainActor in
      let picker = DocumentFilePicker()
      let urls = await picker.pickFiles(from: presenter, allowsMultipleSelection: true)
      guard !urls.isEmpty else {
        call.resolve(["importedCount": 0])
        return
      }
      let opId = startTrackedOperation(
        kind: "COPY", title: L10n.tr(.opImporting), totalItems: urls.count,
        candidateFsIds: [dest.fsId]
      ) { [weak self] opId in
        guard let self else { return }
        var imported = 0
        for (idx, url) in urls.enumerated() {
          try Task.checkCancellation()
          let scoped = url.startAccessingSecurityScopedResource()
          defer { if scoped { url.stopAccessingSecurityScopedResource() } }
          let name = IncomingShareName.sanitize(url.lastPathComponent)
          let parentFS = LocalFileSystem(
            id: "import-src", displayName: "Import", rootURL: url.deletingLastPathComponent(),
            readOnly: true)
          let item = VfsItem(fs: parentFS, path: "/" + url.lastPathComponent, destinationName: name)
          let res = try await FileOperations.transfer(
            [item], to: dest.fs, destDir: dest.path, move: false, policy: .rename
          ) { p in
            Task { @MainActor [weak self] in
              self?.updateOperationProgress(
                opId: opId, currentItem: name, processedItems: idx, totalItems: urls.count,
                processedBytes: p.processedBytes, totalBytes: p.totalBytes)
            }
          }
          imported += res.succeeded
        }
        await MainActor.run {
          self.finishOperation(
            opId: opId,
            message: L10n.fmt(.toastImportedToReceivedFmt, imported),
            destinationToOpen: destRaw)
          self.notifyListeners("directoryInvalidated", data: ["dirPath": destRaw])
        }
      }
      call.resolve(["operationId": opId, "importedCount": urls.count])
    }
  }

  // MARK: - Browsing & Windowed Directory Listing (R2-4)

  private func handleStat(_ call: CapacitorPluginCall) {
    guard let raw = call.string("path") else {
      call.reject("Missing path", code: "INVALID_ARGUMENT")
      return
    }
    // Support `ph:` PhotoKit asset stat so MediaEditor/MediaViewer can inspect MIME & filename.
    if let parsed = MiniFileCanonicalPath.parse(raw, localRootURL: appModel.localFS.rootURL),
      case .photoAsset(let localId) = parsed
    {
      guard PhotoLibrarySource.shared.authState.canBrowseLibrary,
        let asset = PhotoLibrarySource.shared.asset(forLocalIdentifier: localId)
      else {
        call.resolve(["node": NSNull()])
        return
      }
      let isVideo = asset.mediaType == .video
      let resources = PHAssetResource.assetResources(for: asset)
      let primary =
        resources.first { $0.type == (isVideo ? .video : .photo) } ?? resources.first
      let name = primary?.originalFilename ?? (isVideo ? "Video.mov" : "Photo.heic")
      let mime = isVideo ? "video/quicktime" : "image/heic"
      let mtimeMs = BridgeJson.epochMs(asset.modificationDate ?? asset.creationDate)
      var dto: [String: Any] = [
        "path": raw,
        "name": name,
        "isDirectory": false,
        "size": -1,
        "lastModifiedMs": mtimeMs,
        "mimeType": mime,
        "isHidden": false,
        "canRead": true,
        "canWrite": true,
        "isSymlink": false,
        "childCount": -1,
        "hasNomedia": false,
      ]
      if let tok = streamResolver.mintToken(kind: .thumb, canonicalPath: raw, mtimeMs: mtimeMs) {
        dto["thumbToken"] = tok
      }
      call.resolve(["node": dto])
      return
    }
    let resolved: (fs: VirtualFileSystem, fsId: String, path: String)
    do { resolved = try resolveVfs(raw) } catch {
      call.reject(error)
      return
    }
    let resolver = streamResolver
    let includeThumbs = appModel.settings.showThumbnails
    runVfsTask(call, fsIds: [resolved.fsId]) {
      do {
        let node = try await resolved.fs.stat(resolved.path)
        let dto = BridgeJson.vfsNodeDto(
          node, fs: resolved.fs, streamResolver: resolver, includeThumbToken: includeThumbs)
        return ["node": dto]
      } catch VfsError.notFound {
        return ["node": NSNull()]
      }
    }
  }

  private func handleListDirectory(_ call: CapacitorPluginCall) {
    guard let raw = call.string("path") else {
      call.reject("Missing path", code: "INVALID_ARGUMENT")
      return
    }
    let resolved: (fs: VirtualFileSystem, fsId: String, path: String)
    do { resolved = try resolveVfs(raw) } catch {
      call.reject(error)
      return
    }
    let includeHidden = call.bool("includeHidden") ?? appModel.settings.showHidden
    let filterQuery = (call.string("filterQuery") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let requestedLimit = call.int("limit") ?? Self.defaultDirectoryLimit
    let limit = max(1, min(Self.maxDirectoryLimit, requestedLimit))
    let offset = max(0, call.int("offset") ?? 0)
    let requestId = call.string("requestId")

    let sortObj = call.object("sort")
    let sortField: SortField = {
      guard let by = (sortObj?["by"] as? String)?.uppercased() else {
        return appModel.settings.sortField
      }
      switch by {
      case "NAME": return .name
      case "SIZE": return .size
      case "DATE": return .date
      case "TYPE": return .type
      default: return appModel.settings.sortField
      }
    }()
    let ascending = (sortObj?["ascending"] as? Bool) ?? appModel.settings.sortAscending
    let foldersFirst = (sortObj?["foldersFirst"] as? Bool) ?? appModel.settings.foldersFirst
    let includeThumbs = appModel.settings.showThumbnails
    let resolver = streamResolver

    let task = Task.detached(priority: .userInitiated) { [weak self] in
      do {
        try Task.checkCancellation()
        let dirNode = try? await resolved.fs.stat(resolved.path)
        var children = try await resolved.fs.list(resolved.path)
        try Task.checkCancellation()
        if !includeHidden {
          children = children.filter { !$0.isHidden }
        }
        if !filterQuery.isEmpty {
          children = children.filter { VfsSearch.matches($0.name, query: filterQuery) }
        }
        children = children.sorted(by: sortField, ascending: ascending, foldersFirst: foldersFirst)
        let mapped: [(node: VfsNode, canonicalPath: String)] = children.map { n in
          (n, MiniFileCanonicalPath.format(fsId: resolved.fsId, path: n.path))
        }
        let totalCount = mapped.count
        let start = min(offset, totalCount)
        let end = min(start + limit, totalCount)
        let pageDtos = mapped[start..<end].map { entry in
          BridgeJson.vfsNodeDto(
            entry.node, fs: resolved.fs, streamResolver: resolver, includeThumbToken: includeThumbs)
        }
        let dirNodeDto: Any =
          dirNode.map {
            BridgeJson.vfsNodeDto(
              $0, fs: resolved.fs, streamResolver: resolver, includeThumbToken: false)
          } ?? NSNull()
        let softNotice: String? =
          await (resolved.fs as? ICloudThumbnailProviding)?.sharedAlbumsSoftError()
        let snapshotId = "dir_" + UUID().uuidString.lowercased()
        let snapshot = DirectorySnapshot(
          id: snapshotId, fsId: resolved.fsId, dirPath: resolved.path, sortedItems: mapped,
          fs: resolved.fs)

        await MainActor.run { [weak self] in
          guard let self else { return }
          if let requestId { self.activeRequests.removeValue(forKey: requestId) }
          self.storeDirectorySnapshot(snapshot)
          var payload: [String: Any] = [
            "snapshotId": snapshotId,
            "dirNode": dirNodeDto,
            "items": pageDtos,
            "offset": start,
            "totalCount": totalCount,
            "hasMore": end < totalCount,
            "isReadOnly": resolved.fs.isReadOnly(at: resolved.path),
            "isMediaRootCandidate": false,
            "resolvedLens": "FILES",
          ]
          if let requestId { payload["requestId"] = requestId }
          if let softNotice, !softNotice.isEmpty { payload["softNotice"] = softNotice }
          call.resolve(payload)
        }
      } catch {
        await MainActor.run { [weak self] in
          if let requestId { self?.activeRequests.removeValue(forKey: requestId) }
          let serverId = resolved.fsId.split(separator: ":", maxSplits: 1).dropFirst().first.map(String.init)
          let mapped = BridgeErrorMapper.map(error, serverId: serverId)
          call.reject(mapped.message, code: mapped.code, data: mapped.data)
        }
      }
    }
    if let requestId { activeRequests[requestId] = task }
  }

  private func storeDirectorySnapshot(_ snapshot: DirectorySnapshot) {
    dirSnapshots[snapshot.id] = snapshot
    dirSnapshotOrder.removeAll { $0 == snapshot.id }
    dirSnapshotOrder.append(snapshot.id)
    while dirSnapshotOrder.count > Self.maxDirectorySnapshots {
      let evicted = dirSnapshotOrder.removeFirst()
      dirSnapshots.removeValue(forKey: evicted)
    }
  }

  private func handleListDirectoryPage(_ call: CapacitorPluginCall) {
    guard let snapshotId = call.string("snapshotId"), let snap = dirSnapshots[snapshotId] else {
      call.reject("Directory snapshot expired or not found", code: "NOT_FOUND")
      return
    }
    let offset = max(0, call.int("offset") ?? 0)
    let limit = max(1, min(Self.maxDirectoryLimit, call.int("limit") ?? Self.defaultDirectoryLimit))
    // Touch LRU order.
    dirSnapshotOrder.removeAll { $0 == snapshotId }
    dirSnapshotOrder.append(snapshotId)

    let includeThumbs = appModel.settings.showThumbnails
    let resolver = streamResolver
    let totalCount = snap.sortedItems.count
    let start = min(offset, totalCount)
    let end = min(start + limit, totalCount)
    let slice = Array(snap.sortedItems[start..<end])
    call.runAsync {
      let items = slice.map { entry in
        BridgeJson.vfsNodeDto(
          entry.node, fs: snap.fs, streamResolver: resolver, includeThumbToken: includeThumbs)
      }
      return [
        "items": items,
        "offset": start,
        "totalCount": totalCount,
        "hasMore": end < totalCount,
      ]
    }
  }

  private func handleReleaseDirectorySnapshot(_ call: CapacitorPluginCall) {
    if let id = call.string("snapshotId") {
      dirSnapshots.removeValue(forKey: id)
      dirSnapshotOrder.removeAll { $0 == id }
    }
    call.resolve()
  }

  private func handleGetSnapshotPaths(_ call: CapacitorPluginCall) {
    guard let snapshotId = call.string("snapshotId"), let snap = dirSnapshots[snapshotId] else {
      call.reject("Directory snapshot expired or not found", code: "NOT_FOUND")
      return
    }
    let rawRanges = (call.array("ranges") as? [[String: Any]]) ?? []
    var paths: [String] = []
    let count = snap.sortedItems.count
    for r in rawRanges {
      let start = max(0, min(count, (r["start"] as? NSNumber)?.intValue ?? 0))
      let end = max(start, min(count, (r["end"] as? NSNumber)?.intValue ?? start))
      for idx in start..<end {
        paths.append(snap.sortedItems[idx].canonicalPath)
      }
    }
    call.resolve(["paths": paths])
  }

  private func handleGetParent(_ call: CapacitorPluginCall) {
    guard let raw = call.string("path"),
      let parsed = MiniFileCanonicalPath.parse(raw, localRootURL: appModel.localFS.rootURL),
      case .vfs(let fsId, let vPath) = parsed
    else {
      call.resolve(["parentPath": NSNull()])
      return
    }
    if VfsPath.isRoot(vPath) {
      call.resolve(["parentPath": NSNull()])
      return
    }
    let parent = VfsPath.parent(vPath)
    call.resolve(["parentPath": MiniFileCanonicalPath.format(fsId: fsId, path: parent)])
  }

  private func handleSearchRecursive(_ call: CapacitorPluginCall) {
    guard let dirRaw = call.string("dir"),
      let query = call.string("query"),
      let requestId = call.string("requestId")
    else {
      call.reject("Missing dir, query, or requestId", code: "INVALID_ARGUMENT")
      return
    }
    let resolved: (fs: VirtualFileSystem, fsId: String, path: String)
    do { resolved = try resolveVfs(dirRaw) } catch {
      call.reject(error)
      return
    }
    let includeHidden = call.bool("includeHidden") ?? false
    let maxDepth = call.int("maxDepth") ?? 32
    let includeThumbs = appModel.settings.showThumbnails
    let resolver = streamResolver

    activeRequests[requestId]?.cancel()
    let task = Task.detached(priority: .userInitiated) { [weak self] in
      var totalHits = 0
      var batch: [[String: Any]] = []
      var lastEmit = Date()

      func flushBatch(force: Bool = false) {
        guard !batch.isEmpty else { return }
        let now = Date()
        if !force && now.timeIntervalSince(lastEmit) < 0.1 && batch.count < 50 { return }
        let toSend = batch
        batch.removeAll(keepingCapacity: true)
        lastEmit = now
        self?.notifyListeners("searchHits", data: ["requestId": requestId, "hits": toSend])
      }

      do {
        // BFS with depth tracking & batched <= 10 Hz `searchHits` emission (R2-4).
        var queue: [(path: String, depth: Int)] = [(resolved.path, 0)]
        var visited = 0
        let maxDirs = 5000
        let maxResults = 500
        while !queue.isEmpty && totalHits < maxResults && visited < maxDirs {
          try Task.checkCancellation()
          let current = queue.removeFirst()
          visited += 1
          guard let children = try? await resolved.fs.list(current.path) else { continue }
          for child in children {
            if !includeHidden && child.isHidden { continue }
            if VfsSearch.matches(child.name, query: query) {
              let rel = VfsPath.relative(child.path, to: resolved.path) ?? child.name
              let nodeDto = BridgeJson.vfsNodeDto(
                child, fs: resolved.fs, streamResolver: resolver, includeThumbToken: includeThumbs)
              batch.append(["relativePath": rel, "node": nodeDto])
              totalHits += 1
              flushBatch()
              if totalHits >= maxResults { break }
            }
            if child.isDirectory && current.depth < maxDepth {
              queue.append((child.path, current.depth + 1))
            }
          }
        }
        flushBatch(force: true)
        await MainActor.run { [weak self] in
          self?.activeRequests.removeValue(forKey: requestId)
          self?.notifyListeners(
            "searchDone",
            data: ["requestId": requestId, "totalHits": totalHits, "cancelled": false])
        }
      } catch is CancellationError {
        flushBatch(force: true)
        await MainActor.run { [weak self] in
          self?.activeRequests.removeValue(forKey: requestId)
          self?.notifyListeners(
            "searchDone",
            data: ["requestId": requestId, "totalHits": totalHits, "cancelled": true])
        }
      } catch {
        flushBatch(force: true)
        await MainActor.run { [weak self] in
          self?.activeRequests.removeValue(forKey: requestId)
          self?.notifyListeners(
            "searchDone",
            data: [
              "requestId": requestId,
              "totalHits": totalHits,
              "cancelled": false,
              "error": error.localizedDescription,
            ])
        }
      }
    }
    activeRequests[requestId] = task
    call.resolve()
  }

  private func handleCancelRequest(_ call: CapacitorPluginCall) {
    if let requestId = call.string("requestId") {
      activeRequests[requestId]?.cancel()
      activeRequests.removeValue(forKey: requestId)
    }
    call.resolve()
  }

  // MARK: - Core File Operations

  private func handleCreateFolder(_ call: CapacitorPluginCall) {
    guard let dirRaw = call.string("dir"), let name = call.string("name") else {
      call.reject("Missing dir or name", code: "INVALID_ARGUMENT")
      return
    }
    let resolved: (fs: VirtualFileSystem, fsId: String, path: String)
    do { resolved = try resolveVfs(dirRaw) } catch {
      call.reject(error)
      return
    }
    runVfsTask(call, fsIds: [resolved.fsId]) { [weak self] in
      let created = try await FileOperations.makeFolder(
        fs: resolved.fs, dir: resolved.path, name: name)
      let canonical = MiniFileCanonicalPath.format(fsId: resolved.fsId, path: created)
      self?.notifyListeners("directoryInvalidated", data: ["dirPath": dirRaw])
      return ["path": canonical]
    }
  }

  private func handleCreateFile(_ call: CapacitorPluginCall) {
    guard let dirRaw = call.string("dir"), let name = call.string("name") else {
      call.reject("Missing dir or name", code: "INVALID_ARGUMENT")
      return
    }
    let resolved: (fs: VirtualFileSystem, fsId: String, path: String)
    do { resolved = try resolveVfs(dirRaw) } catch {
      call.reject(error)
      return
    }
    runVfsTask(call, fsIds: [resolved.fsId]) { [weak self] in
      let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard VfsPath.isValidName(trimmed) else { throw VfsError.invalidName(name) }
      let target = VfsPath.join(resolved.path, trimmed)
      if await resolved.fs.exists(target) { throw VfsError.alreadyExists(target) }
      try await resolved.fs.writeData(target, Data())
      let canonical = MiniFileCanonicalPath.format(fsId: resolved.fsId, path: target)
      self?.notifyListeners("directoryInvalidated", data: ["dirPath": dirRaw])
      return ["path": canonical]
    }
  }

  private func handleRename(_ call: CapacitorPluginCall) {
    guard let raw = call.string("path"), let newName = call.string("newName") else {
      call.reject("Missing path or newName", code: "INVALID_ARGUMENT")
      return
    }
    let resolved: (fs: VirtualFileSystem, fsId: String, path: String)
    do { resolved = try resolveVfs(raw) } catch {
      call.reject(error)
      return
    }
    runVfsTask(call, fsIds: [resolved.fsId]) { [weak self] in
      let renamed = try await FileOperations.rename(
        fs: resolved.fs, path: resolved.path, newName: newName)
      let canonical = MiniFileCanonicalPath.format(fsId: resolved.fsId, path: renamed)
      let parentCanonical = MiniFileCanonicalPath.format(
        fsId: resolved.fsId, path: VfsPath.parent(resolved.path))
      self?.notifyListeners("directoryInvalidated", data: ["dirPath": parentCanonical])
      return ["path": canonical]
    }
  }

  private func handleTransfer(_ call: CapacitorPluginCall) {
    guard let itemPaths = call.stringArray("items"), !itemPaths.isEmpty,
      let destRaw = call.string("destDir"),
      let mode = call.string("mode")?.uppercased()
    else {
      call.reject("Missing items, destDir, or mode", code: "INVALID_ARGUMENT")
      return
    }
    let isMove = (mode == "MOVE")
    let dest: (fs: VirtualFileSystem, fsId: String, path: String)
    do { dest = try resolveVfs(destRaw) } catch {
      call.reject(error)
      return
    }

    var vfsItems: [VfsItem] = []
    var photoIds: [String] = []
    var sourceFsIds: [String] = []
    for raw in itemPaths {
      if let parsed = MiniFileCanonicalPath.parse(raw, localRootURL: appModel.localFS.rootURL),
        case .photoAsset(let localId) = parsed
      {
        photoIds.append(localId)
      } else {
        do {
          let resolved = try resolveVfs(raw)
          vfsItems.append(VfsItem(fs: resolved.fs, path: resolved.path))
          sourceFsIds.append(resolved.fsId)
        } catch {
          call.reject(error)
          return
        }
      }
    }
    guard !vfsItems.isEmpty || !photoIds.isEmpty else {
      call.reject("No valid items to transfer", code: "INVALID_ARGUMENT")
      return
    }

    let opId = launchTransferOperation(
      items: vfsItems, photoIds: photoIds, sourceFsIds: sourceFsIds,
      dest: dest, destRaw: destRaw, isMove: isMove)
    call.resolve(["operationId": opId])
  }

  private func launchTransferOperation(
    items: [VfsItem],
    photoIds: [String] = [],
    sourceFsIds: [String] = [],
    dest: (fs: VirtualFileSystem, fsId: String, path: String),
    destRaw: String,
    isMove: Bool
  ) -> String {
    let confirmOverwrite = appModel.settings.confirmOverwrite
    let exportOpts = PhotoAssetExporter.Options(
      format: appModel.settings.galleryExportFormat,
      removeLocation: appModel.settings.galleryRemoveLocation,
      includeLivePhotoVideo: appModel.settings.galleryIncludeLivePhotoVideo)
    let kind = isMove ? "MOVE" : "COPY"
    let title = isMove ? L10n.tr(.opMoving) : L10n.tr(.opCopying)
    let verb = isMove ? L10n.tr(.opMovedVerb) : L10n.tr(.opCopiedVerb)
    let resolver = streamResolver
    let candidateFsIds = sourceFsIds + [dest.fsId]

    return startTrackedOperation(
      kind: kind,
      title: title,
      totalItems: items.count + photoIds.count,
      candidateFsIds: candidateFsIds,
      retry: { [weak self] in
        _ = self?.launchTransferOperation(
          items: items, photoIds: photoIds, sourceFsIds: sourceFsIds,
          dest: dest, destRaw: destRaw, isMove: isMove)
      }
    ) { [weak self] opId in
      guard let self else { return }
      var photoSession: PhotoAssetExporter.ExportSession?
      defer { photoSession?.cleanup() }

      // P1-9: Materialize `ph:` PhotoKit items via PhotoAssetExporter into outbox scratch before
      // copying into destination VFS, then clean up scratch in `defer`.
      var allItems: [(item: VfsItem, move: Bool)] = items.map { ($0, isMove) }
      if !photoIds.isEmpty {
        let assets: [PHAsset] = await MainActor.run {
          photoIds.compactMap { PhotoLibrarySource.shared.asset(forLocalIdentifier: $0) }
        }
        guard !assets.isEmpty else {
          throw MediaSourceError.assetNotFound
        }
        let session = try await PhotoAssetExporter.export(assets: assets, options: exportOpts) { p in
          Task { @MainActor [weak self] in
            self?.updateOperationProgress(
              opId: opId, currentItem: p.currentItem, processedItems: p.processedItems,
              totalItems: max(items.count + assets.count, p.totalItems),
              processedBytes: 0, totalBytes: 0)
          }
        }
        photoSession = session
        // PhotoKit exported items are always copied from temporary scratch (never moved out of scratch
        // as if deleting PhotoKit assets silently).
        allItems.append(contentsOf: session.items.map { ($0, false) })
      }

      var applyAllPolicy: ConflictPolicy? = nil
      var aggregate = OperationResult()

      for (item, shouldMove) in allItems {
        try Task.checkCancellation()
        let srcNode = try await item.fs.stat(item.path)
        let targetName = item.destinationName ?? srcNode.name
        let candidatePath = VfsPath.join(dest.path, targetName)
        var itemPolicy: ConflictPolicy = applyAllPolicy ?? .rename

        if confirmOverwrite && applyAllPolicy == nil,
          let existingNode = try? await dest.fs.stat(candidatePath)
        {
          let choice = await self.promptConflict(
            source: BridgeJson.vfsNodeDto(srcNode, fs: item.fs, streamResolver: resolver),
            existing: BridgeJson.vfsNodeDto(existingNode, fs: dest.fs, streamResolver: resolver))
          let mapped: ConflictPolicy
          switch choice.resolution.uppercased() {
          case "SKIP": mapped = .skip
          case "OVERWRITE": mapped = .overwrite
          default: mapped = .rename
          }
          if choice.applyToAll { applyAllPolicy = mapped }
          itemPolicy = mapped
        }

        let res = try await FileOperations.transfer(
          [item], to: dest.fs, destDir: dest.path, move: shouldMove, policy: itemPolicy
        ) { p in
          Task { @MainActor [weak self] in
            self?.updateOperationProgress(
              opId: opId,
              currentItem: p.currentItem,
              processedItems: aggregate.succeeded + aggregate.skipped + p.processedItems,
              totalItems: max(allItems.count, p.totalItems),
              processedBytes: aggregate.bytes + p.processedBytes,
              totalBytes: max(aggregate.bytes + p.totalBytes, p.totalBytes))
          }
        }
        aggregate.succeeded += res.succeeded
        aggregate.skipped += res.skipped
        aggregate.bytes += res.bytes
        aggregate.failures.append(contentsOf: res.failures)
        aggregate.warnings.append(contentsOf: res.warnings)
      }

      let summary = AppModel.summary(aggregate, verb: verb)
      await MainActor.run {
        self.finishOperation(
          opId: opId,
          message: summary,
          destinationToOpen: destRaw,
          error: aggregate.failures.first,
          canRetry: !aggregate.failures.isEmpty)
        self.notifyListeners("directoryInvalidated", data: ["dirPath": destRaw])
        Task { await self.appModel.refreshUsage() }
      }
    }
  }

  private func promptConflict(
    source: [String: Any], existing: [String: Any]
  ) async -> (resolution: String, applyToAll: Bool) {
    let conflictId = "conf_" + UUID().uuidString.lowercased()
    return await withCheckedContinuation { cont in
      Task { @MainActor [weak self] in
        guard let self else {
          cont.resume(returning: ("KEEP_BOTH", false))
          return
        }
        self.conflictContinuations[conflictId] = cont
        self.notifyListeners(
          "conflictPrompt",
          data: [
            "conflictId": conflictId,
            "source": source,
            "existing": existing,
          ])
      }
    }
  }

  private func handleResolveConflict(_ call: CapacitorPluginCall) {
    guard let conflictId = call.string("conflictId"),
      let resolution = call.string("resolution")
    else {
      call.reject("Missing conflictId or resolution", code: "INVALID_ARGUMENT")
      return
    }
    let applyToAll = call.bool("applyToAll") ?? false
    if let cont = conflictContinuations.removeValue(forKey: conflictId) {
      cont.resume(returning: (resolution, applyToAll))
    }
    call.resolve()
  }

  private func handleExportRemoteDocument(_ call: CapacitorPluginCall) {
    guard let rawPath = call.string("path"),
      let formatId = call.string("formatId"),
      let destRaw = call.string("destDir"),
      let exportFormat = BridgeJson.workspaceExportFormat(fromId: formatId)
    else {
      call.reject("Invalid exportRemoteDocument parameters", code: "INVALID_ARGUMENT")
      return
    }
    let source: (fs: VirtualFileSystem, fsId: String, path: String)
    let dest: (fs: VirtualFileSystem, fsId: String, path: String)
    do {
      source = try resolveVfs(rawPath)
      dest = try resolveVfs(destRaw)
    } catch {
      call.reject(error)
      return
    }
    guard let driveFS = source.fs as? GoogleDriveFileSystem else {
      call.reject("Export is only supported for Google Workspace documents", code: "UNSUPPORTED_FORMAT")
      return
    }
    let opId = launchExportOperation(
      source: source, dest: dest, destRaw: destRaw, driveFS: driveFS, exportFormat: exportFormat)
    call.resolve(["operationId": opId])
  }

  private func launchExportOperation(
    source: (fs: VirtualFileSystem, fsId: String, path: String),
    dest: (fs: VirtualFileSystem, fsId: String, path: String),
    destRaw: String,
    driveFS: GoogleDriveFileSystem,
    exportFormat: DriveAPI.ExportFormat
  ) -> String {
    let title = L10n.fmt(.opExportingFmt, exportFormat.label)
    return startTrackedOperation(
      kind: "EXPORT",
      title: title,
      totalItems: 1,
      candidateFsIds: [source.fsId, dest.fsId],
      retry: { [weak self] in
        _ = self?.launchExportOperation(
          source: source, dest: dest, destRaw: destRaw, driveFS: driveFS,
          exportFormat: exportFormat)
      }
    ) { [weak self] opId in
      guard let self else { return }
      let tempURL = try await driveFS.export(source.path, format: exportFormat)
      defer { try? FileManager.default.removeItem(at: tempURL) }
      let baseName = VfsPath.splitExtension(VfsPath.name(source.path)).base
      let outName = "\(baseName).\(exportFormat.fileExtension)"
      let existing = Set(((try? await dest.fs.list(dest.path)) ?? []).map { $0.name.lowercased() })
      let unique = VfsPath.uniqueName(outName) { existing.contains($0.lowercased()) }
      let targetPath = VfsPath.join(dest.path, unique)
      let stream = try FileReadStream(url: tempURL)
      try await dest.fs.writeFile(targetPath, from: stream, expectedSize: nil, progress: nil)
      await MainActor.run {
        self.finishOperation(
          opId: opId,
          message: L10n.fmt(.toastCreatedFmt, unique),
          destinationToOpen: destRaw)
        self.notifyListeners("directoryInvalidated", data: ["dirPath": destRaw])
      }
    }
  }

  private func handleDeleteItems(_ call: CapacitorPluginCall) {
    guard let itemPaths = call.stringArray("items"), !itemPaths.isEmpty else {
      call.reject("Missing items", code: "INVALID_ARGUMENT")
      return
    }
    var items: [VfsItem] = []
    var fsIds: [String] = []
    do {
      for raw in itemPaths {
        let r = try resolveVfs(raw)
        items.append(VfsItem(fs: r.fs, path: r.path))
        fsIds.append(r.fsId)
      }
    } catch {
      call.reject(error)
      return
    }
    let opId = launchDeleteOperation(items: items, fsIds: fsIds)
    call.resolve(["operationId": opId])
  }

  private func launchDeleteOperation(items: [VfsItem], fsIds: [String]) -> String {
    return startTrackedOperation(
      kind: "DELETE",
      title: L10n.tr(.opDeleting),
      totalItems: items.count,
      candidateFsIds: fsIds,
      retry: { [weak self] in
        _ = self?.launchDeleteOperation(items: items, fsIds: fsIds)
      }
    ) { [weak self] opId in
      guard let self else { return }
      let res = await FileOperations.delete(items) { p in
        Task { @MainActor [weak self] in
          self?.updateOperationProgress(
            opId: opId, currentItem: p.currentItem, processedItems: p.processedItems,
            totalItems: p.totalItems, processedBytes: p.processedBytes, totalBytes: p.totalBytes)
        }
      }
      let summary = AppModel.summary(res, verb: L10n.tr(.opDeletedVerb))
      await MainActor.run {
        self.finishOperation(
          opId: opId, message: summary, error: res.failures.first, canRetry: !res.failures.isEmpty)
        self.notifyListeners("directoryInvalidated", data: [:])
        Task { await self.appModel.refreshUsage() }
      }
    }
  }

  private func handleCancelOperation(_ call: CapacitorPluginCall) {
    if let opId = call.string("operationId") {
      if var op = operations[opId] {
        op.cancelled = true
        op.task?.cancel()
        operations[opId] = op
        emitOperationProgress(force: true)
      } else if recentFailedRetryable.removeValue(forKey: opId) != nil {
        retryableOrder.removeAll { $0 == opId }
        emitOperationProgress(force: true)
      }
    }
    call.resolve()
  }

  private func handleRetryOperation(_ call: CapacitorPluginCall) {
    guard let opId = call.string("operationId") else {
      call.reject("Missing operationId", code: "INVALID_ARGUMENT")
      return
    }
    if let failed = recentFailedRetryable.removeValue(forKey: opId), let retry = failed.retryClosure
    {
      retryableOrder.removeAll { $0 == opId }
      emitOperationProgress(force: true)
      retry()
      call.resolve()
      return
    }
    if let retry = operations[opId]?.retryClosure {
      retry()
      call.resolve()
      return
    }
    call.reject("Operation is not retryable or expired", code: "NOT_FOUND")
  }

  private func retainFailedRetryable(_ op: TrackedOperation) {
    recentFailedRetryable[op.id] = op
    retryableOrder.removeAll { $0 == op.id }
    retryableOrder.append(op.id)
    while retryableOrder.count > Self.maxRetainedRetryableOps {
      let evicted = retryableOrder.removeFirst()
      recentFailedRetryable.removeValue(forKey: evicted)
    }
  }

  private func startTrackedOperation(
    kind: String,
    title: String,
    totalItems: Int,
    candidateFsIds: [String] = [],
    retry: (@MainActor () -> Void)? = nil,
    body: @escaping @Sendable (String) async throws -> Void
  ) -> String {
    let opId = "op_" + UUID().uuidString.lowercased()
    var tracked = TrackedOperation(
      id: opId,
      kind: kind,
      title: title,
      currentItem: "",
      processedItems: 0,
      totalItems: totalItems,
      processedBytes: 0,
      totalBytes: 0,
      bytesPerSecond: 0,
      finished: false,
      cancelled: false,
      errorSummary: nil,
      unsafeSkipped: 0,
      task: nil,
      retryClosure: retry)
    let task = Task.detached(priority: .userInitiated) { [weak self] in
      do {
        try await body(opId)
      } catch is CancellationError {
        await MainActor.run { [weak self] in
          self?.finishOperation(opId: opId, message: L10n.tr(.cancelled), cancelled: true)
        }
      } catch VfsError.cancelled {
        await MainActor.run { [weak self] in
          self?.finishOperation(opId: opId, message: L10n.tr(.cancelled), cancelled: true)
        }
      } catch {
        await MainActor.run { [weak self] in
          let sid = Self.serverId(for: error, candidateFsIds: candidateFsIds)
          let mapped = BridgeErrorMapper.map(error, serverId: sid)
          let pcsPair: (String, String)? =
            mapped.code == "ICLOUD_PCS_REQUIRED"
            ? (
              mapped.data?["serverId"] as? String ?? sid ?? "",
              mapped.data?["service"] as? String ?? "drive"
            ) : nil
          self?.finishOperation(
            opId: opId, message: mapped.message, error: mapped.message, canRetry: retry != nil,
            reauthGDriveServerId: (mapped.code == "AUTH_REQUIRED"
              && (mapped.data?["kind"] as? String) == "gdrive")
              ? (mapped.data?["serverId"] as? String ?? sid) : nil,
            reauthICloudServerId: (mapped.code == "AUTH_REQUIRED"
              && (mapped.data?["kind"] as? String) == "icloud")
              ? (mapped.data?["serverId"] as? String ?? sid) : nil,
            pcsICloudRequest: pcsPair)
        }
      }
    }
    tracked.task = task
    operations[opId] = tracked
    operationOrder.append(opId)
    emitOperationProgress(force: true)
    return opId
  }

  private func updateOperationProgress(
    opId: String,
    currentItem: String,
    processedItems: Int,
    totalItems: Int,
    processedBytes: Int64,
    totalBytes: Int64
  ) {
    guard var op = operations[opId] else { return }
    op.currentItem = currentItem
    op.processedItems = processedItems
    op.totalItems = totalItems
    op.processedBytes = processedBytes
    op.totalBytes = totalBytes
    operations[opId] = op
    emitOperationProgress(force: false)
  }

  private func finishOperation(
    opId: String,
    message: String,
    destinationToOpen: String? = nil,
    error: String? = nil,
    cancelled: Bool = false,
    canRetry: Bool = false,
    reauthGDriveServerId: String? = nil,
    reauthICloudServerId: String? = nil,
    pcsICloudRequest: (serverId: String, service: String)? = nil
  ) {
    guard var op = operations[opId] else { return }
    op.finished = true
    op.cancelled = cancelled
    op.errorSummary = error
    op.task = nil
    operations.removeValue(forKey: opId)
    operationOrder.removeAll { $0 == opId }

    // P1-20: Retain failed retryable ops in bounded LRU-20 so ActiveOperationsSheet shows Retry
    // and `retryOperation({ operationId })` works reliably after completion.
    if canRetry, op.retryClosure != nil {
      retainFailedRetryable(op)
    }
    emitOperationProgress(force: true)

    var done: [String: Any] = [
      "id": opId,
      "kind": op.kind,
      "message": message,
      "canRetry": canRetry,
    ]
    if let destinationToOpen {
      done["destinationToOpen"] = destinationToOpen
      done["openLabel"] = L10n.tr(.open)
    }
    if let error { done["error"] = error }
    if let g = reauthGDriveServerId { done["reauthGDriveServerId"] = g }
    if let i = reauthICloudServerId { done["reauthICloudServerId"] = i }
    if let pcs = pcsICloudRequest, !pcs.serverId.isEmpty {
      done["pcsICloudRequest"] = ["serverId": pcs.serverId, "service": pcs.service]
    }
    notifyListeners("operationCompleted", data: done)
  }

  private func currentVisibleOperationsDto() -> [[String: Any]] {
    let running = operationOrder.compactMap { operations[$0] }.filter { !$0.finished }.map {
      $0.toDto()
    }
    let failedRetryable = retryableOrder.compactMap { recentFailedRetryable[$0]?.toDto() }
    return running + failedRetryable
  }

  private func emitOperationProgress(force: Bool) {
    let now = Date()
    if !force && now.timeIntervalSince(lastOpEmitTime) < 0.1 { return }
    lastOpEmitTime = now
    notifyListeners("operationProgress", data: ["active": currentVisibleOperationsDto()])
  }

  // MARK: - Properties & Checksums

  private func handleComputeFolderStats(_ call: CapacitorPluginCall) {
    guard let raw = call.string("path"), let requestId = call.string("requestId") else {
      call.reject("Missing path or requestId", code: "INVALID_ARGUMENT")
      return
    }
    let resolved: (fs: VirtualFileSystem, fsId: String, path: String)
    do { resolved = try resolveVfs(raw) } catch {
      call.reject(error)
      return
    }
    activeRequests[requestId]?.cancel()
    let task = Task.detached(priority: .userInitiated) { [weak self] in
      var totalBytes: Int64 = 0
      var fileCount = 0
      var dirCount = 0
      var lastEmit = Date()
      do {
        var queue = [resolved.path]
        while !queue.isEmpty {
          try Task.checkCancellation()
          let cur = queue.removeFirst()
          let children = try await resolved.fs.list(cur)
          for child in children {
            if child.isDirectory {
              dirCount += 1
              queue.append(child.path)
            } else {
              fileCount += 1
              totalBytes += child.knownSize
            }
          }
          let now = Date()
          if now.timeIntervalSince(lastEmit) >= 0.1 {
            lastEmit = now
            self?.notifyListeners(
              "folderStatsProgress",
              data: [
                "requestId": requestId,
                "totalBytes": totalBytes,
                "fileCount": fileCount,
                "dirCount": dirCount,
                "done": false,
              ])
          }
        }
        await MainActor.run { [weak self] in
          self?.activeRequests.removeValue(forKey: requestId)
          self?.notifyListeners(
            "folderStatsProgress",
            data: [
              "requestId": requestId,
              "totalBytes": totalBytes,
              "fileCount": fileCount,
              "dirCount": dirCount,
              "done": true,
            ])
        }
      } catch {
        await MainActor.run { [weak self] in
          self?.activeRequests.removeValue(forKey: requestId)
          self?.notifyListeners(
            "folderStatsProgress",
            data: [
              "requestId": requestId,
              "totalBytes": totalBytes,
              "fileCount": fileCount,
              "dirCount": dirCount,
              "done": true,
              "error": error.localizedDescription,
            ])
        }
      }
    }
    activeRequests[requestId] = task
    call.resolve()
  }

  private func handleComputeChecksum(_ call: CapacitorPluginCall) {
    guard let raw = call.string("path"),
      let algo = call.string("algorithm")?.uppercased(),
      let requestId = call.string("requestId")
    else {
      call.reject("Missing path, algorithm, or requestId", code: "INVALID_ARGUMENT")
      return
    }
    let resolved: (fs: VirtualFileSystem, fsId: String, path: String)
    do { resolved = try resolveVfs(raw) } catch {
      call.reject(error)
      return
    }
    activeRequests[requestId]?.cancel()
    let task = Task.detached(priority: .userInitiated) { [weak self] in
      do {
        let node = try await resolved.fs.stat(resolved.path)
        let total = max(0, node.size)
        let stream = try await resolved.fs.openRead(resolved.path, offset: 0)
        var processed: Int64 = 0
        var lastEmit = Date()
        let hashHex: String
        if algo == "MD5" {
          var md5 = Insecure.MD5()
          while true {
            try Task.checkCancellation()
            let chunk = try await stream.read(maxLength: 256 * 1024)
            if chunk.isEmpty { break }
            md5.update(data: chunk)
            processed += Int64(chunk.count)
            let now = Date()
            if now.timeIntervalSince(lastEmit) >= 0.1 {
              lastEmit = now
              self?.notifyListeners(
                "checksumProgress",
                data: ["requestId": requestId, "processedBytes": processed, "totalBytes": total])
            }
          }
          await stream.close()
          hashHex = md5.finalize().map { String(format: "%02x", $0) }.joined()
        } else {
          var sha = SHA256()
          while true {
            try Task.checkCancellation()
            let chunk = try await stream.read(maxLength: 256 * 1024)
            if chunk.isEmpty { break }
            sha.update(data: chunk)
            processed += Int64(chunk.count)
            let now = Date()
            if now.timeIntervalSince(lastEmit) >= 0.1 {
              lastEmit = now
              self?.notifyListeners(
                "checksumProgress",
                data: ["requestId": requestId, "processedBytes": processed, "totalBytes": total])
            }
          }
          await stream.close()
          hashHex = sha.finalize().map { String(format: "%02x", $0) }.joined()
        }
        await MainActor.run { [weak self] in
          self?.activeRequests.removeValue(forKey: requestId)
          call.resolve(["hash": hashHex])
        }
      } catch {
        await MainActor.run { [weak self] in
          self?.activeRequests.removeValue(forKey: requestId)
          call.reject(error)
        }
      }
    }
    activeRequests[requestId] = task
  }

  // MARK: - Text Editor Codec

  private func handleReadTextFile(_ call: CapacitorPluginCall) {
    guard let raw = call.string("path") else {
      call.reject("Missing path", code: "INVALID_ARGUMENT")
      return
    }
    let resolved: (fs: VirtualFileSystem, fsId: String, path: String)
    do { resolved = try resolveVfs(raw) } catch {
      call.reject(error)
      return
    }
    let overrideCharset = call.string("overrideCharset")
    let maxInline = max(64 * 1024, call.int("maxInlineBytes") ?? Self.defaultMaxInlineTextBytes)
    let resolver = streamResolver

    runVfsTask(call, fsIds: [resolved.fsId]) {
      let node = try await resolved.fs.stat(resolved.path)
      guard !node.isDirectory else { throw VfsError.isADirectory(resolved.path) }
      let sizeBytes = node.size
      let hardViewerOnly = sizeBytes > Int64(Self.hardTextViewerCeilingBytes)
      let canWrite = !resolved.fs.isReadOnly(at: resolved.path) && !hardViewerOnly

      if sizeBytes > Int64(maxInline) {
        // Probe first 16 KiB for charset/BOM/EOL, stream full decoded UTF-8 over /_minifile_stream_/text/
        let stream = try await resolved.fs.openRead(resolved.path, offset: 0)
        let sample = try await stream.read(maxLength: 16 * 1024)
        await stream.close()
        let meta = TextCodec.decodeWithMetadata(sample, overrideCharset: overrideCharset)
        let canonical = MiniFileCanonicalPath.format(fsId: resolved.fsId, path: resolved.path)
        guard
          let token = resolver.mintToken(
            kind: .text, canonicalPath: canonical, mtimeMs: BridgeJson.epochMs(node.modified))
        else {
          throw CapacitorPluginError("Unable to mint text stream token", code: "INTERNAL_ERROR")
        }
        let encodedCharset =
          meta.charset.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "UTF-8"
        let url =
          "\(CapacitorServer.streamPrefix)text/\(token)?charset=\(encodedCharset)&maxBytes=\(Self.hardTextViewerCeilingBytes)"
        return [
          "streamUrl": url,
          "charset": meta.charset,
          "bom": meta.bom.rawValue,
          "eol": meta.eol.rawValue,
          "sizeBytes": sizeBytes,
          "canWrite": canWrite,
          "hardViewerOnly": hardViewerOnly,
          "truncated": hardViewerOnly,
        ]
      }

      let rawData = try await resolved.fs.readData(resolved.path, limit: maxInline + 1024)
      let decoded = TextCodec.decodeWithMetadata(rawData, overrideCharset: overrideCharset)
      return [
        "text": decoded.text,
        "charset": decoded.charset,
        "bom": decoded.bom.rawValue,
        "eol": decoded.eol.rawValue,
        "sizeBytes": Int64(rawData.count),
        "canWrite": canWrite,
        "hardViewerOnly": false,
        "truncated": false,
      ]
    }
  }

  private func handleSaveTextFile(_ call: CapacitorPluginCall) {
    guard let raw = call.string("path"), let text = call.string("text") else {
      call.reject("Missing path or text", code: "INVALID_ARGUMENT")
      return
    }
    let resolved: (fs: VirtualFileSystem, fsId: String, path: String)
    do { resolved = try resolveVfs(raw) } catch {
      call.reject(error)
      return
    }
    let charset = call.string("charset") ?? "UTF-8"
    let eol = EditorLineEnding(rawValue: (call.string("eol") ?? "LF").uppercased()) ?? .lf
    let bom = TextBomKind(rawValue: (call.string("bom") ?? "NONE").uppercased()) ?? .none

    runVfsTask(call, fsIds: [resolved.fsId]) { [weak self] in
      let data = try TextCodec.encode(text: text, charset: charset, eol: eol, bom: bom)
      try await resolved.fs.writeData(resolved.path, data)
      self?.notifyListeners(
        "directoryInvalidated",
        data: [
          "dirPath": MiniFileCanonicalPath.format(
            fsId: resolved.fsId, path: VfsPath.parent(resolved.path))
        ])
      return ["sizeBytes": data.count]
    }
  }

  private func handleSaveTextFileAs(_ call: CapacitorPluginCall) {
    guard let destRaw = call.string("destDir"),
      let fileName = call.string("fileName"),
      let text = call.string("text")
    else {
      call.reject("Missing destDir, fileName, or text", code: "INVALID_ARGUMENT")
      return
    }
    let dest: (fs: VirtualFileSystem, fsId: String, path: String)
    do { dest = try resolveVfs(destRaw) } catch {
      call.reject(error)
      return
    }
    let charset = call.string("charset") ?? "UTF-8"
    let eol = EditorLineEnding(rawValue: (call.string("eol") ?? "LF").uppercased()) ?? .lf
    let bom = TextBomKind(rawValue: (call.string("bom") ?? "NONE").uppercased()) ?? .none

    runVfsTask(call, fsIds: [dest.fsId]) { [weak self] in
      let trimmed = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
      guard VfsPath.isValidName(trimmed) else { throw VfsError.invalidName(fileName) }
      let target = VfsPath.join(dest.path, trimmed)
      let data = try TextCodec.encode(text: text, charset: charset, eol: eol, bom: bom)
      try await dest.fs.writeData(target, data)
      self?.notifyListeners("directoryInvalidated", data: ["dirPath": destRaw])
      return [
        "path": MiniFileCanonicalPath.format(fsId: dest.fsId, path: target),
        "sizeBytes": data.count,
      ]
    }
  }

  // MARK: - ZIP Archives

  private func handleListZipEntries(_ call: CapacitorPluginCall) {
    guard let raw = call.string("path") else {
      call.reject("Missing path", code: "INVALID_ARGUMENT")
      return
    }
    let resolved: (fs: VirtualFileSystem, fsId: String, path: String)
    do { resolved = try resolveVfs(raw) } catch {
      call.reject(error)
      return
    }
    runVfsTask(call, fsIds: [resolved.fsId]) {
      let fileURL = try await AppModel.materialize(VfsItem(fs: resolved.fs, path: resolved.path))
      let limits = ZipLimits.default
      if RarArchiver.isRarFile(url: fileURL) {
        let stagingDir = FileManager.default.temporaryDirectory.appendingPathComponent(
          "minifile-rar-list-\(UUID().uuidString)"
        )
        defer { try? FileManager.default.removeItem(at: stagingDir) }
        let node = try await resolved.fs.stat(resolved.path)
        let (openedURL, volumeMap) = try await RarArchiver.stageVolumes(
          archive: node, sourceFS: resolved.fs, stagingDir: stagingDir
        )
        let parentURL = resolved.fs.localURL(for: resolved.path)?.deletingLastPathComponent()
        let res = try RarArchiver.listEntries(
          url: openedURL,
          openedName: node.name,
          resolveVolumeURL: { name in
            if let mapped = volumeMap[name] { return mapped }
            if let p = parentURL {
              let c = p.appendingPathComponent(name)
              if FileManager.default.fileExists(atPath: c.path) { return c }
            }
            return nil
          },
          limits: limits
        )
        return [
          "entries": res.entries,
          "unsafeCount": res.unsafeCount,
          "exceedsBombThreshold": res.exceedsBombThreshold,
        ]
      }
      let reader = try ZipArchiveReader(url: fileURL)
      var unsafeCount = 0
      var totalUncompressed: UInt64 = 0
      var exceedsBomb = reader.entries.count > limits.maxEntries
      let entryDtos: [[String: Any]] = reader.entries.map { entry in
        let isSafe = !entry.isSymlink && VfsPath.safeRelativePath(entry.name) != nil
        if !isSafe { unsafeCount += 1 }
        if (try? limits.check(entry)) == nil { exceedsBomb = true }
        let (sum, ovf) = totalUncompressed.addingReportingOverflow(entry.uncompressedSize)
        if ovf || sum > limits.maxTotalBytes { exceedsBomb = true } else { totalUncompressed = sum }
        return [
          "name": entry.name,
          "isDirectory": entry.isDirectory,
          "size": Int64(min(entry.uncompressedSize, UInt64(Int64.max))),
          "compressedSize": Int64(min(entry.compressedSize, UInt64(Int64.max))),
          "lastModifiedMs": BridgeJson.epochMs(entry.modified),
          "isSafe": isSafe,
        ]
      }
      return [
        "entries": entryDtos,
        "unsafeCount": unsafeCount,
        "exceedsBombThreshold": exceedsBomb,
      ]
    }
  }

  private func handleCompressToZip(_ call: CapacitorPluginCall) {
    guard let itemPaths = call.stringArray("items"), !itemPaths.isEmpty,
      let destRaw = call.string("destDir"),
      let archiveName = call.string("archiveName")
    else {
      call.reject("Missing items, destDir, or archiveName", code: "INVALID_ARGUMENT")
      return
    }
    var items: [VfsItem] = []
    var fsIds: [String] = []
    let dest: (fs: VirtualFileSystem, fsId: String, path: String)
    do {
      for raw in itemPaths {
        let r = try resolveVfs(raw)
        items.append(VfsItem(fs: r.fs, path: r.path))
        fsIds.append(r.fsId)
      }
      dest = try resolveVfs(destRaw)
      fsIds.append(dest.fsId)
    } catch {
      call.reject(error)
      return
    }
    let opId = launchCompressOperation(
      items: items, fsIds: fsIds, dest: dest, destRaw: destRaw, archiveName: archiveName)
    call.resolve(["operationId": opId])
  }

  private func launchCompressOperation(
    items: [VfsItem],
    fsIds: [String],
    dest: (fs: VirtualFileSystem, fsId: String, path: String),
    destRaw: String,
    archiveName: String
  ) -> String {
    return startTrackedOperation(
      kind: "COMPRESS",
      title: L10n.tr(.opCompressing),
      totalItems: items.count,
      candidateFsIds: fsIds,
      retry: { [weak self] in
        _ = self?.launchCompressOperation(
          items: items, fsIds: fsIds, dest: dest, destRaw: destRaw, archiveName: archiveName)
      }
    ) { [weak self] opId in
      guard let self else { return }
      let rawName = archiveName.trimmingCharacters(in: .whitespacesAndNewlines)
      let desired = rawName.lowercased().hasSuffix(".zip") ? rawName : "\(rawName).zip"
      guard VfsPath.isValidName(desired) else { throw VfsError.invalidName(desired) }
      let existing = Set(((try? await dest.fs.list(dest.path)) ?? []).map { $0.name.lowercased() })
      let unique = VfsPath.uniqueName(desired) { existing.contains($0.lowercased()) }
      try await ZipArchiver.create(
        items: items.map { (fs: $0.fs, path: $0.path) },
        destFS: dest.fs,
        destPath: VfsPath.join(dest.path, unique)
      ) { name in
        Task { @MainActor [weak self] in
          self?.updateOperationProgress(
            opId: opId, currentItem: name, processedItems: 0, totalItems: items.count,
            processedBytes: 0, totalBytes: 0)
        }
      }
      await MainActor.run {
        self.finishOperation(
          opId: opId, message: L10n.fmt(.toastCreatedFmt, unique), destinationToOpen: destRaw)
        self.notifyListeners("directoryInvalidated", data: ["dirPath": destRaw])
      }
    }
  }

  private func handleExtractZip(_ call: CapacitorPluginCall) {
    guard let zipRaw = call.string("zipPath"), let destRaw = call.string("destDir") else {
      call.reject("Missing zipPath or destDir", code: "INVALID_ARGUMENT")
      return
    }
    let zip: (fs: VirtualFileSystem, fsId: String, path: String)
    let dest: (fs: VirtualFileSystem, fsId: String, path: String)
    do {
      zip = try resolveVfs(zipRaw)
      dest = try resolveVfs(destRaw)
    } catch {
      call.reject(error)
      return
    }
    let subfolderName = call.string("subfolderName")?.trimmingCharacters(in: .whitespacesAndNewlines)
    let selectedEntries = call.stringArray("selectedEntries").map(Set.init)
    let overwrite = call.bool("overwrite") ?? true
    let overrideBombGuard = call.bool("overrideBombGuard") ?? false

    let opId = launchExtractOperation(
      zip: zip, dest: dest, destRaw: destRaw, subfolderName: subfolderName,
      selectedEntries: selectedEntries, overwrite: overwrite, overrideBombGuard: overrideBombGuard)
    call.resolve(["operationId": opId])
  }

  private func launchExtractOperation(
    zip: (fs: VirtualFileSystem, fsId: String, path: String),
    dest: (fs: VirtualFileSystem, fsId: String, path: String),
    destRaw: String,
    subfolderName: String?,
    selectedEntries: Set<String>?,
    overwrite: Bool,
    overrideBombGuard: Bool
  ) -> String {
    let limits: ZipLimits =
      overrideBombGuard
      ? ZipLimits(
        maxEntryBytes: UInt64.max, maxTotalBytes: UInt64.max,
        maxEntries: Int.max, maxRatio: UInt64.max)
      : .default

    return startTrackedOperation(
      kind: "EXTRACT",
      title: L10n.tr(.opExtracting),
      totalItems: 1,
      candidateFsIds: [zip.fsId, dest.fsId],
      retry: { [weak self] in
        _ = self?.launchExtractOperation(
          zip: zip, dest: dest, destRaw: destRaw, subfolderName: subfolderName,
          selectedEntries: selectedEntries, overwrite: overwrite,
          overrideBombGuard: overrideBombGuard)
      }
    ) { [weak self] opId in
      guard let self else { return }
      let node = try await zip.fs.stat(zip.path)
      let targetDir: String
      if let folder = subfolderName, !folder.isEmpty {
        guard VfsPath.isValidName(folder) else { throw VfsError.invalidName(folder) }
        let existing = Set(((try? await dest.fs.list(dest.path)) ?? []).map { $0.name.lowercased() })
        let unique = VfsPath.uniqueName(folder, isDirectory: true) {
          existing.contains($0.lowercased())
        }
        let full = VfsPath.join(dest.path, unique)
        try await dest.fs.createDirectory(full)
        targetDir = full
      } else {
        targetDir = dest.path
      }
      let materialized = try await AppModel.materialize(VfsItem(fs: zip.fs, path: zip.path))
      let count: Int
      if RarArchiver.isRarFile(url: materialized) {
        count = try await RarArchiver.extract(
          from: node, sourceFS: zip.fs, to: targetDir, destinationFS: dest.fs,
          onlyEntries: selectedEntries, overwrite: overwrite, limits: limits
        ) { p in
          Task { @MainActor [weak self] in
            self?.updateOperationProgress(
              opId: opId, currentItem: p.currentItem, processedItems: p.processedItems,
              totalItems: p.totalItems, processedBytes: p.processedBytes, totalBytes: p.totalBytes)
          }
        }
      } else {
        count = try await ZipArchiver.extract(
          from: node, sourceFS: zip.fs, to: targetDir, destinationFS: dest.fs,
          onlyEntries: selectedEntries, overwrite: overwrite, limits: limits
        ) { p in
          Task { @MainActor [weak self] in
            self?.updateOperationProgress(
              opId: opId, currentItem: p.currentItem, processedItems: p.processedItems,
              totalItems: p.totalItems, processedBytes: p.processedBytes, totalBytes: p.totalBytes)
          }
        }
      }
      let openPath = MiniFileCanonicalPath.format(fsId: dest.fsId, path: targetDir)
      await MainActor.run {
        self.finishOperation(
          opId: opId,
          message: L10n.fmt(.toastExtractedFmt, count),
          destinationToOpen: openPath)
        self.notifyListeners("directoryInvalidated", data: ["dirPath": destRaw])
      }
    }
  }

  // MARK: - PDFKit Render Sessions & Native Viewer

  private func handlePdfOpen(_ call: CapacitorPluginCall) {
    guard let raw = call.string("path") else {
      call.reject("Missing path", code: "INVALID_ARGUMENT")
      return
    }
    let resolved: (fs: VirtualFileSystem, fsId: String, path: String)
    do { resolved = try resolveVfs(raw) } catch {
      call.reject(error)
      return
    }
    let resolver = streamResolver
    let lastPageMap =
      (UserDefaults.standard.dictionary(forKey: Self.pdfLastPageDefaultsKey) as? [String: Int])
      ?? [:]
    let savedLastPage = lastPageMap[raw]

    runVfsTask(call, fsIds: [resolved.fsId]) {
      let url = try await AppModel.materialize(VfsItem(fs: resolved.fs, path: resolved.path))
      guard let doc = PDFDocument(url: url) else {
        throw CapacitorPluginError("Unable to open PDF", code: "UNSUPPORTED_FORMAT")
      }
      if doc.isLocked {
        throw CapacitorPluginError("PDF is password-protected", code: "PDF_PROTECTED")
      }
      let session = resolver.registerPdfSession(document: doc, canonicalPath: raw)
      let pages: [[String: Any]] = session.pageMetrics().map { m in
        ["index": m.index, "widthPt": m.widthPt, "heightPt": m.heightPt]
      }
      var res: [String: Any] = [
        "sessionId": session.sessionId,
        "pageCount": session.pageCount,
        "pages": pages,
      ]
      if let savedLastPage { res["lastReadPage"] = savedLastPage }
      return res
    }
  }

  private func handlePdfSaveLastPage(_ call: CapacitorPluginCall) {
    guard let raw = call.string("path"), let page = call.int("page") else {
      call.reject("Missing path or page", code: "INVALID_ARGUMENT")
      return
    }
    var map =
      (UserDefaults.standard.dictionary(forKey: Self.pdfLastPageDefaultsKey) as? [String: Int])
      ?? [:]
    map[raw] = max(0, page)
    if map.count > 128 {
      let keysToDrop = Array(map.keys.sorted().prefix(map.count - 128))
      for k in keysToDrop { map.removeValue(forKey: k) }
    }
    UserDefaults.standard.set(map, forKey: Self.pdfLastPageDefaultsKey)
    call.resolve()
  }

  private func handlePdfSearch(_ call: CapacitorPluginCall) {
    guard let sessionId = call.string("sessionId"), let query = call.string("query") else {
      call.reject("Missing sessionId or query", code: "INVALID_ARGUMENT")
      return
    }
    guard let session = streamResolver.pdfSession(sessionId) else {
      call.reject("PDF session not found", code: "NOT_FOUND")
      return
    }
    call.runAsync {
      ["matches": session.search(query: query)]
    }
  }

  private func handlePdfClose(_ call: CapacitorPluginCall) {
    if let sessionId = call.string("sessionId") {
      streamResolver.closePdfSession(sessionId)
    }
    call.resolve()
  }

  private func handlePresentNativePdfViewer(_ call: CapacitorPluginCall) {
    handleOpenExternally(call)
  }

  // MARK: - Streaming URLs, Native Video Player Fallback (R2-1), Open & Share

  private func handleCreateStreamUrl(_ call: CapacitorPluginCall) {
    guard let raw = call.string("path"),
      let kindRaw = call.string("kind"),
      let kind = StreamTokenKind(rawValue: kindRaw)
    else {
      call.reject("Missing or invalid path/kind", code: "INVALID_ARGUMENT")
      return
    }
    if MiniFileFileAccessGuard.isDisallowedRawFilePath(raw, appModel: appModel) {
      call.reject("Access denied for private path", code: "PERMISSION_DENIED")
      return
    }
    let resolver = streamResolver
    let localRoot = appModel.localFS.rootURL
    guard let parsed = MiniFileCanonicalPath.parse(raw, localRootURL: localRoot) else {
      call.reject("Invalid path", code: "INVALID_ARGUMENT")
      return
    }

    switch parsed {
    case .photoAsset(let assetId):
      let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil)
      guard let asset = fetched.firstObject else {
        call.reject("Photo asset not found", code: "NOT_FOUND")
        return
      }
      let mtimeMs = BridgeJson.epochMs(asset.modificationDate ?? asset.creationDate)
      let mime = asset.mediaType == .video ? "video/quicktime" : "image/heic"
      guard let token = resolver.mintToken(kind: kind, canonicalPath: raw, mtimeMs: mtimeMs) else {
        call.reject("Token generation failed", code: "INTERNAL_ERROR")
        return
      }
      call.resolve([
        "token": token,
        "url": "\(CapacitorServer.streamPrefix)\(kind.rawValue)/\(token)",
        "mimeType": mime,
        "sizeBytes": 0,
      ])

    case .vfs(let fsId, let vPath):
      guard let fs = appModel.fileSystem(fsId) else {
        call.reject("Backend unavailable", code: "UNAVAILABLE")
        return
      }
      guard MiniFileFileAccessGuard.validateResolvedVfs(fs, path: vPath, appModel: appModel) else {
        call.reject("Access denied for path outside allowed roots", code: "PERMISSION_DENIED")
        return
      }
      runVfsTask(call, fsIds: [fsId]) {
        let node = try await fs.stat(vPath)
        guard !node.isDirectory else { throw VfsError.isADirectory(vPath) }
        let canonical = MiniFileCanonicalPath.format(fsId: fsId, path: node.path)
        let mtimeMs = BridgeJson.epochMs(node.modified)
        guard let token = resolver.mintToken(kind: kind, canonicalPath: canonical, mtimeMs: mtimeMs)
        else {
          throw CapacitorPluginError("Token generation failed", code: "INTERNAL_ERROR")
        }
        let mime = node.mimeType ?? CapacitorMIME.type(forPath: node.name)
        return [
          "token": token,
          "url": "\(CapacitorServer.streamPrefix)\(kind.rawValue)/\(token)",
          "mimeType": mime,
          "sizeBytes": max(0, node.size),
        ]
      }
    }
  }

  /// R2-1: Native `AVPlayerViewController` video player modal.
  private func handlePresentNativeVideoPlayer(_ call: CapacitorPluginCall) {
    guard let raw = call.string("path"), let presenter = bridge?.presentingViewController() else {
      call.reject("Missing path or presenter", code: "INVALID_ARGUMENT")
      return
    }
    if let stagedURL = resolveOutboxFileURL(raw) {
      Task { @MainActor in
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true, options: [])
        let player = AVPlayer(playerItem: AVPlayerItem(url: stagedURL))
        let playerVC = AVPlayerViewController()
        playerVC.player = player
        presenter.present(playerVC, animated: true) {
          player.play()
          call.resolve()
        }
      }
      return
    }
    if MiniFileFileAccessGuard.isDisallowedRawFilePath(raw, appModel: appModel) {
      call.reject("Access denied for private path", code: "PERMISSION_DENIED")
      return
    }
    guard let parsed = MiniFileCanonicalPath.parse(raw, localRootURL: appModel.localFS.rootURL)
    else {
      call.reject("Invalid path", code: "INVALID_ARGUMENT")
      return
    }
    Task { @MainActor in
      do {
        let playerItem: AVPlayerItem
        switch parsed {
        case .photoAsset(let localId):
          guard let asset = PhotoLibrarySource.shared.asset(forLocalIdentifier: localId) else {
            throw MediaSourceError.assetNotFound
          }
          playerItem = try await PhotoLibrarySource.shared.loadPlayerItem(for: asset)
        case .vfs(let fsId, let vPath):
          guard let fs = appModel.fileSystem(fsId) else {
            throw CapacitorPluginError("Storage unavailable", code: "UNAVAILABLE")
          }
          guard MiniFileFileAccessGuard.validateResolvedVfs(fs, path: vPath, appModel: appModel)
          else {
            throw CapacitorPluginError(
              "Access denied for path outside allowed roots", code: "PERMISSION_DENIED")
          }
          if let icloud = fs as? ICloudThumbnailProviding,
            let req = try? await icloud.streamingMediaRequest(for: vPath),
            let url = req.url
          {
            let headers = req.allHTTPHeaderFields ?? [:]
            let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
            playerItem = AVPlayerItem(asset: asset)
          } else {
            let localURL = try await AppModel.materialize(VfsItem(fs: fs, path: vPath))
            playerItem = AVPlayerItem(url: localURL)
          }
        }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true, options: [])
        let player = AVPlayer(playerItem: playerItem)
        let playerVC = AVPlayerViewController()
        playerVC.player = player
        presenter.present(playerVC, animated: true) {
          player.play()
          call.resolve()
        }
      } catch {
        call.reject(error)
      }
    }
  }

  private func handleOpenExternally(_ call: CapacitorPluginCall) {
    guard let raw = call.string("path"), let presenter = bridge?.presentingViewController() else {
      call.reject("Missing path or presenter", code: "INVALID_ARGUMENT")
      return
    }
    let resolved: (fs: VirtualFileSystem, fsId: String, path: String)
    do { resolved = try resolveVfs(raw) } catch {
      call.reject(error)
      return
    }
    Task { @MainActor in
      do {
        let localURL = try await AppModel.materialize(VfsItem(fs: resolved.fs, path: resolved.path))
        let ql = QuickLookModalPresenter(urls: [localURL])
        ql.present(from: presenter)
        call.resolve()
      } catch {
        call.reject(error)
      }
    }
  }

  private func handleShareItems(_ call: CapacitorPluginCall) {
    guard let rawPaths = call.stringArray("paths"), !rawPaths.isEmpty,
      let presenter = bridge?.presentingViewController()
    else {
      call.reject("Missing paths or presenter", code: "INVALID_ARGUMENT")
      return
    }
    Task { @MainActor in
      do {
        var urls: [URL] = []
        var photoAssets: [PHAsset] = []
        for raw in rawPaths {
          // Support staged outbox files strictly inside Caches/MiniFilePhotosOutbox/ (P0-1).
          if let stagedURL = resolveOutboxFileURL(raw) {
            urls.append(stagedURL)
            continue
          }
          if MiniFileFileAccessGuard.isDisallowedRawFilePath(raw, appModel: appModel) {
            throw CapacitorPluginError("Access denied for private path", code: "PERMISSION_DENIED")
          }
          guard
            let parsed = MiniFileCanonicalPath.parse(raw, localRootURL: appModel.localFS.rootURL)
          else { continue }
          switch parsed {
          case .photoAsset(let id):
            if let asset = PhotoLibrarySource.shared.asset(forLocalIdentifier: id) {
              photoAssets.append(asset)
            }
          case .vfs(let fsId, let vPath):
            if let fs = appModel.fileSystem(fsId) {
              guard MiniFileFileAccessGuard.validateResolvedVfs(fs, path: vPath, appModel: appModel)
              else {
                throw CapacitorPluginError(
                  "Access denied for path outside allowed roots", code: "PERMISSION_DENIED")
              }
              let u = try await AppModel.materialize(VfsItem(fs: fs, path: vPath))
              urls.append(u)
            }
          }
        }
        var exportSession: PhotoAssetExporter.ExportSession?
        if !photoAssets.isEmpty {
          let opts = PhotoAssetExporter.Options(
            format: appModel.settings.galleryExportFormat,
            removeLocation: appModel.settings.galleryRemoveLocation,
            includeLivePhotoVideo: appModel.settings.galleryIncludeLivePhotoVideo)
          let session = try await PhotoAssetExporter.export(assets: photoAssets, options: opts)
          exportSession = session
          urls.append(contentsOf: session.urls)
        }
        guard !urls.isEmpty else {
          call.reject("No shareable items", code: "NOT_FOUND")
          return
        }
        let activity = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        activity.completionWithItemsHandler = { _, _, _, _ in
          exportSession?.cleanup()
        }
        if let pop = activity.popoverPresentationController {
          pop.sourceView = presenter.view
          pop.sourceRect = CGRect(
            x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
        }
        presenter.present(activity, animated: true) {
          call.resolve()
        }
      } catch {
        call.reject(error)
      }
    }
  }

  // MARK: - Favorites

  private func handleAddFavorite(_ call: CapacitorPluginCall) {
    guard let name = call.string("name"), let rawPath = call.string("path") else {
      call.reject("Missing name or path", code: "INVALID_ARGUMENT")
      return
    }
    guard
      let parsed = MiniFileCanonicalPath.parse(rawPath, localRootURL: appModel.localFS.rootURL),
      case .vfs(let fsId, let vPath) = parsed
    else {
      call.reject("Invalid path", code: "INVALID_ARGUMENT")
      return
    }
    let isDir = call.bool("isDirectory") ?? true
    appModel.addFavorite(name: name, fsId: fsId, path: vPath, isDirectory: isDir)
    if let added = appModel.favorites.first(where: {
      $0.fsId == fsId && $0.path == VfsPath.normalize(vPath)
    }) {
      call.resolve(["favorite": BridgeJson.favoriteDto(added)])
    } else {
      call.reject("Failed to add favorite", code: "INTERNAL_ERROR")
    }
  }

  private func handleRemoveFavorite(_ call: CapacitorPluginCall) {
    guard let id = call.string("id") else {
      call.reject("Missing id", code: "INVALID_ARGUMENT")
      return
    }
    appModel.removeFavorite(id: id)
    call.resolve()
  }

  private func handleRenameFavorite(_ call: CapacitorPluginCall) {
    guard let id = call.string("id"), let name = call.string("name") else {
      call.reject("Missing id or name", code: "INVALID_ARGUMENT")
      return
    }
    appModel.renameFavorite(id: id, newName: name)
    call.resolve()
  }

  private func handleReorderFavorites(_ call: CapacitorPluginCall) {
    guard let ids = call.stringArray("ids") else {
      call.reject("Missing ids", code: "INVALID_ARGUMENT")
      return
    }
    appModel.reorderFavorites(ids: ids)
    call.resolve()
  }

  private func handleTouchFavorite(_ call: CapacitorPluginCall) {
    guard let id = call.string("id") else {
      call.reject("Missing id", code: "INVALID_ARGUMENT")
      return
    }
    appModel.touchFavorite(id: id)
    call.resolve()
  }

  private func handleExportFavoritesJson(_ call: CapacitorPluginCall) {
    let dtos = appModel.favorites.map(BridgeJson.favoriteDto)
    guard
      let data = try? JSONSerialization.data(
        withJSONObject: dtos, options: [.prettyPrinted, .sortedKeys]),
      let json = String(data: data, encoding: .utf8)
    else {
      call.reject("Failed to export favorites", code: "INTERNAL_ERROR")
      return
    }
    call.resolve(["json": json])
  }

  private func handleImportFavoritesJson(_ call: CapacitorPluginCall) {
    guard let json = call.string("json"), let data = json.data(using: .utf8) else {
      call.reject("Invalid JSON", code: "INVALID_ARGUMENT")
      return
    }
    let merge = call.bool("merge") ?? true
    guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
      call.reject("Invalid favorites JSON array", code: "INVALID_ARGUMENT")
      return
    }
    var imported: [FavoriteItem] = []
    for (idx, item) in arr.enumerated() {
      guard let rawPath = item["path"] as? String,
        let parsed = MiniFileCanonicalPath.parse(rawPath, localRootURL: appModel.localFS.rootURL),
        case .vfs(let fsId, let vPath) = parsed
      else { continue }
      let name = (item["name"] as? String) ?? VfsPath.name(vPath)
      let isDir = (item["isDirectory"] as? Bool) ?? true
      let color = (item["color"] as? NSNumber)?.intValue
      let id = (item["id"] as? String) ?? UUID().uuidString.lowercased()
      imported.append(
        FavoriteItem(
          id: id, name: name, fsId: fsId, path: vPath, isDirectory: isDir, order: idx, color: color))
    }
    appModel.replaceFavorites(imported, merge: merge)
    call.resolve(["favorites": appModel.favorites.map(BridgeJson.favoriteDto)])
  }

  // MARK: - Remote Servers (FTP, Google Drive, iCloud)

  private func handleListServers(_ call: CapacitorPluginCall) {
    var servers: [[String: Any]] = []
    servers.append(contentsOf: appModel.icloudAccounts.map(BridgeJson.icloudServerBookmarkDto))
    servers.append(contentsOf: appModel.ftpServers.map(BridgeJson.ftpServerBookmarkDto))
    servers.append(contentsOf: appModel.driveAccounts.map(BridgeJson.gdriveServerBookmarkDto))
    call.resolve([
      "servers": servers,
      "hasGoogleAccountAuth": false,
      "defaultGDriveClientId": OAuthPKCE.defaultClientId,
      "hasDefaultGDriveClientSecret": false,
    ])
  }

  private func handleTestFtpConnection(_ call: CapacitorPluginCall) {
    guard let host = call.string("host"), !host.trimmingCharacters(in: .whitespaces).isEmpty else {
      call.reject("Missing host", code: "INVALID_ARGUMENT")
      return
    }
    let port = UInt16(max(1, min(65535, call.int("port") ?? 21)))
    let anonymous = call.bool("anonymous") ?? false
    let username = call.string("username") ?? ""
    var password = call.string("password") ?? ""
    let initialPath = call.string("initialPath") ?? ""
    let useUTF8 = call.bool("useUTF8") ?? true
    if password.isEmpty, let existingId = call.string("existingId"),
      let existing = appModel.ftpServers.first(where: { $0.id == existingId })
    {
      password = existing.password
    }
    let cfg = FtpServerConfig(
      host: host, port: port, username: username, password: password, anonymous: anonymous,
      initialPath: initialPath, useUTF8: useUTF8)
    call.runTask {
      let fs = FtpClientFileSystem(config: cfg, maxConnections: 1)
      defer { Task { await fs.disconnect() } }
      do {
        let banner = try await fs.testConnection()
        return ["ok": true, "welcomeBanner": banner]
      } catch {
        return ["ok": false, "error": error.localizedDescription]
      }
    }
  }

  private func handleSaveFtpServer(_ call: CapacitorPluginCall) {
    guard let host = call.string("host"), !host.trimmingCharacters(in: .whitespaces).isEmpty else {
      call.reject("Missing host", code: "INVALID_ARGUMENT")
      return
    }
    let id = call.string("id") ?? UUID().uuidString.lowercased()
    let name = call.string("name") ?? ""
    let port = UInt16(max(1, min(65535, call.int("port") ?? 21)))
    let anonymous = call.bool("anonymous") ?? false
    let username = call.string("username") ?? ""
    var password = call.string("password") ?? ""
    let initialPath = call.string("initialPath") ?? ""
    let useUTF8 = call.bool("useUTF8") ?? true

    // When editing an existing server with blank password field, preserve stored Keychain password.
    if password.isEmpty, let existing = appModel.ftpServers.first(where: { $0.id == id }) {
      password = existing.password
    }
    let cfg = FtpServerConfig(
      id: id, name: name, host: host, port: port, username: username, password: password,
      anonymous: anonymous, initialPath: initialPath, useUTF8: useUTF8
    ).normalized()
    appModel.saveFtpServer(cfg)
    call.resolve(["server": BridgeJson.ftpServerBookmarkDto(cfg)])
  }

  private func handleRemoveServer(_ call: CapacitorPluginCall) {
    guard let kind = call.string("kind")?.lowercased(), let id = call.string("id") else {
      call.reject("Missing kind or id", code: "INVALID_ARGUMENT")
      return
    }
    switch kind {
    case "ftp":
      if let s = appModel.ftpServers.first(where: { $0.id == id }) { appModel.removeFtpServer(s) }
    case "gdrive":
      if let a = appModel.driveAccounts.first(where: { $0.id == id }) {
        appModel.removeDriveAccount(a)
      }
    case "icloud":
      if let a = appModel.icloudAccounts.first(where: { $0.id == id }) {
        appModel.removeICloudAccount(a)
      }
    default:
      call.reject("Unknown server kind: \(kind)", code: "INVALID_ARGUMENT")
      return
    }
    call.resolve()
  }

  private func handleUpdateGDriveMetadata(_ call: CapacitorPluginCall) {
    guard let id = call.string("id"),
      var existing = appModel.driveAccounts.first(where: { $0.id == id })
    else {
      call.reject("Google Drive account not found", code: "NOT_FOUND")
      return
    }
    if let name = call.string("name"), !name.trimmingCharacters(in: .whitespaces).isEmpty {
      existing.name = name.trimmingCharacters(in: .whitespaces)
    }
    appModel.storeDriveAccount(existing, invalidate: false)
    call.resolve()
  }

  private func updateGDriveState(_ state: [String: Any]) {
    gdriveState = state
    notifyListeners("gdriveSignInState", data: ["state": state])
  }

  private func handleGDriveStartBrowserSignIn(_ call: CapacitorPluginCall) {
    let clientId = OAuthPKCE.effectiveClientId(call.string("clientId") ?? "")
    let clientSecret = (call.string("clientSecret") ?? "").trimmingCharacters(in: .whitespaces)
    let displayName = (call.string("displayName") ?? "Google Drive").trimmingCharacters(
      in: .whitespaces)
    let existingId = call.string("existingId")

    let pkce = OAuthPKCE()
    let redirectURI = OAuthPKCE.redirectURI(clientId: clientId)
    let callbackScheme = OAuthPKCE.callbackScheme(clientId: clientId)
    let authURL = pkce.authorizationURL(clientId: clientId, redirectURI: redirectURI)
    updateGDriveState(["phase": "WAITING_FOR_BROWSER", "authUrl": authURL.absoluteString])

    webAuthPresenter.start(url: authURL, scheme: callbackScheme) { [weak self] result in
      Task { @MainActor [weak self] in
        guard let self else { return }
        switch result {
        case .failure(let err):
          let mapped = BridgeErrorMapper.map(err)
          self.updateGDriveState([
            "phase": "ERROR", "code": mapped.code, "message": mapped.message,
          ])
          call.reject(mapped.message, code: mapped.code, data: mapped.data)

        case .success(let callbackURL):
          self.updateGDriveState(["phase": "VERIFYING"])
          do {
            let code = try pkce.code(fromRedirect: callbackURL)
            let tokenReq = pkce.tokenExchangeRequest(
              code: code, clientId: clientId, clientSecret: clientSecret, redirectURI: redirectURI)
            let transport = URLSessionDriveTransport()
            let (data, resp) = try await transport.send(tokenReq)
            guard (200..<300).contains(resp.statusCode) else {
              throw DriveError.from(status: resp.statusCode, body: data)
            }
            let tok = try OAuthPKCE.parseTokenResponse(data)
            var account = DriveAccountConfig(
              id: existingId ?? UUID().uuidString.lowercased(),
              name: displayName.isEmpty ? "Google Drive" : displayName,
              authMode: .oauthPKCE,
              clientId: clientId,
              clientSecret: clientSecret,
              accessToken: tok.access,
              refreshToken: tok.refresh ?? "",
              expiry: tok.expiry)
            let probeClient = DriveClient(
              tokens: AccountTokenProvider(config: account, transport: transport),
              transport: transport)
            if let email = try? await probeClient.about().email, !email.isEmpty {
              account.email = email
              if account.name == "Google Drive" { account.name = email }
            }
            self.appModel.storeDriveAccount(account, invalidate: true)
            let dto = BridgeJson.gdriveServerBookmarkDto(account)
            self.updateGDriveState([
              "phase": "SUCCESS", "server": dto, "isReauth": existingId != nil,
            ])
            call.resolve(["server": dto])
          } catch {
            let mapped = BridgeErrorMapper.map(error)
            self.updateGDriveState([
              "phase": "ERROR", "code": mapped.code, "message": mapped.message,
            ])
            call.reject(mapped.message, code: mapped.code, data: mapped.data)
          }
        }
      }
    }
  }

  private func handleGDriveSubmitPastedToken(_ call: CapacitorPluginCall) {
    guard let rawText = call.string("rawText"), let creds = DriveTokenParser.parse(rawText) else {
      call.reject("Could not parse pasted Google Drive token", code: "INVALID_ARGUMENT")
      return
    }
    let clientId =
      (call.string("clientId") ?? "").trimmingCharacters(in: .whitespaces).isEmpty
      ? creds.clientId : (call.string("clientId") ?? "")
    let clientSecret =
      (call.string("clientSecret") ?? "").trimmingCharacters(in: .whitespaces).isEmpty
      ? creds.clientSecret : (call.string("clientSecret") ?? "")
    let displayName = (call.string("displayName") ?? "Google Drive").trimmingCharacters(
      in: .whitespaces)
    let existingId = call.string("existingId")

    updateGDriveState(["phase": "VERIFYING"])
    Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        var account = DriveAccountConfig(
          id: existingId ?? UUID().uuidString.lowercased(),
          name: displayName.isEmpty ? "Google Drive" : displayName,
          authMode: .pastedToken,
          clientId: clientId,
          clientSecret: clientSecret,
          accessToken: creds.accessToken,
          refreshToken: creds.refreshToken,
          expiry: creds.expiry)
        let client = DriveClient(tokens: AccountTokenProvider(config: account))
        let about = try await client.about()
        if let email = about.email, !email.isEmpty {
          account.email = email
          if account.name == "Google Drive" { account.name = email }
        }
        self.appModel.storeDriveAccount(account, invalidate: true)
        let dto = BridgeJson.gdriveServerBookmarkDto(account)
        self.updateGDriveState([
          "phase": "SUCCESS", "server": dto, "isReauth": existingId != nil,
        ])
        call.resolve(["server": dto])
      } catch {
        let mapped = BridgeErrorMapper.map(error)
        self.updateGDriveState([
          "phase": "ERROR", "code": mapped.code, "message": mapped.message,
        ])
        call.reject(mapped.message, code: mapped.code, data: mapped.data)
      }
    }
  }

  // MARK: - iCloud Sign-In Flow

  private func handleUpdateICloudMetadata(_ call: CapacitorPluginCall) {
    guard let id = call.string("id"),
      var existing = appModel.icloudAccounts.first(where: { $0.id == id })
    else {
      call.reject("iCloud account not found", code: "NOT_FOUND")
      return
    }
    if let name = call.string("name"), !name.trimmingCharacters(in: .whitespaces).isEmpty {
      existing.name = name.trimmingCharacters(in: .whitespaces)
    }
    appModel.storeICloudAccount(existing, invalidate: false)
    call.resolve()
  }

  private func updateICloudState(_ state: [String: Any]) {
    icloudState = state
    notifyListeners("icloudSignInState", data: ["state": state])
  }

  private func icloudStateFromStep(
    _ step: ICloudSignInStepResult, isReauth: Bool
  ) -> [String: Any] {
    switch step {
    case .signedIn(let account):
      appModel.storeICloudAccount(account, invalidate: true)
      activeICloudSession = nil
      activeICloudChallenge = nil
      return [
        "phase": "SUCCESS",
        "server": BridgeJson.icloudServerBookmarkDto(account),
        "isReauth": isReauth,
      ]

    case .needsPcsApproval(let account, let services):
      appModel.storeICloudAccount(account, invalidate: true)
      let firstSvc = services.first ?? .drive
      return [
        "phase": "NEED_PCS_APPROVAL",
        "serverId": account.id,
        "service": firstSvc.rawValue,
        "message": L10n.tr(.icloudAdpDesc),
      ]

    case .needs2FA(let challenge):
      activeICloudChallenge = challenge
      let phones = challenge.phones.map(BridgeJson.trustedPhoneDto)
      switch challenge.mode {
      case .push:
        return [
          "phase": "NEED_2FA",
          "mode": "PUSH",
          "chinaSwitched": challenge.regionSwitchedToChina,
          "trustedPhones": phones,
        ]
      case .smsCode(let phone):
        return [
          "phase": "NEED_2FA",
          "mode": "SMS",
          "smsTarget": phone.displayNumber,
          "chinaSwitched": challenge.regionSwitchedToChina,
          "trustedPhones": phones,
        ]
      case .smsPickPhone:
        return [
          "phase": "SELECT_SMS_PHONE",
          "trustedPhones": phones,
        ]
      }
    }
  }

  private func handleICloudStartSignIn(_ call: CapacitorPluginCall) {
    guard let appleId = call.string("appleId"), let password = call.string("password") else {
      call.reject("Missing appleId or password", code: "INVALID_ARGUMENT")
      return
    }
    let displayName = (call.string("displayName") ?? "iCloud").trimmingCharacters(in: .whitespaces)
    let regionRaw = (call.string("region") ?? "AUTO").lowercased()
    let region = ICloudRegion(rawValue: regionRaw) ?? .auto
    let existingId = call.string("existingId")

    icloudSignInTask?.cancel()
    activeICloudSession?.cancelSignIn()
    activeICloudExistingId = existingId
    activeICloudDisplayName = displayName.isEmpty ? "iCloud" : displayName

    let account =
      existingId.flatMap { id in appModel.icloudAccounts.first(where: { $0.id == id }) }
      ?? ICloudAccountConfig(
        id: existingId ?? UUID().uuidString.lowercased(),
        name: activeICloudDisplayName,
        appleId: appleId,
        region: region)
    let session = ICloudSessionClient(
      account: account,
      secretStore: appModel.icloudSecretStore
    ) { [weak appModel] updated in
      Task { @MainActor in appModel?.updateExistingICloudAccount(updated) }
    }
    activeICloudSession = session
    updateICloudState(["phase": "SIGNING_IN"])

    icloudSignInTask = Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        let step = try await session.startSignIn(
          appleId: appleId, password: password, region: region,
          accountLabel: self.activeICloudDisplayName)
        let next = self.icloudStateFromStep(step, isReauth: existingId != nil)
        self.updateICloudState(next)
        call.resolve(["state": next])
      } catch {
        let mapped = BridgeErrorMapper.map(error, serverId: account.id)
        let errState: [String: Any] = [
          "phase": "ERROR", "code": mapped.code, "message": mapped.message,
        ]
        self.updateICloudState(errState)
        call.resolve(["state": errState])
      }
    }
  }

  private func handleICloudSubmit2FA(_ call: CapacitorPluginCall) {
    guard let code = call.string("code"), let session = activeICloudSession,
      let challenge = activeICloudChallenge
    else {
      call.reject("No active iCloud 2FA challenge", code: "INVALID_ARGUMENT")
      return
    }
    let isReauth = activeICloudExistingId != nil
    Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        let step: ICloudSignInStepResult
        switch challenge.mode {
        case .smsCode(let phone):
          step = try await session.verifySMS2FACode(code, phone: phone)
        default:
          step = try await session.verifyPush2FACode(code)
        }
        let next = self.icloudStateFromStep(step, isReauth: isReauth)
        self.updateICloudState(next)
        call.resolve(["state": next])
      } catch ICloudError.invalid2FACode {
        var retry = self.icloudState
        retry["error"] = L10n.tr(.icloudInvalid2faCode)
        self.updateICloudState(retry)
        call.resolve(["state": retry])
      } catch {
        let mapped = BridgeErrorMapper.map(error, serverId: session.accountId)
        let errState: [String: Any] = [
          "phase": "ERROR", "code": mapped.code, "message": mapped.message,
        ]
        self.updateICloudState(errState)
        call.resolve(["state": errState])
      }
    }
  }

  private func handleICloudResendPush(_ call: CapacitorPluginCall) {
    guard let session = activeICloudSession else {
      call.reject("No active iCloud sign-in session", code: "UNAVAILABLE")
      return
    }
    call.runTask {
      try await session.requestPushNotification()
      return [:]
    }
  }

  private func handleICloudSwitchToSms(_ call: CapacitorPluginCall) {
    guard let session = activeICloudSession else {
      call.reject("No active iCloud sign-in session", code: "UNAVAILABLE")
      return
    }
    Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        let authState = try await session.fetchAuthState()
        let phones = authState.phones
        guard !phones.isEmpty else {
          call.reject("No trusted phone numbers available for SMS", code: "UNAVAILABLE")
          return
        }
        let chinaSwitched = self.activeICloudChallenge?.regionSwitchedToChina ?? false
        if phones.count == 1, let only = phones.first {
          try await session.requestSMSCode(phone: only)
          let challenge = ICloudTwoFactorChallenge(
            mode: .smsCode(phone: only), phones: phones, regionSwitchedToChina: chinaSwitched)
          let next = self.icloudStateFromStep(.needs2FA(challenge), isReauth: self.activeICloudExistingId != nil)
          self.updateICloudState(next)
          call.resolve(["state": next])
        } else {
          let challenge = ICloudTwoFactorChallenge(
            mode: .smsPickPhone, phones: phones, regionSwitchedToChina: chinaSwitched)
          let next = self.icloudStateFromStep(.needs2FA(challenge), isReauth: self.activeICloudExistingId != nil)
          self.updateICloudState(next)
          call.resolve(["state": next])
        }
      } catch {
        call.reject(error)
      }
    }
  }

  private func handleICloudSelectSmsPhone(_ call: CapacitorPluginCall) {
    guard let phoneId = call.int("phoneId"), let session = activeICloudSession,
      let phone = activeICloudChallenge?.phones.first(where: { $0.id == phoneId })
    else {
      call.reject("Trusted phone not found", code: "INVALID_ARGUMENT")
      return
    }
    Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        try await session.requestSMSCode(phone: phone)
        let phones = self.activeICloudChallenge?.phones ?? [phone]
        let chinaSwitched = self.activeICloudChallenge?.regionSwitchedToChina ?? false
        let challenge = ICloudTwoFactorChallenge(
          mode: .smsCode(phone: phone), phones: phones, regionSwitchedToChina: chinaSwitched)
        let next = self.icloudStateFromStep(.needs2FA(challenge), isReauth: self.activeICloudExistingId != nil)
        self.updateICloudState(next)
        call.resolve(["state": next])
      } catch {
        call.reject(error)
      }
    }
  }

  private func handleICloudApprovePcs(_ call: CapacitorPluginCall) {
    guard let serverId = call.string("serverId"),
      let svcRaw = call.string("service"),
      let service = ICloudPcsService(rawValue: svcRaw)
    else {
      call.reject("Invalid serverId or service", code: "INVALID_ARGUMENT")
      return
    }
    guard let fs = appModel.fileSystem("icloud:\(serverId)") as? ICloudFileSystem else {
      call.reject("iCloud account not found", code: "NOT_FOUND")
      return
    }
    let account = fs.session.currentAccount
    updateICloudState([
      "phase": "NEED_PCS_APPROVAL",
      "serverId": serverId,
      "service": service.rawValue,
      "message": L10n.tr(.icloudAdpDesc),
    ])
    Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        try await fs.session.acquirePCSCookies(for: service, force: true)
        let next: [String: Any] = [
          "phase": "SUCCESS",
          "server": BridgeJson.icloudServerBookmarkDto(account),
          "isReauth": true,
        ]
        self.updateICloudState(next)
        call.resolve(["state": next])
      } catch {
        let mapped = BridgeErrorMapper.map(error, serverId: serverId)
        let errState: [String: Any] = [
          "phase": "ERROR", "code": mapped.code, "message": mapped.message,
        ]
        self.updateICloudState(errState)
        call.resolve(["state": errState])
      }
    }
  }

  private func handleICloudCancelSignIn(_ call: CapacitorPluginCall) {
    icloudSignInTask?.cancel()
    icloudSignInTask = nil
    activeICloudSession?.cancelSignIn()
    activeICloudSession = nil
    activeICloudChallenge = nil
    updateICloudState(["phase": "IDLE"])
    call.resolve()
  }

  // MARK: - Incoming External Shares ("Save to Files")

  private func buildIncomingShareDto() -> [String: Any]? {
    guard let pending = appModel.pendingIncomingShare else { return nil }
    let defaultDest = appModel.defaultIncomingShareDestination()
    let quicks = appModel.quickIncomingShareDestinations().map { q -> [String: Any] in
      let kind: String
      if q.isFavorite {
        kind = "FAVORITE"
      } else if q.destination.path == "/Received" && q.destination.fsId == "local" {
        kind = "RECEIVED"
      } else {
        switch q.destination.kind {
        case .ftp: kind = "FTP"
        case .gdrive: kind = "GDRIVE"
        case .icloud: kind = "ICLOUD"
        case .external: kind = "VOLUME"
        case .local: kind = "CURRENT"
        }
      }
      return [
        "id": q.id,
        "label": q.label,
        "path": MiniFileCanonicalPath.format(fsId: q.destination.fsId, path: q.destination.path),
        "kind": kind,
      ]
    }
    let items: [[String: Any]] = pending.items.map { item in
      [
        "id": item.id.uuidString.lowercased(),
        "name": item.sanitizedName,
        "editedName": pending.editableName(for: item),
        "size": item.size,
        "isDirectory": item.isDirectory,
        "mimeType": item.isDirectory ? "inode/directory" : MimeTypes.guess(item.sanitizedName),
      ]
    }
    return [
      "sessionId": pending.id.uuidString.lowercased(),
      "items": items,
      "skippedUnsafeCount": 0,
      "defaultDestinationPath": MiniFileCanonicalPath.format(
        fsId: defaultDest.fsId, path: defaultDest.path),
      "defaultDestinationLabel": defaultDest.shortToastLabel,
      "quickDestinations": quicks,
    ]
  }

  private func handleUpdateIncomingShareFileName(_ call: CapacitorPluginCall) {
    guard let itemIdStr = call.string("itemId"), let uuid = UUID(uuidString: itemIdStr),
      let name = call.string("name")
    else {
      call.reject("Invalid itemId or name", code: "INVALID_ARGUMENT")
      return
    }
    appModel.setPendingIncomingItemName(name, for: uuid)
    call.resolve()
  }

  private func handleRemoveIncomingShareItem(_ call: CapacitorPluginCall) {
    guard let itemIdStr = call.string("itemId"), let uuid = UUID(uuidString: itemIdStr) else {
      call.reject("Invalid itemId", code: "INVALID_ARGUMENT")
      return
    }
    appModel.removePendingIncomingItem(id: uuid)
    call.resolve()
  }

  private func handleExecuteIncomingShareSave(_ call: CapacitorPluginCall) {
    guard let pending = appModel.pendingIncomingShare,
      let destRaw = call.string("destDir")
    else {
      call.reject("No pending incoming share or missing destDir", code: "INVALID_ARGUMENT")
      return
    }
    let dest: (fs: VirtualFileSystem, fsId: String, path: String)
    do { dest = try resolveVfs(destRaw) } catch {
      call.reject(error)
      return
    }
    let policyRaw = (call.string("conflictPolicy") ?? "RENAME").lowercased()
    let policy = ConflictPolicy(rawValue: policyRaw) ?? .rename
    let sessionId = pending.id.uuidString.lowercased()
    appModel.isSavingIncomingShare = true

    let itemsToSave: [VfsItem] = pending.items.map { item in
      let parentFS = LocalFileSystem(
        id: "incoming-\(item.id.uuidString.prefix(8))",
        displayName: "Incoming",
        rootURL: item.url.deletingLastPathComponent(),
        readOnly: true)
      let desired = IncomingShareName.validateUserInput(pending.editableName(for: item))
        ?? item.sanitizedName
      return VfsItem(fs: parentFS, path: "/" + item.sourceComponentName, destinationName: desired)
    }

    Task.detached(priority: .userInitiated) { [weak self] in
      guard let self else { return }
      do {
        let res = try await FileOperations.transfer(
          itemsToSave, to: dest.fs, destDir: dest.path, move: false, policy: policy
        ) { p in
          self.notifyListeners(
            "incomingShareSaveProgress",
            data: [
              "sessionId": sessionId,
              "currentItem": p.currentItem,
              "processedItems": p.processedItems,
              "totalItems": p.totalItems,
              "processedBytes": p.processedBytes,
              "totalBytes": p.totalBytes,
            ])
        }
        let msg = AppModel.summary(res, verb: L10n.tr(.opCopiedVerb))
        await MainActor.run {
          if res.failures.isEmpty || res.succeeded > 0 {
            self.appModel.completePendingIncomingShare()
          } else {
            self.appModel.handleIncomingShareFailure()
          }
          call.resolve([
            "savedCount": res.succeeded,
            "skippedCount": res.skipped,
            "failedCount": res.failures.count,
            "destPath": destRaw,
            "message": msg,
          ])
        }
      } catch {
        await MainActor.run {
          self.appModel.handleIncomingShareFailure()
          let sid = Self.serverId(for: error, candidateFsIds: [dest.fsId])
          let mapped = BridgeErrorMapper.map(error, serverId: sid)
          call.reject(mapped.message, code: mapped.code, data: mapped.data)
        }
      }
    }
  }

  private func handleCancelIncomingShare(_ call: CapacitorPluginCall) {
    let sessionUuid = call.string("sessionId").flatMap(UUID.init(uuidString:))
    appModel.cancelPendingIncomingShare(sessionId: sessionUuid)
    call.resolve()
  }
}
