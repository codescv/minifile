import Darwin
import Foundation

/// Local-disk VFS rooted at a directory (app sandbox `Documents`, or a security-scoped
/// external folder / USB drive). Every virtual path is jailed inside `rootURL`: symlinks
/// are resolved and anything escaping the root is rejected with `.pathTraversal`.
public final class LocalFileSystem: VirtualFileSystem, @unchecked Sendable {
  public let id: String
  public let displayName: String
  public let kind: VfsKind
  public let rootURL: URL
  public let isReadOnly: Bool
  private let securityScoped: Bool
  private let rootReal: String

  public init(
    id: String = "local", displayName: String = "On My iPhone", rootURL: URL,
    kind: VfsKind = .local, readOnly: Bool = false, securityScoped: Bool = false
  ) {
    self.id = id
    self.displayName = displayName
    self.rootURL = rootURL.standardizedFileURL
    self.kind = kind
    self.isReadOnly = readOnly
    self.securityScoped = securityScoped && rootURL.startAccessingSecurityScopedResource()
    self.rootReal = LocalFileSystem.realPath(rootURL)
  }

  deinit {
    if securityScoped { rootURL.stopAccessingSecurityScopedResource() }
  }

  static func realPath(_ url: URL) -> String {
    var p = url.standardizedFileURL.resolvingSymlinksInPath().path
    while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
    return p
  }

  private func isInsideRoot(_ real: String) -> Bool {
    let realLower = real.lowercased()
    let rootLower = rootReal.lowercased()
    return realLower == rootLower
      || realLower.hasPrefix(rootLower == "/" ? "/" : rootLower + "/")
  }

  /// Maps a virtual path to a URL inside the root, enforcing the symlink jail (including
  /// dangling symlinks).
  public func resolve(_ path: String) throws -> URL {
    let comps = VfsPath.components(path)
    var url = rootURL
    for c in comps { url.appendPathComponent(c) }
    let fm = FileManager.default
    // Resolve the deepest existing ancestor (and follow any dangling symlink targets) so nothing
    // can escape `rootURL`.
    var probe = url.standardizedFileURL
    var symlinkHops = 0
    while !fm.fileExists(atPath: probe.path) && probe.path != rootURL.path && probe.path != "/" {
      if let dest = try? fm.destinationOfSymbolicLink(atPath: probe.path) {
        guard symlinkHops < 32 else { throw VfsError.pathTraversal(path) }
        symlinkHops += 1
        let parentResolved = probe.deletingLastPathComponent().resolvingSymlinksInPath()
        let target =
          dest.hasPrefix("/")
          ? URL(fileURLWithPath: dest)
          : parentResolved.appendingPathComponent(dest)
        probe = target.standardizedFileURL
        continue
      }
      let next = probe.deletingLastPathComponent()
      if next.path == probe.path { break }
      probe = next
    }
    if !fm.fileExists(atPath: probe.path),
      (try? fm.destinationOfSymbolicLink(atPath: probe.path)) != nil
    {
      throw VfsError.pathTraversal(path)
    }
    let real = LocalFileSystem.realPath(probe)
    if !isInsideRoot(real) { throw VfsError.pathTraversal(path) }
    return url
  }

  private func node(for url: URL, virtualPath: String) throws -> VfsNode {
    let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
    let values = try url.resourceValues(forKeys: keys)
    let isDir = values.isDirectory ?? false
    return VfsNode(
      path: virtualPath, name: VfsPath.isRoot(virtualPath) ? displayName : url.lastPathComponent,
      isDirectory: isDir, size: isDir ? 0 : Int64(values.fileSize ?? 0),
      modified: values.contentModificationDate,
      mimeType: isDir ? nil : MimeTypes.guess(url.lastPathComponent))
  }

  public func list(_ path: String) async throws -> [VfsNode] {
    let dir = try resolve(path)
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir) else {
      throw VfsError.notFound(path)
    }
    guard isDir.boolValue else { throw VfsError.notADirectory(path) }
    let urls: [URL]
    do {
      urls = try FileManager.default.contentsOfDirectory(
        at: dir,
        includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
        options: [])
    } catch {
      throw VfsError.accessDenied(error.localizedDescription)
    }
    let base = VfsPath.normalize(path)
    return urls.compactMap { url in
      let name = url.lastPathComponent
      if name.hasPrefix(".part-") || name.hasSuffix(".minifile-part") { return nil }
      return try? node(for: url, virtualPath: VfsPath.join(base, name))
    }
  }

  public func stat(_ path: String) async throws -> VfsNode {
    let url = try resolve(path)
    guard FileManager.default.fileExists(atPath: url.path) else { throw VfsError.notFound(path) }
    return try node(for: url, virtualPath: VfsPath.normalize(path))
  }

  public func createDirectory(_ path: String) async throws {
    try checkWritable()
    guard VfsPath.isValidName(VfsPath.name(path)) else {
      throw VfsError.invalidName(VfsPath.name(path))
    }
    let url = try resolve(path)
    if FileManager.default.fileExists(atPath: url.path) { throw VfsError.alreadyExists(path) }
    let parent = url.deletingLastPathComponent()
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDir), isDir.boolValue
    else { throw VfsError.notFound(VfsPath.parent(path)) }
    do {
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    } catch {
      throw VfsError.io(error.localizedDescription)
    }
  }

  /// `mkdir -p` convenience used by extraction / peer receive.
  public func createDirectories(_ path: String) throws {
    try checkWritable()
    let url = try resolve(path)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  }

  public func delete(_ path: String) async throws {
    try checkWritable()
    if VfsPath.isRoot(path) { throw VfsError.accessDenied("cannot delete the root") }
    let url = try resolve(path)
    guard FileManager.default.fileExists(atPath: url.path) else { throw VfsError.notFound(path) }
    do {
      try FileManager.default.removeItem(at: url)
    } catch {
      throw VfsError.io(error.localizedDescription)
    }
  }

  public func move(_ from: String, to: String) async throws {
    try checkWritable()
    if VfsPath.isRoot(from) { throw VfsError.accessDenied("cannot move the root") }
    if VfsPath.isStrictDescendant(to, of: from) {
      throw VfsError.accessDenied("cannot move a folder into itself")
    }
    guard VfsPath.isValidName(VfsPath.name(to)) else {
      throw VfsError.invalidName(VfsPath.name(to))
    }
    let src = try resolve(from)
    let dst = try resolve(to)
    guard FileManager.default.fileExists(atPath: src.path) else { throw VfsError.notFound(from) }
    let caseOnlyRename =
      src.deletingLastPathComponent().path == dst.deletingLastPathComponent().path
      && src.lastPathComponent.lowercased() == dst.lastPathComponent.lowercased()
      && src.lastPathComponent != dst.lastPathComponent
    if FileManager.default.fileExists(atPath: dst.path) && !caseOnlyRename {
      throw VfsError.alreadyExists(to)
    }
    do {
      try FileManager.default.moveItem(at: src, to: dst)
    } catch {
      throw VfsError.io(error.localizedDescription)
    }
  }

  public func copy(_ from: String, to: String) async throws {
    try checkWritable()
    if VfsPath.isSameOrDescendant(to, of: from) {
      throw VfsError.accessDenied("cannot copy a folder into itself")
    }
    let src = try resolve(from)
    let dst = try resolve(to)
    guard FileManager.default.fileExists(atPath: src.path) else { throw VfsError.notFound(from) }
    if FileManager.default.fileExists(atPath: dst.path) { throw VfsError.alreadyExists(to) }
    do {
      try FileManager.default.copyItem(at: src, to: dst)
    } catch {
      throw VfsError.io(error.localizedDescription)
    }
  }

  public func openRead(_ path: String, offset: Int64) async throws -> VfsReadStream {
    let url = try resolve(path)
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
      throw VfsError.notFound(path)
    }
    if isDir.boolValue { throw VfsError.isADirectory(path) }
    return try FileReadStream(url: url, offset: offset)
  }

  /// Streams `source` into a hidden sibling temp file, then atomically replaces `path`.
  public func writeFile(
    _ path: String, from source: VfsReadStream, expectedSize: Int64?, progress: ByteProgress?
  ) async throws {
    let name = VfsPath.name(path)
    let url: URL
    let temp: URL
    let fd: Int32
    do {
      try checkWritable()
      guard VfsPath.isValidName(name) else { throw VfsError.invalidName(name) }
      url = try resolve(path)
      var isDir: ObjCBool = false
      if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
        throw VfsError.isADirectory(path)
      }
      let parent = url.deletingLastPathComponent()
      guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDir),
        isDir.boolValue
      else { throw VfsError.notFound(VfsPath.parent(path)) }
      temp = parent.appendingPathComponent(".\(UUID().uuidString.prefix(8)).minifile-part")
      fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
      guard fd >= 0 else {
        let err = errno
        if err == EACCES || err == EPERM {
          throw VfsError.accessDenied("cannot create \(path)")
        }
        throw VfsError.io("cannot create \(path): \(String(cString: strerror(err)))")
      }
    } catch {
      await source.close()
      throw error
    }
    var fdOpen = true
    defer {
      if fdOpen { _ = Darwin.close(fd) }
    }
    var written: Int64 = 0
    do {
      while true {
        try Task.checkCancellation()
        let chunk = try await source.read(maxLength: 256 * 1024)
        if chunk.isEmpty { break }
        try autoreleasepool {
          try chunk.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var off = 0
            let total = raw.count
            while off < total {
              let n = Darwin.write(fd, base.advanced(by: off), total - off)
              if n > 0 {
                off += n
              } else if n < 0 && errno == EINTR {
                continue
              } else {
                throw VfsError.io(
                  "Write failed for \(name): \(String(cString: strerror(errno)))")
              }
            }
          }
        }
        written += Int64(chunk.count)
        progress?(written)
      }
      await source.close()
      if let expected = expectedSize, expected >= 0, written != expected {
        throw VfsError.io("Size mismatch for \(name): got \(written) of \(expected) bytes")
      }
      if Darwin.fsync(fd) != 0 {
        let err = errno
        if err != ENOTSUP && err != EINVAL {
          throw VfsError.io("Sync failed for \(name): \(String(cString: strerror(err)))")
        }
      }
      Darwin.close(fd)
      fdOpen = false
    } catch {
      if fdOpen {
        _ = Darwin.close(fd)
        fdOpen = false
      }
      await source.close()
      try? FileManager.default.removeItem(at: temp)
      if error is CancellationError { throw VfsError.cancelled }
      throw error
    }
    do {
      if FileManager.default.fileExists(atPath: url.path) {
        _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
      } else {
        try FileManager.default.moveItem(at: temp, to: url)
      }
    } catch {
      try? FileManager.default.removeItem(at: temp)
      throw VfsError.io(error.localizedDescription)
    }
  }

  public func localURL(for path: String) -> URL? { try? resolve(path) }

  public func storageUsage() async -> StorageUsage? {
    let keys: Set<URLResourceKey> = [
      .volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
      .volumeAvailableCapacityKey,
    ]
    guard let v = try? rootURL.resourceValues(forKeys: keys), let total = v.volumeTotalCapacity
    else { return nil }
    let free = v.volumeAvailableCapacityForImportantUsage ?? Int64(v.volumeAvailableCapacity ?? 0)
    return StorageUsage(total: Int64(total), free: free)
  }

  public func setModified(_ path: String, date: Date) async {
    guard let url = try? resolve(path) else { return }
    try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
  }

  /// Total bytes below `path` (properties dialog).
  public func directorySize(_ path: String) -> Int64 {
    guard let url = try? resolve(path),
      let e = FileManager.default.enumerator(
        at: url, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey])
    else { return 0 }
    var total: Int64 = 0
    for case let u as URL in e {
      if let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]),
        v.isDirectory != true
      {
        total += Int64(v.fileSize ?? 0)
      }
    }
    return total
  }

  private func checkWritable() throws {
    if isReadOnly { throw VfsError.readOnly }
  }
}
