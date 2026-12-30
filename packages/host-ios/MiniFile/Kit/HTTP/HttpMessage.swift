import Foundation

// MARK: - Errors

/// Protocol-level failures while parsing an HTTP/1.x message.
public enum HttpError: Error, Equatable, LocalizedError {
  case badRequest(String)
  case headerTooLarge
  case uriTooLong
  case lengthRequired
  case payloadTooLarge
  case notImplemented(String)
  case closed

  /// Status code the server answers with when this error escapes a handler.
  public var status: Int {
    switch self {
    case .badRequest: return 400
    case .headerTooLarge: return 431
    case .uriTooLong: return 414
    case .lengthRequired: return 411
    case .payloadTooLarge: return 413
    case .notImplemented: return 501
    case .closed: return 400
    }
  }

  public var errorDescription: String? {
    switch self {
    case .badRequest(let m): return m
    case .headerTooLarge: return "Request header fields too large"
    case .uriTooLong: return "Request URI too long"
    case .lengthRequired: return "Content-Length required"
    case .payloadTooLarge: return "Payload too large"
    case .notImplemented(let m): return "Not implemented: \(m)"
    case .closed: return "Connection closed"
    }
  }
}

/// Parser limits (defensive caps against slowloris / memory exhaustion).
public struct HttpLimits: Sendable {
  public var maxRequestLine = 8 * 1024
  public var maxHeaderLine = 8 * 1024
  public var maxHeaderCount = 100
  public var maxHeaderBytes = 64 * 1024
  public var maxChunkLine = 4 * 1024
  public init() {}
}

// MARK: - Headers

public struct HttpHeaderField: Sendable, Equatable {
  public var name: String
  public var value: String
  public init(_ name: String, _ value: String) {
    self.name = name
    self.value = value
  }
}

/// Ordered, case-insensitive header list.
public struct HttpHeaders: Sendable, Sequence, ExpressibleByDictionaryLiteral {
  public private(set) var fields: [HttpHeaderField] = []

  public init() {}
  public init(_ dict: [String: String]) {
    for (k, v) in dict.sorted(by: { $0.key < $1.key }) { fields.append(HttpHeaderField(k, v)) }
  }
  public init(dictionaryLiteral elements: (String, String)...) {
    for (k, v) in elements { fields.append(HttpHeaderField(k, v)) }
  }

  public func makeIterator() -> IndexingIterator<[HttpHeaderField]> { fields.makeIterator() }

  /// First value for `name` (case-insensitive).
  public subscript(_ name: String) -> String? {
    get {
      let l = name.lowercased()
      return fields.first(where: { $0.name.lowercased() == l })?.value
    }
    set {
      remove(name)
      if let v = newValue { fields.append(HttpHeaderField(name, v)) }
    }
  }

  public func values(_ name: String) -> [String] {
    let l = name.lowercased()
    return fields.filter { $0.name.lowercased() == l }.map(\.value)
  }

  public func contains(_ name: String) -> Bool { self[name] != nil }

  public mutating func add(_ name: String, _ value: String) {
    fields.append(HttpHeaderField(name, value))
  }

  public mutating func remove(_ name: String) {
    let l = name.lowercased()
    fields.removeAll { $0.name.lowercased() == l }
  }

  /// Comma-separated tokens of a list header, lowercased and trimmed.
  public func tokens(_ name: String) -> [String] {
    values(name).flatMap { $0.split(separator: ",") }.map {
      $0.trimmingCharacters(in: .whitespaces).lowercased()
    }.filter { !$0.isEmpty }
  }
}

// MARK: - Percent / query decoding

public struct HttpQueryItem: Sendable, Equatable {
  public var name: String
  public var value: String
  public init(_ name: String, _ value: String) {
    self.name = name
    self.value = value
  }
}

public enum HttpPercent {
  /// Strict RFC 3986 percent-decoding. Returns nil for malformed escapes or invalid UTF-8.
  /// `plusAsSpace` applies `application/x-www-form-urlencoded` semantics.
  public static func decode(_ s: String, plusAsSpace: Bool = false) -> String? {
    if !s.contains("%") && !(plusAsSpace && s.contains("+")) { return s }
    var bytes: [UInt8] = []
    bytes.reserveCapacity(s.utf8.count)
    var it = Array(s.utf8)[...]
    while let b = it.popFirst() {
      if b == UInt8(ascii: "%") {
        guard let h = it.popFirst(), let l = it.popFirst(), let hv = hexVal(h), let lv = hexVal(l)
        else { return nil }
        bytes.append(hv << 4 | lv)
      } else if plusAsSpace && b == UInt8(ascii: "+") {
        bytes.append(0x20)
      } else {
        bytes.append(b)
      }
    }
    return String(bytes: bytes, encoding: .utf8)
  }

  static func hexVal(_ c: UInt8) -> UInt8? {
    switch c {
    case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
    case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
    case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
    default: return nil
    }
  }

  private static let unreserved: CharacterSet = {
    var cs = CharacterSet()
    cs.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    return cs
  }()

  /// Encodes everything except RFC 3986 unreserved characters (`%20` for space).
  public static func encodeComponent(_ s: String) -> String {
    s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s
  }

  /// Like `encodeComponent` but keeps `/` (for readable path query values).
  public static func encodePath(_ s: String) -> String {
    var cs = unreserved
    cs.insert("/")
    return s.addingPercentEncoding(withAllowedCharacters: cs) ?? s
  }

  /// Parses `a=1&b=%20x` into decoded items. Throws on malformed encodings.
  public static func parseQuery(_ raw: String) throws -> [HttpQueryItem] {
    var out: [HttpQueryItem] = []
    if raw.isEmpty { return out }
    for pair in raw.split(separator: "&", omittingEmptySubsequences: true) {
      let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard let name = decode(String(parts[0]), plusAsSpace: true),
        let value = decode(parts.count > 1 ? String(parts[1]) : "", plusAsSpace: true)
      else { throw HttpError.badRequest("Malformed percent-encoding in query") }
      out.append(HttpQueryItem(name, value))
    }
    return out
  }
}

// MARK: - Request

public struct HttpRequest: Sendable {
  public var method: String
  /// Raw request-target as received.
  public var target: String
  /// Percent-decoded URI path (always starts with `/`).
  public var path: String
  public var rawQuery: String
  public var queryItems: [HttpQueryItem]
  public var version: String
  public var headers: HttpHeaders
  public var remoteAddress: String

  /// Builds a request from its parts; used by the socket parser and directly by tests.
  public init(
    method: String, target: String, version: String = "HTTP/1.1", headers: HttpHeaders = [:],
    remoteAddress: String = "127.0.0.1"
  ) throws {
    self.method = method.uppercased()
    self.target = target
    self.version = version
    self.headers = headers
    self.remoteAddress = remoteAddress
    var t = target
    if let schemeRange = t.range(of: "://"), t.lowercased().hasPrefix("http") {
      // absolute-form: strip scheme + authority
      let afterScheme = t[schemeRange.upperBound...]
      if let slash = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" }) {
        t = String(afterScheme[slash...])
        if t.hasPrefix("?") { t = "/" + t }
      } else {
        t = "/"
      }
    }
    if t == "*" { t = "/" }
    guard t.hasPrefix("/") else { throw HttpError.badRequest("Invalid request target") }
    if let frag = t.firstIndex(of: "#") { t = String(t[..<frag]) }
    let rawPath: String
    if let q = t.firstIndex(of: "?") {
      rawPath = String(t[..<q])
      rawQuery = String(t[t.index(after: q)...])
    } else {
      rawPath = t
      rawQuery = ""
    }
    guard let decodedPath = HttpPercent.decode(rawPath) else {
      throw HttpError.badRequest("Malformed percent-encoding in path")
    }
    if decodedPath.contains("\0") { throw HttpError.badRequest("NUL in request path") }
    let segs = decodedPath.replacingOccurrences(of: "\\", with: "/").split(separator: "/")
    if segs.contains("..") { throw HttpError.badRequest("Path traversal in request URI") }
    path = decodedPath
    queryItems = try HttpPercent.parseQuery(rawQuery)
  }

  public func query(_ name: String) -> String? {
    queryItems.first(where: { $0.name == name })?.value
  }
  public func queryAll(_ name: String) -> [String] {
    queryItems.filter { $0.name == name }.map(\.value)
  }

  public var isHTTP11: Bool { version.uppercased() != "HTTP/1.0" }

  /// Persistent-connection semantics per RFC 9112 §9.3.
  public var keepAlive: Bool {
    let conn = headers.tokens("Connection")
    if conn.contains("close") { return false }
    return isHTTP11 || conn.contains("keep-alive")
  }

  public var expectsContinue: Bool {
    headers["Expect"]?.lowercased().trimmingCharacters(in: .whitespaces) == "100-continue"
  }

  public var contentType: String { headers["Content-Type"] ?? "" }
}

// MARK: - Buffered input

/// Pull-based raw byte source (an `NWConnection` stream, or in-memory data for tests).
public typealias HttpByteSource = @Sendable (_ max: Int) async throws -> Data

/// Small buffered reader shared by request-head parsing and body decoding.
public final class HttpInput: @unchecked Sendable {
  private let source: HttpByteSource
  private var buf: [UInt8] = []
  private var pos = 0
  private var eof = false

  public init(source: @escaping HttpByteSource) { self.source = source }

  /// In-memory input (tests).
  public convenience init(data: Data, chunkSize: Int = 64 * 1024) {
    let stream = DataReadStream(data)
    self.init(source: { max in try await stream.read(maxLength: min(max, chunkSize)) })
  }

  public var buffered: Int { buf.count - pos }

  @discardableResult
  private func fill(_ want: Int = 64 * 1024) async throws -> Bool {
    if eof { return false }
    if pos >= buf.count {
      buf.removeAll(keepingCapacity: true)
      pos = 0
    } else if pos > 0 && (pos >= 16 * 1024 || pos >= buf.count / 2) {
      buf.removeFirst(pos)
      pos = 0
    }
    let d = try await source(max(want, 16 * 1024))
    if d.isEmpty {
      eof = true
      return false
    }
    buf.append(contentsOf: d)
    return true
  }

  /// Reads one LF / CRLF terminated line. Nil at EOF with nothing buffered.
  public func readLine(limit: Int, onOverflow: HttpError = .headerTooLarge) async throws -> String?
  {
    var scanFrom = pos
    while true {
      if let nl = buf[scanFrom...].firstIndex(of: 0x0A) {
        var end = nl
        if end > pos && buf[end - 1] == 0x0D { end -= 1 }
        if end - pos > limit { throw onOverflow }
        let line = String(decoding: buf[pos..<end], as: UTF8.self)
        pos = nl + 1
        if pos >= buf.count {
          buf.removeAll(keepingCapacity: true)
          pos = 0
        }
        return line
      }
      if buf.count - pos > limit { throw onOverflow }
      scanFrom = buf.count
      let before = pos
      if !(try await fill()) {
        if buf.count - pos == 0 { return nil }
        throw HttpError.closed
      }
      scanFrom -= (before - pos)  // compaction shifted indices
    }
  }

  /// Up to `max` bytes; empty at EOF.
  public func read(max: Int) async throws -> Data {
    if max <= 0 { return Data() }
    if buf.count - pos == 0 {
      if !buf.isEmpty {
        buf.removeAll(keepingCapacity: false)
        pos = 0
      }
      if eof { return Data() }
      let d = try await source(Swift.max(max, 16 * 1024))
      if d.isEmpty {
        eof = true
        return Data()
      }
      if d.count <= max { return d }
      buf = Array(d.dropFirst(max))
      pos = 0
      return Data(d.prefix(max))
    }
    let n = min(max, buf.count - pos)
    let out = Data(buf[pos..<(pos + n)])
    pos += n
    if pos >= buf.count {
      buf.removeAll(keepingCapacity: false)
      pos = 0
    }
    return out
  }

  /// Ensures at least `count` bytes are buffered (fewer only at EOF); returns the count.
  public func ensure(_ count: Int) async throws -> Int {
    while buf.count - pos < count {
      if !(try await fill(count - (buf.count - pos))) { break }
    }
    return buf.count - pos
  }

  /// Read-only view of the buffered bytes (valid until the next read).
  func withBuffered<T>(_ body: (UnsafeBufferPointer<UInt8>) throws -> T) rethrows -> T {
    try buf.withUnsafeBufferPointer { p in
      try body(UnsafeBufferPointer(rebasing: p[pos..<buf.count]))
    }
  }

  /// Consumes `n` buffered bytes and returns them.
  func take(_ n: Int) -> Data {
    let k = min(n, buf.count - pos)
    let out = Data(buf[pos..<(pos + k)])
    pos += k
    if pos >= buf.count {
      buf.removeAll(keepingCapacity: true)
      pos = 0
    }
    return out
  }

  func skip(_ n: Int) {
    pos += min(n, buf.count - pos)
    if pos >= buf.count {
      buf.removeAll(keepingCapacity: true)
      pos = 0
    }
  }
}

// MARK: - Request head parser

public enum HttpRequestParser {
  static let tokenChars: Set<UInt8> = Set(
    Array("!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ".utf8))

  /// Reads a request line + headers. Returns nil on clean EOF before any byte.
  public static func readHead(
    from input: HttpInput, remoteAddress: String, limits: HttpLimits = HttpLimits()
  ) async throws -> HttpRequest? {
    var line: String?
    // RFC 9112 §2.2: ignore at least one empty line before the request-line.
    var empties = 0
    repeat {
      line = try await input.readLine(limit: limits.maxRequestLine, onOverflow: .uriTooLong)
      guard let l = line else { return nil }
      if !l.isEmpty { break }
      empties += 1
    } while empties < 8
    guard let requestLine = line, !requestLine.isEmpty else {
      throw HttpError.badRequest("Empty request")
    }
    var lines: [String] = []
    var total = 0
    while true {
      guard let h = try await input.readLine(limit: limits.maxHeaderLine) else {
        throw HttpError.closed
      }
      if h.isEmpty { break }
      total += h.utf8.count
      if lines.count >= limits.maxHeaderCount || total > limits.maxHeaderBytes {
        throw HttpError.headerTooLarge
      }
      lines.append(h)
    }
    return try parseHead(requestLine: requestLine, headerLines: lines, remoteAddress: remoteAddress)
  }

  public static func parseHead(requestLine: String, headerLines: [String], remoteAddress: String)
    throws -> HttpRequest
  {
    let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
    guard parts.count == 3 else { throw HttpError.badRequest("Malformed request line") }
    let method = String(parts[0])
    let target = String(parts[1])
    let version = String(parts[2]).uppercased()
    guard !method.isEmpty, method.utf8.allSatisfy({ tokenChars.contains($0) }) else {
      throw HttpError.badRequest("Invalid method")
    }
    guard version == "HTTP/1.1" || version == "HTTP/1.0" else {
      throw HttpError.notImplemented("HTTP version \(version)")
    }
    var headers = HttpHeaders()
    for h in headerLines {
      if h.first == " " || h.first == "\t" { throw HttpError.badRequest("Obsolete line folding") }
      guard let colon = h.firstIndex(of: ":") else {
        throw HttpError.badRequest("Malformed header")
      }
      let name = String(h[..<colon])
      guard !name.isEmpty, name.utf8.allSatisfy({ tokenChars.contains($0) }) else {
        throw HttpError.badRequest("Invalid header name")
      }
      let value = h[h.index(after: colon)...].trimmingCharacters(
        in: CharacterSet(charactersIn: " \t"))
      if value.contains("\0") || value.contains("\r") {
        throw HttpError.badRequest("Invalid header value")
      }
      headers.add(name, value)
    }
    if version == "HTTP/1.1" && headers["Host"] == nil {
      // Tolerated (many embedded clients omit it); nothing routes on Host.
    }
    return try HttpRequest(
      method: method, target: target, version: version, headers: headers,
      remoteAddress: remoteAddress)
  }
}

// MARK: - Request body

/// Streaming request body decoder (Content-Length or chunked). Conforms to `VfsReadStream`
/// so it can be passed straight into `VirtualFileSystem.writeFile`. Sends
/// `100 Continue` lazily on the first read when the client asked for it.
public final class HttpRequestBody: VfsReadStream, @unchecked Sendable {
  public enum Framing: Equatable, Sendable {
    case none
    case length(Int64)
    case chunked
  }

  public let framing: Framing
  private let input: HttpInput
  private let limits: HttpLimits
  private let lock = NSLock()
  private var continueSender: (@Sendable () async throws -> Void)?
  private var remaining: Int64 = 0
  private var chunkLeft: Int64 = 0
  private var done = false
  public private(set) var continueSent = false
  public private(set) var bytesRead: Int64 = 0

  public init(
    framing: Framing, input: HttpInput, limits: HttpLimits = HttpLimits(),
    continueSender: (@Sendable () async throws -> Void)? = nil
  ) {
    self.framing = framing
    self.input = input
    self.limits = limits
    self.continueSender = continueSender
    switch framing {
    case .none: done = true
    case .length(let n):
      remaining = n
      done = n == 0
    case .chunked: break
    }
  }

  /// In-memory body for socket-free tests. When `chunked` is true, `data` must already be
  /// chunk-encoded.
  public convenience init(data: Data, chunked: Bool = false) {
    self.init(
      framing: chunked ? .chunked : (data.isEmpty ? .none : .length(Int64(data.count))),
      input: HttpInput(data: data))
  }

  public static var empty: HttpRequestBody { HttpRequestBody(data: Data()) }

  /// Determines framing from headers (RFC 9112 §6.3), rejecting smuggling-prone combos.
  public static func framing(for req: HttpRequest) throws -> Framing {
    let te = req.headers.tokens("Transfer-Encoding")
    let cls = req.headers.values("Content-Length")
    if !te.isEmpty {
      if !cls.isEmpty { throw HttpError.badRequest("Both Transfer-Encoding and Content-Length") }
      guard te.last == "chunked" else { throw HttpError.notImplemented("Transfer-Encoding \(te)") }
      if te.dropLast().contains(where: { $0 != "identity" }) {
        throw HttpError.notImplemented("Transfer-Encoding \(te)")
      }
      return .chunked
    }
    if cls.isEmpty { return .none }
    let distinct = Set(
      cls.flatMap { $0.split(separator: ",") }.map { $0.trimmingCharacters(in: .whitespaces) })
    guard distinct.count == 1, let v = distinct.first, !v.isEmpty,
      v.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), v.count <= 18, let n = Int64(v)
    else { throw HttpError.badRequest("Invalid Content-Length") }
    return n == 0 ? .none : .length(n)
  }

  /// Declared length (nil for chunked).
  public var contentLength: Int64? {
    switch framing {
    case .none: return 0
    case .length(let n): return n
    case .chunked: return nil
    }
  }

  public var isComplete: Bool {
    lock.lock()
    defer { lock.unlock() }
    return done
  }

  /// True when the client is still waiting for `100 Continue` (body never requested).
  public var awaitingContinue: Bool {
    lock.lock()
    defer { lock.unlock() }
    return continueSender != nil && !continueSent && !done
  }

  private func takeContinueSender() -> (@Sendable () async throws -> Void)? {
    lock.withLock {
      let sender = continueSent ? nil : continueSender
      continueSent = true
      return sender
    }
  }

  private func sendContinueIfNeeded() async throws {
    if let s = takeContinueSender() { try await s() }
  }

  public func read(maxLength: Int) async throws -> Data {
    if isComplete { return Data() }
    try await sendContinueIfNeeded()
    switch framing {
    case .none:
      return Data()
    case .length:
      let want = Int(min(Int64(maxLength), remaining))
      let d = try await input.read(max: want)
      if d.isEmpty { throw HttpError.badRequest("Body truncated (\(remaining) bytes missing)") }
      remaining -= Int64(d.count)
      bytesRead += Int64(d.count)
      if remaining == 0 { markDone() }
      return d
    case .chunked:
      while chunkLeft == 0 {
        guard let line = try await input.readLine(limit: limits.maxChunkLine) else {
          throw HttpError.badRequest("Chunked body truncated")
        }
        let sizeStr =
          line.split(separator: ";", maxSplits: 1).first.map {
            $0.trimmingCharacters(in: .whitespaces)
          } ?? ""
        guard !sizeStr.isEmpty, sizeStr.count <= 15, let size = Int64(sizeStr, radix: 16), size >= 0
        else { throw HttpError.badRequest("Invalid chunk size") }
        if size == 0 {
          // Trailer section until empty line.
          var trailers = 0
          while let t = try await input.readLine(limit: limits.maxHeaderLine), !t.isEmpty {
            trailers += 1
            if trailers > limits.maxHeaderCount { throw HttpError.headerTooLarge }
          }
          markDone()
          return Data()
        }
        chunkLeft = size
      }
      let d = try await input.read(max: Int(min(Int64(maxLength), chunkLeft)))
      if d.isEmpty { throw HttpError.badRequest("Chunked body truncated") }
      chunkLeft -= Int64(d.count)
      bytesRead += Int64(d.count)
      if chunkLeft == 0 {
        guard let crlf = try await input.readLine(limit: 2), crlf.isEmpty else {
          throw HttpError.badRequest("Missing CRLF after chunk")
        }
      }
      return d
    }
  }

  private func markDone() {
    lock.lock()
    done = true
    lock.unlock()
  }

  /// The connection outlives the body; closing is a no-op.
  public func close() async {}

  /// Reads the whole body into memory, failing with 413 beyond `limit`.
  public func readData(limit: Int = 1024 * 1024) async throws -> Data {
    if let n = contentLength, n > Int64(limit) { throw HttpError.payloadTooLarge }
    var out = Data()
    while true {
      let d = try await read(maxLength: 64 * 1024)
      if d.isEmpty { break }
      out.append(d)
      if out.count > limit { throw HttpError.payloadTooLarge }
    }
    return out
  }

  /// Discards the rest of the body. Returns false if more than `limit` bytes remain (the
  /// caller should then close the connection instead).
  public func drain(limit: Int64 = 4 * 1024 * 1024) async -> Bool {
    if isComplete { return true }
    if case .length(let n) = framing, n - bytesRead > limit { return false }
    var budget = limit
    do {
      while budget > 0 {
        let d = try await read(maxLength: 64 * 1024)
        if d.isEmpty { return true }
        budget -= Int64(d.count)
      }
    } catch {
      return false
    }
    return isComplete
  }
}

// MARK: - Response

public typealias HttpBodySink = @Sendable (Data) async throws -> Void

public struct HttpResponse: Sendable {
  public enum Body: Sendable {
    case empty
    case data(Data)
    /// Exactly `length` bytes from `stream` (closed after writing).
    case stream(VfsReadStream, length: Int64)
    /// Unknown-length producer (chunked on HTTP/1.1, close-delimited on 1.0).
    case writer(@Sendable (_ sink: @escaping HttpBodySink) async throws -> Void)
  }

  public var status: Int
  public var reason: String
  public var headers: HttpHeaders
  public var body: Body
  /// Forces `Connection: close` after this response.
  public var closeConnection = false

  public init(status: Int, reason: String? = nil, headers: HttpHeaders = [:], body: Body = .empty) {
    self.status = status
    self.reason = reason ?? HttpStatus.reason(status)
    self.headers = headers
    self.body = body
  }

  public static func data(
    _ data: Data, status: Int = 200, contentType: String, headers: HttpHeaders = [:]
  ) -> HttpResponse {
    var h = headers
    h["Content-Type"] = contentType
    return HttpResponse(status: status, headers: h, body: .data(data))
  }

  public static func json(_ object: [String: Any], status: Int = 200) -> HttpResponse {
    let data =
      (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
      ?? Data("{}".utf8)
    var r = HttpResponse.data(data, status: status, contentType: "application/json; charset=utf-8")
    r.headers["Cache-Control"] = "no-store"
    return r
  }

  public static func text(_ s: String, status: Int = 200) -> HttpResponse {
    .data(Data(s.utf8), status: status, contentType: "text/plain; charset=utf-8")
  }

  public static func html(_ s: String, status: Int = 200) -> HttpResponse {
    var r = HttpResponse.data(Data(s.utf8), status: status, contentType: "text/html; charset=utf-8")
    r.headers["Cache-Control"] = "no-store"
    return r
  }

  /// Android-compatible JSON error body: `{"ok":false,"error":"..."}` (+ optional `code`).
  public static func error(_ status: Int, _ message: String, code: String? = nil) -> HttpResponse {
    var obj: [String: Any] = ["ok": false, "error": message]
    if let c = code { obj["code"] = c }
    return json(obj, status: status)
  }

  /// Collects the body (tests / small responses).
  public func bodyData(limit: Int = 256 * 1024 * 1024) async throws -> Data {
    switch body {
    case .empty: return Data()
    case .data(let d): return d
    case .stream(let s, let length):
      var out = Data()
      var left = length
      do {
        while left > 0 {
          try Task.checkCancellation()
          let d = try await s.read(maxLength: Int(min(left, 256 * 1024)))
          if d.isEmpty { break }
          out.append(d)
          left -= Int64(d.count)
          if out.count > limit { throw HttpError.payloadTooLarge }
        }
        await s.close()
        return out
      } catch {
        await s.close()
        throw error
      }
    case .writer(let produce):
      let box = DataBox()
      try await produce { chunk in try box.append(chunk, limit: limit) }
      return box.data
    }
  }

  /// Parsed JSON body (tests).
  public func jsonBody() async throws -> [String: Any] {
    let d = try await bodyData()
    return (try JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
  }
}

final class DataBox: @unchecked Sendable {
  private let lock = NSLock()
  private var storage = Data()
  func append(_ d: Data, limit: Int = .max) throws {
    lock.lock()
    defer { lock.unlock() }
    storage.append(d)
    if storage.count > limit { throw HttpError.payloadTooLarge }
  }
  var data: Data {
    lock.lock()
    defer { lock.unlock() }
    return storage
  }
}

public enum HttpStatus {
  public static func reason(_ code: Int) -> String {
    switch code {
    case 100: return "Continue"
    case 200: return "OK"
    case 201: return "Created"
    case 204: return "No Content"
    case 206: return "Partial Content"
    case 301: return "Moved Permanently"
    case 302: return "Found"
    case 304: return "Not Modified"
    case 400: return "Bad Request"
    case 401: return "Unauthorized"
    case 403: return "Forbidden"
    case 404: return "Not Found"
    case 405: return "Method Not Allowed"
    case 408: return "Request Timeout"
    case 409: return "Conflict"
    case 410: return "Gone"
    case 411: return "Length Required"
    case 412: return "Precondition Failed"
    case 413: return "Payload Too Large"
    case 414: return "URI Too Long"
    case 416: return "Range Not Satisfiable"
    case 417: return "Expectation Failed"
    case 421: return "Misdirected Request"
    case 429: return "Too Many Requests"
    case 431: return "Request Header Fields Too Large"
    case 500: return "Internal Server Error"
    case 501: return "Not Implemented"
    case 502: return "Bad Gateway"
    case 503: return "Service Unavailable"
    case 505: return "HTTP Version Not Supported"
    case 507: return "Insufficient Storage"
    default: return "Status \(code)"
    }
  }
}

// MARK: - Response writer

public enum HttpResponseWriter {
  public static let serverName = "MiniFile-iOS"

  /// Serializes `response` to `sink`. Returns whether the connection may be reused.
  @discardableResult
  public static func write(
    _ response: HttpResponse, to sink: @escaping HttpBodySink, headOnly: Bool = false,
    http11: Bool = true, keepAlive: Bool = true
  ) async throws -> Bool {
    var headers = response.headers
    var keep = keepAlive && !response.closeConnection
    let bodyless =
      headOnly || response.status == 204 || response.status == 304
      || (100..<200).contains(response.status)
    var chunked = false
    switch response.body {
    case .empty:
      if headers["Content-Length"] == nil && response.status != 204 && response.status != 304 {
        headers["Content-Length"] = "0"
      }
    case .data(let d):
      headers["Content-Length"] = String(d.count)
    case .stream(_, let length):
      headers["Content-Length"] = String(length)
    case .writer:
      headers.remove("Content-Length")
      if http11 {
        if !headOnly {
          headers["Transfer-Encoding"] = "chunked"
          chunked = true
        }
      } else {
        keep = false
      }
    }
    if headers["Date"] == nil { headers["Date"] = HttpDate.format(Date()) }
    if headers["Server"] == nil { headers["Server"] = serverName }
    headers["Connection"] = keep ? "keep-alive" : "close"
    var head = "\(http11 ? "HTTP/1.1" : "HTTP/1.0") \(response.status) \(response.reason)\r\n"
    for f in headers { head += "\(f.name): \(f.value)\r\n" }
    head += "\r\n"

    switch response.body {
    case .empty:
      try await sink(Data(head.utf8))
    case .data(let d):
      var out = Data(head.utf8)
      if !bodyless { out.append(d) }
      try await sink(out)
    case .stream(let s, let length):
      do {
        try await sink(Data(head.utf8))
        var left = bodyless ? 0 : length
        while left > 0 {
          let d = try await s.read(maxLength: Int(min(left, 256 * 1024)))
          if d.isEmpty { throw HttpError.closed }  // source shorter than advertised
          try await sink(d)
          left -= Int64(d.count)
        }
      } catch {
        await s.close()
        throw error
      }
      await s.close()
    case .writer(let produce):
      try await sink(Data(head.utf8))
      if bodyless { break }
      if chunked {
        let cw = ChunkedSink(sink)
        try await produce { d in try await cw.write(d) }
        try await cw.finish()
      } else {
        try await produce(sink)
      }
    }
    return keep
  }
}

/// Coalesces small writes into ~64 KB chunks with chunked transfer framing.
final class ChunkedSink: @unchecked Sendable {
  private let sink: HttpBodySink
  private var pending = Data()
  private let threshold = 64 * 1024

  init(_ sink: @escaping HttpBodySink) { self.sink = sink }

  func write(_ d: Data) async throws {
    pending.append(d)
    if pending.count >= threshold { try await flush() }
  }

  private func flush() async throws {
    if pending.isEmpty { return }
    var out = Data(String(pending.count, radix: 16).utf8)
    out.append(contentsOf: [0x0D, 0x0A])
    out.append(pending)
    out.append(contentsOf: [0x0D, 0x0A])
    pending = Data()
    try await sink(out)
  }

  func finish() async throws {
    try await flush()
    try await sink(Data("0\r\n\r\n".utf8))
  }
}

// MARK: - Dates

public enum HttpDate {
  private static func makeFormatter(_ format: String) -> DateFormatter {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "GMT")
    f.dateFormat = format
    return f
  }
  private static let imf = makeFormatter("EEE, dd MMM yyyy HH:mm:ss 'GMT'")
  private static let rfc850 = makeFormatter("EEEE, dd-MMM-yy HH:mm:ss 'GMT'")
  private static let asctime = makeFormatter("EEE MMM d HH:mm:ss yyyy")
  private static let lock = NSLock()

  public static func format(_ date: Date) -> String {
    lock.lock()
    defer { lock.unlock() }
    return imf.string(from: date)
  }

  public static func parse(_ s: String) -> Date? {
    let t = s.trimmingCharacters(in: .whitespaces)
    lock.lock()
    defer { lock.unlock() }
    return imf.date(from: t) ?? rfc850.date(from: t) ?? asctime.date(from: t)
  }
}

// MARK: - Range

/// Single byte range request (`Range: bytes=...`), RFC 9110 §14.
public enum HttpRange: Equatable, Sendable {
  /// No (usable) Range header: serve the full representation with 200.
  case full
  /// Inclusive byte range `start...end`.
  case partial(start: Int64, end: Int64)
  /// Syntactically valid but unsatisfiable: 416 with `Content-Range: bytes */size`.
  case unsatisfiable

  /// Parses a Range header against a representation of `size` bytes. Multi-range requests
  /// are coalesced when they overlap/abut, otherwise only served as full (permitted by RFC).
  public static func parse(_ header: String?, size: Int64) -> HttpRange {
    guard let raw = header?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return .full }
    guard raw.lowercased().hasPrefix("bytes=") else { return .full }
    let specs = raw.dropFirst(6).split(separator: ",").map {
      $0.trimmingCharacters(in: .whitespaces)
    }.filter { !$0.isEmpty }
    if specs.isEmpty { return .full }
    var ranges: [(Int64, Int64)] = []
    var anyValidSyntax = false
    for spec in specs {
      guard let dash = spec.firstIndex(of: "-") else { return .full }
      let a = spec[..<dash].trimmingCharacters(in: .whitespaces)
      let b = spec[spec.index(after: dash)...].trimmingCharacters(in: .whitespaces)
      func num(_ s: String) -> Int64? {
        guard !s.isEmpty, s.count <= 18, s.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
          return nil
        }
        return Int64(s)
      }
      if a.isEmpty {
        guard let suffix = num(b) else { return .full }
        anyValidSyntax = true
        if suffix == 0 || size == 0 { continue }
        ranges.append((max(0, size - suffix), size - 1))
      } else {
        guard let start = num(a) else { return .full }
        var end = size - 1
        if !b.isEmpty {
          guard let e = num(b), e >= start else { return .full }
          end = min(e, size - 1)
        }
        anyValidSyntax = true
        if start >= size { continue }
        ranges.append((start, end))
      }
    }
    if ranges.isEmpty { return anyValidSyntax ? .unsatisfiable : .full }
    ranges.sort { $0.0 < $1.0 }
    var merged = ranges[0]
    for r in ranges.dropFirst() {
      if r.0 <= merged.1 + 1 {
        merged.1 = max(merged.1, r.1)
      } else {
        return .full
      }
    }
    return .partial(start: merged.0, end: merged.1)
  }
}

// MARK: - Multipart

/// One part of a `multipart/form-data` body.
public struct MultipartPartHeader: Sendable {
  public var headers: HttpHeaders
  public var name: String?
  public var filename: String?
  public var contentType: String?
}

/// Streaming `multipart/form-data` reader: never buffers a whole part in memory.
public final class MultipartReader: @unchecked Sendable {
  private let body: VfsReadStream
  private let input: HttpInput
  private let delimiter: [UInt8]  // "\r\n--" + boundary
  private var started = false
  private var inPart = false
  private var finished = false
  private let maxPartHeaderBytes = 16 * 1024

  public init(body: VfsReadStream, boundary: String) {
    self.body = body
    // Prefix CRLF so the very first boundary matches the same delimiter pattern.
    let src = PrefixedSource(prefix: Data([0x0D, 0x0A]), base: body)
    self.input = HttpInput(source: { max in try await src.read(max) })
    self.delimiter = Array("\r\n--\(boundary)".utf8)
  }

  /// Extracts the boundary parameter from a Content-Type header.
  public static func boundary(from contentType: String) -> String? {
    guard contentType.lowercased().hasPrefix("multipart/") else { return nil }
    for param in contentType.split(separator: ";").dropFirst() {
      let kv = param.split(separator: "=", maxSplits: 1)
      guard kv.count == 2, kv[0].trimmingCharacters(in: .whitespaces).lowercased() == "boundary"
      else { continue }
      var v = kv[1].trimmingCharacters(in: .whitespaces)
      if v.hasPrefix("\""), v.hasSuffix("\""), v.count >= 2 { v = String(v.dropFirst().dropLast()) }
      guard !v.isEmpty, v.utf8.count <= 70 else { return nil }
      return v
    }
    return nil
  }

  /// Finds the delimiter in the buffered bytes; returns its offset.
  private func findDelimiter() -> Int? {
    let pat = delimiter
    return input.withBuffered { buf -> Int? in
      guard buf.count >= pat.count, let base = buf.baseAddress else { return nil }
      return pat.withUnsafeBufferPointer { p -> Int? in
        let first = p[0]
        var i = 0
        let last = buf.count - pat.count
        while i <= last {
          guard let hit = memchr(base + i, Int32(first), last - i + 1) else { return nil }
          let off = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(hit))
          if memcmp(base + off, p.baseAddress!, pat.count) == 0 { return off }
          i = off + 1
        }
        return nil
      }
    }
  }

  /// Reads bytes of the current part; empty at the end of the part.
  public func readPartBody(maxLength: Int) async throws -> Data {
    guard inPart else { return Data() }
    let want = maxLength + delimiter.count
    while true {
      if let idx = findDelimiter() {
        if idx == 0 {
          input.skip(delimiter.count)
          inPart = false
          try await afterDelimiter()
          return Data()
        }
        return input.take(min(idx, maxLength))
      }
      let avail = input.buffered
      if avail >= want {
        return input.take(min(maxLength, avail - (delimiter.count - 1)))
      }
      let got = try await input.ensure(want)
      if got == avail {  // EOF without closing delimiter
        throw HttpError.badRequest("Multipart body truncated")
      }
    }
  }

  /// After a delimiter: `--` = end of body, otherwise optional whitespace + CRLF.
  private func afterDelimiter() async throws {
    let n = try await input.ensure(2)
    if n >= 2 {
      let two = input.take(2)
      if two == Data("--".utf8) {
        finished = true
        // Discard epilogue.
        while !(try await body.read(maxLength: 64 * 1024)).isEmpty {}
        return
      }
      if two == Data("\r\n".utf8) { return }
      // Transport padding (LWSP) before CRLF.
      guard let rest = try await input.readLine(limit: 256),
        (String(decoding: two, as: UTF8.self) + rest).trimmingCharacters(in: .whitespaces).isEmpty
      else { throw HttpError.badRequest("Malformed multipart delimiter") }
      return
    }
    throw HttpError.badRequest("Multipart body truncated")
  }

  /// Advances to the next part (draining the rest of the current one). Nil after the
  /// closing delimiter.
  public func nextPart() async throws -> MultipartPartHeader? {
    if finished { return nil }
    if !started {
      started = true
      inPart = true  // treat the preamble as a part to be discarded
    }
    while inPart {
      _ = try await readPartBody(maxLength: 64 * 1024)
    }
    if finished { return nil }
    var headers = HttpHeaders()
    var total = 0
    while true {
      guard let line = try await input.readLine(limit: maxPartHeaderBytes) else {
        throw HttpError.badRequest("Multipart headers truncated")
      }
      if line.isEmpty { break }
      total += line.utf8.count
      if total > maxPartHeaderBytes || headers.fields.count > 32 { throw HttpError.headerTooLarge }
      guard let colon = line.firstIndex(of: ":") else {
        throw HttpError.badRequest("Malformed multipart header")
      }
      headers.add(
        String(line[..<colon]).trimmingCharacters(in: .whitespaces),
        String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces))
    }
    inPart = true
    var part = MultipartPartHeader(
      headers: headers, name: nil, filename: nil, contentType: headers["Content-Type"])
    if let cd = headers["Content-Disposition"] {
      let params = MultipartReader.dispositionParams(cd)
      part.name = params["name"]
      if let star = params["filename*"], let decoded = MultipartReader.decodeRFC5987(star) {
        part.filename = decoded
      } else {
        part.filename = params["filename"]
      }
    }
    return part
  }

  /// Stream over the current part's bytes (for `VirtualFileSystem.writeFile`).
  public func partStream() -> VfsReadStream { MultipartPartStream(reader: self) }

  /// Reads the current (small) part fully into a string.
  public func readPartString(limit: Int = 64 * 1024) async throws -> String {
    var out = Data()
    while true {
      let d = try await readPartBody(maxLength: 16 * 1024)
      if d.isEmpty { break }
      out.append(d)
      if out.count > limit { throw HttpError.payloadTooLarge }
    }
    return String(decoding: out, as: UTF8.self)
  }

  static func dispositionParams(_ value: String) -> [String: String] {
    var out: [String: String] = [:]
    var i = value.startIndex
    // Skip disposition type.
    guard let semi = value.firstIndex(of: ";") else { return out }
    i = value.index(after: semi)
    while i < value.endIndex {
      while i < value.endIndex && (value[i] == " " || value[i] == ";" || value[i] == "\t") {
        i = value.index(after: i)
      }
      guard let eq = value[i...].firstIndex(of: "=") else { break }
      let key = value[i..<eq].trimmingCharacters(in: .whitespaces).lowercased()
      i = value.index(after: eq)
      var v = ""
      if i < value.endIndex && value[i] == "\"" {
        i = value.index(after: i)
        while i < value.endIndex && value[i] != "\"" {
          if value[i] == "\\", value.index(after: i) < value.endIndex {
            i = value.index(after: i)
          }
          v.append(value[i])
          i = value.index(after: i)
        }
        if i < value.endIndex { i = value.index(after: i) }
      } else {
        let end = value[i...].firstIndex(of: ";") ?? value.endIndex
        v = value[i..<end].trimmingCharacters(in: .whitespaces)
        i = end
      }
      if !key.isEmpty { out[key] = v }
    }
    return out
  }

  /// `UTF-8''na%C3%AFve.txt` → `naïve.txt`.
  static func decodeRFC5987(_ s: String) -> String? {
    let parts = s.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
    guard parts.count == 3 else { return nil }
    return HttpPercent.decode(String(parts[2]))
  }
}

/// Emits `prefix` once, then forwards to `base`.
final class PrefixedSource: @unchecked Sendable {
  private let lock = NSLock()
  private var prefix: Data?
  private let base: VfsReadStream
  init(prefix: Data, base: VfsReadStream) {
    self.prefix = prefix
    self.base = base
  }
  private func takePrefix() -> Data? {
    lock.withLock {
      let p = prefix
      prefix = nil
      return p
    }
  }

  func read(_ max: Int) async throws -> Data {
    if let p = takePrefix() { return p }
    return try await base.read(maxLength: max)
  }
}

final class MultipartPartStream: VfsReadStream, @unchecked Sendable {
  private let reader: MultipartReader
  init(reader: MultipartReader) { self.reader = reader }
  func read(maxLength: Int) async throws -> Data {
    try await reader.readPartBody(maxLength: maxLength)
  }
  func close() async {}
}

// MARK: - Helper streams

/// Caps another stream at `limit` bytes (HTTP Range responses).
public final class LimitedReadStream: VfsReadStream, @unchecked Sendable {
  private let base: VfsReadStream
  private var left: Int64
  private let lock = NSLock()

  public init(_ base: VfsReadStream, limit: Int64) {
    self.base = base
    self.left = limit
  }

  public func read(maxLength: Int) async throws -> Data {
    let l = lock.withLock { left }
    if l <= 0 { return Data() }
    let d = try await base.read(maxLength: Int(min(Int64(maxLength), l)))
    lock.withLock { left -= Int64(d.count) }
    return d
  }

  public func close() async { await base.close() }
}

/// Counts bytes flowing through another stream (transfer statistics / progress).
public final class CountingReadStream: VfsReadStream, @unchecked Sendable {
  private let base: VfsReadStream
  private let lock = NSLock()
  private var total: Int64 = 0
  private let onProgress: (@Sendable (Int64) -> Void)?

  public init(_ base: VfsReadStream, onProgress: (@Sendable (Int64) -> Void)? = nil) {
    self.base = base
    self.onProgress = onProgress
  }

  public var count: Int64 {
    lock.lock()
    defer { lock.unlock() }
    return total
  }

  public func read(maxLength: Int) async throws -> Data {
    let d = try await base.read(maxLength: maxLength)
    let t = lock.withLock { () -> Int64 in
      total += Int64(d.count)
      return total
    }
    if !d.isEmpty { onProgress?(t) }
    return d
  }

  public func close() async { await base.close() }
}

// MARK: - JSON helpers

enum JSONUtil {
  static func object(_ data: Data) -> [String: Any]? {
    guard !data.isEmpty else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  static func string(_ obj: [String: Any]) -> String {
    guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else {
      return "{}"
    }
    return String(decoding: d, as: UTF8.self)
  }
}

extension Date {
  /// Milliseconds since 1970 (wire format shared with the Android app).
  var httpEpochMillis: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }
}
