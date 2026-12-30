import Foundation

// MARK: - Cookie Parsing & Merging

public enum ICloudCookieParser {
  /// Extracts all `Set-Cookie` header strings from an `HTTPURLResponse`, splitting comma-joined
  /// headers without splitting `Expires=Mon, 01 Jan 1970 00:00:00 GMT` dates.
  public static func extractSetCookieHeaders(from response: HTTPURLResponse) -> [String] {
    var rawValues: [String] = []
    for (k, v) in response.allHeaderFields {
      guard let ks = k as? String, ks.caseInsensitiveCompare("Set-Cookie") == .orderedSame,
        let vs = v as? String, !vs.isEmpty
      else { continue }
      rawValues.append(contentsOf: splitCombinedSetCookieHeader(vs))
    }
    return rawValues
  }

  /// Splits a comma-joined `Set-Cookie` header string while preserving commas inside `Expires=`.
  public static func splitCombinedSetCookieHeader(_ header: String) -> [String] {
    let chars = Array(header)
    var results: [String] = []
    var start = 0
    var i = 0
    while i < chars.count {
      if chars[i] == "," {
        // Look ahead: a new cookie begins after `, ` followed by `<token>=` (not a date like `01
        // Jan ...`).
        var j = i + 1
        while j < chars.count && chars[j] == " " { j += 1 }
        var k = j
        var sawEquals = false
        while k < chars.count && chars[k] != ";" && chars[k] != "," && chars[k] != " " {
          if chars[k] == "=" {
            sawEquals = true
            break
          }
          k += 1
        }
        if sawEquals && k > j {
          let part = String(chars[start..<i]).trimmingCharacters(in: .whitespacesAndNewlines)
          if !part.isEmpty { results.append(part) }
          start = j
        }
      }
      i += 1
    }
    let tail = String(chars[start..<chars.count]).trimmingCharacters(in: .whitespacesAndNewlines)
    if !tail.isEmpty { results.append(tail) }
    return results
  }

  /// Merges `Set-Cookie` headers into `jar`. Empty values or `Max-Age=0` delete the cookie (Apple
  /// tombstone cookies such as `X-APPLE-WEBAUTH-HSA-LOGIN=`).
  public static func merge(response: HTTPURLResponse, into jar: inout [String: String]) {
    let headers = extractSetCookieHeaders(from: response)
    guard !headers.isEmpty else { return }
    for raw in headers {
      let parts = raw.split(separator: ";").map {
        String($0).trimmingCharacters(in: .whitespacesAndNewlines)
      }
      guard let first = parts.first, let eq = first.firstIndex(of: "=") else { continue }
      let name = String(first[..<eq]).trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty else { continue }
      let rawVal = String(first[first.index(after: eq)...]).trimmingCharacters(
        in: .whitespacesAndNewlines)
      var isTombstone = rawVal.isEmpty || rawVal == "\"\""
      for attr in parts.dropFirst() {
        if let aEq = attr.firstIndex(of: "=") {
          let aName = String(attr[..<aEq]).trimmingCharacters(in: .whitespaces).lowercased()
          let aVal = String(attr[attr.index(after: aEq)...]).trimmingCharacters(in: .whitespaces)
          if aName == "max-age", let secs = Int(aVal), secs <= 0 {
            isTombstone = true
          }
        }
      }
      if isTombstone {
        jar.removeValue(forKey: name)
      } else {
        jar[name] = rawVal
      }
    }
  }

  public static func serialize(_ jar: [String: String]) -> String {
    jar.keys.sorted().compactMap { name -> String? in
      guard let val = jar[name], !val.isEmpty else { return nil }
      return "\(name)=\(val)"
    }.joined(separator: "; ")
  }
}

// MARK: - Transport Protocol & URLSession Implementation

public protocol ICloudTransport: Sendable {
  func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
  func upload(_ request: URLRequest, fromFile fileURL: URL) async throws -> (Data, HTTPURLResponse)
  func openStream(
    _ request: URLRequest,
    offset: Int64,
    hostPolicy: ICloudHostPolicy,
    reconnect: (@Sendable (Int64) async throws -> URLRequest)?
  ) async throws -> VfsReadStream
}

/// Delegate that disables automatic HTTP redirection so every `3xx` / `330` redirect is validated
/// against `ICloudHostPolicy` and cookie-scoping rules before following.
final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

public final class URLSessionICloudTransport: ICloudTransport, @unchecked Sendable {
  public let hostPolicy: ICloudHostPolicy
  private let sessionConfiguration: URLSessionConfiguration
  private let session: URLSession
  private let delegate: NoRedirectSessionDelegate

  public init(
    hostPolicy: ICloudHostPolicy = .production,
    configuration: URLSessionConfiguration? = nil
  ) {
    self.hostPolicy = hostPolicy
    let cfg =
      (configuration?.copy() as? URLSessionConfiguration) ?? URLSessionConfiguration.ephemeral
    cfg.httpShouldSetCookies = false
    cfg.httpCookieStorage = nil
    cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
    cfg.urlCache = nil
    self.sessionConfiguration = cfg
    let del = NoRedirectSessionDelegate()
    self.delegate = del
    self.session = URLSession(configuration: cfg, delegate: del, delegateQueue: nil)
  }

  deinit {
    session.invalidateAndCancel()
  }

  private func prepareRequest(_ request: URLRequest) throws -> URLRequest {
    guard let url = request.url else { throw ICloudError.untrustedHost("missing URL") }
    try hostPolicy.validate(url)
    var req = request
    if !hostPolicy.isCookieEligible(url) {
      req.setValue(nil, forHTTPHeaderField: "Cookie")
    }
    return req
  }

  public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    let req = try prepareRequest(request)
    let taskHolder = TaskBox<URLSessionDataTask>()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { cont in
        let task = session.dataTask(with: req) { data, response, error in
          if let error = error {
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
              cont.resume(throwing: CancellationError())
            } else {
              cont.resume(throwing: error)
            }
            return
          }
          guard let http = response as? HTTPURLResponse else {
            cont.resume(throwing: ICloudError.badResponse("non-HTTP response"))
            return
          }
          cont.resume(returning: (data ?? Data(), http))
        }
        taskHolder.set(task)
        if Task.isCancelled {
          task.cancel()
          return
        }
        task.resume()
      }
    } onCancel: {
      taskHolder.get()?.cancel()
    }
  }

  public func upload(_ request: URLRequest, fromFile fileURL: URL) async throws -> (
    Data, HTTPURLResponse
  ) {
    let req = try prepareRequest(request)
    let taskHolder = TaskBox<URLSessionUploadTask>()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { cont in
        let task = session.uploadTask(with: req, fromFile: fileURL) { data, response, error in
          if let error = error {
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
              cont.resume(throwing: CancellationError())
            } else {
              cont.resume(throwing: error)
            }
            return
          }
          guard let http = response as? HTTPURLResponse else {
            cont.resume(throwing: ICloudError.badResponse("non-HTTP upload response"))
            return
          }
          cont.resume(returning: (data ?? Data(), http))
        }
        taskHolder.set(task)
        if Task.isCancelled {
          task.cancel()
          return
        }
        task.resume()
      }
    } onCancel: {
      taskHolder.get()?.cancel()
    }
  }

  public func openStream(
    _ request: URLRequest,
    offset: Int64,
    hostPolicy: ICloudHostPolicy,
    reconnect: (@Sendable (Int64) async throws -> URLRequest)?
  ) async throws -> VfsReadStream {
    try await URLSessionStreamReader.open(
      request: request,
      offset: offset,
      hostPolicy: hostPolicy,
      configuration: sessionConfiguration,
      reconnect: reconnect
    )
  }
}

private final class TaskBox<T: AnyObject>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: T?
  func set(_ v: T) { lock.withLock { value = v } }
  func get() -> T? { lock.withLock { value } }
}

// MARK: - True Streaming Reader with Bounded Backpressure & Range Reconnect (N5)

/// Pull-based `VfsReadStream` backed by `URLSessionDataDelegate` with soft bounded memory
/// backpressure (`suspend()` at 1 MiB, `resume()` at 256 KiB), `autoreleasepool` chunking, explicit
/// `ICloudHostPolicy`-validated redirect handling (`330`/`3xx`), and one automatic `Range`
/// reconnect if a CDN stream drops mid-transfer.
public final class URLSessionStreamReader: NSObject, VfsReadStream, URLSessionDataDelegate,
  @unchecked Sendable
{
  public static let highWaterBytes = 1024 * 1024  // 1 MiB
  public static let lowWaterBytes = 256 * 1024  // 256 KiB
  private static let maxRedirectHops = 3

  private let lock = NSLock()
  private let hostPolicy: ICloudHostPolicy
  private let baseConfiguration: URLSessionConfiguration
  private let reconnectHandler: (@Sendable (Int64) async throws -> URLRequest)?

  private var session: URLSession?
  private var dataTask: URLSessionDataTask?
  private var chunks: [Data] = []
  private var queuedBytes = 0
  private var isSuspended = false
  private var finished = false
  private var streamError: Error?
  private var closed = false
  private var cancelled = false
  private var skipRemaining: Int64 = 0
  private var deliveredOffset: Int64 = 0
  private var didReconnect = false

  private var headerCont: CheckedContinuation<HTTPURLResponse, Error>?
  private var readWaiter: (cont: CheckedContinuation<Data, Error>, maxLength: Int)?

  private init(
    offset: Int64,
    hostPolicy: ICloudHostPolicy,
    configuration: URLSessionConfiguration,
    reconnect: (@Sendable (Int64) async throws -> URLRequest)?
  ) {
    self.deliveredOffset = max(0, offset)
    self.hostPolicy = hostPolicy
    self.baseConfiguration = configuration
    self.reconnectHandler = reconnect
    super.init()
  }

  public var hasActiveSessionForTesting: Bool {
    lock.withLock { session != nil }
  }

  public static func open(
    request: URLRequest,
    offset: Int64 = 0,
    hostPolicy: ICloudHostPolicy = .production,
    configuration: URLSessionConfiguration = .ephemeral,
    reconnect: (@Sendable (Int64) async throws -> URLRequest)? = nil
  ) async throws -> URLSessionStreamReader {
    try await openImpl(
      request: request,
      offset: offset,
      hostPolicy: hostPolicy,
      configuration: configuration,
      reconnect: reconnect,
      onCreate: { _ in }
    )
  }

  public static func openForTesting(
    request: URLRequest,
    offset: Int64 = 0,
    hostPolicy: ICloudHostPolicy = .production,
    configuration: URLSessionConfiguration = .ephemeral,
    reconnect: (@Sendable (Int64) async throws -> URLRequest)? = nil,
    onCreate: (URLSessionStreamReader) -> Void
  ) async throws -> URLSessionStreamReader {
    try await openImpl(
      request: request,
      offset: offset,
      hostPolicy: hostPolicy,
      configuration: configuration,
      reconnect: reconnect,
      onCreate: onCreate
    )
  }

  private static func openImpl(
    request: URLRequest,
    offset: Int64,
    hostPolicy: ICloudHostPolicy,
    configuration: URLSessionConfiguration,
    reconnect: (@Sendable (Int64) async throws -> URLRequest)?,
    onCreate: (URLSessionStreamReader) -> Void
  ) async throws -> URLSessionStreamReader {
    let reader = URLSessionStreamReader(
      offset: offset,
      hostPolicy: hostPolicy,
      configuration: configuration,
      reconnect: reconnect
    )
    onCreate(reader)
    do {
      try await reader.connect(initialRequest: request, requestedOffset: max(0, offset))
      return reader
    } catch {
      reader.teardownCurrentTask()
      throw error
    }
  }

  private func connect(initialRequest: URLRequest, requestedOffset: Int64) async throws {
    do {
      try await connectLoop(initialRequest: initialRequest, requestedOffset: requestedOffset)
    } catch {
      teardownCurrentTask()
      throw error
    }
  }

  private func connectLoop(initialRequest: URLRequest, requestedOffset: Int64) async throws {
    var currentReq = initialRequest
    var hops = 0

    while true {
      try Task.checkCancellation()
      guard let url = currentReq.url else { throw ICloudError.untrustedHost("missing URL") }
      try hostPolicy.validate(url)
      if !hostPolicy.isCookieEligible(url) {
        currentReq.setValue(nil, forHTTPHeaderField: "Cookie")
      }
      currentReq.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
      if currentReq.value(forHTTPHeaderField: "User-Agent") == nil {
        currentReq.setValue(ICloudEndpoints.userAgent, forHTTPHeaderField: "User-Agent")
      }
      if requestedOffset > 0 {
        currentReq.setValue("bytes=\(requestedOffset)-", forHTTPHeaderField: "Range")
      } else {
        currentReq.setValue(nil, forHTTPHeaderField: "Range")
      }

      let response = try await startTaskAndAwaitResponse(request: currentReq)
      let status = response.statusCode

      if [301, 302, 303, 307, 308, 330].contains(status) {
        teardownCurrentTask()
        guard hops < Self.maxRedirectHops,
          let locStr = response.value(forHTTPHeaderField: "Location")
        else {
          throw ICloudError.http(
            status: status, message: "Redirect limit exceeded or missing Location")
        }
        let nextURL = try hostPolicy.parseTrustedURL(locStr, relativeTo: url)
        hops += 1
        var nextReq = URLRequest(url: nextURL)
        nextReq.httpMethod = "GET"
        if let ua = currentReq.value(forHTTPHeaderField: "User-Agent") {
          nextReq.setValue(ua, forHTTPHeaderField: "User-Agent")
        }
        if hostPolicy.isCookieEligible(nextURL),
          let cookie = currentReq.value(forHTTPHeaderField: "Cookie")
        {
          nextReq.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        currentReq = nextReq
        continue
      }

      if status == 401 || status == 403 || status == 410,
        let reconnectHandler = reconnectHandler
      {
        let shouldReconnect = lock.withLock { () -> Bool in
          guard !didReconnect else { return false }
          didReconnect = true
          return true
        }
        if shouldReconnect {
          teardownCurrentTask()
          currentReq = try await reconnectHandler(requestedOffset)
          hops = 0
          continue
        }
      }

      guard (200..<300).contains(status) else {
        teardownCurrentTask()
        throw ICloudError.http(
          status: status, message: HTTPURLResponse.localizedString(forStatusCode: status))
      }

      try Task.checkCancellation()
      lock.withLock {
        // If caller asked for an offset but the server ignored Range and returned 200, skip ahead.
        skipRemaining = (requestedOffset > 0 && status == 200) ? requestedOffset : 0
      }
      return
    }
  }

  private func startTaskAndAwaitResponse(request: URLRequest) async throws -> HTTPURLResponse {
    teardownCurrentTask()
    let alreadyAborted = lock.withLock { () -> Bool in
      if closed || cancelled || Task.isCancelled {
        cancelled = true
        return true
      }
      return false
    }
    if alreadyAborted {
      throw CancellationError()
    }

    let cfg = (baseConfiguration.copy() as? URLSessionConfiguration) ?? .ephemeral
    cfg.httpShouldSetCookies = false
    cfg.httpCookieStorage = nil
    cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
    cfg.urlCache = nil

    let q = OperationQueue()
    q.maxConcurrentOperationCount = 1
    q.name = "minifile.icloud.stream"
    let newSession = URLSession(configuration: cfg, delegate: self, delegateQueue: q)
    let task = newSession.dataTask(with: request)

    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (cont: CheckedContinuation<HTTPURLResponse, Error>) in
        lock.lock()
        if self.closed || self.cancelled || Task.isCancelled {
          self.cancelled = true
          lock.unlock()
          task.cancel()
          newSession.invalidateAndCancel()
          cont.resume(throwing: CancellationError())
          return
        }
        self.session = newSession
        self.dataTask = task
        self.chunks.removeAll(keepingCapacity: true)
        self.queuedBytes = 0
        self.isSuspended = false
        self.finished = false
        self.streamError = nil
        self.headerCont = cont
        lock.unlock()
        task.resume()
      }
    } onCancel: {
      let pending = self.lock.withLock { () -> CheckedContinuation<HTTPURLResponse, Error>? in
        self.cancelled = true
        let c = self.headerCont
        self.headerCont = nil
        return c
      }
      self.teardownCurrentTask()
      pending?.resume(throwing: CancellationError())
    }
  }

  private func teardownCurrentTask() {
    let (s, t) = lock.withLock { () -> (URLSession?, URLSessionDataTask?) in
      let s = session
      let t = dataTask
      session = nil
      dataTask = nil
      isSuspended = false
      return (s, t)
    }
    t?.cancel()
    s?.invalidateAndCancel()
  }

  public func read(maxLength: Int) async throws -> Data {
    guard maxLength > 0 else { return Data() }
    while true {
      if Task.isCancelled {
        lock.withLock { cancelled = true }
        teardownCurrentTask()
        throw CancellationError()
      }
      do {
        let raw = try await readNextBufferedChunk(maxLength: maxLength)
        if raw.isEmpty { return Data() }
        let toSkip = lock.withLock { () -> Int64 in
          guard skipRemaining > 0 else { return 0 }
          let s = min(skipRemaining, Int64(raw.count))
          skipRemaining -= s
          return s
        }
        if toSkip >= Int64(raw.count) {
          continue
        }
        let usable = toSkip > 0 ? Data(raw.dropFirst(Int(toSkip))) : raw
        lock.withLock { deliveredOffset += Int64(usable.count) }
        return usable
      } catch {
        if error is CancellationError {
          teardownCurrentTask()
          throw error
        }
        let canReconnect: (Bool, Int64) = lock.withLock {
          guard !closed, !cancelled, !didReconnect, reconnectHandler != nil else {
            return (false, deliveredOffset)
          }
          didReconnect = true
          return (true, deliveredOffset)
        }
        if canReconnect.0, let handler = reconnectHandler {
          do {
            let freshReq = try await handler(canReconnect.1)
            try await connect(initialRequest: freshReq, requestedOffset: canReconnect.1)
            continue
          } catch {
            teardownCurrentTask()
            throw error
          }
        }
        teardownCurrentTask()
        throw error
      }
    }
  }

  private func readNextBufferedChunk(maxLength: Int) async throws -> Data {
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
        lock.lock()
        if cancelled || Task.isCancelled {
          cancelled = true
          lock.unlock()
          teardownCurrentTask()
          cont.resume(throwing: CancellationError())
          return
        }
        if closed {
          lock.unlock()
          cont.resume(returning: Data())
          return
        }
        if let slice = popChunkLocked(maxLength: maxLength) {
          maybeResumeLocked()
          lock.unlock()
          cont.resume(returning: slice)
          return
        }
        if let err = streamError {
          streamError = nil
          lock.unlock()
          cont.resume(throwing: err)
          return
        }
        if finished {
          lock.unlock()
          cont.resume(returning: Data())
          return
        }
        readWaiter = (cont, maxLength)
        lock.unlock()
      }
    } onCancel: {
      let waiter = self.lock.withLock { () -> CheckedContinuation<Data, Error>? in
        self.cancelled = true
        let w = self.readWaiter?.cont
        self.readWaiter = nil
        return w
      }
      self.teardownCurrentTask()
      waiter?.resume(throwing: CancellationError())
    }
  }

  private func popChunkLocked(maxLength: Int) -> Data? {
    guard !chunks.isEmpty else { return nil }
    let first = chunks[0]
    if first.count <= maxLength {
      chunks.removeFirst()
      queuedBytes -= first.count
      return first
    }
    let slice = Data(first.prefix(maxLength))
    chunks[0] = Data(first.dropFirst(maxLength))
    queuedBytes -= maxLength
    return slice
  }

  private func maybeResumeLocked() {
    if isSuspended && queuedBytes <= Self.lowWaterBytes {
      isSuspended = false
      dataTask?.resume()
    }
  }

  public func close() async {
    let (hCont, rWaiter) = lock.withLock {
      () -> (CheckedContinuation<HTTPURLResponse, Error>?, CheckedContinuation<Data, Error>?) in
      closed = true
      chunks.removeAll()
      queuedBytes = 0
      let h = headerCont
      headerCont = nil
      let r = readWaiter?.cont
      readWaiter = nil
      return (h, r)
    }
    teardownCurrentTask()
    hCont?.resume(throwing: CancellationError())
    rWaiter?.resume(returning: Data())
  }

  deinit {
    teardownCurrentTask()
  }

  // MARK: URLSessionDataDelegate

  public func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    // Reject automatic redirection; `connect(...)` handles 3xx/330 explicitly with host validation.
    completionHandler(nil)
  }

  public func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    guard let http = response as? HTTPURLResponse else {
      let (cont, sessionToInvalidate, taskToCancel):
        (CheckedContinuation<HTTPURLResponse, Error>?, URLSession?, URLSessionDataTask?) =
          lock.withLock {
            guard self.dataTask === dataTask else { return (nil, nil, nil) }
            let c = headerCont
            headerCont = nil
            let s = self.session
            let t = self.dataTask
            self.session = nil
            self.dataTask = nil
            self.isSuspended = false
            self.finished = true
            return (c, s, t)
          }
      completionHandler(.cancel)
      taskToCancel?.cancel()
      sessionToInvalidate?.invalidateAndCancel()
      cont?.resume(throwing: ICloudError.badResponse("non-HTTP stream response"))
      return
    }
    let isRedirectOrError = ![200, 206].contains(http.statusCode)
    let (matched, cont): (Bool, CheckedContinuation<HTTPURLResponse, Error>?) = lock.withLock {
      guard self.dataTask === dataTask else { return (false, nil) }
      let c = headerCont
      headerCont = nil
      return (true, c)
    }
    completionHandler((!matched || isRedirectOrError) ? .cancel : .allow)
    cont?.resume(returning: http)
  }

  public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data)
  {
    guard !data.isEmpty else { return }
    autoreleasepool {
      let (waiter, sliceToDeliver): (CheckedContinuation<Data, Error>?, Data?) = lock.withLock {
        guard self.dataTask === dataTask, !closed, !cancelled else { return (nil, nil) }
        if let w = readWaiter {
          readWaiter = nil
          if data.count <= w.maxLength {
            return (w.cont, data)
          }
          let head = Data(data.prefix(w.maxLength))
          let tail = Data(data.dropFirst(w.maxLength))
          chunks.insert(tail, at: 0)
          queuedBytes += tail.count
          if !isSuspended && queuedBytes >= Self.highWaterBytes {
            isSuspended = true
            dataTask.suspend()
          }
          return (w.cont, head)
        }
        chunks.append(data)
        queuedBytes += data.count
        if !isSuspended && queuedBytes >= Self.highWaterBytes {
          isSuspended = true
          dataTask.suspend()
        }
        return (nil, nil)
      }
      if let w = waiter, let payload = sliceToDeliver {
        w.resume(returning: payload)
      }
    }
  }

  public func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didCompleteWithError error: Error?
  ) {
    let (hCont, rWaiter, errToEmit, sessionToInvalidate):
      (
        CheckedContinuation<HTTPURLResponse, Error>?,
        CheckedContinuation<Data, Error>?,
        Error?,
        URLSession?
      ) = lock.withLock {
        guard self.dataTask === task else { return (nil, nil, nil, nil) }
        // Detach and invalidate the session on terminal completion/error without clearing
        // buffered unread chunks so callers can drain remaining bytes while `URLSession`
        // releases `self` immediately.
        let s = self.session
        self.session = nil
        self.dataTask = nil
        self.isSuspended = false

        if let h = headerCont {
          headerCont = nil
          finished = true
          return (h, nil, error ?? ICloudError.badResponse("stream ended before headers"), s)
        }
        if let error = error {
          let ns = error as NSError
          if closed || cancelled
            || (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled)
          {
            finished = true
            let w = readWaiter?.cont
            readWaiter = nil
            return (nil, w, cancelled ? CancellationError() : nil, s)
          }
          finished = true
          if let w = readWaiter?.cont {
            readWaiter = nil
            return (nil, w, error, s)
          }
          streamError = error
          return (nil, nil, error, s)
        }
        finished = true
        let w = readWaiter?.cont
        readWaiter = nil
        return (nil, w, nil, s)
      }

    sessionToInvalidate?.invalidateAndCancel()

    if let h = hCont {
      h.resume(throwing: errToEmit ?? ICloudError.badResponse("incomplete stream"))
    } else if let w = rWaiter {
      if let err = errToEmit {
        w.resume(throwing: err)
      } else {
        w.resume(returning: Data())
      }
    }
  }
}

// MARK: - Single-Temp-File Multipart Upload Builder (N3)

public struct ICloudPreparedMultipartUpload: Sendable {
  public let fileURL: URL
  public let contentType: String
  public let contentLength: Int64
  public let payloadSize: Int64
}

public enum ICloudMultipartFileBuilder {
  /// Streams `source` into ONE temporary multipart-framed file on disk (checking free disk space
  /// first and reading 256 KiB chunks inside `autoreleasepool`), avoiding double-copying multi-GB
  /// uploads.
  public static func build(
    from source: VfsReadStream,
    filename: String,
    mimeType: String,
    expectedSize: Int64?,
    progress: ByteProgress?
  ) async throws -> ICloudPreparedMultipartUpload {
    let tempDir = FileManager.default.temporaryDirectory
    if let expected = expectedSize, expected > 0 {
      if let values = try? tempDir.resourceValues(forKeys: [
        .volumeAvailableCapacityForImportantUsageKey
      ]),
        let avail = values.volumeAvailableCapacityForImportantUsage,
        avail > 0,
        avail < 4 * 1024 * 1024 || avail - 4 * 1024 * 1024 < expected
      {
        await source.close()
        throw VfsError.io(L10n.fmt(.icloudUploadDiskSpaceFmt, ByteFormat.string(expected)))
      }
    }

    let boundary =
      "----MiniFileICloudBoundary\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
    let escapedName =
      filename
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "\"", with: "\\\"")
      .replacingOccurrences(of: "\r", with: "")
      .replacingOccurrences(of: "\n", with: "")

    let preamble = Data(
      "--\(boundary)\r\nContent-Disposition: form-data; name=\"files\"; filename=\"\(escapedName)\"\r\nContent-Type: \(mimeType)\r\n\r\n"
        .utf8
    )
    let epilogue = Data("\r\n--\(boundary)--\r\n".utf8)

    let fileURL = tempDir.appendingPathComponent("icloud-up-\(UUID().uuidString).multipart")
    FileManager.default.createFile(
      atPath: fileURL.path,
      contents: nil,
      attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
    )

    let handle: FileHandle
    do {
      handle = try FileHandle(forWritingTo: fileURL)
    } catch {
      try? FileManager.default.removeItem(at: fileURL)
      await source.close()
      throw error
    }

    var payloadBytes: Int64 = 0
    do {
      try handle.write(contentsOf: preamble)
      while true {
        try Task.checkCancellation()
        let chunk = try await source.read(maxLength: 256 * 1024)
        if chunk.isEmpty { break }
        try autoreleasepool {
          try handle.write(contentsOf: chunk)
        }
        payloadBytes += Int64(chunk.count)
        progress?(payloadBytes / 2)
      }
      try handle.write(contentsOf: epilogue)
      try handle.close()
      await source.close()
    } catch {
      try? handle.close()
      try? FileManager.default.removeItem(at: fileURL)
      await source.close()
      throw error
    }

    if let expected = expectedSize, expected >= 0, expected != payloadBytes {
      try? FileManager.default.removeItem(at: fileURL)
      throw VfsError.io("Size mismatch for \(filename): got \(payloadBytes) of \(expected) bytes")
    }

    let totalLen = Int64(preamble.count) + payloadBytes + Int64(epilogue.count)
    return ICloudPreparedMultipartUpload(
      fileURL: fileURL,
      contentType: "multipart/form-data; boundary=\(boundary)",
      contentLength: totalLen,
      payloadSize: payloadBytes
    )
  }
}

// MARK: - Retry Helpers (N7)

public enum ICloudRetryPolicy {
  public static let idempotentStatuses: Set<Int> = [400, 408, 409, 429, 500, 502, 503, 504]

  /// Executes an idempotent read with bounded exponential backoff.
  public static func runIdempotent<T>(
    maxRetries: Int = 4,
    baseDelayNanoseconds: UInt64 = 150_000_000,
    _ operation: () async throws -> T
  ) async throws -> T {
    var attempt = 0
    while true {
      try Task.checkCancellation()
      do {
        return try await operation()
      } catch let err as ICloudError {
        if case .http(let status, _) = err,
          idempotentStatuses.contains(status),
          attempt < maxRetries
        {
          attempt += 1
          let delay = baseDelayNanoseconds << UInt64(min(attempt - 1, 4))
          if delay > 0 {
            try await Task.sleep(nanoseconds: delay)
          }
          continue
        }
        throw err
      }
    }
  }
}
