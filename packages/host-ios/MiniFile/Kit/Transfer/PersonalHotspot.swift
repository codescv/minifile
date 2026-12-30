import Foundation
import Security

// MARK: - Secret storage (Keychain in the app, in-memory in hostless XCTests)

/// Minimal string secret store. The Personal Hotspot password lives ONLY here (never in
/// `UserDefaults`, settings JSON, logs, or error strings).
public protocol SecretStore: AnyObject, Sendable {
  func secret(for key: String) -> String?
  /// Stores `value`; `nil` or empty deletes the item.
  func setSecret(_ value: String?, for key: String)
}

/// Thread-safe in-memory `SecretStore` for unit tests (hostless XCTests cannot use the Keychain:
/// `errSecMissingEntitlement` / `-34018`).
public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
  private let lock = NSLock()
  private var values: [String: String]

  public init(_ initial: [String: String] = [:]) { values = initial }

  public func secret(for key: String) -> String? { lock.withLock { values[key] } }

  public func setSecret(_ value: String?, for key: String) {
    lock.withLock {
      if let v = value, !v.isEmpty {
        values[key] = v
      } else {
        values.removeValue(forKey: key)
      }
    }
  }
}

/// Generic-password Keychain store (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, never
/// synced to iCloud) sharing the app's existing Keychain service.
public final class KeychainSecretStore: SecretStore, @unchecked Sendable {
  public static let shared = KeychainSecretStore()
  private let service: String

  public init(service: String = Bundle.main.bundleIdentifier ?? "com.minifile.explorer") {
    self.service = service
  }

  private func baseQuery(_ key: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: key,
    ]
  }

  public func secret(for key: String) -> String? {
    var query = baseQuery(key)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var out: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
      let data = out as? Data, !data.isEmpty
    else { return nil }
    return String(decoding: data, as: UTF8.self)
  }

  public func setSecret(_ value: String?, for key: String) {
    let base = baseQuery(key)
    SecItemDelete(base as CFDictionary)
    guard let v = value, !v.isEmpty else { return }
    var add = base
    add[kSecValueData as String] = Data(v.utf8)
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    SecItemAdd(add as CFDictionary, nil)
  }
}

// MARK: - Personal Hotspot camera Wi-Fi QR

/// Pure helpers for the iPhone Personal Hotspot `WIFI:T:WPA;S:<ssid>;P:<pass>;;` camera QR.
///
/// iOS never exposes the Personal Hotspot password to apps, but unlike Android's per-session
/// LocalOnlyHotspot it is fixed (Settings ▸ Personal Hotspot ▸ Wi-Fi Password) and the SSID is
/// the device name (Settings ▸ General ▸ About ▸ Name), so the user saves it once.
public enum PersonalHotspotQr {
  /// Keychain account holding the Personal Hotspot password.
  public static let passwordKey = "hotspot.personal.password"
  /// `UserDefaults` key holding the optional (non-sensitive) SSID override.
  public static let ssidDefaultsKey = "hotspot.personal.ssid"
  public static let minPassphraseLength = 8
  public static let maxPassphraseLength = 63

  public enum PassphraseIssue: Equatable, Sendable {
    case empty
    case tooShort
    case tooLong
    case invalidCharacters

    public var message: String {
      switch self {
      case .empty: return L10n.tr(.hotspotPassEmpty)
      case .tooShort: return L10n.tr(.hotspotPassTooShort)
      case .tooLong: return L10n.tr(.hotspotPassTooLong)
      case .invalidCharacters: return L10n.tr(.hotspotPassInvalidChars)
      }
    }
  }

  /// WPA2-Personal passphrase rule: 8...63 printable ASCII characters (0x20...0x7E).
  public static func validatePassphrase(_ password: String) -> PassphraseIssue? {
    if password.isEmpty { return .empty }
    if !password.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E }) {
      return .invalidCharacters
    }
    let n = password.unicodeScalars.count
    if n < minPassphraseLength { return .tooShort }
    if n > maxPassphraseLength { return .tooLong }
    return nil
  }

  /// Trimmed custom SSID when set, else the trimmed device name (`"iPhone"` if both blank).
  public static func effectiveSsid(custom: String?, deviceName: String) -> String {
    let c = (custom ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if !c.isEmpty { return c }
    let d = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
    return d.isEmpty ? "iPhone" : d
  }

  /// Camera-scannable `WIFI:T:WPA;S:...;P:...;;` (ZXing escaping of `\ ; , : "`), or nil when the
  /// SSID is blank or the passphrase is not a valid WPA2 passphrase (never emit an unjoinable QR).
  public static func payload(ssid: String, password: String) -> String? {
    let s = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !s.isEmpty, validatePassphrase(password) == nil else { return nil }
    return QrPayloads.buildCameraWifi(ssid: s, password: password, sec: "wpa2")
  }
}

/// Persists the Personal Hotspot SSID override (`UserDefaults`) and password (`SecretStore`).
public final class PersonalHotspotCredentials: @unchecked Sendable {
  public static let shared = PersonalHotspotCredentials()

  private let secrets: SecretStore
  private let defaults: UserDefaults

  public init(secrets: SecretStore = KeychainSecretStore.shared, defaults: UserDefaults = .standard)
  {
    self.secrets = secrets
    self.defaults = defaults
  }

  /// Trimmed custom SSID (empty = use the device name).
  public var ssidOverride: String {
    (defaults.string(forKey: PersonalHotspotQr.ssidDefaultsKey) ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  public var password: String? {
    guard let p = secrets.secret(for: PersonalHotspotQr.passwordKey), !p.isEmpty else {
      return nil
    }
    return p
  }

  public var hasSavedPassword: Bool { password != nil }

  public func effectiveSsid(deviceName: String) -> String {
    PersonalHotspotQr.effectiveSsid(custom: ssidOverride, deviceName: deviceName)
  }

  /// Validates and saves. An SSID equal to the device name (or blank) clears the override so a
  /// later rename in Settings ▸ General ▸ About is picked up automatically.
  @discardableResult
  public func save(ssid: String, password: String, deviceName: String) -> PersonalHotspotQr
    .PassphraseIssue?
  {
    if let issue = PersonalHotspotQr.validatePassphrase(password) { return issue }
    let s = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
    let d = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.isEmpty || s == d {
      defaults.removeObject(forKey: PersonalHotspotQr.ssidDefaultsKey)
    } else {
      defaults.set(s, forKey: PersonalHotspotQr.ssidDefaultsKey)
    }
    secrets.setSecret(password, for: PersonalHotspotQr.passwordKey)
    return nil
  }

  /// Wipes the saved password from the Keychain (the SSID override is non-sensitive and kept).
  public func clearPassword() {
    secrets.setSecret(nil, for: PersonalHotspotQr.passwordKey)
  }

  /// Camera Wi-Fi QR for the saved credentials, or nil when no valid password is saved.
  public func qrPayload(deviceName: String) -> String? {
    guard let p = password else { return nil }
    return PersonalHotspotQr.payload(ssid: effectiveSsid(deviceName: deviceName), password: p)
  }
}
