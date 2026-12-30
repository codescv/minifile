import Foundation

/// Pure POSIX-style virtual path helpers shared by every VFS backend and server.
///
/// Virtual paths are always absolute (`/`, `/a/b`), use `/` as the separator, and never
/// contain `.` or `..` components after `normalize(_:)`.
public enum VfsPath {
  public static let root = "/"

  /// Normalizes `raw` into an absolute path. `..` above the root is clamped to `/`
  /// (server semantics: `CWD ..` at the root stays at the root).
  public static func normalize(_ raw: String) -> String {
    var stack: [String] = []
    for comp in raw.replacingOccurrences(of: "\\", with: "/").split(
      separator: "/", omittingEmptySubsequences: true)
    {
      switch comp {
      case ".": continue
      case "..": if !stack.isEmpty { stack.removeLast() }
      default: stack.append(String(comp))
      }
    }
    return "/" + stack.joined(separator: "/")
  }

  /// Resolves `raw` against `cwd` (absolute `raw` ignores `cwd`) and normalizes.
  public static func resolve(_ raw: String, cwd: String) -> String {
    if raw.hasPrefix("/") { return normalize(raw) }
    return normalize(cwd + "/" + raw)
  }

  public static func components(_ path: String) -> [String] {
    normalize(path).split(separator: "/").map(String.init)
  }

  public static func join(_ base: String, _ name: String) -> String {
    normalize(base + "/" + name)
  }

  public static func parent(_ path: String) -> String {
    var comps = components(path)
    if comps.isEmpty { return root }
    comps.removeLast()
    return "/" + comps.joined(separator: "/")
  }

  public static func name(_ path: String) -> String {
    components(path).last ?? ""
  }

  public static func isRoot(_ path: String) -> Bool { normalize(path) == root }

  /// True when `candidate` equals `ancestor` or lives below it.
  public static func isSameOrDescendant(_ candidate: String, of ancestor: String) -> Bool {
    let c = normalize(candidate)
    let a = normalize(ancestor)
    if a == root { return true }
    return c == a || c.hasPrefix(a + "/")
  }

  public static func isStrictDescendant(_ candidate: String, of ancestor: String) -> Bool {
    let c = normalize(candidate)
    return c != normalize(ancestor) && isSameOrDescendant(c, of: ancestor)
  }

  /// Relative path of `child` below `base` (no leading slash) or nil when outside.
  public static func relative(_ child: String, to base: String) -> String? {
    let c = normalize(child)
    let b = normalize(base)
    guard isSameOrDescendant(c, of: b) else { return nil }
    if c == b { return "" }
    return b == root ? String(c.dropFirst()) : String(c.dropFirst(b.count + 1))
  }

  /// Validates a single entry name for creation/rename.
  public static func isValidName(_ name: String) -> Bool {
    if name.isEmpty || name == "." || name == ".." { return false }
    if name.utf8.count > 255 { return false }
    if name.contains("/") || name.contains("\\") || name.contains("\0") { return false }
    if name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) { return false }
    return true
  }

  /// Validates an untrusted *relative* path (ZIP entry names, peer transfer `relPath`).
  /// Returns the cleaned relative path (`a/b/c`) or nil if it is absolute, contains `..`,
  /// a Windows drive letter, NUL/control characters, or empty components.
  /// This is the Zip-Slip / path-traversal gate: it never clamps, it rejects.
  public static func safeRelativePath(_ raw: String, allowTrailingSlash: Bool = true) -> String? {
    var s = raw.replacingOccurrences(of: "\\", with: "/")
    if s.isEmpty || s.hasPrefix("/") { return nil }
    if s.count >= 2, s[s.index(s.startIndex, offsetBy: 1)] == ":" { return nil }
    if allowTrailingSlash { while s.hasSuffix("/") { s.removeLast() } }
    if s.isEmpty { return nil }
    var out: [String] = []
    for comp in s.split(separator: "/", omittingEmptySubsequences: false) {
      let c = String(comp)
      if c.isEmpty || c == "." { continue }
      if c == ".." { return nil }
      if !isValidName(c) { return nil }
      out.append(c)
    }
    return out.isEmpty ? nil : out.joined(separator: "/")
  }

  public static func isHiddenName(_ name: String) -> Bool { name.hasPrefix(".") }

  public static func splitExtension(_ name: String) -> (base: String, ext: String) {
    guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
    return (String(name[..<dot]), String(name[dot...]))
  }

  public static func fileExtension(_ name: String) -> String {
    let ext = splitExtension(name).ext
    return ext.isEmpty ? "" : String(ext.dropFirst()).lowercased()
  }

  /// `report.pdf` -> `report (1).pdf`, `report (2).pdf`, ... until `exists` returns false.
  public static func uniqueName(_ name: String, isDirectory: Bool = false, exists: (String) -> Bool)
    -> String
  {
    if !exists(name) { return name }
    let (base, ext) = isDirectory ? (name, "") : splitExtension(name)
    var i = 1
    while true {
      let candidate = "\(base) (\(i))\(ext)"
      if !exists(candidate) { return candidate }
      i += 1
    }
  }

  /// Natural ("file2" < "file10"), case-insensitive comparison used for name sorting.
  public static func naturalLess(_ a: String, _ b: String) -> Bool {
    a.compare(b, options: [.caseInsensitive, .numeric, .widthInsensitive]) == .orderedAscending
  }
}

/// Human formatting helpers shared by UI and web UI.
public enum ByteFormat {
  public static func string(_ bytes: Int64) -> String {
    if bytes < 0 { return "—" }
    if bytes < 1024 { return "\(bytes) B" }
    let units = ["KB", "MB", "GB", "TB", "PB"]
    var value = Double(bytes) / 1024
    var idx = 0
    while value >= 1024 && idx < units.count - 1 {
      value /= 1024
      idx += 1
    }
    return value >= 100
      ? String(format: "%.0f %@", value, units[idx]) : String(format: "%.1f %@", value, units[idx])
  }
}
