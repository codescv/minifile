import Foundation

/// Saved remote FTP server (persisted by the UI; store `password` in the Keychain when
/// possible and inject it before mounting).
public struct FtpServerConfig: Codable, Sendable, Hashable, Identifiable {
  public var id: String
  public var name: String
  public var host: String
  public var port: UInt16
  public var username: String
  public var password: String
  public var anonymous: Bool
  /// Remote directory mapped to the VFS root; empty = the login directory (`PWD`).
  public var initialPath: String
  public var useUTF8: Bool

  public init(
    id: String = UUID().uuidString, name: String = "", host: String, port: UInt16 = 21,
    username: String = "", password: String = "", anonymous: Bool = false,
    initialPath: String = "", useUTF8: Bool = true
  ) {
    self.id = id
    self.name = name
    self.host = host
    self.port = port
    self.username = username
    self.password = password
    self.anonymous = anonymous
    self.initialPath = initialPath
    self.useUTF8 = useUTF8
  }

  enum CodingKeys: String, CodingKey {
    case id, name, host, port, username, password, anonymous, initialPath, useUTF8
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
    name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
    host = try c.decode(String.self, forKey: .host)
    port = try c.decodeIfPresent(UInt16.self, forKey: .port) ?? 21
    username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
    password = try c.decodeIfPresent(String.self, forKey: .password) ?? ""
    anonymous = try c.decodeIfPresent(Bool.self, forKey: .anonymous) ?? false
    initialPath = try c.decodeIfPresent(String.self, forKey: .initialPath) ?? ""
    useUTF8 = try c.decodeIfPresent(Bool.self, forKey: .useUTF8) ?? true
  }

  /// `name` or `host:port` for display.
  public var displayName: String {
    if !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
    return port == 21 ? host : "\(host):\(port)"
  }

  var effectiveUser: String { anonymous || username.isEmpty ? "anonymous" : username }
  var effectivePassword: String { anonymous ? "minifile@" : password }

  /// Copy with `host` cleaned up from whatever the user typed or pasted
  /// (`ftp://user@host:2121/dir`, `host:2121`, `[fe80::1]:21`, surrounding spaces / newlines,
  /// full-width `：`/`。`). A port, remote folder or credentials embedded in the host field are moved
  /// into their own fields (an explicit, non-empty field always wins over URL parts for folder /
  /// credentials).
  public func normalized() -> FtpServerConfig {
    var c = self
    let parsed = FtpHostInput.parse(host)
    c.host = parsed.host
    if let p = parsed.port { c.port = p }
    if c.port == 0 { c.port = 21 }
    if let path = parsed.path, !VfsPath.isRoot(path),
      c.initialPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      c.initialPath = path
    }
    c.initialPath = c.initialPath.trimmingCharacters(in: .whitespacesAndNewlines)
    if let u = parsed.username, !u.isEmpty, c.username.isEmpty {
      if u.lowercased() == "anonymous" || u.lowercased() == "ftp" {
        c.anonymous = true
      } else {
        c.username = u
        c.anonymous = false
        if let pw = parsed.password, c.password.isEmpty { c.password = pw }
      }
    }
    c.username = c.username.trimmingCharacters(in: .whitespacesAndNewlines)
    return c
  }
}

/// Lenient parser for the FTP "Host or IP" field.
public struct FtpHostInput: Equatable, Sendable {
  public var scheme: String?
  public var host: String
  public var port: UInt16?
  public var path: String?
  public var username: String?
  public var password: String?

  public init(
    scheme: String? = nil, host: String, port: UInt16? = nil, path: String? = nil,
    username: String? = nil, password: String? = nil
  ) {
    self.scheme = scheme
    self.host = host
    self.port = port
    self.path = path
    self.username = username
    self.password = password
  }

  public static func parse(_ raw: String) -> FtpHostInput {
    // Full-width punctuation from CJK input methods and stray whitespace / newlines.
    var s = raw.replacingOccurrences(of: "\u{FF1A}", with: ":")
      .replacingOccurrences(of: "\u{3002}", with: ".")
      .replacingOccurrences(of: "\u{FF0E}", with: ".")
      .replacingOccurrences(of: "\u{FF0F}", with: "/")
      .replacingOccurrences(of: "\u{FF20}", with: "@")
    s = String(s.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
    var out = FtpHostInput(host: "")
    if let r = s.range(of: "://") {
      out.scheme = s[..<r.lowerBound].lowercased()
      s = String(s[r.upperBound...])
    }
    // Authority ends at the first `/` (path), `?` or `#`.
    var authority = s
    if let slash = s.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
      authority = String(s[..<slash])
      if s[slash] == "/" {
        var path = String(s[slash...])
        if let q = path.firstIndex(where: { $0 == "?" || $0 == "#" }) {
          path = String(path[..<q])
        }
        path = path.removingPercentEncoding ?? path
        let normalized = VfsPath.normalize(path)
        out.path = normalized
      }
    }
    if let at = authority.lastIndex(of: "@") {
      let info = String(authority[..<at])
      authority = String(authority[authority.index(after: at)...])
      if let colon = info.firstIndex(of: ":") {
        let u = String(info[..<colon])
        let p = String(info[info.index(after: colon)...])
        out.username = u.removingPercentEncoding ?? u
        out.password = p.removingPercentEncoding ?? p
      } else {
        out.username = info.removingPercentEncoding ?? info
      }
    }
    if authority.hasPrefix("["), let close = authority.firstIndex(of: "]") {
      out.host = String(authority[authority.index(after: authority.startIndex)..<close])
      let rest = authority[authority.index(after: close)...]
      if rest.hasPrefix(":"), let p = UInt16(rest.dropFirst()), p > 0 { out.port = p }
    } else if authority.filter({ $0 == ":" }).count == 1, let colon = authority.firstIndex(of: ":")
    {
      out.host = String(authority[..<colon])
      if let p = UInt16(authority[authority.index(after: colon)...]), p > 0 { out.port = p }
    } else {
      // Plain host name / IPv4, or a bare IPv6 literal (several colons, no port).
      out.host = authority
    }
    return out
  }
}

/// Bounded pool of logged-in `FtpClient`s (one transfer per control connection).
final class FtpClientPool: @unchecked Sendable {
  private let lock = NSLock()
  private var idle: [FtpClient] = []
  private var active = 0
  private var waiters: [CheckedContinuation<Void, Never>] = []
  private let maxConnections: Int
  private let factory: @Sendable () async throws -> FtpClient

  init(maxConnections: Int, factory: @escaping @Sendable () async throws -> FtpClient) {
    self.maxConnections = max(1, maxConnections)
    self.factory = factory
  }

  private func waitForSlot() async {
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      lock.lock()
      if active < maxConnections {
        active += 1
        lock.unlock()
        c.resume()
      } else {
        waiters.append(c)
        lock.unlock()
      }
    }
  }

  private func releaseSlot() {
    lock.lock()
    if waiters.isEmpty {
      active -= 1
      lock.unlock()
    } else {
      // Hand the slot straight to the next waiter.
      let w = waiters.removeFirst()
      lock.unlock()
      w.resume()
    }
  }

  private func popIdle() -> FtpClient? {
    lock.lock()
    defer { lock.unlock() }
    return idle.popLast()
  }

  func acquire() async throws -> FtpClient {
    await waitForSlot()
    while let c = popIdle() {
      guard c.isConnected else { continue }
      if c.idleSeconds < 20 { return c }
      // Probe connections that may have hit the server's idle timeout.
      if (try? await c.noop()) != nil { return c }
      c.close()
    }
    do {
      return try await factory()
    } catch {
      releaseSlot()
      throw error
    }
  }

  func release(_ client: FtpClient, reusable: Bool) {
    if reusable && client.isConnected {
      lock.lock()
      idle.append(client)
      lock.unlock()
    } else {
      client.close()
    }
    releaseSlot()
  }

  func closeAll() async {
    lock.lock()
    let all = idle
    idle.removeAll()
    lock.unlock()
    for c in all { await c.quit() }
  }
}

/// `VirtualFileSystem` backed by a remote FTP server (pure-Swift client, passive mode).
///
/// Virtual `/` maps to `config.initialPath` (or the login directory). Operations use a
/// small connection pool so a long download never blocks directory listings; dropped
/// control connections are transparently re-established.
public final class FtpClientFileSystem: VirtualFileSystem, @unchecked Sendable {
  public let config: FtpServerConfig
  public let kind: VfsKind = .ftp
  public let isReadOnly = false
  /// `config.normalized()` actually used for connections / path mapping.
  private let effective: FtpServerConfig
  private let pool: FtpClientPool
  private let lock = NSLock()
  private var basePath: String?

  public var id: String { "ftp:\(config.id)" }
  public var displayName: String { config.displayName }

  public init(config: FtpServerConfig, maxConnections: Int = 3) {
    self.config = config
    // Defensive: heal hosts saved by older builds (`ftp://host:2121/`, trailing spaces, …).
    let cfg = config.normalized()
    self.effective = cfg
    self.pool = FtpClientPool(maxConnections: maxConnections) {
      let client = FtpClient(
        host: cfg.host, port: cfg.port, username: cfg.effectiveUser,
        password: cfg.effectivePassword, useUTF8: cfg.useUTF8)
      try await client.connect()
      return client
    }
  }

  /// Connects once and returns the server banner (UI "Test connection").
  public func testConnection() async throws -> String {
    try await withClient(path: "/") { c in
      _ = try await self.resolveBase(c)
      return c.welcome
    }
  }

  /// Closes idle connections (e.g. when the location is unmounted).
  public func disconnect() async {
    await pool.closeAll()
  }

  // MARK: Path mapping

  private func cachedBase() -> String? {
    lock.lock()
    defer { lock.unlock() }
    return basePath
  }

  private func resolveBase(_ c: FtpClient) async throws -> String {
    if let b = cachedBase() { return b }
    var base: String
    let initial = effective.initialPath.trimmingCharacters(in: .whitespacesAndNewlines)
    if initial.hasPrefix("/") {
      base = VfsPath.normalize(initial)
    } else {
      var home = (try? await c.pwd()) ?? "/"
      if !home.hasPrefix("/") { home = "/" }  // e.g. VMS / odd servers
      home = VfsPath.normalize(home)
      // A relative remote folder (`pub`, `share/docs`) is relative to the login directory.
      base = initial.isEmpty ? home : VfsPath.resolve(initial, cwd: home)
    }
    lock.lock()
    basePath = base
    lock.unlock()
    return base
  }

  /// Virtual path → absolute server path.
  private func remote(_ path: String, _ c: FtpClient) async throws -> String {
    let base = try await resolveBase(c)
    let v = VfsPath.normalize(path)
    if VfsPath.isRoot(v) { return base }
    return base == "/" ? v : base + v
  }

  // MARK: Error handling

  static func isConnectionError(_ error: Error) -> Bool {
    if let n = error as? NetError {
      // Definitive connect errors are not worth an automatic retry.
      return n != .localNetworkDenied
    }
    if let f = error as? FtpError {
      switch f {
      case .connectionLost, .notConnected: return true
      case .unexpectedReply(_, let r): return r.code == 421
      default: return false
      }
    }
    return false
  }

  static func map(_ error: Error, path: String) -> Error {
    if error is VfsError { return error }
    if error is CancellationError { return VfsError.cancelled }
    if let f = error as? FtpError {
      switch f {
      case .unexpectedReply(_, let r):
        let t = r.text.lowercased()
        switch r.code {
        case 530: return VfsError.accessDenied("FTP login required")
        case 553: return VfsError.invalidName(VfsPath.name(path))
        case 452, 552: return VfsError.io("Insufficient storage on the FTP server")
        case 550, 450, 551:
          if t.contains("exist") && !t.contains("not exist") && !t.contains("no such") {
            return VfsError.alreadyExists(path)
          }
          if t.contains("not empty") { return VfsError.notEmpty(path) }
          if t.contains("permission") || t.contains("denied") || t.contains("read-only")
            || t.contains("not allowed")
          {
            return VfsError.accessDenied(r.text)
          }
          return VfsError.notFound(path)
        default:
          return VfsError.remote(f.errorDescription ?? "FTP error")
        }
      case .loginFailed(let m): return VfsError.accessDenied(m)
      default: return VfsError.remote(f.errorDescription ?? "FTP error")
      }
    }
    return VfsError.remote(error.localizedDescription)
  }

  /// Runs `body` on a pooled client, retrying once on a dropped connection.
  private func withClient<T>(path: String, _ body: (FtpClient) async throws -> T) async throws -> T
  {
    var attempt = 0
    while true {
      let client: FtpClient
      do {
        client = try await pool.acquire()
      } catch {
        throw FtpClientFileSystem.map(error, path: path)
      }
      do {
        let r = try await body(client)
        pool.release(client, reusable: true)
        return r
      } catch {
        let lost = FtpClientFileSystem.isConnectionError(error)
        pool.release(client, reusable: !lost)
        if lost && attempt == 0 {
          attempt += 1
          continue
        }
        throw FtpClientFileSystem.map(error, path: path)
      }
    }
  }

  // MARK: VirtualFileSystem

  public func list(_ path: String) async throws -> [VfsNode] {
    let v = VfsPath.normalize(path)
    return try await withClient(path: v) { c in
      let entries = try await c.list(try await remote(v, c))
      return entries.map { $0.node(parent: v) }
    }
  }

  public func stat(_ path: String) async throws -> VfsNode {
    let v = VfsPath.normalize(path)
    if VfsPath.isRoot(v) {
      return VfsNode(path: "/", name: displayName, isDirectory: true)
    }
    return try await withClient(path: v) { c in
      let r = try await remote(v, c)
      if c.supportsMLST {
        do {
          if let e = try await c.mlst(r) {
            var n = e.node(parent: VfsPath.parent(v))
            n.name = VfsPath.name(v)
            n.path = v
            return n
          }
        } catch let e as FtpError where e.replyCode != nil && e.replyCode != 421 {
          throw VfsError.notFound(v)
        }
      }
      let parent = VfsPath.parent(v)
      let entries = try await c.list(try await remote(parent, c))
      guard let e = entries.first(where: { $0.name == VfsPath.name(v) }) else {
        throw VfsError.notFound(v)
      }
      return e.node(parent: parent)
    }
  }

  public func createDirectory(_ path: String) async throws {
    let v = VfsPath.normalize(path)
    let name = VfsPath.name(v)
    guard VfsPath.isValidName(name) else { throw VfsError.invalidName(name) }
    if await exists(v) { throw VfsError.alreadyExists(v) }
    try await withClient(path: v) { c in
      _ = try await c.mkd(try await remote(v, c))
    }
  }

  public func delete(_ path: String) async throws {
    let v = VfsPath.normalize(path)
    if VfsPath.isRoot(v) { throw VfsError.accessDenied("cannot delete the root") }
    let node = try await stat(v)
    try await withClient(path: v) { c in
      let r = try await remote(v, c)
      if node.isDirectory {
        try await deleteTree(c, remotePath: r)
      } else {
        try await c.dele(r)
      }
    }
  }

  private func deleteTree(_ c: FtpClient, remotePath: String) async throws {
    for e in try await c.list(remotePath) {
      try Task.checkCancellation()
      let child = remotePath == "/" ? "/" + e.name : remotePath + "/" + e.name
      if e.isDirectory && !e.isSymlink {
        try await deleteTree(c, remotePath: child)
      } else {
        try await c.dele(child)
      }
    }
    try await c.rmd(remotePath)
  }

  public func move(_ from: String, to: String) async throws {
    let src = VfsPath.normalize(from)
    let dst = VfsPath.normalize(to)
    if VfsPath.isRoot(src) { throw VfsError.accessDenied("cannot move the root") }
    if VfsPath.isStrictDescendant(dst, of: src) {
      throw VfsError.accessDenied("cannot move a folder into itself")
    }
    guard VfsPath.isValidName(VfsPath.name(dst)) else {
      throw VfsError.invalidName(VfsPath.name(dst))
    }
    let caseOnly = src.lowercased() == dst.lowercased() && src != dst
    if !caseOnly, await exists(dst) { throw VfsError.alreadyExists(dst) }
    try await withClient(path: src) { c in
      try await c.rename(try await remote(src, c), to: try await remote(dst, c))
    }
  }

  public func openRead(_ path: String, offset: Int64) async throws -> VfsReadStream {
    let v = VfsPath.normalize(path)
    var attempt = 0
    while true {
      let client: FtpClient
      do {
        client = try await pool.acquire()
      } catch {
        throw FtpClientFileSystem.map(error, path: v)
      }
      do {
        let r = try await remote(v, client)
        let pool = self.pool
        return try await client.retrieve(r, offset: max(0, offset)) { clean in
          pool.release(client, reusable: clean)
        }
      } catch {
        let lost = FtpClientFileSystem.isConnectionError(error)
        pool.release(client, reusable: !lost)
        if lost && attempt == 0 {
          attempt += 1
          continue
        }
        if let f = error as? FtpError, f.replyCode == 550, (try? await stat(v))?.isDirectory == true
        {
          throw VfsError.isADirectory(v)
        }
        throw FtpClientFileSystem.map(error, path: v)
      }
    }
  }

  public func writeFile(
    _ path: String, from source: VfsReadStream, expectedSize: Int64?, progress: ByteProgress?
  ) async throws {
    let v = VfsPath.normalize(path)
    let name = VfsPath.name(v)
    guard VfsPath.isValidName(name) else {
      await source.close()
      throw VfsError.invalidName(name)
    }
    let client: FtpClient
    do {
      client = try await pool.acquire()
    } catch {
      await source.close()
      throw FtpClientFileSystem.map(error, path: v)
    }
    let written: Int64
    do {
      let r = try await remote(v, client)
      written = try await client.store(r, from: source, progress: progress)
      pool.release(client, reusable: true)
    } catch {
      await source.close()
      pool.release(
        client, reusable: !FtpClientFileSystem.isConnectionError(error) && client.isConnected)
      throw FtpClientFileSystem.map(error, path: v)
    }
    if let expected = expectedSize, expected >= 0, written != expected {
      throw VfsError.io("Size mismatch for \(name): sent \(written) of \(expected) bytes")
    }
  }

  public func setModified(_ path: String, date: Date) async {
    let v = VfsPath.normalize(path)
    _ = try? await withClient(path: v) { c in
      if c.supportsMFMT { try await c.mfmt(try await remote(v, c), date: date) }
    }
  }
}
