import Foundation

/// The origin the bundled `@minifile/ui` WebView app is served from.
public enum CapacitorServer {
  public static let scheme = "capacitor"
  public static let host = "localhost"
  public static let serverURL = "capacitor://localhost"
  public static let streamPrefix = "/_minifile_stream_/"
  public static let filePrefix = "/_capacitor_file_"
  public static let contentPrefix = "/_capacitor_content_"
}

/// MIME types for bundled web assets and media files served through `capacitor://localhost`.
public enum CapacitorMIME {
  private static let table: [String: String] = [
    "html": "text/html; charset=utf-8",
    "htm": "text/html; charset=utf-8",
    "js": "text/javascript; charset=utf-8",
    "mjs": "text/javascript; charset=utf-8",
    "css": "text/css; charset=utf-8",
    "json": "application/json",
    "map": "application/json",
    "txt": "text/plain; charset=utf-8",
    "md": "text/markdown; charset=utf-8",
    "csv": "text/csv; charset=utf-8",
    "tsv": "text/tab-separated-values; charset=utf-8",
    "xml": "application/xml",
    "svg": "image/svg+xml",
    "png": "image/png",
    "jpg": "image/jpeg",
    "jpeg": "image/jpeg",
    "gif": "image/gif",
    "webp": "image/webp",
    "heic": "image/heic",
    "heif": "image/heif",
    "bmp": "image/bmp",
    "ico": "image/x-icon",
    "woff": "font/woff",
    "woff2": "font/woff2",
    "ttf": "font/ttf",
    "otf": "font/otf",
    "wasm": "application/wasm",
    "pdf": "application/pdf",
    "mp4": "video/mp4",
    "m4v": "video/mp4",
    "mov": "video/quicktime",
    "webm": "video/webm",
    "mkv": "video/x-matroska",
    "3gp": "video/3gpp",
    "mp3": "audio/mpeg",
    "m4a": "audio/mp4",
    "aac": "audio/aac",
    "wav": "audio/wav",
    "flac": "audio/flac",
    "ogg": "audio/ogg",
    "opus": "audio/ogg",
    "zip": "application/zip",
    "bin": "application/octet-stream",
  ]

  public static func type(forPath path: String) -> String {
    let ext = (path as NSString).pathExtension.lowercased()
    return table[ext] ?? "application/octet-stream"
  }
}

/// A satisfiable inclusive byte range `start...end` of a file (64-bit `Int64`, >4 GiB safe).
public struct CapacitorByteRange: Equatable, Sendable {
  public let start: Int64
  public let end: Int64
  public var length: Int64 { end - start + 1 }

  public init(start: Int64, end: Int64) {
    self.start = start
    self.end = end
  }
}

/// Parsed HTTP `Range` request header or `?start=&end=` slice (RFC 9110 §14.2, 64-bit `Int64`).
public enum CapacitorRangeRequest: Equatable, Sendable {
  case full
  case partial(CapacitorByteRange)
  case unsatisfiable

  public static func parse(_ header: String?, fileSize: Int64) -> CapacitorRangeRequest {
    guard let header = header?.trimmingCharacters(in: .whitespaces), !header.isEmpty else {
      return .full
    }
    let lower = header.lowercased()
    guard lower.hasPrefix("bytes=") else { return .full }
    let spec =
      header.dropFirst("bytes=".count).split(separator: ",").first.map(String.init)?
      .trimmingCharacters(in: .whitespaces) ?? ""
    guard let dash = spec.firstIndex(of: "-") else { return .full }
    let startText = spec[spec.startIndex..<dash].trimmingCharacters(in: .whitespaces)
    let endText = spec[spec.index(after: dash)...].trimmingCharacters(in: .whitespaces)
    if startText.isEmpty {
      guard let suffix = Int64(endText), suffix > 0 else {
        return endText.isEmpty ? .full : .unsatisfiable
      }
      guard fileSize > 0 else { return .unsatisfiable }
      let start = max(0, fileSize - suffix)
      return .partial(CapacitorByteRange(start: start, end: fileSize - 1))
    }
    guard let start = Int64(startText), start >= 0 else { return .full }
    guard start < fileSize else { return .unsatisfiable }
    var end = fileSize - 1
    if !endText.isEmpty {
      guard let requested = Int64(endText) else { return .full }
      guard requested >= start else { return .unsatisfiable }
      end = min(requested, fileSize - 1)
    }
    return .partial(CapacitorByteRange(start: start, end: end))
  }

  public static func parseQuerySlice(
    start: Int64?, end: Int64?, fileSize: Int64
  ) -> CapacitorRangeRequest {
    guard let start else { return .full }
    guard start >= 0, start < fileSize else { return .unsatisfiable }
    var resolvedEnd = fileSize - 1
    if let end {
      guard end >= start else { return .unsatisfiable }
      resolvedEnd = min(end, fileSize - 1)
    }
    return .partial(CapacitorByteRange(start: start, end: resolvedEnd))
  }
}

/// Security path guards for WebView asset & streaming routes.
public enum CapacitorPathGuard {
  public static func hasUnsafePathSyntax(_ raw: String) -> Bool {
    if raw.contains("\0") || raw.contains("\\") { return true }
    let lower = raw.lowercased()
    if lower.contains("%00") || lower.contains("%5c") || lower.contains("%2e%2e") { return true }
    let decoded = CapacitorPath.lenientPercentDecode(raw)
    if decoded.contains("\0") || decoded.contains("\\") { return true }
    for seg in decoded.split(separator: "/") {
      if seg == ".." { return true }
    }
    return false
  }

  /// Blocks private app-internal config/credential/OTA paths from ever being served over
  /// `capacitor://localhost` or read/written via local VFS / transfer endpoints.
  ///
  /// Uses exact canonical comparisons against the real sandbox `Library/`, `Application Support/`,
  /// and `Caches/` directories so a user's own `Documents/Library` folder is NEVER falsely blocked.
  public static func isBlockedPrivatePath(_ canonicalPath: String) -> Bool {
    let normalized = canonicalPath.count > 1 && canonicalPath.hasSuffix("/")
      ? String(canonicalPath.dropLast()) : canonicalPath
    let lower = normalized.lowercased()
    let comps = lower.split(separator: "/").map(String.init)
    if comps.last == "native-bridge.js" { return true }
    if comps.contains("vibeota") || comps.contains("vibe_ota") { return true }

    // 1. Exact canonical comparison against the real app sandbox Library / Application Support /
    //    Caches directories (permitting only files inside Caches/MiniFilePhotosOutbox/).
    //    Resolve the existing Caches parent first so `outboxReal` matches `/private/var/...` even
    //    before `MiniFilePhotosOutbox` is created, and compare case-insensitively on APFS.
    let fm = FileManager.default
    let outboxLower: String? = fm.urls(for: .cachesDirectory, in: .userDomainMask).first.map {
      var cachesReal = $0.standardizedFileURL.resolvingSymlinksInPath().path
      if cachesReal.count > 1 && cachesReal.hasSuffix("/") { cachesReal.removeLast() }
      return (cachesReal + "/MiniFilePhotosOutbox").lowercased()
    }
    let inRealOutbox: Bool = {
      guard let outboxLower else { return false }
      return lower.hasPrefix(outboxLower + "/")
    }()

    for searchDir in [
      FileManager.SearchPathDirectory.libraryDirectory,
      .applicationSupportDirectory,
      .cachesDirectory,
    ] {
      if let url = fm.urls(for: searchDir, in: .userDomainMask).first {
        var dirReal = url.standardizedFileURL.resolvingSymlinksInPath().path
        if dirReal.count > 1 && dirReal.hasSuffix("/") { dirReal.removeLast() }
        let dirLower = dirReal.lowercased()
        if lower == dirLower || lower.hasPrefix(dirLower + "/") {
          if searchDir == .libraryDirectory || searchDir == .cachesDirectory {
            if inRealOutbox { continue }
          }
          return true
        }
      }
    }

    // 2. Defense-in-depth patterns for synthetic / non-local-container paths, explicitly exempting
    //    user files under `/documents/` so `Documents/Library` is never blocked.
    if lower.contains("/documents/") || lower.hasSuffix("/documents") {
      return false
    }
    if lower.contains("/library/preferences/") || lower.hasSuffix("/library/preferences") {
      return true
    }
    if lower.contains("/library/application support/")
      || lower.hasSuffix("/library/application support")
      || lower.contains("/application support/minifile/")
      || lower.hasSuffix("/application support/minifile")
    {
      return true
    }
    if lower.contains("/library/cookies/") || lower.hasSuffix("/library/cookies")
      || lower.contains("/library/webkit/") || lower.hasSuffix("/library/webkit")
      || lower.contains("/library/httpstorages/") || lower.hasSuffix("/library/httpstorages")
    {
      return true
    }
    if lower.contains("/caches/updates/") || lower.hasSuffix("/caches/updates") { return true }
    if lower.hasSuffix("/library/caches") { return true }
    if lower.contains("/library/caches/") && !lower.contains("/library/caches/minifilephotosoutbox/") {
      return true
    }
    return false
  }
}

/// What a `capacitor://localhost/...` request refers to.
public enum CapacitorRoute: Equatable, Sendable {
  case asset(String)
  case streamThumb(token: String, px: Int)
  case streamImage(token: String, maxPx: Int, useOriginal: Bool = false)
  case streamMedia(token: String, queryStart: Int64?, queryEnd: Int64?)
  case streamPdfPage(sessionId: String, pageIndex: Int, width: Int)
  case streamText(token: String, charset: String?, maxBytes: Int?)
  case streamProbe5g(queryStart: Int64?, queryEnd: Int64?)
  case forbidden(String)
  case invalid(String)

  public static func resolve(_ url: URL) -> CapacitorRoute {
    let (rawPath, rawQuery) = rawPathAndQuery(url)
    let decodedRaw = CapacitorPath.lenientPercentDecode(rawPath)
    let query = parseQuery(rawQuery)

    if rawPath.hasPrefix(CapacitorServer.filePrefix)
      || rawPath.hasPrefix(CapacitorServer.contentPrefix)
      || decodedRaw.hasPrefix(CapacitorServer.filePrefix)
      || decodedRaw.hasPrefix(CapacitorServer.contentPrefix)
    {
      return .forbidden("direct file access is disabled; use sealed /_minifile_stream_/ tokens")
    }

    if rawPath.hasPrefix(CapacitorServer.streamPrefix)
      || decodedRaw.hasPrefix(CapacitorServer.streamPrefix)
    {
      if CapacitorPathGuard.hasUnsafePathSyntax(rawPath)
        || CapacitorPathGuard.hasUnsafePathSyntax(decodedRaw)
      {
        return .forbidden("path traversal")
      }
      let sub =
        rawPath.hasPrefix(CapacitorServer.streamPrefix)
        ? String(rawPath.dropFirst(CapacitorServer.streamPrefix.count))
        : String(decodedRaw.dropFirst(CapacitorServer.streamPrefix.count))
      let segs = sub.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
      guard let first = segs.first else { return .invalid("empty stream route") }

      switch first {
      case "thumb":
        guard segs.count == 2 else { return .invalid("invalid thumb route") }
        let px = clamp(Int(query["px"] ?? "") ?? 256, min: 64, max: 512)
        return .streamThumb(token: segs[1], px: px)

      case "image":
        guard segs.count == 2 else { return .invalid("invalid image route") }
        let maxPx = clamp(Int(query["maxPx"] ?? "") ?? 2048, min: 512, max: 4096)
        let useOriginal = query["version"] == "original"
        return .streamImage(token: segs[1], maxPx: maxPx, useOriginal: useOriginal)

      case "media":
        guard segs.count == 2 else { return .invalid("invalid media route") }
        let start = query["start"].flatMap(Int64.init)
        let end = query["end"].flatMap(Int64.init)
        return .streamMedia(token: segs[1], queryStart: start, queryEnd: end)

      case "pdf":
        guard segs.count == 4, segs[2] == "page", let idx = Int(segs[3]), idx >= 0 else {
          return .invalid("invalid pdf route")
        }
        let width = clamp(Int(query["width"] ?? "") ?? 1200, min: 128, max: 3072)
        return .streamPdfPage(sessionId: segs[1], pageIndex: idx, width: width)

      case "text":
        guard segs.count == 2 else { return .invalid("invalid text route") }
        let maxBytes = query["maxBytes"].flatMap(Int.init)
        return .streamText(token: segs[1], charset: query["charset"], maxBytes: maxBytes)

      case "probe_5g":
        guard segs.count == 1 else { return .forbidden("invalid probe_5g path") }
        let start = query["start"].flatMap(Int64.init)
        let end = query["end"].flatMap(Int64.init)
        return .streamProbe5g(queryStart: start, queryEnd: end)

      default:
        return .forbidden("unknown stream route")
      }
    }

    var relative = decodedRaw
    while relative.hasPrefix("/") { relative.removeFirst() }
    if relative.isEmpty { relative = "index.html" }
    if CapacitorPathGuard.hasUnsafePathSyntax(rawPath)
      || CapacitorPathGuard.hasUnsafePathSyntax(relative)
      || CapacitorPathGuard.isBlockedPrivatePath("/" + relative)
    {
      return .forbidden("path traversal")
    }
    return .asset(relative)
  }

  private static func clamp(_ value: Int, min lo: Int, max hi: Int) -> Int {
    Swift.max(lo, Swift.min(hi, value))
  }

  private static func parseQuery(_ raw: String?) -> [String: String] {
    guard let raw, !raw.isEmpty else { return [:] }
    var out: [String: String] = [:]
    for pair in raw.split(separator: "&", omittingEmptySubsequences: true) {
      let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      let k = CapacitorPath.lenientPercentDecode(String(parts[0]))
      let v = parts.count > 1 ? CapacitorPath.lenientPercentDecode(String(parts[1])) : ""
      if !k.isEmpty { out[k] = v }
    }
    return out
  }

  static func rawPathAndQuery(_ url: URL) -> (String, String?) {
    if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
      return (components.percentEncodedPath, components.percentEncodedQuery)
    }
    var rest = url.absoluteString
    if let schemeEnd = rest.range(of: "://") {
      rest = String(rest[schemeEnd.upperBound...])
      rest = rest.firstIndex(of: "/").map { String(rest[$0...]) } ?? "/"
    }
    if let hash = rest.firstIndex(of: "#") { rest = String(rest[..<hash]) }
    guard let q = rest.firstIndex(of: "?") else { return (rest, nil) }
    return (String(rest[..<q]), String(rest[rest.index(after: q)...]))
  }
}

/// Finds bundled `www` assets (`www/…`, `Resources/www/…`, or flat in the bundle root).
public struct CapacitorWebAssetResolver: Sendable {
  public let roots: [URL]
  private let flatFallbackBundles: [URL]

  public init(roots: [URL], flatFallbackBundles: [URL] = []) {
    self.roots = roots
    self.flatFallbackBundles = flatFallbackBundles
  }

  public init(bundles: [Bundle]) {
    var roots: [URL] = []
    var flat: [URL] = []
    let fm = FileManager.default
    for bundle in bundles {
      guard let base = bundle.resourceURL else { continue }
      for sub in ["www", "Resources/www", "public"] {
        let dir = base.appendingPathComponent(sub, isDirectory: true)
        if fm.fileExists(atPath: dir.appendingPathComponent("index.html").path),
          !roots.contains(dir)
        {
          roots.append(dir)
        }
      }
      if !flat.contains(base) { flat.append(base) }
    }
    self.init(roots: roots, flatFallbackBundles: flat)
  }

  public func url(for relativePath: String) -> URL? {
    let fm = FileManager.default
    var isDir: ObjCBool = false
    for root in roots {
      let candidate = root.appendingPathComponent(relativePath).standardizedFileURL
      let rootReal = root.standardizedFileURL.resolvingSymlinksInPath().path
      let candReal = candidate.resolvingSymlinksInPath().path
      let prefix = rootReal.hasSuffix("/") ? rootReal : rootReal + "/"
      guard candReal == rootReal || candReal.hasPrefix(prefix) else { continue }
      if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue {
        return candidate
      }
    }
    guard roots.isEmpty else { return nil }
    let name = (relativePath as NSString).lastPathComponent
    for base in flatFallbackBundles {
      for candidate in [
        base.appendingPathComponent(relativePath), base.appendingPathComponent(name),
      ] {
        if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue {
          return candidate
        }
      }
    }
    return nil
  }

  public func resolve(_ relativePath: String) -> URL? {
    if let url = url(for: relativePath) { return url }
    if (relativePath as NSString).pathExtension.isEmpty { return url(for: "index.html") }
    return nil
  }

  public func nativeBridgeURL() -> URL? {
    let fm = FileManager.default
    var candidates: [URL] = []
    for root in roots {
      candidates.append(root.deletingLastPathComponent().appendingPathComponent("native-bridge.js"))
      candidates.append(root.appendingPathComponent("native-bridge.js"))
    }
    for base in flatFallbackBundles {
      candidates.append(base.appendingPathComponent("native-bridge.js"))
      candidates.append(base.appendingPathComponent("Resources/native-bridge.js"))
    }
    return candidates.first { fm.fileExists(atPath: $0.path) }
  }
}

/// Lenient percent-decoding helper shared by URL route resolution.
public enum CapacitorPath {
  public static func lenientPercentDecode(_ s: String) -> String {
    guard s.contains("%") else { return s }
    let bytes = Array(s.utf8)
    var out: [UInt8] = []
    out.reserveCapacity(bytes.count)
    func hex(_ b: UInt8) -> UInt8? {
      switch b {
      case 0x30...0x39: return b - 0x30
      case 0x41...0x46: return b - 0x41 + 10
      case 0x61...0x66: return b - 0x61 + 10
      default: return nil
      }
    }
    var i = 0
    while i < bytes.count {
      if bytes[i] == 0x25, i + 2 < bytes.count, let hi = hex(bytes[i + 1]),
        let lo = hex(bytes[i + 2])
      {
        out.append(hi << 4 | lo)
        i += 3
      } else {
        out.append(bytes[i])
        i += 1
      }
    }
    return String(decoding: out, as: UTF8.self)
  }
}
