import Foundation

/// Unified iCloud `VirtualFileSystem` mounting both:
/// - `/iCloud Drive` (read/write via `drivews` + `docws`)
/// - `/iCloud Photos` (strictly read-only: Personal Library `PrimarySync*`, Shared Library
///   `SharedSync-*`, and fail-soft Shared Albums `sharedstreams`).
public final class ICloudFileSystem: VirtualFileSystem, ICloudThumbnailProviding,
  @unchecked Sendable
{
  public let id: String
  public let displayName: String
  public let kind: VfsKind = .icloud
  public let isReadOnly = false

  public let session: ICloudSessionClient
  public let drive: ICloudDriveClient
  public let photos: ICloudPhotosClient
  public let sharedStreams: ICloudSharedStreamsClient

  private let lock = NSLock()
  // Drive folder path -> DriveItem cache
  private var driveByPath: [String: ICloudDriveItem] = [:]
  private var driveListedDirs: Set<String> = []

  // Photos path caches (albums, folders, buckets, photo items, shared albums)
  private var photoZoneByPath: [String: ICloudPhotoZone] = [:]
  private var photoAlbumByPath: [String: ICloudPhotoAlbum] = [:]
  private var photoFolderAncestorsByPath: [String: Set<String>] = [:]
  private var photoBucketByPath: [String: (album: ICloudPhotoAlbum, bucket: ICloudPhotoBucket)] =
    [:]
  private var photoItemByPath: [String: (item: ICloudPhotoItem, cacheKey: String)] = [:]
  private var photoPathsByCacheKey: [String: [String]] = [:]
  private var sharedAlbumByPath: [String: ICloudSharedStreamAlbum] = [:]
  private var sharedPhotoByPath: [String: ICloudSharedStreamPhoto] = [:]

  public init(
    account: ICloudAccountConfig,
    secretStore: ICloudSecretStore,
    transport: ICloudTransport = URLSessionICloudTransport(),
    hostPolicy: ICloudHostPolicy = .production,
    sharedStreamsStrategies: [ICloudSharedStreamsStrategy]? = nil,
    onAccountUpdated: (@Sendable (ICloudAccountConfig) -> Void)? = nil
  ) {
    self.id = "icloud:\(account.id)"
    self.displayName = account.displayTitle
    let session = ICloudSessionClient(
      account: account,
      secretStore: secretStore,
      transport: transport,
      hostPolicy: hostPolicy,
      onAccountUpdated: onAccountUpdated
    )
    self.session = session
    self.drive = ICloudDriveClient(session: session)
    self.photos = ICloudPhotosClient(session: session)
    self.sharedStreams = ICloudSharedStreamsClient(
      session: session, strategies: sharedStreamsStrategies)
    self.photos.setEvictionHandler { [weak self] evictedKey in
      self?.prunePhotoItems(forCacheKey: evictedKey)
    }
  }

  public init(
    id: String,
    displayName: String,
    session: ICloudSessionClient,
    drive: ICloudDriveClient? = nil,
    photos: ICloudPhotosClient? = nil,
    sharedStreams: ICloudSharedStreamsClient? = nil
  ) {
    self.id = id
    self.displayName = displayName
    self.session = session
    self.drive = drive ?? ICloudDriveClient(session: session)
    self.photos = photos ?? ICloudPhotosClient(session: session)
    self.sharedStreams = sharedStreams ?? ICloudSharedStreamsClient(session: session)
    self.photos.setEvictionHandler { [weak self] evictedKey in
      self?.prunePhotoItems(forCacheKey: evictedKey)
    }
  }

  // MARK: - Per-Path Read-Only Policy (N2 Protocol Requirement)

  public func isReadOnly(at path: String) -> Bool {
    let norm = VfsPath.normalize(path)
    if norm == ICloudVirtualPath.driveRoot || norm.hasPrefix(ICloudVirtualPath.driveRoot + "/") {
      return false
    }
    return true
  }

  private func isUnderDrive(_ path: String) -> Bool {
    let norm = VfsPath.normalize(path)
    return norm == ICloudVirtualPath.driveRoot || norm.hasPrefix(ICloudVirtualPath.driveRoot + "/")
  }

  private func isUnderPhotos(_ path: String) -> Bool {
    let norm = VfsPath.normalize(path)
    return norm == ICloudVirtualPath.photosRoot
      || norm.hasPrefix(ICloudVirtualPath.photosRoot + "/")
  }

  // MARK: - VirtualFileSystem: list & stat

  public func list(_ path: String) async throws -> [VfsNode] {
    let p = VfsPath.normalize(path)
    if p == "/" {
      return [
        VfsNode(
          path: ICloudVirtualPath.driveRoot, name: ICloudVirtualPath.driveName, isDirectory: true),
        VfsNode(
          path: ICloudVirtualPath.photosRoot, name: ICloudVirtualPath.photosName, isDirectory: true),
      ]
    }
    if isUnderDrive(p) {
      return try await listDrive(p)
    }
    if isUnderPhotos(p) {
      return try await listPhotos(p)
    }
    throw VfsError.notFound(p)
  }

  public func stat(_ path: String) async throws -> VfsNode {
    let p = VfsPath.normalize(path)
    if p == "/" {
      return VfsNode(path: "/", name: displayName, isDirectory: true)
    }
    if p == ICloudVirtualPath.driveRoot {
      return VfsNode(path: p, name: ICloudVirtualPath.driveName, isDirectory: true)
    }
    if p == ICloudVirtualPath.photosRoot {
      return VfsNode(path: p, name: ICloudVirtualPath.photosName, isDirectory: true)
    }
    if isUnderDrive(p) {
      let item = try await resolveDriveItem(p)
      return driveNode(path: p, item: item)
    }
    if isUnderPhotos(p) {
      return try await statPhotos(p)
    }
    throw VfsError.notFound(p)
  }

  // MARK: - VirtualFileSystem: Drive Mutations

  public func createDirectory(_ path: String) async throws {
    let p = VfsPath.normalize(path)
    guard !isReadOnly(at: p) else { throw VfsError.readOnly }
    if p == ICloudVirtualPath.driveRoot { throw VfsError.alreadyExists(p) }
    let name = VfsPath.name(p)
    guard ICloudNameSanitizer.isValidWriteName(name) else { throw VfsError.invalidName(name) }
    if await exists(p) { throw VfsError.alreadyExists(p) }

    let parentPath = VfsPath.parent(p)
    let parentItem = try await resolveDriveItem(parentPath)
    guard parentItem.isFolder else { throw VfsError.notADirectory(parentPath) }

    let created = try await drive.createFolder(parentDrivewsid: parentItem.drivewsid, name: name)
    lock.withLock { driveByPath[p] = created }
    invalidateDriveDirectory(parentPath)
  }

  public func delete(_ path: String) async throws {
    let p = VfsPath.normalize(path)
    if p == "/" || isUnderPhotos(p) { throw VfsError.readOnly }
    if p == ICloudVirtualPath.driveRoot {
      throw VfsError.accessDenied("cannot delete iCloud Drive root")
    }
    let item = try await resolveDriveItem(p)
    let parentPath = VfsPath.parent(p)
    let parentDrivewsid: String? =
      parentPath == ICloudVirtualPath.driveRoot
      ? ICloudDriveClient.rootDrivewsId
      : lock.withLock { driveByPath[parentPath]?.drivewsid }
    try await drive.moveItemToTrash(item: item, parentDrivewsid: parentDrivewsid)
    invalidateDriveDirectory(parentPath)
    invalidateDriveSubtree(p)
  }

  public func move(_ from: String, to: String) async throws {
    let src = VfsPath.normalize(from)
    let dst = VfsPath.normalize(to)

    // N9: Reject moves whose source is `/` or under `/iCloud Photos` up front!
    if src == "/" || isUnderPhotos(src) {
      throw VfsError.readOnly
    }
    if dst == "/" || isUnderPhotos(dst) {
      throw VfsError.readOnly
    }
    if src == ICloudVirtualPath.driveRoot || dst == ICloudVirtualPath.driveRoot {
      throw VfsError.accessDenied("cannot move iCloud Drive root")
    }
    if VfsPath.isStrictDescendant(dst, of: src) {
      throw VfsError.accessDenied("cannot move a folder into itself")
    }
    let newName = VfsPath.name(dst)
    guard ICloudNameSanitizer.isValidWriteName(newName) else {
      throw VfsError.invalidName(newName)
    }

    let item = try await resolveDriveItem(src)
    let srcParentPath = VfsPath.parent(src)
    let dstParentPath = VfsPath.parent(dst)

    if src.lowercased() != dst.lowercased(), await exists(dst) {
      throw VfsError.alreadyExists(dst)
    }

    var current = item
    if srcParentPath != dstParentPath {
      let dstParent = try await resolveDriveItem(dstParentPath)
      guard dstParent.isFolder else { throw VfsError.notADirectory(dstParentPath) }
      current = try await drive.moveItem(
        item: current, destinationParentDrivewsid: dstParent.drivewsid)
    }
    if newName != VfsPath.name(src) {
      current = try await drive.renameItem(item: current, newName: newName)
    }

    invalidateDriveDirectory(srcParentPath)
    invalidateDriveDirectory(dstParentPath)
    invalidateDriveSubtree(src)
    lock.withLock { driveByPath[dst] = current }
  }

  public func writeFile(
    _ path: String,
    from source: VfsReadStream,
    expectedSize: Int64?,
    progress: ByteProgress?
  ) async throws {
    let p = VfsPath.normalize(path)
    guard !isReadOnly(at: p) else {
      await source.close()
      throw VfsError.readOnly
    }
    if p == ICloudVirtualPath.driveRoot {
      await source.close()
      throw VfsError.isADirectory(p)
    }
    let name = VfsPath.name(p)
    guard ICloudNameSanitizer.isValidWriteName(name) else {
      await source.close()
      throw VfsError.invalidName(name)
    }

    let parentPath = VfsPath.parent(p)
    let parentItem: ICloudDriveItem
    let siblings: [(String, ICloudDriveItem)]
    do {
      parentItem = try await resolveDriveItem(parentPath)
      guard parentItem.isFolder else {
        await source.close()
        throw VfsError.notADirectory(parentPath)
      }
      // N8: Case-insensitive NFC collision check in parent listing.
      siblings = try await ensureDriveFolderListed(parentPath, parentItem: parentItem)
    } catch {
      await source.close()
      throw error
    }
    let targetNFC = name.precomposedStringWithCanonicalMapping.lowercased()
    let existingCollision = siblings.first {
      $0.0.precomposedStringWithCanonicalMapping.lowercased() == targetNFC
    }?.1
    if let existing = existingCollision, existing.isFolder {
      await source.close()
      throw VfsError.isADirectory(p)
    }

    let mime = MimeTypes.guess(name)
    // N3: Single-temp-file multipart framing on disk.
    let prepared = try await ICloudMultipartFileBuilder.build(
      from: source,
      filename: name,
      mimeType: mime,
      expectedSize: expectedSize,
      progress: progress
    )
    defer { try? FileManager.default.removeItem(at: prepared.fileURL) }

    do {
      let uploaded = try await drive.uploadFile(
        parentDrivewsid: parentItem.drivewsid,
        filename: name,
        mimeType: mime,
        prepared: prepared,
        existingItem: existingCollision
      )
      progress?(prepared.payloadSize)
      invalidateDriveDirectory(parentPath)
      lock.withLock { driveByPath[p] = uploaded }
    } catch ICloudError.emptyFileUnsupported {
      throw VfsError.unsupported(L10n.tr(.icloudEmptyFileUnsupported))
    }
  }

  // MARK: - VirtualFileSystem: openRead & storageUsage

  public func openRead(_ path: String, offset: Int64) async throws -> VfsReadStream {
    let p = VfsPath.normalize(path)
    if p == "/" || p == ICloudVirtualPath.driveRoot || p == ICloudVirtualPath.photosRoot {
      throw VfsError.isADirectory(p)
    }
    if isUnderDrive(p) {
      let item = try await resolveDriveItem(p)
      if item.isFolder { throw VfsError.isADirectory(p) }
      return try await drive.openDownloadStream(item: item, offset: offset)
    }
    if isUnderPhotos(p) {
      return try await openPhotosRead(p, offset: offset)
    }
    throw VfsError.notFound(p)
  }

  public func storageUsage() async -> StorageUsage? {
    await drive.storageUsage()
  }

  /// Bounds searches under `/iCloud Photos` so searching from `/` or `/iCloud Photos` never crawls
  /// tens of thousands of rank-bucketed photo slices into memory or issues unbounded CloudKit RPCs.
  public func search(_ root: String, query: String, limit: Int) async throws -> [VfsNode] {
    let normRoot = VfsPath.normalize(root)
    if isUnderDrive(normRoot) {
      return try await VfsSearch.breadthFirst(self, root: normRoot, query: query, limit: limit)
    }
    if isUnderPhotos(normRoot) {
      return try await boundedPhotosSearch(root: normRoot, query: query, limit: limit)
    }
    // Root "/": search Drive normally, then add bounded Photos results up to remaining limit.
    var results = try await VfsSearch.breadthFirst(
      self, root: ICloudVirtualPath.driveRoot, query: query, limit: limit)
    if results.count < limit {
      let remaining = limit - results.count
      let photoResults = try await boundedPhotosSearch(
        root: ICloudVirtualPath.photosRoot, query: query, limit: remaining)
      results.append(contentsOf: photoResults)
    }
    return results
  }

  private func boundedPhotosSearch(root: String, query: String, limit: Int) async throws
    -> [VfsNode]
  {
    guard limit > 0 else { return [] }
    let startedInBucket = lock.withLock { photoBucketByPath[root] != nil }
    var results: [VfsNode] = []
    var queue = [root]
    var visitedDirs = 0
    let maxPhotoDirs = 24

    while !queue.isEmpty && results.count < limit && visitedDirs < maxPhotoDirs {
      try Task.checkCancellation()
      let dir = queue.removeFirst()
      visitedDirs += 1
      guard let children = try? await list(dir) else { continue }
      for child in children {
        if VfsSearch.matches(child.name, query: query) {
          results.append(child)
          if results.count >= limit { break }
        }
        if child.isDirectory {
          // Do not crawl into large rank-range buckets unless the user explicitly searched inside
          // one.
          let isRankBucket = lock.withLock { photoBucketByPath[child.path] != nil }
          if !isRankBucket || startedInBucket {
            queue.append(child.path)
          }
        }
      }
    }
    return results
  }

  // MARK: - ICloudThumbnailProviding

  public func thumbnailData(for path: String, maxPixelSize: Int) async -> Data? {
    let p = VfsPath.normalize(path)
    guard isUnderPhotos(p) else { return nil }
    if let photoEntry = lock.withLock({ photoItemByPath[p] }) {
      return await photos.fetchThumbnailData(for: photoEntry.item)
    }
    if let sharedPhoto = lock.withLock({ sharedPhotoByPath[p] }) {
      return await sharedStreams.fetchThumbnailData(for: sharedPhoto)
    }
    try? await ensurePhotosPathResolved(p)
    if let photoEntry = lock.withLock({ photoItemByPath[p] }) {
      return await photos.fetchThumbnailData(for: photoEntry.item)
    }
    if let sharedPhoto = lock.withLock({ sharedPhotoByPath[p] }) {
      return await sharedStreams.fetchThumbnailData(for: sharedPhoto)
    }
    return nil
  }

  public func streamingMediaRequest(for path: String) async throws -> URLRequest? {
    let p = VfsPath.normalize(path)
    if isUnderDrive(p) {
      let item = try await resolveDriveItem(p)
      guard !item.isFolder else { return nil }
      let url = try await drive.downloadURL(for: item.drivewsid)
      // NEVER attach cookies to AVURLAsset; return URL + User-Agent only.
      var req = URLRequest(url: url)
      req.httpMethod = "GET"
      req.setValue(ICloudEndpoints.userAgent, forHTTPHeaderField: "User-Agent")
      return req
    }
    if isUnderPhotos(p) {
      if let photoEntry = lock.withLock({ photoItemByPath[p] }) {
        return try await photos.makeStreamingMediaRequest(for: photoEntry.item)
      }
      if let sharedPhoto = lock.withLock({ sharedPhotoByPath[p] }) {
        return try await sharedStreams.makeStreamingMediaRequest(for: sharedPhoto)
      }
      try await ensurePhotosPathResolved(p)
      if let photoEntry = lock.withLock({ photoItemByPath[p] }) {
        return try await photos.makeStreamingMediaRequest(for: photoEntry.item)
      }
      if let sharedPhoto = lock.withLock({ sharedPhotoByPath[p] }) {
        return try await sharedStreams.makeStreamingMediaRequest(for: sharedPhoto)
      }
    }
    return nil
  }

  public func sharedAlbumsSoftError() async -> String? {
    sharedStreams.lastSoftError
  }

  public func clearCaches() async {
    lock.withLock {
      driveByPath.removeAll()
      driveListedDirs.removeAll()
      photoZoneByPath.removeAll()
      photoAlbumByPath.removeAll()
      photoFolderAncestorsByPath.removeAll()
      photoBucketByPath.removeAll()
      sharedAlbumByPath.removeAll()
      sharedPhotoByPath.removeAll()
    }
    photos.clearAllCaches()
    sharedStreams.clearCaches()
  }

  /// Drops unpinned photo buckets, their path index entries, and shared-album asset caches under
  /// memory pressure.
  public func handleMemoryWarning() {
    photos.evictUnpinnedCaches()
    sharedStreams.evictAssetCaches()
    lock.withLock {
      sharedPhotoByPath.removeAll()
    }
  }

  public func indexedPhotoPathCountForTesting() -> Int {
    lock.withLock { photoItemByPath.count }
  }

  private func prunePhotoItems(forCacheKey cacheKey: String) {
    guard !cacheKey.isEmpty else { return }
    lock.withLock {
      guard let paths = photoPathsByCacheKey.removeValue(forKey: cacheKey) else { return }
      for path in paths {
        if photoItemByPath[path]?.cacheKey == cacheKey {
          photoItemByPath.removeValue(forKey: path)
        }
      }
    }
  }

  // MARK: - Drive Resolution & Cache Helpers

  private var driveRootItem: ICloudDriveItem {
    ICloudDriveItem(
      drivewsid: ICloudDriveClient.rootDrivewsId,
      docwsid: "root",
      zone: ICloudDriveClient.defaultZone,
      name: ICloudVirtualPath.driveName,
      type: "FOLDER"
    )
  }

  private func listDrive(_ path: String) async throws -> [VfsNode] {
    let dirItem = try await resolveDriveItem(path)
    guard dirItem.isFolder else { throw VfsError.notADirectory(path) }
    let rawChildren = try await drive.listFolder(drivewsid: dirItem.drivewsid)
    let recorded = recordDriveListing(dirPath: path, items: rawChildren)
    return recorded.map { driveNode(path: VfsPath.join(path, $0.0), item: $0.1) }
  }

  @discardableResult
  private func ensureDriveFolderListed(_ dirPath: String, parentItem: ICloudDriveItem) async throws
    -> [(String, ICloudDriveItem)]
  {
    let alreadyListed = lock.withLock { driveListedDirs.contains(dirPath) }
    if alreadyListed {
      return lock.withLock {
        let prefix = dirPath + "/"
        return driveByPath.compactMap { key, val -> (String, ICloudDriveItem)? in
          guard key.hasPrefix(prefix), VfsPath.parent(key) == dirPath else { return nil }
          return (VfsPath.name(key), val)
        }
      }
    }
    let raw = try await drive.listFolder(drivewsid: parentItem.drivewsid)
    return recordDriveListing(dirPath: dirPath, items: raw)
  }

  private func resolveDriveItem(_ path: String) async throws -> ICloudDriveItem {
    let p = VfsPath.normalize(path)
    if p == ICloudVirtualPath.driveRoot { return driveRootItem }
    if let hit = lock.withLock({ driveByPath[p] }) { return hit }

    let parentPath = VfsPath.parent(p)
    let parent = try await resolveDriveItem(parentPath)
    guard parent.isFolder else { throw VfsError.notADirectory(parentPath) }

    let raw = try await drive.listFolder(drivewsid: parent.drivewsid)
    _ = recordDriveListing(dirPath: parentPath, items: raw)

    if let hit = lock.withLock({ driveByPath[p] }) { return hit }
    // Case-insensitive NFC fallback lookup within the parent listing cache.
    let targetKey = VfsPath.name(p).precomposedStringWithCanonicalMapping.lowercased()
    if let ciHit = lock.withLock({ () -> ICloudDriveItem? in
      let prefix = parentPath + "/"
      for (key, val) in driveByPath where key.hasPrefix(prefix) && VfsPath.parent(key) == parentPath
      {
        if VfsPath.name(key).precomposedStringWithCanonicalMapping.lowercased() == targetKey {
          return val
        }
      }
      return nil
    }) {
      return ciHit
    }
    throw VfsError.notFound(p)
  }

  /// Assigns deterministic collision-free display names sorted stably by `drivewsid` (§3.1.1).
  @discardableResult
  private func recordDriveListing(dirPath: String, items: [ICloudDriveItem]) -> [(
    String, ICloudDriveItem
  )] {
    let sorted = items.sorted { $0.drivewsid < $1.drivewsid }
    var usedLower = Set<String>()
    var out: [(String, ICloudDriveItem)] = []
    out.reserveCapacity(sorted.count)

    for item in sorted {
      let baseDisplay = item.sanitizedDisplayName
      let key = baseDisplay.precomposedStringWithCanonicalMapping.lowercased()
      let uniqueName: String
      if !usedLower.contains(key) {
        uniqueName = baseDisplay
      } else {
        let (stem, ext) = item.isFolder ? (baseDisplay, "") : VfsPath.splitExtension(baseDisplay)
        var counter = 2
        var candidate = "\(stem) (\(counter))\(ext)"
        while usedLower.contains(candidate.precomposedStringWithCanonicalMapping.lowercased()) {
          counter += 1
          candidate = "\(stem) (\(counter))\(ext)"
        }
        uniqueName = candidate
      }
      usedLower.insert(uniqueName.precomposedStringWithCanonicalMapping.lowercased())
      out.append((uniqueName, item))
    }

    lock.withLock {
      let prefix = dirPath + "/"
      for key in Array(driveByPath.keys)
      where key.hasPrefix(prefix) && VfsPath.parent(key) == dirPath {
        driveByPath.removeValue(forKey: key)
      }
      for (name, item) in out {
        driveByPath[VfsPath.join(dirPath, name)] = item
      }
      driveListedDirs.insert(dirPath)
    }
    return out
  }

  private func invalidateDriveDirectory(_ dirPath: String) {
    _ = lock.withLock {
      driveListedDirs.remove(dirPath)
    }
  }

  private func invalidateDriveSubtree(_ path: String) {
    lock.withLock {
      driveByPath.removeValue(forKey: path)
      driveListedDirs.remove(path)
      let prefix = path + "/"
      for key in Array(driveByPath.keys) where key.hasPrefix(prefix) {
        driveByPath.removeValue(forKey: key)
      }
      driveListedDirs = driveListedDirs.filter { !$0.hasPrefix(prefix) }
    }
  }

  private func driveNode(path: String, item: ICloudDriveItem) -> VfsNode {
    VfsNode(
      path: path,
      name: VfsPath.name(path),
      isDirectory: item.isFolder,
      size: item.isFolder ? 0 : item.size,
      modified: item.dateModified ?? item.dateCreated,
      mimeType: item.isFolder ? nil : MimeTypes.guess(VfsPath.name(path)),
      remoteId: item.drivewsid
    )
  }

  // MARK: - Photos & Shared Streams Tree

  private func listPhotos(_ path: String) async throws -> [VfsNode] {
    if path == ICloudVirtualPath.photosRoot {
      return [
        VfsNode(
          path: ICloudVirtualPath.personalLibraryRoot,
          name: ICloudVirtualPath.personalLibraryName,
          isDirectory: true),
        VfsNode(
          path: ICloudVirtualPath.sharedLibraryRoot,
          name: ICloudVirtualPath.sharedLibraryName,
          isDirectory: true),
        VfsNode(
          path: ICloudVirtualPath.sharedAlbumsRoot,
          name: ICloudVirtualPath.sharedAlbumsName,
          isDirectory: true),
      ]
    }

    // Shared Albums subtree (strictly fail-soft)
    if path == ICloudVirtualPath.sharedAlbumsRoot {
      let albums = await sharedStreams.listAlbums()
      return recordSharedAlbums(albums)
    }
    if path.hasPrefix(ICloudVirtualPath.sharedAlbumsRoot + "/") {
      return try await listSharedAlbumSubtree(path)
    }

    // Personal Library subtree
    if path == ICloudVirtualPath.personalLibraryRoot {
      guard let zone = try await photos.primaryZone() else { return [] }
      lock.withLock { photoZoneByPath[path] = zone }
      let albums = try await photos.listAlbums(in: zone)
      return recordPhotoAlbums(albums, under: path)
    }

    // Shared Library subtree
    if path == ICloudVirtualPath.sharedLibraryRoot {
      let zones = try await photos.sharedLibraryZones()
      if zones.isEmpty { return [] }
      if zones.count == 1, let only = zones.first {
        lock.withLock { photoZoneByPath[path] = only }
        let albums = try await photos.listAlbums(in: only)
        return recordPhotoAlbums(albums, under: path)
      }
      var nodes: [VfsNode] = []
      for zone in zones {
        let seg = ICloudNameSanitizer.displaySegment(zone.zoneName, fallbackId: zone.zoneName)
        let childPath = VfsPath.join(path, seg)
        lock.withLock { photoZoneByPath[childPath] = zone }
        nodes.append(
          VfsNode(path: childPath, name: seg, isDirectory: true, remoteId: zone.zoneName))
      }
      return nodes
    }

    // Deeper inside Personal Library or Shared Library: ensure parent is resolved if cache cold.
    try await ensurePhotosPathResolved(path)

    if let zone = lock.withLock({ photoZoneByPath[path] }) {
      let albums = try await photos.listAlbums(in: zone)
      return recordPhotoAlbums(albums, under: path)
    }
    if let bucketEntry = lock.withLock({ photoBucketByPath[path] }) {
      if bucketEntry.bucket.isContinuation {
        let listing = try await photos.listContinuationBucket(
          album: bucketEntry.album, startRank: bucketEntry.bucket.startRank)
        return recordAlbumListing(listing, album: bucketEntry.album, at: path)
      }
      let cacheKey = photos.albumCacheKey(
        album: bucketEntry.album,
        startRank: bucketEntry.bucket.startRank,
        limit: bucketEntry.bucket.bucketLimit
      )
      let items = try await photos.listPhotosInRange(
        album: bucketEntry.album,
        startRank: bucketEntry.bucket.startRank,
        bucketLimit: bucketEntry.bucket.bucketLimit
      )
      return recordPhotoItems(items, cacheKey: cacheKey, under: path)
    }
    if let album = lock.withLock({ photoAlbumByPath[path] }) {
      if album.isFolder {
        let ancestors = lock.withLock { photoFolderAncestorsByPath[path] ?? [] }
        let children = try await photos.listFolderChildren(
          folder: album, visitedRecordNames: ancestors)
        var childAncestors = ancestors
        if let rec = album.recordName, !rec.isEmpty {
          childAncestors.insert(rec)
        }
        return recordPhotoAlbums(children, under: path, inheritedAncestors: childAncestors)
      }
      let listing = try await photos.listAlbumContents(album)
      return recordAlbumListing(listing, album: album, at: path)
    }
    if lock.withLock({ photoItemByPath[path] != nil }) {
      throw VfsError.notADirectory(path)
    }
    throw VfsError.notFound(path)
  }

  private func listSharedAlbumSubtree(_ path: String) async throws -> [VfsNode] {
    if lock.withLock({ sharedAlbumByPath[path] }) == nil {
      _ = try await listPhotos(ICloudVirtualPath.sharedAlbumsRoot)
    }
    if let album = lock.withLock({ sharedAlbumByPath[path] }) {
      let assets = await sharedStreams.listAssets(in: album)
      return recordSharedPhotos(assets, under: path)
    }
    if lock.withLock({ sharedPhotoByPath[path] != nil }) {
      throw VfsError.notADirectory(path)
    }
    throw VfsError.notFound(path)
  }

  private func statPhotos(_ path: String) async throws -> VfsNode {
    if path == ICloudVirtualPath.personalLibraryRoot {
      return VfsNode(path: path, name: ICloudVirtualPath.personalLibraryName, isDirectory: true)
    }
    if path == ICloudVirtualPath.sharedLibraryRoot {
      return VfsNode(path: path, name: ICloudVirtualPath.sharedLibraryName, isDirectory: true)
    }
    if path == ICloudVirtualPath.sharedAlbumsRoot {
      return VfsNode(path: path, name: ICloudVirtualPath.sharedAlbumsName, isDirectory: true)
    }

    try await ensurePhotosPathResolved(path)

    if let zone = lock.withLock({ photoZoneByPath[path] }) {
      return VfsNode(
        path: path, name: VfsPath.name(path), isDirectory: true, remoteId: zone.zoneName)
    }
    if let album = lock.withLock({ photoAlbumByPath[path] }) {
      return VfsNode(
        path: path, name: album.displayName, isDirectory: true,
        remoteId: album.recordName ?? album.objectType)
    }
    if let bucketEntry = lock.withLock({ photoBucketByPath[path] }) {
      return VfsNode(path: path, name: bucketEntry.bucket.name, isDirectory: true)
    }
    if let itemEntry = lock.withLock({ photoItemByPath[path] }) {
      return photoNode(path: path, item: itemEntry.item)
    }
    if let sharedAlbum = lock.withLock({ sharedAlbumByPath[path] }) {
      return VfsNode(
        path: path, name: sharedAlbum.displayName, isDirectory: true,
        remoteId: sharedAlbum.albumGuid)
    }
    if let sharedPhoto = lock.withLock({ sharedPhotoByPath[path] }) {
      return sharedPhotoNode(path: path, item: sharedPhoto)
    }
    throw VfsError.notFound(path)
  }

  private func openPhotosRead(_ path: String, offset: Int64) async throws -> VfsReadStream {
    try await ensurePhotosPathResolved(path)

    if let itemEntry = lock.withLock({ photoItemByPath[path] }) {
      return try await photos.openDownloadStream(
        for: itemEntry.item, offset: offset, cacheKeyToPin: itemEntry.cacheKey)
    }
    if let sharedPhoto = lock.withLock({ sharedPhotoByPath[path] }) {
      return try await sharedStreams.openDownloadStream(for: sharedPhoto, offset: offset)
    }
    if lock.withLock({
      photoZoneByPath[path] != nil || photoAlbumByPath[path] != nil
        || photoBucketByPath[path] != nil || sharedAlbumByPath[path] != nil
    }) {
      throw VfsError.isADirectory(path)
    }
    throw VfsError.notFound(path)
  }

  /// Ensures `path` is present in the photos path index by listing its parent chain on cold lookup.
  private func ensurePhotosPathResolved(_ path: String) async throws {
    let alreadyKnown: Bool = lock.withLock {
      photoZoneByPath[path] != nil || photoAlbumByPath[path] != nil
        || photoBucketByPath[path] != nil || photoItemByPath[path] != nil
        || sharedAlbumByPath[path] != nil || sharedPhotoByPath[path] != nil
    }
    if alreadyKnown { return }

    let parent = VfsPath.parent(path)
    guard parent != path && isUnderPhotos(parent) else { return }
    _ = try await listPhotos(parent)
  }

  private func recordPhotoAlbums(
    _ albums: [ICloudPhotoAlbum],
    under parentPath: String,
    inheritedAncestors: Set<String> = []
  ) -> [VfsNode] {
    var nodes: [VfsNode] = []
    lock.withLock {
      for album in albums {
        let childPath = VfsPath.join(parentPath, album.displayName)
        photoAlbumByPath[childPath] = album
        if album.isFolder {
          photoFolderAncestorsByPath[childPath] = inheritedAncestors
        }
        nodes.append(
          VfsNode(
            path: childPath,
            name: album.displayName,
            isDirectory: true,
            remoteId: album.recordName ?? album.objectType
          ))
      }
    }
    return nodes
  }

  private func recordAlbumListing(
    _ listing: ICloudAlbumListing, album: ICloudPhotoAlbum, at parentPath: String
  ) -> [VfsNode] {
    switch listing {
    case .buckets(let buckets):
      var nodes: [VfsNode] = []
      lock.withLock {
        for bucket in buckets {
          let childPath = VfsPath.join(parentPath, bucket.name)
          photoBucketByPath[childPath] = (album, bucket)
          nodes.append(VfsNode(path: childPath, name: bucket.name, isDirectory: true))
        }
      }
      return nodes
    case .photos(let items, let cacheKey):
      return recordPhotoItems(items, cacheKey: cacheKey, under: parentPath)
    }
  }

  private func recordPhotoItems(
    _ items: [ICloudPhotoItem], cacheKey: String, under parentPath: String
  ) -> [VfsNode] {
    var nodes: [VfsNode] = []
    nodes.reserveCapacity(items.count)
    lock.withLock {
      if !cacheKey.isEmpty, let oldPaths = photoPathsByCacheKey.removeValue(forKey: cacheKey) {
        for oldPath in oldPaths where photoItemByPath[oldPath]?.cacheKey == cacheKey {
          photoItemByPath.removeValue(forKey: oldPath)
        }
      }
      var newPaths: [String] = []
      newPaths.reserveCapacity(items.count)
      for item in items {
        let childPath = VfsPath.join(parentPath, item.displayName)
        photoItemByPath[childPath] = (item, cacheKey)
        newPaths.append(childPath)
        nodes.append(photoNode(path: childPath, item: item))
      }
      if !cacheKey.isEmpty && !newPaths.isEmpty {
        photoPathsByCacheKey[cacheKey] = newPaths
      }
    }
    return nodes
  }

  private func recordSharedAlbums(_ albums: [ICloudSharedStreamAlbum]) -> [VfsNode] {
    var nodes: [VfsNode] = []
    lock.withLock {
      for album in albums {
        let childPath = VfsPath.join(ICloudVirtualPath.sharedAlbumsRoot, album.displayName)
        sharedAlbumByPath[childPath] = album
        nodes.append(
          VfsNode(
            path: childPath,
            name: album.displayName,
            isDirectory: true,
            remoteId: album.albumGuid
          ))
      }
    }
    return nodes
  }

  private func recordSharedPhotos(_ items: [ICloudSharedStreamPhoto], under parentPath: String)
    -> [VfsNode]
  {
    var nodes: [VfsNode] = []
    lock.withLock {
      for item in items {
        let childPath = VfsPath.join(parentPath, item.displayName)
        sharedPhotoByPath[childPath] = item
        nodes.append(sharedPhotoNode(path: childPath, item: item))
      }
    }
    return nodes
  }

  private func photoNode(path: String, item: ICloudPhotoItem) -> VfsNode {
    VfsNode(
      path: path,
      name: item.displayName,
      isDirectory: false,
      size: item.size,
      modified: item.assetDate ?? item.addedDate,
      mimeType: item.mimeType ?? MimeTypes.guess(item.displayName),
      remoteId: item.recordName
    )
  }

  private func sharedPhotoNode(path: String, item: ICloudSharedStreamPhoto) -> VfsNode {
    VfsNode(
      path: path,
      name: item.displayName,
      isDirectory: false,
      size: item.size,
      modified: item.dateCreated,
      mimeType: MimeTypes.guess(item.displayName),
      remoteId: item.photoGuid
    )
  }
}
