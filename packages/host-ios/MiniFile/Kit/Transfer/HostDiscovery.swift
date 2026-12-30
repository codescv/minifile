import Foundation
import Network

// MARK: - Post-Hotspot-Join Host Discovery (Spec §2.5 & §4.3)

public enum HostDiscovery {
  public struct EndpointCandidate: Equatable, Hashable, Sendable {
    public enum Phase: String, Sendable {
      case explicit
      case gatewayFast
      case gatewayExtended
      case subnetScan
    }
    public var host: String
    public var port: UInt16
    public var phase: Phase

    public init(host: String, port: UInt16, phase: Phase) {
      self.host = host
      self.port = port
      self.phase = phase
    }
  }

  public typealias ProbeFunc = @Sendable (String, UInt16, TimeInterval) async -> PeerInfo?

  /// Default ports probed on the hotspot DHCP gateway (`<subnet>.1`): `8080..8082` fast pass, then `8083..8090`.
  public static let fastGatewayPorts: [UInt16] = [8080, 8081, 8082]
  public static let extendedGatewayPorts: [UInt16] = Array(8083...8090).map(UInt16.init)

  /// Returns active `en0` (Wi-Fi STA) IPv4 addresses, strictly excluding cellular (`pdp_ip*`) and tunnels.
  public static func wifiStationAddresses(
    in interfaces: [NetworkInterfaces.Address] = NetworkInterfaces.ipv4Addresses()
  ) -> [NetworkInterfaces.Address] {
    NetworkInterfaces.filterAndSort(interfaces).filter { $0.interface == "en0" }
  }

  /// Checks whether `en0` has joined the subnet containing `targetHostIPv4` (used by `HotspotJoinGuideView`).
  /// Cellular (`pdp_ip*`), tunnels (`utun*`), and non-Wi-Fi interfaces are ignored so carrier CGNAT/10.x never false-matches.
  public static func matchingWifiInterface(
    forHostIPv4 targetHostIPv4: String,
    in interfaces: [NetworkInterfaces.Address] = NetworkInterfaces.ipv4Addresses()
  ) -> NetworkInterfaces.Address? {
    guard NetworkInterfaces.ipv4ToUInt32(targetHostIPv4) != nil else { return nil }
    for addr in wifiStationAddresses(in: interfaces) {
      if addr.contains(targetHostIPv4)
        || NetworkInterfaces.sameSubnet24(addr.address, targetHostIPv4)
      {
        return addr
      }
    }
    return nil
  }

  /// Computes deterministic probe stages for a given Wi-Fi interface and optional QR/BLE hint:
  /// 1. `explicit`: `hintHost:hintPort` (when provided)
  /// 2. `gatewayFast`: `<subnet>.1` on `[hintPort] + 8080..8082`
  /// 3. `gatewayExtended`: `<subnet>.1` on `8083..8090`
  /// 4. `subnetScan`: bounded `/24` hosts (`1..254` excluding own IP & `.1`) on `scanPort`
  public static func buildCandidateStages(
    hintHost: String? = nil,
    hintPort: UInt16? = nil,
    wifiInterfaces: [NetworkInterfaces.Address]
  ) -> (
    explicit: [EndpointCandidate],
    gatewayFast: [EndpointCandidate],
    gatewayExtended: [EndpointCandidate],
    subnetScan: [EndpointCandidate]
  ) {
    let validWifi = NetworkInterfaces.filterAndSort(wifiInterfaces)
    let ownIPs = Set(validWifi.map(\.address))
    var seen = Set<String>()
    func key(_ h: String, _ p: UInt16) -> String { "\(h):\(p)" }

    var explicit: [EndpointCandidate] = []
    if let h = hintHost?.trimmingCharacters(in: .whitespacesAndNewlines), !h.isEmpty {
      let ports: [UInt16] =
        if let hp = hintPort, hp > 0 {
          [hp] + fastGatewayPorts.filter { $0 != hp }
        } else {
          fastGatewayPorts
        }
      for p in ports where seen.insert(key(h, p)).inserted {
        explicit.append(EndpointCandidate(host: h, port: p, phase: .explicit))
      }
    }

    var gatewayFast: [EndpointCandidate] = []
    var gatewayExtended: [EndpointCandidate] = []
    var gateways = Set<String>()
    for iface in validWifi {
      guard let gw = iface.subnetGatewayGuess, !ownIPs.contains(gw) else { continue }
      gateways.insert(gw)
      var fastPorts: [UInt16] = []
      if let hp = hintPort, hp > 0 { fastPorts.append(hp) }
      for p in fastGatewayPorts where !fastPorts.contains(p) { fastPorts.append(p) }
      for p in fastPorts where seen.insert(key(gw, p)).inserted {
        gatewayFast.append(EndpointCandidate(host: gw, port: p, phase: .gatewayFast))
      }
      for p in extendedGatewayPorts where seen.insert(key(gw, p)).inserted {
        gatewayExtended.append(EndpointCandidate(host: gw, port: p, phase: .gatewayExtended))
      }
    }

    let primaryPort = (hintPort ?? 0) > 0 ? hintPort! : PeerProtocol.defaultHttpPort
    var subnetScan: [EndpointCandidate] = []
    for iface in validWifi {
      guard let ipVal = NetworkInterfaces.ipv4ToUInt32(iface.address) else { continue }
      let prefix24 = ipVal & 0xFFFF_FF00
      for hostPart in UInt32(1)...UInt32(254) {
        let candidateIP = NetworkInterfaces.uint32ToIPv4(prefix24 | hostPart)
        if ownIPs.contains(candidateIP) || gateways.contains(candidateIP) { continue }
        if seen.insert(key(candidateIP, primaryPort)).inserted {
          subnetScan.append(
            EndpointCandidate(host: candidateIP, port: primaryPort, phase: .subnetScan))
        }
      }
    }

    return (explicit, gatewayFast, gatewayExtended, subnetScan)
  }

  private static func matchesPeerFilter(
    _ peer: PeerInfo, selfId: String, expectedId: String?
  ) -> Bool {
    if !selfId.isEmpty && peer.id.lowercased() == selfId.lowercased() { return false }
    if let exp = expectedId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
      !exp.isEmpty
    {
      let pid = peer.id.lowercased()
      if pid != exp && !pid.hasPrefix(exp) && !exp.hasPrefix(pid) {
        return false
      }
    }
    return true
  }

  /// Sends a one-shot UDP `MFP1` query on active Wi-Fi subnet broadcasts using an unconnected
  /// `en0`-bound UDP socket (so unicast replies from Android `PeerDiscoveryEngine` to the query's
  /// ephemeral source port are received immediately) plus a parallel `:21210` listener for periodic
  /// beacons, then verifies `/api/peer/info` via `probe`.
  public static func discoverViaUdpBroadcast(
    selfId: String,
    deviceName: String,
    wifiInterfaces: [NetworkInterfaces.Address],
    expectedId: String? = nil,
    discoveryPort: UInt16 = PeerProtocol.discoveryPort,
    waitSeconds: TimeInterval = 0.65,
    probeTimeout: TimeInterval = 0.8,
    probe: @escaping ProbeFunc = defaultProbe
  ) async -> PeerInfo? {
    let validIfaces = NetworkInterfaces.filterAndSort(wifiInterfaces).filter { iface in
      guard let bcast = iface.broadcastAddress else { return false }
      return HttpFileServer.isAllowedClientAddress(bcast)
    }
    guard !validIfaces.isEmpty, let discPort = NWEndpoint.Port(rawValue: discoveryPort) else {
      return nil
    }
    return await discoverViaUdpTargets(
      selfId: selfId,
      deviceName: deviceName,
      targets: validIfaces.compactMap { iface in
        iface.broadcastAddress.map { (localIP: iface.address, targetIP: $0) }
      },
      interfaceName: validIfaces.count == 1 ? validIfaces[0].interface : nil,
      expectedId: expectedId,
      discoveryPort: discoveryPort,
      nwPort: discPort,
      waitSeconds: waitSeconds,
      probeTimeout: probeTimeout,
      probe: probe)
  }

  /// Testable core of UDP `MFP1` query discovery: binds an unconnected UDP socket to each
  /// `(localIP, targetIP)` pair so unicast replies to the sender's ephemeral source port arrive
  /// even when the responder's source IP differs from the broadcast destination.
  public static func discoverViaUdpTargets(
    selfId: String,
    deviceName: String,
    targets: [(localIP: String, targetIP: String)],
    interfaceName: String? = nil,
    expectedId: String? = nil,
    discoveryPort: UInt16 = PeerProtocol.discoveryPort,
    nwPort: NWEndpoint.Port? = nil,
    waitSeconds: TimeInterval = 0.65,
    probeTimeout: TimeInterval = 0.8,
    probe: @escaping ProbeFunc = defaultProbe
  ) async -> PeerInfo? {
    guard !targets.isEmpty else { return nil }
    let q = DispatchQueue(label: "minifile.hostdiscovery.udp", attributes: .concurrent)
    let box = DiscoveredBeaconBox()
    let stopFlag = StopFlag()
    let query = PeerBeaconCodec.encodeQuery(id: selfId, name: deviceName)
    let duration = max(0.1, waitSeconds)
    let deadline = Date().addingTimeInterval(duration)

    // Parallel NWListener on `discoveryPort` catches periodic broadcast beacons as well.
    var listener: NWListener?
    if let discPort = nwPort ?? NWEndpoint.Port(rawValue: discoveryPort) {
      let listenerParams = NWParameters.udp
      listenerParams.allowLocalEndpointReuse = true
      listenerParams.prohibitedInterfaceTypes = [.cellular]
      let l = try? NWListener(using: listenerParams, on: discPort)
      l?.newConnectionHandler = { conn in
        conn.start(queue: q)
        conn.receiveMessage { data, _, _, _ in
          if let d = data, case .hostPort(let h, _) = conn.endpoint {
            let src = h.plainString
            if HttpFileServer.isAllowedClientAddress(src),
              case .beacon(let p)? = PeerBeaconCodec.decode(d, sourceHost: src, selfId: selfId),
              matchesPeerFilter(p, selfId: selfId, expectedId: expectedId)
            {
              box.record(p)
            }
          }
          conn.cancel()
        }
      }
      l?.start(queue: q)
      listener = l
    }

    for target in targets {
      q.async {
        runUnconnectedUdpQuery(
          interfaceName: interfaceName,
          localIP: target.localIP,
          targetIP: target.targetIP,
          port: discoveryPort,
          query: query,
          deadline: deadline,
          selfId: selfId,
          expectedId: expectedId,
          stopFlag: stopFlag,
          box: box)
      }
    }

    defer {
      stopFlag.stop()
      listener?.cancel()
    }

    while Date() < deadline {
      if Task.isCancelled { return nil }
      if let b = box.take() {
        stopFlag.stop()
        if let verified = await probe(b.host, b.port, probeTimeout),
          matchesPeerFilter(verified, selfId: selfId, expectedId: expectedId)
        {
          return verified
        }
        return b
      }
      try? await Task.sleep(nanoseconds: 50_000_000)
    }
    return nil
  }

  private static func runUnconnectedUdpQuery(
    interfaceName: String?,
    localIP: String,
    targetIP: String,
    port: UInt16,
    query: Data,
    deadline: Date,
    selfId: String,
    expectedId: String?,
    stopFlag: StopFlag,
    box: DiscoveredBeaconBox
  ) {
    let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard fd >= 0 else { return }
    defer { close(fd) }

    var yes: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
    if let ifName = interfaceName, !ifName.isEmpty {
      var ifIndex = if_nametoindex(ifName)
      if ifIndex > 0 {
        _ = setsockopt(
          fd, IPPROTO_IP, IP_BOUND_IF, &ifIndex, socklen_t(MemoryLayout<UInt32>.size))
      }
    }

    var localAddr = sockaddr_in()
    localAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    localAddr.sin_family = sa_family_t(AF_INET)
    localAddr.sin_port = 0
    if inet_pton(AF_INET, localIP, &localAddr.sin_addr) == 1 {
      _ = withUnsafePointer(to: &localAddr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
          bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
    }

    var destAddr = sockaddr_in()
    destAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    destAddr.sin_family = sa_family_t(AF_INET)
    destAddr.sin_port = port.bigEndian
    guard inet_pton(AF_INET, targetIP, &destAddr.sin_addr) == 1 else { return }

    func sendQuery() {
      query.withUnsafeBytes { rawBuf in
        guard let base = rawBuf.baseAddress else { return }
        _ = withUnsafePointer(to: &destAddr) { ptr in
          ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            sendto(fd, base, rawBuf.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
          }
        }
      }
    }

    sendQuery()
    let retryAt = Date().addingTimeInterval(0.2)
    var sentRetry = false
    var buf = [UInt8](repeating: 0, count: PeerProtocol.maxDatagramBytes)

    while !stopFlag.isStopped && Date() < deadline {
      if !sentRetry && Date() >= retryAt {
        sentRetry = true
        sendQuery()
      }
      var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      let rc = poll(&pfd, 1, 50)
      if rc > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
        var srcAddr = sockaddr_in()
        var srcLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = withUnsafeMutablePointer(to: &srcAddr) { ptr in
          ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            recvfrom(fd, &buf, buf.count, 0, sa, &srcLen)
          }
        }
        if n > 0 {
          var hostBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
          var addrCopy = srcAddr.sin_addr
          if inet_ntop(AF_INET, &addrCopy, &hostBuf, socklen_t(hostBuf.count)) != nil {
            let src = String(cString: hostBuf)
            if HttpFileServer.isAllowedClientAddress(src),
              case .beacon(let p)? = PeerBeaconCodec.decode(
                Data(buf.prefix(n)), sourceHost: src, selfId: selfId),
              matchesPeerFilter(p, selfId: selfId, expectedId: expectedId)
            {
              box.record(p)
              return
            }
          }
        }
      }
    }
  }

  public static let defaultProbe: ProbeFunc = { host, port, timeout in
    try? await PeerDiscovery.probe(host: host, port: port, timeout: timeout)
  }

  /// True when `ipv4` sits in a well-known phone-hotspot subnet (Android system hotspot
  /// `192.168.43.x`, Wi-Fi Direct / LOHS `192.168.49.x`, MIUI/ColorOS `192.168.191.x`, iPhone
  /// Personal Hotspot `172.20.10.x`), where a fallback HTTP port (`8083..8090`) is worth probing.
  public static func looksLikePhoneHotspotSubnet(_ ipv4: String) -> Bool {
    guard NetworkInterfaces.ipv4ToUInt32(ipv4) != nil else { return false }
    return ["192.168.43.", "192.168.49.", "192.168.191.", "172.20.10."].contains {
      ipv4.hasPrefix($0)
    }
  }

  /// Lightweight zero-password "Camera QR join → open Files" probe: `<en0 subnet>.1` on
  /// `8080..8082`, then `8083..8090` when `en0` looks like a phone hotspot (the host picked a
  /// fallback port). An Android LOHS / system hotspot host is always the DHCP gateway.
  public static func findGatewayHost(
    selfId: String = "",
    wifiInterfaces: [NetworkInterfaces.Address]? = nil,
    timeout: TimeInterval = 0.8,
    probeExtendedPorts: Bool = false,
    probe: @escaping ProbeFunc = defaultProbe
  ) async -> PeerInfo? {
    let raw = wifiInterfaces ?? NetworkInterfaces.ipv4Addresses()
    let wifi = wifiStationAddresses(in: raw)
    guard !wifi.isEmpty else { return nil }
    let stages = buildCandidateStages(hintHost: nil, hintPort: nil, wifiInterfaces: wifi)
    let onPhoneHotspot =
      probeExtendedPorts || wifi.contains { looksLikePhoneHotspotSubnet($0.address) }
    let candidates = stages.gatewayFast + (onPhoneHotspot ? stages.gatewayExtended : [])
    DiagnosticLog.shared.log(
      "NET",
      "HostDiscovery.findGatewayHost en0=[\(wifi.map(\.address).joined(separator: ","))] extended=\(onPhoneHotspot) candidates=\(candidates.map { "\($0.host):\($0.port)" }.joined(separator: ","))"
    )
    for c in candidates {
      if Task.isCancelled { return nil }
      if var p = await probe(c.host, c.port, timeout) {
        if !selfId.isEmpty && p.id.lowercased() == selfId.lowercased() { continue }
        p.source = .qr
        DiagnosticLog.shared.log(
          "NET",
          "HostDiscovery.findGatewayHost hit \(c.host):\(c.port) peer=\(p.name) id=\(p.id.prefix(8)) os=\(p.platform ?? "?")"
        )
        return p
      }
    }
    DiagnosticLog.shared.log("NET", "HostDiscovery.findGatewayHost miss")
    return nil
  }

  /// Full hotspot-host discovery pipeline (Spec §2.5 & §4.3): `explicit ip:port` →
  /// `<subnet>.1:8080..8082` → UDP `MFP1` subnet query → concurrent `<subnet>.1:8083..8090` →
  /// bounded `/24` scan.
  public static func findHost(
    hintHost: String? = nil,
    hintPort: UInt16? = nil,
    expectedId: String? = nil,
    selfId: String = "",
    deviceName: String = "iPhone",
    wifiInterfaces: [NetworkInterfaces.Address]? = nil,
    gatewayTimeout: TimeInterval = 0.45,
    scanTimeout: TimeInterval = 0.45,
    scanConcurrency: Int = 48,
    enableUdpQuery: Bool = true,
    probe: @escaping ProbeFunc = defaultProbe
  ) async -> PeerInfo? {
    let rawInterfaces = wifiInterfaces ?? NetworkInterfaces.ipv4Addresses()
    let en0Only = wifiStationAddresses(in: rawInterfaces)
    let activeWifi =
      en0Only.isEmpty ? NetworkInterfaces.filterAndSort(rawInterfaces) : en0Only

    func accepts(_ p: PeerInfo) -> Bool {
      matchesPeerFilter(p, selfId: selfId, expectedId: expectedId)
    }

    let stages = buildCandidateStages(
      hintHost: hintHost, hintPort: hintPort, wifiInterfaces: activeWifi)
    DiagnosticLog.shared.log(
      "NET",
      "HostDiscovery.findHost hint=\(hintHost ?? "none"):\(hintPort ?? 0) wifi=[\(activeWifi.map { "\($0.interface)=\($0.address)" }.joined(separator: ","))] explicit=\(stages.explicit.count) gwFast=\(stages.gatewayFast.count) gwExt=\(stages.gatewayExtended.count)"
    )

    // Stage 1: Explicit hint IP:port
    for c in stages.explicit {
      if Task.isCancelled { return nil }
      if var p = await probe(c.host, c.port, max(0.8, gatewayTimeout)), accepts(p) {
        p.source = .qr
        DiagnosticLog.shared.log(
          "NET", "HostDiscovery.findHost hit(explicit) \(c.host):\(c.port) peer=\(p.name)")
        return p
      }
    }

    // Stage 2: <subnet>.1 fast ports (hintPort + 8080..8082)
    for c in stages.gatewayFast {
      if Task.isCancelled { return nil }
      if var p = await probe(c.host, c.port, gatewayTimeout), accepts(p) {
        p.source = .qr
        DiagnosticLog.shared.log(
          "NET", "HostDiscovery.findHost hit(gatewayFast) \(c.host):\(c.port) peer=\(p.name)")
        return p
      }
    }

    // Stage 3: Active UDP MFP1 subnet-directed broadcast query (finds non-.1 randomized Android
    // 15-17 LOHS gateways in ~15ms before burning time on extended .1 ports or /24 scan).
    if enableUdpQuery && !activeWifi.isEmpty {
      if var p = await discoverViaUdpBroadcast(
        selfId: selfId, deviceName: deviceName, wifiInterfaces: activeWifi,
        expectedId: expectedId, waitSeconds: 0.55, probe: probe),
        accepts(p)
      {
        p.source = .qr
        DiagnosticLog.shared.log(
          "NET", "HostDiscovery.findHost hit(udp) \(p.host):\(p.port) peer=\(p.name)")
        return p
      }
    }

    // Stage 4: <subnet>.1 extended ports (8083..8090), probed concurrently (1× timeout total).
    if !stages.gatewayExtended.isEmpty {
      let extFound: PeerInfo? = await withTaskGroup(of: PeerInfo?.self, returning: PeerInfo?.self) {
        group in
        for c in stages.gatewayExtended {
          group.addTask { await probe(c.host, c.port, gatewayTimeout) }
        }
        while let res = await group.next() {
          if let p = res, accepts(p) {
            group.cancelAll()
            return p
          }
          if Task.isCancelled {
            group.cancelAll()
            return nil
          }
        }
        return nil
      }
      if var p = extFound {
        p.source = .qr
        DiagnosticLog.shared.log(
          "NET", "HostDiscovery.findHost hit(gatewayExtended) \(p.host):\(p.port) peer=\(p.name)")
        return p
      }
    }

    // Stage 5: Bounded /24 scan
    guard !stages.subnetScan.isEmpty else {
      DiagnosticLog.shared.log("NET", "HostDiscovery.findHost miss")
      return nil
    }
    let candidates = stages.subnetScan
    let found: PeerInfo? = await withTaskGroup(of: PeerInfo?.self, returning: PeerInfo?.self) {
      group in
      var idx = 0
      let limit = max(1, scanConcurrency)
      while idx < candidates.count && idx < limit {
        let c = candidates[idx]
        idx += 1
        group.addTask { await probe(c.host, c.port, scanTimeout) }
      }
      while let res = await group.next() {
        if let p = res, accepts(p) {
          group.cancelAll()
          return p
        }
        if Task.isCancelled {
          group.cancelAll()
          return nil
        }
        if idx < candidates.count {
          let c = candidates[idx]
          idx += 1
          group.addTask { await probe(c.host, c.port, scanTimeout) }
        }
      }
      return nil
    }
    if var f = found {
      f.source = .qr
      DiagnosticLog.shared.log(
        "NET", "HostDiscovery.findHost hit(subnetScan) \(f.host):\(f.port) peer=\(f.name)")
      return f
    }
    DiagnosticLog.shared.log("NET", "HostDiscovery.findHost miss")
    return nil
  }
}

private final class DiscoveredBeaconBox: @unchecked Sendable {
  private let lock = NSLock()
  private var value: PeerInfo?
  func record(_ p: PeerInfo) {
    lock.withLock { if value == nil { value = p } }
  }
  func take() -> PeerInfo? {
    lock.withLock { value }
  }
}

private final class StopFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var stopped = false
  func stop() {
    lock.withLock { stopped = true }
  }
  var isStopped: Bool {
    lock.withLock { stopped }
  }
}
