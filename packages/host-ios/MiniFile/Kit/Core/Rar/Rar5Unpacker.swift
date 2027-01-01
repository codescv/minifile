// Decoding algorithm derived from libarchive (https://github.com/libarchive/libarchive), BSD-2-Clause. See THIRD_PARTY_NOTICES.md.
import Foundation

final class Rar5Unpacker: @unchecked Sendable {
  private struct FilterInfo {
    let type: Int
    let blockStart: Int64
    let blockLength: Int
    let channels: Int
  }

  private static let minWindowSize = 256 * 1024
  private static let maxFilterBlockSize: Int64 = 4 * 1024 * 1024
  private static let maxChunkGrowBytes: Int64 = 8 * 1024 * 1024
  private static let maxWindowSize: Int64 = Int64(4) << 30
  private static let huffBC = 20
  private static let huffNC = 306
  private static let huffDC = 64
  private static let huffLDC = 16
  private static let huffRC = 44
  private static let huffTableSize = huffNC + huffDC + huffRC + huffLDC

  private static let filterDelta = 0
  private static let filterE8 = 1
  private static let filterE8E9 = 2
  private static let filterArm = 3

  private let maxMemoryBytes: Int64
  private var windowBuffer: RarWindowBuffer?
  private var window: UnsafeMutablePointer<UInt8>?
  private var windowSize: Int64 = 0
  private var windowMask: Int64 = 0
  private var solidOffset: Int64 = 0
  private var maxWrittenInWindow: Int64 = 0

  private let bd = RarHuffmanTable(size: huffBC, quickBits: 7)
  private let ld = RarHuffmanTable(size: huffNC, quickBits: 10)
  private let dd = RarHuffmanTable(size: huffDC, quickBits: 7)
  private let ldd = RarHuffmanTable(size: huffLDC, quickBits: 6)
  private let rd = RarHuffmanTable(size: huffRC, quickBits: 7)

  private var distCache = [Int64](repeating: 0, count: 4)
  private var lastLen = 0
  private var tablesLoaded = false

  private var filters: [FilterInfo] = []
  private var lastBlockStart: Int64 = 0
  private var lastBlockLength = 0

  private var blockBuf = [UInt8]()
  private var blockSize = 0
  private var blockBitSize = 0
  private var blockIsLast = false
  private var inAddr = 0
  private var bitAddr = 0
  private var blockDone = true

  init(maxMemoryBytes: Int64) {
    self.maxMemoryBytes = maxMemoryBytes
  }

  deinit {
    close()
  }

  func close() {
    windowBuffer?.close()
    windowBuffer = nil
    window = nil
    windowSize = 0
    windowMask = 0
    maxWrittenInWindow = 0
    blockBuf.removeAll(keepingCapacity: false)
  }

  private func nextPow2(_ v: Int64) -> Int64 {
    if v <= 1 { return 1 }
    var n = v - 1
    n |= n &>> 1
    n |= n &>> 2
    n |= n &>> 4
    n |= n &>> 8
    n |= n &>> 16
    n |= n &>> 32
    return (n < 0 || n >= Rar5Unpacker.maxWindowSize) ? Rar5Unpacker.maxWindowSize : (n + 1)
  }

  private func ensureWindow(_ requestedSize: Int64) throws {
    let target = max(Int64(Rar5Unpacker.minWindowSize), requestedSize)
    if target > maxMemoryBytes {
      throw RarError.unsupported(
        "Dictionary too large for this device (\(RarWindowBuffer.formatSize(target)) requested, limit \(RarWindowBuffer.formatSize(maxMemoryBytes)))"
      )
    }
    let pow2 = nextPow2(target)
    if pow2 > maxMemoryBytes {
      throw RarError.unsupported(
        "Dictionary too large for this device (\(RarWindowBuffer.formatSize(pow2)) requested, limit \(RarWindowBuffer.formatSize(maxMemoryBytes)))"
      )
    }
    guard pow2 <= Int64(Int.max) else {
      throw RarError.unsupported(
        "Dictionary too large for this device (\(RarWindowBuffer.formatSize(pow2)))"
      )
    }
    if windowBuffer == nil || windowSize < pow2 {
      let newBuf = try RarWindowBuffer.allocate(capacity: Int(pow2))
      let newPtr = newBuf.ptr
      if let oldBuf = windowBuffer {
        if solidOffset > 0 {
          let copyLen = min(min(windowSize, pow2), solidOffset)
          let oldPtr = oldBuf.ptr
          let oldMask64 = windowMask
          let newMask64 = pow2 - 1
          let start = solidOffset &- copyLen
          var i: Int64 = 0
          while i < copyLen {
            let p = start &+ i
            newPtr[Int(p & newMask64)] = oldPtr[Int(p & oldMask64)]
            i += 1
          }
        }
        oldBuf.close()
      }
      windowBuffer = newBuf
      window = newPtr
      windowSize = pow2
      windowMask = pow2 - 1
    }
  }

  private func resetForNewStream() {
    solidOffset = 0
    for i in 0..<4 { distCache[i] = 0 }
    lastLen = 0
    tablesLoaded = false
    filters.removeAll()
    lastBlockStart = 0
    lastBlockLength = 0
    blockDone = true
    blockIsLast = false
    inAddr = 0
    bitAddr = 0
    if let buf = windowBuffer, maxWrittenInWindow > 0 {
      buf.resetToZero(maxWritten: Int(min(maxWrittenInWindow, windowSize)))
    }
    maxWrittenInWindow = 0
  }

  func openEntry(
    packedRead: @escaping (UnsafeMutablePointer<UInt8>, Int) throws -> Int,
    unpackedSize: Int64,
    solid: Bool,
    dictSize: Int64,
    windowHint: Int64
  ) throws -> RarEntryDecoder {
    let effectiveDict = max(Int64(Rar5Unpacker.minWindowSize), dictSize)
    let effectiveHint: Int64
    if windowHint < 0 {
      effectiveHint = effectiveDict
    } else {
      let clamped = max(Int64(Rar5Unpacker.minWindowSize), windowHint)
      let minFilterWindow = min(min(clamped, Rar5Unpacker.maxFilterBlockSize) &* 2, effectiveDict)
      effectiveHint = max(clamped, minFilterWindow)
    }
    let desired = min(effectiveDict, effectiveHint)
    if !solid {
      resetForNewStream()
      try ensureWindow(desired)
    } else {
      if windowBuffer == nil {
        resetForNewStream()
        try ensureWindow(desired)
      } else if desired > windowSize {
        try ensureWindow(desired)
      }
      filters.removeAll()
      lastBlockStart = 0
      lastBlockLength = 0
      blockDone = true
      blockIsLast = false
    }
    return EntryStream(owner: self, packedRead: packedRead, unpackedSize: unpackedSize)
  }

  private final class EntryStream: RarEntryDecoder {
    let owner: Rar5Unpacker
    let packedRead: (UnsafeMutablePointer<UInt8>, Int) throws -> Int
    let unpackedSize: Int64
    var writePtr: Int64 = 0
    var lastWritePtr: Int64 = 0
    var filteredBuf: [UInt8] = []
    var filteredPos = 0
    var filteredLen = 0
    var eof: Bool

    init(
      owner: Rar5Unpacker,
      packedRead: @escaping (UnsafeMutablePointer<UInt8>, Int) throws -> Int,
      unpackedSize: Int64
    ) {
      self.owner = owner
      self.packedRead = packedRead
      self.unpackedSize = unpackedSize
      self.eof = unpackedSize == 0
    }

    func read(into dst: UnsafeMutablePointer<UInt8>, maxLength: Int) throws -> Int {
      if maxLength <= 0 { return 0 }
      if eof && filteredLen == 0 && lastWritePtr >= writePtr { return -1 }

      var copied = 0
      while copied < maxLength {
        if filteredLen > 0 {
          let avail = min(filteredLen, maxLength - copied)
          _ = filteredBuf.withUnsafeBufferPointer { buf in
            memcpy(dst + copied, buf.baseAddress! + filteredPos, avail)
          }
          filteredPos += avail
          filteredLen -= avail
          lastWritePtr &+= Int64(avail)
          copied += avail
          continue
        }
        if let flt = owner.filters.first {
          if writePtr >= flt.blockStart &+ Int64(flt.blockLength) {
            if lastWritePtr < flt.blockStart {
              let avail = Int(min(flt.blockStart - lastWritePtr, Int64(maxLength - copied)))
              copyFromWindow(startPos: owner.solidOffset &+ lastWritePtr, dst: dst + copied, count: avail)
              lastWritePtr &+= Int64(avail)
              copied += avail
              continue
            }
            owner.filters.removeFirst()
            filteredBuf = try runFilter(flt)
            filteredPos = 0
            filteredLen = flt.blockLength
            continue
          }
          if lastWritePtr < flt.blockStart && lastWritePtr < writePtr {
            let avail = Int(min(min(writePtr, flt.blockStart) - lastWritePtr, Int64(maxLength - copied)))
            copyFromWindow(startPos: owner.solidOffset &+ lastWritePtr, dst: dst + copied, count: avail)
            lastWritePtr &+= Int64(avail)
            copied += avail
            continue
          }
        } else if lastWritePtr < writePtr {
          let avail = Int(min(writePtr - lastWritePtr, Int64(maxLength - copied)))
          copyFromWindow(startPos: owner.solidOffset &+ lastWritePtr, dst: dst + copied, count: avail)
          lastWritePtr &+= Int64(avail)
          copied += avail
          continue
        }
        if unpackedSize >= 0 && lastWritePtr >= unpackedSize {
          eof = true
          break
        }
        if owner.blockDone {
          if owner.blockIsLast {
            eof = true
            break
          }
          if try !readNextBlock() {
            eof = true
            break
          }
        }
        try decodeBlockChunk()
      }
      if eof && filteredLen == 0 && lastWritePtr >= writePtr {
        owner.solidOffset &+= writePtr
      }
      return (copied == 0 && eof) ? -1 : copied
    }

    private func readExact(into dst: UnsafeMutablePointer<UInt8>, count: Int) throws -> Bool {
      var got = 0
      while got < count {
        let n = try packedRead(dst + got, count - got)
        if n <= 0 {
          if got == 0 { return false }
          throw RarError.corrupt("Truncated RAR5 compressed block")
        }
        got += n
      }
      return true
    }

    private func readNextBlock() throws -> Bool {
      var head2 = [UInt8](repeating: 0, count: 2)
      let ok = try head2.withUnsafeMutableBufferPointer { ptr in
        try readExact(into: ptr.baseAddress!, count: 2)
      }
      if !ok { return false }
      let blockFlags = Int(head2[0])
      let cksum = Int(head2[1])
      let bitSize = (blockFlags & 7) + 1
      let byteCount = (blockFlags &>> 3) & 7
      let isLast = ((blockFlags &>> 6) & 1) != 0
      let tablePresent = ((blockFlags &>> 7) & 1) != 0
      if byteCount > 2 {
        throw RarError.corrupt("Unsupported RAR5 block header byte count: \(byteCount)")
      }
      var sizeBytes = [UInt8](repeating: 0, count: byteCount + 1)
      let sizeCount = sizeBytes.count
      let sizeOk = try sizeBytes.withUnsafeMutableBufferPointer { ptr in
        try readExact(into: ptr.baseAddress!, count: sizeCount)
      }
      if !sizeOk { throw RarError.corrupt("Truncated RAR5 block size") }
      var sz = 0
      for i in 0..<sizeBytes.count {
        sz |= Int(sizeBytes[i]) &<< (i * 8)
      }
      let expectedCksum = (0x5A ^ blockFlags ^ (sz & 0xFF) ^ ((sz &>> 8) & 0xFF) ^ ((sz &>> 16) & 0xFF)) & 0xFF
      if cksum != expectedCksum {
        throw RarError.corrupt("RAR5 block header checksum mismatch")
      }
      let needed = sz + 8
      if owner.blockBuf.count < needed {
        owner.blockBuf = [UInt8](repeating: 0, count: needed)
      }
      if sz > 0 {
        let dataOk = try owner.blockBuf.withUnsafeMutableBufferPointer { ptr in
          try readExact(into: ptr.baseAddress!, count: sz)
        }
        if !dataOk { throw RarError.corrupt("Truncated RAR5 block payload") }
      }
      for i in sz..<(sz + 8) { owner.blockBuf[i] = 0 }
      owner.blockSize = sz
      owner.blockBitSize = bitSize
      owner.blockIsLast = isLast
      owner.inAddr = 0
      owner.bitAddr = 0
      owner.blockDone = false
      if tablePresent {
        try parseTables()
        owner.tablesLoaded = true
      } else if !owner.tablesLoaded {
        throw RarError.corrupt("RAR5 block missing initial Huffman tables")
      }
      return true
    }

    private func parseTables() throws {
      var bitLengths = [UInt8](repeating: 0, count: Rar5Unpacker.huffBC)
      var w = 0
      var i = 0
      var nibbleShift = 4
      var nibbleMask: UInt8 = 0xF0
      while w < Rar5Unpacker.huffBC {
        if i >= owner.blockSize { throw RarError.corrupt("Truncated RAR5 Huffman precode") }
        var value = Int((owner.blockBuf[i] & nibbleMask) &>> nibbleShift)
        if nibbleMask == 0x0F { i += 1 }
        nibbleMask ^= 0xFF
        nibbleShift ^= 4
        if value == 15 {
          if i >= owner.blockSize { throw RarError.corrupt("Truncated RAR5 Huffman precode escape") }
          value = Int((owner.blockBuf[i] & nibbleMask) &>> nibbleShift)
          if nibbleMask == 0x0F { i += 1 }
          nibbleMask ^= 0xFF
          nibbleShift ^= 4
          if value == 0 {
            bitLengths[w] = 15
            w += 1
          } else {
            var k = 0
            while k < value + 2 && w < Rar5Unpacker.huffBC {
              bitLengths[w] = 0
              w += 1
              k += 1
            }
          }
        } else {
          bitLengths[w] = UInt8(value)
          w += 1
        }
      }
      owner.inAddr = i
      owner.bitAddr = nibbleShift ^ 4
      try owner.bd.build(bitLengths: bitLengths, offset: 0)

      var table = [UInt8](repeating: 0, count: Rar5Unpacker.huffTableSize)
      var ti = 0
      while ti < Rar5Unpacker.huffTableSize {
        let sym = try decodeSymbol(owner.bd)
        if sym < 16 {
          table[ti] = UInt8(sym)
          ti += 1
        } else if sym < 18 {
          if ti == 0 { throw RarError.corrupt("Invalid RAR5 Huffman repeat at index 0") }
          let n = sym == 16 ? (try readConsumeBits(3)) + 3 : (try readConsumeBits(7)) + 11
          let prev = table[ti - 1]
          var k = 0
          while k < n && ti < Rar5Unpacker.huffTableSize {
            table[ti] = prev
            ti += 1
            k += 1
          }
        } else {
          let n = sym == 18 ? (try readConsumeBits(3)) + 3 : (try readConsumeBits(7)) + 11
          var k = 0
          while k < n && ti < Rar5Unpacker.huffTableSize {
            table[ti] = 0
            ti += 1
            k += 1
          }
        }
      }
      var off = 0
      try owner.ld.build(bitLengths: table, offset: off); off += Rar5Unpacker.huffNC
      try owner.dd.build(bitLengths: table, offset: off); off += Rar5Unpacker.huffDC
      try owner.ldd.build(bitLengths: table, offset: off); off += Rar5Unpacker.huffLDC
      try owner.rd.build(bitLengths: table, offset: off)
    }

    @inline(__always)
    private func readBits16() throws -> Int {
      if owner.inAddr >= owner.blockSize || owner.inAddr + 2 >= owner.blockBuf.count {
        throw RarError.corrupt("Premature end of RAR5 block")
      }
      let b0 = Int(owner.blockBuf[owner.inAddr])
      let b1 = Int(owner.blockBuf[owner.inAddr + 1])
      let b2 = Int(owner.blockBuf[owner.inAddr + 2])
      let v = (b0 &<< 16) | (b1 &<< 8) | b2
      return (v &>> (8 - owner.bitAddr)) & 0xFFFF
    }

    @inline(__always)
    private func readBits32() throws -> UInt32 {
      if owner.inAddr >= owner.blockSize || owner.inAddr + 4 >= owner.blockBuf.count {
        throw RarError.corrupt("Premature end of RAR5 block")
      }
      let b0 = UInt32(owner.blockBuf[owner.inAddr])
      let b1 = UInt32(owner.blockBuf[owner.inAddr + 1])
      let b2 = UInt32(owner.blockBuf[owner.inAddr + 2])
      let b3 = UInt32(owner.blockBuf[owner.inAddr + 3])
      let b4 = UInt32(owner.blockBuf[owner.inAddr + 4])
      let v = (b0 &<< 24) | (b1 &<< 16) | (b2 &<< 8) | b3
      return (v &<< UInt32(owner.bitAddr)) | (b4 &>> UInt32(8 - owner.bitAddr))
    }

    @inline(__always)
    private func skipBits(_ bits: Int) {
      let nb = owner.bitAddr + bits
      owner.inAddr += nb &>> 3
      owner.bitAddr = nb & 7
    }

    @inline(__always)
    private func readConsumeBits(_ n: Int) throws -> Int {
      let v = (try readBits16()) &>> (16 - n)
      skipBits(n)
      return v
    }

    @inline(__always)
    private func decodeSymbol(_ table: RarHuffmanTable) throws -> Int {
      let packed = table.decodeFromField(try readBits16())
      skipBits(packed &>> 16)
      return packed & 0xFFFF
    }

    private func decodeCodeLength(_ code: Int) throws -> Int {
      let lbits: Int
      var length = 2
      if code < 8 {
        lbits = 0
        length += code
      } else {
        lbits = code / 4 - 1
        length += (4 | (code & 3)) &<< lbits
      }
      if lbits > 0 { length &+= try readConsumeBits(lbits) }
      return length
    }

    private func parseFilterData() throws -> UInt32 {
      let bytes = (try readConsumeBits(2)) + 1
      var data: UInt32 = 0
      for i in 0..<bytes {
        let b = UInt32((try readBits16()) &>> 8)
        data &+= b &<< UInt32(i * 8)
        skipBits(8)
      }
      return data
    }

    private func parseFilter() throws {
      let startDelta = Int64(try parseFilterData())
      let blockLenU32 = try parseFilterData()
      let filterType = try readConsumeBits(3)
      let blockStart = writePtr &+ startDelta
      if blockLenU32 < 4 || blockLenU32 > 0x40_0000 || Int64(blockLenU32) > (owner.windowSize &>> 1) {
        throw RarError.corrupt("Invalid RAR5 filter length: \(blockLenU32)")
      }
      let blockLen = Int(blockLenU32)
      if owner.lastBlockStart != 0 && owner.lastBlockLength != 0 && blockStart < owner.lastBlockStart &+ Int64(owner.lastBlockLength) {
        throw RarError.corrupt("Invalid RAR5 filter start offset")
      }
      let channels = filterType == Rar5Unpacker.filterDelta ? ((try readConsumeBits(5)) + 1) : 0
      if filterType != Rar5Unpacker.filterDelta && filterType != Rar5Unpacker.filterE8
        && filterType != Rar5Unpacker.filterE8E9 && filterType != Rar5Unpacker.filterArm
      {
        throw RarError.unsupported("Unsupported RAR5 filter type: \(filterType)")
      }
      owner.filters.append(FilterInfo(type: filterType, blockStart: blockStart, blockLength: blockLen, channels: channels))
      owner.lastBlockStart = blockStart
      owner.lastBlockLength = blockLen
    }

    private func copyString(matchLen: Int, dist: Int64) throws {
      guard let w = owner.window else { throw RarError.corrupt("RAR5 window unallocated") }
      if dist <= 0 || dist > owner.windowSize {
        throw RarError.corrupt("Invalid RAR5 match distance: \(dist)")
      }
      if unpackedSize >= 0 && (writePtr > unpackedSize || Int64(matchLen) > unpackedSize - writePtr) {
        throw RarError.corrupt("Uncompressed RAR5 data exceeds declared size")
      }
      let mask = owner.windowMask
      var wp = owner.solidOffset &+ writePtr
      var rp = wp &- dist
      for _ in 0..<matchLen {
        w[Int(wp & mask)] = w[Int(rp & mask)]
        wp &+= 1
        rp &+= 1
      }
      writePtr &+= Int64(matchLen)
      let endPos = owner.solidOffset &+ writePtr
      if endPos > owner.maxWrittenInWindow { owner.maxWrittenInWindow = endPos }
    }

    private func decodeBlockChunk() throws {
      let maxGrow = min(owner.windowSize &>> 1, Rar5Unpacker.maxChunkGrowBytes)
      guard let w = owner.window else { throw RarError.corrupt("RAR5 window unallocated") }
      let mask = owner.windowMask
      while true {
        if writePtr &- lastWritePtr > maxGrow { break }
        if owner.inAddr > owner.blockSize - 1 || (owner.inAddr == owner.blockSize - 1 && owner.bitAddr >= owner.blockBitSize) {
          owner.blockDone = true
          break
        }
        let num = try decodeSymbol(owner.ld)
        if num < 256 {
          if unpackedSize >= 0 && writePtr >= unpackedSize {
            throw RarError.corrupt("Uncompressed RAR5 data exceeds declared size")
          }
          w[Int((owner.solidOffset &+ writePtr) & mask)] = UInt8(num)
          writePtr &+= 1
          let endPos = owner.solidOffset &+ writePtr
          if endPos > owner.maxWrittenInWindow { owner.maxWrittenInWindow = endPos }
        } else if num >= 262 {
          var matchLen = try decodeCodeLength(num - 262)
          let distSlot = try decodeSymbol(owner.dd)
          var dist: Int64 = 1
          let dbits: Int
          if distSlot < 4 {
            dbits = 0
            dist += Int64(distSlot)
          } else {
            dbits = distSlot / 2 - 1
            dist &+= Int64(UInt64(2 | (distSlot & 1)) &<< UInt64(dbits))
          }
          if dbits > 0 {
            if dbits >= 4 {
              if dbits > 4 {
                let add = try readBits32()
                skipBits(dbits - 4)
                let shifted = (UInt64(add) &>> UInt64(36 - dbits)) &<< 4
                let (d2, ovf1) = dist.addingReportingOverflow(Int64(shifted))
                if ovf1 || d2 < 0 { throw RarError.corrupt("RAR5 distance overflow") }
                dist = d2
              }
              let lowDist = Int64(try decodeSymbol(owner.ldd))
              if dist < 0 || dist > Rar5Unpacker.maxWindowSize - lowDist {
                throw RarError.corrupt("RAR5 distance overflow")
              }
              dist += lowDist
            } else {
              dist &+= Int64(try readConsumeBits(dbits))
            }
          }
          if dist > 0x100 {
            matchLen += 1
            if dist > 0x2000 {
              matchLen += 1
              if dist > 0x40000 { matchLen += 1 }
            }
          }
          owner.distCache[3] = owner.distCache[2]
          owner.distCache[2] = owner.distCache[1]
          owner.distCache[1] = owner.distCache[0]
          owner.distCache[0] = dist
          owner.lastLen = matchLen
          try copyString(matchLen: matchLen, dist: dist)
        } else if num == 256 {
          try parseFilter()
        } else if num == 257 {
          if owner.lastLen != 0 {
            try copyString(matchLen: owner.lastLen, dist: owner.distCache[0])
          }
        } else {
          let idx = num - 258
          if idx < 0 || idx >= 4 { throw RarError.corrupt("Invalid RAR5 distCache index") }
          let dist = owner.distCache[idx]
          for k in stride(from: idx, through: 1, by: -1) {
            owner.distCache[k] = owner.distCache[k - 1]
          }
          owner.distCache[0] = dist
          let lenSlot = try decodeSymbol(owner.rd)
          let matchLen = try decodeCodeLength(lenSlot)
          owner.lastLen = matchLen
          try copyString(matchLen: matchLen, dist: dist)
        }
      }
    }

    private func runFilter(_ flt: FilterInfo) throws -> [UInt8] {
      guard let w = owner.window else { throw RarError.corrupt("RAR5 window unallocated") }
      var out = [UInt8](repeating: 0, count: flt.blockLength)
      let base = owner.solidOffset &+ flt.blockStart
      let mask = owner.windowMask
      switch flt.type {
      case Rar5Unpacker.filterDelta:
        var srcPos: Int64 = 0
        for i in 0..<flt.channels {
          var prev: UInt8 = 0
          var dstPos = i
          while dstPos < flt.blockLength {
            let b = w[Int((base &+ srcPos) & mask)]
            prev = prev &- b
            out[dstPos] = prev
            srcPos += 1
            dstPos += flt.channels
          }
        }
      case Rar5Unpacker.filterE8, Rar5Unpacker.filterE8E9:
        let extended = flt.type == Rar5Unpacker.filterE8E9
        let fileSize: UInt32 = 0x0100_0000
        out.withUnsafeMutableBufferPointer { buf in
          copyFromWindow(startPos: base, dst: buf.baseAddress!, count: flt.blockLength)
        }
        var i = 0
        while i < flt.blockLength - 4 {
          let b = out[i]; i += 1
          if b == 0xE8 || (extended && b == 0xE9) {
            let offset = UInt32((Int64(i) &+ flt.blockStart) % Int64(fileSize))
            let addr = readLe32(out, i)
            if (addr & 0x8000_0000) != 0 {
              if ((addr &+ offset) & 0x8000_0000) == 0 {
                writeLe32(&out, i, addr &+ fileSize)
              }
            } else {
              if ((addr &- fileSize) & 0x8000_0000) != 0 {
                writeLe32(&out, i, addr &- offset)
              }
            }
            i += 4
          }
        }
      case Rar5Unpacker.filterArm:
        out.withUnsafeMutableBufferPointer { buf in
          copyFromWindow(startPos: base, dst: buf.baseAddress!, count: flt.blockLength)
        }
        var i = 0
        while i < flt.blockLength - 3 {
          if out[i + 3] == 0xEB {
            var offset = readLe32(out, i) & 0x00FF_FFFF
            offset = (offset &- UInt32(truncatingIfNeeded: (Int64(i) &+ flt.blockStart) / 4)) & 0x00FF_FFFF
            writeLe32(&out, i, offset | 0xEB00_0000)
          }
          i += 4
        }
      default:
        throw RarError.unsupported("Unsupported RAR5 filter type: \(flt.type)")
      }
      return out
    }

    private func copyFromWindow(startPos: Int64, dst: UnsafeMutablePointer<UInt8>, count: Int) {
      guard let w = owner.window else { return }
      let startIdx = Int(startPos & owner.windowMask)
      let first = min(count, Int(owner.windowSize) - startIdx)
      memcpy(dst, w + startIdx, first)
      if first < count {
        memcpy(dst + first, w, count - first)
      }
    }

    private func readLe32(_ buf: [UInt8], _ off: Int) -> UInt32 {
      UInt32(buf[off])
        | (UInt32(buf[off + 1]) &<< 8)
        | (UInt32(buf[off + 2]) &<< 16)
        | (UInt32(buf[off + 3]) &<< 24)
    }

    private func writeLe32(_ buf: inout [UInt8], _ off: Int, _ v: UInt32) {
      buf[off] = UInt8(truncatingIfNeeded: v)
      buf[off + 1] = UInt8(truncatingIfNeeded: v &>> 8)
      buf[off + 2] = UInt8(truncatingIfNeeded: v &>> 16)
      buf[off + 3] = UInt8(truncatingIfNeeded: v &>> 24)
    }
  }
}
