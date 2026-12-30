import Combine
import CoreBluetooth
import Foundation
import UIKit

/// `MiniFileTransfer`: Nearby peers (LAN/Bonjour/AWDL/BLE/L2CAP), HTTP & FTP servers, iOS Personal
/// Hotspot Direct (`bridge100`), Hotspot Join workflow, QR scanner modal, and pull-only secret
/// helpers (NEVER returns plaintext hotspot passwords in snapshots or events — P1-5!).
@MainActor
public final class MiniFileTransferPlugin: CapacitorPlugin {
  public let appModel: AppModel
  public let servicesModel: ServicesModel
  public let hotspotJoinController: HotspotJoinController
  public let hotspotCredentials: PersonalHotspotCredentials

  private var cancellables = Set<AnyCancellable>()
  private var peerBrowsingActive = false
  private var hotspotPollTask: Task<Void, Never>?
  private var lastKnownFilesOnlyQr = false

  public init(
    appModel: AppModel,
    servicesModel: ServicesModel,
    hotspotJoinController: HotspotJoinController,
    hotspotCredentials: PersonalHotspotCredentials = .shared
  ) {
    self.appModel = appModel
    self.servicesModel = servicesModel
    self.hotspotJoinController = hotspotJoinController
    self.hotspotCredentials = hotspotCredentials
    super.init(pluginId: "MiniFileTransfer")
  }

  public override var promiseMethods: [String] {
    [
      "setPeerBrowsingActive",
      "getTransferSnapshot",
      "setDiscoverable",
      "scanSubnet",
      "probeHotspotGateway",
      "addPeerByAddress",
      "forgetPeer",
      "setFileSharingEnabled",
      "clearActivityLog",
      "sendPathsToPeer",
      "pickAndSendToPeer",
      "cancelActiveTransfer",
      "respondToConsent",
      "cancelBleLink",
      "dismissBleLinkUi",
      "startHotspotDirect",
      "stopHotspotDirect",
      "setHotspotDirectPresented",
      "saveIosHotspotCredentials",
      "clearIosHotspotPassword",
      "copyHotspotPassword",
      "revealHotspotPassword",
      "scanQrCode",
      "handleQrPayload",
      "cancelJoinHotspot",
      "dismissJoinHotspot",
      "openSystemWifiSettings",
      "openLocationSettings",
      "requestNearbyPermissions",
    ]
  }

  public override func load() {
    servicesModel.$peers
      .combineLatest(servicesModel.$scanning)
      .dropFirst()
      .receive(on: RunLoop.main)
      .sink { [weak self] peers, isScanning in
        guard let self else { return }
        self.notifyListeners(
          "peersChanged",
          data: [
            "peers": peers.map(BridgeJson.peerInfoDto),
            "isScanning": isScanning,
          ])
        if self.servicesModel.isHotspotDirectPresented
          || !self.servicesModel.hotspotBridgeAddresses.isEmpty
        {
          self.emitHotspotState()
        }
      }
      .store(in: &cancellables)

    Publishers.MergeMany(
      servicesModel.$httpRunning.map { _ in () }.eraseToAnyPublisher(),
      servicesModel.$httpStarting.map { _ in () }.eraseToAnyPublisher(),
      servicesModel.$httpURLs.map { _ in () }.eraseToAnyPublisher(),
      servicesModel.$httpUploadsCount.map { _ in () }.eraseToAnyPublisher(),
      servicesModel.$httpDownloadsCount.map { _ in () }.eraseToAnyPublisher(),
      servicesModel.$ftpRunning.map { _ in () }.eraseToAnyPublisher(),
      servicesModel.$ftpStarting.map { _ in () }.eraseToAnyPublisher(),
      servicesModel.$ftpURLs.map { _ in () }.eraseToAnyPublisher(),
      servicesModel.$ftpClients.map { _ in () }.eraseToAnyPublisher(),
      servicesModel.$lastError.map { _ in () }.eraseToAnyPublisher()
    )
    .debounce(for: .milliseconds(50), scheduler: RunLoop.main)
    .sink { [weak self] _ in
      guard let self else { return }
      self.notifyListeners("serverStateChanged", data: ["server": self.buildServerStateDto()])
    }
    .store(in: &cancellables)

    servicesModel.$activityEntries
      .dropFirst()
      .debounce(for: .milliseconds(100), scheduler: RunLoop.main)
      .sink { [weak self] rows in
        guard let self else { return }
        self.notifyListeners(
          "activityLogUpdated",
          data: ["rows": rows.map(BridgeJson.activityLogRowDto)])
      }
      .store(in: &cancellables)

    servicesModel.$hotspotBridgeAddresses
      .dropFirst()
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in
        self?.emitHotspotState()
      }
      .store(in: &cancellables)

    Publishers.Merge(
      servicesModel.$pendingOffer.map { _ in () },
      servicesModel.$pendingBleOffer.map { _ in () }
    )
    .receive(on: RunLoop.main)
    .sink { [weak self] _ in
      guard let self else { return }
      self.notifyListeners(
        "pendingConsentChanged",
        data: ["consent": self.buildPendingConsentDto() ?? NSNull()])
    }
    .store(in: &cancellables)

    Publishers.MergeMany(
      servicesModel.$sendingTo.map { _ in () }.eraseToAnyPublisher(),
      servicesModel.$sendStatusMessage.map { _ in () }.eraseToAnyPublisher(),
      servicesModel.$sendProgress.map { _ in () }.eraseToAnyPublisher()
    )
    .debounce(for: .milliseconds(100), scheduler: RunLoop.main)
    .sink { [weak self] _ in
      guard let self else { return }
      self.notifyListeners(
        "bleLinkUiChanged",
        data: ["linkUi": self.buildBleLinkUiDto() ?? NSNull()])
    }
    .store(in: &cancellables)

    servicesModel.$bleStatusBanner
      .dropFirst()
      .receive(on: RunLoop.main)
      .sink { [weak self] banner in
        guard let self else { return }
        var data: [String: Any] = ["availability": self.resolveBleAvailability()]
        if let banner, !banner.isEmpty { data["banner"] = banner }
        self.notifyListeners("bleAvailabilityChanged", data: data)
      }
      .store(in: &cancellables)

    hotspotJoinController.onStateChanged = { [weak self] in
      guard let self else { return }
      self.notifyListeners(
        "joinStateChanged",
        data: ["joinState": self.buildHotspotJoinStateDto() ?? NSNull()])
    }
  }

  public override func handle(_ call: CapacitorPluginCall) {
    switch call.methodName {
    case "setPeerBrowsingActive":
      let active = call.bool("active") ?? false
      if active && !peerBrowsingActive {
        peerBrowsingActive = true
        servicesModel.acquireNearbyBrowsing()
      } else if !active && peerBrowsingActive {
        peerBrowsingActive = false
        servicesModel.releaseNearbyBrowsing()
      }
      call.resolve()

    case "getTransferSnapshot":
      servicesModel.refreshTransferAddresses()
      call.resolve(buildTransferSnapshotDto())

    case "setDiscoverable":
      let enabled = call.bool("enabled") ?? true
      servicesModel.setDiscoverable(enabled)
      call.resolve()

    case "scanSubnet":
      servicesModel.scanSubnet()
      call.resolve()

    case "probeHotspotGateway":
      let userInitiated = call.bool("userInitiated") ?? true
      servicesModel.probeHotspotGateway(userInitiated: userInitiated)
      call.resolve()

    case "addPeerByAddress":
      guard let raw = call.string("rawAddress"),
        !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else {
        call.reject("Missing rawAddress", code: "INVALID_ARGUMENT")
        return
      }
      Task { @MainActor in
        let beforeIds = Set(servicesModel.peers.map(\.id))
        await servicesModel.addManualPeer(raw)
        if let added = servicesModel.peers.first(where: { !beforeIds.contains($0.id) })
          ?? servicesModel.peers.first(where: { raw.contains($0.host) })
        {
          call.resolve(["peer": BridgeJson.peerInfoDto(added)])
        } else {
          call.reject(
            servicesModel.lastError ?? "Could not reach device at \(raw)", code: "NETWORK_ERROR")
        }
      }

    case "forgetPeer":
      guard let peerId = call.string("peerId") else {
        call.reject("Missing peerId", code: "INVALID_ARGUMENT")
        return
      }
      if let peer = servicesModel.peers.first(where: { $0.id == peerId }) {
        servicesModel.removePeer(peer)
      }
      call.resolve()

    case "setFileSharingEnabled":
      let enabled = call.bool("enabled") ?? false
      if enabled {
        servicesModel.startFileSharing()
      } else {
        servicesModel.stopFileSharing()
      }
      call.resolve()

    case "clearActivityLog":
      servicesModel.clearLog()
      call.resolve()

    case "sendPathsToPeer":
      handleSendPathsToPeer(call)

    case "pickAndSendToPeer":
      handlePickAndSendToPeer(call)

    case "cancelActiveTransfer":
      let dir = (call.string("direction") ?? "SEND").uppercased()
      if dir == "RECEIVE" {
        servicesModel.cancelReceive()
      } else {
        servicesModel.cancelSend()
      }
      call.resolve()

    case "respondToConsent":
      guard let requestId = call.string("requestId"), !requestId.isEmpty else {
        call.reject("Missing requestId", code: "INVALID_ARGUMENT")
        return
      }
      let accept = call.bool("accept") ?? false
      if let bleOffer = servicesModel.pendingBleOffer,
        bleOffer.id.uuidString.lowercased() == requestId.lowercased()
      {
        servicesModel.respondToBleOffer(accept: accept)
        call.resolve()
      } else if let offer = servicesModel.pendingOffer, offer.sessionId == requestId {
        servicesModel.respond(to: offer, accept: accept)
        call.resolve()
      } else {
        call.reject("Consent request expired or not found", code: "NOT_FOUND")
      }

    case "cancelBleLink":
      servicesModel.cancelSend()
      call.resolve()

    case "dismissBleLinkUi":
      servicesModel.ble.cancelActiveCentralNegotiation()
      call.resolve()

    case "startHotspotDirect":
      lastKnownFilesOnlyQr = call.bool("filesOnlyQr") ?? false
      servicesModel.setHotspotDirectPresented(true)
      startHotspotPolling()
      Task { @MainActor in
        _ = try? await servicesModel.ensureHTTPStarted()
        servicesModel.refreshTransferAddresses()
        let state = buildHotspotStateDto()
        emitHotspotState()
        call.resolve(["state": state])
      }

    case "stopHotspotDirect":
      stopHotspotPolling()
      servicesModel.setHotspotDirectPresented(false)
      emitHotspotState()
      call.resolve()

    case "setHotspotDirectPresented":
      let presented = call.bool("presented") ?? false
      servicesModel.setHotspotDirectPresented(presented)
      if presented {
        startHotspotPolling()
      } else {
        stopHotspotPolling()
      }
      emitHotspotState()
      call.resolve()

    case "saveIosHotspotCredentials":
      let ssid = call.string("ssid") ?? ""
      let password = call.string("password") ?? ""
      if let issue = hotspotCredentials.save(
        ssid: ssid, password: password, deviceName: appModel.settings.deviceName)
      {
        call.resolve(["ok": false, "issue": issue.message])
      } else {
        emitHotspotState()
        call.resolve(["ok": true])
      }

    case "clearIosHotspotPassword":
      hotspotCredentials.clearPassword()
      emitHotspotState()
      call.resolve()

    case "copyHotspotPassword":
      let source = (call.string("source") ?? "HOST").uppercased()
      let secret: String? =
        (source == "JOIN")
        ? servicesModel.activeHotspotJoinTask?.password : hotspotCredentials.password
      if let secret, !secret.isEmpty {
        UIPasteboard.general.string = secret
      }
      call.resolve()

    case "revealHotspotPassword":
      let source = (call.string("source") ?? "HOST").uppercased()
      let secret: String? =
        (source == "JOIN")
        ? servicesModel.activeHotspotJoinTask?.password : hotspotCredentials.password
      call.resolve(["password": (secret?.isEmpty == false) ? secret! : NSNull()])

    case "scanQrCode":
      guard let presenter = bridge?.presentingViewController() else {
        call.reject("No presenting view controller", code: "UNAVAILABLE")
        return
      }
      let title = call.string("title")
      Task { @MainActor in
        let outcome = await MiniFileQrScannerController.present(from: presenter, title: title)
        switch outcome {
        case .scanned(let raw):
          call.resolve(["status": "SCANNED", "rawText": raw])
        case .manual:
          call.resolve(["status": "MANUAL"])
        case .cancelled:
          call.resolve(["status": "CANCELLED"])
        }
      }

    case "handleQrPayload":
      handleQrPayload(call)

    case "cancelJoinHotspot":
      hotspotJoinController.cancel()
      call.resolve()

    case "dismissJoinHotspot":
      hotspotJoinController.dismiss()
      call.resolve()

    case "openSystemWifiSettings", "openLocationSettings":
      if let url = URL(string: UIApplication.openSettingsURLString) {
        bridge?.openExternalURL(url)
      }
      call.resolve()

    case "requestNearbyPermissions":
      call.resolve(["bleAvailability": resolveBleAvailability()])

    default:
      call.unimplemented()
    }
  }

  // MARK: - Helpers & DTO Builders

  private func startHotspotPolling() {
    hotspotPollTask?.cancel()
    hotspotPollTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        guard let self, self.servicesModel.isHotspotDirectPresented else { break }
        self.servicesModel.refreshTransferAddresses()
        self.emitHotspotState()
      }
    }
  }

  private func stopHotspotPolling() {
    hotspotPollTask?.cancel()
    hotspotPollTask = nil
  }

  private func resolveBleAvailability() -> String {
    switch CBManager.authorization {
    case .denied, .restricted:
      return "NO_PERMISSION"
    default:
      if let banner = servicesModel.bleStatusBanner, !banner.isEmpty {
        let lower = banner.lowercased()
        if lower.contains("off") || lower.contains("power") { return "BT_OFF" }
        if lower.contains("denied") || lower.contains("permission") { return "NO_PERMISSION" }
      }
      return "READY"
    }
  }

  private func activeInterfaceBadge() -> String {
    let addrs = NetworkInterfaces.ipv4Addresses()
    if let wifi = addrs.first(where: { $0.interface == "en0" }) {
      return "\(wifi.interface) Wi-Fi"
    }
    if let first = addrs.first { return first.interface }
    return L10n.tr(.transferBadgeNearbyP2p)
  }

  private func buildServerStateDto() -> [String: Any] {
    var dict: [String: Any] = [
      "httpRunning": servicesModel.httpRunning,
      "httpStarting": servicesModel.httpStarting,
      "httpUrls": servicesModel.httpURLs,
      "httpBoundPort": Int(servicesModel.effectiveHttpPort),
      "httpUploads": servicesModel.httpUploadsCount,
      "httpDownloads": servicesModel.httpDownloadsCount,
      "ftpRunning": servicesModel.ftpRunning,
      "ftpStarting": servicesModel.ftpStarting,
      "ftpUrls": servicesModel.ftpURLs,
      "ftpClients": servicesModel.ftpClients,
      "activeInterfaceBadge": activeInterfaceBadge(),
    ]
    if let err = servicesModel.lastError, !err.isEmpty { dict["lastError"] = err }
    return dict
  }

  private func buildHotspotStateDto() -> [String: Any] {
    let bridgeAddr = servicesModel.hotspotBridgeAddress
    let bridgeActive = (bridgeAddr != nil)
    let presented = servicesModel.isHotspotDirectPresented
    let hostIP = bridgeAddr?.address ?? "172.20.10.1"
    let port = servicesModel.effectiveHttpPort
    let deviceName = appModel.settings.deviceName
    let effectiveSsid = hotspotCredentials.effectiveSsid(deviceName: deviceName)
    let hasSavedPassword = hotspotCredentials.hasSavedPassword

    let status: String =
      (bridgeActive || presented) ? (servicesModel.httpRunning ? "ACTIVE" : "STARTING") : "IDLE"

    var dict: [String: Any] = [
      "status": status,
      "ssid": effectiveSsid,
      "hasPassword": hasSavedPassword,
      "hostIp": hostIP,
      "httpPort": Int(port),
      "browserUrl": "http://\(hostIP):\(port)/",
      "filesOnlyQr": lastKnownFilesOnlyQr,
      "bridgeActive": bridgeActive,
      "hasSavedHotspotPassword": hasSavedPassword,
      "joinedPeers": servicesModel.hotspotJoinedPeers.map(BridgeJson.peerInfoDto),
    ]
    if !hotspotCredentials.ssidOverride.isEmpty {
      dict["savedSsidOverride"] = hotspotCredentials.ssidOverride
    }

    // SECURITY (P1-5): Encode Wi-Fi & Files QR matrices natively so WPA2 password NEVER crosses
    // the Capacitor bridge as plaintext!
    if let wifiPayload = hotspotCredentials.qrPayload(deviceName: deviceName),
      let wifiMatrix = QrMatrixEncoder.encode(wifiPayload)
    {
      dict["wifiQrMatrix"] = wifiMatrix
    }
    let peerUri = QrPayloads.buildPeerUri(
      QrPayload.Peer(
        ip: hostIP,
        port: port,
        id: BleAdvCodec.normalizeId6(appModel.settings.deviceId),
        name: deviceName))
    if let filesMatrix = QrMatrixEncoder.encode(peerUri) {
      dict["filesQrMatrix"] = filesMatrix
    }
    return dict
  }

  private func emitHotspotState() {
    notifyListeners("hotspotStateChanged", data: ["hotspot": buildHotspotStateDto()])
  }

  private func buildPendingConsentDto() -> [String: Any]? {
    if let bleOffer = servicesModel.pendingBleOffer {
      let rem = max(0, Int(ceil(bleOffer.expiresAt.timeIntervalSinceNow)))
      return [
        "requestId": bleOffer.id.uuidString.lowercased(),
        "channel": "BLE",
        "peerName": bleOffer.senderName,
        "fileCount": bleOffer.files,
        "totalBytes": bleOffer.bytes,
        "expiresInSeconds": rem,
      ]
    }
    if let offer = servicesModel.pendingOffer {
      return [
        "requestId": offer.sessionId,
        "channel": "LAN",
        "peerName": offer.device,
        "fileCount": offer.files,
        "totalBytes": offer.bytes,
        "expiresInSeconds": 60,
      ]
    }
    return nil
  }

  private func buildBleLinkUiDto() -> [String: Any]? {
    guard let peer = servicesModel.sendingTo else { return nil }
    let phase = servicesModel.sendStatusMessage ?? L10n.tr(.statusSendingBluetooth)
    var dict: [String: Any] = [
      "peerName": peer.name,
      "phase": phase,
      "canCancel": true,
      "canDismiss": false,
    ]
    if let prog = servicesModel.sendProgress {
      dict["progressFraction"] = prog.fraction
    }
    return dict
  }

  private func buildHotspotJoinStateDto() -> [String: Any]? {
    guard let task = hotspotJoinController.activeTask ?? servicesModel.activeHotspotJoinTask else {
      return nil
    }
    let status: String
    var connectedPeer: PeerInfo? = nil
    switch hotspotJoinController.phase {
    case .idle, .waitingForWifi: status = "WAITING_WIFI"
    case .joining: status = "JOINING"
    case .finding: status = "FINDING"
    case .announced: status = "ANNOUNCED"
    case .connected(let peer, _):
      status = "CONNECTED"
      connectedPeer = peer
    case .failed: status = "FAILED"
    }
    let role: String
    switch task.role {
    case .senderToAndroidHotspot: role = "SENDER_TO_ANDROID"
    case .receiverFromAndroidHotspot: role = "RECEIVER_FROM_ANDROID"
    case .qrHotspotJoin: role = "QR_JOIN"
    }
    var dict: [String: Any] = [
      "status": status,
      "role": role,
      "ssid": task.ssid,
      "hasPassword": !task.password.isEmpty,
      "message": hotspotJoinController.statusMessage.isEmpty
        ? L10n.tr(.hotspotWaitingWifi) : hotspotJoinController.statusMessage,
      "canFallbackWifi": true,
    ]
    if let connectedPeer { dict["peer"] = BridgeJson.peerInfoDto(connectedPeer) }
    return dict
  }

  private func buildTransferSnapshotDto() -> [String: Any] {
    var dict: [String: Any] = [
      "discoverable": servicesModel.isDiscoverable,
      "bleAvailability": resolveBleAvailability(),
      "peers": servicesModel.peers.map(BridgeJson.peerInfoDto),
      "isScanning": servicesModel.scanning,
      "server": buildServerStateDto(),
      "hotspot": buildHotspotStateDto(),
      "activityLog": servicesModel.activityEntries.map(BridgeJson.activityLogRowDto),
      "pendingConsent": buildPendingConsentDto() ?? NSNull(),
      "bleLinkUi": buildBleLinkUiDto() ?? NSNull(),
      "joinState": buildHotspotJoinStateDto() ?? NSNull(),
    ]
    if let banner = servicesModel.bleStatusBanner, !banner.isEmpty {
      dict["bleBanner"] = banner
    }
    return dict
  }

  // MARK: - Send & QR Payload Actions

  private func handleSendPathsToPeer(_ call: CapacitorPluginCall) {
    guard let peerId = call.string("peerId"),
      let peer = servicesModel.peers.first(where: { $0.id == peerId }),
      let rawPaths = call.stringArray("paths"), !rawPaths.isEmpty
    else {
      call.reject("Peer not found or empty paths", code: "INVALID_ARGUMENT")
      return
    }
    var validatedScratch: URL?
    if let scratchRaw = call.string("scratchDir"), !scratchRaw.isEmpty {
      guard scratchRaw.hasPrefix("file://") else {
        call.reject("Invalid scratchDir", code: "PERMISSION_DENIED")
        return
      }
      let scratchURL = URL(fileURLWithPath: String(scratchRaw.dropFirst("file://".count)))
      guard let safeScratch = MiniFileFileAccessGuard.validateScratchDirectoryForCleanup(scratchURL)
      else {
        call.reject("scratchDir is outside allowed outbox directory", code: "PERMISSION_DENIED")
        return
      }
      validatedScratch = safeScratch
    }

    var vfsItems: [VfsItem] = []
    let outboxBase = PhotoAssetExporter.defaultOutboxBaseURL().standardizedFileURL
      .resolvingSymlinksInPath().path
    for raw in rawPaths {
      if raw.hasPrefix("file://") {
        let candidatePath = String(raw.dropFirst("file://".count))
        let candidateURL = URL(fileURLWithPath: candidatePath)
        let candReal = candidateURL.standardizedFileURL.resolvingSymlinksInPath().path
        // Explicitly allow staged files strictly inside Caches/MiniFilePhotosOutbox/ (while
        // blocking all private app dirs, Library, Application Support, Preferences, container root).
        if candReal.hasPrefix(outboxBase + "/") {
          guard MiniFileFileAccessGuard.isAllowedLocalFile(candidateURL, appModel: appModel),
            FileManager.default.fileExists(atPath: candReal)
          else {
            call.reject("Access denied for staged path", code: "PERMISSION_DENIED")
            return
          }
          let stagedURL = URL(fileURLWithPath: candReal)
          let fs = LocalFileSystem(
            id: "send-staged", displayName: "Staged",
            rootURL: stagedURL.deletingLastPathComponent(),
            readOnly: true)
          vfsItems.append(VfsItem(fs: fs, path: "/" + stagedURL.lastPathComponent))
          continue
        }
        // Reject raw absolute sandbox paths outside Documents/ that are NOT virtual root-relative
        // paths (e.g., file:///var/.../Library/Application Support/MiniFile/settings.json).
        if FileManager.default.fileExists(atPath: candidatePath),
          !MiniFileFileAccessGuard.isAllowedLocalFile(candidateURL, appModel: appModel)
        {
          call.reject("Access denied for private path", code: "PERMISSION_DENIED")
          return
        }
      }
      if let parsed = MiniFileCanonicalPath.parse(raw, localRootURL: appModel.localFS.rootURL),
        case .vfs(let fsId, let vPath) = parsed,
        let fs = appModel.fileSystem(fsId)
      {
        if let localURL = fs.localURL(for: vPath),
          !MiniFileFileAccessGuard.isAllowedLocalFile(localURL, appModel: appModel)
        {
          call.reject("Access denied for path outside allowed roots", code: "PERMISSION_DENIED")
          return
        }
        vfsItems.append(VfsItem(fs: fs, path: vPath))
      }
    }
    guard !vfsItems.isEmpty else {
      call.reject("No valid files to send", code: "INVALID_ARGUMENT")
      return
    }
    if let validatedScratch {
      servicesModel.retainSendScratchDirectory(validatedScratch)
    }
    servicesModel.send(vfsItems, to: peer)
    call.resolve(["operationId": "send_" + UUID().uuidString.lowercased()])
  }

  private func handlePickAndSendToPeer(_ call: CapacitorPluginCall) {
    guard let peerId = call.string("peerId"),
      let peer = servicesModel.peers.first(where: { $0.id == peerId }),
      let source = call.string("source")?.uppercased(),
      let presenter = bridge?.presentingViewController()
    else {
      call.reject("Missing peerId, source, or presenter", code: "INVALID_ARGUMENT")
      return
    }
    Task { @MainActor in
      if source == "PHOTOS" {
        let picker = MediaFilePicker()
        let picked = await picker.pickMedia(from: presenter, selectionLimit: 0)
        if !picked.isEmpty {
          servicesModel.sendPickedMediaFiles(picked, to: peer)
          call.resolve(["started": true])
        } else {
          call.resolve(["started": false])
        }
      } else {
        let picker = DocumentFilePicker()
        let urls = await picker.pickFiles(from: presenter, allowsMultipleSelection: true)
        if !urls.isEmpty {
          servicesModel.sendPickedFiles(urls, to: peer)
          call.resolve(["started": true])
        } else {
          call.resolve(["started": false])
        }
      }
    }
  }

  private func handleQrPayload(_ call: CapacitorPluginCall) {
    guard let rawText = call.string("rawText")?.trimmingCharacters(in: .whitespacesAndNewlines),
      !rawText.isEmpty
    else {
      call.reject("Empty QR payload", code: "INVALID_ARGUMENT")
      return
    }
    var payload = QrPayloads.parse(rawText)
    if payload == nil, let ep = try? PeerEndpointParser.parse(rawText) {
      let hostFormatted = ep.host.contains(":") ? "[\(ep.host)]" : ep.host
      payload = QrPayloads.parse("http://\(hostFormatted):\(ep.port)/")
    }
    guard let payload else {
      call.reject(L10n.tr(.qrUnrecognized), code: "INVALID_ARGUMENT")
      return
    }
    servicesModel.handleScannedQr(payload)
    let kind: String
    switch payload {
    case .hotspot: kind = "HOTSPOT"
    case .peer: kind = "PEER"
    case .wifi: kind = "WIFI"
    case .http: kind = "URL"
    }
    call.resolve(["kind": kind])
  }
}
