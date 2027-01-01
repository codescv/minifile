// Decoding algorithm derived from libarchive (https://github.com/libarchive/libarchive), BSD-2-Clause. See THIRD_PARTY_NOTICES.md.
import Foundation

final class RarHuffmanTable: @unchecked Sendable {
  let size: Int
  let quickBits: Int
  private var decodeLen = [Int](repeating: 0, count: 16)
  private var decodePos = [Int](repeating: 0, count: 16)
  private var decodeNum: [Int]
  private var quickLen: [Int]
  private var quickNum: [Int]
  private var lengthCounts = [Int](repeating: 0, count: 16)
  private var posClone = [Int](repeating: 0, count: 16)

  init(size: Int, quickBits: Int) {
    self.size = size
    self.quickBits = quickBits
    self.decodeNum = [Int](repeating: 0, count: size)
    let qSize = 1 << quickBits
    self.quickLen = [Int](repeating: 0, count: qSize)
    self.quickNum = [Int](repeating: 0, count: qSize)
  }

  func build(bitLengths: [UInt8], offset: Int) throws {
    if offset < 0 || offset + size > bitLengths.count {
      throw RarError.corrupt("Huffman table source out of bounds")
    }
    for i in 0..<16 { lengthCounts[i] = 0 }
    for i in 0..<size {
      let len = Int(bitLengths[offset + i] & 0x0F)
      lengthCounts[len] &+= 1
    }
    lengthCounts[0] = 0

    var upper = 0
    for i in 1...15 {
      upper = (upper &+ lengthCounts[i]) &<< 1
    }
    if upper > 65536 {
      throw RarError.corrupt("Invalid over-subscribed Huffman table")
    }

    for i in 0..<size { decodeNum[i] = 0 }
    decodeLen[0] = 0
    decodePos[0] = 0
    upper = 0
    for i in 1...15 {
      upper &+= lengthCounts[i]
      decodeLen[i] = upper &<< (16 - i)
      decodePos[i] = decodePos[i - 1] &+ lengthCounts[i - 1]
      upper = upper &<< 1
    }

    for i in 0..<16 { posClone[i] = decodePos[i] }
    for i in 0..<size {
      let clen = Int(bitLengths[offset + i] & 0x0F)
      if clen > 0 {
        let p = posClone[clen]
        if p >= 0 && p < size {
          decodeNum[p] = i
          posClone[clen] = p &+ 1
        }
      }
    }

    let quickSize = 1 << quickBits
    var curLen = 1
    let shift = 16 - quickBits
    for code in 0..<quickSize {
      let bitField = code &<< shift
      while curLen < 16 && bitField >= decodeLen[curLen] {
        curLen += 1
      }
      let clamped = curLen > 15 ? 15 : curLen
      quickLen[code] = clamped
      let dist = (bitField &- decodeLen[clamped - 1]) &>> (16 - clamped)
      let pos = decodePos[clamped] &+ dist
      if curLen < 16 && pos >= 0 && pos < size {
        quickNum[code] = decodeNum[pos]
      } else {
        quickNum[code] = 0
      }
    }
  }

  func decode(_ br: RarBitReader) throws -> Int {
    let rawField = Int(try br.peekBits(16)) & 0xFFFE
    if rawField < decodeLen[quickBits] {
      let code = rawField &>> (16 - quickBits)
      try br.consume(quickLen[code])
      return quickNum[code]
    }
    var bits = 15
    if quickBits + 1 < 15 {
      for i in (quickBits + 1)..<15 {
        if rawField < decodeLen[i] {
          bits = i
          break
        }
      }
    }
    try br.consume(bits)
    let dist = (rawField &- decodeLen[bits - 1]) &>> (16 - bits)
    let pos = decodePos[bits] &+ dist
    return (pos >= 0 && pos < size) ? decodeNum[pos] : 0
  }

  func decodeFromField(_ bitField16: Int) -> Int {
    let bf = bitField16 & 0xFFFE
    if bf < decodeLen[quickBits] {
      let code = bf &>> (16 - quickBits)
      return (quickLen[code] &<< 16) | quickNum[code]
    }
    var bits = 15
    if quickBits + 1 < 15 {
      for i in (quickBits + 1)..<15 {
        if bf < decodeLen[i] {
          bits = i
          break
        }
      }
    }
    let dist = (bf &- decodeLen[bits - 1]) &>> (16 - bits)
    let pos = decodePos[bits] &+ dist
    let sym = (pos >= 0 && pos < size) ? decodeNum[pos] : 0
    return (bits &<< 16) | sym
  }
}
