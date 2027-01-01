import Foundation

public enum RarError: Error, LocalizedError, Equatable, Sendable {
  case encrypted
  case unsupported(String)
  case corrupt(String)
  case missingVolume(String)
  case crcMismatch(String)
  case limitExceeded(String)

  public var errorDescription: String? {
    switch self {
    case .encrypted:
      return "Password-protected (encrypted) RAR archives are not supported"
    case .unsupported(let m):
      return m
    case .corrupt(let m):
      return m
    case .missingVolume(let name):
      return "Missing RAR volume: \(name)"
    case .crcMismatch(let entry):
      return "CRC mismatch while extracting \(entry)"
    case .limitExceeded(let m):
      return m
    }
  }
}
