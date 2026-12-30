import Foundation
import Network
import Security

// MARK: - Protocol constants & models

/// App-to-App transfer protocol shared with the Android MiniFile app (proto 1).
public enum PeerProtocol {
  public static let version = 1
  public static let appName = "Files"
  public static let discoveryPort: UInt16 = 21210
  public static let defaultHttpPort: UInt16 = 8080
  public static let beaconMagic = "MFP1"
  public static let maxDatagramBytes = 512
  public static let maxRelPathChars = 1024
  public static let maxRelPathDepth = 32
  public static let defaultTokenTTL: TimeInterval = 240
}

/// 128-bit CSPRNG hex token generator and constant-time comparator for BLE / QR hotspot sessions.
public enum PeerToken {
  public static func generate() -> String {
    var bytes = [UInt8](repeating: 0, count: 16)
    let rc = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    if rc != errSecSuccess {
      var rng = SystemRandomNumberGenerator()
      for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255, using: &rng) }
    }
    return bytes.map { String(format: "%02x", $0) }.joined()
  }

  public static func isValidHex32(_ s: String) -> Bool {
    guard s.utf8.count == 32 else { return false }
    return s.utf8.allSatisfy { b in
      (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66) || (b >= 0x41 && b <= 0x46)
    }
  }

  public static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8)
    let y = Array(b.utf8)
    var diff = UInt8(x.count == y.count ? 0 : 1)
    let n = max(x.count, y.count)
    for i in 0..<n {
      let xb = i < x.count ? x[i] : 0
      let yb = i < y.count ? y[i] : 0
      diff |= xb ^ yb
    }
    return diff == 0
  }
}

public enum PeerConflictPolicy: String, Sendable, CaseIterable, Codable {
  case rename, overwrite, skip

  /// Android semantics: missing/blank → `.rename`; unknown → nil (400).
  public static func fromWire(_ raw: String?) -> PeerConflictPolicy? {
    guard let r = raw?.trimmingCharacters(in: .whitespaces), !r.isEmpty else { return .rename }
    return PeerConflictPolicy(rawValue: r.lowercased())
  }
}

public enum PeerSource: String, Sendable, Codable {
  case bonjour, beacon, probe, manual, lan, p2p, ble, qr
}

/// A discovered / probed peer device.
public struct PeerInfo: Sendable, Hashable, Identifiable, Codable {
  public var id: String
  public var name: String
  public var host: String
  public var port: UInt16
  public var version: String
  public var readOnly: Bool
  public var proto: Int
  public var source: PeerSource
  public var lastSeen: Date
  public var platform: String?
  public var isHotspot: Bool
  public var linkToken: String?
  public var bonjourServiceName: String?
  public var bonjourDomain: String?
  public var bleCanHostHotspot: Bool

  public init(
    id: String, name: String, host: String, port: UInt16, version: String = "",
    readOnly: Bool = false, proto: Int = PeerProtocol.version, source: PeerSource = .manual,
    lastSeen: Date = Date(), platform: String? = nil, isHotspot: Bool = false,
    linkToken: String? = nil, bonjourServiceName: String? = nil, bonjourDomain: String? = nil,
    bleCanHostHotspot: Bool = false
  ) {
    self.id = id
    self.name = name
    self.host = host
    self.port = port
    self.version = version
    self.readOnly = readOnly
    self.proto = proto
    self.source = source
    self.lastSeen = lastSeen
    self.platform = platform
    self.isHotspot = isHotspot
    self.linkToken = linkToken
    self.bonjourServiceName = bonjourServiceName
    self.bonjourDomain = bonjourDomain
    self.bleCanHostHotspot = bleCanHostHotspot
  }

  private enum CodingKeys: String, CodingKey {
    case id, name, host, port, version, readOnly, proto, source, lastSeen
    case platform, isHotspot, linkToken, bonjourServiceName, bonjourDomain, bleCanHostHotspot
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    name = try c.decode(String.self, forKey: .name)
    host = try c.decode(String.self, forKey: .host)
    port = try c.decode(UInt16.self, forKey: .port)
    version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
    readOnly = try c.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
    proto = try c.decodeIfPresent(Int.self, forKey: .proto) ?? PeerProtocol.version
    source = try c.decodeIfPresent(PeerSource.self, forKey: .source) ?? .manual
    lastSeen = try c.decodeIfPresent(Date.self, forKey: .lastSeen) ?? Date()
    platform = try c.decodeIfPresent(String.self, forKey: .platform)
    isHotspot = try c.decodeIfPresent(Bool.self, forKey: .isHotspot) ?? false
    linkToken = try c.decodeIfPresent(String.self, forKey: .linkToken)
    bonjourServiceName = try c.decodeIfPresent(String.self, forKey: .bonjourServiceName)
    bonjourDomain = try c.decodeIfPresent(String.self, forKey: .bonjourDomain)
    bleCanHostHotspot = try c.decodeIfPresent(Bool.self, forKey: .bleCanHostHotspot) ?? false
  }

  /// `host:port` with IPv6 literals bracketed, or localized `"Nearby"` / `"Bluetooth"` when
  /// `host.isEmpty`.
  public var endpoint: String {
    if host.isEmpty {
      switch source {
      case .ble: return L10n.tr(.peerEndpointBluetooth)
      case .p2p, .bonjour: return L10n.tr(.peerEndpointNearby)
      default: return L10n.tr(.peerEndpointNearby)
      }
    }
    let h = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    return port > 0 ? "\(h):\(port)" : h
  }

  public var transportBadge: String? {
    if source == .ble { return L10n.tr(.peerBadgeBluetooth) }
    if source == .p2p { return L10n.tr(.peerBadgeNearbyP2p) }
    if isHotspot { return L10n.tr(.peerBadgeHotspot) }
    return nil
  }

  public var bonjourEndpoint: NWEndpoint? {
    guard let svc = bonjourServiceName, !svc.isEmpty else { return nil }
    return .service(
      name: svc, type: HttpFileServer.bonjourServiceType, domain: bonjourDomain ?? "local.",
      interface: nil)
  }

  public var baseURL: URL? {
    guard !host.isEmpty, port > 0 else { return nil }
    return URL(string: "http://\(endpoint)")
  }
}

/// Joiner announcement delivered to `POST /api/peer/announce`.
public struct PeerAnnouncement: Sendable, Hashable, Equatable {
  public var ip: String
  public var port: UInt16
  public var id: String
  public var name: String
  public var os: String
  /// True when admitted by the subnet-gated open Personal Hotspot gate (no BLE token).
  public var open: Bool

  public init(ip: String, port: UInt16, id: String, name: String, os: String, open: Bool = false) {
    self.ip = ip
    self.port = port
    self.id = id
    self.name = name
    self.os = os
    self.open = open
  }
}

/// An IPv4 subnet (`address/prefixLength`) used to gate open Personal Hotspot announces.
public struct HotspotSubnet: Sendable, Hashable, Equatable {
  public var address: String
  public var prefixLength: Int

  public init(address: String, prefixLength: Int) {
    self.address = address
    self.prefixLength = max(0, min(32, prefixLength))
  }

  public var mask: UInt32 {
    prefixLength == 0 ? 0 : UInt32.max << UInt32(32 - prefixLength)
  }

  /// True when `ipv4` (dotted quad) lies inside this subnet.
  public func contains(_ ipv4: String) -> Bool {
    guard let a = NetworkInterfaces.ipv4ToUInt32(address),
      let b = NetworkInterfaces.ipv4ToUInt32(ipv4)
    else { return false }
    return (a & mask) == (b & mask)
  }
}

/// Incoming transfer request shown to the user for approval.
public struct PeerOffer: Sendable, Hashable, Identifiable {
  public var sessionId: String
  public var device: String
  public var files: Int
  public var bytes: Int64
  public var remoteAddress: String
  public var id: String { sessionId }

  public init(sessionId: String, device: String, files: Int, bytes: Int64, remoteAddress: String) {
    self.sessionId = sessionId
    self.device = device
    self.files = files
    self.bytes = bytes
    self.remoteAddress = remoteAddress
  }
}

public struct PeerReceiveProgress: Sendable, Equatable {
  public var sessionId: String
  public var device: String
  public var filesDone: Int
  public var totalFiles: Int
  public var bytesDone: Int64
  public var totalBytes: Int64
  public var currentItem: String
  public var fraction: Double {
    totalBytes > 0 ? min(1, Double(bytesDone) / Double(totalBytes)) : 0
  }

  public init(
    sessionId: String, device: String, filesDone: Int, totalFiles: Int, bytesDone: Int64,
    totalBytes: Int64, currentItem: String
  ) {
    self.sessionId = sessionId
    self.device = device
    self.filesDone = filesDone
    self.totalFiles = totalFiles
    self.bytesDone = bytesDone
    self.totalBytes = totalBytes
    self.currentItem = currentItem
  }
}

public enum PeerReceiveEvent: Sendable {
  case offered(PeerOffer)
  case declined(PeerOffer)
  case sessionStarted(PeerOffer, matchedPreApprovedToken: String? = nil)
  case progress(PeerReceiveProgress)
  case fileReceived(sessionId: String, path: String, bytes: Int64)
  case sessionEnded(sessionId: String, ok: Bool, files: Int, bytes: Int64)
  case sessionSuperseded(sessionId: String)
  case announced(PeerAnnouncement)
}

/// Server-side settings the peer receiver needs for one request.
public struct PeerReceiveContext: Sendable {
  public var readOnly: Bool
  public var inboxDir: String
  public var freeSpaceReserveBytes: Int64
  public var deviceName: String
  public var deviceId: String
  public var appVersion: String
  public var port: UInt16
  public var isHotspot: Bool

  public init(
    readOnly: Bool = false, inboxDir: String = "Received",
    freeSpaceReserveBytes: Int64 = 64 * 1024 * 1024, deviceName: String = "iPhone",
    deviceId: String = "ios", appVersion: String = "1.0", port: UInt16 = 8080,
    isHotspot: Bool = false
  ) {
    self.readOnly = readOnly
    self.inboxDir = inboxDir
    self.freeSpaceReserveBytes = freeSpaceReserveBytes
    self.deviceName = deviceName
    self.deviceId = deviceId
    self.appVersion = appVersion
    self.port = port
    self.isHotspot = isHotspot
  }
}

// MARK: - Path policy

public enum PeerPathPolicy {
  /// Validates an untrusted relative path from a peer (already percent-decoded once).
  /// Returns the segments or nil (absolute, `..`, NUL, backslash, too long/deep, bad names).
  public static func validateRelPath(_ raw: String) -> [String]? {
    if raw.isEmpty || raw.count > PeerProtocol.maxRelPathChars { return nil }
    if raw.contains("\0") || raw.contains("\\") { return nil }
    if raw.hasPrefix("/") || raw.hasSuffix("/") { return nil }
    let parts = raw.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    if parts.count > PeerProtocol.maxRelPathDepth { return nil }
    for p in parts where p.isEmpty || p == "." || p == ".." || !VfsPath.isValidName(p) {
      return nil
    }
    guard let safe = VfsPath.safeRelativePath(raw, allowTrailingSlash: false) else { return nil }
    return safe.split(separator: "/").map(String.init)
  }

  /// Strips control characters, trims, and caps at `maxLen` characters.
  public static func sanitizeDisplayName(_ raw: String, maxLen: Int = 64) -> String {
    let cleaned = String(
      String.UnicodeScalarView(
        raw.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
    ).trimmingCharacters(in: .whitespacesAndNewlines)
    if cleaned.count <= maxLen { return cleaned }
    return String(cleaned.prefix(max(1, maxLen))).trimmingCharacters(in: .whitespaces)
  }

  /// `.photo.jpg.part-1a2b3c4d` (hidden, ≤255 UTF-8 bytes).
  public static func tempPartName(_ leaf: String, session8: String) -> String {
    let tag = session8.isEmpty ? "00000000" : String(session8.prefix(8))
    let suffix = ".part-\(tag)"
    let maxStem = 255 - 1 - suffix.utf8.count
    var stem = String(leaf.drop(while: { $0 == "." }))
    if stem.isEmpty { stem = "file" }
    while stem.utf8.count > maxStem { stem.removeLast() }
    return "." + stem + suffix
  }
}

// MARK: - Concurrency helpers

/// FIFO async mutex (NSLock must not be held across `await`).
final class AsyncLock: @unchecked Sendable {
  private let lock = NSLock()
  private var locked = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func acquire() async {
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      let now: Bool = lock.withLock {
        if !locked {
          locked = true
          return true
        }
        waiters.append(c)
        return false
      }
      if now { c.resume() }
    }
  }

  func release() {
    let next: CheckedContinuation<Void, Never>? = lock.withLock {
      if waiters.isEmpty {
        locked = false
        return nil
      }
      return waiters.removeFirst()
    }
    next?.resume()
  }

  func run<T>(_ body: () async throws -> T) async rethrows -> T {
    await acquire()
    do {
      let v = try await body()
      release()
      return v
    } catch {
      release()
      throw error
    }
  }
}

final class PeerProgressThrottle: @unchecked Sendable {
  private let lock = NSLock()
  private var lastTime = Date.distantPast
  private var lastBytes: Int64 = 0

  func shouldEmit(
    bytes: Int64, total: Int64, minInterval: TimeInterval = 0.08, minDelta: Int64 = 128 * 1024
  ) -> Bool {
    let now = Date()
    return lock.withLock {
      if bytes >= total {
        lastTime = now
        lastBytes = bytes
        return true
      }
      if bytes - lastBytes >= minDelta && now.timeIntervalSince(lastTime) >= minInterval {
        lastTime = now
        lastBytes = bytes
        return true
      }
      return false
    }
  }
}

final class Once: @unchecked Sendable {
  private let lock = NSLock()
  private var fired = false
  func fire() -> Bool {
    lock.withLock {
      if fired { return false }
      fired = true
      return true
    }
  }
}

// MARK: - Receiver

/// Server side of `/api/peer/*`: approval gate, session tracking, staging + atomic rename
/// into `<root>/<inbox>/<relPath>`, conflict policies and mtime preservation.
public final class PeerReceiver: @unchecked Sendable {
  final class Session: @unchecked Sendable {
    let offer: PeerOffer
    let matchedToken: String?
    let matchedPreApprovedToken: String?
    var lastActive = Date()
    var filesDone = 0
    var bytesDone: Int64 = 0
    var activeSends = 0
    var cancelled = false
    var lastProgress = Date.distantPast
    init(
      offer: PeerOffer, matchedToken: String? = nil, matchedPreApprovedToken: String? = nil
    ) {
      self.offer = offer
      self.matchedToken = matchedToken
      self.matchedPreApprovedToken = matchedPreApprovedToken
    }
  }

  struct ArmedToken: Sendable {
    var value: String
    var expiresAt: Date
    var preApproved: Bool
  }

  public let fileSystem: VirtualFileSystem
  private let lock = NSLock()
  private var sessions: [String: Session] = [:]
  private var cancelledIds: [String] = []
  private var _approval: (@Sendable (PeerOffer) async -> Bool)?
  private var _onAnnounce: (@Sendable (PeerAnnouncement) -> Void)?
  private var announceToken: ArmedToken?
  private var sessionToken: ArmedToken?
  private var preApprovedBeginToken: ArmedToken?
  private var openAnnounceEnabled = false
  private var openAnnounceSubnets: [HotspotSubnet] = []
  private var openAcceptTimes: [Date] = []
  private var openAnnounceIds: [String] = []
  private let fsGate = AsyncLock()

  /// Open (token-less) Personal Hotspot announce budget, mirroring Android `HotspotSessionGate`.
  public static let openAnnounceMaxPerWindow = 8
  public static let openAnnounceWindow: TimeInterval = 60
  public static let openAnnounceMaxDistinctIds = 16
  /// Clock for the open-announce sliding window (injectable for tests).
  public var openAnnounceClock: @Sendable () -> Date = { Date() }
  var eventSink: (@Sendable (PeerReceiveEvent) -> Void)?

  /// Seconds the approval handler may take before the offer is treated as declined.
  public var approvalTimeout: TimeInterval = 60
  public var sessionIdleTimeout: TimeInterval = 120
  public var maxSessions = 4

  public init(fileSystem: VirtualFileSystem) { self.fileSystem = fileSystem }

  public var approvalHandler: (@Sendable (PeerOffer) async -> Bool)? {
    get { lock.withLock { _approval } }
    set { lock.withLock { _approval = newValue } }
  }

  public var onAnnounce: (@Sendable (PeerAnnouncement) -> Void)? {
    get { lock.withLock { _onAnnounce } }
    set { lock.withLock { _onAnnounce = newValue } }
  }

  /// Arms a single-use `POST /api/peer/announce` token with `ttl` seconds (default 240 s).
  public func armAnnounceToken(_ token: String, ttl: TimeInterval = PeerProtocol.defaultTokenTTL) {
    let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      clearAnnounceToken()
      return
    }
    let exp = Date().addingTimeInterval(max(0.05, ttl))
    lock.withLock {
      announceToken = ArmedToken(value: trimmed, expiresAt: exp, preApproved: false)
    }
    DiagnosticLog.shared.log(
      "PEER", "armAnnounceToken tok=\(DiagnosticLogRedactor.tokenPrefix(trimmed)) ttl=\(Int(ttl))s")
  }

  public func clearAnnounceToken() {
    lock.withLock { announceToken = nil }
  }

  /// Enables / disables subnet-gated open (token-less) `POST /api/peer/announce` for devices that
  /// joined this iPhone's Personal Hotspot (`bridge*`) via the camera Wi-Fi QR. Toggling `enabled`
  /// resets the rate-limit window and distinct-id budget; subnet refreshes keep them.
  public func setOpenHotspotAnnounce(enabled: Bool, allowedSubnets: [HotspotSubnet]) {
    let changed: Bool = lock.withLock {
      let c = openAnnounceEnabled != enabled
      if c {
        openAcceptTimes.removeAll()
        openAnnounceIds.removeAll()
      }
      openAnnounceEnabled = enabled
      openAnnounceSubnets = enabled ? allowedSubnets : []
      return c
    }
    if changed {
      DiagnosticLog.shared.log(
        "HOTSPOT",
        "openHotspotAnnounce enabled=\(enabled) subnets=[\(allowedSubnets.map { "\($0.address)/\($0.prefixLength)" }.joined(separator: ","))]"
      )
    }
  }

  public var isOpenHotspotAnnounceEnabled: Bool { lock.withLock { openAnnounceEnabled } }

  /// Optional live resolver of active Personal Hotspot `bridge*` subnets, evaluated per open
  /// announce so a device that joins right after the hotspot interface comes up is never refused
  /// because the UI's 2 s refresh has not run yet. A non-empty result also enables the gate
  /// (the hotspot is up alongside HTTP).
  public var liveOpenAnnounceSubnets: (@Sendable () -> [HotspotSubnet])? {
    get { lock.withLock { _liveOpenAnnounceSubnets } }
    set { lock.withLock { _liveOpenAnnounceSubnets = newValue } }
  }
  private var _liveOpenAnnounceSubnets: (@Sendable () -> [HotspotSubnet])?

  public var openHotspotAnnounceSubnets: [HotspotSubnet] { lock.withLock { openAnnounceSubnets } }

  /// Normalizes a socket peer address to a dotted-quad IPv4 (`::ffff:a.b.c.d`, `[..]`, `%zone`
  /// stripped), or nil for IPv6 / garbage.
  public static func normalizedRemoteIPv4(_ raw: String) -> String? {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
      s = String(s[s.index(after: s.startIndex)..<close])
    }
    if let pct = s.firstIndex(of: "%") { s = String(s[..<pct]) }
    if s.hasPrefix("::ffff:") { s = String(s.dropFirst(7)) }
    guard let v = NetworkInterfaces.ipv4ToUInt32(s) else { return nil }
    return NetworkInterfaces.uint32ToIPv4(v)
  }

  public var hasActiveAnnounceToken: Bool {
    let now = Date()
    return lock.withLock {
      if let t = announceToken {
        if now >= t.expiresAt {
          announceToken = nil
          return false
        }
        return true
      }
      return false
    }
  }

  /// Arms a `POST /api/peer/begin` token gate with `ttl` seconds (default 240 s).
  /// When `preApproved` is true, matching `tok` skips the receiver consent prompt (already accepted over BLE).
  public func armSessionToken(
    _ token: String, ttl: TimeInterval = PeerProtocol.defaultTokenTTL, preApproved: Bool = true
  ) {
    let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      clearSessionToken()
      return
    }
    let exp = Date().addingTimeInterval(max(0.05, ttl))
    lock.withLock {
      sessionToken = ArmedToken(value: trimmed, expiresAt: exp, preApproved: preApproved)
    }
    DiagnosticLog.shared.log(
      "PEER",
      "armSessionToken tok=\(DiagnosticLogRedactor.tokenPrefix(trimmed)) ttl=\(Int(ttl))s preApproved=\(preApproved)"
    )
  }

  public func clearSessionToken() {
    lock.withLock { sessionToken = nil }
  }

  /// Clears the locking `sessionToken` only when it matches `token` in constant time.
  @discardableResult
  public func clearSessionToken(matching token: String) -> Bool {
    let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    let cleared: Bool = lock.withLock {
      clearSessionTokenMatchingLocked(trimmed)
    }
    if cleared {
      DiagnosticLog.shared.log(
        "PEER", "clearSessionToken matching tok=\(DiagnosticLogRedactor.tokenPrefix(trimmed))")
    }
    return cleared
  }

  public var hasActiveSessionToken: Bool {
    let now = Date()
    return lock.withLock {
      if let t = sessionToken {
        if now >= t.expiresAt {
          sessionToken = nil
          return false
        }
        return true
      }
      return false
    }
  }

  /// Arms a non-locking BLE pre-approval token for `POST /api/peer/begin` with `ttl` seconds
  /// (default 240 s). Requests carrying a matching `tok` skip the redundant consent prompt without
  /// rejecting unrelated plain-LAN transfers with `403`.
  public func armPreApprovedBeginToken(
    _ token: String, ttl: TimeInterval = PeerProtocol.defaultTokenTTL
  ) {
    let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      clearPreApprovedBeginToken()
      return
    }
    let exp = Date().addingTimeInterval(max(0.05, ttl))
    lock.withLock {
      preApprovedBeginToken = ArmedToken(value: trimmed, expiresAt: exp, preApproved: true)
    }
    DiagnosticLog.shared.log(
      "PEER",
      "armPreApprovedBeginToken tok=\(DiagnosticLogRedactor.tokenPrefix(trimmed)) ttl=\(Int(ttl))s"
    )
  }

  public func clearPreApprovedBeginToken() {
    lock.withLock { preApprovedBeginToken = nil }
  }

  /// Clears the non-locking `preApprovedBeginToken` only when it matches `token` in constant time.
  @discardableResult
  public func clearPreApprovedBeginToken(matching token: String) -> Bool {
    let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    let cleared: Bool = lock.withLock {
      clearPreApprovedBeginTokenMatchingLocked(trimmed)
    }
    if cleared {
      DiagnosticLog.shared.log(
        "PEER",
        "clearPreApprovedBeginToken matching tok=\(DiagnosticLogRedactor.tokenPrefix(trimmed))")
    }
    return cleared
  }

  public var hasActivePreApprovedBeginToken: Bool {
    let now = Date()
    return lock.withLock {
      if let t = preApprovedBeginToken {
        if now >= t.expiresAt {
          preApprovedBeginToken = nil
          return false
        }
        return true
      }
      return false
    }
  }

  private func clearSessionTokenMatchingLocked(_ token: String) -> Bool {
    guard let cur = sessionToken, PeerToken.constantTimeEqual(cur.value, token) else {
      return false
    }
    sessionToken = nil
    return true
  }

  private func clearPreApprovedBeginTokenMatchingLocked(_ token: String) -> Bool {
    guard let cur = preApprovedBeginToken, PeerToken.constantTimeEqual(cur.value, token) else {
      return false
    }
    preApprovedBeginToken = nil
    return true
  }

  private func clearMatchedTokensLocked(for session: Session) {
    if let tok = session.matchedToken {
      _ = clearSessionTokenMatchingLocked(tok)
    }
    if let tok = session.matchedPreApprovedToken {
      _ = clearPreApprovedBeginTokenMatchingLocked(tok)
    }
  }

  public var activeOffers: [PeerOffer] { lock.withLock { sessions.values.map(\.offer) } }

  /// Receiver-side cancel: further requests of the session get `410 Gone`.
  public func cancel(sessionId: String) {
    let s: Session? = lock.withLock {
      cancelledIds.append(sessionId)
      if cancelledIds.count > 64 { cancelledIds.removeFirst() }
      let s = sessions.removeValue(forKey: sessionId)
      s?.cancelled = true
      if let s = s {
        clearMatchedTokensLocked(for: s)
      }
      return s
    }
    if let s = s {
      DiagnosticLog.shared.log(
        "PEER",
        "PeerReceiver.cancel session=\(sessionId) filesDone=\(s.filesDone) bytesDone=\(s.bytesDone)"
      )
      eventSink?(
        .sessionEnded(sessionId: sessionId, ok: false, files: s.filesDone, bytes: s.bytesDone))
    }
  }

  public func cancelAll() {
    lock.withLock {
      sessionToken = nil
      preApprovedBeginToken = nil
    }
    let ids = lock.withLock { Array(sessions.keys) }
    ids.forEach { cancel(sessionId: $0) }
  }

  private func emit(_ e: PeerReceiveEvent) { eventSink?(e) }

  public func handle(_ req: HttpRequest, body: HttpRequestBody, context: PeerReceiveContext)
    async throws -> HttpResponse
  {
    let m = req.method == "HEAD" ? "GET" : req.method
    switch (m, req.path) {
    case ("GET", "/api/peer/info"): return info(context)
    case ("POST", "/api/peer/announce"): return try await announce(req, body: body)
    case ("POST", "/api/peer/begin"): return try await begin(req, body: body, context: context)
    case ("POST", "/api/peer/mkdir"): return try await mkdir(req, body: body, context: context)
    case ("POST", "/api/peer/send"): return try await send(req, body: body, context: context)
    case ("POST", "/api/peer/end"): return try await end(req, body: body, context: context)
    case (_, "/api/peer/info"), (_, "/api/peer/announce"), (_, "/api/peer/begin"),
      (_, "/api/peer/mkdir"), (_, "/api/peer/send"), (_, "/api/peer/end"):
      throw HttpRouteError(405, "Method not allowed", code: "method")
    default:
      throw HttpRouteError(404, "Unknown peer route", code: "not_found")
    }
  }

  public static func infoJSON(_ c: PeerReceiveContext) -> [String: Any] {
    [
      "app": PeerProtocol.appName, "proto": PeerProtocol.version, "id": c.deviceId,
      "name": PeerPathPolicy.sanitizeDisplayName(c.deviceName, maxLen: 64).isEmpty
        ? "Files" : PeerPathPolicy.sanitizeDisplayName(c.deviceName, maxLen: 64),
      "ver": PeerPathPolicy.sanitizeDisplayName(c.appVersion, maxLen: 16), "readOnly": c.readOnly,
      "port": Int(c.port), "os": "ios", "hotspot": c.isHotspot,
    ]
  }

  private func info(_ c: PeerReceiveContext) -> HttpResponse { .json(PeerReceiver.infoJSON(c)) }

  /// `POST /api/peer/announce` (spec §2.4). Fields come from query params (Android / iOS wire
  /// format) with a small JSON body (`{"id","name","port","os","tok","ip"}`) as fallback.
  /// - A matching armed single-use BLE token always admits (any LAN subnet) and is consumed.
  /// - Otherwise, with no `tok`, the open Personal Hotspot gate admits only clients inside an
  ///   active `bridge*` subnet, rate-limited (8 / 60 s, 16 distinct ids) → `429` beyond.
  /// - Everything else is `403 {"code":"token"}`.
  /// The announced IP is ALWAYS the socket peer address: a client-supplied `ip` is ignored so it
  /// can never steer follow-up `/api/peer/info` probes at a third party (SSRF).
  private func announce(_ req: HttpRequest, body: HttpRequestBody) async throws -> HttpResponse {
    var json: [String: Any] = [:]
    if let data = try? await body.readData(limit: 16 * 1024), !data.isEmpty,
      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    {
      json = obj
    }
    _ = await body.drain(limit: 16 * 1024)
    func field(_ key: String) -> String {
      if let q = req.query(key)?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
        return q
      }
      switch json[key] {
      case let s as String: return s.trimmingCharacters(in: .whitespacesAndNewlines)
      case let n as NSNumber: return n.stringValue
      default: return ""
      }
    }

    let provided = field("tok")
    let now = Date()
    let matched: Bool = lock.withLock {
      guard let armed = announceToken else { return false }
      if now >= armed.expiresAt {
        announceToken = nil
        return false
      }
      guard !provided.isEmpty, PeerToken.constantTimeEqual(provided, armed.value) else {
        return false
      }
      announceToken = nil  // single-use consumption
      return true
    }

    let clientIp = PeerReceiver.normalizedRemoteIPv4(req.remoteAddress) ?? req.remoteAddress
    let portInt = Int(field("port"))
    let id = PeerPathPolicy.sanitizeDisplayName(field("id"), maxLen: 128)
    var open = false
    if !matched {
      let live = liveOpenAnnounceSubnets?() ?? []
      let (enabled, subnets): (Bool, [HotspotSubnet]) = lock.withLock {
        (openAnnounceEnabled || !live.isEmpty, openAnnounceSubnets + live)
      }
      guard provided.isEmpty, enabled else {
        DiagnosticLog.shared.log(
          "PEER",
          "/api/peer/announce rejected(token) client=\(clientIp) tok=\(DiagnosticLogRedactor.tokenPrefix(provided)) openEnabled=\(enabled)"
        )
        throw HttpRouteError(403, "Invalid or expired session token", code: "token")
      }
      let inHotspot: Bool = {
        guard let ip = PeerReceiver.normalizedRemoteIPv4(req.remoteAddress) else { return false }
        return subnets.contains { $0.contains(ip) }
      }()
      guard inHotspot else {
        DiagnosticLog.shared.log(
          "PEER", "/api/peer/announce rejected(outside_hotspot) client=\(clientIp)")
        throw HttpRouteError(
          403, "Announce must come from this iPhone's Personal Hotspot network", code: "token")
      }
      guard let p = portInt, (1...65535).contains(p) else {
        throw HttpRouteError(400, "Invalid or missing 'port' parameter", code: "bad_port")
      }
      guard !id.isEmpty else {
        throw HttpRouteError(400, "Missing 'id' parameter", code: "missing")
      }
      let openNow = openAnnounceClock()
      let admitted: Bool = lock.withLock {
        let window = PeerReceiver.openAnnounceWindow
        openAcceptTimes.removeAll { openNow.timeIntervalSince($0) >= window }
        if openAcceptTimes.count >= PeerReceiver.openAnnounceMaxPerWindow { return false }
        if !openAnnounceIds.contains(id) {
          if openAnnounceIds.count >= PeerReceiver.openAnnounceMaxDistinctIds { return false }
          openAnnounceIds.append(id)
        }
        openAcceptTimes.append(openNow)
        return true
      }
      guard admitted else {
        DiagnosticLog.shared.log("PEER", "/api/peer/announce rate_limited(429) client=\(clientIp)")
        var r = HttpResponse.error(429, "Too many announces — retry later", code: "rate")
        r.headers["Retry-After"] = String(Int(PeerReceiver.openAnnounceWindow))
        return r
      }
      open = true
    }
    guard let port = portInt, (1...65535).contains(port) else {
      throw HttpRouteError(400, "Invalid or missing 'port' parameter", code: "bad_port")
    }
    guard !id.isEmpty else {
      throw HttpRouteError(400, "Missing 'id' parameter", code: "missing")
    }
    var name = PeerPathPolicy.sanitizeDisplayName(field("name"), maxLen: 64)
    if name.isEmpty { name = clientIp }
    let os = PeerPathPolicy.sanitizeDisplayName(field("os"), maxLen: 16).lowercased()
    let ann = PeerAnnouncement(
      ip: clientIp, port: UInt16(port), id: id, name: name, os: os.isEmpty ? "ios" : os,
      open: open)
    DiagnosticLog.shared.log(
      "PEER",
      "/api/peer/announce ok client=\(clientIp):\(port) id=\(id.prefix(8)) name=\(name) os=\(ann.os) open=\(open)"
    )
    emit(.announced(ann))
    onAnnounce?(ann)
    return .json(["ok": true, "ip": clientIp])
  }

  private func checkWritable(_ c: PeerReceiveContext) throws {
    if c.readOnly || fileSystem.isReadOnly {
      throw HttpRouteError(403, "Receiver is in read-only mode", code: "read_only")
    }
  }

  private func sweep(now: Date) {
    let idle = sessionIdleTimeout
    let expired: [Session] = lock.withLock {
      let dead = sessions.filter {
        $0.value.activeSends == 0 && now.timeIntervalSince($0.value.lastActive) > idle
      }
      for (k, s) in dead {
        sessions.removeValue(forKey: k)
        clearMatchedTokensLocked(for: s)
      }
      return Array(dead.values)
    }
    for s in expired {
      emit(
        .sessionEnded(
          sessionId: s.offer.sessionId, ok: false, files: s.filesDone, bytes: s.bytesDone))
    }
  }

  private func lookup(_ req: HttpRequest) throws -> Session {
    guard let id = req.query("session")?.trimmingCharacters(in: .whitespaces), !id.isEmpty else {
      throw HttpRouteError(400, "Missing 'session' parameter", code: "missing")
    }
    sweep(now: Date())
    return try lock.withLock { () throws -> Session in
      if cancelledIds.contains(id) {
        throw HttpRouteError(410, "Transfer rejected by receiver", code: "cancelled")
      }
      guard let s = sessions[id], !s.cancelled else {
        throw HttpRouteError(410, "Unknown or expired peer session", code: "expired")
      }
      s.lastActive = Date()
      return s
    }
  }

  private func freeSpace() async -> Int64? { await fileSystem.storageUsage()?.free }

  private func awaitApproval(
    _ handler: @escaping @Sendable (PeerOffer) async -> Bool, _ offer: PeerOffer
  )
    async -> Bool
  {
    let timeout = approvalTimeout
    return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
      let once = Once()
      Task {
        let ok = await handler(offer)
        if once.fire() { cont.resume(returning: ok) }
      }
      Task {
        try? await Task.sleep(nanoseconds: UInt64(max(0.05, timeout) * 1_000_000_000))
        if once.fire() { cont.resume(returning: false) }
      }
    }
  }

  private func begin(_ req: HttpRequest, body: HttpRequestBody, context: PeerReceiveContext)
    async throws -> HttpResponse
  {
    try checkWritable(context)
    _ = await body.drain(limit: 64 * 1024)
    let now = Date()
    sweep(now: now)

    // Token gate (240 s TTL):
    // - While locking `sessionToken` is armed, `tok` must match in constant time (403 otherwise).
    // - Otherwise, if non-locking `preApprovedBeginToken` is armed and `tok` matches in constant
    //   time, redundant consent is skipped while unrelated plain-LAN peers continue through normal
    //   Require Approval. Expired tokens auto-clear.
    let providedTok = (req.query("tok") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let tokenDecision:
      (
        rejected: Bool, preApproved: Bool, matchedSessionTok: String?,
        matchedPreApprovedTok: String?
      ) =
        lock.withLock {
          if let st = sessionToken {
            if now >= st.expiresAt {
              sessionToken = nil
            } else {
              guard !providedTok.isEmpty, PeerToken.constantTimeEqual(providedTok, st.value) else {
                return (true, false, nil, nil)
              }
              _ = clearPreApprovedBeginTokenMatchingLocked(st.value)
              return (false, st.preApproved, st.value, nil)
            }
          }
          if let pt = preApprovedBeginToken {
            if now >= pt.expiresAt {
              preApprovedBeginToken = nil
            } else if !providedTok.isEmpty, PeerToken.constantTimeEqual(providedTok, pt.value) {
              return (false, true, nil, pt.value)
            }
          }
          return (false, false, nil, nil)
        }
    if tokenDecision.rejected {
      DiagnosticLog.shared.log(
        "PEER",
        "/api/peer/begin rejected(token) remote=\(req.remoteAddress) tok=\(DiagnosticLogRedactor.tokenPrefix(providedTok))"
      )
      throw HttpRouteError(403, "Invalid or expired session token", code: "token")
    }

    let files = max(0, Int(req.query("files") ?? "") ?? 0)
    let bytes = max(0, Int64(req.query("bytes") ?? "") ?? 0)
    var device = PeerPathPolicy.sanitizeDisplayName(req.query("device") ?? "", maxLen: 64)
    if device.isEmpty { device = req.remoteAddress }
    let matchedSessionTok = tokenDecision.matchedSessionTok
    let matchedPreApprovedTok = tokenDecision.matchedPreApprovedTok
    let supersedeTok =
      tokenDecision.preApproved ? (matchedPreApprovedTok ?? matchedSessionTok) : nil
    let busy = lock.withLock {
      let activeCount: Int
      if let tok = supersedeTok {
        activeCount =
          sessions.values.filter { s in
            let sameSessionTok =
              s.matchedToken.map { PeerToken.constantTimeEqual($0, tok) } == true
            let samePreApprovedTok =
              s.matchedPreApprovedToken.map { PeerToken.constantTimeEqual($0, tok) } == true
            return
              !((sameSessionTok || samePreApprovedTok)
              && s.filesDone == 0 && s.bytesDone == 0 && s.activeSends == 0)
          }.count
      } else {
        activeCount = sessions.count
      }
      return activeCount >= maxSessions
    }
    if busy {
      DiagnosticLog.shared.log(
        "PEER", "/api/peer/begin rejected(busy) remote=\(req.remoteAddress) device=\(device)")
      throw HttpRouteError(503, "Too many concurrent peer transfer sessions", code: "busy")
    }
    if bytes > 0, let free = await freeSpace(), free - bytes < context.freeSpaceReserveBytes {
      DiagnosticLog.shared.log(
        "PEER",
        "/api/peer/begin rejected(no_space) remote=\(req.remoteAddress) need=\(bytes) free=\(free)")
      throw HttpRouteError(507, "Not enough free storage space", code: "no_space")
    }
    let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16)
    let offer = PeerOffer(
      sessionId: String(id), device: device, files: files, bytes: bytes,
      remoteAddress: req.remoteAddress)
    if !tokenDecision.preApproved, let handler = approvalHandler {
      DiagnosticLog.shared.log(
        "PEER",
        "/api/peer/begin prompting consent session=\(offer.sessionId) device=\(device) remote=\(req.remoteAddress) files=\(files) bytes=\(bytes)"
      )
      emit(.offered(offer))
      guard await awaitApproval(handler, offer) else {
        DiagnosticLog.shared.log(
          "PEER", "/api/peer/begin declined session=\(offer.sessionId) device=\(device)")
        emit(.declined(offer))
        throw HttpRouteError(403, "Transfer declined by receiver", code: "declined")
      }
    }
    let supersededIds: [String] = lock.withLock {
      var replaced: [String] = []
      if let tok = supersedeTok {
        for (oldId, existing) in sessions {
          let sameSessionTok =
            existing.matchedToken.map { PeerToken.constantTimeEqual($0, tok) } == true
          let samePreApprovedTok =
            existing.matchedPreApprovedToken.map { PeerToken.constantTimeEqual($0, tok) } == true
          if (sameSessionTok || samePreApprovedTok)
            && existing.filesDone == 0 && existing.bytesDone == 0 && existing.activeSends == 0
          {
            existing.cancelled = true
            replaced.append(oldId)
          }
        }
        for oldId in replaced {
          sessions.removeValue(forKey: oldId)
        }
      }
      sessions[offer.sessionId] = Session(
        offer: offer, matchedToken: matchedSessionTok,
        matchedPreApprovedToken: matchedPreApprovedTok)
      return replaced
    }
    if !supersededIds.isEmpty {
      DiagnosticLog.shared.log(
        "PEER",
        "/api/peer/begin superseded=[\(supersededIds.joined(separator: ","))] newSession=\(offer.sessionId)"
      )
    }
    for oldId in supersededIds {
      emit(.sessionSuperseded(sessionId: oldId))
    }
    DiagnosticLog.shared.log(
      "PEER",
      "/api/peer/begin ok session=\(offer.sessionId) device=\(device) remote=\(req.remoteAddress) files=\(files) bytes=\(bytes) preApproved=\(tokenDecision.preApproved) tok=\(DiagnosticLogRedactor.tokenPrefix(providedTok))"
    )
    emit(.sessionStarted(offer, matchedPreApprovedToken: matchedPreApprovedTok))
    return .json(["ok": true, "session": offer.sessionId])
  }

  private func relSegments(_ req: HttpRequest) throws -> [String] {
    guard let raw = req.query("path") else {
      throw HttpRouteError(400, "Missing 'path' query parameter", code: "missing")
    }
    guard let segs = PeerPathPolicy.validateRelPath(raw) else {
      throw HttpRouteError(403, "Invalid or traversal relative path", code: "traversal")
    }
    return segs
  }

  /// `mkdir -p <root>/<inbox>/<segments>`; returns the virtual path.
  private func ensureDirChain(_ segs: [String], context: PeerReceiveContext) async throws -> String
  {
    var all: [String] = []
    let inbox = context.inboxDir.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    if !inbox.isEmpty {
      guard let inboxSegs = PeerPathPolicy.validateRelPath(inbox) else {
        throw HttpRouteError(500, "Invalid inbox folder")
      }
      all += inboxSegs
    }
    all += segs
    let fs = fileSystem
    return try await fsGate.run {
      var cur = "/"
      for seg in all {
        cur = VfsPath.join(cur, seg)
        if let n = try? await fs.stat(cur) {
          if !n.isDirectory {
            throw HttpRouteError(409, "A file already exists at '\(seg)'", code: "exists")
          }
        } else {
          do {
            try await fs.createDirectory(cur)
          } catch VfsError.alreadyExists {
          }
        }
      }
      return cur
    }
  }

  static func parseMtime(_ raw: String?) -> Date? {
    guard let s = raw?.trimmingCharacters(in: .whitespaces), let ms = Int64(s) else { return nil }
    let maxAllowed = Date().addingTimeInterval(86_400).timeIntervalSince1970 * 1000
    guard ms >= 1, Double(ms) <= maxAllowed else { return nil }
    return Date(timeIntervalSince1970: Double(ms) / 1000)
  }

  private func mkdir(_ req: HttpRequest, body: HttpRequestBody, context: PeerReceiveContext)
    async throws -> HttpResponse
  {
    try checkWritable(context)
    let session = try lookup(req)
    lock.withLock {
      if let tok = session.matchedPreApprovedToken {
        _ = clearPreApprovedBeginTokenMatchingLocked(tok)
      }
    }
    let segs = try relSegments(req)
    _ = await body.drain(limit: 64 * 1024)
    let dir = try await ensureDirChain(segs, context: context)
    if let m = PeerReceiver.parseMtime(req.query("mtime")) {
      await fileSystem.setModified(dir, date: m)
    }
    return .json(["ok": true, "path": dir], status: 201)
  }

  private func send(_ req: HttpRequest, body: HttpRequestBody, context: PeerReceiveContext)
    async throws -> HttpResponse
  {
    // Every rejection happens before the body is read, i.e. before `100 Continue`.
    try checkWritable(context)
    let session = try lookup(req)
    guard req.headers["Content-Length"] != nil, case let length? = body.contentLength,
      body.framing != .chunked
    else { throw HttpRouteError(411, "Content-Length header is required", code: "length_required") }
    if let sizeStr = req.query("size")?.trimmingCharacters(in: .whitespaces), !sizeStr.isEmpty {
      guard let size = Int64(sizeStr) else {
        throw HttpRouteError(400, "Invalid size parameter", code: "bad_size")
      }
      if size != length {
        throw HttpRouteError(400, "size parameter does not match Content-Length", code: "bad_size")
      }
    }
    guard let conflict = PeerConflictPolicy.fromWire(req.query("conflict")) else {
      throw HttpRouteError(400, "Invalid conflict policy", code: "bad_conflict")
    }
    var segs = try relSegments(req)
    let leaf = segs.removeLast()
    if let free = await freeSpace(), free - length < context.freeSpaceReserveBytes {
      throw HttpRouteError(507, "Not enough free storage space", code: "no_space")
    }
    let dir = try await ensureDirChain(segs, context: context)
    let fs = fileSystem
    let desired = VfsPath.join(dir, leaf)
    if let existing = try? await fs.stat(desired) {
      if existing.isDirectory {
        throw HttpRouteError(409, "A folder named '\(leaf)' already exists", code: "exists")
      }
      if conflict == .skip {
        lock.withLock {
          if let tok = session.matchedPreApprovedToken {
            _ = clearPreApprovedBeginTokenMatchingLocked(tok)
          }
        }
        return .json(["ok": true, "name": leaf, "path": desired, "bytes": 0, "skipped": true])
      }
    }

    let sid = session.offer.sessionId
    let temp = VfsPath.join(dir, PeerPathPolicy.tempPartName(leaf, session8: String(sid.prefix(8))))
    if let stale = try? await fs.stat(temp) {
      if stale.isDirectory {
        throw HttpRouteError(409, "Temporary path collides with a folder", code: "exists")
      }
      try? await fs.delete(temp)
    }
    lock.withLock {
      session.activeSends += 1
      if let tok = session.matchedPreApprovedToken {
        _ = clearPreApprovedBeginTokenMatchingLocked(tok)
      }
    }
    defer {
      lock.withLock {
        session.activeSends -= 1
        session.lastActive = Date()
      }
    }
    let baseDone = lock.withLock { session.bytesDone }
    let filesDone = lock.withLock { session.filesDone }
    let rel = (segs + [leaf]).joined(separator: "/")
    let offer = session.offer
    DiagnosticLog.shared.log(
      "PEER",
      "/api/peer/send start session=\(sid) path=\(rel) bytes=\(length) conflict=\(conflict.rawValue)"
    )
    let progressState = PeerReceiverProgressBox()
    let counting = CountingReadStream(body) { [weak self, weak session] n in
      guard let self = self, let session = session else { return }
      let now = Date()
      let shouldEmit: Bool = self.lock.withLock {
        if session.cancelled { return false }
        let elapsed = now.timeIntervalSince(progressState.lastEmitTime)
        if elapsed >= 0.08 || n == length {
          session.lastActive = now
        }
        let emitNow =
          (n - progressState.lastEmitBytes >= 128 * 1024 && elapsed >= 0.08) || n == length
        if emitNow {
          progressState.lastEmitBytes = n
          progressState.lastEmitTime = now
          session.lastProgress = now
        }
        return emitNow
      }
      if shouldEmit {
        self.emit(
          .progress(
            PeerReceiveProgress(
              sessionId: sid, device: offer.device, filesDone: filesDone, totalFiles: offer.files,
              bytesDone: baseDone + n, totalBytes: offer.bytes, currentItem: rel)))
      }
    }
    var finalPath: String?
    do {
      try await fs.writeFile(
        temp, from: CancellableStream(counting, session: session, lock: lock),
        expectedSize: length, progress: nil)
      let cancelled = lock.withLock { session.cancelled }
      if cancelled { throw HttpRouteError(410, "Transfer rejected by receiver", code: "cancelled") }
      finalPath = try await fsGate.run { () -> String in
        var target = desired
        if let existing = try? await fs.stat(desired) {
          if existing.isDirectory {
            throw HttpRouteError(409, "A folder named '\(leaf)' already exists", code: "exists")
          }
          switch conflict {
          case .overwrite:
            try await fs.delete(desired)
          case .rename, .skip:
            let names = Set((try await fs.list(dir)).map { $0.name.lowercased() })
            target = VfsPath.join(dir, VfsPath.uniqueName(leaf) { names.contains($0.lowercased()) })
          }
        }
        try await fs.move(temp, to: target)
        return target
      }
    } catch {
      try? await fs.delete(temp)
      DiagnosticLog.shared.log(
        "PEER", "/api/peer/send error session=\(sid) path=\(rel) err=\(error.localizedDescription)")
      if (error as? VfsError) == .cancelled || error is CancellationError {
        throw HttpRouteError(410, "Transfer rejected by receiver", code: "cancelled")
      }
      throw error
    }
    let target = finalPath ?? desired
    if let m = PeerReceiver.parseMtime(req.query("mtime")) { await fs.setModified(target, date: m) }
    let (doneFiles, doneBytes) = lock.withLock { () -> (Int, Int64) in
      session.filesDone += 1
      session.bytesDone += length
      return (session.filesDone, session.bytesDone)
    }
    DiagnosticLog.shared.log(
      "PEER",
      "/api/peer/send done session=\(sid) path=\(target) bytes=\(length) progress=\(doneFiles)/\(offer.files)"
    )
    emit(.fileReceived(sessionId: sid, path: target, bytes: length))
    emit(
      .progress(
        PeerReceiveProgress(
          sessionId: sid, device: offer.device, filesDone: doneFiles, totalFiles: offer.files,
          bytesDone: doneBytes, totalBytes: offer.bytes, currentItem: rel)))
    return .json(
      [
        "ok": true, "name": VfsPath.name(target), "path": target, "bytes": length, "skipped": false,
      ],
      status: 201)
  }

  private func end(_ req: HttpRequest, body: HttpRequestBody, context: PeerReceiveContext)
    async throws -> HttpResponse
  {
    _ = await body.drain(limit: 64 * 1024)
    guard let id = req.query("session")?.trimmingCharacters(in: .whitespaces), !id.isEmpty else {
      throw HttpRouteError(400, "Missing 'session' parameter", code: "missing")
    }
    let okRaw = (req.query("ok") ?? "1").lowercased()
    let ok = okRaw != "0" && okRaw != "false"
    let s: Session? = try lock.withLock { () throws -> Session? in
      if cancelledIds.contains(id) {
        throw HttpRouteError(410, "Transfer rejected by receiver", code: "cancelled")
      }
      let removed = sessions.removeValue(forKey: id)
      if let removed = removed {
        clearMatchedTokensLocked(for: removed)
      }
      return removed
    }
    if let s = s {
      DiagnosticLog.shared.log(
        "PEER", "/api/peer/end session=\(id) ok=\(ok) files=\(s.filesDone) bytes=\(s.bytesDone)")
      emit(.sessionEnded(sessionId: id, ok: ok, files: s.filesDone, bytes: s.bytesDone))
    } else {
      DiagnosticLog.shared.log("PEER", "/api/peer/end unknown_session=\(id) ok=\(ok)")
    }
    return .json(["ok": true])
  }
}

/// Fails reads once the receiver cancelled the session (aborts an in-flight upload).
final class PeerReceiverProgressBox: @unchecked Sendable {
  var lastEmitTime = Date.distantPast
  var lastEmitBytes: Int64 = 0
}

final class CancellableStream: VfsReadStream, @unchecked Sendable {
  private let base: VfsReadStream
  private weak var session: PeerReceiver.Session?
  private let lock: NSLock
  init(_ base: VfsReadStream, session: PeerReceiver.Session, lock: NSLock) {
    self.base = base
    self.session = session
    self.lock = lock
  }
  private func isCancelled() -> Bool { lock.withLock { session?.cancelled ?? true } }
  func read(maxLength: Int) async throws -> Data {
    if isCancelled() { throw VfsError.cancelled }
    return try await base.read(maxLength: maxLength)
  }
  func close() async { await base.close() }
}

// MARK: - Minimal HTTP/1.1 client (ByteStream)

public struct PeerHttpResponse: Sendable {
  public var status: Int
  public var headers: HttpHeaders
  public var body: Data
  public var json: [String: Any] { JSONUtil.object(body) ?? [:] }
  public var errorMessage: String {
    (json["error"] as? String) ?? String(decoding: body.prefix(200), as: UTF8.self)
  }
}

/// Keep-alive HTTP client over `ByteStream` with real `Expect: 100-continue` support (so
/// 403/409/410/411/507 arrive before the body is streamed) and Bonjour/AWDL endpoint support.
public final class PeerHttpClient: @unchecked Sendable {
  public let host: String
  public let port: UInt16
  public let serviceEndpoint: NWEndpoint?
  public let includePeerToPeer: Bool
  public var connectTimeout: TimeInterval
  private let lock = NSLock()
  private var stream: ByteStream?
  private var input: HttpInput?
  private var closed = false
  private var _resolvedIPv4Host: String?
  private var _resolvedPort: UInt16?

  public init(
    host: String, port: UInt16, includePeerToPeer: Bool = false, connectTimeout: TimeInterval = 8
  ) {
    self.host = host
    self.port = port
    self.serviceEndpoint = nil
    self.includePeerToPeer = includePeerToPeer
    self.connectTimeout = connectTimeout
  }

  public init(
    endpoint: NWEndpoint, port: UInt16 = 0, includePeerToPeer: Bool = true,
    connectTimeout: TimeInterval = 8
  ) {
    self.host = ""
    self.port = port
    self.serviceEndpoint = endpoint
    self.includePeerToPeer = includePeerToPeer
    self.connectTimeout = connectTimeout
  }

  public convenience init(peer: PeerInfo, connectTimeout: TimeInterval = 8) {
    if !peer.host.isEmpty && peer.port > 0 {
      self.init(
        host: peer.host, port: peer.port,
        includePeerToPeer: peer.source == .p2p || peer.bonjourServiceName != nil,
        connectTimeout: connectTimeout)
    } else if let ep = peer.bonjourEndpoint {
      self.init(
        endpoint: ep, port: peer.port, includePeerToPeer: true, connectTimeout: connectTimeout)
    } else {
      self.init(host: peer.host, port: peer.port, connectTimeout: connectTimeout)
    }
  }

  public var resolvedIPv4Host: String? { lock.withLock { _resolvedIPv4Host } }
  public var resolvedPort: UInt16? { lock.withLock { _resolvedPort } }

  private var hostHeader: String {
    if host.isEmpty {
      let effectivePort = resolvedPort ?? (port > 0 ? port : PeerProtocol.defaultHttpPort)
      return "localhost:\(effectivePort)"
    }
    let h = host.contains(":") ? "[\(host)]" : host
    return "\(h):\(port)"
  }

  private func current() -> (ByteStream, HttpInput)? {
    lock.withLock {
      if let s = stream, let i = input { return (s, i) }
      return nil
    }
  }

  private func connection() async throws -> (ByteStream, HttpInput, reused: Bool) {
    if lock.withLock({ closed }) { throw PeerTransferError.cancelled }
    if case (let s, let i)? = current() { return (s, i, true) }
    let s: ByteStream
    if host.isEmpty, let ep = serviceEndpoint {
      s = try await ByteStream.connect(
        endpoint: ep, includePeerToPeer: includePeerToPeer, timeoutSeconds: connectTimeout)
    } else {
      s = try await ByteStream.connect(
        host: host, port: port, includePeerToPeer: includePeerToPeer, timeout: connectTimeout)
    }
    var ipv4: String?
    var rport: UInt16?
    if let remote = s.connection.currentPath?.remoteEndpoint, case .hostPort(let h, let p) = remote
    {
      let plain = h.plainString
      if NetworkInterfaces.ipv4ToUInt32(plain) != nil { ipv4 = plain }
      if p.rawValue > 0 { rport = p.rawValue }
    }
    let i = HttpInput(source: { max in try await s.read(max: max) })
    let wasClosed: Bool = lock.withLock {
      if closed { return true }
      stream = s
      input = i
      if let ipv4 = ipv4 { _resolvedIPv4Host = ipv4 }
      if let rport = rport { _resolvedPort = rport }
      return false
    }
    if wasClosed {
      s.close()
      throw PeerTransferError.cancelled
    }
    return (s, i, false)
  }

  private func drop() {
    let s: ByteStream? = lock.withLock {
      let s = stream
      stream = nil
      input = nil
      return s
    }
    s?.close()
  }

  /// Closes the connection; in-flight reads/writes fail and later calls throw `.cancelled`.
  public func close() {
    lock.withLock { closed = true }
    drop()
  }

  private static func readResponseHead(_ input: HttpInput) async throws -> (Int, HttpHeaders) {
    guard let statusLine = try await input.readLine(limit: 8192) else { throw HttpError.closed }
    let parts = statusLine.split(separator: " ", maxSplits: 2)
    guard parts.count >= 2, parts[0].hasPrefix("HTTP/1."), let status = Int(parts[1]) else {
      throw PeerTransferError.network("Malformed response: \(statusLine.prefix(80))")
    }
    var headers = HttpHeaders()
    var count = 0
    while let line = try await input.readLine(limit: 8192), !line.isEmpty {
      count += 1
      if count > 100 { throw HttpError.headerTooLarge }
      if let c = line.firstIndex(of: ":") {
        headers.add(
          String(line[..<c]), line[line.index(after: c)...].trimmingCharacters(in: .whitespaces))
      }
    }
    return (status, headers)
  }

  private static func readResponseBody(
    _ input: HttpInput, status: Int, headers: HttpHeaders, method: String
  ) async throws -> (Data, closeDelimited: Bool) {
    if method == "HEAD" || status == 204 || status == 304 || (100..<200).contains(status) {
      return (Data(), false)
    }
    if headers.tokens("Transfer-Encoding").last == "chunked" {
      let b = HttpRequestBody(framing: .chunked, input: input)
      return (try await b.readData(limit: 8 * 1024 * 1024), false)
    }
    if let cl = headers["Content-Length"].flatMap({ Int64($0.trimmingCharacters(in: .whitespaces)) }
    ) {
      let b = HttpRequestBody(framing: cl > 0 ? .length(cl) : .none, input: input)
      return (try await b.readData(limit: 8 * 1024 * 1024), false)
    }
    var out = Data()
    while true {
      let d = try await input.read(max: 64 * 1024)
      if d.isEmpty { break }
      out.append(d)
      if out.count > 8 * 1024 * 1024 { throw HttpError.payloadTooLarge }
    }
    return (out, true)
  }

  /// Sends one request. `body` is a factory so a stale keep-alive connection can be retried.
  public func request(
    _ method: String, _ target: String, headers extra: HttpHeaders = [:],
    body: (@Sendable () async throws -> VfsReadStream)? = nil, length: Int64 = 0,
    expectContinue: Bool = false, readTimeout: TimeInterval = 60,
    progress: (@Sendable (Int64) -> Void)? = nil
  ) async throws -> PeerHttpResponse {
    var attempt = 0
    while true {
      attempt += 1
      let (s, input, reused) = try await connection()
      s.readTimeout = readTimeout
      var gotResponseBytes = false
      do {
        var head = "\(method) \(target) HTTP/1.1\r\nHost: \(hostHeader)\r\n"
        head += "User-Agent: MiniFile-iOS/\(PeerProtocol.version)\r\nAccept: application/json\r\n"
        head += "Connection: keep-alive\r\n"
        for f in extra { head += "\(f.name): \(f.value)\r\n" }
        if body != nil || method == "POST" || method == "PUT" {
          head += "Content-Length: \(body == nil ? 0 : length)\r\n"
        }
        let useContinue = expectContinue && body != nil && length > 0
        if useContinue { head += "Expect: 100-continue\r\n" }
        head += "\r\n"
        try await s.write(Data(head.utf8))

        var sentBody = body == nil || length == 0
        var final: (Int, HttpHeaders)?
        if useContinue {
          let (st, h) = try await PeerHttpClient.readResponseHead(input)
          gotResponseBytes = true
          if st != 100 { final = (st, h) }  // early final status: body never sent
        }
        if final == nil, let make = body, length > 0 {
          let src = try await make()
          let counting = CountingReadStream(src, onProgress: progress)
          var left = length
          do {
            while left > 0 {
              try Task.checkCancellation()
              let d = try await counting.read(maxLength: Int(min(left, 256 * 1024)))
              if d.isEmpty { throw PeerTransferError.network("Source ended early") }
              try await s.write(d)
              left -= Int64(d.count)
            }
          } catch {
            await counting.close()
            throw error
          }
          await counting.close()
          sentBody = true
        }
        var status: Int
        var headers: HttpHeaders
        if let f = final {
          (status, headers) = f
        } else {
          (status, headers) = try await PeerHttpClient.readResponseHead(input)
        }
        gotResponseBytes = true
        while (100..<200).contains(status) && status != 101 {
          (status, headers) = try await PeerHttpClient.readResponseHead(input)
        }
        let (data, closeDelimited) = try await PeerHttpClient.readResponseBody(
          input, status: status, headers: headers, method: method)
        if closeDelimited || !sentBody || headers.tokens("Connection").contains("close") {
          drop()
        }
        return PeerHttpResponse(status: status, headers: headers, body: data)
      } catch {
        drop()
        if lock.withLock({ closed }) { throw PeerTransferError.cancelled }
        if error is CancellationError { throw PeerTransferError.cancelled }
        // A reused keep-alive socket may have been closed by the server: retry once.
        if reused && !gotResponseBytes && attempt == 1 { continue }
        if let e = error as? PeerTransferError { throw e }
        throw PeerTransferError.network(error.localizedDescription)
      }
    }
  }
}

// MARK: - Sender

public enum PeerTransferError: Error, LocalizedError, Equatable {
  case declined(String)
  case disabled(String)
  case tokenRejected(String)
  case readOnly(String)
  case insufficientSpace(String)
  /// Receiver cancelled / session expired (410).
  case rejected(String)
  case busy(String)
  case http(Int, String)
  case network(String)
  case invalidPeer(String)
  case invalidAddress(String)
  case cancelled

  public var errorDescription: String? {
    switch self {
    case .declined(let n): return "\(n) declined the transfer"
    case .disabled(let n): return "\(n) has peer receiving off"
    case .tokenRejected: return "Session expired — reconnect"
    case .readOnly(let n): return "\(n) is read-only"
    case .insufficientSpace(let n): return "Not enough space on \(n)"
    case .rejected(let n): return "Rejected by \(n)"
    case .busy(let n): return "\(n) is busy with other transfers"
    case .http(let s, let m): return "HTTP \(s): \(m)"
    case .network(let m): return "Network error: \(m)"
    case .invalidPeer(let m): return "Not a MiniFile device: \(m)"
    case .invalidAddress(let m): return "Invalid address: \(m)"
    case .cancelled: return "Cancelled"
    }
  }
}

public struct PeerSendItem: Sendable {
  /// Relative path on the receiver (below its `Received/` folder).
  public var relPath: String
  public var size: Int64
  public var modified: Date?
  public var isDirectory: Bool
  public var open: (@Sendable () async throws -> VfsReadStream)?

  public init(
    relPath: String, size: Int64 = 0, modified: Date? = nil, isDirectory: Bool = false,
    open: (@Sendable () async throws -> VfsReadStream)? = nil
  ) {
    self.relPath = relPath
    self.size = size
    self.modified = modified
    self.isDirectory = isDirectory
    self.open = open
  }

  public static func data(_ relPath: String, _ data: Data, modified: Date? = nil) -> PeerSendItem {
    PeerSendItem(
      relPath: relPath, size: Int64(data.count), modified: modified,
      open: { DataReadStream(data) })
  }
}

public struct PeerSendProgress: Sendable, Equatable {
  public var filesDone: Int
  public var totalFiles: Int
  public var bytesDone: Int64
  public var totalBytes: Int64
  public var currentItem: String
  public var fraction: Double {
    totalBytes > 0
      ? min(1, Double(bytesDone) / Double(totalBytes))
      : (totalFiles > 0 ? Double(filesDone) / Double(totalFiles) : 0)
  }

  public init(
    filesDone: Int, totalFiles: Int, bytesDone: Int64, totalBytes: Int64, currentItem: String
  ) {
    self.filesDone = filesDone
    self.totalFiles = totalFiles
    self.bytesDone = bytesDone
    self.totalBytes = totalBytes
    self.currentItem = currentItem
  }
}

public struct PeerSendFailure: Sendable, Equatable {
  public var relPath: String
  public var message: String
}

public struct PeerSendResult: Sendable, Equatable {
  public var files = 0
  public var dirs = 0
  public var bytes: Int64 = 0
  public var skipped = 0
  public var failures: [PeerSendFailure] = []
  public var cancelled = false
}

/// Client side of the begin → mkdir/send… → end sequence.
public final class PeerSender: @unchecked Sendable {
  public let host: String
  public let port: UInt16
  public let serviceEndpoint: NWEndpoint?
  public let includePeerToPeer: Bool
  public let deviceName: String
  public let peerName: String
  public var linkToken: String?
  private let client: PeerHttpClient
  private let lock = NSLock()
  private var cancelled = false

  public init(
    host: String, port: UInt16, deviceName: String, peerName: String? = nil,
    linkToken: String? = nil, serviceEndpoint: NWEndpoint? = nil, includePeerToPeer: Bool = false
  ) {
    self.host = host
    self.port = port
    self.serviceEndpoint = serviceEndpoint
    self.includePeerToPeer = includePeerToPeer
    self.deviceName = deviceName
    self.peerName = peerName ?? (host.isEmpty ? "Nearby" : host)
    self.linkToken = linkToken
    if host.isEmpty, let ep = serviceEndpoint {
      self.client = PeerHttpClient(endpoint: ep, port: port, includePeerToPeer: true)
    } else {
      self.client = PeerHttpClient(host: host, port: port, includePeerToPeer: includePeerToPeer)
    }
  }

  public convenience init(peer: PeerInfo, deviceName: String, linkToken: String? = nil) {
    self.init(
      host: peer.host, port: peer.port, deviceName: deviceName, peerName: peer.name,
      linkToken: linkToken ?? peer.linkToken, serviceEndpoint: peer.bonjourEndpoint,
      includePeerToPeer: peer.source == .p2p || peer.bonjourServiceName != nil)
  }

  public var isCancelled: Bool { lock.withLock { cancelled } }

  /// Aborts the transfer; `send` finishes with `cancelled = true` after notifying the peer.
  public func cancel() {
    lock.withLock { cancelled = true }
    client.close()
  }

  static func q(_ s: String) -> String { HttpPercent.encodeComponent(s) }

  /// Announces this receiver's HTTP server to an Android LOHS sender (`POST /api/peer/announce`).
  @discardableResult
  public static func announce(
    toHost host: String, port: UInt16, token: String, ownPort: UInt16, id: String, name: String,
    os: String = "ios", timeout: TimeInterval = 4
  ) async throws -> String {
    let c = PeerHttpClient(host: host, port: port, connectTimeout: timeout)
    defer { c.close() }
    let cleanName = PeerPathPolicy.sanitizeDisplayName(name, maxLen: 64)
    let target =
      "/api/peer/announce?tok=\(q(token))&port=\(ownPort)&id=\(q(id))&name=\(q(cleanName))&os=\(q(os))"
    DiagnosticLog.shared.log(
      "PEER",
      "PeerSender.announce -> \(host):\(port) ownPort=\(ownPort) tok=\(DiagnosticLogRedactor.tokenPrefix(token))"
    )
    do {
      let r = try await withTaskCancellationHandler {
        try await c.request("POST", target, readTimeout: timeout)
      } onCancel: {
        c.close()
      }
      if r.status == 200 {
        let ip = (r.json["ip"] as? String) ?? ""
        DiagnosticLog.shared.log(
          "PEER", "PeerSender.announce ok <- \(host):\(port) ip=\(ip)")
        return ip
      }
      DiagnosticLog.shared.log(
        "PEER",
        "PeerSender.announce failed <- \(host):\(port) status=\(r.status) err=\(r.errorMessage)")
      if r.status == 403 && (r.json["code"] as? String) == "token" {
        throw PeerTransferError.tokenRejected(host)
      }
      throw PeerTransferError.http(r.status, r.errorMessage)
    } catch {
      if Task.isCancelled || error is CancellationError {
        DiagnosticLog.shared.log("PEER", "PeerSender.announce cancelled -> \(host):\(port)")
        throw CancellationError()
      }
      DiagnosticLog.shared.log(
        "PEER",
        "PeerSender.announce error -> \(host):\(port) err=\(error.localizedDescription)")
      throw error
    }
  }

  private func mapFatal(_ r: PeerHttpResponse) -> PeerTransferError {
    let code = r.json["code"] as? String
    switch r.status {
    case 403:
      if code == "read_only" || r.errorMessage.lowercased().contains("read-only") {
        return .readOnly(peerName)
      }
      if code == "declined" || r.errorMessage.lowercased().contains("declin") {
        return .declined(peerName)
      }
      if code == "disabled" {
        return .disabled(peerName)
      }
      if code == "token" {
        return .tokenRejected(peerName)
      }
      return .http(403, r.errorMessage)
    case 410: return .rejected(peerName)
    case 503: return .busy(peerName)
    case 507: return .insufficientSpace(peerName)
    default: return .http(r.status, r.errorMessage)
    }
  }

  /// Best-effort `end?ok=0` on a fresh connection (the main one may be cancelled).
  private func abort(session: String) async {
    let c: PeerHttpClient
    if host.isEmpty, let ep = serviceEndpoint {
      c = PeerHttpClient(endpoint: ep, port: port, includePeerToPeer: true, connectTimeout: 3)
    } else {
      c = PeerHttpClient(
        host: host, port: port, includePeerToPeer: includePeerToPeer, connectTimeout: 3)
    }
    _ = try? await c.request(
      "POST", "/api/peer/end?session=\(PeerSender.q(session))&ok=0", readTimeout: 5)
    c.close()
  }

  public func send(
    _ items: [PeerSendItem], conflict: PeerConflictPolicy = .rename,
    progress: (@Sendable (PeerSendProgress) -> Void)? = nil
  ) async throws -> PeerSendResult {
    try await withTaskCancellationHandler {
      try await run(items, conflict: conflict, progress: progress)
    } onCancel: {
      self.cancel()
    }
  }

  private func run(
    _ items: [PeerSendItem], conflict: PeerConflictPolicy,
    progress: (@Sendable (PeerSendProgress) -> Void)?
  ) async throws -> PeerSendResult {
    var result = PeerSendResult()
    let files = items.filter { !$0.isDirectory }
    let totalFiles = files.count
    let totalBytes = files.reduce(Int64(0)) { $0 + max(0, $1.size) }
    if items.isEmpty { return result }
    for it in items where PeerPathPolicy.validateRelPath(it.relPath) == nil {
      throw PeerTransferError.invalidAddress("Unsafe relative path: \(it.relPath)")
    }
    if isCancelled { throw PeerTransferError.cancelled }

    let device = PeerPathPolicy.sanitizeDisplayName(deviceName, maxLen: 64)
    var beginPath =
      "/api/peer/begin?files=\(totalFiles)&bytes=\(totalBytes)&device=\(PeerSender.q(device))"
    if let tok = linkToken?.trimmingCharacters(in: .whitespacesAndNewlines), !tok.isEmpty {
      beginPath += "&tok=\(PeerSender.q(tok))"
    }
    let destLabel = host.isEmpty ? "bonjour(\(peerName))" : "\(host):\(port)"
    DiagnosticLog.shared.log(
      "PEER",
      "PeerSender.begin -> \(destLabel) files=\(totalFiles) bytes=\(totalBytes) tok=\(DiagnosticLogRedactor.tokenPrefix(linkToken))"
    )
    let begin: PeerHttpResponse
    do {
      begin = try await client.request("POST", beginPath, readTimeout: 150)
    } catch PeerTransferError.cancelled {
      DiagnosticLog.shared.log("PEER", "PeerSender.begin cancelled -> \(destLabel)")
      return PeerSendResult(cancelled: true)
    }
    guard begin.status == 200, let session = begin.json["session"] as? String, !session.isEmpty
    else {
      DiagnosticLog.shared.log(
        "PEER",
        "PeerSender.begin rejected -> \(destLabel) status=\(begin.status) err=\(begin.errorMessage)"
      )
      client.close()
      throw mapFatal(begin)
    }
    DiagnosticLog.shared.log("PEER", "PeerSender.begin ok -> \(destLabel) session=\(session)")

    var bytesDone: Int64 = 0
    var filesDone = 0
    progress?(
      PeerSendProgress(
        filesDone: 0, totalFiles: totalFiles, bytesDone: 0, totalBytes: totalBytes, currentItem: "")
    )
    do {
      for item in items {
        if isCancelled { throw PeerTransferError.cancelled }
        var target = "?session=\(PeerSender.q(session))&path=\(PeerSender.q(item.relPath))"
        if let m = item.modified { target += "&mtime=\(m.httpEpochMillis)" }
        if item.isDirectory {
          let r = try await client.request("POST", "/api/peer/mkdir" + target)
          switch r.status {
          case 200, 201: result.dirs += 1
          case 403, 410, 503, 507: throw mapFatal(r)
          default:
            result.failures.append(PeerSendFailure(relPath: item.relPath, message: r.errorMessage))
          }
          continue
        }
        guard var open = item.open else {
          result.failures.append(PeerSendFailure(relPath: item.relPath, message: "No data source"))
          continue
        }
        // Unknown size (e.g. Drive Workspace export): stage to a temp file to learn the
        // exact Content-Length the receiver requires.
        var size = item.size
        var staged: URL?
        if size < 0 {
          do {
            let (url, n) = try await PeerSender.stageToTempFile(open)
            staged = url
            size = n
            open = { try FileReadStream(url: url) }
          } catch {
            if isCancelled || error is CancellationError { throw PeerTransferError.cancelled }
            result.failures.append(
              PeerSendFailure(relPath: item.relPath, message: error.localizedDescription))
            continue
          }
        }
        defer { if let u = staged { try? FileManager.default.removeItem(at: u) } }
        if item.modified == nil { target += "&mtime=0" }
        target += "&size=\(size)&conflict=\(conflict.rawValue)"
        let base = bytesDone
        let fd = filesDone
        let rel = item.relPath
        let throttle = PeerProgressThrottle()
        let r = try await client.request(
          "POST", "/api/peer/send" + target,
          headers: ["Content-Type": "application/octet-stream"], body: open, length: size,
          expectContinue: true, readTimeout: 120,
          progress: { n in
            guard throttle.shouldEmit(bytes: n, total: size) else { return }
            progress?(
              PeerSendProgress(
                filesDone: fd, totalFiles: totalFiles, bytesDone: base + n, totalBytes: totalBytes,
                currentItem: rel))
          })
        switch r.status {
        case 200, 201:
          if (r.json["skipped"] as? Bool) == true {
            result.skipped += 1
          } else {
            result.files += 1
            result.bytes += size
          }
        case 403, 410, 503, 507: throw mapFatal(r)
        default:
          result.failures.append(PeerSendFailure(relPath: item.relPath, message: r.errorMessage))
        }
        filesDone += 1
        bytesDone += max(0, size)
        progress?(
          PeerSendProgress(
            filesDone: filesDone, totalFiles: totalFiles, bytesDone: bytesDone,
            totalBytes: totalBytes, currentItem: item.relPath))
      }
    } catch {
      DiagnosticLog.shared.log(
        "PEER",
        "PeerSender.abort -> \(destLabel) session=\(session) err=\(error.localizedDescription)")
      client.close()
      await abort(session: session)
      if case PeerTransferError.cancelled = error {
        result.cancelled = true
        return result
      }
      if isCancelled {
        result.cancelled = true
        return result
      }
      throw error
    }
    let endResp = try? await client.request(
      "POST", "/api/peer/end?session=\(PeerSender.q(session))&ok=1", readTimeout: 15)
    client.close()
    DiagnosticLog.shared.log(
      "PEER",
      "PeerSender.end -> \(destLabel) session=\(session) status=\(endResp?.status ?? 0) files=\(result.files) bytes=\(result.bytes) skipped=\(result.skipped) failures=\(result.failures.count)"
    )
    if let e = endResp, e.status == 410 { throw PeerTransferError.rejected(peerName) }
    return result
  }

  /// Copies a source of unknown length into a private temp file; returns its URL and size.
  static func stageToTempFile(_ open: @Sendable () async throws -> VfsReadStream) async throws
    -> (URL, Int64)
  {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("minifile-peer-\(UUID().uuidString).tmp")
    guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
      throw VfsError.io("Cannot create temporary file")
    }
    var total: Int64 = 0
    do {
      let handle = try FileHandle(forWritingTo: url)
      defer { try? handle.close() }
      let src = try await open()
      do {
        while true {
          try Task.checkCancellation()
          let d = try await src.read(maxLength: 256 * 1024)
          if d.isEmpty { break }
          try autoreleasepool { try handle.write(contentsOf: d) }
          total += Int64(d.count)
        }
      } catch {
        await src.close()
        throw error
      }
      await src.close()
    } catch {
      try? FileManager.default.removeItem(at: url)
      throw error
    }
    return (url, total)
  }

  /// Unknown-size files (`size < 0`) keep `size = -1` and are staged to a temp file by `send`.
  /// Expands VFS paths (files and folders, recursively) into send items. Folder contents
  /// keep the folder name as the top-level relative component; dirs precede their children.
  public static func collectItems(
    fs: VirtualFileSystem, paths: [String], includeHidden: Bool = false
  )
    async throws -> [PeerSendItem]
  {
    var out: [PeerSendItem] = []
    var seen = Set<String>()
    for raw in paths {
      let path = VfsPath.normalize(raw)
      let node = try await fs.stat(path)
      let top = VfsPath.isRoot(path) ? "" : node.name
      func add(_ rel: String, _ n: VfsNode) {
        guard !rel.isEmpty, seen.insert(rel).inserted else { return }
        if n.isDirectory {
          out.append(PeerSendItem(relPath: rel, modified: n.modified, isDirectory: true))
        } else {
          let p = n.path
          out.append(
            PeerSendItem(
              relPath: rel, size: n.size, modified: n.modified,
              open: { try await fs.openRead(p, offset: 0) }))
        }
      }
      add(top, node)
      if node.isDirectory {
        for child in try await fs.walk(path) {
          guard let r = VfsPath.relative(child.path, to: path), !r.isEmpty else { continue }
          if !includeHidden && r.split(separator: "/").contains(where: { $0.hasPrefix(".") }) {
            continue
          }
          add(top.isEmpty ? r : top + "/" + r, child)
        }
      }
    }
    return out
  }
}

// MARK: - Beacon codec (UDP discovery, Android-compatible)

public enum PeerPacket: Equatable, Sendable {
  case query(senderId: String)
  case beacon(PeerInfo)
}

public enum PeerBeaconCodec {
  static func jsonData(_ obj: [String: Any]) -> Data {
    (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
  }

  /// `MFP1{"t":"beacon",...}` ≤ 512 bytes (name is shortened when needed).
  public static func encodeBeacon(
    id: String, name: String, port: UInt16, version: String, readOnly: Bool,
    proto: Int = PeerProtocol.version
  ) -> Data {
    let cleanId = String(id.prefix(128))
    var ver = PeerPathPolicy.sanitizeDisplayName(version, maxLen: 16)
    if ver.isEmpty { ver = "1.0" }
    var limit = 64
    while true {
      let obj: [String: Any] = [
        "t": "beacon", "id": cleanId,
        "name": PeerPathPolicy.sanitizeDisplayName(name, maxLen: limit),
        "port": Int(port), "ver": ver, "ro": readOnly, "proto": proto,
      ]
      var packet = Data(PeerProtocol.beaconMagic.utf8)
      packet.append(jsonData(obj))
      if packet.count <= PeerProtocol.maxDatagramBytes || limit <= 1 { return packet }
      limit /= 2
    }
  }

  public static func encodeQuery(id: String, name: String) -> Data {
    var packet = Data(PeerProtocol.beaconMagic.utf8)
    packet.append(
      jsonData([
        "t": "query", "id": String(id.prefix(128)),
        "name": PeerPathPolicy.sanitizeDisplayName(name, maxLen: 32),
      ]))
    return packet
  }

  /// Decodes a datagram. The peer host is always the datagram source, never the payload.
  public static func decode(
    _ data: Data, sourceHost: String, selfId: String? = nil, now: Date = Date()
  ) -> PeerPacket? {
    let magic = Array(PeerProtocol.beaconMagic.utf8)
    guard data.count >= magic.count + 2, data.count <= PeerProtocol.maxDatagramBytes,
      Array(data.prefix(magic.count)) == magic
    else { return nil }
    guard let obj = JSONUtil.object(Data(data.dropFirst(magic.count))) else { return nil }
    guard let id = (obj["id"] as? String)?.trimmingCharacters(in: .whitespaces), !id.isEmpty,
      id.count <= 128
    else { return nil }
    if let s = selfId, s == id { return nil }
    switch obj["t"] as? String {
    case "query":
      return .query(senderId: id)
    case "beacon":
      guard let port = (obj["port"] as? NSNumber)?.intValue, (1...65535).contains(port) else {
        return nil
      }
      let proto = (obj["proto"] as? NSNumber)?.intValue ?? PeerProtocol.version
      guard proto >= 1 && proto <= PeerProtocol.version else { return nil }
      var host = sourceHost
      if let pct = host.firstIndex(of: "%") { host = String(host[..<pct]) }
      guard !host.isEmpty else { return nil }
      var name = PeerPathPolicy.sanitizeDisplayName(obj["name"] as? String ?? "", maxLen: 64)
      if name.isEmpty { name = host }
      var ver = PeerPathPolicy.sanitizeDisplayName(obj["ver"] as? String ?? "", maxLen: 16)
      if ver.isEmpty { ver = "1.0" }
      let ro = (obj["ro"] as? Bool) ?? false
      return .beacon(
        PeerInfo(
          id: id, name: name, host: host, port: UInt16(port), version: ver, readOnly: ro,
          proto: proto, source: .beacon, lastSeen: now))
    default:
      return nil
    }
  }
}

// MARK: - Endpoint parser

public enum PeerEndpointParser {
  public struct Endpoint: Equatable, Sendable {
    public var host: String
    public var port: UInt16
    public init(host: String, port: UInt16) {
      self.host = host
      self.port = port
    }
    public var endpoint: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
  }

  /// Accepts `host`, `host:port`, `[v6]`, `[v6]:port`, bare IPv6, and `http://host[:port][/…]`.
  public static func parse(_ input: String, defaultPort: UInt16 = PeerProtocol.defaultHttpPort)
    throws -> Endpoint
  {
    var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !s.isEmpty else { throw PeerTransferError.invalidAddress("Enter a device IP address") }
    if let r = s.range(of: "://") {
      let scheme = s[..<r.lowerBound].lowercased()
      guard scheme == "http" || scheme == "https" else {
        throw PeerTransferError.invalidAddress(input)
      }
      s = String(s[r.upperBound...])
    }
    // Strip path / query / fragment and userinfo.
    if let cut = s.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
      s = String(s[..<cut])
    }
    if let at = s.lastIndex(of: "@") { s = String(s[s.index(after: at)...]) }
    var host: String
    var portStr: String?
    if s.hasPrefix("[") {
      guard let close = s.firstIndex(of: "]") else { throw PeerTransferError.invalidAddress(input) }
      host = String(s[s.index(after: s.startIndex)..<close])
      let rest = s[s.index(after: close)...]
      if !rest.isEmpty {
        guard rest.hasPrefix(":") else { throw PeerTransferError.invalidAddress(input) }
        portStr = String(rest.dropFirst())
      }
    } else {
      let colons = s.filter { $0 == ":" }.count
      if colons == 1 {
        let parts = s.split(separator: ":", omittingEmptySubsequences: false)
        host = String(parts[0])
        portStr = String(parts[1])
      } else {
        host = s  // hostname, IPv4, or bare IPv6 (2+ colons)
      }
    }
    if let pct = host.firstIndex(of: "%"), host.contains(":") {
      host = String(host[..<pct])  // drop IPv6 zone id
    }
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_:"))
    guard !host.isEmpty, host.count <= 253, host.unicodeScalars.allSatisfy({ allowed.contains($0) })
    else { throw PeerTransferError.invalidAddress(input) }
    if host.contains(":") && IPv6Address(host) == nil {
      throw PeerTransferError.invalidAddress(input)
    }
    var port = defaultPort
    if let p = portStr {
      guard let v = Int(p), (1...65535).contains(v) else {
        throw PeerTransferError.invalidAddress(input)
      }
      port = UInt16(v)
    }
    return Endpoint(host: host.lowercased(), port: port)
  }
}

// MARK: - Discovery

/// Finds peers via Bonjour (`_minifile._tcp`, advertised by `HttpFileServer` over LAN + AWDL P2P),
/// UDP MFP1 beacons + subnet-directed query bursts (Android interop), manual `host:port` probes,
/// and an optional /24 scan. `onChange` fires on an arbitrary queue — hop to the main actor in UI code.
public final class PeerDiscovery: @unchecked Sendable {
  public let selfId: String
  public var deviceName: String
  public var httpPort: UInt16
  public var appVersion: String
  public var readOnly: Bool
  /// True while `HttpFileServer` is running and accepting LAN/hotspot peer connections.
  public var isAdvertisingServer: Bool {
    get { lock.withLock { _isAdvertisingServer } }
    set { lock.withLock { _isAdvertisingServer = newValue } }
  }
  public var beaconTTL: TimeInterval = 8
  public var manualTTL: TimeInterval = 300

  private let lock = NSLock()
  private let queue = DispatchQueue(label: "minifile.peer.discovery")
  private var _isAdvertisingServer = false
  private var peersById: [String: PeerInfo] = [:]
  private var bonjourIds: [String: String] = [:]  // service name → peer id
  private var resolving = Set<String>()
  private var browser: NWBrowser?
  private var udpListener: NWListener?
  private var udpBroadcastConnections: [String: NWConnection] = [:]
  private var beaconTimer: DispatchSourceTimer?
  private var sweepTimer: DispatchSourceTimer?
  private var udpEnabled = false
  private var _onChange: (@Sendable ([PeerInfo]) -> Void)?

  public init(
    selfId: String, deviceName: String, httpPort: UInt16 = PeerProtocol.defaultHttpPort,
    appVersion: String = "1.0", readOnly: Bool = false
  ) {
    self.selfId = selfId
    self.deviceName = deviceName
    self.httpPort = httpPort
    self.appVersion = appVersion
    self.readOnly = readOnly
  }

  public var onChange: (@Sendable ([PeerInfo]) -> Void)? {
    get { lock.withLock { _onChange } }
    set { lock.withLock { _onChange = newValue } }
  }

  /// Current peers sorted by name.
  public var peers: [PeerInfo] {
    lock.withLock { peersById.values.sorted { VfsPath.naturalLess($0.name, $1.name) } }
  }

  private func publish() {
    let list = peers
    onChange?(list)
  }

  public func upsert(_ p: PeerInfo) {
    guard p.id != selfId else { return }
    lock.withLock {
      var merged = p
      if let old = peersById[p.id] {
        if old.source == .manual && p.source != .manual {
          merged.source = .manual  // keep manual entries sticky
        }
        // Preserve reachable IPv4 host if Bonjour/AWDL also fires with empty host.
        if merged.host.isEmpty && !old.host.isEmpty {
          merged.host = old.host
          merged.port = old.port > 0 ? old.port : merged.port
          if merged.source == .p2p { merged.source = old.source }
        }
        if merged.bonjourServiceName == nil { merged.bonjourServiceName = old.bonjourServiceName }
        if merged.bonjourDomain == nil { merged.bonjourDomain = old.bonjourDomain }
        if merged.platform == nil { merged.platform = old.platform }
      }
      peersById[p.id] = merged
    }
    publish()
  }

  public func remove(id: String) {
    _ = lock.withLock { peersById.removeValue(forKey: id) }
    publish()
  }

  public func start(browseBonjour: Bool = true, udpBeacons: Bool = true) {
    stop()
    if browseBonjour { startBrowser() }
    if udpBeacons {
      lock.withLock { udpEnabled = true }
      startUdp()
      startBeaconSender()
    }
    let t = DispatchSource.makeTimerSource(queue: queue)
    t.schedule(deadline: .now() + 2, repeating: 2)
    t.setEventHandler { [weak self] in self?.sweep() }
    t.resume()
    lock.withLock {
      sweepTimer?.cancel()
      sweepTimer = t
    }
  }

  public func stop() {
    let (b, u, bt, st, conns):
      (NWBrowser?, NWListener?, DispatchSourceTimer?, DispatchSourceTimer?, [NWConnection]) =
        lock.withLock {
          let r = (
            browser, udpListener, beaconTimer, sweepTimer,
            Array(udpBroadcastConnections.values)
          )
          browser = nil
          udpListener = nil
          beaconTimer = nil
          sweepTimer = nil
          udpEnabled = false
          udpBroadcastConnections.removeAll()
          bonjourIds.removeAll()
          resolving.removeAll()
          return r
        }
    b?.cancel()
    u?.cancel()
    bt?.cancel()
    st?.cancel()
    for c in conns { c.cancel() }
  }

  /// Sends a 0 / 300 / 600 ms UDP `MFP1` query burst on all active LAN/hotspot subnet broadcasts.
  public func triggerQueryBurst() {
    guard lock.withLock({ udpEnabled }) else { return }
    for delayMs in [0, 300, 600] {
      queue.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
        guard let self = self, self.lock.withLock({ self.udpEnabled }) else { return }
        self.sendUdpTick(queryOnly: true)
      }
    }
  }

  private func sweep() {
    let now = Date()
    let changed: Bool = lock.withLock {
      let before = peersById.count
      peersById = peersById.filter { _, p in
        switch p.source {
        case .beacon, .lan: return now.timeIntervalSince(p.lastSeen) < beaconTTL
        case .probe, .manual, .qr: return now.timeIntervalSince(p.lastSeen) < manualTTL
        case .bonjour, .p2p, .ble: return true  // removed by browse results / BLE coordinator
        }
      }
      return peersById.count != before
    }
    if changed { publish() }
  }

  // MARK: Bonjour + AWDL P2P

  private func startBrowser() {
    let params = NWParameters.tcp
    params.includePeerToPeer = true
    params.prohibitedInterfaceTypes = [.cellular]
    let b = NWBrowser(
      for: .bonjourWithTXTRecord(type: HttpFileServer.bonjourServiceType, domain: nil),
      using: params)
    b.browseResultsChangedHandler = { [weak self] results, _ in self?.handleResults(results) }
    b.stateUpdateHandler = { _ in }
    lock.withLock { browser = b }
    b.start(queue: queue)
  }

  private func handleResults(_ results: Set<NWBrowser.Result>) {
    var present = Set<String>()
    for r in results {
      guard case .service(let name, _, let domain, _) = r.endpoint else { continue }
      present.insert(name)
      if case .bonjour(let txt) = r.metadata, txt["id"] == selfId { continue }
      let known = lock.withLock { bonjourIds[name] != nil || resolving.contains(name) }
      if known { continue }
      _ = lock.withLock { resolving.insert(name) }
      resolve(r.endpoint, serviceName: name, domain: domain)
    }
    let gone: [String] = lock.withLock {
      let g = bonjourIds.filter { !present.contains($0.key) }
      for (k, id) in g {
        bonjourIds.removeValue(forKey: k)
        if let src = peersById[id]?.source, src == .bonjour || src == .p2p {
          peersById.removeValue(forKey: id)
        }
      }
      return Array(g.keys)
    }
    if !gone.isEmpty { publish() }
  }

  private func resolve(_ endpoint: NWEndpoint, serviceName: String, domain: String) {
    Task { [weak self] in
      guard let self = self else { return }
      let info = try? await PeerDiscovery.probeService(
        endpoint: endpoint, serviceName: serviceName, domain: domain, timeout: 5)
      self.lock.withLock { _ = self.resolving.remove(serviceName) }
      guard let p = info, p.id != self.selfId else { return }
      self.lock.withLock { self.bonjourIds[serviceName] = p.id }
      self.upsert(p)
    }
  }

  // MARK: UDP beacons (Android interop; listen + answer queries + active subnet broadcast)

  private func startUdp() {
    let params = NWParameters.udp
    params.allowLocalEndpointReuse = true
    params.prohibitedInterfaceTypes = [.cellular]
    guard let port = NWEndpoint.Port(rawValue: PeerProtocol.discoveryPort),
      let l = try? NWListener(using: params, on: port)
    else { return }
    l.newConnectionHandler = { [weak self] conn in
      conn.start(queue: self?.queue ?? .global())
      self?.receive(on: conn)
    }
    l.stateUpdateHandler = { _ in }
    lock.withLock { udpListener = l }
    l.start(queue: queue)
  }

  private func startBeaconSender() {
    triggerQueryBurst()
    let t = DispatchSource.makeTimerSource(queue: queue)
    t.schedule(deadline: .now() + 2, repeating: 2)
    t.setEventHandler { [weak self] in self?.sendUdpTick(queryOnly: false) }
    t.resume()
    lock.withLock {
      beaconTimer?.cancel()
      beaconTimer = t
    }
  }

  private func sendUdpTick(queryOnly: Bool) {
    let bcasts = Set(NetworkInterfaces.ipv4Addresses().compactMap(\.broadcastAddress))
    let stale: [NWConnection] = lock.withLock {
      let gone = udpBroadcastConnections.keys.filter { !bcasts.contains($0) }
      var out: [NWConnection] = []
      for k in gone {
        if let c = udpBroadcastConnections.removeValue(forKey: k) { out.append(c) }
      }
      return out
    }
    for c in stale { c.cancel() }
    guard !bcasts.isEmpty, let port = NWEndpoint.Port(rawValue: PeerProtocol.discoveryPort) else {
      return
    }
    let queryPacket = PeerBeaconCodec.encodeQuery(id: selfId, name: deviceName)
    let beaconPacket: Data? =
      (!queryOnly && isAdvertisingServer && httpPort > 0)
      ? PeerBeaconCodec.encodeBeacon(
        id: selfId, name: deviceName, port: httpPort, version: appVersion, readOnly: readOnly)
      : nil

    for bcast in bcasts {
      if !HttpFileServer.isAllowedClientAddress(bcast) { continue }
      let conn: NWConnection = lock.withLock {
        if let existing = udpBroadcastConnections[bcast] { return existing }
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        params.prohibitedInterfaceTypes = [.cellular]
        let c = NWConnection(host: NWEndpoint.Host(bcast), port: port, using: params)
        c.start(queue: queue)
        udpBroadcastConnections[bcast] = c
        return c
      }
      conn.send(content: queryPacket, completion: .contentProcessed { _ in })
      if let bp = beaconPacket {
        conn.send(content: bp, completion: .contentProcessed { _ in })
      }
    }
  }

  private func receive(on conn: NWConnection) {
    conn.receiveMessage { [weak self] data, _, _, error in
      guard let self = self else {
        conn.cancel()
        return
      }
      if let d = data, case .hostPort(let h, _) = conn.endpoint {
        let src = h.plainString
        if HttpFileServer.isAllowedClientAddress(src) {
          switch PeerBeaconCodec.decode(d, sourceHost: src, selfId: self.selfId) {
          case .beacon(let p)?:
            self.upsert(p)
          case .query?:
            if self.isAdvertisingServer && self.httpPort > 0 {
              let reply = PeerBeaconCodec.encodeBeacon(
                id: self.selfId, name: self.deviceName, port: self.httpPort,
                version: self.appVersion, readOnly: self.readOnly)
              conn.send(content: reply, completion: .contentProcessed { _ in })
            }
          case nil:
            break
          }
        }
      }
      if error == nil {
        self.receive(on: conn)
      } else {
        conn.cancel()
      }
    }
  }

  // MARK: Probing

  private static func parsePeerInfoResponse(
    _ r: PeerHttpResponse, fallbackHost: String, fallbackPort: UInt16, source: PeerSource
  ) throws -> PeerInfo {
    guard r.status == 200 else { throw PeerTransferError.invalidPeer("HTTP \(r.status)") }
    let j = r.json
    let proto = (j["proto"] as? NSNumber)?.intValue ?? 0
    guard (j["app"] as? String) == PeerProtocol.appName, proto >= 1, proto <= PeerProtocol.version,
      let id = j["id"] as? String, !id.isEmpty
    else { throw PeerTransferError.invalidPeer("\(fallbackHost):\(fallbackPort)") }
    var name = PeerPathPolicy.sanitizeDisplayName(j["name"] as? String ?? "", maxLen: 64)
    if name.isEmpty { name = fallbackHost.isEmpty ? "Nearby" : fallbackHost }
    let advertisedPort = (j["port"] as? NSNumber)?.intValue ?? Int(fallbackPort)
    let port = (1...65535).contains(advertisedPort) ? UInt16(advertisedPort) : fallbackPort
    let platform = (j["os"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    let isHotspot = (j["hotspot"] as? Bool) ?? false
    return PeerInfo(
      id: id, name: name, host: fallbackHost, port: port,
      version: PeerPathPolicy.sanitizeDisplayName(j["ver"] as? String ?? "", maxLen: 16),
      readOnly: (j["readOnly"] as? Bool) ?? false, proto: proto, source: source,
      platform: (platform?.isEmpty == false) ? platform : nil, isHotspot: isHotspot)
  }

  /// `GET /api/peer/info` → `PeerInfo` (validates `app`/`proto`).
  public static func probe(host: String, port: UInt16, timeout: TimeInterval = 3) async throws
    -> PeerInfo
  {
    let client = PeerHttpClient(host: host, port: port, connectTimeout: timeout)
    defer { client.close() }
    let r = try await withTaskCancellationHandler {
      try await client.request("GET", "/api/peer/info", readTimeout: timeout)
    } onCancel: {
      client.close()
    }
    var p = try parsePeerInfoResponse(
      r, fallbackHost: host, fallbackPort: port, source: .probe)
    p.port = port  // preserve exact dialable port we probed
    return p
  }

  /// Probes a Bonjour/AWDL `.service` endpoint directly (`includePeerToPeer = true`, `Host: localhost:<port>`).
  /// Records IPv4 `host` when resolved over LAN, or keeps `host = ""` + `.p2p` + `bonjourServiceName` for zero-router AWDL.
  public static func probeService(
    endpoint: NWEndpoint, serviceName: String, domain: String?, timeout: TimeInterval = 5
  ) async throws -> PeerInfo {
    let client = PeerHttpClient(
      endpoint: endpoint, includePeerToPeer: true, connectTimeout: timeout)
    defer { client.close() }
    let r = try await client.request("GET", "/api/peer/info", readTimeout: timeout)
    let ipv4 = client.resolvedIPv4Host ?? ""
    let rport = client.resolvedPort ?? PeerProtocol.defaultHttpPort
    let src: PeerSource = ipv4.isEmpty ? .p2p : .bonjour
    var p = try parsePeerInfoResponse(
      r, fallbackHost: ipv4, fallbackPort: rport, source: src)
    if let rportActual = client.resolvedPort, rportActual > 0 {
      p.port = rportActual
    }
    p.bonjourServiceName = serviceName
    p.bonjourDomain = (domain?.isEmpty == false) ? domain : "local."
    return p
  }

  /// Parses `input` (see `PeerEndpointParser`), probes it and adds it as a manual peer.
  @discardableResult
  public func addManual(_ input: String) async throws -> PeerInfo {
    let ep = try PeerEndpointParser.parse(input)
    var p = try await PeerDiscovery.probe(host: ep.host, port: ep.port)
    if p.id == selfId { throw PeerTransferError.invalidPeer("That is this device") }
    p.source = .manual
    upsert(p)
    return p
  }

  /// Probes every host of each local IPv4 /24 on `port`. Found peers are added (`.probe`).
  public func scanSubnet(
    port: UInt16 = PeerProtocol.defaultHttpPort, timeout: TimeInterval = 0.8, concurrency: Int = 32
  ) async -> [PeerInfo] {
    var hosts: [String] = []
    var own = Set<String>()
    for a in NetworkInterfaces.ipv4Addresses() {
      own.insert(a.address)
      let o = a.address.split(separator: ".")
      guard o.count == 4 else { continue }
      let prefix = o[0...2].joined(separator: ".")
      for i in 1...254 { hosts.append("\(prefix).\(i)") }
    }
    hosts = Array(Set(hosts).subtracting(own)).sorted()
    var found: [PeerInfo] = []
    let me = selfId
    found = await withTaskGroup(of: PeerInfo?.self, returning: [PeerInfo].self) { group in
      var idx = 0
      var acc: [PeerInfo] = []
      while idx < hosts.count && idx < max(1, concurrency) {
        let h = hosts[idx]
        idx += 1
        group.addTask { try? await PeerDiscovery.probe(host: h, port: port, timeout: timeout) }
      }
      while let r = await group.next() {
        if let p = r, p.id != me { acc.append(p) }
        if Task.isCancelled {
          group.cancelAll()
        } else if idx < hosts.count {
          let h = hosts[idx]
          idx += 1
          group.addTask { try? await PeerDiscovery.probe(host: h, port: port, timeout: timeout) }
        }
      }
      return acc
    }
    for p in found { upsert(p) }
    return found
  }
}
