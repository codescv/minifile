// Decoding algorithm derived from libarchive (https://github.com/libarchive/libarchive), BSD-2-Clause. See THIRD_PARTY_NOTICES.md.
import Darwin
import Foundation

/// Dual-mode byte buffer for RAR sliding windows and PPMd heaps.
///
/// Small allocations (`<= 16 MiB`) use regular heap memory for minimal overhead.
/// Larger allocations (`> 16 MiB`, up to 4 GiB on 64-bit) use an unlinked, sparse
/// file-backed `mmap` region in the temporary directory so untouched dictionary
/// pages are never dirtied upfront and iOS/macOS can cleanly page out cold
/// dictionary pages instead of triggering Jetsam termination.
final class RarWindowBuffer: @unchecked Sendable {
  static let heapThreshold = 16 * 1024 * 1024
  private static let zeroInPlaceThreshold = 4 * 1024 * 1024
  private static let diskSafetyMargin: Int64 = 256 * 1024 * 1024

  let ptr: UnsafeMutablePointer<UInt8>
  let capacity: Int
  let isMapped: Bool
  private let isSharedMap: Bool
  private var fd: Int32
  private var closed = false

  private init(
    ptr: UnsafeMutablePointer<UInt8>,
    capacity: Int,
    isMapped: Bool,
    isSharedMap: Bool,
    fd: Int32
  ) {
    self.ptr = ptr
    self.capacity = capacity
    self.isMapped = isMapped
    self.isSharedMap = isSharedMap
    self.fd = fd
  }

  deinit {
    close()
  }

  func close() {
    if closed { return }
    closed = true
    if isMapped {
      _ = munmap(ptr, capacity)
      if fd >= 0 {
        _ = ftruncate(fd, 0)
        _ = Darwin.close(fd)
        fd = -1
      }
    } else {
      ptr.deallocate()
    }
  }

  /// Resets the dirty prefix `[0, min(maxWritten, capacity))` to zero so the buffer
  /// can be reused across non-solid entries without churning VMAs.
  func resetToZero(maxWritten: Int) {
    let dirty = min(maxWritten, capacity)
    if dirty <= 0 { return }
    if isMapped && isSharedMap && fd >= 0 && dirty > RarWindowBuffer.zeroInPlaceThreshold {
      if ftruncate(fd, 0) == 0 && ftruncate(fd, off_t(capacity)) == 0 {
        return
      }
    }
    ptr.initialize(repeating: 0, count: dirty)
  }

  static func allocate(capacity: Int, forceMapped: Bool = false) throws -> RarWindowBuffer {
    precondition(capacity > 0, "RarWindowBuffer capacity must be positive")
    if !forceMapped && capacity <= heapThreshold {
      let raw = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
      raw.initialize(repeating: 0, count: capacity)
      return RarWindowBuffer(ptr: raw, capacity: capacity, isMapped: false, isSharedMap: false, fd: -1)
    }

    let tmpDir = FileManager.default.temporaryDirectory
    try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    let availableBytes = availableDiskBytes(at: tmpDir)
    let req64 = Int64(capacity)
    let phys = ProcessInfo.processInfo.physicalMemory
    let maxPrivateFallback = min(Int64(128 * 1024 * 1024), Int64(phys / 8))
    let mapFlags: Int32
    let shared: Bool
    if availableBytes >= req64 + diskSafetyMargin {
      mapFlags = MAP_SHARED
      shared = true
    } else if req64 <= maxPrivateFallback {
      mapFlags = MAP_PRIVATE
      shared = false
    } else {
      throw RarError.unsupported(
        "Dictionary too large for this device (requires \(formatSize(req64)), free storage \(formatSize(availableBytes)))"
      )
    }

    let fileURL = tmpDir.appendingPathComponent("minifile-rar-win-\(UUID().uuidString).tmp")
    let path = fileURL.path
    let fd = open(path, O_RDWR | O_CREAT | O_EXCL, mode_t(0o600))
    if fd < 0 {
      throw RarError.unsupported("Dictionary too large for this device (\(formatSize(req64)))")
    }
    // Unlink immediately so even an abrupt crash/Jetsam cannot leave orphaned temp files behind.
    _ = unlink(path)

    if ftruncate(fd, off_t(capacity)) != 0 {
      _ = Darwin.close(fd)
      throw RarError.unsupported("Dictionary too large for this device (\(formatSize(req64)))")
    }

    let mapped = mmap(nil, capacity, PROT_READ | PROT_WRITE, mapFlags, fd, 0)
    if mapped == MAP_FAILED || mapped == nil {
      _ = ftruncate(fd, 0)
      _ = Darwin.close(fd)
      throw RarError.unsupported("Dictionary too large for this device (\(formatSize(req64)))")
    }

    let typed = mapped!.assumingMemoryBound(to: UInt8.self)
    return RarWindowBuffer(ptr: typed, capacity: capacity, isMapped: true, isSharedMap: shared, fd: fd)
  }

  private static func availableDiskBytes(at url: URL) -> Int64 {
    // Query APFS important-usage capacity first so iOS purgeable caches are counted accurately.
    if let vals = try? url.resourceValues(forKeys: [
      .volumeAvailableCapacityForImportantUsageKey,
      .volumeAvailableCapacityKey,
    ]) {
      if let important = vals.volumeAvailableCapacityForImportantUsage, important > 0 {
        return important
      }
      if let standard = vals.volumeAvailableCapacity, standard > 0 {
        return Int64(standard)
      }
    }
    var st = statvfs()
    if statvfs(url.path, &st) == 0 {
      let avail = UInt64(st.f_bavail) &* UInt64(st.f_frsize)
      return Int64(min(avail, UInt64(Int64.max)))
    }
    return 0
  }

  static func formatSize(_ bytes: Int64) -> String {
    let gib: Int64 = 1 << 30
    let mib: Int64 = 1 << 20
    let kib: Int64 = 1 << 10
    if bytes >= gib && bytes % gib == 0 {
      return "\(bytes / gib) GB"
    }
    if bytes >= gib {
      return String(format: "%.1f GB", Double(bytes) / Double(gib))
    }
    if bytes >= mib && bytes % mib == 0 {
      return "\(bytes / mib) MB"
    }
    if bytes >= mib {
      return String(format: "%.1f MB", Double(bytes) / Double(mib))
    }
    if bytes >= kib {
      return "\(bytes / kib) KB"
    }
    return "\(bytes) B"
  }
}
