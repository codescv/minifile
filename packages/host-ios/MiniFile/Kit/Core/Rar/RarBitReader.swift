// Decoding algorithm derived from libarchive (https://github.com/libarchive/libarchive), BSD-2-Clause. See THIRD_PARTY_NOTICES.md.
import Foundation

final class RarBitReader: @unchecked Sendable {
  static let eofSlackBytes = 64
  private static let bufSize = 16 * 1024

  private let readChunk: (UnsafeMutablePointer<UInt8>, Int) throws -> Int
  private var buf = [UInt8](repeating: 0, count: bufSize)
  private var bufPos = 0
  private var bufEnd = 0
  private var cache: UInt64 = 0
  private var availableBits = 0
  private var eofReached = false
  private var slackFed = 0

  init(readChunk: @escaping (UnsafeMutablePointer<UInt8>, Int) throws -> Int) {
    self.readChunk = readChunk
  }

  func ensure(_ bits: Int) throws -> Bool {
    while availableBits < bits {
      if bufPos >= bufEnd {
        if try !refill() { return false }
      }
      let b = UInt64(buf[bufPos])
      bufPos += 1
      cache = (cache &<< 8) | b
      availableBits += 8
    }
    return true
  }

  func peekBits(_ bits: Int) throws -> UInt32 {
    if bits == 0 { return 0 }
    if try !ensure(bits) {
      throw RarError.corrupt("Truncated RAR bitstream")
    }
    let shift = availableBits - bits
    let mask: UInt64 = bits == 32 ? 0xFFFF_FFFF : ((UInt64(1) &<< UInt64(bits)) &- 1)
    return UInt32((cache &>> UInt64(shift)) & mask)
  }

  func peekBitsOrEof(_ bits: Int) throws -> Int {
    if bits == 0 { return 0 }
    if try !ensure(bits) { return -1 }
    let shift = availableBits - bits
    let mask: UInt64 = bits == 32 ? 0xFFFF_FFFF : ((UInt64(1) &<< UInt64(bits)) &- 1)
    return Int((cache &>> UInt64(shift)) & mask)
  }

  func readBits(_ bits: Int) throws -> Int {
    let v = try peekBits(bits)
    availableBits -= bits
    return Int(v)
  }

  func consume(_ bits: Int) throws {
    if bits <= 0 { return }
    if bits > availableBits {
      if try !ensure(bits) {
        throw RarError.corrupt("Truncated RAR bitstream")
      }
    }
    availableBits -= bits
  }

  func alignToByte() {
    let rem = availableBits & 7
    if rem != 0 { availableBits -= rem }
  }

  func readAlignedByte() throws -> Int {
    if availableBits >= 8 {
      let shift = availableBits - 8
      availableBits -= 8
      return Int((cache &>> UInt64(shift)) & 0xFF)
    }
    availableBits = 0
    if bufPos >= bufEnd {
      if try !refill() { return -1 }
    }
    let b = Int(buf[bufPos])
    bufPos += 1
    return b
  }

  private func refill() throws -> Bool {
    bufPos = 0
    bufEnd = 0
    if !eofReached {
      let n = try buf.withUnsafeMutableBufferPointer { ptr -> Int in
        try readChunk(ptr.baseAddress!, ptr.count)
      }
      if n > 0 {
        bufEnd = n
        return true
      }
      eofReached = true
    }
    if slackFed >= RarBitReader.eofSlackBytes { return false }
    let add = min(buf.count, RarBitReader.eofSlackBytes - slackFed)
    for i in 0..<add { buf[i] = 0 }
    bufEnd = add
    slackFed += add
    return true
  }
}
