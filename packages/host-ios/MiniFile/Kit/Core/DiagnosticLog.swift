import Darwin
import Foundation

/// Scrubs passwords, OAuth credentials, iCloud session/CDN tokens, and full session tokens before
/// diagnostic log lines are written to disk or exported. Delegates to `VibeLogRedactor` and applies
/// additional idempotent Apple/iCloud redaction passes.
public enum DiagnosticLogRedactor {
  private static let cdnUrlRegex = try! NSRegularExpression(
    pattern:
      #"(https?://[A-Za-z0-9.-]+\.icloud-content\.com(?:\.cn)?(?::\d+)?)(?!/<redacted>(?:$|\\n|[\s"',}\])]))(/(?:(?!\\n)(?:\$\{(?:(?!\\n)[^}\s"',\]\)])*\}|[^\s"',}\])]))+)"#,
    options: [.caseInsensitive]
  )
  private static let appleQuotedCookieRegexes: [NSRegularExpression] = [
    try! NSRegularExpression(pattern: #"(X-APPLE-WEBAUTH-[A-Za-z0-9_-]+)="[^"]*""#),
    try! NSRegularExpression(pattern: #"(X_APPLE_[A-Za-z0-9_-]+)="[^"]*""#),
    try! NSRegularExpression(pattern: #"(DES[0-9a-fA-F]{8,})="[^"]*""#),
    try! NSRegularExpression(
      pattern: #"(?:(?<![A-Za-z0-9_-])|(?<=\\n))(acn01|aasp(?:_[A-Za-z0-9_-]+)?)="[^"]*""#),
  ]
  private static let appleCookieRegexes: [NSRegularExpression] = [
    try! NSRegularExpression(
      pattern: #"(X-APPLE-WEBAUTH-[A-Za-z0-9_-]+)=((?:(?!\\n)[^;"\s',}])+)"#),
    try! NSRegularExpression(pattern: #"(X_APPLE_[A-Za-z0-9_-]+)=((?:(?!\\n)[^;"\s',}])+)"#),
    try! NSRegularExpression(pattern: #"(DES[0-9a-fA-F]{8,})=((?:(?!\\n)[^;"\s',}])+)"#),
    try! NSRegularExpression(
      pattern:
        #"(?:(?<![A-Za-z0-9_-])|(?<=\\n))(acn01|aasp(?:_[A-Za-z0-9_-]+)?)=((?:(?!\\n)[^;"\s',}])+)"#
    ),
  ]
  private static let jsonCookieHeaderRegex = try! NSRegularExpression(
    pattern: #"(?i)("(?:Set-)?Cookie"\s*:\s*")((?:\\.|[^"\\])+)(")"#
  )
  private static let cookieHeaderRegex = try! NSRegularExpression(
    pattern: #"(?im)(?:^|(?<=\\n)|(?<=[\s]))((?:Set-)?Cookie\s*:\s*)((?:(?!\\n)[^\r\n])+)"#
  )
  private static let cookiePairRegex = try! NSRegularExpression(
    pattern: #"([^=;\s]+)=((?:"(?:\\.|[^"\\])*"|[^;\r\n]+))"#
  )
  private static let cookieAttrNames: Set<String> = [
    "path", "domain", "expires", "max-age", "samesite", "priority", "version", "comment",
  ]
  private static let trustTokensArrayRegex = try! NSRegularExpression(
    pattern: #"(?i)("trustTokens"\s*:\s*)\[[^\]\s][^\]]*\]"#
  )
  private static let securityCodeObjectRegex = try! NSRegularExpression(
    pattern: #"(?i)("securityCode"\s*:\s*\{\s*"code"\s*:\s*")([^"]+)(")"#
  )
  private static let appleJsonKeyRegex = try! NSRegularExpression(
    pattern:
      #"(?i)("(?:scnt|x-apple-id-session-id|x-apple-session-token|x-apple-twosv-trust-token|x-apple-auth-attributes|dsWebAuthToken|trustToken|session_token|session_id|securityCode|wrapping_key|wrappingKey|receipt)"\s*:\s*")([^"]+)(")"#
  )
  private static let appleKvKeyRegex = try! NSRegularExpression(
    pattern:
      #"(?i)(?:(?<![A-Za-z0-9_"-])|(?<=\\n))((?:scnt|x-apple-id-session-id|x-apple-session-token|x-apple-twosv-trust-token|x-apple-auth-attributes|dsWebAuthToken|trustToken|session_token|session_id|securityCode|wrapping_key|wrappingKey|receipt)[ \t]*[=:][ \t]*['"]?)((?:(?!\\n)[^\s;&"',}\r\n])+)"#
  )
  private static let srpJsonKeyRegex = try! NSRegularExpression(
    pattern: #"(?i)("(?:m1|m2|salt|a|b)"\s*:\s*")([^"]{16,})(")"#
  )

  /// Truncates a session/announce token to a safe 4-character prefix (`abcd…`) for cross-device
  /// correlation without leaking full tokens (`len <= 4` -> `…`).
  public static func tokenPrefix(_ raw: String?) -> String {
    VibeLogRedactor.tokenPrefix(raw)
  }

  /// Redacts all supported secret and token patterns. Idempotent across repeated calls.
  public static func redact(_ input: String) -> String {
    var out = VibeLogRedactor.redact(input)
    out = replace(cdnUrlRegex, in: out, with: "$1/<redacted>")
    out = redactJsonCookieHeaders(out)
    for re in appleQuotedCookieRegexes {
      out = replace(re, in: out, with: #"$1="<redacted>""#)
    }
    for re in appleCookieRegexes {
      out = replace(re, in: out, with: "$1=<redacted>")
    }
    out = redactCookieHeaders(out)
    out = replace(trustTokensArrayRegex, in: out, with: #"$1["<redacted>"]"#)
    out = replace(securityCodeObjectRegex, in: out, with: "$1<redacted>$3")
    out = replace(appleJsonKeyRegex, in: out, with: "$1<redacted>$3")
    out = replace(appleKvKeyRegex, in: out, with: "$1<redacted>")
    out = replace(srpJsonKeyRegex, in: out, with: "$1<redacted>$3")
    return out
  }

  private static func replace(
    _ regex: NSRegularExpression, in text: String, with template: String
  ) -> String {
    let range = NSRange(text.startIndex..., in: text)
    return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
  }

  private static func redactJsonCookieHeaders(_ text: String) -> String {
    let ns = text as NSString
    let matches = jsonCookieHeaderRegex.matches(
      in: text, range: NSRange(location: 0, length: ns.length))
    guard !matches.isEmpty else { return text }
    var result = text
    for match in matches.reversed() {
      guard match.numberOfRanges >= 4,
        let prefixRange = Range(match.range(at: 1), in: result),
        let bodyRange = Range(match.range(at: 2), in: result),
        let suffixRange = Range(match.range(at: 3), in: result)
      else { continue }
      let body = String(result[bodyRange])
      let unescaped = body.replacingOccurrences(of: #"\""#, with: "\"")
      let redacted = redactCookiePairs(unescaped).replacingOccurrences(of: "\"", with: #"\""#)
      result.replaceSubrange(
        prefixRange.lowerBound..<suffixRange.upperBound,
        with: String(result[prefixRange]) + redacted + String(result[suffixRange]))
    }
    return result
  }

  private static func redactCookieHeaders(_ text: String) -> String {
    let ns = text as NSString
    let matches = cookieHeaderRegex.matches(
      in: text, range: NSRange(location: 0, length: ns.length))
    guard !matches.isEmpty else { return text }
    var result = text
    for match in matches.reversed() {
      guard match.numberOfRanges >= 3,
        let prefixRange = Range(match.range(at: 1), in: result),
        let bodyRange = Range(match.range(at: 2), in: result)
      else { continue }
      let body = String(result[bodyRange])
      let redactedBody = redactCookiePairs(body)
      result.replaceSubrange(
        prefixRange.lowerBound..<bodyRange.upperBound,
        with: String(result[prefixRange]) + redactedBody)
    }
    return result
  }

  private static func redactCookiePairs(_ headerValue: String) -> String {
    let ns = headerValue as NSString
    let matches = cookiePairRegex.matches(
      in: headerValue, range: NSRange(location: 0, length: ns.length))
    guard !matches.isEmpty else { return headerValue }
    var out = headerValue
    for match in matches.reversed() {
      guard match.numberOfRanges >= 3,
        let nameRange = Range(match.range(at: 1), in: out),
        let valRange = Range(match.range(at: 2), in: out)
      else { continue }
      let name = String(out[nameRange])
      if cookieAttrNames.contains(name.lowercased()) { continue }
      let rawVal = String(out[valRange])
      let replacement =
        rawVal.hasPrefix("\"") && rawVal.hasSuffix("\"") ? "\"<redacted>\"" : "<redacted>"
      out.replaceSubrange(valRange, with: replacement)
    }
    return out
  }
}

/// Snapshot of on-disk diagnostic log state for SwiftUI presentation.
public struct DiagnosticLogStats: Equatable, Sendable {
  public var isEnabled: Bool
  public var totalBytes: Int64

  public init(isEnabled: Bool, totalBytes: Int64) {
    self.isEnabled = isEnabled
    self.totalBytes = totalBytes
  }
}

/// Bounded rolling on-disk diagnostic logger (`<Application Support>/MiniFile/diag/diagnostic.log`
/// + 1 rollover file `diagnostic.log.1`, 512 KiB each = 1 MiB total cap).
///
/// Off by default: when disabled, `log(_:_:)` short-circuits before evaluating its `@autoclosure`
/// message so normal operation incurs zero allocation or disk I/O overhead.
public final class DiagnosticLog: @unchecked Sendable {
  public static let shared = DiagnosticLog()
  public static let defaultMaxFileBytes = 512 * 1024
  public static let didChangeNotification = Notification.Name("MiniFileDiagnosticLogDidChange")
  private static let maxSingleLineBytes = 8 * 1024

  public let directoryURL: URL
  public let currentFileURL: URL
  public let rolloverFileURL: URL
  public let maxFileBytes: Int

  private let stateLock = NSLock()
  private var _enabled = false
  private var _totalBytes: Int64 = 0
  private var _lastNotifyAt: TimeInterval = 0

  private let ioQueue = DispatchQueue(label: "minifile.diagnostic.log", qos: .utility)
  private var fileHandle: FileHandle?
  private var currentFileSize: Int = 0
  private var rolloverFileSize: Int = 0

  public init(directory: URL? = nil, maxFileBytes: Int = DiagnosticLog.defaultMaxFileBytes) {
    let dir =
      directory
      ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("MiniFile", isDirectory: true)
      .appendingPathComponent("diag", isDirectory: true)
    self.directoryURL = dir
    self.currentFileURL = dir.appendingPathComponent("diagnostic.log")
    self.rolloverFileURL = dir.appendingPathComponent("diagnostic.log.1")
    self.maxFileBytes = max(128, maxFileBytes)

    let curSize = Self.fileSize(at: currentFileURL)
    let rollSize = Self.fileSize(at: rolloverFileURL)
    self.currentFileSize = curSize
    self.rolloverFileSize = rollSize
    self._totalBytes = Int64(curSize + rollSize)
  }

  deinit {
    try? fileHandle?.close()
  }

  public var isEnabled: Bool {
    stateLock.withLock { _enabled }
  }

  public var totalBytes: Int64 {
    stateLock.withLock { _totalBytes }
  }

  public var stats: DiagnosticLogStats {
    stateLock.withLock { DiagnosticLogStats(isEnabled: _enabled, totalBytes: _totalBytes) }
  }

  public func setEnabled(_ enabled: Bool) {
    let changed: Bool = stateLock.withLock {
      let c = (_enabled != enabled)
      _enabled = enabled
      return c
    }
    guard changed else { return }
    if !enabled {
      ioQueue.async { [weak self] in
        self?.closeHandle()
      }
    }
    postChangeNotification(force: true)
  }

  /// Appends a timestamped, redacted line when logging is enabled. Zero overhead when disabled.
  public func log(
    _ tag: String,
    _ message: @autoclosure () -> String,
    date: Date = Date(),
    timeZone: TimeZone = .current
  ) {
    guard isEnabled else { return }
    let raw = message()
    let line = Self.formatLine(date: date, timeZone: timeZone, tag: tag, message: raw)
    guard let data = cappedLineData(line) else { return }
    ioQueue.async { [weak self] in
      self?.appendDataOnQueue(data)
    }
  }

  /// Appends a lightweight always-on in-memory breadcrumb (strictly zero disk I/O) into
  /// `VibeDiagnosticLog.shared`, and mirrors it to the opt-in disk log only when verbose disk
  /// logging is enabled.
  public func breadcrumb(
    _ tag: String,
    _ message: @autoclosure () -> String,
    date: Date = Date(),
    timeZone: TimeZone = .current
  ) {
    let redacted = DiagnosticLogRedactor.redact(message())
    VibeDiagnosticLog.shared.log(tag, redacted, date: date, timeZone: timeZone)
    if isEnabled {
      log(tag, redacted, date: date, timeZone: timeZone)
    }
  }

  /// Convenience helper for `SESSION` banner lines recorded when logging is enabled.
  public func recordSessionBanner(
    _ message: String,
    date: Date = Date(),
    timeZone: TimeZone = .current
  ) {
    log("SESSION", message, date: date, timeZone: timeZone)
  }

  /// Returns lines from the opt-in verbose disk log (`diagnostic.log(.1)`) timestamped within the
  /// last `windowSeconds` (default 10 min). Returns `""` without touching disk when no files exist.
  public func recentDiskTail(
    windowSeconds: TimeInterval = 600,
    now: Date = Date()
  ) -> String {
    ioQueue.sync {
      let fm = FileManager.default
      let hasRoll = fm.fileExists(atPath: rolloverFileURL.path)
      let hasCur = fm.fileExists(atPath: currentFileURL.path)
      guard hasRoll || hasCur else { return "" }
      try? fileHandle?.synchronize()

      var raw = ""
      if hasRoll, let older = try? Data(contentsOf: rolloverFileURL), !older.isEmpty {
        raw.append(String(decoding: older, as: UTF8.self))
      }
      if hasCur, let newer = try? Data(contentsOf: currentFileURL), !newer.isEmpty {
        raw.append(String(decoding: newer, as: UTF8.self))
      }
      guard !raw.isEmpty else { return "" }

      let cutoff = now.addingTimeInterval(-max(0, windowSeconds))
      let isoFrac = ISO8601DateFormatter()
      isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
      let isoPlain = ISO8601DateFormatter()
      isoPlain.formatOptions = [.withInternetDateTime]

      var kept: [String] = []
      var keepingContinuation = false
      for lineSub in raw.split(separator: "\n", omittingEmptySubsequences: true) {
        let line = String(lineSub)
        if let spaceIdx = line.firstIndex(of: " "),
          line.distance(from: line.startIndex, to: spaceIdx) >= 20
        {
          let token = String(line[..<spaceIdx])
          if let ts = isoFrac.date(from: token) ?? isoPlain.date(from: token) {
            if ts >= cutoff {
              kept.append(line)
              keepingContinuation = true
            } else {
              keepingContinuation = false
            }
            continue
          }
        }
        if keepingContinuation {
          kept.append(line)
        }
      }
      return kept.isEmpty ? "" : kept.joined(separator: "\n") + "\n"
    }
  }

  /// Blocks until all previously enqueued writes have landed on disk.
  public func flush() {
    ioQueue.sync {
      try? fileHandle?.synchronize()
    }
  }

  /// Returns the chronological export bundle (optional redacted header + `.1` rollover + current).
  public func exportText(header: String? = nil) -> String {
    ioQueue.sync {
      try? fileHandle?.synchronize()
      var sections: [String] = []
      if let rawHeader = header?.trimmingCharacters(in: .whitespacesAndNewlines), !rawHeader.isEmpty
      {
        sections.append(DiagnosticLogRedactor.redact(rawHeader))
      }
      var body = ""
      if let older = try? Data(contentsOf: rolloverFileURL), !older.isEmpty {
        body.append(String(decoding: older, as: UTF8.self))
      }
      if let newer = try? Data(contentsOf: currentFileURL), !newer.isEmpty {
        body.append(String(decoding: newer, as: UTF8.self))
      }
      if !body.isEmpty {
        sections.append(body)
      }
      if sections.isEmpty { return "" }
      var out = sections.joined(separator: "\n")
      if !out.hasSuffix("\n") { out.append("\n") }
      return out
    }
  }

  /// Writes `minifile-ios-diag-<YYYYMMDD-HHmmss>.txt` into `directory` (cleaning up prior exports).
  public func writeExportFile(
    header: String? = nil,
    directory: URL = FileManager.default.temporaryDirectory,
    date: Date = Date(),
    timeZone: TimeZone = .current
  ) throws -> URL {
    let text = exportText(header: header)
    let fm = FileManager.default
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    if let existing = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
      for url in existing
      where url.lastPathComponent.hasPrefix("minifile-ios-diag-")
        && url.pathExtension == "txt"
      {
        try? fm.removeItem(at: url)
      }
    }
    let stamp = Self.formatFilenameTimestamp(date, timeZone: timeZone)
    let outURL = directory.appendingPathComponent("minifile-ios-diag-\(stamp).txt")
    try Data(text.utf8).write(
      to: outURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    return outURL
  }

  /// Removes all on-disk diagnostic log files and resets tracked byte size to zero.
  public func clear() {
    ioQueue.sync {
      closeHandle()
      let fm = FileManager.default
      try? fm.removeItem(at: currentFileURL)
      try? fm.removeItem(at: rolloverFileURL)
      currentFileSize = 0
      rolloverFileSize = 0
      stateLock.withLock { _totalBytes = 0 }
    }
    postChangeNotification(force: true)
  }

  // MARK: - Formatting Helpers

  /// Formats `YYYY-MM-DDTHH:mm:ss.SSS±HH:MM` (matching Android ISO-8601 local offset format).
  public static func formatTimestamp(_ date: Date, timeZone: TimeZone = .current) -> String {
    let totalMillis = Int64(floor(date.timeIntervalSince1970 * 1000.0))
    let wholeSeconds = totalMillis >= 0 ? (totalMillis / 1000) : ((totalMillis - 999) / 1000)
    let millis = Int(totalMillis - wholeSeconds * 1000)
    let secDate = Date(timeIntervalSince1970: TimeInterval(wholeSeconds))
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone
    let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: secDate)
    let offsetSec = timeZone.secondsFromGMT(for: secDate)
    let sign = offsetSec >= 0 ? "+" : "-"
    let absMin = abs(offsetSec) / 60
    let offH = absMin / 60
    let offM = absMin % 60
    return String(
      format: "%04d-%02d-%02dT%02d:%02d:%02d.%03d%@%02d:%02d",
      c.year ?? 1970, c.month ?? 1, c.day ?? 1,
      c.hour ?? 0, c.minute ?? 0, c.second ?? 0,
      millis, sign, offH, offM)
  }

  /// Formats `YYYYMMDD-HHmmss` for export filenames.
  public static func formatFilenameTimestamp(_ date: Date, timeZone: TimeZone = .current) -> String
  {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = timeZone
    let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    return String(
      format: "%04d%02d%02d-%02d%02d%02d",
      c.year ?? 1970, c.month ?? 1, c.day ?? 1,
      c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
  }

  public static let maxMessageChars = 4000

  /// Formats `YYYY-MM-DDTHH:mm:ss.SSS±HH:MM [<TAG>] <redacted single-line message>\n`.
  public static func formatLine(
    date: Date = Date(),
    timeZone: TimeZone = .current,
    tag: String,
    message: String
  ) -> String {
    let ts = formatTimestamp(date, timeZone: timeZone)
    let cleanTag = tag.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    let redacted = DiagnosticLogRedactor.redact(message)
    let escaped =
      redacted
      .replacingOccurrences(of: "\r\n", with: "\\n")
      .replacingOccurrences(of: "\r", with: "\\n")
      .replacingOccurrences(of: "\n", with: "\\n")
    let capped: String
    if escaped.count > maxMessageChars {
      capped = String(escaped.prefix(maxMessageChars - 1)) + "…"
    } else {
      capped = escaped
    }
    return "\(ts) [\(cleanTag.isEmpty ? "APP" : cleanTag)] \(capped)\n"
  }

  /// Returns hardware identifier from `uname` (e.g., `iPhone16,2` or `arm64`).
  public static func hardwareModelIdentifier() -> String {
    var sysinfo = utsname()
    uname(&sysinfo)
    let bytes = withUnsafeBytes(of: &sysinfo.machine) { raw -> [UInt8] in
      raw.prefix { $0 != 0 }
    }
    let s = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    return s.isEmpty ? "unknown" : s
  }

  /// Formats `UIApplication.shared.backgroundTimeRemaining` cleanly for logs.
  public static func formatBackgroundTime(_ remaining: TimeInterval) -> String {
    if !remaining.isFinite || remaining > 1_000_000 {
      return "unlimited"
    }
    return String(format: "%.1fs", max(0, remaining))
  }

  // MARK: - Private I/O (serial `ioQueue` only)

  private func cappedLineData(_ line: String) -> Data? {
    let raw = Data(line.utf8)
    let cap = min(maxFileBytes, Self.maxSingleLineBytes)
    if raw.count <= cap { return raw }
    let suffix = Data("…\n".utf8)
    let bodyCap = max(0, cap - suffix.count)
    var prefix = Data(raw.prefix(bodyCap))
    // Avoid splitting a multi-byte UTF-8 sequence at the boundary.
    while !prefix.isEmpty && (prefix.last! & 0xC0) == 0x80 {
      prefix.removeLast()
    }
    if let last = prefix.last, last >= 0xC0 {
      prefix.removeLast()
    }
    prefix.append(suffix)
    return prefix
  }

  private func appendDataOnQueue(_ data: Data) {
    let fm = FileManager.default
    do {
      if !fm.fileExists(atPath: directoryURL.path) {
        try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
      }
      if currentFileSize > 0 && currentFileSize + data.count > maxFileBytes {
        rotateOnQueue()
      }
      let handle = try openOrCreateHandleOnQueue()
      try handle.seekToEnd()
      try handle.write(contentsOf: data)
      currentFileSize += data.count
      let total = Int64(currentFileSize + rolloverFileSize)
      let prevTotal: Int64 = stateLock.withLock {
        let prev = _totalBytes
        _totalBytes = total
        return prev
      }
      postChangeNotification(force: prevTotal == 0 && total > 0)
    } catch {
      closeHandle()
    }
  }

  private func rotateOnQueue() {
    if let fh = fileHandle {
      try? fh.synchronize()
      try? fh.close()
      fileHandle = nil
    }
    let fm = FileManager.default
    try? fm.removeItem(at: rolloverFileURL)
    if fm.fileExists(atPath: currentFileURL.path) {
      do {
        try fm.moveItem(at: currentFileURL, to: rolloverFileURL)
        rolloverFileSize = currentFileSize
      } catch {
        try? fm.removeItem(at: currentFileURL)
        rolloverFileSize = 0
      }
    } else {
      rolloverFileSize = 0
    }
    currentFileSize = 0
  }

  private func openOrCreateHandleOnQueue() throws -> FileHandle {
    if let existing = fileHandle {
      return existing
    }
    let fm = FileManager.default
    if !fm.fileExists(atPath: currentFileURL.path) {
      fm.createFile(
        atPath: currentFileURL.path,
        contents: nil,
        attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
      )
      currentFileSize = 0
    } else {
      currentFileSize = Self.fileSize(at: currentFileURL)
    }
    let handle = try FileHandle(forWritingTo: currentFileURL)
    try handle.seekToEnd()
    fileHandle = handle
    return handle
  }

  private func closeHandle() {
    if let fh = fileHandle {
      try? fh.synchronize()
      try? fh.close()
      fileHandle = nil
    }
  }

  private func postChangeNotification(force: Bool) {
    let now = Date().timeIntervalSinceReferenceDate
    let shouldPost: Bool = stateLock.withLock {
      if !force && (now - _lastNotifyAt) < 0.25 {
        return false
      }
      _lastNotifyAt = now
      return true
    }
    guard shouldPost else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }
  }

  private static func fileSize(at url: URL) -> Int {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
      let n = attrs[.size] as? NSNumber
    else { return 0 }
    return max(0, n.intValue)
  }
}
