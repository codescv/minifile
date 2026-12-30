import Foundation

/// Authorized Google Drive REST v3 client (bearer token, one retry with refresh on 401).
public final class DriveClient: @unchecked Sendable {
  public let tokens: DriveTokenProvider
  public let transport: DriveTransport

  public init(tokens: DriveTokenProvider, transport: DriveTransport = URLSessionDriveTransport()) {
    self.tokens = tokens
    self.transport = transport
  }

  /// Permanently invalidates the underlying token provider so in-flight or future refreshes stop.
  public func invalidate() {
    tokens.invalidate()
  }

  private func authorize(_ req: URLRequest, force: Bool, failedToken: String? = nil) async throws
    -> (request: URLRequest, token: String)
  {
    var r = req
    let token = try await tokens.accessToken(forceRefresh: force, failedToken: failedToken)
    r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    return (r, token)
  }

  func send(_ req: URLRequest) async throws -> Data {
    let first = try await authorize(req, force: false)
    var (data, resp) = try await transport.send(first.request)
    if resp.statusCode == 401 {
      let retry = try await authorize(req, force: true, failedToken: first.token)
      (data, resp) = try await transport.send(retry.request)
    }
    guard (200..<300).contains(resp.statusCode) else {
      throw DriveError.from(status: resp.statusCode, body: data)
    }
    return data
  }

  func sendJSON(_ url: URL, method: String, body: [String: Any]?) async throws -> DriveFile {
    var req = URLRequest(url: url)
    req.httpMethod = method
    if let body = body {
      req.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
      req.httpBody = try JSONSerialization.data(withJSONObject: body)
    }
    let data = try await send(req)
    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let file = DriveFile(json: obj)
    else { throw DriveError.badResponse("file resource") }
    return file
  }

  /// All children of a folder (follows `nextPageToken`).
  public func listChildren(_ parentId: String) async throws -> [DriveFile] {
    var out: [DriveFile] = []
    var token: String?
    repeat {
      try Task.checkCancellation()
      let data = try await send(
        URLRequest(url: DriveAPI.listURL(parentId: parentId, pageToken: token)))
      let page = try DriveFileList(data: data)
      out.append(contentsOf: page.files)
      token = page.nextPageToken
    } while token != nil
    return out
  }

  public func search(_ query: String, limit: Int = 100) async throws -> [DriveFile] {
    var out: [DriveFile] = []
    var token: String?
    repeat {
      let data = try await send(URLRequest(url: DriveAPI.searchURL(query: query, pageToken: token)))
      let page = try DriveFileList(data: data)
      out.append(contentsOf: page.files)
      token = page.nextPageToken
    } while token != nil && out.count < limit
    return Array(out.prefix(limit))
  }

  public func get(_ id: String) async throws -> DriveFile {
    try await sendJSON(DriveAPI.fileURL(id: id), method: "GET", body: nil)
  }

  public func createFolder(name: String, parentId: String) async throws -> DriveFile {
    try await sendJSON(
      DriveAPI.createURL(), method: "POST",
      body: ["name": name, "mimeType": DriveAPI.folderMime, "parents": [parentId]])
  }

  public func update(
    id: String, name: String? = nil, addParents: String? = nil, removeParents: String? = nil,
    trashed: Bool? = nil, modified: Date? = nil
  ) async throws -> DriveFile {
    var body: [String: Any] = [:]
    if let n = name { body["name"] = n }
    if let t = trashed { body["trashed"] = t }
    if let m = modified { body["modifiedTime"] = DriveFile.formatDate(m) }
    return try await sendJSON(
      DriveAPI.updateURL(id: id, addParents: addParents, removeParents: removeParents),
      method: "PATCH", body: body)
  }

  public func copy(id: String, name: String, parentId: String) async throws -> DriveFile {
    try await sendJSON(
      DriveAPI.copyURL(id: id), method: "POST", body: ["name": name, "parents": [parentId]])
  }

  private func downloadAuthorized(_ req: URLRequest) async throws -> URL {
    let first = try await authorize(req, force: false)
    var (url, resp) = try await transport.download(first.request)
    if resp.statusCode == 401 {
      try? FileManager.default.removeItem(at: url)
      let retry = try await authorize(req, force: true, failedToken: first.token)
      (url, resp) = try await transport.download(retry.request)
    }
    guard (200..<300).contains(resp.statusCode) else {
      let body = (try? Data(contentsOf: url)) ?? Data()
      try? FileManager.default.removeItem(at: url)
      throw DriveError.from(status: resp.statusCode, body: body)
    }
    return url
  }

  /// Downloads binary content (`alt=media`, optional byte offset) to a temp file.
  public func download(id: String, offset: Int64 = 0) async throws -> URL {
    var req = URLRequest(url: DriveAPI.mediaURL(id: id))
    if offset > 0 { req.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
    return try await downloadAuthorized(req)
  }

  /// Exports a Workspace document (Docs/Sheets/Slides/Drawings) to `mimeType`.
  public func export(id: String, mimeType: String) async throws -> URL {
    try await downloadAuthorized(URLRequest(url: DriveAPI.exportURL(id: id, mimeType: mimeType)))
  }

  /// Resumable upload (create in `parentId`, or replace content of `existingId`).
  public func upload(
    name: String, parentId: String, fileURL: URL, mimeType: String, existingId: String? = nil,
    modified: Date? = nil
  ) async throws -> DriveFile {
    let size =
      ((try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.size] as? NSNumber)?
      .int64Value ?? 0
    var start = URLRequest(url: DriveAPI.resumableUploadURL(existingId: existingId))
    start.httpMethod = existingId == nil ? "POST" : "PATCH"
    start.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
    start.setValue(mimeType, forHTTPHeaderField: "X-Upload-Content-Type")
    start.setValue(String(size), forHTTPHeaderField: "X-Upload-Content-Length")
    var meta: [String: Any] = existingId == nil ? ["name": name, "parents": [parentId]] : [:]
    if let m = modified { meta["modifiedTime"] = DriveFile.formatDate(m) }
    start.httpBody = try JSONSerialization.data(withJSONObject: meta)
    let first = try await authorize(start, force: false)
    var (data, resp) = try await transport.send(first.request)
    if resp.statusCode == 401 {
      let retry = try await authorize(start, force: true, failedToken: first.token)
      (data, resp) = try await transport.send(retry.request)
    }
    guard (200..<300).contains(resp.statusCode) else {
      throw DriveError.from(status: resp.statusCode, body: data)
    }
    guard let location = resp.value(forHTTPHeaderField: "Location"),
      let sessionURL = URL(string: location)
    else { throw DriveError.badResponse("missing resumable session Location") }
    var put = URLRequest(url: sessionURL)
    put.httpMethod = "PUT"
    put.setValue(mimeType, forHTTPHeaderField: "Content-Type")
    put.setValue(String(size), forHTTPHeaderField: "Content-Length")
    let (body, putResp) = try await transport.upload(put, fromFile: fileURL)
    guard (200..<300).contains(putResp.statusCode) else {
      throw DriveError.from(status: putResp.statusCode, body: body)
    }
    guard let obj = try JSONSerialization.jsonObject(with: body) as? [String: Any],
      let file = DriveFile(json: obj)
    else { throw DriveError.badResponse("upload response") }
    return file
  }

  /// (`user.emailAddress`, quota) from `about`.
  public func about() async throws -> (email: String?, usage: StorageUsage?) {
    let data = try await send(URLRequest(url: DriveAPI.aboutURL()))
    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw DriveError.badResponse("about")
    }
    let email = (obj["user"] as? [String: Any])?["emailAddress"] as? String
    var usage: StorageUsage?
    if let q = obj["storageQuota"] as? [String: Any] {
      let limit = Int64(q["limit"] as? String ?? "") ?? 0
      let used = Int64(q["usage"] as? String ?? "") ?? 0
      if limit > 0 { usage = StorageUsage(total: limit, free: max(0, limit - used)) }
    }
    return (email, usage)
  }
}

/// Temp-file stream that deletes its backing file when closed.
final class TempFileReadStream: VfsReadStream, @unchecked Sendable {
  private let inner: FileReadStream
  private let url: URL

  init(url: URL, offset: Int64 = 0) throws {
    self.url = url
    inner = try FileReadStream(url: url, offset: offset)
  }

  func read(maxLength: Int) async throws -> Data { try await inner.read(maxLength: maxLength) }

  func close() async {
    await inner.close()
    try? FileManager.default.removeItem(at: url)
  }

  deinit { try? FileManager.default.removeItem(at: url) }
}

/// Google Drive as a `VirtualFileSystem`: `/` = My Drive root; paths map to file ids via
/// a per-folder listing cache (duplicate names are disambiguated with ` (2)`, ` (3)`…).
public final class GoogleDriveFileSystem: VirtualFileSystem, @unchecked Sendable {
  public let id: String
  public let displayName: String
  public let kind: VfsKind = .gdrive
  public let isReadOnly = false
  public let client: DriveClient
  public let rootId: String

  private let lock = NSLock()
  private var byPath: [String: DriveFile] = [:]
  private var listed: Set<String> = []

  public init(id: String, displayName: String, client: DriveClient, rootId: String = "root") {
    self.id = id
    self.displayName = displayName
    self.client = client
    self.rootId = rootId
  }

  /// Permanently invalidates the Drive client's token provider when the account is removed or
  /// replaced so late in-flight OAuth refreshes cannot persist credentials or trigger updates.
  public func invalidate() {
    client.invalidate()
  }

  // MARK: cache

  private func cached(_ path: String) -> DriveFile? {
    lock.lock()
    defer { lock.unlock() }
    return byPath[path]
  }

  private func setCached(_ path: String, _ file: DriveFile) {
    lock.withLock { byPath[path] = file }
  }

  private func isListed(_ path: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return listed.contains(path)
  }

  private func invalidate(_ dir: String) {
    lock.lock()
    defer { lock.unlock() }
    listed.remove(dir)
    let prefix = dir == "/" ? "/" : dir + "/"
    for key in byPath.keys where key.hasPrefix(prefix) { byPath.removeValue(forKey: key) }
    listed = listed.filter { !$0.hasPrefix(prefix) }
  }

  /// Assigns unique VFS names to a folder listing and records them in the cache.
  @discardableResult
  private func record(dir: String, files: [DriveFile]) -> [(String, DriveFile)] {
    var used = Set<String>()
    var out: [(String, DriveFile)] = []
    for f in files {
      let unique = VfsPath.uniqueName(f.displayName, isDirectory: f.isFolder) {
        used.contains($0.lowercased())
      }
      used.insert(unique.lowercased())
      out.append((VfsPath.join(dir, unique), f))
    }
    lock.lock()
    let prefix = dir == "/" ? "/" : dir + "/"
    for key in byPath.keys where key.hasPrefix(prefix) && VfsPath.parent(key) == dir {
      byPath.removeValue(forKey: key)
    }
    for (p, f) in out { byPath[p] = f }
    listed.insert(dir)
    lock.unlock()
    return out
  }

  private var rootFile: DriveFile {
    DriveFile(json: ["id": rootId, "name": displayName, "mimeType": DriveAPI.folderMime])!
  }

  /// Resolves a VFS path to its Drive file, listing ancestors on cache misses.
  public func resolve(_ path: String) async throws -> DriveFile {
    let p = VfsPath.normalize(path)
    if p == "/" { return rootFile }
    if let f = cached(p) { return f }
    let parentPath = VfsPath.parent(p)
    let parent = try await resolve(parentPath)
    guard parent.isFolder else { throw VfsError.notADirectory(parentPath) }
    if !isListed(parentPath) || cached(p) == nil {
      record(dir: parentPath, files: try await client.listChildren(parent.contentId))
    }
    if let f = cached(p) { return f }
    throw VfsError.notFound(p)
  }

  private func node(_ path: String, _ f: DriveFile) -> VfsNode {
    VfsNode(
      path: path, name: VfsPath.isRoot(path) ? displayName : VfsPath.name(path),
      isDirectory: f.isFolder, size: f.size, modified: f.modified, mimeType: f.effectiveMimeType,
      remoteId: f.id)
  }

  // MARK: VirtualFileSystem

  public func list(_ path: String) async throws -> [VfsNode] {
    let p = VfsPath.normalize(path)
    let dir = try await resolve(p)
    guard dir.isFolder else { throw VfsError.notADirectory(p) }
    let files = try await mapErrors { try await self.client.listChildren(dir.contentId) }
    return record(dir: p, files: files).map { node($0.0, $0.1) }
  }

  public func stat(_ path: String) async throws -> VfsNode {
    let p = VfsPath.normalize(path)
    return node(p, try await resolve(p))
  }

  public func createDirectory(_ path: String) async throws {
    let p = VfsPath.normalize(path)
    let name = VfsPath.name(p)
    guard VfsPath.isValidName(name) else { throw VfsError.invalidName(name) }
    if await exists(p) { throw VfsError.alreadyExists(p) }
    let parent = try await resolve(VfsPath.parent(p))
    let created = try await mapErrors {
      try await self.client.createFolder(name: name, parentId: parent.contentId)
    }
    setCached(p, created)
  }

  /// Moves the item to the Drive trash (recoverable for 30 days).
  public func delete(_ path: String) async throws {
    let p = VfsPath.normalize(path)
    if p == "/" { throw VfsError.accessDenied("cannot delete My Drive") }
    let f = try await resolve(p)
    _ = try await mapErrors { try await self.client.update(id: f.id, trashed: true) }
    invalidate(VfsPath.parent(p))
  }

  public func move(_ from: String, to: String) async throws {
    let src = VfsPath.normalize(from)
    let dst = VfsPath.normalize(to)
    if VfsPath.isStrictDescendant(dst, of: src) {
      throw VfsError.accessDenied("cannot move a folder into itself")
    }
    let newName = VfsPath.name(dst)
    guard VfsPath.isValidName(newName) else { throw VfsError.invalidName(newName) }
    let f = try await resolve(src)
    if f.isWorkspaceDoc || !f.canEdit { throw VfsError.accessDenied("item is not editable") }
    if src.lowercased() != dst.lowercased(), await exists(dst) { throw VfsError.alreadyExists(dst) }
    let oldParent = try await resolve(VfsPath.parent(src))
    let newParent = try await resolve(VfsPath.parent(dst))
    let sameParent = oldParent.contentId == newParent.contentId
    _ = try await mapErrors {
      try await self.client.update(
        id: f.id, name: newName == VfsPath.name(src) ? nil : newName,
        addParents: sameParent ? nil : newParent.contentId,
        removeParents: sameParent ? nil : oldParent.contentId)
    }
    invalidate(VfsPath.parent(src))
    invalidate(VfsPath.parent(dst))
    invalidate(src)
  }

  /// Server-side copy for files (Drive cannot copy folders; callers stream those).
  public func copy(_ from: String, to: String) async throws {
    let f = try await resolve(from)
    if f.isFolder { throw VfsError.unsupported("Drive folder copy") }
    if await exists(to) { throw VfsError.alreadyExists(to) }
    let parent = try await resolve(VfsPath.parent(to))
    _ = try await mapErrors {
      try await self.client.copy(
        id: f.contentId, name: VfsPath.name(to), parentId: parent.contentId)
    }
    invalidate(VfsPath.parent(to))
  }

  public func openRead(_ path: String, offset: Int64) async throws -> VfsReadStream {
    let f = try await resolve(path)
    if f.isFolder { throw VfsError.isADirectory(path) }
    if f.isUnsupportedGoogleApp {
      throw VfsError.unsupported("\(f.mimeType) cannot be downloaded")
    }
    if f.isWorkspaceDoc {
      let fmt = DriveAPI.workspaceExports[f.effectiveMimeType]?.formats.first ?? .pdf
      let url = try await mapErrors {
        try await self.client.export(id: f.contentId, mimeType: fmt.mimeType)
      }
      return try TempFileReadStream(url: url, offset: offset)
    }
    let url = try await mapErrors {
      try await self.client.download(id: f.contentId, offset: offset)
    }
    return try TempFileReadStream(url: url)
  }

  /// Exports a Workspace document at `path` in a chosen format (UI "Export as…").
  public func export(_ path: String, format: DriveAPI.ExportFormat) async throws -> URL {
    let f = try await resolve(path)
    guard f.isWorkspaceDoc else { throw VfsError.unsupported("not a Google Workspace document") }
    let raw = try await mapErrors {
      try await self.client.export(id: f.contentId, mimeType: format.mimeType)
    }
    let base = VfsPath.splitExtension(VfsPath.name(path)).base
    let named = FileManager.default.temporaryDirectory.appendingPathComponent(
      "\(UUID().uuidString.prefix(6))-\(base).\(format.fileExtension)")
    try FileManager.default.moveItem(at: raw, to: named)
    return named
  }

  public func writeFile(
    _ path: String, from source: VfsReadStream, expectedSize: Int64?, progress: ByteProgress?
  ) async throws {
    let p = VfsPath.normalize(path)
    let name = VfsPath.name(p)
    let parent: DriveFile
    let existing: DriveFile?
    // Stage locally: resumable uploads need the total length up front.
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(
      "gdrive-up-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: temp) }
    let handle: FileHandle
    do {
      guard VfsPath.isValidName(name) else { throw VfsError.invalidName(name) }
      parent = try await resolve(VfsPath.parent(p))
      guard parent.isFolder else { throw VfsError.notADirectory(VfsPath.parent(p)) }
      existing = try? await resolve(p)
      if let e = existing, e.isFolder { throw VfsError.isADirectory(p) }
      FileManager.default.createFile(atPath: temp.path, contents: nil)
      handle = try FileHandle(forWritingTo: temp)
    } catch {
      await source.close()
      throw error
    }
    var written: Int64 = 0
    do {
      while true {
        try Task.checkCancellation()
        let chunk = try await source.read(maxLength: 256 * 1024)
        if chunk.isEmpty { break }
        try autoreleasepool { try handle.write(contentsOf: chunk) }
        written += Int64(chunk.count)
        progress?(written / 2)
      }
      try handle.close()
      await source.close()
    } catch {
      try? handle.close()
      await source.close()
      throw error
    }
    if let e = expectedSize, e >= 0, e != written {
      throw VfsError.io("Size mismatch for \(name): got \(written) of \(e) bytes")
    }
    let uploaded = try await mapErrors {
      try await self.client.upload(
        name: name, parentId: parent.contentId, fileURL: temp, mimeType: MimeTypes.guess(name),
        existingId: existing?.isWorkspaceDoc == false ? existing?.id : nil)
    }
    progress?(written)
    setCached(p, uploaded)
    invalidate(VfsPath.parent(p))
  }

  public func storageUsage() async -> StorageUsage? {
    (try? await client.about())?.usage
  }

  public func setModified(_ path: String, date: Date) async {
    guard let f = try? await resolve(path), f.canEdit, !f.isFolder else { return }
    _ = try? await client.update(id: f.id, modified: date)
  }

  /// Server-side name search from the root; deeper roots fall back to a BFS walk.
  public func search(_ root: String, query: String, limit: Int) async throws -> [VfsNode] {
    let r = VfsPath.normalize(root)
    guard r == "/", !query.contains("*"), !query.contains("?") else {
      return try await VfsSearch.breadthFirst(self, root: r, query: query, limit: limit)
    }
    let hits = try await mapErrors { try await self.client.search(query, limit: limit) }
    var out: [VfsNode] = []
    var parentPaths: [String: String] = [rootId: "/"]
    for hit in hits {
      if let path = try? await pathFor(hit, memo: &parentPaths) {
        out.append(node(path, hit))
      }
    }
    return out
  }

  /// Rebuilds a VFS path by walking the parent chain (memoized id -> path), max depth 32.
  private func pathFor(_ file: DriveFile, memo: inout [String: String]) async throws -> String {
    if let p = memo[file.id] { return p }
    var chain: [DriveFile] = [file]
    var cur = file
    while true {
      guard let pid = cur.parents.first else {
        // Reached a parentless item: that is the My Drive root.
        chain.removeFirst()
        memo[cur.id] = "/"
        break
      }
      if memo[pid] != nil { break }
      if chain.count > 32 { throw VfsError.notFound(file.name) }
      cur = try await client.get(pid)
      chain.insert(cur, at: 0)
    }
    var path = "/"
    for f in chain {
      guard let pid = f.parents.first, let parentPath = memo[pid] else {
        throw VfsError.notFound(file.name)
      }
      let listing = record(dir: parentPath, files: try await client.listChildren(pid))
      path = listing.first(where: { $0.1.id == f.id })?.0 ?? VfsPath.join(parentPath, f.displayName)
      memo[f.id] = path
    }
    return path
  }

  private func mapErrors<T>(_ body: () async throws -> T) async throws -> T {
    do {
      return try await body()
    } catch let e as DriveError {
      switch e {
      case .http(404, _, _): throw VfsError.notFound("Google Drive item")
      case .http(403, let reason, let msg):
        throw VfsError.accessDenied(reason.map { "\($0): \(msg)" } ?? msg)
      default: throw VfsError.remote(e.localizedDescription)
      }
    }
  }
}
