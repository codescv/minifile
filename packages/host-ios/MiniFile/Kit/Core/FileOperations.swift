import Foundation

/// Conflict handling when a destination name already exists.
public enum ConflictPolicy: String, Codable, Sendable, CaseIterable {
  case rename, overwrite, skip
}

/// Live progress for batch operations (UI progress sheet, HTTP/peer logs).
public struct OperationProgress: Sendable, Equatable {
  public var title: String
  public var currentItem: String
  public var processedItems: Int
  public var totalItems: Int
  public var processedBytes: Int64
  public var totalBytes: Int64

  public init(
    title: String, currentItem: String = "", processedItems: Int = 0, totalItems: Int = 0,
    processedBytes: Int64 = 0, totalBytes: Int64 = 0
  ) {
    self.title = title
    self.currentItem = currentItem
    self.processedItems = processedItems
    self.totalItems = totalItems
    self.processedBytes = processedBytes
    self.totalBytes = totalBytes
  }

  public var fraction: Double {
    if totalBytes > 0 { return min(1, Double(processedBytes) / Double(totalBytes)) }
    if totalItems > 0 { return min(1, Double(processedItems) / Double(totalItems)) }
    return 0
  }
}

public struct OperationResult: Sendable, Equatable {
  public var succeeded: Int = 0
  public var skipped: Int = 0
  public var failures: [String] = []
  public var warnings: [String] = []
  public var bytes: Int64 = 0
  /// Destination paths written/moved during transfer (in completion order).
  public var savedPaths: [String] = []
  public init() {}
}

/// A file or folder on some backend.
public struct VfsItem: @unchecked Sendable {
  public let fs: VirtualFileSystem
  public let path: String
  /// Optional override for the destination entry name during `FileOperations.transfer`.
  public let destinationName: String?
  public init(fs: VirtualFileSystem, path: String, destinationName: String? = nil) {
    self.fs = fs
    self.path = VfsPath.normalize(path)
    self.destinationName = destinationName
  }
}

/// Cross-backend batch copy / move / delete (Local <-> External <-> FTP <-> Drive).
/// Uses backend-native rename/copy when source and destination share a backend and
/// streams through `openRead` / `writeFile` otherwise.
public enum FileOperations {
  public typealias ProgressHandler = @Sendable (OperationProgress) -> Void

  /// Resolves the destination path for `name` in `dir` under `policy`; nil = skip.
  public static func destinationPath(
    fs: VirtualFileSystem, dir: String, name: String, isDirectory: Bool, policy: ConflictPolicy
  ) async throws -> String? {
    let candidate = VfsPath.join(dir, name)
    guard await fs.exists(candidate) else { return candidate }
    switch policy {
    case .skip: return nil
    case .overwrite:
      // iCloud Drive implements overwrite-after-upload safety inside `writeFile` so a failed or
      // cancelled upload never deletes the user's original file.
      if fs.kind == .icloud && !isDirectory,
        let existing = try? await fs.stat(candidate),
        !existing.isDirectory
      {
        return candidate
      }
      try await fs.delete(candidate)
      return candidate
    case .rename:
      let existing = Set((try? await fs.list(dir))?.map { $0.name.lowercased() } ?? [])
      let unique = VfsPath.uniqueName(name, isDirectory: isDirectory) {
        existing.contains($0.lowercased())
      }
      return VfsPath.join(dir, unique)
    }
  }

  /// Copies (or moves) `items` into `destDir` on `destFS`.
  public static func transfer(
    _ items: [VfsItem], to destFS: VirtualFileSystem, destDir: String, move: Bool,
    policy: ConflictPolicy = .rename, progress: ProgressHandler? = nil
  ) async throws -> OperationResult {
    let destDir = VfsPath.normalize(destDir)
    if destFS.isReadOnly(at: destDir) { throw VfsError.readOnly }
    // Pre-scan totals for progress.
    var totalItems = 0
    var totalBytes: Int64 = 0
    var plans: [(VfsItem, VfsNode)] = []
    for item in items {
      let node = try await item.fs.stat(item.path)
      if item.fs === destFS && node.isDirectory
        && VfsPath.isSameOrDescendant(destDir, of: node.path)
      {
        throw VfsError.accessDenied(
          L10n.fmt(move ? .errCannotMoveIntoSelfFmt : .errCannotCopyIntoSelfFmt, node.name))
      }
      plans.append((item, node))
      if node.isDirectory {
        let tree = (try? await item.fs.walk(node.path)) ?? []
        totalItems += 1 + tree.count
        totalBytes += tree.filter { !$0.isDirectory }.reduce(0) { $0 + $1.knownSize }
      } else {
        totalItems += 1
        totalBytes += node.knownSize
      }
    }
    let state = ProgressState(
      OperationProgress(
        title: move ? L10n.tr(.opMoving) : L10n.tr(.opCopying), totalItems: totalItems,
        totalBytes: totalBytes),
      handler: progress)
    var result = OperationResult()
    for (item, node) in plans {
      try Task.checkCancellation()
      do {
        let targetName = item.destinationName ?? node.name
        guard VfsPath.isValidName(targetName) else {
          throw VfsError.invalidName(targetName)
        }
        // Same-folder move with unchanged name is a no-op.
        if move && item.fs === destFS && VfsPath.parent(node.path) == destDir
          && targetName == node.name
        {
          result.skipped += 1
          continue
        }
        guard
          let target = try await destinationPath(
            fs: destFS, dir: destDir, name: targetName, isDirectory: node.isDirectory,
            policy: policy)
        else {
          result.skipped += 1
          state.advance(items: 1, bytes: node.knownSize, name: targetName)
          continue
        }
        if item.fs === destFS {
          if move {
            try await destFS.move(node.path, to: target)
            state.advance(items: 1, bytes: node.knownSize, name: targetName)
            result.succeeded += 1
            result.savedPaths.append(target)
            continue
          }
          do {
            try await destFS.copy(node.path, to: target)
            state.advance(items: 1, bytes: node.knownSize, name: targetName)
            result.succeeded += 1
            result.savedPaths.append(target)
            continue
          } catch VfsError.unsupported {
            // fall through to streaming
          }
        }
        var skippedChildren = 0
        var childWarnings: [String] = []
        result.bytes += try await copyTree(
          from: item.fs, node: node, to: destFS, target: target, state: state,
          allowSkipEmptyFile: plans.count > 1 || node.isDirectory,
          skippedCount: &skippedChildren, warnings: &childWarnings)
        if skippedChildren > 0 {
          result.skipped += skippedChildren
          result.warnings.append(contentsOf: childWarnings)
          if node.isDirectory {
            result.succeeded += 1
            result.savedPaths.append(target)
          }
          // Never delete the source tree on move if any file was skipped.
          continue
        }
        if move { try await item.fs.delete(node.path) }
        result.succeeded += 1
        result.savedPaths.append(target)
      } catch is CancellationError {
        throw VfsError.cancelled
      } catch VfsError.cancelled {
        throw VfsError.cancelled
      } catch let e as DriveError {
        switch e {
        case .unauthorized, .notSignedIn: throw e
        default: result.failures.append("\(node.name): \(e.localizedDescription)")
        }
      } catch let e as ICloudError {
        switch e {
        case .reauthRequired, .pcsRequired: throw e
        default: result.failures.append("\(node.name): \(e.localizedDescription)")
        }
      } catch {
        result.failures.append("\(node.name): \(error.localizedDescription)")
      }
    }
    return result
  }

  /// Streams one node (recursively for folders). Returns bytes copied.
  static func copyTree(
    from srcFS: VirtualFileSystem, node: VfsNode, to destFS: VirtualFileSystem, target: String,
    state: ProgressState,
    allowSkipEmptyFile: Bool = false,
    skippedCount: inout Int,
    warnings: inout [String]
  ) async throws -> Int64 {
    if node.isDirectory {
      if !(await destFS.exists(target)) { try await destFS.createDirectory(target) }
      state.advance(items: 1, bytes: 0, name: node.name)
      var bytes: Int64 = 0
      for child in try await srcFS.list(node.path) {
        try Task.checkCancellation()
        bytes += try await copyTree(
          from: srcFS, node: child, to: destFS, target: VfsPath.join(target, child.name),
          state: state, allowSkipEmptyFile: true, skippedCount: &skippedCount, warnings: &warnings)
      }
      return bytes
    }
    let base = state.snapshot.processedBytes
    let stream = try await srcFS.openRead(node.path, offset: 0)
    let written = ByteCounter()
    do {
      try await destFS.writeFile(
        target, from: stream, expectedSize: node.size >= 0 ? node.size : nil,
        progress: { n in
          written.set(n)
          state.setBytes(base + n, name: node.name)
        })
    } catch {
      // Best-effort cleanup of truncated partial files (e.g. FTP STOR) in a detached
      // non-cancelled task so cancellation of the transfer doesn't abort cleanup.
      // Skip for iCloud Drive: `writeFile` commits atomically after staging and never leaves
      // partial server files (deleting `target` here would destroy a pre-existing original!).
      if destFS.kind != .icloud {
        await Task.detached(priority: .utility) {
          try? await destFS.delete(target)
        }.value
      }
      if error is CancellationError { throw VfsError.cancelled }
      if allowSkipEmptyFile, node.size == 0, case VfsError.unsupported(let reason) = error {
        skippedCount += 1
        warnings.append("\(node.name): \(reason)")
        state.advance(items: 1, bytes: 0, name: node.name)
        return 0
      }
      throw error
    }
    if let m = node.modified { await destFS.setModified(target, date: m) }
    let bytes = node.size >= 0 ? node.size : written.value
    state.setBytes(base + bytes, name: node.name)
    state.advance(items: 1, bytes: 0, name: node.name)
    return bytes
  }

  /// Deletes `items` (recursively).
  public static func delete(_ items: [VfsItem], progress: ProgressHandler? = nil) async
    -> OperationResult
  {
    var result = OperationResult()
    let state = ProgressState(
      OperationProgress(title: L10n.tr(.opDeleting), totalItems: items.count), handler: progress)
    for item in items {
      do {
        try await item.fs.delete(item.path)
        result.succeeded += 1
      } catch {
        result.failures.append("\(VfsPath.name(item.path)): \(error.localizedDescription)")
      }
      state.advance(items: 1, bytes: 0, name: VfsPath.name(item.path))
    }
    return result
  }

  /// Renames `path` to `newName` within its folder.
  @discardableResult
  public static func rename(fs: VirtualFileSystem, path: String, newName: String) async throws
    -> String
  {
    let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard VfsPath.isValidName(trimmed) else { throw VfsError.invalidName(newName) }
    let target = VfsPath.join(VfsPath.parent(path), trimmed)
    if target == VfsPath.normalize(path) { return target }
    try await fs.move(path, to: target)
    return target
  }

  /// Creates a uniquely named folder (`New Folder`, `New Folder (1)` …) when `name` exists.
  @discardableResult
  public static func makeFolder(fs: VirtualFileSystem, dir: String, name: String) async throws
    -> String
  {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard VfsPath.isValidName(trimmed) else { throw VfsError.invalidName(name) }
    let target = VfsPath.join(dir, trimmed)
    try await fs.createDirectory(target)
    return target
  }
}

/// Last reported byte count (for unknown-size sources).
final class ByteCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var current: Int64 = 0
  func set(_ v: Int64) { lock.withLock { current = v } }
  var value: Int64 { lock.withLock { current } }
}

/// Thread-safe progress accumulator.
final class ProgressState: @unchecked Sendable {
  private let lock = NSLock()
  private var progress: OperationProgress
  private let handler: FileOperations.ProgressHandler?
  private var lastEmit = Date.distantPast

  init(_ initial: OperationProgress, handler: FileOperations.ProgressHandler?) {
    progress = initial
    self.handler = handler
    handler?(initial)
  }

  var snapshot: OperationProgress {
    lock.lock()
    defer { lock.unlock() }
    return progress
  }

  func advance(items: Int, bytes: Int64, name: String) {
    lock.lock()
    progress.processedItems += items
    progress.processedBytes += bytes
    progress.currentItem = name
    let p = progress
    lastEmit = Date()
    lock.unlock()
    handler?(p)
  }

  func setBytes(_ bytes: Int64, name: String) {
    lock.lock()
    progress.processedBytes = bytes
    progress.currentItem = name
    let now = Date()
    let emit = now.timeIntervalSince(lastEmit) > 0.1
    if emit { lastEmit = now }
    let p = progress
    lock.unlock()
    if emit { handler?(p) }
  }
}
