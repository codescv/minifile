import Foundation
import Network

// MARK: - Events

/// Activity reported to the UI log while the server runs.
public enum FtpServerEvent: Sendable, Equatable {
  case started(port: UInt16)
  case stopped
  /// The listening socket died while running (e.g. iOS reclaimed it in the background); the server
  /// is no longer reachable until `start()` is called again.
  case listenerLost(port: UInt16)
  case clientConnected(ip: String)
  case clientRejected(ip: String, reason: String)
  case clientDisconnected(ip: String)
  case loginSucceeded(ip: String, user: String)
  case loginFailed(ip: String, user: String)
  case fileOperation(ip: String, command: String, path: String)
  case transferCompleted(ip: String, command: String, path: String, bytes: Int64)
  case transferFailed(ip: String, command: String, path: String, reason: String)
  case error(String)

  /// Human readable one-line description for the log view.
  public var message: String {
    switch self {
    case .started(let port): return "FTP server started on port \(port)"
    case .stopped: return "FTP server stopped"
    case .listenerLost(let port): return "FTP server stopped listening on port \(port)"
    case .clientConnected(let ip): return "\(ip) connected"
    case .clientRejected(let ip, let reason): return "\(ip) rejected: \(reason)"
    case .clientDisconnected(let ip): return "\(ip) disconnected"
    case .loginSucceeded(let ip, let user): return "\(ip) logged in as \(user)"
    case .loginFailed(let ip, let user): return "\(ip) failed login as \(user)"
    case .fileOperation(let ip, let cmd, let path): return "\(ip) \(cmd) \(path)"
    case .transferCompleted(let ip, let cmd, let path, let bytes):
      return "\(ip) \(cmd) \(path) (\(ByteFormat.string(bytes)))"
    case .transferFailed(let ip, let cmd, let path, let reason):
      return "\(ip) \(cmd) \(path) failed: \(reason)"
    case .error(let m): return m
    }
  }
}

// MARK: - Server

/// RFC 959 / 2428 / 3659 FTP server exposing any `VirtualFileSystem` (normally the app's
/// `LocalFileSystem`). Every path argument is resolved with `VfsPath.resolve(_:cwd:)`, so a
/// client can never address anything outside the VFS root.
public final class FtpServer: @unchecked Sendable {
  public struct Configuration: Sendable, Equatable {
    /// Preferred control port; `0` picks an ephemeral port.
    public var port: UInt16
    /// When `port` is busy, try `port+1 ... port+fallbackAttempts-1`, then an ephemeral port.
    public var portFallbackAttempts: Int
    /// Shown in the `220` banner. The PC Companion scanner looks for `MiniFile FTP`.
    public var serverName: String
    /// Accept any user name / password.
    public var allowAnonymous: Bool
    public var username: String
    public var password: String
    public var readOnly: Bool
    /// Optional fixed passive data port range (for firewalls); nil = ephemeral ports.
    public var passivePortRange: ClosedRange<UInt16>?
    /// Only accept clients from loopback / private LAN / link-local addresses.
    public var lanOnly: Bool
    /// Allow active mode (PORT / EPRT). The target must be the control client's own IP.
    public var allowActiveMode: Bool
    public var maxSessions: Int
    /// Control-connection idle timeout in seconds.
    public var idleTimeout: TimeInterval
    /// Advertise `_ftp._tcp` via Bonjour (requires `NSBonjourServices` in Info.plist).
    public var advertiseBonjour: Bool

    public init(
      port: UInt16 = 2121, portFallbackAttempts: Int = 10, serverName: String = "MiniFile FTP",
      allowAnonymous: Bool = true, username: String = "minifile", password: String = "",
      readOnly: Bool = false, passivePortRange: ClosedRange<UInt16>? = nil, lanOnly: Bool = true,
      allowActiveMode: Bool = true, maxSessions: Int = 16, idleTimeout: TimeInterval = 600,
      advertiseBonjour: Bool = false
    ) {
      self.port = port
      self.portFallbackAttempts = portFallbackAttempts
      self.serverName = serverName
      self.allowAnonymous = allowAnonymous
      self.username = username
      self.password = password
      self.readOnly = readOnly
      self.passivePortRange = passivePortRange
      self.lanOnly = lanOnly
      self.allowActiveMode = allowActiveMode
      self.maxSessions = maxSessions
      self.idleTimeout = idleTimeout
      self.advertiseBonjour = advertiseBonjour
    }
  }

  public let root: VirtualFileSystem
  private let lock = NSLock()
  private var config: Configuration
  private var listener: TcpListener?
  private var boundPort: UInt16?
  private var sessions: [UUID: FtpSession] = [:]
  private var eventHandler: (@Sendable (FtpServerEvent) -> Void)?
  private var readyDataConnections = 0

  public init(root: VirtualFileSystem, configuration: Configuration = Configuration()) {
    self.root = root
    self.config = configuration
  }

  private func locked<T>(_ body: () throws -> T) rethrows -> T {
    lock.lock()
    defer { lock.unlock() }
    return try body()
  }

  /// Current configuration. Changes apply to new sessions; a port change needs a restart.
  public var configuration: Configuration {
    get { locked { config } }
    set { locked { config = newValue } }
  }

  /// Event callback for the UI log (called on arbitrary threads).
  public var onEvent: (@Sendable (FtpServerEvent) -> Void)? {
    get { locked { eventHandler } }
    set { locked { eventHandler = newValue } }
  }

  public var isRunning: Bool { locked { listener?.isRunning ?? false } }
  /// Bound control port while running.
  public var port: UInt16? { locked { boundPort } }
  public var activeSessionCount: Int { locked { sessions.count } }
  /// IPs of currently connected clients.
  public var connectedClients: [String] { locked { sessions.values.map { $0.clientIP } } }
  /// Passive data connections accepted and started (TCP handshake completed) since `init`.
  /// Diagnostics / tests: a client's data connection must become ready as soon as it connects,
  /// before it sends `LIST` / `RETR` / `STOR`.
  public var establishedDataConnectionCount: Int { locked { readyDataConnections } }

  func noteDataConnectionReady() {
    locked { readyDataConnections += 1 }
  }

  func emit(_ event: FtpServerEvent) {
    let handler = locked { eventHandler }
    handler?(event)
  }

  /// A client command as written to the diagnostic log (`[FTP] <ip> > LIST -la`). The `PASS`
  /// argument is never recorded.
  public static func diagnosticCommand(verb: String, arg: String) -> String {
    if verb.uppercased() == "PASS" { return "PASS ***" }
    let a = arg.trimmingCharacters(in: .whitespaces)
    return a.isEmpty ? verb : "\(verb) \(a)"
  }

  /// Starts listening and returns the bound port. Idempotent while running; after the listener was
  /// lost (`.listenerLost`) it rebinds, preferring the previous port.
  @discardableResult
  public func start() async throws -> UInt16 {
    if let p = locked({ (listener?.isRunning ?? false) ? boundPort : nil }) { return p }
    let previousPort = locked { () -> UInt16? in
      let p = boundPort
      listener?.stop()
      listener = nil
      boundPort = nil
      return p
    }
    let cfg = configuration
    var candidates: [UInt16] = []
    if let prev = previousPort, prev != 0 { candidates.append(prev) }
    if cfg.port != 0 {
      for i in 0..<max(1, cfg.portFallbackAttempts) {
        let p = Int(cfg.port) + i
        if p <= Int(UInt16.max), !candidates.contains(UInt16(p)) { candidates.append(UInt16(p)) }
      }
    }
    candidates.append(0)
    var lastError: Error = NetError.connectFailed("no port available")
    for candidate in candidates {
      let l = TcpListener()
      do {
        let bound = try await l.start(
          port: candidate, bonjourName: cfg.advertiseBonjour ? cfg.serverName : nil,
          bonjourType: cfg.advertiseBonjour ? "_ftp._tcp" : nil,
          txtRecord: cfg.advertiseBonjour ? ["path": "/"] : [:],
          onStopped: { [weak self, weak l] _ in
            guard let self = self, let l = l else { return }
            self.handleListenerLost(l)
          }
        ) { [weak self] conn in
          guard let self = self else {
            conn.cancel()
            return
          }
          self.accept(conn)
        }
        locked {
          listener = l
          boundPort = bound
        }
        emit(.started(port: bound))
        return bound
      } catch {
        l.stop()
        lastError = error
      }
    }
    emit(.error("FTP server failed to start: \(lastError.localizedDescription)"))
    throw lastError
  }

  /// Stops listening and disconnects every client.
  public func stop() {
    let (l, all): (TcpListener?, [FtpSession]) = locked {
      let l = listener
      listener = nil
      boundPort = nil
      let all = Array(sessions.values)
      sessions.removeAll()
      return (l, all)
    }
    guard let listenerToStop = l else { return }
    listenerToStop.stop()
    all.forEach { $0.terminate() }
    emit(.stopped)
  }

  /// Drops every connected client but keeps listening.
  public func disconnectAllSessions() {
    let all = locked { Array(sessions.values) }
    all.forEach { $0.terminate() }
  }

  /// Unexpected post-ready listener termination: the server must report not-running (instead of
  /// advertising a dead `ftp://` URL) so the app can rebind. Live sessions keep their sockets.
  private func handleListenerLost(_ l: TcpListener) {
    let port: UInt16? = locked {
      guard listener === l else { return nil }
      return boundPort ?? 0
    }
    guard let p = port else { return }
    DiagnosticLog.shared.log("FTP", "FtpServer listener lost port=\(p)")
    emit(.listenerLost(port: p))
  }

  /// Test hook simulating a post-ready listener failure (e.g. iOS socket reclaim).
  public func simulateListenerLossForTesting() {
    let l = locked { listener }
    l?.simulatePostReadyStateForTesting(.failed(.posix(.ECONNABORTED)))
  }

  private func accept(_ conn: NWConnection) {
    var ip = "?"
    if case .hostPort(let host, _) = conn.endpoint { ip = host.plainString }
    let cfg = configuration
    if cfg.lanOnly && !FtpNet.isAllowedLanClient(ip) {
      conn.cancel()
      emit(.clientRejected(ip: ip, reason: "not a local network address"))
      return
    }
    let session = FtpSession(server: self, connection: conn, clientIP: ip, config: cfg)
    let accepted: Bool = locked {
      guard listener?.isRunning == true, sessions.count < cfg.maxSessions else { return false }
      sessions[session.id] = session
      return true
    }
    Task { [self] in
      if accepted {
        self.emit(.clientConnected(ip: ip))
        await session.run()
        self.removeSession(session.id)
        self.emit(.clientDisconnected(ip: ip))
      } else {
        self.emit(.clientRejected(ip: ip, reason: "too many sessions"))
        await session.rejectBusy()
      }
    }
  }

  private func removeSession(_ id: UUID) {
    lock.lock()
    sessions.removeValue(forKey: id)
    lock.unlock()
  }
}

// MARK: - Network helpers

/// Address helpers shared by the FTP server (LAN filter, PASV address, data-peer checks) and client
/// (PASV host rewrite). Pure functions take an explicit interface list for unit tests.
public enum FtpNet {
  /// One local interface address (`getifaddrs`), scope id stripped.
  public struct InterfaceAddress: Equatable, Sendable {
    public var name: String
    public var address: String
    public var netmask: String
    public var isIPv6: Bool

    public init(name: String, address: String, netmask: String, isIPv6: Bool) {
      self.name = name
      self.address = address
      self.netmask = netmask
      self.isIPv6 = isIPv6
    }
  }

  public static func ipv4Octets(_ s: String) -> [UInt8]? {
    let parts = s.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 4 else { return nil }
    var out: [UInt8] = []
    for p in parts {
      guard !p.isEmpty, p.count <= 3, p.allSatisfy({ $0.isASCII && $0.isNumber }),
        let v = UInt8(p)
      else { return nil }
      out.append(v)
    }
    return out
  }

  /// 16 network-order bytes of an IPv6 literal (scope id ignored), or nil.
  public static func ipv6Bytes(_ s: String) -> [UInt8]? {
    var str = s
    if let pct = str.firstIndex(of: "%") { str = String(str[..<pct]) }
    guard str.contains(":") else { return nil }
    var addr = in6_addr()
    guard inet_pton(AF_INET6, str, &addr) == 1 else { return nil }
    return withUnsafeBytes(of: &addr) { Array($0) }
  }

  /// Address with `%scope` and `::ffff:` IPv4-mapped prefix removed.
  public static func plainAddress(_ ip: String) -> String {
    var s = ip.trimmingCharacters(in: .whitespaces)
    if s.hasPrefix("["), s.hasSuffix("]") { s = String(s.dropFirst().dropLast()) }
    if let pct = s.firstIndex(of: "%") { s = String(s[..<pct]) }
    if s.lowercased().hasPrefix("::ffff:"), s.contains(".") { s = String(s.dropFirst(7)) }
    return s
  }

  public static func isLoopback(_ ip: String) -> Bool {
    let ip = plainAddress(ip)
    if let o = ipv4Octets(ip) { return o[0] == 127 }
    return ip == "::1" || ip.lowercased() == "localhost"
  }

  /// Private / loopback / link-local / CGNAT addresses (IPv4 and IPv6).
  public static func isLanAddress(_ ip: String) -> Bool {
    let ip = plainAddress(ip)
    if let o = ipv4Octets(ip) {
      switch (o[0], o[1]) {
      case (10, _), (127, _): return true
      case (172, 16...31): return true
      case (192, 168): return true
      case (169, 254): return true
      case (100, 64...127): return true
      default: return false
      }
    }
    let l = ip.lowercased()
    if l == "::1" { return true }
    if l.hasPrefix("fe8") || l.hasPrefix("fe9") || l.hasPrefix("fea") || l.hasPrefix("feb") {
      return true
    }
    if l.hasPrefix("fc") || l.hasPrefix("fd") { return true }
    return false
  }

  public static func isUnroutable(_ ip: String) -> Bool {
    if let o = ipv4Octets(plainAddress(ip)) { return o == [0, 0, 0, 0] || isLanAddress(ip) }
    return false
  }

  /// True when `ip` lies inside the subnet of one of `interfaces` (same IPv4 network / same IPv6
  /// on-link prefix), e.g. a LAN that uses public IPv4 ranges or global IPv6 (`2408:…` home
  /// broadband) addresses. Tunnel / cellular interfaces never count as local.
  public static func isOnLocalSubnet(_ ip: String, interfaces: [InterfaceAddress]) -> Bool {
    let ip = plainAddress(ip)
    let peer4 = ipv4Octets(ip)
    let peer6 = peer4 == nil ? ipv6Bytes(ip) : nil
    guard peer4 != nil || peer6 != nil else { return false }
    for iface in interfaces where isLanInterfaceName(iface.name) {
      if let p = peer4, !iface.isIPv6, let a = ipv4Octets(iface.address),
        let m = ipv4Octets(iface.netmask), m != [0, 0, 0, 0], m != [255, 255, 255, 255]
      {
        if (0..<4).allSatisfy({ p[$0] & m[$0] == a[$0] & m[$0] }) { return true }
      }
      if let p = peer6, iface.isIPv6, let a = ipv6Bytes(iface.address),
        let m = ipv6Bytes(iface.netmask), m.contains(where: { $0 != 0 }),
        !m.allSatisfy({ $0 == 0xFF })
      {
        if (0..<16).allSatisfy({ p[$0] & m[$0] == a[$0] & m[$0] }) { return true }
      }
    }
    return false
  }

  /// `lanOnly` client filter: private / link-local / loopback addresses, or any address on the
  /// subnet of a local Wi-Fi / Ethernet / hotspot interface.
  public static func isAllowedLanClient(_ ip: String, interfaces: [InterfaceAddress]? = nil)
    -> Bool
  {
    if isLanAddress(ip) { return true }
    return isOnLocalSubnet(ip, interfaces: interfaces ?? localInterfaces())
  }

  public static func sameHost(_ a: String, _ b: String) -> Bool {
    let pa = plainAddress(a).lowercased()
    let pb = plainAddress(b).lowercased()
    if pa == pb { return true }
    return isLoopback(pa) && isLoopback(pb)
  }

  /// Whether a data connection / active-mode target `peer` may serve the control client `controlIP`
  /// (anti FTP-bounce / data-port theft). Same host always; a different address family is accepted
  /// for LAN peers, because a dual-stack client whose control connection runs over IPv6 (e.g.
  /// `iPhone.local` → `fe80::…`) opens its PASV data connection over IPv4.
  public static func isDataPeerAllowed(
    peer: String, controlIP: String, interfaces: [InterfaceAddress]? = nil
  ) -> Bool {
    if sameHost(peer, controlIP) { return true }
    let p = plainAddress(peer)
    let c = plainAddress(controlIP)
    let peerIsV4 = ipv4Octets(p) != nil
    let controlIsV4 = ipv4Octets(c) != nil
    guard peerIsV4 != controlIsV4 else { return false }
    return isAllowedLanClient(p, interfaces: interfaces)
      && isAllowedLanClient(c, interfaces: interfaces)
  }

  /// Interfaces that can carry LAN FTP traffic (Wi-Fi / Ethernet / Personal Hotspot bridge), not
  /// VPN tunnels, IPsec, AWDL / LLW, cellular or loopback.
  public static func isLanInterfaceName(_ name: String) -> Bool {
    if name.isEmpty { return false }
    for p in ["utun", "ipsec", "awdl", "llw", "pdp_ip", "lo", "gif", "stf", "anpi"]
    where name.hasPrefix(p) {
      return false
    }
    return true
  }

  /// IPv4 address advertised in a `227` PASV reply: the control connection's local IPv4 when it has
  /// one; otherwise (IPv6 control connection) the IPv4 of the same interface, then `en0`,
  /// `bridge*`, other `en*`, then any LAN interface — never a VPN / cellular address.
  public static func passiveIPv4(controlLocalHost: String?, interfaces: [InterfaceAddress])
    -> String?
  {
    let local = controlLocalHost.map(plainAddress) ?? ""
    if ipv4Octets(local) != nil, local != "0.0.0.0" { return local }
    let v4 = interfaces.filter {
      !$0.isIPv6 && isLanInterfaceName($0.name) && ipv4Octets($0.address) != nil
        && !isLoopback($0.address)
    }
    if !local.isEmpty,
      let iface = interfaces.first(where: { $0.isIPv6 && sameHost($0.address, local) }),
      let match = v4.first(where: { $0.name == iface.name })
    {
      return match.address
    }
    func rank(_ name: String) -> Int {
      if name == "en0" { return 0 }
      if name.hasPrefix("bridge") { return 1 }
      if name.hasPrefix("en") { return 2 }
      return 3
    }
    return v4.min { a, b in
      rank(a.name) != rank(b.name) ? rank(a.name) < rank(b.name) : a.name < b.name
    }?.address
  }

  /// Up, non-loopback IPv4 / IPv6 interface addresses.
  public static func localInterfaces() -> [InterfaceAddress] {
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
    defer { freeifaddrs(ifaddr) }
    var out: [InterfaceAddress] = []
    var ptr: UnsafeMutablePointer<ifaddrs>? = first
    while let cur = ptr {
      defer { ptr = cur.pointee.ifa_next }
      let flags = Int32(truncatingIfNeeded: cur.pointee.ifa_flags)
      guard let sa = cur.pointee.ifa_addr, (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0
      else { continue }
      let family = Int32(sa.pointee.sa_family)
      guard family == AF_INET || family == AF_INET6 else { continue }
      let isV6 = family == AF_INET6
      // Read `sin_addr` / `sin6_addr` bytes directly: netmask sockaddrs may carry a short
      // `sa_len` (trailing zero bytes omitted), which `getnameinfo` rejects.
      func numeric(_ addr: UnsafeMutablePointer<sockaddr>?) -> String {
        guard let addr = addr else { return "" }
        let offset = isV6 ? 8 : 4
        let count = isV6 ? 16 : 4
        let avail = max(0, min(count, Int(addr.pointee.sa_len) - offset))
        var bytes = [UInt8](repeating: 0, count: count)
        let raw = UnsafeRawPointer(addr)
        for i in 0..<avail { bytes[i] = raw.load(fromByteOffset: offset + i, as: UInt8.self) }
        if isV6, bytes[0] == 0xFE, bytes[1] & 0xC0 == 0x80 {
          // KAME: link-local addresses embed the scope id in bytes 2-3.
          bytes[2] = 0
          bytes[3] = 0
        }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let ok = bytes.withUnsafeBytes { src in
          inet_ntop(family, src.baseAddress, &buf, socklen_t(buf.count)) != nil
        }
        return ok ? String(cString: buf) : ""
      }
      let address = numeric(sa)
      guard !address.isEmpty else { continue }
      out.append(
        InterfaceAddress(
          name: String(cString: cur.pointee.ifa_name), address: address,
          netmask: numeric(cur.pointee.ifa_netmask), isIPv6: isV6))
    }
    return out
  }

  /// IPv4 to advertise for PASV when the control connection runs over IPv6.
  static func primaryIPv4(controlLocalHost: String? = nil) -> String? {
    passiveIPv4(controlLocalHost: controlLocalHost, interfaces: localInterfaces())
  }
}

// MARK: - Stream adapters

/// Exposes an FTP data connection as a `VfsReadStream` (server STOR / APPE).
final class ByteStreamReadStream: VfsReadStream, @unchecked Sendable {
  private let stream: ByteStream
  private let lock = NSLock()
  private var count: Int64 = 0

  init(_ stream: ByteStream) { self.stream = stream }

  var bytesRead: Int64 {
    lock.lock()
    defer { lock.unlock() }
    return count
  }

  private func add(_ n: Int) {
    lock.lock()
    count += Int64(n)
    lock.unlock()
  }

  func read(maxLength: Int) async throws -> Data {
    let chunk = try await stream.read(max: maxLength)
    add(chunk.count)
    return chunk
  }

  func close() async {}
}

/// Reads at most `limit` bytes from an underlying stream.
private final class FtpLimitedReadStream: VfsReadStream, @unchecked Sendable {
  private let base: VfsReadStream
  private let lock = NSLock()
  private var remaining: Int64

  init(_ base: VfsReadStream, limit: Int64) {
    self.base = base
    self.remaining = limit
  }

  private func take() -> Int64 {
    lock.lock()
    defer { lock.unlock() }
    return remaining
  }

  private func consume(_ n: Int) {
    lock.lock()
    remaining -= Int64(n)
    lock.unlock()
  }

  func read(maxLength: Int) async throws -> Data {
    let left = take()
    if left <= 0 { return Data() }
    let chunk = try await base.read(maxLength: Int(min(Int64(maxLength), left)))
    consume(chunk.count)
    return chunk
  }

  func close() async { await base.close() }
}

/// Concatenation of several streams (used for REST+STOR / APPE on non-local backends).
final class ConcatReadStream: VfsReadStream, @unchecked Sendable {
  private let parts: [VfsReadStream]
  private let lock = NSLock()
  private var index = 0

  init(_ parts: [VfsReadStream]) { self.parts = parts }

  private func current() -> VfsReadStream? {
    lock.lock()
    defer { lock.unlock() }
    return index < parts.count ? parts[index] : nil
  }

  private func advance() {
    lock.lock()
    index += 1
    lock.unlock()
  }

  func read(maxLength: Int) async throws -> Data {
    while let s = current() {
      let chunk = try await s.read(maxLength: maxLength)
      if !chunk.isEmpty { return chunk }
      advance()
    }
    return Data()
  }

  func close() async {
    for p in parts { await p.close() }
  }
}

// MARK: - Session

/// One control connection. All mutable state is owned by the single task running `run()`;
/// only `terminate()` is called from other threads (it just cancels the connections).
final class FtpSession: @unchecked Sendable {
  enum DataMode {
    case none
    case passive(TcpListener, ReadyStreamInbox)
    case active(host: String, port: UInt16)
  }

  /// How long a transfer command waits for the client's passive data connection.
  static let passiveAcceptTimeout: TimeInterval = 30

  struct ReplyError: Error {
    let code: Int
    let text: String
  }

  let id = UUID()
  let clientIP: String
  private weak var server: FtpServer?
  private let control: ByteStream
  private let config: Configuration
  private let root: VirtualFileSystem
  typealias Configuration = FtpServer.Configuration

  private var cwd = "/"
  private var pendingUser: String?
  private var user: String?
  private var restOffset: Int64 = 0
  private var renameFrom: String?
  private var dataMode: DataMode = .none
  private var failedLogins = 0
  private var epsvAll = false
  private let terminateLock = NSLock()
  private var activeData: ByteStream?

  init(server: FtpServer, connection: NWConnection, clientIP: String, config: Configuration) {
    self.server = server
    self.root = server.root
    self.clientIP = clientIP
    self.config = config
    self.control = ByteStream(connection: connection, readTimeout: config.idleTimeout)
  }

  private var readOnly: Bool { config.readOnly || root.isReadOnly }
  private var loggedIn: Bool { user != nil }

  private func emit(_ e: FtpServerEvent) { server?.emit(e) }

  func terminate() {
    terminateLock.lock()
    let d = activeData
    terminateLock.unlock()
    d?.close()
    control.close()
  }

  private func setActiveData(_ d: ByteStream?) {
    terminateLock.lock()
    activeData = d
    terminateLock.unlock()
  }

  func rejectBusy() async {
    do {
      try await control.start(timeout: 10)
      try await control.write("421 Too many connections, try again later\r\n")
    } catch {}
    control.close()
  }

  func run() async {
    do {
      try await control.start(timeout: 15)
    } catch {
      control.close()
      return
    }
    var endReason = "client closed connection"
    var lastVerb = "-"
    do {
      try await reply(220, "\(config.serverName) Server ready")
      while true {
        guard let rawLine = try await control.readLine() else { break }
        let (verb, arg) = FtpSession.parseCommand(rawLine)
        if verb.isEmpty { continue }
        lastVerb = verb
        log("> \(FtpServer.diagnosticCommand(verb: verb, arg: arg))")
        if verb == "QUIT" {
          endReason = "QUIT"
          try await reply(221, "Goodbye")
          break
        }
        let keepGoing = try await handle(verb: verb, arg: arg)
        if !keepGoing {
          endReason = "closed by server"
          break
        }
      }
    } catch {
      // Timeout / connection reset: just drop the session.
      endReason = "\(error)"
    }
    log("session end reason=\(endReason) lastCmd=\(lastVerb)")
    closeData()
    control.close()
  }

  /// Diagnostic-log line for this control connection (never contains passwords or file data).
  private func log(_ message: @autoclosure () -> String) {
    DiagnosticLog.shared.log("FTP", "\(clientIP) \(message())")
  }

  static func parseCommand(_ raw: String) -> (String, String) {
    // Strip Telnet IAC sequences (sent before ABOR) and stray control characters.
    var line = Substring(raw)
    while let f = line.first, f == "\u{FFFD}" || (f.asciiValue ?? 0x20) < 0x20 {
      line = line.dropFirst()
    }
    guard let sp = line.firstIndex(of: " ") else {
      return (line.uppercased(), "")
    }
    let verb = line[..<sp].uppercased()
    let arg = String(line[line.index(after: sp)...])
    return (verb, arg)
  }

  // MARK: Replies

  private func reply(_ code: Int, _ text: String) async throws {
    try await control.write("\(code) \(FtpListFormatter.sanitize(text))\r\n")
  }

  private func replyMulti(_ code: Int, _ first: String, _ body: [String], _ last: String)
    async throws
  {
    var s = "\(code)-\(FtpListFormatter.sanitize(first))\r\n"
    for line in body { s += " \(FtpListFormatter.sanitize(line))\r\n" }
    s += "\(code) \(FtpListFormatter.sanitize(last))\r\n"
    try await control.write(s)
  }

  private func replyError(_ error: Error) async throws {
    let (code, text) = FtpSession.map(error)
    try await reply(code, text)
  }

  static func map(_ error: Error) -> (Int, String) {
    if let r = error as? ReplyError { return (r.code, r.text) }
    if let v = error as? VfsError {
      switch v {
      case .notFound: return (550, "No such file or directory")
      case .alreadyExists: return (550, "File exists")
      case .notADirectory: return (550, "Not a directory")
      case .isADirectory: return (550, "Is a directory")
      case .notEmpty: return (550, "Directory not empty")
      case .invalidName: return (553, "File name not allowed")
      case .accessDenied, .pathTraversal: return (550, "Permission denied")
      case .readOnly: return (550, "Read-only server")
      case .unsupported(let m): return (502, "Not supported: \(m)")
      case .cancelled: return (426, "Transfer aborted")
      case .io(let m), .remote(let m): return (451, "Local error: \(m)")
      }
    }
    return (451, "Local error: \(error.localizedDescription)")
  }

  // MARK: Dispatch

  private static let preLoginCommands: Set<String> = [
    "USER", "PASS", "SYST", "FEAT", "OPTS", "NOOP", "HELP", "AUTH", "PBSZ", "PROT", "CLNT",
  ]

  /// Returns false when the session must close.
  private func handle(verb: String, arg: String) async throws -> Bool {
    let trimmed = arg.trimmingCharacters(in: .whitespaces)
    if !loggedIn && !FtpSession.preLoginCommands.contains(verb) {
      try await reply(530, "Please login with USER and PASS")
      return true
    }
    if verb != "RNTO" && verb != "RNFR" { renameFrom = nil }
    if verb != "REST" && !FtpSession.transferVerbs.contains(verb) { restOffset = 0 }

    do {
      switch verb {
      case "USER": try await cmdUser(trimmed)
      case "PASS": return try await cmdPass(arg)
      case "AUTH": try await reply(502, "TLS not supported, use plain FTP")
      case "PBSZ", "PROT": try await reply(503, "TLS not active")
      case "CLNT": try await reply(200, "Noted")
      case "SYST": try await reply(215, "UNIX Type: L8")
      case "FEAT":
        try await replyMulti(
          211, "Features:",
          [
            "UTF8", "MLST type*;size*;modify*;perm*;", "MLSD", "SIZE", "MDTM", "MFMT",
            "REST STREAM", "EPSV", "PASV", "TVFS",
          ], "End")
      case "OPTS": try await cmdOpts(trimmed)
      case "NOOP": try await reply(200, "NOOP ok")
      case "HELP":
        try await replyMulti(
          214, "The following commands are recognized:",
          [
            "USER PASS SYST FEAT OPTS PWD XPWD CWD XCWD CDUP XCUP TYPE MODE STRU",
            "PASV EPSV PORT EPRT LIST NLST MLSD MLST RETR STOR APPE REST SIZE",
            "MDTM MFMT MKD XMKD RMD XRMD DELE RNFR RNTO NOOP STAT HELP ABOR QUIT",
          ], "\(config.serverName) help OK")
      case "PWD", "XPWD":
        try await reply(257, "\(FtpListFormatter.quotePath(cwd)) is current directory")
      case "CWD", "XCWD": try await cmdCwd(arg)
      case "CDUP", "XCUP": try await cmdCwd("..")
      case "TYPE":
        let t = trimmed.uppercased()
        if t.hasPrefix("A") || t.hasPrefix("I") || t.hasPrefix("L") {
          try await reply(200, "Type set to \(t.prefix(1))")
        } else {
          try await reply(504, "Unsupported TYPE")
        }
      case "MODE":
        if trimmed.uppercased() == "S" {
          try await reply(200, "Mode S ok")
        } else {
          try await reply(504, "Unsupported MODE")
        }
      case "STRU":
        if trimmed.uppercased() == "F" {
          try await reply(200, "Structure F ok")
        } else {
          try await reply(504, "Unsupported STRU")
        }
      case "PASV": try await cmdPasv(extended: false, arg: trimmed)
      case "EPSV": try await cmdPasv(extended: true, arg: trimmed)
      case "PORT": try await cmdPort(trimmed)
      case "EPRT": try await cmdEprt(trimmed)
      case "LIST", "NLST", "MLSD": try await cmdList(verb, arg)
      case "MLST": try await cmdMlst(arg)
      case "STAT": try await cmdStat(arg)
      case "RETR": try await cmdRetr(arg)
      case "STOR": try await cmdStore(arg, append: false)
      case "APPE": try await cmdStore(arg, append: true)
      case "REST":
        guard let v = Int64(trimmed), v >= 0 else {
          try await reply(501, "Invalid REST offset")
          return true
        }
        restOffset = v
        try await reply(350, "Restarting at \(v). Send STORE or RETRIEVE to initiate transfer")
      case "SIZE":
        let node = try await root.stat(resolve(arg))
        if node.isDirectory {
          try await reply(550, "Not a plain file")
        } else {
          try await reply(213, "\(node.size)")
        }
      case "MDTM": try await cmdMdtm(arg)
      case "MFMT": try await cmdMfmt(arg)
      case "MKD", "XMKD":
        try requireWritable()
        let p = try resolve(arg)
        try await root.createDirectory(p)
        emit(.fileOperation(ip: clientIP, command: "MKD", path: p))
        try await reply(257, "\(FtpListFormatter.quotePath(p)) directory created")
      case "RMD", "XRMD":
        try requireWritable()
        let p = try resolve(arg)
        if VfsPath.isRoot(p) { throw ReplyError(code: 550, text: "Cannot remove root directory") }
        let node = try await root.stat(p)
        guard node.isDirectory else { throw ReplyError(code: 550, text: "Not a directory") }
        let children = try await root.list(p)
        if !children.isEmpty { throw VfsError.notEmpty(p) }
        try await root.delete(p)
        emit(.fileOperation(ip: clientIP, command: "RMD", path: p))
        try await reply(250, "Directory removed")
      case "DELE":
        try requireWritable()
        let p = try resolve(arg)
        let node = try await root.stat(p)
        if node.isDirectory { throw ReplyError(code: 550, text: "Is a directory, use RMD") }
        try await root.delete(p)
        emit(.fileOperation(ip: clientIP, command: "DELE", path: p))
        try await reply(250, "File deleted")
      case "RNFR":
        try requireWritable()
        let p = try resolve(arg)
        if VfsPath.isRoot(p) { throw ReplyError(code: 550, text: "Cannot rename root") }
        _ = try await root.stat(p)
        renameFrom = p
        try await reply(350, "File or directory exists, ready for destination name")
      case "RNTO":
        try requireWritable()
        guard let from = renameFrom else {
          try await reply(503, "Bad sequence of commands: RNFR required before RNTO")
          return true
        }
        renameFrom = nil
        let to = try resolve(arg)
        try await root.move(from, to: to)
        emit(.fileOperation(ip: clientIP, command: "RENAME", path: "\(from) -> \(to)"))
        try await reply(250, "Rename successful")
      case "ABOR":
        closeData()
        try await reply(226, "ABOR command successful")
      case "ALLO": try await reply(202, "ALLO not needed")
      case "ACCT": try await reply(202, "ACCT not needed")
      case "SITE": try await reply(502, "SITE commands not implemented")
      case "REIN":
        user = nil
        pendingUser = nil
        cwd = "/"
        closeData()
        try await reply(220, "\(config.serverName) Server ready")
      default:
        try await reply(502, "Command '\(verb)' not implemented")
      }
    } catch let e as NetError {
      throw e
    } catch {
      try await replyError(error)
    }
    return true
  }

  private static let transferVerbs: Set<String> = [
    "RETR", "STOR", "APPE", "PASV", "EPSV", "PORT", "EPRT",
  ]

  private func requireWritable() throws {
    if readOnly { throw VfsError.readOnly }
  }

  /// Resolves a client path inside the VFS root. `VfsPath.resolve` clamps `..` at `/`.
  private func resolve(_ raw: String) throws -> String {
    if raw.isEmpty { throw ReplyError(code: 501, text: "Missing path argument") }
    if raw.contains("\0") { throw ReplyError(code: 501, text: "Invalid path") }
    return VfsPath.resolve(raw, cwd: cwd)
  }

  // MARK: Auth

  private func cmdUser(_ name: String) async throws {
    guard !name.isEmpty else {
      try await reply(501, "Syntax error: username required")
      return
    }
    user = nil
    pendingUser = name
    if config.allowAnonymous {
      try await reply(331, "Anonymous login ok, send any password")
    } else {
      try await reply(331, "Password required for \(name)")
    }
  }

  private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8)
    let y = Array(b.utf8)
    var diff = UInt8(x.count == y.count ? 0 : 1)
    for i in 0..<max(x.count, y.count) {
      let cx = i < x.count ? x[i] : 0
      let cy = i < y.count ? y[i] : 0
      diff |= cx ^ cy
    }
    return diff == 0
  }

  private func cmdPass(_ password: String) async throws -> Bool {
    guard let name = pendingUser else {
      try await reply(503, "Login with USER first")
      return true
    }
    pendingUser = nil
    let ok =
      config.allowAnonymous
      || (FtpSession.constantTimeEquals(name, config.username)
        && FtpSession.constantTimeEquals(password, config.password))
    if ok {
      user = name
      cwd = "/"
      failedLogins = 0
      emit(.loginSucceeded(ip: clientIP, user: name))
      try await reply(
        230, config.allowAnonymous ? "Anonymous user logged in" : "User logged in, proceed")
      return true
    }
    failedLogins += 1
    emit(.loginFailed(ip: clientIP, user: name))
    // Slow down brute force attempts.
    try? await Task.sleep(nanoseconds: UInt64(min(failedLogins, 5)) * 300_000_000)
    if failedLogins >= 5 {
      try await reply(421, "Too many failed login attempts")
      return false
    }
    try await reply(530, "Login incorrect")
    return true
  }

  private func cmdOpts(_ arg: String) async throws {
    let upper = arg.uppercased()
    if upper.hasPrefix("UTF8") || upper.hasPrefix("UTF-8") {
      if upper.hasSuffix("OFF") {
        try await reply(200, "UTF8 is always on")
      } else {
        try await reply(200, "UTF8 mode enabled")
      }
    } else if upper.hasPrefix("MLST") {
      try await reply(200, "MLST OPTS type;size;modify;perm;")
    } else {
      try await reply(501, "Unsupported option")
    }
  }

  // MARK: Navigation

  private func cmdCwd(_ arg: String) async throws {
    let p = try resolve(arg.isEmpty ? "/" : arg)
    let node: VfsNode
    if VfsPath.isRoot(p) {
      cwd = "/"
      try await reply(250, "Directory changed to /")
      return
    }
    do {
      node = try await root.stat(p)
    } catch {
      try await reply(550, "Directory not found")
      return
    }
    guard node.isDirectory else {
      try await reply(550, "Not a directory")
      return
    }
    cwd = p
    try await reply(250, "Directory changed to \(p)")
  }

  // MARK: Data channel

  private func closeData() {
    if case .passive(let listener, let inbox) = dataMode {
      listener.stop()
      inbox.close()
    }
    dataMode = .none
  }

  private func bindPassiveListener(inbox: ReadyStreamInbox) async throws -> (TcpListener, UInt16) {
    var ports: [UInt16] = [0]
    if let range = config.passivePortRange {
      let all = Array(range)
      let start = Int.random(in: 0..<all.count)
      ports = Array(all[start...] + all[..<start]).prefix(64).map { $0 }
    }
    let controlIP = clientIP
    let server = self.server
    for p in ports {
      let l = TcpListener()
      do {
        let bound = try await l.start(port: p) { [weak server] conn in
          FtpSession.acceptPassiveData(conn, controlIP: controlIP, server: server, into: inbox)
        }
        return (l, bound)
      } catch {
        l.stop()
      }
    }
    throw ReplyError(code: 425, text: "Cannot open passive connection")
  }

  /// Handles a connection to a passive data port: rejects foreign peers, then starts the connection
  /// right away and queues it once `.ready`.
  ///
  /// The connection must be started here, not when `LIST` / `RETR` / `STOR` arrives: an
  /// `NWListener` connection does not finish its TCP handshake until `start(queue:)` is called,
  /// while Finder, Windows Explorer, curl, FileZilla, Android and MiniFile's own client wait for
  /// the data connection to be established before sending the transfer command. Starting lazily
  /// deadlocked every listing until the client's connect timeout (v1.2.2 "ftp连上以后文件是空的").
  static func acceptPassiveData(
    _ conn: NWConnection, controlIP: String, server: FtpServer?, into inbox: ReadyStreamInbox
  ) {
    var peerHost = ""
    var peer = "?"
    if case .hostPort(let host, let port) = conn.endpoint {
      peerHost = host.plainString
      peer = "\(peerHost) port=\(port)"
    }
    guard FtpNet.isDataPeerAllowed(peer: peerHost, controlIP: controlIP) else {
      conn.cancel()
      DiagnosticLog.shared.log("FTP", "\(controlIP) data connection rejected peer=\(peer)")
      server?.emit(.clientRejected(ip: peerHost, reason: "data connection peer mismatch"))
      return
    }
    let stream = ByteStream(connection: conn, readTimeout: 120)
    Task {
      do {
        try await stream.start(timeout: 15)
        DiagnosticLog.shared.log("FTP", "\(controlIP) data connection ready peer=\(peer)")
        server?.noteDataConnectionReady()
        inbox.push(stream)
      } catch {
        DiagnosticLog.shared.log(
          "FTP", "\(controlIP) data connection failed peer=\(peer) err=\(error)")
        stream.close()
      }
    }
  }

  private func cmdPasv(extended: Bool, arg: String) async throws {
    if extended {
      let a = arg.uppercased()
      if a == "ALL" {
        epsvAll = true
        try await reply(200, "EPSV ALL ok")
        return
      }
      if !a.isEmpty && a != "1" && a != "2" {
        try await reply(522, "Network protocol not supported, use (1,2)")
        return
      }
    }
    closeData()
    var hostOctets: [UInt8]? = nil
    if !extended {
      // Advertise the IPv4 the client reached us on; for an IPv6 control connection pick the IPv4
      // of the same / primary Wi-Fi interface (never a VPN / cellular address).
      hostOctets = FtpNet.primaryIPv4(controlLocalHost: control.localHost).flatMap(
        FtpNet.ipv4Octets)
      if hostOctets == nil {
        try await reply(522, "Network protocol not supported, use EPSV")
        return
      }
    }
    let inbox = ReadyStreamInbox()
    let (listener, port) = try await bindPassiveListener(inbox: inbox)
    dataMode = .passive(listener, inbox)
    if extended {
      log("EPSV advertised port=\(port) controlLocal=\(control.localHost ?? "?")")
      try await reply(229, "Entering Extended Passive Mode (|||\(port)|)")
    } else if let o = hostOctets {
      log(
        "PASV advertised=\(o.map(String.init).joined(separator: ".")):\(port) "
          + "controlLocal=\(control.localHost ?? "?")")
      try await reply(
        227, "Entering Passive Mode (\(o[0]),\(o[1]),\(o[2]),\(o[3]),\(port >> 8),\(port & 0xFF))")
    }
  }

  private func cmdPort(_ arg: String) async throws {
    guard config.allowActiveMode, !epsvAll else {
      try await reply(502, "Active mode disabled, use PASV or EPSV")
      return
    }
    let nums = arg.split(separator: ",").map { Int($0.trimmingCharacters(in: .whitespaces)) }
    guard nums.count == 6, nums.allSatisfy({ ($0 ?? -1) >= 0 && ($0 ?? 256) <= 255 }) else {
      try await reply(501, "Invalid PORT syntax")
      return
    }
    let n = nums.map { $0! }
    let host = "\(n[0]).\(n[1]).\(n[2]).\(n[3])"
    let port = n[4] * 256 + n[5]
    try await setActive(host: host, port: port)
  }

  private func cmdEprt(_ arg: String) async throws {
    guard config.allowActiveMode, !epsvAll else {
      try await reply(502, "Active mode disabled, use PASV or EPSV")
      return
    }
    guard let delim = arg.first else {
      try await reply(501, "Invalid EPRT syntax")
      return
    }
    let parts = arg.split(separator: delim, omittingEmptySubsequences: false)
    guard parts.count >= 4, let port = Int(parts[3]) else {
      try await reply(501, "Invalid EPRT syntax")
      return
    }
    guard parts[1] == "1" || parts[1] == "2" else {
      try await reply(522, "Network protocol not supported, use (1,2)")
      return
    }
    try await setActive(host: String(parts[2]), port: port)
  }

  private func setActive(host: String, port: Int) async throws {
    guard (1...65535).contains(port) else {
      try await reply(501, "Invalid port")
      return
    }
    // Anti FTP-bounce: the data target must be the control client itself (either address family).
    guard FtpNet.isDataPeerAllowed(peer: host, controlIP: clientIP) else {
      try await reply(504, "Foreign data address rejected")
      return
    }
    closeData()
    dataMode = .active(host: host, port: UInt16(port))
    try await reply(200, "PORT command successful")
  }

  private var hasDataMode: Bool {
    if case .none = dataMode { return false }
    return true
  }

  /// Accepts (passive) or opens (active) the data connection for one transfer.
  private func openData() async -> ByteStream? {
    switch dataMode {
    case .none:
      return nil
    case .passive(_, let inbox):
      // Peer check and handshake already happened in `acceptPassiveData`.
      return await inbox.next(timeout: FtpSession.passiveAcceptTimeout)
    case .active(let host, let port):
      do {
        return try await ByteStream.connect(
          host: host, port: port, timeout: 15, readTimeout: 120)
      } catch {
        log("active data connect to \(host):\(port) failed err=\(error)")
        return nil
      }
    }
  }

  /// 150 → transfer → 226 sequencing. `body` returns the number of bytes moved.
  private func transfer(
    command: String, path: String, opening: String,
    _ body: (ByteStream) async throws -> Int64
  ) async throws {
    guard hasDataMode else {
      try await reply(425, "Use PASV or EPSV first")
      return
    }
    try await reply(150, opening)
    guard let data = await openData() else {
      log("\(command) no data connection (425)")
      closeData()
      try await reply(425, "Can't open data connection")
      return
    }
    setActiveData(data)
    defer { setActiveData(nil) }
    do {
      let bytes = try await body(data)
      data.close()
      closeData()
      try await reply(226, "Transfer complete")
      log("\(command) complete bytes=\(bytes)")
      emit(.transferCompleted(ip: clientIP, command: command, path: path, bytes: bytes))
    } catch {
      log("\(command) failed err=\(error)")
      data.close()
      closeData()
      let reason: String
      if error is NetError {
        reason = error.localizedDescription
        try await reply(426, "Connection closed; transfer aborted")
      } else {
        let (code, text) = FtpSession.map(error)
        reason = text
        try await reply(code == 550 ? 451 : code, text)
      }
      emit(.transferFailed(ip: clientIP, command: command, path: path, reason: reason))
    }
  }

  private func sendLines(_ lines: [String], to data: ByteStream) async throws -> Int64 {
    var total: Int64 = 0
    var buf = ""
    for line in lines {
      buf += line + "\r\n"
      if buf.utf8.count >= 64 * 1024 {
        let d = Data(buf.utf8)
        try await data.write(d)
        total += Int64(d.count)
        buf = ""
      }
    }
    if !buf.isEmpty {
      let d = Data(buf.utf8)
      try await data.write(d)
      total += Int64(d.count)
    }
    await data.finishWriting()
    return total
  }

  /// Strips `ls`-style flags (`-la`) unless a file literally named so exists.
  private func stripListFlags(_ raw: String) async -> String {
    var arg = raw.trimmingCharacters(in: .whitespaces)
    while arg.hasPrefix("-") {
      if await root.exists(VfsPath.resolve(arg, cwd: cwd)) { break }
      if let sp = arg.firstIndex(of: " ") {
        arg = arg[arg.index(after: sp)...].trimmingCharacters(in: .whitespaces)
      } else {
        arg = ""
      }
    }
    return arg
  }

  // MARK: Listing

  private func cmdList(_ verb: String, _ rawArg: String) async throws {
    var arg = rawArg
    if verb != "MLSD" { arg = await stripListFlags(rawArg) }
    let path = arg.isEmpty ? cwd : VfsPath.resolve(arg, cwd: cwd)
    let lines: [String]
    do {
      let node = try await statOrRoot(path)
      let now = Date()
      if node.isDirectory {
        let children = try await root.list(path).sorted(by: .name, ascending: true)
        switch verb {
        case "LIST":
          lines = children.map { FtpListFormatter.unixLine($0, now: now, readOnly: readOnly) }
        case "NLST": lines = children.map { $0.name }
        default: lines = children.map { FtpListFormatter.mlsdLine($0, readOnly: readOnly) }
        }
      } else {
        switch verb {
        case "LIST": lines = [FtpListFormatter.unixLine(node, now: now, readOnly: readOnly)]
        case "NLST": lines = [node.name]
        default:
          closeData()
          try await reply(501, "Not a directory")
          return
        }
      }
    } catch {
      log("\(verb) \(path) failed err=\(error)")
      closeData()
      try await reply(550, "No such file or directory")
      return
    }
    log("\(verb) \(path) entries=\(lines.count)")
    try await transfer(
      command: verb, path: path, opening: "Opening ASCII mode data connection for file list"
    ) { data in
      try await sendLines(lines, to: data)
    }
  }

  private func cmdMlst(_ arg: String) async throws {
    var path = cwd
    if !arg.isEmpty { path = try resolve(arg) }
    let node = try await statOrRoot(path)
    let facts = FtpListFormatter.facts(node, readOnly: readOnly)
    try await replyMulti(250, "Listing \(path)", ["\(facts) \(path)"], "End")
  }

  private func cmdStat(_ arg: String) async throws {
    if arg.trimmingCharacters(in: .whitespaces).isEmpty {
      try await replyMulti(
        211, "\(config.serverName) status",
        [
          "Connected from \(clientIP)", "Logged in as \(user ?? "-")", "TYPE: BINARY",
          "Current directory: \(cwd)",
        ], "End of status")
      return
    }
    let stripped = await stripListFlags(arg)
    let path = VfsPath.resolve(stripped, cwd: cwd)
    let node = try await statOrRoot(path)
    var nodes = [node]
    if node.isDirectory {
      nodes = try await root.list(path).sorted(by: .name, ascending: true)
    }
    let now = Date()
    try await replyMulti(
      213, "Status of \(path):",
      nodes.map { FtpListFormatter.unixLine($0, now: now, readOnly: readOnly) },
      "End of status")
  }

  private func statOrRoot(_ path: String) async throws -> VfsNode {
    if VfsPath.isRoot(path) { return VfsNode(path: "/", name: "/", isDirectory: true) }
    return try await root.stat(path)
  }

  private func cmdMdtm(_ arg: String) async throws {
    // Some clients set the time with `MDTM YYYYMMDDHHMMSS path`.
    let parts = arg.split(separator: " ", maxSplits: 1).map(String.init)
    var literalExists = true
    if parts.count == 2 { literalExists = await root.exists(VfsPath.resolve(arg, cwd: cwd)) }
    if parts.count == 2, let date = FtpTime.parseTimestamp(parts[0]), !literalExists {
      try requireWritable()
      let p = try resolve(parts[1])
      _ = try await root.stat(p)
      await root.setModified(p, date: date)
      try await reply(213, "Modify=\(FtpTime.timestamp(date)); \(p)")
      return
    }
    let node = try await root.stat(resolve(arg))
    guard let m = node.modified else {
      try await reply(550, "Could not get modification time")
      return
    }
    try await reply(213, FtpListFormatter.mdtm(m))
  }

  private func cmdMfmt(_ arg: String) async throws {
    try requireWritable()
    let parts = arg.split(separator: " ", maxSplits: 1).map(String.init)
    guard parts.count == 2, let date = FtpTime.parseTimestamp(parts[0]) else {
      try await reply(501, "Syntax: MFMT YYYYMMDDHHMMSS path")
      return
    }
    let p = try resolve(parts[1])
    _ = try await root.stat(p)
    await root.setModified(p, date: date)
    try await reply(213, "Modify=\(FtpTime.timestamp(date)); \(p)")
  }

  // MARK: Transfers

  private func cmdRetr(_ arg: String) async throws {
    let offset = restOffset
    restOffset = 0
    let p: String
    let node: VfsNode
    let source: VfsReadStream
    do {
      p = try resolve(arg)
      node = try await root.stat(p)
      if node.isDirectory { throw ReplyError(code: 550, text: "Is a directory") }
      source = try await root.openRead(p, offset: offset)
    } catch {
      closeData()
      throw error
    }
    let remaining = max(0, node.size - offset)
    do {
      try await transfer(
        command: "RETR", path: p,
        opening: "Opening BINARY mode data connection for \(node.name) (\(remaining) bytes)"
      ) { data in
        var total: Int64 = 0
        do {
          while true {
            try Task.checkCancellation()
            let chunk = try await source.read(maxLength: 256 * 1024)
            if chunk.isEmpty { break }
            try await data.write(chunk)
            total += Int64(chunk.count)
          }
        } catch {
          await source.close()
          throw error
        }
        await source.close()
        await data.finishWriting()
        return total
      }
      await source.close()
    } catch {
      await source.close()
      throw error
    }
  }

  private func cmdStore(_ arg: String, append: Bool) async throws {
    let offset = restOffset
    restOffset = 0
    let p: String
    var existing: VfsNode? = nil
    do {
      try requireWritable()
      p = try resolve(arg)
      if VfsPath.isRoot(p) { throw ReplyError(code: 553, text: "File name not allowed") }
      guard VfsPath.isValidName(VfsPath.name(p)) else {
        throw VfsError.invalidName(VfsPath.name(p))
      }
      let parent = VfsPath.parent(p)
      if !VfsPath.isRoot(parent) {
        let pn = try await root.stat(parent)
        if !pn.isDirectory { throw VfsError.notADirectory(parent) }
      }
      existing = try? await root.stat(p)
      if existing?.isDirectory == true {
        throw ReplyError(code: 550, text: "Cannot overwrite a directory")
      }
      if offset > 0, (existing?.size ?? 0) < offset {
        throw ReplyError(code: 554, text: "REST offset beyond end of file")
      }
    } catch {
      closeData()
      throw error
    }
    let keepBytes: Int64 = append ? (existing?.size ?? 0) : offset
    let command = append ? "APPE" : "STOR"
    try await transfer(
      command: command, path: p,
      opening: "Opening BINARY mode data connection for \(VfsPath.name(p))"
    ) { data in
      let incoming = ByteStreamReadStream(data)
      if keepBytes > 0, existing != nil {
        if let url = root.localURL(for: p) {
          try await appendLocal(url: url, offset: keepBytes, from: incoming)
        } else {
          let existingStream = try await root.openRead(p, offset: 0)
          let head = FtpLimitedReadStream(existingStream, limit: keepBytes)
          try await root.writeFile(
            p, from: ConcatReadStream([head, incoming]), expectedSize: nil, progress: nil)
        }
      } else {
        try await root.writeFile(p, from: incoming, expectedSize: nil, progress: nil)
      }
      return incoming.bytesRead
    }
  }

  /// In-place resume / append for local-disk backends (no full rewrite of large files).
  private func appendLocal(url: URL, offset: Int64, from source: VfsReadStream) async throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.truncate(atOffset: UInt64(offset))
    try handle.seek(toOffset: UInt64(offset))
    while true {
      let chunk = try await source.read(maxLength: 256 * 1024)
      if chunk.isEmpty { break }
      try autoreleasepool { try handle.write(contentsOf: chunk) }
    }
    try handle.synchronize()
  }
}
