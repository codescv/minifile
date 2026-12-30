import Foundation

public struct ICloudDriveItem: Equatable, Hashable, Sendable {
  public var drivewsid: String
  public var docwsid: String
  public var itemId: String
  public var zone: String
  public var name: String
  public var fileExtension: String
  public var type: String
  public var etag: String
  public var parentId: String
  public var size: Int64
  public var dateModified: Date?
  public var dateCreated: Date?
  public var directChildrenCount: Int64
  public var status: String

  public init(
    drivewsid: String,
    docwsid: String = "",
    itemId: String = "",
    zone: String = ICloudDriveClient.defaultZone,
    name: String = "",
    fileExtension: String = "",
    type: String = "FILE",
    etag: String = "",
    parentId: String = "",
    size: Int64 = 0,
    dateModified: Date? = nil,
    dateCreated: Date? = nil,
    directChildrenCount: Int64 = 0,
    status: String = "OK"
  ) {
    self.drivewsid = drivewsid
    self.docwsid = docwsid.isEmpty ? ICloudDriveClient.docIdFromDriveId(drivewsid) : docwsid
    self.itemId = itemId
    self.zone = zone.isEmpty ? ICloudDriveClient.zoneFromDriveId(drivewsid) : zone
    self.name = name
    self.fileExtension = fileExtension
    self.type = type
    self.etag = etag
    self.parentId = parentId
    self.size = size
    self.dateModified = dateModified
    self.dateCreated = dateCreated
    self.directChildrenCount = directChildrenCount
    self.status = status
  }

  public var isFolder: Bool {
    type == "FOLDER" || type == "APP_CONTAINER" || type == "APP_LIBRARY"
  }

  public var rawFullName: String {
    fileExtension.isEmpty ? name : "\(name).\(fileExtension)"
  }

  public var sanitizedDisplayName: String {
    ICloudNameSanitizer.displaySegment(rawFullName, fallbackId: drivewsid)
  }

  public static func parse(json: [String: Any]) -> ICloudDriveItem? {
    guard let drivewsid = json["drivewsid"] as? String, !drivewsid.isEmpty else { return nil }
    let docwsid = (json["docwsid"] as? String) ?? ICloudDriveClient.docIdFromDriveId(drivewsid)
    let itemId = (json["item_id"] as? String) ?? ""
    let zoneRaw = (json["zone"] as? String) ?? ""
    let zone = zoneRaw.isEmpty ? ICloudDriveClient.zoneFromDriveId(drivewsid) : zoneRaw
    let name = (json["name"] as? String) ?? ""
    let ext = (json["extension"] as? String) ?? ""
    let type = (json["type"] as? String) ?? "FILE"
    let etag = (json["etag"] as? String) ?? ""
    let parentId = (json["parentId"] as? String) ?? ""
    let size = parseInt64(json["size"]) ?? 0
    let directChildrenCount = parseInt64(json["directChildrenCount"]) ?? 0
    let status = (json["status"] as? String) ?? "OK"
    let modified = parseDate(json["dateModified"]) ?? parseDate(json["dateChanged"])
    let created = parseDate(json["dateCreated"])
    return ICloudDriveItem(
      drivewsid: drivewsid,
      docwsid: docwsid,
      itemId: itemId,
      zone: zone,
      name: name,
      fileExtension: ext,
      type: type,
      etag: etag,
      parentId: parentId,
      size: size,
      dateModified: modified,
      dateCreated: created,
      directChildrenCount: directChildrenCount,
      status: status
    )
  }

  static func parseInt64(_ raw: Any?) -> Int64? {
    if let n = raw as? NSNumber { return n.int64Value }
    if let s = raw as? String { return Int64(s) }
    return nil
  }

  static func parseDate(_ raw: Any?) -> Date? {
    if let n = raw as? NSNumber {
      let v = n.doubleValue
      return v > 10_000_000_000
        ? Date(timeIntervalSince1970: v / 1000.0) : Date(timeIntervalSince1970: v)
    }
    guard let str = raw as? String, !str.isEmpty else { return nil }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: str) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: str)
  }
}

/// Wire client for iCloud Drive (`drivews` + `docws` + fail-soft `storageUsageInfo`).
public final class ICloudDriveClient: @unchecked Sendable {
  public static let defaultZone = "com.apple.CloudDocs"
  public static let rootDrivewsId = "FOLDER::com.apple.CloudDocs::root"

  public let session: ICloudSessionClient
  private let retryBaseDelayNanos: UInt64

  public init(session: ICloudSessionClient, retryBaseDelayNanos: UInt64 = 150_000_000) {
    self.session = session
    self.retryBaseDelayNanos = retryBaseDelayNanos
  }

  // MARK: - Drive ID Helpers

  public static func deconstructDriveId(_ id: String) -> (
    docType: String, zone: String, docId: String
  ) {
    let parts = id.components(separatedBy: "::")
    guard parts.count >= 3 else { return ("", defaultZone, id) }
    let zone = parts[1].isEmpty ? defaultZone : parts[1]
    return (parts[0], zone, parts[2])
  }

  public static func zoneFromDriveId(_ id: String) -> String {
    deconstructDriveId(id).zone
  }

  public static func docIdFromDriveId(_ id: String) -> String {
    let parts = id.components(separatedBy: "::")
    return parts.last ?? id
  }

  private func driveEndpoint() throws -> String {
    guard let ws = session.webservice(for: "drivews"), !ws.url.isEmpty else {
      throw ICloudError.serviceUnavailable("drivews")
    }
    return ws.url.hasSuffix("/") ? String(ws.url.dropLast()) : ws.url
  }

  private func docsEndpoint() throws -> String {
    guard let ws = session.webservice(for: "docws"), !ws.url.isEmpty else {
      throw ICloudError.serviceUnavailable("docws")
    }
    return ws.url.hasSuffix("/") ? String(ws.url.dropLast()) : ws.url
  }

  private func encodePathComponent(_ value: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
  }

  // MARK: - List Folder

  public func listFolder(drivewsid: String) async throws -> [ICloudDriveItem] {
    try await session.ensureWebservicesLoaded()
    return try await ICloudRetryPolicy.runIdempotent(baseDelayNanoseconds: retryBaseDelayNanos) {
      let bodyData = try JSONSerialization.data(withJSONObject: [
        [
          "drivewsid": drivewsid,
          "partialData": false,
          "includeHierarchy": false,
        ]
      ])
      let (data, resp) = try await session.sendAuthorized(pcsService: .drive) {
        let base = try self.driveEndpoint()
        guard let url = URL(string: "\(base)/retrieveItemDetailsInFolders") else {
          throw ICloudError.badResponse("invalid retrieveItemDetailsInFolders URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        for (k, v) in self.session.commonHeaders(for: url, includeCookies: true) {
          req.setValue(v, forHTTPHeaderField: k)
        }
        req.httpBody = bodyData
        return req
      }
      guard (200..<300).contains(resp.statusCode) else {
        throw ICloudError.http(
          status: resp.statusCode, message: "retrieveItemDetailsInFolders failed")
      }
      guard let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
        let folderObj = arr.first
      else {
        throw ICloudError.badResponse("malformed folder details response")
      }
      if let status = folderObj["status"] as? String, status != "OK" {
        if status == "NOT_FOUND" {
          throw VfsError.notFound(drivewsid)
        }
        throw ICloudError.badResponse("folder status \(status)")
      }
      let rawItems = folderObj["items"] as? [[String: Any]] ?? []
      return rawItems.compactMap(ICloudDriveItem.parse(json:))
    }
  }

  // MARK: - Download

  public func downloadURL(for drivewsid: String) async throws -> URL {
    try await session.ensureWebservicesLoaded()
    let (_, zone, docId) = Self.deconstructDriveId(drivewsid)
    return try await ICloudRetryPolicy.runIdempotent(baseDelayNanoseconds: retryBaseDelayNanos) {
      let (data, resp) = try await session.sendAuthorized(pcsService: .drive) {
        let base = try self.docsEndpoint()
        var comps = URLComponents(
          string: "\(base)/ws/\(self.encodePathComponent(zone))/download/by_id")!
        comps.queryItems = [URLQueryItem(name: "document_id", value: docId)]
        guard let url = comps.url else {
          throw ICloudError.badResponse("invalid download/by_id URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        for (k, v) in self.session.commonHeaders(for: url, includeCookies: true) {
          req.setValue(v, forHTTPHeaderField: k)
        }
        return req
      }
      guard (200..<300).contains(resp.statusCode) else {
        throw ICloudError.http(status: resp.statusCode, message: "download/by_id failed")
      }
      guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw ICloudError.badResponse("malformed download/by_id response")
      }
      let tokenURLStr =
        ((obj["data_token"] as? [String: Any])?["url"] as? String)
        ?? ((obj["package_token"] as? [String: Any])?["url"] as? String)
      guard let urlStr = tokenURLStr, !urlStr.isEmpty else {
        throw ICloudError.badResponse("missing data_token/package_token url")
      }
      return try self.session.hostPolicy.parseTrustedURL(urlStr)
    }
  }

  /// Opens a true streaming reader for a Drive file (0-byte shortcut; Range + 330/3xx + NO cookies
  /// on `*.icloud-content.com(.cn)` + single reconnect with fresh `download/by_id`).
  public func openDownloadStream(item: ICloudDriveItem, offset: Int64) async throws -> VfsReadStream
  {
    if item.size == 0 {
      return DataReadStream(Data())
    }
    let url = try await downloadURL(for: item.drivewsid)
    let req = makeDownloadRequest(url: url, offset: offset)
    let drivewsid = item.drivewsid
    return try await session.transport.openStream(
      req,
      offset: offset,
      hostPolicy: session.hostPolicy,
      reconnect: { [weak self] resumeOffset in
        guard let self = self else { throw ICloudError.cancelled }
        let freshURL = try await self.downloadURL(for: drivewsid)
        return self.makeDownloadRequest(url: freshURL, offset: resumeOffset)
      }
    )
  }

  public func makeDownloadRequest(url: URL, offset: Int64 = 0) -> URLRequest {
    var req = URLRequest(url: url)
    req.httpMethod = "GET"
    req.setValue(ICloudEndpoints.userAgent, forHTTPHeaderField: "User-Agent")
    req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    if offset > 0 {
      req.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
    }
    if session.hostPolicy.isCookieEligible(url) {
      let cookieStr = ICloudCookieParser.serialize(session.currentSecrets.cookies)
      if !cookieStr.isEmpty {
        req.setValue(cookieStr, forHTTPHeaderField: "Cookie")
      }
    }
    return req
  }

  // MARK: - 3-Step Upload (Overwrite-After-Upload Safety)

  /// Runs the 3-step `docws` upload (`upload/web` -> single-temp-file multipart POST -> trash
  /// pre-existing file ONLY AFTER Step B succeeds -> `update/documents`).
  public func uploadFile(
    parentDrivewsid: String,
    filename: String,
    mimeType: String,
    prepared: ICloudPreparedMultipartUpload,
    existingItem: ICloudDriveItem?
  ) async throws -> ICloudDriveItem {
    try await session.ensureWebservicesLoaded()
    let (_, zone, startingDocId) = Self.deconstructDriveId(parentDrivewsid)
    let cleanMime =
      mimeType.split(separator: ";").first.map(String.init) ?? "application/octet-stream"

    // Step A: POST {docws}/ws/{zone}/upload/web
    let initBody = try JSONSerialization.data(withJSONObject: [
      "filename": filename,
      "type": "FILE",
      "size": String(prepared.payloadSize),
      "content_type": cleanMime,
    ])
    let (initData, initResp) = try await session.sendAuthorized(pcsService: .drive) {
      let base = try self.docsEndpoint()
      guard let url = URL(string: "\(base)/ws/\(self.encodePathComponent(zone))/upload/web") else {
        throw ICloudError.badResponse("invalid upload/web URL")
      }
      var req = URLRequest(url: url)
      req.httpMethod = "POST"
      for (k, v) in self.session.commonHeaders(for: url, includeCookies: true) {
        req.setValue(v, forHTTPHeaderField: k)
      }
      req.httpBody = initBody
      return req
    }
    if prepared.payloadSize == 0 && [400, 422, 500].contains(initResp.statusCode) {
      throw ICloudError.emptyFileUnsupported
    }
    guard (200..<300).contains(initResp.statusCode) else {
      throw ICloudError.http(status: initResp.statusCode, message: "upload/web failed")
    }
    guard let initArr = try JSONSerialization.jsonObject(with: initData) as? [[String: Any]],
      let firstInit = initArr.first,
      let uploadURLStr = firstInit["url"] as? String,
      let documentId = firstInit["document_id"] as? String, !documentId.isEmpty
    else {
      throw ICloudError.badResponse("malformed upload/web response")
    }
    let uploadURL = try session.hostPolicy.parseTrustedURL(uploadURLStr)

    // Step B: Stream single multipart temp file to uploadResp.url
    var uploadReq = URLRequest(url: uploadURL)
    uploadReq.httpMethod = "POST"
    for (k, v) in session.commonHeaders(
      for: uploadURL,
      includeCookies: session.hostPolicy.isCookieEligible(uploadURL),
      contentType: prepared.contentType
    ) {
      uploadReq.setValue(v, forHTTPHeaderField: k)
    }
    uploadReq.setValue(String(prepared.contentLength), forHTTPHeaderField: "Content-Length")

    let (upData, upResp) = try await session.transport.upload(uploadReq, fromFile: prepared.fileURL)
    session.absorbResponse(upResp, from: uploadURL)
    if prepared.payloadSize == 0 && [400, 422, 500].contains(upResp.statusCode) {
      throw ICloudError.emptyFileUnsupported
    }
    guard (200..<300).contains(upResp.statusCode) else {
      throw ICloudError.http(status: upResp.statusCode, message: "content upload failed")
    }
    let upObj = (try? JSONSerialization.jsonObject(with: upData) as? [String: Any]) ?? [:]
    let singleFile = upObj["singleFile"] as? [String: Any] ?? [:]

    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    var dataDict: [String: Any] = [:]
    let receipt = (singleFile["receipt"] as? String) ?? ""
    if prepared.payloadSize > 0 && receipt.isEmpty {
      throw ICloudError.badResponse("content upload response missing receipt")
    }
    if !receipt.isEmpty {
      dataDict["receipt"] = receipt
    }
    if let sig = singleFile["fileChecksum"] as? String, !sig.isEmpty {
      dataDict["signature"] = sig
    }
    if let refSig = singleFile["referenceChecksum"] as? String, !refSig.isEmpty {
      dataDict["reference_signature"] = refSig
    }
    if let wrap = singleFile["wrappingKey"] as? String, !wrap.isEmpty {
      dataDict["wrapping_key"] = wrap
    }
    let uploadedSize = ICloudDriveItem.parseInt64(singleFile["size"]) ?? prepared.payloadSize
    if uploadedSize > 0 {
      dataDict["size"] = uploadedSize
    }

    let updatePayload: [String: Any] = [
      "allow_conflict": true,
      "btime": nowMs,
      "mtime": nowMs,
      "command": "add_file",
      "create_short_guid": true,
      "document_id": documentId,
      "data": dataDict,
      "file_flags": [
        "is_executable": false,
        "is_hidden": false,
        "is_writable": true,
      ],
      "path": [
        "path": filename,
        "starting_document_id": startingDocId,
      ],
    ]
    let updateBody = try JSONSerialization.data(withJSONObject: updatePayload)
    let payloadSize = prepared.payloadSize

    // Overwrite-after-upload safety (Blocking #1 + N7): once Step B succeeded, run
    // trash + `update/documents` commit inside a non-cancellable detached task so user
    // cancellation cannot leave the original trashed with no new file, and retry transient
    // 429/502/503/504 ONLY AFTER re-listing the parent to confirm the commit did not land.
    return try await Task.detached(priority: .userInitiated) {
      if let old = existingItem {
        try await self.moveItemToTrash(item: old, parentDrivewsid: parentDrivewsid)
      }
      return try await self.commitUploadedDocumentWithSafeRetry(
        parentDrivewsid: parentDrivewsid,
        zone: zone,
        documentId: documentId,
        filename: filename,
        payloadSize: payloadSize,
        uploadedSize: uploadedSize,
        updateBody: updateBody
      )
    }.value
  }

  private static let transientWriteRetryStatuses: Set<Int> = [429, 502, 503, 504]

  private func commitUploadedDocumentWithSafeRetry(
    parentDrivewsid: String,
    zone: String,
    documentId: String,
    filename: String,
    payloadSize: Int64,
    uploadedSize: Int64,
    updateBody: Data
  ) async throws -> ICloudDriveItem {
    let maxAttempts = 4
    var lastError: Error = ICloudError.badResponse("update/documents failed")

    for attempt in 0..<maxAttempts {
      if attempt > 0 {
        let delay = retryBaseDelayNanos << UInt64(min(attempt - 1, 3))
        if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
        // N7: Before retrying a non-idempotent write, re-list parent to verify whether it landed.
        if let children = try? await listFolder(drivewsid: parentDrivewsid),
          let landed = children.first(where: { $0.docwsid == documentId })
        {
          return landed
        }
      }

      do {
        let (commitData, commitResp) = try await session.sendAuthorized(pcsService: .drive) {
          let base = try self.docsEndpoint()
          guard
            let url = URL(string: "\(base)/ws/\(self.encodePathComponent(zone))/update/documents")
          else {
            throw ICloudError.badResponse("invalid update/documents URL")
          }
          var req = URLRequest(url: url)
          req.httpMethod = "POST"
          for (k, v) in self.session.commonHeaders(for: url, includeCookies: true) {
            req.setValue(v, forHTTPHeaderField: k)
          }
          req.httpBody = updateBody
          return req
        }
        if payloadSize == 0 && [400, 422, 500].contains(commitResp.statusCode) {
          throw ICloudError.emptyFileUnsupported
        }
        if Self.transientWriteRetryStatuses.contains(commitResp.statusCode) {
          DiagnosticLog.shared.breadcrumb(
            "ICLOUD",
            "update/documents transient status=\(commitResp.statusCode) attempt=\(attempt + 1)")
          lastError = ICloudError.http(
            status: commitResp.statusCode, message: "update/documents transient failure")
          continue
        }
        guard (200..<300).contains(commitResp.statusCode) else {
          DiagnosticLog.shared.breadcrumb(
            "ICLOUD", "update/documents failed status=\(commitResp.statusCode)")
          throw ICloudError.http(status: commitResp.statusCode, message: "update/documents failed")
        }

        let commitObj =
          (try? JSONSerialization.jsonObject(with: commitData) as? [String: Any]) ?? [:]
        if let topStatus = commitObj["status"] as? [String: Any],
          let code = ICloudDriveItem.parseInt64(topStatus["status_code"]), code != 0
        {
          throw ICloudError.badResponse("update/documents rejected (top status_code=\(code))")
        }
        let results = commitObj["results"] as? [[String: Any]] ?? []
        let firstResult = results.first
        if let resStatus = firstResult?["status"] as? [String: Any],
          let code = ICloudDriveItem.parseInt64(resStatus["status_code"]), code != 0
        {
          throw ICloudError.badResponse("update/documents rejected (status_code=\(code))")
        }
        guard let doc = firstResult?["document"] as? [String: Any] else {
          throw ICloudError.badResponse("update/documents missing committed document")
        }

        let resultDocId = (doc["document_id"] as? String) ?? documentId
        let resultZone = (doc["zone"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? zone
        let resultType = (doc["type"] as? String) ?? "FILE"
        let resultName = (doc["name"] as? String) ?? filename
        let (baseName, rawExt) = splitDocumentName(resultName)
        let resultSize = ICloudDriveItem.parseInt64(doc["size"]) ?? uploadedSize
        let resultEtag = (doc["etag"] as? String) ?? ""
        let resultParent = (doc["parent_id"] as? String) ?? parentDrivewsid
        let resultItemId = (doc["item_id"] as? String) ?? ""
        let resultMtime = ICloudDriveItem.parseDate(doc["mtime"]) ?? Date()

        return ICloudDriveItem(
          drivewsid: "\(resultType)::\(resultZone)::\(resultDocId)",
          docwsid: resultDocId,
          itemId: resultItemId,
          zone: resultZone,
          name: baseName,
          fileExtension: rawExt,
          type: resultType,
          etag: resultEtag,
          parentId: resultParent,
          size: resultSize,
          dateModified: resultMtime,
          dateCreated: resultMtime,
          status: "OK"
        )
      } catch let err as ICloudError {
        throw err
      } catch {
        DiagnosticLog.shared.breadcrumb(
          "ICLOUD", "update/documents net_err attempt=\(attempt + 1) err=\(type(of: error))")
        lastError = error
        continue
      }
    }
    throw lastError
  }

  private func splitDocumentName(_ fullName: String) -> (name: String, ext: String) {
    let (base, extWithDot) = VfsPath.splitExtension(fullName)
    if extWithDot.isEmpty { return (fullName, "") }
    return (base, String(extWithDot.dropFirst()))
  }

  // MARK: - Folder Create, Rename, Move, Trash

  public func createFolder(parentDrivewsid: String, name: String) async throws -> ICloudDriveItem {
    try await session.ensureWebservicesLoaded()
    let maxAttempts = 3
    var lastError: Error = ICloudError.badResponse("createFolders failed")

    for attempt in 0..<maxAttempts {
      if attempt > 0 {
        let delay = retryBaseDelayNanos << UInt64(min(attempt - 1, 3))
        if delay > 0 { try await Task.sleep(nanoseconds: delay) }
        // N7: Check parent listing before retrying non-idempotent createFolders.
        if let children = try? await listFolder(drivewsid: parentDrivewsid),
          let existing = children.first(where: {
            $0.isFolder
              && $0.sanitizedDisplayName.precomposedStringWithCanonicalMapping
                .caseInsensitiveCompare(
                  name.precomposedStringWithCanonicalMapping) == .orderedSame
          })
        {
          return existing
        }
      }

      let payload: [String: Any] = [
        "destinationDrivewsId": parentDrivewsid,
        "folders": [
          [
            "clientId": "FOLDER::UNKNOWN_ZONE::TempId-\(UUID().uuidString.lowercased())",
            "name": name,
          ]
        ],
      ]
      let bodyData = try JSONSerialization.data(withJSONObject: payload)
      let (data, resp) = try await session.sendAuthorized(pcsService: .drive) {
        let base = try self.driveEndpoint()
        guard let url = URL(string: "\(base)/createFolders") else {
          throw ICloudError.badResponse("invalid createFolders URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        for (k, v) in self.session.commonHeaders(for: url, includeCookies: true) {
          req.setValue(v, forHTTPHeaderField: k)
        }
        req.httpBody = bodyData
        return req
      }
      if Self.transientWriteRetryStatuses.contains(resp.statusCode) {
        lastError = ICloudError.http(status: resp.statusCode, message: "createFolders transient")
        continue
      }
      guard (200..<300).contains(resp.statusCode) else {
        throw ICloudError.http(status: resp.statusCode, message: "createFolders failed")
      }
      guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
        let folders = obj["folders"] as? [[String: Any]],
        let first = folders.first
      else {
        throw ICloudError.badResponse("malformed createFolders response")
      }
      let status = (first["status"] as? String) ?? ""
      if status == "OK", let item = ICloudDriveItem.parse(json: first) {
        return item
      }
      if status == "UNKNOWN" {
        if retryBaseDelayNanos > 0 {
          try await Task.sleep(nanoseconds: min(1_000_000_000, retryBaseDelayNanos * 6))
        }
        let children = try await listFolder(drivewsid: parentDrivewsid)
        if let found = children.first(where: {
          $0.isFolder
            && $0.sanitizedDisplayName.precomposedStringWithCanonicalMapping.caseInsensitiveCompare(
              name.precomposedStringWithCanonicalMapping) == .orderedSame
        }) {
          return found
        }
      }
      throw ICloudError.badResponse("createFolders status: \(status)")
    }
    throw lastError
  }

  public func renameItem(
    item: ICloudDriveItem, newName: String, parentDrivewsid: String? = nil
  ) async throws -> ICloudDriveItem {
    try await renameItemInternal(
      drivewsid: item.drivewsid,
      etag: item.etag,
      newName: newName,
      parentDrivewsid: parentDrivewsid ?? (item.parentId.isEmpty ? nil : item.parentId),
      allowEtagRetry: true
    )
  }

  private func renameItemInternal(
    drivewsid: String,
    etag: String,
    newName: String,
    parentDrivewsid: String?,
    allowEtagRetry: Bool
  ) async throws -> ICloudDriveItem {
    try await session.ensureWebservicesLoaded()
    let maxAttempts = 3
    var currentEtag = etag
    var lastError: Error = ICloudError.badResponse("renameItems failed")

    for attempt in 0..<maxAttempts {
      if attempt > 0 {
        let delay = retryBaseDelayNanos << UInt64(min(attempt - 1, 3))
        if delay > 0 { try await Task.sleep(nanoseconds: delay) }
        // N7: Re-list parent before retrying non-idempotent renameItems.
        if let parentId = parentDrivewsid,
          let children = try? await listFolder(drivewsid: parentId),
          let match = children.first(where: { $0.drivewsid == drivewsid })
        {
          if match.sanitizedDisplayName.precomposedStringWithCanonicalMapping
            .caseInsensitiveCompare(
              newName.precomposedStringWithCanonicalMapping) == .orderedSame
          {
            return match
          }
          if !match.etag.isEmpty { currentEtag = match.etag }
        }
      }

      let payload: [String: Any] = [
        "items": [
          [
            "drivewsid": drivewsid,
            "name": newName,
            "etag": currentEtag,
          ]
        ]
      ]
      let bodyData = try JSONSerialization.data(withJSONObject: payload)
      let (data, resp) = try await session.sendAuthorized(pcsService: .drive) {
        let base = try self.driveEndpoint()
        guard let url = URL(string: "\(base)/renameItems") else {
          throw ICloudError.badResponse("invalid renameItems URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        for (k, v) in self.session.commonHeaders(for: url, includeCookies: true) {
          req.setValue(v, forHTTPHeaderField: k)
        }
        req.httpBody = bodyData
        return req
      }
      if Self.transientWriteRetryStatuses.contains(resp.statusCode) {
        lastError = ICloudError.http(status: resp.statusCode, message: "renameItems transient")
        continue
      }
      guard (200..<300).contains(resp.statusCode) else {
        throw ICloudError.http(status: resp.statusCode, message: "renameItems failed")
      }
      guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
        let items = obj["items"] as? [[String: Any]],
        let first = items.first,
        let parsed = ICloudDriveItem.parse(json: first)
      else {
        throw ICloudError.badResponse("malformed renameItems response")
      }
      if parsed.status == "OK" { return parsed }
      if parsed.status == "ETAG_CONFLICT" && allowEtagRetry && !parsed.etag.isEmpty {
        return try await renameItemInternal(
          drivewsid: drivewsid,
          etag: parsed.etag,
          newName: newName,
          parentDrivewsid: parentDrivewsid,
          allowEtagRetry: false
        )
      }
      throw ICloudError.badResponse("renameItems status: \(parsed.status)")
    }
    throw lastError
  }

  public func moveItem(item: ICloudDriveItem, destinationParentDrivewsid: String) async throws
    -> ICloudDriveItem
  {
    try await moveItemInternal(
      drivewsid: item.drivewsid,
      etag: item.etag,
      destinationParentDrivewsid: destinationParentDrivewsid,
      allowEtagRetry: true
    )
  }

  private func moveItemInternal(
    drivewsid: String,
    etag: String,
    destinationParentDrivewsid: String,
    allowEtagRetry: Bool
  ) async throws -> ICloudDriveItem {
    try await session.ensureWebservicesLoaded()
    let maxAttempts = 3
    var lastError: Error = ICloudError.badResponse("moveItems failed")

    for attempt in 0..<maxAttempts {
      if attempt > 0 {
        let delay = retryBaseDelayNanos << UInt64(min(attempt - 1, 3))
        if delay > 0 { try await Task.sleep(nanoseconds: delay) }
        // N7: Re-list destination before retrying non-idempotent moveItems.
        if let children = try? await listFolder(drivewsid: destinationParentDrivewsid),
          let landed = children.first(where: { $0.drivewsid == drivewsid })
        {
          return landed
        }
      }

      let payload: [String: Any] = [
        "destinationDrivewsId": destinationParentDrivewsid,
        "items": [
          [
            "drivewsid": drivewsid,
            "etag": etag,
            "clientId": drivewsid,
          ]
        ],
      ]
      let bodyData = try JSONSerialization.data(withJSONObject: payload)
      let (data, resp) = try await session.sendAuthorized(pcsService: .drive) {
        let base = try self.driveEndpoint()
        guard let url = URL(string: "\(base)/moveItems") else {
          throw ICloudError.badResponse("invalid moveItems URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        for (k, v) in self.session.commonHeaders(for: url, includeCookies: true) {
          req.setValue(v, forHTTPHeaderField: k)
        }
        req.httpBody = bodyData
        return req
      }
      if Self.transientWriteRetryStatuses.contains(resp.statusCode) {
        lastError = ICloudError.http(status: resp.statusCode, message: "moveItems transient")
        continue
      }
      guard (200..<300).contains(resp.statusCode) else {
        throw ICloudError.http(status: resp.statusCode, message: "moveItems failed")
      }
      guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
        let items = obj["items"] as? [[String: Any]],
        let first = items.first,
        let parsed = ICloudDriveItem.parse(json: first)
      else {
        throw ICloudError.badResponse("malformed moveItems response")
      }
      if parsed.status == "OK" { return parsed }
      if parsed.status == "ETAG_CONFLICT" && allowEtagRetry && !parsed.etag.isEmpty {
        return try await moveItemInternal(
          drivewsid: drivewsid,
          etag: parsed.etag,
          destinationParentDrivewsid: destinationParentDrivewsid,
          allowEtagRetry: false
        )
      }
      throw ICloudError.badResponse("moveItems status: \(parsed.status)")
    }
    throw lastError
  }

  public func moveItemToTrash(item: ICloudDriveItem, parentDrivewsid: String? = nil) async throws {
    try await moveItemToTrashInternal(
      drivewsid: item.drivewsid,
      etag: item.etag,
      parentDrivewsid: parentDrivewsid ?? (item.parentId.isEmpty ? nil : item.parentId),
      allowEtagRetry: true
    )
  }

  private func moveItemToTrashInternal(
    drivewsid: String,
    etag: String,
    parentDrivewsid: String?,
    allowEtagRetry: Bool
  ) async throws {
    try await session.ensureWebservicesLoaded()
    let maxAttempts = 3
    var currentEtag = etag
    var lastError: Error = ICloudError.badResponse("moveItemsToTrash failed")

    for attempt in 0..<maxAttempts {
      if attempt > 0 {
        let delay = retryBaseDelayNanos << UInt64(min(attempt - 1, 3))
        if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
        // N7: Check parent listing before retrying non-idempotent trash.
        if let parentId = parentDrivewsid,
          let children = try? await listFolder(drivewsid: parentId)
        {
          if let remaining = children.first(where: { $0.drivewsid == drivewsid }) {
            if !remaining.etag.isEmpty { currentEtag = remaining.etag }
          } else {
            return  // Already trashed.
          }
        }
      }

      let payload: [String: Any] = [
        "items": [
          [
            "drivewsid": drivewsid,
            "etag": currentEtag,
            "clientId": drivewsid,
          ]
        ]
      ]
      let bodyData = try JSONSerialization.data(withJSONObject: payload)
      do {
        let (data, resp) = try await session.sendAuthorized(pcsService: .drive) {
          let base = try self.driveEndpoint()
          guard let url = URL(string: "\(base)/moveItemsToTrash") else {
            throw ICloudError.badResponse("invalid moveItemsToTrash URL")
          }
          var req = URLRequest(url: url)
          req.httpMethod = "POST"
          for (k, v) in self.session.commonHeaders(for: url, includeCookies: true) {
            req.setValue(v, forHTTPHeaderField: k)
          }
          req.httpBody = bodyData
          return req
        }
        if Self.transientWriteRetryStatuses.contains(resp.statusCode) {
          lastError = ICloudError.http(
            status: resp.statusCode, message: "moveItemsToTrash transient")
          continue
        }
        guard (200..<300).contains(resp.statusCode) else {
          throw ICloudError.http(status: resp.statusCode, message: "moveItemsToTrash failed")
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let items = obj["items"] as? [[String: Any]],
          let first = items.first
        else {
          throw ICloudError.badResponse("malformed moveItemsToTrash response")
        }
        let status = (first["status"] as? String) ?? ""
        if status == "OK" { return }
        if status == "ETAG_CONFLICT" && allowEtagRetry, let newEtag = first["etag"] as? String,
          !newEtag.isEmpty
        {
          try await moveItemToTrashInternal(
            drivewsid: drivewsid, etag: newEtag, parentDrivewsid: parentDrivewsid,
            allowEtagRetry: false)
          return
        }
        throw ICloudError.badResponse("moveItemsToTrash status: \(status)")
      } catch let err as ICloudError {
        throw err
      } catch {
        lastError = error
        continue
      }
    }
    throw lastError
  }

  // MARK: - Fail-Soft Storage Usage / Quota

  public func storageUsage() async -> StorageUsage? {
    do {
      try await session.ensureWebservicesLoaded()
      let (data, resp) = try await session.sendAuthorized(pcsService: nil) {
        let ep = self.session.endpoints
        guard let url = URL(string: "\(ep.setup)/storageUsageInfo") else {
          throw ICloudError.badResponse("invalid storageUsageInfo URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        for (k, v) in self.session.commonHeaders(for: url, includeCookies: true) {
          req.setValue(v, forHTTPHeaderField: k)
        }
        return req
      }
      guard (200..<300).contains(resp.statusCode),
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
        let info = obj["storageUsageInfo"] as? [String: Any],
        let total = ICloudDriveItem.parseInt64(info["totalStorageInBytes"]),
        let used = ICloudDriveItem.parseInt64(info["usedStorageInBytes"]),
        total > 0
      else {
        return nil
      }
      return StorageUsage(total: total, free: max(0, total - used))
    } catch {
      return nil
    }
  }
}
