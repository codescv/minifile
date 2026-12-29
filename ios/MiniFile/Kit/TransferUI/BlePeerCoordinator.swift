import CoreBluetooth
import Foundation
import SwiftUI

// MARK: - Public Models & Errors

public struct IncomingBleOffer: Identifiable, Equatable, Sendable {
  public let id: UUID
  public var senderId: String
  public var senderName: String
  public var files: Int
  public var bytes: Int64
  public var token: String
  public var senderLanIPs: [String]
  public var expiresAt: Date

  public init(
    id: UUID = UUID(),
    senderId: String,
    senderName: String,
    files: Int,
    bytes: Int64,
    token: String,
    senderLanIPs: [String],
    expiresAt: Date = Date().addingTimeInterval(60)
  ) {
    self.id = id
    self.senderId = senderId
    self.senderName = senderName
    self.files = files
    self.bytes = bytes
    self.token = token
    self.senderLanIPs = senderLanIPs
    self.expiresAt = expiresAt
  }
}

public enum BleNegotiationOutcome: Equatable, Sendable {
  case directLan(PeerInfo)
  case joinAndroidHotspot(HotspotJoinTask)
  /// Zero-QR / zero-password BLE L2CAP CoC link (`MFL2` v1) to an Android receiver.
  case l2cap(L2capLink)
}

/// An open BLE L2CAP Connection-Oriented Channel plus the `MFL2` session parameters.
/// The `CBL2CAPChannel` must stay strongly referenced for as long as the transfer runs.
public final class L2capLink: Equatable, @unchecked Sendable {
  public enum Direction: Sendable { case outgoing, incoming }

  public let channel: CBL2CAPChannel
  public let direction: Direction
  /// Single-use BLE `hello.tok` carried in the `MFL2` `begin` frame.
  public let token: String
  public let peerId: String
  public let peerName: String
  public let files: Int
  public let bytes: Int64

  init(
    channel: CBL2CAPChannel, direction: Direction, token: String, peerId: String,
    peerName: String, files: Int, bytes: Int64
  ) {
    self.channel = channel
    self.direction = direction
    self.token = token
    self.peerId = peerId
    self.peerName = peerName
    self.files = files
    self.bytes = bytes
  }

  public var psm: UInt16 { UInt16(channel.psm) }

  /// Wraps the channel's streams on a dedicated I/O thread (never blocks `@MainActor`).
  public func makeStreamChannel() -> StreamMFL2Channel {
    StreamMFL2Channel(input: channel.inputStream, output: channel.outputStream)
  }

  public static func == (lhs: L2capLink, rhs: L2capLink) -> Bool { lhs === rhs }
}

public enum BleNegotiationError: Error, LocalizedError, Equatable {
  case bluetoothUnavailable(String)
  case peerNotFound(String)
  case connectionFailed(String)
  case timedOut(String)
  case declined(String, reason: String)
  case remoteError(String)
  case unsupportedPair
  case cancelled

  public var errorDescription: String? {
    switch self {
    case .bluetoothUnavailable(let msg): return msg
    case .peerNotFound(let name): return L10n.fmt(.bleErrPeerNotFoundFmt, name)
    case .connectionFailed(let msg): return L10n.fmt(.bleErrLinkFailedFmt, msg)
    case .timedOut(let step): return L10n.fmt(.bleErrTimedOutFmt, step)
    case .declined(let name, let reason):
      switch reason {
      case "busy": return L10n.fmt(.bleErrBusyFmt, name)
      case "timeout": return L10n.fmt(.bleErrNoResponseFmt, name)
      case "perm": return L10n.fmt(.bleErrMissingPermFmt, name)
      default: return L10n.fmt(.bleErrDeclinedFmt, name)
      }
    case .remoteError(let code):
      switch code {
      case "lohs_failed":
        return L10n.tr(.bleErrLohsFailed)
      case "perm":
        return L10n.tr(.bleErrRemotePerm)
      case "busy":
        return L10n.tr(.bleErrRemoteBusy)
      case "cancelled":
        return L10n.tr(.bleErrRemoteCancelled)
      default:
        return L10n.fmt(.bleErrNegotiationFmt, code)
      }
    case .unsupportedPair:
      return L10n.tr(.bleErrUnsupportedPair)
    case .cancelled:
      return L10n.tr(.cancelled)
    }
  }
}

// MARK: - BLE Coordinator (Central + Peripheral)

/// Coordinates passive BLE peer discovery (`MF:<id6>:<name>` + Android `0xFFFF`) and GATT
/// hotspot negotiation (`INFO` / `CTRL` / `EVT`) on `DispatchQueue.main`.
/// Radios are initialized lazily: `acquireBrowsing()` (Transfer tab / Send sheet) may trigger the
/// one-time Bluetooth permission prompt, while `acquirePresence()` (held by `RootView` whenever the
/// app is in the foreground, on every tab) only powers up once Bluetooth is already authorized, so
/// cold launch never shows an unsolicited system dialog. Once added, the GATT service stays
/// registered for the lifetime of the process.
@MainActor
public final class BlePeerCoordinator: ObservableObject {
  @Published public private(set) var blePeers: [PeerInfo] = []
  @Published public private(set) var bluetoothStatusBanner: String?
  @Published public var pendingIncomingOffer: IncomingBleOffer?
  @Published public private(set) var negotiationPhase: String?

  public var selfId = "ios000"
  public var deviceName = "iPhone"
  public var appVersion = "1.3.1"

  /// Starts/verifies `HttpFileServer`, arms the non-locking pre-approved BLE begin token, and
  /// returns the bound HTTP port.
  public var onPrepareLocalHttpReceiver: (@MainActor (String) async -> UInt16)?
  /// Triggered when an Android sender starts LOHS (`lohs-s`) and sends `hotspot` credentials over BLE.
  public var onReceiverHotspotJoinRequested: (@MainActor (HotspotJoinTask) -> Void)?
  /// Triggered when an accepted Android sender opened our published L2CAP channel (`MFL2` receiver).
  public var onIncomingL2capLink: (@MainActor (L2capLink) -> Void)?
  /// Triggered when the incoming BLE responder transfer terminates (`.done` / `.error` /
  /// `stopAll`), carrying the cleared `hello.tok` so the HTTP layer can release any matching
  /// pre-approval token.
  public var onResponderTransferTerminated: (@MainActor (String?) -> Void)?
  public var localHttpPortProvider: @MainActor () -> UInt16 = { PeerProtocol.defaultHttpPort }
  public var localLanIPsProvider: @MainActor () -> [String] = {
    NetworkInterfaces.ipv4Addresses().map(\.address)
  }

  fileprivate let serviceUUID = CBUUID(string: HotspotBleUUIDs.service)
  fileprivate let infoUUID = CBUUID(string: HotspotBleUUIDs.infoCharacteristic)
  fileprivate let ctrlUUID = CBUUID(string: HotspotBleUUIDs.ctrlCharacteristic)
  fileprivate let evtUUID = CBUUID(string: HotspotBleUUIDs.evtCharacteristic)

  private var delegateProxy: BleDelegateProxy?
  private var centralManager: CBCentralManager?
  private var peripheralManager: CBPeripheralManager?
  private var gattServiceAdded = false
  private var gattInfoChar: CBMutableCharacteristic?
  private var gattCtrlChar: CBMutableCharacteristic?
  private var gattEvtChar: CBMutableCharacteristic?

  private var browsingRefCount = 0
  private var presenceRefCount = 0
  private var advertisedLocalName: String?
  private var sweepTimer: Timer?

  // Discovered peripherals & passive peers
  private var discoveredPeersById6: [String: PeerInfo] = [:]
  private var peripheralsById6: [String: CBPeripheral] = [:]
  private var id6ByPeripheralId: [UUID: String] = [:]

  // Serialized fallback GATT INFO read when advertisement lacked name & mfg payload (Spec §2.1)
  private var infoProbedPeripherals = Set<UUID>()
  private var infoProbePeripheral: CBPeripheral?
  private var infoProbeTimeoutTask: Task<Void, Never>?

  // Active Central negotiation state (Sender role)
  private final class CentralSession {
    let peripheral: CBPeripheral
    let peerName: String
    var ctrlChar: CBCharacteristic?
    var evtChar: CBCharacteristic?
    var evtReassembler = BleFrameCodec.Reassembler()
    var readyContinuation: CheckedContinuation<Void, Error>?
    var writeContinuation: CheckedContinuation<Void, Error>?
    var messageContinuation: CheckedContinuation<HotspotLinkMessage, Error>?
    var l2capContinuation: CheckedContinuation<CBL2CAPChannel, Error>?
    var openedL2cap: CBL2CAPChannel?
    var queuedMessages: [HotspotLinkMessage] = []

    init(peripheral: CBPeripheral, peerName: String) {
      self.peripheral = peripheral
      self.peerName = peerName
    }
  }
  private var centralSession: CentralSession?

  // Active Peripheral responder state (Receiver role)
  private var ctrlReassemblers: [UUID: BleFrameCodec.Reassembler] = [:]
  private var activeResponderCentral: CBCentral?
  private var activeResponderHello: HotspotLinkMessage.Hello?
  private var consentTimeoutTask: Task<Void, Never>?
  private var pendingNotifyFrames: [(Data, CBCentral?)] = []

  // Published L2CAP CoC PSM for an accepted incoming offer (Android → iPhone `MFL2`).
  private var publishedPsm: CBL2CAPPSM = 0
  private var l2capPublishContinuation: CheckedContinuation<CBL2CAPPSM, Never>?
  private var l2capIncomingToken: String?
  private var l2capIncomingOffer: (id: String, name: String, files: Int, bytes: Int64)?
  private var l2capChannelWatchdog: Task<Void, Never>?
  private var activeIncomingL2cap: L2capLink?

  public init() {}

  // MARK: Lifecycle & Browsing Refcount

  public func updateIdentity(selfId: String, deviceName: String, appVersion: String) {
    let normalizedId = selfId.lowercased()
    let changed = (self.selfId != normalizedId || self.deviceName != deviceName)
    self.selfId = normalizedId
    self.deviceName = deviceName
    self.appVersion = appVersion
    if changed && (browsingRefCount > 0 || presenceRefCount > 0) {
      syncAdvertisingState()
    }
  }

  public func acquireBrowsing() {
    browsingRefCount += 1
    DiagnosticLog.shared.log("BLE", "acquireBrowsing count=\(browsingRefCount)")
    ensureManagersInitialized()
    syncScanningState()
    syncAdvertisingState()
    if sweepTimer == nil {
      sweepTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
        Task { @MainActor [weak self] in
          self?.pruneStaleBlePeers()
        }
      }
    }
  }

  public func releaseBrowsing() {
    browsingRefCount = max(0, browsingRefCount - 1)
    DiagnosticLog.shared.log("BLE", "releaseBrowsing count=\(browsingRefCount)")
    if browsingRefCount == 0 {
      stopScanning()
      sweepTimer?.invalidate()
      sweepTimer = nil
      // Foreground-wide presence (if held) keeps advertising + GATT alive on every tab.
      syncAdvertisingState()
    }
  }

  /// Whether the user already granted Bluetooth (so powering up never shows a prompt).
  public static var isBluetoothAuthorized: Bool {
    CBManager.authorization == .allowedAlways
  }

  /// Foreground-wide passive presence: keeps the GATT service registered and advertises
  /// `MF:<id6>:<name>` while the app is active on ANY tab, so Android senders can always reach
  /// this iPhone. Never triggers the system Bluetooth prompt (managers are only created here when
  /// Bluetooth is already authorized; otherwise the first `acquireBrowsing()` creates them).
  public func acquirePresence() {
    presenceRefCount += 1
    let authorized = delegateProxy != nil || bluetoothAuthorizedProvider()
    DiagnosticLog.shared.log(
      "BLE", "acquirePresence count=\(presenceRefCount) authorized=\(authorized)")
    if delegateProxy == nil {
      guard authorized else { return }
      ensureManagersInitialized()
    }
    syncAdvertisingState()
  }

  public func releasePresence() {
    presenceRefCount = max(0, presenceRefCount - 1)
    DiagnosticLog.shared.log("BLE", "releasePresence count=\(presenceRefCount)")
    syncAdvertisingState()
  }

  /// Injectable for tests (hostless XCTest must never touch CoreBluetooth TCC state).
  public var bluetoothAuthorizedProvider: @MainActor () -> Bool = {
    BlePeerCoordinator.isBluetoothAuthorized
  }

  public var isPresenceActive: Bool { presenceRefCount > 0 }
  public var isRadioInitialized: Bool { delegateProxy != nil }
  public var isAdvertising: Bool { peripheralManager?.isAdvertising ?? false }

  public func stopAll() {
    browsingRefCount = 0
    presenceRefCount = 0
    stopScanning()
    stopAdvertising()
    sweepTimer?.invalidate()
    sweepTimer = nil
    cancelActiveCentralNegotiation()
    consentTimeoutTask?.cancel()
    consentTimeoutTask = nil
    pendingIncomingOffer = nil
    let clearedTok = activeResponderHello?.tok
    activeResponderCentral = nil
    activeResponderHello = nil
    finishIncomingL2cap()
    if let clearedTok, !clearedTok.isEmpty {
      onResponderTransferTerminated?(clearedTok)
    }
  }

  private func ensureManagersInitialized() {
    guard delegateProxy == nil else { return }
    let proxy = BleDelegateProxy(owner: self)
    delegateProxy = proxy
    centralManager = CBCentralManager(delegate: proxy, queue: .main)
    peripheralManager = CBPeripheralManager(delegate: proxy, queue: .main)
  }

  private func refreshBluetoothBanner() {
    guard let cm = centralManager else {
      bluetoothStatusBanner = nil
      return
    }
    switch cm.state {
    case .poweredOn, .unknown, .resetting:
      bluetoothStatusBanner = nil
    case .poweredOff:
      bluetoothStatusBanner = L10n.tr(.bleBannerPoweredOff)
    case .unauthorized:
      bluetoothStatusBanner = L10n.tr(.bleBannerUnauthorized)
    case .unsupported:
      bluetoothStatusBanner = nil  // Clean silent fallback on Simulator / unsupported hardware
    @unknown default:
      bluetoothStatusBanner = nil
    }
  }

  private func syncScanningState() {
    guard let cm = centralManager else { return }
    if browsingRefCount > 0 && cm.state == .poweredOn {
      if !cm.isScanning {
        DiagnosticLog.shared.log("BLE", "scan start")
        cm.scanForPeripherals(
          withServices: [serviceUUID],
          options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
      }
    } else if cm.state == .poweredOn && cm.isScanning {
      DiagnosticLog.shared.log("BLE", "scan stop")
      cm.stopScan()
    }
  }

  private func stopScanning() {
    if let cm = centralManager, cm.state == .poweredOn, cm.isScanning {
      DiagnosticLog.shared.log("BLE", "scan stop")
      cm.stopScan()
    }
    if let probe = infoProbePeripheral {
      infoProbeTimeoutTask?.cancel()
      infoProbeTimeoutTask = nil
      infoProbePeripheral = nil
      centralManager?.cancelPeripheralConnection(probe)
    }
  }

  private func syncAdvertisingState() {
    guard let pm = peripheralManager else { return }
    guard pm.state == .poweredOn else { return }
    if !gattServiceAdded {
      setupGattService(on: pm)
      return  // `didAdd service` will call `syncAdvertisingState()` again.
    }
    guard browsingRefCount > 0 || presenceRefCount > 0 else {
      stopAdvertising()
      return
    }
    let desiredName = BleAdvCodec.encodeIosLocalName(deviceId: selfId, name: deviceName)
    if pm.isAdvertising && advertisedLocalName == desiredName {
      return
    }
    if pm.isAdvertising {
      pm.stopAdvertising()
    }
    advertisedLocalName = desiredName
    DiagnosticLog.shared.log(
      "BLE",
      "advertising start localName=\(desiredName) browsing=\(browsingRefCount) presence=\(presenceRefCount)"
    )
    pm.startAdvertising([
      CBAdvertisementDataServiceUUIDsKey: [serviceUUID],
      CBAdvertisementDataLocalNameKey: desiredName,
    ])
  }

  private func stopAdvertising() {
    if let pm = peripheralManager, pm.isAdvertising {
      DiagnosticLog.shared.log("BLE", "advertising stop")
      pm.stopAdvertising()
    }
    advertisedLocalName = nil
  }

  private func setupGattService(on pm: CBPeripheralManager) {
    let info = CBMutableCharacteristic(
      type: infoUUID, properties: [.read], value: nil, permissions: [.readable])
    // Accept both ATT Write Request and Write Command so any Android stack succeeds.
    let ctrl = CBMutableCharacteristic(
      type: ctrlUUID, properties: [.write, .writeWithoutResponse], value: nil,
      permissions: [.writeable])
    let evt = CBMutableCharacteristic(
      type: evtUUID, properties: [.notify], value: nil, permissions: [])
    let svc = CBMutableService(type: serviceUUID, primary: true)
    svc.characteristics = [info, ctrl, evt]
    gattInfoChar = info
    gattCtrlChar = ctrl
    gattEvtChar = evt
    pm.add(svc)
  }

  private func publishPeers() {
    blePeers = discoveredPeersById6.values
      .filter { $0.platform?.lowercased() != "ios" }
      .sorted { VfsPath.naturalLess($0.name, $1.name) }
  }

  private func pruneStaleBlePeers() {
    let now = Date()
    let before = discoveredPeersById6.count
    discoveredPeersById6 = discoveredPeersById6.filter {
      now.timeIntervalSince($0.value.lastSeen) < 45
    }
    if discoveredPeersById6.count != before {
      publishPeers()
    }
  }

  // MARK: Central Sender API (iOS → Android `lohs-r` or `lan`)

  public func negotiateSend(
    to peer: PeerInfo, files: Int, bytes: Int64
  ) async throws -> BleNegotiationOutcome {
    ensureManagersInitialized()
    guard let cm = centralManager else {
      throw BleNegotiationError.bluetoothUnavailable(L10n.tr(.bleErrNotReady))
    }
    if cm.state != .poweredOn {
      let msg =
        bluetoothStatusBanner ?? L10n.fmt(.bleErrTurnOnFmt, peer.name)
      throw BleNegotiationError.bluetoothUnavailable(msg)
    }
    let id6 = String(peer.id.lowercased().prefix(6))
    guard let peripheral = peripheralsById6[peer.id.lowercased()] ?? peripheralsById6[id6] else {
      throw BleNegotiationError.peerNotFound(peer.name)
    }

    cancelActiveCentralNegotiation()
    if let probe = infoProbePeripheral {
      infoProbeTimeoutTask?.cancel()
      infoProbeTimeoutTask = nil
      infoProbePeripheral = nil
      cm.cancelPeripheralConnection(probe)
    }

    let session = CentralSession(peripheral: peripheral, peerName: peer.name)
    centralSession = session
    peripheral.delegate = delegateProxy
    negotiationPhase = L10n.fmt(.blePhaseConnectingFmt, peer.name)

    do {
      try await connectAndPrepareCentral(session: session, cm: cm, timeoutSeconds: 12)
      let tok = HotspotToken.generate()
      let hello = HotspotLinkMessage.hello(
        .init(
          v: 1,
          id: selfId,
          name: deviceName,
          os: "ios",
          ver: appVersion,
          files: files,
          bytes: bytes,
          tok: tok,
          lan: localLanIPsProvider()))
      try await writeCentralMessage(hello, session: session)

      negotiationPhase = L10n.fmt(.blePhaseWaitingAcceptFmt, peer.name)
      let firstReply = try await awaitCentralMessage(
        session: session, step: L10n.tr(.bleStepApproval), timeoutSeconds: 65)
      let ack: HotspotLinkMessage.Ack
      switch firstReply {
      case .ack(let a):
        ack = a
      case .decline(let reason):
        throw BleNegotiationError.declined(peer.name, reason: reason)
      case .error(let code):
        throw BleNegotiationError.remoteError(code)
      default:
        throw BleNegotiationError.connectionFailed(
          L10n.fmt(.bleErrUnexpectedHandshakeFmt, peer.name))
      }

      // Spec §1 & §2.3 step 3: if both phones already share a /24 and `/api/peer/info` responds, skip hotspot!
      let remotePort = ack.port > 0 ? ack.port : PeerProtocol.defaultHttpPort
      for lanIp in HotspotLink.matchingLanCandidates(remoteLanIPs: ack.lan) {
        if var directPeer = try? await PeerDiscovery.probe(
          host: lanIp, port: remotePort, timeout: 1.5)
        {
          directPeer.linkToken = tok
          try? await writeCentralMessage(.link(mode: .lan), session: session)
          negotiationPhase = nil
          return .directLan(directPeer)
        }
      }

      // Zero-QR / zero-password BLE L2CAP CoC (`MFL2` v1) for payloads up to 50 MB.
      if HostLinkMode.decide(
        senderOs: "ios", receiverOs: ack.os, lanReachable: false, psm: ack.psm, bytes: bytes)
        == .l2cap
      {
        negotiationPhase = L10n.fmt(.blePhaseConnectingFmt, ack.name)
        try await writeCentralMessage(.link(mode: .l2cap), session: session)
        do {
          DiagnosticLog.shared.log(
            "BLE", "L2CAP central open start psm=\(ack.psm) peer=\(ack.name)")
          let channel = try await openCentralL2cap(
            session: session, psm: ack.psm, timeoutSeconds: MFL2Protocol.openTimeoutSeconds)
          DiagnosticLog.shared.log("BLE", "L2CAP central open ok psm=\(channel.psm)")
          negotiationPhase = nil
          return .l2cap(
            L2capLink(
              channel: channel, direction: .outgoing, token: tok, peerId: ack.id,
              peerName: ack.name, files: files, bytes: bytes))
        } catch BleNegotiationError.cancelled {
          throw BleNegotiationError.cancelled
        } catch {
          // Graceful fallback to the Android-hosted Wi-Fi hotspot on the same GATT session.
          DiagnosticLog.shared.log(
            "BLE",
            "L2CAP central open failed psm=\(ack.psm) err=\(error.localizedDescription) -> fallback hotspot"
          )
          negotiationPhase = L10n.fmt(.blePhaseFallbackHotspotFmt, ack.name)
        }
      }

      guard
        let mode = HostLinkMode.decide(
          senderOs: "ios", receiverOs: ack.os, lanReachable: false),
        mode == .lohsReceiver
      else {
        throw BleNegotiationError.unsupportedPair
      }

      negotiationPhase = L10n.fmt(.blePhaseStartingHotspotFmt, ack.name)
      try await writeCentralMessage(.link(mode: .lohsReceiver), session: session)

      let hotspotReply = try await awaitCentralMessage(
        session: session, step: L10n.tr(.bleStepHotspotStartup), timeoutSeconds: 30)
      switch hotspotReply {
      case .hotspot(let creds):
        negotiationPhase = nil
        let joinTask = HotspotJoinTask(
          role: .senderToAndroidHotspot,
          ssid: creds.ssid,
          password: creds.pass,
          sec: creds.sec,
          hostIp: creds.ip,
          hostPort: creds.port,
          expectedPeerId: ack.id,
          peerName: ack.name,
          token: creds.tok,
          expectedFiles: files,
          expectedBytes: bytes)
        return .joinAndroidHotspot(joinTask)
      case .error(let code):
        throw BleNegotiationError.remoteError(code)
      case .decline(let reason):
        throw BleNegotiationError.declined(peer.name, reason: reason)
      default:
        throw BleNegotiationError.connectionFailed(
          L10n.fmt(.bleErrUnexpectedHotspotFmt, peer.name))
      }
    } catch {
      negotiationPhase = nil
      disconnectCentralSession()
      if error is CancellationError {
        throw BleNegotiationError.cancelled
      }
      throw error
    }
  }

  /// Best-effort `CTRL {"t":"joined","ip":"..."}` after joining Android's hotspot.
  public func notifyCentralJoined(ownIp: String) async {
    guard let session = centralSession, session.peripheral.state == .connected else { return }
    try? await writeCentralMessage(.joined(ip: ownIp), session: session)
  }

  /// Best-effort `CTRL {"t":"done","ok":...}` and clean GATT disconnect after HTTP transfer finishes.
  public func finishCentralSession(ok: Bool) async {
    if let session = centralSession, session.peripheral.state == .connected {
      try? await writeCentralMessage(.done(ok: ok), session: session)
    }
    negotiationPhase = nil
    disconnectCentralSession()
  }

  public func cancelActiveCentralNegotiation() {
    negotiationPhase = nil
    if let session = centralSession {
      session.readyContinuation?.resume(throwing: BleNegotiationError.cancelled)
      session.readyContinuation = nil
      session.writeContinuation?.resume(throwing: BleNegotiationError.cancelled)
      session.writeContinuation = nil
      session.messageContinuation?.resume(throwing: BleNegotiationError.cancelled)
      session.messageContinuation = nil
      session.l2capContinuation?.resume(throwing: BleNegotiationError.cancelled)
      session.l2capContinuation = nil
    }
    disconnectCentralSession()
  }

  private func disconnectCentralSession() {
    guard let session = centralSession else { return }
    centralSession = nil
    session.openedL2cap = nil
    if let cm = centralManager,
      session.peripheral.state == .connected || session.peripheral.state == .connecting
    {
      cm.cancelPeripheralConnection(session.peripheral)
    }
  }

  /// Schedules a main-actor timer that fails a still-pending continuation with `error`.
  /// (A task-group race would hang: exiting the group awaits the child stuck on the continuation.)
  private func timeoutTask(
    seconds: TimeInterval, _ fire: @escaping @MainActor () -> Void
  ) -> Task<Void, Never> {
    Task { @MainActor in
      try? await Task.sleep(nanoseconds: UInt64(max(0.05, seconds) * 1_000_000_000))
      if !Task.isCancelled { fire() }
    }
  }

  private func connectAndPrepareCentral(
    session: CentralSession, cm: CBCentralManager, timeoutSeconds: TimeInterval
  ) async throws {
    let timer = timeoutTask(seconds: timeoutSeconds) {
      guard let c = session.readyContinuation else { return }
      session.readyContinuation = nil
      c.resume(throwing: BleNegotiationError.timedOut(L10n.tr(.bleStepConnect)))
    }
    defer { timer.cancel() }
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      session.readyContinuation = cont
      cm.connect(session.peripheral, options: nil)
    }
  }

  private func openCentralL2cap(
    session: CentralSession, psm: UInt16, timeoutSeconds: TimeInterval
  ) async throws -> CBL2CAPChannel {
    guard session.peripheral.state == .connected else {
      throw BleNegotiationError.connectionFailed(L10n.tr(.bleErrDisconnected))
    }
    let timer = timeoutTask(seconds: timeoutSeconds) {
      guard let c = session.l2capContinuation else { return }
      session.l2capContinuation = nil
      c.resume(throwing: BleNegotiationError.timedOut(L10n.tr(.bleStepL2capOpen)))
    }
    defer { timer.cancel() }
    let channel = try await withCheckedThrowingContinuation {
      (cont: CheckedContinuation<CBL2CAPChannel, Error>) in
      session.l2capContinuation = cont
      session.peripheral.openL2CAPChannel(CBL2CAPPSM(psm))
    }
    session.openedL2cap = channel
    return channel
  }

  private func writeCentralMessage(_ msg: HotspotLinkMessage, session: CentralSession) async throws
  {
    guard session.peripheral.state == .connected, let ctrl = session.ctrlChar else {
      throw BleNegotiationError.connectionFailed(L10n.tr(.bleErrDisconnected))
    }
    let raw = try msg.encode()
    let maxWrite = session.peripheral.maximumWriteValueLength(for: .withResponse)
    let chunkSize = BleFrameCodec.centralWriteChunkSize(maximumWriteValueLength: maxWrite)
    let frames = try BleFrameCodec.split(raw, chunkSize: chunkSize)
    DiagnosticLog.shared.log(
      "BLE",
      "TX CTRL \(Self.describeMessage(msg)) bytes=\(raw.count) frames=\(frames.count) maxWrite=\(maxWrite)"
    )
    for frame in frames {
      try Task.checkCancellation()
      let timer = timeoutTask(seconds: 8) {
        guard let c = session.writeContinuation else { return }
        session.writeContinuation = nil
        c.resume(throwing: BleNegotiationError.timedOut(L10n.tr(.bleStepWrite)))
      }
      defer { timer.cancel() }
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
        session.writeContinuation = cont
        session.peripheral.writeValue(frame, for: ctrl, type: .withResponse)
      }
    }
  }

  private func awaitCentralMessage(
    session: CentralSession, step: String, timeoutSeconds: TimeInterval
  ) async throws -> HotspotLinkMessage {
    if !session.queuedMessages.isEmpty {
      return session.queuedMessages.removeFirst()
    }
    let timer = timeoutTask(seconds: timeoutSeconds) {
      guard let c = session.messageContinuation else { return }
      session.messageContinuation = nil
      c.resume(throwing: BleNegotiationError.timedOut(step))
    }
    defer { timer.cancel() }
    return try await withCheckedThrowingContinuation {
      (cont: CheckedContinuation<HotspotLinkMessage, Error>) in
      session.messageContinuation = cont
    }
  }

  // MARK: Peripheral Responder API (Android → iOS `lohs-s` or `lan`)

  public func respondToIncomingOffer(accept: Bool, timedOut: Bool = false) async {
    consentTimeoutTask?.cancel()
    consentTimeoutTask = nil
    let offer = pendingIncomingOffer
    pendingIncomingOffer = nil
    guard let hello = activeResponderHello else { return }
    let central = activeResponderCentral

    if !accept {
      DiagnosticLog.shared.log(
        "BLE",
        "incoming offer declined sender=\(hello.name) reason=\(timedOut ? "timeout" : "user")")
      enqueueEvtNotify(.decline(reason: timedOut ? "timeout" : "user"), to: central)
      activeResponderCentral = nil
      activeResponderHello = nil
      return
    }

    let token = offer?.token ?? hello.tok
    DiagnosticLog.shared.log(
      "BLE",
      "incoming offer accepted sender=\(hello.name) files=\(hello.files) bytes=\(hello.bytes) tok=\(DiagnosticLogRedactor.tokenPrefix(token))"
    )
    let port = await onPrepareLocalHttpReceiver?(token) ?? localHttpPortProvider()
    // Publish an unencrypted L2CAP CoC (no pairing alert) so Android can push files directly over
    // Bluetooth with zero QR / zero password. Falls back to `psm = 0` (hotspot) when unavailable.
    let psm = await publishIncomingL2cap(
      token: token, senderId: hello.id, senderName: hello.name, files: hello.files,
      bytes: hello.bytes)
    guard activeResponderHello == hello else {
      finishIncomingL2cap()
      return
    }
    var caps = ["join", "p2p"]
    if psm > 0 { caps.append("l2cap") }
    let ack = HotspotLinkMessage.ack(
      .init(
        id: selfId,
        name: deviceName,
        os: "ios",
        caps: caps,
        port: port,
        lan: localLanIPsProvider(),
        psm: UInt16(psm)))
    enqueueEvtNotify(ack, to: central)
  }

  // MARK: L2CAP CoC Receiver (Android → iPhone `MFL2`)

  /// Publishes an unencrypted L2CAP channel and returns its PSM (`0` when unsupported / timed out).
  private func publishIncomingL2cap(
    token: String, senderId: String, senderName: String, files: Int, bytes: Int64
  ) async -> CBL2CAPPSM {
    finishIncomingL2cap()
    guard let pm = peripheralManager, pm.state == .poweredOn, !token.isEmpty else { return 0 }
    let timer = timeoutTask(seconds: 2) { [weak self] in
      guard let self = self, let c = self.l2capPublishContinuation else { return }
      self.l2capPublishContinuation = nil
      DiagnosticLog.shared.log("BLE", "L2CAP publish timed out")
      c.resume(returning: 0)
    }
    let psm = await withCheckedContinuation { (cont: CheckedContinuation<CBL2CAPPSM, Never>) in
      l2capPublishContinuation = cont
      pm.publishL2CAPChannel(withEncryption: false)
    }
    timer.cancel()
    DiagnosticLog.shared.log("BLE", "L2CAP publish result psm=\(psm)")
    guard psm > 0 else { return 0 }
    publishedPsm = psm
    l2capIncomingToken = token
    l2capIncomingOffer = (id: senderId, name: senderName, files: files, bytes: bytes)
    return psm
  }

  /// Unpublishes the PSM and drops the incoming channel (completion, error, cancel, or other mode).
  public func finishIncomingL2cap() {
    l2capChannelWatchdog?.cancel()
    l2capChannelWatchdog = nil
    l2capIncomingToken = nil
    l2capIncomingOffer = nil
    activeIncomingL2cap = nil
    if let c = l2capPublishContinuation {
      l2capPublishContinuation = nil
      c.resume(returning: 0)
    }
    if publishedPsm > 0 {
      let psm = publishedPsm
      publishedPsm = 0
      DiagnosticLog.shared.log("BLE", "L2CAP unpublish psm=\(psm)")
      if let pm = peripheralManager, pm.state == .poweredOn {
        pm.unpublishL2CAPChannel(psm)
      }
    }
  }

  public var publishedL2capPsm: UInt16 { UInt16(publishedPsm) }
  /// Peer ID of the currently accepted incoming BLE offer, if any.
  public var activeResponderPeerId: String? { activeResponderHello?.id }

  fileprivate func handleDidPublishL2cap(psm: CBL2CAPPSM, error: Error?) {
    if let error = error {
      DiagnosticLog.shared.log("BLE", "L2CAP didPublish error=\(error.localizedDescription)")
    }
    guard let c = l2capPublishContinuation else {
      // Late publish after timeout/cancel: release it immediately.
      if error == nil, psm > 0, psm != publishedPsm {
        peripheralManager?.unpublishL2CAPChannel(psm)
      }
      return
    }
    l2capPublishContinuation = nil
    c.resume(returning: error == nil ? psm : 0)
  }

  fileprivate func handleDidOpenIncomingL2cap(_ channel: CBL2CAPChannel?, error: Error?) {
    if let error = error {
      DiagnosticLog.shared.log("BLE", "L2CAP didOpen incoming error=\(error.localizedDescription)")
      return
    }
    guard let channel = channel, publishedPsm > 0, channel.psm == publishedPsm,
      activeIncomingL2cap == nil, let token = l2capIncomingToken,
      let offer = l2capIncomingOffer
    else { return }
    DiagnosticLog.shared.log(
      "BLE", "L2CAP incoming accepted psm=\(channel.psm) peer=\(offer.name)")
    // Single-use: one channel per accepted offer (either order vs GATT `link{l2cap}`).
    l2capIncomingToken = nil
    l2capChannelWatchdog?.cancel()
    l2capChannelWatchdog = nil
    let link = L2capLink(
      channel: channel, direction: .incoming, token: token, peerId: offer.id,
      peerName: offer.name, files: offer.files, bytes: offer.bytes)
    activeIncomingL2cap = link
    onIncomingL2capLink?(link)
  }

  /// Best-effort `EVT {"t":"ready","ip":"...","port":...}` if BLE link survived Camera/Settings switch.
  public func notifyPeripheralReady(ownIp: String, port: UInt16) {
    guard let central = activeResponderCentral else { return }
    enqueueEvtNotify(.ready(ip: ownIp, port: port), to: central)
  }

  private func enqueueEvtNotify(_ message: HotspotLinkMessage, to central: CBCentral?) {
    guard let raw = try? message.encode() else { return }
    let maxUpdate = central?.maximumUpdateValueLength ?? 20
    let chunkSize = BleFrameCodec.peripheralNotifyChunkSize(maximumUpdateValueLength: maxUpdate)
    guard let frames = try? BleFrameCodec.split(raw, chunkSize: chunkSize) else { return }
    DiagnosticLog.shared.log(
      "BLE",
      "TX EVT \(Self.describeMessage(message)) bytes=\(raw.count) frames=\(frames.count) mtu=\(maxUpdate)"
    )
    for f in frames {
      pendingNotifyFrames.append((f, central))
    }
    drainNotifyQueue()
  }

  fileprivate func drainNotifyQueue() {
    guard let pm = peripheralManager, pm.state == .poweredOn, let evtChar = gattEvtChar else {
      pendingNotifyFrames.removeAll()
      return
    }
    while let (frame, targetCentral) = pendingNotifyFrames.first {
      let targets = targetCentral.map { [$0] }
      let sent = pm.updateValue(frame, for: evtChar, onSubscribedCentrals: targets)
      if sent {
        pendingNotifyFrames.removeFirst()
      } else {
        // Wait for `peripheralManagerIsReady(toUpdateSubscribers:)`.
        break
      }
    }
  }

  // MARK: CoreBluetooth Event Handlers

  fileprivate func handleCentralStateUpdate(_ cm: CBCentralManager) {
    DiagnosticLog.shared.log("BLE", "central state=\(cm.state.rawValue)")
    refreshBluetoothBanner()
    syncScanningState()
    if cm.state != .poweredOn {
      discoveredPeersById6.removeAll()
      publishPeers()
      if let s = centralSession {
        let btOff = L10n.tr(.bleErrTurnedOff)
        s.readyContinuation?.resume(
          throwing: BleNegotiationError.bluetoothUnavailable(btOff))
        s.readyContinuation = nil
        s.writeContinuation?.resume(
          throwing: BleNegotiationError.bluetoothUnavailable(btOff))
        s.writeContinuation = nil
        s.messageContinuation?.resume(
          throwing: BleNegotiationError.bluetoothUnavailable(btOff))
        s.messageContinuation = nil
        s.l2capContinuation?.resume(
          throwing: BleNegotiationError.bluetoothUnavailable(btOff))
        s.l2capContinuation = nil
        centralSession = nil
      }
    }
  }

  fileprivate func handleDiscoveredPeripheral(
    _ peripheral: CBPeripheral, advertisementData: [String: Any]
  ) {
    let advName =
      (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
    let mfgData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data

    if let decoded = BleAdvCodec.decodeAdvertisement(
      localName: advName, coreBluetoothManufacturerData: mfgData)
    {
      peripheralsById6[decoded.id6] = peripheral
      id6ByPeripheralId[peripheral.identifier] = decoded.id6
      if decoded.platform != "ios" {
        discoveredPeersById6[decoded.id6] = decoded.toPeerInfo(now: Date())
        publishPeers()
      }
      return
    }

    // Fallback serialized GATT INFO read ONLY when both mfg payload and MF: local name are absent.
    guard !infoProbedPeripherals.contains(peripheral.identifier),
      infoProbePeripheral == nil,
      centralSession == nil,
      let cm = centralManager, cm.state == .poweredOn
    else { return }

    infoProbedPeripherals.insert(peripheral.identifier)
    infoProbePeripheral = peripheral
    peripheral.delegate = delegateProxy
    cm.connect(peripheral, options: nil)
    let targetId = peripheral.identifier
    infoProbeTimeoutTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 8_000_000_000)
      guard let self = self, self.infoProbePeripheral?.identifier == targetId else { return }
      if let p = self.infoProbePeripheral {
        self.infoProbePeripheral = nil
        self.centralManager?.cancelPeripheralConnection(p)
      }
    }
  }

  fileprivate func handleDidConnect(_ peripheral: CBPeripheral) {
    DiagnosticLog.shared.log(
      "BLE",
      "central didConnect peer=\(peripheral.name ?? peripheral.identifier.uuidString.prefix(8).description) maxWrite=\(peripheral.maximumWriteValueLength(for: .withResponse))"
    )
    if let s = centralSession, s.peripheral.identifier == peripheral.identifier {
      peripheral.discoverServices([serviceUUID])
    } else if infoProbePeripheral?.identifier == peripheral.identifier {
      peripheral.discoverServices([serviceUUID])
    }
  }

  fileprivate func handleDidFailToConnect(_ peripheral: CBPeripheral, error: Error?) {
    DiagnosticLog.shared.log(
      "BLE",
      "central didFailToConnect peer=\(peripheral.name ?? peripheral.identifier.uuidString.prefix(8).description) err=\(error?.localizedDescription ?? "none")"
    )
    if let s = centralSession, s.peripheral.identifier == peripheral.identifier {
      let msg = error?.localizedDescription ?? L10n.tr(.bleErrUnableConnect)
      s.readyContinuation?.resume(throwing: BleNegotiationError.connectionFailed(msg))
      s.readyContinuation = nil
      centralSession = nil
    } else if infoProbePeripheral?.identifier == peripheral.identifier {
      infoProbeTimeoutTask?.cancel()
      infoProbeTimeoutTask = nil
      infoProbePeripheral = nil
    }
  }

  fileprivate func handleDidDisconnect(_ peripheral: CBPeripheral, error: Error?) {
    DiagnosticLog.shared.log(
      "BLE",
      "central didDisconnect peer=\(peripheral.name ?? peripheral.identifier.uuidString.prefix(8).description) err=\(error?.localizedDescription ?? "clean")"
    )
    if let s = centralSession, s.peripheral.identifier == peripheral.identifier {
      let err = BleNegotiationError.connectionFailed(
        error?.localizedDescription ?? L10n.tr(.bleErrDisconnected))
      s.readyContinuation?.resume(throwing: err)
      s.readyContinuation = nil
      s.writeContinuation?.resume(throwing: err)
      s.writeContinuation = nil
      s.messageContinuation?.resume(throwing: err)
      s.messageContinuation = nil
      s.l2capContinuation?.resume(throwing: err)
      s.l2capContinuation = nil
      centralSession = nil
    } else if infoProbePeripheral?.identifier == peripheral.identifier {
      infoProbeTimeoutTask?.cancel()
      infoProbeTimeoutTask = nil
      infoProbePeripheral = nil
    }
  }

  fileprivate func handleDidDiscoverServices(_ peripheral: CBPeripheral, error: Error?) {
    guard error == nil,
      let svc = peripheral.services?.first(where: { $0.uuid == serviceUUID })
    else {
      if let s = centralSession, s.peripheral.identifier == peripheral.identifier {
        s.readyContinuation?.resume(
          throwing: BleNegotiationError.connectionFailed(L10n.tr(.bleErrServiceMissing)))
        s.readyContinuation = nil
      } else if infoProbePeripheral?.identifier == peripheral.identifier {
        infoProbeTimeoutTask?.cancel()
        infoProbePeripheral = nil
        centralManager?.cancelPeripheralConnection(peripheral)
      }
      return
    }
    if centralSession?.peripheral.identifier == peripheral.identifier {
      peripheral.discoverCharacteristics([infoUUID, ctrlUUID, evtUUID], for: svc)
    } else if infoProbePeripheral?.identifier == peripheral.identifier {
      peripheral.discoverCharacteristics([infoUUID], for: svc)
    }
  }

  fileprivate func handleDidDiscoverCharacteristics(
    _ peripheral: CBPeripheral, service: CBService, error: Error?
  ) {
    let chars = service.characteristics ?? []
    if let s = centralSession, s.peripheral.identifier == peripheral.identifier {
      guard error == nil,
        let ctrl = chars.first(where: { $0.uuid == ctrlUUID }),
        let evt = chars.first(where: { $0.uuid == evtUUID })
      else {
        s.readyContinuation?.resume(
          throwing: BleNegotiationError.connectionFailed(L10n.tr(.bleErrCharsIncomplete)))
        s.readyContinuation = nil
        return
      }
      s.ctrlChar = ctrl
      s.evtChar = evt
      peripheral.setNotifyValue(true, for: evt)
    } else if infoProbePeripheral?.identifier == peripheral.identifier {
      if error == nil, let info = chars.first(where: { $0.uuid == infoUUID }) {
        peripheral.readValue(for: info)
      } else {
        infoProbeTimeoutTask?.cancel()
        infoProbePeripheral = nil
        centralManager?.cancelPeripheralConnection(peripheral)
      }
    }
  }

  fileprivate func handleDidUpdateNotificationState(
    _ peripheral: CBPeripheral, characteristic: CBCharacteristic, error: Error?
  ) {
    guard let s = centralSession, s.peripheral.identifier == peripheral.identifier,
      characteristic.uuid == evtUUID
    else { return }
    if let error = error {
      s.readyContinuation?.resume(
        throwing: BleNegotiationError.connectionFailed(error.localizedDescription))
    } else {
      s.readyContinuation?.resume()
    }
    s.readyContinuation = nil
  }

  fileprivate func handleDidOpenOutgoingL2cap(
    _ peripheral: CBPeripheral, channel: CBL2CAPChannel?, error: Error?
  ) {
    guard let s = centralSession, s.peripheral.identifier == peripheral.identifier,
      let cont = s.l2capContinuation
    else { return }
    s.l2capContinuation = nil
    if let channel = channel, error == nil {
      cont.resume(returning: channel)
    } else {
      cont.resume(
        throwing: BleNegotiationError.connectionFailed(
          error?.localizedDescription ?? L10n.tr(.bleErrL2capUnavailable)))
    }
  }

  fileprivate func handleDidWriteValue(
    _ peripheral: CBPeripheral, characteristic: CBCharacteristic, error: Error?
  ) {
    guard let s = centralSession, s.peripheral.identifier == peripheral.identifier,
      characteristic.uuid == ctrlUUID
    else { return }
    if let error = error {
      s.writeContinuation?.resume(
        throwing: BleNegotiationError.connectionFailed(error.localizedDescription))
    } else {
      s.writeContinuation?.resume()
    }
    s.writeContinuation = nil
  }

  fileprivate func handleDidUpdateValue(
    _ peripheral: CBPeripheral, characteristic: CBCharacteristic, error: Error?
  ) {
    if infoProbePeripheral?.identifier == peripheral.identifier,
      characteristic.uuid == infoUUID
    {
      defer {
        infoProbeTimeoutTask?.cancel()
        infoProbeTimeoutTask = nil
        infoProbePeripheral = nil
        centralManager?.cancelPeripheralConnection(peripheral)
      }
      guard error == nil, let data = characteristic.value,
        let info = try? BleGattInfo.decode(data)
      else { return }
      let id6 = BleAdvCodec.normalizeId6(info.id)
      peripheralsById6[id6] = peripheral
      peripheralsById6[info.id.lowercased()] = peripheral
      id6ByPeripheralId[peripheral.identifier] = id6
      if info.os.lowercased() != "ios" {
        let p = PeerInfo(
          id: info.id,
          name: info.name,
          host: "",
          port: 0,
          version: info.ver,
          readOnly: false,
          proto: PeerProtocol.version,
          source: .ble,
          lastSeen: Date(),
          platform: info.os.lowercased(),
          bleCanHostHotspot: info.caps.contains("lohs"))
        discoveredPeersById6[id6] = p
        publishPeers()
      }
      return
    }

    guard let s = centralSession, s.peripheral.identifier == peripheral.identifier,
      characteristic.uuid == evtUUID, error == nil, let frame = characteristic.value
    else { return }
    if let full = s.evtReassembler.feed(frame),
      let msg = try? HotspotLinkMessage.decode(full)
    {
      DiagnosticLog.shared.log("BLE", "RX EVT \(Self.describeMessage(msg))")
      if let cont = s.messageContinuation {
        s.messageContinuation = nil
        cont.resume(returning: msg)
      } else {
        s.queuedMessages.append(msg)
      }
    }
  }

  fileprivate func handlePeripheralStateUpdate(_ pm: CBPeripheralManager) {
    DiagnosticLog.shared.log("BLE", "peripheral state=\(pm.state.rawValue)")
    if pm.state != .poweredOn {
      gattServiceAdded = false
      advertisedLocalName = nil
      pendingNotifyFrames.removeAll()
      publishedPsm = 0
      if activeIncomingL2cap == nil { finishIncomingL2cap() }
      return
    }
    syncAdvertisingState()
  }

  fileprivate func handleDidAddService(_ pm: CBPeripheralManager, error: Error?) {
    guard error == nil else { return }
    gattServiceAdded = true
    syncAdvertisingState()
  }

  fileprivate func handleDidReceiveRead(_ pm: CBPeripheralManager, request: CBATTRequest) {
    guard request.characteristic.uuid == infoUUID else {
      pm.respond(to: request, withResult: .requestNotSupported)
      return
    }
    let info = BleGattInfo(
      v: 1,
      id: selfId,
      name: deviceName,
      os: "ios",
      ver: appVersion,
      caps: ["join", "p2p", "l2cap"],
      port: Int(localHttpPortProvider()),
      lan: localLanIPsProvider())
    guard let data = try? info.encode() else {
      pm.respond(to: request, withResult: .unlikelyError)
      return
    }
    if request.offset > data.count {
      pm.respond(to: request, withResult: .invalidOffset)
      return
    }
    request.value = data.subdata(in: request.offset..<data.count)
    pm.respond(to: request, withResult: .success)
  }

  fileprivate func handleDidReceiveWrites(_ pm: CBPeripheralManager, requests: [CBATTRequest]) {
    guard let first = requests.first else { return }
    // CoreBluetooth: respond exactly once per callback, using the first request.
    if requests.contains(where: { $0.characteristic.uuid != ctrlUUID }) {
      pm.respond(to: first, withResult: .requestNotSupported)
      return
    }
    pm.respond(to: first, withResult: .success)
    for req in requests {
      guard let value = req.value else { continue }
      let centralId = req.central.identifier
      var reassembler = ctrlReassemblers[centralId] ?? BleFrameCodec.Reassembler()
      let completed = reassembler.feed(value)
      ctrlReassemblers[centralId] = reassembler
      if let messageData = completed,
        let msg = try? HotspotLinkMessage.decode(messageData)
      {
        handleIncomingPeripheralMessage(msg, from: req.central)
      }
    }
  }

  private func handleIncomingPeripheralMessage(_ msg: HotspotLinkMessage, from central: CBCentral) {
    DiagnosticLog.shared.log(
      "BLE",
      "RX CTRL \(Self.describeMessage(msg)) central=\(central.identifier.uuidString.prefix(8)) mtu=\(central.maximumUpdateValueLength)"
    )
    switch msg {
    case .hello(let hello):
      if pendingIncomingOffer != nil
        || (activeResponderCentral != nil
          && activeResponderCentral?.identifier != central.identifier)
      {
        enqueueEvtNotify(.decline(reason: "busy"), to: central)
        return
      }
      if let prevTok = activeResponderHello?.tok,
        !prevTok.isEmpty,
        !PeerToken.constantTimeEqual(prevTok, hello.tok)
      {
        onResponderTransferTerminated?(prevTok)
      }
      activeResponderCentral = central
      activeResponderHello = hello
      let offer = IncomingBleOffer(
        senderId: hello.id,
        senderName: hello.name,
        files: hello.files,
        bytes: hello.bytes,
        token: hello.tok,
        senderLanIPs: hello.lan)
      pendingIncomingOffer = offer
      let offerId = offer.id
      consentTimeoutTask?.cancel()
      consentTimeoutTask = Task { @MainActor [weak self] in
        try? await Task.sleep(nanoseconds: 60_000_000_000)
        guard let self = self, self.pendingIncomingOffer?.id == offerId else { return }
        await self.respondToIncomingOffer(accept: false, timedOut: true)
      }

    case .link(let mode):
      switch mode {
      case .l2cap:
        // Android opens the socket right after this; if `didOpen` already fired we're running.
        if activeIncomingL2cap == nil, publishedPsm > 0 {
          l2capChannelWatchdog?.cancel()
          l2capChannelWatchdog = timeoutTask(seconds: 20) { [weak self] in
            guard let self = self, self.activeIncomingL2cap == nil else { return }
            self.finishIncomingL2cap()
          }
        }
      case .lan, .lohsSender, .lohsReceiver:
        // Android sender will push over shared LAN (`tok` already armed) or a hotspot instead.
        if activeIncomingL2cap == nil { finishIncomingL2cap() }
      }

    case .hotspot(let creds):
      guard let hello = activeResponderHello else { return }
      let hostIp = creds.ip.trimmingCharacters(in: .whitespacesAndNewlines)
      let joinTask = HotspotJoinTask(
        role: .receiverFromAndroidHotspot,
        ssid: creds.ssid,
        password: creds.pass,
        sec: creds.sec,
        hostIp: hostIp.isEmpty ? nil : hostIp,
        hostPort: creds.port,
        expectedPeerId: hello.id,
        peerName: hello.name,
        token: creds.tok,
        expectedFiles: hello.files,
        expectedBytes: hello.bytes)
      onReceiverHotspotJoinRequested?(joinTask)

    case .done, .error:
      consentTimeoutTask?.cancel()
      consentTimeoutTask = nil
      pendingIncomingOffer = nil
      let clearedTok = activeResponderHello?.tok
      activeResponderCentral = nil
      activeResponderHello = nil
      // An in-flight MFL2 receive owns the channel until it finishes and calls `finishIncomingL2cap`.
      if activeIncomingL2cap == nil { finishIncomingL2cap() }
      onResponderTransferTerminated?(clearedTok)

    default:
      break
    }
  }

  /// Test hook: drives incoming responder control handling (e.g. `.hello`, `.done`, `.error`)
  /// without touching CoreBluetooth hardware or TCC state.
  public func simulateIncomingResponderMessageForTesting(_ msg: HotspotLinkMessage) {
    switch msg {
    case .hello(let hello):
      if let prevTok = activeResponderHello?.tok,
        !prevTok.isEmpty,
        !PeerToken.constantTimeEqual(prevTok, hello.tok)
      {
        onResponderTransferTerminated?(prevTok)
      }
      activeResponderHello = hello
      pendingIncomingOffer = IncomingBleOffer(
        senderId: hello.id,
        senderName: hello.name,
        files: hello.files,
        bytes: hello.bytes,
        token: hello.tok,
        senderLanIPs: hello.lan)
    case .done, .error:
      consentTimeoutTask?.cancel()
      consentTimeoutTask = nil
      pendingIncomingOffer = nil
      let clearedTok = activeResponderHello?.tok
      activeResponderCentral = nil
      activeResponderHello = nil
      if activeIncomingL2cap == nil { finishIncomingL2cap() }
      onResponderTransferTerminated?(clearedTok)
    default:
      break
    }
  }

  private static func describeMessage(_ msg: HotspotLinkMessage) -> String {
    switch msg {
    case .hello(let h):
      return
        "hello id=\(h.id.prefix(8)) name=\(h.name) os=\(h.os) files=\(h.files) bytes=\(h.bytes) tok=\(DiagnosticLogRedactor.tokenPrefix(h.tok)) lan=[\(h.lan.joined(separator: ","))]"
    case .ack(let a):
      return
        "ack id=\(a.id.prefix(8)) name=\(a.name) os=\(a.os) port=\(a.port) psm=\(a.psm) caps=[\(a.caps.joined(separator: ","))] lan=[\(a.lan.joined(separator: ","))]"
    case .decline(let reason):
      return "decline reason=\(reason)"
    case .link(let mode):
      return "link mode=\(mode.rawValue)"
    case .hotspot(let c):
      return
        "hotspot ssid=\(c.ssid) pass=<redacted> sec=\(c.sec) ip=\(c.ip) port=\(c.port) tok=\(DiagnosticLogRedactor.tokenPrefix(c.tok))"
    case .joined(let ip):
      return "joined ip=\(ip)"
    case .ready(let ip, let port):
      return "ready ip=\(ip) port=\(port)"
    case .done(let ok):
      return "done ok=\(ok)"
    case .error(let code):
      return "error code=\(code)"
    }
  }
}

// MARK: - CoreBluetooth Main-Queue Delegate Bridge

private final class BleDelegateProxy: NSObject,
  CBCentralManagerDelegate, CBPeripheralDelegate, CBPeripheralManagerDelegate,
  @unchecked Sendable
{
  weak var owner: BlePeerCoordinator?

  init(owner: BlePeerCoordinator) {
    self.owner = owner
  }

  private func onMain(_ block: @escaping @MainActor (BlePeerCoordinator) -> Void) {
    if Thread.isMainThread {
      MainActor.assumeIsolated {
        if let o = owner { block(o) }
      }
    } else {
      Task { @MainActor [weak self] in
        if let o = self?.owner { block(o) }
      }
    }
  }

  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    onMain { $0.handleCentralStateUpdate(central) }
  }

  func centralManager(
    _ central: CBCentralManager,
    didDiscover peripheral: CBPeripheral,
    advertisementData: [String: Any],
    rssi RSSI: NSNumber
  ) {
    onMain { $0.handleDiscoveredPeripheral(peripheral, advertisementData: advertisementData) }
  }

  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    onMain { $0.handleDidConnect(peripheral) }
  }

  func centralManager(
    _ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?
  ) {
    onMain { $0.handleDidFailToConnect(peripheral, error: error) }
  }

  func centralManager(
    _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?
  ) {
    onMain { $0.handleDidDisconnect(peripheral, error: error) }
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    onMain { $0.handleDidDiscoverServices(peripheral, error: error) }
  }

  func peripheral(
    _ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?
  ) {
    onMain { $0.handleDidDiscoverCharacteristics(peripheral, service: service, error: error) }
  }

  func peripheral(
    _ peripheral: CBPeripheral,
    didUpdateNotificationStateFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    onMain {
      $0.handleDidUpdateNotificationState(peripheral, characteristic: characteristic, error: error)
    }
  }

  func peripheral(
    _ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?
  ) {
    onMain { $0.handleDidWriteValue(peripheral, characteristic: characteristic, error: error) }
  }

  func peripheral(
    _ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?
  ) {
    onMain { $0.handleDidUpdateValue(peripheral, characteristic: characteristic, error: error) }
  }

  func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
    onMain { $0.handlePeripheralStateUpdate(peripheral) }
  }

  func peripheralManager(
    _ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?
  ) {
    onMain { $0.handleDidAddService(peripheral, error: error) }
  }

  func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
    onMain { $0.handleDidReceiveRead(peripheral, request: request) }
  }

  func peripheralManager(
    _ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]
  ) {
    onMain { $0.handleDidReceiveWrites(peripheral, requests: requests) }
  }

  func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
    onMain { $0.drainNotifyQueue() }
  }

  func peripheralManager(
    _ peripheral: CBPeripheralManager, didPublishL2CAPChannel PSM: CBL2CAPPSM, error: Error?
  ) {
    onMain { $0.handleDidPublishL2cap(psm: PSM, error: error) }
  }

  func peripheralManager(
    _ peripheral: CBPeripheralManager, didUnpublishL2CAPChannel PSM: CBL2CAPPSM, error: Error?
  ) {}

  func peripheralManager(
    _ peripheral: CBPeripheralManager, didOpen channel: CBL2CAPChannel?, error: Error?
  ) {
    onMain { $0.handleDidOpenIncomingL2cap(channel, error: error) }
  }

  func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: Error?) {
    onMain { $0.handleDidOpenOutgoingL2cap(peripheral, channel: channel, error: error) }
  }
}

// MARK: - BLE Incoming Consent Sheet (60 s Countdown)

public struct IncomingBleOfferSheet: View {
  @ObservedObject private var l10n = L10nStore.shared
  public let offer: IncomingBleOffer
  public let onDecision: @MainActor (Bool) -> Void
  @State private var remainingSeconds: Int = 60

  public init(offer: IncomingBleOffer, onDecision: @escaping @MainActor (Bool) -> Void) {
    self.offer = offer
    self.onDecision = onDecision
  }

  public var body: some View {
    let _ = l10n.resolved
    VStack(spacing: 18) {
      Image(systemName: "antenna.radiowaves.left.and.right.circle.fill")
        .font(.system(size: 46))
        .foregroundStyle(.tint)
      Text(L10n.fmt(.bleOfferTitleFmt, offer.senderName, offer.files))
        .font(.headline)
        .multilineTextAlignment(.center)
      Text(L10n.fmt(.bleOfferSubtitleFmt, ByteFormat.string(offer.bytes)))
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
      Text(L10n.fmt(.bleOfferExpiresFmt, max(0, remainingSeconds)))
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
      HStack(spacing: 12) {
        Button(role: .destructive) {
          onDecision(false)
        } label: {
          Text(L10n.tr(.decline)).frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)

        Button {
          onDecision(true)
        } label: {
          Text(L10n.tr(.accept)).frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
      }
    }
    .padding(24)
    .interactiveDismissDisabled()
    .task {
      while !Task.isCancelled {
        let rem = Int(ceil(offer.expiresAt.timeIntervalSinceNow))
        remainingSeconds = max(0, rem)
        if rem <= 0 { break }
        try? await Task.sleep(nanoseconds: 1_000_000_000)
      }
    }
  }
}
