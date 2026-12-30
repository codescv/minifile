import Darwin
import Foundation

/// Backend family of a mounted virtual file system.
public enum VfsKind: String, Codable, Sendable, CaseIterable {
  /// App sandbox `Documents` (shared via Files.app / Finder with `UIFileSharingEnabled`).
  case local
  /// Folders / USB OTG drives mounted through the document picker (security-scoped bookmark).
  case external
  /// Remote FTP server (pure-Swift client).
  case ftp
  /// Google Drive REST v3.
  case gdrive
  /// Unified iCloud (iCloud Drive RW + iCloud Photos RO).
  case icloud
}

/// Coarse file classification driving icons and the built-in viewers.
public enum FileKind: String, Sendable, CaseIterable {
  case folder, image, video, audio, pdf, text, archive, document, other

  public static func classify(name: String, isDirectory: Bool) -> FileKind {
    if isDirectory { return .folder }
    let ext = VfsPath.fileExtension(name)
    if imageExts.contains(ext) { return .image }
    if videoExts.contains(ext) { return .video }
    if audioExts.contains(ext) { return .audio }
    if ext == "pdf" { return .pdf }
    if textExts.contains(ext) { return .text }
    if archiveExts.contains(ext) { return .archive }
    if docExts.contains(ext) { return .document }
    return .other
  }

  static let imageExts: Set<String> = [
    "jpg", "jpeg", "png", "gif", "heic", "heif", "webp", "bmp", "tif", "tiff", "ico",
  ]
  static let videoExts: Set<String> = ["mp4", "m4v", "mov", "3gp", "avi", "mkv", "webm", "ts"]
  static let audioExts: Set<String> = [
    "mp3", "m4a", "aac", "wav", "flac", "ogg", "opus", "aiff", "caf", "amr",
  ]
  static let textExts: Set<String> = [
    "txt", "md", "markdown", "json", "xml", "yaml", "yml", "csv", "tsv", "log", "ini", "conf",
    "cfg", "toml", "swift", "kt", "kts", "java", "c", "h", "cc", "cpp", "hpp", "m", "mm", "py",
    "js", "ts", "tsx", "jsx", "css", "html", "htm", "sh", "bash", "zsh", "go", "rs", "rb", "php",
    "sql", "gradle", "properties", "srt", "vtt", "ass", "bzl", "proto", "gitignore", "env",
  ]
  static let archiveExts: Set<String> = ["zip", "jar", "apk", "ipa", "cbz", "epub"]
  static let docExts: Set<String> = [
    "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "rtf", "odt",
  ]

  public var systemImage: String {
    switch self {
    case .folder: return "folder.fill"
    case .image: return "photo"
    case .video: return "film"
    case .audio: return "music.note"
    case .pdf: return "doc.richtext"
    case .text: return "doc.text"
    case .archive: return "doc.zipper"
    case .document: return "doc"
    case .other: return "doc"
    }
  }
}

/// A single directory entry from any backend.
public struct VfsNode: Hashable, Sendable, Identifiable {
  public var path: String
  public var name: String
  public var isDirectory: Bool
  /// Byte size; `-1` when the backend cannot know it before reading (e.g. exports).
  public var size: Int64
  public var modified: Date?
  public var mimeType: String?
  /// Backend-native identifier (e.g. Google Drive file id).
  public var remoteId: String?

  public init(
    path: String, name: String? = nil, isDirectory: Bool, size: Int64 = 0, modified: Date? = nil,
    mimeType: String? = nil, remoteId: String? = nil
  ) {
    self.path = VfsPath.normalize(path)
    self.name = name ?? VfsPath.name(path)
    self.isDirectory = isDirectory
    self.size = size
    self.modified = modified
    self.mimeType = mimeType
    self.remoteId = remoteId
  }

  public var id: String { path }
  public var isHidden: Bool { VfsPath.isHiddenName(name) }
  public var kind: FileKind { FileKind.classify(name: name, isDirectory: isDirectory) }
  public var isSizeKnown: Bool { isDirectory || size >= 0 }
  /// Size clamped to zero for totals / progress.
  public var knownSize: Int64 { max(0, size) }
}

public struct StorageUsage: Sendable, Equatable {
  public var total: Int64
  public var free: Int64
  public init(total: Int64, free: Int64) {
    self.total = total
    self.free = free
  }
  public var used: Int64 { max(0, total - free) }
  public var fraction: Double { total > 0 ? Double(used) / Double(total) : 0 }
}

public enum VfsError: Error, LocalizedError, Equatable {
  case notFound(String)
  case alreadyExists(String)
  case notADirectory(String)
  case isADirectory(String)
  case notEmpty(String)
  case invalidName(String)
  case accessDenied(String)
  case pathTraversal(String)
  case readOnly
  case unsupported(String)
  case io(String)
  case cancelled
  case remote(String)

  public var errorDescription: String? {
    switch self {
    case .notFound(let p): return L10n.fmt(.vfsNotFoundFmt, p)
    case .alreadyExists(let p): return L10n.fmt(.vfsAlreadyExistsFmt, p)
    case .notADirectory(let p): return L10n.fmt(.vfsNotADirectoryFmt, p)
    case .isADirectory(let p): return L10n.fmt(.vfsIsADirectoryFmt, p)
    case .notEmpty(let p): return L10n.fmt(.vfsNotEmptyFmt, p)
    case .invalidName(let n): return L10n.fmt(.vfsInvalidNameFmt, n)
    case .accessDenied(let m): return L10n.fmt(.vfsAccessDeniedFmt, m)
    case .pathTraversal(let p): return L10n.fmt(.vfsPathTraversalFmt, p)
    case .readOnly: return L10n.tr(.vfsReadOnly)
    case .unsupported(let m): return L10n.fmt(.vfsUnsupportedFmt, m)
    case .io(let m): return m
    case .cancelled: return L10n.tr(.cancelled)
    case .remote(let m): return m
    }
  }
}

/// Pull-based byte source. `read` returns an empty `Data` at EOF.
public protocol VfsReadStream: AnyObject, Sendable {
  func read(maxLength: Int) async throws -> Data
  func close() async
}

extension VfsReadStream {
  /// Drains the stream into memory (tests, small text files).
  public func readAll(limit: Int = 512 * 1024 * 1024) async throws -> Data {
    var out = Data()
    do {
      while true {
        try Task.checkCancellation()
        let chunk = try await read(maxLength: 256 * 1024)
        if chunk.isEmpty { break }
        out.append(chunk)
        if out.count > limit { throw VfsError.io("Stream exceeds \(limit) bytes") }
      }
      await close()
      return out
    } catch {
      await close()
      throw error
    }
  }
}

/// In-memory stream.
public final class DataReadStream: VfsReadStream, @unchecked Sendable {
  private let data: Data
  private var offset: Int
  private let lock = NSLock()

  public init(_ data: Data, offset: Int = 0) {
    self.data = data
    self.offset = min(max(0, offset), data.count)
  }

  public func read(maxLength: Int) async throws -> Data { readSync(maxLength) }

  private func readSync(_ maxLength: Int) -> Data {
    lock.lock()
    defer { lock.unlock() }
    let n = min(maxLength, data.count - offset)
    guard n > 0 else { return Data() }
    let start = data.startIndex + offset
    let chunk = data.subdata(in: start..<(start + n))
    offset += n
    return chunk
  }

  public func close() async {}
}

/// File-backed stream with optional start offset and byte limit (HTTP `Range`).
public final class FileReadStream: VfsReadStream, @unchecked Sendable {
  private var fd: Int32
  private var remaining: Int64?
  private let lock = NSLock()
  private var closed = false

  public init(url: URL, offset: Int64 = 0, limit: Int64? = nil) throws {
    let descriptor = Darwin.open(url.path, O_RDONLY)
    guard descriptor >= 0 else {
      throw VfsError.notFound(url.path)
    }
    if offset > 0 {
      if Darwin.lseek(descriptor, off_t(offset), SEEK_SET) < 0 {
        let msg = String(cString: strerror(errno))
        _ = Darwin.close(descriptor)
        throw VfsError.io("Seek failed: \(msg)")
      }
    }
    fd = descriptor
    remaining = limit
  }

  public func read(maxLength: Int) async throws -> Data { try readSync(maxLength) }

  private func readSync(_ maxLength: Int) throws -> Data {
    lock.lock()
    defer { lock.unlock() }
    if closed || fd < 0 { return Data() }
    var n = max(0, maxLength)
    if let r = remaining {
      if r <= 0 { return Data() }
      n = Int(min(Int64(n), r))
    }
    guard n > 0 else { return Data() }
    return try autoreleasepool {
      var buf = Data(count: n)
      var got = 0
      try buf.withUnsafeMutableBytes { raw in
        guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
        while true {
          let readCount = Darwin.read(fd, base, n)
          if readCount >= 0 {
            got = readCount
            break
          }
          if errno == EINTR { continue }
          throw VfsError.io("Read failed: \(String(cString: strerror(errno)))")
        }
      }
      if got == 0 { return Data() }
      if got < n { buf.count = got }
      if let r = remaining { remaining = r - Int64(got) }
      return buf
    }
  }

  public func close() async { closeSync() }

  private func closeSync() {
    lock.lock()
    defer { lock.unlock() }
    if !closed {
      closed = true
      if fd >= 0 {
        _ = Darwin.close(fd)
        fd = -1
      }
    }
  }

  deinit {
    if !closed && fd >= 0 {
      _ = Darwin.close(fd)
      fd = -1
    }
  }
}

/// Byte-progress callback (cumulative bytes for the current file).
public typealias ByteProgress = @Sendable (Int64) -> Void

/// The unified virtual file system implemented by Local / External / FTP / Google Drive.
///
/// All paths are absolute virtual POSIX paths relative to the backend's root (`/` = root).
public protocol VirtualFileSystem: AnyObject, Sendable {
  /// Stable identifier (`local`, `ext:<uuid>`, `ftp:<uuid>`, `gdrive:<uuid>`).
  var id: String { get }
  var displayName: String { get }
  var kind: VfsKind { get }
  var isReadOnly: Bool { get }
  /// Per-path writeability check (protocol requirement so existential `any VirtualFileSystem`
  /// dynamically dispatches to per-subtree read-only backends like `ICloudFileSystem`).
  func isReadOnly(at path: String) -> Bool

  func list(_ path: String) async throws -> [VfsNode]
  func stat(_ path: String) async throws -> VfsNode
  func exists(_ path: String) async -> Bool
  /// Creates one directory (parent must exist). Throws `alreadyExists`.
  func createDirectory(_ path: String) async throws
  /// Deletes a file or a directory tree.
  func delete(_ path: String) async throws
  /// Renames / moves inside this backend. Throws `alreadyExists` if `to` exists.
  func move(_ from: String, to: String) async throws
  /// Server-side copy inside this backend; throws `.unsupported` when unavailable
  /// (callers then fall back to streaming via `FileOperations`).
  func copy(_ from: String, to: String) async throws
  func openRead(_ path: String, offset: Int64) async throws -> VfsReadStream
  /// Creates or replaces a file with the contents of `source`.
  func writeFile(
    _ path: String, from source: VfsReadStream, expectedSize: Int64?, progress: ByteProgress?)
    async throws
  /// A directly readable local file URL when the backend is local-disk backed.
  func localURL(for path: String) -> URL?
  func storageUsage() async -> StorageUsage?
  /// Recursive name search below `root`.
  func search(_ root: String, query: String, limit: Int) async throws -> [VfsNode]
  /// Best-effort modification-time preservation (peer transfer, FTP MFMT).
  func setModified(_ path: String, date: Date) async
}

extension VirtualFileSystem {
  public func isReadOnly(at path: String) -> Bool { isReadOnly }

  public func exists(_ path: String) async -> Bool {
    (try? await stat(path)) != nil
  }

  public func copy(_ from: String, to: String) async throws {
    throw VfsError.unsupported("server-side copy")
  }

  public func localURL(for path: String) -> URL? { nil }

  public func storageUsage() async -> StorageUsage? { nil }

  public func setModified(_ path: String, date: Date) async {}

  public func search(_ root: String, query: String, limit: Int) async throws -> [VfsNode] {
    try await VfsSearch.breadthFirst(self, root: root, query: query, limit: limit)
  }

  /// Convenience: write an in-memory blob.
  public func writeData(_ path: String, _ data: Data) async throws {
    try await writeFile(
      path, from: DataReadStream(data), expectedSize: Int64(data.count), progress: nil)
  }

  /// Convenience: read a whole file into memory.
  public func readData(_ path: String, limit: Int = 512 * 1024 * 1024) async throws -> Data {
    try await openRead(path, offset: 0).readAll(limit: limit)
  }

  /// Recursively walks `path` (pre-order, directories before their children).
  public func walk(_ path: String) async throws -> [VfsNode] {
    var out: [VfsNode] = []
    var queue = [VfsPath.normalize(path)]
    while !queue.isEmpty {
      let dir = queue.removeFirst()
      for child in try await list(dir) {
        out.append(child)
        if child.isDirectory { queue.append(child.path) }
      }
    }
    return out
  }
}

public enum VfsSearch {
  public static func matches(_ name: String, query: String) -> Bool {
    let q = query.trimmingCharacters(in: .whitespaces)
    if q.isEmpty { return true }
    if q.contains("*") || q.contains("?") {
      return wildcard(name.lowercased(), q.lowercased())
    }
    return name.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil
  }

  static func wildcard(_ s: String, _ p: String) -> Bool {
    let s = Array(s)
    let p = Array(p)
    var si = 0
    var pi = 0
    var star = -1
    var mark = 0
    while si < s.count {
      if pi < p.count && (p[pi] == "?" || p[pi] == s[si]) {
        si += 1
        pi += 1
      } else if pi < p.count && p[pi] == "*" {
        star = pi
        mark = si
        pi += 1
      } else if star >= 0 {
        pi = star + 1
        mark += 1
        si = mark
      } else {
        return false
      }
    }
    while pi < p.count && p[pi] == "*" { pi += 1 }
    return pi == p.count
  }

  public static func breadthFirst(
    _ fs: VirtualFileSystem, root: String, query: String, limit: Int, maxDirs: Int = 5000
  ) async throws -> [VfsNode] {
    var results: [VfsNode] = []
    var queue = [VfsPath.normalize(root)]
    var visited = 0
    while !queue.isEmpty && results.count < limit && visited < maxDirs {
      try Task.checkCancellation()
      let dir = queue.removeFirst()
      visited += 1
      guard let children = try? await fs.list(dir) else { continue }
      for child in children {
        if matches(child.name, query: query) {
          results.append(child)
          if results.count >= limit { break }
        }
        if child.isDirectory { queue.append(child.path) }
      }
    }
    return results
  }
}

/// Sorting shared by the browser UI and the web UI.
public enum SortField: String, CaseIterable, Codable, Sendable {
  case name, size, date, type
}

extension Array where Element == VfsNode {
  public func sorted(by field: SortField, ascending: Bool, foldersFirst: Bool = true) -> [VfsNode] {
    func lessThan(_ a: VfsNode, _ b: VfsNode) -> Bool {
      switch field {
      case .name:
        return VfsPath.naturalLess(a.name, b.name)
      case .size:
        return a.size == b.size ? VfsPath.naturalLess(a.name, b.name) : a.size < b.size
      case .date:
        let da = a.modified ?? .distantPast
        let db = b.modified ?? .distantPast
        return da == db ? VfsPath.naturalLess(a.name, b.name) : da < db
      case .type:
        let ea = VfsPath.fileExtension(a.name)
        let eb = VfsPath.fileExtension(b.name)
        return ea == eb ? VfsPath.naturalLess(a.name, b.name) : ea < eb
      }
    }
    return sorted { a, b in
      if foldersFirst && a.isDirectory != b.isDirectory { return a.isDirectory }
      return ascending ? lessThan(a, b) : lessThan(b, a)
    }
  }
}

/// MIME type guessing used by HTTP server and Drive uploads.
public enum MimeTypes {
  public static func guess(_ name: String) -> String {
    switch VfsPath.fileExtension(name) {
    case "txt", "log", "ini", "conf", "cfg", "md", "markdown", "csv", "srt", "vtt":
      return "text/plain; charset=utf-8"
    case "html", "htm": return "text/html; charset=utf-8"
    case "css": return "text/css; charset=utf-8"
    case "js": return "application/javascript; charset=utf-8"
    case "json": return "application/json"
    case "xml": return "application/xml"
    case "pdf": return "application/pdf"
    case "zip", "cbz": return "application/zip"
    case "jpg", "jpeg": return "image/jpeg"
    case "png": return "image/png"
    case "gif": return "image/gif"
    case "webp": return "image/webp"
    case "heic": return "image/heic"
    case "bmp": return "image/bmp"
    case "svg": return "image/svg+xml"
    case "mp4", "m4v": return "video/mp4"
    case "mov": return "video/quicktime"
    case "webm": return "video/webm"
    case "mkv": return "video/x-matroska"
    case "mp3": return "audio/mpeg"
    case "m4a", "aac": return "audio/mp4"
    case "wav": return "audio/wav"
    case "flac": return "audio/flac"
    case "ogg", "opus": return "audio/ogg"
    case "apk": return "application/vnd.android.package-archive"
    case "epub": return "application/epub+zip"
    default: return "application/octet-stream"
    }
  }
}
