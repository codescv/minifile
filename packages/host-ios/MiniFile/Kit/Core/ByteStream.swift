import Foundation
import Network

public enum NetError: Error, LocalizedError, Equatable {
  case closed
  case timeout
  case lineTooLong
  case connectFailed(String)
  case protocolError(String)
  /// iOS Local Network privacy permission is off for the app (path unsatisfied with
  /// `.localNetworkDenied`), so LAN hosts are unreachable.
  case localNetworkDenied

  public var errorDescription: String? {
    switch self {
    case .closed: return L10n.tr(.netErrClosed)
    case .timeout: return L10n.tr(.netErrTimeout)
    case .lineTooLong: return L10n.tr(.netErrLineTooLong)
    case .connectFailed(let m): return L10n.fmt(.netErrConnectFailedFmt, m)
    case .protocolError(let m): return m
    case .localNetworkDenied: return L10n.tr(.netErrLocalNetworkDenied)
    }
  }
}

/// Interface / proxy policy for outgoing TCP connections.
public enum TcpConnectPolicy: Equatable, Sendable {
  /// LAN / hotspot / AWDL peer traffic between MiniFile devices: never over cellular (except
  /// loopback), `preferNoProxies`, and tolerant of transient `.waiting` states.
  case lanPeer
  /// User-configured remote servers (FTP client): any available interface (Wi-Fi, cellular,
  /// Ethernet, VPN) with normal system routing, failing fast on refused / unknown hosts.
  case anyInterface
}

/// Lock-protected one-shot flag used to resume continuations exactly once.
final class OnceFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var fired = false
  func fire() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if fired { return false }
    fired = true
    return true
  }
  var isFired: Bool {
    lock.lock()
    defer { lock.unlock() }
    return fired
  }
}

extension NWEndpoint.Host {
  /// Plain textual IP / host name (scope ids and IPv4-mapped prefixes stripped).
  public var plainString: String {
    var s: String
    switch self {
    case .ipv4(let a): s = "\(a)"
    case .ipv6(let a): s = "\(a)"
    case .name(let n, _): s = n
    @unknown default: s = "\(self)"
    }
    if let pct = s.firstIndex(of: "%") { s = String(s[..<pct]) }
    if s.lowercased().hasPrefix("::ffff:"), s.contains(".") { s = String(s.dropFirst(7)) }
    return s
  }
}

/// Buffered async byte stream on top of `NWConnection` (TCP). One task owns a stream at a
/// time (control-connection handler / data transfer), so the internal buffer is unshared.
public final class ByteStream: @unchecked Sendable {
  public let connection: NWConnection
  private let queue: DispatchQueue
  private var buffer = Data()
  private var eof = false
  /// Per-receive idle timeout (seconds); the connection is cancelled when exceeded.
  public var readTimeout: TimeInterval

  public init(connection: NWConnection, readTimeout: TimeInterval = 300) {
    self.connection = connection
    self.readTimeout = readTimeout
    self.queue = DispatchQueue(label: "minifile.bytestream")
  }

  /// True when `host` is a loopback literal (`127.0.0.0/8`, `::1`, or `localhost`).
  public static func isLoopbackHost(_ host: String) -> Bool {
    var h = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if h.hasPrefix("["), h.hasSuffix("]") {
      h = String(h.dropFirst().dropLast())
    }
    if let pct = h.firstIndex(of: "%") { h = String(h[..<pct]) }
    if h.hasPrefix("::ffff:"), h.contains(".") { h = String(h.dropFirst(7)) }
    return h == "localhost" || h == "::1" || h == "127.0.0.1" || h.hasPrefix("127.")
  }

  /// Trims whitespace and strips `[...]` IPv6 literal brackets (`[fe80::1%en0]` → `fe80::1%en0`) so
  /// user-typed / URL-style hosts are accepted by `NWEndpoint.Host`.
  public static func normalizedHost(_ host: String) -> String {
    var h = host.trimmingCharacters(in: .whitespacesAndNewlines)
    if h.hasPrefix("["), let close = h.firstIndex(of: "]") {
      h = String(h[h.index(after: h.startIndex)..<close])
    }
    return h
  }

  /// TCP parameters for `policy` (see `TcpConnectPolicy`).
  public static func tcpParameters(
    policy: TcpConnectPolicy, host: String?, includePeerToPeer: Bool
  ) -> NWParameters {
    switch policy {
    case .lanPeer:
      return lanTcpParameters(host: host, includePeerToPeer: includePeerToPeer)
    case .anyInterface:
      // Plain TCP: no interface restrictions so remote FTP servers stay reachable over
      // cellular, VPN (utun) or any other route the system picks.
      let params = NWParameters.tcp
      if includePeerToPeer { params.includePeerToPeer = true }
      return params
    }
  }

  /// Whether a `.waiting` error is definitive for `.anyInterface` connections (nothing listens on
  /// the port / the host name does not exist), so retrying until the timeout only delays the error.
  public static func isDefinitiveWaitingError(_ error: NWError) -> Bool {
    switch error {
    case .posix(let code):
      return code == .ECONNREFUSED
    case .dns(let code):
      // kDNSServiceErr_NoSuchName / kDNSServiceErr_NoSuchRecord.
      return code == -65538 || code == -65554
    default:
      return false
    }
  }

  /// TCP parameters for LAN / hotspot / AWDL peer traffic: never over cellular (except loopback)
  /// and `preferNoProxies` so a system HTTP/SOCKS/PAC proxy or proxy-style VPN app
  /// (Shadowrocket, Surge, Quantumult…) can never intercept or `302`-redirect peer calls.
  public static func lanTcpParameters(host: String?, includePeerToPeer: Bool) -> NWParameters {
    let params = NWParameters.tcp
    params.preferNoProxies = true
    if let h = host, isLoopbackHost(h) {
      // Allow loopback in simulator and local tests.
    } else {
      params.prohibitedInterfaceTypes = [.cellular]
    }
    if includePeerToPeer {
      params.includePeerToPeer = true
    }
    return params
  }

  /// Opens a TCP connection to `host:port` and waits until it is ready. The default `.lanPeer`
  /// policy is for MiniFile peer traffic; user-configured remote servers use `.anyInterface`.
  public static func connect(
    host: String, port: UInt16, includePeerToPeer: Bool = false,
    policy: TcpConnectPolicy = .lanPeer,
    timeout: TimeInterval = 15, readTimeout: TimeInterval = 120
  ) async throws -> ByteStream {
    guard let nwPort = NWEndpoint.Port(rawValue: port), port > 0 else {
      throw NetError.connectFailed("invalid port \(port)")
    }
    let h = normalizedHost(host)
    guard !h.isEmpty else { throw NetError.connectFailed("empty host") }
    let params = tcpParameters(policy: policy, host: h, includePeerToPeer: includePeerToPeer)
    let conn = NWConnection(host: NWEndpoint.Host(h), port: nwPort, using: params)
    let stream = ByteStream(connection: conn, readTimeout: readTimeout)
    try await stream.start(timeout: timeout, failFast: policy == .anyInterface)
    return stream
  }

  /// Opens a TCP connection to an `NWEndpoint` (e.g. Bonjour/AWDL `.service`) and waits until ready.
  public static func connect(
    endpoint: NWEndpoint,
    includePeerToPeer: Bool = true,
    policy: TcpConnectPolicy = .lanPeer,
    timeoutSeconds: TimeInterval = 15,
    readTimeout: TimeInterval = 120
  ) async throws -> ByteStream {
    var loopbackHost: String?
    if case .hostPort(let h, _) = endpoint { loopbackHost = h.plainString }
    let params = tcpParameters(
      policy: policy, host: loopbackHost, includePeerToPeer: includePeerToPeer)
    let conn = NWConnection(to: endpoint, using: params)
    let stream = ByteStream(connection: conn, readTimeout: readTimeout)
    try await stream.start(timeout: timeoutSeconds, failFast: policy == .anyInterface)
    return stream
  }

  /// Overload accepting `timeout:` label for callers mirroring `connect(host:port:timeout:)`.
  public static func connect(
    endpoint: NWEndpoint,
    includePeerToPeer: Bool = true,
    timeout: TimeInterval,
    readTimeout: TimeInterval = 120
  ) async throws -> ByteStream {
    try await connect(
      endpoint: endpoint, includePeerToPeer: includePeerToPeer,
      timeoutSeconds: timeout, readTimeout: readTimeout)
  }

  /// Starts the connection (outgoing or accepted) and waits for `.ready`. Transient `.waiting`
  /// states (unvalidated LOHS Wi-Fi, `awdl0` bring-up, or first Local Network permission prompt)
  /// are recorded without cancelling until `.ready` or `timeout`. With `failFast`, definitive
  /// `.waiting` errors (`ECONNREFUSED`, unknown host) fail immediately. A timeout while the path is
  /// unsatisfied with `.localNetworkDenied` throws `NetError.localNetworkDenied` so the UI can
  /// point the user at the privacy setting.
  public func start(timeout: TimeInterval = 15, failFast: Bool = false) async throws {
    try Task.checkCancellation()
    let conn = connection
    let q = queue
    let taskCancelled = OnceFlag()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
        let once = OnceFlag()
        var lastWaitingError: NWError?
        var localNetworkDenied = false
        let timer = DispatchWorkItem {
          if once.fire() {
            if localNetworkDenied {
              cont.resume(throwing: NetError.localNetworkDenied)
            } else if let w = lastWaitingError {
              cont.resume(throwing: NetError.connectFailed("\(w)"))
            } else {
              cont.resume(throwing: NetError.timeout)
            }
            conn.cancel()
          }
        }
        conn.stateUpdateHandler = { state in
          switch state {
          case .ready:
            timer.cancel()
            if once.fire() { cont.resume() }
          case .failed(let err):
            timer.cancel()
            if once.fire() {
              cont.resume(
                throwing: taskCancelled.isFired
                  ? CancellationError() : NetError.connectFailed("\(err)"))
            }
          case .waiting(let err):
            lastWaitingError = err
            if conn.currentPath?.unsatisfiedReason == .localNetworkDenied {
              localNetworkDenied = true
            }
            if failFast, ByteStream.isDefinitiveWaitingError(err) {
              timer.cancel()
              if once.fire() {
                cont.resume(throwing: NetError.connectFailed("\(err)"))
                conn.cancel()
              }
            }
          case .cancelled:
            timer.cancel()
            if once.fire() {
              cont.resume(throwing: taskCancelled.isFired ? CancellationError() : NetError.closed)
            }
          default:
            break
          }
        }
        if taskCancelled.isFired || Task.isCancelled {
          _ = taskCancelled.fire()
          if once.fire() { cont.resume(throwing: CancellationError()) }
          conn.cancel()
          return
        }
        conn.start(queue: q)
        q.asyncAfter(deadline: .now() + timeout, execute: timer)
      }
    } onCancel: {
      _ = taskCancelled.fire()
      conn.cancel()
    }
  }

  public var remoteHost: String? {
    if case .hostPort(let host, _) = connection.endpoint { return host.plainString }
    if let remote = connection.currentPath?.remoteEndpoint, case .hostPort(let host, _) = remote {
      return host.plainString
    }
    return nil
  }

  /// The remote host actually connected to (resolved address from the current path, keeping any
  /// IPv6 scope), falling back to the endpoint used to open the connection. Used for FTP data
  /// connections so they reach the same server address as the control connection.
  public var connectedRemoteHost: NWEndpoint.Host? {
    if let remote = connection.currentPath?.remoteEndpoint, case .hostPort(let host, _) = remote {
      return host
    }
    if case .hostPort(let host, _) = connection.endpoint { return host }
    return nil
  }

  public var localHost: String? {
    if let local = connection.currentPath?.localEndpoint, case .hostPort(let host, _) = local {
      return host.plainString
    }
    return nil
  }

  /// Receives one chunk directly from the underlying `NWConnection`. Returns empty `Data` at EOF.
  private func receiveChunk(max: Int = 256 * 1024) async throws -> Data {
    if eof { return Data() }
    try Task.checkCancellation()
    let conn = connection
    let timeout = readTimeout
    let q = queue
    let taskCancelled = OnceFlag()
    let (data, isComplete): (Data?, Bool) = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { cont in
        let once = OnceFlag()
        let timer = DispatchWorkItem {
          if once.fire() {
            cont.resume(throwing: NetError.timeout)
            conn.cancel()
          }
        }
        if taskCancelled.isFired || Task.isCancelled {
          _ = taskCancelled.fire()
          if once.fire() { cont.resume(throwing: CancellationError()) }
          conn.cancel()
          return
        }
        q.asyncAfter(deadline: .now() + timeout, execute: timer)
        conn.receive(minimumIncompleteLength: 1, maximumLength: Swift.max(1, max)) {
          data, _, complete, error in
          timer.cancel()
          guard once.fire() else { return }
          if taskCancelled.isFired {
            cont.resume(throwing: CancellationError())
          } else if let error = error {
            if case .posix(let code) = error, code == .ECONNRESET || code == .ENOTCONN {
              cont.resume(returning: (nil, true))
            } else if case .posix(let code) = error, code == .ECANCELED {
              cont.resume(returning: (nil, true))
            } else {
              cont.resume(throwing: NetError.protocolError("\(error)"))
            }
          } else {
            cont.resume(returning: (data, complete))
          }
        }
      }
    } onCancel: {
      _ = taskCancelled.fire()
      conn.cancel()
    }
    if isComplete { eof = true }
    return data ?? Data()
  }

  /// Receives one chunk into the buffer. Returns false at EOF.
  @discardableResult
  private func fill(max: Int = 256 * 1024) async throws -> Bool {
    if eof { return false }
    let data = try await receiveChunk(max: max)
    if !data.isEmpty { buffer.append(data) }
    return !data.isEmpty || !eof
  }

  /// Reads one CRLF/LF-terminated line (terminator stripped). Nil at clean EOF.
  public func readLine(maxLength: Int = 16 * 1024) async throws -> String? {
    while true {
      if let nl = buffer.firstIndex(of: 0x0A) {
        var lineData = buffer[buffer.startIndex..<nl]
        if lineData.last == 0x0D { lineData = lineData.dropLast() }
        let line = String(decoding: lineData, as: UTF8.self)
        let next = buffer.index(after: nl)
        if next >= buffer.endIndex {
          buffer = Data()
        } else {
          buffer = Data(buffer[next...])
        }
        return line
      }
      if buffer.count > maxLength { throw NetError.lineTooLong }
      if eof {
        if buffer.isEmpty { return nil }
        let rest = buffer
        buffer = Data()
        return String(decoding: rest, as: UTF8.self)
      }
      try await fill()
    }
  }

  /// Returns up to `max` bytes (buffered first). Empty `Data` means EOF.
  public func read(max: Int) async throws -> Data {
    if max <= 0 { return Data() }
    if buffer.isEmpty {
      while true {
        if eof { return Data() }
        let chunk = try await receiveChunk(max: max)
        if chunk.isEmpty {
          if eof { return Data() }
          continue
        }
        if chunk.count <= max { return chunk }
        buffer = Data(chunk.dropFirst(max))
        return Data(chunk.prefix(max))
      }
    }
    let n = min(max, buffer.count)
    if n >= buffer.count {
      let out = Data(buffer)
      buffer = Data()
      return out
    }
    let out = Data(buffer.prefix(n))
    buffer = Data(buffer.dropFirst(n))
    return out
  }

  /// Reads exactly `count` bytes or throws `.closed`.
  public func readExactly(_ count: Int) async throws -> Data {
    var out = Data()
    out.reserveCapacity(count)
    while out.count < count {
      let chunk = try await read(max: min(256 * 1024, count - out.count))
      if chunk.isEmpty { throw NetError.closed }
      out.append(chunk)
    }
    return out
  }

  /// Reads until the peer closes (bounded by `limit`).
  public func readToEnd(limit: Int = 64 * 1024 * 1024) async throws -> Data {
    var out = Data()
    while true {
      let chunk = try await read(max: 256 * 1024)
      if chunk.isEmpty { return out }
      out.append(chunk)
      if out.count > limit { throw NetError.protocolError("response too large") }
    }
  }

  /// Bytes already buffered but not yet consumed (used when switching to body parsing).
  public var bufferedCount: Int { buffer.count }

  public func write(_ data: Data) async throws {
    if data.isEmpty { return }
    let conn = connection
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      conn.send(
        content: data,
        completion: .contentProcessed { error in
          if let error = error {
            cont.resume(throwing: NetError.protocolError("send failed: \(error)"))
          } else {
            cont.resume()
          }
        })
    }
  }

  public func write(_ string: String) async throws {
    try await write(Data(string.utf8))
  }

  /// Half-closes the write side (sends FIN) so the peer sees EOF, e.g. after an FTP upload.
  public func finishWriting() async {
    let conn = connection
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      conn.send(
        content: nil, contentContext: .finalMessage, isComplete: true,
        completion: .contentProcessed { _ in cont.resume() })
    }
  }

  public func close() {
    connection.cancel()
  }
}

/// `NWListener` wrapper that reports the bound port and hands accepted connections to a
/// handler. Optionally advertises a Bonjour service.
public final class TcpListener: @unchecked Sendable {
  /// Decision taken when a post-ready `NWListener` state update arrives (pure helper for unit
  /// tests).
  public enum PostReadyTransition: Equatable, Sendable {
    case keepAlive
    case terminate
  }

  public static func postReadyTransition(for state: NWListener.State) -> PostReadyTransition {
    switch state {
    case .failed, .cancelled:
      return .terminate
    case .waiting, .ready, .setup:
      // Transient `.waiting` (e.g. Wi-Fi switch to Android hotspot while `.cellular` is prohibited)
      // must NOT cancel the listener — Network.framework resumes accepting once the new Wi-Fi is
      // up.
      return .keepAlive
    @unknown default:
      return .keepAlive
    }
  }

  private var listener: NWListener?
  private var onStoppedHandler: (@Sendable (Error?) -> Void)?
  private let queue = DispatchQueue(label: "minifile.listener")
  private let lock = NSLock()
  public private(set) var port: UInt16 = 0

  public init() {}

  /// Starts listening (`port == 0` picks an ephemeral port) and returns the bound port. `onStopped`
  /// fires at most once if the listener terminates unexpectedly after becoming ready (e.g. iOS
  /// reclaiming the backgrounded socket). Intentional `stop()` does not fire `onStopped`.
  @discardableResult
  public func start(
    port: UInt16,
    bonjourName: String? = nil,
    bonjourType: String? = nil,
    txtRecord: [String: String] = [:],
    includePeerToPeer: Bool = false,
    onStopped: (@Sendable (Error?) -> Void)? = nil,
    onConnection: @escaping @Sendable (NWConnection) -> Void
  ) async throws -> UInt16 {
    let params = NWParameters.tcp
    params.allowLocalEndpointReuse = true
    params.prohibitedInterfaceTypes = [.cellular]
    params.includePeerToPeer = includePeerToPeer
    let nwPort: NWEndpoint.Port = port == 0 ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
    let l: NWListener
    do {
      l = try NWListener(using: params, on: nwPort)
    } catch {
      throw NetError.connectFailed("listen on \(port): \(error)")
    }
    if let type = bonjourType {
      var txt = NWTXTRecord()
      for (k, v) in txtRecord { txt[k] = v }
      l.service = NWListener.Service(name: bonjourName, type: type, domain: nil, txtRecord: txt)
    }
    l.newConnectionHandler = { conn in onConnection(conn) }
    let q = queue
    DiagnosticLog.shared.log(
      "NET",
      "TcpListener.start reqPort=\(port) bonjour=\(bonjourType ?? "none") p2p=\(includePeerToPeer)"
    )
    let bound: UInt16 = try await withCheckedThrowingContinuation { cont in
      let once = OnceFlag()
      let timer = DispatchWorkItem {
        if once.fire() {
          DiagnosticLog.shared.log("NET", "TcpListener.start timeout reqPort=\(port)")
          cont.resume(throwing: NetError.timeout)
          l.cancel()
        }
      }
      l.stateUpdateHandler = { [weak self] state in
        switch state {
        case .ready:
          timer.cancel()
          let boundPort = l.port?.rawValue ?? 0
          if once.fire() {
            self?.lock.lock()
            self?.listener = l
            self?.port = boundPort
            self?.onStoppedHandler = onStopped
            self?.lock.unlock()
            DiagnosticLog.shared.log(
              "NET", "TcpListener state=.ready port=\(boundPort) phase=initial")
            cont.resume(returning: boundPort)
          } else {
            DiagnosticLog.shared.log(
              "NET", "TcpListener state=.ready port=\(boundPort) phase=postReady")
          }
        case .failed(let err):
          timer.cancel()
          if once.fire() {
            DiagnosticLog.shared.log(
              "NET", "TcpListener state=.failed reqPort=\(port) phase=initial err=\(err)")
            cont.resume(throwing: NetError.connectFailed("\(err)"))
            l.cancel()
          } else {
            DiagnosticLog.shared.log(
              "NET",
              "TcpListener state=.failed port=\(self?.port ?? 0) phase=postReady err=\(err)")
            self?.handleUnexpectedTermination(of: l, error: err)
          }
        case .waiting(let err):
          if once.fire() {
            timer.cancel()
            DiagnosticLog.shared.log(
              "NET", "TcpListener state=.waiting reqPort=\(port) phase=initial err=\(err)")
            cont.resume(throwing: NetError.connectFailed("\(err)"))
            l.cancel()
          } else {
            DiagnosticLog.shared.log(
              "NET",
              "TcpListener state=.waiting port=\(self?.port ?? 0) phase=postReady keepAlive err=\(err)"
            )
          }
        // Post-ready `.waiting` (e.g. Wi-Fi switch to Android hotspot): keep listener alive!
        case .cancelled:
          timer.cancel()
          if once.fire() {
            DiagnosticLog.shared.log(
              "NET", "TcpListener state=.cancelled reqPort=\(port) phase=initial")
            cont.resume(throwing: NetError.closed)
          } else if self?.isCurrent(l) == true {
            // Intentional `stop()` cancels after clearing `listener`; only log unexpected ones.
            DiagnosticLog.shared.log(
              "NET", "TcpListener state=.cancelled port=\(self?.port ?? 0) phase=postReady")
            self?.handleUnexpectedTermination(of: l, error: nil)
          }
        default:
          break
        }
      }
      l.start(queue: q)
      q.asyncAfter(deadline: .now() + 10, execute: timer)
    }
    return bound
  }

  private func isCurrent(_ l: NWListener) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return listener === l
  }

  private func handleUnexpectedTermination(of l: NWListener, error: Error?) {
    lock.lock()
    guard listener === l else {
      lock.unlock()
      return
    }
    let oldPort = port
    listener = nil
    port = 0
    let handler = onStoppedHandler
    onStoppedHandler = nil
    lock.unlock()
    DiagnosticLog.shared.log(
      "NET",
      "TcpListener unexpectedTermination oldPort=\(oldPort) err=\(error.map { "\($0)" } ?? "none")"
    )
    l.cancel()
    handler?(error)
  }

  /// Test hook simulating a post-ready `NWListener` state transition (e.g. iOS socket reclaim).
  public func simulatePostReadyStateForTesting(_ state: NWListener.State) {
    lock.lock()
    let current = listener
    lock.unlock()
    guard let l = current else { return }
    switch TcpListener.postReadyTransition(for: state) {
    case .keepAlive:
      return
    case .terminate:
      let err: Error?
      if case .failed(let nwErr) = state {
        err = nwErr
      } else {
        err = nil
      }
      handleUnexpectedTermination(of: l, error: err)
    }
  }

  public var isRunning: Bool {
    lock.lock()
    defer { lock.unlock() }
    return listener != nil
  }

  public func stop() {
    lock.lock()
    let l = listener
    let oldPort = port
    listener = nil
    port = 0
    onStoppedHandler = nil
    lock.unlock()
    if l != nil {
      DiagnosticLog.shared.log("NET", "TcpListener.stop oldPort=\(oldPort)")
    }
    l?.cancel()
  }
}

/// Async hand-off queue between a producer (e.g. a listener's accept handler) and one consumer
/// waiting with a timeout. Elements pushed after `close()` and elements still queued at `close()`
/// are passed to `discard` (cancel / close the socket).
public final class HandoffInbox<Element>: @unchecked Sendable {
  private struct Waiter {
    let id: UInt64
    let cont: CheckedContinuation<Element?, Never>
  }

  private let lock = NSLock()
  private let discard: (Element) -> Void
  private var pending: [Element] = []
  private var waiters: [Waiter] = []
  private var nextWaiterId: UInt64 = 0
  private var closed = false

  public init(discard: @escaping (Element) -> Void) {
    self.discard = discard
  }

  public func push(_ element: Element) {
    lock.lock()
    if closed {
      lock.unlock()
      discard(element)
      return
    }
    if !waiters.isEmpty {
      let w = waiters.removeFirst()
      lock.unlock()
      w.cont.resume(returning: element)
      return
    }
    pending.append(element)
    lock.unlock()
  }

  /// Waits for the next element, or nil after `timeout` / `close()`.
  public func next(timeout: TimeInterval) async -> Element? {
    await withCheckedContinuation { (cont: CheckedContinuation<Element?, Never>) in
      lock.lock()
      if !pending.isEmpty {
        let e = pending.removeFirst()
        lock.unlock()
        cont.resume(returning: e)
        return
      }
      if closed {
        lock.unlock()
        cont.resume(returning: nil)
        return
      }
      nextWaiterId &+= 1
      let id = nextWaiterId
      waiters.append(Waiter(id: id, cont: cont))
      lock.unlock()
      // Expire exactly this waiter: a timer left over from an earlier, already satisfied `next()`
      // must never cut a later wait short.
      DispatchQueue.global().asyncAfter(deadline: .now() + max(0, timeout)) { [weak self] in
        self?.expire(id)
      }
    }
  }

  private func expire(_ id: UInt64) {
    lock.lock()
    guard let idx = waiters.firstIndex(where: { $0.id == id }) else {
      lock.unlock()
      return
    }
    let w = waiters.remove(at: idx)
    lock.unlock()
    w.cont.resume(returning: nil)
  }

  public func close() {
    lock.lock()
    closed = true
    let ws = waiters
    let ps = pending
    waiters.removeAll()
    pending.removeAll()
    lock.unlock()
    ws.forEach { $0.cont.resume(returning: nil) }
    ps.forEach(discard)
  }
}

/// Queue of raw accepted (not yet started) connections.
public typealias ConnectionInbox = HandoffInbox<NWConnection>

/// Queue of accepted connections that are already started and `.ready`. FTP passive data listeners
/// use it: each accepted connection must be started immediately (see
/// `FtpSession.acceptPassiveData`), not when the transfer command arrives.
public typealias ReadyStreamInbox = HandoffInbox<ByteStream>

extension HandoffInbox where Element == NWConnection {
  public convenience init() { self.init(discard: { $0.cancel() }) }
}

extension HandoffInbox where Element == ByteStream {
  public convenience init() { self.init(discard: { $0.close() }) }
}
