import Foundation

// MARK: - Canonical Virtual Tree Paths

public enum ICloudVirtualPath {
  public static let driveName = "iCloud Drive"
  public static let photosName = "iCloud Photos"
  public static let personalLibraryName = "Personal Library"
  public static let sharedLibraryName = "Shared Library"
  public static let sharedAlbumsName = "Shared Albums"

  public static let driveRoot = "/\(driveName)"
  public static let photosRoot = "/\(photosName)"
  public static let personalLibraryRoot = "\(photosRoot)/\(personalLibraryName)"
  public static let sharedLibraryRoot = "\(photosRoot)/\(sharedLibraryName)"
  public static let sharedAlbumsRoot = "\(photosRoot)/\(sharedAlbumsName)"
}

// MARK: - Region & Endpoints

public enum ICloudRegion: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
  case auto
  case global
  case china

  public var id: String { rawValue }
}

public struct ICloudEndpoints: Equatable, Sendable {
  public static let clientWidgetKey =
    "d39ba9916b7251055b22c7f910e2ea796ee65e98b2ddecea8f5dde8d9d1a815d"
  public static let userAgent =
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3.1 Safari/605.1.15"

  public let base: String
  public let setup: String
  public let auth: String
  public let authOrigin: String
  public let isChinaMainland: Bool

  public static let global = ICloudEndpoints(
    base: "https://www.icloud.com",
    setup: "https://setup.icloud.com/setup/ws/1",
    auth: "https://idmsa.apple.com/appleauth/auth",
    authOrigin: "https://idmsa.apple.com",
    isChinaMainland: false
  )

  public static let china = ICloudEndpoints(
    base: "https://www.icloud.com.cn",
    setup: "https://setup.icloud.com.cn/setup/ws/1",
    auth: "https://idmsa.apple.com.cn/appleauth/auth",
    authOrigin: "https://idmsa.apple.com.cn",
    isChinaMainland: true
  )

  public static func forDomain(_ domain: String?) -> ICloudEndpoints {
    if let d = domain, d.caseInsensitiveCompare("iCloud.com.cn") == .orderedSame {
      return .china
    }
    return .global
  }

  public static func forRegion(_ region: ICloudRegion, resolvedDomain: String? = nil)
    -> ICloudEndpoints
  {
    if let resolved = resolvedDomain, !resolved.isEmpty {
      return forDomain(resolved)
    }
    switch region {
    case .china: return .china
    case .auto, .global: return .global
    }
  }
}

// MARK: - Mandatory Host Allowlist & Cookie-Scoping Policy

public struct ICloudHostPolicy: Equatable, Sendable {
  public static let production = ICloudHostPolicy(allowInsecureLoopback: false)

  private static let cookieEligibleSuffixes = [
    "icloud.com",
    "icloud.com.cn",
    "apple.com",
    "apple.com.cn",
  ]

  private static let cdnOnlySuffixes = [
    "icloud-content.com",
    "icloud-content.com.cn",
  ]

  public let allowInsecureLoopback: Bool

  public init(allowInsecureLoopback: Bool = false) {
    self.allowInsecureLoopback = allowInsecureLoopback
  }

  private static func matchesSuffix(_ host: String, suffixes: [String]) -> Bool {
    let lower = host.lowercased()
    for s in suffixes {
      if lower == s || lower.hasSuffix("." + s) {
        return true
      }
    }
    return false
  }

  private static func isLoopback(_ host: String) -> Bool {
    let lower = host.lowercased()
    return lower == "127.0.0.1" || lower == "localhost" || lower == "::1"
  }

  /// Validates that `url` uses HTTPS (unless loopback test mode) and targets an allowlisted Apple
  /// host.
  public func validate(_ url: URL) throws {
    guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty
    else {
      throw ICloudError.untrustedHost(url.absoluteString)
    }
    let isLoop = Self.isLoopback(host)
    if scheme == "http" {
      guard allowInsecureLoopback && isLoop else {
        throw ICloudError.untrustedHost(host)
      }
      return
    }
    guard scheme == "https" else {
      throw ICloudError.untrustedHost(host)
    }
    if isLoop && allowInsecureLoopback { return }
    if Self.matchesSuffix(host, suffixes: Self.cookieEligibleSuffixes)
      || Self.matchesSuffix(host, suffixes: Self.cdnOnlySuffixes)
    {
      return
    }
    throw ICloudError.untrustedHost(host)
  }

  /// Percent-encodes unescaped RFC 3986 illegal characters (such as `{` and `}` in Apple CloudKit
  /// `${f}` CDN download templates) without double-encoding valid URL delimiters or `%`, parses the
  /// URL, and validates it against this host policy.
  public func parseTrustedURL(_ raw: String, relativeTo base: URL? = nil) throws -> URL {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw ICloudError.untrustedHost(raw)
    }
    let sanitized = Self.encodeIllegalURLCharacters(trimmed)
    guard let parsed = URL(string: sanitized, relativeTo: base)?.absoluteURL else {
      throw ICloudError.untrustedHost(raw)
    }
    try validate(parsed)
    return parsed
  }

  /// Encodes characters that `URL(string:)` rejects or mishandles (e.g. `{`, `}`, space, `|`, `^`,
  /// backtick, `<`, `>`, `"`, `\`) while preserving RFC 3986 delimiters and `%` escapes.
  public static func encodeIllegalURLCharacters(_ raw: String) -> String {
    var out = ""
    out.reserveCapacity(raw.utf8.count + 8)
    for byte in raw.utf8 {
      switch byte {
      case 0x20, 0x22, 0x3C, 0x3E, 0x5C, 0x5E, 0x60, 0x7B, 0x7C, 0x7D, 0x00...0x1F, 0x7F...0xFF:
        out.append(String(format: "%%%02X", byte))
      default:
        out.append(Character(UnicodeScalar(byte)))
      }
    }
    return out
  }

  /// Returns `true` ONLY for Apple API hosts permitted to receive iCloud session cookies. Always
  /// returns `false` for `*.icloud-content.com(.cn)` signed CDN hosts.
  public func isCookieEligible(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty
    else {
      return false
    }
    if Self.matchesSuffix(host, suffixes: Self.cdnOnlySuffixes) {
      return false
    }
    if scheme == "http" {
      return allowInsecureLoopback && Self.isLoopback(host)
    }
    guard scheme == "https" else { return false }
    if Self.isLoopback(host) && allowInsecureLoopback { return true }
    return Self.matchesSuffix(host, suffixes: Self.cookieEligibleSuffixes)
  }

  /// Validates a bare host (e.g. `X-Apple-MMe-Host` from HTTP 330) as a cookie-eligible Apple host.
  public func validateCookieEligibleHost(_ rawHost: String) throws -> String {
    let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
      !trimmed.contains("/"),
      !trimmed.contains("@"),
      !trimmed.contains("?"),
      !trimmed.contains("#"),
      !trimmed.contains("\\")
    else {
      throw ICloudError.untrustedHost(rawHost)
    }
    let probeScheme =
      allowInsecureLoopback
        && Self.isLoopback(trimmed.split(separator: ":").first.map(String.init) ?? trimmed)
      ? "http" : "https"
    guard let probeURL = URL(string: "\(probeScheme)://\(trimmed)/"),
      isCookieEligible(probeURL)
    else {
      throw ICloudError.untrustedHost(rawHost)
    }
    try validate(probeURL)
    return trimmed
  }
}

// MARK: - Normative Path-Segment Sanitization (§3.1.1)

public enum ICloudNameSanitizer {
  /// U+2215 DIVISION SLASH replaces `/` and `\` in server-supplied display segments.
  public static let divisionSlash: Character = "\u{2215}"

  /// Applies normative sanitization to every server-supplied name: NFC -> strip NUL & control chars
  /// -> `/` & `\` to U+2215 -> placeholder if empty/`.`/`..`.
  public static func displaySegment(_ raw: String, fallbackId: String) -> String {
    let nfc = raw.precomposedStringWithCanonicalMapping
    var cleaned = ""
    cleaned.reserveCapacity(nfc.count)
    for scalar in nfc.unicodeScalars {
      if scalar.value < 0x20 || scalar.value == 0x7F {
        continue
      }
      if scalar == "/" || scalar == "\\" {
        cleaned.append(divisionSlash)
      } else {
        cleaned.unicodeScalars.append(scalar)
      }
    }
    let trimmed = cleaned.trimmingCharacters(in: .whitespaces)
    if trimmed.isEmpty || trimmed == "." || trimmed == ".." {
      let alnum = String(
        fallbackId.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
      let shortId = alnum.isEmpty ? "item" : String(alnum.prefix(8))
      return "(unnamed \(shortId))"
    }
    return cleaned
  }

  /// Write-side validation for iCloud Drive creates/renames/uploads: rejects invalid VFS names as
  /// well as `\` and U+2215 (`∕`) to prevent ambiguous round-trips.
  public static func isValidWriteName(_ name: String) -> Bool {
    guard VfsPath.isValidName(name) else { return false }
    if name.contains(divisionSlash) || name.contains("\\") { return false }
    return true
  }

  /// Disambiguates colliding filenames inside a loaded Photos album/bucket using `_<id8>`
  /// (extending to full `recordName` if an 8-char prefix collides).
  public static func deduplicatePhotoNames<T>(
    _ items: [T],
    name: (T) -> String,
    recordName: (T) -> String
  ) -> [String] {
    var counts: [String: Int] = [:]
    for item in items {
      let key = name(item).precomposedStringWithCanonicalMapping.lowercased()
      counts[key, default: 0] += 1
    }

    var preliminary: [String] = []
    preliminary.reserveCapacity(items.count)
    var prelimCounts: [String: Int] = [:]
    for item in items {
      let rawName = name(item)
      let key = rawName.precomposedStringWithCanonicalMapping.lowercased()
      if (counts[key] ?? 0) <= 1 {
        preliminary.append(rawName)
        prelimCounts[key, default: 0] += 1
      } else {
        let (base, ext) = VfsPath.splitExtension(rawName)
        let shortId = String(recordName(item).prefix(8))
        let candidate = "\(base)_\(shortId)\(ext)"
        preliminary.append(candidate)
        prelimCounts[candidate.precomposedStringWithCanonicalMapping.lowercased(), default: 0] += 1
      }
    }

    var finalNames: [String] = []
    finalNames.reserveCapacity(items.count)
    for (idx, item) in items.enumerated() {
      let cand = preliminary[idx]
      let key = cand.precomposedStringWithCanonicalMapping.lowercased()
      if (prelimCounts[key] ?? 0) <= 1 {
        finalNames.append(cand)
      } else {
        let rawName = name(item)
        let (base, ext) = VfsPath.splitExtension(rawName)
        let fullId = displaySegment(recordName(item), fallbackId: "id\(idx)")
        finalNames.append("\(base)_\(fullId)\(ext)")
      }
    }
    return finalNames
  }
}

// MARK: - Account Bookmark & Secret Storage Models

/// Non-secret persisted iCloud account bookmark (`icloud-accounts.json`). NEVER contains passwords,
/// trust tokens, or cookies.
public struct ICloudAccountConfig: Codable, Identifiable, Hashable, Sendable {
  public var id: String
  public var name: String
  public var appleId: String
  public var region: ICloudRegion
  public var resolvedDomain: String?
  public var dsid: String?
  public var createdAt: Date

  public init(
    id: String = UUID().uuidString.lowercased(),
    name: String = "iCloud",
    appleId: String,
    region: ICloudRegion = .auto,
    resolvedDomain: String? = nil,
    dsid: String? = nil,
    createdAt: Date = Date()
  ) {
    self.id = id
    self.name = name
    self.appleId = appleId.trimmingCharacters(in: .whitespacesAndNewlines)
    self.region = region
    self.resolvedDomain = resolvedDomain
    self.dsid = dsid
    self.createdAt = createdAt
  }

  public var displayTitle: String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? "iCloud" : trimmed
  }

  public var isChinaMainland: Bool {
    if let d = resolvedDomain {
      return d.caseInsensitiveCompare("iCloud.com.cn") == .orderedSame
    }
    return region == .china
  }
}

public struct ICloudWebserviceInfo: Codable, Equatable, Hashable, Sendable {
  public var url: String
  public var status: String
  public var pcsRequired: Bool

  public init(url: String, status: String = "active", pcsRequired: Bool = false) {
    self.url = url
    self.status = status
    self.pcsRequired = pcsRequired
  }
}

/// Encrypted session secrets stored strictly in Keychain (or `InMemoryICloudSecretStore` in tests).
/// NEVER stores the raw Apple ID password.
public struct ICloudSessionSecrets: Codable, Equatable, Sendable {
  public var trustToken: String
  public var cookies: [String: String]
  public var sessionToken: String
  public var scnt: String
  public var sessionId: String
  public var authAttributes: String
  public var accountCountry: String
  public var frameId: String
  public var domainToUse: String?
  public var webservices: [String: ICloudWebserviceInfo]
  public var dsid: String?
  public var primaryEmail: String?
  public var fullName: String?
  public var hsaVersion: Int
  public var hsaChallengeRequired: Bool
  public var hsaTrustedBrowser: Bool
  public var pcsEnabled: Bool

  public init(
    trustToken: String = "",
    cookies: [String: String] = [:],
    sessionToken: String = "",
    scnt: String = "",
    sessionId: String = "",
    authAttributes: String = "",
    accountCountry: String = "",
    frameId: String = UUID().uuidString.lowercased(),
    domainToUse: String? = nil,
    webservices: [String: ICloudWebserviceInfo] = [:],
    dsid: String? = nil,
    primaryEmail: String? = nil,
    fullName: String? = nil,
    hsaVersion: Int = 0,
    hsaChallengeRequired: Bool = false,
    hsaTrustedBrowser: Bool = false,
    pcsEnabled: Bool = false
  ) {
    self.trustToken = trustToken
    self.cookies = cookies
    self.sessionToken = sessionToken
    self.scnt = scnt
    self.sessionId = sessionId
    self.authAttributes = authAttributes
    self.accountCountry = accountCountry
    self.frameId = frameId.isEmpty ? UUID().uuidString.lowercased() : frameId
    self.domainToUse = domainToUse
    self.webservices = webservices
    self.dsid = dsid
    self.primaryEmail = primaryEmail
    self.fullName = fullName
    self.hsaVersion = hsaVersion
    self.hsaChallengeRequired = hsaChallengeRequired
    self.hsaTrustedBrowser = hsaTrustedBrowser
    self.pcsEnabled = pcsEnabled
  }

  /// Persistent `auth-{frameId}` identifier used as `clientId` in ADP query strings (R4).
  public var clientIdTag: String {
    frameId.hasPrefix("auth-") ? frameId : "auth-\(frameId)"
  }
}

/// Abstract secret persistence store (Keychain in production, in-memory double in hostless
/// XCTests).
public protocol ICloudSecretStore: AnyObject, Sendable {
  func loadSecrets(for accountId: String) -> ICloudSessionSecrets?
  func saveSecrets(_ secrets: ICloudSessionSecrets, for accountId: String)
  func deleteSecrets(for accountId: String)
}

/// Thread-safe in-memory secret store used by unit tests and `AppModel(testingRootURL:)`.
public final class InMemoryICloudSecretStore: ICloudSecretStore, @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [String: ICloudSessionSecrets] = [:]

  public init() {}

  public func loadSecrets(for accountId: String) -> ICloudSessionSecrets? {
    lock.withLock { storage[accountId] }
  }

  public func saveSecrets(_ secrets: ICloudSessionSecrets, for accountId: String) {
    lock.withLock { storage[accountId] = secrets }
  }

  public func deleteSecrets(for accountId: String) {
    _ = lock.withLock { storage.removeValue(forKey: accountId) }
  }
}

// MARK: - ADP PCS Services & 2FA Models

public enum ICloudPcsService: String, Codable, CaseIterable, Equatable, Sendable {
  case drive
  case photos

  public var wsKey: String {
    switch self {
    case .drive: return "drivews"
    case .photos: return "ckdatabasews"
    }
  }

  public var appName: String {
    switch self {
    case .drive: return "iclouddrive"
    case .photos: return "photos"
    }
  }

  public var requiredCookies: [String] {
    switch self {
    case .drive:
      return ["X-APPLE-WEBAUTH-PCS-Documents"]
    case .photos:
      return ["X-APPLE-WEBAUTH-PCS-Photos", "X-APPLE-WEBAUTH-PCS-Sharing"]
    }
  }
}

public struct ICloudTrustedPhoneNumber: Equatable, Hashable, Identifiable, Sendable {
  public let id: Int
  public let numberWithDialCode: String
  public let obfuscatedNumber: String
  public let pushMode: String

  public init(
    id: Int, numberWithDialCode: String, obfuscatedNumber: String = "", pushMode: String = "sms"
  ) {
    self.id = id
    self.numberWithDialCode = numberWithDialCode
    self.obfuscatedNumber = obfuscatedNumber
    self.pushMode = pushMode.isEmpty ? "sms" : pushMode
  }

  public var displayNumber: String {
    numberWithDialCode.isEmpty ? obfuscatedNumber : numberWithDialCode
  }
}

public enum ICloudTwoFactorMode: Equatable, Sendable {
  case push
  case smsPickPhone
  case smsCode(phone: ICloudTrustedPhoneNumber)
}

public struct ICloudTwoFactorChallenge: Equatable, Sendable {
  public let mode: ICloudTwoFactorMode
  public let phones: [ICloudTrustedPhoneNumber]
  public let regionSwitchedToChina: Bool

  public init(
    mode: ICloudTwoFactorMode,
    phones: [ICloudTrustedPhoneNumber] = [],
    regionSwitchedToChina: Bool = false
  ) {
    self.mode = mode
    self.phones = phones
    self.regionSwitchedToChina = regionSwitchedToChina
  }
}

public enum ICloudSignInStepResult: Equatable, Sendable {
  case signedIn(account: ICloudAccountConfig)
  case needs2FA(ICloudTwoFactorChallenge)
  case needsPcsApproval(account: ICloudAccountConfig, services: [ICloudPcsService])
}

// MARK: - Errors

public enum ICloudError: Error, LocalizedError, Equatable {
  case untrustedHost(String)
  case invalidCredentials
  case invalid2FACode
  case reauthRequired
  case pcsRequired(ICloudPcsService)
  case webAccessDisabled
  case fido2Unsupported
  case emptyFileUnsupported
  case serviceUnavailable(String)
  case http(status: Int, message: String)
  case badResponse(String)
  case cancelled

  public var errorDescription: String? {
    switch self {
    case .untrustedHost:
      return L10n.tr(.icloudUntrustedHost)
    case .invalidCredentials:
      return L10n.tr(.icloudInvalidCredentials)
    case .invalid2FACode:
      return L10n.tr(.icloudInvalid2faCode)
    case .reauthRequired:
      return L10n.tr(.icloudSessionExpired)
    case .pcsRequired:
      return L10n.tr(.icloudAdpDesc)
    case .webAccessDisabled:
      return L10n.tr(.icloudWebAccessDisabled)
    case .fido2Unsupported:
      return L10n.tr(.icloudFido2Unsupported)
    case .emptyFileUnsupported:
      return L10n.tr(.icloudEmptyFileUnsupported)
    case .serviceUnavailable:
      return L10n.tr(.icloudServiceUnavailable)
    case .http(let status, _):
      return L10n.fmt(.icloudRequestFailedFmt, status)
    case .badResponse:
      return L10n.tr(.icloudUnexpectedResponse)
    case .cancelled:
      return L10n.tr(.cancelled)
    }
  }
}

// MARK: - Thumbnail & Streaming Media Protocol

/// Implemented by `ICloudFileSystem` so `BrowserView` and `FileViewerScreen` can fetch remote
/// thumbnails (without session cookies), stream videos via `AVURLAsset` (without session cookies),
/// and inspect soft-failure hints for Shared Albums (R6).
public protocol ICloudThumbnailProviding: AnyObject, Sendable {
  func thumbnailData(for path: String, maxPixelSize: Int) async -> Data?
  func streamingMediaRequest(for path: String) async throws -> URLRequest?
  func sharedAlbumsSoftError() async -> String?
  func clearCaches() async
}
