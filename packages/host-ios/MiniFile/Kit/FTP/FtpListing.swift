import Foundation

/// UTC timestamp helpers shared by the FTP server (MLSD/MDTM output) and client (parsing).
///
/// Implemented on top of `gmtime_r` / `timegm` so they are thread-safe without shared
/// `DateFormatter` instances.
public enum FtpTime {
  static let monthNames = [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
  ]

  struct Parts {
    var year: Int
    var month: Int  // 1...12
    var day: Int
    var hour: Int
    var minute: Int
    var second: Int
  }

  static func parts(_ date: Date) -> Parts {
    var t = time_t(date.timeIntervalSince1970.rounded(.down))
    var tmv = tm()
    gmtime_r(&t, &tmv)
    return Parts(
      year: Int(tmv.tm_year) + 1900, month: Int(tmv.tm_mon) + 1, day: Int(tmv.tm_mday),
      hour: Int(tmv.tm_hour), minute: Int(tmv.tm_min), second: Int(tmv.tm_sec))
  }

  static func date(_ p: Parts) -> Date? {
    guard (1...12).contains(p.month), (1...31).contains(p.day), (0...23).contains(p.hour),
      (0...59).contains(p.minute), (0...60).contains(p.second), p.year >= 1900
    else { return nil }
    var tmv = tm()
    tmv.tm_year = Int32(p.year - 1900)
    tmv.tm_mon = Int32(p.month - 1)
    tmv.tm_mday = Int32(p.day)
    tmv.tm_hour = Int32(p.hour)
    tmv.tm_min = Int32(p.minute)
    tmv.tm_sec = Int32(min(p.second, 59))
    let t = timegm(&tmv)
    return Date(timeIntervalSince1970: TimeInterval(t))
  }

  /// `YYYYMMDDHHMMSS` in UTC (MLSD `modify=` fact, `MDTM` reply, `MFMT` argument).
  public static func timestamp(_ date: Date) -> String {
    let p = parts(date)
    return String(
      format: "%04ld%02ld%02ld%02ld%02ld%02ld", p.year, p.month, p.day, p.hour, p.minute, p.second)
  }

  /// Parses `YYYYMMDDHHMMSS[.sss]` (UTC). Returns nil for malformed values.
  public static func parseTimestamp(_ raw: String) -> Date? {
    let s = raw.trimmingCharacters(in: .whitespaces)
    var main = s
    var fraction: TimeInterval = 0
    if let dot = s.firstIndex(of: ".") {
      main = String(s[..<dot])
      if let f = Double("0" + s[dot...]) { fraction = f }
    }
    guard main.count == 14, main.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
    let digits = Array(main)
    func num(_ from: Int, _ len: Int) -> Int { Int(String(digits[from..<(from + len)])) ?? -1 }
    guard
      let d = date(
        Parts(
          year: num(0, 4), month: num(4, 2), day: num(6, 2), hour: num(8, 2), minute: num(10, 2),
          second: num(12, 2)))
    else { return nil }
    return d.addingTimeInterval(fraction)
  }

  static func monthIndex(_ name: String) -> Int? {
    let lower = name.lowercased()
    guard lower.count >= 3 else { return nil }
    let prefix = String(lower.prefix(3))
    if let idx = monthNames.firstIndex(where: { $0.lowercased() == prefix }) { return idx + 1 }
    return nil
  }
}

/// Server-side listing formatter (Unix `ls -l` LIST, RFC 3659 MLSD/MLST facts).
public enum FtpListFormatter {
  static let sixMonths: TimeInterval = 180 * 24 * 3600

  /// `drwxr-xr-x 1 owner group            0 Oct 30 20:14 Download` (UTC dates).
  ///
  /// The format matches the PC Companion regex: perms, links, owner, group, size,
  /// `Mon dd HH:mm|yyyy`, a single space and the raw name.
  public static func unixLine(_ node: VfsNode, now: Date = Date(), readOnly: Bool = false)
    -> String
  {
    let perms: String
    if node.isDirectory {
      perms = readOnly ? "dr-xr-xr-x" : "drwxr-xr-x"
    } else {
      perms = readOnly ? "-r--r--r--" : "-rw-r--r--"
    }
    let size: Int64 = node.isDirectory ? 0 : max(0, node.size)
    let mtime = node.modified ?? now
    let p = FtpTime.parts(mtime)
    let mon = FtpTime.monthNames[p.month - 1]
    let datePart: String
    if abs(now.timeIntervalSince(mtime)) < sixMonths {
      datePart = mon + String(format: " %02ld %02ld:%02ld", p.day, p.hour, p.minute)
    } else {
      datePart = mon + String(format: " %02ld  %04ld", p.day, p.year)
    }
    return perms + String(format: " 1 owner group %12lld ", size) + datePart + " "
      + sanitize(node.name)
  }

  /// RFC 3659 facts, e.g. `type=file;size=12;modify=20240102030405;perm=radfw;`.
  public static func facts(_ node: VfsNode, readOnly: Bool = false, type: String? = nil) -> String {
    var s = "type=\(type ?? (node.isDirectory ? "dir" : "file"));"
    s += "size=\(node.isDirectory ? 0 : max(0, node.size));"
    if let m = node.modified { s += "modify=\(FtpTime.timestamp(m));" }
    let perm: String
    if node.isDirectory {
      perm = readOnly ? "el" : "elcmfd"
    } else {
      perm = readOnly ? "r" : "radfw"
    }
    s += "perm=\(perm);"
    return s
  }

  /// One MLSD line: `facts name`.
  public static func mlsdLine(_ node: VfsNode, readOnly: Bool = false) -> String {
    facts(node, readOnly: readOnly) + " " + sanitize(node.name)
  }

  /// `MDTM` reply payload.
  public static func mdtm(_ date: Date) -> String { FtpTime.timestamp(date) }

  /// RFC 959 `257` path quoting: wrap in quotes and double embedded quotes.
  public static func quotePath(_ path: String) -> String {
    "\"" + sanitize(path).replacingOccurrences(of: "\"", with: "\"\"") + "\""
  }

  /// Strips CR/LF so names can never inject extra protocol lines.
  static func sanitize(_ s: String) -> String {
    guard s.contains(where: { $0 == "\r" || $0 == "\n" }) else { return s }
    return s.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
  }
}

/// One entry parsed from a remote MLSD / LIST response.
public struct FtpListEntry: Sendable, Equatable {
  public var name: String
  public var isDirectory: Bool
  public var size: Int64
  public var modified: Date?
  public var isSymlink: Bool
  public var linkTarget: String?
  public var permissions: String?

  public init(
    name: String, isDirectory: Bool, size: Int64 = 0, modified: Date? = nil,
    isSymlink: Bool = false, linkTarget: String? = nil, permissions: String? = nil
  ) {
    self.name = name
    self.isDirectory = isDirectory
    self.size = size
    self.modified = modified
    self.isSymlink = isSymlink
    self.linkTarget = linkTarget
    self.permissions = permissions
  }

  /// Converts to a `VfsNode` below the virtual directory `parent`.
  public func node(parent: String) -> VfsNode {
    VfsNode(
      path: VfsPath.join(parent, name), name: name, isDirectory: isDirectory,
      size: isDirectory ? 0 : max(0, size), modified: modified,
      mimeType: isDirectory ? nil : MimeTypes.guess(name))
  }
}

/// Client-side parser for MLSD/MLST facts, Unix `ls -l` and DOS/IIS LIST formats.
public enum FtpListParser {
  /// Parses a whole listing. `mlsd` forces the facts parser; otherwise each line is
  /// auto-detected (Unix, DOS, then facts). `.`/`..`/`cdir`/`pdir` entries are dropped.
  public static func parse(_ lines: [String], mlsd: Bool = false, now: Date = Date())
    -> [FtpListEntry]
  {
    var out: [FtpListEntry] = []
    var seen = Set<String>()
    for raw in lines {
      let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
      if line.isEmpty { continue }
      let entry = mlsd ? parseFactsLine(line) : parseListLine(line, now: now)
      if let e = entry, !seen.contains(e.name) {
        seen.insert(e.name)
        out.append(e)
      }
    }
    return out
  }

  /// Auto-detecting LIST line parser.
  public static func parseListLine(_ line: String, now: Date = Date()) -> FtpListEntry? {
    if let e = parseUnixLine(line, now: now) { return e }
    if let e = parseDosLine(line) { return e }
    if looksLikeFacts(line) { return parseFactsLine(line) }
    return nil
  }

  static func looksLikeFacts(_ line: String) -> Bool {
    let trimmed = line.hasPrefix(" ") ? String(line.dropFirst()) : line
    guard let sp = trimmed.firstIndex(of: " ") else { return false }
    let facts = trimmed[..<sp].lowercased()
    return facts.contains("=") && facts.contains(";")
  }

  /// RFC 3659 facts line (`type=file;size=3;modify=20240101000000; name`). MLST lines inside
  /// a `250-` reply carry one leading space, which is tolerated.
  public static func parseFactsLine(_ raw: String) -> FtpListEntry? {
    var line = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
    if line.hasPrefix(" ") { line.removeFirst() }
    guard let sp = line.firstIndex(of: " ") else { return nil }
    let factsPart = line[..<sp]
    var name = String(line[line.index(after: sp)...])
    var facts: [String: String] = [:]
    for token in factsPart.split(separator: ";") {
      guard let eq = token.firstIndex(of: "=") else { continue }
      let k = token[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
      let v = token[token.index(after: eq)...].trimmingCharacters(in: .whitespaces)
      facts[k] = v
    }
    let rawType = facts["type"] ?? "file"
    let type = rawType.lowercased()
    if type == "cdir" || type == "pdir" { return nil }
    // Some servers return full paths in MLSD/MLST; keep the last component.
    if name.contains("/") {
      let comps = name.split(separator: "/")
      name = comps.last.map(String.init) ?? ""
    }
    guard isAcceptableName(name) else { return nil }
    let isLink = type.hasPrefix("os.unix=slink") || type.hasPrefix("os.unix=symlink")
    let isDir = type == "dir"
    let size = Int64(facts["size"] ?? facts["sizd"] ?? "") ?? 0
    let modified = facts["modify"].flatMap(FtpTime.parseTimestamp)
    var target: String? = nil
    if isLink, let colon = rawType.firstIndex(of: ":") {
      target = String(rawType[rawType.index(after: colon)...])
    }
    return FtpListEntry(
      name: name, isDirectory: isDir, size: isDir ? 0 : size, modified: modified,
      isSymlink: isLink, linkTarget: target, permissions: facts["perm"] ?? facts["unix.mode"])
  }

  private struct Token {
    let text: Substring
    let end: String.Index
  }

  private static func tokenize(_ line: String, maxTokens: Int) -> [Token] {
    var tokens: [Token] = []
    var i = line.startIndex
    while i < line.endIndex && tokens.count < maxTokens {
      while i < line.endIndex && (line[i] == " " || line[i] == "\t") { i = line.index(after: i) }
      if i >= line.endIndex { break }
      let start = i
      while i < line.endIndex && line[i] != " " && line[i] != "\t" { i = line.index(after: i) }
      tokens.append(Token(text: line[start..<i], end: i))
    }
    return tokens
  }

  private static func isDigits(_ s: Substring) -> Bool {
    !s.isEmpty && s.allSatisfy { $0.isASCII && $0.isNumber }
  }

  private static func parseClock(_ s: Substring) -> (Int, Int)? {
    let parts = s.split(separator: ":")
    guard parts.count == 2, parts[0].count <= 2, parts[1].count == 2, let h = Int(parts[0]),
      let m = Int(parts[1]), (0...23).contains(h), (0...59).contains(m)
    else { return nil }
    return (h, m)
  }

  /// Unix `ls -l` style LIST line. Handles optional group column, `Mon dd HH:mm` (year
  /// inferred, rolled back when in the future) and `Mon dd yyyy` dates, ISO
  /// `yyyy-mm-dd HH:MM` dates, symlinks (`name -> target`) and names with spaces.
  public static func parseUnixLine(_ line: String, now: Date = Date()) -> FtpListEntry? {
    guard let first = line.first, "-dlcbpsD".contains(first) else { return nil }
    let tokens = tokenize(line, maxTokens: 12)
    guard tokens.count >= 6 else { return nil }
    let perms = tokens[0].text
    guard perms.count >= 10 else { return nil }
    let modeChars = perms.dropFirst().prefix(9)
    guard modeChars.allSatisfy({ "rwxsStTl-".contains($0) }) else { return nil }

    var modified: Date? = nil
    var size: Int64 = 0
    var nameStart: String.Index? = nil
    let nowParts = FtpTime.parts(now)

    var i = 2
    while i + 1 < tokens.count {
      let t = tokens[i].text
      // `Mon dd HH:mm|yyyy name`
      if let month = FtpTime.monthIndex(String(t)), t.count == 3, i + 2 < tokens.count,
        isDigits(tokens[i + 1].text), let day = Int(tokens[i + 1].text), (1...31).contains(day),
        isDigits(tokens[i - 1].text)
      {
        let ty = tokens[i + 2].text
        if let hm = parseClock(ty) {
          let (h, m) = hm
          var d = FtpTime.date(
            .init(year: nowParts.year, month: month, day: day, hour: h, minute: m, second: 0))
          if let dd = d, dd > now.addingTimeInterval(2 * 86400) {
            d = FtpTime.date(
              .init(year: nowParts.year - 1, month: month, day: day, hour: h, minute: m, second: 0))
          }
          modified = d
        } else if ty.count == 4, isDigits(ty), let y = Int(ty) {
          modified = FtpTime.date(
            .init(year: y, month: month, day: day, hour: 0, minute: 0, second: 0))
        } else {
          i += 1
          continue
        }
        size = Int64(tokens[i - 1].text) ?? 0
        nameStart = tokens[i + 2].end
        break
      }
      // `yyyy-mm-dd HH:MM name` (ls --time-style=long-iso)
      let iso = t.split(separator: "-")
      if iso.count == 3, iso[0].count == 4, isDigits(iso[0]), isDigits(iso[1]), isDigits(iso[2]),
        let hm = parseClock(tokens[i + 1].text), isDigits(tokens[i - 1].text)
      {
        let (h, m) = hm
        modified = FtpTime.date(
          .init(
            year: Int(iso[0]) ?? 0, month: Int(iso[1]) ?? 0, day: Int(iso[2]) ?? 0, hour: h,
            minute: m, second: 0))
        size = Int64(tokens[i - 1].text) ?? 0
        nameStart = tokens[i + 1].end
        break
      }
      i += 1
    }
    guard var start = nameStart, start < line.endIndex else { return nil }
    // Exactly one separator character precedes the name (names may start with spaces).
    start = line.index(after: start)
    guard start < line.endIndex else { return nil }
    var name = String(line[start...])
    let isLink = first == "l"
    var target: String? = nil
    if isLink, let arrow = name.range(of: " -> ") {
      target = String(name[arrow.upperBound...])
      name = String(name[..<arrow.lowerBound])
    }
    guard isAcceptableName(name) else { return nil }
    let isDir = first == "d" || first == "D"
    return FtpListEntry(
      name: name, isDirectory: isDir, size: isDir ? 0 : size, modified: modified,
      isSymlink: isLink, linkTarget: target, permissions: String(perms))
  }

  private static let dosRegex: NSRegularExpression? = try? NSRegularExpression(
    pattern:
      "^(\\d{1,2})-(\\d{1,2})-(\\d{2,4})\\s+(\\d{1,2}):(\\d{2})\\s*([AaPp][Mm])?\\s+(<DIR>|<dir>|\\d+)\\s(.+)$"
  )

  /// DOS / IIS LIST line: `01-02-23  10:15AM       <DIR>          name` or
  /// `01-02-2023  22:15  12345 name.txt` (month-day-year).
  public static func parseDosLine(_ line: String) -> FtpListEntry? {
    guard let re = dosRegex else { return nil }
    let ns = line as NSString
    guard let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else {
      return nil
    }
    func g(_ i: Int) -> String? {
      let r = m.range(at: i)
      return r.location == NSNotFound ? nil : ns.substring(with: r)
    }
    guard let mon = g(1).flatMap({ Int($0) }), let day = g(2).flatMap({ Int($0) }),
      var year = g(3).flatMap({ Int($0) }), var hour = g(4).flatMap({ Int($0) }),
      let minute = g(5).flatMap({ Int($0) }), let sizeOrDir = g(7), var name = g(8)
    else { return nil }
    if year < 100 { year += year < 70 ? 2000 : 1900 }
    if let ampm = g(6)?.uppercased() {
      if ampm == "PM" && hour < 12 { hour += 12 }
      if ampm == "AM" && hour == 12 { hour = 0 }
    }
    // IIS pads the name column with spaces after a fixed-width size field.
    while name.hasPrefix(" ") { name.removeFirst() }
    guard isAcceptableName(name) else { return nil }
    let isDir = sizeOrDir.uppercased() == "<DIR>"
    let modified = FtpTime.date(
      .init(year: year, month: mon, day: day, hour: hour, minute: minute, second: 0))
    return FtpListEntry(
      name: name, isDirectory: isDir, size: isDir ? 0 : (Int64(sizeOrDir) ?? 0),
      modified: modified)
  }

  static func isAcceptableName(_ name: String) -> Bool {
    if name.isEmpty || name == "." || name == ".." { return false }
    if name.contains("/") || name.contains("\0") { return false }
    return true
  }
}
