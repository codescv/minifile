import Foundation

enum RarCRC32 {
  static let table: [UInt32] = (0..<256).map { i -> UInt32 in
    var c = UInt32(i)
    for _ in 0..<8 {
      c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
    }
    return c
  }

  static func update(_ crc: UInt32, bytes: UnsafeBufferPointer<UInt8>) -> UInt32 {
    var c = ~crc
    for b in bytes {
      c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8)
    }
    return ~c
  }

  static func update(_ crc: UInt32, bytes: [UInt8], offset: Int = 0, length: Int? = nil) -> UInt32 {
    let len = length ?? (bytes.count - offset)
    guard len > 0 else { return crc }
    var c = ~crc
    let end = offset + len
    var i = offset
    while i < end {
      c = table[Int((c ^ UInt32(bytes[i])) & 0xFF)] ^ (c >> 8)
      i += 1
    }
    return ~c
  }

  static func compute(_ bytes: [UInt8], offset: Int = 0, length: Int? = nil) -> UInt32 {
    update(0, bytes: bytes, offset: offset, length: length)
  }
}

final class RarVolumeStream: @unchecked Sendable {
  let volumeName: String
  private let handle: FileHandle
  private let fileSize: UInt64
  private(set) var position: UInt64 = 0
  private var closed = false

  init(volumeName: String, url: URL) throws {
    self.volumeName = volumeName
    guard FileManager.default.fileExists(atPath: url.path) else {
      throw RarError.missingVolume(volumeName)
    }
    let h = try FileHandle(forReadingFrom: url)
    self.handle = h
    let end = try h.seekToEnd()
    self.fileSize = end
    try h.seek(toOffset: 0)
  }

  deinit {
    close()
  }

  func close() {
    if !closed {
      closed = true
      try? handle.close()
    }
  }

  func seek(to offset: UInt64) throws {
    if offset == position { return }
    if offset > fileSize {
      throw RarError.corrupt("Seek past EOF in \(volumeName)")
    }
    try handle.seek(toOffset: offset)
    position = offset
  }

  func read(into buffer: UnsafeMutablePointer<UInt8>, maxLength: Int) throws -> Int {
    guard maxLength > 0 else { return 0 }
    if position >= fileSize { return -1 }
    let remaining = fileSize - position
    let want = Int(min(UInt64(maxLength), remaining))
    guard let data = try handle.read(upToCount: want), !data.isEmpty else {
      return -1
    }
    data.copyBytes(to: buffer, count: data.count)
    position &+= UInt64(data.count)
    return data.count
  }

  func readByteOrEof() throws -> Int {
    if position >= fileSize { return -1 }
    guard let data = try handle.read(upToCount: 1), let b = data.first else {
      return -1
    }
    position &+= 1
    return Int(b)
  }

  func readFullyOrNil(count: Int) throws -> [UInt8]? {
    guard count > 0 else { return [] }
    if position >= fileSize { return nil }
    if UInt64(count) > fileSize - position {
      throw RarError.corrupt("Unexpected EOF in \(volumeName) at offset \(position)")
    }
    guard let data = try handle.read(upToCount: count), data.count == count else {
      throw RarError.corrupt("Unexpected EOF in \(volumeName) at offset \(position)")
    }
    position &+= UInt64(count)
    return [UInt8](data)
  }

  func readFully(count: Int) throws -> [UInt8] {
    guard let bytes = try readFullyOrNil(count: count) else {
      throw RarError.corrupt("Unexpected EOF in \(volumeName) at offset \(position)")
    }
    return bytes
  }
}
