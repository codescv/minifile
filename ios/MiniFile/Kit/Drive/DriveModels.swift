import Foundation

/// Google Drive REST v3 constants and wire models.
public enum DriveAPI {
  public static let apiBase = URL(string: "https://www.googleapis.com/drive/v3")!
  public static let uploadBase = URL(string: "https://www.googleapis.com/upload/drive/v3")!
  public static let tokenEndpoint = URL(string: "https://oauth2.googleapis.com/token")!
  public static let authEndpoint = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
  public static let revokeEndpoint = URL(string: "https://oauth2.googleapis.com/revoke")!
  public static let scope = "https://www.googleapis.com/auth/drive"

  public static let folderMime = "application/vnd.google-apps.folder"
  public static let shortcutMime = "application/vnd.google-apps.shortcut"
  public static let googleAppsPrefix = "application/vnd.google-apps."
  public static let fileFields =
    "id,name,mimeType,size,createdTime,modifiedTime,trashed,parents,capabilities/canEdit,shortcutDetails"
  public static let listFields = "nextPageToken,files(\(fileFields))"
  /// U+2215 DIVISION SLASH replaces `/` in Drive names so they stay single path segments.
  public static let divisionSlash: Character = "\u{2215}"

  /// Escapes a literal for a `q=` filter (backslash first, then single quote).
  public static func escapeQueryLiteral(_ value: String) -> String {
    value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
  }

  /// RFC 3986 unreserved-only percent encoding for query values.
  public static func encode(_ value: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
  }

  static func url(_ base: URL, _ segments: [String], _ query: [(String, String)]) -> URL {
    var s = base.absoluteString
    for seg in segments { s += "/" + encode(seg) }
    if !query.isEmpty {
      s += "?" + query.map { "\(encode($0.0))=\(encode($0.1))" }.joined(separator: "&")
    }
    return URL(string: s)!
  }

  /// `GET files?q='<parent>' in parents and trashed=false&fields=…&pageSize=…&pageToken=…`
  public static func listURL(parentId: String, pageToken: String?, pageSize: Int = 1000) -> URL {
    var q: [(String, String)] = [
      ("q", "'\(escapeQueryLiteral(parentId))' in parents and trashed=false"),
      ("fields", listFields),
      ("pageSize", String(pageSize)),
      ("orderBy", "folder,name_natural"),
      ("supportsAllDrives", "true"),
      ("includeItemsFromAllDrives", "true"),
    ]
    if let t = pageToken { q.append(("pageToken", t)) }
    return url(apiBase, ["files"], q)
  }

  /// Full-text/name search across My Drive.
  public static func searchURL(query: String, pageToken: String?, pageSize: Int = 100) -> URL {
    let lit = escapeQueryLiteral(query)
    var q: [(String, String)] = [
      ("q", "name contains '\(lit)' and trashed=false"),
      ("fields", listFields),
      ("pageSize", String(pageSize)),
      ("supportsAllDrives", "true"),
      ("includeItemsFromAllDrives", "true"),
    ]
    if let t = pageToken { q.append(("pageToken", t)) }
    return url(apiBase, ["files"], q)
  }

  /// Child-by-name lookup used for path resolution.
  public static func childByNameURL(parentId: String, name: String) -> URL {
    url(
      apiBase, ["files"],
      [
        (
          "q",
          "'\(escapeQueryLiteral(parentId))' in parents and name = '\(escapeQueryLiteral(name))' and trashed=false"
        ),
        ("fields", listFields),
        ("pageSize", "10"),
        ("supportsAllDrives", "true"),
        ("includeItemsFromAllDrives", "true"),
      ])
  }

  public static func fileURL(id: String) -> URL {
    url(apiBase, ["files", id], [("fields", fileFields), ("supportsAllDrives", "true")])
  }

  public static func mediaURL(id: String) -> URL {
    url(apiBase, ["files", id], [("alt", "media"), ("supportsAllDrives", "true")])
  }

  public static func exportURL(id: String, mimeType: String) -> URL {
    url(apiBase, ["files", id, "export"], [("mimeType", mimeType)])
  }

  public static func createURL() -> URL {
    url(apiBase, ["files"], [("fields", fileFields), ("supportsAllDrives", "true")])
  }

  /// PATCH metadata (rename / move with addParents/removeParents / trash).
  public static func updateURL(id: String, addParents: String? = nil, removeParents: String? = nil)
    -> URL
  {
    var q: [(String, String)] = [("fields", fileFields), ("supportsAllDrives", "true")]
    if let a = addParents { q.append(("addParents", a)) }
    if let r = removeParents { q.append(("removeParents", r)) }
    return url(apiBase, ["files", id], q)
  }

  public static func copyURL(id: String) -> URL {
    url(apiBase, ["files", id, "copy"], [("fields", fileFields), ("supportsAllDrives", "true")])
  }

  /// Resumable upload session start (`POST` new / `PATCH` existing).
  public static func resumableUploadURL(existingId: String? = nil) -> URL {
    var segs = ["files"]
    if let id = existingId { segs.append(id) }
    return url(
      uploadBase, segs,
      [("uploadType", "resumable"), ("fields", fileFields), ("supportsAllDrives", "true")])
  }

  public static func aboutURL() -> URL {
    url(apiBase, ["about"], [("fields", "user(displayName,emailAddress),storageQuota")])
  }

  /// Export targets for Workspace documents.
  public enum ExportFormat: String, CaseIterable, Sendable {
    case pdf, markdown, docx, xlsx, pptx, plainText, csv, png

    public var mimeType: String {
      switch self {
      case .pdf: return "application/pdf"
      case .markdown: return "text/markdown"
      case .docx: return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
      case .xlsx: return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
      case .pptx:
        return "application/vnd.openxmlformats-officedocument.presentationml.presentation"
      case .plainText: return "text/plain"
      case .csv: return "text/csv"
      case .png: return "image/png"
      }
    }

    public var fileExtension: String {
      switch self {
      case .pdf: return "pdf"
      case .markdown: return "md"
      case .docx: return "docx"
      case .xlsx: return "xlsx"
      case .pptx: return "pptx"
      case .plainText: return "txt"
      case .csv: return "csv"
      case .png: return "png"
      }
    }

    public var label: String {
      switch self {
      case .pdf: return "PDF"
      case .markdown: return "Markdown"
      case .docx: return "Word (.docx)"
      case .xlsx: return "Excel (.xlsx)"
      case .pptx: return "PowerPoint (.pptx)"
      case .plainText: return L10n.tr(.driveExportPlainText)
      case .csv: return "CSV"
      case .png: return "PNG"
      }
    }
  }

  /// Workspace document MIME -> (label, supported export formats; first = default).
  public static let workspaceExports: [String: (label: String, formats: [ExportFormat])] = [
    "application/vnd.google-apps.document": ("Google Doc", [.pdf, .markdown, .docx, .plainText]),
    "application/vnd.google-apps.spreadsheet": ("Google Sheet", [.pdf, .xlsx, .csv]),
    "application/vnd.google-apps.presentation": ("Google Slides", [.pdf, .pptx, .plainText]),
    "application/vnd.google-apps.drawing": ("Google Drawing", [.pdf, .png]),
  ]
}

/// Parsed Drive file resource.
public struct DriveFile: Sendable, Equatable {
  public var id: String
  public var name: String
  public var mimeType: String
  /// Byte size; `-1` when unknown (exported Workspace docs, file shortcuts).
  public var size: Int64
  public var modified: Date?
  public var created: Date?
  public var parents: [String]
  public var canEdit: Bool
  public var trashed: Bool
  public var shortcutTargetId: String?
  public var shortcutTargetMimeType: String?

  public var isShortcut: Bool { mimeType == DriveAPI.shortcutMime }
  public var isFolder: Bool {
    mimeType == DriveAPI.folderMime
      || (isShortcut && shortcutTargetMimeType == DriveAPI.folderMime)
  }
  public var isWorkspaceDoc: Bool {
    let m = isShortcut ? (shortcutTargetMimeType ?? "") : mimeType
    return DriveAPI.workspaceExports[m] != nil
  }
  public var isUnsupportedGoogleApp: Bool {
    !isFolder && !isShortcut && !isWorkspaceDoc && mimeType.hasPrefix(DriveAPI.googleAppsPrefix)
  }
  /// The id to read content / list children from (shortcuts resolve to their target).
  public var contentId: String { shortcutTargetId ?? id }
  public var effectiveMimeType: String {
    isShortcut ? (shortcutTargetMimeType ?? mimeType) : mimeType
  }

  /// Single-segment VFS name: control chars stripped, `/` -> `∕`, Workspace docs get the
  /// default export extension so viewers and cross-VFS copies behave like real files.
  public var displayName: String {
    var cleaned = String(
      name.unicodeScalars.compactMap { s -> Character? in
        if s.value < 0x20 || s.value == 0x7F { return nil }
        return s == "/" ? DriveAPI.divisionSlash : Character(s)
      })
    if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
      cleaned = "(unnamed \(id.prefix(8)))"
    }
    if isWorkspaceDoc, let fmt = DriveAPI.workspaceExports[effectiveMimeType]?.formats.first {
      let ext = "." + fmt.fileExtension
      if !cleaned.lowercased().hasSuffix(ext) { cleaned += ext }
    }
    return cleaned
  }

  public init?(json: [String: Any]) {
    guard let id = json["id"] as? String, !id.isEmpty else { return nil }
    self.id = id
    name = json["name"] as? String ?? ""
    mimeType = json["mimeType"] as? String ?? "application/octet-stream"
    if let s = json["size"] as? String {
      size = Int64(s) ?? 0
    } else if let n = json["size"] as? NSNumber {
      size = n.int64Value
    } else {
      size = 0
    }
    modified = DriveFile.parseDate(json["modifiedTime"] as? String)
    created = DriveFile.parseDate(json["createdTime"] as? String)
    parents = json["parents"] as? [String] ?? []
    canEdit = (json["capabilities"] as? [String: Any])?["canEdit"] as? Bool ?? true
    trashed = json["trashed"] as? Bool ?? false
    let sc = json["shortcutDetails"] as? [String: Any]
    shortcutTargetId = (sc?["targetId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    shortcutTargetMimeType = sc?["targetMimeType"] as? String
    if isFolder || isUnsupportedGoogleApp || size < 0 { size = 0 }
    // Exported Workspace docs and file shortcuts have no known byte length until fetched.
    if isWorkspaceDoc || (isShortcut && !isFolder) { size = -1 }
  }

  static func parseDate(_ raw: String?) -> Date? {
    guard let raw = raw, !raw.isEmpty else { return nil }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: raw) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: raw)
  }

  public static func formatDate(_ date: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.string(from: date)
  }
}

public struct DriveFileList: Sendable {
  public var files: [DriveFile]
  public var nextPageToken: String?

  public init(files: [DriveFile], nextPageToken: String?) {
    self.files = files
    self.nextPageToken = nextPageToken
  }

  public init(data: Data) throws {
    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw DriveError.badResponse("list is not an object")
    }
    files = (obj["files"] as? [[String: Any]] ?? []).compactMap(DriveFile.init(json:)).filter {
      !$0.trashed
    }
    nextPageToken = (obj["nextPageToken"] as? String).flatMap { $0.isEmpty ? nil : $0 }
  }
}

public enum DriveError: Error, LocalizedError, Equatable {
  case notSignedIn
  case unauthorized
  case http(status: Int, reason: String?, message: String)
  case badResponse(String)
  case exportTooLarge

  public var errorDescription: String? {
    switch self {
    case .notSignedIn: return "Google Drive account is not signed in"
    case .unauthorized: return "Google Drive token expired or was revoked — sign in again"
    case .http(let status, _, let message): return "Google Drive error \(status): \(message)"
    case .badResponse(let m): return "Unexpected Google Drive response: \(m)"
    case .exportTooLarge: return "Google Doc is too large to export (10 MB limit)"
    }
  }

  /// Parses a Drive JSON error body `{error:{code,message,errors:[{reason}]}}`.
  public static func from(status: Int, body: Data) -> DriveError {
    var message = HTTPURLResponse.localizedString(forStatusCode: status)
    var reason: String?
    if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
      let err = obj["error"] as? [String: Any]
    {
      message = err["message"] as? String ?? message
      reason = (err["errors"] as? [[String: Any]])?.first?["reason"] as? String
    }
    if reason == "exportSizeLimitExceeded" { return .exportTooLarge }
    if status == 401 { return .unauthorized }
    return .http(status: status, reason: reason, message: message)
  }
}

/// Removes secrets from strings before logging.
public enum SecretRedactor {
  public static func redact(_ input: String) -> String {
    let pattern =
      #"(?i)(access_token|refresh_token|client_secret|code_verifier|Authorization)(\s*["']?\s*[=:]\s*["']?\s*)([^\s&",}']+)"#
    guard let re = try? NSRegularExpression(pattern: pattern) else { return input }
    let range = NSRange(input.startIndex..., in: input)
    return re.stringByReplacingMatches(
      in: input, range: range, withTemplate: "$1$2<redacted>")
  }
}
