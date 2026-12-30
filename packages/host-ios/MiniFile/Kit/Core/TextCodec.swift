import Foundation

/// Byte-order mark kinds matching `@minifile/platform`'s `BomKind`.
public enum TextBomKind: String, CaseIterable, Sendable {
  case none = "NONE"
  case utf8 = "UTF8"
  case utf16LE = "UTF16_LE"
  case utf16BE = "UTF16_BE"

  public var bytes: [UInt8] {
    switch self {
    case .none: return []
    case .utf8: return [0xEF, 0xBB, 0xBF]
    case .utf16LE: return [0xFF, 0xFE]
    case .utf16BE: return [0xFE, 0xFF]
    }
  }
}

/// Line-ending kinds matching `@minifile/platform`'s `LineEndingKind`.
public enum EditorLineEnding: String, CaseIterable, Identifiable, Sendable {
  case lf = "LF"
  case crlf = "CRLF"

  public var id: String { rawValue }
  public var separator: String { self == .crlf ? "\r\n" : "\n" }
  public var label: String { rawValue }
}

/// Supported text editor encodings.
public enum EditorEncoding: String, CaseIterable, Identifiable, Sendable {
  case utf8 = "UTF-8"
  case utf16LE = "UTF-16LE"
  case utf16BE = "UTF-16BE"
  case utf16 = "UTF-16"
  case isoLatin1 = "ISO-8859-1"
  case windows1252 = "Windows-1252"
  case gbk = "GBK"
  case shiftJIS = "Shift_JIS"
  case ascii = "ASCII"

  public var id: String { rawValue }

  public var stringEncoding: String.Encoding {
    switch self {
    case .utf8: return .utf8
    case .utf16LE: return .utf16LittleEndian
    case .utf16BE: return .utf16BigEndian
    case .utf16: return .utf16
    case .isoLatin1: return .isoLatin1
    case .windows1252: return .windowsCP1252
    case .gbk:
      return String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(
          CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
    case .shiftJIS: return .shiftJIS
    case .ascii: return .ascii
    }
  }

  public static func parse(_ name: String?) -> EditorEncoding? {
    guard let raw = name?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
      return nil
    }
    switch raw.uppercased() {
    case "UTF-8", "UTF8": return .utf8
    case "UTF-16LE", "UTF16LE", "UTF-16-LE": return .utf16LE
    case "UTF-16BE", "UTF16BE", "UTF-16-BE": return .utf16BE
    case "UTF-16", "UTF16": return .utf16
    case "ISO-8859-1", "LATIN1", "LATIN-1", "ISO8859-1": return .isoLatin1
    case "WINDOWS-1252", "CP1252", "WIN-1252": return .windows1252
    case "GBK", "GB18030", "GB2312": return .gbk
    case "SHIFT_JIS", "SHIFT-JIS", "SJIS", "SHIFTJIS": return .shiftJIS
    case "ASCII", "US-ASCII": return .ascii
    default: return nil
    }
  }

  public static func from(_ enc: String.Encoding) -> EditorEncoding {
    switch enc {
    case .utf16LittleEndian: return .utf16LE
    case .utf16BigEndian: return .utf16BE
    case .utf16: return .utf16
    case .isoLatin1: return .isoLatin1
    case .windowsCP1252: return .windows1252
    case .shiftJIS: return .shiftJIS
    case .ascii: return .ascii
    default:
      let gb = EditorEncoding.gbk.stringEncoding
      if enc == gb { return .gbk }
      return .utf8
    }
  }
}

/// Decoded text payload with detected charset, BOM, and line endings.
public struct DecodedTextResult: Sendable {
  public let text: String
  public let charset: String
  public let bom: TextBomKind
  public let eol: EditorLineEnding

  public init(text: String, charset: String, bom: TextBomKind, eol: EditorLineEnding) {
    self.text = text
    self.charset = charset
    self.bom = bom
    self.eol = eol
  }
}

/// Charset detection and encoding for the text viewer/editor (UTF-8/16 BOMs, GB18030/GBK,
/// Shift-JIS, Windows-1252, ISO-8859-1).
public enum TextCodec {
  public static func decode(_ data: Data) -> (String, String.Encoding) {
    if data.starts(with: [0xEF, 0xBB, 0xBF]),
      let s = String(data: data.dropFirst(3), encoding: .utf8)
    {
      return (s, .utf8)
    }
    if data.starts(with: [0xFF, 0xFE]),
      let s = String(data: data.dropFirst(2), encoding: .utf16LittleEndian)
    {
      return (s, .utf16LittleEndian)
    }
    if data.starts(with: [0xFE, 0xFF]),
      let s = String(data: data.dropFirst(2), encoding: .utf16BigEndian)
    {
      return (s, .utf16BigEndian)
    }
    if let s = String(data: data, encoding: .utf8) { return (s, .utf8) }
    let gb = EditorEncoding.gbk.stringEncoding
    if let s = String(data: data, encoding: gb) { return (s, gb) }
    if let s = String(data: data, encoding: .shiftJIS) { return (s, .shiftJIS) }
    if let s = String(data: data, encoding: .windowsCP1252) { return (s, .windowsCP1252) }
    return (String(decoding: data, as: UTF8.self), .isoLatin1)
  }

  public static func decodeWithMetadata(
    _ data: Data,
    overrideCharset: String? = nil
  ) -> DecodedTextResult {
    let bom: TextBomKind
    let body: Data
    if data.starts(with: [0xEF, 0xBB, 0xBF]) {
      bom = .utf8
      body = data.dropFirst(3)
    } else if data.starts(with: [0xFF, 0xFE]) {
      bom = .utf16LE
      body = data.dropFirst(2)
    } else if data.starts(with: [0xFE, 0xFF]) {
      bom = .utf16BE
      body = data.dropFirst(2)
    } else {
      bom = .none
      body = data
    }

    let rawText: String
    let charsetName: String
    if let overrideEnc = EditorEncoding.parse(overrideCharset) {
      let decoded =
        String(data: body, encoding: overrideEnc.stringEncoding)
        ?? String(decoding: body, as: UTF8.self)
      rawText = decoded
      charsetName = overrideEnc.rawValue
    } else {
      let (decoded, enc) = decode(data)
      rawText = decoded
      charsetName = EditorEncoding.from(enc).rawValue
    }

    let eol: EditorLineEnding = rawText.contains("\r\n") ? .crlf : .lf
    let normalized =
      rawText
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    return DecodedTextResult(text: normalized, charset: charsetName, bom: bom, eol: eol)
  }

  public static func encode(
    text: String,
    charset: String,
    eol: EditorLineEnding,
    bom: TextBomKind
  ) throws -> Data {
    let normalized =
      text
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    let formatted =
      eol == .crlf
      ? normalized.replacingOccurrences(of: "\n", with: "\r\n")
      : normalized
    let encoding = EditorEncoding.parse(charset) ?? .utf8
    guard let encoded = formatted.data(using: encoding.stringEncoding, allowLossyConversion: true)
    else {
      throw VfsError.io("Unable to encode text with charset \(charset)")
    }
    var out = Data()
    if !bom.bytes.isEmpty {
      out.append(contentsOf: bom.bytes)
    }
    out.append(encoded)
    return out
  }

  public static func looksLikeText(_ url: URL) -> Bool {
    guard let h = try? FileHandle(forReadingFrom: url) else { return false }
    defer { try? h.close() }
    guard let d = try? h.read(upToCount: 4096), !d.isEmpty else { return false }
    let control = d.filter { $0 < 0x09 || ($0 > 0x0D && $0 < 0x20) }.count
    return !d.contains(0) && control * 50 < d.count
  }
}
