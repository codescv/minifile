import Foundation

// MARK: - Authenticated Shared Albums (`sharedstreams`) Models

public struct ICloudSharedStreamAlbum: Equatable, Hashable, Sendable {
  public var displayName: String
  public let albumGuid: String
  public let albumCtag: String
  public let albumLocation: String  // normalized base URL (no trailing slash)

  public init(displayName: String, albumGuid: String, albumCtag: String = "", albumLocation: String)
  {
    self.displayName = displayName
    self.albumGuid = albumGuid
    self.albumCtag = albumCtag
    self.albumLocation =
      albumLocation.hasSuffix("/") ? String(albumLocation.dropLast()) : albumLocation
  }
}

public enum ICloudSharedStreamPhotoSource: Equatable, Hashable, Sendable {
  case webgetassets
  case webstream
}

public struct ICloudSharedStreamPhoto: Equatable, Hashable, Sendable {
  public var displayName: String
  public let photoGuid: String
  public let checksum: String
  public let thumbChecksum: String?
  public let size: Int64
  public let dateCreated: Date?
  public let isVideo: Bool
  public var downloadURL: URL?
  public var thumbnailURL: URL?
  public var previewURL: URL?
  public var urlExpiry: Date?
  public let album: ICloudSharedStreamAlbum
  public let sourceKind: ICloudSharedStreamPhotoSource
  public let assetIndex: Int
  public let masterRecordName: String

  public init(
    displayName: String,
    photoGuid: String,
    checksum: String,
    thumbChecksum: String?,
    size: Int64,
    dateCreated: Date?,
    isVideo: Bool,
    downloadURL: URL?,
    thumbnailURL: URL?,
    previewURL: URL? = nil,
    urlExpiry: Date?,
    album: ICloudSharedStreamAlbum,
    sourceKind: ICloudSharedStreamPhotoSource = .webgetassets,
    assetIndex: Int = -1,
    masterRecordName: String = ""
  ) {
    self.displayName = displayName
    self.photoGuid = photoGuid
    self.checksum = checksum
    self.thumbChecksum = thumbChecksum
    self.size = size
    self.dateCreated = dateCreated
    self.isVideo = isVideo
    self.downloadURL = downloadURL
    self.thumbnailURL = thumbnailURL
    self.previewURL = previewURL
    self.urlExpiry = urlExpiry
    self.album = album
    self.sourceKind = sourceKind
    self.assetIndex = assetIndex
    self.masterRecordName = masterRecordName
  }
}

/// Strategy seam for authenticated iCloud Shared Albums (`sharedstreams`, §2.7). Ordered fallback
/// tries Strategy 1 (`webgetalbumslist` / `webgetassets` CloudKit `records`) then Strategy 2
/// (`getchanges` / `webgetalbumview` / `webstream` / `webasseturls`).
public protocol ICloudSharedStreamsStrategy: Sendable {
  var strategyName: String { get }
  func listAlbums(
    host: String, dsid: String, client: ICloudSharedStreamsClient
  ) async throws -> [ICloudSharedStreamAlbum]
  func listAssets(
    album: ICloudSharedStreamAlbum, client: ICloudSharedStreamsClient
  ) async throws -> [ICloudSharedStreamPhoto]
  func refreshAssetURL(
    photo: ICloudSharedStreamPhoto, client: ICloudSharedStreamsClient
  ) async throws -> URL
}

/// Fail-soft authenticated Shared Albums client (`sharedstreams`). On total failure, returns `[]`
/// cleanly (never crashing `/iCloud Photos` or sign-in), records a redacted HTTP status + sorted
/// top-level JSON keys diagnostic breadcrumb, and sets `lastSoftError` so the UI displays a visible
/// "couldn't load / retry" hint (R6).
public final class ICloudSharedStreamsClient: @unchecked Sendable {
  public let session: ICloudSessionClient
  private let strategies: [ICloudSharedStreamsStrategy]

  private let lock = NSLock()
  private var resolvedHost: String?
  private var cachedAlbums: [ICloudSharedStreamAlbum]?
  private var cachedAssetsByGuid: [String: [ICloudSharedStreamPhoto]] = [:]
  private var softErrorMessage: String?

  public init(
    session: ICloudSessionClient,
    strategies: [ICloudSharedStreamsStrategy]? = nil
  ) {
    self.session = session
    self.strategies =
      strategies ?? [
        PhotoStreamLibraryStrategy(),
        WebStreamFallbackStrategy(),
      ]
  }

  public var lastSoftError: String? {
    lock.withLock { softErrorMessage }
  }

  public func clearCaches() {
    lock.withLock {
      cachedAlbums = nil
      cachedAssetsByGuid.removeAll()
      softErrorMessage = nil
    }
  }

  public func evictAssetCaches() {
    lock.withLock {
      cachedAssetsByGuid.removeAll()
    }
  }

  // MARK: - Host Resolution & HTTP 330 Redirect Handling

  public func resolveInitialHost() throws -> String {
    if let cached = lock.withLock({ resolvedHost }), !cached.isEmpty {
      return cached
    }
    if let ws = session.webservice(for: "sharedstreams"),
      let url = URL(string: ws.url),
      let host = url.host, !host.isEmpty
    {
      try session.hostPolicy.validate(url)
      let hostWithPort = url.port.map { "\(host):\($0)" } ?? host
      lock.withLock { resolvedHost = hostWithPort }
      return hostWithPort
    }

    // Derive partition prefix pXX from ckdatabasews or drivews host, preserving .icloud.com.cn.
    for key in ["ckdatabasews", "drivews"] {
      if let ws = session.webservice(for: key),
        let url = URL(string: ws.url),
        let host = url.host
      {
        let derived =
          host
          .replacingOccurrences(of: "-ckdatabasews.", with: "-sharedstreams.")
          .replacingOccurrences(of: "-drivews.", with: "-sharedstreams.")
        if derived != host {
          let validHost = try session.hostPolicy.validateCookieEligibleHost(derived)
          let hostWithPort = url.port.map { "\(validHost):\($0)" } ?? validHost
          lock.withLock { resolvedHost = hostWithPort }
          return hostWithPort
        }
      }
    }

    let suffix = session.endpoints.isChinaMainland ? "icloud.com.cn" : "icloud.com"
    let fallback = "p01-sharedstreams.\(suffix)"
    lock.withLock { resolvedHost = fallback }
    return fallback
  }

  private func appendSessionQuery(to url: URL) -> URL {
    guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
    var items = comps.queryItems ?? []
    let existingKeys = Set(items.map { $0.name.lowercased() })
    let clientId = session.currentSecrets.clientIdTag
    if !clientId.isEmpty && !existingKeys.contains("clientid") {
      items.append(URLQueryItem(name: "clientId", value: clientId))
    }
    if let dsid = session.currentSecrets.dsid ?? session.currentAccount.dsid, !dsid.isEmpty,
      !existingKeys.contains("dsid")
    {
      items.append(URLQueryItem(name: "dsid", value: dsid))
    }
    if !existingKeys.contains("remapenums") {
      items.append(URLQueryItem(name: "remapEnums", value: "true"))
    }
    comps.queryItems = items
    return comps.url ?? url
  }

  /// Sends a `POST` to a sharedstreams endpoint handling up to 3 HTTP `330` `X-Apple-MMe-Host`
  /// redirects (each validated through `ICloudHostPolicy`).
  public func postSharedStreams(
    url initialURL: URL, body: [String: Any], cacheHostOnRedirect: Bool = false
  ) async throws -> (Data, HTTPURLResponse) {
    try await session.ensureWebservicesLoaded()
    let bodyData = try JSONSerialization.data(withJSONObject: body)
    var currentURL = initialURL

    for hop in 0..<4 {
      let requestURL = appendSessionQuery(to: currentURL)
      try session.hostPolicy.validate(requestURL)
      let (data, resp) = try await session.sendAuthorized(pcsService: .photos) {
        var req = URLRequest(url: requestURL)
        req.httpMethod = "POST"
        for (k, v) in self.session.commonHeaders(
          for: requestURL, includeCookies: true, contentType: "text/plain;charset=UTF-8")
        {
          req.setValue(v, forHTTPHeaderField: k)
        }
        req.httpBody = bodyData
        return req
      }

      if resp.statusCode == 330 && hop < 3 {
        let mmeHost =
          extractHeader("X-Apple-MMe-Host", from: resp)
          ?? ((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["X-Apple-MMe-Host"]
            as? String)
        guard let rawHost = mmeHost, !rawHost.isEmpty else {
          throw ICloudError.http(status: 330, message: "missing X-Apple-MMe-Host")
        }
        let validHost = try session.hostPolicy.validateCookieEligibleHost(rawHost)
        if cacheHostOnRedirect {
          lock.withLock { resolvedHost = validHost }
        }
        var comps = URLComponents(url: currentURL, resolvingAgainstBaseURL: false)
        if let colon = validHost.lastIndex(of: ":"),
          let portNum = Int(validHost[validHost.index(after: colon)...])
        {
          comps?.host = String(validHost[..<colon])
          comps?.port = portNum
        } else {
          comps?.host = validHost
          comps?.port = nil
        }
        guard let redirectedURL = comps?.url else {
          throw ICloudError.untrustedHost(validHost)
        }
        try session.hostPolicy.validate(redirectedURL)
        currentURL = redirectedURL
        continue
      }

      return (data, resp)
    }
    throw ICloudError.http(status: 330, message: "sharedstreams redirect limit exceeded")
  }

  private func extractHeader(_ name: String, from response: HTTPURLResponse) -> String? {
    for (k, v) in response.allHeaderFields {
      if let ks = k as? String, ks.caseInsensitiveCompare(name) == .orderedSame,
        let vs = v as? String, !vs.isEmpty
      {
        return vs
      }
    }
    return nil
  }

  /// Redacted shape telemetry breadcrumb (status + sorted top-level keys only, zero secret values).
  public func recordShapeBreadcrumb(endpoint: String, status: Int, body: Data) {
    let keys: [String]
    if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
      keys = obj.keys.sorted()
    } else {
      keys = []
    }
    DiagnosticLog.shared.breadcrumb(
      "ICLOUD",
      "sharedstreams endpoint=\(endpoint) status=\(status) keys=[\(keys.joined(separator: ","))]"
    )
  }

  // MARK: - Fail-Soft Public API

  public func listAlbums(forceRefresh: Bool = false) async -> [ICloudSharedStreamAlbum] {
    if !forceRefresh, let cached = lock.withLock({ cachedAlbums }) {
      return cached
    }
    do {
      try await session.ensureWebservicesLoaded()
      guard let dsid = session.currentSecrets.dsid ?? session.currentAccount.dsid, !dsid.isEmpty
      else {
        markSoftError(reason: "missing_dsid")
        return []
      }
      let host = try resolveInitialHost()

      var failures: [String] = []
      for strategy in strategies {
        do {
          var albums = try await strategy.listAlbums(host: host, dsid: dsid, client: self)
          albums = deduplicateAlbums(albums)
          lock.withLock {
            cachedAlbums = albums
            softErrorMessage = nil
          }
          return albums
        } catch is CancellationError {
          return []
        } catch {
          failures.append("\(strategy.strategyName):\(type(of: error))")
          DiagnosticLog.shared.breadcrumb(
            "ICLOUD",
            "sharedstreams strategy=\(strategy.strategyName) failed err=\(type(of: error))"
          )
        }
      }
      markSoftError(reason: failures.joined(separator: ";"))
      return []
    } catch is CancellationError {
      return []
    } catch {
      markSoftError(reason: String(describing: type(of: error)))
      return []
    }
  }

  public func listAssets(in album: ICloudSharedStreamAlbum, forceRefresh: Bool = false) async
    -> [ICloudSharedStreamPhoto]
  {
    if !forceRefresh,
      let cached = lock.withLock({ () -> [ICloudSharedStreamPhoto]? in
        guard let hit = cachedAssetsByGuid[album.albumGuid] else { return nil }
        softErrorMessage = nil
        return hit
      })
    {
      return cached
    }

    // Always try Strategy 1 (webgetassets) first even when albums were listed via Strategy 2
    // (getchanges), because authenticated albumlocation endpoints are served by webgetassets.
    var failures: [String] = []
    for strategy in strategies {
      do {
        var photos = try await strategy.listAssets(album: album, client: self)
        let names = ICloudNameSanitizer.deduplicatePhotoNames(
          photos,
          name: { $0.displayName },
          recordName: { $0.photoGuid }
        )
        for i in photos.indices {
          photos[i].displayName = names[i]
        }
        lock.withLock {
          cachedAssetsByGuid[album.albumGuid] = photos
          softErrorMessage = nil
        }
        return photos
      } catch is CancellationError {
        return []
      } catch {
        failures.append("\(strategy.strategyName):\(type(of: error))")
        DiagnosticLog.shared.breadcrumb(
          "ICLOUD",
          "sharedstreams assets strategy=\(strategy.strategyName) failed err=\(type(of: error))")
      }
    }
    markSoftError(reason: "assets_\(failures.joined(separator: ";"))")
    return []
  }

  public func openDownloadStream(for photo: ICloudSharedStreamPhoto, offset: Int64) async throws
    -> VfsReadStream
  {
    let url = try await freshDownloadURL(for: photo)
    let req = makeCdnRequest(url: url, offset: offset)
    return try await session.transport.openStream(
      req,
      offset: offset,
      hostPolicy: session.hostPolicy,
      reconnect: { [weak self] resumeOffset in
        guard let self = self else { throw ICloudError.cancelled }
        let refreshed = try await self.freshDownloadURL(for: photo, forceRefresh: true)
        return self.makeCdnRequest(url: refreshed, offset: resumeOffset)
      }
    )
  }

  public func fetchThumbnailData(for photo: ICloudSharedStreamPhoto) async -> Data? {
    let initialURL = photo.isVideo ? photo.thumbnailURL : (photo.thumbnailURL ?? photo.downloadURL)
    guard let url = initialURL else { return nil }
    do {
      try session.hostPolicy.validate(url)
      let req = makeCdnRequest(url: url, offset: 0)
      let (data, resp) = try await session.transport.send(req)
      if (200..<300).contains(resp.statusCode), !data.isEmpty {
        return data
      }
      if resp.statusCode == 401 || resp.statusCode == 403 || resp.statusCode == 410,
        let refreshedPhoto = try await refreshPhotoRecord(photo),
        let freshThumb = photo.isVideo
          ? refreshedPhoto.thumbnailURL
          : (refreshedPhoto.thumbnailURL ?? refreshedPhoto.downloadURL)
      {
        try session.hostPolicy.validate(freshThumb)
        let retryReq = makeCdnRequest(url: freshThumb, offset: 0)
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

  public func makeStreamingMediaRequest(for photo: ICloudSharedStreamPhoto) async throws
    -> URLRequest
  {
    let url = try await freshDownloadURL(for: photo)
    var req = URLRequest(url: url)
    req.httpMethod = "GET"
    req.setValue(ICloudEndpoints.userAgent, forHTTPHeaderField: "User-Agent")
    return req
  }

  private func freshDownloadURL(for photo: ICloudSharedStreamPhoto, forceRefresh: Bool = false)
    async throws -> URL
  {
    if !forceRefresh, let existing = photo.downloadURL {
      let expiringSoon = photo.urlExpiry.map { $0.timeIntervalSinceNow < 60 } ?? false
      if !expiringSoon {
        try session.hostPolicy.validate(existing)
        return existing
      }
    }

    if photo.sourceKind == .webgetassets {
      if let refreshed = try await refreshPhotoRecord(photo), let url = refreshed.downloadURL {
        try session.hostPolicy.validate(url)
        return url
      }
    }

    var lastError: Error = ICloudError.badResponse("missing shared stream download URL")
    for strategy in strategies {
      do {
        let fresh = try await strategy.refreshAssetURL(photo: photo, client: self)
        try session.hostPolicy.validate(fresh)
        return fresh
      } catch is CancellationError {
        throw CancellationError()
      } catch let err as ICloudError {
        if case .reauthRequired = err { throw err }
        if case .pcsRequired = err { throw err }
        lastError = err
      } catch {
        lastError = error
      }
    }
    throw lastError
  }

  fileprivate func refreshPhotoRecord(_ photo: ICloudSharedStreamPhoto) async throws
    -> ICloudSharedStreamPhoto?
  {
    if photo.sourceKind == .webgetassets {
      if let s1 = strategies.first as? PhotoStreamLibraryStrategy {
        if let hit = try await s1.refreshWebGetAssetsPhoto(photo: photo, client: self) {
          updateCachedPhoto(albumGuid: photo.album.albumGuid, updated: hit)
          return hit
        }
      }
      let full = await listAssets(in: photo.album, forceRefresh: true)
      return findMatchingPhoto(in: full, target: photo)
    }
    return nil
  }

  fileprivate func findMatchingPhoto(
    in candidates: [ICloudSharedStreamPhoto], target: ICloudSharedStreamPhoto
  ) -> ICloudSharedStreamPhoto? {
    if let exact = candidates.first(where: { $0.photoGuid == target.photoGuid }) {
      return exact
    }
    if !target.masterRecordName.isEmpty {
      return candidates.first(where: { $0.masterRecordName == target.masterRecordName })
    }
    return nil
  }

  fileprivate func updateCachedPhoto(albumGuid: String, updated: ICloudSharedStreamPhoto) {
    lock.withLock {
      guard var list = cachedAssetsByGuid[albumGuid] else { return }
      let idx =
        list.firstIndex(where: { $0.photoGuid == updated.photoGuid })
        ?? (updated.masterRecordName.isEmpty
          ? nil : list.firstIndex(where: { $0.masterRecordName == updated.masterRecordName }))
      guard let hitIdx = idx else { return }
      var copy = updated
      copy.displayName = list[hitIdx].displayName
      list[hitIdx] = copy
      cachedAssetsByGuid[albumGuid] = list
    }
  }

  private func makeCdnRequest(url: URL, offset: Int64) -> URLRequest {
    var req = URLRequest(url: url)
    req.httpMethod = "GET"
    req.setValue(ICloudEndpoints.userAgent, forHTTPHeaderField: "User-Agent")
    req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    if offset > 0 {
      req.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
    }
    return req
  }

  private func markSoftError(reason: String) {
    DiagnosticLog.shared.breadcrumb("ICLOUD", "sharedstreams soft_fail reason=\(reason)")
    lock.withLock {
      softErrorMessage = L10n.tr(.icloudSharedAlbumsLoadFailed)
    }
  }

  private func deduplicateAlbums(_ albums: [ICloudSharedStreamAlbum]) -> [ICloudSharedStreamAlbum] {
    var counts: [String: Int] = [:]
    for a in albums {
      counts[a.displayName.precomposedStringWithCanonicalMapping.lowercased(), default: 0] += 1
    }
    return albums.map { album in
      let key = album.displayName.precomposedStringWithCanonicalMapping.lowercased()
      guard (counts[key] ?? 0) > 1 else { return album }
      var copy = album
      copy.displayName = "\(album.displayName) (\(String(album.albumGuid.prefix(6))))"
      return copy
    }
  }

  fileprivate func schemeForHost(_ host: String) -> String {
    let bare = host.split(separator: ":").first.map(String.init) ?? host
    if session.hostPolicy.allowInsecureLoopback
      && (bare == "127.0.0.1" || bare == "localhost" || bare == "::1")
    {
      return "http"
    }
    return "https"
  }
}

// MARK: - Strategy 1: Authenticated `webgetalbumslist` + `webgetassets` CloudKit `records`

private struct PhotoStreamLibraryStrategy: ICloudSharedStreamsStrategy {
  let strategyName = "webgetalbumslist"
  private let pageSize = 100
  private let maxPages = 500
  private let refreshBack = 5
  private let refreshAhead = 10

  func listAlbums(
    host: String, dsid: String, client: ICloudSharedStreamsClient
  ) async throws -> [ICloudSharedStreamAlbum] {
    let scheme = client.schemeForHost(host)
    guard let url = URL(string: "\(scheme)://\(host)/\(dsid)/sharedstreams/webgetalbumslist") else {
      throw ICloudError.badResponse("invalid webgetalbumslist URL")
    }
    let (data, resp) = try await client.postSharedStreams(
      url: url, body: [:], cacheHostOnRedirect: true)
    guard (200..<300).contains(resp.statusCode) else {
      client.recordShapeBreadcrumb(
        endpoint: "webgetalbumslist", status: resp.statusCode, body: data)
      throw ICloudError.http(status: resp.statusCode, message: "webgetalbumslist failed")
    }
    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let rawAlbums = obj["albums"] as? [[String: Any]]
    else {
      client.recordShapeBreadcrumb(
        endpoint: "webgetalbumslist", status: resp.statusCode, body: data)
      throw ICloudError.badResponse("webgetalbumslist missing albums array")
    }

    var out: [ICloudSharedStreamAlbum] = []
    for raw in rawAlbums {
      guard
        let guid = (raw["albumguid"] as? String) ?? (raw["albumGuid"] as? String)
          ?? (raw["guid"] as? String),
        !guid.isEmpty
      else { continue }
      let ctag =
        (raw["albumctag"] as? String) ?? (raw["albumCtag"] as? String)
        ?? (raw["ctag"] as? String) ?? ""
      let rawLoc = (raw["albumlocation"] as? String) ?? (raw["albumLocation"] as? String) ?? ""
      let loc = normalizeAndValidateAlbumLocation(
        rawLoc, fallbackScheme: scheme, fallbackHost: host, dsid: dsid, guid: guid,
        hostPolicy: client.session.hostPolicy)
      guard let validLoc = loc else { continue }
      let title = extractAlbumTitle(raw) ?? ""
      let display = ICloudNameSanitizer.displaySegment(title, fallbackId: guid)
      out.append(
        ICloudSharedStreamAlbum(
          displayName: display, albumGuid: guid, albumCtag: ctag, albumLocation: validLoc))
    }
    return out
  }

  private func buildWebGetAssetsBody(
    album: ICloudSharedStreamAlbum, offset: Int, endIndex: Int, includeCtag: Bool
  ) -> [String: Any] {
    var body: [String: Any] = [
      "albumguid": album.albumGuid,
      "offset": String(offset),
      "limit": String(endIndex),
    ]
    if includeCtag && !album.albumCtag.isEmpty {
      body["albumctag"] = album.albumCtag
    }
    return body
  }

  func listAssets(
    album: ICloudSharedStreamAlbum, client: ICloudSharedStreamsClient
  ) async throws -> [ICloudSharedStreamPhoto] {
    guard let url = URL(string: "\(album.albumLocation)/webgetassets") else {
      throw ICloudError.badResponse("invalid webgetassets URL")
    }

    var mastersByName: [String: [String: Any]] = [:]
    var orderedMasterNames: [String] = []
    var orderedAssets: [[String: Any]] = []
    var seenAssetNames = Set<String>()
    var legacyPhotos: [ICloudSharedStreamPhoto] = []
    var seenLegacyGuids = Set<String>()
    var sawCloudKitRecords = false
    var includeCtag = !album.albumCtag.isEmpty
    var offset = 0

    for _ in 0..<maxPages {
      try Task.checkCancellation()
      let endIndex = offset + pageSize
      var (data, resp) = try await client.postSharedStreams(
        url: url,
        body: buildWebGetAssetsBody(
          album: album, offset: offset, endIndex: endIndex, includeCtag: includeCtag)
      )
      if includeCtag && (resp.statusCode == 400 || resp.statusCode == 500) {
        includeCtag = false
        (data, resp) = try await client.postSharedStreams(
          url: url,
          body: buildWebGetAssetsBody(
            album: album, offset: offset, endIndex: endIndex, includeCtag: false)
        )
      }

      guard (200..<300).contains(resp.statusCode) else {
        client.recordShapeBreadcrumb(endpoint: "webgetassets", status: resp.statusCode, body: data)
        throw ICloudError.http(status: resp.statusCode, message: "webgetassets failed")
      }
      guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        client.recordShapeBreadcrumb(endpoint: "webgetassets", status: resp.statusCode, body: data)
        throw ICloudError.badResponse("webgetassets non-object JSON")
      }

      if let rawRecords = obj["records"] as? [[String: Any]] {
        sawCloudKitRecords = true
        if rawRecords.isEmpty { break }

        var pageAssets = 0
        var newAssets = 0
        var pageMasters = 0
        var newMasters = 0
        for rec in rawRecords {
          let recType = (rec["recordType"] as? String) ?? ""
          let recName = (rec["recordName"] as? String) ?? ""
          if recType == "CPLMaster" {
            pageMasters += 1
            if !recName.isEmpty {
              if mastersByName[recName] == nil {
                orderedMasterNames.append(recName)
                newMasters += 1
              }
              mastersByName[recName] = rec
            }
          } else if recType == "CPLAsset" {
            pageAssets += 1
            if recName.isEmpty || seenAssetNames.insert(recName).inserted {
              orderedAssets.append(rec)
              newAssets += 1
            }
          }
        }
        if pageAssets == 0 && pageMasters == 0 { break }
        if pageAssets > 0 {
          if newAssets == 0 || pageAssets < pageSize { break }
        } else {
          if newMasters == 0 || pageMasters < pageSize { break }
        }
        offset = endIndex
        continue
      }

      // Backward-compatible legacy `photos` / `assets` / `items` derivative payload.
      let rawList =
        (obj["photos"] as? [[String: Any]])
        ?? (obj["assets"] as? [[String: Any]])
        ?? (obj["items"] as? [[String: Any]])
      guard let list = rawList else {
        client.recordShapeBreadcrumb(endpoint: "webgetassets", status: resp.statusCode, body: data)
        throw ICloudError.badResponse("webgetassets missing records/photos array")
      }
      if list.isEmpty { break }

      var newLegacy = 0
      for item in list {
        guard
          let photo = parseSharedStreamPhoto(
            item, album: album, hostPolicy: client.session.hostPolicy)
        else { continue }
        if seenLegacyGuids.insert(photo.photoGuid).inserted {
          legacyPhotos.append(photo)
          newLegacy += 1
        }
      }
      if list.count < pageSize || newLegacy == 0 { break }
      offset = endIndex
    }

    if sawCloudKitRecords {
      return buildCloudKitSharedPhotos(
        album: album,
        orderedAssets: orderedAssets,
        orderedMasterNames: orderedMasterNames,
        mastersByName: mastersByName,
        startIndex: 0,
        hostPolicy: client.session.hostPolicy
      )
    }
    return legacyPhotos
  }

  func refreshWebGetAssetsPhoto(
    photo: ICloudSharedStreamPhoto, client: ICloudSharedStreamsClient
  ) async throws -> ICloudSharedStreamPhoto? {
    guard photo.assetIndex >= 0,
      let url = URL(string: "\(photo.album.albumLocation)/webgetassets")
    else { return nil }
    let start = max(0, photo.assetIndex - refreshBack)
    let end = photo.assetIndex + refreshAhead
    let (data, resp) = try await client.postSharedStreams(
      url: url,
      body: buildWebGetAssetsBody(
        album: photo.album, offset: start, endIndex: end, includeCtag: false)
    )
    guard (200..<300).contains(resp.statusCode),
      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let rawRecords = obj["records"] as? [[String: Any]]
    else { return nil }

    var mastersByName: [String: [String: Any]] = [:]
    var orderedMasterNames: [String] = []
    var orderedAssets: [[String: Any]] = []
    for rec in rawRecords {
      let recType = (rec["recordType"] as? String) ?? ""
      let recName = (rec["recordName"] as? String) ?? ""
      if recType == "CPLMaster", !recName.isEmpty {
        if mastersByName[recName] == nil { orderedMasterNames.append(recName) }
        mastersByName[recName] = rec
      } else if recType == "CPLAsset" {
        orderedAssets.append(rec)
      }
    }
    let windowPhotos = buildCloudKitSharedPhotos(
      album: photo.album,
      orderedAssets: orderedAssets,
      orderedMasterNames: orderedMasterNames,
      mastersByName: mastersByName,
      startIndex: start,
      hostPolicy: client.session.hostPolicy
    )
    return client.findMatchingPhoto(in: windowPhotos, target: photo)
  }

  func refreshAssetURL(
    photo: ICloudSharedStreamPhoto, client: ICloudSharedStreamsClient
  ) async throws -> URL {
    if let hit = try await refreshWebGetAssetsPhoto(photo: photo, client: client),
      let url = hit.downloadURL
    {
      client.updateCachedPhoto(albumGuid: photo.album.albumGuid, updated: hit)
      return url
    }
    let refreshed = try await listAssets(album: photo.album, client: client)
    if let match = client.findMatchingPhoto(in: refreshed, target: photo),
      let url = match.downloadURL
    {
      client.updateCachedPhoto(albumGuid: photo.album.albumGuid, updated: match)
      return url
    }
    throw ICloudError.badResponse("unable to refresh webgetassets download URL")
  }
}

// MARK: - Strategy 2: Fallback (`getchanges` + `webgetalbumview` + `webstream` + `webasseturls`)

private struct WebStreamFallbackStrategy: ICloudSharedStreamsStrategy {
  let strategyName = "getchanges_webstream"

  func listAlbums(
    host: String, dsid: String, client: ICloudSharedStreamsClient
  ) async throws -> [ICloudSharedStreamAlbum] {
    let scheme = client.schemeForHost(host)
    guard let url = URL(string: "\(scheme)://\(host)/\(dsid)/sharedstreams/getchanges") else {
      throw ICloudError.badResponse("invalid getchanges URL")
    }
    let (data, resp) = try await client.postSharedStreams(
      url: url, body: ["rootctag": NSNull()], cacheHostOnRedirect: true)
    guard (200..<300).contains(resp.statusCode) else {
      client.recordShapeBreadcrumb(endpoint: "getchanges", status: resp.statusCode, body: data)
      throw ICloudError.http(status: resp.statusCode, message: "getchanges failed")
    }
    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let rawAlbums = obj["albums"] as? [[String: Any]]
    else {
      client.recordShapeBreadcrumb(endpoint: "getchanges", status: resp.statusCode, body: data)
      throw ICloudError.badResponse("getchanges missing albums")
    }

    var albums: [ICloudSharedStreamAlbum] = []
    var missingTitleGuids: [String] = []
    for raw in rawAlbums {
      guard
        let guid = (raw["albumguid"] as? String) ?? (raw["albumGuid"] as? String)
          ?? (raw["guid"] as? String),
        !guid.isEmpty
      else { continue }
      let ctag =
        (raw["albumctag"] as? String) ?? (raw["albumCtag"] as? String)
        ?? (raw["ctag"] as? String) ?? ""
      let rawLoc = (raw["albumlocation"] as? String) ?? (raw["albumLocation"] as? String) ?? ""
      guard
        let validLoc = normalizeAndValidateAlbumLocation(
          rawLoc, fallbackScheme: scheme, fallbackHost: host, dsid: dsid, guid: guid,
          hostPolicy: client.session.hostPolicy)
      else { continue }
      let title = extractAlbumTitle(raw) ?? ""
      if title.isEmpty { missingTitleGuids.append(guid) }
      albums.append(
        ICloudSharedStreamAlbum(
          displayName: title, albumGuid: guid, albumCtag: ctag, albumLocation: validLoc))
    }

    // Resolve missing titles (and optional ctags) via webgetalbumview in batches of <= 10 GUIDs
    // with adaptive halving on batch rejection.
    if !missingTitleGuids.isEmpty {
      var viewsByGuid: [String: (name: String?, ctag: String?)] = [:]
      let effectiveHost = (try? client.resolveInitialHost()) ?? host
      let effectiveScheme = client.schemeForHost(effectiveHost)
      var queue: [[String]] = stride(from: 0, to: missingTitleGuids.count, by: 10).map { start in
        Array(missingTitleGuids[start..<min(start + 10, missingTitleGuids.count)])
      }

      while !queue.isEmpty {
        try Task.checkCancellation()
        let batch = queue.removeFirst()
        guard
          let viewURL = URL(
            string: "\(effectiveScheme)://\(effectiveHost)/\(dsid)/sharedstreams/webgetalbumview")
        else { continue }

        let result: (Data, HTTPURLResponse)?
        do {
          result = try await client.postSharedStreams(url: viewURL, body: ["albumguids": batch])
        } catch is CancellationError {
          throw CancellationError()
        } catch let err as ICloudError {
          if case .reauthRequired = err { throw err }
          if case .pcsRequired = err { throw err }
          result = nil
        } catch {
          result = nil
        }

        guard let (vData, vResp) = result else { continue }
        guard (200..<300).contains(vResp.statusCode) else {
          if [400, 413, 500, 502, 503].contains(vResp.statusCode) && batch.count > 1 {
            let mid = batch.count / 2
            queue.append(Array(batch[..<mid]))
            queue.append(Array(batch[mid...]))
          }
          continue
        }
        guard let vObj = try? JSONSerialization.jsonObject(with: vData) else { continue }
        if let dict = vObj as? [String: Any] {
          if let arr = dict["albums"] as? [[String: Any]] {
            for entry in arr {
              if let g = (entry["albumguid"] as? String) ?? (entry["albumGuid"] as? String) {
                viewsByGuid[g] = (
                  extractAlbumTitle(entry),
                  (entry["albumctag"] as? String) ?? (entry["albumCtag"] as? String)
                )
              }
            }
          } else {
            for (g, rawVal) in dict {
              if let info = rawVal as? [String: Any] {
                viewsByGuid[g] = (
                  extractAlbumTitle(info),
                  (info["albumctag"] as? String) ?? (info["albumCtag"] as? String)
                )
              }
            }
          }
        } else if let arr = vObj as? [[String: Any]] {
          for entry in arr {
            if let g = (entry["albumguid"] as? String) ?? (entry["albumGuid"] as? String) {
              viewsByGuid[g] = (
                extractAlbumTitle(entry),
                (entry["albumctag"] as? String) ?? (entry["albumCtag"] as? String)
              )
            }
          }
        }
      }

      for idx in albums.indices {
        let info = viewsByGuid[albums[idx].albumGuid]
        let rawTitle =
          albums[idx].displayName.isEmpty ? (info?.name ?? "") : albums[idx].displayName
        let effectiveCtag =
          albums[idx].albumCtag.isEmpty ? (info?.ctag ?? "") : albums[idx].albumCtag
        albums[idx] = ICloudSharedStreamAlbum(
          displayName: ICloudNameSanitizer.displaySegment(
            rawTitle, fallbackId: albums[idx].albumGuid),
          albumGuid: albums[idx].albumGuid,
          albumCtag: effectiveCtag,
          albumLocation: albums[idx].albumLocation
        )
      }
    } else {
      for idx in albums.indices {
        albums[idx].displayName = ICloudNameSanitizer.displaySegment(
          albums[idx].displayName, fallbackId: albums[idx].albumGuid)
      }
    }

    return albums
  }

  func listAssets(
    album: ICloudSharedStreamAlbum, client: ICloudSharedStreamsClient
  ) async throws -> [ICloudSharedStreamPhoto] {
    guard let streamURL = URL(string: "\(album.albumLocation)/webstream") else {
      throw ICloudError.badResponse("invalid webstream URL")
    }
    let (data, resp) = try await client.postSharedStreams(
      url: streamURL, body: ["streamCtag": NSNull()])
    guard (200..<300).contains(resp.statusCode) else {
      client.recordShapeBreadcrumb(endpoint: "webstream", status: resp.statusCode, body: data)
      throw ICloudError.http(status: resp.statusCode, message: "webstream failed")
    }
    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let rawPhotos = obj["photos"] as? [[String: Any]]
    else {
      client.recordShapeBreadcrumb(endpoint: "webstream", status: resp.statusCode, body: data)
      throw ICloudError.badResponse("webstream missing photos")
    }

    var parsed: [ICloudSharedStreamPhoto] = []
    for raw in rawPhotos {
      if let p = parseSharedStreamPhoto(raw, album: album, hostPolicy: client.session.hostPolicy) {
        parsed.append(p)
      }
    }

    // Batch resolve CDN URLs & filenames via webasseturls (<= 25 photoGuids per batch).
    let resolvedMap = try await fetchAssetURLs(
      photoGuids: parsed.map(\.photoGuid), album: album, client: client)

    for idx in parsed.indices {
      if let full = resolvedMap[parsed[idx].checksum] {
        parsed[idx].downloadURL = full.url
        parsed[idx].urlExpiry = full.expiry
        if let extracted = full.filename, !extracted.isEmpty {
          parsed[idx].displayName = ICloudNameSanitizer.displaySegment(
            extracted, fallbackId: parsed[idx].photoGuid)
        }
      }
      if let thumbCs = parsed[idx].thumbChecksum, let thumb = resolvedMap[thumbCs] {
        parsed[idx].thumbnailURL = thumb.url
      }
      parsed[idx].previewURL =
        parsed[idx].isVideo ? parsed[idx].thumbnailURL : parsed[idx].downloadURL
    }
    return parsed
  }

  func refreshAssetURL(
    photo: ICloudSharedStreamPhoto, client: ICloudSharedStreamsClient
  ) async throws -> URL {
    let resolvedMap = try await fetchAssetURLs(
      photoGuids: [photo.photoGuid], album: photo.album, client: client)
    if let hit = resolvedMap[photo.checksum] {
      return hit.url
    }
    throw ICloudError.badResponse("webasseturls missing checksum \(photo.checksum)")
  }

  private struct ResolvedAssetLocation {
    let url: URL
    let filename: String?
    let expiry: Date?
  }

  private func fetchAssetURLs(
    photoGuids: [String],
    album: ICloudSharedStreamAlbum,
    client: ICloudSharedStreamsClient
  ) async throws -> [String: ResolvedAssetLocation] {
    guard !photoGuids.isEmpty else { return [:] }
    guard let assetURL = URL(string: "\(album.albumLocation)/webasseturls") else {
      throw ICloudError.badResponse("invalid webasseturls URL")
    }
    var out: [String: ResolvedAssetLocation] = [:]
    for start in stride(from: 0, to: photoGuids.count, by: 25) {
      try Task.checkCancellation()
      let batch = Array(photoGuids[start..<min(start + 25, photoGuids.count)])
      let (data, resp) = try await client.postSharedStreams(
        url: assetURL, body: ["photoGuids": batch])
      guard (200..<300).contains(resp.statusCode) else {
        client.recordShapeBreadcrumb(endpoint: "webasseturls", status: resp.statusCode, body: data)
        throw ICloudError.http(status: resp.statusCode, message: "webasseturls failed")
      }
      guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        continue
      }
      let locations = obj["locations"] as? [String: [String: Any]] ?? [:]
      let items = obj["items"] as? [String: [String: Any]] ?? [:]

      for (checksum, item) in items {
        guard let urlLocation = item["url_location"] as? String,
          let urlPath = item["url_path"] as? String,
          !urlLocation.isEmpty, !urlPath.isEmpty
        else { continue }
        let locMeta = locations[urlLocation]
        let scheme = (locMeta?["scheme"] as? String)?.lowercased() ?? "https"
        let host =
          (locMeta?["hosts"] as? [String])?.first(where: { !$0.isEmpty }) ?? urlLocation
        let normalizedPath = urlPath.hasPrefix("/") ? urlPath : "/\(urlPath)"
        let fullStr = "\(scheme)://\(host)\(normalizedPath)"
        let fullURL: URL
        do {
          fullURL = try client.session.hostPolicy.parseTrustedURL(fullStr)
        } catch {
          continue
        }
        let expiry = ICloudDriveItem.parseDate(item["url_expiry"])
        let filename = extractFilenameFromURLPath(normalizedPath)
        out[checksum] = ResolvedAssetLocation(url: fullURL, filename: filename, expiry: expiry)
      }
    }
    return out
  }
}

// MARK: - CloudKit `webgetassets` Record Parsing (`CPLMaster` + `CPLAsset`)

private let sharedUtiExtensions: [String: String] = [
  "public.jpeg": ".jpg",
  "public.png": ".png",
  "public.heic": ".heic",
  "public.heif": ".heif",
  "public.tiff": ".tiff",
  "public.mpeg-4": ".mp4",
  "com.apple.quicktime-movie": ".mov",
  "com.compuserve.gif": ".gif",
  "com.adobe.raw-image": ".dng",
  "public.avif": ".avif",
  "org.webmproject.webp": ".webp",
  "public.mpeg-2-video": ".m2v",
  "com.apple.m4v-video": ".m4v",
  "public.avi": ".avi",
  "public.image": ".heic",
]

private let sharedVideoUtis: Set<String> = [
  "public.mpeg-4",
  "com.apple.quicktime-movie",
  "com.apple.m4v-video",
  "public.mpeg-2-video",
  "public.avi",
]

private let sharedVideoExtensions: [String] = [".mov", ".mp4", ".m4v", ".avi", ".3gp"]
private let sharedImageExtensions: [String] = [
  ".jpg", ".jpeg", ".heic", ".heif", ".png", ".gif", ".webp", ".tif", ".tiff", ".dng",
]

private struct CkSharedRendition {
  let url: URL
  let size: Int64
  let fileType: String
  let checksum: String
}

private func buildCloudKitSharedPhotos(
  album: ICloudSharedStreamAlbum,
  orderedAssets: [[String: Any]],
  orderedMasterNames: [String],
  mastersByName: [String: [String: Any]],
  startIndex: Int,
  hostPolicy: ICloudHostPolicy
) -> [ICloudSharedStreamPhoto] {
  var out: [ICloudSharedStreamPhoto] = []
  if !orderedAssets.isEmpty {
    for (idx, assetObj) in orderedAssets.enumerated() {
      let assetFields = assetObj["fields"] as? [String: Any] ?? [:]
      if parseCKBoolFlag(assetFields["isDeleted"]) || parseCKBoolFlag(assetFields["isExpunged"]) {
        continue
      }
      let masterRef =
        ((assetFields["masterRef"] as? [String: Any])?["value"] as? [String: Any])?["recordName"]
        as? String
      guard let mRef = masterRef, let masterObj = mastersByName[mRef] else { continue }
      if let photo = buildCloudKitSharedPhoto(
        album: album,
        masterObj: masterObj,
        assetObj: assetObj,
        assetIndex: startIndex + idx,
        hostPolicy: hostPolicy
      ) {
        out.append(photo)
      }
    }
  } else if !orderedMasterNames.isEmpty {
    for (idx, mName) in orderedMasterNames.enumerated() {
      guard let masterObj = mastersByName[mName] else { continue }
      let masterFields = masterObj["fields"] as? [String: Any] ?? [:]
      if parseCKBoolFlag(masterFields["isDeleted"]) || parseCKBoolFlag(masterFields["isExpunged"]) {
        continue
      }
      if let photo = buildCloudKitSharedPhoto(
        album: album,
        masterObj: masterObj,
        assetObj: nil,
        assetIndex: startIndex + idx,
        hostPolicy: hostPolicy
      ) {
        out.append(photo)
      }
    }
  }
  return out
}

private func buildCloudKitSharedPhoto(
  album: ICloudSharedStreamAlbum,
  masterObj: [String: Any],
  assetObj: [String: Any]?,
  assetIndex: Int,
  hostPolicy: ICloudHostPolicy
) -> ICloudSharedStreamPhoto? {
  let masterName = (masterObj["recordName"] as? String) ?? ""
  let assetName =
    (assetObj?["recordName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? masterName
  guard !assetName.isEmpty else { return nil }

  let masterFields = masterObj["fields"] as? [String: Any] ?? [:]
  let assetFields = assetObj?["fields"] as? [String: Any] ?? [:]

  let resOriginal = parseCkSharedRendition(
    masterFields, prefix: "resOriginal", hostPolicy: hostPolicy)
  let resJPEGFull =
    parseCkSharedRendition(assetFields, prefix: "resJPEGFull", hostPolicy: hostPolicy)
    ?? parseCkSharedRendition(masterFields, prefix: "resJPEGFull", hostPolicy: hostPolicy)
  let resJPEGLarge =
    parseCkSharedRendition(assetFields, prefix: "resJPEGLarge", hostPolicy: hostPolicy)
    ?? parseCkSharedRendition(masterFields, prefix: "resJPEGLarge", hostPolicy: hostPolicy)
  let resJPEGMed =
    parseCkSharedRendition(assetFields, prefix: "resJPEGMed", hostPolicy: hostPolicy)
    ?? parseCkSharedRendition(masterFields, prefix: "resJPEGMed", hostPolicy: hostPolicy)
  let resJPEGThumb =
    parseCkSharedRendition(assetFields, prefix: "resJPEGThumb", hostPolicy: hostPolicy)
    ?? parseCkSharedRendition(masterFields, prefix: "resJPEGThumb", hostPolicy: hostPolicy)
  let resVidFull =
    parseCkSharedRendition(assetFields, prefix: "resVidFull", hostPolicy: hostPolicy)
    ?? parseCkSharedRendition(masterFields, prefix: "resVidFull", hostPolicy: hostPolicy)
  let resVidMed =
    parseCkSharedRendition(assetFields, prefix: "resVidMed", hostPolicy: hostPolicy)
    ?? parseCkSharedRendition(masterFields, prefix: "resVidMed", hostPolicy: hostPolicy)
  let resVidSmall =
    parseCkSharedRendition(assetFields, prefix: "resVidSmall", hostPolicy: hostPolicy)
    ?? parseCkSharedRendition(masterFields, prefix: "resVidSmall", hostPolicy: hostPolicy)
  let hasLiveCompl =
    parseCkSharedRendition(masterFields, prefix: "resOriginalVidCompl", hostPolicy: hostPolicy)
    != nil

  let decodedFilename =
    decodeFilenameEnc(masterFields["filenameEnc"]) ?? decodeFilenameEnc(assetFields["filenameEnc"])
  let itemType =
    ((masterFields["itemType"] as? [String: Any])?["value"] as? String)?
    .trimmingCharacters(in: .whitespacesAndNewlines)
  let origFileType = resOriginal?.fileType.isEmpty == false ? resOriginal?.fileType : nil

  let isVideo = detectCloudKitVideo(
    itemType: itemType,
    origFileType: origFileType,
    filename: decodedFilename,
    hasVideoRendition: resVidFull != nil || resVidMed != nil || resVidSmall != nil,
    hasLiveCompanion: hasLiveCompl
  )

  let origIsImage = origFileType.map(isImageUti) ?? false
  let downloadRendition: CkSharedRendition?
  if isVideo {
    downloadRendition =
      [origIsImage ? nil : resOriginal, resVidFull, resVidMed, resVidSmall, resOriginal]
      .compactMap { $0 }.first
  } else {
    downloadRendition =
      [resOriginal, resJPEGFull, resJPEGLarge, resJPEGMed, resJPEGThumb]
      .compactMap { $0 }.first
  }
  guard let download = downloadRendition else { return nil }

  let thumbRendition: CkSharedRendition?
  if isVideo {
    thumbRendition =
      [resJPEGThumb, resJPEGMed, resJPEGLarge, resJPEGFull, origIsImage ? resOriginal : nil]
      .compactMap { $0 }.first
  } else {
    thumbRendition =
      [resJPEGThumb, resJPEGMed, resJPEGLarge, resJPEGFull, resOriginal]
      .compactMap { $0 }.first
  }

  let previewRendition: CkSharedRendition?
  if isVideo {
    previewRendition =
      [resJPEGMed, resJPEGLarge, resJPEGFull, resJPEGThumb]
      .compactMap { $0 }.first
  } else {
    previewRendition =
      [resJPEGFull, resOriginal, resJPEGLarge, resJPEGMed, resJPEGThumb]
      .compactMap { $0 }.first
  }

  let fallbackExt =
    itemType.flatMap { sharedUtiExtensions[$0.lowercased()] }
    ?? (download.fileType.isEmpty ? nil : sharedUtiExtensions[download.fileType.lowercased()])
    ?? (isVideo ? ".mp4" : ".jpg")
  let rawName =
    (decodedFilename?.isEmpty == false ? decodedFilename! : "\(assetName)\(fallbackExt)")
  let display = ICloudNameSanitizer.displaySegment(rawName, fallbackId: assetName)

  let dateCreated =
    parseCKDateField(masterFields["originalCreationDate"])
    ?? parseCKDateField(assetFields["assetDate"])
    ?? parseCKDateField(assetFields["addedDate"])
    ?? parseCKDateField(assetFields["batchCreateDate"])

  return ICloudSharedStreamPhoto(
    displayName: display,
    photoGuid: assetName,
    checksum: download.checksum.isEmpty
      ? (masterName.isEmpty ? assetName : masterName) : download.checksum,
    thumbChecksum: thumbRendition?.checksum.isEmpty == false ? thumbRendition?.checksum : nil,
    size: max(0, download.size),
    dateCreated: dateCreated,
    isVideo: isVideo,
    downloadURL: download.url,
    thumbnailURL: thumbRendition?.url,
    previewURL: previewRendition?.url,
    urlExpiry: Date().addingTimeInterval(150 * 60),
    album: album,
    sourceKind: .webgetassets,
    assetIndex: assetIndex,
    masterRecordName: masterName
  )
}

private func parseCkSharedRendition(
  _ fields: [String: Any], prefix: String, hostPolicy: ICloudHostPolicy
) -> CkSharedRendition? {
  guard let resField = fields["\(prefix)Res"] as? [String: Any],
    let resVal = resField["value"] as? [String: Any],
    let rawURL = (resVal["downloadURL"] as? String)?
      .trimmingCharacters(in: .whitespacesAndNewlines),
    !rawURL.isEmpty,
    let trustedURL = try? hostPolicy.parseTrustedURL(rawURL)
  else { return nil }

  let inlineSize = parseFlexibleInt64(resVal["size"]) ?? 0
  let fieldSize = parseFlexibleInt64((fields["\(prefix)FileSize"] as? [String: Any])?["value"]) ?? 0
  let size = inlineSize > 0 ? inlineSize : max(0, fieldSize)
  let fileType =
    ((fields["\(prefix)FileType"] as? [String: Any])?["value"] as? String)?
    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  let checksum =
    (resVal["fileChecksum"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    ?? ((fields["\(prefix)Fingerprint"] as? [String: Any])?["value"] as? String)
    .flatMap { $0.isEmpty ? nil : $0 }
    ?? ""
  return CkSharedRendition(url: trustedURL, size: size, fileType: fileType, checksum: checksum)
}

private func decodeFilenameEnc(_ raw: Any?) -> String? {
  guard let dict = raw as? [String: Any],
    let value = dict["value"] as? String, !value.isEmpty
  else { return nil }
  if let type = dict["type"] as? String, type.caseInsensitiveCompare("STRING") == .orderedSame {
    return value
  }
  if let decoded = Data(base64Encoded: value),
    let str = String(data: decoded, encoding: .utf8),
    !str.isEmpty
  {
    return str
  }
  return value.contains(".") ? value : nil
}

private func detectCloudKitVideo(
  itemType: String?,
  origFileType: String?,
  filename: String?,
  hasVideoRendition: Bool,
  hasLiveCompanion: Bool
) -> Bool {
  if let uti = itemType, !uti.isEmpty {
    let lower = uti.lowercased()
    if sharedVideoUtis.contains(lower) || lower.contains("video") || lower.contains("movie") {
      return true
    }
    if isImageUti(lower) { return false }
  }
  let lowerName = (filename ?? "").lowercased()
  if sharedVideoExtensions.contains(where: { lowerName.hasSuffix($0) }) { return true }
  if sharedImageExtensions.contains(where: { lowerName.hasSuffix($0) }) { return false }
  if hasVideoRendition && !hasLiveCompanion { return true }
  if let orig = origFileType, !orig.isEmpty {
    let lowerOrig = orig.lowercased()
    if sharedVideoUtis.contains(lowerOrig) || lowerOrig.contains("video")
      || lowerOrig.contains("movie")
    {
      return true
    }
    if isImageUti(lowerOrig) { return false }
  }
  return false
}

private func isImageUti(_ uti: String) -> Bool {
  let lower = uti.lowercased()
  return lower == "public.jpeg" || lower == "public.heic" || lower == "public.heif"
    || lower == "public.png" || lower == "public.tiff" || lower == "com.compuserve.gif"
    || lower == "org.webmproject.webp" || lower == "public.avif" || lower == "public.image"
    || lower.contains("image") || lower.contains("raw")
}

private func parseCKBoolFlag(_ raw: Any?) -> Bool {
  guard let dict = raw as? [String: Any], let val = dict["value"] else { return false }
  if let b = val as? Bool { return b }
  if let n = val as? NSNumber { return n.intValue != 0 }
  if let s = val as? String {
    return s == "1" || s.caseInsensitiveCompare("true") == .orderedSame
  }
  return false
}

private func parseCKDateField(_ raw: Any?) -> Date? {
  guard let dict = raw as? [String: Any] else { return nil }
  return ICloudDriveItem.parseDate(dict["value"])
}

// MARK: - Shared Helpers for SharedStreams Strategies

private func extractAlbumTitle(_ raw: [String: Any]) -> String? {
  let attrs = raw["attributes"] as? [String: Any]
  let candidates: [String?] = [
    attrs?["name"] as? String,
    raw["albumname"] as? String,
    raw["albumName"] as? String,
    raw["name"] as? String,
    raw["streamName"] as? String,
  ]
  return candidates.compactMap { $0 }.first { !$0.isEmpty }
}

private func normalizeAndValidateAlbumLocation(
  _ raw: String,
  fallbackScheme: String,
  fallbackHost: String,
  dsid: String,
  guid: String,
  hostPolicy: ICloudHostPolicy
) -> String? {
  let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
  let candidate: String
  if trimmed.isEmpty {
    candidate = "\(fallbackScheme)://\(fallbackHost)/\(dsid)/sharedstreams/\(guid)"
  } else if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
    candidate = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
  } else {
    let host = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
    candidate = "\(fallbackScheme)://\(host)/\(dsid)/sharedstreams/\(guid)"
  }
  guard let url = URL(string: candidate), hostPolicy.isCookieEligible(url) else { return nil }
  do {
    try hostPolicy.validate(url)
    return candidate
  } catch {
    return nil
  }
}

private func parseSharedStreamPhoto(
  _ raw: [String: Any],
  album: ICloudSharedStreamAlbum,
  hostPolicy: ICloudHostPolicy
) -> ICloudSharedStreamPhoto? {
  guard let guid = (raw["photoGuid"] as? String) ?? (raw["assetGuid"] as? String), !guid.isEmpty
  else { return nil }
  let mediaType = ((raw["mediaAssetType"] as? String) ?? "").lowercased()
  let isVideo = mediaType == "video"
  let dateCreated = ICloudDriveItem.parseDate(raw["dateCreated"])
  let derivatives = raw["derivatives"] as? [String: [String: Any]] ?? [:]

  var bestFullKey = ""
  var bestFullSize: Int64 = -1
  var bestFullChecksum = ""
  var bestFullURL: URL?

  var bestThumbMinDim = Int.max
  var bestThumbChecksum: String?
  var bestThumbURL: URL?

  for (key, deriv) in derivatives {
    let fileSize = parseFlexibleInt64(deriv["fileSize"]) ?? 0
    let width = parseFlexibleInt(deriv["width"]) ?? 0
    let height = parseFlexibleInt(deriv["height"]) ?? 0
    let checksum = (deriv["checksum"] as? String) ?? ""
    let directURL: URL? = (deriv["url"] as? String).flatMap { try? hostPolicy.parseTrustedURL($0) }
    let isPoster = key.caseInsensitiveCompare("PosterFrame") == .orderedSame

    if !(isVideo && isPoster) {
      if fileSize > bestFullSize || bestFullKey.isEmpty {
        bestFullKey = key
        bestFullSize = fileSize
        bestFullChecksum = checksum
        bestFullURL = directURL
      }
    }

    if isVideo && isPoster {
      bestThumbChecksum = checksum.isEmpty ? bestThumbChecksum : checksum
      bestThumbURL = directURL ?? bestThumbURL
    } else if !isVideo {
      let maxDim = max(width, height)
      if maxDim >= 240 && maxDim < bestThumbMinDim {
        bestThumbMinDim = maxDim
        bestThumbChecksum = checksum.isEmpty ? bestThumbChecksum : checksum
        bestThumbURL = directURL ?? bestThumbURL
      }
    }
  }

  let directName = (raw["filename"] as? String) ?? (raw["caption"] as? String)
  let urlDerivedName = bestFullURL.flatMap { extractFilenameFromURLPath($0.path) }
  let defaultExt = isVideo ? ".mov" : ".jpg"
  let rawName =
    (directName?.isEmpty == false ? directName : nil)
    ?? urlDerivedName
    ?? "\(guid)\(defaultExt)"
  let display = ICloudNameSanitizer.displaySegment(rawName, fallbackId: guid)

  return ICloudSharedStreamPhoto(
    displayName: display,
    photoGuid: guid,
    checksum: bestFullChecksum.isEmpty ? guid : bestFullChecksum,
    thumbChecksum: bestThumbChecksum,
    size: max(0, bestFullSize),
    dateCreated: dateCreated,
    isVideo: isVideo,
    downloadURL: bestFullURL,
    thumbnailURL: bestThumbURL,
    previewURL: isVideo ? bestThumbURL : bestFullURL,
    urlExpiry: nil,
    album: album,
    sourceKind: .webstream
  )
}

private func extractFilenameFromURLPath(_ urlPath: String) -> String? {
  let noQuery = urlPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? urlPath
  guard let slash = noQuery.lastIndex(of: "/") else { return nil }
  let tail = String(noQuery[noQuery.index(after: slash)...])
  guard !tail.isEmpty else { return nil }
  return tail.removingPercentEncoding ?? tail
}

private func parseFlexibleInt64(_ raw: Any?) -> Int64? {
  if let n = raw as? NSNumber { return n.int64Value }
  if let s = raw as? String {
    return Int64(s) ?? Double(s).map { Int64($0) }
  }
  return nil
}

private func parseFlexibleInt(_ raw: Any?) -> Int? {
  if let n = raw as? NSNumber { return n.intValue }
  if let s = raw as? String {
    return Int(s) ?? Double(s).map { Int($0) }
  }
  return nil
}
