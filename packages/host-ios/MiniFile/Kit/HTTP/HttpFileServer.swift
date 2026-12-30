import Foundation
import Network

// MARK: - Configuration & events

public struct HttpServerConfig: Sendable, Equatable {
  /// Preferred port (8080 like the Android app). `0` = ephemeral (tests).
  public var port: UInt16 = 8080
  /// Number of successive ports tried after `port` when it is busy, before falling back
  /// to an ephemeral port.
  public var portFallbackAttempts: Int = 10
  public var readOnly = false
  /// Optional PIN. When set, the web UI asks for it and API clients may use HTTP Basic auth
  /// (`<anything>:<pin>`, or `<username>:<pin>` when `username` is set).
  public var pin: String?
  public var username: String?
  public var deviceName = "iPhone"
  public var deviceId = UUID().uuidString.lowercased()
  public var appVersion = "1.0"
  /// Advertise `_minifile._tcp` over Bonjour while running.
  public var advertiseBonjour = true
  /// Enable Apple Peer-to-Peer (AWDL) on the HTTP listener for zero-router iOS↔iOS transfers.
  public var includePeerToPeer = true
  /// Only accept clients from loopback, private LAN, CGNAT, or IPv6 link-local/ULA addresses.
  public var lanOnly = true
  /// Optional explicit hotspot state override (`nil` auto-detects `bridge100` Personal Hotspot).
  public var isHotspot: Bool?
  /// Accept incoming App-to-App peer transfers (`/api/peer/*`).
  public var peerReceiveEnabled = true
  /// Folder (relative to the shared root) receiving peer transfers.
  public var peerInboxDir = "Received"
  /// Free space that must remain after a peer file / upload is stored.
  public var freeSpaceReserveBytes: Int64 = 64 * 1024 * 1024
  public var maxConnections = 64
  public var showHiddenFiles = false
  /// Idle keep-alive / per-read timeout (seconds).
  public var idleTimeout: TimeInterval = 60
  /// Reject requests whose `Host` is a public DNS name (DNS-rebinding defense).
  public var enforceLocalHost = true

  public init() {}

  public var authRequired: Bool { !(pin ?? "").isEmpty }
}

public enum HttpServerEvent: Sendable {
  case started(port: UInt16)
  case stopped
  case request(method: String, path: String, status: Int, client: String)
  /// A completed file transfer through the web UI / API (`upload == false` for downloads).
  case transfer(upload: Bool, path: String, bytes: Int64, client: String)
  case peer(PeerReceiveEvent)
}

/// Handler failure carrying an HTTP status and an optional machine-readable `code`.
public struct HttpRouteError: Error, LocalizedError, Sendable {
  public var status: Int
  public var message: String
  public var code: String?
  public init(_ status: Int, _ message: String, code: String? = nil) {
    self.status = status
    self.message = message
    self.code = code
  }
  public var errorDescription: String? { message }

  static func traversal() -> HttpRouteError {
    HttpRouteError(403, "Path traversal is not permitted", code: "traversal")
  }
  static func readOnly() -> HttpRouteError {
    HttpRouteError(403, "Server is in read-only mode", code: "read_only")
  }
}

// MARK: - Auth

/// PIN / HTTP Basic / session-cookie gate with brute-force throttling.
public final class HttpAuthGate: @unchecked Sendable {
  public static let cookieName = "mf_session"
  public enum LoginResult: Equatable {
    case ok(token: String)
    case denied
    case locked(retryAfter: Int)
  }

  private let lock = NSLock()
  private var tokens: [String: Date] = [:]
  private var failures: [String: (count: Int, lockedUntil: Date)] = [:]
  public var sessionLifetime: TimeInterval = 12 * 3600
  public var maxFailures = 5
  public var lockout: TimeInterval = 30

  public init() {}

  static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8)
    let y = Array(b.utf8)
    var diff = UInt8(x.count == y.count ? 0 : 1)
    for i in 0..<max(x.count, y.count) {
      diff |= (i < x.count ? x[i] : 0) ^ (i < y.count ? y[i] : 0)
    }
    return diff == 0
  }

  public func lockedSeconds(ip: String) -> Int {
    lock.withLock {
      guard let f = failures[ip] else { return 0 }
      let left = f.lockedUntil.timeIntervalSinceNow
      return left > 0 ? Int(left.rounded(.up)) : 0
    }
  }

  private func recordFailure(ip: String) {
    lock.withLock {
      var f = failures[ip] ?? (count: 0, lockedUntil: Date.distantPast)
      f.count += 1
      if f.count >= maxFailures {
        f.lockedUntil = Date().addingTimeInterval(lockout)
        f.count = 0
      }
      if failures.count > 1024 { failures.removeAll() }
      failures[ip] = f
    }
  }

  private func clearFailures(ip: String) {
    _ = lock.withLock { failures.removeValue(forKey: ip) }
  }

  public func login(pin input: String, config: HttpServerConfig, ip: String) -> LoginResult {
    guard let pin = config.pin, !pin.isEmpty else { return .ok(token: newToken()) }
    let locked = lockedSeconds(ip: ip)
    if locked > 0 { return .locked(retryAfter: locked) }
    guard HttpAuthGate.constantTimeEqual(input, pin) else {
      recordFailure(ip: ip)
      let l = lockedSeconds(ip: ip)
      return l > 0 ? .locked(retryAfter: l) : .denied
    }
    clearFailures(ip: ip)
    return .ok(token: newToken())
  }

  private func newToken() -> String {
    var bytes = [UInt8](repeating: 0, count: 24)
    for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
    let token = bytes.map { String(format: "%02x", $0) }.joined()
    let life = sessionLifetime
    lock.withLock {
      let now = Date()
      tokens = tokens.filter { $0.value > now }
      tokens[token] = now.addingTimeInterval(life)
    }
    return token
  }

  public func logout(token: String?) {
    guard let t = token else { return }
    _ = lock.withLock { tokens.removeValue(forKey: t) }
  }

  public func revokeAll() { lock.withLock { tokens.removeAll() } }

  static func cookie(_ req: HttpRequest, _ name: String) -> String? {
    for header in req.headers.values("Cookie") {
      for pair in header.split(separator: ";") {
        let kv = pair.split(separator: "=", maxSplits: 1)
        if kv.count == 2, kv[0].trimmingCharacters(in: .whitespaces) == name {
          return kv[1].trimmingCharacters(in: .whitespaces)
        }
      }
    }
    return nil
  }

  public enum Decision: Equatable {
    case allowed
    case denied
    case locked(Int)
  }

  public func authorize(_ req: HttpRequest, config: HttpServerConfig) -> Decision {
    guard let pin = config.pin, !pin.isEmpty else { return .allowed }
    if let t = HttpAuthGate.cookie(req, HttpAuthGate.cookieName) {
      let valid = lock.withLock { () -> Bool in
        guard let exp = tokens[t] else { return false }
        return exp > Date()
      }
      if valid { return .allowed }
    }
    if let auth = req.headers["Authorization"], auth.lowercased().hasPrefix("basic ") {
      let ip = req.remoteAddress
      let locked = lockedSeconds(ip: ip)
      if locked > 0 { return .locked(locked) }
      let b64 = auth.dropFirst(6).trimmingCharacters(in: .whitespaces)
      if let data = Data(base64Encoded: b64), let s = String(data: data, encoding: .utf8),
        let colon = s.firstIndex(of: ":")
      {
        let user = String(s[..<colon])
        let pass = String(s[s.index(after: colon)...])
        let userOK = (config.username ?? "").isEmpty || user == config.username
        if userOK && HttpAuthGate.constantTimeEqual(pass, pin) {
          clearFailures(ip: ip)
          return .allowed
        }
      }
      recordFailure(ip: ip)
    }
    return .denied
  }
}

// MARK: - Router (socket-free core)

/// Maps a parsed request + streaming body to a response. Owns no sockets, so tests can drive
/// it directly; `HttpFileServer` feeds it from `NWConnection`s.
public final class HttpRouter: @unchecked Sendable {
  public let fileSystem: VirtualFileSystem
  public let auth = HttpAuthGate()
  public let peer: PeerReceiver
  private let lock = NSLock()
  private var _config: HttpServerConfig
  private var _boundPort: UInt16 = 0
  private var _onEvent: (@Sendable (HttpServerEvent) -> Void)?

  public init(fileSystem: VirtualFileSystem, config: HttpServerConfig = HttpServerConfig()) {
    self.fileSystem = fileSystem
    self._config = config
    self.peer = PeerReceiver(fileSystem: fileSystem)
    peer.eventSink = { [weak self] e in self?.emit(.peer(e)) }
  }

  public var config: HttpServerConfig {
    get { lock.withLock { _config } }
    set { lock.withLock { _config = newValue } }
  }

  /// Port reported by `/api/peer/info` (set by the server once bound).
  public var boundPort: UInt16 {
    get { lock.withLock { _boundPort } }
    set { lock.withLock { _boundPort = newValue } }
  }

  public var onEvent: (@Sendable (HttpServerEvent) -> Void)? {
    get { lock.withLock { _onEvent } }
    set { lock.withLock { _onEvent = newValue } }
  }

  func emit(_ e: HttpServerEvent) { onEvent?(e) }

  // MARK: Dispatch

  public func handle(_ req: HttpRequest, body: HttpRequestBody) async -> HttpResponse {
    var resp: HttpResponse
    do {
      resp = try await route(req, body: body)
    } catch {
      resp = HttpRouter.errorResponse(error)
    }
    resp.headers["X-Content-Type-Options"] = "nosniff"
    if resp.headers["Referrer-Policy"] == nil { resp.headers["Referrer-Policy"] = "no-referrer" }
    return resp
  }

  public static func errorResponse(_ error: Error) -> HttpResponse {
    switch error {
    case let e as HttpRouteError:
      var r = HttpResponse.error(e.status, e.message, code: e.code)
      if e.status == 400 || e.status == 413 || e.status == 411 { r.closeConnection = true }
      return r
    case let e as HttpError:
      var r = HttpResponse.error(e.status, e.localizedDescription)
      r.closeConnection = true
      return r
    case let e as VfsError:
      let (status, code): (Int, String?) = {
        switch e {
        case .notFound: return (404, "not_found")
        case .alreadyExists: return (409, "exists")
        case .notADirectory: return (400, "not_a_directory")
        case .isADirectory: return (409, "is_a_directory")
        case .notEmpty: return (409, "not_empty")
        case .invalidName: return (400, "invalid_name")
        case .accessDenied: return (403, "access_denied")
        case .pathTraversal: return (403, "traversal")
        case .readOnly: return (403, "read_only")
        case .unsupported: return (501, "unsupported")
        case .io: return (500, "io")
        case .cancelled: return (499, "cancelled")
        case .remote: return (502, "remote")
        }
      }()
      return HttpResponse.error(status == 499 ? 500 : status, e.localizedDescription, code: code)
    case is CancellationError:
      return HttpResponse.error(500, "Cancelled", code: "cancelled")
    default:
      return HttpResponse.error(500, error.localizedDescription)
    }
  }

  private func route(_ req: HttpRequest, body: HttpRequestBody) async throws -> HttpResponse {
    let cfg = config
    let m = req.method == "HEAD" ? "GET" : req.method
    var p = req.path
    while p.count > 1 && p.hasSuffix("/") { p.removeLast() }

    let hostValues = req.headers.values("Host")
    if hostValues.count > 1 {
      throw HttpRouteError(400, "Duplicate Host header", code: "bad_host")
    }
    if cfg.enforceLocalHost, let host = hostValues.first, !HttpRouter.isLocalHostHeader(host) {
      throw HttpRouteError(421, "Unexpected Host header", code: "bad_host")  // DNS rebinding
    }
    if m != "GET" && m != "OPTIONS" {
      let originValues = req.headers.values("Origin")
      let secFetchValues = req.headers.values("Sec-Fetch-Site")
      let refererValues = req.headers.values("Referer")
      if originValues.count > 1 || secFetchValues.count > 1 || refererValues.count > 1 {
        throw HttpRouteError(403, "Duplicate origin header", code: "cross_origin")  // CSRF
      }
      if let sfs = secFetchValues.first?.trimmingCharacters(in: .whitespaces).lowercased(),
        !sfs.isEmpty, sfs != "same-origin" && sfs != "none"
      {
        throw HttpRouteError(403, "Cross-site request rejected", code: "cross_origin")  // CSRF
      }
      if let origin = originValues.first {
        if !HttpRouter.isSameOrigin(origin, host: hostValues.first) {
          throw HttpRouteError(403, "Cross-origin request rejected", code: "cross_origin")  // CSRF
        }
      } else if let referer = refererValues.first {
        if !HttpRouter.isSameOrigin(referer, host: hostValues.first) {
          throw HttpRouteError(403, "Cross-origin request rejected", code: "cross_origin")  // CSRF
        }
      }
    }

    if p.hasPrefix("/api/peer/") {
      guard cfg.peerReceiveEnabled || p == "/api/peer/info" || p == "/api/peer/announce" else {
        throw HttpRouteError(403, "Peer receiving is disabled", code: "disabled")
      }
      return try await peer.handle(req, body: body, context: peerContext(cfg))
    }

    // Public routes.
    switch (m, p) {
    case ("GET", "/"), ("GET", "/index.html"):
      var r = HttpResponse.html(WebUI.indexHTML)
      r.headers["X-Frame-Options"] = "DENY"
      r.headers["Content-Security-Policy"] = "frame-ancestors 'none'"
      return r
    case ("GET", "/favicon.ico"):
      return HttpResponse(status: 204)
    case ("GET", "/api/info"):
      let authed = auth.authorize(req, config: cfg) == .allowed
      return .json([
        "ok": true, "app": "Files", "name": cfg.deviceName, "version": cfg.appVersion,
        "readOnly": cfg.readOnly, "authRequired": cfg.authRequired, "authenticated": authed,
      ])
    case ("POST", "/api/login"):
      return try await handleLogin(req, body: body, cfg: cfg)
    case ("POST", "/api/logout"):
      auth.logout(token: HttpAuthGate.cookie(req, HttpAuthGate.cookieName))
      var r = HttpResponse.json(["ok": true])
      r.headers.add(
        "Set-Cookie", "\(HttpAuthGate.cookieName)=; Path=/; Max-Age=0; HttpOnly; SameSite=Strict")
      return r
    default:
      break
    }

    switch auth.authorize(req, config: cfg) {
    case .allowed: break
    case .locked(let s):
      var r = HttpResponse.error(429, "Too many failed attempts; retry in \(s)s", code: "locked")
      r.headers["Retry-After"] = String(s)
      return r
    case .denied:
      var r = HttpResponse.error(401, "PIN required", code: "auth_required")
      if req.headers["X-Requested-With"] == nil {
        r.headers["WWW-Authenticate"] = "Basic realm=\"MiniFile\", charset=\"UTF-8\""
      }
      return r
    }

    switch (m, p) {
    case ("GET", "/api/list"): return try await handleList(req, cfg: cfg)
    case ("GET", "/api/stat"): return try await handleStat(req)
    case ("POST", "/api/mkdir"):
      return try await handleMkdir(req, body: body, cfg: cfg, android: false)
    case ("POST", "/mkdir"): return try await handleMkdir(req, body: body, cfg: cfg, android: true)
    case ("POST", "/api/delete"): return try await handleDelete(req, body: body, cfg: cfg)
    case ("POST", "/api/rename"): return try await handleRename(req, body: body, cfg: cfg)
    case ("GET", "/api/download"): return try await handleDownload(req, attachment: true)
    case ("GET", "/raw"):
      let dl = req.query("download") == "1" || req.query("download")?.lowercased() == "true"
      return try await handleDownload(req, attachment: dl)
    case ("POST", "/api/upload"), ("PUT", "/api/upload"):
      return try await handleUpload(req, body: body, cfg: cfg, android: false)
    case ("POST", "/upload"):
      return try await handleUpload(req, body: body, cfg: cfg, android: true)
    case ("GET", "/zip"), ("GET", "/api/zip"): return try await handleZip(req, cfg: cfg)
    case ("GET", "/browse"): return try await handleBrowse(req, cfg: cfg)
    default:
      let known = [
        "/", "/index.html", "/api/list", "/api/stat", "/api/mkdir", "/mkdir", "/api/delete",
        "/api/rename", "/api/download", "/raw", "/api/upload", "/upload", "/zip", "/api/zip",
        "/browse", "/api/info", "/api/login", "/api/logout",
      ]
      if known.contains(p) {
        throw HttpRouteError(405, "Method \(req.method) not allowed", code: "method")
      }
      throw HttpRouteError(404, "No route for \(p)", code: "not_found")
    }
  }

  func peerContext(_ cfg: HttpServerConfig) -> PeerReceiveContext {
    let bp = boundPort
    return PeerReceiveContext(
      readOnly: cfg.readOnly, inboxDir: cfg.peerInboxDir,
      freeSpaceReserveBytes: cfg.freeSpaceReserveBytes, deviceName: cfg.deviceName,
      deviceId: cfg.deviceId, appVersion: cfg.appVersion, port: bp != 0 ? bp : cfg.port,
      isHotspot: cfg.isHotspot ?? NetworkInterfaces.isPersonalHotspotActive)
  }

  // MARK: Origin / Host checks

  /// Splits `host[:port]` / `[v6]:port` into (host, port?).
  static func splitHostPort(_ s: String) -> (String, String?) {
    let t = s.trimmingCharacters(in: .whitespaces).lowercased()
    if t.hasPrefix("["), let close = t.firstIndex(of: "]") {
      let h = String(t[t.index(after: t.startIndex)..<close])
      let rest = t[t.index(after: close)...]
      return (h, rest.hasPrefix(":") ? String(rest.dropFirst()) : nil)
    }
    if t.filter({ $0 == ":" }).count == 1, let c = t.firstIndex(of: ":") {
      return (String(t[..<c]), String(t[t.index(after: c)...]))
    }
    return (t, nil)
  }

  /// Accepts IP literals, single-label names and local-only suffixes (blocks DNS rebinding
  /// from public domains that resolve to this device).
  public static func isLocalHostHeader(_ hostHeader: String) -> Bool {
    let (h, _) = splitHostPort(hostHeader)
    if h.isEmpty { return false }
    if IPv4Address(h) != nil || IPv6Address(h) != nil { return true }
    if h == "localhost" || !h.contains(".") { return true }
    let suffixes = [
      ".local", ".lan", ".home", ".internal", ".localdomain", ".home.arpa", ".localhost",
    ]
    let name = h.hasSuffix(".") ? String(h.dropLast()) : h
    return suffixes.contains { name.hasSuffix($0) }
  }

  /// Browsers send `Origin` on cross-site POSTs; it must match the Host we were reached at.
  public static func isSameOrigin(_ origin: String, host: String?) -> Bool {
    guard let host = host, origin != "null", let url = URL(string: origin),
      let oh = url.host?.lowercased()
    else { return false }
    let (hh, hp) = splitHostPort(host)
    let originHost = oh.hasPrefix("[") ? String(oh.dropFirst().dropLast()) : oh
    let op = url.port.map(String.init) ?? (url.scheme == "https" ? "443" : "80")
    return originHost == hh && op == (hp ?? "80")
  }

  // MARK: Path sandbox

  /// Validates an untrusted virtual path (already percent-decoded once by the query parser).
  /// Rejects `..` (also residual `%2e%2e`), NUL, control characters and invalid names, then
  /// normalizes. The VFS backend additionally jails symlinks.
  public static func resolvePath(_ raw: String?) throws -> String {
    let s = raw ?? "/"
    if s.isEmpty { return "/" }
    if s.utf8.count > 4096 { throw HttpRouteError(414, "Path too long") }
    if s.contains("\0") { throw HttpRouteError(400, "Illegal NUL in path", code: "invalid_path") }
    let t = s.replacingOccurrences(of: "\\", with: "/")
    for seg in t.split(separator: "/", omittingEmptySubsequences: true) {
      let segment = String(seg)
      if segment == "." { continue }
      if segment == ".." { throw HttpRouteError.traversal() }
      // Double-encoded traversal (`%2e%2e`, `%2E.`) or encoded separators.
      if segment.contains("%") {
        if let once = HttpPercent.decode(segment),
          once == ".." || once == "." || once.contains("/") || once.contains("\\")
            || once.contains("\0")
        {
          throw HttpRouteError.traversal()
        }
      }
      guard VfsPath.isValidName(segment) else {
        throw HttpRouteError(400, "Invalid path segment", code: "invalid_path")
      }
    }
    return VfsPath.normalize(t)
  }

  // MARK: Params

  struct Params {
    var values: [String: [String]] = [:]
    func str(_ k: String) -> String? { values[k]?.first }
    func all(_ k: String) -> [String] { values[k] ?? [] }
  }

  /// Merges query items with a small urlencoded / JSON body.
  func params(_ req: HttpRequest, body: HttpRequestBody) async throws -> Params {
    var p = Params()
    for q in req.queryItems { p.values[q.name, default: []].append(q.value) }
    let ct = req.contentType.lowercased()
    if body.isComplete { return p }
    if ct.hasPrefix("application/json") {
      let data = try await body.readData(limit: 1024 * 1024)
      if !data.isEmpty {
        guard let obj = JSONUtil.object(data) else {
          throw HttpRouteError(400, "Malformed JSON body", code: "bad_json")
        }
        for (k, v) in obj {
          switch v {
          case let s as String: p.values[k] = [s]
          case let arr as [Any]: p.values[k] = arr.compactMap { $0 as? String }
          case let n as NSNumber: p.values[k] = [n.stringValue]
          default: break
          }
        }
      }
    } else if ct.hasPrefix("application/x-www-form-urlencoded") || ct.hasPrefix("text/plain") {
      let data = try await body.readData(limit: 1024 * 1024)
      let items = try HttpPercent.parseQuery(String(decoding: data, as: UTF8.self))
      for q in items { p.values[q.name, default: []].append(q.value) }
    }
    return p
  }

  // MARK: Handlers

  private func handleLogin(_ req: HttpRequest, body: HttpRequestBody, cfg: HttpServerConfig)
    async throws -> HttpResponse
  {
    let params = try await params(req, body: body)
    let pin = params.str("pin") ?? ""
    switch auth.login(pin: pin, config: cfg, ip: req.remoteAddress) {
    case .ok(let token):
      var r = HttpResponse.json(["ok": true])
      r.headers.add(
        "Set-Cookie",
        "\(HttpAuthGate.cookieName)=\(token); Path=/; Max-Age=\(Int(auth.sessionLifetime)); HttpOnly; SameSite=Strict"
      )
      return r
    case .denied:
      return .error(401, "Wrong PIN", code: "bad_pin")
    case .locked(let s):
      var r = HttpResponse.error(429, "Too many failed attempts; retry in \(s)s", code: "locked")
      r.headers["Retry-After"] = String(s)
      return r
    }
  }

  static func nodeJSON(_ n: VfsNode) -> [String: Any] {
    var o: [String: Any] = [
      "name": n.name, "path": n.path, "isDir": n.isDirectory, "size": n.size,
      "mtime": n.modified?.httpEpochMillis ?? 0,
    ]
    if !n.isDirectory { o["mime"] = n.mimeType ?? MimeTypes.guess(n.name) }
    return o
  }

  private func handleList(_ req: HttpRequest, cfg: HttpServerConfig) async throws -> HttpResponse {
    let path = try HttpRouter.resolvePath(req.query("path"))
    let field = SortField(rawValue: req.query("sort") ?? "name") ?? .name
    let asc = (req.query("order") ?? "asc").lowercased() != "desc"
    let showHidden = cfg.showHiddenFiles || req.query("hidden") == "1"
    var nodes = try await fileSystem.list(path)
    if !showHidden { nodes = nodes.filter { !$0.isHidden } }
    nodes = nodes.sorted(by: field, ascending: asc)
    return .json([
      "ok": true, "path": path, "readOnly": cfg.readOnly || fileSystem.isReadOnly,
      "entries": nodes.map(HttpRouter.nodeJSON),
    ])
  }

  private func handleStat(_ req: HttpRequest) async throws -> HttpResponse {
    let path = try HttpRouter.resolvePath(req.query("path"))
    let node = try await fileSystem.stat(path)
    var o = HttpRouter.nodeJSON(node)
    o["ok"] = true
    return .json(o)
  }

  private func checkWritable(_ cfg: HttpServerConfig) throws {
    if cfg.readOnly || fileSystem.isReadOnly { throw HttpRouteError.readOnly() }
  }

  private func handleMkdir(
    _ req: HttpRequest, body: HttpRequestBody, cfg: HttpServerConfig, android: Bool
  ) async throws -> HttpResponse {
    try checkWritable(cfg)
    let params = try await params(req, body: body)
    let parent = try HttpRouter.resolvePath(params.str("path"))
    let name = (params.str("name") ?? "").trimmingCharacters(in: .whitespaces)
    guard VfsPath.isValidName(name) else {
      throw HttpRouteError(400, "Invalid folder name", code: "invalid_name")
    }
    let parentNode = try await fileSystem.stat(parent)
    guard parentNode.isDirectory else {
      throw HttpRouteError(400, "Parent path is not a folder", code: "not_a_directory")
    }
    let target = VfsPath.join(parent, name)
    if let existing = try? await fileSystem.stat(target) {
      if !existing.isDirectory {
        throw HttpRouteError(409, "A file named '\(name)' already exists", code: "exists")
      }
      if !android {
        throw HttpRouteError(409, "A folder named '\(name)' already exists", code: "exists")
      }
    } else {
      try await fileSystem.createDirectory(target)
    }
    return .json(["ok": true, "path": target], status: 201)
  }

  private func handleDelete(_ req: HttpRequest, body: HttpRequestBody, cfg: HttpServerConfig)
    async throws -> HttpResponse
  {
    try checkWritable(cfg)
    let params = try await params(req, body: body)
    let raw = params.all("paths") + params.all("path")
    guard !raw.isEmpty else { throw HttpRouteError(400, "Missing 'paths'", code: "missing") }
    var paths: [String] = []
    for r in raw { paths.append(try HttpRouter.resolvePath(r)) }
    if paths.contains(where: VfsPath.isRoot) {
      throw HttpRouteError(403, "Cannot delete the shared root", code: "access_denied")
    }
    var deleted = 0
    for path in paths {
      try await fileSystem.delete(path)
      deleted += 1
    }
    return .json(["ok": true, "deleted": deleted])
  }

  private func handleRename(_ req: HttpRequest, body: HttpRequestBody, cfg: HttpServerConfig)
    async throws -> HttpResponse
  {
    try checkWritable(cfg)
    let params = try await params(req, body: body)
    let from = try HttpRouter.resolvePath(params.str("path") ?? params.str("from"))
    if VfsPath.isRoot(from) {
      throw HttpRouteError(403, "Cannot rename the root", code: "access_denied")
    }
    let to: String
    if let name = params.str("name") {
      let n = name.trimmingCharacters(in: .whitespaces)
      guard VfsPath.isValidName(n) else {
        throw HttpRouteError(400, "Invalid name", code: "invalid_name")
      }
      to = VfsPath.join(VfsPath.parent(from), n)
    } else if let dest = params.str("to") {
      to = try HttpRouter.resolvePath(dest)
    } else {
      throw HttpRouteError(400, "Missing 'name'", code: "missing")
    }
    if to == from { return .json(["ok": true, "path": to]) }
    try await fileSystem.move(from, to: to)
    return .json(["ok": true, "path": to])
  }

  static func contentDisposition(_ kind: String, filename: String) -> String {
    let ascii = String(
      filename.unicodeScalars.map { s -> Character in
        (s.value >= 0x20 && s.value < 0x7F && s != "\"" && s != "\\") ? Character(s) : "_"
      })
    return
      "\(kind); filename=\"\(ascii)\"; filename*=UTF-8''\(HttpPercent.encodeComponent(filename))"
  }

  static func etag(_ node: VfsNode) -> String {
    let ms = node.modified?.httpEpochMillis ?? 0
    return "\"\(String(node.size, radix: 16))-\(String(ms, radix: 16))\""
  }

  private func handleDownload(_ req: HttpRequest, attachment: Bool) async throws -> HttpResponse {
    let path = try HttpRouter.resolvePath(req.query("path"))
    let node = try await fileSystem.stat(path)
    if node.isDirectory {
      throw HttpRouteError(400, "Path is a folder; use /api/zip", code: "is_a_directory")
    }
    let size = node.size
    if size < 0 {
      return try await unknownSizeDownload(req, path: path, node: node, attachment: attachment)
    }
    let tag = HttpRouter.etag(node)
    var headers = HttpHeaders()
    headers["Accept-Ranges"] = "bytes"
    headers["ETag"] = tag
    let mtimeSec = node.modified.map {
      Date(timeIntervalSince1970: floor($0.timeIntervalSince1970))
    }
    if let m = mtimeSec { headers["Last-Modified"] = HttpDate.format(m) }
    let mime = node.mimeType ?? MimeTypes.guess(node.name)
    headers["Content-Type"] = mime
    headers["Content-Disposition"] = HttpRouter.contentDisposition(
      attachment ? "attachment" : "inline", filename: node.name)
    // User content is served on the UI's origin: sandbox it so HTML/SVG cannot script us.
    // Match Android parity: inline application/pdf on /raw omits CSP sandbox so browser PDF
    // viewers render cleanly, while attachment downloads and all other types keep sandbox.
    let isInlinePdf = !attachment && mime.lowercased().hasPrefix("application/pdf")
    if !isInlinePdf {
      headers["Content-Security-Policy"] = "sandbox"
    }
    headers["Cache-Control"] = "private, no-cache"

    // Conditional GET.
    if let inm = req.headers["If-None-Match"] {
      let tags = inm.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
      if tags.contains("*") || tags.contains(tag) || tags.contains("W/" + tag) {
        return HttpResponse(status: 304, headers: headers)
      }
    } else if let ims = req.headers["If-Modified-Since"], let since = HttpDate.parse(ims),
      let m = mtimeSec, m <= since, req.headers["Range"] == nil
    {
      return HttpResponse(status: 304, headers: headers)
    }

    var range = HttpRange.parse(req.headers["Range"], size: size)
    if let ifRange = req.headers["If-Range"]?.trimmingCharacters(in: .whitespaces) {
      let matches: Bool
      if ifRange.hasPrefix("\"") {
        matches = ifRange == tag
      } else if ifRange.hasPrefix("W/") {
        matches = false  // weak validators never match If-Range
      } else if let d = HttpDate.parse(ifRange), let m = mtimeSec {
        matches = d == m
      } else {
        matches = false
      }
      if !matches { range = .full }
    }

    let head = req.method == "HEAD"
    switch range {
    case .unsatisfiable:
      headers["Content-Range"] = "bytes */\(size)"
      headers["Content-Type"] = "application/json; charset=utf-8"
      headers.remove("Content-Disposition")
      let body = Data(JSONUtil.string(["ok": false, "error": "Range not satisfiable"]).utf8)
      return HttpResponse(status: 416, headers: headers, body: .data(body))
    case .partial(let start, let end):
      let len = end - start + 1
      headers["Content-Range"] = "bytes \(start)-\(end)/\(size)"
      if head {
        headers["Content-Length"] = String(len)
        return HttpResponse(status: 206, headers: headers)
      }
      let stream = try await fileSystem.openRead(path, offset: start)
      return HttpResponse(
        status: 206, headers: headers,
        body: .stream(LimitedReadStream(stream, limit: len), length: len))
    case .full:
      if head {
        headers["Content-Length"] = String(size)
        return HttpResponse(status: 200, headers: headers)
      }
      let stream = try await fileSystem.openRead(path, offset: 0)
      let client = req.remoteAddress
      let counting = CountingReadStream(LimitedReadStream(stream, limit: size))
      let resp = HttpResponse(status: 200, headers: headers, body: .stream(counting, length: size))
      emit(.transfer(upload: false, path: path, bytes: size, client: client))
      return resp
    }
  }

  /// Size unknown until read (Drive Workspace exports, shortcuts): no Range / ETag, body is
  /// streamed with chunked transfer encoding (HEAD carries neither length nor body).
  private func unknownSizeDownload(
    _ req: HttpRequest, path: String, node: VfsNode, attachment: Bool
  ) async throws -> HttpResponse {
    var headers = HttpHeaders()
    headers["Accept-Ranges"] = "none"
    let mime = node.mimeType ?? MimeTypes.guess(node.name)
    headers["Content-Type"] = mime
    headers["Content-Disposition"] = HttpRouter.contentDisposition(
      attachment ? "attachment" : "inline", filename: node.name)
    let isInlinePdf = !attachment && mime.lowercased().hasPrefix("application/pdf")
    if !isInlinePdf {
      headers["Content-Security-Policy"] = "sandbox"
    }
    headers["Cache-Control"] = "no-store"
    if req.method == "HEAD" {
      return HttpResponse(status: 200, headers: headers, body: .writer { _ in })
    }
    let stream = try await fileSystem.openRead(path, offset: 0)
    let client = req.remoteAddress
    let router = self
    return HttpResponse(
      status: 200, headers: headers,
      body: .writer { sink in
        var total: Int64 = 0
        do {
          while true {
            let d = try await stream.read(maxLength: 256 * 1024)
            if d.isEmpty { break }
            try await sink(d)
            total += Int64(d.count)
          }
        } catch {
          await stream.close()
          throw error
        }
        await stream.close()
        router.emit(.transfer(upload: false, path: path, bytes: total, client: client))
      })
  }

  public enum UploadConflict: String, Sendable {
    case rename, overwrite, skip
  }

  /// Creates intermediate folders for `rel` below `dir` and applies the conflict policy.
  /// Returns nil when the file should be skipped.
  func prepareUploadTarget(dir: String, rel: String, conflict: UploadConflict) async throws
    -> String?
  {
    var comps = rel.split(separator: "/").map(String.init)
    guard let leaf = comps.popLast() else { throw HttpRouteError(400, "Empty file name") }
    var cur = dir
    for c in comps {
      cur = VfsPath.join(cur, c)
      if let n = try? await fileSystem.stat(cur) {
        if !n.isDirectory {
          throw HttpRouteError(409, "A file named '\(c)' already exists", code: "exists")
        }
      } else {
        do {
          try await fileSystem.createDirectory(cur)
        } catch VfsError.alreadyExists {
        }
      }
    }
    var target = VfsPath.join(cur, leaf)
    if let existing = try? await fileSystem.stat(target) {
      if existing.isDirectory {
        throw HttpRouteError(409, "A folder named '\(leaf)' already exists", code: "exists")
      }
      switch conflict {
      case .overwrite: break
      case .skip: return nil
      case .rename:
        let names = Set((try await fileSystem.list(cur)).map { $0.name.lowercased() })
        let unique = VfsPath.uniqueName(leaf) { names.contains($0.lowercased()) }
        target = VfsPath.join(cur, unique)
      }
    }
    return target
  }

  /// Sanitizes a client-provided upload name (may carry a relative folder path).
  static func uploadRelativePath(_ raw: String, allowFolders: Bool) -> String? {
    let cleaned = raw.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(
      in: .whitespacesAndNewlines)
    if allowFolders {
      if cleaned.split(separator: "/").contains("..") { return nil }
      if let rel = VfsPath.safeRelativePath(
        cleaned.hasPrefix("/") ? String(cleaned.drop(while: { $0 == "/" })) : cleaned)
      {
        return rel.split(separator: "/").count <= 32 ? rel : nil
      }
      return nil
    }
    let leaf = cleaned.split(separator: "/").last.map(String.init) ?? ""
    return VfsPath.isValidName(leaf) ? leaf : nil
  }

  private func checkSpace(_ length: Int64?, reserve: Int64) async throws {
    guard let len = length, len > 0, let usage = await fileSystem.storageUsage() else { return }
    if usage.free - len < reserve {
      throw HttpRouteError(507, "Not enough free storage space", code: "no_space")
    }
  }

  private func handleUpload(
    _ req: HttpRequest, body: HttpRequestBody, cfg: HttpServerConfig, android: Bool
  ) async throws -> HttpResponse {
    try checkWritable(cfg)
    let dir = try HttpRouter.resolvePath(req.query("path"))
    let dirNode = try await fileSystem.stat(dir)
    guard dirNode.isDirectory else {
      throw HttpRouteError(400, "Destination path is not a folder", code: "not_a_directory")
    }
    guard
      let conflict = UploadConflict(rawValue: (req.query("conflict") ?? "overwrite").lowercased())
    else { throw HttpRouteError(400, "Invalid conflict policy", code: "bad_conflict") }
    try await checkSpace(
      body.contentLength, reserve: min(cfg.freeSpaceReserveBytes, 16 * 1024 * 1024))
    let client = req.remoteAddress

    if let boundary = MultipartReader.boundary(from: req.contentType) {
      let reader = MultipartReader(body: body, boundary: boundary)
      var files = 0
      var bytes: Int64 = 0
      var paths: [String] = []
      var pendingRel: String?
      while let part = try await reader.nextPart() {
        guard let filename = part.filename else {
          let name = (part.name ?? "").lowercased()
          let value = try await reader.readPartString(limit: 8 * 1024)
          if name == "relpath" || name == "relativepath" || name == "fullpath" {
            pendingRel = value
          }
          continue
        }
        let rawName = (pendingRel?.isEmpty == false ? pendingRel : nil) ?? filename
        pendingRel = nil
        if rawName.isEmpty && filename.isEmpty { continue }  // empty <input type=file>
        guard
          let rel = HttpRouter.uploadRelativePath(rawName, allowFolders: true)
            ?? HttpRouter.uploadRelativePath(filename, allowFolders: false)
        else { throw HttpRouteError(400, "Invalid file name", code: "invalid_name") }
        guard let target = try await prepareUploadTarget(dir: dir, rel: rel, conflict: conflict)
        else { continue }
        let counting = CountingReadStream(reader.partStream())
        try await fileSystem.writeFile(target, from: counting, expectedSize: nil, progress: nil)
        files += 1
        bytes += counting.count
        paths.append(target)
        emit(.transfer(upload: true, path: target, bytes: counting.count, client: client))
      }
      if files == 0 && android {
        throw HttpRouteError(400, "No files found in multipart upload", code: "no_files")
      }
      return .json(["ok": true, "files": files, "bytes": bytes, "paths": paths], status: 201)
    }

    // Raw body upload: `?name=` (or X-File-Name header, percent-encoded).
    let rawName =
      req.query("name") ?? req.headers["X-File-Name"].flatMap { HttpPercent.decode($0) } ?? ""
    guard let rel = HttpRouter.uploadRelativePath(rawName, allowFolders: !android) else {
      throw HttpRouteError(400, "Missing or invalid 'name'", code: "invalid_name")
    }
    guard let target = try await prepareUploadTarget(dir: dir, rel: rel, conflict: conflict) else {
      _ = await body.drain()
      return .json(
        [
          "ok": true, "name": VfsPath.name(rel), "path": VfsPath.join(dir, rel), "bytes": 0,
          "skipped": true,
        ],
        status: 200)
    }
    let counting = CountingReadStream(body)
    try await fileSystem.writeFile(
      target, from: counting, expectedSize: body.contentLength, progress: nil)
    emit(.transfer(upload: true, path: target, bytes: counting.count, client: client))
    return .json(
      [
        "ok": true, "name": VfsPath.name(target), "path": target, "bytes": counting.count,
        "files": 1, "paths": [target],
      ], status: 201)
  }

  private func handleZip(_ req: HttpRequest, cfg: HttpServerConfig) async throws -> HttpResponse {
    var raw: [String] = []
    for v in req.queryAll("path") + req.queryAll("paths") {
      if v.hasPrefix("["), let data = v.data(using: .utf8),
        let arr = try? JSONSerialization.jsonObject(with: data) as? [Any]
      {
        raw += arr.compactMap { $0 as? String }
      } else {
        raw.append(v)
      }
    }
    if raw.isEmpty { raw = ["/"] }
    var items: [(String, VfsNode)] = []
    var seen = Set<String>()
    for r in raw {
      let p = try HttpRouter.resolvePath(r)
      if !seen.insert(p).inserted { continue }
      items.append((p, try await fileSystem.stat(p)))
    }
    let fs = fileSystem
    let showHidden = cfg.showHiddenFiles
    let archiveName: String = {
      if items.count == 1 {
        let (p, n) = items[0]
        let stem = VfsPath.isRoot(p) ? (fs.displayName.isEmpty ? "files" : fs.displayName) : n.name
        return stem + ".zip"
      }
      return "files.zip"
    }()
    var headers = HttpHeaders()
    headers["Content-Type"] = "application/zip"
    headers["Content-Disposition"] = HttpRouter.contentDisposition(
      "attachment", filename: archiveName)
    headers["Cache-Control"] = "no-store"
    let snapshot = items
    let client = req.remoteAddress
    let router = self
    return HttpResponse(
      status: 200, headers: headers,
      body: .writer { sink in
        let zip = ZipStreamWriter(sink: sink)
        var total: Int64 = 0
        for (path, node) in snapshot {
          let prefix = VfsPath.isRoot(path) ? "" : node.name
          let mtime = node.modified ?? Date()
          if node.isDirectory {
            if !prefix.isEmpty { try await zip.addDirectory(prefix, modified: mtime) }
            for child in try await fs.walk(path) {
              guard let rel = VfsPath.relative(child.path, to: path), !rel.isEmpty else { continue }
              if !showHidden && rel.split(separator: "/").contains(where: { $0.hasPrefix(".") }) {
                continue
              }
              let name = prefix.isEmpty ? rel : prefix + "/" + rel
              if child.isDirectory {
                try await zip.addDirectory(name, modified: child.modified ?? mtime)
              } else {
                let s = try await fs.openRead(child.path, offset: 0)
                try await zip.addFile(name, modified: child.modified ?? mtime, source: s)
                total += max(0, child.size)
              }
            }
          } else {
            let s = try await fs.openRead(path, offset: 0)
            try await zip.addFile(prefix, modified: mtime, source: s)
            total += max(0, node.size)
          }
        }
        try await zip.finish()
        router.emit(.transfer(upload: false, path: archiveName, bytes: total, client: client))
      })
  }

  static func escapeHTML(_ s: String) -> String {
    var out = ""
    out.reserveCapacity(s.count)
    for c in s {
      switch c {
      case "&": out += "&amp;"
      case "<": out += "&lt;"
      case ">": out += "&gt;"
      case "\"": out += "&quot;"
      case "'": out += "&#39;"
      default: out.append(c)
      }
    }
    return out
  }

  /// Android-compatible server-rendered listing (works without JavaScript).
  private func handleBrowse(_ req: HttpRequest, cfg: HttpServerConfig) async throws -> HttpResponse
  {
    let path = try HttpRouter.resolvePath(req.query("path"))
    var nodes = try await fileSystem.list(path)
    if !cfg.showHiddenFiles { nodes = nodes.filter { !$0.isHidden } }
    nodes = nodes.sorted(by: .name, ascending: true)
    let e = HttpRouter.escapeHTML
    let q = HttpPercent.encodeComponent
    let lang = L10n.currentLanguage
    var h = """
      <!doctype html><html lang="\(e(lang.htmlLang))"><head><meta charset="utf-8">
      <meta name="viewport" content="width=device-width,initial-scale=1">
      <title>\(e(cfg.deviceName)) – \(e(path))</title>
      <style>body{font:15px -apple-system,system-ui,sans-serif;margin:0;padding:16px;max-width:900px;margin:auto}
      a{color:#0a66d8;text-decoration:none}.crumb{margin:8px 0 16px}.row{display:flex;gap:12px;padding:10px 4px;border-bottom:1px solid #8883}
      .n{flex:1;word-break:break-all}.m{color:#888;white-space:nowrap;font-size:13px}
      @media (prefers-color-scheme:dark){body{background:#111;color:#eee}a{color:#6ab0ff}}</style></head><body>
      <h2>\(e(cfg.deviceName))</h2><div class="crumb"><a href="/browse">\(e(L10n.tr(.webHome, lang: lang)))</a>
      """
    var running = ""
    for seg in VfsPath.components(path) {
      running += "/" + seg
      h += " / <a href=\"/browse?path=\(q(running))\">\(e(seg))</a>"
    }
    h +=
      " · <a href=\"/zip?path=\(q(path))\">\(e(L10n.tr(.webBrowseDownloadFolder, lang: lang)))</a> · <a href=\"/\">\(e(L10n.tr(.webBrowseFullUi, lang: lang)))</a></div>"
    if !VfsPath.isRoot(path) {
      h +=
        "<div class=\"row\"><a class=\"n\" href=\"/browse?path=\(q(VfsPath.parent(path)))\">⬆︎ \(e(L10n.tr(.webBrowseParentFolder, lang: lang)))</a></div>"
    }
    for n in nodes {
      if n.isDirectory {
        h +=
          "<div class=\"row\"><a class=\"n\" href=\"/browse?path=\(q(n.path))\">📁 \(e(n.name))</a>"
        h += "<a class=\"m\" href=\"/zip?path=\(q(n.path))\">zip</a></div>"
      } else {
        h += "<div class=\"row\"><a class=\"n\" href=\"/raw?path=\(q(n.path))\">📄 \(e(n.name))</a>"
        h += "<span class=\"m\">\(n.size < 0 ? "—" : e(ByteFormat.string(n.size)))</span>"
        h +=
          "<a class=\"m\" href=\"/raw?path=\(q(n.path))&amp;download=1\">\(e(L10n.tr(.webBrowseDownloadLink, lang: lang)))</a></div>"
      }
    }
    if nodes.isEmpty { h += "<p class=\"m\">\(e(L10n.tr(.emptyFolderTitle, lang: lang)))</p>" }
    h += "</body></html>"
    var resp = HttpResponse.html(h)
    resp.headers["X-Frame-Options"] = "DENY"
    resp.headers["Content-Security-Policy"] = "frame-ancestors 'none'"
    return resp
  }
}

// MARK: - Server

/// Wi-Fi HTTP file server: web UI + JSON API + Android-compatible routes + peer receiver.
public final class HttpFileServer: @unchecked Sendable {
  public static let bonjourServiceType = "_minifile._tcp"

  public let router: HttpRouter
  private let listener = TcpListener()
  private let lock = NSLock()
  private var connections: [ObjectIdentifier: ByteStream] = [:]
  private var running = false
  private var _port: UInt16 = 0

  public init(fileSystem: VirtualFileSystem, config: HttpServerConfig = HttpServerConfig()) {
    router = HttpRouter(fileSystem: fileSystem, config: config)
  }

  public var fileSystem: VirtualFileSystem { router.fileSystem }

  /// Takes effect for new requests immediately (port / Bonjour changes need a restart).
  public var config: HttpServerConfig {
    get { router.config }
    set { router.config = newValue }
  }

  /// Approval gate for incoming peer transfers; nil = auto-accept.
  public var approvalHandler: (@Sendable (PeerOffer) async -> Bool)? {
    get { router.peer.approvalHandler }
    set { router.peer.approvalHandler = newValue }
  }

  public var onEvent: (@Sendable (HttpServerEvent) -> Void)? {
    get { router.onEvent }
    set { router.onEvent = newValue }
  }

  public var peerReceiver: PeerReceiver { router.peer }

  /// Callback invoked when a hotspot joiner calls `POST /api/peer/announce` with a valid armed token.
  public var onPeerAnnounce: (@Sendable (PeerAnnouncement) -> Void)? {
    get { router.peer.onAnnounce }
    set { router.peer.onAnnounce = newValue }
  }

  public func armAnnounceToken(_ token: String, ttl: TimeInterval = 240) {
    router.peer.armAnnounceToken(token, ttl: ttl)
  }

  public func clearAnnounceToken() {
    router.peer.clearAnnounceToken()
  }

  /// Subnet-gated open Personal Hotspot announce (see `PeerReceiver.setOpenHotspotAnnounce`).
  public func setOpenHotspotAnnounce(enabled: Bool, allowedSubnets: [HotspotSubnet]) {
    router.peer.setOpenHotspotAnnounce(enabled: enabled, allowedSubnets: allowedSubnets)
  }

  public func armSessionToken(_ token: String, ttl: TimeInterval = 240, preApproved: Bool = true) {
    router.peer.armSessionToken(token, ttl: ttl, preApproved: preApproved)
  }

  public func clearSessionToken() {
    router.peer.clearSessionToken()
  }

  @discardableResult
  public func clearSessionToken(matching token: String) -> Bool {
    router.peer.clearSessionToken(matching: token)
  }

  public func armPreApprovedBeginToken(_ token: String, ttl: TimeInterval = 240) {
    router.peer.armPreApprovedBeginToken(token, ttl: ttl)
  }

  public func clearPreApprovedBeginToken() {
    router.peer.clearPreApprovedBeginToken()
  }

  @discardableResult
  public func clearPreApprovedBeginToken(matching token: String) -> Bool {
    router.peer.clearPreApprovedBeginToken(matching: token)
  }

  public var hasActivePreApprovedBeginToken: Bool {
    router.peer.hasActivePreApprovedBeginToken
  }

  public var port: UInt16 { lock.withLock { _port } }
  public var isRunning: Bool { lock.withLock { running } && listener.isRunning }
  public var activeConnections: Int { lock.withLock { connections.count } }

  /// `http://<ip>:<port>/` for every active LAN IPv4 interface.
  public var urls: [String] {
    let p = port
    guard p != 0 else { return [] }
    return NetworkInterfaces.ipv4Addresses().map { "http://\($0.address):\(p)/" }
  }

  /// Private LAN, loopback, link-local, CGNAT, and IPv6 link-local/ULA/site-local firewall (Spec D4).
  public static func isAllowedClientAddress(_ rawHost: String) -> Bool {
    var s = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if s.hasPrefix("["), s.hasSuffix("]") { s = String(s.dropFirst().dropLast()) }
    if let pct = s.firstIndex(of: "%") { s = String(s[..<pct]) }
    if s.hasPrefix("::ffff:"), s.contains(".") { s = String(s.dropFirst(7)) }
    if s.isEmpty { return false }
    if s == "localhost" || s == "::1" { return true }
    if let v4 = NetworkInterfaces.ipv4ToUInt32(s) {
      let b0 = UInt8((v4 >> 24) & 0xFF)
      let b1 = UInt8((v4 >> 16) & 0xFF)
      switch (b0, b1) {
      case (10, _), (127, _): return true
      case (172, 16...31): return true
      case (192, 168): return true
      case (169, 254): return true
      case (100, 64...127): return true
      default: return false
      }
    }
    if s.contains(":") {
      if s.hasPrefix("fe8") || s.hasPrefix("fe9") || s.hasPrefix("fea") || s.hasPrefix("feb") {
        return true  // IPv6 link-local (including AWDL awdl0)
      }
      if s.hasPrefix("fc") || s.hasPrefix("fd") {
        return true  // IPv6 ULA
      }
      if s.hasPrefix("fec") || s.hasPrefix("fed") || s.hasPrefix("fee") || s.hasPrefix("fef") {
        return true  // IPv6 site-local
      }
    }
    return false
  }

  /// Binds (preferred port, then fallbacks, then ephemeral) and starts accepting.
  @discardableResult
  public func start() async throws -> UInt16 {
    if isRunning { return port }
    let cfg = config
    var candidates: [UInt16] = []
    if cfg.port == 0 {
      candidates = [0]
    } else {
      for i in 0...max(0, cfg.portFallbackAttempts) {
        let p = Int(cfg.port) + i
        if p <= 65535 { candidates.append(UInt16(p)) }
      }
      candidates.append(0)
    }
    var lastError: Error = NetError.connectFailed("no port")
    for candidate in candidates {
      do {
        let txt: [String: String] = [
          "id": cfg.deviceId, "ver": cfg.appVersion, "ro": cfg.readOnly ? "1" : "0",
          "proto": "\(PeerProtocol.version)", "app": "Files",
        ]
        let bound = try await listener.start(
          port: candidate,
          bonjourName: cfg.advertiseBonjour ? cfg.deviceName : nil,
          bonjourType: cfg.advertiseBonjour ? HttpFileServer.bonjourServiceType : nil,
          txtRecord: cfg.advertiseBonjour ? txt : [:],
          includePeerToPeer: cfg.includePeerToPeer,
          onStopped: { [weak self] _ in self?.handleListenerTerminated() },
          onConnection: { [weak self] conn in self?.accept(conn) })
        lock.withLock {
          running = true
          _port = bound
        }
        router.boundPort = bound
        DiagnosticLog.shared.log(
          "HTTP",
          "HttpFileServer started port=\(bound) bonjour=\(cfg.advertiseBonjour) peerReceive=\(cfg.peerReceiveEnabled) readOnly=\(cfg.readOnly)"
        )
        router.emit(.started(port: bound))
        return bound
      } catch {
        lastError = error
      }
    }
    DiagnosticLog.shared.log(
      "HTTP",
      "HttpFileServer start failed reqPort=\(cfg.port) err=\(lastError.localizedDescription)"
    )
    throw lastError
  }

  /// Handles unexpected post-ready `NWListener` termination (e.g. iOS reclaiming the socket while
  /// backgrounded). Marks the server stopped without clearing armed tokens so foreground recovery
  /// can rebind transparently.
  private func handleListenerTerminated() {
    let result: (oldPort: UInt16, conns: [ByteStream])? = lock.withLock {
      guard running else { return nil }
      let p = _port
      running = false
      _port = 0
      let c = Array(connections.values)
      connections.removeAll()
      return (p, c)
    }
    guard let result = result else { return }
    DiagnosticLog.shared.log(
      "HTTP",
      "HttpFileServer unexpectedTermination oldPort=\(result.oldPort) closedConns=\(result.conns.count)"
    )
    result.conns.forEach { $0.close() }
    router.boundPort = 0
    router.emit(.stopped)
  }

  /// Test hook simulating a post-ready `NWListener` state transition without calling `stop()`.
  public func simulateListenerStateForTesting(_ state: NWListener.State) {
    listener.simulatePostReadyStateForTesting(state)
  }

  public func stop() {
    let result: (wasRunning: Bool, oldPort: UInt16, conns: [ByteStream]) = lock.withLock {
      let was = running
      let p = _port
      running = false
      _port = 0
      let c = Array(connections.values)
      connections.removeAll()
      return (was, p, c)
    }
    if result.wasRunning {
      DiagnosticLog.shared.log(
        "HTTP", "HttpFileServer stop oldPort=\(result.oldPort) closedConns=\(result.conns.count)")
    }
    listener.stop()
    result.conns.forEach { $0.close() }
    router.peer.cancelAll()
    router.peer.clearAnnounceToken()
    router.peer.clearSessionToken()
    router.peer.clearPreApprovedBeginToken()
    router.boundPort = 0
    router.emit(.stopped)
  }

  private func accept(_ conn: NWConnection) {
    if config.lanOnly, case .hostPort(let h, _) = conn.endpoint,
      !HttpFileServer.isAllowedClientAddress(h.plainString)
    {
      DiagnosticLog.shared.log("HTTP", "HttpFileServer rejected non-LAN client \(h.plainString)")
      conn.start(queue: .global())
      conn.cancel()
      return
    }
    let stream = ByteStream(connection: conn, readTimeout: config.idleTimeout)
    let id = ObjectIdentifier(stream)
    let admitted: Bool = lock.withLock {
      guard running, connections.count < config.maxConnections else { return false }
      connections[id] = stream
      return true
    }
    guard admitted else {
      DiagnosticLog.shared.log("HTTP", "HttpFileServer connection rejected (not running or at max)")
      conn.start(queue: .global())
      conn.cancel()
      return
    }
    Task.detached { [weak self] in
      await self?.serve(stream)
      _ = self?.lock.withLock { self?.connections.removeValue(forKey: id) }
      stream.close()
    }
  }

  private func serve(_ stream: ByteStream) async {
    do {
      try await stream.start(timeout: 10)
    } catch {
      return
    }
    if config.lanOnly, let r = stream.remoteHost, !HttpFileServer.isAllowedClientAddress(r) {
      return
    }
    let remote = stream.remoteHost ?? "unknown"
    let input = HttpInput(source: { max in try await stream.read(max: max) })
    let sink: HttpBodySink = { data in try await stream.write(data) }
    var served = 0
    while served < 1000 && isRunning {
      let req: HttpRequest
      do {
        guard let r = try await HttpRequestParser.readHead(from: input, remoteAddress: remote)
        else {
          return
        }
        req = r
      } catch let e as HttpError {
        if e != .closed {
          var resp = HttpResponse.error(e.status, e.localizedDescription)
          resp.closeConnection = true
          _ = try? await HttpResponseWriter.write(resp, to: sink, keepAlive: false)
        }
        return
      } catch {
        return
      }
      served += 1
      let framing: HttpRequestBody.Framing
      do {
        framing = try HttpRequestBody.framing(for: req)
      } catch {
        var resp = HttpRouter.errorResponse(error)
        resp.closeConnection = true
        _ = try? await HttpResponseWriter.write(
          resp, to: sink, http11: req.isHTTP11, keepAlive: false)
        return
      }
      var continueSender: (@Sendable () async throws -> Void)?
      if req.expectsContinue && req.isHTTP11 {
        continueSender = { try await stream.write(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)) }
      }
      let body = HttpRequestBody(framing: framing, input: input, continueSender: continueSender)
      var resp = await router.handle(req, body: body)
      var keep = req.keepAlive && !resp.closeConnection
      if !body.isComplete {
        if body.awaitingContinue {
          keep = false  // client never sent the body; don't try to resync
        } else if !(await body.drain(limit: 1024 * 1024)) {
          keep = false
        }
      }
      resp.closeConnection = !keep
      let reusable: Bool
      do {
        reusable = try await HttpResponseWriter.write(
          resp, to: sink, headOnly: req.method == "HEAD", http11: req.isHTTP11, keepAlive: keep)
      } catch {
        router.emit(
          .request(method: req.method, path: req.path, status: resp.status, client: remote))
        return
      }
      router.emit(.request(method: req.method, path: req.path, status: resp.status, client: remote))
      if !reusable { return }
    }
  }
}

// MARK: - Interfaces

public enum NetworkInterfaces {
  public struct Address: Sendable, Hashable, Equatable {
    public var interface: String
    public var address: String
    public var netmask: String

    public init(interface: String, address: String, netmask: String) {
      self.interface = interface
      self.address = address
      self.netmask = netmask
    }

    /// Prefix length derived from `netmask` (defaults to 24 if invalid/absent).
    public var prefixLength: Int {
      NetworkInterfaces.prefixLength(fromNetmask: netmask) ?? 24
    }

    /// This interface's subnet (e.g. `bridge100` `172.20.10.1/28`).
    public var subnet: HotspotSubnet {
      HotspotSubnet(address: address, prefixLength: prefixLength)
    }

    /// Effective 32-bit netmask (falls back to `/24` when `netmask` is empty/invalid).
    public var effectiveMaskUInt32: UInt32 {
      if let m = NetworkInterfaces.ipv4ToUInt32(netmask), m != 0 { return m }
      return 0xFFFF_FF00
    }

    /// Subnet-directed broadcast address (e.g. `192.168.43.255` or `172.20.10.15`), or nil for `/32`.
    public var broadcastAddress: String? {
      guard let ip = NetworkInterfaces.ipv4ToUInt32(address) else { return nil }
      let mask = effectiveMaskUInt32
      if mask == 0xFFFF_FFFF || mask == 0 { return nil }
      let bcast = (ip & mask) | ~mask
      return NetworkInterfaces.uint32ToIPv4(bcast)
    }

    /// Standard `.1` host inside this interface's subnet (`(ip & mask) | 1`).
    public var subnetGatewayGuess: String? {
      guard let ip = NetworkInterfaces.ipv4ToUInt32(address) else { return nil }
      let mask = effectiveMaskUInt32
      if mask == 0xFFFF_FFFF || mask == 0 { return nil }
      let gw = (ip & mask) | 1
      return NetworkInterfaces.uint32ToIPv4(gw)
    }

    /// True if `otherIPv4` falls inside this interface's subnet.
    public func contains(_ otherIPv4: String) -> Bool {
      guard let a = NetworkInterfaces.ipv4ToUInt32(address),
        let b = NetworkInterfaces.ipv4ToUInt32(otherIPv4)
      else { return false }
      let mask = effectiveMaskUInt32
      return (a & mask) == (b & mask)
    }
  }

  /// Parses dotted-quad IPv4 into network-order 32-bit integer (MSB = first octet).
  public static func ipv4ToUInt32(_ s: String) -> UInt32? {
    let parts = s.trimmingCharacters(in: .whitespaces).split(
      separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 4 else { return nil }
    var out: UInt32 = 0
    for p in parts {
      guard !p.isEmpty, p.count <= 3, p.allSatisfy({ $0.isASCII && $0.isNumber }),
        let b = UInt8(p)
      else { return nil }
      out = (out << 8) | UInt32(b)
    }
    return out
  }

  public static func uint32ToIPv4(_ v: UInt32) -> String {
    "\((v >> 24) & 0xFF).\((v >> 16) & 0xFF).\((v >> 8) & 0xFF).\(v & 0xFF)"
  }

  /// Prefix length of a contiguous dotted-quad netmask (`255.255.255.240` → 28), or nil when the
  /// mask is empty, zero, or non-contiguous.
  public static func prefixLength(fromNetmask netmask: String) -> Int? {
    guard let m = ipv4ToUInt32(netmask), m != 0 else { return nil }
    let ones = m.leadingZeroBitCount == 0 ? (~m).leadingZeroBitCount : 0
    guard ones > 0, ones == m.nonzeroBitCount else { return nil }
    return ones
  }

  /// Every active iOS Personal Hotspot `bridge*` interface (plus a bare `172.20.10.1`).
  public static func personalHotspotAddresses(in addresses: [Address] = ipv4Addresses())
    -> [Address]
  {
    addresses.filter { $0.interface.hasPrefix("bridge") || $0.address == "172.20.10.1" }
  }

  /// True when both IPv4 strings share the same `/24` prefix.
  public static func sameSubnet24(_ a: String, _ b: String) -> Bool {
    guard let x = ipv4ToUInt32(a), let y = ipv4ToUInt32(b) else { return false }
    return (x & 0xFFFF_FF00) == (y & 0xFFFF_FF00)
  }

  /// Excludes tunnel, IPsec, AWDL/LLW internal, and cellular (`pdp_ip*`) interfaces (Spec D4).
  public static func isAllowedLanInterface(_ name: String) -> Bool {
    if name.isEmpty { return false }
    let excludedPrefixes = ["utun", "ipsec", "awdl", "llw", "pdp_ip", "lo"]
    for p in excludedPrefixes where name.hasPrefix(p) {
      return false
    }
    return true
  }

  /// Filters out cellular/tunnel interfaces and sorts `en0` first, then `bridge*` (`bridge100`), then name.
  public static func filterAndSort(_ raw: [Address]) -> [Address] {
    raw
      .filter { isAllowedLanInterface($0.interface) && ipv4ToUInt32($0.address) != nil }
      .sorted { a, b in
        func rank(_ name: String) -> Int {
          if name == "en0" { return 0 }
          if name.hasPrefix("bridge") { return 1 }
          if name.hasPrefix("en") { return 2 }
          return 3
        }
        let ra = rank(a.interface)
        let rb = rank(b.interface)
        if ra != rb { return ra < rb }
        if a.interface != b.interface { return a.interface < b.interface }
        return a.address < b.address
      }
  }

  /// Active iOS Personal Hotspot interface (`bridge100` / `172.20.10.1`), if turned on.
  public static func personalHotspotAddress(in addresses: [Address] = ipv4Addresses()) -> Address? {
    if let b = addresses.first(where: {
      $0.interface.hasPrefix("bridge") && $0.address == "172.20.10.1"
    }) {
      return b
    }
    if let b = addresses.first(where: { $0.interface.hasPrefix("bridge") }) {
      return b
    }
    return addresses.first(where: { $0.address == "172.20.10.1" })
  }

  public static var isPersonalHotspotActive: Bool {
    personalHotspotAddress() != nil
  }

  /// Non-loopback, non-cellular, up IPv4 interfaces (Wi-Fi `en0` first, then `bridge100`).
  public static func ipv4Addresses() -> [Address] {
    var out: [Address] = []
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
    defer { freeifaddrs(ifaddr) }
    var ptr: UnsafeMutablePointer<ifaddrs>? = first
    while let p = ptr {
      defer { ptr = p.pointee.ifa_next }
      let flags = Int32(p.pointee.ifa_flags)
      guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0, let sa = p.pointee.ifa_addr,
        sa.pointee.sa_family == UInt8(AF_INET)
      else { continue }
      let name = String(cString: p.pointee.ifa_name)
      guard isAllowedLanInterface(name) else { continue }
      func str(_ addr: UnsafeMutablePointer<sockaddr>?) -> String {
        guard let addr = addr else { return "" }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        getnameinfo(
          addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST
        )
        return String(cString: host)
      }
      out.append(Address(interface: name, address: str(sa), netmask: str(p.pointee.ifa_netmask)))
    }
    return filterAndSort(out)
  }
}
