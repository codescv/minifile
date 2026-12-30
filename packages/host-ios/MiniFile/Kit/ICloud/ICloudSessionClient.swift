import Foundation

/// Manages Apple SRP-6a authentication, 2FA (Push + SMS), `.cn` domain auto-switch, session
/// persistence, lazy `/validate` recovery, and ADP PCS consent/cookie acquisition.
///
/// Security contract: the raw Apple ID password is held ONLY in private ephemeral memory while a
/// sign-in flow is actively in progress and is wiped immediately upon `accountLogin` 200, cancel,
/// terminal error, or deinitialization. It is NEVER persisted or placed in UI state enums.
public final class ICloudSessionClient: @unchecked Sendable {
  public let accountId: String
  public let appleId: String
  public let transport: ICloudTransport
  public let hostPolicy: ICloudHostPolicy
  public let secretStore: ICloudSecretStore
  public let pcsPollIntervalNanoseconds: UInt64
  public let pcsMaxAttempts: Int

  private let lock = NSLock()
  private var accountConfig: ICloudAccountConfig
  private var secrets: ICloudSessionSecrets
  private var ephemeralPassword: String?
  private var didSwitchDomain = false
  private var pendingSignInRegion: ICloudRegion
  private var refreshTask: Task<Void, Error>?
  private var isInvalidated = false
  private let onAccountUpdated: (@Sendable (ICloudAccountConfig) -> Void)?

  public init(
    account: ICloudAccountConfig,
    secretStore: ICloudSecretStore,
    transport: ICloudTransport = URLSessionICloudTransport(),
    hostPolicy: ICloudHostPolicy = .production,
    pcsPollIntervalNanoseconds: UInt64 = 3_000_000_000,
    pcsMaxAttempts: Int = 60,
    onAccountUpdated: (@Sendable (ICloudAccountConfig) -> Void)? = nil
  ) {
    self.accountId = account.id
    self.appleId = account.appleId.trimmingCharacters(in: .whitespacesAndNewlines)
    self.accountConfig = account
    self.pendingSignInRegion = account.region
    self.secretStore = secretStore
    self.transport = transport
    self.hostPolicy = hostPolicy
    self.pcsPollIntervalNanoseconds = pcsPollIntervalNanoseconds
    self.pcsMaxAttempts = max(1, pcsMaxAttempts)
    self.onAccountUpdated = onAccountUpdated

    var loaded = secretStore.loadSecrets(for: account.id) ?? ICloudSessionSecrets()
    if loaded.domainToUse == nil, let resolved = account.resolvedDomain, !resolved.isEmpty {
      loaded.domainToUse = resolved
    } else if loaded.domainToUse == nil, account.region == .china {
      loaded.domainToUse = "iCloud.com.cn"
    }
    self.secrets = loaded
  }

  deinit {
    clearEphemeralPassword()
  }

  // MARK: - State Accessors

  public var currentAccount: ICloudAccountConfig {
    lock.withLock { accountConfig }
  }

  public var currentSecrets: ICloudSessionSecrets {
    lock.withLock { secrets }
  }

  public var endpoints: ICloudEndpoints {
    lock.withLock {
      ICloudEndpoints.forRegion(
        accountConfig.region, resolvedDomain: secrets.domainToUse ?? accountConfig.resolvedDomain)
    }
  }

  /// Test-only inspection helper verifying the ephemeral password is wiped immediately.
  public var hasEphemeralPasswordForTesting: Bool {
    lock.withLock { ephemeralPassword != nil }
  }

  public func clearEphemeralPassword() {
    lock.withLock { ephemeralPassword = nil }
  }

  public func cancelSignIn() {
    clearEphemeralPassword()
  }

  /// Permanently invalidates this session when the account is removed so late in-flight responses
  /// never re-save deleted secrets to Keychain or resurrect the removed account in `AppModel`.
  public func invalidate() {
    let pendingRefresh: Task<Void, Error>? = lock.withLock {
      isInvalidated = true
      ephemeralPassword = nil
      let t = refreshTask
      refreshTask = nil
      return t
    }
    pendingRefresh?.cancel()
  }

  private func persistSecretsIfActive(_ snapshot: ICloudSessionSecrets) {
    let active = lock.withLock { !isInvalidated }
    guard active else { return }
    secretStore.saveSecrets(snapshot, for: accountId)
  }

  private func notifyAccountUpdatedIfActive(_ updated: ICloudAccountConfig) {
    let active = lock.withLock { !isInvalidated }
    guard active else { return }
    onAccountUpdated?(updated)
  }

  public func updateAccountLabel(_ label: String) {
    let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
    let updated: ICloudAccountConfig = lock.withLock {
      accountConfig.name = trimmed.isEmpty ? "iCloud" : trimmed
      return accountConfig
    }
    notifyAccountUpdatedIfActive(updated)
  }

  public func webservice(for key: String) -> ICloudWebserviceInfo? {
    lock.withLock { secrets.webservices[key] }
  }

  public func hasPCSCookies(for service: ICloudPcsService) -> Bool {
    lock.withLock {
      for name in service.requiredCookies {
        guard let v = secrets.cookies[name], !v.isEmpty else { return false }
      }
      return true
    }
  }

  public func requiredMissingPcsServices() -> [ICloudPcsService] {
    ICloudPcsService.allCases.filter { svc in
      guard let ws = webservice(for: svc.wsKey), ws.pcsRequired else { return false }
      return !hasPCSCookies(for: svc)
    }
  }

  // MARK: - Header Builders

  public func srpAuthHeaders() -> [String: String] {
    let (ep, sec) = lock.withLock {
      (ICloudEndpoints.forRegion(pendingSignInRegion, resolvedDomain: secrets.domainToUse), secrets)
    }
    let frameTag = sec.clientIdTag
    var headers: [String: String] = [
      "Accept": "application/json",
      "Content-Type": "application/json",
      "User-Agent": ICloudEndpoints.userAgent,
      "Origin": ep.authOrigin,
      "Referer": ep.authOrigin + "/",
      "X-Apple-Widget-Key": ICloudEndpoints.clientWidgetKey,
      "X-Apple-OAuth-Client-Id": ICloudEndpoints.clientWidgetKey,
      "X-Apple-OAuth-Client-Type": "firstPartyAuth",
      "X-Apple-OAuth-Redirect-URI": ep.base,
      "X-Apple-OAuth-Require-Grant-Code": "true",
      "X-Apple-OAuth-Response-Mode": "web_message",
      "X-Apple-OAuth-Response-Type": "code",
      "X-Apple-OAuth-State": frameTag,
      "X-Apple-Frame-Id": frameTag,
      "X-Requested-With": "XMLHttpRequest",
      "X-Apple-Mandate-Security-Upgrade": "0",
      "X-Apple-I-Require-UE": "true",
      "X-Apple-I-FD-Client-Info":
        #"{"U":"\#(ICloudEndpoints.userAgent)","L":"en-US","Z":"GMT-05:00","V":"1.1","F":""}"#,
    ]
    if !sec.authAttributes.isEmpty { headers["X-Apple-Auth-Attributes"] = sec.authAttributes }
    if !sec.scnt.isEmpty { headers["scnt"] = sec.scnt }
    if !sec.sessionId.isEmpty { headers["X-Apple-ID-Session-Id"] = sec.sessionId }
    return headers
  }

  public func commonHeaders(
    for url: URL,
    includeCookies: Bool,
    contentType: String? = "application/json"
  ) -> [String: String] {
    let (ep, cookieStr) = lock.withLock {
      (
        ICloudEndpoints.forRegion(
          accountConfig.region, resolvedDomain: secrets.domainToUse ?? accountConfig.resolvedDomain),
        ICloudCookieParser.serialize(secrets.cookies)
      )
    }
    var headers: [String: String] = [
      "Origin": ep.base,
      "Referer": ep.base + "/",
      "User-Agent": ICloudEndpoints.userAgent,
    ]
    if let ct = contentType {
      headers["Content-Type"] = ct
    }
    if includeCookies && !cookieStr.isEmpty && hostPolicy.isCookieEligible(url) {
      headers["Cookie"] = cookieStr
    }
    return headers
  }

  // MARK: - Response Header & Cookie Extraction

  public func absorbResponse(_ response: HTTPURLResponse, from url: URL) {
    guard hostPolicy.isCookieEligible(url) else { return }
    let (active, snapshot): (Bool, ICloudSessionSecrets) = lock.withLock {
      guard !isInvalidated else { return (false, secrets) }
      ICloudCookieParser.merge(response: response, into: &secrets.cookies)
      if let v = headerValue("X-Apple-ID-Account-Country", in: response), !v.isEmpty {
        secrets.accountCountry = v
      }
      if let v = headerValue("X-Apple-ID-Session-Id", in: response), !v.isEmpty {
        secrets.sessionId = v
      }
      if let v = headerValue("X-Apple-Session-Token", in: response), !v.isEmpty {
        secrets.sessionToken = v
      }
      if let v = headerValue("X-Apple-TwoSV-Trust-Token", in: response), !v.isEmpty {
        secrets.trustToken = v
      }
      if let v = headerValue("scnt", in: response), !v.isEmpty {
        secrets.scnt = v
      }
      if let v = headerValue("X-Apple-Auth-Attributes", in: response), !v.isEmpty {
        secrets.authAttributes = v
      }
      return (true, secrets)
    }
    if active && !snapshot.cookies.isEmpty && !snapshot.webservices.isEmpty {
      persistSecretsIfActive(snapshot)
    }
  }

  private func headerValue(_ name: String, in response: HTTPURLResponse) -> String? {
    for (k, v) in response.allHeaderFields {
      if let ks = k as? String, ks.caseInsensitiveCompare(name) == .orderedSame,
        let vs = v as? String
      {
        return vs
      }
    }
    return nil
  }

  // MARK: - Sign-In Flow (Steps 1-7)

  /// Starts SRP-6a authentication with an ephemeral in-memory password.
  public func startSignIn(
    appleId rawAppleId: String,
    password: String,
    region: ICloudRegion,
    accountLabel: String? = nil
  ) async throws -> ICloudSignInStepResult {
    let cleanId = rawAppleId.trimmingCharacters(in: .whitespacesAndNewlines)
    lock.withLock {
      let sameAppleId =
        !accountConfig.appleId.isEmpty
        && cleanId.caseInsensitiveCompare(accountConfig.appleId) == .orderedSame
      let preservedTrustToken = sameAppleId ? secrets.trustToken : ""
      let preservedFrameId =
        sameAppleId && !secrets.frameId.isEmpty ? secrets.frameId : UUID().uuidString.lowercased()
      let previousDomain = sameAppleId ? (secrets.domainToUse ?? accountConfig.resolvedDomain) : nil

      let targetDomain: String?
      switch region {
      case .china:
        targetDomain = "iCloud.com.cn"
      case .global:
        targetDomain = nil
      case .auto:
        targetDomain = previousDomain
      }

      ephemeralPassword = password
      didSwitchDomain = false
      pendingSignInRegion = region
      accountConfig.appleId = cleanId
      accountConfig.region = region
      if let label = accountLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
        accountConfig.name = label
      }
      accountConfig.resolvedDomain = targetDomain
      // Clear stale cookies/challenge headers while preserving trustToken & resolved .cn domain on
      // re-auth.
      secrets = ICloudSessionSecrets(
        trustToken: preservedTrustToken,
        frameId: preservedFrameId,
        domainToUse: targetDomain
      )
    }

    do {
      return try await runSrpSignInAndMaybeLogin(appleId: cleanId, password: password)
    } catch {
      clearEphemeralPassword()
      throw error
    }
  }

  private func runSrpSignInAndMaybeLogin(appleId: String, password: String) async throws
    -> ICloudSignInStepResult
  {
    let lowerId = appleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

    // Step 1: GET {auth}/authorize/signin
    try await authStart()

    // Step 2: POST {auth}/federate?isRememberMeEnabled=true
    try await authFederate(accountName: lowerId)

    // Step 3: POST {auth}/signin/init (retry once on -900007 with fresh ephemeral keypair)
    let (srpClient, initResp) = try await authSrpInitWithRetry(accountName: lowerId)

    guard let serverB = Data(base64Encoded: initResp.b),
      let salt = Data(base64Encoded: initResp.salt)
    else {
      throw ICloudError.badResponse("invalid SRP init salt/B base64")
    }

    let derivedKey = try ICloudSrpClient.derivePassword(
      password: password,
      salt: salt,
      iterations: initResp.iteration,
      protocol: initResp.protocolName
    )
    let proof = try srpClient.processChallenge(
      username: lowerId,
      derivedKey: derivedKey,
      salt: salt,
      serverB: serverB
    )

    // Step 4: POST {auth}/signin/complete?isRememberMeEnabled=true
    let completeStatus = try await authSrpComplete(
      accountName: lowerId,
      m1Base64: proof.M1.base64EncodedString(),
      m2Base64: proof.M2.base64EncodedString(),
      c: initResp.c
    )

    switch completeStatus {
    case 200:
      return try await performAccountLogin()
    case 409:
      let switched = lock.withLock { didSwitchDomain }
      let challenge = try await prepareTwoFactorChallenge(regionSwitchedToChina: switched)
      return .needs2FA(challenge)
    case 412:
      try await authRepairComplete()
      return try await performAccountLogin()
    case 401, 403:
      clearEphemeralPassword()
      throw ICloudError.invalidCredentials
    default:
      clearEphemeralPassword()
      throw ICloudError.http(status: completeStatus, message: "SRP sign-in failed")
    }
  }

  private func authStart() async throws {
    let ep = endpoints
    let frameTag = lock.withLock { secrets.clientIdTag }
    var comps = URLComponents(string: "\(ep.auth)/authorize/signin")!
    comps.queryItems = [
      URLQueryItem(name: "frame_id", value: frameTag),
      URLQueryItem(name: "language", value: "en_US"),
      URLQueryItem(name: "skVersion", value: "7"),
      URLQueryItem(name: "iframeId", value: frameTag),
      URLQueryItem(name: "client_id", value: ICloudEndpoints.clientWidgetKey),
      URLQueryItem(name: "redirect_uri", value: ep.base),
      URLQueryItem(name: "response_type", value: "code"),
      URLQueryItem(name: "response_mode", value: "web_message"),
      URLQueryItem(name: "state", value: frameTag),
      URLQueryItem(name: "authVersion", value: "latest"),
    ]
    guard let url = comps.url else { throw ICloudError.badResponse("invalid authStart URL") }
    try hostPolicy.validate(url)
    var req = URLRequest(url: url)
    req.httpMethod = "GET"
    req.setValue("*/*", forHTTPHeaderField: "Accept")
    req.setValue(ICloudEndpoints.userAgent, forHTTPHeaderField: "User-Agent")

    let (_, resp) = try await transport.send(req)
    absorbResponse(resp, from: url)
    guard resp.statusCode == 200 else {
      throw ICloudError.http(status: resp.statusCode, message: "authStart failed")
    }
  }

  private func authFederate(accountName: String) async throws {
    let ep = endpoints
    guard let url = URL(string: "\(ep.auth)/federate?isRememberMeEnabled=true") else {
      throw ICloudError.badResponse("invalid federate URL")
    }
    try hostPolicy.validate(url)
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    for (k, v) in srpAuthHeaders() { req.setValue(v, forHTTPHeaderField: k) }
    req.httpBody = try JSONSerialization.data(withJSONObject: [
      "accountName": accountName,
      "rememberMe": true,
    ])
    let (_, resp) = try await transport.send(req)
    absorbResponse(resp, from: url)
    guard resp.statusCode == 200 else {
      throw ICloudError.http(status: resp.statusCode, message: "federate failed")
    }
  }

  private struct SrpInitPayload {
    let iteration: Int
    let salt: String
    let protocolName: String
    let b: String
    let c: String
  }

  private func authSrpInitWithRetry(accountName: String) async throws -> (
    ICloudSrpClient, SrpInitPayload
  ) {
    let ep = endpoints
    guard let url = URL(string: "\(ep.auth)/signin/init") else {
      throw ICloudError.badResponse("invalid signin/init URL")
    }
    try hostPolicy.validate(url)

    for attempt in 0..<2 {
      let client = try ICloudSrpClient()
      var req = URLRequest(url: url)
      req.httpMethod = "POST"
      for (k, v) in srpAuthHeaders() { req.setValue(v, forHTTPHeaderField: k) }
      req.httpBody = try JSONSerialization.data(withJSONObject: [
        "a": client.publicABase64,
        "accountName": accountName,
        "protocols": ["s2k", "s2k_fo"],
      ])
      let (data, resp) = try await transport.send(req)
      absorbResponse(resp, from: url)

      if resp.statusCode == 400 && attempt == 0 && containsServiceErrorCode(data, code: "-900007") {
        continue
      }
      if resp.statusCode == 401 || resp.statusCode == 403 {
        throw ICloudError.invalidCredentials
      }
      guard resp.statusCode == 200 else {
        throw ICloudError.http(status: resp.statusCode, message: "signin/init failed")
      }
      guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
        let iteration = (obj["iteration"] as? NSNumber)?.intValue,
        let salt = obj["salt"] as? String,
        let proto = obj["protocol"] as? String,
        let b = obj["b"] as? String,
        let c = obj["c"] as? String
      else {
        throw ICloudError.badResponse("malformed signin/init response")
      }
      return (
        client, SrpInitPayload(iteration: iteration, salt: salt, protocolName: proto, b: b, c: c)
      )
    }
    throw ICloudError.http(status: 400, message: "signin/init retry exhausted")
  }

  private func containsServiceErrorCode(_ data: Data, code: String) -> Bool {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let errors = obj["serviceErrors"] as? [[String: Any]]
    else { return false }
    return errors.contains { err in
      if let s = err["code"] as? String { return s == code }
      if let n = err["code"] as? NSNumber { return n.stringValue == code }
      return false
    }
  }

  private func authSrpComplete(
    accountName: String, m1Base64: String, m2Base64: String, c: String
  ) async throws -> Int {
    let ep = endpoints
    guard let url = URL(string: "\(ep.auth)/signin/complete?isRememberMeEnabled=true") else {
      throw ICloudError.badResponse("invalid signin/complete URL")
    }
    try hostPolicy.validate(url)

    let trustToken = lock.withLock { secrets.trustToken }
    let trustTokens: [String] = trustToken.isEmpty ? [] : [trustToken]
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    for (k, v) in srpAuthHeaders() { req.setValue(v, forHTTPHeaderField: k) }
    req.httpBody = try JSONSerialization.data(withJSONObject: [
      "accountName": accountName,
      "m1": m1Base64,
      "m2": m2Base64,
      "c": c,
      "rememberMe": true,
      "trustTokens": trustTokens,
    ])
    let (_, resp) = try await transport.send(req)
    absorbResponse(resp, from: url)
    return resp.statusCode
  }

  private func authRepairComplete() async throws {
    let ep = endpoints
    guard let url = URL(string: "\(ep.auth)/repair/complete") else {
      throw ICloudError.badResponse("invalid repair/complete URL")
    }
    try hostPolicy.validate(url)
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    for (k, v) in srpAuthHeaders() { req.setValue(v, forHTTPHeaderField: k) }
    req.httpBody = Data("{}".utf8)
    let (_, resp) = try await transport.send(req)
    absorbResponse(resp, from: url)
    guard resp.statusCode == 200 else {
      throw ICloudError.http(status: resp.statusCode, message: "repair/complete failed")
    }
  }

  // MARK: - Step 5: 2FA State, Push & SMS

  public struct AuthStateInfo: Sendable {
    public let phones: [ICloudTrustedPhoneNumber]
    public let noTrustedDevices: Bool
    public let hasFsaChallenge: Bool
    public let authenticationType: String
  }

  public func fetchAuthState() async throws -> AuthStateInfo {
    let ep = endpoints
    guard let url = URL(string: ep.auth) else {
      throw ICloudError.badResponse("invalid auth state URL")
    }
    try hostPolicy.validate(url)
    var req = URLRequest(url: url)
    req.httpMethod = "GET"
    for (k, v) in srpAuthHeaders() { req.setValue(v, forHTTPHeaderField: k) }
    req.setValue("0", forHTTPHeaderField: "Content-Length")

    let (data, resp) = try await transport.send(req)
    absorbResponse(resp, from: url)
    guard (200..<300).contains(resp.statusCode) else {
      throw ICloudError.http(status: resp.statusCode, message: "GET auth state failed")
    }
    guard let rawObj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw ICloudError.badResponse("auth state not JSON object")
    }
    let hasTopFsa = rawObj["fsaChallenge"] != nil && !(rawObj["fsaChallenge"] is NSNull)
    var obj = rawObj
    let topAuthType = (rawObj["authenticationType"] as? String) ?? ""
    if topAuthType.isEmpty, let nested = rawObj["phoneNumberVerification"] as? [String: Any] {
      obj = nested
    }
    let hasNestedFsa = obj["fsaChallenge"] != nil && !(obj["fsaChallenge"] is NSNull)
    let authType = (obj["authenticationType"] as? String) ?? topAuthType
    let noTrusted = (obj["noTrustedDevices"] as? Bool) ?? false

    var phones: [ICloudTrustedPhoneNumber] = []
    if let arr = obj["trustedPhoneNumbers"] as? [[String: Any]] {
      phones = arr.compactMap(parsePhone)
    }
    if phones.isEmpty, let single = obj["trustedPhoneNumber"] as? [String: Any],
      let parsed = parsePhone(single)
    {
      phones = [parsed]
    }
    return AuthStateInfo(
      phones: phones,
      noTrustedDevices: noTrusted,
      hasFsaChallenge: hasTopFsa || hasNestedFsa,
      authenticationType: authType
    )
  }

  private func parsePhone(_ dict: [String: Any]) -> ICloudTrustedPhoneNumber? {
    guard let id = (dict["id"] as? NSNumber)?.intValue else { return nil }
    let num = (dict["numberWithDialCode"] as? String) ?? ""
    let obf = (dict["obfuscatedNumber"] as? String) ?? ""
    let mode = (dict["pushMode"] as? String) ?? "sms"
    return ICloudTrustedPhoneNumber(
      id: id, numberWithDialCode: num, obfuscatedNumber: obf, pushMode: mode)
  }

  private func prepareTwoFactorChallenge(regionSwitchedToChina: Bool) async throws
    -> ICloudTwoFactorChallenge
  {
    let state = try? await fetchAuthState()
    if let state = state {
      if state.hasFsaChallenge && state.phones.isEmpty
        && (state.noTrustedDevices || state.authenticationType.lowercased() == "fsa"
          || state.authenticationType.isEmpty)
      {
        clearEphemeralPassword()
        throw ICloudError.fido2Unsupported
      }
      if state.noTrustedDevices && !state.phones.isEmpty {
        if state.phones.count == 1, let only = state.phones.first {
          try await requestSMSCode(phone: only)
          return ICloudTwoFactorChallenge(
            mode: .smsCode(phone: only),
            phones: state.phones,
            regionSwitchedToChina: regionSwitchedToChina
          )
        }
        return ICloudTwoFactorChallenge(
          mode: .smsPickPhone,
          phones: state.phones,
          regionSwitchedToChina: regionSwitchedToChina
        )
      }
    }
    // Trigger push explicitly (required for iOS 26.4+), best-effort.
    try? await requestPushNotification()
    return ICloudTwoFactorChallenge(
      mode: .push,
      phones: state?.phones ?? [],
      regionSwitchedToChina: regionSwitchedToChina
    )
  }

  public func requestPushNotification() async throws {
    let ep = endpoints
    guard let url = URL(string: "\(ep.auth)/verify/trusteddevice/securitycode") else {
      throw ICloudError.badResponse("invalid push URL")
    }
    try hostPolicy.validate(url)
    var req = URLRequest(url: url)
    req.httpMethod = "PUT"
    for (k, v) in srpAuthHeaders() { req.setValue(v, forHTTPHeaderField: k) }
    let (_, resp) = try await transport.send(req)
    absorbResponse(resp, from: url)
    guard (200..<300).contains(resp.statusCode) else {
      throw ICloudError.http(status: resp.statusCode, message: "push request failed")
    }
  }

  public func requestSMSCode(phone: ICloudTrustedPhoneNumber) async throws {
    let ep = endpoints
    guard let url = URL(string: "\(ep.auth)/verify/phone") else {
      throw ICloudError.badResponse("invalid phone verify URL")
    }
    try hostPolicy.validate(url)
    var req = URLRequest(url: url)
    req.httpMethod = "PUT"
    for (k, v) in srpAuthHeaders() { req.setValue(v, forHTTPHeaderField: k) }
    req.httpBody = try JSONSerialization.data(withJSONObject: [
      "phoneNumber": ["id": phone.id],
      "mode": phone.pushMode.isEmpty ? "sms" : phone.pushMode,
    ])
    let (_, resp) = try await transport.send(req)
    absorbResponse(resp, from: url)
    guard (200..<300).contains(resp.statusCode) else {
      throw ICloudError.http(status: resp.statusCode, message: "SMS request failed")
    }
  }

  public func verifyPush2FACode(_ code: String) async throws -> ICloudSignInStepResult {
    let ep = endpoints
    guard let url = URL(string: "\(ep.auth)/verify/trusteddevice/securitycode") else {
      throw ICloudError.badResponse("invalid verify code URL")
    }
    try hostPolicy.validate(url)
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    for (k, v) in srpAuthHeaders() { req.setValue(v, forHTTPHeaderField: k) }
    req.httpBody = try JSONSerialization.data(withJSONObject: [
      "securityCode": ["code": code.trimmingCharacters(in: .whitespacesAndNewlines)]
    ])
    let (data, resp) = try await transport.send(req)
    guard is2FAVerificationAccepted(response: resp, body: data) else {
      throw ICloudError.invalid2FACode
    }
    absorbResponse(resp, from: url)
    return try await trustAndAccountLogin()
  }

  public func verifySMS2FACode(_ code: String, phone: ICloudTrustedPhoneNumber) async throws
    -> ICloudSignInStepResult
  {
    let ep = endpoints
    guard let url = URL(string: "\(ep.auth)/verify/phone/securitycode") else {
      throw ICloudError.badResponse("invalid SMS verify URL")
    }
    try hostPolicy.validate(url)
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    for (k, v) in srpAuthHeaders() { req.setValue(v, forHTTPHeaderField: k) }
    req.httpBody = try JSONSerialization.data(withJSONObject: [
      "securityCode": ["code": code.trimmingCharacters(in: .whitespacesAndNewlines)],
      "phoneNumber": ["id": phone.id],
      "mode": phone.pushMode.isEmpty ? "sms" : phone.pushMode,
    ])
    let (data, resp) = try await transport.send(req)
    guard is2FAVerificationAccepted(response: resp, body: data) else {
      throw ICloudError.invalid2FACode
    }
    absorbResponse(resp, from: url)
    return try await trustAndAccountLogin()
  }

  /// Evaluates Apple's 2FA verification response including the mid-2026 HTTP 409 quirk.
  private func is2FAVerificationAccepted(response: HTTPURLResponse, body: Data) -> Bool {
    let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    let secCode = json["securityCode"] as? [String: Any]
    let validFlag = secCode?["valid"] as? Bool
    let tooMany = (secCode?["tooManyCodesValidated"] as? Bool) ?? false
    let locked = (secCode?["securityCodeLocked"] as? Bool) ?? false

    if (200..<300).contains(response.statusCode) {
      return validFlag != false
    }
    if response.statusCode == 409 {
      if let tok = headerValue("X-Apple-Session-Token", in: response), !tok.isEmpty {
        return true
      }
      if validFlag == true && !tooMany && !locked {
        return true
      }
    }
    return false
  }

  private func trustAndAccountLogin() async throws -> ICloudSignInStepResult {
    // Step 6: GET {auth}/2sv/trust
    let ep = endpoints
    guard let url = URL(string: "\(ep.auth)/2sv/trust") else {
      throw ICloudError.badResponse("invalid trust URL")
    }
    try hostPolicy.validate(url)
    var req = URLRequest(url: url)
    req.httpMethod = "GET"
    for (k, v) in srpAuthHeaders() { req.setValue(v, forHTTPHeaderField: k) }
    req.setValue("0", forHTTPHeaderField: "Content-Length")

    let (_, resp) = try await transport.send(req)
    absorbResponse(resp, from: url)
    guard (200..<300).contains(resp.statusCode) else {
      throw ICloudError.http(status: resp.statusCode, message: "2sv/trust failed")
    }

    // Step 7: POST {setup}/accountLogin
    return try await performAccountLogin()
  }

  // MARK: - Step 7: Account Login & `.cn` Domain Auto-Switch

  private func performAccountLogin() async throws -> ICloudSignInStepResult {
    let ep = endpoints
    guard let url = URL(string: "\(ep.setup)/accountLogin") else {
      throw ICloudError.badResponse("invalid accountLogin URL")
    }
    try hostPolicy.validate(url)

    let sec = lock.withLock { secrets }
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    for (k, v) in commonHeaders(for: url, includeCookies: true) {
      req.setValue(v, forHTTPHeaderField: k)
    }
    req.httpBody = try JSONSerialization.data(withJSONObject: [
      "accountCountryCode": sec.accountCountry,
      "dsWebAuthToken": sec.sessionToken,
      "extended_login": true,
      "trustToken": sec.trustToken,
    ])

    let (data, resp) = try await transport.send(req)
    absorbResponse(resp, from: url)

    let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    let domainToUse = (json["domainToUse"] as? String)?.trimmingCharacters(
      in: .whitespacesAndNewlines)

    if resp.statusCode == 302
      || (resp.statusCode == 200 && domainToUse != nil && !domainToUse!.isEmpty)
    {
      guard let targetDomain = domainToUse,
        targetDomain.caseInsensitiveCompare("iCloud.com.cn") == .orderedSame
      else {
        clearEphemeralPassword()
        throw ICloudError.untrustedHost(domainToUse ?? "unknown domainToUse")
      }
      let (alreadySwitched, savedPassword, savedAppleId) = lock.withLock {
        (didSwitchDomain, ephemeralPassword, accountConfig.appleId)
      }
      guard !alreadySwitched else {
        clearEphemeralPassword()
        throw ICloudError.badResponse("repeated iCloud domain switch")
      }
      guard let password = savedPassword else {
        throw ICloudError.reauthRequired
      }

      // Preserve trustToken; reset session state & fresh frameId for China Mainland endpoints.
      lock.withLock {
        didSwitchDomain = true
        let preservedTrust = secrets.trustToken
        secrets = ICloudSessionSecrets(
          trustToken: preservedTrust,
          frameId: UUID().uuidString.lowercased(),
          domainToUse: "iCloud.com.cn"
        )
        accountConfig.resolvedDomain = "iCloud.com.cn"
      }

      return try await runSrpSignInAndMaybeLogin(appleId: savedAppleId, password: password)
    }

    guard resp.statusCode == 200 else {
      clearEphemeralPassword()
      throw ICloudError.http(status: resp.statusCode, message: "accountLogin failed")
    }

    // Account login succeeded without domain redirect: immediately wipe ephemeral password!
    clearEphemeralPassword()

    try applyAccountInfoJSON(json)
    let (updatedAccount, updatedSecrets) = lock.withLock { (accountConfig, secrets) }
    persistSecretsIfActive(updatedSecrets)
    notifyAccountUpdatedIfActive(updatedAccount)

    let missingPcs = requiredMissingPcsServices()
    if !missingPcs.isEmpty {
      return .needsPcsApproval(account: updatedAccount, services: missingPcs)
    }
    return .signedIn(account: updatedAccount)
  }

  private func applyAccountInfoJSON(_ json: [String: Any]) throws {
    var parsedServices: [String: ICloudWebserviceInfo] = [:]
    if let wsMap = json["webservices"] as? [String: Any] {
      for (key, rawVal) in wsMap {
        guard let ws = rawVal as? [String: Any],
          let urlStr = ws["url"] as? String, !urlStr.isEmpty
        else { continue }
        guard let parsedURL = URL(string: urlStr) else {
          DiagnosticLog.shared.breadcrumb("ICLOUD", "ws_skip_invalid key=\(key)")
          continue
        }
        do {
          try hostPolicy.validate(parsedURL)
        } catch {
          DiagnosticLog.shared.breadcrumb("ICLOUD", "ws_skip_untrusted key=\(key)")
          continue
        }
        let status = (ws["status"] as? String) ?? ""
        let pcsRequired = (ws["pcsRequired"] as? Bool) ?? false
        parsedServices[key] = ICloudWebserviceInfo(
          url: urlStr, status: status, pcsRequired: pcsRequired)
      }
    }

    let dsInfo = json["dsInfo"] as? [String: Any]
    let dsid: String? = {
      if let s = dsInfo?["dsid"] as? String, !s.isEmpty { return s }
      if let n = dsInfo?["dsid"] as? NSNumber { return n.stringValue }
      return nil
    }()
    let primaryEmail = dsInfo?["primaryEmail"] as? String
    let fullName = dsInfo?["fullName"] as? String
    let hsaVersion = (dsInfo?["hsaVersion"] as? NSNumber)?.intValue ?? 0
    let hsaChallengeRequired = (json["hsaChallengeRequired"] as? Bool) ?? false
    let hsaTrustedBrowser = (json["hsaTrustedBrowser"] as? Bool) ?? false
    let pcsEnabled = (json["pcsEnabled"] as? Bool) ?? false

    lock.withLock {
      if !parsedServices.isEmpty {
        secrets.webservices = parsedServices
      }
      if let dsid = dsid {
        secrets.dsid = dsid
        accountConfig.dsid = dsid
      }
      if let primaryEmail = primaryEmail, !primaryEmail.isEmpty {
        secrets.primaryEmail = primaryEmail
      }
      if let fullName = fullName, !fullName.isEmpty {
        secrets.fullName = fullName
      }
      secrets.hsaVersion = hsaVersion
      secrets.hsaChallengeRequired = hsaChallengeRequired
      secrets.hsaTrustedBrowser = hsaTrustedBrowser
      secrets.pcsEnabled = pcsEnabled
    }
  }

  // MARK: - Step 8: Serialized Session Validation & Authorized Requests

  /// Calls `POST {setup}/validate` (serialized per server so concurrent 401/421 responses share one
  /// refresh attempt).
  public func validateSession() async throws {
    let task: Task<Void, Error> = lock.withLock {
      if let existing = refreshTask {
        return existing
      }
      let newTask = Task<Void, Error> {
        try await self.performValidateRequest()
      }
      refreshTask = newTask
      return newTask
    }
    defer {
      lock.withLock {
        if refreshTask == task {
          refreshTask = nil
        }
      }
    }
    try await task.value
  }

  private func performValidateRequest() async throws {
    let ep = endpoints
    guard let url = URL(string: "\(ep.setup)/validate") else {
      throw ICloudError.badResponse("invalid validate URL")
    }
    try hostPolicy.validate(url)

    let hasCookies = lock.withLock { !secrets.cookies.isEmpty }
    guard hasCookies else {
      throw ICloudError.reauthRequired
    }

    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    for (k, v) in commonHeaders(for: url, includeCookies: true) {
      req.setValue(v, forHTTPHeaderField: k)
    }
    req.setValue("0", forHTTPHeaderField: "Content-Length")

    let (data, resp) = try await transport.send(req)
    absorbResponse(resp, from: url)

    if resp.statusCode == 401 || resp.statusCode == 421 {
      throw ICloudError.reauthRequired
    }
    guard resp.statusCode == 200 else {
      throw ICloudError.http(status: resp.statusCode, message: "validate failed")
    }
    if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      try applyAccountInfoJSON(json)
      let (acc, sec) = lock.withLock { (accountConfig, secrets) }
      persistSecretsIfActive(sec)
      notifyAccountUpdatedIfActive(acc)
    }
  }

  /// Ensures webservices metadata is available (lazily calling `/validate` ONLY if missing).
  public func ensureWebservicesLoaded() async throws {
    let (hasWS, hasCookies) = lock.withLock {
      (!secrets.webservices.isEmpty, !secrets.cookies.isEmpty)
    }
    if hasWS && hasCookies { return }
    guard hasCookies else { throw ICloudError.reauthRequired }
    try await validateSession()
  }

  /// Sends an authenticated Apple API request, refreshing once via `/validate` on `401`/`421` and
  /// mapping `423` to `.pcsRequired(pcsService)`.
  public func sendAuthorized(
    pcsService: ICloudPcsService?,
    buildRequest: @Sendable () throws -> URLRequest
  ) async throws -> (Data, HTTPURLResponse) {
    try await ensureWebservicesLoaded()

    var req = try buildRequest()
    guard let url = req.url else { throw ICloudError.untrustedHost("missing URL") }
    try hostPolicy.validate(url)

    var (data, resp) = try await transport.send(req)
    absorbResponse(resp, from: url)

    if resp.statusCode == 401 || resp.statusCode == 421 {
      try await validateSession()
      req = try buildRequest()
      guard let retryURL = req.url else { throw ICloudError.untrustedHost("missing retry URL") }
      try hostPolicy.validate(retryURL)
      (data, resp) = try await transport.send(req)
      absorbResponse(resp, from: retryURL)
      if resp.statusCode == 401 || resp.statusCode == 421 {
        throw ICloudError.reauthRequired
      }
    }

    if resp.statusCode == 423 {
      let targetSvc = pcsService ?? .drive
      dropPCSCookies(for: targetSvc)
      throw ICloudError.pcsRequired(targetSvc)
    }
    return (data, resp)
  }

  /// Drops cached PCS cookies for `service` (e.g. after HTTP 423 indicates expired ADP approval).
  public func dropPCSCookies(for service: ICloudPcsService) {
    let (active, snapshot): (Bool, ICloudSessionSecrets) = lock.withLock {
      guard !isInvalidated else { return (false, secrets) }
      for cookieName in service.requiredCookies {
        secrets.cookies.removeValue(forKey: cookieName)
      }
      return (true, secrets)
    }
    if active {
      persistSecretsIfActive(snapshot)
    }
  }

  // MARK: - Section 2.4: Advanced Data Protection (ADP / PCS) Consent & Cookie Acquisition

  /// Runs Apple's ADP PCS consent & cookie acquisition sequence for `service`. Uses persistent
  /// `auth-{frameId}` as `clientId` in query strings (R4).
  public func acquirePCSCookies(
    for service: ICloudPcsService,
    force: Bool = false,
    onStatus: (@Sendable (String) -> Void)? = nil
  ) async throws {
    try await ensureWebservicesLoaded()
    if force {
      dropPCSCookies(for: service)
    } else if hasPCSCookies(for: service) {
      return
    }

    let workflowUuid = UUID().uuidString.uppercased()
    let queryItems = buildPcsQueryItems()

    // Step 1-2: requestWebAccessState + optional enableDeviceConsentForPCS poll +
    // generateSessionIdToken Fallback: if requestWebAccessState returns 404/400, proceed directly
    // to requestPCS.
    let stateResp = try await sendPcsSetupRequest(
      method: "POST",
      path: "/requestWebAccessState",
      queryItems: queryItems,
      body: ["workflowUuid": workflowUuid]
    )

    if stateResp.response.statusCode == 200 {
      let stateObj =
        (try? JSONSerialization.jsonObject(with: stateResp.data) as? [String: Any]) ?? [:]
      if let allowed = stateObj["isWebAccessAllowed"] as? Bool, !allowed {
        throw ICloudError.webAccessDisabled
      }
      var consented = (stateObj["isDeviceConsentedForPCS"] as? Bool) ?? true
      if !consented {
        _ = try await sendPcsSetupRequest(
          method: "POST",
          path: "/enableDeviceConsentForPCS",
          queryItems: queryItems,
          body: ["workflowUuid": workflowUuid]
        )
        onStatus?(L10n.tr(.icloudAdpDesc))

        var attempts = 0
        while !consented && attempts < pcsMaxAttempts {
          try Task.checkCancellation()
          if pcsPollIntervalNanoseconds > 0 {
            try await Task.sleep(nanoseconds: pcsPollIntervalNanoseconds)
          }
          attempts += 1
          let poll = try await sendPcsSetupRequest(
            method: "POST",
            path: "/requestWebAccessState",
            queryItems: queryItems,
            body: ["workflowUuid": workflowUuid]
          )
          let pollObj =
            (try? JSONSerialization.jsonObject(with: poll.data) as? [String: Any]) ?? [:]
          if let allowed = pollObj["isWebAccessAllowed"] as? Bool, !allowed {
            throw ICloudError.webAccessDisabled
          }
          consented = (pollObj["isDeviceConsentedForPCS"] as? Bool) ?? false
        }
        guard consented else {
          throw ICloudError.pcsRequired(service)
        }
      }
      // Best-effort session ID token generation
      _ = try? await sendPcsSetupRequest(
        method: "GET",
        path: "/generateSessionIdToken",
        queryItems: queryItems,
        body: nil
      )
    } else if stateResp.response.statusCode != 404 && stateResp.response.statusCode != 400 {
      if stateResp.response.statusCode == 401 || stateResp.response.statusCode == 421 {
        throw ICloudError.reauthRequired
      }
      throw ICloudError.http(
        status: stateResp.response.statusCode, message: "requestWebAccessState failed")
    }

    // Step 3-4: requestPCS polling until status == "success" and required PCS cookies arrive
    for attempt in 0..<pcsMaxAttempts {
      try Task.checkCancellation()
      let pcsPayload: [String: Any] = [
        "appName": service.appName,
        "derivedFromUserAction": attempt == 0,
        "isFinalAttempt": false,
        "workflowUuid": workflowUuid,
      ]
      let pcsRes = try await sendPcsSetupRequest(
        method: "POST",
        path: "/requestPCS",
        queryItems: queryItems,
        body: pcsPayload
      )
      if pcsRes.response.statusCode == 401 || pcsRes.response.statusCode == 421 {
        throw ICloudError.reauthRequired
      }
      guard (200..<300).contains(pcsRes.response.statusCode) else {
        throw ICloudError.http(status: pcsRes.response.statusCode, message: "requestPCS failed")
      }
      let obj = (try? JSONSerialization.jsonObject(with: pcsRes.data) as? [String: Any]) ?? [:]
      let status = (obj["status"] as? String) ?? ""
      if let rawMsg = obj["message"] as? String, !rawMsg.isEmpty {
        DiagnosticLog.shared.breadcrumb(
          "ICLOUD", "requestPCS app=\(service.appName) status=\(status) msg=\(rawMsg)")
      }
      onStatus?(L10n.tr(.icloudAdpDesc))
      if status == "success" && hasPCSCookies(for: service) {
        let sec = lock.withLock { secrets }
        persistSecretsIfActive(sec)
        return
      }
      if attempt + 1 < pcsMaxAttempts && pcsPollIntervalNanoseconds > 0 {
        try await Task.sleep(nanoseconds: pcsPollIntervalNanoseconds)
      }
    }
    throw ICloudError.pcsRequired(service)
  }

  private func buildPcsQueryItems() -> [URLQueryItem] {
    let sec = lock.withLock { secrets }
    var items = [
      URLQueryItem(name: "clientBuildNumber", value: "2522Project44"),
      URLQueryItem(name: "clientMasteringNumber", value: "2522B2"),
      URLQueryItem(name: "clientId", value: sec.clientIdTag),
    ]
    if let dsid = sec.dsid, !dsid.isEmpty {
      items.append(URLQueryItem(name: "dsid", value: dsid))
    }
    return items
  }

  private func sendPcsSetupRequest(
    method: String,
    path: String,
    queryItems: [URLQueryItem],
    body: [String: Any]?
  ) async throws -> (data: Data, response: HTTPURLResponse) {
    let ep = endpoints
    var comps = URLComponents(string: "\(ep.setup)\(path)")!
    comps.queryItems = queryItems
    guard let url = comps.url else { throw ICloudError.badResponse("invalid PCS URL") }
    try hostPolicy.validate(url)

    var req = URLRequest(url: url)
    req.httpMethod = method
    for (k, v) in commonHeaders(
      for: url, includeCookies: true, contentType: "text/plain;charset=UTF-8")
    {
      req.setValue(v, forHTTPHeaderField: k)
    }
    if let body = body {
      req.httpBody = try JSONSerialization.data(withJSONObject: body)
    }
    let (data, resp) = try await transport.send(req)
    absorbResponse(resp, from: url)
    return (data, resp)
  }
}
