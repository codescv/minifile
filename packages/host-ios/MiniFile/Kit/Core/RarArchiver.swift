import Foundation

/// VFS-backed RAR4/RAR5 lister and extractor mirroring `ZipArchiver` semantics.
public enum RarArchiver {
  public static func isRarFile(url: URL) -> Bool {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
    defer { try? handle.close() }
    guard let head = try? handle.read(upToCount: 8), !head.isEmpty else { return false }
    return RarFormat.detect(head) != RarFormat.unknown
  }

  public static func listEntries(
    url: URL,
    openedName: String? = nil,
    resolveVolumeURL: @escaping (String) -> URL?,
    limits: ZipLimits = .default
  ) throws -> (entries: [[String: Any]], unsafeCount: Int, exceedsBombThreshold: Bool) {
    let reader = RarArchiveReader(
      openedVolumeName: openedName ?? url.lastPathComponent,
      resolveVolumeURL: resolveVolumeURL,
      maxEntries: limits.maxEntries
    )
    let rarEntries = try reader.list()
    var unsafeCount = 0
    var totalUncompressed: UInt64 = 0
    var exceedsBomb = rarEntries.count > limits.maxEntries
    let entryDtos: [[String: Any]] = rarEntries.map { entry in
      let isSafe = !entry.isSymlink && VfsPath.safeRelativePath(entry.name) != nil
      if !isSafe { unsafeCount += 1 }
      if entry.unpackedSize >= 0 {
        let uSize = UInt64(entry.unpackedSize)
        if uSize > limits.maxEntryBytes { exceedsBomb = true }
        let (sum, ovf) = totalUncompressed.addingReportingOverflow(uSize)
        if ovf || sum > limits.maxTotalBytes { exceedsBomb = true } else { totalUncompressed = sum }
      }
      return [
        "name": entry.name,
        "isDirectory": entry.isDirectory,
        "size": entry.unpackedSize >= 0 ? entry.unpackedSize : Int64(0),
        "compressedSize": max(Int64(0), entry.packedSize),
        "lastModifiedMs": max(Int64(0), entry.mtimeMs),
        "isSafe": isSafe,
      ]
    }
    return (entryDtos, unsafeCount, exceedsBomb)
  }

  /// Resolves sibling multi-volume URLs for a VFS-backed archive.
  /// Stops probing at the first missing volume so `RarArchiveReader` can report `missingVolume` if needed.
  public static func stageVolumes(
    archive: VfsNode,
    sourceFS: VirtualFileSystem,
    stagingDir: URL
  ) async throws -> (openedURL: URL, volumeMap: [String: URL]) {
    try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
    let openedName = archive.name
    var volumeMap: [String: URL] = [:]

    func materializeOne(name: String, path: String, knownSize: Int64?) async throws -> URL {
      if let local = sourceFS.localURL(for: path),
        FileManager.default.fileExists(atPath: local.path)
      {
        return local
      }
      let dst = stagingDir.appendingPathComponent(name)
      let stagingFS = LocalFileSystem(id: "rar-stage", displayName: "stage", rootURL: stagingDir)
      let stream = try await sourceFS.openRead(path, offset: 0)
      try await stagingFS.writeFile(
        "/" + name, from: stream,
        expectedSize: (knownSize ?? -1) >= 0 ? knownSize : nil,
        progress: nil
      )
      return dst
    }

    let parentPath = VfsPath.parent(archive.path)
    let openedURL = try await materializeOne(name: openedName, path: archive.path, knownSize: archive.size)
    volumeMap[openedName] = openedURL

    // Probe first volume if opened from part2/r00
    let firstName = RarVolumeNaming.firstVolumeName(openedName)
    let newStyle = RarVolumeNaming.isNewStyle(firstName)
    if firstName != openedName {
      let firstPath = VfsPath.join(parentPath, firstName)
      if let node = try? await sourceFS.stat(firstPath) {
        let u = try await materializeOne(name: firstName, path: firstPath, knownSize: node.size)
        volumeMap[firstName] = u
      }
    }

    // For local files, sibling URLs can be resolved on demand without copying.
    if sourceFS.localURL(for: archive.path) != nil {
      return (openedURL, volumeMap)
    }

    // Probe sequential siblings for remote/non-local sources (cap 256 volumes).
    for idx in 0..<256 {
      let candidateName = RarVolumeNaming.volumeName(firstName: firstName, index: idx, newStyle: newStyle)
      if volumeMap[candidateName] != nil { continue }
      let candidatePath = VfsPath.join(parentPath, candidateName)
      guard let node = try? await sourceFS.stat(candidatePath) else {
        if idx > 0 { break }
        continue
      }
      let u = try await materializeOne(name: candidateName, path: candidatePath, knownSize: node.size)
      volumeMap[candidateName] = u
    }
    return (openedURL, volumeMap)
  }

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
    let stagingDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "minifile-rar-\(UUID().uuidString)"
    )
    defer { try? FileManager.default.removeItem(at: stagingDir) }

    let (openedURL, volumeMap) = try await stageVolumes(
      archive: archive, sourceFS: sourceFS, stagingDir: stagingDir
    )
    let parentURL = sourceFS.localURL(for: archive.path)?.deletingLastPathComponent()

    let resolveVolume: (String) -> URL? = { name in
      if let mapped = volumeMap[name] { return mapped }
      if let p = parentURL {
        let candidate = p.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: candidate.path) {
          return candidate
        }
      }
      return nil
    }

    let reader = RarArchiveReader(
      openedVolumeName: openedURL.lastPathComponent,
      resolveVolumeURL: resolveVolume,
      maxEntries: limits.maxEntries
    )

    let allEntries = try reader.list()
    if allEntries.count > limits.maxEntries {
      throw RarError.limitExceeded("\(allEntries.count) entries")
    }

    // Build safe selection predicate
    func matches(_ entry: RarEntry) -> Bool {
      if entry.isSymlink { return false }
      guard let filter = onlyEntries else { return true }
      let trimmed = entry.name.hasSuffix("/") ? String(entry.name.dropLast()) : entry.name
      return filter.contains(entry.name) || filter.contains(trimmed)
        || filter.contains { f in
          let prefix = f.hasSuffix("/") ? f : f + "/"
          return entry.name.hasPrefix(prefix)
        }
    }

    // Pre-validate safe relative paths for wanted entries
    var wantedNames = Set<String>()
    for e in allEntries {
      if !matches(e) { continue }
      guard VfsPath.safeRelativePath(e.name) != nil else {
        throw RarError.corrupt("Blocked unsafe RAR entry path: \(e.name)")
      }
      wantedNames.insert(e.name)
    }

    // Extract selected entries synchronously to a temp staging folder (since RarArchiveReader is sync)
    // and then commit into destinationFS honoring ensureDir/overwrite/limits.
    let extractRoot = stagingDir.appendingPathComponent("extracted")
    try FileManager.default.createDirectory(at: extractRoot, withIntermediateDirectories: true)

    var totalWritten: UInt64 = 0
    var extractedMeta: [(entry: RarEntry, rel: String, localURL: URL?)] = []
    var buf = [UInt8](repeating: 0, count: 64 * 1024)

    try reader.extract(want: { wantedNames.contains($0.name) }) { entry, decoder in
      guard let rel = VfsPath.safeRelativePath(entry.name) else { return }
      if entry.isDirectory {
        extractedMeta.append((entry, rel, nil))
        return
      }
      guard let decoder else { return }
      let outFile = extractRoot.appendingPathComponent(UUID().uuidString)
      FileManager.default.createFile(atPath: outFile.path, contents: nil)
      let handle = try FileHandle(forWritingTo: outFile)
      defer { try? handle.close() }
      var entryBytes: UInt64 = 0
      while true {
        let n = try buf.withUnsafeMutableBufferPointer { ptr in
          try decoder.read(into: ptr.baseAddress!, maxLength: ptr.count)
        }
        if n < 0 { break }
        if n > 0 {
          entryBytes &+= UInt64(n)
          totalWritten &+= UInt64(n)
          if entryBytes > limits.maxEntryBytes || totalWritten > limits.maxTotalBytes {
            throw RarError.limitExceeded("RAR extraction exceeded safety limits")
          }
          try handle.write(contentsOf: Data(bytes: buf, count: n))
        }
      }
      extractedMeta.append((entry, rel, outFile))
    }

    var createdDirs = Set<String>()
    func ensureDir(_ path: String) async throws {
      if createdDirs.contains(path) || VfsPath.isSameOrDescendant(destinationDir, of: path) { return }
      try await ensureDir(VfsPath.parent(path))
      if let node = try? await destinationFS.stat(path) {
        guard node.isDirectory else { throw VfsError.notADirectory(path) }
      } else {
        try await destinationFS.createDirectory(path)
      }
      createdDirs.insert(path)
    }

    var done = 0
    for (entry, rel, localURL) in extractedMeta {
      try Task.checkCancellation()
      let target = VfsPath.join(destinationDir, rel)
      guard VfsPath.isStrictDescendant(target, of: destinationDir) else {
        throw RarError.corrupt("Blocked unsafe RAR entry path: \(entry.name)")
      }
      progress?(
        OperationProgress(
          title: "Extracting", currentItem: rel, processedItems: done, totalItems: extractedMeta.count
        )
      )
      if entry.isDirectory {
        try await ensureDir(target)
      } else if let localURL {
        let parent = VfsPath.parent(target)
        try await ensureDir(parent)
        var finalTarget = target
        if !overwrite, (try? await destinationFS.stat(target)) != nil {
          let existing = Set(((try? await destinationFS.list(parent)) ?? []).map { $0.name.lowercased() })
          let unique = VfsPath.uniqueName(VfsPath.name(target), isDirectory: false) {
            existing.contains($0.lowercased())
          }
          finalTarget = VfsPath.join(parent, unique)
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value
        try await destinationFS.writeFile(
          finalTarget, from: try FileReadStream(url: localURL), expectedSize: size, progress: nil
        )
        if entry.mtimeMs > 0 {
          await destinationFS.setModified(
            finalTarget, date: Date(timeIntervalSince1970: Double(entry.mtimeMs) / 1000.0)
          )
        }
      }
      done += 1
    }
    progress?(
      OperationProgress(
        title: "Extracting", currentItem: "", processedItems: done, totalItems: extractedMeta.count
      )
    )
    return done
  }
}
