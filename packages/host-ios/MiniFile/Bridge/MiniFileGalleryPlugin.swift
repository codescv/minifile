import AVFoundation
import Combine
import Foundation
import ImageIO
import Photos
import UIKit

/// Windowed gallery snapshot cached in an LRU of 4 active snapshots (CRITIQUE_R2 R2-4).
private struct GallerySnapshot {
  let id: String
  let items: [GalleryItem]
  let canonicalPaths: [String]
  let canWrite: Bool
}

/// Active PhotoKit scope configuration tracked for live `gallerySnapshotUpdated` emissions (P1-11).
private struct ActiveGalleryScopeParams {
  let snapshotId: String
  let scopeKind: String
  let albumId: String?
  let clusterId: String?
  let filter: MediaFilter
  let groupByRaw: String
  let videoSort: VideoSort
  let includeHidden: Bool
  let initialLimit: Int
}

/// `MiniFileGallery`: PhotoKit library state machine, zero-permission UIKit `PHPicker`, windowed
/// gallery timelines (`Day/Month/Year/Place/Album`), offline + opt-in Places, CoreImage photo
/// editor, lossless AVFoundation video editor, staged `PhotoAssetExporter`, `PhotosImporter`, and
/// single-prompt PhotoKit deletion.
@MainActor
public final class MiniFileGalleryPlugin: CapacitorPlugin {
  private static let maxGallerySnapshots = 4
  private static let defaultGalleryLimit = 120
  private static let maxGalleryLimit = 500
  private static let folderLensDefaultsKey = "minifile.folderLensOverrides"

  public let appModel: AppModel
  public let streamResolver: MiniFileStreamResolver
  private let photoSource = PhotoLibrarySource.shared

  private var snapshots: [String: GallerySnapshot] = [:]
  private var snapshotOrder: [String] = []
  private var activeRequests: [String: Task<Void, Never>] = [:]
  private var activeGeoTasks: [String: Task<Void, Never>] = [:]
  private var activePhotoScope: ActiveGalleryScopeParams?
  private var cancellables = Set<AnyCancellable>()

  public init(appModel: AppModel, streamResolver: MiniFileStreamResolver) {
    self.appModel = appModel
    self.streamResolver = streamResolver
    super.init(pluginId: "MiniFileGallery")
  }

  public override var promiseMethods: [String] {
    [
      "getPhotoAuthStatus",
      "requestPhotoAccess",
      "presentLimitedLibraryPicker",
      "pickPhotosZeroPermission",
      "getRecentMedia",
      "openGalleryScope",
      "getGalleryItems",
      "getGallerySnapshotPaths",
      "closeGalleryScope",
      "cancelRequest",
      "setFolderLensOverride",
      "resetFolderLensPreferences",
      "renamePlaceCluster",
      "probeImageEdit",
      "saveImageEdit",
      "probeVideoEdit",
      "previewVideoRemuxPlan",
      "saveVideoEdit",
      "prepareMediaForExport",
      "saveToPhotosLibrary",
      "deleteMediaItems",
    ]
  }

  public override func load() {
    photoSource.$revision
      .dropFirst()
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in
        guard let self else { return }
        let items = self.photoSource.recentPreviewItems(limit: 8).map {
          BridgeJson.galleryItemDto($0, streamResolver: self.streamResolver, canWrite: true)
        }
        self.notifyListeners("recentMediaUpdated", data: ["items": items])
        self.refreshActivePhotoScopeOnLibraryChange()
      }
      .store(in: &cancellables)
  }

  private func refreshActivePhotoScopeOnLibraryChange() {
    guard hasListeners("gallerySnapshotUpdated"),
      let params = activePhotoScope,
      snapshots[params.snapshotId] != nil
    else { return }
    let snapshotId = params.snapshotId
    let customPlaces = appModel.settings.galleryCustomPlaceNames
    let allowOnlinePlaces = appModel.settings.galleryUseOnlinePlaceNames
    let language = L10n.currentLanguage
    let resolver = streamResolver
    let fetchResult = photoSource.fetchResultSnapshot()
    let requestId = "rev_\(photoSource.revision)"

    Task.detached(priority: .userInitiated) { [weak self] in
      guard let self else { return }
      var rawItems: [GalleryItem] = []
      var albums: [[String: Any]]? = nil
      switch params.scopeKind {
      case "LIBRARY":
        rawItems = PhotoLibrarySource.fetchItemsSnapshot(inAlbum: nil, allAssetsResult: fetchResult)
        if params.groupByRaw == "ALBUM" {
          let fetchedAlbums = PhotoLibrarySource.fetchAlbumsSnapshot(
            photosTitle: L10n.tr(.galleryPhotos, lang: language),
            albumTitle: L10n.tr(.galleryGroupAlbum, lang: language))
          albums = fetchedAlbums.map { BridgeJson.galleryAlbumDto($0, streamResolver: resolver) }
        }
      case "ALBUM":
        rawItems = PhotoLibrarySource.fetchItemsSnapshot(
          inAlbum: params.albumId, allAssetsResult: fetchResult)
      case "PLACE":
        let all = PhotoLibrarySource.fetchItemsSnapshot(inAlbum: nil, allAssetsResult: fetchResult)
        let clusters = PlaceClusterer.cluster(all, language: language, customNames: customPlaces)
        rawItems = clusters.first(where: { $0.id == (params.clusterId ?? "") })?.items ?? []
      default:
        return
      }
      if params.filter == .videos && params.videoSort == .largest {
        rawItems = PhotoLibrarySource.resolveVideoSizes(for: rawItems)
      }
      let built = Self.buildGallerySections(
        rawItems: rawItems,
        scopeKind: params.scopeKind,
        filter: params.filter,
        groupByRaw: params.groupByRaw,
        videoSort: params.videoSort,
        language: language,
        customPlaces: customPlaces)
      let canonicalPaths = Self.canonicalPaths(for: built.flatItems)
      let initialDtos = built.flatItems.prefix(min(params.initialLimit, built.flatItems.count)).map
      {
        BridgeJson.galleryItemDto($0, streamResolver: resolver, canWrite: true)
      }
      let snapshot = GallerySnapshot(
        id: snapshotId, items: built.flatItems, canonicalPaths: canonicalPaths, canWrite: true)
      let willRefreshGeo = allowOnlinePlaces && !built.geoPointsToResolve.isEmpty
      let photoCount = rawItems.filter { $0.kind == .image }.count
      let videoCount = rawItems.filter { $0.kind == .video }.count
      await MainActor.run { [weak self] in
        guard let self else { return }
        // P1-6: Only update in place if the same snapshotId is still open (never allocate a new
        // LRU slot or emit a mismatched snapshotId that GalleryScreen would ignore).
        guard self.snapshots[snapshotId] != nil else { return }
        self.storeSnapshot(snapshot)
        var header: [String: Any] = [
          "requestId": requestId,
          "snapshotId": snapshotId,
          "stage": "FULL",
          "totalCount": built.flatItems.count,
          "photoCount": photoCount,
          "videoCount": videoCount,
          "sections": built.sectionDtos,
          "directSubfolders": [],
          "nonMediaDirectCount": 0,
          "hiddenByNomedia": false,
          "truncatedByBudget": false,
          "isRefreshingGeo": willRefreshGeo,
          "initialItems": initialDtos,
        ]
        if let albums { header["albums"] = albums }
        self.notifyListeners("gallerySnapshotUpdated", data: header)
        if willRefreshGeo {
          self.startOnlinePlaceEnrichment(
            snapshotId: snapshotId,
            requestId: requestId,
            baseHeader: header,
            geoTargets: built.geoPointsToResolve,
            customPlaces: customPlaces,
            language: language)
        }
      }
    }
  }

  public override func handle(_ call: CapacitorPluginCall) {
    switch call.methodName {
    case "getPhotoAuthStatus":
      photoSource.refreshAuthorizationStatus()
      call.resolve([
        "status": photoSource.authState.rawValue,
        "totalCount": photoSource.totalCount,
      ])

    case "requestPhotoAccess":
      Task { @MainActor in
        let status = await photoSource.requestReadWriteAccess()
        let out = status == .notDetermined ? "denied" : status.rawValue
        call.resolve(["status": out])
      }

    case "presentLimitedLibraryPicker":
      guard let presenter = bridge?.presentingViewController() else {
        call.reject("No presenting view controller", code: "UNAVAILABLE")
        return
      }
      photoSource.presentLimitedLibraryPicker(from: presenter)
      call.resolve()

    case "pickPhotosZeroPermission":
      handlePickPhotosZeroPermission(call)

    case "getRecentMedia":
      let limit = max(1, min(32, call.int("limit") ?? 8))
      let items = photoSource.recentPreviewItems(limit: limit).map {
        BridgeJson.galleryItemDto($0, streamResolver: streamResolver, canWrite: true)
      }
      call.resolve(["items": items])

    case "openGalleryScope":
      handleOpenGalleryScope(call)

    case "getGalleryItems":
      handleGetGalleryItems(call)

    case "getGallerySnapshotPaths":
      handleGetGallerySnapshotPaths(call)

    case "closeGalleryScope":
      if let id = call.string("snapshotId") {
        snapshots.removeValue(forKey: id)
        snapshotOrder.removeAll { $0 == id }
        activeGeoTasks.removeValue(forKey: id)?.cancel()
        if activePhotoScope?.snapshotId == id { activePhotoScope = nil }
      }
      if snapshots.isEmpty { activePhotoScope = nil }
      call.resolve()

    case "cancelRequest":
      if let reqId = call.string("requestId") {
        activeRequests[reqId]?.cancel()
        activeRequests.removeValue(forKey: reqId)
      }
      call.resolve()

    case "setFolderLensOverride":
      if let dir = call.string("dir"), let lens = call.string("lens") {
        var map =
          (UserDefaults.standard.dictionary(forKey: Self.folderLensDefaultsKey) as? [String: String])
          ?? [:]
        map[dir] = lens.uppercased()
        UserDefaults.standard.set(map, forKey: Self.folderLensDefaultsKey)
      }
      call.resolve()

    case "resetFolderLensPreferences":
      UserDefaults.standard.removeObject(forKey: Self.folderLensDefaultsKey)
      call.resolve()

    case "renamePlaceCluster":
      guard let clusterId = call.string("clusterId"), let customName = call.string("customName")
      else {
        call.reject("Missing clusterId or customName", code: "INVALID_ARGUMENT")
        return
      }
      let trimmed = customName.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty {
        appModel.settings.galleryCustomPlaceNames.removeValue(forKey: clusterId)
      } else {
        appModel.settings.galleryCustomPlaceNames[clusterId] = trimmed
      }
      call.resolve()

    case "probeImageEdit":
      handleProbeImageEdit(call)

    case "saveImageEdit":
      handleSaveImageEdit(call)

    case "probeVideoEdit":
      handleProbeVideoEdit(call)

    case "previewVideoRemuxPlan":
      handlePreviewVideoRemuxPlan(call)

    case "saveVideoEdit":
      handleSaveVideoEdit(call)

    case "prepareMediaForExport":
      handlePrepareMediaForExport(call)

    case "saveToPhotosLibrary":
      handleSaveToPhotosLibrary(call)

    case "deleteMediaItems":
      handleDeleteMediaItems(call)

    default:
      call.unimplemented()
    }
  }

  // MARK: - Zero-Permission PHPicker

  private func handlePickPhotosZeroPermission(_ call: CapacitorPluginCall) {
    guard let presenter = bridge?.presentingViewController() else {
      call.reject("No presenting view controller", code: "UNAVAILABLE")
      return
    }
    let destDirRaw = call.string("destDir")
    Task { @MainActor in
      let picker = MediaFilePicker()
      let picked = await picker.pickMedia(from: presenter, selectionLimit: 0)
      guard !picked.isEmpty else {
        call.resolve(["pickedPaths": []])
        return
      }

      if let destDirRaw {
        if MiniFileFileAccessGuard.isDisallowedRawFilePath(destDirRaw, appModel: appModel) {
          call.reject("Access denied for private path", code: "PERMISSION_DENIED")
          return
        }
        if let parsed = MiniFileCanonicalPath.parse(destDirRaw, localRootURL: appModel.localFS.rootURL),
          case .vfs(let fsId, let vPath) = parsed,
          let destFS = appModel.fileSystem(fsId)
        {
          guard MiniFileFileAccessGuard.validateResolvedVfs(destFS, path: vPath, appModel: appModel)
          else {
            call.reject("Access denied for path outside allowed roots", code: "PERMISSION_DENIED")
            return
          }
          var saved: [String] = []
          for file in picked {
            defer { file.cleanup() }
            let parentFS = LocalFileSystem(
              id: "pick-src", displayName: "Pick", rootURL: file.url.deletingLastPathComponent(),
              readOnly: true)
            let item = VfsItem(fs: parentFS, path: "/" + file.url.lastPathComponent)
            if let res = try? await FileOperations.transfer(
              [item], to: destFS, destDir: vPath, move: false, policy: .rename)
            {
              saved.append(
                contentsOf: res.savedPaths.map { MiniFileCanonicalPath.format(fsId: fsId, path: $0) })
            }
          }
          call.resolve(["pickedPaths": saved])
          return
        }
      }

      // Stage into outbox scratch directory and return canonical file:// paths.
      let staging = PhotoAssetExporter.defaultOutboxBaseURL()
        .appendingPathComponent("pick-\(UUID().uuidString.lowercased())", isDirectory: true)
      do {
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        var stagedPaths: [String] = []
        var used = Set<String>()
        for file in picked {
          defer { file.cleanup() }
          let unique = VfsPath.uniqueName(file.url.lastPathComponent) {
            used.contains($0.lowercased())
          }
          used.insert(unique.lowercased())
          let dst = staging.appendingPathComponent(unique)
          try FileManager.default.copyItem(at: file.url, to: dst)
          stagedPaths.append("file://" + dst.path)
        }
        call.resolve(["pickedPaths": stagedPaths, "scratchDir": "file://" + staging.path])
      } catch {
        try? FileManager.default.removeItem(at: staging)
        call.reject(error)
      }
    }
  }

  // MARK: - Windowed Gallery Snapshots (R2-4)

  private func storeSnapshot(_ snap: GallerySnapshot) {
    snapshots[snap.id] = snap
    snapshotOrder.removeAll { $0 == snap.id }
    snapshotOrder.append(snap.id)
    while snapshotOrder.count > Self.maxGallerySnapshots {
      let evicted = snapshotOrder.removeFirst()
      snapshots.removeValue(forKey: evicted)
    }
  }

  private func handleOpenGalleryScope(_ call: CapacitorPluginCall) {
    guard let requestId = call.string("requestId"),
      let scopeObj = call.object("scope"),
      let scopeKind = (scopeObj["kind"] as? String)?.uppercased()
    else {
      call.reject("Missing requestId or scope", code: "INVALID_ARGUMENT")
      return
    }
    let filter = MediaFilter(rawValue: (call.string("filter") ?? "ALL").lowercased()) ?? .all
    let groupByRaw = (call.string("groupBy") ?? "DAY").uppercased()
    let videoSort = VideoSort(rawValue: (call.string("videoSort") ?? "RECENT").lowercased()) ?? .recent
    let includeHidden = call.bool("includeHidden") ?? false
    let initialLimit = max(
      1, min(Self.maxGalleryLimit, call.int("initialLimit") ?? Self.defaultGalleryLimit))
    let customPlaces = appModel.settings.galleryCustomPlaceNames
    let allowOnlinePlaces = appModel.settings.galleryUseOnlinePlaceNames
    let language = L10n.currentLanguage
    let resolver = streamResolver
    let fetchResult = photoSource.fetchResultSnapshot()
    let localRoot = appModel.localFS.rootURL

    if scopeKind == "FOLDER", let dirRaw = scopeObj["dir"] as? String {
      if MiniFileFileAccessGuard.isDisallowedRawFilePath(dirRaw, appModel: appModel) {
        call.reject("Access denied for private path", code: "PERMISSION_DENIED")
        return
      }
    }
    let folderFS: (VirtualFileSystem, String, String)? = {
      guard scopeKind == "FOLDER", let dirRaw = scopeObj["dir"] as? String,
        let parsed = MiniFileCanonicalPath.parse(dirRaw, localRootURL: localRoot),
        case .vfs(let fsId, let vPath) = parsed,
        let fs = appModel.fileSystem(fsId),
        MiniFileFileAccessGuard.validateResolvedVfs(fs, path: vPath, appModel: appModel)
      else { return nil }
      return (fs, fsId, vPath)
    }()

    let snapshotId = "gal_" + UUID().uuidString.lowercased()
    if scopeKind == "LIBRARY" || scopeKind == "ALBUM" || scopeKind == "PLACE" {
      activePhotoScope = ActiveGalleryScopeParams(
        snapshotId: snapshotId,
        scopeKind: scopeKind,
        albumId: scopeObj["albumId"] as? String,
        clusterId: scopeObj["clusterId"] as? String,
        filter: filter,
        groupByRaw: groupByRaw,
        videoSort: videoSort,
        includeHidden: includeHidden,
        initialLimit: initialLimit)
    } else {
      activePhotoScope = nil
    }

    activeRequests[requestId]?.cancel()
    let task = Task.detached(priority: .userInitiated) { [weak self] in
      do {
        try Task.checkCancellation()
        var rawItems: [GalleryItem] = []
        var directSubfolders: [[String: Any]] = []
        var nonMediaDirectCount = 0
        var canWrite = true
        var albums: [[String: Any]]? = nil

        switch scopeKind {
        case "LIBRARY":
          rawItems = PhotoLibrarySource.fetchItemsSnapshot(
            inAlbum: nil, allAssetsResult: fetchResult)
          if groupByRaw == "ALBUM" {
            let fetchedAlbums = PhotoLibrarySource.fetchAlbumsSnapshot(
              photosTitle: L10n.tr(.galleryPhotos, lang: language),
              albumTitle: L10n.tr(.galleryGroupAlbum, lang: language))
            albums = fetchedAlbums.map { BridgeJson.galleryAlbumDto($0, streamResolver: resolver) }
          }

        case "ALBUM":
          let albumId = scopeObj["albumId"] as? String
          rawItems = PhotoLibrarySource.fetchItemsSnapshot(
            inAlbum: albumId, allAssetsResult: fetchResult)

        case "PLACE":
          let clusterId = scopeObj["clusterId"] as? String ?? ""
          let all = PhotoLibrarySource.fetchItemsSnapshot(
            inAlbum: nil, allAssetsResult: fetchResult)
          let clusters = PlaceClusterer.cluster(all, language: language, customNames: customPlaces)
          rawItems = clusters.first(where: { $0.id == clusterId })?.items ?? []

        case "FOLDER":
          guard let (fs, fsId, dirPath) = folderFS else {
            throw CapacitorPluginError("Folder unavailable", code: "NOT_FOUND")
          }
          canWrite = !fs.isReadOnly(at: dirPath)
          let includeSubtree = (scopeObj["includeSubtree"] as? Bool) ?? false
          let directChildren = try await fs.list(dirPath)
          for child in directChildren {
            if !includeHidden && child.isHidden { continue }
            if child.isDirectory {
              directSubfolders.append([
                "name": child.name,
                "path": MiniFileCanonicalPath.format(fsId: fsId, path: child.path),
              ])
            } else {
              let kind = child.kind
              if kind != .image && kind != .video {
                nonMediaDirectCount += 1
              }
            }
          }
          let allNodes = includeSubtree ? (try await fs.walk(dirPath)) : directChildren
          for node in allNodes where !node.isDirectory {
            if !includeHidden && node.isHidden { continue }
            let kind = node.kind
            guard kind == .image || kind == .video else { continue }
            rawItems.append(
              GalleryItem(
                origin: .file(fsId: fsId, path: node.path),
                name: node.name,
                kind: kind == .video ? .video : .image,
                mime: node.mimeType ?? MimeTypes.guess(node.name),
                sizeBytes: max(0, node.size),
                bestDate: node.modified ?? Date(timeIntervalSince1970: 0),
                modifiedDate: node.modified))
          }

        default:
          throw CapacitorPluginError("Unsupported gallery scope: \(scopeKind)", code: "INVALID_ARGUMENT")
        }

        try Task.checkCancellation()
        if filter == .videos && videoSort == .largest {
          rawItems = PhotoLibrarySource.resolveVideoSizes(for: rawItems)
        }

        let photoCount = rawItems.filter { $0.kind == .image }.count
        let videoCount = rawItems.filter { $0.kind == .video }.count

        let built = Self.buildGallerySections(
          rawItems: rawItems,
          scopeKind: scopeKind,
          filter: filter,
          groupByRaw: groupByRaw,
          videoSort: videoSort,
          language: language,
          customPlaces: customPlaces)
        let flatItems = built.flatItems
        let sectionDtos = built.sectionDtos

        let canonicalPaths = Self.canonicalPaths(for: flatItems)
        let initialCount = min(initialLimit, flatItems.count)
        let initialDtos = flatItems.prefix(initialCount).map {
          BridgeJson.galleryItemDto($0, streamResolver: resolver, canWrite: canWrite)
        }
        let snapshot = GallerySnapshot(
          id: snapshotId, items: flatItems, canonicalPaths: canonicalPaths, canWrite: canWrite)
        let willRefreshGeo = allowOnlinePlaces && !built.geoPointsToResolve.isEmpty

        await MainActor.run { [weak self] in
          guard let self else { return }
          self.activeRequests.removeValue(forKey: requestId)
          self.storeSnapshot(snapshot)
          var header: [String: Any] = [
            "requestId": requestId,
            "snapshotId": snapshotId,
            "stage": "FULL",
            "totalCount": flatItems.count,
            "photoCount": photoCount,
            "videoCount": videoCount,
            "sections": sectionDtos,
            "directSubfolders": directSubfolders,
            "nonMediaDirectCount": nonMediaDirectCount,
            "hiddenByNomedia": false,
            "truncatedByBudget": false,
            "isRefreshingGeo": willRefreshGeo,
            "initialItems": initialDtos,
          ]
          if let albums { header["albums"] = albums }
          call.resolve(header)
          if willRefreshGeo {
            self.startOnlinePlaceEnrichment(
              snapshotId: snapshotId,
              requestId: requestId,
              baseHeader: header,
              geoTargets: built.geoPointsToResolve,
              customPlaces: customPlaces,
              language: language)
          }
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

  private struct BuiltSections {
    let flatItems: [GalleryItem]
    let sectionDtos: [[String: Any]]
    /// `(sectionIndex, isTitleUpdate, clusterId, representativePoint)`
    let geoPointsToResolve: [(Int, Bool, String?, GeoPoint)]
  }

  private nonisolated static func canonicalPaths(for items: [GalleryItem]) -> [String] {
    items.map { item in
      switch item.origin {
      case .asset(let localId): return MiniFileCanonicalPath.formatPhotoAsset(localId)
      case .file(let fsId, let path): return MiniFileCanonicalPath.format(fsId: fsId, path: path)
      }
    }
  }

  private nonisolated static func buildGallerySections(
    rawItems: [GalleryItem],
    scopeKind: String,
    filter: MediaFilter,
    groupByRaw: String,
    videoSort: VideoSort,
    language: ResolvedLanguage,
    customPlaces: [String: String]
  ) -> BuiltSections {
    var flatItems: [GalleryItem] = []
    var sectionDtos: [[String: Any]] = []
    var geoTargets: [(Int, Bool, String?, GeoPoint)] = []

    if groupByRaw == "PLACE" && scopeKind != "PLACE" {
      let filtered = TimelineBuilder.filterAndSort(rawItems, filter: filter, videoSort: videoSort)
      let clusters = PlaceClusterer.cluster(
        filtered, language: language, customNames: customPlaces)
      for cluster in clusters {
        let startIdx = flatItems.count
        flatItems.append(contentsOf: cluster.items)
        var sec: [String: Any] = [
          "id": cluster.id,
          "title": cluster.label,
          "placeClusterId": cluster.id,
          "startIndex": startIdx,
          "count": cluster.items.count,
        ]
        if let latest = cluster.latestDate { sec["dateMs"] = BridgeJson.epochMs(latest) }
        if let rep = cluster.centroid, rep.isValid, customPlaces[cluster.id] == nil {
          geoTargets.append((sectionDtos.count, true, cluster.id, rep))
        }
        sectionDtos.append(sec)
      }
    } else {
      let granularity: TimeGranularity
      switch groupByRaw {
      case "MONTH": granularity = .month
      case "YEAR": granularity = .year
      default: granularity = .day
      }
      let built = TimelineBuilder.buildSections(
        rawItems,
        filter: filter,
        granularity: granularity,
        videoSort: videoSort,
        language: language,
        placeLabelForSection: { items in
          PlaceClusterer.dominantPlaceLabel(
            for: items, language: language, customNames: customPlaces)
        })
      for sec in built {
        let startIdx = flatItems.count
        flatItems.append(contentsOf: sec.items)
        var dto: [String: Any] = [
          "id": sec.id,
          "title": sec.title,
          "startIndex": startIdx,
          "count": sec.items.count,
        ]
        if let sub = sec.subtitle { dto["subtitle"] = sub }
        if let dt = sec.anchorDate { dto["dateMs"] = BridgeJson.epochMs(dt) }
        if let rep = sec.items.compactMap(\.geo).first(where: \.isValid) {
          geoTargets.append((sectionDtos.count, false, nil, rep))
        }
        sectionDtos.append(dto)
      }
    }
    return BuiltSections(
      flatItems: flatItems, sectionDtos: sectionDtos, geoPointsToResolve: geoTargets)
  }

  /// P1-11: Resolves opt-in online place names via `PlaceNameResolver` (rate-limited, 0.01°
  /// rounded), updates section titles/subtitles, emits `gallerySnapshotUpdated`, and fires
  /// `geoRefreshDone`.
  private func startOnlinePlaceEnrichment(
    snapshotId: String,
    requestId: String,
    baseHeader: [String: Any],
    geoTargets: [(Int, Bool, String?, GeoPoint)],
    customPlaces: [String: String],
    language: ResolvedLanguage
  ) {
    activeGeoTasks[snapshotId]?.cancel()
    let headerBox = UncheckedBox(baseHeader)
    let task = Task.detached(priority: .utility) { [weak self] in
      var updatedSections = (headerBox.value["sections"] as? [[String: Any]]) ?? []
      var changed = false
      for (secIdx, isTitle, clusterId, point) in geoTargets {
        guard !Task.isCancelled else { return }
        guard secIdx < updatedSections.count else { continue }
        let resolved = await PlaceNameResolver.shared.resolve(
          point: point,
          clusterId: clusterId,
          customNames: customPlaces,
          allowOnline: true,
          language: language)
        guard !resolved.isEmpty else { continue }
        let key = isTitle ? "title" : "subtitle"
        if (updatedSections[secIdx][key] as? String) != resolved {
          updatedSections[secIdx][key] = resolved
          changed = true
        }
      }
      guard !Task.isCancelled else { return }
      var updatedHeader = headerBox.value
      updatedHeader["sections"] = updatedSections
      updatedHeader["isRefreshingGeo"] = false
      let outBox = UncheckedBox(updatedHeader)
      await MainActor.run { [weak self] in
        guard let self else { return }
        self.activeGeoTasks.removeValue(forKey: snapshotId)
        guard self.snapshots[snapshotId] != nil else { return }
        if changed {
          self.notifyListeners("gallerySnapshotUpdated", data: outBox.value)
        }
        self.notifyListeners("geoRefreshDone", data: ["snapshotId": snapshotId])
      }
    }
    activeGeoTasks[snapshotId] = task
  }

  private func handleGetGalleryItems(_ call: CapacitorPluginCall) {
    guard let snapshotId = call.string("snapshotId"), let snap = snapshots[snapshotId] else {
      call.reject("Gallery snapshot not found", code: "NOT_FOUND")
      return
    }
    let offset = max(0, call.int("offset") ?? 0)
    let limit = max(1, min(Self.maxGalleryLimit, call.int("limit") ?? Self.defaultGalleryLimit))
    snapshotOrder.removeAll { $0 == snapshotId }
    snapshotOrder.append(snapshotId)

    let totalCount = snap.items.count
    let start = min(offset, totalCount)
    let end = min(start + limit, totalCount)
    let slice = Array(snap.items[start..<end])
    let resolver = streamResolver
    let canWrite = snap.canWrite
    call.runAsync {
      let dtos = slice.map {
        BridgeJson.galleryItemDto($0, streamResolver: resolver, canWrite: canWrite)
      }
      return ["items": dtos, "totalCount": totalCount]
    }
  }

  private func handleGetGallerySnapshotPaths(_ call: CapacitorPluginCall) {
    guard let snapshotId = call.string("snapshotId"), let snap = snapshots[snapshotId] else {
      call.reject("Gallery snapshot not found", code: "NOT_FOUND")
      return
    }
    let rawRanges = (call.array("ranges") as? [[String: Any]]) ?? []
    let count = snap.canonicalPaths.count
    var paths: [String] = []
    for r in rawRanges {
      let start = max(0, min(count, (r["start"] as? NSNumber)?.intValue ?? 0))
      let end = max(start, min(count, (r["end"] as? NSNumber)?.intValue ?? start))
      for idx in start..<end {
        paths.append(snap.canonicalPaths[idx])
      }
    }
    call.resolve(["paths": paths])
  }

  // MARK: - Photo & Video Editing

  private func handleProbeImageEdit(_ call: CapacitorPluginCall) {
    guard let raw = call.string("path") else {
      call.reject("Missing or invalid path", code: "INVALID_ARGUMENT")
      return
    }
    if MiniFileFileAccessGuard.isDisallowedRawFilePath(raw, appModel: appModel) {
      call.reject("Access denied for private path", code: "PERMISSION_DENIED")
      return
    }
    guard let parsed = MiniFileCanonicalPath.parse(raw, localRootURL: appModel.localFS.rootURL)
    else {
      call.reject("Missing or invalid path", code: "INVALID_ARGUMENT")
      return
    }
    let resolver = streamResolver

    switch parsed {
    case .photoAsset(let localId):
      guard let asset = photoSource.asset(forLocalIdentifier: localId) else {
        call.reject("Asset not found", code: "NOT_FOUND")
        return
      }
      guard let token = resolver.mintToken(kind: .image, canonicalPath: raw) else {
        call.reject("Unable to mint preview token", code: "INTERNAL_ERROR")
        return
      }
      let previewUrl = "\(CapacitorServer.streamPrefix)image/\(token)?maxPx=2048"
      let isLive = asset.mediaSubtypes.contains(.photoLive)
      Task.detached(priority: .userInitiated) {
        let existing = await PhotoEditEngine.loadExistingRecipe(for: asset)
        let effectivePreviewUrl = existing != nil ? "\(previewUrl)&version=original" : previewUrl
        var res: [String: Any] = [
          "width": asset.pixelWidth,
          "height": asset.pixelHeight,
          "mime": "image/heic",
          "isHeic": true,
          "isLivePhoto": isLive,
          "canReplaceOriginal": true,
          "previewUrl": effectivePreviewUrl,
        ]
        if let existing {
          var rec: [String: Any] = [
            "rotateDegrees": existing.rotate,
            "flipHorizontal": existing.flipH,
          ]
          if let c = existing.crop {
            rec["crop"] = ["x": c.x, "y": c.y, "w": c.w, "h": c.h]
          }
          res["existingRecipe"] = rec
        }
        call.resolve(res)
      }

    case .vfs(let fsId, let vPath):
      guard let fs = appModel.fileSystem(fsId) else {
        call.reject("Backend unavailable", code: "UNAVAILABLE")
        return
      }
      guard MiniFileFileAccessGuard.validateResolvedVfs(fs, path: vPath, appModel: appModel) else {
        call.reject("Access denied for path outside allowed roots", code: "PERMISSION_DENIED")
        return
      }
      let canonicalPath = MiniFileCanonicalPath.format(fsId: fsId, path: vPath)
      guard let token = resolver.mintToken(kind: .image, canonicalPath: canonicalPath) else {
        call.reject("Unable to mint preview token", code: "INTERNAL_ERROR")
        return
      }
      let previewUrl = "\(CapacitorServer.streamPrefix)image/\(token)?maxPx=2048"
      call.runTask {
        let url = try await AppModel.materialize(VfsItem(fs: fs, path: vPath))
        var width = 0
        var height = 0
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        {
          let rawW = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
          let rawH = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
          let orient = (props[kCGImagePropertyOrientation] as? Int) ?? 1
          if orient >= 5 && orient <= 8 {
            width = rawH
            height = rawW
          } else {
            width = rawW
            height = rawH
          }
        }
        let ext = VfsPath.fileExtension(vPath)
        return [
          "width": width,
          "height": height,
          "mime": MimeTypes.guess(vPath),
          "isHeic": ext == "heic" || ext == "heif",
          "isLivePhoto": false,
          "canReplaceOriginal": !fs.isReadOnly(at: vPath),
          "previewUrl": previewUrl,
        ]
      }
    }
  }

  private func parseImageRecipe(_ dict: [String: Any]) -> EditRecipe {
    let rotate = (dict["rotateDegrees"] as? NSNumber)?.intValue ?? 0
    let flipH = (dict["flipHorizontal"] as? Bool) ?? false
    var crop: NormalizedRect? = nil
    if let c = dict["crop"] as? [String: Any],
      let x = (c["x"] as? NSNumber)?.doubleValue,
      let y = (c["y"] as? NSNumber)?.doubleValue,
      let w = (c["w"] as? NSNumber)?.doubleValue,
      let h = (c["h"] as? NSNumber)?.doubleValue
    {
      crop = NormalizedRect(x: x, y: y, w: w, h: h).clamped()
    }
    return EditRecipe(kind: .image, rotate: rotate, flipH: flipH, crop: crop)
  }

  private func handleSaveImageEdit(_ call: CapacitorPluginCall) {
    guard let raw = call.string("path"), let recipeObj = call.object("recipe") else {
      call.reject("Invalid saveImageEdit parameters", code: "INVALID_ARGUMENT")
      return
    }
    if MiniFileFileAccessGuard.isDisallowedRawFilePath(raw, appModel: appModel) {
      call.reject("Access denied for private path", code: "PERMISSION_DENIED")
      return
    }
    guard let parsed = MiniFileCanonicalPath.parse(raw, localRootURL: appModel.localFS.rootURL)
    else {
      call.reject("Invalid saveImageEdit parameters", code: "INVALID_ARGUMENT")
      return
    }
    let replaceOriginal = call.bool("replaceOriginal") ?? false
    let recipe = parseImageRecipe(recipeObj)

    switch parsed {
    case .photoAsset(let localId):
      guard let asset = photoSource.asset(forLocalIdentifier: localId) else {
        call.reject("Asset not found", code: "NOT_FOUND")
        return
      }
      call.runTask {
        try await PhotoEditEngine.saveToPhotoLibrary(
          asset: asset, recipe: recipe, saveCopy: !replaceOriginal)
        return [
          "message": L10n.tr(.save)
        ]
      }

    case .vfs(let fsId, let vPath):
      guard let fs = appModel.fileSystem(fsId) else {
        call.reject("Backend unavailable", code: "UNAVAILABLE")
        return
      }
      guard MiniFileFileAccessGuard.validateResolvedVfs(fs, path: vPath, appModel: appModel) else {
        call.reject("Access denied for path outside allowed roots", code: "PERMISSION_DENIED")
        return
      }
      call.runTask {
        let srcURL = try await AppModel.materialize(VfsItem(fs: fs, path: vPath))
        let tmpDir = FileManager.default.temporaryDirectory
          .appendingPathComponent("mf-imgedit-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let ext = VfsPath.fileExtension(vPath)
        let outExt = (ext == "png") ? "png" : "jpg"
        let renderedURL = tmpDir.appendingPathComponent("edited.\(outExt)")
        try PhotoEditEngine.renderFile(sourceURL: srcURL, recipe: recipe, outputURL: renderedURL)

        let targetPath: String
        let outName: String
        if replaceOriginal && !fs.isReadOnly(at: vPath) {
          targetPath = vPath
          outName = VfsPath.name(vPath)
        } else {
          let parent = VfsPath.parent(vPath)
          let stem = VfsPath.splitExtension(VfsPath.name(vPath)).base
          let existing = Set(((try? await fs.list(parent)) ?? []).map { $0.name.lowercased() })
          outName = VfsPath.uniqueName("\(stem)_edited.\(outExt)") {
            existing.contains($0.lowercased())
          }
          targetPath = VfsPath.join(parent, outName)
        }
        let stream = try FileReadStream(url: renderedURL)
        try await fs.writeFile(targetPath, from: stream, expectedSize: nil, progress: nil)
        return [
          "savedPath": MiniFileCanonicalPath.format(fsId: fsId, path: targetPath),
          "fileName": outName,
          "reducedResolution": false,
          "message": L10n.fmt(.toastCreatedFmt, outName),
        ]
      }
    }
  }

  private func loadAvAsset(for parsed: MiniFileCanonicalPath) async throws -> (
    asset: AVAsset, canReplace: Bool, vfsContext: (VirtualFileSystem, String, String)?,
    phAsset: PHAsset?
  ) {
    switch parsed {
    case .photoAsset(let localId):
      guard
        let phAsset = await MainActor.run(body: {
          PhotoLibrarySource.shared.asset(forLocalIdentifier: localId)
        })
      else { throw MediaSourceError.assetNotFound }
      let av = try await PhotoLibrarySource.shared.loadAVAsset(for: phAsset, allowNetwork: true)
      return (av, true, nil, phAsset)

    case .vfs(let fsId, let vPath):
      let resolved: (fs: VirtualFileSystem, allowed: Bool)? = await MainActor.run {
        guard let fs = self.appModel.fileSystem(fsId) else { return nil }
        let ok = MiniFileFileAccessGuard.validateResolvedVfs(fs, path: vPath, appModel: self.appModel)
        return (fs, ok)
      }
      guard let resolved else {
        throw CapacitorPluginError("Storage unavailable", code: "UNAVAILABLE")
      }
      guard resolved.allowed else {
        throw CapacitorPluginError("Access denied for path outside allowed roots", code: "PERMISSION_DENIED")
      }
      let url = try await AppModel.materialize(VfsItem(fs: resolved.fs, path: vPath))
      return (AVURLAsset(url: url), !resolved.fs.isReadOnly(at: vPath), (resolved.fs, fsId, vPath), nil)
    }
  }

  private func handleProbeVideoEdit(_ call: CapacitorPluginCall) {
    guard let raw = call.string("path") else {
      call.reject("Invalid path", code: "INVALID_ARGUMENT")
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
    let tokenPath: String
    switch parsed {
    case .photoAsset:
      tokenPath = raw
    case .vfs(let fsId, let vPath):
      guard let fs = appModel.fileSystem(fsId) else {
        call.reject("Storage unavailable", code: "UNAVAILABLE")
        return
      }
      guard MiniFileFileAccessGuard.validateResolvedVfs(fs, path: vPath, appModel: appModel) else {
        call.reject("Access denied for path outside allowed roots", code: "PERMISSION_DENIED")
        return
      }
      tokenPath = MiniFileCanonicalPath.format(fsId: fsId, path: vPath)
    }
    let resolver = streamResolver
    guard let token = resolver.mintToken(kind: .media, canonicalPath: tokenPath) else {
      call.reject("Unable to mint media token", code: "INTERNAL_ERROR")
      return
    }
    let mediaUrl = "\(CapacitorServer.streamPrefix)media/\(token)"

    call.runTask { [weak self] in
      guard let self else { throw CancellationError() }
      let loaded = try await self.loadAvAsset(for: parsed)
      let dur = try await loaded.asset.load(.duration)
      let durationMs = Int64((CMTimeGetSeconds(dur) * 1000.0).rounded())
      guard let videoTrack = try await loaded.asset.loadTracks(withMediaType: .video).first else {
        throw MediaSourceError.unsupportedMedia(L10n.tr(.galleryEditVideoUnsupported))
      }
      let natSize = try await videoTrack.load(.naturalSize)
      let rotation = await VideoEditEngine.sourceRotationDegrees(of: videoTrack)
      let audioTracks = (try? await loaded.asset.loadTracks(withMediaType: .audio)) ?? []
      let keys = await VideoEditEngine.extractKeyframeTimesMs(asset: loaded.asset)
      return [
        "durationMs": durationMs,
        "width": Int(abs(natSize.width)),
        "height": Int(abs(natSize.height)),
        "rotationDegrees": rotation,
        "hasAudio": !audioTracks.isEmpty,
        "canLosslessEdit": durationMs >= EditRecipe.minSegmentDurationMs,
        "canReplaceOriginal": loaded.canReplace,
        "mediaUrl": mediaUrl,
        "keyframesMs": keys,
      ]
    }
  }

  private func buildVideoRecipe(
    trimStartMs: Int64, trimEndMs: Int64, cutStartMs: Int64?, cutEndMs: Int64?,
    mute: Bool, rotateDeltaDegrees: Int
  ) -> EditRecipe {
    let keep: [VideoKeepSegment]
    if let cs = cutStartMs, let ce = cutEndMs, cs > trimStartMs, ce < trimEndMs, ce > cs {
      keep = [
        VideoKeepSegment(startMs: trimStartMs, endMs: cs),
        VideoKeepSegment(startMs: ce, endMs: trimEndMs),
      ]
    } else {
      keep = [VideoKeepSegment(startMs: trimStartMs, endMs: trimEndMs)]
    }
    return EditRecipe(
      kind: .video,
      rotate: rotateDeltaDegrees,
      video: VideoEditSpec(keep: keep, mute: mute))
  }

  private func handlePreviewVideoRemuxPlan(_ call: CapacitorPluginCall) {
    guard let raw = call.string("path") else {
      call.reject("Invalid path", code: "INVALID_ARGUMENT")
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
    let trimStart = call.int64("trimStartMs") ?? 0
    let trimEnd = call.int64("trimEndMs") ?? 0
    let cutStart = call.int64("cutStartMs")
    let cutEnd = call.int64("cutEndMs")
    let mute = call.bool("mute") ?? false
    let rot = call.int("rotateDeltaDegrees") ?? 0
    let recipe = buildVideoRecipe(
      trimStartMs: trimStart, trimEndMs: trimEnd, cutStartMs: cutStart, cutEndMs: cutEnd,
      mute: mute, rotateDeltaDegrees: rot)

    call.runTask { [weak self] in
      guard let self else { throw CancellationError() }
      let loaded = try await self.loadAvAsset(for: parsed)
      let dur = try await loaded.asset.load(.duration)
      let durationMs = Int64((CMTimeGetSeconds(dur) * 1000.0).rounded())
      let covered = await VideoEditEngine.extractCoveredKeyframes(
        asset: loaded.asset, recipe: recipe, durationMs: durationMs)
      let plan = EditPlanner.planVideo(
        recipe: recipe, durationMs: durationMs, keyframeMs: covered.keys,
        keysComplete: covered.complete)
      switch plan.mode {
      case .losslessPassthrough, .renderWithVideoComposition:
        return [
          "valid": true,
          "actualStartMs": plan.segments.first?.startMs ?? trimStart,
          "actualEndMs": plan.segments.last?.endMs ?? trimEnd,
          "keyframesAligned": plan.mode == .losslessPassthrough,
        ]
      case .noOp:
        return [
          "valid": false,
          "actualStartMs": trimStart,
          "actualEndMs": trimEnd,
          "keyframesAligned": true,
          "error": L10n.tr(.galleryErrNoEditsToApply),
        ]
      case .clipTooShort:
        return [
          "valid": false,
          "actualStartMs": trimStart,
          "actualEndMs": trimEnd,
          "keyframesAligned": false,
          "error": L10n.tr(.galleryEditClipTooShort),
        ]
      case .unsupported(let reason):
        return [
          "valid": false,
          "actualStartMs": trimStart,
          "actualEndMs": trimEnd,
          "keyframesAligned": false,
          "error": reason,
        ]
      }
    }
  }

  private func handleSaveVideoEdit(_ call: CapacitorPluginCall) {
    guard let raw = call.string("path") else {
      call.reject("Invalid path", code: "INVALID_ARGUMENT")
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
    let trimStart = call.int64("trimStartMs") ?? 0
    let trimEnd = call.int64("trimEndMs") ?? 0
    let cutStart = call.int64("cutStartMs")
    let cutEnd = call.int64("cutEndMs")
    let mute = call.bool("mute") ?? false
    let rot = call.int("rotateDeltaDegrees") ?? 0
    let replaceOriginal = call.bool("replaceOriginal") ?? false
    let recipe = buildVideoRecipe(
      trimStartMs: trimStart, trimEndMs: trimEnd, cutStartMs: cutStart, cutEndMs: cutEnd,
      mute: mute, rotateDeltaDegrees: rot)

    call.runTask { [weak self] in
      guard let self else { throw CancellationError() }
      let loaded = try await self.loadAvAsset(for: parsed)
      if let phAsset = loaded.phAsset {
        try await VideoEditEngine.saveToPhotoLibrary(
          asset: phAsset, avAsset: loaded.asset, recipe: recipe, saveCopy: !replaceOriginal)
        return ["message": L10n.tr(.save)]
      }
      guard let (fs, fsId, vPath) = loaded.vfsContext else {
        throw CapacitorPluginError("Storage unavailable", code: "UNAVAILABLE")
      }
      let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("mf-videdit-\(UUID().uuidString.prefix(8))", isDirectory: true)
      try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: tmpDir) }
      let ext = VfsPath.fileExtension(vPath) == "mp4" ? "mp4" : "mov"
      let outURL = tmpDir.appendingPathComponent("edited.\(ext)")
      _ = try await VideoEditEngine.export(avAsset: loaded.asset, recipe: recipe, outputURL: outURL)
      let targetPath: String
      let outName: String
      if replaceOriginal && !fs.isReadOnly(at: vPath) {
        targetPath = vPath
        outName = VfsPath.name(vPath)
      } else {
        let parent = VfsPath.parent(vPath)
        let stem = VfsPath.splitExtension(VfsPath.name(vPath)).base
        let existing = Set(((try? await fs.list(parent)) ?? []).map { $0.name.lowercased() })
        outName = VfsPath.uniqueName("\(stem)_edited.\(ext)") {
          existing.contains($0.lowercased())
        }
        targetPath = VfsPath.join(parent, outName)
      }
      let stream = try FileReadStream(url: outURL)
      try await fs.writeFile(targetPath, from: stream, expectedSize: nil, progress: nil)
      return [
        "savedPath": MiniFileCanonicalPath.format(fsId: fsId, path: targetPath),
        "fileName": outName,
        "message": L10n.fmt(.toastCreatedFmt, outName),
      ]
    }
  }

  // MARK: - Media Export, Save to Photos & Delete

  private func handlePrepareMediaForExport(_ call: CapacitorPluginCall) {
    guard let requestId = call.string("requestId"),
      let rawPaths = call.stringArray("paths"), !rawPaths.isEmpty
    else {
      call.reject("Missing requestId or paths", code: "INVALID_ARGUMENT")
      return
    }
    let formatRaw = (call.string("format") ?? "ORIGINAL").uppercased()
    let format: PhotoExportFormat = (formatRaw == "MOST_COMPATIBLE") ? .compatible : .original
    let removeLocation = call.bool("removeLocation") ?? false
    let includeLive = call.bool("includeLivePhotoVideo") ?? false
    let localRoot = appModel.localFS.rootURL

    for raw in rawPaths {
      if MiniFileFileAccessGuard.resolveOutboxFileURL(raw, appModel: appModel) != nil {
        continue
      }
      if MiniFileFileAccessGuard.isDisallowedRawFilePath(raw, appModel: appModel) {
        call.reject("Access denied for private path", code: "PERMISSION_DENIED")
        return
      }
      if let parsed = MiniFileCanonicalPath.parse(raw, localRootURL: localRoot),
        case .vfs(let fsId, let vPath) = parsed,
        let fs = appModel.fileSystem(fsId),
        !MiniFileFileAccessGuard.validateResolvedVfs(fs, path: vPath, appModel: appModel)
      {
        call.reject("Access denied for path outside allowed roots", code: "PERMISSION_DENIED")
        return
      }
    }

    activeRequests[requestId]?.cancel()
    let task = Task.detached(priority: .userInitiated) { [weak self] in
      guard let self else { return }
      do {
        var phAssets: [PHAsset] = []
        var nonPhotoPaths: [String] = []
        for raw in rawPaths {
          guard let parsed = MiniFileCanonicalPath.parse(raw, localRootURL: localRoot) else {
            continue
          }
          switch parsed {
          case .photoAsset(let id):
            if let asset = await MainActor.run(body: {
              PhotoLibrarySource.shared.asset(forLocalIdentifier: id)
            }) {
              phAssets.append(asset)
            }
          case .vfs:
            nonPhotoPaths.append(raw)
          }
        }
        var prepared: [String] = nonPhotoPaths
        var scratchDir: String? = nil
        if !phAssets.isEmpty {
          let opts = PhotoAssetExporter.Options(
            format: format, removeLocation: removeLocation, includeLivePhotoVideo: includeLive)
          let session = try await PhotoAssetExporter.export(assets: phAssets, options: opts) { p in
            self.notifyListeners(
              "mediaExportProgress",
              data: [
                "requestId": requestId,
                "processedItems": p.processedItems,
                "totalItems": p.totalItems,
                "currentItem": p.currentItem,
              ])
          }
          prepared.append(contentsOf: session.urls.map { "file://" + $0.path })
          scratchDir = "file://" + session.sessionDir.path
        }
        await MainActor.run { [weak self] in
          self?.activeRequests.removeValue(forKey: requestId)
          var out: [String: Any] = ["preparedPaths": prepared]
          if let scratchDir { out["scratchDir"] = scratchDir }
          call.resolve(out)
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

  private func handleSaveToPhotosLibrary(_ call: CapacitorPluginCall) {
    guard let requestId = call.string("requestId"),
      let rawPaths = call.stringArray("paths"), !rawPaths.isEmpty
    else {
      call.reject("Missing requestId or paths", code: "INVALID_ARGUMENT")
      return
    }
    var items: [VfsItem] = []
    for raw in rawPaths {
      if let stagedURL = MiniFileFileAccessGuard.resolveOutboxFileURL(raw, appModel: appModel) {
        let stagedFS = LocalFileSystem(
          id: "photos-staged", displayName: "Staged",
          rootURL: stagedURL.deletingLastPathComponent(), readOnly: true)
        items.append(VfsItem(fs: stagedFS, path: "/" + stagedURL.lastPathComponent))
        continue
      }
      if MiniFileFileAccessGuard.isDisallowedRawFilePath(raw, appModel: appModel) {
        call.reject("Access denied for private path", code: "PERMISSION_DENIED")
        return
      }
      guard let parsed = MiniFileCanonicalPath.parse(raw, localRootURL: appModel.localFS.rootURL),
        case .vfs(let fsId, let vPath) = parsed,
        let fs = appModel.fileSystem(fsId)
      else { continue }
      guard MiniFileFileAccessGuard.validateResolvedVfs(fs, path: vPath, appModel: appModel) else {
        call.reject("Access denied for path outside allowed roots", code: "PERMISSION_DENIED")
        return
      }
      items.append(VfsItem(fs: fs, path: vPath))
    }
    guard !items.isEmpty else {
      call.reject("No valid files to save to Photos", code: "INVALID_ARGUMENT")
      return
    }

    activeRequests[requestId]?.cancel()
    let task = Task.detached(priority: .userInitiated) { [weak self] in
      guard let self else { return }
      do {
        let res = try await PhotosImporter.importVfsItems(
          items,
          materialize: { try await AppModel.materialize($0) },
          progress: { p in
            self.notifyListeners(
              "photosImportProgress",
              data: [
                "requestId": requestId,
                "processedItems": p.processedItems,
                "totalItems": p.totalItems,
              ])
          })
        await MainActor.run { [weak self] in
          self?.activeRequests.removeValue(forKey: requestId)
          call.resolve(["savedCount": res.savedCount])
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

  private func handleDeleteMediaItems(_ call: CapacitorPluginCall) {
    guard let rawPaths = call.stringArray("paths"), !rawPaths.isEmpty else {
      call.reject("Missing paths", code: "INVALID_ARGUMENT")
      return
    }
    var photoIds: [String] = []
    var vfsItems: [VfsItem] = []
    for raw in rawPaths {
      if MiniFileFileAccessGuard.isDisallowedRawFilePath(raw, appModel: appModel) {
        call.reject("Access denied for private path", code: "PERMISSION_DENIED")
        return
      }
      guard let parsed = MiniFileCanonicalPath.parse(raw, localRootURL: appModel.localFS.rootURL)
      else { continue }
      switch parsed {
      case .photoAsset(let id): photoIds.append(id)
      case .vfs(let fsId, let vPath):
        if let fs = appModel.fileSystem(fsId) {
          guard MiniFileFileAccessGuard.validateResolvedVfs(fs, path: vPath, appModel: appModel)
          else {
            call.reject("Access denied for path outside allowed roots", code: "PERMISSION_DENIED")
            return
          }
          vfsItems.append(VfsItem(fs: fs, path: vPath))
        }
      }
    }

    call.runTask {
      var deleted = 0
      if !photoIds.isEmpty {
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: photoIds, options: nil)
        var assets: [PHAsset] = []
        fetched.enumerateObjects { asset, _, _ in assets.append(asset) }
        if !assets.isEmpty {
          try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(assets as NSFastEnumeration)
          }
          deleted += assets.count
        }
      }
      if !vfsItems.isEmpty {
        let res = await FileOperations.delete(vfsItems)
        deleted += res.succeeded
      }
      return ["deletedCount": deleted]
    }
  }
}
