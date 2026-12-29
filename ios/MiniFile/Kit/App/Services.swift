import Combine
import Foundation
import Network
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Owns the built-in HTTP server, FTP server, LAN/AWDL peer discovery, BLE passive discovery +
/// GATT hotspot negotiation, and QR hotspot join workflows on `@MainActor`.
@MainActor
public final class ServicesModel: ObservableObject {
  @Published public private(set) var httpRunning = false
  @Published public private(set) var httpURLs: [String] = []
  @Published public private(set) var httpStarting = false
  @Published public private(set) var httpUploadsCount: Int = 0
  @Published public private(set) var httpDownloadsCount: Int = 0
  @Published public private(set) var ftpStarting = false
  @Published public private(set) var ftpRunning = false
  @Published public private(set) var ftpURLs: [String] = []
  @Published public private(set) var ftpClients = 0
  @Published public private(set) var log: [String] = []
  @Published public private(set) var peers: [PeerInfo] = []
  @Published public var pendingOffer: PeerOffer?
  @Published public var pendingBleOffer: IncomingBleOffer?
  @Published public var activeHotspotJoinTask: HotspotJoinTask?
  @Published public private(set) var receiveProgress: PeerReceiveProgress?
  @Published public private(set) var sendProgress: PeerSendProgress?
  @Published public private(set) var sendingTo: PeerInfo?
  @Published public private(set) var sendStatusMessage: String?
  @Published public private(set) var bleStatusBanner: String?
  @Published public private(set) var scanning = false
  /// Nearby Devices ▸ "Discoverable": when off, this device stops BLE presence and LAN/HTTP peer
  /// advertisement (it can still discover and send to others).
  @Published public private(set) var isDiscoverable = true
  @Published public var lastError: String?
  @Published var sendSheetDismissToken = 0
  var isSendSheetOpen = false

  public let ble = BlePeerCoordinator()
  public var diagnosticLog: DiagnosticLog = .shared

  private weak var model: AppModel?
  private var http: HttpFileServer?
  private var ftp: FtpServer?
  private var discovery: PeerDiscovery?
  private var lanPeers: [PeerInfo] = []
  private var blePeers: [PeerInfo] = []
  private var cancellables = Set<AnyCancellable>()
  private var approvals: [String: CheckedContinuation<Bool, Never>] = [:]
  private var sender: PeerSender?
  private var sendTask: Task<Void, Never>?
  private struct ArmedSessionToken {
    let value: String
    let expiresAt: Date
    let preApproved: Bool
  }

  private var queuedHotspotSendItems: [PeerSendItem]?
  private var queuedHotspotSendVfsItems: [VfsItem]?
  private var armedSessionToken: ArmedSessionToken?
  private var httpStartTask: Task<UInt16, Error>?
  private var httpStartGeneration: UInt64 = 0
  private var shouldKeepHttpRunning = false
  private var ephemeralHttpForHotspot = false
  private var ephemeralHttpStopTask: Task<Void, Never>?
  private var bleOfferDismissedAt: Date?
  private var pendingHotspotJoinPresentTask: Task<Void, Never>?
  private var armedResumeRetryTask: Task<Void, Never>?
  private var armedTokenWifiIPs: Set<String> = []
  private var armedTokenPeerId: String?
  private var hadReceiverHotspotJoin = false

  // Foreground-wide BLE presence + L2CAP (`MFL2`) transfers.
  private var presenceHeld = false
  private var sceneActive = false
  private var l2capReceiveCancel: MFL2CancelToken?
  private var l2capSendCancel: MFL2CancelToken?
  private var keepAliveRefs = 0
  private var keepAliveTaskId: UIBackgroundTaskIdentifier = .invalid
  private var activeHttpReceiveSessions = Set<String>()
  private var activeHttpReceiveSessionTokens: [String: String] = [:]
  private var receivedMediaPathsBySession: [String: [String]] = [:]
  /// Temporary outbox / staging directories owned by an active or hotspot-queued send.
  private var retainedSendScratchDirs: [URL] = []

  // Zero-password "iPhone Camera joined Android hotspot → open Files" gateway auto-pairing.
  private var lastWifiIPs: Set<String>?
  private var probedWifiIPs: Set<String> = []
  private var gatewayProbeTask: Task<Void, Never>?
  @Published public private(set) var gatewayProbing = false
  /// Test hook: overrides the `<en0>.1:8080..8082` gateway probe.
  public var gatewayHostFinder: (@MainActor (String) async -> PeerInfo?)?

  public var isEphemeralHttpForHotspot: Bool { ephemeralHttpForHotspot }

  // iOS Personal Hotspot host side (`bridge*` / `172.20.10.1`): live interface status, the
  // subnet-gated open announce gate, and "Joined Devices".
  @Published public private(set) var hotspotBridgeAddresses: [NetworkInterfaces.Address] = []
  public private(set) var isHotspotDirectPresented = false
  /// Keeps an ephemeral hotspot HTTP receiver alive until this time (after auto-pair / announce).
  private var ephemeralHoldUntil: Date?
  /// Test hook: overrides `getifaddrs()` for `refreshTransferAddresses()`.
  public var interfaceProvider: (@MainActor () -> [NetworkInterfaces.Address])?
  /// Test hook: overrides the `/api/peer/info` probe of announced peers.
  public var announcedPeerProber: (@MainActor (String, UInt16) async -> PeerInfo?)?
  public var announceProbeRetryDelayNanos: UInt64 = 300_000_000

  public init() {
    wireBleCoordinator()
  }

  public func attach(_ model: AppModel, startPeerDiscovery: Bool = true) {
    guard self.model == nil else { return }
    self.model = model
    isDiscoverable = model.settings.nearbyDiscoverable
    syncIdentity()
    lastWifiIPs = currentWifiStationIPs()
    diagnosticLog.setEnabled(model.settings.diagnosticLoggingEnabled)
    VibeDiagnosticLog.shared.log(
      "APP", DiagnosticLogRedactor.redact("services attach \(diagnosticSessionSummary())"))
    if model.settings.diagnosticLoggingEnabled {
      recordDiagnosticSessionBanner(reason: "launch")
    }
    if startPeerDiscovery {
      startDiscovery()
    }
  }

  /// Syncs `settings.diagnosticLoggingEnabled` into the logger and immediately writes a `SESSION`
  /// banner whenever recording is enabled (and a `disabled` marker when turned off).
  public func handleDiagnosticLoggingChanged(enabled: Bool) {
    if enabled {
      let wasEnabled = diagnosticLog.isEnabled
      diagnosticLog.setEnabled(true)
      recordDiagnosticSessionBanner(reason: wasEnabled ? "enabled" : "toggled_on")
    } else {
      if diagnosticLog.isEnabled {
        diagnosticLog.recordSessionBanner("diagnostic logging disabled")
      }
      diagnosticLog.setEnabled(false)
    }
  }

  /// Records a `SESSION` diagnostic banner capturing version, OS/device, interfaces, and server
  /// state.
  public func recordDiagnosticSessionBanner(reason: String = "session") {
    diagnosticLog.recordSessionBanner("\(reason) \(diagnosticSessionSummary())")
  }

  public func diagnosticSessionSummary() -> String {
    let osRelease = "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
    let modelName = UIDevice.current.model
    let hw = DiagnosticLog.hardwareModelIdentifier()
    let addrs = interfaceProvider?() ?? NetworkInterfaces.ipv4Addresses()
    let ifaceSummary =
      addrs.isEmpty
      ? "none"
      : addrs.map { "\($0.interface)=\($0.address)/\($0.prefixLength)" }.joined(separator: ",")
    let httpState: String = {
      if let h = http, h.isRunning, h.port > 0 {
        return "running:\(h.port)\(ephemeralHttpForHotspot ? "(ephemeral)" : "")"
      }
      return httpStarting ? "starting" : "stopped"
    }()
    let ftpState = ftpRunning ? "running" : (ftpStarting ? "starting" : "stopped")
    let armedSummary: String = {
      guard let armed = armedSessionToken else { return "none" }
      let rem = Int(max(0, armed.expiresAt.timeIntervalSinceNow))
      guard rem > 0 else { return "expired" }
      return
        "\(DiagnosticLogRedactor.tokenPrefix(armed.value))(ttl=\(rem)s,pre=\(armed.preApproved))"
    }()
    return
      "app=Files/\(appVersion)(\(appBuild)) os=\"\(osRelease)\" device=\"\(modelName)\" hw=\(hw) ifaces=[\(ifaceSummary)] discoverable=\(isDiscoverable) http=\(httpState) ftp=\(ftpState) armedTok=\(armedSummary)"
  }

  /// Builds `# `-prefixed metadata header lines for Copy/Export diagnostic bundles.
  public func diagnosticExportHeader() -> String {
    let osRelease = "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
    let modelName = UIDevice.current.model
    let hw = DiagnosticLog.hardwareModelIdentifier()
    let addrs = interfaceProvider?() ?? NetworkInterfaces.ipv4Addresses()
    let ifaceSummary =
      addrs.isEmpty
      ? "none"
      : addrs.map { "\($0.interface)=\($0.address)/\($0.prefixLength)" }.joined(separator: ", ")
    let httpState =
      (httpRunning
        ? "running (port \(effectiveHttpPort)\(ephemeralHttpForHotspot ? ", ephemeral" : ""))"
        : "stopped")
    let ftpState = ftpRunning ? "running" : "stopped"
    let armedTok = DiagnosticLogRedactor.tokenPrefix(activeArmedSessionToken())
    return [
      "# MiniFile iOS Diagnostic Log",
      "# Exported: \(DiagnosticLog.formatTimestamp(Date()))",
      "# App: Files \(appVersion) (build \(appBuild))",
      "# Device: \(modelName) (\(hw)) · \(osRelease)",
      "# Interfaces: \(ifaceSummary)",
      "# State: discoverable=\(isDiscoverable) http=\(httpState) ftp=\(ftpState) armedTok=\(armedTok)",
    ].joined(separator: "\n")
  }

  public func handleScenePhaseChange(_ phase: ScenePhase) {
    let label: String
    switch phase {
    case .active: label = "active"
    case .inactive: label = "inactive"
    case .background: label = "background"
    @unknown default: label = "unknown"
    }
    let bgRem =
      hasUIApplication
      ? DiagnosticLog.formatBackgroundTime(UIApplication.shared.backgroundTimeRemaining)
      : "n/a"
    diagnosticLog.log(
      "APP",
      "scenePhase=\(label) bgRemaining=\(bgRem) httpRunning=\(httpRunning) keepAliveRefs=\(keepAliveRefs) armedTok=\(DiagnosticLogRedactor.tokenPrefix(activeArmedSessionToken()))"
    )
  }

  /// Test hook simulating iOS reclaiming the listening socket while suspended in background.
  public func simulateBackgroundSocketReclaimForTesting() {
    http?.stop()
  }

  /// Test hook simulating iOS reclaiming the FTP server's listening socket.
  public func simulateFtpListenerLossForTesting() {
    ftp?.simulateListenerLossForTesting()
  }

  /// Bound FTP control port while the listener is actually alive (test hook).
  public var ftpListeningPortForTesting: UInt16? {
    guard let f = ftp, f.isRunning else { return nil }
    return f.port
  }

  /// Test hook injecting a post-ready `NWListener.State` (e.g. `.waiting` or `.failed`) into the
  /// active `HttpFileServer` without explicitly calling `stop()`.
  public func simulateListenerStateForTesting(_ state: NWListener.State) {
    http?.simulateListenerStateForTesting(state)
  }

  private func wireBleCoordinator() {
    ble.$blePeers
      .receive(on: RunLoop.main)
      .sink { [weak self] list in
        guard let self = self else { return }
        self.blePeers = list
        self.recomputeMergedPeers()
      }
      .store(in: &cancellables)

    ble.$pendingIncomingOffer
      .receive(on: RunLoop.main)
      .sink { [weak self] offer in
        guard let self = self else { return }
        if self.pendingBleOffer != nil && offer == nil {
          self.bleOfferDismissedAt = Date()
        }
        self.pendingBleOffer = offer
      }
      .store(in: &cancellables)

    ble.$bluetoothStatusBanner
      .receive(on: RunLoop.main)
      .sink { [weak self] banner in
        self?.bleStatusBanner = banner
      }
      .store(in: &cancellables)

    ble.$negotiationPhase
      .receive(on: RunLoop.main)
      .sink { [weak self] phase in
        if let phase = phase {
          self?.sendStatusMessage = phase
        }
      }
      .store(in: &cancellables)

    ble.localHttpPortProvider = { [weak self] in
      guard let self = self else { return PeerProtocol.defaultHttpPort }
      if let h = self.http, h.isRunning, h.port > 0 { return h.port }
      return self.model?.settings.httpPort ?? PeerProtocol.defaultHttpPort
    }

    ble.localLanIPsProvider = {
      NetworkInterfaces.ipv4Addresses().map(\.address)
    }

    ble.onPrepareLocalHttpReceiver = { [weak self] token in
      guard let self = self else { return PeerProtocol.defaultHttpPort }
      let wasUserServerActive =
        (self.httpRunning || self.httpStarting) && !self.ephemeralHttpForHotspot
      if !token.isEmpty {
        self.armReceiverSessionToken(token, ttl: PeerProtocol.defaultTokenTTL, preApproved: true)
      }
      let port = (try? await self.ensureHTTPStarted()) ?? (self.model?.settings.httpPort ?? 8080)
      if !wasUserServerActive {
        self.ephemeralHttpForHotspot = true
      }
      return port
    }

    ble.onIncomingL2capLink = { [weak self] link in
      self?.runIncomingL2cap(link)
    }

    ble.onReceiverHotspotJoinRequested = { [weak self] joinTask in
      guard let self = self else { return }
      if let tok = joinTask.token, !tok.isEmpty {
        self.armReceiverSessionToken(
          tok, ttl: PeerProtocol.defaultTokenTTL, preApproved: true,
          expectedPeerId: joinTask.expectedPeerId)
      }
      var enriched = joinTask
      if enriched.preJoinWifiIPs.isEmpty {
        enriched.preJoinWifiIPs =
          self.armedTokenWifiIPs.isEmpty ? self.currentWifiStationIPs() : self.armedTokenWifiIPs
      }
      self.append(
        L10n.fmt(
          .logHotspotReadyFmt, enriched.peerName ?? L10n.tr(.hotspotSender), enriched.ssid))
      self.presentHotspotJoinTask(enriched)
    }

    ble.onResponderTransferTerminated = { [weak self] token in
      guard let self = self, let token = token, !token.isEmpty else { return }
      self.clearArmedReceiverToken(matching: token)
      if self.activeHttpReceiveSessions.isEmpty && self.activeHotspotJoinTask == nil {
        self.scheduleEphemeralHttpStopIfNeeded()
      }
    }
  }

  public func presentHotspotJoinTask(_ joinTask: HotspotJoinTask) {
    if joinTask.role == .receiverFromAndroidHotspot {
      hadReceiverHotspotJoin = true
    }
    if var existing = activeHotspotJoinTask,
      existing.role == joinTask.role,
      existing.ssid == joinTask.ssid,
      existing.token == joinTask.token
    {
      if let ip = joinTask.hostIp, !ip.isEmpty {
        existing.hostIp = ip
      }
      if let port = joinTask.hostPort, port > 0 {
        existing.hostPort = port
      }
      if let peerId = joinTask.expectedPeerId, !peerId.isEmpty {
        existing.expectedPeerId = peerId
      }
      if let peerName = joinTask.peerName, !peerName.isEmpty {
        existing.peerName = peerName
      }
      if joinTask.expectedFiles > 0 {
        existing.expectedFiles = joinTask.expectedFiles
        existing.expectedBytes = joinTask.expectedBytes
      }
      activeHotspotJoinTask = existing
      return
    }

    pendingHotspotJoinPresentTask?.cancel()
    pendingHotspotJoinPresentTask = nil

    let sheetGraceSeconds: TimeInterval = 0.45
    var delaySeconds: TimeInterval = 0
    if isSendSheetOpen {
      sendSheetDismissToken &+= 1
      delaySeconds = max(delaySeconds, sheetGraceSeconds)
    }
    if pendingBleOffer != nil {
      delaySeconds = max(delaySeconds, sheetGraceSeconds)
    } else if let dismissedAt = bleOfferDismissedAt {
      let elapsed = Date().timeIntervalSince(dismissedAt)
      if elapsed < sheetGraceSeconds {
        delaySeconds = max(delaySeconds, sheetGraceSeconds - elapsed)
      }
    }

    if delaySeconds > 0 {
      pendingHotspotJoinPresentTask = Task { @MainActor [weak self] in
        guard let self = self else { return }
        if self.pendingBleOffer != nil {
          // Wait briefly for the incoming BLE offer sheet to finish dismissing before presenting.
          for _ in 0..<10 where !Task.isCancelled && self.pendingBleOffer != nil {
            try? await Task.sleep(nanoseconds: 100_000_000)
          }
        }
        guard !Task.isCancelled else { return }
        let nanos = UInt64(max(0.05, delaySeconds) * 1_000_000_000)
        try? await Task.sleep(nanoseconds: nanos)
        guard !Task.isCancelled else { return }
        self.pendingHotspotJoinPresentTask = nil
        self.activeHotspotJoinTask = joinTask
      }
    } else {
      activeHotspotJoinTask = joinTask
    }
  }

  public func syncIdentity() {
    guard let model = model else { return }
    let s = model.settings
    ble.updateIdentity(selfId: s.deviceId, deviceName: s.deviceName, appVersion: appVersion)
    discovery?.deviceName = s.deviceName
  }

  private func recomputeMergedPeers() {
    peers = HotspotLink.mergePeers(lanPeers: lanPeers, blePeers: blePeers)
  }

  public func acquireNearbyBrowsing() {
    syncIdentity()
    ble.acquireBrowsing()
    discovery?.triggerQueryBurst()
    // Android v1.0.21 parity: entering the Transfer browser retries the hotspot gateway probe
    // until this iPhone has successfully announced itself on the current Wi-Fi address.
    autoProbeGatewayIfIdle()
  }

  public func releaseNearbyBrowsing() {
    ble.releaseBrowsing()
  }

  /// Held by `RootView` while the scene is active (every tab): keeps the BLE GATT service and
  /// `MF:<id6>:<name>` advertisement alive so Android can always reach this iPhone. Idempotent.
  /// Presence is only held while the device is also `isDiscoverable`.
  public func setForegroundPresence(_ active: Bool) {
    sceneActive = active
    applyForegroundPresence()
  }

  private func applyForegroundPresence() {
    let shouldHold = sceneActive && isDiscoverable
    guard shouldHold != presenceHeld else { return }
    presenceHeld = shouldHold
    if shouldHold {
      syncIdentity()
      ble.acquirePresence()
    } else {
      ble.releasePresence()
    }
  }

  public var isForegroundPresenceHeld: Bool { presenceHeld }

  /// Nearby Devices ▸ "Discoverable" (persisted in `AppSettings.nearbyDiscoverable`). Off releases
  /// the foreground BLE presence (GATT + `MF:` advertisement) and stops LAN/HTTP peer
  /// advertisement and peer receive; on restores them.
  public func setDiscoverable(_ enabled: Bool) {
    isDiscoverable = enabled
    if model?.settings.nearbyDiscoverable != enabled {
      model?.settings.nearbyDiscoverable = enabled
    }
    applyForegroundPresence()
    discovery?.isAdvertisingServer = enabled && httpRunning
    if let h = http {
      var cfg = h.config
      cfg.peerReceiveEnabled = enabled
      cfg.advertiseBonjour = enabled
      h.config = cfg
    }
    append(
      L10n.tr(enabled ? .logDiscoverable : .logHidden),
      diagnostic: enabled ? "Discoverable by nearby devices" : "Hidden from nearby devices")
  }

  /// Called when the scene returns to `.active` (e.g. after scanning a Wi-Fi QR in Camera or toggling Wi-Fi in Settings).
  public func handleAppBecameActive() {
    syncIdentity()
    if httpRunning || ephemeralHttpForHotspot || shouldKeepHttpRunning {
      if let h = http, h.isRunning, h.port > 0 {
        httpRunning = true
        httpURLs = h.urls
        discovery?.httpPort = h.port
        discovery?.isAdvertisingServer = isDiscoverable
        rearmActiveSessionTokenIfNeeded(on: h)
      } else if httpStartTask == nil {
        // Listening socket died or was reclaimed while suspended in background; restart
        // transparently via `ensureHTTPStarted()` so `ephemeralHttpForHotspot` and
        // `armedSessionToken` survive.
        Task { @MainActor [weak self] in
          guard let self = self else { return }
          do {
            _ = try await self.ensureHTTPStarted()
          } catch is CancellationError {
            // Cancelled by stopHTTP().
          } catch {
            self.fail(L10n.fmt(.toastHttpServerFailedFmt, error.localizedDescription))
          }
        }
      }
    }
    discovery?.triggerQueryBurst()
    refreshTransferAddresses()
    autoProbeHotspotGatewayIfWifiChanged()
    probeArmedHotspotGatewayOnResumeIfNeeded()
  }

  /// If a BLE transfer offer was already accepted (`armedSessionToken` is live) and the user joined
  /// Android's hotspot via System Camera without `HotspotJoinGuideView` visible (e.g. switched to
  /// Camera before `CTRL hotspot` arrived or after sheet dismissal), immediately probe `<en0>.1`
  /// using the armed token and retry once briefly while DHCP finishes settling. Plain-LAN BLE
  /// offers on unchanged home Wi-Fi are skipped to avoid probing the home router.
  private func shouldProbeArmedHotspotGateway(currentWifiIPs: Set<String>) -> Bool {
    guard activeArmedSessionToken() != nil,
      activeHotspotJoinTask == nil,
      activeHttpReceiveSessions.isEmpty,
      sendTask == nil,
      !currentWifiIPs.isEmpty
    else { return false }
    let wifiMovedSinceArm = currentWifiIPs != armedTokenWifiIPs
    let onHotspotSubnet = currentWifiIPs.contains { HostDiscovery.looksLikePhoneHotspotSubnet($0) }
    return wifiMovedSinceArm || hadReceiverHotspotJoin || onHotspotSubnet
  }

  private func probeArmedHotspotGatewayOnResumeIfNeeded() {
    guard activeArmedSessionToken() != nil,
      activeHotspotJoinTask == nil,
      activeHttpReceiveSessions.isEmpty,
      sendTask == nil
    else { return }
    let current = currentWifiStationIPs()
    if shouldProbeArmedHotspotGateway(currentWifiIPs: current) {
      probeHotspotGateway(userInitiated: false)
    }
    armedResumeRetryTask?.cancel()
    armedResumeRetryTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 1_500_000_000)
      guard !Task.isCancelled, let self = self else { return }
      self.armedResumeRetryTask = nil
      let retryWifi = self.currentWifiStationIPs()
      guard self.shouldProbeArmedHotspotGateway(currentWifiIPs: retryWifi),
        !self.probedWifiIPs.isSuperset(of: retryWifi)
      else { return }
      self.probeHotspotGateway(userInitiated: false)
    }
  }

  // MARK: Zero-password Camera hotspot join → auto pair

  /// If `en0` moved to a new subnet while we were away (e.g. iPhone Camera joined an Android
  /// `Hotspot Direct` QR), gently probe `<en0>.1:8080..8082` for a MiniFile host.
  private func autoProbeHotspotGatewayIfWifiChanged() {
    let current = currentWifiStationIPs()
    defer { lastWifiIPs = current }
    guard let previous = lastWifiIPs else { return }  // first activation: baseline only
    guard !current.isEmpty, current != previous else { return }
    diagnosticLog.log(
      "NET",
      "en0 IP changed prev=[\(previous.sorted().joined(separator: ","))] cur=[\(current.sorted().joined(separator: ","))]"
    )
    guard activeHotspotJoinTask == nil, sendTask == nil else { return }
    probeHotspotGateway(userInitiated: false)
  }

  /// `en0` (Wi-Fi STA) IPv4 addresses; honors the `interfaceProvider` test hook.
  private func currentWifiStationIPs() -> Set<String> {
    let all = interfaceProvider?() ?? NetworkInterfaces.ipv4Addresses()
    return Set(HostDiscovery.wifiStationAddresses(in: all).map(\.address))
  }

  /// Wi-Fi addresses on which this iPhone has already found the gateway host and announced itself
  /// (suppresses further automatic probes on that network).
  public var announcedGatewayWifiIPs: Set<String> { probedWifiIPs }

  /// Called when Transfer appears / browsing is acquired: automatic gateway probe when no peers,
  /// retried until a probe on the current Wi-Fi address set finds the host AND announces.
  public func autoProbeGatewayIfIdle() {
    let current = currentWifiStationIPs()
    guard !current.isEmpty, peers.isEmpty, !probedWifiIPs.isSuperset(of: current),
      activeHotspotJoinTask == nil, sendTask == nil
    else { return }
    probeHotspotGateway(userInitiated: false)
  }

  /// Returns `true` when `probeHotspotGateway` may fall back from `.1` to UDP `MFP1` + bounded
  /// `/24` discovery: explicit user tap, OR an armed BLE token after `en0` actually moved off the
  /// pre-hotspot Wi-Fi (so unchanged corp/home Wi-Fi is never swept and never receives our token).
  public nonisolated static func shouldFallbackToSubnetDiscovery(
    userInitiated: Bool,
    hasArmedToken: Bool,
    currentWifiIPs: Set<String>,
    armedTokenWifiIPs: Set<String>
  ) -> Bool {
    if userInitiated { return true }
    guard hasArmedToken, !currentWifiIPs.isEmpty else { return false }
    return !armedTokenWifiIPs.isSuperset(of: currentWifiIPs)
  }

  /// `"Connected to Android Hotspot? Tap to Pair"`: probes the hotspot gateway and, when a MiniFile
  /// host answers `/api/peer/info`, adds it to Nearby Devices and announces this iPhone back.
  /// `gatewayProbeTask` dedupes in-flight probes; the current Wi-Fi addresses are only recorded in
  /// `probedWifiIPs` after the host was found AND the announce succeeded, so an early probe (e.g.
  /// on `handleAppBecameActive()` before the Android gateway HTTP server is up) never suppresses
  /// later automatic retries (Android v1.0.21 parity).
  public func probeHotspotGateway(userInitiated: Bool) {
    guard gatewayProbeTask == nil else { return }
    let current = currentWifiStationIPs()
    diagnosticLog.log(
      "HOTSPOT",
      "probeHotspotGateway start userInitiated=\(userInitiated) en0=[\(current.sorted().joined(separator: ","))] armedTok=\(DiagnosticLogRedactor.tokenPrefix(activeArmedSessionToken()))"
    )
    gatewayProbing = true
    let selfId = model?.settings.deviceId ?? ""
    gatewayProbeTask = Task { @MainActor [weak self] in
      guard let self = self else { return }
      defer {
        self.gatewayProbing = false
        self.gatewayProbeTask = nil
      }
      let armedTok = self.activeArmedSessionToken() ?? ""
      let found: PeerInfo?
      if let finder = self.gatewayHostFinder {
        found = await finder(selfId)
      } else {
        let gwFound = await HostDiscovery.findGatewayHost(
          selfId: selfId,
          wifiInterfaces: self.interfaceProvider?(),
          probeExtendedPorts: !armedTok.isEmpty)
        if let gwFound = gwFound {
          found = gwFound
        } else if ServicesModel.shouldFallbackToSubnetDiscovery(
          userInitiated: userInitiated,
          hasArmedToken: !armedTok.isEmpty,
          currentWifiIPs: current,
          armedTokenWifiIPs: self.armedTokenWifiIPs)
        {
          // Android 15-17 LOHS randomizes the host octet (non-.1 gateway): fall back to UDP MFP1
          // + bounded /24 scan on en0 (scoped to expectedPeerId when armed via BLE).
          found = await HostDiscovery.findHost(
            expectedId: armedTok.isEmpty ? nil : self.armedTokenPeerId,
            selfId: selfId,
            deviceName: self.model?.settings.deviceName ?? "iPhone",
            wifiInterfaces: self.interfaceProvider?(),
            gatewayTimeout: 0.45,
            scanTimeout: 0.45,
            scanConcurrency: 48,
            enableUdpQuery: true)
        } else {
          found = nil
        }
      }
      guard let host = found else {
        if userInitiated {
          self.model?.show(L10n.tr(.toastNoFilesHostOnWifi))
        }
        return
      }
      self.discovery?.upsert(host)
      self.append(L10n.fmt(.logFoundOnGatewayFmt, host.name, host.host, Int(host.port)))
      var announced = await self.announceSelfToHotspotHost(host, token: armedTok)
      if !announced && !armedTok.isEmpty {
        // Fallback for an unrelated open Hotspot Direct host when a stale BLE token is armed.
        announced = await self.announceSelfToHotspotHost(host, token: "")
      }
      if announced, !current.isEmpty {
        self.probedWifiIPs.formUnion(current)
      }
      self.model?.show(
        announced
          ? L10n.fmt(.toastConnectedReadyFmt, host.name)
          : L10n.fmt(.toastConnectedFmt, host.name))
    }
  }

  /// Starts this iPhone's HTTP receiver (ephemeral unless the user already runs it), advertises it
  /// (Bonjour + UDP `MFP1`), and best-effort `POST /api/peer/announce` to the hotspot host so it
  /// immediately lists this iPhone under "Joined devices" with a Send button.
  @discardableResult
  public func announceSelfToHotspotHost(_ host: PeerInfo, token: String) async -> Bool {
    guard let model = model, !host.host.isEmpty, host.port > 0 else { return false }
    let wasUserServerActive = (httpRunning || httpStarting) && !ephemeralHttpForHotspot
    let localPort: UInt16
    do {
      localPort = try await ensureHTTPStarted()
    } catch {
      append(L10n.fmt(.logCouldntStartHttpFmt, error.localizedDescription))
      return false
    }
    if !wasUserServerActive {
      ephemeralHttpForHotspot = true
    }
    discovery?.triggerQueryBurst()
    for attempt in 1...3 {
      do {
        _ = try await PeerSender.announce(
          toHost: host.host,
          port: host.port,
          token: token,
          ownPort: localPort,
          id: model.settings.deviceId,
          name: model.settings.deviceName,
          os: "ios",
          timeout: 3)
        append(
          L10n.fmt(.logAnnouncedToHostFmt, Int(localPort), host.name, host.host, Int(host.port)))
        holdEphemeralHttp(for: Self.hotspotPairHoldSeconds)
        return true
      } catch {
        append(L10n.fmt(.logAnnounceFailedFmt, host.name, attempt, error.localizedDescription))
        if let e = error as? PeerTransferError, case .tokenRejected = e { return false }
        if attempt < 3 { try? await Task.sleep(nanoseconds: 700_000_000) }
      }
    }
    return false
  }

  // MARK: iOS Personal Hotspot host (Wi-Fi QR → camera join → auto pair)

  /// How long an ephemeral hotspot receiver stays up after a successful pair / announce.
  public static let hotspotPairHoldSeconds: TimeInterval = 300

  /// Active Personal Hotspot interface (`bridge100` / `172.20.10.1`), if any.
  public var hotspotBridgeAddress: NetworkInterfaces.Address? {
    NetworkInterfaces.personalHotspotAddress(in: hotspotBridgeAddresses)
  }

  /// Open (token-less) announces are admitted while Hotspot Direct is on screen or whenever the
  /// Personal Hotspot `bridge*` interface is up — but only from inside its subnet(s).
  public var isOpenHotspotAnnounceDesired: Bool {
    isHotspotDirectPresented || !hotspotBridgeAddresses.isEmpty
  }

  /// Peers whose IPv4 lies inside an active Personal Hotspot `bridge*` subnet.
  public var hotspotJoinedPeers: [PeerInfo] {
    let subnets = hotspotBridgeAddresses.map(\.subnet)
    let own = Set(hotspotBridgeAddresses.map(\.address))
    guard !subnets.isEmpty else { return [] }
    return peers.filter { p in
      !p.host.isEmpty && !own.contains(p.host) && subnets.contains { $0.contains(p.host) }
    }
  }

  /// Re-reads interfaces (`bridge*` status, HTTP URLs) and re-applies the open announce gate.
  public func refreshTransferAddresses() {
    let all = interfaceProvider?() ?? NetworkInterfaces.ipv4Addresses()
    let bridges = NetworkInterfaces.personalHotspotAddresses(in: all)
    if bridges != hotspotBridgeAddresses {
      if let b = NetworkInterfaces.personalHotspotAddress(in: bridges) {
        append(L10n.fmt(.logHotspotActiveFmt, b.address, Int(b.prefixLength), b.interface))
      } else if !hotspotBridgeAddresses.isEmpty {
        append(L10n.tr(.logHotspotGone))
      }
      hotspotBridgeAddresses = bridges
    }
    if let h = http, h.isRunning, h.port > 0 {
      let urls = h.urls
      if urls != httpURLs { httpURLs = urls }
    }
    ensureFTPListening()
    applyOpenHotspotAnnounce()
  }

  private func applyOpenHotspotAnnounce() {
    http?.setOpenHotspotAnnounce(
      enabled: isOpenHotspotAnnounceDesired,
      allowedSubnets: hotspotBridgeAddresses.map(\.subnet))
  }

  /// Called by the Hotspot Direct sheet on appear / disappear.
  public func setHotspotDirectPresented(_ presented: Bool) {
    guard presented != isHotspotDirectPresented else { return }
    isHotspotDirectPresented = presented
    refreshTransferAddresses()
    if !presented {
      scheduleEphemeralHttpStopIfNeeded()
    }
  }

  private func holdEphemeralHttp(for seconds: TimeInterval) {
    let until = Date().addingTimeInterval(seconds)
    if let cur = ephemeralHoldUntil, cur > until { return }
    ephemeralHoldUntil = until
  }

  /// BLE-token or open `bridge*` announce: list the peer right away, then confirm it via
  /// `GET /api/peer/info` (its HTTP server may have only just bound).
  private func handleAnnouncement(_ ann: PeerAnnouncement) {
    append(
      L10n.fmt(
        ann.open ? .logPeerAnnouncedHotspotFmt : .logPeerAnnouncedFmt,
        ann.name, ann.ip, Int(ann.port))
    )
    discovery?.upsert(
      PeerInfo(
        id: ann.id, name: ann.name, host: ann.ip, port: ann.port, source: .qr, platform: ann.os))
    refreshTransferAddresses()
    holdEphemeralHttp(for: Self.hotspotPairHoldSeconds)
    Task { @MainActor [weak self] in
      _ = await self?.probeAnnouncedPeer(ann)
    }
  }

  /// Probes `http://<ann.ip>:<ann.port>/api/peer/info` up to 3× (300 ms apart) and upserts the
  /// verified peer pinned to the announced socket address.
  @discardableResult
  public func probeAnnouncedPeer(_ ann: PeerAnnouncement) async -> PeerInfo? {
    for attempt in 1...3 {
      let found: PeerInfo?
      if let prober = announcedPeerProber {
        found = await prober(ann.ip, ann.port)
      } else {
        found = try? await PeerDiscovery.probe(host: ann.ip, port: ann.port, timeout: 2)
      }
      if var p = found {
        p.host = ann.ip
        p.port = ann.port
        p.source = .qr
        if p.platform == nil, !ann.os.isEmpty { p.platform = ann.os }
        if p.id != ann.id { discovery?.remove(id: ann.id) }
        discovery?.upsert(p)
        append(L10n.fmt(.logVerifiedPeerFmt, p.name, p.host, Int(p.port)))
        return p
      }
      if attempt < 3 { try? await Task.sleep(nanoseconds: announceProbeRetryDelayNanos) }
    }
    append(L10n.fmt(.logAnnouncedNoReplyFmt, ann.name, ann.ip, Int(ann.port)))
    return nil
  }

  /// Stages files picked from the system document picker into a temporary folder and sends
  /// them to `peer` (Hotspot Direct ▸ Joined Devices ▸ Send…).
  public func sendPickedFiles(_ urls: [URL], to peer: PeerInfo) {
    guard !urls.isEmpty else { return }
    let staging = FileManager.default.temporaryDirectory
      .appendingPathComponent("hotspot-send-\(UUID().uuidString)", isDirectory: true)
    var names: [String] = []
    do {
      try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
      for url in urls {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var name = url.lastPathComponent
        var n = 2
        while names.contains(name) {
          name =
            "\(url.deletingPathExtension().lastPathComponent) \(n)"
            + (url.pathExtension.isEmpty ? "" : ".\(url.pathExtension)")
          n += 1
        }
        try FileManager.default.copyItem(at: url, to: staging.appendingPathComponent(name))
        names.append(name)
      }
    } catch {
      model?.show(L10n.fmt(.toastCouldntReadFilesFmt, error.localizedDescription))
      return
    }
    let fs = LocalFileSystem(id: "hotspot-send", displayName: "Selected Files", rootURL: staging)
    retainSendScratchDirectory(staging)
    send(names.map { VfsItem(fs: fs, path: "/\($0)") }, to: peer)
  }

  /// Retains a temporary outbox/staging directory until the active (or Android-LOHS hotspot-queued)
  /// send finishes or is cancelled, preventing premature cleanup when `SendToDeviceSheet` closes.
  public func retainSendScratchDirectory(_ dir: URL) {
    if !retainedSendScratchDirs.contains(dir) {
      retainedSendScratchDirs.append(dir)
    }
  }

  /// True while a send is active OR queued waiting for Android LOHS hotspot handoff.
  public var hasActiveOrQueuedSend: Bool {
    sendingTo != nil || sendTask != nil || queuedHotspotSendItems != nil
      || queuedHotspotSendVfsItems != nil || activeHotspotJoinTask != nil
  }

  /// Test-visible count of retained temporary outbox directories.
  public var retainedSendScratchCount: Int { retainedSendScratchDirs.count }

  private func releaseRetainedSendScratchDirectories() {
    let dirs = retainedSendScratchDirs
    retainedSendScratchDirs.removeAll()
    for dir in dirs {
      try? FileManager.default.removeItem(at: dir)
    }
  }

  /// Stages photos/videos picked from the zero-permission system `PhotosPicker` via streaming
  /// `FileRepresentation` (never loads 4K videos into RAM) and sends them to `peer`.
  public func sendPickedPhotos(_ picked: [PhotosPickerItem], to peer: PeerInfo) {
    guard !picked.isEmpty, let model = model else { return }
    let title = L10n.fmt(.galleryPreparingItemsFmt, picked.count)
    model.runOperation(title: title) { progress in
      let staging = PhotoAssetExporter.defaultOutboxBaseURL()
        .appendingPathComponent(
          "transfer-photos-\(UUID().uuidString.lowercased())", isDirectory: true)
      try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
      var names: [String] = []
      var used = Set<String>()
      for (idx, item) in picked.enumerated() {
        try Task.checkCancellation()
        if let pickedFile = try? await item.loadTransferable(type: PickedMediaFile.self) {
          defer { pickedFile.cleanup() }
          let ext =
            pickedFile.url.pathExtension.isEmpty
            ? (item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg")
            : pickedFile.url.pathExtension
          let baseName = pickedFile.url.deletingPathExtension().lastPathComponent
          let stem = baseName.isEmpty ? "Photo_\(idx + 1)" : baseName
          let name = VfsPath.uniqueName("\(stem).\(ext)") {
            used.contains($0.lowercased())
          }
          used.insert(name.lowercased())
          let dst = staging.appendingPathComponent(name)
          do {
            try FileManager.default.moveItem(at: pickedFile.url, to: dst)
          } catch {
            try FileManager.default.copyItem(at: pickedFile.url, to: dst)
          }
          names.append(name)
        }
        progress(
          OperationProgress(
            title: title,
            currentItem: names.last ?? "",
            processedItems: idx + 1,
            totalItems: picked.count))
      }
      guard !names.isEmpty else {
        try? FileManager.default.removeItem(at: staging)
        throw MediaSourceError.exportFailed(L10n.tr(.galleryItemUnavailable))
      }
      let fs = LocalFileSystem(
        id: "photos-send", displayName: L10n.tr(.galleryPhotos), rootURL: staging)
      let vfsItems = names.map { VfsItem(fs: fs, path: "/\($0)") }
      await MainActor.run {
        self.retainSendScratchDirectory(staging)
        self.send(vfsItems, to: peer)
      }
      return nil
    }
  }

  /// Saves received media files (from peer HTTP/BLE transfer) directly into iOS Photos via
  /// `.addOnly`.
  public func saveReceivedMediaToPhotos(paths: [String], fileSystem: VirtualFileSystem) {
    guard let model = model else { return }
    let items = paths.map { VfsItem(fs: fileSystem, path: $0) }
    guard !items.isEmpty else { return }
    model.runOperation(title: L10n.tr(.gallerySaveToPhotos)) { progress in
      let res = try await PhotosImporter.importVfsItems(
        items,
        materialize: { try await AppModel.materialize($0) },
        progress: progress)
      return L10n.fmt(.gallerySavedToPhotosFmt, res.savedCount)
    }
  }

  // MARK: Keep-alive while transfers or servers run

  private var hasUIApplication: Bool { Bundle.main.bundlePath.hasSuffix(".app") }

  private func updateIdleTimerDisabled() {
    #if canImport(UIKit)
      guard hasUIApplication else { return }
      UIApplication.shared.isIdleTimerDisabled = (keepAliveRefs > 0 || httpRunning || ftpRunning)
    #endif
  }

  private func beginTransferKeepAlive() {
    keepAliveRefs += 1
    updateIdleTimerDisabled()
    guard keepAliveRefs == 1, hasUIApplication else {
      diagnosticLog.log("APP", "beginTransferKeepAlive refs=\(keepAliveRefs)")
      return
    }
    if keepAliveTaskId == .invalid {
      keepAliveTaskId = UIApplication.shared.beginBackgroundTask(
        withName: "MiniFileTransfer"
      ) { [weak self] in
        Task { @MainActor in
          self?.diagnosticLog.log("APP", "transferKeepAlive background task expired")
          self?.endKeepAliveBackgroundTask()
        }
      }
      diagnosticLog.log(
        "APP",
        "beginTransferKeepAlive refs=\(keepAliveRefs) bgTask=\(keepAliveTaskId.rawValue) bgRemaining=\(DiagnosticLog.formatBackgroundTime(UIApplication.shared.backgroundTimeRemaining))"
      )
    }
  }

  private func endTransferKeepAlive() {
    keepAliveRefs = max(0, keepAliveRefs - 1)
    updateIdleTimerDisabled()
    diagnosticLog.log("APP", "endTransferKeepAlive refs=\(keepAliveRefs)")
    guard keepAliveRefs == 0, hasUIApplication else { return }
    endKeepAliveBackgroundTask()
  }

  private func endKeepAliveBackgroundTask() {
    guard keepAliveTaskId != .invalid else { return }
    let id = keepAliveTaskId
    keepAliveTaskId = .invalid
    diagnosticLog.log("APP", "endKeepAliveBackgroundTask bgTask=\(id.rawValue)")
    UIApplication.shared.endBackgroundTask(id)
  }

  // MARK: L2CAP CoC receive (Android → iPhone, zero QR / zero password)

  private func runIncomingL2cap(_ link: L2capLink) {
    guard let model = model, receiveProgress == nil else {
      ble.finishIncomingL2cap()
      return
    }
    let channel = link.makeStreamChannel()
    receiveL2cap(
      over: channel, token: link.token, peerName: link.peerName,
      files: link.files, bytes: link.bytes, fileSystem: model.localFS
    ) { [weak self] in
      self?.ble.finishIncomingL2cap()
    }
  }

  /// Runs an `MFL2` receive session into `/Received` (exposed for tests over in-memory channels).
  public func receiveL2cap(
    over channel: MFL2Channel, token: String, peerName: String, files: Int, bytes: Int64,
    fileSystem: VirtualFileSystem, completion: (@MainActor () -> Void)? = nil
  ) {
    let cancel = MFL2CancelToken()
    l2capReceiveCancel = cancel
    // The BLE token is single-use: it now belongs to this L2CAP session, not HTTP.
    if !token.isEmpty {
      clearArmedReceiverToken(matching: token)
    } else {
      clearAllArmedReceiverTokens()
    }
    receiveProgress = PeerReceiveProgress(
      sessionId: "l2cap", device: peerName, filesDone: 0, totalFiles: files, bytesDone: 0,
      totalBytes: bytes, currentItem: "")
    append(L10n.fmt(.logReceivingBluetoothFmt, peerName))
    beginTransferKeepAlive()
    Task { @MainActor [weak owner = self] in
      let outcome = await Task.detached { [weak owner] () -> Result<MFL2ReceiveResult, Error> in
        do {
          let r = try await MFL2Receiver.receive(
            channel: channel, fileSystem: fileSystem, inboxDir: "Received",
            expectedToken: token, cancel: cancel,
            progress: { [weak owner] p in
              Task { @MainActor in
                guard let owner = owner, owner.l2capReceiveCancel === cancel else { return }
                owner.receiveProgress = p
              }
            })
          return .success(r)
        } catch {
          return .failure(error)
        }
      }.value
      guard let self = owner else { return }
      if self.l2capReceiveCancel === cancel { self.l2capReceiveCancel = nil }
      self.receiveProgress = nil
      self.endTransferKeepAlive()
      switch outcome {
      case .success(let r):
        self.append(
          L10n.fmt(.logBluetoothCompleteFmt, r.files, ByteFormat.string(r.bytes), peerName)
        )
        let mediaPaths = r.savedPaths.filter {
          ExportNaming.isSupportedMediaFilename(VfsPath.name($0))
        }
        if !mediaPaths.isEmpty {
          self.model?.show(
            L10n.fmt(.toastReceivedIntoFmt, r.files),
            actionLabel: L10n.tr(.gallerySaveToPhotos)
          ) { [weak self] in
            self?.saveReceivedMediaToPhotos(paths: mediaPaths, fileSystem: fileSystem)
          }
        } else {
          self.model?.show(L10n.fmt(.toastReceivedIntoFmt, r.files))
        }
      case .failure(let error):
        if (error as? MFL2Error) == .cancelled {
          self.append(L10n.fmt(.logBluetoothCancelledFmt, peerName))
          self.model?.show(L10n.tr(.toastIncomingCancelled))
        } else {
          self.append(
            L10n.fmt(.logBluetoothFailedFmt, peerName, error.localizedDescription))
          self.model?.show(L10n.fmt(.toastIncomingEndedFmt, error.localizedDescription))
        }
      }
      NotificationCenter.default.post(name: .miniFileDidChange, object: nil)
      completion?()
      self.scheduleEphemeralHttpStopIfNeeded()
    }
  }

  public var isReceivingViaBluetooth: Bool { l2capReceiveCancel != nil }

  public func clearLog() {
    log.removeAll()
  }

  private func append(_ line: String, diagnostic: String? = nil, ringTag: String? = "APP") {
    let text = diagnostic ?? line
    if let ringTag {
      VibeDiagnosticLog.shared.log(ringTag, DiagnosticLogRedactor.redact(text))
    }
    diagnosticLog.log(ringTag ?? "APP", text)
    let stamp = Date().formatted(date: .omitted, time: .standard)
    log.insert("\(stamp)  \(line)", at: 0)
    if log.count > 200 { log.removeLast(log.count - 200) }
  }

  private func fail(_ message: String) {
    lastError = message
    append(message)
    model?.show(message)
  }

  private var appVersion: String {
    Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.3.5"
  }

  private var appBuild: Int {
    if let s = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
      let n = Int(s)
    {
      return n
    }
    return 10306
  }

  public var effectiveHttpPort: UInt16 {
    if let h = http, h.isRunning, h.port > 0 { return h.port }
    return model?.settings.httpPort ?? PeerProtocol.defaultHttpPort
  }

  // MARK: HTTP server

  public func startHTTP() {
    shouldKeepHttpRunning = true
    ephemeralHttpForHotspot = false
    ephemeralHttpStopTask?.cancel()
    ephemeralHttpStopTask = nil
    Task {
      do {
        _ = try await ensureHTTPStarted()
      } catch is CancellationError {
        // Cancelled by stopHTTP().
      } catch {
        fail(L10n.fmt(.toastHttpServerFailedFmt, error.localizedDescription))
      }
    }
  }

  /// Returns the currently armed receiver session token if it has not expired.
  public func activeArmedSessionToken() -> String? {
    guard let armed = armedSessionToken else { return nil }
    guard armed.expiresAt.timeIntervalSinceNow > 0 else {
      armedSessionToken = nil
      return nil
    }
    return armed.value
  }

  /// Returns `true` while the running HTTP server has an active non-locking BLE pre-approval token.
  public var hasActiveHttpPreApprovedBeginToken: Bool {
    http?.hasActivePreApprovedBeginToken ?? false
  }

  /// Returns `true` while the running HTTP server has an active locking session token.
  public var hasActiveHttpSessionToken: Bool {
    http?.peerReceiver.hasActiveSessionToken ?? false
  }

  private func clearArmedReceiverToken(matching token: String) {
    let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    http?.clearPreApprovedBeginToken(matching: trimmed)
    if let armed = armedSessionToken, PeerToken.constantTimeEqual(armed.value, trimmed) {
      armedResumeRetryTask?.cancel()
      armedResumeRetryTask = nil
      armedSessionToken = nil
      armedTokenWifiIPs.removeAll()
      armedTokenPeerId = nil
      hadReceiverHotspotJoin = false
    }
  }

  private func clearAllArmedReceiverTokens() {
    armedResumeRetryTask?.cancel()
    armedResumeRetryTask = nil
    if let tok = armedSessionToken?.value {
      http?.clearPreApprovedBeginToken(matching: tok)
    } else {
      http?.clearPreApprovedBeginToken()
    }
    armedSessionToken = nil
    armedTokenWifiIPs.removeAll()
    armedTokenPeerId = nil
    hadReceiverHotspotJoin = false
  }

  private func armReceiverSessionToken(
    _ token: String, ttl: TimeInterval = PeerProtocol.defaultTokenTTL, preApproved: Bool,
    expectedPeerId: String? = nil
  ) {
    guard !token.isEmpty, ttl > 0 else { return }
    ephemeralHttpStopTask?.cancel()
    ephemeralHttpStopTask = nil
    let isSameToken = (armedSessionToken?.value == token)
    armedSessionToken = ArmedSessionToken(
      value: token, expiresAt: Date().addingTimeInterval(ttl), preApproved: preApproved)
    if !isSameToken || armedTokenWifiIPs.isEmpty {
      armedTokenWifiIPs = currentWifiStationIPs()
    }
    let resolvedPeerId = expectedPeerId ?? ble.activeResponderPeerId
    if let peerId = resolvedPeerId, !peerId.isEmpty {
      armedTokenPeerId = peerId
    } else if !isSameToken {
      armedTokenPeerId = nil
    }
    if !isSameToken {
      probedWifiIPs.removeAll()
    }
    http?.armPreApprovedBeginToken(token, ttl: ttl)
  }

  private func rearmActiveSessionTokenIfNeeded(on server: HttpFileServer) {
    guard let armed = armedSessionToken else { return }
    let remaining = armed.expiresAt.timeIntervalSinceNow
    guard remaining > 0 else {
      armedSessionToken = nil
      return
    }
    server.armPreApprovedBeginToken(armed.value, ttl: remaining)
  }

  private func resolvedShareFileSystem(model: AppModel) -> VirtualFileSystem {
    let normalized = VfsPath.normalize(model.settings.httpShareRootPath)
    if normalized != "/", let url = model.localFS.localURL(for: normalized) {
      var isDir: ObjCBool = false
      if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
        return LocalFileSystem(
          id: "share", displayName: VfsPath.name(normalized), rootURL: url)
      }
    }
    return model.localFS
  }

  /// Starts `HttpFileServer` if not running (or restarts it if its socket died while backgrounded) and returns bound port.
  /// Concurrent callers share the in-flight startup `Task` so returning from Settings/Camera never races two listeners.
  @discardableResult
  public func ensureHTTPStarted() async throws -> UInt16 {
    if let existing = http, existing.isRunning, existing.port > 0 {
      httpRunning = true
      httpStarting = false
      httpURLs = existing.urls
      discovery?.httpPort = existing.port
      discovery?.isAdvertisingServer = isDiscoverable
      rearmActiveSessionTokenIfNeeded(on: existing)
      updateIdleTimerDisabled()
      return existing.port
    }
    if let inFlight = httpStartTask {
      let port = try await inFlight.value
      if let h = http {
        rearmActiveSessionTokenIfNeeded(on: h)
      }
      return port
    }
    if let stale = http {
      stale.stop()
      http = nil
      httpRunning = false
    }
    guard let model = model else {
      throw NetError.protocolError("App model not attached")
    }
    httpStarting = true
    httpUploadsCount = 0
    httpDownloadsCount = 0
    let s = model.settings
    append(L10n.fmt(.logStartingHttpFmt, Int(s.httpPort)))
    var config = HttpServerConfig()
    config.port = s.httpPort
    config.readOnly = s.httpReadOnly
    config.pin = s.httpPin.isEmpty ? nil : s.httpPin
    config.deviceName = s.deviceName
    config.deviceId = s.deviceId
    config.appVersion = appVersion
    config.advertiseBonjour = isDiscoverable
    config.includePeerToPeer = true
    config.lanOnly = true
    config.peerReceiveEnabled = isDiscoverable
    config.showHiddenFiles = s.showHidden

    let server = HttpFileServer(fileSystem: resolvedShareFileSystem(model: model), config: config)
    server.approvalHandler = { [weak self] offer in
      guard let self = self else { return false }
      let confirm = await MainActor.run { self.model?.settings.peerConfirmReceive ?? true }
      if !confirm { return true }
      return await self.requestApproval(offer)
    }
    server.onEvent = { [weak self, weak server] event in
      Task { @MainActor in
        guard let self = self, let server = server, self.http === server else { return }
        self.handle(event)
      }
    }
    rearmActiveSessionTokenIfNeeded(on: server)
    http = server
    if interfaceProvider == nil {
      server.peerReceiver.liveOpenAnnounceSubnets = {
        NetworkInterfaces.personalHotspotAddresses().map(\.subnet)
      }
    }
    refreshTransferAddresses()

    httpStartGeneration &+= 1
    let gen = httpStartGeneration
    let task = Task<UInt16, Error> { @MainActor [weak self] in
      guard let self = self else {
        server.stop()
        throw CancellationError()
      }
      defer {
        if self.httpStartGeneration == gen {
          self.httpStartTask = nil
        }
      }
      do {
        let port = try await server.start()
        guard self.http === server else {
          server.stop()
          throw CancellationError()
        }
        self.rearmActiveSessionTokenIfNeeded(on: server)
        self.shouldKeepHttpRunning = true
        self.httpStarting = false
        self.httpRunning = true
        self.httpURLs = server.urls
        self.updateIdleTimerDisabled()
        self.discovery?.httpPort = port
        self.discovery?.readOnly = s.httpReadOnly
        self.discovery?.isAdvertisingServer = self.isDiscoverable
        self.discovery?.triggerQueryBurst()
        self.append(L10n.fmt(.logHttpListeningFmt, Int(port)))
        return port
      } catch {
        if self.http === server {
          self.http = nil
          self.httpStarting = false
          self.httpRunning = false
          self.updateIdleTimerDisabled()
          self.discovery?.isAdvertisingServer = false
        }
        throw error
      }
    }
    httpStartTask = task
    return try await task.value
  }

  public func stopHTTP() {
    httpStartGeneration &+= 1
    httpStartTask?.cancel()
    httpStartTask = nil
    armedResumeRetryTask?.cancel()
    armedResumeRetryTask = nil
    shouldKeepHttpRunning = false
    armedSessionToken = nil
    armedTokenWifiIPs.removeAll()
    armedTokenPeerId = nil
    hadReceiverHotspotJoin = false
    ephemeralHttpForHotspot = false
    ephemeralHoldUntil = nil
    ephemeralHttpStopTask?.cancel()
    ephemeralHttpStopTask = nil
    httpStarting = false
    let drained = activeHttpReceiveSessions
    activeHttpReceiveSessions.removeAll()
    activeHttpReceiveSessionTokens.removeAll()
    for _ in drained { endTransferKeepAlive() }
    http?.stop()
    http = nil
    httpRunning = false
    httpURLs = []
    httpUploadsCount = 0
    httpDownloadsCount = 0
    updateIdleTimerDisabled()
    discovery?.isAdvertisingServer = false
    for (_, c) in approvals { c.resume(returning: false) }
    approvals.removeAll()
    pendingOffer = nil
    append(L10n.tr(.logHttpStopped), ringTag: "HTTP")
  }

  private func handle(_ event: HttpServerEvent) {
    switch event {
    case .started(let port): append(L10n.fmt(.logHttpStartedFmt, Int(port)), ringTag: "HTTP")
    case .stopped:
      let drained = activeHttpReceiveSessions
      activeHttpReceiveSessions.removeAll()
      activeHttpReceiveSessionTokens.removeAll()
      for _ in drained { endTransferKeepAlive() }
      if http?.isRunning != true {
        httpRunning = false
        httpURLs = []
        discovery?.isAdvertisingServer = false
        updateIdleTimerDisabled()
      }
    case .request(let method, let path, let status, let client):
      // Keep 2xx/3xx per-request traffic out of the always-on ring buffer so gallery / WebUI loads
      // do not run redaction regexes on every request or evict domain breadcrumbs.
      append("\(client) \(method) \(path) → \(status)", ringTag: status >= 400 ? "HTTP" : nil)
    case .transfer(let upload, let path, let bytes, let client):
      append(
        "\(client) \(L10n.tr(upload ? .logUploaded : .logDownloaded)) \(path) (\(ByteFormat.string(bytes)))",
        ringTag: nil
      )
      if upload {
        httpUploadsCount += 1
        NotificationCenter.default.post(name: .miniFileDidChange, object: nil)
      } else {
        httpDownloadsCount += 1
      }
    case .peer(let p):
      switch p {
      case .offered(let o):
        append(L10n.fmt(.logPeerOfferedFmt, o.device, o.files), ringTag: "PEER")
      case .declined(let o):
        append(L10n.fmt(.logPeerDeclinedFmt, o.device), ringTag: "PEER")
      case .sessionStarted(let o, let matchedPreApprovedToken):
        armedResumeRetryTask?.cancel()
        armedResumeRetryTask = nil
        if let matchedTok = matchedPreApprovedToken {
          activeHttpReceiveSessionTokens[o.sessionId] = matchedTok
        }
        if activeHttpReceiveSessions.insert(o.sessionId).inserted {
          beginTransferKeepAlive()
        }
        append(L10n.fmt(.logReceivingFromFmt, o.device), ringTag: "PEER")
        if activeHotspotJoinTask?.role == .receiverFromAndroidHotspot {
          activeHotspotJoinTask = nil
        }
      case .progress(let pr):
        receiveProgress = pr
      case .fileReceived(let sessionId, let path, let bytes):
        append(L10n.fmt(.logReceivedFileFmt, path, ByteFormat.string(bytes)), ringTag: nil)
        if ExportNaming.isSupportedMediaFilename(VfsPath.name(path)) {
          receivedMediaPathsBySession[sessionId, default: []].append(path)
        }
      case .sessionEnded(let id, let ok, let files, let bytes):
        let mediaPaths = receivedMediaPathsBySession.removeValue(forKey: id) ?? []
        let endedMatchedToken = activeHttpReceiveSessionTokens.removeValue(forKey: id)
        if activeHttpReceiveSessions.remove(id) != nil {
          endTransferKeepAlive()
        }
        if let matchedTok = endedMatchedToken {
          clearArmedReceiverToken(matching: matchedTok)
        }
        receiveProgress = nil
        append(
          L10n.fmt(
            ok ? .logTransferCompleteFmt : .logTransferEndedFmt, files, ByteFormat.string(bytes)),
          ringTag: "PEER")
        if ok && !mediaPaths.isEmpty, let model = model {
          let shareFS = resolvedShareFileSystem(model: model)
          model.show(
            L10n.fmt(.toastReceivedIntoFmt, files),
            actionLabel: L10n.tr(.gallerySaveToPhotos)
          ) { [weak self] in
            self?.saveReceivedMediaToPhotos(paths: mediaPaths, fileSystem: shareFS)
          }
        } else {
          model?.show(
            ok ? L10n.fmt(.toastReceivedIntoFmt, files) : L10n.tr(.toastIncomingEnded))
        }
        NotificationCenter.default.post(name: .miniFileDidChange, object: nil)
        scheduleEphemeralHttpStopIfNeeded()
      case .sessionSuperseded(let oldId):
        // Idle duplicate pre-approved session dropped when Android retried `/api/peer/begin`
        // after a foreground re-announce: release its keep-alive ref without disturbing the
        // replacement transfer or showing a spurious "Incoming transfer ended" banner.
        activeHttpReceiveSessionTokens.removeValue(forKey: oldId)
        if activeHttpReceiveSessions.remove(oldId) != nil {
          endTransferKeepAlive()
        }
      case .announced(let ann):
        handleAnnouncement(ann)
      }
    }
  }

  private func scheduleEphemeralHttpStopIfNeeded() {
    guard ephemeralHttpForHotspot else { return }
    ephemeralHttpStopTask?.cancel()
    ephemeralHttpStopTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 15_000_000_000)
      while !Task.isCancelled {
        guard let self = self, self.ephemeralHttpForHotspot, self.receiveProgress == nil,
          self.activeArmedSessionToken() == nil,
          self.activeHttpReceiveSessions.isEmpty,
          self.activeHotspotJoinTask == nil
        else {
          return
        }
        // Never tear down while Hotspot Direct is on screen (dismissal reschedules) or while a
        // freshly auto-paired hotspot peer may still send to us.
        if self.isHotspotDirectPresented { return }
        let remaining = self.ephemeralHoldUntil?.timeIntervalSinceNow ?? 0
        if remaining > 0 {
          try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
          continue
        }
        self.stopHTTP()
        return
      }
    }
  }

  /// Suspends the HTTP peer-transfer request until the user accepts or declines.
  private func requestApproval(_ offer: PeerOffer) async -> Bool {
    await withCheckedContinuation { cont in
      approvals[offer.sessionId] = cont
      pendingOffer = offer
    }
  }

  public func respond(to offer: PeerOffer, accept: Bool) {
    if let c = approvals.removeValue(forKey: offer.sessionId) { c.resume(returning: accept) }
    if pendingOffer?.sessionId == offer.sessionId { pendingOffer = nil }
  }

  public func respondToBleOffer(accept: Bool) {
    if pendingBleOffer != nil {
      bleOfferDismissedAt = Date()
      pendingBleOffer = nil
    }
    Task { @MainActor in
      await ble.respondToIncomingOffer(accept: accept)
    }
  }

  public func cancelReceive() {
    clearAllArmedReceiverTokens()
    http?.peerReceiver.cancelAll()
    l2capReceiveCancel?.cancel()
    receiveProgress = nil
  }

  // MARK: FTP server

  public func startFTP() {
    guard let model = model, ftp == nil else {
      append(L10n.tr(self.model == nil ? .logFtpNotReadyNoModel : .logFtpNotReadyStarting))
      return
    }
    ftpStarting = true
    append(L10n.fmt(.logStartingFtpFmt, Int(model.settings.ftpPort)), ringTag: "FTP")
    // HTTP & FTP share one Read-only switch (`httpReadOnly` is the source of truth).
    if model.settings.ftpReadOnly != model.settings.httpReadOnly {
      model.settings.ftpReadOnly = model.settings.httpReadOnly
    }
    let s = model.settings
    let config = FtpServer.Configuration(
      port: s.ftpPort, allowAnonymous: s.ftpAnonymous, username: s.ftpUsername,
      password: s.ftpPassword, readOnly: s.httpReadOnly, advertiseBonjour: true)
    let server = FtpServer(root: resolvedShareFileSystem(model: model), configuration: config)
    server.onEvent = { [weak self, weak server] event in
      Task { @MainActor in
        let ftpRingTag: String?
        switch event {
        case .started, .stopped, .listenerLost, .clientRejected, .loginFailed, .transferFailed,
          .error:
          ftpRingTag = "FTP"
        case .clientConnected, .clientDisconnected, .loginSucceeded, .fileOperation,
          .transferCompleted:
          ftpRingTag = nil
        }
        self?.append(event.message, ringTag: ftpRingTag)
        self?.ftpClients = server?.activeSessionCount ?? 0
        if case .transferCompleted = event {
          NotificationCenter.default.post(name: .miniFileDidChange, object: nil)
        }
        if case .listenerLost = event {
          // iOS reclaimed the listening socket (typically while backgrounded): rebind so the
          // advertised `ftp://` URL never points at a dead port.
          self?.ensureFTPListening()
        }
      }
    }
    ftp = server
    Task {
      do {
        let port = try await server.start()
        ftpStarting = false
        ftpRunning = true
        ftpURLs = currentFtpURLs(port: port)
        updateIdleTimerDisabled()
      } catch {
        ftp = nil
        ftpStarting = false
        ftpRunning = false
        updateIdleTimerDisabled()
        fail(L10n.fmt(.toastFtpServerFailedFmt, error.localizedDescription))
      }
    }
  }

  /// `ftp://<ip>:<port>` for every LAN IPv4 interface (honors the `interfaceProvider` test hook).
  private func currentFtpURLs(port: UInt16) -> [String] {
    let all = interfaceProvider?() ?? NetworkInterfaces.ipv4Addresses()
    return all.map { "ftp://\($0.address):\(port)" }
  }

  private var ftpRestartTask: Task<Void, Never>?

  /// Rebinds the FTP listener if it died while file sharing is on (e.g. socket reclaimed in the
  /// background), keeping `ftpURLs` in sync with the real port. While still in the background the
  /// rebind waits for `handleAppBecameActive()` → `refreshTransferAddresses()`.
  public func ensureFTPListening() {
    let inBackground = hasUIApplication && UIApplication.shared.applicationState == .background
    guard ftpRunning, let server = ftp, !server.isRunning, ftpRestartTask == nil, !inBackground
    else {
      if ftpRunning, let server = ftp, server.isRunning, let p = server.port {
        let urls = currentFtpURLs(port: p)
        if urls != ftpURLs { ftpURLs = urls }
      }
      return
    }
    ftpRestartTask = Task { @MainActor [weak self] in
      defer { self?.ftpRestartTask = nil }
      do {
        let port = try await server.start()
        guard let self = self, self.ftp === server else { return }
        self.ftpURLs = self.currentFtpURLs(port: port)
      } catch {
        guard let self = self, self.ftp === server else { return }
        self.stopFTP()
        self.fail(L10n.fmt(.toastFtpServerFailedFmt, error.localizedDescription))
      }
    }
  }

  public func stopFTP() {
    ftpRestartTask?.cancel()
    ftpRestartTask = nil
    ftpStarting = false
    ftp?.stop()
    ftp = nil
    ftpRunning = false
    ftpURLs = []
    ftpClients = 0
    updateIdleTimerDisabled()
  }

  // MARK: Unified HTTP & FTP file sharing (one switch, shared Read-only)

  public var fileSharingRunning: Bool { httpRunning || ftpRunning }
  public var fileSharingStarting: Bool { httpStarting || ftpStarting }

  /// Sets the shared HTTP & FTP Read-only flag (applied live to a running HTTP server; FTP picks
  /// it up on its next start).
  public func setSharedReadOnly(_ readOnly: Bool) {
    model?.settings.httpReadOnly = readOnly
    model?.settings.ftpReadOnly = readOnly
    discovery?.readOnly = readOnly
    if let h = http {
      var cfg = h.config
      cfg.readOnly = readOnly
      h.config = cfg
    }
  }

  /// Starts both the HTTP and FTP servers with the shared Read-only setting.
  public func startFileSharing() {
    if let model = model, model.settings.ftpReadOnly != model.settings.httpReadOnly {
      model.settings.ftpReadOnly = model.settings.httpReadOnly
    }
    // Idempotent: reuses a running / in-flight HTTP server and promotes an ephemeral hotspot
    // receiver to the user's server so it is never auto-stopped.
    startHTTP()
    if ftp == nil {
      startFTP()
    }
  }

  /// Stops both the HTTP and FTP servers.
  public func stopFileSharing() {
    stopHTTP()
    stopFTP()
  }

  // MARK: Peers (LAN + Bonjour/AWDL + UDP MFP1 + BLE)

  private func startDiscovery() {
    guard let model = model else { return }
    let d = PeerDiscovery(
      selfId: model.settings.deviceId, deviceName: model.settings.deviceName,
      httpPort: model.settings.httpPort, appVersion: appVersion,
      readOnly: model.settings.httpReadOnly)
    d.onChange = { [weak self] list in
      Task { @MainActor in
        guard let self = self else { return }
        self.lanPeers = list
        self.recomputeMergedPeers()
      }
    }
    d.start(browseBonjour: true, udpBeacons: true)
    discovery = d
  }

  public func addManualPeer(_ text: String) async {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if let qr = QrPayloads.parse(trimmed) {
      handleScannedQr(qr)
      return
    }
    guard let d = discovery else { return }
    do {
      let p = try await d.addManual(trimmed)
      model?.show(L10n.fmt(.toastAddedFmt, p.name))
    } catch {
      model?.show(L10n.fmt(.toastCouldntReachFmt, trimmed, error.localizedDescription))
    }
  }

  public func removePeer(_ p: PeerInfo) {
    discovery?.remove(id: p.id)
  }

  public func scanSubnet() {
    guard let d = discovery, !scanning else { return }
    scanning = true
    d.triggerQueryBurst()
    let port = model?.settings.httpPort ?? 8080
    Task {
      let found = await d.scanSubnet(port: port)
      scanning = false
      model?.show(
        found.isEmpty ? L10n.tr(.toastNoDevicesFound) : L10n.fmt(.toastFoundDevicesFmt, found.count)
      )
    }
  }

  // MARK: QR & Hotspot Join Workflows

  public func handleScannedQr(_ payload: QrPayload, pendingItems: [VfsItem]? = nil) {
    switch payload {
    case .wifi(let w):
      queuedHotspotSendVfsItems = pendingItems
      presentHotspotJoinTask(
        HotspotJoinTask(
          role: .qrHotspotJoin,
          ssid: w.ssid,
          password: w.password,
          sec: w.sec))

    case .hotspot(let h):
      queuedHotspotSendVfsItems = pendingItems
      presentHotspotJoinTask(
        HotspotJoinTask(
          role: .qrHotspotJoin,
          ssid: h.ssid,
          password: h.password,
          sec: h.sec,
          hostIp: h.ip,
          hostPort: h.port,
          expectedPeerId: h.id,
          peerName: h.name,
          token: h.tok))

    case .peer(let p):
      Task {
        await connectDirectEndpoint(
          host: p.ip, port: p.port, fallbackName: p.name, pendingItems: pendingItems)
      }

    case .http(let u):
      Task {
        await connectDirectEndpoint(
          host: u.host, port: u.port, fallbackName: nil, pendingItems: pendingItems)
      }
    }
  }

  private func connectDirectEndpoint(
    host: String, port: UInt16, fallbackName: String?, pendingItems: [VfsItem]?
  ) async {
    do {
      var probed = try await PeerDiscovery.probe(host: host, port: port, timeout: 4)
      probed.source = .qr
      discovery?.upsert(probed)
      if let items = pendingItems, !items.isEmpty {
        send(items, to: probed)
      } else {
        model?.show(L10n.fmt(.toastConnectedFmt, probed.name))
      }
    } catch {
      let target = fallbackName ?? "\(host):\(port)"
      model?.show(L10n.fmt(.toastCouldntConnectFmt, target, error.localizedDescription))
    }
  }

  /// Invoked by `HotspotJoinGuideView` once `en0` joined the hotspot and `HostDiscovery` verified the peer.
  public func completeHotspotJoin(foundPeer: PeerInfo, task: HotspotJoinTask) async throws {
    discovery?.upsert(foundPeer)
    discovery?.triggerQueryBurst()
    if let ownWifi = HostDiscovery.wifiStationAddresses().first {
      await ble.notifyCentralJoined(ownIp: ownWifi.address)
    }
    let precollected = queuedHotspotSendItems
    let pendingVfs = queuedHotspotSendVfsItems
    queuedHotspotSendItems = nil
    queuedHotspotSendVfsItems = nil
    activeHotspotJoinTask = nil

    if let sendItems = precollected, !sendItems.isEmpty {
      startCollectedSend(
        sendItems, to: foundPeer, notifyBleDone: task.role == .senderToAndroidHotspot)
    } else if let vfsItems = pendingVfs, !vfsItems.isEmpty {
      send(vfsItems, to: foundPeer)
    } else {
      if sendingTo == nil && sendTask == nil {
        releaseRetainedSendScratchDirectories()
      }
      // Scanned the Android Hotspot Direct QR to connect / RECEIVE: start our receiver and
      // announce it so the Android host immediately lists this iPhone with a Send button.
      let announced = await announceSelfToHotspotHost(foundPeer, token: task.token ?? "")
      model?.show(
        announced
          ? L10n.fmt(.toastConnectedReadyFmt, foundPeer.name)
          : L10n.fmt(.toastConnectedFmt, foundPeer.name))
    }
  }

  /// Invoked by `HotspotJoinGuideView` (`lohs-s`) to verify/restart HTTP server, arm `tok`, and `POST /api/peer/announce`.
  public func announceReceiverToHotspotHost(task: HotspotJoinTask, ownIp: String) async throws {
    guard let model = model else { return }
    let defaultPort = task.hostPort ?? PeerProtocol.defaultHttpPort
    let tok = task.token ?? ""
    let wasUserServerActive = (httpRunning || httpStarting) && !ephemeralHttpForHotspot
    if !tok.isEmpty {
      armReceiverSessionToken(
        tok, ttl: PeerProtocol.defaultTokenTTL, preApproved: true,
        expectedPeerId: task.expectedPeerId)
    }
    let localPort = try await ensureHTTPStarted()
    if !wasUserServerActive {
      ephemeralHttpForHotspot = true
    }
    holdEphemeralHttp(for: Self.hotspotPairHoldSeconds)
    ble.notifyPeripheralReady(ownIp: ownIp, port: localPort)

    // Build candidate Android hotspot endpoints:
    // 1. Explicit BLE `hostIp` first when it matches `ownIp`'s /24 (or loopback in tests).
    // 2. Any already-discovered LAN/Bonjour/UDP peer on `ownIp`'s /24 (0 ms discovery).
    // 3. Derived DHCP gateway `<ownIp>.1` (handles legacy .1 LOHS when `hostIp` is empty).
    // 4. Mismatched `hostIp` as a last direct fallback.
    var candidates: [(host: String, port: UInt16, isGuessedGateway: Bool)] = []
    var seen = Set<String>()
    func addCandidate(
      _ host: String, _ port: UInt16, front: Bool = false, isGuessedGateway: Bool = false
    ) {
      let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, port > 0 else { return }
      let key = "\(trimmed):\(port)"
      guard seen.insert(key).inserted else { return }
      let entry = (trimmed, port, isGuessedGateway)
      if front {
        candidates.insert(entry, at: 0)
      } else {
        candidates.append(entry)
      }
    }

    let hintIp = task.hostIp?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let hintMatchesOwn =
      !hintIp.isEmpty && (hintIp == "127.0.0.1" || NetworkInterfaces.sameSubnet24(ownIp, hintIp))
    if hintMatchesOwn {
      addCandidate(hintIp, defaultPort)
    }

    // Reuse any already-discovered Bonjour/UDP peer on `ownIp`'s /24. When `expectedPeerId` is
    // known, only include matching peers so we never announce our BLE token to an unrelated host.
    let expectedIdLower =
      task.expectedPeerId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    let sameSubnetPeers = (discovery?.peers ?? []).filter { p in
      !p.host.isEmpty && p.port > 0 && p.host != ownIp
        && NetworkInterfaces.sameSubnet24(ownIp, p.host)
    }
    if !expectedIdLower.isEmpty {
      for p in sameSubnetPeers {
        let pid = p.id.lowercased()
        let idMatches =
          pid == expectedIdLower || pid.hasPrefix(expectedIdLower)
          || expectedIdLower.hasPrefix(pid)
        if idMatches {
          addCandidate(p.host, p.port)
        }
      }
    } else {
      for p in sameSubnetPeers {
        addCandidate(p.host, p.port)
      }
    }

    if let gw = NetworkInterfaces.Address(
      interface: "en0", address: ownIp, netmask: "255.255.255.0"
    )
    .subnetGatewayGuess, gw != ownIp, ownIp != "127.0.0.1" {
      addCandidate(gw, defaultPort, isGuessedGateway: true)
    }
    if !hintIp.isEmpty && !hintMatchesOwn {
      addCandidate(hintIp, defaultPort)
    }

    let selfId = model.settings.deviceId
    let deviceName = model.settings.deviceName
    let probeWifi = [
      NetworkInterfaces.Address(interface: "en0", address: ownIp, netmask: "255.255.255.0")
    ]
    diagnosticLog.log(
      "HOTSPOT",
      "announceReceiverToHotspotHost ownIp=\(ownIp) localPort=\(localPort) tok=\(DiagnosticLogRedactor.tokenPrefix(tok)) candidates=[\(candidates.map { "\($0.host):\($0.port)" }.joined(separator: ","))]"
    )

    // Retry up to 8× per Spec §2.3 step 5 in case routing just came up on `en0`, Android bound
    // a fallback HTTP port (`8081..8090`), or Android 15-17 LOHS randomized a non-.1 gateway IP.
    var lastErr: Error?
    for attempt in 1...8 {
      if Task.isCancelled { throw CancellationError() }

      // If we have no direct candidates (e.g. empty `hostIp` on loopback) or the first direct
      // attempt failed, run full `HostDiscovery.findHost` (`.1` + UDP `MFP1` + bounded `/24` scan)
      // so non-.1 Android 15-17 LOHS gateways are discovered cleanly.
      if candidates.isEmpty || attempt == 2 || attempt == 4 {
        let discovered: PeerInfo?
        if let finder = gatewayHostFinder {
          discovered = await finder(selfId)
        } else {
          discovered = await HostDiscovery.findHost(
            hintHost: task.hostIp,
            hintPort: defaultPort,
            expectedId: task.expectedPeerId,
            selfId: selfId,
            deviceName: deviceName,
            wifiInterfaces: probeWifi,
            gatewayTimeout: 0.45,
            scanTimeout: 0.45,
            scanConcurrency: 48,
            enableUdpQuery: true)
        }
        if let host = discovered {
          addCandidate(host.host, host.port, front: true)
        }
      }

      var tokenRejectErr: PeerTransferError?
      for target in candidates {
        if Task.isCancelled { throw CancellationError() }
        do {
          _ = try await PeerSender.announce(
            toHost: target.host,
            port: target.port,
            token: tok,
            ownPort: localPort,
            id: selfId,
            name: deviceName,
            os: "ios",
            timeout: target.isGuessedGateway ? 2.0 : 3.5)
          append(
            L10n.fmt(.logAnnouncedReceiverFmt, Int(localPort), target.host, Int(target.port)))
          return
        } catch is CancellationError {
          throw CancellationError()
        } catch let e as PeerTransferError {
          if case .tokenRejected = e {
            tokenRejectErr = e
            lastErr = e
          } else {
            lastErr = e
          }
        } catch {
          lastErr = error
        }
      }
      if let rejected = tokenRejectErr, candidates.count == 1 {
        throw rejected
      }
      if attempt < 8 {
        try await Task.sleep(nanoseconds: 800_000_000)
      }
    }
    let desc =
      candidates.first.map { "\($0.host):\($0.port)" } ?? L10n.tr(.hotspotAndroidFallback)
    throw lastErr ?? PeerTransferError.network(L10n.fmt(.errCouldNotAnnounceFmt, desc))
  }

  public func cancelHotspotJoin() {
    pendingHotspotJoinPresentTask?.cancel()
    pendingHotspotJoinPresentTask = nil
    armedResumeRetryTask?.cancel()
    armedResumeRetryTask = nil
    let activeTask = activeHotspotJoinTask
    let wasReceiverJoin = activeTask?.role == .receiverFromAndroidHotspot
    queuedHotspotSendItems = nil
    queuedHotspotSendVfsItems = nil
    activeHotspotJoinTask = nil
    if sendingTo == nil && sendTask == nil {
      releaseRetainedSendScratchDirectories()
    }
    if wasReceiverJoin {
      if let tok = activeTask?.token, !tok.isEmpty {
        clearArmedReceiverToken(matching: tok)
      } else {
        clearAllArmedReceiverTokens()
      }
      scheduleEphemeralHttpStopIfNeeded()
    }
    Task { await ble.finishCentralSession(ok: false) }
  }

  // MARK: Sending (Direct HTTP / Bonjour AWDL / BLE Hotspot Negotiate)

  /// Beams files/folders (from any backend) to a peer via LAN, zero-router iOS↔iOS AWDL, or BLE→Hotspot.
  public func send(_ items: [VfsItem], to peer: PeerInfo) {
    guard sendTask == nil, let model = model, let first = items.first else { return }
    syncIdentity()
    let fs = first.fs
    let paths = items.map(\.path)

    // Passive BLE peer without an existing LAN/AWDL endpoint: run GATT negotiation first!
    if peer.source == .ble && peer.host.isEmpty && peer.bonjourServiceName == nil {
      sendingTo = peer
      sendProgress = nil
      sendStatusMessage = L10n.tr(.statusPreparingFiles)
      sendTask = Task {
        do {
          let sendItems = try await PeerSender.collectItems(fs: fs, paths: paths)
          let filesOnly = sendItems.filter { !$0.isDirectory }
          let totalBytes = filesOnly.reduce(Int64(0)) { $0 + max(0, $1.size) }
          let outcome = try await ble.negotiateSend(
            to: peer, files: filesOnly.count, bytes: totalBytes)
          switch outcome {
          case .directLan(let lanPeer):
            sendingTo = nil
            sendStatusMessage = nil
            sendTask = nil
            startCollectedSend(sendItems, to: lanPeer, notifyBleDone: true)

          case .joinAndroidHotspot(let joinTask):
            queuedHotspotSendItems = sendItems
            sendingTo = nil
            sendStatusMessage = nil
            sendTask = nil
            var enriched = joinTask
            if enriched.preJoinWifiIPs.isEmpty {
              enriched.preJoinWifiIPs = currentWifiStationIPs()
            }
            presentHotspotJoinTask(enriched)

          case .l2cap(let link):
            await executeL2capSend(sendItems, link: link, peer: peer)
          }
        } catch is CancellationError {
          resetSendState()
        } catch BleNegotiationError.cancelled {
          resetSendState()
        } catch {
          model.show(error.localizedDescription)
          append(L10n.fmt(.logBleLinkFailedFmt, peer.name, error.localizedDescription))
          resetSendState()
        }
      }
      return
    }

    sendingTo = peer
    sendProgress = nil
    sendStatusMessage = L10n.fmt(.statusWaitingAcceptFmt, peer.name)
    sendTask = Task {
      do {
        let sendItems = try await PeerSender.collectItems(fs: fs, paths: paths)
        await executeCollectedSend(sendItems, to: peer, notifyBleDone: false)
      } catch {
        model.show(error.localizedDescription)
        append(L10n.fmt(.logSendFailedFmt, peer.name, error.localizedDescription))
        resetSendState()
      }
    }
  }

  private func startCollectedSend(
    _ sendItems: [PeerSendItem], to peer: PeerInfo, notifyBleDone: Bool
  ) {
    guard sendTask == nil else { return }
    sendingTo = peer
    sendProgress = nil
    sendStatusMessage = L10n.fmt(.statusConnectingToFmt, peer.name)
    sendTask = Task {
      await executeCollectedSend(sendItems, to: peer, notifyBleDone: notifyBleDone)
    }
  }

  private func executeCollectedSend(
    _ sendItems: [PeerSendItem], to peer: PeerInfo, notifyBleDone: Bool
  ) async {
    guard let model = model else {
      resetSendState()
      return
    }
    beginTransferKeepAlive()
    defer { endTransferKeepAlive() }
    let s = PeerSender(peer: peer, deviceName: model.settings.deviceName)
    let conflict = PeerConflictPolicy(rawValue: model.settings.peerConflict.rawValue) ?? .rename
    sender = s
    var succeeded = false
    do {
      let result = try await s.send(sendItems, conflict: conflict) { [weak self] p in
        Task { @MainActor in
          self?.sendProgress = p
          self?.sendStatusMessage = nil
        }
      }
      if result.cancelled {
        model.show(L10n.tr(.toastSendCancelled))
      } else if result.failures.isEmpty {
        succeeded = true
        model.show(L10n.fmt(.toastSentFilesFmt, result.files, peer.name))
      } else {
        succeeded = result.files > 0
        model.show(
          L10n.fmt(
            .toastSentPartialFmt, result.files, result.failures.count, result.failures[0].message))
      }
      append(L10n.fmt(.logSentSummaryFmt, result.files, ByteFormat.string(result.bytes), peer.name))
    } catch {
      model.show(error.localizedDescription)
      append(L10n.fmt(.logSendFailedFmt, peer.name, error.localizedDescription))
    }
    if notifyBleDone {
      await ble.finishCentralSession(ok: succeeded)
    }
    resetSendState()
  }

  /// Streams over an open BLE L2CAP channel (`MFL2` v1) — zero QR, zero Wi-Fi switch, zero password.
  private func executeL2capSend(_ sendItems: [PeerSendItem], link: L2capLink, peer: PeerInfo) async
  {
    guard let model = model else {
      await ble.finishCentralSession(ok: false)
      resetSendState()
      return
    }
    let cancel = MFL2CancelToken()
    l2capSendCancel = cancel
    sendStatusMessage = L10n.tr(.statusSendingBluetooth)
    beginTransferKeepAlive()
    let channel = link.makeStreamChannel()
    let token = link.token
    let selfId = model.settings.deviceId
    let selfName = model.settings.deviceName
    let outcome = await Task.detached { () -> Result<MFL2SendResult, Error> in
      do {
        let r = try await MFL2Sender.send(
          items: sendItems, token: token, senderId: selfId, senderName: selfName,
          channel: channel, cancel: cancel,
          progress: { p in
            Task { @MainActor [weak self] in
              guard let self = self, self.l2capSendCancel === cancel else { return }
              self.sendProgress = p
              self.sendStatusMessage = nil
            }
          })
        return .success(r)
      } catch {
        return .failure(error)
      }
    }.value
    if l2capSendCancel === cancel { l2capSendCancel = nil }
    endTransferKeepAlive()
    var succeeded = false
    switch outcome {
    case .success(let r):
      succeeded = true
      model.show(L10n.fmt(.toastSentBluetoothFmt, r.files, link.peerName))
      append(
        L10n.fmt(
          .logSentBluetoothSummaryFmt, r.files, ByteFormat.string(r.bytes), link.peerName)
      )
    case .failure(let error):
      if (error as? MFL2Error) == .cancelled {
        model.show(L10n.tr(.toastSendCancelled))
      } else {
        model.show(error.localizedDescription)
        append(L10n.fmt(.logBluetoothSendFailedFmt, peer.name, error.localizedDescription))
      }
    }
    await ble.finishCentralSession(ok: succeeded)
    resetSendState()
  }

  private func resetSendState() {
    sendProgress = nil
    sendStatusMessage = nil
    sendingTo = nil
    sender = nil
    sendTask = nil
    if queuedHotspotSendItems == nil && queuedHotspotSendVfsItems == nil
      && activeHotspotJoinTask == nil
    {
      releaseRetainedSendScratchDirectories()
    }
  }

  public func cancelSend() {
    sender?.cancel()
    l2capSendCancel?.cancel()
    l2capSendCancel = nil
    ble.cancelActiveCentralNegotiation()
    sendTask?.cancel()
    queuedHotspotSendItems = nil
    queuedHotspotSendVfsItems = nil
    resetSendState()
  }
}

// MARK: - Views

struct TransferView: View {
  @EnvironmentObject var model: AppModel
  @EnvironmentObject var services: ServicesModel
  @EnvironmentObject var chrome: LuminousChromeState
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared

  @StateObject private var swipeCoordinator = SwipeRowCoordinator()
  @State private var showSettings = false
  @State private var showServerConfig = false
  @State private var showLog = false
  @State private var selectedHttpUrlIndex = 0
  @State private var pickingFilesForPeer: PeerInfo?
  @State private var pickingPhotosForPeer: PeerInfo?
  @State private var pickedPhotosForPeer: [PhotosPickerItem] = []

  private var activeInterfaceBadge: String {
    let addrs = NetworkInterfaces.ipv4Addresses()
    if let wifi = addrs.first(where: { $0.interface == "en0" }) {
      return "\(wifi.interface) Wi-Fi"
    }
    if let first = addrs.first {
      return first.interface
    }
    return L10n.tr(.transferBadgeNearbyP2p)
  }

  var body: some View {
    let _ = l10n.resolved
    ZStack {
      LuminousCanvasBackground()

      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          editorialHeader

          if let peer = services.sendingTo {
            activeSendCard(peer: peer)
          }
          if let r = services.receiveProgress {
            activeReceiveCard(progress: r)
          }

          nearbyDevicesCard
          fileServerCard
          compactFooterCard
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, LuminousLayout.floatingDockBottomInset)
      }
      .scrollIndicators(.hidden)
      .onTapGesture {
        if swipeCoordinator.openRowId != nil {
          swipeCoordinator.close()
        }
      }
    }
    .toolbar(.hidden, for: .navigationBar)
    .fileImporter(
      isPresented: Binding(
        get: { pickingFilesForPeer != nil },
        set: { if !$0 { pickingFilesForPeer = nil } }
      ),
      allowedContentTypes: [.item],
      allowsMultipleSelection: true
    ) { result in
      let target = pickingFilesForPeer
      pickingFilesForPeer = nil
      if case .success(let urls) = result, let peer = target {
        services.sendPickedFiles(urls, to: peer)
      }
    }
    .photosPicker(
      isPresented: Binding(
        get: { pickingPhotosForPeer != nil },
        set: { if !$0 { pickingPhotosForPeer = nil } }
      ),
      selection: $pickedPhotosForPeer,
      maxSelectionCount: 50,
      matching: .any(of: [.images, .videos]),
      preferredItemEncoding: .current
    )
    .onChange(of: pickedPhotosForPeer) { _, items in
      guard !items.isEmpty, let target = pickingPhotosForPeer else { return }
      let toSend = items
      pickedPhotosForPeer = []
      pickingPhotosForPeer = nil
      services.sendPickedPhotos(toSend, to: target)
    }
    .onAppear {
      services.acquireNearbyBrowsing()
      services.refreshTransferAddresses()
      services.autoProbeGatewayIfIdle()
    }
    .onDisappear { services.releaseNearbyBrowsing() }
  }

  // MARK: - Header

  private var editorialHeader: some View {
    HStack(alignment: .center) {
      Text(L10n.tr(.tabTransfer))
        .font(.system(size: 30, weight: .bold))
        .tracking(-0.7)
        .foregroundStyle(LuminousPalette.ink(scheme))
      Spacer()
      Text(activeInterfaceBadge)
        .font(.caption.weight(.bold))
        .foregroundStyle(LuminousPalette.brandAccentText(scheme))
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(
          LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.22 : 0.14), in: Capsule()
        )
        .overlay(
          Capsule().strokeBorder(
            LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.42 : 0.30), lineWidth: 0.8)
        )
    }
    .padding(.horizontal, 2)
  }

  // MARK: - Active Transfers

  private func activeSendCard(peer: PeerInfo) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Label(L10n.fmt(.transferSendingToFmt, peer.name), systemImage: "arrow.up.circle.fill")
          .font(.subheadline.weight(.bold))
          .foregroundStyle(LuminousPalette.brandAccentText(scheme))
        Spacer()
        Button(L10n.tr(.cancel)) { services.cancelSend() }
          .font(.caption.weight(.semibold))
          .foregroundStyle(LuminousPalette.crimson(scheme))
          .buttonStyle(.plain)
      }
      if let p = services.sendProgress {
        ProgressView(value: p.fraction)
          .tint(LuminousPalette.brandBlue)
        Text(
          L10n.fmt(
            .transferProgressFilesFmt,
            p.filesDone,
            p.totalFiles,
            ByteFormat.string(p.bytesDone),
            ByteFormat.string(p.totalBytes))
        )
        .font(.caption.monospacedDigit())
        .foregroundStyle(LuminousPalette.ink3(scheme))
      } else {
        HStack(spacing: 8) {
          ProgressView().tint(LuminousPalette.brandBlue)
          Text(services.sendStatusMessage ?? L10n.tr(.connectingEllipsis))
            .font(.caption)
            .foregroundStyle(LuminousPalette.ink2(scheme))
        }
      }
    }
    .padding(14)
    .luminousGlassCard(cornerRadius: 20, emphasis: .strong, shadowRadius: 10)
  }

  private func activeReceiveCard(progress r: PeerReceiveProgress) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Label(
          L10n.fmt(.transferReceivingFromFmt, r.device), systemImage: "arrow.down.circle.fill"
        )
        .font(.subheadline.weight(.bold))
        .foregroundStyle(LuminousPalette.emerald)
        Spacer()
        Button(L10n.tr(.cancel)) { services.cancelReceive() }
          .font(.caption.weight(.semibold))
          .foregroundStyle(LuminousPalette.crimson(scheme))
          .buttonStyle(.plain)
      }
      ProgressView(value: r.fraction)
        .tint(LuminousPalette.emerald)
      Text(
        L10n.fmt(
          .transferProgressFilesFmt,
          r.filesDone,
          r.totalFiles,
          ByteFormat.string(r.bytesDone),
          ByteFormat.string(r.totalBytes))
      )
      .font(.caption.monospacedDigit())
      .foregroundStyle(LuminousPalette.ink3(scheme))
    }
    .padding(14)
    .luminousGlassCard(cornerRadius: 20, emphasis: .strong, shadowRadius: 10)
  }

  // MARK: - Nearby Devices Card (Concept C Screen 03)

  private var nearbyDevicesCard: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 12) {
        LuminousSonarBeacon(isActive: services.isDiscoverable)

        VStack(alignment: .leading, spacing: 2) {
          Text(L10n.tr(.transferNearbyDevices))
            .font(.subheadline.weight(.bold))
            .foregroundStyle(LuminousPalette.ink(scheme))
          Text(
            services.isDiscoverable
              ? L10n.tr(.transferDiscoverableSub)
              : L10n.tr(.transferHiddenSub)
          )
          .font(.caption)
          .foregroundStyle(LuminousPalette.ink3(scheme))
        }

        Spacer(minLength: 4)

        LuminousGlassSwitch(
          isOn: Binding(
            get: { services.isDiscoverable },
            set: { services.setDiscoverable($0) }
          ),
          label: L10n.tr(.transferDiscoverableLabel)
        )
      }

      if let btBanner = services.bleStatusBanner {
        HStack(spacing: 8) {
          Image(systemName: "antenna.radiowaves.left.and.right.slash")
            .font(.caption.weight(.semibold))
            .foregroundStyle(LuminousPalette.amber)
          Text(btBanner)
            .font(.caption)
            .foregroundStyle(LuminousPalette.ink2(scheme))
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
          LuminousPalette.amber.opacity(scheme == .dark ? 0.16 : 0.10),
          in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
      }

      if services.peers.isEmpty {
        Text(L10n.tr(.transferLookingForPeers))
          .font(.caption)
          .foregroundStyle(LuminousPalette.ink3(scheme))
          .padding(.horizontal, 12)
          .padding(.vertical, 10)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(
            LuminousPalette.pillMuted(scheme),
            in: RoundedRectangle(cornerRadius: 13, style: .continuous)
          )
      } else {
        VStack(spacing: 8) {
          ForEach(services.peers) { peer in
            let actions: [LuminousSwipeAction] =
              peer.source == .ble
              ? []
              : [
                LuminousSwipeAction(
                  title: L10n.tr(.actionForget), systemImage: "trash.fill", tint: .crimson
                ) {
                  confirmForgetPeer(peer)
                }
              ]

            LuminousSwipeRow(
              id: "peer:\(peer.id)",
              coordinator: swipeCoordinator,
              actions: actions,
              isSwipeEnabled: !actions.isEmpty,
              cornerRadius: 14,
              onTap: nil
            ) {
              HStack(spacing: 10) {
                PeerRowLabel(peer: peer)
                Spacer(minLength: 4)
                if !peer.readOnly {
                  Button(L10n.tr(.send)) {
                    promptSendSource(for: peer)
                  }
                  .buttonStyle(LuminousPrimaryButtonStyle(isCompact: true))
                  .disabled(services.sendingTo != nil)
                }
              }
              .padding(.horizontal, 11)
              .padding(.vertical, 9)
              .background(
                LuminousPalette.glassFill(scheme, emphasis: .subtle),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
              )
              .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                  .strokeBorder(LuminousPalette.outerBorder(scheme), lineWidth: 0.75)
              )
            }
          }
        }
      }

      HStack(spacing: 8) {
        Button {
          promptAddManualPeer()
        } label: {
          Label(L10n.tr(.transferAddByIp), systemImage: "plus")
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))

        Button {
          services.scanSubnet()
        } label: {
          HStack(spacing: 6) {
            if services.scanning {
              ProgressView().controlSize(.mini)
            } else {
              Image(systemName: "magnifyingglass")
            }
            Text(services.scanning ? L10n.tr(.scanningEllipsis) : L10n.tr(.transferScanNetwork))
          }
          .frame(maxWidth: .infinity)
        }
        .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))
        .disabled(services.scanning)
      }
    }
    .padding(14)
    .luminousGlassCard(cornerRadius: 22, emphasis: .standard, shadowRadius: 12)
  }

  // MARK: - Unified HTTP & FTP Server Card (Concept C Screen 03)

  private var fileServerCard: some View {
    let running = services.fileSharingRunning
    let starting = services.fileSharingStarting
    return VStack(alignment: .leading, spacing: 11) {
      HStack(alignment: .center, spacing: 8) {
        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 6) {
            Text(L10n.tr(.transferServerTitle))
              .font(.subheadline.weight(.bold))
              .foregroundStyle(LuminousPalette.ink(scheme))
              .lineLimit(1)
              .minimumScaleFactor(0.9)
            if starting && !running {
              ProgressView().controlSize(.mini)
            }
          }

          if running {
            HStack(spacing: 6) {
              HStack(spacing: 4) {
                Circle()
                  .fill(LuminousPalette.emerald)
                  .frame(width: 6, height: 6)
                Text(L10n.tr(.running))
                  .font(.system(size: 10, weight: .bold))
                  .foregroundStyle(LuminousPalette.emerald)
              }
              .padding(.horizontal, 7)
              .padding(.vertical, 2.5)
              .background(
                LuminousPalette.emerald.opacity(scheme == .dark ? 0.22 : 0.14), in: Capsule())

              Text("↑ \(services.httpUploadsCount) · ↓ \(services.httpDownloadsCount)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(LuminousPalette.ink3(scheme))
                .lineLimit(1)
            }
          } else {
            Text(L10n.tr(.transferServerIdleSub))
              .font(.caption2)
              .foregroundStyle(LuminousPalette.ink3(scheme))
              .lineLimit(1)
          }
        }
        .layoutPriority(1)

        Spacer(minLength: 4)

        // Read-only frosted glass pill
        Button {
          guard !(running || starting) else { return }
          UIImpactFeedbackGenerator(style: .light).impactOccurred()
          services.setSharedReadOnly(!model.settings.httpReadOnly)
        } label: {
          Text(L10n.tr(.readOnly))
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(
              model.settings.httpReadOnly
                ? LuminousPalette.brandAccentText(scheme)
                : LuminousPalette.ink2(scheme)
            )
            .padding(.horizontal, 9)
            .padding(.vertical, 5.5)
            .background(
              model.settings.httpReadOnly
                ? LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.24 : 0.15)
                : LuminousPalette.pillMuted(scheme),
              in: Capsule()
            )
            .overlay(
              Capsule().strokeBorder(
                model.settings.httpReadOnly
                  ? LuminousPalette.brandBlue.opacity(0.4)
                  : LuminousPalette.outerBorder(scheme),
                lineWidth: 0.75
              )
            )
        }
        .buttonStyle(.plain)
        .disabled(running || starting)
        .opacity(running || starting ? 0.6 : 1)

        LuminousGlassSwitch(
          isOn: Binding(
            get: { running || starting },
            set: { $0 ? services.startFileSharing() : services.stopFileSharing() }
          ),
          label: L10n.tr(.transferServerA11y)
        )
      }

      if running {
        if services.httpRunning && !services.httpURLs.isEmpty {
          let idx = min(selectedHttpUrlIndex, services.httpURLs.count - 1)
          let selectedUrl = services.httpURLs[idx]

          if services.httpURLs.count > 1 {
            ScrollView(.horizontal, showsIndicators: false) {
              HStack(spacing: 6) {
                ForEach(Array(services.httpURLs.enumerated()), id: \.offset) { i, url in
                  let hostLabel =
                    url.replacingOccurrences(of: "http://", with: "")
                    .split(separator: ":").first.map(String.init) ?? url
                  Button {
                    selectedHttpUrlIndex = i
                  } label: {
                    Text(hostLabel)
                      .font(.caption2.weight(.semibold))
                      .foregroundStyle(
                        i == idx
                          ? LuminousPalette.brandAccentText(scheme)
                          : LuminousPalette.ink2(scheme)
                      )
                      .padding(.horizontal, 10)
                      .padding(.vertical, 5)
                      .background(
                        i == idx
                          ? LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.24 : 0.16)
                          : LuminousPalette.pillMuted(scheme),
                        in: Capsule()
                      )
                  }
                  .buttonStyle(.plain)
                }
              }
            }
          }

          HStack(alignment: .center, spacing: 12) {
            QrCodeImage(text: selectedUrl, size: 88)

            VStack(alignment: .leading, spacing: 7) {
              urlCopyCapsule(selectedUrl)
              if let firstFtp = services.ftpURLs.first {
                urlCopyCapsule(firstFtp)
              }
              Text(L10n.fmt(.transferShareRootFmt, shareRootDisplayName))
                .font(.caption2)
                .foregroundStyle(LuminousPalette.ink3(scheme))
                .lineLimit(1)
            }
          }
        } else if services.httpRunning {
          Text(L10n.tr(.transferAwdlHint))
            .font(.caption)
            .foregroundStyle(LuminousPalette.ink3(scheme))
        }

        if services.ftpURLs.count > 1 {
          ForEach(services.ftpURLs.dropFirst(), id: \.self) { ftpUrl in
            urlCopyCapsule(ftpUrl)
          }
        }
      } else if !starting {
        Button {
          withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
            showServerConfig.toggle()
          }
        } label: {
          HStack {
            Text(
              "HTTP :\(model.settings.httpPort) · FTP :\(model.settings.ftpPort)"
                + (model.settings.httpPin.isEmpty ? "" : " · PIN")
                + (model.settings.ftpAnonymous
                  ? " · \(L10n.tr(.transferConfigAnon))" : " · \(L10n.tr(.transferConfigAuth))")
            )
            .font(.caption.monospaced())
            .foregroundStyle(LuminousPalette.ink3(scheme))
            Spacer()
            Image(systemName: showServerConfig ? "chevron.up" : "chevron.down")
              .font(.caption2.weight(.semibold))
              .foregroundStyle(LuminousPalette.ink4(scheme))
          }
          .padding(.horizontal, 11)
          .padding(.vertical, 8)
          .background(
            LuminousPalette.pillMuted(scheme),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
          )
        }
        .buttonStyle(.plain)

        if showServerConfig {
          VStack(spacing: 10) {
            portField(L10n.tr(.transferHttpPort), value: $model.settings.httpPort)
            SecureField(L10n.tr(.transferHttpPinOptional), text: $model.settings.httpPin)
              .keyboardType(.numberPad)
              .luminousTextField()
            portField(L10n.tr(.transferFtpPort), value: $model.settings.ftpPort)
            HStack {
              Text(L10n.tr(.transferFtpAnonLogin))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(LuminousPalette.ink(scheme))
              Spacer()
              LuminousGlassSwitch(
                isOn: $model.settings.ftpAnonymous, label: L10n.tr(.transferFtpAnonLogin))
            }
            if !model.settings.ftpAnonymous {
              TextField(L10n.tr(.transferFtpUsername), text: $model.settings.ftpUsername)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .luminousTextField()
              SecureField(L10n.tr(.transferFtpPassword), text: $model.settings.ftpPassword)
                .luminousTextField()
            }
          }
          .padding(.top, 2)
        }
      }
    }
    .padding(14)
    .luminousGlassCard(cornerRadius: 22, emphasis: .standard, shadowRadius: 12)
  }

  private func urlCopyCapsule(_ url: String) -> some View {
    Button {
      UIPasteboard.general.string = url
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      model.show(L10n.fmt(.toastCopiedUrlFmt, url))
    } label: {
      HStack(spacing: 6) {
        Text(url)
          .font(.system(size: 11, weight: .medium, design: .monospaced))
          .foregroundStyle(LuminousPalette.ink(scheme))
          .lineLimit(1)
          .truncationMode(.middle)
        Spacer(minLength: 4)
        Image(systemName: "doc.on.doc")
          .font(.caption2.weight(.semibold))
          .foregroundStyle(LuminousPalette.brandAccentText(scheme))
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 7)
      .background(
        LuminousPalette.glassFill(scheme, emphasis: .subtle),
        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 11, style: .continuous)
          .strokeBorder(LuminousPalette.outerBorder(scheme), lineWidth: 0.75)
      )
    }
    .buttonStyle(.plain)
  }

  // MARK: - Compact Transfer Settings & Activity Log Card

  private var shareRootDisplayName: String {
    let norm = VfsPath.normalize(model.settings.httpShareRootPath)
    if norm == "/" { return "\(model.localDisplayName) (/)" }
    return "\(VfsPath.name(norm)) (\(norm))"
  }

  private var shareRootChoices: [(path: String, label: String)] {
    var seen = Set<String>()
    var out: [(String, String)] = []
    func add(_ p: String, _ label: String) {
      let norm = VfsPath.normalize(p)
      if seen.insert(norm).inserted { out.append((norm, label)) }
    }
    add("/", L10n.tr(.transferShareRootLocal))
    add("/Received", L10n.tr(.transferShareRootReceived))
    for fav in model.favorites where fav.isDirectory && fav.fsId == model.localFS.id {
      add(fav.path, "\(fav.name) (\(fav.path))")
    }
    let current = model.settings.httpShareRootPath
    add(current, "\(VfsPath.name(current)) (\(VfsPath.normalize(current)))")
    return out
  }

  private var conflictSummary: String {
    let policyLabel: String
    switch model.settings.peerConflict {
    case .rename: policyLabel = L10n.tr(.conflictRename)
    case .overwrite: policyLabel = L10n.tr(.conflictOverwrite)
    case .skip: policyLabel = L10n.tr(.conflictSkip)
    }
    return
      "\(policyLabel) · \(model.settings.peerConfirmReceive ? L10n.tr(.approvalOn) : L10n.tr(.approvalAutoAccept))"
  }

  private var compactFooterCard: some View {
    VStack(alignment: .leading, spacing: 0) {
      // Transfer Settings collapsible row
      Button {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
          showSettings.toggle()
        }
      } label: {
        HStack {
          Text(L10n.tr(.transferSettingsTitle))
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(LuminousPalette.ink(scheme))
          Spacer()
          Text(conflictSummary)
            .font(.caption)
            .foregroundStyle(LuminousPalette.ink3(scheme))
          Image(systemName: showSettings ? "chevron.up" : "chevron.down")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(LuminousPalette.ink4(scheme))
        }
        .padding(.vertical, 11)
      }
      .buttonStyle(.plain)

      if showSettings {
        VStack(spacing: 11) {
          HStack {
            Text(L10n.tr(.settingsDeviceName))
              .font(.caption.weight(.semibold))
              .foregroundStyle(LuminousPalette.ink3(scheme))
            Spacer()
            TextField(L10n.tr(.settingsDeviceName), text: $model.settings.deviceName)
              .multilineTextAlignment(.trailing)
              .font(.subheadline)
              .foregroundStyle(LuminousPalette.ink(scheme))
          }

          HStack {
            Text(L10n.tr(.transferWhenFileExists))
              .font(.caption.weight(.semibold))
              .foregroundStyle(LuminousPalette.ink3(scheme))
            Spacer()
            Picker(L10n.tr(.transferWhenFileExists), selection: $model.settings.peerConflict) {
              Text(L10n.tr(.conflictRename)).tag(ConflictPolicy.rename)
              Text(L10n.tr(.conflictOverwrite)).tag(ConflictPolicy.overwrite)
              Text(L10n.tr(.conflictSkip)).tag(ConflictPolicy.skip)
            }
            .pickerStyle(.menu)
            .tint(LuminousPalette.brandAccentText(scheme))
          }

          HStack {
            Text(L10n.tr(.transferRequireApproval))
              .font(.caption.weight(.semibold))
              .foregroundStyle(LuminousPalette.ink3(scheme))
            Spacer()
            LuminousGlassSwitch(
              isOn: $model.settings.peerConfirmReceive, label: L10n.tr(.transferRequireApproval))
          }

          HStack {
            Text(L10n.tr(.transferShareRootTitle))
              .font(.caption.weight(.semibold))
              .foregroundStyle(LuminousPalette.ink3(scheme))
            Spacer()
            Picker(L10n.tr(.transferShareRootTitle), selection: $model.settings.httpShareRootPath) {
              ForEach(shareRootChoices, id: \.path) { item in
                Text(item.label).tag(item.path)
              }
            }
            .pickerStyle(.menu)
            .tint(LuminousPalette.brandAccentText(scheme))
            .disabled(services.httpRunning || services.ftpRunning)
          }
        }
        .padding(.bottom, 10)
      }

      Divider()
        .overlay(LuminousPalette.divider(scheme))

      // Activity Log collapsible row
      Button {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
          showLog.toggle()
        }
      } label: {
        HStack {
          Text(L10n.fmt(.transferActivityLogFmt, services.log.count))
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(LuminousPalette.ink(scheme))
          Spacer()
          if let latest = services.log.first {
            Text(latest)
              .font(.caption2)
              .foregroundStyle(LuminousPalette.ink3(scheme))
              .lineLimit(1)
              .frame(maxWidth: 160, alignment: .trailing)
          }
          Image(systemName: showLog ? "chevron.up" : "chevron.down")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(LuminousPalette.ink4(scheme))
        }
        .padding(.vertical, 11)
      }
      .buttonStyle(.plain)

      if showLog {
        VStack(alignment: .leading, spacing: 6) {
          if !services.log.isEmpty {
            HStack {
              Spacer()
              Button(L10n.tr(.transferClearLog)) { services.clearLog() }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(LuminousPalette.crimson(scheme))
                .buttonStyle(.plain)
            }
          }
          if services.log.isEmpty {
            Text(L10n.tr(.transferNoEvents))
              .font(.caption)
              .foregroundStyle(LuminousPalette.ink3(scheme))
          } else {
            ForEach(Array(services.log.prefix(100).enumerated()), id: \.offset) { _, line in
              Text(line)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(LuminousPalette.ink2(scheme))
                .lineLimit(2)
            }
          }
        }
        .padding(.bottom, 8)
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 4)
    .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 10)
  }

  private func portField(_ title: String, value: Binding<UInt16>) -> some View {
    HStack {
      Text(title)
        .font(.subheadline.weight(.medium))
        .foregroundStyle(LuminousPalette.ink(scheme))
      Spacer()
      TextField(
        title,
        text: Binding(
          get: { String(value.wrappedValue) },
          set: { if let v = UInt16($0), v > 0 { value.wrappedValue = v } })
      )
      .keyboardType(.numberPad)
      .multilineTextAlignment(.trailing)
      .frame(width: 90)
      .luminousTextField()
    }
  }

  // MARK: - Modal Triggers

  private func promptSendSource(for peer: PeerInfo) {
    chrome.presentActionSheet(
      LuminousActionSheetState(
        title: L10n.fmt(.gallerySendSourceTitleFmt, peer.name),
        options: [
          LuminousActionSheetOption(
            title: L10n.tr(.gallerySendSourceFiles),
            subtitle: L10n.tr(.gallerySendSourceFilesSub),
            systemImage: "folder.fill"
          ) {
            pickingFilesForPeer = peer
          },
          LuminousActionSheetOption(
            title: L10n.tr(.gallerySendSourcePhotos),
            subtitle: L10n.tr(.gallerySendSourcePhotosSub),
            systemImage: "photo.on.rectangle.angled"
          ) {
            pickingPhotosForPeer = peer
          },
        ]
      )
    )
  }

  private func promptAddManualPeer() {
    chrome.presentInput(
      LuminousInputModalState(
        title: L10n.tr(.modalAddPeerTitle),
        message: L10n.tr(.modalAddPeerMsg),
        placeholder: "192.168.1.20:8080",
        initialValue: "",
        submitTitle: L10n.tr(.connect),
        iconSystemName: "network"
      )
    ) { text, _ in
      Task { await services.addManualPeer(text) }
    }
  }

  private func confirmForgetPeer(_ peer: PeerInfo) {
    chrome.presentConfirm(
      LuminousConfirmModalState(
        title: L10n.tr(.modalForgetPeerTitle),
        message: L10n.tr(.modalForgetPeerMsg),
        targetTitle: peer.name,
        targetSubtitle: peer.endpoint,
        targetBadge: LuminousFileTypeBadge(
          label: peer.transportBadge ?? "LAN", systemImage: "iphone", tone: .cobalt),
        confirmTitle: L10n.tr(.actionForget),
        cancelTitle: L10n.tr(.cancel),
        isDestructive: true
      )
    ) {
      services.removePeer(peer)
    }
  }
}

struct PeerRowLabel: View {
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared
  let peer: PeerInfo

  private var iconName: String {
    if peer.source == .ble { return "dot.radiowaves.left.and.right" }
    if peer.platform == "android" { return "apps.iphone" }
    return "iphone.radiowaves.left.and.right"
  }

  private var subtitle: String {
    var parts = [peer.endpoint]
    if !peer.version.isEmpty { parts.append("v\(peer.version)") }
    if let plat = peer.platform, !plat.isEmpty {
      parts.append(plat == "android" ? "Android" : (plat == "ios" ? "iOS" : plat))
    }
    if peer.readOnly { parts.append(L10n.tr(.readOnlyLower)) }
    return parts.joined(separator: " · ")
  }

  var body: some View {
    let _ = l10n.resolved
    HStack(spacing: 10) {
      ZStack {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .fill(LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.22 : 0.13))
        Image(systemName: iconName)
          .font(.system(size: 14.5, weight: .semibold))
          .foregroundStyle(LuminousPalette.brandAccentText(scheme))
      }
      .frame(width: 34, height: 34)

      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 5) {
          Text(peer.name)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(LuminousPalette.ink(scheme))
            .lineLimit(1)
          if let badge = peer.transportBadge {
            let isP2p = peer.source == .p2p
            Text(badge)
              .font(.system(size: 9.5, weight: .bold))
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(
                (isP2p ? LuminousPalette.violet : LuminousPalette.brandBlue)
                  .opacity(scheme == .dark ? 0.24 : 0.14),
                in: Capsule()
              )
              .foregroundStyle(
                isP2p
                  ? (scheme == .dark
                    ? Color(red: 196 / 255, green: 181 / 255, blue: 253 / 255)
                    : LuminousPalette.violet)
                  : LuminousPalette.brandAccentText(scheme)
              )
          }
        }
        Text(subtitle)
          .font(.system(size: 10.5, design: .monospaced))
          .foregroundStyle(LuminousPalette.ink3(scheme))
          .lineLimit(1)
          .truncationMode(.middle)
      }
    }
  }
}

struct IncomingOfferSheet: View {
  @EnvironmentObject var services: ServicesModel
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared
  let offer: PeerOffer

  var body: some View {
    let _ = l10n.resolved
    ZStack {
      LuminousCanvasBackground()
      VStack(spacing: 18) {
        ZStack {
          Circle()
            .fill(LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.22 : 0.14))
          Image(systemName: "tray.and.arrow.down.fill")
            .font(.system(size: 32, weight: .semibold))
            .foregroundStyle(LuminousPalette.brandGradient)
        }
        .frame(width: 72, height: 72)

        VStack(spacing: 6) {
          Text(L10n.fmt(.incomingOfferTitleFmt, offer.device))
            .font(.headline.weight(.bold))
            .foregroundStyle(LuminousPalette.ink(scheme))
            .multilineTextAlignment(.center)
          Text(
            L10n.fmt(
              .incomingOfferDetailsFmt,
              offer.files,
              ByteFormat.string(offer.bytes),
              offer.remoteAddress)
          )
          .font(.subheadline)
          .multilineTextAlignment(.center)
          .foregroundStyle(LuminousPalette.ink3(scheme))
        }

        HStack(spacing: 10) {
          Button {
            services.respond(to: offer, accept: false)
          } label: {
            Text(L10n.tr(.decline)).frame(maxWidth: .infinity)
          }
          .buttonStyle(LuminousDestructiveButtonStyle())

          Button {
            services.respond(to: offer, accept: true)
          } label: {
            Text(L10n.tr(.accept)).frame(maxWidth: .infinity)
          }
          .buttonStyle(LuminousPrimaryButtonStyle())
        }
      }
      .padding(22)
      .luminousGlassCard(cornerRadius: 26, emphasis: .strong, shadowRadius: 18)
      .padding(18)
    }
    .interactiveDismissDisabled()
  }
}

struct SendToDeviceSheet: View {
  @EnvironmentObject var services: ServicesModel
  @EnvironmentObject var model: AppModel
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared
  let items: [VfsItem]
  var scratchDir: URL? = nil
  var onRetainedScratch: (() -> Void)? = nil
  @State private var manual = ""

  var body: some View {
    let _ = l10n.resolved
    NavigationStack {
      ZStack {
        LuminousCanvasBackground()
        ScrollView {
          VStack(alignment: .leading, spacing: 14) {
            if let peer = services.sendingTo {
              VStack(alignment: .leading, spacing: 10) {
                HStack {
                  Text(L10n.fmt(.transferSendingToFmt, peer.name))
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(LuminousPalette.ink(scheme))
                  Spacer()
                  Button(L10n.tr(.cancel)) { services.cancelSend() }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(LuminousPalette.crimson(scheme))
                    .buttonStyle(.plain)
                }
                if let p = services.sendProgress {
                  ProgressView(value: p.fraction)
                    .tint(LuminousPalette.brandBlue)
                  Text(
                    L10n.fmt(
                      .transferProgressShortFmt,
                      p.filesDone,
                      p.totalFiles,
                      ByteFormat.string(p.bytesDone),
                      ByteFormat.string(p.totalBytes))
                  )
                  .font(.caption.monospacedDigit())
                  .foregroundStyle(LuminousPalette.ink3(scheme))
                  Text(p.currentItem)
                    .font(.caption2)
                    .foregroundStyle(LuminousPalette.ink3(scheme))
                    .lineLimit(1)
                } else {
                  HStack(spacing: 8) {
                    ProgressView().tint(LuminousPalette.brandBlue)
                    Text(
                      services.sendStatusMessage ?? L10n.fmt(.statusWaitingAcceptFmt, peer.name)
                    )
                    .font(.caption)
                    .foregroundStyle(LuminousPalette.ink2(scheme))
                  }
                }
              }
              .padding(14)
              .luminousGlassCard(cornerRadius: 20, emphasis: .strong, shadowRadius: 10)
            }

            VStack(alignment: .leading, spacing: 10) {
              LuminousSectionHeader(L10n.fmt(.sendSheetSectionFmt, items.count))

              if let btBanner = services.bleStatusBanner {
                Label(btBanner, systemImage: "antenna.radiowaves.left.and.right.slash")
                  .font(.caption)
                  .foregroundStyle(LuminousPalette.ink3(scheme))
              }

              if services.peers.isEmpty {
                HStack(spacing: 12) {
                  LuminousSonarBeacon(isActive: true)
                  Text(L10n.tr(.sendSheetLooking))
                    .font(.caption)
                    .foregroundStyle(LuminousPalette.ink3(scheme))
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .luminousGlassCard(cornerRadius: 18, emphasis: .standard, shadowRadius: 6)
              } else {
                ForEach(services.peers) { p in
                  Button {
                    if let dir = scratchDir {
                      services.retainSendScratchDirectory(dir)
                      onRetainedScratch?()
                    }
                    services.send(items, to: p)
                  } label: {
                    HStack {
                      PeerRowLabel(peer: p)
                      Spacer()
                      Text(p.readOnly ? L10n.tr(.readOnly) : L10n.tr(.send))
                        .font(.caption.weight(.bold))
                        .foregroundStyle(p.readOnly ? LuminousPalette.ink3(scheme) : .white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                          p.readOnly
                            ? AnyShapeStyle(LuminousPalette.pillMuted(scheme))
                            : AnyShapeStyle(LuminousPalette.brandGradient),
                          in: Capsule()
                        )
                    }
                    .padding(12)
                    .luminousGlassCard(cornerRadius: 16, emphasis: .standard, shadowRadius: 6)
                  }
                  .buttonStyle(.plain)
                  .disabled(p.readOnly || services.sendingTo != nil)
                }
              }
            }

            VStack(alignment: .leading, spacing: 10) {
              LuminousSectionHeader(L10n.tr(.sendSheetManualHeader))
              VStack(spacing: 10) {
                HStack(spacing: 8) {
                  TextField("IP[:port]", text: $manual)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .luminousTextField()
                  Button(L10n.tr(.add)) {
                    let t = manual
                    manual = ""
                    Task { await services.addManualPeer(t) }
                  }
                  .buttonStyle(LuminousPrimaryButtonStyle(isCompact: true))
                  .disabled(manual.isEmpty)
                }

                Button {
                  services.scanSubnet()
                } label: {
                  Text(
                    services.scanning
                      ? L10n.tr(.scanningEllipsis) : L10n.tr(.sendSheetScanThisNetwork)
                  )
                  .frame(maxWidth: .infinity)
                }
                .buttonStyle(LuminousSecondaryButtonStyle())
                .disabled(services.scanning)
              }
              .padding(14)
              .luminousGlassCard(cornerRadius: 18, emphasis: .standard, shadowRadius: 8)
            }
          }
          .padding(16)
        }
      }
      .navigationTitle(L10n.tr(.sendSheetTitle))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button(L10n.tr(.close)) { dismiss() } }
      }
      .onAppear {
        services.isSendSheetOpen = true
        services.acquireNearbyBrowsing()
      }
      .onDisappear {
        services.isSendSheetOpen = false
        services.releaseNearbyBrowsing()
      }
      .onChange(of: services.sendSheetDismissToken) { _, _ in
        dismiss()
      }
    }
  }
}
