import Compression
import Foundation

/// Table-driven CRC-32 (IEEE 802.3, reflected 0xEDB88320) as used by ZIP.
public struct CRC32: Sendable {
  private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
    var c = UInt32(i)
    for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1) }
    return c
  }

  public private(set) var value: UInt32 = 0
  public init() {}

  public mutating func update(_ data: Data) {
    var c = ~value
    data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
      for b in buf { c = CRC32.table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
    }
    value = ~c
  }

  public static func checksum(_ data: Data) -> UInt32 {
    var c = CRC32()
    c.update(data)
    return c.value
  }
}

public enum ZipError: Error, LocalizedError, Equatable {
  case notAZip
  case corrupt(String)
  case unsupportedMethod(UInt16)
  case encrypted(String)
  case unsafeEntryPath(String)
  case crcMismatch(String)
  case tooLarge(String)
  case limitExceeded(String)

  public var errorDescription: String? {
    switch self {
    case .notAZip: return "Not a ZIP archive"
    case .corrupt(let m): return "Corrupt ZIP archive: \(m)"
    case .unsupportedMethod(let m): return "Unsupported ZIP compression method \(m)"
    case .encrypted(let n): return "Encrypted entries are not supported: \(n)"
    case .unsafeEntryPath(let n): return "Blocked unsafe ZIP entry path (Zip-Slip): \(n)"
    case .crcMismatch(let n): return "CRC mismatch while extracting \(n)"
    case .tooLarge(let n): return "Entry too large for ZIP32: \(n)"
    case .limitExceeded(let m): return "Archive exceeds safety limits (possible zip bomb): \(m)"
    }
  }
}

/// Zip-bomb / resource limits applied when reading archives.
public struct ZipLimits: Sendable, Equatable {
  /// Maximum uncompressed bytes for a single entry.
  public var maxEntryBytes: UInt64
  /// Maximum total uncompressed bytes for one extraction.
  public var maxTotalBytes: UInt64
  /// Maximum entry count.
  public var maxEntries: Int
  /// Maximum inflation ratio for entries larger than 1 MiB (DEFLATE tops out near 1032:1).
  public var maxRatio: UInt64

  public init(
    maxEntryBytes: UInt64 = 8 << 30, maxTotalBytes: UInt64 = 64 << 30, maxEntries: Int = 200_000,
    maxRatio: UInt64 = 1100
  ) {
    self.maxEntryBytes = maxEntryBytes
    self.maxTotalBytes = maxTotalBytes
    self.maxEntries = maxEntries
    self.maxRatio = maxRatio
  }

  public static let `default` = ZipLimits()

  /// Validates one entry's declared sizes.
  public func check(_ e: ZipEntry) throws {
    if e.uncompressedSize > maxEntryBytes {
      throw ZipError.limitExceeded("\(e.name) declares \(e.uncompressedSize) bytes")
    }
    if e.method == 8, e.uncompressedSize > (1 << 20) {
      let (limit, overflow) = max(e.compressedSize, 1).multipliedReportingOverflow(by: maxRatio)
      if !overflow && e.uncompressedSize > limit {
        throw ZipError.limitExceeded("\(e.name) inflation ratio too high")
      }
    }
  }
}

// MARK: - Little-endian helpers

extension Data {
  fileprivate mutating func le16(_ v: UInt16) {
    append(UInt8(v & 0xFF))
    append(UInt8(v >> 8))
  }
  fileprivate mutating func le32(_ v: UInt32) {
    for s in stride(from: 0, to: 32, by: 8) { append(UInt8((v >> UInt32(s)) & 0xFF)) }
  }
  fileprivate mutating func le64(_ v: UInt64) {
    for s in stride(from: 0, to: 64, by: 8) { append(UInt8((v >> UInt64(s)) & 0xFF)) }
  }
  fileprivate func u16(_ o: Int) -> UInt16 {
    let b = startIndex + o
    return UInt16(self[b]) | UInt16(self[b + 1]) << 8
  }
  fileprivate func u32(_ o: Int) -> UInt32 {
    let b = startIndex + o
    return UInt32(self[b]) | UInt32(self[b + 1]) << 8 | UInt32(self[b + 2]) << 16
      | UInt32(self[b + 3]) << 24
  }
  fileprivate func u64(_ o: Int) -> UInt64 {
    UInt64(u32(o)) | UInt64(u32(o + 4)) << 32
  }
}

enum DosDateTime {
  static func encode(_ date: Date) -> (time: UInt16, date: UInt16) {
    let cal = Calendar(identifier: .gregorian)
    let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    let year = max(1980, min(2107, c.year ?? 1980))
    let t = UInt16((c.hour ?? 0) << 11 | (c.minute ?? 0) << 5 | ((c.second ?? 0) / 2))
    let d = UInt16((year - 1980) << 9 | (c.month ?? 1) << 5 | (c.day ?? 1))
    return (t, d)
  }

  static func decode(time: UInt16, date: UInt16) -> Date? {
    var c = DateComponents()
    c.year = Int(date >> 9) + 1980
    c.month = max(1, Int((date >> 5) & 0x0F))
    c.day = max(1, Int(date & 0x1F))
    c.hour = Int(time >> 11)
    c.minute = Int((time >> 5) & 0x3F)
    c.second = Int(time & 0x1F) * 2
    return Calendar(identifier: .gregorian).date(from: c)
  }
}

/// Mutable byte box captured by `Compression` filter callbacks.
final class ByteBox: @unchecked Sendable {
  var data = Data()
}

// MARK: - Writer

/// Streaming ZIP writer (no seeking): local headers use the data-descriptor flag (bit 3)
/// and UTF-8 names (bit 11); payloads are raw DEFLATE via Apple `Compression` (`.zlib`,
/// which emits RFC 1951 raw deflate). The central directory upgrades to ZIP64 when the
/// archive offset exceeds 4 GiB.
public final class ZipStreamWriter: @unchecked Sendable {
  private struct Central {
    var name: Data
    var isDir: Bool
    var method: UInt16
    var time: UInt16
    var date: UInt16
    var crc: UInt32
    var csize: UInt64
    var usize: UInt64
    var offset: UInt64
  }

  private let sink: @Sendable (Data) async throws -> Void
  private var offset: UInt64 = 0
  private var entries: [Central] = []
  private var names = Set<String>()
  private var finished = false

  public init(sink: @escaping @Sendable (Data) async throws -> Void) {
    self.sink = sink
  }

  private func emit(_ d: Data) async throws {
    if d.isEmpty { return }
    try await sink(d)
    offset += UInt64(d.count)
  }

  private func cleanName(_ relPath: String, dir: Bool) throws -> String {
    guard let safe = VfsPath.safeRelativePath(relPath) else {
      throw ZipError.unsafeEntryPath(relPath)
    }
    return dir ? safe + "/" : safe
  }

  private func localHeader(name: Data, method: UInt16, time: UInt16, date: UInt16, flags: UInt16)
    -> Data
  {
    var h = Data()
    h.le32(0x0403_4B50)
    h.le16(20)
    h.le16(flags)
    h.le16(method)
    h.le16(time)
    h.le16(date)
    h.le32(0)
    h.le32(0)
    h.le32(0)
    h.le16(UInt16(name.count))
    h.le16(0)
    h.append(name)
    return h
  }

  public func addDirectory(_ relPath: String, modified: Date) async throws {
    let n = try cleanName(relPath, dir: true)
    guard names.insert(n).inserted else { return }
    let nameData = Data(n.utf8)
    let (t, d) = DosDateTime.encode(modified)
    let start = offset
    try await emit(localHeader(name: nameData, method: 0, time: t, date: d, flags: 0x0800))
    entries.append(
      Central(
        name: nameData, isDir: true, method: 0, time: t, date: d, crc: 0, csize: 0, usize: 0,
        offset: start))
  }

  public func addFile(_ relPath: String, modified: Date, source: VfsReadStream) async throws {
    let n: String
    do {
      n = try cleanName(relPath, dir: false)
    } catch {
      await source.close()
      throw error
    }
    guard names.insert(n).inserted else {
      await source.close()
      return
    }
    let nameData = Data(n.utf8)
    let (t, d) = DosDateTime.encode(modified)
    let start = offset
    let box = ByteBox()
    var crc = CRC32()
    var usize: UInt64 = 0
    var csize: UInt64 = 0
    do {
      try await emit(localHeader(name: nameData, method: 8, time: t, date: d, flags: 0x0808))
      let filter = try OutputFilter(.compress, using: .zlib, bufferCapacity: 64 * 1024) { chunk in
        if let chunk = chunk { box.data.append(chunk) }
      }
      while true {
        try Task.checkCancellation()
        let chunk = try await source.read(maxLength: 256 * 1024)
        if chunk.isEmpty { break }
        crc.update(chunk)
        usize += UInt64(chunk.count)
        try filter.write(chunk)
        if box.data.count >= 64 * 1024 {
          let out = box.data
          box.data = Data()
          csize += UInt64(out.count)
          try await emit(out)
        }
      }
      try filter.finalize()
      let out = box.data
      box.data = Data()
      csize += UInt64(out.count)
      try await emit(out)
      await source.close()
    } catch {
      await source.close()
      throw error
    }
    if usize >= 0xFFFF_FFFF || csize >= 0xFFFF_FFFF { throw ZipError.tooLarge(n) }
    var desc = Data()
    desc.le32(0x0807_4B50)
    desc.le32(crc.value)
    desc.le32(UInt32(csize))
    desc.le32(UInt32(usize))
    try await emit(desc)
    entries.append(
      Central(
        name: nameData, isDir: false, method: 8, time: t, date: d, crc: crc.value, csize: csize,
        usize: usize, offset: start))
  }

  public func addData(_ relPath: String, modified: Date, data: Data) async throws {
    try await addFile(relPath, modified: modified, source: DataReadStream(data))
  }

  public func finish() async throws {
    guard !finished else { return }
    finished = true
    let cdStart = offset
    var cd = Data()
    for e in entries {
      let needs64 = e.offset >= 0xFFFF_FFFF
      var extra = Data()
      if needs64 {
        extra.le16(0x0001)
        extra.le16(8)
        extra.le64(e.offset)
      }
      cd.le32(0x0201_4B50)
      cd.le16(0x031E)  // made by: Unix, spec 3.0
      cd.le16(needs64 ? 45 : 20)
      cd.le16(e.isDir ? 0x0800 : 0x0808)
      cd.le16(e.method)
      cd.le16(e.time)
      cd.le16(e.date)
      cd.le32(e.crc)
      cd.le32(UInt32(e.csize))
      cd.le32(UInt32(e.usize))
      cd.le16(UInt16(e.name.count))
      cd.le16(UInt16(extra.count))
      cd.le16(0)
      cd.le16(0)
      cd.le16(0)
      cd.le32(e.isDir ? (0o040755 << 16) | 0x10 : (0o100644 << 16))
      cd.le32(needs64 ? 0xFFFF_FFFF : UInt32(e.offset))
      cd.append(e.name)
      cd.append(extra)
      if cd.count >= 256 * 1024 {
        try await emit(cd)
        cd = Data()
      }
    }
    try await emit(cd)
    let cdEnd = offset
    let cdSize = cdEnd - cdStart
    let count = UInt64(entries.count)
    let zip64 = cdStart >= 0xFFFF_FFFF || count >= 0xFFFF || cdSize >= 0xFFFF_FFFF
    var tail = Data()
    if zip64 {
      tail.le32(0x0606_4B50)
      tail.le64(44)
      tail.le16(45)
      tail.le16(45)
      tail.le32(0)
      tail.le32(0)
      tail.le64(count)
      tail.le64(count)
      tail.le64(cdSize)
      tail.le64(cdStart)
      tail.le32(0x0706_4B50)
      tail.le32(0)
      tail.le64(cdEnd)
      tail.le32(1)
    }
    tail.le32(0x0605_4B50)
    tail.le16(0)
    tail.le16(0)
    tail.le16(zip64 ? 0xFFFF : UInt16(count))
    tail.le16(zip64 ? 0xFFFF : UInt16(count))
    tail.le32(zip64 ? 0xFFFF_FFFF : UInt32(cdSize))
    tail.le32(zip64 ? 0xFFFF_FFFF : UInt32(cdStart))
    tail.le16(0)
    try await emit(tail)
  }
}

// MARK: - Reader

public struct ZipEntry: Sendable, Hashable {
  public var name: String
  public var isDirectory: Bool
  public var isSymlink: Bool
  public var method: UInt16
  public var flags: UInt16
  public var crc32: UInt32
  public var compressedSize: UInt64
  public var uncompressedSize: UInt64
  public var localHeaderOffset: UInt64
  public var modified: Date?
}

/// Random-access ZIP reader over a local file (central directory + ZIP64), with streaming
/// inflate, CRC verification, bomb protection and Zip-Slip rejection on extraction.
public final class ZipArchiveReader: @unchecked Sendable {
  public let url: URL
  public let entries: [ZipEntry]
  private let fileSize: UInt64

  public init(url: URL) throws {
    self.url = url
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let size = try handle.seekToEnd()
    fileSize = size
    guard size >= 22 else { throw ZipError.notAZip }
    let tailLen = min(size, 65_557)
    try handle.seek(toOffset: size - tailLen)
    guard let tail = try handle.read(upToCount: Int(tailLen)), tail.count >= 22 else {
      throw ZipError.notAZip
    }
    var eocd = -1
    var i = tail.count - 22
    while i >= 0 {
      if tail.u32(i) == 0x0605_4B50 {
        eocd = i
        break
      }
      i -= 1
    }
    guard eocd >= 0 else { throw ZipError.notAZip }
    var count = UInt64(tail.u16(eocd + 10))
    var cdSize = UInt64(tail.u32(eocd + 12))
    var cdOffset = UInt64(tail.u32(eocd + 16))
    if (count == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF) && eocd >= 20,
      tail.u32(eocd - 20) == 0x0706_4B50
    {
      let rec64 = tail.u64(eocd - 20 + 8)
      guard size >= 56, rec64 <= size - 56 else { throw ZipError.corrupt("bad ZIP64 locator") }
      try handle.seek(toOffset: rec64)
      guard let r = try handle.read(upToCount: 56), r.count >= 56, r.u32(0) == 0x0606_4B50 else {
        throw ZipError.corrupt("bad ZIP64 end record")
      }
      count = r.u64(32)
      cdSize = r.u64(40)
      cdOffset = r.u64(48)
    }
    guard cdOffset <= size, cdSize <= size - cdOffset, cdSize < 512 * 1024 * 1024 else {
      throw ZipError.corrupt("central directory out of range")
    }
    try handle.seek(toOffset: cdOffset)
    guard let cd = try handle.read(upToCount: Int(cdSize)), cd.count == Int(cdSize) else {
      throw ZipError.corrupt("truncated central directory")
    }
    var list: [ZipEntry] = []
    var p = 0
    var n: UInt64 = 0
    while n < count && p + 46 <= cd.count {
      guard cd.u32(p) == 0x0201_4B50 else { throw ZipError.corrupt("bad central header") }
      let madeBy = cd.u16(p + 4)
      let flags = cd.u16(p + 8)
      let method = cd.u16(p + 10)
      let time = cd.u16(p + 12)
      let date = cd.u16(p + 14)
      let crc = cd.u32(p + 16)
      var csize = UInt64(cd.u32(p + 20))
      var usize = UInt64(cd.u32(p + 24))
      let nameLen = Int(cd.u16(p + 28))
      let extraLen = Int(cd.u16(p + 30))
      let commentLen = Int(cd.u16(p + 32))
      let external = cd.u32(p + 38)
      var lho = UInt64(cd.u32(p + 42))
      guard p + 46 + nameLen + extraLen + commentLen <= cd.count else {
        throw ZipError.corrupt("central entry overflow")
      }
      let nameData = cd.subdata(in: (cd.startIndex + p + 46)..<(cd.startIndex + p + 46 + nameLen))
      let name = ZipArchiveReader.decodeName(nameData, utf8Flag: flags & 0x0800 != 0)
      // ZIP64 extended information.
      var e = p + 46 + nameLen
      let eEnd = e + extraLen
      while e + 4 <= eEnd {
        let id = cd.u16(e)
        let len = Int(cd.u16(e + 2))
        guard e + 4 + len <= eEnd else { break }
        if id == 0x0001 {
          var q = e + 4
          if usize == 0xFFFF_FFFF, q + 8 <= e + 4 + len {
            usize = cd.u64(q)
            q += 8
          }
          if csize == 0xFFFF_FFFF, q + 8 <= e + 4 + len {
            csize = cd.u64(q)
            q += 8
          }
          if lho == 0xFFFF_FFFF, q + 8 <= e + 4 + len { lho = cd.u64(q) }
        }
        e += 4 + len
      }
      let unixMode = (madeBy >> 8) == 3 ? (external >> 16) & 0o170000 : 0
      let isDir =
        name.hasSuffix("/") || name.hasSuffix("\\") || unixMode == 0o040000
        || (external & 0x10) != 0
      list.append(
        ZipEntry(
          name: name, isDirectory: isDir, isSymlink: unixMode == 0o120000, method: method,
          flags: flags, crc32: crc, compressedSize: csize, uncompressedSize: usize,
          localHeaderOffset: lho, modified: DosDateTime.decode(time: time, date: date)))
      p += 46 + nameLen + extraLen + commentLen
      n += 1
    }
    entries = list
  }

  static func decodeName(_ data: Data, utf8Flag: Bool) -> String {
    if let s = String(data: data, encoding: .utf8) { return s }
    let cp437 = String.Encoding(
      rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue)))
    if !utf8Flag, let s = String(data: data, encoding: cp437) { return s }
    return String(decoding: data, as: UTF8.self)
  }

  /// Sum of declared uncompressed sizes (saturating at `UInt64.max`).
  public var totalUncompressedSize: UInt64 {
    entries.reduce(UInt64(0)) { acc, e in
      let (sum, overflow) = acc.addingReportingOverflow(e.uncompressedSize)
      return overflow ? UInt64.max : sum
    }
  }

  /// Opens a streaming, CRC-checked reader over one entry's uncompressed bytes.
  public func openEntry(_ entry: ZipEntry, limits: ZipLimits = .default) throws -> VfsReadStream {
    try limits.check(entry)
    if entry.flags & 0x0001 != 0 { throw ZipError.encrypted(entry.name) }
    guard entry.method == 0 || entry.method == 8 else {
      throw ZipError.unsupportedMethod(entry.method)
    }
    guard fileSize >= 30, entry.localHeaderOffset <= fileSize - 30 else {
      throw ZipError.corrupt("local header offset out of range: \(entry.name)")
    }
    let handle = try FileHandle(forReadingFrom: url)
    try handle.seek(toOffset: entry.localHeaderOffset)
    guard let lh = try handle.read(upToCount: 30), lh.count == 30, lh.u32(0) == 0x0403_4B50 else {
      try? handle.close()
      throw ZipError.corrupt("bad local header for \(entry.name)")
    }
    let header = 30 + UInt64(lh.u16(26)) + UInt64(lh.u16(28))
    let (dataStart, overflow) = entry.localHeaderOffset.addingReportingOverflow(header)
    guard !overflow, dataStart <= fileSize, entry.compressedSize <= fileSize - dataStart else {
      try? handle.close()
      throw ZipError.corrupt("entry data out of range: \(entry.name)")
    }
    try handle.seek(toOffset: dataStart)
    return try ZipEntryStream(handle: handle, entry: entry)
  }

  /// Extracts every entry (or only `onlyEntries` when non-nil) into `dir` of `fs`. All names
  /// are validated *before* anything is written: one unsafe (`../`, absolute, drive-letter) name
  /// aborts the extraction.
  @discardableResult
  public func extractAll(
    to fs: VirtualFileSystem, dir: String, onlyEntries: Set<String>? = nil,
    overwrite: Bool = true,
    limits: ZipLimits = .default,
    progress: (@Sendable (_ done: Int, _ total: Int, _ name: String) -> Void)? = nil
  ) async throws -> Int {
    if entries.count > limits.maxEntries {
      throw ZipError.limitExceeded("\(entries.count) entries")
    }
    var plan: [(ZipEntry, String, Int64)] = []
    var total: UInt64 = 0
    for e in entries {
      if e.isSymlink { continue }
      if let filter = onlyEntries {
        let trimmedName = e.name.hasSuffix("/") ? String(e.name.dropLast()) : e.name
        let matched =
          filter.contains(e.name) || filter.contains(trimmedName)
          || filter.contains { f in
            let prefix = f.hasSuffix("/") ? f : f + "/"
            return e.name.hasPrefix(prefix)
          }
        if !matched { continue }
      }
      guard let rel = VfsPath.safeRelativePath(e.name) else {
        throw ZipError.unsafeEntryPath(e.name)
      }
      try limits.check(e)
      guard let size = Int64(exactly: e.uncompressedSize) else {
        throw ZipError.corrupt("invalid size for \(e.name)")
      }
      let (sum, overflow) = total.addingReportingOverflow(e.uncompressedSize)
      if overflow || sum > limits.maxTotalBytes {
        throw ZipError.limitExceeded(
          "total uncompressed size exceeds \(limits.maxTotalBytes) bytes")
      }
      total = sum
      plan.append((e, rel, size))
    }
    var created = Set<String>()
    func ensureDir(_ path: String) async throws {
      if created.contains(path) || VfsPath.isSameOrDescendant(dir, of: path) { return }
      try await ensureDir(VfsPath.parent(path))
      if let node = try? await fs.stat(path) {
        guard node.isDirectory else { throw VfsError.notADirectory(path) }
      } else {
        try await fs.createDirectory(path)
      }
      created.insert(path)
    }
    var done = 0
    for (entry, rel, size) in plan {
      try Task.checkCancellation()
      let target = VfsPath.join(dir, rel)
      guard VfsPath.isStrictDescendant(target, of: dir) else {
        throw ZipError.unsafeEntryPath(entry.name)
      }
      progress?(done, plan.count, rel)
      if entry.isDirectory {
        try await ensureDir(target)
      } else {
        let parent = VfsPath.parent(target)
        try await ensureDir(parent)
        var finalTarget = target
        if !overwrite, (try? await fs.stat(target)) != nil {
          let existing = Set(((try? await fs.list(parent)) ?? []).map { $0.name.lowercased() })
          let unique = VfsPath.uniqueName(VfsPath.name(target), isDirectory: false) {
            existing.contains($0.lowercased())
          }
          finalTarget = VfsPath.join(parent, unique)
        }
        let stream = try openEntry(entry, limits: limits)
        try await fs.writeFile(finalTarget, from: stream, expectedSize: size, progress: nil)
        if let m = entry.modified { await fs.setModified(finalTarget, date: m) }
      }
      done += 1
    }
    progress?(done, plan.count, "")
    return done
  }
}

/// Inflating entry stream: bounded to `compressedSize` input and `uncompressedSize`
/// output (zip-bomb guard), CRC verified at EOF.
final class ZipEntryStream: VfsReadStream, @unchecked Sendable {
  private let handle: FileHandle
  private let entry: ZipEntry
  private var remainingIn: UInt64
  private var produced: UInt64 = 0
  private var crc = CRC32()
  private let box = ByteBox()
  private var inflater: OutputFilter?
  private var inputDone = false
  private var finished = false
  private let lock = NSLock()

  init(handle: FileHandle, entry: ZipEntry) throws {
    self.handle = handle
    self.entry = entry
    self.remainingIn = entry.compressedSize
    if entry.method == 8 {
      let b = box
      inflater = try OutputFilter(.decompress, using: .zlib, bufferCapacity: 64 * 1024) { chunk in
        if let chunk = chunk { b.data.append(chunk) }
      }
    }
  }

  func read(maxLength: Int) async throws -> Data { try readSync(maxLength) }

  private func readSync(_ maxLength: Int) throws -> Data {
    lock.lock()
    defer { lock.unlock() }
    if finished { return Data() }
    while box.data.isEmpty && !inputDone {
      // Small input steps bound the inflated burst (DEFLATE ≤ ~1032:1 → ≤ ~8 MiB).
      let n = Int(min(UInt64(8 * 1024), remainingIn))
      let chunk: Data = try autoreleasepool {
        n > 0 ? (try handle.read(upToCount: n) ?? Data()) : Data()
      }
      remainingIn -= UInt64(chunk.count)
      if chunk.isEmpty || remainingIn == 0 {
        if !chunk.isEmpty { try feed(chunk) }
        if let f = inflater { try f.finalize() }
        inputDone = true
      } else {
        try feed(chunk)
      }
    }
    if box.data.isEmpty {
      try verifyEnd()
      return Data()
    }
    let n = min(maxLength, box.data.count)
    let out = Data(box.data.prefix(n))
    box.data.removeFirst(n)
    produced += UInt64(out.count)
    if produced > entry.uncompressedSize { throw ZipError.corrupt("entry inflates past size") }
    crc.update(out)
    return out
  }

  private func feed(_ chunk: Data) throws {
    if let f = inflater {
      try f.write(chunk)
    } else {
      box.data.append(chunk)
    }
    let (pending, overflow) = produced.addingReportingOverflow(UInt64(box.data.count))
    if overflow || pending > entry.uncompressedSize {
      box.data = Data()
      throw ZipError.corrupt("\(entry.name) inflates past its declared size")
    }
  }

  private func verifyEnd() throws {
    finished = true
    try? handle.close()
    if produced != entry.uncompressedSize {
      throw ZipError.corrupt("size mismatch in \(entry.name)")
    }
    if crc.value != entry.crc32 { throw ZipError.crcMismatch(entry.name) }
  }

  func close() async { closeSync() }

  private func closeSync() {
    lock.lock()
    defer { lock.unlock() }
    if !finished {
      finished = true
      try? handle.close()
    }
  }
}

// MARK: - High level

public enum ZipArchiver {
  /// Builds a ZIP of `items` (files and folder trees from any VFS) into `destPath` on
  /// `destFS`. Entry names are relative to each item's parent folder.
  public static func create(
    items: [(fs: VirtualFileSystem, path: String)], destFS: VirtualFileSystem, destPath: String,
    progress: (@Sendable (_ name: String) -> Void)? = nil
  ) async throws {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(
      "minifile-\(UUID().uuidString).zip")
    FileManager.default.createFile(atPath: temp.path, contents: nil)
    defer { try? FileManager.default.removeItem(at: temp) }
    let handle = try FileHandle(forWritingTo: temp)
    let writer = ZipStreamWriter { data in
      try autoreleasepool { try handle.write(contentsOf: data) }
    }
    do {
      try await write(items: items, into: writer, progress: progress)
      try await writer.finish()
      try handle.close()
    } catch {
      try? handle.close()
      throw error
    }
    let attrs = try? FileManager.default.attributesOfItem(atPath: temp.path)
    let size = (attrs?[.size] as? NSNumber)?.int64Value
    try await destFS.writeFile(
      destPath, from: try FileReadStream(url: temp), expectedSize: size, progress: nil)
  }

  /// Extracts all entries (or only `onlyEntries` when non-nil) from `archive` on `sourceFS` into
  /// `destinationDir` on `destinationFS`.
  @discardableResult
  public static func extract(
    from archive: VfsNode,
    sourceFS: VirtualFileSystem,
    to destinationDir: String,
    destinationFS: VirtualFileSystem,
    onlyEntries: Set<String>? = nil,
    overwrite: Bool = true,
    limits: ZipLimits = .default,
    progress: (@Sendable (OperationProgress) -> Void)? = nil
  ) async throws -> Int {
    let reader: ZipArchiveReader
    var tempURL: URL?
    defer {
      if let u = tempURL { try? FileManager.default.removeItem(at: u) }
    }
    if let local = sourceFS.localURL(for: archive.path),
      FileManager.default.fileExists(atPath: local.path)
    {
      reader = try ZipArchiveReader(url: local)
    } else {
      let temp = FileManager.default.temporaryDirectory.appendingPathComponent(
        "minifile-extract-\(UUID().uuidString).zip")
      tempURL = temp
      let stagingFS = LocalFileSystem(
        id: "zip-stage", displayName: "stage", rootURL: temp.deletingLastPathComponent())
      let stream = try await sourceFS.openRead(archive.path, offset: 0)
      try await stagingFS.writeFile(
        "/" + temp.lastPathComponent, from: stream,
        expectedSize: archive.size >= 0 ? archive.size : nil, progress: nil)
      reader = try ZipArchiveReader(url: temp)
    }
    return try await reader.extractAll(
      to: destinationFS, dir: destinationDir, onlyEntries: onlyEntries,
      overwrite: overwrite, limits: limits
    ) { done, total, name in
      progress?(
        OperationProgress(
          title: "Extracting", currentItem: name, processedItems: done, totalItems: total))
    }
  }

  /// Streams `items` into an existing writer (used by the HTTP `/zip` endpoint too).
  public static func write(
    items: [(fs: VirtualFileSystem, path: String)], into writer: ZipStreamWriter,
    progress: (@Sendable (_ name: String) -> Void)? = nil
  ) async throws {
    for item in items {
      let node = try await item.fs.stat(item.path)
      let base = VfsPath.parent(node.path)
      func rel(_ p: String) -> String { VfsPath.relative(p, to: base) ?? VfsPath.name(p) }
      if node.isDirectory {
        try await writer.addDirectory(rel(node.path), modified: node.modified ?? Date())
        for child in try await item.fs.walk(node.path) {
          try Task.checkCancellation()
          progress?(child.name)
          if child.isDirectory {
            try await writer.addDirectory(rel(child.path), modified: child.modified ?? Date())
          } else {
            try await writer.addFile(
              rel(child.path), modified: child.modified ?? Date(),
              source: try await item.fs.openRead(child.path, offset: 0))
          }
        }
      } else {
        progress?(node.name)
        try await writer.addFile(
          rel(node.path), modified: node.modified ?? Date(),
          source: try await item.fs.openRead(node.path, offset: 0))
      }
    }
  }
}
