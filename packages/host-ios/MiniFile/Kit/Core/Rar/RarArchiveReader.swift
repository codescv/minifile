// Decoding algorithm derived from libarchive (https://github.com/libarchive/libarchive), BSD-2-Clause. See THIRD_PARTY_NOTICES.md.
import Foundation

public protocol RarEntryDecoder: AnyObject {
  func read(into dst: UnsafeMutablePointer<UInt8>, maxLength: Int) throws -> Int
}

public final class RarArchiveReader: @unchecked Sendable {
  private let resolvedFirstName: String
  private let resolveVolumeURL: (String) -> URL?
  private let maxEntries: Int
  private let maxMemoryBytes: Int64

  private struct ArchiveScan {
    let format: Int
    let isNewStyle: Bool
    let entries: [RarEntry]
    let totalUnpackedBytes: Int64
    let hasSolidEntries: Bool
    let hasUnknownSize: Bool
  }

  private var cachedScan: ArchiveScan?

  public init(
    openedVolumeName: String,
    resolveVolumeURL: @escaping (String) -> URL?,
    maxEntries: Int = 200_000,
    maxMemoryBytes: Int64 = RarArchiveReader.defaultMaxMemoryBytes()
  ) {
    self.resolveVolumeURL = resolveVolumeURL
    self.maxEntries = maxEntries
    self.maxMemoryBytes = maxMemoryBytes
    let candidateFirst = RarVolumeNaming.firstVolumeName(openedVolumeName)
    if candidateFirst != openedVolumeName && resolveVolumeURL(candidateFirst) != nil {
      self.resolvedFirstName = candidateFirst
    } else {
      self.resolvedFirstName = openedVolumeName
    }
  }

  public static func defaultMaxMemoryBytes() -> Int64 {
    if MemoryLayout<Int>.size >= 8 {
      // Sparse file-backed mmap supports the full RAR5 v0 dictionary range (128 KiB .. 4 GiB)
      // without dirtying untouched pages or risking iOS Jetsam termination.
      return Int64(4) << 30
    }
    return 256 * 1024 * 1024
  }

  public func list() throws -> [RarEntry] {
    try scanArchive().entries
  }

  public func extract(
    want: (RarEntry) -> Bool,
    visitor: (RarEntry, RarEntryDecoder?) throws -> Void
  ) throws {
    let scan = try scanArchive()
    var wantedIndices = Set<Int>()
    var lastWantedIndex = -1
    for i in 0..<scan.entries.count {
      if want(scan.entries[i]) {
        wantedIndices.insert(i)
        lastWantedIndex = i
      }
    }
    if wantedIndices.isEmpty { return }

    let format = scan.format
    let rar4Unpacker = format == RarFormat.rar4 ? Rar29Unpacker(maxMemoryBytes: maxMemoryBytes) : nil
    let rar5Unpacker = format == RarFormat.rar5 ? Rar5Unpacker(maxMemoryBytes: maxMemoryBytes) : nil
    defer {
      rar4Unpacker?.close()
      rar5Unpacker?.close()
    }
    let solidWindowHint: Int64 = scan.hasUnknownSize ? -1 : max(256 * 1024, scan.totalUnpackedBytes)

    var volumeIndex = 0
    var newStyle = scan.isNewStyle
    var stream = try openAndSkipSignature(name: resolvedFirstName, format: format)
    defer { stream.close() }
    var entryIndex = -1
    var anySolidSeen = false
    var discardBuf = [UInt8](repeating: 0, count: 32 * 1024)

    while true {
      if lastWantedIndex >= 0 && entryIndex >= lastWantedIndex { break }
      guard let block = try RarHeaderReader.readNextBlock(format: format, stream: stream) else {
        break
      }
      switch block {
      case .main(let mainHdr, let nextOffset):
        if format == RarFormat.rar4 { newStyle = mainHdr.isNewNumbering }
        try stream.seek(to: nextOffset)

      case .endArc(let hasNext, _):
        if !hasNext { return }
        stream.close()
        volumeIndex += 1
        let nextName = RarVolumeNaming.volumeName(firstName: resolvedFirstName, index: volumeIndex, newStyle: newStyle)
        stream = try openAndSkipSignature(name: nextName, format: format)

      case .skip(let nextOffset):
        try stream.seek(to: nextOffset)

      case .file(let fh, let nextOffset):
        if fh.splitBefore {
          try stream.seek(to: nextOffset)
          continue
        }
        entryIndex += 1
        if entryIndex >= scan.entries.count { return }
        let mergedEntry = scan.entries[entryIndex]
        if mergedEntry.encrypted { throw RarError.encrypted }

        let isWanted = wantedIndices.contains(entryIndex)
        let isSolid = mergedEntry.solid || (anySolidSeen && fh.entry.solid)
        if mergedEntry.solid { anySolidSeen = true }

        if mergedEntry.isDirectory || mergedEntry.isSymlink {
          try stream.seek(to: nextOffset)
          if isWanted { try visitor(mergedEntry, nil) }
          continue
        }

        let mustDecodeForSolid = scan.hasSolidEntries && entryIndex < lastWantedIndex
        if !isWanted && !mustDecodeForSolid {
          if !fh.splitAfter {
            try stream.seek(to: nextOffset)
          } else {
            var curStream = stream
            var curNext = nextOffset
            var curSplitAfter = fh.splitAfter
            var curVolIdx = volumeIndex
            while curSplitAfter {
              try curStream.seek(to: curNext)
              curStream.close()
              curVolIdx += 1
              let nextName = RarVolumeNaming.volumeName(firstName: resolvedFirstName, index: curVolIdx, newStyle: newStyle)
              curStream = try openAndSkipSignature(name: nextName, format: format)
              guard let cont = try advanceToSplitContinuation(format: format, stream: curStream, onNewStyle: { newStyle = $0 }) else {
                throw RarError.corrupt("Missing continuation header in \(nextName)")
              }
              curNext = cont.nextOffset
              curSplitAfter = cont.fh.splitAfter
            }
            stream = curStream
            volumeIndex = curVolIdx
            try stream.seek(to: curNext)
          }
          continue
        }

        var curStream = stream
        var curRemaining = fh.packedSize
        var curSplitAfter = fh.splitAfter
        var curVolIdx = volumeIndex
        var finalCrc = fh.partCrc32
        var curNextOffset = nextOffset

        let readPacked: (UnsafeMutablePointer<UInt8>, Int) throws -> Int = { dst, len in
          var written = 0
          while written < len {
            if curRemaining > 0 {
              let toRead = Int(min(curRemaining, UInt64(len - written)))
              let n = try curStream.read(into: dst + written, maxLength: toRead)
              if n <= 0 {
                throw RarError.corrupt("Unexpected EOF in packed data of \(mergedEntry.name)")
              }
              curRemaining -= UInt64(n)
              written += n
              return written
            }
            if !curSplitAfter {
              return written > 0 ? written : -1
            }
            try curStream.seek(to: curNextOffset)
            curStream.close()
            curVolIdx += 1
            let nextName = RarVolumeNaming.volumeName(firstName: self.resolvedFirstName, index: curVolIdx, newStyle: newStyle)
            curStream = try self.openAndSkipSignature(name: nextName, format: format)
            guard let cont = try self.advanceToSplitContinuation(format: format, stream: curStream, onNewStyle: { newStyle = $0 }) else {
              throw RarError.corrupt("Missing continuation header in \(nextName)")
            }
            curRemaining = cont.fh.packedSize
            curSplitAfter = cont.fh.splitAfter
            curNextOffset = cont.nextOffset
            finalCrc = cont.fh.partCrc32
          }
          return written > 0 ? written : -1
        }

        let isStored = (format == RarFormat.rar4 && mergedEntry.method == 0x30)
          || (format == RarFormat.rar5 && mergedEntry.method == 0)

        let entryHint: Int64
        if isSolid || scan.hasSolidEntries {
          entryHint = solidWindowHint
        } else if mergedEntry.unpackedSize < 0 {
          entryHint = -1
        } else {
          entryHint = max(256 * 1024, mergedEntry.unpackedSize)
        }

        let rawDecoder: RarEntryDecoder
        if isStored {
          rawDecoder = StoredDecoder(readPacked: readPacked, unpackedSize: mergedEntry.unpackedSize)
        } else if format == RarFormat.rar4 {
          if mergedEntry.unpackVersion != 29 && mergedEntry.unpackVersion != 36 {
            throw RarError.unsupported("Unsupported RAR4 compression version: \(mergedEntry.unpackVersion)")
          }
          rawDecoder = try rar4Unpacker!.openEntry(
            packedRead: readPacked,
            unpackedSize: mergedEntry.unpackedSize,
            solid: isSolid,
            dictSize: mergedEntry.dictSize,
            windowHint: entryHint,
            hasPackedData: fh.packedSize > 0 || fh.splitAfter,
            consumeSolidTrailer: isSolid || scan.hasSolidEntries
          )
        } else {
          let algoVer = mergedEntry.unpackVersion - 50
          if algoVer != 0 {
            throw RarError.unsupported("Unsupported RAR5 compression version: \(algoVer)")
          }
          rawDecoder = try rar5Unpacker!.openEntry(
            packedRead: readPacked,
            unpackedSize: mergedEntry.unpackedSize,
            solid: isSolid,
            dictSize: mergedEntry.dictSize,
            windowHint: entryHint
          )
        }

        let crcDecoder = CrcVerifyingDecoder(
          delegate: rawDecoder,
          entryName: mergedEntry.name,
          expectedCrc: { finalCrc }
        )

        if isWanted {
          try visitor(mergedEntry, crcDecoder)
        }
        try discardBuf.withUnsafeMutableBufferPointer { buf in
          while (try crcDecoder.read(into: buf.baseAddress!, maxLength: buf.count)) >= 0 {}
        }

        // Drain remaining packed bytes & split parts before moving to next header
        while curRemaining > 0 {
          let skip = Int(min(curRemaining, UInt64(discardBuf.count)))
          let n = try discardBuf.withUnsafeMutableBufferPointer { buf in
            try curStream.read(into: buf.baseAddress!, maxLength: skip)
          }
          if n <= 0 { break }
          curRemaining -= UInt64(n)
        }
        while curSplitAfter {
          try curStream.seek(to: curNextOffset)
          curStream.close()
          curVolIdx += 1
          let nextName = RarVolumeNaming.volumeName(firstName: resolvedFirstName, index: curVolIdx, newStyle: newStyle)
          curStream = try openAndSkipSignature(name: nextName, format: format)
          guard let cont = try advanceToSplitContinuation(format: format, stream: curStream, onNewStyle: { newStyle = $0 }) else {
            throw RarError.corrupt("Missing continuation header in \(nextName)")
          }
          curRemaining = cont.fh.packedSize
          curSplitAfter = cont.fh.splitAfter
          curNextOffset = cont.nextOffset
          finalCrc = cont.fh.partCrc32
          while curRemaining > 0 {
            let skip = Int(min(curRemaining, UInt64(discardBuf.count)))
            let n = try discardBuf.withUnsafeMutableBufferPointer { buf in
              try curStream.read(into: buf.baseAddress!, maxLength: skip)
            }
            if n <= 0 { break }
            curRemaining -= UInt64(n)
          }
        }
        stream = curStream
        volumeIndex = curVolIdx
        try stream.seek(to: curNextOffset)
      }
    }
  }

  private func scanArchive() throws -> ArchiveScan {
    if let cached = cachedScan { return cached }
    guard let firstURL = resolveVolumeURL(resolvedFirstName) else {
      throw RarError.missingVolume(resolvedFirstName)
    }
    let probe = try RarVolumeStream(volumeName: resolvedFirstName, url: firstURL)
    let format: Int
    do {
      var head = [UInt8](repeating: 0, count: 8)
      let got = try head.withUnsafeMutableBufferPointer { ptr in
        try probe.read(into: ptr.baseAddress!, maxLength: 8)
      }
      format = got > 0 ? RarFormat.detect(Array(head[0..<got])) : RarFormat.unknown
      probe.close()
    } catch {
      probe.close()
      throw error
    }
    if format == RarFormat.unknown {
      throw RarError.unsupported("Not a supported RAR4/RAR5 archive")
    }

    var entries: [RarEntry] = []
    var newStyle = RarVolumeNaming.isNewStyle(resolvedFirstName)
    var volumeIndex = 0
    var totalUnpacked: Int64 = 0
    var anySolid = false
    var anyUnknownSize = false
    var stream = try openAndSkipSignature(name: resolvedFirstName, format: format)
    defer { stream.close() }

    while true {
      guard let block = try RarHeaderReader.readNextBlock(format: format, stream: stream) else {
        break
      }
      switch block {
      case .main(let mainHdr, let nextOffset):
        if format == RarFormat.rar4 { newStyle = mainHdr.isNewNumbering }
        if mainHdr.isSolid { anySolid = true }
        try stream.seek(to: nextOffset)

      case .endArc(let hasNext, _):
        if !hasNext {
          let scan = ArchiveScan(
            format: format, isNewStyle: newStyle, entries: entries,
            totalUnpackedBytes: totalUnpacked, hasSolidEntries: anySolid,
            hasUnknownSize: anyUnknownSize
          )
          cachedScan = scan
          return scan
        }
        stream.close()
        volumeIndex += 1
        let nextName = RarVolumeNaming.volumeName(firstName: resolvedFirstName, index: volumeIndex, newStyle: newStyle)
        if resolveVolumeURL(nextName) == nil {
          let scan = ArchiveScan(
            format: format, isNewStyle: newStyle, entries: entries,
            totalUnpackedBytes: totalUnpacked, hasSolidEntries: anySolid,
            hasUnknownSize: anyUnknownSize
          )
          cachedScan = scan
          return scan
        }
        stream = try openAndSkipSignature(name: nextName, format: format)

      case .skip(let nextOffset):
        try stream.seek(to: nextOffset)

      case .file(let fh, let nextOffset):
        if fh.entry.encrypted { throw RarError.encrypted }
        if fh.splitBefore && !entries.isEmpty {
          let idx = entries.count - 1
          entries[idx].packedSize &+= fh.entry.packedSize
          if let c = fh.partCrc32 { entries[idx].crc32 = c }
        } else if !fh.splitBefore {
          if entries.count >= maxEntries {
            throw RarError.corrupt("Archive exceeds maximum entry count (\(maxEntries))")
          }
          entries.append(fh.entry)
          if fh.entry.unpackedSize > 0 {
            let (sum, ovf) = totalUnpacked.addingReportingOverflow(fh.entry.unpackedSize)
            totalUnpacked = ovf ? Int64.max : sum
          } else if fh.entry.unpackedSize < 0 {
            anyUnknownSize = true
          }
          if fh.entry.solid { anySolid = true }
        }
        try stream.seek(to: nextOffset)
      }
    }

    let scan = ArchiveScan(
      format: format, isNewStyle: newStyle, entries: entries,
      totalUnpackedBytes: totalUnpacked, hasSolidEntries: anySolid,
      hasUnknownSize: anyUnknownSize
    )
    cachedScan = scan
    return scan
  }

  private func openAndSkipSignature(name: String, format: Int) throws -> RarVolumeStream {
    guard let url = resolveVolumeURL(name) else {
      throw RarError.missingVolume(name)
    }
    let sigLen = format == RarFormat.rar5 ? RarFormat.rar5SigLen : RarFormat.rar4SigLen
    let s = try RarVolumeStream(volumeName: name, url: url)
    do {
      let head = try s.readFully(count: sigLen)
      if RarFormat.detect(head) != format {
        throw RarError.corrupt("Volume signature mismatch in \(name)")
      }
      return s
    } catch {
      s.close()
      throw error
    }
  }

  private func advanceToSplitContinuation(
    format: Int,
    stream: RarVolumeStream,
    onNewStyle: (Bool) -> Void
  ) throws -> (fh: RarBlockFileHeader, nextOffset: UInt64)? {
    while true {
      guard let block = try RarHeaderReader.readNextBlock(format: format, stream: stream) else {
        return nil
      }
      switch block {
      case .main(let mainHdr, let nextOffset):
        if format == RarFormat.rar4 { onNewStyle(mainHdr.isNewNumbering) }
        try stream.seek(to: nextOffset)
      case .file(let fh, let nextOffset):
        if fh.entry.encrypted { throw RarError.encrypted }
        return fh.splitBefore ? (fh, nextOffset) : nil
      case .skip(let nextOffset):
        try stream.seek(to: nextOffset)
      case .endArc:
        return nil
      }
    }
  }

  private final class StoredDecoder: RarEntryDecoder {
    let readPacked: (UnsafeMutablePointer<UInt8>, Int) throws -> Int
    let unpackedSize: Int64
    var readBytes: Int64 = 0

    init(readPacked: @escaping (UnsafeMutablePointer<UInt8>, Int) throws -> Int, unpackedSize: Int64) {
      self.readPacked = readPacked
      self.unpackedSize = unpackedSize
    }

    func read(into dst: UnsafeMutablePointer<UInt8>, maxLength: Int) throws -> Int {
      if maxLength <= 0 { return 0 }
      if unpackedSize >= 0 && readBytes >= unpackedSize { return -1 }
      let want = unpackedSize >= 0 ? Int(min(Int64(maxLength), unpackedSize - readBytes)) : maxLength
      let n = try readPacked(dst, want)
      if n <= 0 { return -1 }
      readBytes &+= Int64(n)
      return n
    }
  }

  private final class CrcVerifyingDecoder: RarEntryDecoder {
    let delegate: RarEntryDecoder
    let entryName: String
    let expectedCrc: () -> UInt32?
    var crc: UInt32 = 0
    var verified = false

    init(delegate: RarEntryDecoder, entryName: String, expectedCrc: @escaping () -> UInt32?) {
      self.delegate = delegate
      self.entryName = entryName
      self.expectedCrc = expectedCrc
    }

    func read(into dst: UnsafeMutablePointer<UInt8>, maxLength: Int) throws -> Int {
      let n = try delegate.read(into: dst, maxLength: maxLength)
      if n > 0 {
        let buf = UnsafeBufferPointer(start: dst, count: n)
        crc = RarCRC32.update(crc, bytes: buf)
      } else if !verified {
        verified = true
        if let exp = expectedCrc(), crc != exp {
          throw RarError.crcMismatch(entryName)
        }
      }
      return n
    }
  }
}
