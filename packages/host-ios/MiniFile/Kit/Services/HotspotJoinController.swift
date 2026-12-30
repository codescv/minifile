import Combine
import Foundation
import UIKit

/// Pure-Combine/UIKit hotspot join state machine extracted from legacy `HotspotJoinGuideView`.
/// Manages `NWPathMonitor`, 1 s polling, `UIBackgroundTaskIdentifier`, and receiver/sender handshakes
/// while publishing structured join-state updates for `MiniFileTransferPlugin`.
@MainActor
public final class HotspotJoinController: ObservableObject {
  public enum Phase: Equatable, Sendable {
    case idle
    case waitingForWifi
    case joining(ownIp: String)
    case finding(ownIp: String, detail: String)
    case announced(ownIp: String)
    case connected(peer: PeerInfo?, message: String)
    case failed(message: String)
  }

  @Published public private(set) var activeTask: HotspotJoinTask?
  @Published public private(set) var phase: Phase = .idle
  @Published public private(set) var statusMessage: String = ""

  private weak var model: AppModel?
  private weak var services: ServicesModel?
  private var cancellables = Set<AnyCancellable>()

  private var bgTaskId: UIBackgroundTaskIdentifier = .invalid
  private var initialWifiIPs: Set<String> = []
  private var checkingInFlight = false
  private var completedOnce = false
  private var monitorHolder = WifiMonitorHolder()
  private var autoCopiedPassword = false
  private var firstJoinedAt: Date?
  private var pollTask: Task<Void, Never>?
  private var handshakeTask: Task<Void, Never>?
  private var handshakeOwnIp: String?
  private var handshakeHostIp: String?
  private var handshakeGeneration: UInt64 = 0
  private var announcedOwnIp: String?
  private var announcedHostIp: String?
  private var isBackground = false

  public var onStateChanged: (() -> Void)?

  public init() {}

  public func attach(model: AppModel, services: ServicesModel) {
    self.model = model
    self.services = services
    cancellables.removeAll()
    services.$activeHotspotJoinTask
      .receive(on: RunLoop.main)
      .sink { [weak self] task in
        self?.handleTaskUpdate(task)
      }
      .store(in: &cancellables)
  }

  public func handleAppBecameActive() {
    isBackground = false
    guard activeTask != nil else { return }
    ensureBackgroundTask()
    checkJoinAndProceed(forceGatewayProbe: true, isResume: true)
  }

  public func handleDidEnterBackground() {
    isBackground = true
    guard activeTask != nil else { return }
    ensureBackgroundTask()
  }

  public func retryNow() {
    guard activeTask != nil else { return }
    checkJoinAndProceed(forceGatewayProbe: true, userInitiated: true)
  }

  public func cancel() {
    teardown()
    activeTask = nil
    phase = .idle
    statusMessage = ""
    services?.cancelHotspotJoin()
    onStateChanged?()
  }

  public func dismiss() {
    teardown()
    activeTask = nil
    phase = .idle
    statusMessage = ""
    if services?.activeHotspotJoinTask != nil {
      services?.activeHotspotJoinTask = nil
    }
    onStateChanged?()
  }

  private func handleTaskUpdate(_ task: HotspotJoinTask?) {
    guard let task else {
      if activeTask != nil {
        teardown()
        activeTask = nil
        phase = .idle
        statusMessage = ""
        onStateChanged?()
      }
      return
    }

    let previous = activeTask
    activeTask = task

    if previous?.id == task.id {
      if previous?.hostIp != task.hostIp,
        let ip = task.hostIp?.trimmingCharacters(in: .whitespacesAndNewlines), !ip.isEmpty
      {
        DiagnosticLog.shared.log("HOTSPOT", "HotspotJoinController hostIp refined -> \(ip)")
        checkJoinAndProceed(forceGatewayProbe: true)
      }
      onStateChanged?()
      return
    }

    // New task started.
    teardown()
    completedOnce = false
    autoCopiedPassword = false
    firstJoinedAt = nil
    announcedOwnIp = nil
    announcedHostIp = nil
    phase = .waitingForWifi
    statusMessage = L10n.tr(.hotspotWaitingWifi)
    autoCopyPasswordIfNeeded(task)
    startMonitoringAndPoll(task)
    onStateChanged?()
  }

  private func autoCopyPasswordIfNeeded(_ task: HotspotJoinTask) {
    guard !autoCopiedPassword, HotspotJoinCoordinator.shouldAutoCopyPassword(task) else { return }
    UIPasteboard.general.string = task.password
    autoCopiedPassword = true
  }

  private func startMonitoringAndPoll(_ task: HotspotJoinTask) {
    let liveWifi = Set(HostDiscovery.wifiStationAddresses().map(\.address))
    initialWifiIPs = task.preJoinWifiIPs.isEmpty ? liveWifi : task.preJoinWifiIPs
    ensureBackgroundTask()
    monitorHolder.start { [weak self] in
      Task { @MainActor [weak self] in
        self?.checkJoinAndProceed(forceGatewayProbe: false)
      }
    }
    pollTask?.cancel()
    pollTask = Task { @MainActor [weak self] in
      guard let self else { return }
      self.checkJoinAndProceed(forceGatewayProbe: true)
      let started = Date()
      var tick = 0
      while !Task.isCancelled && !self.completedOnce {
        if Date().timeIntervalSince(started) > 180 {
          self.cancelInFlightHandshake()
          let msg =
            self.announcedOwnIp != nil
            ? L10n.fmt(.hotspotTimeoutAnnouncedFmt, task.ssid)
            : L10n.fmt(.hotspotTimeoutJoinFmt, task.ssid)
          self.updatePhase(.failed(message: msg), message: msg)
          self.endBackgroundTask()
          break
        }
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        if Task.isCancelled || self.completedOnce { break }
        tick += 1
        self.checkJoinAndProceed(forceGatewayProbe: tick % 3 == 0)
      }
    }
  }

  private func withinHostWarmup(now: Date = Date()) -> Bool {
    if firstJoinedAt == nil { firstJoinedAt = now }
    return now.timeIntervalSince(firstJoinedAt ?? now)
      < HotspotJoinCoordinator.hostWarmupGraceSeconds
  }

  private func ensureBackgroundTask() {
    guard bgTaskId == .invalid else { return }
    bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "MiniFileHotspotJoin") {
      Task { @MainActor [weak self] in
        self?.endBackgroundTask()
      }
    }
  }

  private func endBackgroundTask() {
    guard bgTaskId != .invalid else { return }
    let id = bgTaskId
    bgTaskId = .invalid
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

  private func updatePhase(_ newPhase: Phase, message: String) {
    phase = newPhase
    statusMessage = message
    onStateChanged?()
  }

  private func checkJoinAndProceed(
    forceGatewayProbe: Bool, userInitiated: Bool = false, isResume: Bool = false
  ) {
    guard !completedOnce, let task = activeTask else { return }
    let wifiAddrs = HostDiscovery.wifiStationAddresses()
    let currentOwnIp = wifiAddrs.first?.address
    let normalizedHostIp = task.hostIp?.trimmingCharacters(in: .whitespacesAndNewlines)

    if handshakeTask != nil {
      if HotspotJoinCoordinator.shouldCancelInFlightHandshake(
        inFlightOwnIp: handshakeOwnIp,
        inFlightHostIp: handshakeHostIp,
        currentOwnIp: currentOwnIp,
        currentHostIp: normalizedHostIp)
      {
        if handshakeOwnIp != currentOwnIp { firstJoinedAt = nil }
        cancelInFlightHandshake()
      } else if !userInitiated {
        return
      } else {
        cancelInFlightHandshake()
      }
    }

    guard
      let chosenWifi = HotspotJoinCoordinator.selectHandshakeInterface(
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
      return
    }

    handshakeGeneration &+= 1
    let gen = handshakeGeneration
    handshakeOwnIp = chosenWifi.address
    handshakeHostIp = normalizedHostIp
    checkingInFlight = true
    handshakeTask = Task { @MainActor [weak self] in
      await self?.performHandshake(ownWifi: chosenWifi, task: task, generation: gen)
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
    guard let services, let model else { return }

    switch task.role {
    case .receiverFromAndroidHotspot:
      let bgRem = UIApplication.shared.backgroundTimeRemaining
      if HotspotJoinCoordinator.shouldDeferReceiverAnnounce(
        isBackground: isBackground, backgroundTimeRemaining: bgRem)
      {
        let detail = L10n.tr(.hotspotDeferReturnToFiles)
        updatePhase(.finding(ownIp: ownWifi.address, detail: detail), message: detail)
        return
      }
      updatePhase(
        .joining(ownIp: ownWifi.address),
        message: L10n.fmt(.hotspotJoinedConnectingFmt, ownWifi.address))
      do {
        try await services.announceReceiverToHotspotHost(task: task, ownIp: ownWifi.address)
        guard !Task.isCancelled, handshakeGeneration == generation else { return }
        announcedOwnIp = ownWifi.address
        announcedHostIp = task.hostIp?.trimmingCharacters(in: .whitespacesAndNewlines)
        updatePhase(
          .announced(ownIp: ownWifi.address),
          message: L10n.fmt(.hotspotReadyReceiveFmt, ownWifi.address))
      } catch is CancellationError {
        return
      } catch {
        guard !Task.isCancelled, handshakeGeneration == generation else { return }
        if withinHostWarmup() {
          let detail = L10n.tr(.hotspotRetryingNearby)
          updatePhase(.finding(ownIp: ownWifi.address, detail: detail), message: detail)
        } else {
          let msg = L10n.fmt(.hotspotStillRetryingFmt, error.localizedDescription)
          updatePhase(.failed(message: msg), message: msg)
        }
      }

    case .senderToAndroidHotspot, .qrHotspotJoin:
      if case .finding = phase {
      } else {
        updatePhase(
          .joining(ownIp: ownWifi.address),
          message: L10n.fmt(.hotspotJoinedConnectingFmt, ownWifi.address))
      }
      let selfId = model.settings.deviceId
      let deviceName = model.settings.deviceName
      if var peer = await HostDiscovery.findHost(
        hintHost: task.hostIp,
        hintPort: task.hostPort,
        expectedId: task.expectedPeerId,
        selfId: selfId,
        deviceName: deviceName,
        wifiInterfaces: [ownWifi]
      ) {
        guard !Task.isCancelled, handshakeGeneration == generation else { return }
        if let tok = task.token, !tok.isEmpty { peer.linkToken = tok }
        do {
          completedOnce = true
          let msg = L10n.fmt(.toastConnectedFmt, peer.name)
          updatePhase(.connected(peer: peer, message: msg), message: msg)
          endBackgroundTask()
          try await services.completeHotspotJoin(foundPeer: peer, task: task)
        } catch {
          guard !Task.isCancelled, handshakeGeneration == generation else { return }
          completedOnce = false
          updatePhase(.failed(message: error.localizedDescription), message: error.localizedDescription)
        }
      } else {
        guard !Task.isCancelled, handshakeGeneration == generation else { return }
        if task.hostIp != nil {
          if withinHostWarmup() {
            let detail = L10n.tr(.hotspotStartingServerRetry)
            updatePhase(.finding(ownIp: ownWifi.address, detail: detail), message: detail)
          } else {
            let msg = L10n.fmt(
              .hotspotHostNotAnsweringFmt, ownWifi.address,
              task.peerName ?? L10n.tr(.hotspotHostFallback))
            updatePhase(.failed(message: msg), message: msg)
          }
        } else if initialWifiIPs.contains(ownWifi.address) {
          updatePhase(.waitingForWifi, message: L10n.tr(.hotspotWaitingWifi))
        } else if withinHostWarmup() {
          let detail = L10n.tr(.hotspotLookingRetry)
          updatePhase(.finding(ownIp: ownWifi.address, detail: detail), message: detail)
        } else {
          let msg = L10n.fmt(.hotspotNoHostRespondedFmt, ownWifi.address)
          updatePhase(.failed(message: msg), message: msg)
        }
      }
    }
  }
}
