import Foundation
import Network
import SwiftUI
import UIKit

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

/// Guides the user through joining an Android temporary hotspot without any restricted entitlement,
/// keeping a background task alive while the user visits Camera / Settings and immediately
/// re-checking `en0` upon `scenePhase == .active` (Spec §4.3).
public struct HotspotJoinGuideView: View {
  @ObservedObject private var l10n = L10nStore.shared
  @Environment(\.scenePhase) private var scenePhase

  public let task: HotspotJoinTask
  public let selfId: String
  public let deviceName: String
  public let onFoundHostPeer: @MainActor (PeerInfo, HotspotJoinTask) async throws -> Void
  public let onAnnounceReceiverToHost: @MainActor (HotspotJoinTask, String) async throws -> Void
  public let onCancel: @MainActor () -> Void

  private enum JoinPhase: Equatable {
    case waitingForWifi
    case connectingToHost(ownIp: String)
    /// Joined the right Wi-Fi but the host server is still warming up — keep retrying quietly.
    case waitingForHost(ownIp: String, detail: String)
    case announcedWaitingForIncoming(ownIp: String)
    case completed(String)
    case failed(String)
  }

  @State private var phase: JoinPhase = .waitingForWifi
  @State private var copiedPassword = false
  @State private var bgTaskId: UIBackgroundTaskIdentifier = .invalid
  @State private var initialWifiIPs: Set<String> = []
  @State private var checkingInFlight = false
  @State private var completedOnce = false
  @State private var monitorHolder = WifiMonitorHolder()
  @State private var autoCopiedPassword = false
  @State private var firstJoinedAt: Date?
  @State private var pollTask: Task<Void, Never>?
  @State private var handshakeTask: Task<Void, Never>?
  @State private var handshakeOwnIp: String?
  @State private var handshakeHostIp: String?
  @State private var handshakeGeneration: UInt64 = 0
  @State private var announcedOwnIp: String?
  @State private var announcedHostIp: String?

  /// Joined-but-not-yet-reachable retries stay in a calm "waiting" state for this long.
  static let hostWarmupGraceSeconds: TimeInterval = 45

  /// Minimum remaining iOS background execution time required before sending `/api/peer/announce`
  /// as an HTTP receiver (`lohs-s`). Below this threshold we defer until `scenePhase == .active` so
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
      // Fall back to `primaryWifi` only if the user explicitly tapped Connect Now, OR `en0`
      // actually moved to a new IP/subnet (e.g. randomized LOHS subnet) on probe/resume.
      if userInitiated || (ipChanged && (forceGatewayProbe || isResume)) {
        return primaryWifi
      }
      return nil
    }

    switch role {
    case .receiverFromAndroidHotspot, .senderToAndroidHotspot:
      // BLE hotspot negotiation already established that the pre-hotspot Wi-Fi is not the LOHS
      // network; wait for `en0` to actually change IP (or explicit user tap).
      return (ipChanged || userInitiated) ? primaryWifi : nil
    case .qrHotspotJoin:
      // Scheme-B `WIFI:` QR: user may have joined via Settings before opening the guide.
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

  public init(
    task: HotspotJoinTask,
    selfId: String,
    deviceName: String,
    onFoundHostPeer: @escaping @MainActor (PeerInfo, HotspotJoinTask) async throws -> Void,
    onAnnounceReceiverToHost: @escaping @MainActor (HotspotJoinTask, String) async throws -> Void,
    onCancel: @escaping @MainActor () -> Void
  ) {
    self.task = task
    self.selfId = selfId
    self.deviceName = deviceName
    self.onFoundHostPeer = onFoundHostPeer
    self.onAnnounceReceiverToHost = onAnnounceReceiverToHost
    self.onCancel = onCancel
  }

  public var body: some View {
    let _ = l10n.resolved
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          headerBanner
          credentialsCard
          instructionsCard
          statusCard
          actionButtons
        }
        .padding(18)
      }
      .navigationTitle(L10n.tr(.hotspotJoinTitle))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.tr(.cancel)) {
            teardown()
            onCancel()
          }
        }
      }
      .interactiveDismissDisabled()
      .task {
        autoCopyPasswordIfNeeded()
        startMonitoringAndPoll()
      }
      .onChange(of: scenePhase) { _, newPhase in
        DiagnosticLog.shared.log(
          "HOTSPOT",
          "HotspotJoinGuideView scenePhase=\(String(describing: newPhase)) bgRemaining=\(DiagnosticLog.formatBackgroundTime(UIApplication.shared.backgroundTimeRemaining))"
        )
        if newPhase == .active {
          ensureBackgroundTask()
          checkJoinAndProceed(forceGatewayProbe: true, isResume: true)
        } else if newPhase == .background {
          ensureBackgroundTask()
        }
      }
      .onChange(of: task.hostIp) { _, newIp in
        if let ip = newIp?.trimmingCharacters(in: .whitespacesAndNewlines), !ip.isEmpty {
          DiagnosticLog.shared.log(
            "HOTSPOT", "HotspotJoinGuideView hostIp refined -> \(ip)")
          checkJoinAndProceed(forceGatewayProbe: true)
        }
      }
      .onDisappear {
        teardown()
      }
    }
  }

  private var headerBanner: some View {
    HStack(spacing: 14) {
      Image(systemName: "wifi.circle.fill")
        .font(.system(size: 40))
        .foregroundStyle(.tint)
      VStack(alignment: .leading, spacing: 4) {
        Text(L10n.fmt(.hotspotJoinWifiFmt, task.ssid))
          .font(.headline)
        Text(roleSubtitle)
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
    }
  }

  private var roleSubtitle: String {
    let target = task.peerName ?? L10n.tr(.hotspotOtherPhone)
    switch task.role {
    case .senderToAndroidHotspot:
      return L10n.fmt(.hotspotSubSenderFmt, target)
    case .receiverFromAndroidHotspot:
      if task.expectedFiles > 0 {
        return L10n.fmt(
          .hotspotSubReceiverCountFmt, task.expectedFiles, ByteFormat.string(task.expectedBytes),
          target)
      }
      return L10n.fmt(.hotspotSubReceiverFmt, target)
    case .qrHotspotJoin:
      return L10n.tr(.hotspotSubQr)
    }
  }

  private var credentialsCard: some View {
    VStack(alignment: .leading, spacing: 12) {
      LabeledContent(L10n.tr(.hotspotNetworkSsid)) {
        Text(task.ssid)
          .font(.callout.monospaced().weight(.semibold))
          .textSelection(.enabled)
      }
      if !task.password.isEmpty {
        Divider()
        HStack {
          VStack(alignment: .leading, spacing: 2) {
            Text(L10n.tr(.hotspotPassword))
              .font(.caption)
              .foregroundStyle(.secondary)
            Text(task.password)
              .font(.body.monospaced().weight(.medium))
              .textSelection(.enabled)
          }
          Spacer()
          Button {
            UIPasteboard.general.string = task.password
            copiedPassword = true
          } label: {
            Label(
              copiedPassword ? L10n.tr(.hotspotCopied) : L10n.tr(.hotspotCopyPassword),
              systemImage: copiedPassword ? "checkmark.circle.fill" : "doc.on.doc")
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        }
        if autoCopiedPassword {
          Label(L10n.tr(.hotspotAutoCopiedHint), systemImage: "doc.on.clipboard")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
    }
    .padding(16)
    .background(
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .fill(Color(uiColor: .secondarySystemGroupedBackground))
    )
  }

  private var instructionsCard: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(L10n.tr(.hotspotFastestWays))
        .font(.subheadline.weight(.semibold))

      Label {
        Text(L10n.tr(.hotspotStep1Camera))
          .font(.footnote)
      } icon: {
        Image(systemName: "1.circle.fill").foregroundStyle(.tint)
      }

      Label {
        Text(L10n.fmt(.hotspotStep2SettingsFmt, task.ssid))
          .font(.footnote)
      } icon: {
        Image(systemName: "2.circle.fill").foregroundStyle(.tint)
      }
    }
    .padding(16)
    .background(
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .fill(Color(uiColor: .secondarySystemGroupedBackground))
    )
  }

  private var statusCard: some View {
    HStack(spacing: 12) {
      switch phase {
      case .waitingForWifi:
        ProgressView()
        VStack(alignment: .leading, spacing: 2) {
          Text(L10n.tr(.hotspotWaitingWifi))
            .font(.subheadline.weight(.medium))
          Text(L10n.tr(.hotspotWaitingWifiSub))
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      case .waitingForHost(let ownIp, let detail):
        ProgressView()
        VStack(alignment: .leading, spacing: 2) {
          Text(
            L10n.fmt(.hotspotJoinedWaitingFmt, ownIp, task.peerName ?? L10n.tr(.hotspotOtherPhone))
          )
          .font(.subheadline.weight(.medium))
          Text(detail)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      case .connectingToHost(let ownIp):
        ProgressView()
        VStack(alignment: .leading, spacing: 2) {
          Text(L10n.fmt(.hotspotJoinedConnectingFmt, ownIp))
            .font(.subheadline.weight(.medium))
          Text(L10n.tr(.hotspotVerifyingLink))
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      case .announcedWaitingForIncoming(let ownIp):
        ProgressView()
        VStack(alignment: .leading, spacing: 2) {
          Text(L10n.fmt(.hotspotReadyReceiveFmt, ownIp))
            .font(.subheadline.weight(.medium))
          Text(L10n.fmt(.hotspotAnnouncedSubFmt, task.peerName ?? L10n.tr(.hotspotSender)))
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      case .completed(let msg):
        Image(systemName: "checkmark.circle.fill")
          .foregroundStyle(.green)
          .font(.title3)
        Text(msg)
          .font(.subheadline.weight(.medium))
      case .failed(let err):
        Image(systemName: "exclamationmark.triangle.fill")
          .foregroundStyle(.orange)
          .font(.title3)
        VStack(alignment: .leading, spacing: 2) {
          Text(L10n.tr(.hotspotCouldntConnectYet))
            .font(.subheadline.weight(.medium))
          Text(err)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(14)
    .background(
      RoundedRectangle(cornerRadius: 14, style: .continuous)
        .fill(Color(uiColor: .secondarySystemGroupedBackground))
    )
  }

  private var actionButtons: some View {
    VStack(spacing: 10) {
      if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
        Button {
          if !task.password.isEmpty {
            UIPasteboard.general.string = task.password
            copiedPassword = true
          }
          UIApplication.shared.open(settingsURL)
        } label: {
          Label(L10n.tr(.hotspotCopyAndSettings), systemImage: "gear")
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
      }

      Button {
        checkJoinAndProceed(forceGatewayProbe: true, userInitiated: true)
      } label: {
        Label(
          announcedOwnIp != nil
            ? L10n.tr(.hotspotRetryConnection) : L10n.tr(.hotspotJoinedConnectNow),
          systemImage: "arrow.clockwise"
        )
        .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .disabled(checkingInFlight || completedOnce)
    }
  }

  // MARK: - Join Detection & Background Survival

  private func startMonitoringAndPoll() {
    let liveWifi = Set(HostDiscovery.wifiStationAddresses().map(\.address))
    initialWifiIPs = task.preJoinWifiIPs.isEmpty ? liveWifi : task.preJoinWifiIPs
    DiagnosticLog.shared.log(
      "HOTSPOT",
      "HotspotJoinGuideView start role=\(task.role.rawValue) ssid=\(task.ssid) hostIp=\(task.hostIp ?? "none") hostPort=\(task.hostPort ?? 0) tok=\(DiagnosticLogRedactor.tokenPrefix(task.token)) initialWifi=[\(initialWifiIPs.sorted().joined(separator: ","))] liveWifi=[\(liveWifi.sorted().joined(separator: ","))]"
    )
    ensureBackgroundTask()
    monitorHolder.start {
      DiagnosticLog.shared.log("HOTSPOT", "NWPathMonitor wifi satisfied")
      Task { @MainActor in
        checkJoinAndProceed(forceGatewayProbe: false)
      }
    }
    pollTask?.cancel()
    pollTask = Task { @MainActor in
      // Immediate check in case user already joined the hotspot prior to opening the guide.
      checkJoinAndProceed(forceGatewayProbe: true)
      let started = Date()
      var tick = 0
      while !Task.isCancelled && !completedOnce {
        if Date().timeIntervalSince(started) > 180 {
          DiagnosticLog.shared.log(
            "HOTSPOT",
            "HotspotJoinGuideView poll timeout 180s announced=\(announcedOwnIp ?? "none")")
          cancelInFlightHandshake()
          if announcedOwnIp != nil {
            phase = .failed(L10n.fmt(.hotspotTimeoutAnnouncedFmt, task.ssid))
          } else {
            phase = .failed(L10n.fmt(.hotspotTimeoutJoinFmt, task.ssid))
          }
          endBackgroundTask()
          break
        }
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        if Task.isCancelled || completedOnce { break }
        tick += 1
        // For Scheme-B WIFI: QR or changed en0 IP, re-check every second (and probe every 3 s).
        checkJoinAndProceed(forceGatewayProbe: tick % 3 == 0)
      }
    }
  }

  private func autoCopyPasswordIfNeeded() {
    guard !autoCopiedPassword, HotspotJoinGuideView.shouldAutoCopyPassword(task) else { return }
    UIPasteboard.general.string = task.password
    autoCopiedPassword = true
    copiedPassword = true
  }

  /// `true` while a joined-but-unreachable host should still be shown as "waiting", not failed.
  private func withinHostWarmup(now: Date = Date()) -> Bool {
    if firstJoinedAt == nil { firstJoinedAt = now }
    return now.timeIntervalSince(firstJoinedAt ?? now) < HotspotJoinGuideView.hostWarmupGraceSeconds
  }

  private func ensureBackgroundTask() {
    guard bgTaskId == .invalid else { return }
    bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "MiniFileHotspotJoin") {
      DiagnosticLog.shared.log("HOTSPOT", "HotspotJoinGuideView bgTask expired")
      Task { @MainActor in
        endBackgroundTask()
      }
    }
    DiagnosticLog.shared.log(
      "HOTSPOT",
      "HotspotJoinGuideView bgTask started id=\(bgTaskId.rawValue) bgRemaining=\(DiagnosticLog.formatBackgroundTime(UIApplication.shared.backgroundTimeRemaining))"
    )
  }

  private func endBackgroundTask() {
    guard bgTaskId != .invalid else { return }
    let id = bgTaskId
    bgTaskId = .invalid
    DiagnosticLog.shared.log("HOTSPOT", "HotspotJoinGuideView bgTask ended id=\(id.rawValue)")
    UIApplication.shared.endBackgroundTask(id)
  }

  private func cancelInFlightHandshake() {
    handshakeGeneration &+= 1
    handshakeTask?.cancel()
    handshakeTask = nil
    handshakeOwnIp = nil
    handshakeHostIp = nil
    checkingInFlight = false
  }

  private func teardown() {
    pollTask?.cancel()
    pollTask = nil
    cancelInFlightHandshake()
    monitorHolder.stop()
    endBackgroundTask()
  }

  private func checkJoinAndProceed(
    forceGatewayProbe: Bool, userInitiated: Bool = false, isResume: Bool = false
  ) {
    guard !completedOnce else { return }
    let wifiAddrs = HostDiscovery.wifiStationAddresses()
    let currentOwnIp = wifiAddrs.first?.address
    let normalizedHostIp = task.hostIp?.trimmingCharacters(in: .whitespacesAndNewlines)

    if handshakeTask != nil {
      if HotspotJoinGuideView.shouldCancelInFlightHandshake(
        inFlightOwnIp: handshakeOwnIp,
        inFlightHostIp: handshakeHostIp,
        currentOwnIp: currentOwnIp,
        currentHostIp: normalizedHostIp)
      {
        DiagnosticLog.shared.log(
          "HOTSPOT",
          "cancelling stale handshake oldIp=\(handshakeOwnIp ?? "none") newIp=\(currentOwnIp ?? "none") oldHost=\(handshakeHostIp ?? "none") newHost=\(normalizedHostIp ?? "none")"
        )
        if handshakeOwnIp != currentOwnIp {
          firstJoinedAt = nil
        }
        cancelInFlightHandshake()
      } else if !userInitiated {
        return
      } else {
        cancelInFlightHandshake()
      }
    }

    guard
      let chosenWifi = HotspotJoinGuideView.selectHandshakeInterface(
        role: task.role,
        hostIp: normalizedHostIp,
        wifiAddrs: wifiAddrs,
        initialWifiIPs: initialWifiIPs,
        forceGatewayProbe: forceGatewayProbe,
        userInitiated: userInitiated,
        isResume: isResume)
    else { return }

    let hostIpRefinedSinceAnnounce =
      !(normalizedHostIp ?? "").isEmpty && normalizedHostIp != announcedHostIp
    if task.role == .receiverFromAndroidHotspot,
      announcedOwnIp == chosenWifi.address,
      !userInitiated,
      !isResume,
      !hostIpRefinedSinceAnnounce
    {
      // Avoid spamming `/api/peer/announce` every 1 s after a successful announce; resume to
      // `.active`, tapping Retry Connection, a refined `hostIp`, or an IP change still re-checks
      // HTTP & re-announces.
      return
    }

    handshakeGeneration &+= 1
    let gen = handshakeGeneration
    let snapshotTask = task
    handshakeOwnIp = chosenWifi.address
    handshakeHostIp = normalizedHostIp
    checkingInFlight = true
    handshakeTask = Task { @MainActor in
      await performHandshake(ownWifi: chosenWifi, task: snapshotTask, generation: gen)
    }
  }

  private func performHandshake(
    ownWifi: NetworkInterfaces.Address, task: HotspotJoinTask, generation: UInt64
  ) async {
    defer {
      if handshakeGeneration == generation {
        checkingInFlight = false
        handshakeTask = nil
        handshakeOwnIp = nil
        handshakeHostIp = nil
      }
    }

    switch task.role {
    case .receiverFromAndroidHotspot:
      let bgRem = UIApplication.shared.backgroundTimeRemaining
      if HotspotJoinGuideView.shouldDeferReceiverAnnounce(
        isBackground: scenePhase == .background,
        backgroundTimeRemaining: bgRem)
      {
        DiagnosticLog.shared.log(
          "HOTSPOT",
          "deferring receiver announce (low bg time) ownIp=\(ownWifi.address) bgRemaining=\(DiagnosticLog.formatBackgroundTime(bgRem))"
        )
        phase = .waitingForHost(
          ownIp: ownWifi.address, detail: L10n.tr(.hotspotDeferReturnToFiles))
        return
      }
      DiagnosticLog.shared.log(
        "HOTSPOT",
        "receiver handshake start ownIp=\(ownWifi.address) hostIp=\(task.hostIp ?? "none") bgRemaining=\(DiagnosticLog.formatBackgroundTime(bgRem))"
      )
      phase = .connectingToHost(ownIp: ownWifi.address)
      do {
        try await onAnnounceReceiverToHost(task, ownWifi.address)
        guard !Task.isCancelled, handshakeGeneration == generation else { return }
        // Keep `bgTaskId` alive until `.sessionStarted` dismisses this sheet (handing off to
        // `ServicesModel.beginTransferKeepAlive()`), and leave `completedOnce = false` so
        // returning to `.active` or tapping Retry Connection can restart/re-announce if needed.
        announcedOwnIp = ownWifi.address
        announcedHostIp = task.hostIp?.trimmingCharacters(in: .whitespacesAndNewlines)
        DiagnosticLog.shared.log(
          "HOTSPOT", "receiver handshake announced ok ownIp=\(ownWifi.address)")
        phase = .announcedWaitingForIncoming(ownIp: ownWifi.address)
      } catch is CancellationError {
        return
      } catch {
        guard !Task.isCancelled, handshakeGeneration == generation else { return }
        DiagnosticLog.shared.log(
          "HOTSPOT",
          "receiver handshake failed ownIp=\(ownWifi.address) err=\(error.localizedDescription)")
        // Host server may still be warming up: keep polling quietly before surfacing an error.
        if withinHostWarmup() {
          phase = .waitingForHost(
            ownIp: ownWifi.address, detail: L10n.tr(.hotspotRetryingNearby))
        } else {
          phase = .failed(L10n.fmt(.hotspotStillRetryingFmt, error.localizedDescription))
        }
      }

    case .senderToAndroidHotspot, .qrHotspotJoin:
      if case .waitingForHost = phase {
        // Keep the calm waiting UI while retrying.
      } else {
        phase = .connectingToHost(ownIp: ownWifi.address)
      }
      if var peer = await HostDiscovery.findHost(
        hintHost: task.hostIp,
        hintPort: task.hostPort,
        expectedId: task.expectedPeerId,
        selfId: selfId,
        deviceName: deviceName,
        wifiInterfaces: [ownWifi]
      ) {
        guard !Task.isCancelled, handshakeGeneration == generation else { return }
        if let tok = task.token, !tok.isEmpty {
          peer.linkToken = tok
        }
        do {
          completedOnce = true
          phase = .completed(L10n.fmt(.toastConnectedFmt, peer.name))
          endBackgroundTask()
          try await onFoundHostPeer(peer, task)
        } catch {
          guard !Task.isCancelled, handshakeGeneration == generation else { return }
          completedOnce = false
          phase = .failed(error.localizedDescription)
        }
      } else {
        guard !Task.isCancelled, handshakeGeneration == generation else { return }
        if task.hostIp != nil {
          if withinHostWarmup() {
            phase = .waitingForHost(
              ownIp: ownWifi.address,
              detail: L10n.tr(.hotspotStartingServerRetry))
          } else {
            phase = .failed(
              L10n.fmt(
                .hotspotHostNotAnsweringFmt, ownWifi.address,
                task.peerName ?? L10n.tr(.hotspotHostFallback))
            )
          }
        } else {
          // Silent return to waiting if user hasn't switched networks yet on `WIFI:` periodic
          // check.
          if initialWifiIPs.contains(ownWifi.address) {
            phase = .waitingForWifi
          } else if withinHostWarmup() {
            phase = .waitingForHost(
              ownIp: ownWifi.address, detail: L10n.tr(.hotspotLookingRetry))
          } else {
            phase = .failed(L10n.fmt(.hotspotNoHostRespondedFmt, ownWifi.address))
          }
        }
      }
    }
  }
}

private final class WifiMonitorHolder: @unchecked Sendable {
  private let lock = NSLock()
  private var monitor: NWPathMonitor?
  private let queue = DispatchQueue(label: "minifile.hotspotjoin.path")

  func start(onChange: @escaping @Sendable () -> Void) {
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

  func stop() {
    let m: NWPathMonitor? = lock.withLock {
      let cur = monitor
      monitor = nil
      return cur
    }
    m?.cancel()
  }
}
