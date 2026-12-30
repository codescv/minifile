import Foundation
import WebKit

/// `capacitor://localhost` handler serving:
/// 1. Bundled or verified OTA `www` assets (`CapacitorRoute.asset`), blocking `native-bridge.js`.
/// 2. Sealed opaque `/_minifile_stream_/{thumb,image,media,pdf,text,probe_5g}` endpoints off
///    `@MainActor` with 64-bit `Int64` HTTP `206 Partial Content` Range streaming (>4 GiB safe).
///
/// Security invariants:
/// - Enforces strictly `GET` and `HEAD` (returns `405 Method Not Allowed` otherwise).
/// - NEVER emits `Access-Control-Allow-Origin: *` (strict same-origin `capacitor://localhost`).
/// - Always emits `X-Content-Type-Options: nosniff`.
/// - Emits `Content-Security-Policy: sandbox` on `/image/`, `/media/`, `/text/`, and `/probe_5g`.
@MainActor
public final class CapacitorSchemeHandler: NSObject, WKURLSchemeHandler {
  public var assets: CapacitorWebAssetResolver
  public let streamResolver: MiniFileStreamResolver
  private var active: Set<ObjectIdentifier> = []
  private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
  private var activeRemoteProxies: [ObjectIdentifier: RemoteMediaStreamProxy] = [:]
  private let ioQueue = DispatchQueue(
    label: "com.minifile.ios.scheme.io", qos: .userInitiated, attributes: .concurrent)
  nonisolated static let chunkSize = 512 * 1024

  public init(
    assets: CapacitorWebAssetResolver,
    streamResolver: MiniFileStreamResolver
  ) {
    self.assets = assets
    self.streamResolver = streamResolver
    super.init()
  }

  public func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
    let id = ObjectIdentifier(urlSchemeTask)
    active.insert(id)
    guard let url = urlSchemeTask.request.url else {
      respondError(urlSchemeTask, status: 400, message: "Bad Request")
      return
    }
    let method = (urlSchemeTask.request.httpMethod ?? "GET").uppercased()
    guard method == "GET" || method == "HEAD" else {
      send(
        urlSchemeTask, url: url, status: 405,
        headers: [
          "Allow": "GET, HEAD",
          "Content-Type": "text/plain; charset=utf-8",
          "Cache-Control": "no-store",
          "X-Content-Type-Options": "nosniff",
        ],
        body: Data("Method Not Allowed".utf8))
      return
    }

    let isHead = (method == "HEAD")
    switch CapacitorRoute.resolve(url) {
    case .asset(let path):
      serveAsset(urlSchemeTask, url: url, path: path, isHead: isHead)

    case .streamThumb(let token, let px):
      serveThumb(urlSchemeTask, url: url, token: token, px: px, isHead: isHead)

    case .streamImage(let token, let maxPx, let useOriginal):
      serveImage(
        urlSchemeTask, url: url, token: token, maxPx: maxPx, useOriginal: useOriginal,
        isHead: isHead)

    case .streamMedia(let token, let queryStart, let queryEnd):
      serveMedia(
        urlSchemeTask, url: url, token: token, queryStart: queryStart, queryEnd: queryEnd,
        method: method)

    case .streamPdfPage(let sessionId, let pageIndex, let width):
      servePdfPage(
        urlSchemeTask, url: url, sessionId: sessionId, pageIndex: pageIndex, width: width,
        isHead: isHead)

    case .streamText(let token, let charset, let maxBytes):
      serveText(
        urlSchemeTask, url: url, token: token, charset: charset, maxBytes: maxBytes,
        isHead: isHead)

    case .streamProbe5g(let queryStart, let queryEnd):
      serveProbe5g(
        urlSchemeTask, url: url, queryStart: queryStart, queryEnd: queryEnd, method: method)

    case .forbidden(let reason):
      respondError(urlSchemeTask, status: 403, message: reason)

    case .invalid(let reason):
      respondError(urlSchemeTask, status: 400, message: reason)
    }
  }

  public func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
    let id = ObjectIdentifier(urlSchemeTask)
    active.remove(id)
    activeTasks.removeValue(forKey: id)?.cancel()
    activeRemoteProxies.removeValue(forKey: id)?.cancel()
  }

  private func isActive(_ task: any WKURLSchemeTask) -> Bool {
    active.contains(ObjectIdentifier(task))
  }

  private func finish(_ task: any WKURLSchemeTask) {
    let id = ObjectIdentifier(task)
    guard active.remove(id) != nil else { return }
    activeTasks.removeValue(forKey: id)
    activeRemoteProxies.removeValue(forKey: id)
    task.didFinish()
  }

  private func fail(_ task: any WKURLSchemeTask, error: Error) {
    let id = ObjectIdentifier(task)
    guard active.remove(id) != nil else { return }
    activeTasks.removeValue(forKey: id)
    activeRemoteProxies.removeValue(forKey: id)
    task.didFailWithError(error)
  }

  private func send(
    _ task: any WKURLSchemeTask, url: URL, status: Int, headers: [String: String], body: Data?
  ) {
    guard isActive(task) else { return }
    var fields = headers
    if fields["X-Content-Type-Options"] == nil { fields["X-Content-Type-Options"] = "nosniff" }
    if let body, fields["Content-Length"] == nil { fields["Content-Length"] = String(body.count) }
    let response = HTTPURLResponse(
      url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: fields)!
    task.didReceive(response)
    if let body, !body.isEmpty { task.didReceive(body) }
    finish(task)
  }

  private func respondError(_ task: any WKURLSchemeTask, status: Int, message: String) {
    let url = task.request.url ?? URL(string: CapacitorServer.serverURL)!
    send(
      task, url: url, status: status,
      headers: [
        "Content-Type": "text/plain; charset=utf-8",
        "Cache-Control": "no-store",
        "X-Content-Type-Options": "nosniff",
      ],
      body: Data(message.utf8))
  }

  // MARK: - Bundled / OTA web assets

  private func serveAsset(_ task: any WKURLSchemeTask, url: URL, path: String, isHead: Bool) {
    if (path as NSString).lastPathComponent.lowercased() == "native-bridge.js"
      || CapacitorPathGuard.isBlockedPrivatePath("/" + path)
    {
      respondError(task, status: 403, message: "Forbidden: \(path)")
      return
    }
    guard let fileURL = assets.resolve(path) else {
      respondError(task, status: 404, message: "Not Found: \(path)")
      return
    }
    if fileURL.lastPathComponent.lowercased() == "native-bridge.js"
      || CapacitorPathGuard.isBlockedPrivatePath(fileURL.path)
    {
      respondError(task, status: 403, message: "Forbidden: \(path)")
      return
    }
    let box = UncheckedBox(task)
    ioQueue.async { [weak self] in
      let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe)
      DispatchQueue.main.async {
        guard let self else { return }
        guard let data else {
          self.respondError(box.value, status: 500, message: "Unreadable asset: \(path)")
          return
        }
        let headers: [String: String] = [
          "Content-Type": CapacitorMIME.type(forPath: fileURL.path),
          "Content-Length": String(data.count),
          "Cache-Control": "no-cache",
          "X-Content-Type-Options": "nosniff",
        ]
        self.send(box.value, url: url, status: 200, headers: headers, body: isHead ? nil : data)
      }
    }
  }

  // MARK: - /_minifile_stream_/thumb/<token>

  private func serveThumb(
    _ task: any WKURLSchemeTask, url: URL, token: String, px: Int, isHead: Bool
  ) {
    let resolver = streamResolver
    let box = UncheckedBox(task)
    Task.detached(priority: .userInitiated) { [weak self] in
      guard let result = await resolver.resolveThumbnailData(token: token, px: px) else {
        onMain { [weak self] in self?.respondError(box.value, status: 404, message: "Not Found") }
        return
      }
      onMain { [weak self] in
        self?.send(
          box.value, url: url, status: 200,
          headers: [
            "Content-Type": result.mime,
            "Content-Length": String(result.data.count),
            "Cache-Control": "private, max-age=60",
            "X-Content-Type-Options": "nosniff",
          ],
          body: isHead ? nil : result.data)
      }
    }
  }

  // MARK: - /_minifile_stream_/image/<token>

  private func serveImage(
    _ task: any WKURLSchemeTask, url: URL, token: String, maxPx: Int, useOriginal: Bool,
    isHead: Bool
  ) {
    let resolver = streamResolver
    let box = UncheckedBox(task)
    Task.detached(priority: .userInitiated) { [weak self] in
      guard
        let result = await resolver.resolveImageData(
          token: token, maxPx: maxPx, useOriginal: useOriginal)
      else {
        onMain { [weak self] in self?.respondError(box.value, status: 404, message: "Not Found") }
        return
      }
      onMain { [weak self] in
        self?.send(
          box.value, url: url, status: 200,
          headers: [
            "Content-Type": result.mime,
            "Content-Length": String(result.data.count),
            "Cache-Control": "no-store",
            "Content-Security-Policy": "sandbox",
            "X-Content-Type-Options": "nosniff",
          ],
          body: isHead ? nil : result.data)
      }
    }
  }

  // MARK: - /_minifile_stream_/pdf/<sessionId>/page/<index>

  private func servePdfPage(
    _ task: any WKURLSchemeTask, url: URL, sessionId: String, pageIndex: Int, width: Int,
    isHead: Bool
  ) {
    let resolver = streamResolver
    let box = UncheckedBox(task)
    ioQueue.async { [weak self] in
      guard let session = resolver.pdfSession(sessionId),
        let data = session.renderPage(index: pageIndex, widthPx: width)
      else {
        onMain { [weak self] in self?.respondError(box.value, status: 404, message: "Not Found") }
        return
      }
      onMain { [weak self] in
        self?.send(
          box.value, url: url, status: 200,
          headers: [
            "Content-Type": "image/jpeg",
            "Content-Length": String(data.count),
            "Cache-Control": "private, max-age=30",
            "X-Content-Type-Options": "nosniff",
          ],
          body: isHead ? nil : data)
      }
    }
  }

  // MARK: - /_minifile_stream_/text/<token>

  private func serveText(
    _ task: any WKURLSchemeTask, url: URL, token: String, charset: String?, maxBytes: Int?,
    isHead: Bool
  ) {
    let resolver = streamResolver
    let box = UncheckedBox(task)
    Task.detached(priority: .userInitiated) { [weak self] in
      guard
        let data = await resolver.resolveTextData(
          token: token, charset: charset, maxBytes: maxBytes)
      else {
        onMain { [weak self] in self?.respondError(box.value, status: 404, message: "Not Found") }
        return
      }
      onMain { [weak self] in
        self?.send(
          box.value, url: url, status: 200,
          headers: [
            "Content-Type": "text/plain; charset=utf-8",
            "Content-Length": String(data.count),
            "Cache-Control": "no-store",
            "Content-Security-Policy": "sandbox",
            "X-Content-Type-Options": "nosniff",
          ],
          body: isHead ? nil : data)
      }
    }
  }

  // MARK: - /_minifile_stream_/media/<token> & /_minifile_stream_/probe_5g

  private func serveMedia(
    _ task: any WKURLSchemeTask, url: URL, token: String,
    queryStart: Int64?, queryEnd: Int64?, method: String
  ) {
    let resolver = streamResolver
    let rangeHeader = task.request.value(forHTTPHeaderField: "Range")
    let box = UncheckedBox(task)
    let id = ObjectIdentifier(task)
    let bg = Task.detached(priority: .userInitiated) { [weak self] in
      guard let self else { return }
      guard !Task.isCancelled else { return }
      guard let media = await resolver.resolveMedia(token: token) else {
        onMain { [weak self] in self?.respondError(box.value, status: 403, message: "Forbidden") }
        return
      }
      guard !Task.isCancelled else { return }
      switch media {
      case .localFile(let fileURL, let mimeType, _):
        self.streamResolvedFileOffMain(
          box, url: url, canonicalPath: fileURL.path, mimeTypeOverride: mimeType,
          rangeHeader: rangeHeader, queryStart: queryStart, queryEnd: queryEnd, method: method)
      case .remoteRequest(let upstreamReq, let mimeType, _):
        onMain { [weak self] in
          self?.startStreamingRemoteProxy(
            box.value, url: url, upstream: upstreamReq, fallbackMime: mimeType,
            rangeHeader: rangeHeader, queryStart: queryStart, queryEnd: queryEnd, method: method)
        }
      }
    }
    activeTasks[id] = bg
  }

  private func serveProbe5g(
    _ task: any WKURLSchemeTask, url: URL,
    queryStart: Int64?, queryEnd: Int64?, method: String
  ) {
    let resolver = streamResolver
    let rangeHeader = task.request.value(forHTTPHeaderField: "Range")
    let box = UncheckedBox(task)
    ioQueue.async { [weak self] in
      guard let self else { return }
      guard let probeURL = resolver.resolveProbe5gURL() else {
        onMain { [weak self] in self?.respondError(box.value, status: 404, message: "Not Found") }
        return
      }
      self.streamResolvedFileOffMain(
        box, url: url, canonicalPath: probeURL.path, mimeTypeOverride: "application/octet-stream",
        rangeHeader: rangeHeader, queryStart: queryStart, queryEnd: queryEnd, method: method)
    }
  }

  /// Streams cookie-free upstream Range responses (e.g., iCloud CDN signed URLs) chunk-by-chunk via
  /// `URLSessionDataDelegate` with O(1) memory, cancelling immediately on `webView(_:stop:)`
  /// (P1-21).
  private func startStreamingRemoteProxy(
    _ task: any WKURLSchemeTask,
    url: URL,
    upstream: URLRequest,
    fallbackMime: String,
    rangeHeader: String?,
    queryStart: Int64?,
    queryEnd: Int64?,
    method: String
  ) {
    guard isActive(task) else { return }
    var req = upstream
    req.httpMethod = method
    // Never send cookies on CDN proxy requests.
    req.httpShouldHandleCookies = false
    if let rangeHeader, !rangeHeader.isEmpty {
      req.setValue(rangeHeader, forHTTPHeaderField: "Range")
    } else if let queryStart {
      let endPart = queryEnd.map(String.init) ?? ""
      req.setValue("bytes=\(queryStart)-\(endPart)", forHTTPHeaderField: "Range")
    }
    let id = ObjectIdentifier(task)
    let proxy = RemoteMediaStreamProxy(
      schemeTask: task,
      originURL: url,
      fallbackMime: fallbackMime,
      isHead: method == "HEAD",
      isActive: { [weak self] t in self?.isActive(t) ?? false },
      onFinish: { [weak self] t in self?.finish(t) },
      onFail: { [weak self] t, err in self?.fail(t, error: err) },
      onErrorResponse: { [weak self] t, status, msg in
        self?.respondError(t, status: status, message: msg)
      }
    )
    activeRemoteProxies[id] = proxy
    proxy.start(request: req)
  }

  /// Streams a local file with 64-bit `Int64` HTTP `Range` support off `@MainActor`.
  nonisolated private func streamResolvedFileOffMain(
    _ box: UncheckedBox<any WKURLSchemeTask>,
    url: URL,
    canonicalPath: String,
    mimeTypeOverride: String? = nil,
    rangeHeader: String?,
    queryStart: Int64?,
    queryEnd: Int64?,
    method: String
  ) {
    let fm = FileManager.default
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: canonicalPath, isDirectory: &isDir), !isDir.boolValue else {
      onMain { [weak self] in self?.respondError(box.value, status: 404, message: "Not Found") }
      return
    }
    guard !CapacitorPathGuard.isBlockedPrivatePath(canonicalPath) else {
      onMain { [weak self] in self?.respondError(box.value, status: 403, message: "Forbidden") }
      return
    }

    let size =
      ((try? fm.attributesOfItem(atPath: canonicalPath))?[.size] as? NSNumber)?.int64Value ?? 0
    let mimeType = mimeTypeOverride ?? CapacitorMIME.type(forPath: canonicalPath)
    var headers: [String: String] = [
      "Content-Type": mimeType,
      "Accept-Ranges": "bytes",
      "Cache-Control": "no-store",
      "Content-Security-Policy": "sandbox",
      "X-Content-Type-Options": "nosniff",
    ]

    let parsedRange: CapacitorRangeRequest
    if let rangeHeader, !rangeHeader.isEmpty {
      parsedRange = CapacitorRangeRequest.parse(rangeHeader, fileSize: size)
    } else if queryStart != nil {
      parsedRange = CapacitorRangeRequest.parseQuerySlice(
        start: queryStart, end: queryEnd, fileSize: size)
    } else {
      parsedRange = .full
    }

    let start: Int64
    let length: Int64
    let status: Int
    switch parsedRange {
    case .full:
      start = 0
      length = size
      status = 200
    case .partial(let range):
      start = range.start
      length = range.length
      status = 206
      headers["Content-Range"] = "bytes \(range.start)-\(range.end)/\(size)"
    case .unsatisfiable:
      let unsatHeaders: [String: String] = [
        "Content-Range": "bytes */\(size)",
        "Content-Length": "0",
        "Cache-Control": "no-store",
        "Content-Security-Policy": "sandbox",
        "X-Content-Type-Options": "nosniff",
      ]
      onMain { [weak self] in
        self?.send(box.value, url: url, status: 416, headers: unsatHeaders, body: nil)
      }
      return
    }
    headers["Content-Length"] = String(length)

    guard let handle = FileHandle(forReadingAtPath: canonicalPath) else {
      onMain { [weak self] in self?.respondError(box.value, status: 403, message: "Forbidden") }
      return
    }
    defer { try? handle.close() }

    if method != "HEAD", length > 0 {
      do {
        try handle.seek(toOffset: UInt64(start))
      } catch {
        onMain { [weak self] in self?.fail(box.value, error: error) }
        return
      }
    }

    let responseHeaders = headers
    let stillActive: Bool = DispatchQueue.main.sync {
      MainActor.assumeIsolated {
        guard self.isActive(box.value) else { return false }
        let response = HTTPURLResponse(
          url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: responseHeaders)!
        box.value.didReceive(response)
        if method == "HEAD" || length == 0 {
          self.finish(box.value)
          return false
        }
        return true
      }
    }
    if !stillActive { return }

    var remaining = length
    while remaining > 0 {
      let count = Int(min(Int64(CapacitorSchemeHandler.chunkSize), remaining))
      let chunk: Data?
      do {
        chunk = try autoreleasepool { try handle.read(upToCount: count) }
      } catch {
        onMain { [weak self] in self?.fail(box.value, error: error) }
        return
      }
      guard let chunk, !chunk.isEmpty else {
        let shortReadError = NSError(
          domain: NSPOSIXErrorDomain,
          code: Int(POSIXErrorCode.EIO.rawValue),
          userInfo: [NSLocalizedDescriptionKey: "Unexpected EOF while streaming local file"]
        )
        onMain { [weak self] in self?.fail(box.value, error: shortReadError) }
        return
      }
      remaining -= Int64(chunk.count)
      let keepGoing: Bool = DispatchQueue.main.sync {
        MainActor.assumeIsolated {
          guard self.isActive(box.value) else { return false }
          box.value.didReceive(chunk)
          return true
        }
      }
      if !keepGoing { return }
    }
    onMain { [weak self] in self?.finish(box.value) }
  }
}

/// Chunked `URLSessionDataDelegate` proxy forwarding upstream HTTP responses incrementally into a
/// `WKURLSchemeTask` with O(1) memory and immediate cancellation on `webView(_:stop:)` (P1-21).
private final class RemoteMediaStreamProxy: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private let taskBox: UncheckedBox<any WKURLSchemeTask>
  private let originURL: URL
  private let fallbackMime: String
  private let isHead: Bool
  private let isActiveCheck: @MainActor (any WKURLSchemeTask) -> Bool
  private let onFinish: @MainActor (any WKURLSchemeTask) -> Void
  private let onFail: @MainActor (any WKURLSchemeTask, Error) -> Void
  private let onErrorResponse: @MainActor (any WKURLSchemeTask, Int, String) -> Void

  private let lock = NSLock()
  private var session: URLSession?
  private var dataTask: URLSessionDataTask?
  private var cancelled = false
  private var receivedResponse = false

  init(
    schemeTask: any WKURLSchemeTask,
    originURL: URL,
    fallbackMime: String,
    isHead: Bool,
    isActive: @escaping @MainActor (any WKURLSchemeTask) -> Bool,
    onFinish: @escaping @MainActor (any WKURLSchemeTask) -> Void,
    onFail: @escaping @MainActor (any WKURLSchemeTask, Error) -> Void,
    onErrorResponse: @escaping @MainActor (any WKURLSchemeTask, Int, String) -> Void
  ) {
    self.taskBox = UncheckedBox(schemeTask)
    self.originURL = originURL
    self.fallbackMime = fallbackMime
    self.isHead = isHead
    self.isActiveCheck = isActive
    self.onFinish = onFinish
    self.onFail = onFail
    self.onErrorResponse = onErrorResponse
    super.init()
  }

  func start(request: URLRequest) {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieAcceptPolicy = .never
    let queue = OperationQueue()
    queue.name = "com.minifile.ios.scheme.remote-proxy"
    queue.maxConcurrentOperationCount = 1
    let urlSession = URLSession(configuration: config, delegate: self, delegateQueue: queue)
    let dt = urlSession.dataTask(with: request)
    lock.withLock {
      guard !cancelled else {
        urlSession.invalidateAndCancel()
        return
      }
      self.session = urlSession
      self.dataTask = dt
      dt.resume()
    }
  }

  func cancel() {
    let (s, dt): (URLSession?, URLSessionDataTask?) = lock.withLock {
      cancelled = true
      let pair = (session, dataTask)
      session = nil
      dataTask = nil
      return pair
    }
    dt?.cancel()
    s?.invalidateAndCancel()
  }

  private func isCancelled() -> Bool {
    lock.withLock { cancelled }
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    guard !isCancelled() else {
      completionHandler(.cancel)
      return
    }
    guard let http = response as? HTTPURLResponse else {
      onMain { [self] in
        onErrorResponse(taskBox.value, 502, "Bad upstream response")
      }
      cancel()
      completionHandler(.cancel)
      return
    }
    var headers: [String: String] = [
      "Content-Type": http.value(forHTTPHeaderField: "Content-Type") ?? fallbackMime,
      "Accept-Ranges": "bytes",
      "Cache-Control": "no-store",
      "Content-Security-Policy": "sandbox",
      "X-Content-Type-Options": "nosniff",
    ]
    if let cr = http.value(forHTTPHeaderField: "Content-Range") {
      headers["Content-Range"] = cr
    }
    if let cl = http.value(forHTTPHeaderField: "Content-Length") {
      headers["Content-Length"] = cl
    }
    let status = http.statusCode
    let origin = originURL
    let headOnly = isHead
    let responseHeaders = headers
    let shouldContinue: Bool = DispatchQueue.main.sync {
      MainActor.assumeIsolated {
        guard isActiveCheck(taskBox.value) else { return false }
        let outResp = HTTPURLResponse(
          url: origin, statusCode: status, httpVersion: "HTTP/1.1", headerFields: responseHeaders)!
        taskBox.value.didReceive(outResp)
        if headOnly {
          onFinish(taskBox.value)
          return false
        }
        return true
      }
    }
    lock.withLock { receivedResponse = true }
    if shouldContinue {
      completionHandler(.allow)
    } else {
      cancel()
      completionHandler(.cancel)
    }
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard !isCancelled(), !data.isEmpty else { return }
    let keepGoing: Bool = DispatchQueue.main.sync {
      MainActor.assumeIsolated {
        guard isActiveCheck(taskBox.value) else { return false }
        taskBox.value.didReceive(data)
        return true
      }
    }
    if !keepGoing {
      cancel()
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    let wasCancelled = isCancelled()
    let sess: URLSession? = lock.withLock {
      let s = self.session
      self.session = nil
      self.dataTask = nil
      return s
    }
    sess?.finishTasksAndInvalidate()
    guard !wasCancelled else { return }
    if let error {
      onMain { [self] in onFail(taskBox.value, error) }
    } else {
      onMain { [self] in onFinish(taskBox.value) }
    }
  }
}
