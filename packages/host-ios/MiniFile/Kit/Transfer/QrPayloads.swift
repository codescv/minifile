import Foundation

// MARK: - QR Payload Models & Codec (Spec §2.5 & §6)

public enum QrPayload: Equatable, Sendable {
  public struct Wifi: Equatable, Sendable {
    public var ssid: String
    public var password: String
    /// `"wpa2"`, `"wpa3"`, `"wep"`, or `"nopass"`.
    public var sec: String
    public var hidden: Bool

    public init(ssid: String, password: String, sec: String = "wpa2", hidden: Bool = false) {
      self.ssid = ssid
      self.password = password
      self.sec = sec
      self.hidden = hidden
    }
  }

  public struct Hotspot: Equatable, Sendable {
    public var ssid: String
    public var password: String
    public var sec: String
    public var ip: String
    public var port: UInt16
    public var id: String?
    public var name: String?
    public var tok: String?

    public init(
      ssid: String, password: String, sec: String = "wpa2", ip: String, port: UInt16,
      id: String? = nil, name: String? = nil, tok: String? = nil
    ) {
      self.ssid = ssid
      self.password = password
      self.sec = sec
      self.ip = ip
      self.port = port
      self.id = id
      self.name = name
      self.tok = tok
    }
  }

  public struct Peer: Equatable, Sendable {
    public var ip: String
    public var port: UInt16
    public var id: String?
    public var name: String?

    public init(ip: String, port: UInt16, id: String? = nil, name: String? = nil) {
      self.ip = ip
      self.port = port
      self.id = id
      self.name = name
    }
  }

  public struct Http: Equatable, Sendable {
    public var host: String
    public var port: UInt16
    public var https: Bool

    public init(host: String, port: UInt16, https: Bool = false) {
      self.host = host
      self.port = port
      self.https = https
    }
  }

  case wifi(Wifi)
  case hotspot(Hotspot)
  case peer(Peer)
  case http(Http)
}

public enum QrPayloads {
  /// Backslash-escapes `\`, `;`, `,`, `:`, and `"` for ZXing / iOS Camera `WIFI:` strings.
  public static func escapeWifi(_ s: String) -> String {
    var out = ""
    out.reserveCapacity(s.count + 4)
    for ch in s {
      switch ch {
      case "\\", ";", ",", ":", "\"":
        out.append("\\")
        out.append(ch)
      default:
        out.append(ch)
      }
    }
    return out
  }

  /// Unescapes backslash-escaped characters inside a `WIFI:` field value.
  public static func unescapeWifi(_ s: String) -> String {
    var out = ""
    out.reserveCapacity(s.count)
    var escaped = false
    for ch in s {
      if escaped {
        out.append(ch)
        escaped = false
      } else if ch == "\\" {
        escaped = true
      } else {
        out.append(ch)
      }
    }
    if escaped { out.append("\\") }
    return out
  }

  /// Builds universal `WIFI:T:WPA|SAE|WEP|nopass;S:...;P:...;;` string.
  /// `T:SAE` is emitted only when `sec == "wpa3"` (SAE-only); `"wpa2"` / `"wpa3t"` emit `T:WPA`.
  public static func buildWifi(
    ssid: String, password: String, sec: String = "wpa2", hidden: Bool = false
  ) -> String {
    let normSec = sec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let escapedSsid = escapeWifi(ssid)
    let hiddenPart = hidden ? "H:true;" : ""
    if normSec == "nopass" || password.isEmpty {
      return "WIFI:T:nopass;S:\(escapedSsid);\(hiddenPart);"
    }
    let authType: String
    switch normSec {
    case "wpa3": authType = "SAE"
    case "wep": authType = "WEP"
    default: authType = "WPA"
    }
    return "WIFI:T:\(authType);S:\(escapedSsid);P:\(escapeWifi(password));\(hiddenPart);"
  }

  /// iPhone System Camera-compatible `WIFI:` string for 1-tap, zero-typing joins: always `T:WPA`
  /// for WPA2 / WPA3 / WPA3-transition / SAE hotspots (iOS auto-negotiates; `T:SAE` fails in Camera).
  public static func buildCameraWifi(
    ssid: String, password: String, sec: String = "wpa2", hidden: Bool = false
  ) -> String {
    let normSec = sec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    switch normSec {
    case "nopass", "wep":
      return buildWifi(ssid: ssid, password: password, sec: normSec, hidden: hidden)
    default:
      return buildWifi(ssid: ssid, password: password, sec: "wpa2", hidden: hidden)
    }
  }

  /// Builds `minifile://hotspot?v=1&s=...&p=...&sec=...&ip=...&port=...&id=...&n=...&tok=...`
  /// preserving exact Spec §2.5 / §6 key order and RFC 3986 percent-encoding (`%20` for space).
  public static func buildHotspotUri(_ h: QrPayload.Hotspot) -> String {
    var parts: [(String, String)] = [
      ("v", "1"),
      ("s", h.ssid),
      ("p", h.password),
      ("sec", h.sec.isEmpty ? "wpa2" : h.sec),
      ("ip", h.ip),
      ("port", String(h.port)),
    ]
    if let id = h.id, !id.isEmpty { parts.append(("id", id)) }
    if let name = h.name, !name.isEmpty { parts.append(("n", name)) }
    if let tok = h.tok, !tok.isEmpty { parts.append(("tok", tok)) }
    let query = parts.map { "\($0.0)=\(percentEncode($0.1))" }.joined(separator: "&")
    return "minifile://hotspot?\(query)"
  }

  /// Builds `minifile://peer?ip=...&port=...&id=...&n=...` for iOS Personal Hotspot Direct.
  public static func buildPeerUri(_ p: QrPayload.Peer) -> String {
    var parts: [(String, String)] = [
      ("ip", p.ip),
      ("port", String(p.port)),
    ]
    if let id = p.id, !id.isEmpty { parts.append(("id", id)) }
    if let name = p.name, !name.isEmpty { parts.append(("n", name)) }
    let query = parts.map { "\($0.0)=\(percentEncode($0.1))" }.joined(separator: "&")
    return "minifile://peer?\(query)"
  }

  /// Parses `WIFI:...`, `minifile://hotspot?...`, `minifile://peer?...`, or `http(s)://host[:port]/...`.
  public static func parse(_ text: String) -> QrPayload? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let lower = trimmed.lowercased()
    if lower.hasPrefix("wifi:") {
      return parseWifi(String(trimmed.dropFirst(5)))
    }
    if lower.hasPrefix("minifile://") {
      return parseMinifileUri(trimmed)
    }
    if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
      return parseHttpUri(trimmed)
    }
    return nil
  }

  // MARK: - Private Parsers & Percent-Coding

  /// RFC 3986 unreserved characters (`A-Za-z0-9-._~`), uppercase `%XX` hex.
  public static func percentEncode(_ s: String) -> String {
    var out = ""
    out.reserveCapacity(s.utf8.count)
    for b in s.utf8 {
      let isUnreserved =
        (b >= 0x41 && b <= 0x5A)
        || (b >= 0x61 && b <= 0x7A)
        || (b >= 0x30 && b <= 0x39)
        || b == 0x2D || b == 0x2E || b == 0x5F || b == 0x7E
      if isUnreserved {
        out.append(Character(UnicodeScalar(b)))
      } else {
        out.append(String(format: "%%%02X", b))
      }
    }
    return out
  }

  /// Percent-decodes `%XX` UTF-8 sequences while keeping `+` literal (matching `URLComponents` & Android `QrPayloads`).
  public static func percentDecode(_ s: String) -> String? {
    let utf8 = Array(s.utf8)
    var bytes: [UInt8] = []
    bytes.reserveCapacity(utf8.count)
    var i = 0
    while i < utf8.count {
      if utf8[i] == 0x25 {
        guard i + 2 < utf8.count,
          let hi = hexVal(utf8[i + 1]),
          let lo = hexVal(utf8[i + 2])
        else { return nil }
        bytes.append((hi << 4) | lo)
        i += 3
      } else {
        bytes.append(utf8[i])
        i += 1
      }
    }
    return String(bytes: bytes, encoding: .utf8)
  }

  private static func hexVal(_ b: UInt8) -> UInt8? {
    if b >= 0x30 && b <= 0x39 { return b - 0x30 }
    if b >= 0x41 && b <= 0x46 { return b - 0x41 + 10 }
    if b >= 0x61 && b <= 0x66 { return b - 0x61 + 10 }
    return nil
  }

  private static func parseWifi(_ body: String) -> QrPayload? {
    // Split on unescaped `;` tokens while preserving escape sequences inside each token.
    var tokens: [String] = []
    var current = ""
    var escaped = false
    for ch in body {
      if escaped {
        current.append("\\")
        current.append(ch)
        escaped = false
      } else if ch == "\\" {
        escaped = true
      } else if ch == ";" {
        if !current.isEmpty { tokens.append(current) }
        current = ""
      } else {
        current.append(ch)
      }
    }
    if escaped { current.append("\\") }
    if !current.isEmpty { tokens.append(current) }

    var ssid: String?
    var password = ""
    var rawType: String?
    var hidden = false

    for tok in tokens {
      // Find first unescaped `:`.
      var splitIdx: String.Index?
      var esc = false
      var idx = tok.startIndex
      while idx < tok.endIndex {
        let ch = tok[idx]
        if esc {
          esc = false
        } else if ch == "\\" {
          esc = true
        } else if ch == ":" {
          splitIdx = idx
          break
        }
        idx = tok.index(after: idx)
      }
      guard let colon = splitIdx else { continue }
      let key = tok[..<colon].trimmingCharacters(in: .whitespaces).uppercased()
      let val = unescapeWifi(String(tok[tok.index(after: colon)...]))
      switch key {
      case "S": ssid = val
      case "P": password = val
      case "T": rawType = val.trimmingCharacters(in: .whitespaces).uppercased()
      case "H":
        let hv = val.trimmingCharacters(in: .whitespaces).lowercased()
        hidden = (hv == "true" || hv == "1")
      default:
        break
      }
    }

    guard let finalSsid = ssid, !finalSsid.isEmpty else { return nil }
    let sec: String
    switch rawType {
    case "SAE", "WPA3":
      sec = "wpa3"
    case "WEP":
      sec = "wep"
    case "NOPASS", "":
      sec = "nopass"
    case "WPA", "WPA2", "WPA/WPA2", "WPA3T":
      sec = password.isEmpty ? "nopass" : "wpa2"
    case nil:
      sec = password.isEmpty ? "nopass" : "wpa2"
    default:
      sec = password.isEmpty ? "nopass" : "wpa2"
    }
    let finalPassword = (sec == "nopass") ? "" : password
    return .wifi(
      QrPayload.Wifi(ssid: finalSsid, password: finalPassword, sec: sec, hidden: hidden))
  }

  private static func parseMinifileUri(_ uri: String) -> QrPayload? {
    let withoutScheme = String(uri.dropFirst("minifile://".count))
    let hostPart: String
    let queryPart: String
    if let qIdx = withoutScheme.firstIndex(of: "?") {
      hostPart = String(withoutScheme[..<qIdx])
      var q = String(withoutScheme[withoutScheme.index(after: qIdx)...])
      if let frag = q.firstIndex(of: "#") { q = String(q[..<frag]) }
      queryPart = q
    } else {
      hostPart = withoutScheme
      queryPart = ""
    }
    let kind = hostPart.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
    var params: [String: String] = [:]
    for pair in queryPart.split(separator: "&", omittingEmptySubsequences: true) {
      let eq = pair.firstIndex(of: "=")
      let rawK = eq.map { String(pair[..<$0]) } ?? String(pair)
      let rawV = eq.map { String(pair[pair.index(after: $0)...]) } ?? ""
      guard let k = percentDecode(rawK), let v = percentDecode(rawV) else { return nil }
      if params[k] == nil { params[k] = v }
    }

    switch kind {
    case "hotspot":
      if let v = params["v"], v != "1" { return nil }
      guard let ssid = params["s"], !ssid.isEmpty,
        let ip = params["ip"], !ip.isEmpty
      else { return nil }
      let portStr = params["port"] ?? String(PeerProtocol.defaultHttpPort)
      guard let portInt = Int(portStr), (1...65535).contains(portInt) else { return nil }
      let sec =
        (params["sec"]?.trimmingCharacters(in: .whitespaces).lowercased()).flatMap {
          $0.isEmpty ? nil : $0
        } ?? "wpa2"
      let pass = params["p"] ?? ""
      let id = params["id"].flatMap { $0.isEmpty ? nil : $0 }
      let name = params["n"].flatMap { $0.isEmpty ? nil : $0 }
      let tok = params["tok"].flatMap { $0.isEmpty ? nil : $0 }
      return .hotspot(
        QrPayload.Hotspot(
          ssid: ssid, password: pass, sec: sec, ip: ip, port: UInt16(portInt),
          id: id, name: name, tok: tok))

    case "peer":
      guard let ip = params["ip"], !ip.isEmpty else { return nil }
      let portStr = params["port"] ?? String(PeerProtocol.defaultHttpPort)
      guard let portInt = Int(portStr), (1...65535).contains(portInt) else { return nil }
      let id = params["id"].flatMap { $0.isEmpty ? nil : $0 }
      let name = params["n"].flatMap { $0.isEmpty ? nil : $0 }
      return .peer(QrPayload.Peer(ip: ip, port: UInt16(portInt), id: id, name: name))

    default:
      return nil
    }
  }

  private static func parseHttpUri(_ uri: String) -> QrPayload? {
    let lower = uri.lowercased()
    let isHttps = lower.hasPrefix("https://")
    let defaultPort: UInt16 = isHttps ? 443 : 80
    let rest = String(uri.dropFirst(isHttps ? 8 : 7))
    var authority = rest
    if let cut = authority.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
      authority = String(authority[..<cut])
    }
    if let at = authority.lastIndex(of: "@") {
      authority = String(authority[authority.index(after: at)...])
    }
    guard !authority.isEmpty else { return nil }

    let host: String
    var portStr: String?
    if authority.hasPrefix("[") {
      guard let close = authority.firstIndex(of: "]") else { return nil }
      host = String(authority[authority.index(after: authority.startIndex)..<close])
      let after = authority[authority.index(after: close)...]
      if !after.isEmpty {
        guard after.hasPrefix(":") else { return nil }
        portStr = String(after.dropFirst())
      }
    } else {
      let colons = authority.filter { $0 == ":" }.count
      guard colons <= 1 else { return nil }
      if let colon = authority.firstIndex(of: ":") {
        host = String(authority[..<colon])
        portStr = String(authority[authority.index(after: colon)...])
      } else {
        host = authority
      }
    }
    guard !host.isEmpty, !host.contains(" ") else { return nil }
    var port = defaultPort
    if let ps = portStr {
      guard !ps.isEmpty, let v = Int(ps), (1...65535).contains(v) else { return nil }
      port = UInt16(v)
    }
    return .http(QrPayload.Http(host: host.lowercased(), port: port, https: isHttps))
  }
}
