import CryptoKit
import Foundation

/// Persisted Google Drive account configuration (one per mounted Drive).
public struct DriveAccountConfig: Codable, Identifiable, Hashable, Sendable {
  public enum AuthMode: String, Codable, Sendable {
    /// Browser OAuth 2.0 PKCE (`ASWebAuthenticationSession`) with a user-supplied iOS client id.
    case oauthPKCE
    /// Pasted access token / rclone JSON / `minifile gdrive-auth` output.
    case pastedToken
  }

  public var id: String
  public var name: String
  public var authMode: AuthMode
  public var clientId: String
  public var clientSecret: String
  public var accessToken: String
  public var refreshToken: String
  public var expiry: Date?
  public var email: String?

  public init(
    id: String = UUID().uuidString, name: String = "Google Drive", authMode: AuthMode,
    clientId: String = "", clientSecret: String = "", accessToken: String = "",
    refreshToken: String = "", expiry: Date? = nil, email: String? = nil
  ) {
    self.id = id
    self.name = name
    self.authMode = authMode
    self.clientId = clientId
    self.clientSecret = clientSecret
    self.accessToken = accessToken
    self.refreshToken = refreshToken
    self.expiry = expiry
    self.email = email
  }

  public var canRefresh: Bool { !refreshToken.isEmpty && !clientId.isEmpty }
}

/// Credentials extracted from pasted text.
public struct PastedCredentials: Equatable, Sendable {
  public var accessToken: String
  public var refreshToken: String
  public var clientId: String
  public var clientSecret: String
  public var expiry: Date?
}

/// Parses the three accepted paste formats:
/// 1. JSON (`{"access_token":…,"refresh_token":…,"expiry":"RFC3339"|"expires_in":3599,…}`,
///    as printed by `rclone authorize drive` or `minifile gdrive-auth`),
/// 2. an `rclone.conf` section fragment (`token = {...}`, `client_id = …`, `client_secret = …`),
/// 3. a bare access token (`ya29.…`).
public enum DriveTokenParser {
  public static func parse(_ text: String, now: Date = Date()) -> PastedCredentials? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return nil }
    if trimmed.hasPrefix("{"), let creds = parseJSON(trimmed, now: now) { return creds }
    if trimmed.contains("token") && trimmed.contains("="), let c = parseRclone(trimmed, now: now) {
      return c
    }
    if let start = trimmed.firstIndex(of: "{"), let end = trimmed.lastIndex(of: "}"), start < end,
      let creds = parseJSON(String(trimmed[start...end]), now: now)
    {
      return creds
    }
    let bare = trimmed.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
    if bare.count >= 20, !bare.contains("{"), !bare.contains("=") || bare.hasPrefix("ya29.") {
      return PastedCredentials(
        accessToken: bare, refreshToken: "", clientId: "", clientSecret: "", expiry: nil)
    }
    return nil
  }

  static func parseJSON(_ text: String, now: Date) -> PastedCredentials? {
    guard let data = text.data(using: .utf8),
      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    // Some tools nest the token: {"token": {...}, "client_id": ...}
    var tokenObj = obj
    if let nested = obj["token"] as? [String: Any] {
      tokenObj = nested
    } else if let nestedStr = obj["token"] as? String,
      let nd = nestedStr.data(using: .utf8),
      let nested = try? JSONSerialization.jsonObject(with: nd) as? [String: Any]
    {
      tokenObj = nested
    }
    guard
      let access = (tokenObj["access_token"] as? String)?.trimmingCharacters(in: .whitespaces),
      !access.isEmpty
    else { return nil }
    let refresh = (tokenObj["refresh_token"] as? String ?? "").trimmingCharacters(in: .whitespaces)
    let clientId = (obj["client_id"] as? String ?? tokenObj["client_id"] as? String ?? "")
    let secret = (obj["client_secret"] as? String ?? tokenObj["client_secret"] as? String ?? "")
    var expiry: Date?
    if let e = tokenObj["expiry"] as? String { expiry = DriveFile.parseDate(e) }
    if expiry == nil, let secs = (tokenObj["expires_in"] as? NSNumber)?.doubleValue {
      expiry = now.addingTimeInterval(secs)
    }
    if expiry == nil, let ms = (tokenObj["expiry_ms"] as? NSNumber)?.doubleValue {
      expiry = Date(timeIntervalSince1970: ms / 1000)
    }
    return PastedCredentials(
      accessToken: access, refreshToken: refresh, clientId: clientId, clientSecret: secret,
      expiry: expiry)
  }

  static func parseRclone(_ text: String, now: Date) -> PastedCredentials? {
    var token: String?
    var clientId = ""
    var secret = ""
    for rawLine in text.split(whereSeparator: \.isNewline) {
      let line = rawLine.trimmingCharacters(in: .whitespaces)
      guard let eq = line.firstIndex(of: "=") else { continue }
      let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
      let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
      switch key {
      case "token": token = value
      case "client_id": clientId = value
      case "client_secret": secret = value
      default: break
      }
    }
    guard let t = token, var creds = parseJSON(t, now: now) else { return nil }
    if creds.clientId.isEmpty { creds.clientId = clientId }
    if creds.clientSecret.isEmpty { creds.clientSecret = secret }
    return creds
  }
}

/// OAuth 2.0 Authorization Code + PKCE helpers (RFC 7636) for installed iOS clients.
public struct OAuthPKCE: Sendable {
  /// Built-in default iOS OAuth client ID for Files (`com.minifile.explorer`).
  public static let defaultClientId =
    "304560912778-tdl79jutoa4r5i31dnbp813fssq9vm1k.apps.googleusercontent.com"

  /// Resolves the effective OAuth client ID, falling back to `defaultClientId` when blank.
  public static func effectiveClientId(_ custom: String) -> String {
    let trimmed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? defaultClientId : trimmed
  }

  public let verifier: String
  public let challenge: String
  public let state: String

  public init(verifier: String? = nil, state: String? = nil) {
    let v = verifier ?? OAuthPKCE.randomURLSafe(bytes: 48)
    self.verifier = v
    self.challenge = OAuthPKCE.s256(v)
    self.state = state ?? OAuthPKCE.randomURLSafe(bytes: 16)
  }

  public static func randomURLSafe(bytes: Int) -> String {
    var rng = SystemRandomNumberGenerator()
    let data = Data((0..<bytes).map { _ in UInt8.random(in: 0...255, using: &rng) })
    return base64URL(data)
  }

  public static func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  }

  public static func s256(_ verifier: String) -> String {
    base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
  }

  /// Reverse-DNS redirect for an iOS OAuth client id (`com.googleusercontent.apps.X:/oauth2redirect`).
  public static func redirectURI(clientId: String) -> String {
    let suffix = ".apps.googleusercontent.com"
    let prefix = clientId.hasSuffix(suffix) ? String(clientId.dropLast(suffix.count)) : clientId
    return "com.googleusercontent.apps.\(prefix):/oauth2redirect"
  }

  public static func callbackScheme(clientId: String) -> String {
    String(redirectURI(clientId: clientId).split(separator: ":").first ?? "")
  }

  public func authorizationURL(clientId: String, redirectURI: String, loginHint: String? = nil)
    -> URL
  {
    var c = URLComponents(url: DriveAPI.authEndpoint, resolvingAgainstBaseURL: false)!
    var items = [
      URLQueryItem(name: "client_id", value: clientId),
      URLQueryItem(name: "redirect_uri", value: redirectURI),
      URLQueryItem(name: "response_type", value: "code"),
      URLQueryItem(name: "scope", value: DriveAPI.scope),
      URLQueryItem(name: "code_challenge", value: challenge),
      URLQueryItem(name: "code_challenge_method", value: "S256"),
      URLQueryItem(name: "state", value: state),
      URLQueryItem(name: "access_type", value: "offline"),
      URLQueryItem(name: "prompt", value: "consent"),
    ]
    if let hint = loginHint { items.append(URLQueryItem(name: "login_hint", value: hint)) }
    c.queryItems = items
    return c.url!
  }

  /// Extracts `code` from the redirect URL after validating `state`.
  public func code(fromRedirect url: URL) throws -> String {
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    if let err = items.first(where: { $0.name == "error" })?.value {
      throw DriveError.http(status: 400, reason: err, message: "Authorization failed: \(err)")
    }
    guard items.first(where: { $0.name == "state" })?.value == state else {
      throw DriveError.badResponse("OAuth state mismatch")
    }
    guard let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
      throw DriveError.badResponse("missing authorization code")
    }
    return code
  }

  public static func formBody(_ fields: [(String, String)]) -> Data {
    Data(
      fields.map { "\(DriveAPI.encode($0.0))=\(DriveAPI.encode($0.1))" }.joined(separator: "&").utf8
    )
  }

  public func tokenExchangeRequest(
    code: String, clientId: String, clientSecret: String, redirectURI: String
  )
    -> URLRequest
  {
    var req = URLRequest(url: DriveAPI.tokenEndpoint)
    req.httpMethod = "POST"
    req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    var fields = [
      ("grant_type", "authorization_code"), ("code", code), ("client_id", clientId),
      ("redirect_uri", redirectURI), ("code_verifier", verifier),
    ]
    if !clientSecret.isEmpty { fields.append(("client_secret", clientSecret)) }
    req.httpBody = OAuthPKCE.formBody(fields)
    return req
  }

  public static func refreshRequest(refreshToken: String, clientId: String, clientSecret: String)
    -> URLRequest
  {
    var req = URLRequest(url: DriveAPI.tokenEndpoint)
    req.httpMethod = "POST"
    req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    var fields = [
      ("grant_type", "refresh_token"), ("refresh_token", refreshToken), ("client_id", clientId),
    ]
    if !clientSecret.isEmpty { fields.append(("client_secret", clientSecret)) }
    req.httpBody = formBody(fields)
    return req
  }

  /// Parses a token endpoint response into (access, refresh?, expiry).
  public static func parseTokenResponse(_ data: Data, now: Date = Date()) throws -> (
    access: String, refresh: String?, expiry: Date?
  ) {
    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw DriveError.badResponse("token response is not JSON")
    }
    if let err = obj["error"] as? String {
      let desc = obj["error_description"] as? String ?? err
      throw DriveError.http(status: 400, reason: err, message: desc)
    }
    guard let access = obj["access_token"] as? String, !access.isEmpty else {
      throw DriveError.badResponse("missing access_token")
    }
    let expires = (obj["expires_in"] as? NSNumber)?.doubleValue
    return (access, obj["refresh_token"] as? String, expires.map { now.addingTimeInterval($0) })
  }
}

/// Abstract secret persistence store for Google Drive OAuth secrets
/// (`gdrive.<id>.{access,refresh,secret}`), backed by Keychain in production and an in-memory
/// double in hostless XCTests.
public protocol DriveSecretStore: AnyObject, Sendable {
  func value(forKey key: String) -> String?
  func set(_ value: String, forKey key: String)
  func removeSecrets(for accountId: String)
}

/// Thread-safe in-memory secret store used by unit tests and `AppModel(testingRootURL:)`.
public final class InMemoryDriveSecretStore: DriveSecretStore, @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [String: String] = [:]

  public init() {}

  public func value(forKey key: String) -> String? {
    lock.withLock { storage[key] }
  }

  public func set(_ value: String, forKey key: String) {
    lock.withLock {
      if value.isEmpty {
        storage.removeValue(forKey: key)
      } else {
        storage[key] = value
      }
    }
  }

  public func removeSecrets(for accountId: String) {
    lock.withLock {
      storage.removeValue(forKey: "gdrive.\(accountId).access")
      storage.removeValue(forKey: "gdrive.\(accountId).refresh")
      storage.removeValue(forKey: "gdrive.\(accountId).secret")
    }
  }
}

/// Supplies (and refreshes) bearer tokens for one Drive account.
public protocol DriveTokenProvider: AnyObject, Sendable {
  func accessToken(forceRefresh: Bool) async throws -> String
  func accessToken(forceRefresh: Bool, failedToken: String?) async throws -> String
  func invalidate()
}

extension DriveTokenProvider {
  public func accessToken(forceRefresh: Bool, failedToken: String?) async throws -> String {
    try await accessToken(forceRefresh: forceRefresh)
  }

  public func invalidate() {}
}

/// Token provider backed by a `DriveAccountConfig`; refreshes with the refresh token when expired
/// (or on a 401) and reports updated credentials for persistence.
///
/// Concurrent callers hitting an expired or rejected token coalesce onto a single in-flight OAuth
/// `POST /token` request. Individual caller cancellation aborts only that caller's wait without
/// disrupting sibling callers; `invalidate()` permanently cancels any in-flight refresh and
/// suppresses token storage and `onUpdate` callbacks.
public final class AccountTokenProvider: DriveTokenProvider, @unchecked Sendable {
  private enum TokenAction {
    case token(String)
    case join(Task<String, Error>)
    case fail(Error)
  }

  private final class SharedRefreshWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String, Error>?
    private var pendingResult: Result<String, Error>?
    private var resumed = false

    func install(_ continuation: CheckedContinuation<String, Error>) -> Bool {
      let early: Result<String, Error>? = lock.withLock {
        if let result = pendingResult {
          pendingResult = nil
          resumed = true
          return result
        }
        self.continuation = continuation
        return nil
      }
      if let early {
        continuation.resume(with: early)
        return false
      }
      return true
    }

    func finish(_ result: Result<String, Error>) {
      let cont: CheckedContinuation<String, Error>? = lock.withLock {
        guard !resumed else { return nil }
        if let continuation {
          self.continuation = nil
          resumed = true
          return continuation
        }
        if pendingResult == nil {
          pendingResult = result
        }
        return nil
      }
      cont?.resume(with: result)
    }
  }

  private let lock = NSLock()
  private var config: DriveAccountConfig
  private var invalidated = false
  private var refreshTask: Task<String, Error>?
  private var refreshGeneration: UInt64 = 0
  private let transport: DriveTransport
  private let onUpdate: (@Sendable (DriveAccountConfig) -> Void)?

  public init(
    config: DriveAccountConfig, transport: DriveTransport = URLSessionDriveTransport(),
    onUpdate: (@Sendable (DriveAccountConfig) -> Void)? = nil
  ) {
    self.config = config
    self.transport = transport
    self.onUpdate = onUpdate
  }

  public var current: DriveAccountConfig {
    lock.withLock { config }
  }

  public var isInvalidated: Bool {
    lock.withLock { invalidated }
  }

  /// Permanently invalidates this provider when the account is removed or replaced so late
  /// in-flight refreshes never persist credentials or invoke `onUpdate`.
  public func invalidate() {
    let pending: Task<String, Error>? = lock.withLock {
      invalidated = true
      refreshGeneration &+= 1
      let task = refreshTask
      refreshTask = nil
      return task
    }
    pending?.cancel()
  }

  public func accessToken(forceRefresh: Bool) async throws -> String {
    try await accessToken(forceRefresh: forceRefresh, failedToken: nil)
  }

  public func accessToken(forceRefresh: Bool, failedToken: String?) async throws -> String {
    try Task.checkCancellation()

    let action: TokenAction = lock.withLock {
      if invalidated {
        return .fail(CancellationError())
      }
      if let existing = refreshTask {
        return .join(existing)
      }
      let expired = config.expiry.map { $0.timeIntervalSinceNow < 60 } ?? false
      let hasFreshToken = !config.accessToken.isEmpty && !expired
      if hasFreshToken {
        if !forceRefresh {
          return .token(config.accessToken)
        }
        if let failed = failedToken, config.accessToken != failed {
          return .token(config.accessToken)
        }
      }
      guard config.canRefresh else {
        if config.accessToken.isEmpty { return .fail(DriveError.notSignedIn) }
        if forceRefresh || expired { return .fail(DriveError.unauthorized) }
        return .token(config.accessToken)
      }

      refreshGeneration &+= 1
      let gen = refreshGeneration
      let snapshot = config
      let task = Task<String, Error> {
        try await self.performRefresh(snapshot: snapshot, generation: gen)
      }
      refreshTask = task
      return .join(task)
    }

    switch action {
    case .token(let token):
      return token
    case .fail(let error):
      throw error
    case .join(let task):
      return try await awaitSharedRefresh(task)
    }
  }

  private func performRefresh(snapshot: DriveAccountConfig, generation: UInt64) async throws
    -> String
  {
    defer {
      lock.withLock {
        if refreshGeneration == generation {
          refreshTask = nil
        }
      }
    }

    if lock.withLock({ invalidated }) {
      throw CancellationError()
    }

    let req = OAuthPKCE.refreshRequest(
      refreshToken: snapshot.refreshToken, clientId: snapshot.clientId,
      clientSecret: snapshot.clientSecret)
    let (data, resp) = try await transport.send(req)

    if lock.withLock({ invalidated }) {
      throw CancellationError()
    }

    guard (200..<300).contains(resp.statusCode) else {
      if resp.statusCode == 400 || resp.statusCode == 401 { throw DriveError.unauthorized }
      throw DriveError.from(status: resp.statusCode, body: data)
    }
    let tok = try OAuthPKCE.parseTokenResponse(data)

    let commit:
      (updated: DriveAccountConfig, callback: (@Sendable (DriveAccountConfig) -> Void)?)? =
        lock.withLock {
          if refreshGeneration == generation {
            refreshTask = nil
          }
          guard !invalidated else { return nil }
          var updated = config
          updated.accessToken = tok.access
          if let r = tok.refresh, !r.isEmpty { updated.refreshToken = r }
          updated.expiry = tok.expiry
          config = updated
          return (updated, onUpdate)
        }

    guard let commit else {
      throw CancellationError()
    }
    commit.callback?(commit.updated)
    return tok.access
  }

  private func awaitSharedRefresh(_ task: Task<String, Error>) async throws -> String {
    try Task.checkCancellation()
    let waiter = SharedRefreshWaiter()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        if waiter.install(continuation) {
          Task {
            do {
              waiter.finish(.success(try await task.value))
            } catch {
              waiter.finish(.failure(error))
            }
          }
        }
      }
    } onCancel: {
      waiter.finish(.failure(CancellationError()))
    }
  }
}

/// HTTP abstraction so the Drive client is unit-testable without the network.
public protocol DriveTransport: Sendable {
  func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
  /// Streams a response body to a temporary file.
  func download(_ request: URLRequest) async throws -> (URL, HTTPURLResponse)
  func upload(_ request: URLRequest, fromFile: URL) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionDriveTransport: DriveTransport {
  let session: URLSession

  public init(session: URLSession = .shared) { self.session = session }

  public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    let (data, resp) = try await session.data(for: request)
    guard let http = resp as? HTTPURLResponse else { throw DriveError.badResponse("not HTTP") }
    return (data, http)
  }

  public func download(_ request: URLRequest) async throws -> (URL, HTTPURLResponse) {
    let (url, resp) = try await session.download(for: request)
    guard let http = resp as? HTTPURLResponse else { throw DriveError.badResponse("not HTTP") }
    let dest = FileManager.default.temporaryDirectory.appendingPathComponent(
      "gdrive-\(UUID().uuidString)")
    try FileManager.default.moveItem(at: url, to: dest)
    return (dest, http)
  }

  public func upload(_ request: URLRequest, fromFile: URL) async throws -> (Data, HTTPURLResponse) {
    let (data, resp) = try await session.upload(for: request, fromFile: fromFile)
    guard let http = resp as? HTTPURLResponse else { throw DriveError.badResponse("not HTTP") }
    return (data, http)
  }
}
