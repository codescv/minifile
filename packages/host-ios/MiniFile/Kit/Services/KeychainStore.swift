import Foundation
import Security

/// Minimal Keychain wrapper for FTP passwords and Google Drive tokens (kept out of the
/// JSON settings files).
enum KeychainStore {
  private static let service = Bundle.main.bundleIdentifier ?? "com.minifile.explorer"

  static func set(_ value: String, for key: String) {
    let base: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: key,
    ]
    SecItemDelete(base as CFDictionary)
    guard !value.isEmpty else { return }
    var add = base
    add[kSecValueData as String] = Data(value.utf8)
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    SecItemAdd(add as CFDictionary, nil)
  }

  static func get(_ key: String) -> String {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: key,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var out: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
      let data = out as? Data
    else { return "" }
    return String(decoding: data, as: UTF8.self)
  }

  static func remove(prefix key: String, suffixes: [String]) {
    for s in suffixes { set("", for: "\(key).\(s)") }
  }
}

/// Keychain-backed `DriveSecretStore` persisting OAuth tokens/secrets under
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`.
final class KeychainDriveSecretStore: DriveSecretStore, @unchecked Sendable {
  func value(forKey key: String) -> String? {
    let raw = KeychainStore.get(key)
    return raw.isEmpty ? nil : raw
  }

  func set(_ value: String, forKey key: String) {
    KeychainStore.set(value, for: key)
  }

  func removeSecrets(for accountId: String) {
    KeychainStore.remove(prefix: "gdrive.\(accountId)", suffixes: ["access", "refresh", "secret"])
  }
}

/// Keychain-backed `ICloudSecretStore` persisting session cookies, trust token, and webservices
/// metadata under `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (never stores passwords).
final class KeychainICloudSecretStore: ICloudSecretStore, @unchecked Sendable {
  private static func key(for accountId: String) -> String {
    "icloud.\(accountId).secrets"
  }

  func loadSecrets(for accountId: String) -> ICloudSessionSecrets? {
    let raw = KeychainStore.get(Self.key(for: accountId))
    guard !raw.isEmpty, let data = raw.data(using: .utf8) else { return nil }
    return try? JSONDecoder().decode(ICloudSessionSecrets.self, from: data)
  }

  func saveSecrets(_ secrets: ICloudSessionSecrets, for accountId: String) {
    guard let data = try? JSONEncoder().encode(secrets),
      let str = String(data: data, encoding: .utf8)
    else { return }
    KeychainStore.set(str, for: Self.key(for: accountId))
  }

  func deleteSecrets(for accountId: String) {
    KeychainStore.set("", for: Self.key(for: accountId))
  }
}
