import Foundation

public struct RarEntry: Sendable, Equatable {
  public var name: String
  public var isDirectory: Bool
  public var isSymlink: Bool
  public var unpackedSize: Int64
  public var packedSize: Int64
  public var mtimeMs: Int64
  public var crc32: UInt32?
  public var hasBlake2: Bool
  public var solid: Bool
  public var unpackVersion: Int
  public var method: Int
  public var dictSize: Int64
  public var encrypted: Bool
  public var hostOs: Int
  public var attributes: UInt64

  public init(
    name: String,
    isDirectory: Bool,
    isSymlink: Bool,
    unpackedSize: Int64,
    packedSize: Int64,
    mtimeMs: Int64,
    crc32: UInt32?,
    hasBlake2: Bool,
    solid: Bool,
    unpackVersion: Int,
    method: Int,
    dictSize: Int64,
    encrypted: Bool,
    hostOs: Int,
    attributes: UInt64
  ) {
    self.name = name
    self.isDirectory = isDirectory
    self.isSymlink = isSymlink
    self.unpackedSize = unpackedSize
    self.packedSize = packedSize
    self.mtimeMs = mtimeMs
    self.crc32 = crc32
    self.hasBlake2 = hasBlake2
    self.solid = solid
    self.unpackVersion = unpackVersion
    self.method = method
    self.dictSize = dictSize
    self.encrypted = encrypted
    self.hostOs = hostOs
    self.attributes = attributes
  }
}
