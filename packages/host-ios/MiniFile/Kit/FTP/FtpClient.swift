import Foundation
import Network

/// One (possibly multi-line) FTP server reply.
public struct FtpReply: Sendable, Equatable, CustomStringConvertible {
  public let code: Int
  public let lines: [String]

  public init(code: Int, lines: [String]) {
    self.code = code
    self.lines = lines
  }

  /// Reply text without the `ddd-` / `ddd ` prefixes, lines joined by `\n`.
  public var text: String {
    lines.map { line -> String in
      let prefix = "\(code)"
      if line.hasPrefix(prefix + " ") || line.hasPrefix(prefix + "-") {
        return String(line.dropFirst(4))
      }
      if line == prefix { return "" }
      return line.hasPrefix(" ") ? String(line.dropFirst()) : line
    }.joined(separator: "\n")
  }

  public var isPreliminary: Bool { (100..<200).contains(code) }
  public var isSuccess: Bool { (200..<300).contains(code) }
  public var isIntermediate: Bool { (300..<400).contains(code) }
  public var isTransientError: Bool { (400..<500).contains(code) }
  public var isPermanentError: Bool { code >= 500 }
  public var description: String { lines.joined(separator: "\n") }
}

public enum FtpError: Error, LocalizedError, Equatable {
  case unexpectedReply(command: String, reply: FtpReply)
  case notConnected
  case connectionLost
  case loginFailed(String)
  case invalidPassiveReply(String)
  case invalidArgument(String)
  /// The server refuses plain FTP (requires `AUTH TLS` / FTPS).
  case tlsRequired(String)
  /// The port answered with an SSH banner (SFTP server, not FTP).
  case sshServer

  public var errorDescription: String? {
    switch self {
    case .unexpectedReply(let cmd, let reply):
      let verb = cmd.split(separator: " ").first.map(String.init) ?? cmd
      return "FTP \(verb) failed: \(reply.code) \(reply.text)"
    case .notConnected: return "Not connected to the FTP server"
    case .connectionLost: return "FTP connection lost"
    case .loginFailed(let m): return "FTP login failed: \(m)"
    case .invalidPassiveReply(let m): return "Invalid passive mode reply: \(m)"
    case .invalidArgument(let m): return "Invalid FTP argument: \(m)"
    case .tlsRequired(let m): return L10n.fmt(.ftpErrTlsRequiredFmt, m)
    case .sshServer: return L10n.tr(.ftpErrSshPort)
    }
  }

  /// Reply code when the error carries one.
  public var replyCode: Int? {
    if case .unexpectedReply(_, let r) = self { return r.code }
    return nil
  }
}

/// FIFO async mutex (actor methods are re-entrant across `await`, so they cannot serialize
/// a multi-step FTP exchange; this can).
final class FtpAsyncLock: @unchecked Sendable {
  private let lock = NSLock()
  private var locked = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func acquire() async {
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      lock.lock()
      if !locked {
        locked = true
        lock.unlock()
        c.resume()
      } else {
        waiters.append(c)
        lock.unlock()
      }
    }
  }

  func release() {
    lock.lock()
    if waiters.isEmpty {
      locked = false
      lock.unlock()
    } else {
      let w = waiters.removeFirst()
      lock.unlock()
      w.resume()
    }
  }
}

/// Pure-Swift FTP client over `ByteStream` (passive mode only: EPSV with PASV fallback).
///
/// Every public operation is serialized on the control connection; a `retrieve` stream
/// keeps the connection busy until it reaches EOF or is closed.
public final class FtpClient: @unchecked Sendable {
  public let host: String
  public let port: UInt16
  public let username: String
  public let password: String
  public let useUTF8: Bool
  public let connectTimeout: TimeInterval
  public let readTimeout: TimeInterval
  /// Set to false to always use `LIST` (testing / broken MLSD servers).
  public var preferMLSD = true
  /// Timeout for the EPSV data connection before falling back to PASV (firewalls / NAT ALGs that
  /// silently drop EPSV data connections).
  public var epsvConnectTimeout: TimeInterval = 8
  /// Set to false to skip EPSV and always use PASV (testing).
  public var preferEPSV = true

  private let opLock = FtpAsyncLock()
  private let stateLock = NSLock()
  private var control: ByteStream?
  private var _features: Set<String> = []
  private var _welcome = ""
  private var epsvUnsupported = false
  private var mlsdUnsupported = false
  private var lastActivity = Date()

  public init(
    host: String, port: UInt16 = 21, username: String = "anonymous",
    password: String = "minifile@", useUTF8: Bool = true, connectTimeout: TimeInterval = 15,
    readTimeout: TimeInterval = 60
  ) {
    self.host = ByteStream.normalizedHost(host)
    self.port = port == 0 ? 21 : port
    self.username = username.isEmpty ? "anonymous" : username
    self.password = password
    self.useUTF8 = useUTF8
    self.connectTimeout = connectTimeout
    self.readTimeout = readTimeout
  }

  private func withState<T>(_ body: () -> T) -> T {
    stateLock.lock()
    defer { stateLock.unlock() }
    return body()
  }

  /// Upper-cased FEAT keywords (`MLSD`, `UTF8`, `EPSV`, `MLST`, `SIZE`, `MDTM`, `MFMT`, `REST`).
  public var features: Set<String> { withState { _features } }
  public var welcome: String { withState { _welcome } }
  public var isConnected: Bool { withState { control != nil } }
  /// Time of the last completed exchange (pool staleness checks).
  public var idleSeconds: TimeInterval { withState { Date().timeIntervalSince(lastActivity) } }
  public var supportsMLSD: Bool { withState { _features.contains("MLSD") && !mlsdUnsupported } }
  public var supportsMLST: Bool { withState { _features.contains("MLST") } }
  public var supportsMFMT: Bool { withState { _features.contains("MFMT") } }

  private func currentControl() throws -> ByteStream {
    guard let c = withState({ control }) else { throw FtpError.notConnected }
    return c
  }

  private func touch() { withState { lastActivity = Date() } }

  // MARK: Connection

  /// True when a reply refusing login asks for TLS (`530 … use FTP over TLS`,
  /// `534 Policy requires SSL`, …).
  public static func isTlsRequiredReply(_ reply: FtpReply) -> Bool {
    guard
      reply.code == 530 || reply.code == 534 || reply.code == 550 || reply.code == 421
        || reply.code == 522
    else { return false }
    let t = reply.text.lowercased()
    return t.contains("tls") || t.contains("ssl") || t.contains("ftps")
      || t.contains("encrypt") || t.contains("secure")
  }

  /// Connects, reads the banner, logs in, reads FEAT, enables UTF-8 and binary mode.
  public func connect() async throws {
    await opLock.acquire()
    defer { opLock.release() }
    dropConnection()
    // `.anyInterface`: remote FTP servers must stay reachable over cellular / VPN / proxied
    // routes (LAN peer parameters prohibit cellular), and refused ports fail fast.
    let stream = try await ByteStream.connect(
      host: host, port: port, policy: .anyInterface, timeout: connectTimeout,
      readTimeout: readTimeout)
    withState { control = stream }
    do {
      var banner = try await readReply()
      while banner.isPreliminary { banner = try await readReply() }
      guard banner.code == 220 else {
        if FtpClient.isTlsRequiredReply(banner) {
          throw FtpError.tlsRequired("\(banner.code) \(banner.text)")
        }
        throw FtpError.unexpectedReply(command: "CONNECT", reply: banner)
      }
      withState { _welcome = banner.text }

      let u = try await exchange("USER \(username)")
      if u.code == 331 || u.code == 332 {
        let p = try await exchange("PASS \(password)")
        guard p.code == 230 || p.code == 202 else {
          if FtpClient.isTlsRequiredReply(p) { throw FtpError.tlsRequired("\(p.code) \(p.text)") }
          throw FtpError.loginFailed("\(p.code) \(p.text)")
        }
      } else if u.code != 230 {
        if FtpClient.isTlsRequiredReply(u) { throw FtpError.tlsRequired("\(u.code) \(u.text)") }
        throw FtpError.loginFailed("\(u.code) \(u.text)")
      }

      var feats: Set<String> = []
      if let f = try? await exchange("FEAT"), f.code == 211 {
        for line in f.lines.dropFirst().dropLast() {
          let t = line.trimmingCharacters(in: .whitespaces).uppercased()
          if t.isEmpty { continue }
          feats.insert(t)
          if let head = t.split(separator: " ").first { feats.insert(String(head)) }
        }
      }
      withState { _features = feats }
      if useUTF8 {
        _ = try? await exchange("OPTS UTF8 ON")
      }
      _ = try await exchange("TYPE I")
      touch()
    } catch {
      dropConnection()
      if let n = error as? NetError, n == .closed { throw FtpError.connectionLost }
      throw error
    }
  }

  /// Sends `QUIT` and closes.
  public func quit() async {
    await opLock.acquire()
    defer { opLock.release() }
    if withState({ control }) != nil {
      _ = try? await exchange("QUIT")
    }
    dropConnection()
  }

  /// Closes the control connection immediately.
  public func close() { dropConnection() }

  func dropConnection() {
    let c: ByteStream? = withState {
      let c = control
      control = nil
      return c
    }
    c?.close()
  }

  // MARK: Low level

  private func readReply() async throws -> FtpReply {
    let c = try currentControl()
    guard let first = try await c.readLine() else { throw FtpError.connectionLost }
    if first.hasPrefix("SSH-") {
      // `sftp://` / port 22 entered as an FTP server.
      dropConnection()
      throw FtpError.sshServer
    }
    guard first.count >= 3, let code = Int(first.prefix(3)) else {
      throw NetError.protocolError("Malformed FTP reply: \(first.prefix(80))")
    }
    var lines = [first]
    let marker = first.dropFirst(3).first
    if marker == "-" {
      let terminator = "\(code) "
      while true {
        guard let line = try await c.readLine() else { throw FtpError.connectionLost }
        lines.append(line)
        if line.hasPrefix(terminator) || line == "\(code)" { break }
      }
    }
    if code == 421 {
      // Service closing: the server is about to drop us.
      dropConnection()
    }
    return FtpReply(code: code, lines: lines)
  }

  private func send(_ command: String) async throws {
    if command.contains("\r") || command.contains("\n") {
      throw FtpError.invalidArgument("line breaks are not allowed")
    }
    try await currentControl().write(command + "\r\n")
  }

  /// Sends one command and reads its reply (no lock; callers hold `opLock`).
  private func exchange(_ command: String) async throws -> FtpReply {
    try await send(command)
    let r = try await readReply()
    if r.code == 421 {
      throw FtpError.unexpectedReply(command: command, reply: r)
    }
    return r
  }

  private func expect(_ command: String, _ codes: ClosedRange<Int> = 200...299) async throws
    -> FtpReply
  {
    let r = try await exchange(command)
    guard codes.contains(r.code) else { throw FtpError.unexpectedReply(command: command, reply: r) }
    return r
  }

  private func locked<T>(_ body: () async throws -> T) async throws -> T {
    await opLock.acquire()
    defer { opLock.release() }
    _ = try currentControl()
    let r = try await body()
    touch()
    return r
  }

  /// Raw command (serialized). Returns the reply whatever its code.
  public func sendCommand(_ command: String) async throws -> FtpReply {
    try await locked { try await exchange(command) }
  }

  // MARK: Commands

  public func noop() async throws {
    _ = try await locked { try await expect("NOOP") }
  }

  public func pwd() async throws -> String {
    let r = try await locked { try await expect("PWD") }
    return FtpClient.parse257(r.text) ?? "/"
  }

  public func cwd(_ path: String) async throws {
    _ = try await locked { try await expect("CWD \(path)") }
  }

  /// Creates a directory and returns the server's reported path when available.
  @discardableResult
  public func mkd(_ path: String) async throws -> String {
    let r = try await locked { try await expect("MKD \(path)") }
    return FtpClient.parse257(r.text) ?? path
  }

  public func rmd(_ path: String) async throws {
    _ = try await locked { try await expect("RMD \(path)") }
  }

  public func dele(_ path: String) async throws {
    _ = try await locked { try await expect("DELE \(path)") }
  }

  public func rename(_ from: String, to: String) async throws {
    try await locked {
      _ = try await expect("RNFR \(from)", 300...399)
      _ = try await expect("RNTO \(to)")
    }
  }

  public func size(_ path: String) async throws -> Int64? {
    try await locked {
      let r = try await exchange("SIZE \(path)")
      guard r.code == 213 else { return nil }
      return Int64(r.text.trimmingCharacters(in: .whitespaces))
    }
  }

  public func mdtm(_ path: String) async throws -> Date? {
    try await locked {
      let r = try await exchange("MDTM \(path)")
      guard r.code == 213 else { return nil }
      return FtpTime.parseTimestamp(r.text)
    }
  }

  public func mfmt(_ path: String, date: Date) async throws {
    _ = try await locked { try await expect("MFMT \(FtpTime.timestamp(date)) \(path)") }
  }

  /// `MLST path` → entry (nil when the server does not support MLST).
  public func mlst(_ path: String) async throws -> FtpListEntry? {
    try await locked {
      let r = try await exchange("MLST \(path)")
      if r.code == 500 || r.code == 502 { return nil }
      guard r.code == 250 else { throw FtpError.unexpectedReply(command: "MLST", reply: r) }
      for line in r.lines.dropFirst() where line.hasPrefix(" ") {
        if var e = FtpListParser.parseFactsLine(line) {
          if e.name.isEmpty { e.name = VfsPath.name(path) }
          return e
        }
      }
      // Root directories may report a name that parses to "/" (filtered); synthesize.
      for line in r.lines.dropFirst()
      where line.hasPrefix(" ") && line.lowercased().contains("type=") {
        let isDir =
          line.lowercased().contains("type=dir") || line.lowercased().contains("type=cdir")
        return FtpListEntry(name: VfsPath.name(path), isDirectory: isDir)
      }
      return nil
    }
  }

  /// Lists a directory (MLSD when supported, otherwise `CWD` + `LIST`).
  public func list(_ path: String) async throws -> [FtpListEntry] {
    try await locked {
      if preferMLSD && supportsMLSD {
        do {
          let lines = try await readDataLines("MLSD \(path)")
          return FtpListParser.parse(lines, mlsd: true)
        } catch FtpError.unexpectedReply(let cmd, let reply)
          where reply.code == 500 || reply.code == 502 || reply.code == 504
        {
          _ = cmd
          withState { mlsdUnsupported = true }
        }
      }
      // CWD first so that names with spaces / leading dashes never reach LIST arguments.
      _ = try await expect("CWD \(path)")
      let lines = try await readDataLines("LIST")
      return FtpListParser.parse(lines, mlsd: false)
    }
  }

  /// `NLST` names.
  public func nameList(_ path: String) async throws -> [String] {
    try await locked {
      try await readDataLines("NLST \(path)").map { VfsPath.name($0) }.filter { !$0.isEmpty }
    }
  }

  // MARK: Data channel

  static func parse257(_ text: String) -> String? {
    guard let open = text.firstIndex(of: "\"") else { return nil }
    var out = ""
    var i = text.index(after: open)
    while i < text.endIndex {
      let ch = text[i]
      if ch == "\"" {
        let next = text.index(after: i)
        if next < text.endIndex && text[next] == "\"" {
          out.append("\"")
          i = text.index(after: next)
          continue
        }
        return out
      }
      out.append(ch)
      i = text.index(after: i)
    }
    return nil
  }

  /// `(|||port|)` → port.
  public static func parseEpsv(_ text: String) -> UInt16? {
    guard let open = text.firstIndex(of: "("), let close = text.lastIndex(of: ")"), open < close
    else { return nil }
    let inner = text[text.index(after: open)..<close]
    guard let delim = inner.first else { return nil }
    let parts = inner.split(separator: delim, omittingEmptySubsequences: false)
    guard parts.count >= 4, let p = UInt16(parts[3]), p > 0 else { return nil }
    return p
  }

  /// `227 Entering Passive Mode (h1,h2,h3,h4,p1,p2)` → (host, port).
  public static func parsePasv(_ text: String) -> (host: String, port: UInt16)? {
    let scalars = Array(text)
    var i = 0
    while i < scalars.count {
      if scalars[i].isNumber {
        var j = i
        while j < scalars.count && (scalars[j].isNumber || scalars[j] == "," || scalars[j] == " ") {
          j += 1
        }
        let nums = String(scalars[i..<j]).split(separator: ",").map {
          Int($0.trimmingCharacters(in: .whitespaces))
        }
        if nums.count == 6, nums.allSatisfy({ ($0 ?? -1) >= 0 && ($0 ?? 256) <= 255 }) {
          let n = nums.map { $0! }
          let port = n[4] * 256 + n[5]
          guard port > 0 else { return nil }
          return ("\(n[0]).\(n[1]).\(n[2]).\(n[3])", UInt16(port))
        }
        i = j
      }
      i += 1
    }
    return nil
  }

  /// PASV host rewrite (like curl's default `--ftp-skip-pasv-ip`): an unroutable / private /
  /// loopback / `0.0.0.0` address that differs from the control host is replaced by the control
  /// connection host. This covers servers behind NAT reached via a public address and LAN servers
  /// that advertise another interface's private address (Docker `172.17.x.x`, multi-homed NAS, VPN
  /// adapters). A different public address is kept (dedicated data hosts).
  public static func passiveHost(reported: String, controlHost: String) -> String {
    if controlHost.isEmpty { return reported }
    if reported == controlHost { return reported }
    if reported == "0.0.0.0" || FtpNet.isUnroutable(reported) { return controlHost }
    return reported
  }

  private func openPassive() async throws -> ByteStream {
    let c = try currentControl()
    // Data connections go to the exact address the control connection reached (resolved IP with
    // IPv6 scope) instead of re-resolving the host name.
    let controlEndpointHost = c.connectedRemoteHost
    let controlHost = controlEndpointHost?.plainString ?? c.remoteHost ?? host
    func connectData(_ target: String, _ port: UInt16, timeout: TimeInterval) async throws
      -> ByteStream
    {
      if target == controlHost, let h = controlEndpointHost, let p = NWEndpoint.Port(rawValue: port)
      {
        return try await ByteStream.connect(
          endpoint: .hostPort(host: h, port: p), includePeerToPeer: false, policy: .anyInterface,
          timeoutSeconds: timeout, readTimeout: readTimeout)
      }
      return try await ByteStream.connect(
        host: target, port: port, policy: .anyInterface, timeout: timeout,
        readTimeout: readTimeout)
    }
    if preferEPSV && !withState({ epsvUnsupported }) {
      let r = try await exchange("EPSV")
      if r.code == 229, let port = FtpClient.parseEpsv(r.text) {
        do {
          return try await connectData(
            controlHost, port, timeout: min(connectTimeout, epsvConnectTimeout))
        } catch is CancellationError {
          throw CancellationError()
        } catch {
          // Firewall / NAT ALG dropped the EPSV data connection: fall back to PASV for the rest
          // of this session instead of failing every listing.
          withState { epsvUnsupported = true }
        }
      } else if r.code >= 500 {
        withState { epsvUnsupported = true }
      }
    }
    let r = try await exchange("PASV")
    guard r.code == 227 else { throw FtpError.unexpectedReply(command: "PASV", reply: r) }
    guard let hp = FtpClient.parsePasv(r.text) else {
      throw FtpError.invalidPassiveReply(r.text)
    }
    let target = FtpClient.passiveHost(reported: hp.host, controlHost: controlHost)
    return try await connectData(target, hp.port, timeout: connectTimeout)
  }

  /// Opens a data connection, sends `command` and waits for the 1xx preliminary reply.
  private func startTransfer(_ command: String, rest: Int64 = 0) async throws -> ByteStream {
    let data = try await openPassive()
    do {
      if rest > 0 { _ = try await expect("REST \(rest)", 300...399) }
      let r = try await exchange(command)
      if r.isPreliminary { return data }
      throw FtpError.unexpectedReply(command: command, reply: r)
    } catch {
      data.close()
      throw error
    }
  }

  private func finishTransfer(_ command: String) async throws {
    let r = try await readReply()
    guard r.isSuccess else { throw FtpError.unexpectedReply(command: command, reply: r) }
  }

  private func readDataLines(_ command: String) async throws -> [String] {
    let data = try await startTransfer(command)
    var lines: [String] = []
    do {
      while let line = try await data.readLine(maxLength: 64 * 1024) {
        if !line.isEmpty { lines.append(line) }
      }
    } catch {
      data.close()
      dropConnection()
      throw error
    }
    data.close()
    try await finishTransfer(command)
    return lines
  }

  /// Opens `RETR` (with `REST offset`). The returned stream holds this client exclusively
  /// until EOF or `close()`; closing early drops the control connection (reconnect needed).
  /// `onFinish(clean)` fires exactly once when the stream completes or is closed.
  public func retrieve(
    _ path: String, offset: Int64 = 0, onFinish: (@Sendable (Bool) -> Void)? = nil
  ) async throws -> VfsReadStream {
    await opLock.acquire()
    do {
      _ = try currentControl()
      let data = try await startTransfer("RETR \(path)", rest: offset)
      return FtpRetrieveStream(client: self, data: data, command: "RETR", onFinish: onFinish)
    } catch {
      opLock.release()
      throw error
    }
  }

  fileprivate func completeRetrieve(clean: Bool, command: String) async throws {
    defer { opLock.release() }
    if clean {
      do {
        try await finishTransfer(command)
        touch()
      } catch {
        if !(error is FtpError) || (error as? FtpError) == .connectionLost { dropConnection() }
        throw error
      }
    } else {
      dropConnection()
    }
  }

  /// Uploads `source` with `STOR` (or `APPE`). Returns the number of bytes sent.
  @discardableResult
  public func store(
    _ path: String, from source: VfsReadStream, append: Bool = false,
    progress: ByteProgress? = nil
  ) async throws -> Int64 {
    try await locked {
      let command = (append ? "APPE " : "STOR ") + path
      let data = try await startTransfer(command)
      var written: Int64 = 0
      do {
        while true {
          try Task.checkCancellation()
          let chunk = try await source.read(maxLength: 256 * 1024)
          if chunk.isEmpty { break }
          try await data.write(chunk)
          written += Int64(chunk.count)
          progress?(written)
        }
        await source.close()
        await data.finishWriting()
        data.close()
      } catch {
        await source.close()
        data.close()
        // The server is mid-transfer; the control channel state is unknown.
        dropConnection()
        throw error
      }
      try await finishTransfer(command)
      return written
    }
  }
}

/// Streaming RETR body (see `FtpClient.retrieve`).
final class FtpRetrieveStream: VfsReadStream, @unchecked Sendable {
  private let client: FtpClient
  private let data: ByteStream
  private let command: String
  private let onFinish: (@Sendable (Bool) -> Void)?
  private let lock = NSLock()
  private var finished = false

  init(client: FtpClient, data: ByteStream, command: String, onFinish: (@Sendable (Bool) -> Void)?)
  {
    self.client = client
    self.data = data
    self.command = command
    self.onFinish = onFinish
  }

  /// Marks the stream finished; returns false if it already was.
  private func markFinished() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if finished { return false }
    finished = true
    return true
  }

  private var isFinished: Bool {
    lock.lock()
    defer { lock.unlock() }
    return finished
  }

  func read(maxLength: Int) async throws -> Data {
    if isFinished { return Data() }
    let chunk: Data
    do {
      chunk = try await data.read(max: maxLength)
    } catch {
      if markFinished() {
        data.close()
        try? await client.completeRetrieve(clean: false, command: command)
        onFinish?(false)
      }
      throw error
    }
    if chunk.isEmpty {
      if markFinished() {
        data.close()
        do {
          try await client.completeRetrieve(clean: true, command: command)
          onFinish?(true)
        } catch {
          onFinish?(client.isConnected)
          throw error
        }
      }
      return Data()
    }
    return chunk
  }

  func close() async {
    if markFinished() {
      data.close()
      try? await client.completeRetrieve(clean: false, command: command)
      onFinish?(false)
    }
  }

  deinit {
    // Safety net for leaked streams: never leave the client locked forever.
    if markFinished() {
      data.close()
      let c = client
      let cmd = command
      let f = onFinish
      Task {
        try? await c.completeRetrieve(clean: false, command: cmd)
        f?(false)
      }
    }
  }
}
