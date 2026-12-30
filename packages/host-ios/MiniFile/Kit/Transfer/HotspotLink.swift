import Foundation
import Security

// MARK: - BLE UUIDs & Constants

public enum HotspotBleUUIDs {
  public static let service = "4D465031-0001-4D46-8000-6D696E696669"
  public static let infoCharacteristic = "4D465031-0002-4D46-8000-6D696E696669"
  public static let ctrlCharacteristic = "4D465031-0003-4D46-8000-6D696E696669"
  public static let evtCharacteristic = "4D465031-0004-4D46-8000-6D696E696669"

  public static let androidCompanyId: UInt16 = 0xFFFF
  public static let advProtocolVersion: UInt8 = 0x01
}

// MARK: - Token Utility

public enum HotspotToken {
  /// Generates a 128-bit CSPRNG token encoded as 32 lowercase hex characters.
  public static func generate() -> String {
    PeerToken.generate()
  }

  public static func isValid(_ token: String) -> Bool {
    PeerToken.isValidHex32(token)
  }

  public static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
    PeerToken.constantTimeEqual(a, b)
  }
}

// MARK: - Passive BLE Advertisement Codec (Spec §2.1)

public struct BleAdvFlags: OptionSet, Sendable, Hashable {
  public let rawValue: UInt8
  public init(rawValue: UInt8) { self.rawValue = rawValue }

  /// b0: 1 = Android, 0 = iOS
  public static let isAndroid = BleAdvFlags(rawValue: 1 << 0)
  /// b1: can host LocalOnlyHotspot
  public static let canHostHotspot = BleAdvFlags(rawValue: 1 << 1)
  /// b2: HTTP share currently running / receiving enabled
  public static let receivingEnabled = BleAdvFlags(rawValue: 1 << 2)
  /// b3: transfer session currently active
  public static let busy = BleAdvFlags(rawValue: 1 << 3)
}

public struct BleAdvPeer: Equatable, Sendable {
  public var id6: String
  public var name: String
  /// `"android"` or `"ios"`
  public var platform: String
  public var flags: BleAdvFlags

  public init(id6: String, name: String, platform: String, flags: BleAdvFlags) {
    self.id6 = id6
    self.name = name
    self.platform = platform
    self.flags = flags
  }

  public var canHostHotspot: Bool { flags.contains(.canHostHotspot) }
  public var receivingEnabled: Bool { flags.contains(.receivingEnabled) }
  public var isBusy: Bool { flags.contains(.busy) }

  public func toPeerInfo(now: Date = Date()) -> PeerInfo {
    PeerInfo(
      id: id6,
      name: name,
      host: "",
      port: 0,
      version: "",
      readOnly: false,
      proto: PeerProtocol.version,
      source: .ble,
      lastSeen: now,
      platform: platform,
      isHotspot: false,
      bleCanHostHotspot: canHostHotspot)
  }
}

public enum BleAdvCodec {
  public static let maxIosLocalNameBytes = 22
  public static let maxAndroidManufacturerPayloadBytes = 27
  public static let maxAndroidNameBytes = 19

  /// Normalizes `deviceId` into a 6-byte lowercase ASCII prefix (`id6`).
  public static func normalizeId6(_ deviceId: String) -> String {
    let asciiChars = deviceId.unicodeScalars.filter {
      ($0.value >= 0x30 && $0.value <= 0x39)
        || ($0.value >= 0x41 && $0.value <= 0x5A)
        || ($0.value >= 0x61 && $0.value <= 0x7A)
        || $0.value == 0x2D || $0.value == 0x5F
    }
    var s = String(String.UnicodeScalarView(asciiChars)).lowercased()
    if s.count > 6 {
      s = String(s.prefix(6))
    }
    while s.count < 6 {
      s.append("0")
    }
    return s
  }

  /// Truncates `s` on a `Character` (UTF-8 safe) boundary so its UTF-8 representation is `<= maxBytes`.
  public static func truncateUtf8(_ raw: String, maxBytes: Int) -> String {
    guard maxBytes > 0 else { return "" }
    let cleaned = PeerPathPolicy.sanitizeDisplayName(raw, maxLen: 64)
    if cleaned.utf8.count <= maxBytes { return cleaned }
    var out = ""
    var used = 0
    for ch in cleaned {
      let n = String(ch).utf8.count
      if used + n > maxBytes { break }
      out.append(ch)
      used += n
    }
    if !out.isEmpty {
      return out.trimmingCharacters(in: .whitespaces)
    }
    // Fallback to scalar boundary if a single multi-scalar grapheme exceeded `maxBytes`.
    var scalarOut = String.UnicodeScalarView()
    used = 0
    for sc in cleaned.unicodeScalars {
      let n = String(sc).utf8.count
      if used + n > maxBytes { break }
      scalarOut.append(sc)
      used += n
    }
    return String(scalarOut).trimmingCharacters(in: .whitespaces)
  }

  /// Builds iOS `CBAdvertisementDataLocalNameKey`: `"MF:<id6>:<name>"` (UTF-8 `<= 22` B).
  public static func encodeIosLocalName(deviceId: String, name: String) -> String {
    let id6 = normalizeId6(deviceId)
    let prefix = "MF:\(id6):"  // 10 ASCII bytes
    let budget = max(0, maxIosLocalNameBytes - prefix.utf8.count)
    var shortName = truncateUtf8(name, maxBytes: budget)
    if shortName.isEmpty {
      shortName = truncateUtf8("iPhone", maxBytes: budget)
    }
    return prefix + shortName
  }

  /// Parses iOS passive local name `"MF:<id6>:<name>"`.
  public static func decodeIosLocalName(_ localName: String) -> BleAdvPeer? {
    guard localName.hasPrefix("MF:") else { return nil }
    let rest = localName.dropFirst(3)
    guard let colon = rest.firstIndex(of: ":") else { return nil }
    let idPart = String(rest[..<colon])
    guard idPart.utf8.count == 6,
      idPart.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E })
    else { return nil }
    let rawName = String(rest[rest.index(after: colon)...])
    var cleanName = PeerPathPolicy.sanitizeDisplayName(rawName, maxLen: 64)
    if cleanName.isEmpty { cleanName = "iPhone" }
    return BleAdvPeer(
      id6: idPart.lowercased(),
      name: cleanName,
      platform: "ios",
      flags: [.receivingEnabled])
  }

  /// Encodes Android `0xFFFF` manufacturer payload (without the 2-byte company ID):
  /// `[ver=0x01][flags][id6 (6 B)][name UTF-8 <= 19 B]` (`<= 27` B total).
  public static func encodeAndroidManufacturerPayload(
    deviceId: String, name: String,
    canHostHotspot: Bool = true, receivingEnabled: Bool = true, busy: Bool = false
  ) -> Data {
    var flags: BleAdvFlags = [.isAndroid]
    if canHostHotspot { flags.insert(.canHostHotspot) }
    if receivingEnabled { flags.insert(.receivingEnabled) }
    if busy { flags.insert(.busy) }
    let id6 = normalizeId6(deviceId)
    let truncatedName = truncateUtf8(name, maxBytes: maxAndroidNameBytes)
    var out = Data()
    out.reserveCapacity(8 + truncatedName.utf8.count)
    out.append(HotspotBleUUIDs.advProtocolVersion)
    out.append(flags.rawValue)
    out.append(contentsOf: id6.utf8)
    out.append(contentsOf: truncatedName.utf8)
    return out
  }

  /// Encodes CoreBluetooth-formatted manufacturer data (`[0xFF, 0xFF]` little-endian company ID + payload).
  public static func encodeCoreBluetoothManufacturerData(
    deviceId: String, name: String,
    canHostHotspot: Bool = true, receivingEnabled: Bool = true, busy: Bool = false
  ) -> Data {
    var d = Data([0xFF, 0xFF])
    d.append(
      encodeAndroidManufacturerPayload(
        deviceId: deviceId, name: name, canHostHotspot: canHostHotspot,
        receivingEnabled: receivingEnabled, busy: busy))
    return d
  }

  /// Decodes raw Android `0xFFFF` manufacturer payload (`8..27` B, byte 0 == `0x01`).
  public static func decodeAndroidManufacturerPayload(_ payload: Data) -> BleAdvPeer? {
    guard payload.count >= 8 else { return nil }
    let base = payload.startIndex
    guard payload[base] == HotspotBleUUIDs.advProtocolVersion else { return nil }
    let flags = BleAdvFlags(rawValue: payload[base + 1])
    let idSlice = payload[(base + 2)..<(base + 8)]
    guard idSlice.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else { return nil }
    let id6 = String(decoding: idSlice, as: UTF8.self).lowercased()
    let end = min(payload.endIndex, base + maxAndroidManufacturerPayloadBytes)
    let nameSlice = (base + 8) < end ? payload[(base + 8)..<end] : Data()[0..<0]
    var name = PeerPathPolicy.sanitizeDisplayName(
      String(decoding: nameSlice, as: UTF8.self), maxLen: 64)
    let platform = flags.contains(.isAndroid) ? "android" : "ios"
    if name.isEmpty { name = platform == "android" ? "Android" : "iPhone" }
    return BleAdvPeer(id6: id6, name: name, platform: platform, flags: flags)
  }

  /// Decodes `CBAdvertisementDataManufacturerDataKey` (which starts with 2-byte LE company ID `0xFFFF`).
  public static func decodeCoreBluetoothManufacturerData(_ data: Data) -> BleAdvPeer? {
    guard data.count >= 10 else { return nil }
    let i = data.startIndex
    guard data[i] == 0xFF && data[i + 1] == 0xFF else { return nil }
    return decodeAndroidManufacturerPayload(Data(data.dropFirst(2)))
  }

  /// Unified passive advertisement decoder: checks Android `0xFFFF` manufacturer data first, then iOS `"MF:..."`.
  public static func decodeAdvertisement(
    localName: String?, coreBluetoothManufacturerData: Data?
  ) -> BleAdvPeer? {
    if let mfg = coreBluetoothManufacturerData {
      if let p = decodeCoreBluetoothManufacturerData(mfg) { return p }
      if let p = decodeAndroidManufacturerPayload(mfg) { return p }
    }
    if let ln = localName, let p = decodeIosLocalName(ln) {
      return p
    }
    return nil
  }
}

// MARK: - BLE GATT Frame Splitter & Reassembler (Spec §2.2)

public enum BleFrameError: Error, LocalizedError, Equatable {
  case messageTooLarge(Int)

  public var errorDescription: String? {
    switch self {
    case .messageTooLarge(let n):
      return "BLE control message (\(n) B) exceeds \(BleFrameCodec.maxMessageBytes) B limit"
    }
  }
}

public enum BleFrameCodec {
  public static let maxMessageBytes = 2048
  public static let minChunkBytes = 19
  public static let maxChunkBytes = 240
  public static let lastFlag: UInt8 = 0x80
  public static let seqMask: UInt8 = 0x7F

  /// Chunk size for ATT MTU (`clamp(mtu - 4, 19, 240)`): MTU 23 → 19, MTU 185 → 181, MTU 517 → 240.
  public static func chunkSizeForAttMtu(_ mtu: Int) -> Int {
    min(max(mtu - 4, minChunkBytes), maxChunkBytes)
  }

  /// iOS Central `CTRL` write payload size (`clamp(maximumWriteValueLength(.withResponse) - 1, 19, 240)`).
  public static func centralWriteChunkSize(maximumWriteValueLength: Int) -> Int {
    min(max(maximumWriteValueLength - 1, minChunkBytes), maxChunkBytes)
  }

  /// iOS Peripheral `EVT` notify payload size (`clamp(central.maximumUpdateValueLength - 1, 19, 240)`).
  public static func peripheralNotifyChunkSize(maximumUpdateValueLength: Int) -> Int {
    min(max(maximumUpdateValueLength - 1, minChunkBytes), maxChunkBytes)
  }

  /// Splits `message` (`<= 2048` B) into `[hdr][payload]` frames where `hdr = (isLast ? 0x80 : 0) | (seq & 0x7F)`.
  public static func split(_ message: Data, chunkSize: Int) throws -> [Data] {
    if message.count > maxMessageBytes {
      throw BleFrameError.messageTooLarge(message.count)
    }
    let chunk = min(max(chunkSize, 1), maxChunkBytes)
    if message.isEmpty {
      return [Data([lastFlag])]
    }
    var frames: [Data] = []
    let total = message.count
    let frameCount = (total + chunk - 1) / chunk
    frames.reserveCapacity(frameCount)
    var offset = 0
    var idx = 0
    while offset < total {
      let end = min(offset + chunk, total)
      let isLast = (end == total)
      let seq = UInt8(idx & Int(seqMask))
      let hdr: UInt8 = (isLast ? lastFlag : 0) | seq
      var f = Data()
      f.reserveCapacity(1 + (end - offset))
      f.append(hdr)
      f.append(message.subdata(in: (message.startIndex + offset)..<(message.startIndex + end)))
      frames.append(f)
      offset = end
      idx += 1
    }
    return frames
  }

  /// Stateful `[hdr][payload]` reassembler with 2048 B hard cap and `seq == 0` resync after gaps.
  public struct Reassembler: Sendable {
    private var buffer = Data()
    private var expectedSeq: UInt8 = 0
    private var droppingUntilZero = false

    public init() {}

    public mutating func reset() {
      buffer.removeAll(keepingCapacity: false)
      expectedSeq = 0
      droppingUntilZero = false
    }

    /// Feeds one `[hdr][payload]` frame. Returns completed message `Data` when `LAST` arrives cleanly, else `nil`.
    public mutating func feed(_ frame: Data) -> Data? {
      guard !frame.isEmpty else { return nil }
      let hdr = frame[frame.startIndex]
      let isLast = (hdr & BleFrameCodec.lastFlag) != 0
      let seq = hdr & BleFrameCodec.seqMask
      let payload = frame.dropFirst()

      // Rule: `seq == 0` ALWAYS starts a fresh message (resyncing after any earlier gap/overflow).
      if seq == 0 {
        buffer.removeAll(keepingCapacity: true)
        expectedSeq = 0
        droppingUntilZero = false
      } else if droppingUntilZero {
        return nil
      }

      if seq != expectedSeq {
        buffer.removeAll(keepingCapacity: true)
        droppingUntilZero = true
        return nil
      }

      if buffer.count + payload.count > BleFrameCodec.maxMessageBytes {
        buffer.removeAll(keepingCapacity: true)
        droppingUntilZero = true
        return nil
      }

      buffer.append(contentsOf: payload)
      expectedSeq = (expectedSeq + 1) & BleFrameCodec.seqMask

      if isLast {
        let out = buffer
        buffer.removeAll(keepingCapacity: true)
        expectedSeq = 0
        droppingUntilZero = false
        return out
      }
      return nil
    }
  }
}

// MARK: - GATT INFO Characteristic Codec (Spec §2.2)

public struct BleGattInfo: Codable, Equatable, Sendable {
  public static let maxBytes = 512

  public var v: Int
  public var id: String
  public var name: String
  public var os: String
  public var ver: String
  public var caps: [String]
  public var port: Int
  public var lan: [String]
  /// Optional L2CAP CoC PSM (only present while an `MFL2` channel is published; absent pre-1.1.1).
  public var psm: Int?

  public init(
    v: Int = 1, id: String, name: String, os: String = "ios", ver: String = "1.3.1",
    caps: [String] = ["join", "p2p"], port: Int = 0, lan: [String] = [], psm: Int? = nil
  ) {
    self.v = v
    self.id = id
    self.name = name
    self.os = os
    self.ver = ver
    self.caps = caps
    self.port = port
    self.lan = lan
    self.psm = psm
  }

  public func encode() throws -> Data {
    let encoder = JSONEncoder()
    var copy = self
    copy.lan = Array(copy.lan.prefix(8))
    copy.name = PeerPathPolicy.sanitizeDisplayName(copy.name, maxLen: 64)
    var data = try encoder.encode(copy)
    while data.count > BleGattInfo.maxBytes && !copy.lan.isEmpty {
      copy.lan.removeLast()
      data = try encoder.encode(copy)
    }
    if data.count > BleGattInfo.maxBytes {
      copy.name = BleAdvCodec.truncateUtf8(copy.name, maxBytes: 24)
      data = try encoder.encode(copy)
    }
    return data
  }

  public static func decode(_ data: Data) throws -> BleGattInfo {
    try JSONDecoder().decode(BleGattInfo.self, from: data)
  }
}

// MARK: - Negotiation Messages & Mode Decision (Spec §2.3)

public enum HotspotLinkMode: String, Codable, Sendable, Equatable {
  case lan = "lan"
  case lohsReceiver = "lohs-r"
  case lohsSender = "lohs-s"
  /// Zero-QR / zero-password BLE L2CAP CoC (`MFL2` v1) for payloads `<= 50 MB`.
  case l2cap = "l2cap"
}

public enum HostLinkMode {
  /// Chooses link mode per Spec §2.3 step 3. Returns `nil` when both peers are iOS without LAN
  /// (iOS↔iOS uses zero-router AWDL Bonjour directly rather than BLE hotspot).
  public static func decide(
    senderOs: String, receiverOs: String, lanReachable: Bool
  ) -> HotspotLinkMode? {
    if lanReachable { return .lan }
    let s = senderOs.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let r = receiverOs.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if r == "android" { return .lohsReceiver }
    if r == "ios" && s == "android" { return .lohsSender }
    return nil
  }

  /// Full decision including the BLE L2CAP CoC link:
  /// 1. shared `/24` LAN → `.lan`;
  /// 2. Android ↔ iOS with a published PSM and `bytes <= 50 MB` → `.l2cap`;
  /// 3. otherwise the Wi-Fi hotspot modes (`lohs-r` / `lohs-s`).
  public static func decide(
    senderOs: String, receiverOs: String, lanReachable: Bool, psm: UInt16, bytes: Int64
  ) -> HotspotLinkMode? {
    if lanReachable { return .lan }
    let s = senderOs.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let r = receiverOs.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let crossOs = (s == "ios" && r == "android") || (s == "android" && r == "ios")
    if crossOs && psm > 0 && bytes >= 0 && bytes <= l2capAutoMaxBytes {
      return .l2cap
    }
    return decide(senderOs: senderOs, receiverOs: receiverOs, lanReachable: false)
  }

  /// 50 MB (`52_428_800` B, inclusive) cap for the automatic L2CAP link.
  public static let l2capAutoMaxBytes: Int64 = 50 * 1024 * 1024
}

public enum HotspotLinkCodecError: Error, LocalizedError, Equatable {
  case invalidJSON
  case missingType
  case unknownType(String)
  case invalidField(String)

  public var errorDescription: String? {
    switch self {
    case .invalidJSON: return "Invalid BLE control JSON"
    case .missingType: return "Missing message type 't'"
    case .unknownType(let t): return "Unknown BLE message type '\(t)'"
    case .invalidField(let f): return "Invalid or missing BLE message field '\(f)'"
    }
  }
}

public enum HotspotLinkMessage: Equatable, Sendable {
  public struct Hello: Equatable, Sendable {
    public var v: Int
    public var id: String
    public var name: String
    public var os: String
    public var ver: String
    public var files: Int
    public var bytes: Int64
    public var tok: String
    public var lan: [String]

    public init(
      v: Int = 1, id: String, name: String, os: String = "ios", ver: String = "1.3.1",
      files: Int, bytes: Int64, tok: String, lan: [String] = []
    ) {
      self.v = v
      self.id = id
      self.name = name
      self.os = os
      self.ver = ver
      self.files = files
      self.bytes = bytes
      self.tok = tok
      self.lan = lan
    }
  }

  public struct Ack: Equatable, Sendable {
    public var id: String
    public var name: String
    public var os: String
    public var caps: [String]
    public var port: UInt16
    public var lan: [String]
    /// L2CAP CoC PSM published by the receiver (`0` = none / pre-1.1.1 peer).
    public var psm: UInt16

    public init(
      id: String, name: String, os: String = "ios", caps: [String] = ["join", "p2p"],
      port: UInt16, lan: [String] = [], psm: UInt16 = 0
    ) {
      self.id = id
      self.name = name
      self.os = os
      self.caps = caps
      self.port = port
      self.lan = lan
      self.psm = psm
    }

    public var supportsL2cap: Bool { psm > 0 }
  }

  public struct HotspotCredentials: Equatable, Sendable {
    public var ssid: String
    public var pass: String
    public var sec: String
    public var ip: String
    public var port: UInt16
    public var tok: String

    public init(
      ssid: String, pass: String, sec: String = "wpa2", ip: String, port: UInt16, tok: String
    ) {
      self.ssid = ssid
      self.pass = pass
      self.sec = sec
      self.ip = ip
      self.port = port
      self.tok = tok
    }
  }

  case hello(Hello)
  case ack(Ack)
  case decline(reason: String)
  case link(mode: HotspotLinkMode)
  case hotspot(HotspotCredentials)
  case joined(ip: String)
  case ready(ip: String, port: UInt16)
  case done(ok: Bool)
  case error(code: String)

  public func encode() throws -> Data {
    let dict: [String: Any]
    switch self {
    case .hello(let h):
      dict = [
        "t": "hello",
        "v": h.v,
        "id": h.id,
        "name": h.name,
        "os": h.os,
        "ver": h.ver,
        "files": h.files,
        "bytes": h.bytes,
        "tok": h.tok,
        "lan": h.lan,
      ]
    case .ack(let a):
      var d: [String: Any] = [
        "t": "ack",
        "id": a.id,
        "name": a.name,
        "os": a.os,
        "caps": a.caps,
        "port": Int(a.port),
        "lan": a.lan,
      ]
      if a.psm > 0 { d["psm"] = Int(a.psm) }
      dict = d
    case .decline(let reason):
      dict = ["t": "decline", "reason": reason]
    case .link(let mode):
      dict = ["t": "link", "mode": mode.rawValue]
    case .hotspot(let c):
      dict = [
        "t": "hotspot",
        "ssid": c.ssid,
        "pass": c.pass,
        "sec": c.sec,
        "ip": c.ip,
        "port": Int(c.port),
        "tok": c.tok,
      ]
    case .joined(let ip):
      dict = ["t": "joined", "ip": ip]
    case .ready(let ip, let port):
      dict = ["t": "ready", "ip": ip, "port": Int(port)]
    case .done(let ok):
      dict = ["t": "done", "ok": ok]
    case .error(let code):
      dict = ["t": "error", "code": code]
    }
    let data = try JSONSerialization.data(withJSONObject: dict, options: [])
    if data.count > BleFrameCodec.maxMessageBytes {
      throw BleFrameError.messageTooLarge(data.count)
    }
    return data
  }

  public static func decode(_ data: Data) throws -> HotspotLinkMessage {
    guard data.count <= BleFrameCodec.maxMessageBytes else {
      throw BleFrameError.messageTooLarge(data.count)
    }
    guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
      throw HotspotLinkCodecError.invalidJSON
    }
    guard let t = obj["t"] as? String, !t.isEmpty else {
      throw HotspotLinkCodecError.missingType
    }
    switch t {
    case "hello":
      guard let id = obj["id"] as? String, !id.isEmpty else {
        throw HotspotLinkCodecError.invalidField("id")
      }
      guard let tok = obj["tok"] as? String, !tok.isEmpty else {
        throw HotspotLinkCodecError.invalidField("tok")
      }
      let v = (obj["v"] as? NSNumber)?.intValue ?? 1
      let name = PeerPathPolicy.sanitizeDisplayName((obj["name"] as? String) ?? id, maxLen: 64)
      let os = ((obj["os"] as? String) ?? "android").lowercased()
      let ver = (obj["ver"] as? String) ?? "1.0"
      let files = max(0, (obj["files"] as? NSNumber)?.intValue ?? 0)
      let bytes = max(0, (obj["bytes"] as? NSNumber)?.int64Value ?? 0)
      let lan = (obj["lan"] as? [String]) ?? []
      return .hello(
        Hello(
          v: v, id: id, name: name.isEmpty ? id : name, os: os, ver: ver,
          files: files, bytes: bytes, tok: tok, lan: lan))

    case "ack":
      guard let id = obj["id"] as? String, !id.isEmpty else {
        throw HotspotLinkCodecError.invalidField("id")
      }
      let name = PeerPathPolicy.sanitizeDisplayName((obj["name"] as? String) ?? id, maxLen: 64)
      let os = ((obj["os"] as? String) ?? "android").lowercased()
      let caps = (obj["caps"] as? [String]) ?? []
      let portInt = (obj["port"] as? NSNumber)?.intValue ?? Int(PeerProtocol.defaultHttpPort)
      let port = (0...65535).contains(portInt) ? UInt16(portInt) : PeerProtocol.defaultHttpPort
      let lan = (obj["lan"] as? [String]) ?? []
      let psmInt = (obj["psm"] as? NSNumber)?.intValue ?? 0
      let psm: UInt16 = (1...65535).contains(psmInt) ? UInt16(psmInt) : 0
      return .ack(
        Ack(
          id: id, name: name.isEmpty ? id : name, os: os, caps: caps, port: port, lan: lan,
          psm: psm))

    case "decline":
      let reason = (obj["reason"] as? String) ?? "user"
      return .decline(reason: reason)

    case "link":
      guard let raw = obj["mode"] as? String, let mode = HotspotLinkMode(rawValue: raw) else {
        throw HotspotLinkCodecError.invalidField("mode")
      }
      return .link(mode: mode)

    case "hotspot":
      guard let ssid = obj["ssid"] as? String, !ssid.isEmpty else {
        throw HotspotLinkCodecError.invalidField("ssid")
      }
      let pass = (obj["pass"] as? String) ?? ""
      let sec = ((obj["sec"] as? String) ?? "wpa2").lowercased()
      // Android `LocalOnlyHotspot` may resolve its soft-AP IP slightly after startup and send
      // `ip: ""`; allow empty `ip` so iOS still opens the join guide and falls back to `<en0>.1`.
      let ip = ((obj["ip"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let portInt = (obj["port"] as? NSNumber)?.intValue ?? Int(PeerProtocol.defaultHttpPort)
      guard (1...65535).contains(portInt) else {
        throw HotspotLinkCodecError.invalidField("port")
      }
      guard let tok = obj["tok"] as? String, !tok.isEmpty else {
        throw HotspotLinkCodecError.invalidField("tok")
      }
      return .hotspot(
        HotspotCredentials(
          ssid: ssid, pass: pass, sec: sec, ip: ip, port: UInt16(portInt), tok: tok))

    case "joined":
      guard let ip = obj["ip"] as? String, !ip.isEmpty else {
        throw HotspotLinkCodecError.invalidField("ip")
      }
      return .joined(ip: ip)

    case "ready":
      guard let ip = obj["ip"] as? String, !ip.isEmpty else {
        throw HotspotLinkCodecError.invalidField("ip")
      }
      let portInt = (obj["port"] as? NSNumber)?.intValue ?? Int(PeerProtocol.defaultHttpPort)
      guard (1...65535).contains(portInt) else {
        throw HotspotLinkCodecError.invalidField("port")
      }
      return .ready(ip: ip, port: UInt16(portInt))

    case "done":
      let ok = (obj["ok"] as? Bool) ?? true
      return .done(ok: ok)

    case "error":
      let code = (obj["code"] as? String) ?? "unknown"
      return .error(code: code)

    default:
      throw HotspotLinkCodecError.unknownType(t)
    }
  }
}

// MARK: - Peer Merging & Deduplication (Spec §2.1 & §4.2)

public enum HotspotLink {
  /// Merges LAN/AWDL/UDP peers with passive BLE peers:
  /// 1. Hides BLE peers with `platform == "ios"` (iOS↔iOS uses Bonjour/AWDL directly).
  /// 2. Deduplicates by exact `id` or 6-char `id6` prefix — **LAN/AWDL transport always wins**.
  /// 3. Sorts naturally by display name.
  public static func mergePeers(lanPeers: [PeerInfo], blePeers: [PeerInfo]) -> [PeerInfo] {
    var mergedLan = lanPeers
    var consumedBleIndices = Set<Int>()

    for i in mergedLan.indices {
      let lanId = mergedLan[i].id.lowercased()
      for (bIdx, ble) in blePeers.enumerated() {
        let bleId = ble.id.lowercased()
        let matches =
          lanId == bleId
          || (bleId.count >= 6 && lanId.hasPrefix(String(bleId.prefix(6))))
          || (lanId.count >= 6 && bleId.hasPrefix(String(lanId.prefix(6))))
        if matches {
          consumedBleIndices.insert(bIdx)
          if mergedLan[i].platform == nil, let plat = ble.platform {
            mergedLan[i].platform = plat
          }
        }
      }
    }

    var out = mergedLan
    var seenBleIds = Set<String>()
    for (bIdx, ble) in blePeers.enumerated() where !consumedBleIndices.contains(bIdx) {
      if ble.platform?.lowercased() == "ios" { continue }
      let key = ble.id.lowercased()
      guard seenBleIds.insert(key).inserted else { continue }
      out.append(ble)
    }

    return out.sorted { VfsPath.naturalLess($0.name, $1.name) }
  }

  /// Finds any IPv4 from `remoteLanIPs` that shares a `/24` with one of `localInterfaces`.
  public static func matchingLanCandidates(
    remoteLanIPs: [String],
    localInterfaces: [NetworkInterfaces.Address] = NetworkInterfaces.ipv4Addresses()
  ) -> [String] {
    let validLocals = localInterfaces.filter {
      NetworkInterfaces.isAllowedLanInterface($0.interface)
    }
    var matches: [String] = []
    for remote in remoteLanIPs {
      guard NetworkInterfaces.ipv4ToUInt32(remote) != nil else { continue }
      if validLocals.contains(where: {
        $0.contains(remote) || NetworkInterfaces.sameSubnet24($0.address, remote)
      }) {
        if !matches.contains(remote) { matches.append(remote) }
      }
    }
    return matches
  }
}
