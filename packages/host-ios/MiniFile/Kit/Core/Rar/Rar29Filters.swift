// Decoding algorithm derived from libarchive (https://github.com/libarchive/libarchive), BSD-2-Clause. See THIRD_PARTY_NOTICES.md.
import Foundation

final class Rar29Filters: @unchecked Sendable {
  final class ProgramCode {
    let fingerprint: UInt64
    var usageCount = 0
    var oldFilterLength = 0
    init(fingerprint: UInt64) { self.fingerprint = fingerprint }
  }

  final class FilterInstance {
    let prog: ProgramCode
    let initialRegisters: [UInt32]
    let blockStartPos: Int64
    let blockLength: Int
    var filteredBlockAddress = 0
    var filteredBlockLength = 0

    init(prog: ProgramCode, initialRegisters: [UInt32], blockStartPos: Int64, blockLength: Int) {
      self.prog = prog
      self.initialRegisters = initialRegisters
      self.blockStartPos = blockStartPos
      self.blockLength = blockLength
    }
  }

  private struct MemBitReader {
    let bytes: [UInt8]
    var offset = 0
    var bits: UInt64 = 0
    var available = 0
    var atEof = false

    mutating func readBits(_ count: Int) -> UInt32 {
      if count == 0 { return 0 }
      while available < count && offset < bytes.count {
        bits = (bits &<< 8) | UInt64(bytes[offset])
        offset += 1
        available += 8
      }
      if count > available {
        atEof = true
        return 0
      }
      available -= count
      let mask: UInt64 = count == 32 ? 0xFFFF_FFFF : ((UInt64(1) &<< UInt64(count)) &- 1)
      return UInt32((bits &>> UInt64(available)) & mask)
    }

    mutating func nextVmNumber() -> UInt32 {
      switch readBits(2) {
      case 0: return readBits(4)
      case 1:
        let v = readBits(8)
        return v >= 16 ? v : (0xFFFF_FF00 | (v &<< 4) | readBits(4))
      case 2: return readBits(16)
      default: return readBits(32)
      }
    }
  }

  private static let vmMemorySize = 0x40000
  private static let workSize = 0x3C000
  private static let systemGlobalAddress: UInt32 = 0x3C000
  private static let userGlobalSize: UInt32 = 0x2000

  private static let fpDelta: UInt64 = 0x1D_0E06_077D
  private static let fpE8: UInt64 = 0x35_AD57_6887
  private static let fpE8E9: UInt64 = 0x39_3CD7_E57E
  private static let fpRgb: UInt64 = 0x95_1C2C_5DC8
  private static let fpAudio: UInt64 = 0xD8_BC85_E701
  private static let supportedFingerprints: Set<UInt64> = [fpDelta, fpE8, fpE8E9, fpRgb, fpAudio]

  private var programs: [ProgramCode] = []
  var stack: [FilterInstance] = []
  private var lastFilterNum = 0
  private var vmMemory = [UInt8]()

  var filterStart: Int64 = Int64.max
  var lastEnd: Int64 = 0
  var readyBytes: [UInt8] = []
  var readyOffset = 0
  var readyLength = 0

  func reset() {
    programs.removeAll()
    stack.removeAll()
    lastFilterNum = 0
    filterStart = Int64.max
    lastEnd = 0
    readyOffset = 0
    readyLength = 0
  }

  func parseFilter(bytes: [UInt8], flags: Int, lzssPosition: Int64, windowSize: Int) throws {
    var br = MemBitReader(bytes: bytes)
    let num: Int
    if (flags & 0x80) != 0 {
      var n = Int(br.nextVmNumber())
      if n == 0 {
        stack.removeAll()
        programs.removeAll()
      } else {
        n -= 1
      }
      if n < 0 || n > programs.count {
        throw RarError.corrupt("Invalid RAR VM filter index: \(n)")
      }
      lastFilterNum = n
      num = n
    } else {
      num = lastFilterNum
    }

    var prog: ProgramCode? = num < programs.count ? programs[num] : nil
    prog?.usageCount += 1

    var blockStartPos = Int64(br.nextVmNumber()) &+ lzssPosition
    if (flags & 0x40) != 0 { blockStartPos &+= 258 }

    let blockLengthU32: UInt32 = (flags & 0x20) != 0
      ? br.nextVmNumber()
      : UInt32(prog?.oldFilterLength ?? 0)
    if blockLengthU32 > UInt32(windowSize) || blockLengthU32 > UInt32(Rar29Filters.vmMemorySize) {
      throw RarError.corrupt("Invalid RAR VM filter block length: \(blockLengthU32)")
    }
    let blockLength = Int(blockLengthU32)

    var regs = [UInt32](repeating: 0, count: 8)
    regs[3] = Rar29Filters.systemGlobalAddress
    regs[4] = UInt32(blockLength)
    regs[5] = UInt32(prog?.usageCount ?? 0)
    regs[7] = UInt32(Rar29Filters.vmMemorySize)

    if (flags & 0x10) != 0 {
      let mask = br.readBits(7)
      for i in 0..<7 {
        if (mask & (1 &<< i)) != 0 {
          regs[i] = br.nextVmNumber()
        }
      }
    }

    if prog == nil {
      let codeLenU32 = br.nextVmNumber()
      if codeLenU32 == 0 || codeLenU32 > 0x10000 {
        throw RarError.corrupt("Invalid RAR VM bytecode length: \(codeLenU32)")
      }
      let codeLen = Int(codeLenU32)
      var bytecode = [UInt8](repeating: 0, count: codeLen)
      for i in 0..<codeLen {
        bytecode[i] = UInt8(truncatingIfNeeded: br.readBits(8))
      }
      var xorByte: UInt8 = 0
      for i in 1..<codeLen { xorByte ^= bytecode[i] }
      if bytecode[0] != xorByte {
        throw RarError.corrupt("RAR VM bytecode checksum mismatch")
      }
      let fp = (UInt64(codeLen) &<< 32) | UInt64(RarCRC32.compute(bytecode))
      if !Rar29Filters.supportedFingerprints.contains(fp) {
        throw RarError.unsupported("Unsupported RAR VM filter (0x\(String(fp, radix: 16)))")
      }
      let created = ProgramCode(fingerprint: fp)
      programs.append(created)
      prog = created
    }
    prog!.oldFilterLength = blockLength

    if (flags & 0x08) != 0 {
      let gLen = br.nextVmNumber()
      if gLen > Rar29Filters.userGlobalSize {
        throw RarError.corrupt("Invalid RAR VM global data length: \(gLen)")
      }
      for _ in 0..<gLen { _ = br.readBits(8) }
    }

    if br.atEof {
      throw RarError.corrupt("Truncated RAR VM filter definition")
    }

    let instance = FilterInstance(
      prog: prog!, initialRegisters: regs, blockStartPos: blockStartPos, blockLength: blockLength
    )
    stack.append(instance)
    if stack.count == 1 {
      filterStart = blockStartPos
    }
  }

  @discardableResult
  func executeChain(
    first: FilterInstance,
    window: UnsafeMutablePointer<UInt8>,
    windowMask: Int,
    outOffset: Int64
  ) throws -> Int64 {
    if vmMemory.count < Rar29Filters.vmMemorySize {
      vmMemory = [UInt8](repeating: 0, count: Rar29Filters.vmMemorySize)
    }
    let start = first.blockStartPos
    let end = start &+ Int64(first.blockLength)
    if first.blockLength > Rar29Filters.vmMemorySize {
      throw RarError.corrupt("RAR VM filter block exceeds memory")
    }
    let mask64 = Int64(windowMask)
    for i in 0..<first.blockLength {
      let idx = Int((start &+ Int64(i)) & mask64)
      vmMemory[i] = window[idx]
    }
    try executeOne(first, pos: outOffset)
    var lastAddr = first.filteredBlockAddress
    var lastLen = first.filteredBlockLength

    while let next = stack.first {
      if next.blockStartPos != filterStart || next.blockLength != lastLen { break }
      stack.removeFirst()
      if lastAddr != 0 {
        if lastAddr + lastLen > vmMemory.count || lastLen > vmMemory.count {
          throw RarError.corrupt("RAR VM filter chain out of bounds")
        }
        _ = vmMemory.withUnsafeMutableBufferPointer { buf in
          memmove(buf.baseAddress!, buf.baseAddress! + lastAddr, lastLen)
        }
      }
      try executeOne(next, pos: outOffset)
      lastAddr = next.filteredBlockAddress
      lastLen = next.filteredBlockLength
    }

    if let next = stack.first {
      if next.blockStartPos < end {
        throw RarError.corrupt("Overlapping RAR VM filters")
      }
      filterStart = next.blockStartPos
    } else {
      filterStart = Int64.max
    }
    lastEnd = end
    readyBytes = vmMemory
    readyOffset = lastAddr
    readyLength = lastLen
    return end
  }

  private func executeOne(_ filter: FilterInstance, pos: Int64) throws {
    switch filter.prog.fingerprint {
    case Rar29Filters.fpDelta: try execDelta(filter)
    case Rar29Filters.fpE8: try execE8(filter, pos: pos, e9Also: false)
    case Rar29Filters.fpE8E9: try execE8(filter, pos: pos, e9Also: true)
    case Rar29Filters.fpRgb: try execRgb(filter)
    case Rar29Filters.fpAudio: try execAudio(filter)
    default:
      throw RarError.unsupported("Unsupported RAR VM filter (0x\(String(filter.prog.fingerprint, radix: 16)))")
    }
  }

  private func execDelta(_ filter: FilterInstance) throws {
    let length = Int(filter.initialRegisters[4])
    let numChannels = Int(filter.initialRegisters[0])
    if length < 0 || length > Rar29Filters.workSize / 2 || numChannels <= 0 || numChannels > 128 {
      throw RarError.corrupt("Invalid RAR DELTA filter parameters")
    }
    var src = 0
    let dst = length
    for i in 0..<numChannels {
      var lastByte: UInt8 = 0
      var idx = i
      while idx < length {
        if src >= dst { throw RarError.corrupt("RAR DELTA filter overlap") }
        lastByte = lastByte &- vmMemory[src]
        src += 1
        vmMemory[dst + idx] = lastByte
        idx += numChannels
      }
    }
    filter.filteredBlockAddress = dst
    filter.filteredBlockLength = length
  }

  private func execE8(_ filter: FilterInstance, pos: Int64, e9Also: Bool) throws {
    let length = Int(filter.initialRegisters[4])
    let fileSize: UInt32 = 0x0100_0000
    if length < 0 || length > Rar29Filters.workSize || length <= 4 {
      throw RarError.corrupt("Invalid RAR E8 filter parameters")
    }
    var i = 0
    while i <= length - 5 {
      let op = vmMemory[i]
      if op == 0xE8 || (e9Also && op == 0xE9) {
        let currPos = UInt32(truncatingIfNeeded: pos) &+ UInt32(i) &+ 1
        let rawAddr = readLe32(i + 1)
        let sAddr = Int32(bitPattern: rawAddr)
        if sAddr < 0 && currPos >= ((~rawAddr) &+ 1) {
          writeLe32(i + 1, rawAddr &+ fileSize)
        } else if sAddr >= 0 && rawAddr < fileSize {
          writeLe32(i + 1, rawAddr &- currPos)
        }
        i += 4
      }
      i += 1
    }
    filter.filteredBlockAddress = 0
    filter.filteredBlockLength = length
  }

  private func execRgb(_ filter: FilterInstance) throws {
    let strideLen = Int(filter.initialRegisters[0])
    let byteOffset = Int(filter.initialRegisters[1])
    let blockLength = Int(filter.initialRegisters[4])
    if blockLength < 3 || blockLength > Rar29Filters.workSize / 2 || strideLen < 0 || strideLen > blockLength || byteOffset < 0 || byteOffset > 2 {
      throw RarError.corrupt("Invalid RAR RGB filter parameters")
    }
    var src = 0
    let dst = blockLength
    for i in 0..<3 {
      var b: Int = 0
      var prev = dst + i - strideLen
      var j = i
      while j < blockLength {
        if src >= dst { throw RarError.corrupt("RAR RGB filter overlap") }
        if prev >= dst {
          if prev + 3 >= vmMemory.count { throw RarError.corrupt("RAR RGB prev out of bounds") }
          let p0 = Int(vmMemory[prev])
          let p3 = Int(vmMemory[prev + 3])
          let delta1 = abs(p3 - p0)
          let delta2 = abs(b - p0)
          let delta3 = abs(p3 - p0 + b - p0)
          if delta1 > delta2 || delta1 > delta3 {
            b = delta2 <= delta3 ? p3 : p0
          }
        }
        b = (b &- Int(vmMemory[src])) & 0xFF
        src += 1
        vmMemory[dst + j] = UInt8(b)
        prev += 3
        j += 3
      }
    }
    var i = byteOffset
    while i < blockLength - 2 {
      let g = vmMemory[dst + i + 1]
      vmMemory[dst + i] = vmMemory[dst + i] &+ g
      vmMemory[dst + i + 2] = vmMemory[dst + i + 2] &+ g
      i += 3
    }
    filter.filteredBlockAddress = dst
    filter.filteredBlockLength = blockLength
  }

  private func execAudio(_ filter: FilterInstance) throws {
    let length = Int(filter.initialRegisters[4])
    let numChannels = Int(filter.initialRegisters[0])
    if length < 0 || length > Rar29Filters.workSize / 2 || numChannels <= 0 || numChannels > 128 {
      throw RarError.corrupt("Invalid RAR AUDIO filter parameters")
    }
    var src = 0
    let dst = length
    var err = [Int](repeating: 0, count: 7)
    var deltaHist = [Int](repeating: 0, count: 3)
    var weight = [Int](repeating: 0, count: 3)
    for ch in 0..<numChannels {
      for k in 0..<7 { err[k] = 0 }
      for k in 0..<3 { deltaHist[k] = 0; weight[k] = 0 }
      var lastByte = 0
      var lastDelta = 0
      var count = 0
      var j = ch
      while j < length {
        if src >= dst { throw RarError.corrupt("RAR AUDIO filter overlap") }
        let delta = Int(Int8(bitPattern: vmMemory[src]))
        src += 1
        deltaHist[2] = deltaHist[1]
        deltaHist[1] = lastDelta &- deltaHist[0]
        deltaHist[0] = lastDelta
        let predByte = ((8 &* lastByte &+ weight[0] &* deltaHist[0] &+ weight[1] &* deltaHist[1] &+ weight[2] &* deltaHist[2]) &>> 3) & 0xFF
        let outByte = (predByte &- delta) & 0xFF
        let predError = delta &* 8
        err[0] &+= abs(predError)
        err[1] &+= abs(predError &- deltaHist[0])
        err[2] &+= abs(predError &+ deltaHist[0])
        err[3] &+= abs(predError &- deltaHist[1])
        err[4] &+= abs(predError &+ deltaHist[1])
        err[5] &+= abs(predError &- deltaHist[2])
        err[6] &+= abs(predError &+ deltaHist[2])
        lastDelta = Int(Int8(truncatingIfNeeded: outByte &- lastByte))
        lastByte = outByte
        vmMemory[dst + j] = UInt8(outByte)
        if (count & 0x1F) == 0 {
          var idx = 0
          for k in 1..<7 {
            if err[k] < err[idx] { idx = k }
          }
          for k in 0..<7 { err[k] = 0 }
          switch idx {
          case 1: if weight[0] >= -16 { weight[0] -= 1 }
          case 2: if weight[0] < 16 { weight[0] += 1 }
          case 3: if weight[1] >= -16 { weight[1] -= 1 }
          case 4: if weight[1] < 16 { weight[1] += 1 }
          case 5: if weight[2] >= -16 { weight[2] -= 1 }
          case 6: if weight[2] < 16 { weight[2] += 1 }
          default: break
          }
        }
        count += 1
        j += numChannels
      }
    }
    filter.filteredBlockAddress = dst
    filter.filteredBlockLength = length
  }

  private func readLe32(_ off: Int) -> UInt32 {
    UInt32(vmMemory[off])
      | (UInt32(vmMemory[off + 1]) &<< 8)
      | (UInt32(vmMemory[off + 2]) &<< 16)
      | (UInt32(vmMemory[off + 3]) &<< 24)
  }

  private func writeLe32(_ off: Int, _ v: UInt32) {
    vmMemory[off] = UInt8(truncatingIfNeeded: v)
    vmMemory[off + 1] = UInt8(truncatingIfNeeded: v &>> 8)
    vmMemory[off + 2] = UInt8(truncatingIfNeeded: v &>> 16)
    vmMemory[off + 3] = UInt8(truncatingIfNeeded: v &>> 24)
  }
}
