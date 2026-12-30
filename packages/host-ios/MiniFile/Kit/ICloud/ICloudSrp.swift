import CryptoKit
import Foundation
import Security

public enum ICloudSrpError: Error, LocalizedError, Equatable {
  case randomGenerationFailed(OSStatus)
  case unsupportedProtocol(String)
  case invalidIterations(Int)
  case invalidServerB
  case zeroScramblingParameter

  public var errorDescription: String? {
    switch self {
    case .randomGenerationFailed(let status):
      return "SRP secure random generation failed (status \(status))"
    case .unsupportedProtocol(let proto):
      return "Unsupported Apple SRP password protocol: \(proto)"
    case .invalidIterations(let n):
      return "Invalid SRP PBKDF2 iteration count: \(n)"
    case .invalidServerB:
      return "Invalid server SRP public value B"
    case .zeroScramblingParameter:
      return "SRP scrambling parameter u is zero"
    }
  }
}

public struct ICloudSrpProof: Equatable, Sendable {
  public let K: Data
  public let M1: Data
  public let M2: Data

  public init(K: Data, M1: Data, M2: Data) {
    self.K = K
    self.M1 = M1
    self.M2 = M2
  }
}

/// RFC 5054 2048-bit SRP-6a (SHA-256, `g = 2`, Apple `NoUserNameInX`, `s2k` / `s2k_fo`) client.
public struct ICloudSrpClient: Sendable {
  public static let nLenBytes = 256
  public static let nHex =
    "AC6BDB41324A9A9BF166DE5E1389582FAF72B6651987EE07FC3192943DB56050"
    + "A37329CBB4A099ED8193E0757767A13DD52312AB4B03310DCD7F48A9DA04FD50"
    + "E8083969EDB767B0CF6095179A163AB3661A05FBD5FAAAE82918A9962F0B93B8"
    + "55F97993EC975EEAA80D740ADBF4FF747359D041D5C33EA71D281E446B14773B"
    + "CA97B43A23FB801676BD207A436C6481F1D2B9078717461A5B9D32E688F87748"
    + "544523B524B0D57D5EA77A2775D2ECFA032CFBDBF52FB3786160279004E57AE6"
    + "AF874E7303CE53299CCC041C7BC308D82A5698F3A8D0C38271AE35F8E9DBFBB6"
    + "94B5C803D89F7AE435DE236D525F54759B65E372FCD68EF20FA7111F9E4AFF73"

  public static let N = SRPBigUInt(hex: nHex)!
  public static let g = SRPBigUInt(2)
  public static let montgomery = SRPBigUInt.MontgomeryContext(modulus: N)

  /// Multiplier `k = H(pad(N) || pad(g))`.
  public static let k: SRPBigUInt = {
    let nBytes = N.bigEndianData(paddedTo: nLenBytes)
    let gBytes = g.bigEndianData(paddedTo: nLenBytes)
    var hasher = SHA256()
    hasher.update(data: nBytes)
    hasher.update(data: gBytes)
    return SRPBigUInt(bigEndianData: Data(hasher.finalize()))
  }()

  /// Constant `H(pad(g)) XOR H(pad(N))`.
  public static let hxor: Data = {
    let hg = Array(SHA256.hash(data: g.bigEndianData(paddedTo: nLenBytes)))
    let hn = Array(SHA256.hash(data: N.bigEndianData(paddedTo: nLenBytes)))
    return Data(zip(hg, hn).map { $0 ^ $1 })
  }()

  public let a: SRPBigUInt
  public let A: SRPBigUInt

  /// Generates a fresh 32-byte cryptographically random secret `a` via `SecRandomCopyBytes`.
  public init() throws {
    var secret = SRPBigUInt.zero
    for _ in 0..<8 {
      var bytes = [UInt8](repeating: 0, count: 32)
      let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
      guard status == errSecSuccess else {
        throw ICloudSrpError.randomGenerationFailed(status)
      }
      let candidate = SRPBigUInt(bigEndianData: Data(bytes))
      if !candidate.isZero {
        secret = candidate
        break
      }
    }
    guard !secret.isZero else {
      throw ICloudSrpError.randomGenerationFailed(errSecParam)
    }
    self.init(secretA: secret)
  }

  /// Deterministic initializer for verified SRP-6a test vectors.
  public init(secretA: SRPBigUInt) {
    self.a = secretA
    self.A = Self.montgomery.modPow(Self.g, secretA)
  }

  /// Left-padded 256-byte big-endian encoding of client public value `A`.
  public var publicABytes: Data {
    A.bigEndianData(paddedTo: Self.nLenBytes)
  }

  public var publicABase64: String {
    publicABytes.base64EncodedString()
  }

  /// RFC 2898 PBKDF2-HMAC-SHA256 operating directly on raw `Data` bytes (safe for `s2k` binary
  /// input).
  public static func pbkdf2HMACSHA256(
    password: Data, salt: Data, iterations: Int, keyLength: Int = 32
  ) throws -> Data {
    guard iterations > 0 else { throw ICloudSrpError.invalidIterations(iterations) }
    guard keyLength > 0 else { return Data() }

    let key = SymmetricKey(data: password)
    let hashLen = SHA256.byteCount
    let blockCount = (keyLength + hashLen - 1) / hashLen
    var output = Data()
    output.reserveCapacity(blockCount * hashLen)

    for blockIndex in 1...blockCount {
      var blockSalt = salt
      var beIndex = UInt32(blockIndex).bigEndian
      withUnsafeBytes(of: &beIndex) { blockSalt.append(contentsOf: $0) }

      var u = Array(HMAC<SHA256>.authenticationCode(for: blockSalt, using: key))
      var t = u
      if iterations > 1 {
        for _ in 1..<iterations {
          u = Array(HMAC<SHA256>.authenticationCode(for: u, using: key))
          for j in 0..<hashLen {
            t[j] ^= u[j]
          }
        }
      }
      output.append(contentsOf: t)
    }
    return Data(output.prefix(keyLength))
  }

  /// Apple SRP password derivation (`s2k` = raw 32-byte SHA-256; `s2k_fo` = 64-byte lowercase hex).
  public static func derivePassword(
    password: String, salt: Data, iterations: Int, protocol srpProtocol: String
  ) throws -> Data {
    let passHash = Data(SHA256.hash(data: Data(password.utf8)))
    let passInput: Data
    switch srpProtocol {
    case "s2k":
      passInput = passHash
    case "s2k_fo":
      let hex = passHash.map { String(format: "%02x", $0) }.joined()
      passInput = Data(hex.utf8)
    default:
      throw ICloudSrpError.unsupportedProtocol(srpProtocol)
    }
    return try pbkdf2HMACSHA256(
      password: passInput, salt: salt, iterations: iterations, keyLength: 32)
  }

  /// Computes `x = int_be(H(salt || H(":" || derivedKey)))` (Apple `NoUserNameInX`).
  public static func calculateX(salt: Data, derivedKey: Data) -> SRPBigUInt {
    var inner = SHA256()
    inner.update(data: Data([0x3A]))  // ":"
    inner.update(data: derivedKey)
    let innerDigest = Data(inner.finalize())

    var outer = SHA256()
    outer.update(data: salt)
    outer.update(data: innerDigest)
    return SRPBigUInt(bigEndianData: Data(outer.finalize()))
  }

  /// Computes `u = int_be(H(pad(A) || pad(B)))`.
  public static func calculateU(A: SRPBigUInt, B: SRPBigUInt) -> SRPBigUInt {
    var hasher = SHA256()
    hasher.update(data: A.bigEndianData(paddedTo: nLenBytes))
    hasher.update(data: B.bigEndianData(paddedTo: nLenBytes))
    return SRPBigUInt(bigEndianData: Data(hasher.finalize()))
  }

  /// Processes the server challenge `(salt, serverB)` for a normalized Apple ID and pre-derived
  /// key.
  public func processChallenge(
    username: String, derivedKey: Data, salt: Data, serverB: Data
  ) throws -> ICloudSrpProof {
    let normalized = username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return try processChallenge(
      usernameBytes: Data(normalized.utf8), derivedKey: derivedKey, salt: salt, serverB: serverB)
  }

  public func processChallenge(
    usernameBytes: Data, derivedKey: Data, salt: Data, serverB: Data
  ) throws -> ICloudSrpProof {
    let B = SRPBigUInt(bigEndianData: serverB)
    guard !B.isZero && B < Self.N else {
      throw ICloudSrpError.invalidServerB
    }

    let x = Self.calculateX(salt: salt, derivedKey: derivedKey)
    let u = Self.calculateU(A: A, B: B)
    guard !u.isZero else {
      throw ICloudSrpError.zeroScramblingParameter
    }

    let gx = Self.montgomery.modPow(Self.g, x)
    let kgx = Self.montgomery.mulMod(Self.k, gx)

    // Normalize (B - kgx) mod N into [0, N - 1], safely handling the B < kgx underflow branch.
    let base: SRPBigUInt
    if B >= kgx {
      base = B - kgx
    } else {
      base = Self.N - (kgx - B)
    }

    let exp = a + (u * x)
    let S = Self.montgomery.modPow(base, exp).bigEndianData(paddedTo: Self.nLenBytes)
    let K = Data(SHA256.hash(data: S))

    let aBytes = A.bigEndianData(paddedTo: Self.nLenBytes)
    let bBytes = B.bigEndianData(paddedTo: Self.nLenBytes)
    let hi = Data(SHA256.hash(data: usernameBytes))

    var m1Hasher = SHA256()
    m1Hasher.update(data: Self.hxor)
    m1Hasher.update(data: hi)
    m1Hasher.update(data: salt)
    m1Hasher.update(data: aBytes)
    m1Hasher.update(data: bBytes)
    m1Hasher.update(data: K)
    let M1 = Data(m1Hasher.finalize())

    var m2Hasher = SHA256()
    m2Hasher.update(data: aBytes)
    m2Hasher.update(data: M1)
    m2Hasher.update(data: K)
    let M2 = Data(m2Hasher.finalize())

    return ICloudSrpProof(K: K, M1: M1, M2: M2)
  }
}
