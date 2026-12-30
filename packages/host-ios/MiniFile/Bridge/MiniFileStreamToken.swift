import CryptoKit
import Foundation

/// Route kind authenticated as AAD on AES-256-GCM sealed stream tokens (R2-3).
public enum StreamTokenKind: String, Codable, CaseIterable, Sendable {
  case thumb
  case image
  case media
  case text
}

/// Encrypted payload sealed inside every `/_minifile_stream_/<kind>/<token>` URL.
public struct StreamTokenPayload: Codable, Equatable, Sendable {
  public let k: String
  public let p: String
  public let m: Int64

  public init(kind: StreamTokenKind, path: String, mtimeMs: Int64 = 0) {
    self.k = kind.rawValue
    self.p = path
    self.m = mtimeMs
  }
}

/// Per-launch 256-bit AES-256-GCM sealed opaque stream token minter/verifier (CRITIQUE_R2 R2-3).
///
/// Wire format: `base64url_nopad(nonce[12] || ciphertext || gcmTag[16])` with AAD = UTF-8 bytes of
/// the route kind `k`. Zero plaintext paths appear in URLs, and cross-route token replay fails
/// GCM authentication.
public final class MiniFileStreamToken: @unchecked Sendable {
  public static let minEncodedLength = 38
  private let key: SymmetricKey

  public init(key: SymmetricKey = SymmetricKey(size: .bits256)) {
    self.key = key
  }

  public func seal(kind: StreamTokenKind, path: String, mtimeMs: Int64 = 0) -> String? {
    let payload = StreamTokenPayload(kind: kind, path: path, mtimeMs: mtimeMs)
    guard let plaintext = try? JSONEncoder().encode(payload) else { return nil }
    let nonce = AES.GCM.Nonce()
    let aad = Data(kind.rawValue.utf8)
    guard
      let sealed = try? AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad),
      let combined = sealed.combined
    else { return nil }
    return Self.base64URLEncode(combined)
  }

  public func unseal(_ token: String, expectedKind: StreamTokenKind) -> StreamTokenPayload? {
    guard Self.isValidWireFormat(token),
      let raw = Self.base64URLDecode(token),
      raw.count >= 12 + 16
    else { return nil }
    guard let box = try? AES.GCM.SealedBox(combined: raw) else { return nil }
    let aad = Data(expectedKind.rawValue.utf8)
    guard let plaintext = try? AES.GCM.open(box, using: key, authenticating: aad),
      let payload = try? JSONDecoder().decode(StreamTokenPayload.self, from: plaintext),
      payload.k == expectedKind.rawValue,
      !payload.p.isEmpty
    else { return nil }
    return payload
  }

  public static func isValidWireFormat(_ token: String) -> Bool {
    guard token.count >= minEncodedLength else { return false }
    for b in token.utf8 {
      let ok =
        (b >= 0x41 && b <= 0x5A)
        || (b >= 0x61 && b <= 0x7A)
        || (b >= 0x30 && b <= 0x39)
        || b == 0x2D || b == 0x5F
      if !ok { return false }
    }
    return true
  }

  public static func base64URLEncode(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  public static func base64URLDecode(_ s: String) -> Data? {
    var b64 = s
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    let rem = b64.count % 4
    if rem == 1 { return nil }
    if rem > 0 { b64.append(String(repeating: "=", count: 4 - rem)) }
    return Data(base64Encoded: b64)
  }
}
