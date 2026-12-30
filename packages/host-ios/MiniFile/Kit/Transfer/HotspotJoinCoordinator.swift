import Foundation
import Network

/// Describes an active cross-OS hotspot join workflow (`lohs-r`, `lohs-s`, or Scheme-B QR scan).
public struct HotspotJoinTask: Identifiable, Equatable, Sendable {
  public enum Role: String, Equatable, Sendable {
    /// iOS sender → Android LOHS receiver (`lohs-r`).
    case senderToAndroidHotspot
    /// Android LOHS sender → iOS receiver (`lohs-s`).
    case receiverFromAndroidHotspot
    /// Scheme-B QR scan (`WIFI:` or `minifile://hotspot`).
    case qrHotspotJoin
  }

  public let id: UUID
  public var role: Role
  public var ssid: String
  public var password: String
  public var sec: String
  public var hostIp: String?
  public var hostPort: UInt16?
  public var expectedPeerId: String?
  public var peerName: String?
  public var token: String?
  public var expectedFiles: Int
  public var expectedBytes: Int64
  /// Wi-Fi (`en0`) IPv4 addresses observed before this hotspot join started (e.g. when the BLE
  /// offer was accepted), used so unchanged pre-hotspot Wi-Fi never triggers an early handshake.
  public var preJoinWifiIPs: Set<String>

  public init(
    id: UUID = UUID(),
    role: Role,
    ssid: String,
    password: String,
    sec: String = "wpa2",
    hostIp: String? = nil,
    hostPort: UInt16? = nil,
    expectedPeerId: String? = nil,
    peerName: String? = nil,
    token: String? = nil,
    expectedFiles: Int = 0,
    expectedBytes: Int64 = 0,
    preJoinWifiIPs: Set<String> = []
  ) {
    self.id = id
    self.role = role
    self.ssid = ssid
    self.password = password
    self.sec = sec
    self.hostIp = hostIp
    self.hostPort = hostPort
    self.expectedPeerId = expectedPeerId
    self.peerName = peerName
    self.token = token
    self.expectedFiles = expectedFiles
    self.expectedBytes = expectedBytes
    self.preJoinWifiIPs = preJoinWifiIPs
  }
}

/// QR display modes for Personal Hotspot Direct (replaces SwiftUI `HotspotDirectView.QrMode`).
public enum HotspotQrMode: String, CaseIterable, Sendable {
  case wifiQr = "Wi-Fi QR"
  case filesQr = "Files QR"
  case browser = "Browser"

  public var localizedTitle: String {
    switch self {
    case .wifiQr: return L10n.tr(.hotspotQrWifi)
    case .filesQr: return L10n.tr(.hotspotQrFiles)
    case .browser: return L10n.tr(.hotspotQrBrowser)
    }
  }
}

/// Pure join-detection policy and timing constants extracted from the legacy SwiftUI guide view.
public enum HotspotJoinCoordinator {
  /// Joined-but-not-yet-reachable retries stay in a calm "waiting" state for this long.
  public static let hostWarmupGraceSeconds: TimeInterval = 45

  /// Minimum remaining iOS background execution time required before sending `/api/peer/announce`
  /// as an HTTP receiver (`lohs-s`). Below this threshold we defer until foreground activation so
  /// iOS does not suspend the listener immediately after Android starts `/api/peer/begin`.
  public static let minBackgroundTimeForReceiverAnnounce: TimeInterval = 6.0

  /// Returns `true` when the app is backgrounded with too little remaining background budget to
  /// safely receive the incoming HTTP transfer immediately after announcing.
  public static func shouldDeferReceiverAnnounce(
    isBackground: Bool, backgroundTimeRemaining: TimeInterval
  ) -> Bool {
    guard isBackground else { return false }
    return backgroundTimeRemaining.isFinite
      && backgroundTimeRemaining < minBackgroundTimeForReceiverAnnounce
  }

  /// Pure join-detection gate: decides which `en0` address (if any) should kick off the hotspot
  /// handshake. For BLE hotspot roles (`.receiverFromAndroidHotspot`, `.senderToAndroidHotspot`),
  /// unchanged `initialWifiIPs` NEVER auto-triggers when `hostIp` is unknown or doesn't match `en0`
  /// — preventing early `TX EVT ready` and 50 s dead-subnet retry loops on corp/home Wi-Fi.
  public static func selectHandshakeInterface(
    role: HotspotJoinTask.Role,
    hostIp: String?,
    wifiAddrs: [NetworkInterfaces.Address],
    initialWifiIPs: Set<String>,
    forceGatewayProbe: Bool,
    userInitiated: Bool,
    isResume: Bool
  ) -> NetworkInterfaces.Address? {
    guard let primaryWifi = wifiAddrs.first else { return nil }
    let trimmedHostIp = hostIp?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let ipChanged = !initialWifiIPs.contains(primaryWifi.address)

    if !trimmedHostIp.isEmpty {
      if let matched = HostDiscovery.matchingWifiInterface(
        forHostIPv4: trimmedHostIp, in: wifiAddrs)
      {
        return matched
      }
      if userInitiated || (ipChanged && (forceGatewayProbe || isResume)) {
        return primaryWifi
      }
      return nil
    }

    switch role {
    case .receiverFromAndroidHotspot, .senderToAndroidHotspot:
      return (ipChanged || userInitiated) ? primaryWifi : nil
    case .qrHotspotJoin:
      return (ipChanged || forceGatewayProbe || userInitiated || isResume) ? primaryWifi : nil
    }
  }

  /// Returns `true` when an in-flight handshake must be cancelled immediately because `en0` moved
  /// to a new IPv4 address or Android refined `task.hostIp` over BLE to a new non-empty IP.
  public static func shouldCancelInFlightHandshake(
    inFlightOwnIp: String?,
    inFlightHostIp: String?,
    currentOwnIp: String?,
    currentHostIp: String?
  ) -> Bool {
    if let runningIp = inFlightOwnIp, let curIp = currentOwnIp, curIp != runningIp {
      return true
    }
    let normalizedCurHost = currentHostIp?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let normalizedRunHost = inFlightHostIp?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !normalizedCurHost.isEmpty && normalizedCurHost != normalizedRunHost {
      return true
    }
    return false
  }

  /// Roles where the password is auto-copied on entry (paste in Settings ▸ Wi-Fi, no typing).
  public static func shouldAutoCopyPassword(_ task: HotspotJoinTask) -> Bool {
    guard !task.password.isEmpty else { return false }
    switch task.role {
    case .senderToAndroidHotspot, .receiverFromAndroidHotspot, .qrHotspotJoin: return true
    }
  }
}

/// Thread-safe `NWPathMonitor` holder for detecting Wi-Fi switches during hotspot joins.
public final class WifiMonitorHolder: @unchecked Sendable {
  private let lock = NSLock()
  private var monitor: NWPathMonitor?
  private let queue = DispatchQueue(label: "minifile.hotspotjoin.path")

  public init() {}

  public func start(onChange: @escaping @Sendable () -> Void) {
    stop()
    let m = NWPathMonitor(requiredInterfaceType: .wifi)
    m.pathUpdateHandler = { path in
      if path.status == .satisfied {
        onChange()
      }
    }
    lock.withLock { monitor = m }
    m.start(queue: queue)
  }

  public func stop() {
    let m: NWPathMonitor? = lock.withLock {
      let cur = monitor
      monitor = nil
      return cur
    }
    m?.cancel()
  }
}
