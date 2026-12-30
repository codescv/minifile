import AVFoundation
import Foundation
import PDFKit
import Photos
import UIKit

/// Canonical cross-platform VFS path encoder/decoder (§2.2):
/// - Local Primary: `file:///` or `file:///Received/photo.jpg`
/// - iOS External:  `ext:<mountId>/docs/a.txt`
/// - FTP Bookmark:  `ftp://<serverId>/media/a.mp4`
/// - Google Drive:  `gdrive://<serverId>/Report.pdf`
/// - iCloud:        `icloud://<serverId>/iCloud Drive/note.txt`
/// - PhotoKit Item: `ph:<localIdentifier>`
public enum MiniFileCanonicalPath: Equatable, Sendable {
  case vfs(fsId: String, path: String)
  case photoAsset(localIdentifier: String)

  public static func format(fsId: String, path: String) -> String {
    let norm = VfsPath.normalize(path)
    if fsId == "local" {
      return "file://" + norm
    }
    if fsId.hasPrefix("ext:") {
      return fsId + norm
    }
    if fsId.hasPrefix("ftp:") {
      return "ftp://" + String(fsId.dropFirst("ftp:".count)) + norm
    }
    if fsId.hasPrefix("gdrive:") {
      return "gdrive://" + String(fsId.dropFirst("gdrive:".count)) + norm
    }
    if fsId.hasPrefix("icloud:") {
      return "icloud://" + String(fsId.dropFirst("icloud:".count)) + norm
    }
    return "file://" + norm
  }

  public static func formatPhotoAsset(_ localIdentifier: String) -> String {
    "ph:" + localIdentifier
  }

  public static func parse(_ raw: String, localRootURL: URL? = nil) -> MiniFileCanonicalPath? {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !s.isEmpty else { return nil }
    if s.hasPrefix("ph:") {
      let id = String(s.dropFirst(3))
      return id.isEmpty ? nil : .photoAsset(localIdentifier: id)
    }
    if s.hasPrefix("ext:") {
      let rest = String(s.dropFirst(4))
      if let slash = rest.firstIndex(of: "/") {
        let mountId = String(rest[..<slash])
        guard !mountId.isEmpty else { return nil }
        return .vfs(fsId: "ext:\(mountId)", path: VfsPath.normalize(String(rest[slash...])))
      }
      return rest.isEmpty ? nil : .vfs(fsId: "ext:\(rest)", path: "/")
    }
    for (prefix, fsPrefix) in [
      ("ftp://", "ftp:"), ("gdrive://", "gdrive:"), ("icloud://", "icloud:"),
    ] {
      if s.hasPrefix(prefix) {
        let rest = String(s.dropFirst(prefix.count))
        if let slash = rest.firstIndex(of: "/") {
          let serverId = String(rest[..<slash])
          guard !serverId.isEmpty else { return nil }
          return .vfs(fsId: fsPrefix + serverId, path: VfsPath.normalize(String(rest[slash...])))
        }
        return rest.isEmpty ? nil : .vfs(fsId: fsPrefix + rest, path: "/")
      }
    }
    if s.hasPrefix("file://") {
      var tail = String(s.dropFirst("file://".count))
      if tail.isEmpty { return .vfs(fsId: "local", path: "/") }
      if !tail.hasPrefix("/") { tail = "/" + tail }
      // If caller passed a raw sandbox path inside localRootURL, rebase to virtual path.
      if let localRootURL {
        let rootPath = localRootURL.standardizedFileURL.path
        let rootReal = localRootURL.standardizedFileURL.resolvingSymlinksInPath().path
        for base in [rootPath, rootReal] {
          let cleanBase = base.hasSuffix("/") ? String(base.dropLast()) : base
          if tail == cleanBase {
            return .vfs(fsId: "local", path: "/")
          }
          if tail.hasPrefix(cleanBase + "/") {
            let rel = String(tail.dropFirst(cleanBase.count))
            return .vfs(fsId: "local", path: VfsPath.normalize(rel))
          }
        }
      }
      return .vfs(fsId: "local", path: VfsPath.normalize(tail))
    }
    if s.hasPrefix("/") {
      return .vfs(fsId: "local", path: VfsPath.normalize(s))
    }
    return nil
  }
}

/// Active PDFKit document session bound to an opaque random `sessionId`.
public final class PdfRenderSession: @unchecked Sendable {
  public let sessionId: String
  public let document: PDFDocument
  public let tempFileURL: URL?
  public let canonicalPath: String
  private let lock = NSLock()

  public init(
    sessionId: String, document: PDFDocument, canonicalPath: String, tempFileURL: URL? = nil
  ) {
    self.sessionId = sessionId
    self.document = document
    self.canonicalPath = canonicalPath
    self.tempFileURL = tempFileURL
  }

  public var pageCount: Int { lock.withLock { document.pageCount } }

  public func pageMetrics() -> [(index: Int, widthPt: Double, heightPt: Double)] {
    lock.withLock {
      var out: [(Int, Double, Double)] = []
      let count = document.pageCount
      out.reserveCapacity(count)
      for idx in 0..<count {
        if let page = document.page(at: idx) {
          let bounds = page.bounds(for: .mediaBox)
          out.append((idx, Double(bounds.width), Double(bounds.height)))
        } else {
          out.append((idx, 612, 792))
        }
      }
      return out
    }
  }

  public func renderPage(index: Int, widthPx: Int) -> Data? {
    lock.withLock {
      guard index >= 0, index < document.pageCount, let page = document.page(at: index) else {
        return nil
      }
      return autoreleasepool {
        let box = page.bounds(for: .mediaBox)
        guard box.width > 0, box.height > 0 else { return nil }
        let clampedWidth = CGFloat(max(128, min(3072, widthPx)))
        let scale = clampedWidth / box.width
        let targetHeight = max(1, (box.height * scale).rounded())
        let size = CGSize(width: clampedWidth, height: targetHeight)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { ctx in
          UIColor.white.setFill()
          ctx.fill(CGRect(origin: .zero, size: size))
          ctx.cgContext.translateBy(x: 0, y: size.height)
          ctx.cgContext.scaleBy(x: scale, y: -scale)
          ctx.cgContext.translateBy(x: -box.origin.x, y: -box.origin.y)
          page.draw(with: .mediaBox, to: ctx.cgContext)
        }
        return image.jpegData(compressionQuality: 0.88)
      }
    }
  }

  public func search(query: String, maxMatches: Int = 200) -> [[String: Any]] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }
    return lock.withLock {
      let selections = document.findString(trimmed, withOptions: [.caseInsensitive])
      var results: [[String: Any]] = []
      for sel in selections.prefix(maxMatches) {
        guard let page = sel.pages.first else { continue }
        let pageIdx = document.index(for: page)
        guard pageIdx != NSNotFound else { continue }
        let box = page.bounds(for: .mediaBox)
        guard box.width > 0, box.height > 0 else { continue }
        let lineBounds = sel.selectionsByLine().map { $0.bounds(for: page) }
        let rects: [[String: Any]] = (lineBounds.isEmpty ? [sel.bounds(for: page)] : lineBounds)
          .map { r in
            // Convert PDF bottom-left coordinates into top-left PDF points matching
            // `bridge-golden.json` and `PdfViewerScreen.tsx`.
            let x = max(0.0, min(Double(box.width), Double(r.origin.x - box.origin.x)))
            let y = max(0.0, min(Double(box.height), Double(box.maxY - r.maxY)))
            let w = max(0.0, min(Double(box.width) - x, Double(r.width)))
            let h = max(0.0, min(Double(box.height) - y, Double(r.height)))
            return [
              "x": x,
              "y": y,
              "w": w,
              "h": h,
            ]
          }
        let snippet = sel.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? trimmed
        results.append([
          "pageIndex": pageIdx,
          "snippet": snippet,
          "rects": rects,
        ])
      }
      return results
    }
  }

  deinit {
    if let tempFileURL { try? FileManager.default.removeItem(at: tempFileURL) }
  }
}

/// Canonical allowed-root file access jail and scratch-directory confinement guard (P1-23).
///
/// Restricts local file reads, VFS operations, and peer transfers strictly to:
/// - App `Documents/` (`appModel.localFS.rootURL`)
/// - Mounted security-scoped external folders
/// - Staged outbox sessions inside `Caches/MiniFilePhotosOutbox/`
///
/// Explicitly blocks `Application Support`, `Library`, `Preferences`, `VibeOta`, symlinks escaping
/// an allowed root, and any ancestor container directory containing private app data.
public enum MiniFileFileAccessGuard {
  public static func defaultPrivateDirectories() -> [URL] {
    let fm = FileManager.default
    var dirs: [URL] = []
    if let lib = fm.urls(for: .libraryDirectory, in: .userDomainMask).first {
      dirs.append(lib)
    }
    if let appSup = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
      dirs.append(appSup)
    }
    if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
      dirs.append(caches)
    }
    return dirs
  }

  @MainActor
  public static func allowedLocalRoots(appModel: AppModel) -> [URL] {
    var roots: [URL] = [
      appModel.localFS.rootURL,
      PhotoAssetExporter.defaultOutboxBaseURL(),
    ]
    roots.append(contentsOf: appModel.cachedExternalMountRoots)
    return roots
  }

  private static func canonical(_ url: URL) -> String {
    let std = url.standardizedFileURL
    let fm = FileManager.default
    var probe = std
    var suffix: [String] = []
    var symlinkHops = 0
    while !fm.fileExists(atPath: probe.path) && probe.path != "/" {
      if let dest = try? fm.destinationOfSymbolicLink(atPath: probe.path) {
        guard symlinkHops < 32 else { return "" }
        symlinkHops += 1
        let parentResolved = probe.deletingLastPathComponent().resolvingSymlinksInPath()
        let target =
          dest.hasPrefix("/")
          ? URL(fileURLWithPath: dest)
          : parentResolved.appendingPathComponent(dest)
        probe = target.standardizedFileURL
        continue
      }
      suffix.append(probe.lastPathComponent)
      let next = probe.deletingLastPathComponent()
      if next.path == probe.path { break }
      probe = next
    }
    if !fm.fileExists(atPath: probe.path),
      (try? fm.destinationOfSymbolicLink(atPath: probe.path)) != nil
    {
      return ""
    }
    var resolved = probe.resolvingSymlinksInPath()
    for comp in suffix.reversed() {
      resolved.appendPathComponent(comp)
    }
    let p = resolved.standardizedFileURL.path
    if p.count > 1 && p.hasSuffix("/") { return String(p.dropLast()) }
    return p
  }

  private static func isSameOrDescendant(_ path: String, of root: String) -> Bool {
    guard !path.isEmpty, !root.isEmpty else { return false }
    let p = path.lowercased()
    let r = root.lowercased()
    if p == r { return true }
    let prefix = r == "/" ? "/" : r + "/"
    return p.hasPrefix(prefix)
  }

  private static func extractRawFileTail(_ rawPath: String) -> String? {
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if trimmed.hasPrefix("file://") {
      var tail = String(trimmed.dropFirst("file://".count))
      if tail.lowercased().hasPrefix("localhost/") {
        tail = String(tail.dropFirst("localhost".count))
      } else if tail.lowercased() == "localhost" {
        return ""
      }
      return tail
    }
    if trimmed.hasPrefix("/") {
      return trimmed
    }
    return nil
  }

  /// Resolves a staged `file://` URL strictly inside `Caches/MiniFilePhotosOutbox/<session>/`.
  @MainActor
  public static func resolveOutboxFileURL(_ rawPath: String, appModel: AppModel) -> URL? {
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix("file://"), let rawTail = extractRawFileTail(trimmed),
      rawTail.hasPrefix("/"), !rawTail.allSatisfy({ $0 == "/" })
    else { return nil }
    let candidateURL = URL(fileURLWithPath: rawTail)
    let candReal = canonical(candidateURL)
    let outboxReal = canonical(PhotoAssetExporter.defaultOutboxBaseURL())
    guard !candReal.isEmpty, !outboxReal.isEmpty,
      candReal.lowercased() != outboxReal.lowercased(),
      isSameOrDescendant(candReal, of: outboxReal),
      isAllowedLocalFile(candidateURL, appModel: appModel),
      FileManager.default.fileExists(atPath: candReal)
    else { return nil }
    return URL(fileURLWithPath: candReal)
  }

  /// Fail-closed check ensuring a resolved VFS target stays strictly inside allowed local roots.
  @MainActor
  public static func validateResolvedVfs(
    _ fs: VirtualFileSystem, path: String, appModel: AppModel
  ) -> Bool {
    if let localFS = fs as? LocalFileSystem {
      guard let localURL = localFS.localURL(for: path) else { return false }
      return isAllowedLocalFile(
        localURL, allowedRoots: [localFS.rootURL], privateDirs: defaultPrivateDirectories())
    }
    if let localURL = fs.localURL(for: path) {
      return isAllowedLocalFile(localURL, appModel: appModel)
    }
    return true
  }

  /// Determines whether a `file://` (or bare `/`) path passed across the Capacitor bridge is an
  /// unauthorized raw filesystem path targeting the app sandbox container or private app data
  /// (outside allowed roots), rather than a canonical virtual path under `On My iPhone` (`localFS`).
  ///
  /// - Canonical local root (`file:///`, `file://`, `/`) always targets `localFS.rootURL`
  ///   (`Documents/`), never the real POSIX root `/`.
  /// - Virtual user paths whose names happen to match OS root directories (e.g. `file:///Library`,
  ///   `file:///Library/Caches`, `file:///tmp`, `file:///var`, `file:///System`) resolve strictly
  ///   inside `Documents/` via `LocalFileSystem` and are NOT falsely rejected.
  @MainActor
  public static func isDisallowedRawFilePath(_ rawPath: String, appModel: AppModel) -> Bool {
    guard let rawTail = extractRawFileTail(rawPath) else { return false }
    if rawTail.isEmpty || rawTail.allSatisfy({ $0 == "/" }) { return false }
    guard rawTail.hasPrefix("/") else { return false }
    return isDisallowedRawFilePath(
      rawPath,
      localRootURL: appModel.localFS.rootURL,
      allowedRoots: allowedLocalRoots(appModel: appModel),
      privateDirs: defaultPrivateDirectories())
  }

  public static func isDisallowedRawFilePath(
    _ rawPath: String,
    localRootURL: URL,
    allowedRoots: [URL],
    privateDirs: [URL]? = nil
  ) -> Bool {
    guard let rawTail = extractRawFileTail(rawPath) else { return false }
    if rawTail.isEmpty || rawTail.allSatisfy({ $0 == "/" }) {
      return false
    }
    guard rawTail.hasPrefix("/") else { return false }

    let candURL = URL(fileURLWithPath: rawTail)
    let candReal = canonical(candURL)
    guard !candReal.isEmpty else { return true }

    // Raw paths already inside an allowed root (Documents/, mounted external folder, or
    // Caches/MiniFilePhotosOutbox/<session>/...) are permitted.
    if isAllowedLocalFile(candURL, allowedRoots: allowedRoots, privateDirs: privateDirs) {
      return false
    }

    // 1. Reject raw paths inside the app sandbox container (or a test Documents container) that
    //    fall outside allowed roots (e.g. `<Container>`, `<Container>/Library/...`,
    //    `<Container>/tmp/...`).
    let resolvedPriv = (privateDirs ?? defaultPrivateDirectories()).map(canonical)
      .filter { !$0.isEmpty }
    let tmpReal = canonical(FileManager.default.temporaryDirectory)
    let tmpLower = tmpReal.lowercased()
    var containerRoots = Set<String>()
    for p in resolvedPriv {
      let url = URL(fileURLWithPath: p)
      if url.lastPathComponent.lowercased() == "library" {
        let parent = canonical(url.deletingLastPathComponent())
        if !parent.isEmpty, parent != "/", parent.lowercased() != tmpLower {
          containerRoots.insert(parent)
        }
      }
    }
    let localReal = canonical(localRootURL)
    if !localReal.isEmpty {
      let localRealURL = URL(fileURLWithPath: localReal)
      if localRealURL.lastPathComponent.lowercased() == "documents" {
        let docsParent = canonical(localRealURL.deletingLastPathComponent())
        if !docsParent.isEmpty, docsParent != "/", docsParent.lowercased() != tmpLower {
          containerRoots.insert(docsParent)
        }
      }
    }
    for container in containerRoots {
      if isSameOrDescendant(candReal, of: container) {
        return true
      }
    }

    // 2. Reject raw paths inside any private directory (Library, Application Support, Caches).
    for p in resolvedPriv {
      if isSameOrDescendant(candReal, of: p) {
        return true
      }
    }

    // 3. Reject synthetic Apple app-container private paths and always-blocked bridge/OTA names,
    //    WITHOUT blocking legitimate user virtual subfolders like `file:///Library/Caches` or
    //    `file:///Library/Preferences` inside `Documents/`.
    let lower = candReal.lowercased()
    let comps = lower.split(separator: "/").map(String.init)
    if comps.last == "native-bridge.js" || comps.contains("vibeota") || comps.contains("vibe_ota") {
      return true
    }
    let looksLikeAppleContainer =
      lower.contains("/containers/data/application/")
      || lower.contains("/var/mobile/containers/")
      || lower.contains("/coresimulator/devices/")
    if looksLikeAppleContainer && CapacitorPathGuard.isBlockedPrivatePath(candReal) {
      return true
    }

    return false
  }

  public static func isAllowedLocalFile(
    _ url: URL,
    allowedRoots: [URL],
    privateDirs: [URL]? = nil
  ) -> Bool {
    let candReal = canonical(url)
    guard !candReal.isEmpty, !CapacitorPathGuard.isBlockedPrivatePath(candReal) else {
      return false
    }
    let canonicalRoots = allowedRoots.map(canonical)
    let priv = (privateDirs ?? defaultPrivateDirectories()).map(canonical)
    for p in priv {
      // Reject if candidate IS a private dir OR is an ancestor of a private dir (e.g. app
      // container root, Library, Caches).
      if isSameOrDescendant(p, of: candReal) {
        return false
      }
      // Reject if candidate is INSIDE a private dir unless it is strictly inside an explicit
      // allowed root nested beneath that private dir (e.g. Caches/MiniFilePhotosOutbox/<session>/).
      if isSameOrDescendant(candReal, of: p) {
        let inNestedAllowedRoot = canonicalRoots.contains { root in
          !root.isEmpty && root.lowercased() != p.lowercased()
            && isSameOrDescendant(root, of: p)
            && candReal.lowercased() != root.lowercased()
            && isSameOrDescendant(candReal, of: root)
        }
        if !inNestedAllowedRoot { return false }
      }
    }
    return canonicalRoots.contains { root in
      isSameOrDescendant(candReal, of: root)
    }
  }

  @MainActor
  public static func isAllowedLocalFile(_ url: URL, appModel: AppModel) -> Bool {
    isAllowedLocalFile(url, allowedRoots: allowedLocalRoots(appModel: appModel))
  }

  /// Validates that `url` is a real (non-symlink) strict child directory inside `outboxBaseURL`
  /// (`Caches/MiniFilePhotosOutbox/<session>/`) before allowing cleanup retention.
  public static func validateScratchDirectoryForCleanup(
    _ url: URL,
    outboxBaseURL: URL = PhotoAssetExporter.defaultOutboxBaseURL()
  ) -> URL? {
    let standardized = url.standardizedFileURL
    if let attrs = try? FileManager.default.attributesOfItem(atPath: standardized.path),
      let type = attrs[.type] as? FileAttributeType, type == .typeSymbolicLink
    {
      return nil
    }
    let baseReal = canonical(outboxBaseURL)
    let candReal = canonical(standardized)
    guard !baseReal.isEmpty, !candReal.isEmpty,
      candReal.lowercased() != baseReal.lowercased(),
      isSameOrDescendant(candReal, of: baseReal)
    else {
      return nil
    }
    return URL(fileURLWithPath: candReal, isDirectory: true)
  }
}

/// Resolved media backing ready for 64-bit `Int64` streaming on `CapacitorSchemeHandler.ioQueue`.
public enum ResolvedStreamMedia: @unchecked Sendable {
  case localFile(url: URL, mimeType: String, size: Int64)
  case remoteRequest(request: URLRequest, mimeType: String, size: Int64?)
}

/// Resolves AES-256-GCM sealed `/_minifile_stream_/` tokens to jailed files, PhotoKit assets,
/// iCloud CDN proxies, PDF page renders, and large text streams.
public final class MiniFileStreamResolver: @unchecked Sendable {
  public let tokens: MiniFileStreamToken
  private weak var appModel: AppModel?
  private let localDocumentsURL: URL

  private let pdfLock = NSLock()
  private var pdfSessions: [String: PdfRenderSession] = [:]
  private var pdfOrder: [String] = []
  private static let maxPdfSessions = 8

  public init(
    appModel: AppModel?,
    tokens: MiniFileStreamToken = MiniFileStreamToken(),
    localDocumentsURL: URL? = nil
  ) {
    self.appModel = appModel
    self.tokens = tokens
    if let localDocumentsURL {
      self.localDocumentsURL = localDocumentsURL.standardizedFileURL
    } else {
      self.localDocumentsURL =
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
        .standardizedFileURL ?? FileManager.default.temporaryDirectory
    }
  }

  public func mintToken(kind: StreamTokenKind, canonicalPath: String, mtimeMs: Int64 = 0) -> String?
  {
    tokens.seal(kind: kind, path: canonicalPath, mtimeMs: mtimeMs)
  }

  // MARK: - PDF Session Registry

  public func registerPdfSession(
    document: PDFDocument, canonicalPath: String, tempFileURL: URL? = nil
  ) -> PdfRenderSession {
    var bytes = [UInt8](repeating: 0, count: 16)
    _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    let sessionId = "pdf_" + MiniFileStreamToken.base64URLEncode(Data(bytes))
    let session = PdfRenderSession(
      sessionId: sessionId, document: document, canonicalPath: canonicalPath,
      tempFileURL: tempFileURL)
    pdfLock.withLock {
      pdfSessions[sessionId] = session
      pdfOrder.removeAll { $0 == sessionId }
      pdfOrder.append(sessionId)
      while pdfOrder.count > Self.maxPdfSessions {
        let evicted = pdfOrder.removeFirst()
        pdfSessions.removeValue(forKey: evicted)
      }
    }
    return session
  }

  public func pdfSession(_ sessionId: String) -> PdfRenderSession? {
    pdfLock.withLock { pdfSessions[sessionId] }
  }

  public func closePdfSession(_ sessionId: String) {
    pdfLock.withLock {
      pdfSessions.removeValue(forKey: sessionId)
      pdfOrder.removeAll { $0 == sessionId }
    }
  }

  // MARK: - Probe 5 GiB Sparse File (Hosted FoM Test / Spike Only)

  public func resolveProbe5gURL() -> URL? {
    let fm = FileManager.default
    let candidate = localDocumentsURL.appendingPathComponent("minifile_spike_sparse.bin")
    guard fm.fileExists(atPath: candidate.path) else { return nil }
    // Reject symlinks and verify canonical containment strictly inside Documents/.
    if let attrs = try? fm.attributesOfItem(atPath: candidate.path),
      let type = attrs[.type] as? FileAttributeType, type == .typeSymbolicLink
    {
      return nil
    }
    let rootReal = localDocumentsURL.resolvingSymlinksInPath().path
    let candReal = candidate.resolvingSymlinksInPath().path
    let prefix = rootReal.hasSuffix("/") ? rootReal : rootReal + "/"
    guard candReal.hasPrefix(prefix), !CapacitorPathGuard.isBlockedPrivatePath(candReal) else {
      return nil
    }
    return candidate
  }

  // MARK: - VFS Backend Lookup

  private func resolveVfsItem(_ canonical: String) async -> (
    fs: VirtualFileSystem, path: String
  )? {
    guard let parsed = MiniFileCanonicalPath.parse(canonical, localRootURL: localDocumentsURL),
      case .vfs(let fsId, let path) = parsed
    else { return nil }
    return await MainActor.run { [weak appModel] in
      guard let fs = appModel?.fileSystem(fsId) else { return nil }
      return (fs, path)
    }
  }

  private func verifyJailedLocalURL(_ url: URL, inside fs: VirtualFileSystem) -> URL? {
    var allowedRoots: [URL] = [localDocumentsURL, PhotoAssetExporter.defaultOutboxBaseURL()]
    if let localFS = fs as? LocalFileSystem {
      allowedRoots = [localFS.rootURL]
    }
    guard MiniFileFileAccessGuard.isAllowedLocalFile(url, allowedRoots: allowedRoots) else {
      return nil
    }
    return url
  }

  // MARK: - Thumbnails

  public func resolveThumbnailData(token: String, px: Int) async -> (data: Data, mime: String)? {
    guard let payload = tokens.unseal(token, expectedKind: .thumb) else { return nil }
    guard let parsed = MiniFileCanonicalPath.parse(payload.p, localRootURL: localDocumentsURL)
    else { return nil }

    switch parsed {
    case .photoAsset(let assetId):
      return await fetchPhotoKitThumbnail(localIdentifier: assetId, px: px)

    case .vfs(let fsId, let path):
      let fs = await MainActor.run { [weak appModel] in appModel?.fileSystem(fsId) }
      guard let fs else { return nil }
      if let icloud = fs as? ICloudThumbnailProviding,
        let data = await icloud.thumbnailData(for: path, maxPixelSize: px)
      {
        return (data, "image/jpeg")
      }
      if let rawURL = fs.localURL(for: path), let url = verifyJailedLocalURL(rawURL, inside: fs) {
        let kind = FileKind.classify(name: url.lastPathComponent, isDirectory: false)
        if kind == .video {
          if let img = await ThumbnailPipeline.videoThumbnail(at: url, maxPixelSize: px),
            let jpeg = img.jpegData(compressionQuality: 0.78)
          {
            return (jpeg, "image/jpeg")
          }
          return nil
        }
        if let img = ThumbnailPipeline.downsampleImage(at: url, maxPixelSize: px),
          let jpeg = img.jpegData(compressionQuality: 0.8)
        {
          return (jpeg, "image/jpeg")
        }
      }
      return nil
    }
  }

  private func fetchPhotoKitThumbnail(localIdentifier: String, px: Int) async -> (Data, String)? {
    let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
    guard let asset = fetched.firstObject else { return nil }
    let targetSize = CGSize(width: px, height: px)
    return await withCheckedContinuation { cont in
      var resumed = false
      let opts = PHImageRequestOptions()
      opts.deliveryMode = .highQualityFormat
      opts.resizeMode = .fast
      opts.isNetworkAccessAllowed = false
      opts.isSynchronous = false
      PHImageManager.default().requestImage(
        for: asset, targetSize: targetSize, contentMode: .aspectFill, options: opts
      ) { image, info in
        let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
        if degraded { return }
        guard !resumed else { return }
        resumed = true
        if let jpeg = image?.jpegData(compressionQuality: 0.8) {
          cont.resume(returning: (jpeg, "image/jpeg"))
        } else {
          cont.resume(returning: nil)
        }
      }
    }
  }

  // MARK: - Full Screen Images

  public func resolveImageData(token: String, maxPx: Int, useOriginal: Bool = false) async -> (
    data: Data, mime: String
  )? {
    guard let payload = tokens.unseal(token, expectedKind: .image) else { return nil }
    guard let parsed = MiniFileCanonicalPath.parse(payload.p, localRootURL: localDocumentsURL)
    else { return nil }

    switch parsed {
    case .photoAsset(let assetId):
      let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil)
      guard let asset = fetched.firstObject else { return nil }
      let img = try? await PhotoLibrarySource.shared.loadFullImage(
        for: asset, maxPixelSize: maxPx, allowNetwork: true,
        version: useOriginal ? .original : .current, onProgress: { _ in })
      guard let jpeg = img?.jpegData(compressionQuality: 0.9) else { return nil }
      return (jpeg, "image/jpeg")

    case .vfs(let fsId, let path):
      let fs = await MainActor.run { [weak appModel] in appModel?.fileSystem(fsId) }
      guard let fs else { return nil }
      let fileURL: URL
      if fs is LocalFileSystem {
        guard let rawURL = fs.localURL(for: path), let jailed = verifyJailedLocalURL(rawURL, inside: fs)
        else { return nil }
        fileURL = jailed
      } else if let rawURL = fs.localURL(for: path) {
        guard let jailed = verifyJailedLocalURL(rawURL, inside: fs) else { return nil }
        fileURL = jailed
      } else {
        guard let materialized = try? await AppModel.materialize(VfsItem(fs: fs, path: path)) else {
          return nil
        }
        fileURL = materialized
      }
      return autoreleasepool {
        guard let img = ThumbnailPipeline.downsampleImage(at: fileURL, maxPixelSize: maxPx),
          let jpeg = img.jpegData(compressionQuality: 0.9)
        else { return nil }
        return (jpeg, "image/jpeg")
      }
    }
  }

  // MARK: - Media Streams (64-bit Range)

  public func resolveMedia(token: String) async -> ResolvedStreamMedia? {
    guard let payload = tokens.unseal(token, expectedKind: .media) else { return nil }
    guard let parsed = MiniFileCanonicalPath.parse(payload.p, localRootURL: localDocumentsURL)
    else { return nil }

    switch parsed {
    case .photoAsset(let assetId):
      let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil)
      guard let asset = fetched.firstObject else { return nil }
      if asset.mediaType == .video {
        if let avAsset = try? await PhotoLibrarySource.shared.loadAVAsset(
          for: asset, allowNetwork: true),
          let urlAsset = avAsset as? AVURLAsset
        {
          let url = urlAsset.url
          let size =
            ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?
            .int64Value ?? 0
          return .localFile(
            url: url, mimeType: CapacitorMIME.type(forPath: url.path), size: size)
        }
        return nil
      }
      // Still image requested over /media/: export temp JPEG/original
      if let session = try? await PhotoAssetExporter.export(assets: [asset]),
        let url = session.urls.first
      {
        let size =
          ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?
          .int64Value ?? 0
        return .localFile(url: url, mimeType: CapacitorMIME.type(forPath: url.path), size: size)
      }
      return nil

    case .vfs(let fsId, let path):
      let fs = await MainActor.run { [weak appModel] in appModel?.fileSystem(fsId) }
      guard let fs else { return nil }
      if fs is LocalFileSystem {
        guard let rawURL = fs.localURL(for: path), let jailed = verifyJailedLocalURL(rawURL, inside: fs)
        else { return nil }
        let size =
          ((try? FileManager.default.attributesOfItem(atPath: jailed.path))?[.size] as? NSNumber)?
          .int64Value ?? 0
        return .localFile(
          url: jailed, mimeType: CapacitorMIME.type(forPath: jailed.path), size: size)
      }
      if let rawURL = fs.localURL(for: path) {
        guard let jailed = verifyJailedLocalURL(rawURL, inside: fs) else { return nil }
        let size =
          ((try? FileManager.default.attributesOfItem(atPath: jailed.path))?[.size] as? NSNumber)?
          .int64Value ?? 0
        return .localFile(
          url: jailed, mimeType: CapacitorMIME.type(forPath: jailed.path), size: size)
      }
      // Cookie-free iCloud CDN streaming URLRequest when available.
      if let icloud = fs as? ICloudThumbnailProviding,
        let req = try? await icloud.streamingMediaRequest(for: path)
      {
        let node = try? await fs.stat(path)
        let mime = node?.mimeType ?? CapacitorMIME.type(forPath: path)
        let size = (node?.size ?? -1) >= 0 ? node?.size : nil
        return .remoteRequest(request: req, mimeType: mime, size: size)
      }
      // Other remote VFS (FTP / Google Drive): materialize to cache for full Range seeking.
      guard let materialized = try? await AppModel.materialize(VfsItem(fs: fs, path: path)) else {
        return nil
      }
      let size =
        ((try? FileManager.default.attributesOfItem(atPath: materialized.path))?[.size]
          as? NSNumber)?.int64Value ?? 0
      return .localFile(
        url: materialized, mimeType: CapacitorMIME.type(forPath: materialized.path), size: size)
    }
  }

  // MARK: - Large Text Streams (>2 MiB..20 MiB)

  public func resolveTextData(
    token: String, charset: String?, maxBytes: Int?
  ) async -> Data? {
    guard let payload = tokens.unseal(token, expectedKind: .text) else { return nil }
    guard let (fs, path) = await resolveVfsItem(payload.p) else { return nil }
    let limit = max(1024, min(20 * 1024 * 1024, maxBytes ?? (20 * 1024 * 1024)))
    if fs is LocalFileSystem {
      guard let rawURL = fs.localURL(for: path), verifyJailedLocalURL(rawURL, inside: fs) != nil
      else { return nil }
    } else if let rawURL = fs.localURL(for: path), verifyJailedLocalURL(rawURL, inside: fs) == nil {
      return nil
    }
    guard let raw = try? await fs.readData(path, limit: limit) else { return nil }
    let decoded = TextCodec.decodeWithMetadata(raw, overrideCharset: charset)
    return Data(decoded.text.utf8)
  }
}
