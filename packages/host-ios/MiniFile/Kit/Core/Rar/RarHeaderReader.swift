// Decoding algorithm derived from libarchive (https://github.com/libarchive/libarchive), BSD-2-Clause. See THIRD_PARTY_NOTICES.md.
import Foundation

struct RarMainHeader: Sendable {
  let isVolume: Bool
  let isNewNumbering: Bool
  let isFirstVolume: Bool
  let isSolid: Bool
  let volumeNumber: UInt64
}

struct RarBlockFileHeader: Sendable {
  let entry: RarEntry
  let dataOffset: UInt64
  let packedSize: UInt64
  let splitBefore: Bool
  let splitAfter: Bool
  let partCrc32: UInt32?
}

enum RarParsedBlock: Sendable {
  case main(RarMainHeader, nextOffset: UInt64)
  case file(RarBlockFileHeader, nextOffset: UInt64)
  case endArc(hasNextVolume: Bool, nextOffset: UInt64)
  case skip(nextOffset: UInt64)

  var nextOffset: UInt64 {
    switch self {
    case .main(_, let n), .file(_, let n), .endArc(_, let n), .skip(let n): return n
    }
  }
}

enum RarHeaderReader {
  private static let maxHeaderSize = 2 * 1024 * 1024
  private static let rar5BaseWindow: Int64 = 0x20000
  private static let filetimeEpochDiff100ns: UInt64 = 116_444_736_000_000_000

  static func readNextBlock(format: Int, stream: RarVolumeStream) throws -> RarParsedBlock? {
    switch format {
    case RarFormat.rar4: return try readRar4Block(stream)
    case RarFormat.rar5: return try readRar5Block(stream)
    default: throw RarError.unsupported("Not a supported RAR archive")
    }
  }

  private static func readRar4Block(_ stream: RarVolumeStream) throws -> RarParsedBlock? {
    guard let base = try stream.readFullyOrNil(count: 7) else { return nil }
    let blockStart = stream.position &- 7
    let type = Int(base[2])
    let flags = Int(u16(base, 3))
    let headerSize = Int(u16(base, 5))
    if headerSize < 7 || headerSize > maxHeaderSize {
      throw RarError.corrupt("Invalid RAR4 header size: \(headerSize)")
    }
    let restLen = headerSize - 7
    let rest = restLen > 0 ? try stream.readFully(count: restLen) : []
    let hasAddSize = (flags & 0x8000) != 0 || type == 0x74 || type == 0x7A
    let addSizeLow: UInt64 = (hasAddSize && rest.count >= 4) ? UInt64(u32(rest, 0)) : 0

    switch type {
    case 0x73:  // MAIN
      if (flags & 0x0080) != 0 { throw RarError.encrypted }
      let hdr = RarMainHeader(
        isVolume: (flags & 0x0001) != 0,
        isNewNumbering: (flags & 0x0010) != 0,
        isFirstVolume: (flags & 0x0100) != 0,
        isSolid: (flags & 0x0008) != 0,
        volumeNumber: 0
      )
      return .main(hdr, nextOffset: blockStart &+ UInt64(headerSize) &+ addSizeLow)

    case 0x74:  // FILE
      if rest.count < 25 { throw RarError.corrupt("Truncated RAR4 file header") }
      var pos = 0
      let packSizeLow = UInt64(u32(rest, pos)); pos += 4
      let unpSizeLow = UInt64(u32(rest, pos)); pos += 4
      let hostOs = Int(rest[pos]); pos += 1
      let fileCrc = u32(rest, pos); pos += 4
      let dosTime = u32(rest, pos); pos += 4
      let unpVer = Int(rest[pos]); pos += 1
      let method = Int(rest[pos]); pos += 1
      let nameSize = Int(u16(rest, pos)); pos += 2
      let attr = UInt64(u32(rest, pos)); pos += 4

      var packSize = packSizeLow
      var unpSize = unpSizeLow
      if (flags & 0x0100) != 0 {
        if pos + 8 > rest.count { throw RarError.corrupt("Truncated RAR4 high sizes") }
        packSize |= UInt64(u32(rest, pos)) &<< 32; pos += 4
        unpSize |= UInt64(u32(rest, pos)) &<< 32; pos += 4
      }
      if pos + nameSize > rest.count {
        throw RarError.corrupt("Truncated RAR4 filename")
      }
      let nameBytes = Array(rest[pos..<(pos + nameSize)])
      pos += nameSize

      let isUnicode = (flags & 0x0200) != 0
      let rawName = decodeRar4Name(nameBytes, isUnicodeFlag: isUnicode).replacingOccurrences(of: "\\", with: "/")
      let isDir = ((flags & 0x00E0) == 0x00E0) || (hostOs == 3 && (attr & 0xF000) == 0x4000)
      let isSymlink = hostOs == 3 && (attr & 0xF000) == 0xA000
      let isEncrypted = (flags & 0x0004) != 0
      let isSolid = (flags & 0x0010) != 0
      let splitBefore = (flags & 0x0001) != 0
      let splitAfter = (flags & 0x0002) != 0
      let dictBits = (flags &>> 5) & 7
      let dictSize: Int64 = isDir ? 0 : (Int64(65536) &<< Int64(dictBits))

      var mtimeMs = dosTimeToEpochMs(dosTime)
      if (flags & 0x0400) != 0 && pos + 8 <= rest.count { pos += 8 }
      if (flags & 0x1000) != 0 && pos + 2 <= rest.count {
        mtimeMs = parseRar4ExtTime(rest, start: pos, fallbackMs: mtimeMs)
      }

      let dataOffset = blockStart &+ UInt64(headerSize)
      let (nextOffset, ovf) = dataOffset.addingReportingOverflow(packSize)
      if ovf { throw RarError.corrupt("RAR4 block offset overflow") }
      let entry = RarEntry(
        name: rawName,
        isDirectory: isDir,
        isSymlink: isSymlink,
        unpackedSize: Int64(min(unpSize, UInt64(Int64.max))),
        packedSize: Int64(min(packSize, UInt64(Int64.max))),
        mtimeMs: mtimeMs,
        crc32: fileCrc,
        hasBlake2: false,
        solid: isSolid,
        unpackVersion: unpVer,
        method: method,
        dictSize: dictSize,
        encrypted: isEncrypted,
        hostOs: hostOs,
        attributes: attr
      )
      return .file(
        RarBlockFileHeader(
          entry: entry,
          dataOffset: dataOffset,
          packedSize: packSize,
          splitBefore: splitBefore,
          splitAfter: splitAfter,
          partCrc32: fileCrc
        ),
        nextOffset: nextOffset
      )

    case 0x7B:  // ENDARC
      let hasNext = (flags & 0x0001) != 0
      return .endArc(hasNextVolume: hasNext, nextOffset: blockStart &+ UInt64(headerSize) &+ addSizeLow)

    default:
      let (nextOffset, ovf) = (blockStart &+ UInt64(headerSize)).addingReportingOverflow(addSizeLow)
      if ovf { throw RarError.corrupt("RAR4 skip offset overflow") }
      return .skip(nextOffset: nextOffset)
    }
  }

  private static func readRar5Block(_ stream: RarVolumeStream) throws -> RarParsedBlock? {
    guard let crcBytes = try stream.readFullyOrNil(count: 4) else { return nil }
    let expectedCrc = u32(crcBytes, 0)
    let (hdrSizeU64, hdrSizeBytes) = try readVintTracked(stream)
    if hdrSizeU64 == 0 || hdrSizeU64 > UInt64(maxHeaderSize) {
      throw RarError.corrupt("Invalid RAR5 header size: \(hdrSizeU64)")
    }
    let hdrSize = Int(hdrSizeU64)
    let hdrBuf = try stream.readFully(count: hdrSize)
    let headerEndPos = stream.position

    var crc = RarCRC32.update(0, bytes: hdrSizeBytes)
    crc = RarCRC32.update(crc, bytes: hdrBuf)
    if crc != expectedCrc {
      throw RarError.corrupt("RAR5 header CRC32 mismatch")
    }

    var r = SliceReader(hdrBuf)
    let type = try r.readVint()
    let flags = try r.readVint()
    let hasExtra = (flags & 0x0001) != 0
    let hasData = (flags & 0x0002) != 0
    let splitBefore = (flags & 0x0008) != 0
    let splitAfter = (flags & 0x0010) != 0

    let extraSize = hasExtra ? try r.readVint() : 0
    if extraSize > UInt64(hdrSize) {
      throw RarError.corrupt("Invalid RAR5 extra area size")
    }
    let dataSize = hasData ? try r.readVint() : 0
    let (nextOffset, ovf) = headerEndPos.addingReportingOverflow(dataSize)
    if ovf { throw RarError.corrupt("RAR5 block offset overflow") }

    switch type {
    case 1:  // MAIN
      let archFlags = try r.readVint()
      let isVol = (archFlags & 0x0001) != 0
      let hasVolNo = (archFlags & 0x0002) != 0
      let isSolid = (archFlags & 0x0004) != 0
      let volNo = hasVolNo ? try r.readVint() : 0
      return .main(
        RarMainHeader(
          isVolume: isVol,
          isNewNumbering: true,
          isFirstVolume: volNo == 0,
          isSolid: isSolid,
          volumeNumber: volNo
        ),
        nextOffset: nextOffset
      )

    case 4:  // CRYPT
      throw RarError.encrypted

    case 2:  // FILE
      let fileFlags = try r.readVint()
      let isDir = (fileFlags & 0x01) != 0
      let hasMtimeU32 = (fileFlags & 0x02) != 0
      let hasCrc = (fileFlags & 0x04) != 0
      let unknownSize = (fileFlags & 0x08) != 0

      let unpSizeRaw = try r.readVint()
      let unpSize: Int64 = unknownSize ? -1 : Int64(min(unpSizeRaw, UInt64(Int64.max)))
      let attr = try r.readVint()
      var mtimeMs: Int64 = hasMtimeU32 ? Int64(try r.readU32()) &* 1000 : 0
      let crc32: UInt32? = hasCrc ? try r.readU32() : nil

      let compInfo = try r.readVint()
      let version = Int(compInfo & 0x3F)
      let isSolid = (compInfo & 0x40) != 0
      let method = Int((compInfo &>> 7) & 0x07)
      let dictExp = Int((compInfo &>> 10) & 0x1F)
      let dictSize: Int64
      if isDir {
        dictSize = 0
      } else if version == 0 {
        dictSize = rar5BaseWindow &<< Int64(dictExp & 0x0F)
      } else {
        let clampedExp = min(dictExp, 30)
        let base = rar5BaseWindow &<< Int64(clampedExp)
        let frac = Int64((compInfo &>> 15) & 0x1F)
        dictSize = base &+ (base / 32) &* frac
      }

      let hostOs = Int(try r.readVint())
      let nameLenU64 = try r.readVint()
      if nameLenU64 > UInt64(hdrSize - r.pos) {
        throw RarError.corrupt("Invalid RAR5 filename length")
      }
      let nameBytes = try r.readBytes(Int(nameLenU64))
      let name = String(decoding: nameBytes, as: UTF8.self).replacingOccurrences(of: "\\", with: "/")

      var encrypted = false
      var hasBlake2 = false
      var isSymlink = false
      if extraSize > 0 {
        let extraStart = hdrSize - Int(extraSize)
        if extraStart < r.pos || extraStart > hdrSize {
          throw RarError.corrupt("Invalid RAR5 extra area offset")
        }
        var er = SliceReader(hdrBuf, pos: extraStart, end: hdrSize)
        while er.remaining > 0 {
          let fieldSizeU64 = try er.readVint()
          if fieldSizeU64 == 0 || fieldSizeU64 > UInt64(er.remaining) { break }
          let fieldEnd = er.pos + Int(fieldSizeU64)
          let fieldType = try er.readVint()
          switch fieldType {
          case 1:
            encrypted = true
          case 2:
            let hashType = try er.readVint()
            if hashType == 0 { hasBlake2 = true }
          case 3:
            let tFlags = try er.readVint()
            let isUnix = (tFlags & 0x01) != 0
            if (tFlags & 0x02) != 0 {
              if isUnix {
                mtimeMs = Int64(try er.readU32()) &* 1000
              } else {
                mtimeMs = filetimeToEpochMs(try er.readU64())
              }
            }
          case 5:
            let redirType = try er.readVint()
            if redirType != 0 { isSymlink = true }
          default:
            break
          }
          er.pos = fieldEnd
        }
      }

      let entry = RarEntry(
        name: name,
        isDirectory: isDir,
        isSymlink: isSymlink,
        unpackedSize: unpSize,
        packedSize: Int64(min(dataSize, UInt64(Int64.max))),
        mtimeMs: mtimeMs,
        crc32: crc32,
        hasBlake2: hasBlake2,
        solid: isSolid,
        unpackVersion: version + 50,
        method: method,
        dictSize: dictSize,
        encrypted: encrypted,
        hostOs: hostOs,
        attributes: attr
      )
      return .file(
        RarBlockFileHeader(
          entry: entry,
          dataOffset: headerEndPos,
          packedSize: dataSize,
          splitBefore: splitBefore,
          splitAfter: splitAfter,
          partCrc32: crc32
        ),
        nextOffset: nextOffset
      )

    case 5:  // ENDARC
      let endFlags = try r.readVint()
      return .endArc(hasNextVolume: (endFlags & 0x0001) != 0, nextOffset: nextOffset)

    default:
      return .skip(nextOffset: nextOffset)
    }
  }

  private static func decodeRar4Name(_ bytes: [UInt8], isUnicodeFlag: Bool) -> String {
    guard !bytes.isEmpty else { return "" }
    let nulIdx = bytes.firstIndex(of: 0)
    if isUnicodeFlag, let nul = nulIdx, nul + 1 < bytes.count {
      var units: [UInt16] = []
      var encPos = nul + 1
      let highByte = UInt16(bytes[encPos]); encPos += 1
      var flagByte: UInt8 = 0
      var flagBits = 0
      while encPos < bytes.count && units.count < bytes.count * 2 {
        if flagBits == 0 {
          flagByte = bytes[encPos]; encPos += 1
          flagBits = 8
        }
        flagBits -= 2
        let mode = (flagByte &>> flagBits) & 3
        switch mode {
        case 0:
          if encPos >= bytes.count { break }
          units.append(UInt16(bytes[encPos])); encPos += 1
        case 1:
          if encPos >= bytes.count { break }
          units.append((highByte &<< 8) | UInt16(bytes[encPos])); encPos += 1
        case 2:
          if encPos + 1 >= bytes.count { encPos = bytes.count; break }
          let lo = UInt16(bytes[encPos])
          let hi = UInt16(bytes[encPos + 1])
          encPos += 2
          units.append((hi &<< 8) | lo)
        default:
          if encPos >= bytes.count { break }
          var len = Int(bytes[encPos]); encPos += 1
          let extra: UInt16
          let hi: UInt16
          if (len & 0x80) != 0 {
            if encPos >= bytes.count { break }
            extra = UInt16(bytes[encPos]); encPos += 1
            hi = highByte
          } else {
            extra = 0
            hi = 0
          }
          len = (len & 0x7F) + 2
          for _ in 0..<len {
            let cp = units.count
            if cp >= nul { break }
            let lo = (UInt16(bytes[cp]) &+ extra) & 0xFF
            units.append((hi &<< 8) | lo)
          }
        }
      }
      if !units.isEmpty {
        return String(decoding: units, as: UTF16.self)
      }
    }
    let clean = nulIdx.map { Array(bytes[0..<$0]) } ?? bytes
    if isValidUtf8(clean) {
      return String(decoding: clean, as: UTF8.self)
    }
    #if os(macOS) || os(iOS) || os(tvOS) || os(watchOS)
      let cfEnc = CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
      )
      if let s = String(data: Data(clean), encoding: String.Encoding(rawValue: cfEnc)) {
        return s
      }
    #endif
    return String(bytes: clean, encoding: .isoLatin1) ?? ""
  }

  private static func isValidUtf8(_ bytes: [UInt8]) -> Bool {
    var i = 0
    while i < bytes.count {
      let b = bytes[i]
      if b <= 0x7F {
        i += 1
      } else if b >= 0xC2 && b <= 0xDF {
        if i + 1 >= bytes.count || (bytes[i + 1] & 0xC0) != 0x80 { return false }
        i += 2
      } else if b >= 0xE0 && b <= 0xEF {
        if i + 2 >= bytes.count { return false }
        let b1 = bytes[i + 1]
        let b2 = bytes[i + 2]
        if (b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 { return false }
        if b == 0xE0 && b1 < 0xA0 { return false }
        if b == 0xED && b1 >= 0xA0 { return false }
        i += 3
      } else if b >= 0xF0 && b <= 0xF4 {
        if i + 3 >= bytes.count { return false }
        let b1 = bytes[i + 1]
        let b2 = bytes[i + 2]
        let b3 = bytes[i + 3]
        if (b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 || (b3 & 0xC0) != 0x80 { return false }
        if b == 0xF0 && b1 < 0x90 { return false }
        if b == 0xF4 && b1 >= 0x90 { return false }
        i += 4
      } else {
        return false
      }
    }
    return true
  }

  private static func parseRar4ExtTime(_ rest: [UInt8], start: Int, fallbackMs: Int64) -> Int64 {
    guard start + 2 <= rest.count else { return fallbackMs }
    let flags = u16(rest, start)
    let rMode = (flags &>> 12) & 0x0F
    if rMode == 0 { return fallbackMs }
    var ms = fallbackMs
    if (rMode & 0x08) != 0 {
      let count = Int(rMode & 0x03)
      if (rMode & 0x04) != 0 && start + 2 + count <= rest.count {
        ms &+= 1000
      }
    }
    return ms
  }

  private static func dosTimeToEpochMs(_ dos: UInt32) -> Int64 {
    var comp = DateComponents()
    comp.second = Int((dos & 0x1F) * 2)
    comp.minute = Int((dos &>> 5) & 0x3F)
    comp.hour = Int((dos &>> 11) & 0x1F)
    comp.day = max(1, min(31, Int((dos &>> 16) & 0x1F)))
    comp.month = max(1, min(12, Int((dos &>> 21) & 0x0F)))
    comp.year = Int((dos &>> 25) & 0x7F) + 1980
    let cal = Calendar(identifier: .gregorian)
    guard let d = cal.date(from: comp) else { return 0 }
    return max(0, Int64(d.timeIntervalSince1970 * 1000.0))
  }

  private static func filetimeToEpochMs(_ ft: UInt64) -> Int64 {
    if ft <= filetimeEpochDiff100ns { return 0 }
    return Int64(min((ft - filetimeEpochDiff100ns) / 10_000, UInt64(Int64.max)))
  }

  private static func readVintTracked(_ stream: RarVolumeStream) throws -> (UInt64, [UInt8]) {
    var raw: [UInt8] = []
    raw.reserveCapacity(10)
    var value: UInt64 = 0
    var shift: UInt64 = 0
    for _ in 0..<10 {
      let b = try stream.readByteOrEof()
      if b < 0 { throw RarError.corrupt("Truncated RAR5 vint") }
      let byte = UInt8(b)
      raw.append(byte)
      if shift < 64 {
        value |= UInt64(byte & 0x7F) &<< shift
      }
      if (byte & 0x80) == 0 {
        return (value, raw)
      }
      shift += 7
    }
    throw RarError.corrupt("RAR5 vint too long")
  }

  private struct SliceReader {
    let buf: [UInt8]
    var pos: Int
    let end: Int

    init(_ buf: [UInt8], pos: Int = 0, end: Int? = nil) {
      self.buf = buf
      self.pos = pos
      self.end = end ?? buf.count
    }

    var remaining: Int { max(0, end - pos) }

    mutating func readVint() throws -> UInt64 {
      var value: UInt64 = 0
      var shift: UInt64 = 0
      for _ in 0..<10 {
        if pos >= end { throw RarError.corrupt("Truncated RAR5 vint in header") }
        let b = buf[pos]; pos += 1
        if shift < 64 {
          value |= UInt64(b & 0x7F) &<< shift
        }
        if (b & 0x80) == 0 { return value }
        shift += 7
      }
      throw RarError.corrupt("RAR5 vint too long in header")
    }

    mutating func readU32() throws -> UInt32 {
      if pos + 4 > end { throw RarError.corrupt("Truncated RAR5 u32") }
      let v = u32(buf, pos)
      pos += 4
      return v
    }

    mutating func readU64() throws -> UInt64 {
      if pos + 8 > end { throw RarError.corrupt("Truncated RAR5 u64") }
      let lo = UInt64(u32(buf, pos))
      let hi = UInt64(u32(buf, pos + 4))
      pos += 8
      return (hi &<< 32) | lo
    }

    mutating func readBytes(_ n: Int) throws -> [UInt8] {
      if n < 0 || pos + n > end { throw RarError.corrupt("Truncated RAR5 bytes") }
      let out = Array(buf[pos..<(pos + n)])
      pos += n
      return out
    }
  }

  private static func u16(_ buf: [UInt8], _ off: Int) -> UInt16 {
    UInt16(buf[off]) | (UInt16(buf[off + 1]) &<< 8)
  }

  private static func u32(_ buf: [UInt8], _ off: Int) -> UInt32 {
    UInt32(buf[off])
      | (UInt32(buf[off + 1]) &<< 8)
      | (UInt32(buf[off + 2]) &<< 16)
      | (UInt32(buf[off + 3]) &<< 24)
  }
}
