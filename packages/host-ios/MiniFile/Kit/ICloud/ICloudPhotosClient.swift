import Foundation

// MARK: - CloudKit Photos Models

public struct ICloudPhotoZone: Equatable, Hashable, Sendable {
  public let zoneName: String
  public let area: String  // "private" or "shared"
  public let ownerRecordName: String?
  public let zoneType: String?

  public init(
    zoneName: String, area: String, ownerRecordName: String? = nil, zoneType: String? = nil
  ) {
    self.zoneName = zoneName
    self.area = area
    self.ownerRecordName = ownerRecordName
    self.zoneType = zoneType
  }

  public var isSharedLibrary: Bool { zoneName.hasPrefix("SharedSync") }
  public var isPrimaryLibrary: Bool { zoneName.hasPrefix("PrimarySync") }

  public func zoneIDDict() -> [String: Any] {
    var d: [String: Any] = ["zoneName": zoneName]
    if let owner = ownerRecordName, !owner.isEmpty { d["ownerRecordName"] = owner }
    if let zt = zoneType, !zt.isEmpty { d["zoneType"] = zt }
    return d
  }
}

public struct ICloudPhotoFilter: Equatable, Hashable, Sendable {
  public let fieldName: String
  public let comparator: String
  public let valueType: String
  public let value: String

  public init(fieldName: String, comparator: String, valueType: String, value: String) {
    self.fieldName = fieldName
    self.comparator = comparator
    self.valueType = valueType
    self.value = value
  }

  public func toJSON() -> [String: Any] {
    [
      "fieldName": fieldName,
      "comparator": comparator,
      "fieldValue": ["type": valueType, "value": value],
    ]
  }
}

public struct ICloudPhotoAlbum: Equatable, Hashable, Sendable {
  public let displayName: String
  public let objectType: String
  public let listType: String
  public let direction: String
  public let filters: [ICloudPhotoFilter]
  public let recordName: String?
  public let isFolder: Bool
  public let isSmart: Bool
  public let zone: ICloudPhotoZone
  public var itemCount: Int64?

  public init(
    displayName: String,
    objectType: String = "",
    listType: String = "",
    direction: String = "ASCENDING",
    filters: [ICloudPhotoFilter] = [],
    recordName: String? = nil,
    isFolder: Bool = false,
    isSmart: Bool = false,
    zone: ICloudPhotoZone,
    itemCount: Int64? = nil
  ) {
    self.displayName = displayName
    self.objectType = objectType
    self.listType = listType
    self.direction = direction
    self.filters = filters
    self.recordName = recordName
    self.isFolder = isFolder
    self.isSmart = isSmart
    self.zone = zone
    self.itemCount = itemCount
  }
}

public struct ICloudPhotoBucket: Equatable, Hashable, Sendable {
  public let name: String
  public let startRank: Int
  public let bucketLimit: Int
  public let isContinuation: Bool

  public init(name: String, startRank: Int, bucketLimit: Int, isContinuation: Bool = false) {
    self.name = name
    self.startRank = startRank
    self.bucketLimit = bucketLimit
    self.isContinuation = isContinuation
  }
}

public struct ICloudPhotoItem: Equatable, Hashable, Sendable {
  public var displayName: String
  public let recordName: String  // CPLMaster or CPLAsset recordName for download records/lookup
  public let resourceKey: String  // e.g. "resOriginalRes", "resOriginalVidComplRes", "resJPEGFullRes"
  public let size: Int64
  public let assetDate: Date?
  public let addedDate: Date?
  public let width: Int
  public let height: Int
  public let isFavorite: Bool
  public let isHidden: Bool
  public let zone: ICloudPhotoZone  // authoritative zone + area for fresh records/lookup
  public let thumbnailURL: String?
  public let previewURL: String?
  public let initialDownloadURL: String?
  public let mimeType: String?
  public let masterRecordName: String?
  public let assetRecordName: String?

  public init(
    displayName: String,
    recordName: String,
    resourceKey: String,
    size: Int64,
    assetDate: Date?,
    addedDate: Date?,
    width: Int,
    height: Int,
    isFavorite: Bool,
    isHidden: Bool,
    zone: ICloudPhotoZone,
    thumbnailURL: String?,
    previewURL: String?,
    initialDownloadURL: String?,
    mimeType: String?,
    masterRecordName: String? = nil,
    assetRecordName: String? = nil
  ) {
    self.displayName = displayName
    self.recordName = recordName
    self.resourceKey = resourceKey
    self.size = size
    self.assetDate = assetDate
    self.addedDate = addedDate
    self.width = width
    self.height = height
    self.isFavorite = isFavorite
    self.isHidden = isHidden
    self.zone = zone
    self.thumbnailURL = thumbnailURL
    self.previewURL = previewURL
    self.initialDownloadURL = initialDownloadURL
    self.mimeType = mimeType
    self.masterRecordName = masterRecordName
    self.assetRecordName = assetRecordName
  }
}

public enum ICloudAlbumListing: Sendable {
  case buckets([ICloudPhotoBucket])
  case photos([ICloudPhotoItem], cacheKey: String)
}

/// Wire client for iCloud Photos (`ckdatabasews`) supporting `PrimarySync*`, `SharedSync-*`
/// (private + shared areas), smart & user albums/folders, count-first `BUCKET_SIZE = 1000` rank
/// bucketing + continuation buckets (R3), cross-page `CPLMaster` carry-over (R2), ref-counted
/// pinned LRU cache, fail-soft sparse private record resolution (§2.6.5), thumbnails, and fresh
/// `records/lookup` full-res downloads.
public final class ICloudPhotosClient: @unchecked Sendable {
  public static let bucketSize = 1000
  public static let pageRecordsLimit = 200
  public static let pageAssetStride = 100
  public static let maxCachedBuckets = 12
  public static let maxParallelPageWorkers = 4

  private static let rootFolderRecord = "----Root-Folder----"
  private static let projectRootFolderRecord = "----Project-Root-Folder----"
  private static let adjustSloMo = "com.apple.video.slomo"

  public static let utiExtensions: [String: String] = [
    "public.jpeg": ".jpg",
    "public.png": ".png",
    "public.heic": ".heic",
    "public.heif": ".heif",
    "public.tiff": ".tiff",
    "public.mpeg-4": ".mp4",
    "com.apple.quicktime-movie": ".mov",
    "com.compuserve.gif": ".gif",
    "com.adobe.raw-image": ".dng",
    "com.canon.cr2-raw-image": ".cr2",
    "com.canon.cr3-raw-image": ".cr3",
    "com.nikon.raw-image": ".nef",
    "com.sony.arw-raw-image": ".arw",
    "public.avif": ".avif",
    "org.webmproject.webp": ".webp",
    "public.mpeg-2-video": ".m2v",
    "com.apple.m4v-video": ".m4v",
    "public.avi": ".avi",
    "public.mp3": ".mp3",
    "com.apple.m4a-audio": ".m4a",
    "public.image": ".heic",
    "com.fuji.raw-image": ".raf",
    "com.panasonic.rw2-raw-image": ".rw2",
    "com.olympus.raw-image": ".orf",
    "com.pentax.raw-image": ".pef",
    "com.nikon.nrw-raw-image": ".nrw",
    "com.canon.crw-raw-image": ".crw",
  ]

  public static let desiredKeys: [String] = [
    "filenameEnc", "itemType", "assetDate", "addedDate", "masterRef",
    "isFavorite", "isHidden", "isDeleted", "duration", "orientation",
    "assetSubtype", "assetSubtypeV2", "burstId", "adjustmentRenderType", "adjustmentType",
    "resOriginalRes", "resOriginalWidth", "resOriginalHeight", "resOriginalFileType",
    "resOriginalVidComplRes", "resOriginalAltRes", "resOriginalAltFileType",
    "resJPEGFullRes", "resJPEGFullFileType", "resVidFullRes", "resVidFullFileType",
    "resJPEGThumbRes", "resJPEGMedRes", "resVidSmallRes", "resVidMedRes",
    "isSparsePrivateRecord", "linkedShareRecordName", "linkedShareZoneName", "linkedShareZoneOwner",
  ]

  public let session: ICloudSessionClient
  private let retryBaseDelayNanos: UInt64

  private let lock = NSLock()
  private var discoveredZones: [ICloudPhotoZone]?
  private var albumsByZone: [String: [ICloudPhotoAlbum]] = [:]
  private var folderChildrenCache: [String: [ICloudPhotoAlbum]] = [:]

  // Bounded LRU cache of loaded photo buckets/albums with ref-counted pinning (B5).
  private var photoCache: [String: [ICloudPhotoItem]] = [:]
  private var cacheOrder: [String] = []
  private var cachePins: [String: Int] = [:]
  private var evictionHandler: (@Sendable (String) -> Void)?

  public init(session: ICloudSessionClient, retryBaseDelayNanos: UInt64 = 150_000_000) {
    self.session = session
    self.retryBaseDelayNanos = retryBaseDelayNanos
  }

  // MARK: - Cache Pinning & Invalidation

  public func setEvictionHandler(_ handler: (@Sendable (String) -> Void)?) {
    lock.withLock { evictionHandler = handler }
  }

  public func pinCache(key: String) {
    guard !key.isEmpty else { return }
    lock.withLock {
      cachePins[key, default: 0] += 1
      touchLRUOrderLocked(key)
    }
  }

  public func unpinCache(key: String) {
    guard !key.isEmpty else { return }
    let (evicted, handler): ([String], (@Sendable (String) -> Void)?) = lock.withLock {
      let next = (cachePins[key] ?? 0) - 1
      if next <= 0 {
        cachePins.removeValue(forKey: key)
      } else {
        cachePins[key] = next
      }
      return (evictIfNeededLocked(), evictionHandler)
    }
    notifyEvictions(evicted, handler: handler)
  }

  public func cachedPhotos(forKey key: String) -> [ICloudPhotoItem]? {
    lock.withLock {
      guard let hit = photoCache[key] else { return nil }
      touchLRUOrderLocked(key)
      return hit
    }
  }

  public func storeCachedPhotos(_ items: [ICloudPhotoItem], forKey key: String) {
    let (evicted, handler): ([String], (@Sendable (String) -> Void)?) = lock.withLock {
      photoCache[key] = items
      touchLRUOrderLocked(key)
      return (evictIfNeededLocked(), evictionHandler)
    }
    notifyEvictions(evicted, handler: handler)
  }

  public func cachedBucketCountForTesting() -> Int {
    lock.withLock { photoCache.count }
  }

  /// Clears unpinned cache entries (e.g. on memory warning) without disturbing active
  /// transfers/streams.
  public func evictUnpinnedCaches() {
    let (evicted, handler): ([String], (@Sendable (String) -> Void)?) = lock.withLock {
      folderChildrenCache.removeAll()
      let unpinned = photoCache.keys.filter { (cachePins[$0] ?? 0) == 0 }
      for k in unpinned {
        photoCache.removeValue(forKey: k)
        cacheOrder.removeAll { $0 == k }
      }
      return (unpinned, evictionHandler)
    }
    notifyEvictions(evicted, handler: handler)
  }

  public func clearAllCaches() {
    let (evicted, handler): ([String], (@Sendable (String) -> Void)?) = lock.withLock {
      discoveredZones = nil
      albumsByZone.removeAll()
      folderChildrenCache.removeAll()
      let unpinned = photoCache.keys.filter { (cachePins[$0] ?? 0) == 0 }
      for k in unpinned {
        photoCache.removeValue(forKey: k)
        cacheOrder.removeAll { $0 == k }
      }
      return (unpinned, evictionHandler)
    }
    notifyEvictions(evicted, handler: handler)
  }

  private func touchLRUOrderLocked(_ key: String) {
    cacheOrder.removeAll { $0 == key }
    cacheOrder.append(key)
  }

  private func evictIfNeededLocked() -> [String] {
    var evicted: [String] = []
    while photoCache.count > Self.maxCachedBuckets {
      guard let victim = cacheOrder.first(where: { (cachePins[$0] ?? 0) == 0 }) else {
        break  // All cached entries are actively pinned.
      }
      photoCache.removeValue(forKey: victim)
      cacheOrder.removeAll { $0 == victim }
      evicted.append(victim)
    }
    return evicted
  }

  private func notifyEvictions(_ keys: [String], handler: (@Sendable (String) -> Void)?) {
    guard let handler = handler, !keys.isEmpty else { return }
    for key in keys {
      handler(key)
    }
  }

  // MARK: - CloudKit Transport Helper

  private func photosEndpointBase() throws -> String {
    guard let ws = session.webservice(for: "ckdatabasews"),
      !ws.url.isEmpty,
      ws.status.isEmpty || ws.status == "active"
    else {
      throw ICloudError.serviceUnavailable("ckdatabasews")
    }
    let trimmed = ws.url.hasSuffix("/") ? String(ws.url.dropLast()) : ws.url
    return "\(trimmed)/database/1/com.apple.photos.cloud/production"
  }

  private func ckRequest(area: String, endpoint: String, body: [String: Any]) async throws -> Data {
    try await session.ensureWebservicesLoaded()
    let bodyData = try JSONSerialization.data(withJSONObject: body)
    return try await ICloudRetryPolicy.runIdempotent(baseDelayNanoseconds: retryBaseDelayNanos) {
      let (data, resp) = try await self.session.sendAuthorized(pcsService: .photos) {
        let base = try self.photosEndpointBase()
        guard
          let url = URL(
            string: "\(base)/\(area)/\(endpoint)?remapEnums=true&getCurrentSyncToken=true")
        else {
          throw ICloudError.badResponse("invalid CloudKit URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        for (k, v) in self.session.commonHeaders(
          for: url, includeCookies: true, contentType: "text/plain")
        {
          req.setValue(v, forHTTPHeaderField: k)
        }
        req.httpBody = bodyData
        return req
      }
      guard (200..<300).contains(resp.statusCode) else {
        let serverCode =
          ((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["serverErrorCode"]
            as? String) ?? ""
        DiagnosticLog.shared.breadcrumb(
          "ICLOUD",
          "ck_http area=\(area) endpoint=\(endpoint) status=\(resp.statusCode) code=\(serverCode)"
        )
        // Internal detail only for isSharedAlbumIndexError / isZoneNotFoundError; never rendered by
        // errorDescription.
        let snippet = String(decoding: data.prefix(256), as: UTF8.self)
        throw ICloudError.http(status: resp.statusCode, message: snippet)
      }
      return data
    }
  }

  // MARK: - 2.6.1 Zone Discovery (`PrimarySync*` + `SharedSync-*`, ignoring `CMM-*`)

  public func discoverZones(forceRefresh: Bool = false) async throws -> [ICloudPhotoZone] {
    if !forceRefresh, let cached = lock.withLock({ discoveredZones }) {
      return cached
    }

    var byName: [String: ICloudPhotoZone] = [:]
    var order: [String] = []

    for area in ["private", "shared"] {
      var zones: [ICloudPhotoZone] = []
      do {
        zones = try await fetchZones(area: area, endpoint: "changes/database")
        if zones.isEmpty {
          zones = (try? await fetchZones(area: area, endpoint: "zones/list")) ?? []
        }
      } catch {
        if area == "shared" {
          continue  // Accounts without an invited shared library fail here; ignore cleanly.
        }
        // Fallback to zones/list on private before surfacing error.
        zones = try await fetchZones(area: area, endpoint: "zones/list")
      }
      for z in zones {
        // Ignore CMM-* shared album CloudKit zones and any non-photo zones.
        guard z.isPrimaryLibrary || z.isSharedLibrary else { continue }
        // Private takes precedence over shared when deduplicating by zoneName.
        if byName[z.zoneName] == nil {
          byName[z.zoneName] = z
          order.append(z.zoneName)
        }
      }
    }

    let resolved = order.compactMap { byName[$0] }
    lock.withLock { discoveredZones = resolved }
    return resolved
  }

  private func fetchZones(area: String, endpoint: String) async throws -> [ICloudPhotoZone] {
    let data = try await ckRequest(area: area, endpoint: endpoint, body: [:])
    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let rawZones = obj["zones"] as? [[String: Any]]
    else { return [] }

    var out: [ICloudPhotoZone] = []
    for raw in rawZones {
      if (raw["deleted"] as? Bool) == true { continue }
      if let errCode = raw["serverErrorCode"] as? String, !errCode.isEmpty { continue }
      guard let zid = raw["zoneID"] as? [String: Any],
        let name = zid["zoneName"] as? String, !name.isEmpty
      else { continue }
      let owner = zid["ownerRecordName"] as? String
      let zoneType = zid["zoneType"] as? String
      out.append(
        ICloudPhotoZone(zoneName: name, area: area, ownerRecordName: owner, zoneType: zoneType))
    }
    return out
  }

  public func primaryZone(forceRefresh: Bool = false) async throws -> ICloudPhotoZone? {
    let zones = try await discoverZones(forceRefresh: forceRefresh)
    if let exact = zones.first(where: { $0.zoneName == "PrimarySync" }) {
      return exact
    }
    return zones.first(where: { $0.zoneName.hasPrefix("PrimarySync") })
  }

  public func sharedLibraryZones(forceRefresh: Bool = false) async throws -> [ICloudPhotoZone] {
    let zones = try await discoverZones(forceRefresh: forceRefresh)
    return zones.filter { $0.isSharedLibrary }
  }

  // MARK: - 2.6.2 Smart Albums & User Albums

  public static func coreSmartAlbums(for zone: ICloudPhotoZone) -> [ICloudPhotoAlbum] {
    [
      ICloudPhotoAlbum(
        displayName: "All Photos",
        objectType: "CPLAssetByAssetDateWithoutHiddenOrDeleted",
        listType: "CPLAssetAndMasterByAssetDateWithoutHiddenOrDeleted",
        direction: "ASCENDING",
        filters: [],
        isSmart: true,
        zone: zone
      ),
      ICloudPhotoAlbum(
        displayName: "Favorites",
        objectType: "CPLAssetInSmartAlbumByAssetDate:Favorite",
        listType: "CPLAssetAndMasterInSmartAlbumByAssetDate",
        direction: "ASCENDING",
        filters: [
          ICloudPhotoFilter(
            fieldName: "smartAlbum", comparator: "EQUALS", valueType: "STRING", value: "FAVORITE")
        ],
        isSmart: true,
        zone: zone
      ),
      ICloudPhotoAlbum(
        displayName: "Videos",
        objectType: "CPLAssetInSmartAlbumByAssetDate:Video",
        listType: "CPLAssetAndMasterInSmartAlbumByAssetDate",
        direction: "ASCENDING",
        filters: [
          ICloudPhotoFilter(
            fieldName: "smartAlbum", comparator: "EQUALS", valueType: "STRING", value: "VIDEO")
        ],
        isSmart: true,
        zone: zone
      ),
      ICloudPhotoAlbum(
        displayName: "Screenshots",
        objectType: "CPLAssetInSmartAlbumByAssetDate:Screenshot",
        listType: "CPLAssetAndMasterInSmartAlbumByAssetDate",
        direction: "ASCENDING",
        filters: [
          ICloudPhotoFilter(
            fieldName: "smartAlbum", comparator: "EQUALS", valueType: "STRING", value: "SCREENSHOT")
        ],
        isSmart: true,
        zone: zone
      ),
    ]
  }

  public func listAlbums(in zone: ICloudPhotoZone, forceRefresh: Bool = false) async throws
    -> [ICloudPhotoAlbum]
  {
    if !forceRefresh, let cached = lock.withLock({ albumsByZone[zone.zoneName] }) {
      return cached
    }

    var albums = Self.coreSmartAlbums(for: zone)
    let smartNames = Set(albums.map { $0.displayName.lowercased() })

    // User albums: skipped on area == "shared", and fail-soft to smart albums if SharedSync-*
    // returns 400 BAD_REQUEST / "Index has invalid data".
    if zone.area == "private" {
      do {
        let userRecords = try await fetchUserAlbumRecords(in: zone, parentId: nil)
        // Top-level albums are those with no parentId or root folder parentId.
        let topLevel = userRecords.filter { rec in
          guard let pid = rec.parentId, !pid.isEmpty else { return true }
          return pid == Self.rootFolderRecord || pid == Self.projectRootFolderRecord
        }
        let userAlbums = buildDeduplicatedUserAlbums(
          from: topLevel, in: zone, smartNames: smartNames)
        albums.append(contentsOf: userAlbums)
      } catch let err as ICloudError {
        if zone.isSharedLibrary && isSharedAlbumIndexError(err) {
          // Expected on SharedSync-* zones: keep smart albums.
        } else if zone.zoneName == "PrimarySync" && isZoneNotFoundError(err) {
          // Moved primary zone fallback (e.g. PrimarySync1).
          if let moved = try await primaryZone(forceRefresh: true), moved.zoneName != zone.zoneName
          {
            return try await listAlbums(in: moved, forceRefresh: true)
          }
          throw err
        } else {
          throw err
        }
      }
    }

    // Batch fetch album counts via HyperionIndexCountLookup (best-effort).
    if let counts = try? await fetchBatchCounts(for: albums, in: zone) {
      for idx in albums.indices {
        if let c = counts[albums[idx].objectType] {
          albums[idx].itemCount = c
        }
      }
    }

    lock.withLock { albumsByZone[zone.zoneName] = albums }
    return albums
  }

  public func listFolderChildren(
    folder: ICloudPhotoAlbum, visitedRecordNames: Set<String> = []
  ) async throws -> [ICloudPhotoAlbum] {
    guard let folderId = folder.recordName, !folderId.isEmpty else { return [] }
    if visitedRecordNames.contains(folderId) { return [] }
    let nextVisited = visitedRecordNames.union([folderId])

    let cacheKey = "\(folder.zone.zoneName)::\(folderId)"
    if let cached = lock.withLock({ folderChildrenCache[cacheKey] }) {
      return cached.filter {
        !($0.isFolder && $0.recordName.map { nextVisited.contains($0) } == true)
      }
    }

    let records = try await fetchUserAlbumRecords(in: folder.zone, parentId: folderId)
    var children = buildDeduplicatedUserAlbums(from: records, in: folder.zone, smartNames: [])
    if let counts = try? await fetchBatchCounts(for: children, in: folder.zone) {
      for idx in children.indices {
        if let c = counts[children[idx].objectType] {
          children[idx].itemCount = c
        }
      }
    }
    lock.withLock { folderChildrenCache[cacheKey] = children }
    return children.filter {
      !($0.isFolder && $0.recordName.map { nextVisited.contains($0) } == true)
    }
  }

  private struct RawAlbumRecord {
    let recordName: String
    let decodedName: String
    let isFolder: Bool
    let parentId: String?
  }

  private func fetchUserAlbumRecords(in zone: ICloudPhotoZone, parentId: String?) async throws
    -> [RawAlbumRecord]
  {
    var results: [RawAlbumRecord] = []
    var marker: String? = nil
    var seenMarkers = Set<String>()

    while true {
      try Task.checkCancellation()
      var queryDict: [String: Any] = ["recordType": "CPLAlbumByPositionLive"]
      if let pid = parentId {
        queryDict["filterBy"] = [
          [
            "fieldName": "parentId",
            "comparator": "EQUALS",
            "fieldValue": ["type": "STRING", "value": pid],
          ]
        ]
      }
      var body: [String: Any] = [
        "query": queryDict,
        "zoneID": zone.zoneIDDict(),
        "desiredKeys": ["albumNameEnc", "albumType", "parentId", "isDeleted"],
      ]
      if let m = marker, !m.isEmpty {
        body["continuationMarker"] = m
      }

      let data = try await ckRequest(area: zone.area, endpoint: "records/query", body: body)
      guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { break }
      let records = obj["records"] as? [[String: Any]] ?? []
      for rec in records {
        guard let recName = rec["recordName"] as? String, !recName.isEmpty else { continue }
        if recName == Self.rootFolderRecord || recName == Self.projectRootFolderRecord { continue }
        let fields = rec["fields"] as? [String: Any] ?? [:]
        if parseCKBool(fields["isDeleted"]) == true { continue }
        guard let nameEncDict = fields["albumNameEnc"] as? [String: Any],
          let rawEncoded = nameEncDict["value"] as? String, !rawEncoded.isEmpty
        else { continue }

        let decodedStr: String
        if (nameEncDict["type"] as? String) == "STRING" {
          decodedStr = rawEncoded
        } else if let decodedData = Data(base64Encoded: rawEncoded) {
          decodedStr = String(decoding: decodedData, as: UTF8.self)
        } else {
          continue
        }
        let sanitized = ICloudNameSanitizer.displaySegment(decodedStr, fallbackId: recName)
        let albumType = parseCKInt(fields["albumType"]) ?? 0
        let pid = parseCKString(fields["parentId"])
        results.append(
          RawAlbumRecord(
            recordName: recName,
            decodedName: sanitized,
            isFolder: albumType == 3,
            parentId: pid
          ))
      }

      guard let nextMarker = obj["continuationMarker"] as? String,
        !nextMarker.isEmpty,
        !seenMarkers.contains(nextMarker)
      else { break }
      seenMarkers.insert(nextMarker)
      marker = nextMarker
    }
    return results
  }

  private func buildDeduplicatedUserAlbums(
    from records: [RawAlbumRecord], in zone: ICloudPhotoZone, smartNames: Set<String>
  ) -> [ICloudPhotoAlbum] {
    // First handle smart-album shadow collisions: append " (Album)".
    let preNames: [String] = records.map { rec in
      if !rec.isFolder && smartNames.contains(rec.decodedName.lowercased()) {
        return "\(rec.decodedName) (Album)"
      }
      return rec.decodedName
    }

    // Count sibling collisions case-insensitively (NFC).
    var counts: [String: Int] = [:]
    for name in preNames {
      counts[name.precomposedStringWithCanonicalMapping.lowercased(), default: 0] += 1
    }

    var out: [ICloudPhotoAlbum] = []
    out.reserveCapacity(records.count)
    for (idx, rec) in records.enumerated() {
      let baseName = preNames[idx]
      let key = baseName.precomposedStringWithCanonicalMapping.lowercased()
      let finalName: String
      if (counts[key] ?? 0) > 1 {
        let shortId = String(rec.recordName.prefix(6))
        finalName = "\(baseName) (\(shortId))"
      } else {
        finalName = baseName
      }
      if rec.isFolder {
        out.append(
          ICloudPhotoAlbum(
            displayName: finalName,
            recordName: rec.recordName,
            isFolder: true,
            isSmart: false,
            zone: zone
          ))
      } else {
        out.append(
          ICloudPhotoAlbum(
            displayName: finalName,
            objectType: "CPLContainerRelationNotDeletedByAssetDate:\(rec.recordName)",
            listType: "CPLContainerRelationLiveByAssetDate",
            direction: "ASCENDING",
            filters: [
              ICloudPhotoFilter(
                fieldName: "parentId",
                comparator: "EQUALS",
                valueType: "STRING",
                value: rec.recordName
              )
            ],
            recordName: rec.recordName,
            isFolder: false,
            isSmart: false,
            zone: zone
          ))
      }
    }
    return out
  }

  // MARK: - 2.6.3 Count-First, Adaptive Rank-Range Buckets & Continuation Buckets (B5 + R3)

  /// Exact `HyperionIndexCountLookup` batch request body (`rclone_ref/api/photos.go:countQuery`).
  public static func buildCountQuery(objectType: String, zoneID: [String: Any]) -> [String: Any] {
    [
      "resultsLimit": 1,
      "query": [
        "filterBy": [
          "fieldName": "indexCountID",
          "fieldValue": ["type": "STRING_LIST", "value": [objectType]],
          "comparator": "IN",
        ],
        "recordType": "HyperionIndexCountLookup",
      ],
      "zoneWide": true,
      "zoneID": zoneID,
    ]
  }

  public func fetchBatchCounts(for albums: [ICloudPhotoAlbum], in zone: ICloudPhotoZone)
    async throws
    -> [String: Int64]
  {
    let countable = albums.filter { !$0.isFolder && !$0.objectType.isEmpty }
    guard !countable.isEmpty else { return [:] }
    let zoneDict = zone.zoneIDDict()
    let batch = countable.map { Self.buildCountQuery(objectType: $0.objectType, zoneID: zoneDict) }
    let data = try await ckRequest(
      area: zone.area, endpoint: "internal/records/query/batch", body: ["batch": batch])
    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let results = obj["batch"] as? [[String: Any]]
    else { return [:] }

    var counts: [String: Int64] = [:]
    for (idx, album) in countable.enumerated() where idx < results.count {
      if let recs = results[idx]["records"] as? [[String: Any]],
        let first = recs.first,
        let fields = first["fields"] as? [String: Any],
        let itemCount = parseCKInt64(fields["itemCount"])
      {
        counts[album.objectType] = itemCount
      }
    }
    return counts
  }

  public func fetchSingleAlbumCount(_ album: ICloudPhotoAlbum) async -> Int64? {
    guard !album.objectType.isEmpty else { return nil }
    if let counts = try? await fetchBatchCounts(for: [album], in: album.zone),
      let c = counts[album.objectType]
    {
      return c
    }
    return nil
  }

  /// Generates newest-first virtual rank-range buckets for albums with `totalCount > bucketSize`.
  public static func makeRankBuckets(totalCount: Int64, bucketSize: Int = bucketSize)
    -> [ICloudPhotoBucket]
  {
    guard totalCount > Int64(bucketSize) else { return [] }
    let total = Int(totalCount)
    let bucketCount = (total + bucketSize - 1) / bucketSize
    var buckets: [ICloudPhotoBucket] = []
    buckets.reserveCapacity(bucketCount)
    for k in stride(from: bucketCount, through: 1, by: -1) {
      let startRank = (k - 1) * bucketSize
      let endItem = min(total, k * bucketSize)
      let limit = endItem - startRank
      buckets.append(
        ICloudPhotoBucket(
          name: "Items \(startRank + 1)–\(endItem)",
          startRank: startRank,
          bucketLimit: limit,
          isContinuation: false
        ))
    }
    return buckets
  }

  public func albumCacheKey(album: ICloudPhotoAlbum, startRank: Int, limit: Int) -> String {
    "\(album.zone.zoneName)::\(album.objectType)::\(startRank)::\(limit)"
  }

  /// Lists an album: returns zero-RPC rank-range buckets when `count > 1000`, flat items when
  /// `count <= 1000`, or probes up to 1,000 items with an overflow continuation bucket (R3) when
  /// count is unavailable.
  public func listAlbumContents(_ album: ICloudPhotoAlbum) async throws -> ICloudAlbumListing {
    let count: Int64?
    if let existing = album.itemCount {
      count = existing
    } else {
      count = await fetchSingleAlbumCount(album)
    }

    if let total = count {
      if total == 0 { return .photos([], cacheKey: "") }
      if total > Int64(Self.bucketSize) {
        return .buckets(Self.makeRankBuckets(totalCount: total))
      }
      let key = albumCacheKey(album: album, startRank: 0, limit: Int(total))
      let items = try await listPhotosInRange(
        album: album, startRank: 0, bucketLimit: Int(total), forceRefresh: false)
      return .photos(items, cacheKey: key)
    }

    // R3: Count unavailable -> bounded 1,000-item probe (10 pages). If the 10th page still filled
    // completely, expose cached "Items 1–1000" + continuation bucket "Items 1001+" instead of
    // silently truncating.
    let probe = try await fetchRangePages(
      album: album, startRank: 0, maxItems: Self.bucketSize)
    let firstKey = albumCacheKey(album: album, startRank: 0, limit: Self.bucketSize)
    storeCachedPhotos(probe.photos, forKey: firstKey)

    if probe.hasMore {
      let buckets = [
        ICloudPhotoBucket(
          name: "Items 1–\(Self.bucketSize)",
          startRank: 0,
          bucketLimit: Self.bucketSize,
          isContinuation: false
        ),
        ICloudPhotoBucket(
          name: "Items \(Self.bucketSize + 1)+",
          startRank: Self.bucketSize,
          bucketLimit: Self.bucketSize,
          isContinuation: true
        ),
      ]
      return .buckets(buckets)
    }
    return .photos(probe.photos, cacheKey: firstKey)
  }

  /// Lists a continuation bucket (R3): probes `startRank ..< startRank + bucketSize`; if complete,
  /// returns flat items; if more items remain, exposes a concrete slice + next continuation bucket.
  public func listContinuationBucket(album: ICloudPhotoAlbum, startRank: Int) async throws
    -> ICloudAlbumListing
  {
    let probe = try await fetchRangePages(
      album: album, startRank: startRank, maxItems: Self.bucketSize)
    let sliceKey = albumCacheKey(album: album, startRank: startRank, limit: Self.bucketSize)
    storeCachedPhotos(probe.photos, forKey: sliceKey)

    if probe.hasMore {
      let nextStart = startRank + Self.bucketSize
      return .buckets([
        ICloudPhotoBucket(
          name: "Items \(startRank + 1)–\(nextStart)",
          startRank: startRank,
          bucketLimit: Self.bucketSize,
          isContinuation: false
        ),
        ICloudPhotoBucket(
          name: "Items \(nextStart + 1)+",
          startRank: nextStart,
          bucketLimit: Self.bucketSize,
          isContinuation: true
        ),
      ])
    }
    return .photos(probe.photos, cacheKey: sliceKey)
  }

  public func listPhotosInRange(
    album: ICloudPhotoAlbum,
    startRank: Int,
    bucketLimit: Int,
    forceRefresh: Bool = false
  ) async throws -> [ICloudPhotoItem] {
    let key = albumCacheKey(album: album, startRank: startRank, limit: bucketLimit)
    if !forceRefresh, let cached = cachedPhotos(forKey: key) {
      return cached
    }
    let result = try await fetchRangePages(
      album: album, startRank: startRank, maxItems: bucketLimit)
    storeCachedPhotos(result.photos, forKey: key)
    return result.photos
  }

  // MARK: - Partition Query & Per-CPLAsset Cross-Page Pairing (R2 + §2.6.5)

  /// Normative CloudKit `records/query` body matching
  /// `rclone_ref/api/photos.go:buildPartitionQuery`.
  public static func buildPartitionQuery(album: ICloudPhotoAlbum, startRank: Int) -> [String: Any] {
    var filters: [[String: Any]] = [
      [
        "fieldName": "startRank",
        "comparator": "EQUALS",
        "fieldValue": ["type": "INT64", "value": startRank],
      ],
      [
        "fieldName": "direction",
        "comparator": "EQUALS",
        "fieldValue": ["type": "STRING", "value": album.direction],
      ],
    ]
    for f in album.filters {
      filters.append(f.toJSON())
    }
    return [
      "query": [
        "filterBy": filters,
        "recordType": album.listType,
      ],
      "resultsLimit": pageRecordsLimit,
      "desiredKeys": desiredKeys,
      "zoneID": album.zone.zoneIDDict(),
    ]
  }

  private struct RawPageResult: Sendable {
    let pageIndex: Int
    let rawCount: Int
    let recordsData: Data  // Store raw JSON Data to remain Sendable across TaskGroup
  }

  private func fetchRangePages(
    album: ICloudPhotoAlbum,
    startRank: Int,
    maxItems: Int
  ) async throws -> (photos: [ICloudPhotoItem], hasMore: Bool) {
    let stride = Self.pageAssetStride
    let pageCount = max(1, (maxItems + stride - 1) / stride)

    // Fetch up to `pageCount` partitions concurrently (bounded by maxParallelPageWorkers = 4).
    let pageResults: [RawPageResult] = try await withThrowingTaskGroup(of: RawPageResult.self) {
      group in
      var out: [RawPageResult] = []
      out.reserveCapacity(pageCount)
      var nextToLaunch = 0

      func enqueueNext() {
        guard nextToLaunch < pageCount else { return }
        let idx = nextToLaunch
        nextToLaunch += 1
        let rank = startRank + idx * stride
        group.addTask {
          try Task.checkCancellation()
          let query = Self.buildPartitionQuery(album: album, startRank: rank)
          let data = try await self.ckRequest(
            area: album.zone.area, endpoint: "records/query", body: query)
          let count = Self.rawRecordCount(in: data)
          return RawPageResult(pageIndex: idx, rawCount: count, recordsData: data)
        }
      }

      for _ in 0..<min(Self.maxParallelPageWorkers, pageCount) {
        enqueueNext()
      }
      while let res = try await group.next() {
        out.append(res)
        enqueueNext()
      }
      return out.sorted { $0.pageIndex < $1.pageIndex }
    }

    // Sequential pass carrying `previousMasterRecords` across adjacent pages
    // (icloudpd_photos.py:841-894).
    var previousMasters: [String: [String: Any]] = [:]
    var allPhotos: [ICloudPhotoItem] = []
    var sparseRefs: [SparseAssetPointer] = []
    var sawFullLastPage = false

    for page in pageResults {
      let obj = (try? JSONSerialization.jsonObject(with: page.recordsData) as? [String: Any]) ?? [:]
      let records = obj["records"] as? [[String: Any]] ?? []
      if page.pageIndex == pageCount - 1 && records.count >= Self.pageRecordsLimit {
        sawFullLastPage = true
      }
      var assetRecords: [[String: Any]] = []
      var pageMasters: [String: [String: Any]] = [:]

      for rec in records {
        let rType = (rec["recordType"] as? String) ?? ""
        if rType == "CPLAsset" {
          assetRecords.append(rec)
        } else if rType == "CPLMaster", let recName = rec["recordName"] as? String {
          pageMasters[recName] = rec
        }
      }

      if assetRecords.isEmpty {
        sawFullLastPage = false
        break
      }

      for asset in assetRecords {
        let fields = asset["fields"] as? [String: Any] ?? [:]
        if let masterId = parseCKReferenceRecordName(fields["masterRef"]) {
          if let master = pageMasters[masterId] ?? previousMasters[masterId] {
            let built = buildPhotos(master: master, asset: asset, zone: album.zone)
            allPhotos.append(contentsOf: built)
          }
        } else if let sparse = extractSparsePointer(from: asset) {
          sparseRefs.append(sparse)
        }
      }
      previousMasters = pageMasters
    }

    // Best-effort fail-soft sparse private record resolution (§2.6.5).
    if !sparseRefs.isEmpty {
      let resolvedSparse = await resolveSparsePrivateRecordsFailSoft(sparseRefs)
      allPhotos.append(contentsOf: resolvedSparse)
    }

    // Bucket-local stable deduplication (§3.1.1).
    let dedupedNames = ICloudNameSanitizer.deduplicatePhotoNames(
      allPhotos,
      name: { $0.displayName },
      recordName: { $0.recordName }
    )
    for i in allPhotos.indices {
      allPhotos[i].displayName = dedupedNames[i]
    }

    return (allPhotos, sawFullLastPage)
  }

  private static func rawRecordCount(in data: Data) -> Int {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let records = obj["records"] as? [[String: Any]]
    else { return 0 }
    return records.count
  }

  // MARK: - Companion & Photo Record Construction (`rclone_ref/api/photos.go:buildPhotos`)

  private func buildPhotos(
    master: [String: Any],
    asset: [String: Any]?,
    zone: ICloudPhotoZone
  ) -> [ICloudPhotoItem] {
    guard let masterId = master["recordName"] as? String, !masterId.isEmpty else { return [] }
    let mFields = master["fields"] as? [String: Any] ?? [:]
    let aFields = (asset?["fields"] as? [String: Any]) ?? [:]
    let resolvedAssetId: String? = {
      guard let raw = asset?["recordName"] as? String, !raw.isEmpty else { return nil }
      return raw
    }()
    let assetId = resolvedAssetId ?? masterId

    // R2: filenameEnc decoding (type == "STRING" plain vs Base64 + UTI fallback).
    var filename = ""
    if let fDict = mFields["filenameEnc"] as? [String: Any],
      let rawVal = fDict["value"] as? String, !rawVal.isEmpty
    {
      if (fDict["type"] as? String) == "STRING" {
        filename = rawVal.precomposedStringWithCanonicalMapping
      } else if let decoded = Data(base64Encoded: rawVal) {
        filename = String(decoding: decoded, as: UTF8.self).precomposedStringWithCanonicalMapping
      }
    }
    if filename.isEmpty, let uti = parseCKString(mFields["itemType"]),
      let ext = Self.utiExtensions[uti]
    {
      filename = masterId + ext
    }

    guard let origRes = parseCKResource(mFields["resOriginalRes"]),
      !origRes.downloadURL.isEmpty,
      !filename.isEmpty
    else {
      return []
    }

    let sanitizedPrimary = ICloudNameSanitizer.displaySegment(filename, fallbackId: masterId)
    let width = parseCKInt(mFields["resOriginalWidth"]) ?? 0
    let height = parseCKInt(mFields["resOriginalHeight"]) ?? 0
    let assetDate = parseCKTimestampMs(aFields["assetDate"])
    let addedDate = parseCKTimestampMs(aFields["addedDate"])
    let isFavorite = (parseCKInt(aFields["isFavorite"]) ?? 0) == 1
    let isHidden = (parseCKInt(aFields["isHidden"]) ?? 0) == 1

    let thumbURL =
      parseCKResource(mFields["resJPEGThumbRes"])?.downloadURL
      ?? parseCKResource(aFields["resJPEGThumbRes"])?.downloadURL
      ?? parseCKResource(mFields["resJPEGMedRes"])?.downloadURL
      ?? parseCKResource(aFields["resJPEGMedRes"])?.downloadURL
    let previewURL =
      parseCKResource(mFields["resJPEGMedRes"])?.downloadURL
      ?? parseCKResource(aFields["resJPEGMedRes"])?.downloadURL
      ?? parseCKResource(aFields["resJPEGFullRes"])?.downloadURL
      ?? parseCKResource(mFields["resJPEGFullRes"])?.downloadURL

    let primary = ICloudPhotoItem(
      displayName: sanitizedPrimary,
      recordName: masterId,
      resourceKey: "resOriginalRes",
      size: origRes.size,
      assetDate: assetDate,
      addedDate: addedDate,
      width: width,
      height: height,
      isFavorite: isFavorite,
      isHidden: isHidden,
      zone: zone,
      thumbnailURL: thumbURL,
      previewURL: previewURL,
      initialDownloadURL: origRes.downloadURL,
      mimeType: MimeTypes.guess(sanitizedPrimary),
      masterRecordName: masterId,
      assetRecordName: resolvedAssetId
    )
    var items: [ICloudPhotoItem] = [primary]

    let (stem, extWithDot) = VfsPath.splitExtension(sanitizedPrimary)

    // Live Photo companion `.MOV`
    if let liveRes = parseCKResource(mFields["resOriginalVidComplRes"]),
      !liveRes.downloadURL.isEmpty
    {
      let liveName = ICloudNameSanitizer.displaySegment("\(stem).MOV", fallbackId: masterId)
      items.append(
        ICloudPhotoItem(
          displayName: liveName,
          recordName: masterId,
          resourceKey: "resOriginalVidComplRes",
          size: liveRes.size,
          assetDate: assetDate,
          addedDate: addedDate,
          width: 0,
          height: 0,
          isFavorite: isFavorite,
          isHidden: isHidden,
          zone: zone,
          thumbnailURL: thumbURL,
          previewURL: nil,
          initialDownloadURL: liveRes.downloadURL,
          mimeType: "video/quicktime",
          masterRecordName: masterId,
          assetRecordName: resolvedAssetId
        ))
    }

    // Edited photo/video version (skipping metadata-only com.apple.video.slomo)
    if let adjType = parseCKString(aFields["adjustmentType"]),
      !adjType.isEmpty,
      adjType != Self.adjustSloMo
    {
      if let editImg = parseCKResource(aFields["resJPEGFullRes"]), !editImg.downloadURL.isEmpty {
        let editExt = extFromUTI(
          parseCKString(aFields["resJPEGFullFileType"]), fallback: extWithDot)
        let editName = ICloudNameSanitizer.displaySegment(
          "\(stem)-edited\(editExt)", fallbackId: assetId)
        items.append(
          ICloudPhotoItem(
            displayName: editName,
            recordName: assetId,
            resourceKey: "resJPEGFullRes",
            size: editImg.size,
            assetDate: assetDate,
            addedDate: addedDate,
            width: 0,
            height: 0,
            isFavorite: isFavorite,
            isHidden: isHidden,
            zone: zone,
            thumbnailURL: thumbURL,
            previewURL: editImg.downloadURL,
            initialDownloadURL: editImg.downloadURL,
            mimeType: MimeTypes.guess(editName),
            masterRecordName: masterId,
            assetRecordName: resolvedAssetId
          ))
      } else if let editVid = parseCKResource(aFields["resVidFullRes"]),
        !editVid.downloadURL.isEmpty
      {
        let editExt = extFromUTI(parseCKString(aFields["resVidFullFileType"]), fallback: extWithDot)
        let editName = ICloudNameSanitizer.displaySegment(
          "\(stem)-edited\(editExt)", fallbackId: assetId)
        items.append(
          ICloudPhotoItem(
            displayName: editName,
            recordName: assetId,
            resourceKey: "resVidFullRes",
            size: editVid.size,
            assetDate: assetDate,
            addedDate: addedDate,
            width: 0,
            height: 0,
            isFavorite: isFavorite,
            isHidden: isHidden,
            zone: zone,
            thumbnailURL: thumbURL,
            previewURL: nil,
            initialDownloadURL: editVid.downloadURL,
            mimeType: MimeTypes.guess(editName),
            masterRecordName: masterId,
            assetRecordName: resolvedAssetId
          ))
      }
    }

    // RAW alternative (RAW+JPEG pair)
    if let altRes = parseCKResource(mFields["resOriginalAltRes"]), !altRes.downloadURL.isEmpty {
      let altExt = extFromUTI(
        parseCKString(mFields["resOriginalAltFileType"]), fallback: extWithDot)
      var rawAltName = "\(stem)\(altExt)"
      if rawAltName.caseInsensitiveCompare(sanitizedPrimary) == .orderedSame {
        rawAltName = "\(stem)-alt\(altExt)"
      }
      let altName = ICloudNameSanitizer.displaySegment(rawAltName, fallbackId: masterId)
      items.append(
        ICloudPhotoItem(
          displayName: altName,
          recordName: masterId,
          resourceKey: "resOriginalAltRes",
          size: altRes.size,
          assetDate: assetDate,
          addedDate: addedDate,
          width: width,
          height: height,
          isFavorite: isFavorite,
          isHidden: isHidden,
          zone: zone,
          thumbnailURL: thumbURL,
          previewURL: previewURL,
          initialDownloadURL: altRes.downloadURL,
          mimeType: MimeTypes.guess(altName),
          masterRecordName: masterId,
          assetRecordName: resolvedAssetId
        ))
    }

    return items
  }

  private func extFromUTI(_ uti: String?, fallback: String) -> String {
    if let u = uti, let mapped = Self.utiExtensions[u] { return mapped }
    return fallback
  }

  // MARK: - 2.6.5 Fail-Soft Sparse Private Record Resolution (UNVERIFIED / Best-Effort)

  private struct SparseAssetPointer {
    let sourceRecordName: String
    let targetRecordName: String
    let targetZoneName: String
    let targetZoneOwner: String?
  }

  private func extractSparsePointer(from asset: [String: Any]) -> SparseAssetPointer? {
    let fields = asset["fields"] as? [String: Any] ?? [:]
    let sourceRec = (asset["recordName"] as? String) ?? ""
    let isSparse = parseCKBool(fields["isSparsePrivateRecord"]) ?? false
    let targetRec =
      parseCKString(fields["linkedShareRecordName"])
      ?? parseCKReferenceRecordName(fields["linkedShareRecordName"])
    let targetZone = parseCKString(fields["linkedShareZoneName"])
    let targetOwner = parseCKString(fields["linkedShareZoneOwner"])

    guard let rec = targetRec, !rec.isEmpty,
      let zone = targetZone, !zone.isEmpty
    else { return nil }
    guard isSparse || fields["masterRef"] == nil else { return nil }

    return SparseAssetPointer(
      sourceRecordName: sourceRec,
      targetRecordName: rec,
      targetZoneName: zone,
      targetZoneOwner: targetOwner
    )
  }

  private func resolveSparsePrivateRecordsFailSoft(_ pointers: [SparseAssetPointer]) async
    -> [ICloudPhotoItem]
  {
    do {
      let sharedZones = try await sharedLibraryZones()
      var grouped: [String: [SparseAssetPointer]] = [:]
      for p in pointers {
        grouped[p.targetZoneName, default: []].append(p)
      }

      var resolved: [ICloudPhotoItem] = []
      var visited = Set<String>()

      for (zoneName, ptrs) in grouped {
        let targetZone =
          sharedZones.first(where: { $0.zoneName == zoneName })
          ?? ICloudPhotoZone(
            zoneName: zoneName,
            area: "shared",
            ownerRecordName: ptrs.first?.targetZoneOwner,
            zoneType: "REGULAR_CUSTOM_ZONE"
          )

        var pendingIds = ptrs.map(\.targetRecordName).filter { visited.insert($0).inserted }
        var resolvedAssets: [[String: Any]] = []
        var depth = 0

        while !pendingIds.isEmpty && depth < 2 {
          depth += 1
          var nextDepthIds: [String] = []
          for chunk in stride(from: 0, to: pendingIds.count, by: 50) {
            let batch = Array(pendingIds[chunk..<min(chunk + 50, pendingIds.count)])
            let recs = try await lookupRecords(recordNames: batch, in: targetZone)
            for rec in recs {
              let fields = rec["fields"] as? [String: Any] ?? [:]
              if parseCKReferenceRecordName(fields["masterRef"]) != nil {
                resolvedAssets.append(rec)
              } else if let chained = extractSparsePointer(from: rec),
                visited.insert(chained.targetRecordName).inserted
              {
                nextDepthIds.append(chained.targetRecordName)
              }
            }
          }
          pendingIds = nextDepthIds
        }

        let masterIds = Array(
          Set(
            resolvedAssets.compactMap {
              parseCKReferenceRecordName(($0["fields"] as? [String: Any])?["masterRef"])
            }))
        guard !masterIds.isEmpty else { continue }

        var mastersById: [String: [String: Any]] = [:]
        for chunk in stride(from: 0, to: masterIds.count, by: 50) {
          let batch = Array(masterIds[chunk..<min(chunk + 50, masterIds.count)])
          let mRecs = try await lookupRecords(recordNames: batch, in: targetZone)
          for m in mRecs {
            if let id = m["recordName"] as? String {
              mastersById[id] = m
            }
          }
        }

        for asset in resolvedAssets {
          if let mid = parseCKReferenceRecordName(
            (asset["fields"] as? [String: Any])?["masterRef"]),
            let master = mastersById[mid]
          {
            resolved.append(contentsOf: buildPhotos(master: master, asset: asset, zone: targetZone))
          }
        }
      }
      return resolved
    } catch {
      DiagnosticLog.shared.breadcrumb(
        "ICLOUD", "sparse_lookup_skip count=\(pointers.count) err=\(type(of: error))")
      return []
    }
  }

  private func lookupRecords(recordNames: [String], in zone: ICloudPhotoZone) async throws
    -> [[String: Any]]
  {
    let body: [String: Any] = [
      "records": recordNames.map { ["recordName": $0] },
      "zoneID": zone.zoneIDDict(),
    ]
    let data = try await ckRequest(area: zone.area, endpoint: "records/lookup", body: body)
    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return []
    }
    return obj["records"] as? [[String: Any]] ?? []
  }

  // MARK: - Fresh Download URL Lookup & Streaming (Zero Cookies on CDN)

  public func lookupFreshDownloadURL(for photo: ICloudPhotoItem) async throws -> URL {
    let records = try await lookupRecords(recordNames: [photo.recordName], in: photo.zone)
    guard let first = records.first,
      let fields = first["fields"] as? [String: Any],
      let res = parseCKResource(fields[photo.resourceKey]),
      !res.downloadURL.isEmpty
    else {
      throw ICloudError.badResponse(
        "records/lookup missing \(photo.resourceKey) for \(photo.recordName)")
    }
    return try session.hostPolicy.parseTrustedURL(res.downloadURL)
  }

  public func openDownloadStream(
    for photo: ICloudPhotoItem,
    offset: Int64,
    cacheKeyToPin: String? = nil
  ) async throws -> VfsReadStream {
    let url = try await lookupFreshDownloadURL(for: photo)
    let req = makeCdnRequest(url: url, offset: offset)
    if let key = cacheKeyToPin {
      pinCache(key: key)
    }
    do {
      let inner = try await session.transport.openStream(
        req,
        offset: offset,
        hostPolicy: session.hostPolicy,
        reconnect: { [weak self] resumeOffset in
          guard let self = self else { throw ICloudError.cancelled }
          let fresh = try await self.lookupFreshDownloadURL(for: photo)
          return self.makeCdnRequest(url: fresh, offset: resumeOffset)
        }
      )
      if let key = cacheKeyToPin {
        return PinnedPhotosReadStream(inner: inner, client: self, cacheKey: key)
      }
      return inner
    } catch {
      if let key = cacheKeyToPin {
        unpinCache(key: key)
      }
      throw error
    }
  }

  /// Fetches thumbnail bytes directly from the listing's signed CDN URL with ZERO session cookies.
  /// On HTTP `401`/`403`/`410`, refreshes image-only JPEG renditions once via `records/lookup`
  /// without ever falling back to `resOriginalRes`/`resVid*` (avoiding RAM buffering of videos).
  public func fetchThumbnailData(for photo: ICloudPhotoItem) async -> Data? {
    guard
      let raw = [photo.thumbnailURL, photo.previewURL]
        .compactMap({ $0?.trimmingCharacters(in: .whitespacesAndNewlines) })
        .first(where: { !$0.isEmpty })
    else { return nil }
    do {
      let url = try session.hostPolicy.parseTrustedURL(raw)
      let req = makeCdnRequest(url: url, offset: 0)
      let (data, resp) = try await session.transport.send(req)
      if (200..<300).contains(resp.statusCode), !data.isEmpty {
        return data
      }
      if resp.statusCode == 401 || resp.statusCode == 403 || resp.statusCode == 410,
        let freshRaw = try await lookupFreshThumbnailURL(for: photo)
      {
        let freshURL = try session.hostPolicy.parseTrustedURL(freshRaw)
        let retryReq = makeCdnRequest(url: freshURL, offset: 0)
        let (retryData, retryResp) = try await session.transport.send(retryReq)
        if (200..<300).contains(retryResp.statusCode), !retryData.isEmpty {
          return retryData
        }
      }
      return nil
    } catch {
      return nil
    }
  }

  private func lookupFreshThumbnailURL(for photo: ICloudPhotoItem) async throws -> String? {
    var recordNames: [String] = []
    for candidate in [photo.masterRecordName, photo.assetRecordName, photo.recordName] {
      guard let id = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
        continue
      }
      if !recordNames.contains(id) {
        recordNames.append(id)
      }
    }
    guard !recordNames.isEmpty else { return nil }
    let records = try await lookupRecords(recordNames: recordNames, in: photo.zone)
    return extractFreshImageThumbnailURL(from: records, for: photo)
  }

  private func extractFreshImageThumbnailURL(
    from records: [[String: Any]],
    for photo: ICloudPhotoItem
  ) -> String? {
    var masterFields: [String: Any]?
    var assetFields: [String: Any]?
    var otherFields: [[String: Any]] = []

    for rec in records {
      guard let fields = rec["fields"] as? [String: Any] else { continue }
      let recName = rec["recordName"] as? String
      let recType = rec["recordType"] as? String
      if recType == "CPLMaster"
        || (photo.masterRecordName != nil && recName == photo.masterRecordName)
      {
        masterFields = fields
      } else if recType == "CPLAsset"
        || (photo.assetRecordName != nil && recName == photo.assetRecordName)
      {
        assetFields = fields
      } else {
        otherFields.append(fields)
      }
    }

    let mFields = masterFields ?? [:]
    let aFields = assetFields ?? [:]
    if let url =
      parseCKResource(mFields["resJPEGThumbRes"])?.downloadURL
      ?? parseCKResource(aFields["resJPEGThumbRes"])?.downloadURL
      ?? parseCKResource(mFields["resJPEGMedRes"])?.downloadURL
      ?? parseCKResource(aFields["resJPEGMedRes"])?.downloadURL
      ?? parseCKResource(aFields["resJPEGFullRes"])?.downloadURL
      ?? parseCKResource(mFields["resJPEGFullRes"])?.downloadURL
    {
      return url
    }

    // Strictly image-only JPEG renditions — NEVER fall back to photo.resourceKey / resOriginalRes
    // / resVid* so video thumbnails never buffer full video payloads into RAM.
    for key in ["resJPEGThumbRes", "resJPEGMedRes", "resJPEGFullRes"] {
      for fields in otherFields {
        if let url = parseCKResource(fields[key])?.downloadURL {
          return url
        }
      }
    }
    return nil
  }

  /// Builds a cookie-free signed CDN `URLRequest` (only `User-Agent`) for `AVURLAsset` video
  /// streaming.
  public func makeStreamingMediaRequest(for photo: ICloudPhotoItem) async throws -> URLRequest {
    let url = try await lookupFreshDownloadURL(for: photo)
    var req = URLRequest(url: url)
    req.httpMethod = "GET"
    req.setValue(ICloudEndpoints.userAgent, forHTTPHeaderField: "User-Agent")
    return req
  }

  private func makeCdnRequest(url: URL, offset: Int64) -> URLRequest {
    var req = URLRequest(url: url)
    req.httpMethod = "GET"
    req.setValue(ICloudEndpoints.userAgent, forHTTPHeaderField: "User-Agent")
    req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    if offset > 0 {
      req.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
    }
    // NEVER attach iCloud session cookies to CDN content downloads.
    return req
  }

  // MARK: - CloudKit Field Helpers

  private func isSharedAlbumIndexError(_ err: ICloudError) -> Bool {
    if case .http(400, let msg) = err {
      return msg.contains("BAD_REQUEST") && msg.contains("Index has invalid data")
    }
    return false
  }

  private func isZoneNotFoundError(_ err: ICloudError) -> Bool {
    if case .http(404, let msg) = err {
      return msg.contains("ZONE_NOT_FOUND")
    }
    return false
  }

  private func parseCKString(_ raw: Any?) -> String? {
    guard let dict = raw as? [String: Any] else { return nil }
    return dict["value"] as? String
  }

  private func parseCKInt(_ raw: Any?) -> Int? {
    guard let dict = raw as? [String: Any] else { return nil }
    if let n = dict["value"] as? NSNumber { return n.intValue }
    if let s = dict["value"] as? String { return Int(s) }
    return nil
  }

  private func parseCKInt64(_ raw: Any?) -> Int64? {
    guard let dict = raw as? [String: Any] else { return nil }
    if let n = dict["value"] as? NSNumber { return n.int64Value }
    if let s = dict["value"] as? String { return Int64(s) }
    return nil
  }

  private func parseCKBool(_ raw: Any?) -> Bool? {
    guard let dict = raw as? [String: Any], let val = dict["value"] else { return nil }
    if let b = val as? Bool { return b }
    if let n = val as? NSNumber { return n.intValue != 0 }
    if let s = val as? String { return s == "true" || s == "1" }
    return nil
  }

  private func parseCKTimestampMs(_ raw: Any?) -> Date? {
    guard let ms = parseCKInt64(raw), ms > 0 else { return nil }
    return Date(timeIntervalSince1970: Double(ms) / 1000.0)
  }

  private func parseCKReferenceRecordName(_ raw: Any?) -> String? {
    guard let dict = raw as? [String: Any],
      let val = dict["value"] as? [String: Any],
      let recName = val["recordName"] as? String, !recName.isEmpty
    else { return nil }
    return recName
  }

  private func parseCKResource(_ raw: Any?) -> (size: Int64, downloadURL: String)? {
    guard let dict = raw as? [String: Any],
      let val = dict["value"] as? [String: Any],
      let rawURL = val["downloadURL"] as? String
    else { return nil }
    let url = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !url.isEmpty else { return nil }
    let size = (val["size"] as? NSNumber)?.int64Value ?? 0
    return (size, url)
  }
}

/// Wrapper stream that holds a ref-counted cache pin while reading and releases it on
/// `close()`/`deinit`.
private final class PinnedPhotosReadStream: VfsReadStream, @unchecked Sendable {
  private let inner: VfsReadStream
  private weak var client: ICloudPhotosClient?
  private let cacheKey: String
  private let lock = NSLock()
  private var released = false

  init(inner: VfsReadStream, client: ICloudPhotosClient, cacheKey: String) {
    self.inner = inner
    self.client = client
    self.cacheKey = cacheKey
  }

  func read(maxLength: Int) async throws -> Data {
    try await inner.read(maxLength: maxLength)
  }

  func close() async {
    await inner.close()
    releasePin()
  }

  private func releasePin() {
    let shouldRelease = lock.withLock { () -> Bool in
      guard !released else { return false }
      released = true
      return true
    }
    if shouldRelease {
      client?.unpinCache(key: cacheKey)
    }
  }

  deinit {
    releasePin()
  }
}
