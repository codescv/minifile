import CoreImage
import Foundation
import UIKit

/// Maps native Swift errors from all Kit engines into canonical `MiniFileErrorCode` + optional
/// structured `data` payloads (`err.code` & `err.data` in JS).
public enum BridgeErrorMapper {
  public static func map(
    _ error: Error, serverId: String? = nil
  ) -> CapacitorPluginError {
    if let cap = error as? CapacitorPluginError { return cap }
    if error is CancellationError {
      return CapacitorPluginError(L10n.tr(.cancelled), code: "CANCELLED")
    }
    if let vfs = error as? VfsError {
      switch vfs {
      case .notFound(let p):
        return CapacitorPluginError(vfs.localizedDescription, code: "NOT_FOUND", data: ["path": p])
      case .alreadyExists(let p):
        return CapacitorPluginError(
          vfs.localizedDescription, code: "ALREADY_EXISTS", data: ["path": p])
      case .notADirectory, .isADirectory, .invalidName, .notEmpty:
        return CapacitorPluginError(vfs.localizedDescription, code: "INVALID_ARGUMENT")
      case .accessDenied:
        return CapacitorPluginError(vfs.localizedDescription, code: "PERMISSION_DENIED")
      case .pathTraversal:
        return CapacitorPluginError(vfs.localizedDescription, code: "PATH_TRAVERSAL")
      case .readOnly:
        return CapacitorPluginError(vfs.localizedDescription, code: "READ_ONLY")
      case .unsupported:
        return CapacitorPluginError(vfs.localizedDescription, code: "UNSUPPORTED_FORMAT")
      case .cancelled:
        return CapacitorPluginError(vfs.localizedDescription, code: "CANCELLED")
      case .remote(let msg):
        let lower = msg.lowercased()
        if lower.contains("401") || lower.contains("unauthorized") || lower.contains("expired") {
          var data: [String: Any] = [:]
          if let serverId { data["serverId"] = serverId }
          return CapacitorPluginError(
            vfs.localizedDescription, code: "AUTH_REQUIRED", data: data.isEmpty ? nil : data)
        }
        return CapacitorPluginError(vfs.localizedDescription, code: "NETWORK_ERROR")
      case .io:
        return CapacitorPluginError(vfs.localizedDescription, code: "INTERNAL_ERROR")
      }
    }
    if let drive = error as? DriveError {
      switch drive {
      case .notSignedIn, .unauthorized:
        var data: [String: Any] = ["kind": "gdrive"]
        if let serverId { data["serverId"] = serverId }
        return CapacitorPluginError(drive.localizedDescription, code: "AUTH_REQUIRED", data: data)
      case .exportTooLarge:
        return CapacitorPluginError(drive.localizedDescription, code: "UNSUPPORTED_FORMAT")
      case .http, .badResponse:
        return CapacitorPluginError(drive.localizedDescription, code: "NETWORK_ERROR")
      }
    }
    if let icloud = error as? ICloudError {
      switch icloud {
      case .reauthRequired, .invalidCredentials:
        var data: [String: Any] = ["kind": "icloud"]
        if let serverId { data["serverId"] = serverId }
        return CapacitorPluginError(icloud.localizedDescription, code: "AUTH_REQUIRED", data: data)
      case .invalid2FACode:
        var data: [String: Any] = [:]
        if let serverId { data["serverId"] = serverId }
        return CapacitorPluginError(
          icloud.localizedDescription, code: "ICLOUD_2FA_REQUIRED", data: data.isEmpty ? nil : data)
      case .pcsRequired(let service):
        var data: [String: Any] = ["service": service.rawValue]
        if let serverId { data["serverId"] = serverId }
        return CapacitorPluginError(
          icloud.localizedDescription, code: "ICLOUD_PCS_REQUIRED", data: data)
      case .emptyFileUnsupported:
        return CapacitorPluginError(icloud.localizedDescription, code: "ICLOUD_EMPTY_FILE")
      case .cancelled:
        return CapacitorPluginError(icloud.localizedDescription, code: "CANCELLED")
      case .webAccessDisabled, .fido2Unsupported:
        return CapacitorPluginError(icloud.localizedDescription, code: "PERMISSION_DENIED")
      case .untrustedHost, .serviceUnavailable, .http, .badResponse:
        return CapacitorPluginError(icloud.localizedDescription, code: "NETWORK_ERROR")
      }
    }
    if let rar = error as? RarError {
      switch rar {
      case .encrypted:
        return CapacitorPluginError(rar.localizedDescription, code: "ZIP_ENCRYPTED")
      case .unsupported:
        return CapacitorPluginError(rar.localizedDescription, code: "UNSUPPORTED_FORMAT")
      case .missingVolume:
        return CapacitorPluginError(rar.localizedDescription, code: "NOT_FOUND")
      case .limitExceeded:
        return CapacitorPluginError(
          rar.localizedDescription, code: "ZIP_BOMB_GUARD",
          data: ["totalBytes": 0, "entryCount": 0])
      case .corrupt, .crcMismatch:
        return CapacitorPluginError(rar.localizedDescription, code: "INTERNAL_ERROR")
      }
    }
    if let zip = error as? ZipError {
      switch zip {
      case .encrypted:
        return CapacitorPluginError(zip.localizedDescription, code: "ZIP_ENCRYPTED")
      case .limitExceeded:
        return CapacitorPluginError(
          zip.localizedDescription, code: "ZIP_BOMB_GUARD",
          data: ["totalBytes": 0, "entryCount": 0])
      case .unsafeEntryPath:
        return CapacitorPluginError(zip.localizedDescription, code: "PATH_TRAVERSAL")
      case .notAZip, .unsupportedMethod:
        return CapacitorPluginError(zip.localizedDescription, code: "UNSUPPORTED_FORMAT")
      case .corrupt, .crcMismatch, .tooLarge:
        return CapacitorPluginError(zip.localizedDescription, code: "INTERNAL_ERROR")
      }
    }
    if let media = error as? MediaSourceError {
      switch media {
      case .unauthorized:
        return CapacitorPluginError(media.localizedDescription, code: "PERMISSION_DENIED")
      case .assetNotFound:
        return CapacitorPluginError(media.localizedDescription, code: "NOT_FOUND")
      case .insufficientSpace:
        return CapacitorPluginError(media.localizedDescription, code: "NO_SPACE")
      case .unsupportedMedia, .clipTooShort:
        return CapacitorPluginError(media.localizedDescription, code: "UNSUPPORTED_FORMAT")
      case .cancelled:
        return CapacitorPluginError(media.localizedDescription, code: "CANCELLED")
      case .cloudDownloadFailed:
        return CapacitorPluginError(media.localizedDescription, code: "NETWORK_ERROR")
      case .exportFailed:
        return CapacitorPluginError(media.localizedDescription, code: "INTERNAL_ERROR")
      }
    }
    return CapacitorPluginError(error.localizedDescription, code: "INTERNAL_ERROR")
  }
}

/// Pure QR bitmap encoder producing `QrMatrixDto` (`size`, row-major MSB-first `bitsBase64`) so
/// hotspot passwords NEVER cross the Capacitor bridge as plaintext strings.
///
/// Uses CoreImage's `CIQRCodeGenerator` when a renderer is available (real devices & booted UI
/// simulators) and falls back to a self-contained ISO 18004 Byte-mode QR Code encoder (Versions
/// 1–10, EC Level M) on headless simulators without GPU/CoreImage rasterization.
public enum QrMatrixEncoder {
  public static func encode(_ text: String, correctionLevel: String = "M") -> [String: Any]? {
    guard !text.isEmpty else { return nil }
    if let ciResult = encodeWithCoreImage(text, correctionLevel: correctionLevel) {
      return ciResult
    }
    return encodePureSwiftISO18004(Data(text.utf8))
  }

  private static func encodeWithCoreImage(_ text: String, correctionLevel: String) -> [String: Any]?
  {
    guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    filter.setValue(Data(text.utf8), forKey: "inputMessage")
    filter.setValue(correctionLevel, forKey: "inputCorrectionLevel")
    guard let rawOutput = filter.outputImage else { return nil }

    let falseColor = CIFilter(name: "CIFalseColor")
    falseColor?.setValue(rawOutput, forKey: kCIInputImageKey)
    falseColor?.setValue(CIColor(red: 0, green: 0, blue: 0, alpha: 1), forKey: "inputColor0")
    falseColor?.setValue(CIColor(red: 1, green: 1, blue: 1, alpha: 1), forKey: "inputColor1")
    let ciImage = falseColor?.outputImage ?? rawOutput

    let extent = ciImage.extent.integral
    let n = Int(extent.width)
    guard n > 0, n == Int(extent.height), n <= 200 else { return nil }

    let contexts: [CIContext] = [
      CIContext(options: nil),
      CIContext(options: [.useSoftwareRenderer: true]),
    ]
    var cgImage: CGImage?
    for ctx in contexts {
      if let img = ctx.createCGImage(ciImage, from: extent) {
        cgImage = img
        break
      }
    }
    guard let cgImage else { return nil }

    var rgba = [UInt8](repeating: 255, count: n * n * 4)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard
      let bitmap = CGContext(
        data: &rgba,
        width: n,
        height: n,
        bitsPerComponent: 8,
        bytesPerRow: n * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    bitmap.interpolationQuality = .none
    bitmap.draw(cgImage, in: CGRect(x: 0, y: 0, width: n, height: n))

    // Trim any quiet-zone border emitted by CoreImage so `(0,0)` is the dark top-left finder
    // module and `size` matches exact QR module dimension `21 + 4*(v-1)`.
    var minRow = n
    var maxRow = -1
    var minCol = n
    var maxCol = -1
    for y in 0..<n {
      for x in 0..<n {
        if rgba[(y * n + x) * 4] < 128 {
          if y < minRow { minRow = y }
          if y > maxRow { maxRow = y }
          if x < minCol { minCol = x }
          if x > maxCol { maxCol = x }
        }
      }
    }
    guard minRow <= maxRow, minCol <= maxCol else { return nil }
    let trimmedW = maxCol - minCol + 1
    let trimmedH = maxRow - minRow + 1
    guard trimmedW == trimmedH, trimmedW >= 21 else { return nil }

    var modules = [Bool](repeating: false, count: trimmedW * trimmedW)
    for y in 0..<trimmedW {
      for x in 0..<trimmedW {
        modules[y * trimmedW + x] = rgba[((minRow + y) * n + (minCol + x)) * 4] < 128
      }
    }
    return packModules(modules, size: trimmedW)
  }

  private static func packModules(_ modules: [Bool], size: Int) -> [String: Any] {
    let totalBits = size * size
    var packed = [UInt8](repeating: 0, count: (totalBits + 7) / 8)
    for idx in 0..<totalBits where modules[idx] {
      packed[idx >> 3] |= UInt8(1 << (7 - (idx & 7)))
    }
    return [
      "size": size,
      "bitsBase64": Data(packed).base64EncodedString(),
    ]
  }

  // MARK: - Pure-Swift ISO 18004 Byte-Mode QR Encoder (EC Level M, Versions 1–10)

  private struct QrVersionSpec {
    let version: Int
    let size: Int
    let dataCodewords: Int
    let ecPerBlock: Int
    let group1Blocks: Int
    let group1Data: Int
    let group2Blocks: Int
    let group2Data: Int
    let alignCenters: [Int]
  }

  private static let versionSpecsM: [QrVersionSpec] = [
    .init(version: 1, size: 21, dataCodewords: 16, ecPerBlock: 10, group1Blocks: 1, group1Data: 16, group2Blocks: 0, group2Data: 0, alignCenters: []),
    .init(version: 2, size: 25, dataCodewords: 28, ecPerBlock: 16, group1Blocks: 1, group1Data: 28, group2Blocks: 0, group2Data: 0, alignCenters: [6, 18]),
    .init(version: 3, size: 29, dataCodewords: 44, ecPerBlock: 26, group1Blocks: 1, group1Data: 44, group2Blocks: 0, group2Data: 0, alignCenters: [6, 22]),
    .init(version: 4, size: 33, dataCodewords: 64, ecPerBlock: 18, group1Blocks: 2, group1Data: 32, group2Blocks: 0, group2Data: 0, alignCenters: [6, 26]),
    .init(version: 5, size: 37, dataCodewords: 86, ecPerBlock: 24, group1Blocks: 2, group1Data: 43, group2Blocks: 0, group2Data: 0, alignCenters: [6, 30]),
    .init(version: 6, size: 41, dataCodewords: 108, ecPerBlock: 16, group1Blocks: 4, group1Data: 27, group2Blocks: 0, group2Data: 0, alignCenters: [6, 34]),
    .init(version: 7, size: 45, dataCodewords: 124, ecPerBlock: 18, group1Blocks: 4, group1Data: 31, group2Blocks: 0, group2Data: 0, alignCenters: [6, 22, 38]),
    .init(version: 8, size: 49, dataCodewords: 154, ecPerBlock: 22, group1Blocks: 2, group1Data: 38, group2Blocks: 2, group2Data: 39, alignCenters: [6, 24, 42]),
    .init(version: 9, size: 53, dataCodewords: 182, ecPerBlock: 22, group1Blocks: 3, group1Data: 36, group2Blocks: 2, group2Data: 37, alignCenters: [6, 26, 46]),
    .init(version: 10, size: 57, dataCodewords: 216, ecPerBlock: 26, group1Blocks: 4, group1Data: 43, group2Blocks: 1, group2Data: 44, alignCenters: [6, 28, 50]),
  ]

  private static func encodePureSwiftISO18004(_ payload: Data) -> [String: Any]? {
    let bytes = [UInt8](payload)
    guard
      let spec = versionSpecsM.first(where: {
        let countBits = $0.version <= 9 ? 8 : 16
        return 4 + countBits + bytes.count * 8 <= $0.dataCodewords * 8
      })
    else { return nil }

    // 1. Build Byte-mode bit stream + terminator + 0xEC / 0x11 pad codewords.
    var bits: [Bool] = []
    func appendBits(_ value: Int, count: Int) {
      for shift in stride(from: count - 1, through: 0, by: -1) {
        bits.append(((value >> shift) & 1) != 0)
      }
    }
    appendBits(0b0100, count: 4)  // Byte mode indicator
    appendBits(bytes.count, count: spec.version <= 9 ? 8 : 16)
    for b in bytes { appendBits(Int(b), count: 8) }

    let capBits = spec.dataCodewords * 8
    let term = min(4, capBits - bits.count)
    appendBits(0, count: term)
    while bits.count % 8 != 0 { bits.append(false) }

    var dataWords: [UInt8] = []
    dataWords.reserveCapacity(spec.dataCodewords)
    for i in stride(from: 0, to: bits.count, by: 8) {
      var val: UInt8 = 0
      for j in 0..<8 where bits[i + j] { val |= UInt8(1 << (7 - j)) }
      dataWords.append(val)
    }
    var padToggle = false
    while dataWords.count < spec.dataCodewords {
      dataWords.append(padToggle ? 0x11 : 0xEC)
      padToggle.toggle()
    }

    // 2. Split into RS blocks, compute EC codewords, and interleave.
    let gen = rsGeneratorPoly(degree: spec.ecPerBlock)
    var dataBlocks: [[UInt8]] = []
    var ecBlocks: [[UInt8]] = []
    var cursor = 0
    for _ in 0..<spec.group1Blocks {
      let blk = Array(dataWords[cursor..<(cursor + spec.group1Data)])
      cursor += spec.group1Data
      dataBlocks.append(blk)
      ecBlocks.append(rsRemainder(data: blk, generator: gen))
    }
    for _ in 0..<spec.group2Blocks {
      let blk = Array(dataWords[cursor..<(cursor + spec.group2Data)])
      cursor += spec.group2Data
      dataBlocks.append(blk)
      ecBlocks.append(rsRemainder(data: blk, generator: gen))
    }

    var codewords: [UInt8] = []
    let maxDataLen = max(spec.group1Data, spec.group2Data)
    for i in 0..<maxDataLen {
      for blk in dataBlocks where i < blk.count { codewords.append(blk[i]) }
    }
    for i in 0..<spec.ecPerBlock {
      for blk in ecBlocks where i < blk.count { codewords.append(blk[i]) }
    }

    // 3. Place function patterns & reserved format/version slots.
    let n = spec.size
    var modules = [Bool](repeating: false, count: n * n)
    var isFunc = [Bool](repeating: false, count: n * n)
    func setFunc(_ x: Int, _ y: Int, _ dark: Bool) {
      guard x >= 0, x < n, y >= 0, y < n else { return }
      modules[y * n + x] = dark
      isFunc[y * n + x] = true
    }

    // Timing patterns
    for i in 0..<n {
      setFunc(6, i, i % 2 == 0)
      setFunc(i, 6, i % 2 == 0)
    }

    // 3 Finder patterns + 1-module separators
    func drawFinder(cx: Int, cy: Int) {
      for dy in -4...4 {
        for dx in -4...4 {
          let dist = max(abs(dx), abs(dy))
          let dark = dist != 2 && dist != 4
          setFunc(cx + dx, cy + dy, dark)
        }
      }
    }
    drawFinder(cx: 3, cy: 3)
    drawFinder(cx: n - 4, cy: 3)
    drawFinder(cx: 3, cy: n - 4)

    // Alignment patterns
    for cy in spec.alignCenters {
      for cx in spec.alignCenters {
        if (cx == 6 && cy == 6) || (cx == 6 && cy == n - 7) || (cx == n - 7 && cy == 6) {
          continue
        }
        for dy in -2...2 {
          for dx in -2...2 {
            setFunc(cx + dx, cy + dy, max(abs(dx), abs(dy)) != 1)
          }
        }
      }
    }

    // Reserve format info + dark module
    for i in 0...8 {
      if i != 6 {
        setFunc(8, i, false)
        setFunc(i, 8, false)
      }
    }
    for i in 0..<8 {
      setFunc(n - 1 - i, 8, false)
      if i < 7 { setFunc(8, n - 1 - i, false) }
    }
    setFunc(8, n - 8, true)  // Mandatory dark module

    // Version info for V7+
    if spec.version >= 7 {
      var rem = spec.version
      for _ in 0..<12 { rem = (rem << 1) ^ ((rem >> 11) * 0x1F25) }
      let vBits = (spec.version << 12) | rem
      for i in 0..<18 {
        let dark = ((vBits >> i) & 1) != 0
        let a = n - 11 + i % 3
        let b = i / 3
        setFunc(a, b, dark)
        setFunc(b, a, dark)
      }
    }

    // 4. Zig-zag codeword placement + mask pattern 0 (`(x + y) % 2 == 0`).
    var bitIndex = 0
    let totalDataBits = codewords.count * 8
    var right = n - 1
    while right >= 1 {
      if right == 6 { right -= 1 }
      for vert in 0..<n {
        let upward = ((right + 1) & 2) == 0
        let y = upward ? (n - 1 - vert) : vert
        for j in 0..<2 {
          let x = right - j
          if !isFunc[y * n + x] {
            var bit = false
            if bitIndex < totalDataBits {
              bit = ((codewords[bitIndex >> 3] >> (7 - (bitIndex & 7))) & 1) != 0
              bitIndex += 1
            }
            // Apply mask 0: invert when (x + y) % 2 == 0.
            modules[y * n + x] = ((x + y) % 2 == 0) ? !bit : bit
          }
        }
      }
      right -= 2
    }

    // 5. Write Format Information (EC Level M = 0b00, mask 0 = 0b000 -> 0x5412).
    let fmtBits = 0x5412
    for i in 0...5 { setFunc(8, i, ((fmtBits >> i) & 1) != 0) }
    setFunc(8, 7, ((fmtBits >> 6) & 1) != 0)
    setFunc(8, 8, ((fmtBits >> 7) & 1) != 0)
    setFunc(7, 8, ((fmtBits >> 8) & 1) != 0)
    for i in 9..<15 { setFunc(14 - i, 8, ((fmtBits >> i) & 1) != 0) }
    for i in 0..<8 { setFunc(n - 1 - i, 8, ((fmtBits >> i) & 1) != 0) }
    for i in 8..<15 { setFunc(8, n - 15 + i, ((fmtBits >> i) & 1) != 0) }

    return packModules(modules, size: n)
  }

  private static func gfMul(_ a: UInt8, _ b: UInt8) -> UInt8 {
    var x = Int(a)
    var y = Int(b)
    var r = 0
    while y > 0 {
      if (y & 1) != 0 { r ^= x }
      x <<= 1
      if (x & 0x100) != 0 { x ^= 0x11D }
      y >>= 1
    }
    return UInt8(r)
  }

  private static func rsGeneratorPoly(degree: Int) -> [UInt8] {
    var poly: [UInt8] = [1]
    var root: UInt8 = 1
    for _ in 0..<degree {
      var next = [UInt8](repeating: 0, count: poly.count + 1)
      for i in 0..<poly.count {
        next[i] ^= poly[i]
        next[i + 1] ^= gfMul(poly[i], root)
      }
      poly = next
      root = gfMul(root, 2)
    }
    return Array(poly.dropFirst())
  }

  private static func rsRemainder(data: [UInt8], generator: [UInt8]) -> [UInt8] {
    var rem = [UInt8](repeating: 0, count: generator.count)
    for byte in data {
      let factor = byte ^ rem[0]
      rem.removeFirst()
      rem.append(0)
      for i in 0..<generator.count {
        rem[i] ^= gfMul(generator[i], factor)
      }
    }
    return rem
  }
}

/// Canonical DTO serializers matching `packages/platform/src/contracts.ts` &
/// `packages/platform/test/fixtures/bridge-golden.json`.
public enum BridgeJson {
  public static func epochMs(_ date: Date?) -> Int64 {
    guard let date else { return 0 }
    return Int64((date.timeIntervalSince1970 * 1000.0).rounded())
  }

  public static func workspaceExportFormatId(_ fmt: DriveAPI.ExportFormat) -> String {
    switch fmt {
    case .pdf: return "pdf"
    case .markdown: return "markdown"
    case .docx: return "docx"
    case .xlsx: return "xlsx"
    case .csv: return "csv"
    case .pptx: return "pptx"
    case .plainText: return "txt"
    case .png: return "png"
    }
  }

  public static func workspaceExportFormat(fromId id: String) -> DriveAPI.ExportFormat? {
    switch id.lowercased() {
    case "pdf": return .pdf
    case "markdown", "md": return .markdown
    case "docx": return .docx
    case "xlsx": return .xlsx
    case "csv": return .csv
    case "pptx": return .pptx
    case "txt", "plaintext": return .plainText
    case "png": return .png
    default: return nil
    }
  }

  public static func workspaceExportFormatDto(_ fmt: DriveAPI.ExportFormat) -> [String: Any] {
    [
      "id": workspaceExportFormatId(fmt),
      "label": fmt.label,
      "mimeType": fmt.mimeType,
      "fileExtension": fmt.fileExtension,
    ]
  }

  public static func vfsNodeDto(
    _ node: VfsNode,
    fs: VirtualFileSystem,
    streamResolver: MiniFileStreamResolver?,
    includeThumbToken: Bool = true
  ) -> [String: Any] {
    let canonical = MiniFileCanonicalPath.format(fsId: fs.id, path: node.path)
    let mime = node.isDirectory ? "inode/directory" : (node.mimeType ?? MimeTypes.guess(node.name))
    let mtimeMs = epochMs(node.modified)
    var canWrite = !fs.isReadOnly(at: node.path)
    var isSymlink = false
    var symlinkTarget: String?
    var posixPermissions: String?

    if let localURL = fs.localURL(for: node.path) {
      if let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path) {
        if let type = attrs[.type] as? FileAttributeType, type == .typeSymbolicLink {
          isSymlink = true
          symlinkTarget = try? FileManager.default.destinationOfSymbolicLink(atPath: localURL.path)
        }
        if let perm = (attrs[.posixPermissions] as? NSNumber)?.intValue {
          posixPermissions = formatPosixPermissions(perm, isDir: node.isDirectory, isLink: isSymlink)
        }
      }
      if !FileManager.default.isWritableFile(atPath: localURL.path) {
        canWrite = false
      }
    }

    var dict: [String: Any] = [
      "path": canonical,
      "name": node.name,
      "isDirectory": node.isDirectory,
      "size": node.isDirectory ? -1 : node.size,
      "lastModifiedMs": mtimeMs,
      "mimeType": mime,
      "isHidden": node.isHidden,
      "canRead": true,
      "canWrite": canWrite,
      "isSymlink": isSymlink,
      "childCount": -1,
      "hasNomedia": false,
    ]
    if let symlinkTarget { dict["symlinkTarget"] = symlinkTarget }
    if let posixPermissions { dict["posixPermissions"] = posixPermissions }

    if includeThumbToken, !node.isDirectory, let streamResolver {
      let kind = node.kind
      if kind == .image || kind == .video {
        if let tok = streamResolver.mintToken(
          kind: .thumb, canonicalPath: canonical, mtimeMs: mtimeMs)
        {
          dict["thumbToken"] = tok
        }
      }
    }

    if let rawMime = node.mimeType,
      let exports = DriveAPI.workspaceExports[rawMime]?.formats, !exports.isEmpty
    {
      dict["exportFormats"] = exports.map(workspaceExportFormatDto)
    }

    return dict
  }

  public static func formatPosixPermissions(_ mode: Int, isDir: Bool, isLink: Bool) -> String {
    let prefix = isLink ? "l" : (isDir ? "d" : "-")
    func triad(_ shift: Int) -> String {
      let bits = (mode >> shift) & 0x7
      return "\((bits & 4) != 0 ? "r" : "-")\((bits & 2) != 0 ? "w" : "-")\((bits & 1) != 0 ? "x" : "-")"
    }
    return prefix + triad(6) + triad(3) + triad(0)
  }

  public static func volumeDto(
    id: String,
    name: String,
    kind: String,
    rootPath: String?,
    totalBytes: Int64,
    freeBytes: Int64,
    localUsedBytes: Int64? = nil,
    receivedBytes: Int64? = nil,
    isMounted: Bool = true,
    needsGrant: Bool = false,
    subtitle: String? = nil
  ) -> [String: Any] {
    var dict: [String: Any] = [
      "id": id,
      "name": name,
      "kind": kind,
      "rootPath": rootPath ?? NSNull(),
      "totalBytes": totalBytes,
      "freeBytes": freeBytes,
      "isMounted": isMounted,
      "needsGrant": needsGrant,
    ]
    if let localUsedBytes { dict["localUsedBytes"] = localUsedBytes }
    if let receivedBytes { dict["receivedBytes"] = receivedBytes }
    if let subtitle { dict["subtitle"] = subtitle }
    return dict
  }

  public static func favoriteDto(_ fav: FavoriteItem) -> [String: Any] {
    var dict: [String: Any] = [
      "id": fav.id,
      "name": fav.name,
      "path": MiniFileCanonicalPath.format(fsId: fav.fsId, path: fav.path),
      "isDirectory": fav.isDirectory,
      "createdAtMs": epochMs(fav.createdAt),
      "lastUsedAtMs": epochMs(fav.lastUsedAt),
      "order": fav.order,
    ]
    if let color = fav.color { dict["color"] = color }
    return dict
  }

  public static func ftpServerBookmarkDto(_ cfg: FtpServerConfig) -> [String: Any] {
    let initPath = cfg.initialPath.isEmpty ? "/" : VfsPath.normalize(cfg.initialPath)
    let displayUrl = "ftp://\(cfg.host):\(cfg.port)\(initPath)"
    return [
      "id": cfg.id,
      "kind": "ftp",
      "name": cfg.displayName,
      "displayUrl": displayUrl,
      "rootPath": MiniFileCanonicalPath.format(fsId: "ftp:\(cfg.id)", path: "/"),
      "createdAtMs": 0,
      "host": cfg.host,
      "port": Int(cfg.port),
      "anonymous": cfg.anonymous,
      "username": cfg.username,
      "hasPassword": !cfg.password.isEmpty,
      "useUTF8": cfg.useUTF8,
      "initialPath": cfg.initialPath,
    ]
  }

  public static func gdriveServerBookmarkDto(_ cfg: DriveAccountConfig) -> [String: Any] {
    let email = cfg.email ?? cfg.name
    let authMode: String = cfg.authMode == .oauthPKCE ? "BROWSER_PKCE" : "PASTED_TOKEN"
    var dict: [String: Any] = [
      "id": cfg.id,
      "kind": "gdrive",
      "name": cfg.name,
      "displayUrl": "gdrive://\(email)/",
      "rootPath": MiniFileCanonicalPath.format(fsId: "gdrive:\(cfg.id)", path: "/"),
      "createdAtMs": 0,
      "initialPath": "/",
      "authMode": authMode,
      "hasClientSecret": !cfg.clientSecret.isEmpty,
    ]
    if let email = cfg.email, !email.isEmpty {
      dict["email"] = email
      dict["accountName"] = email
    }
    if !cfg.clientId.isEmpty { dict["clientId"] = cfg.clientId }
    return dict
  }

  public static func icloudServerBookmarkDto(_ cfg: ICloudAccountConfig) -> [String: Any] {
    [
      "id": cfg.id,
      "kind": "icloud",
      "name": cfg.displayTitle,
      "displayUrl": "icloud://\(cfg.appleId)/",
      "rootPath": MiniFileCanonicalPath.format(fsId: "icloud:\(cfg.id)", path: "/"),
      "createdAtMs": epochMs(cfg.createdAt),
      "appleId": cfg.appleId,
      "region": cfg.region.rawValue.uppercased(),
      "isChinaMainland": cfg.isChinaMainland,
    ]
  }

  public static func trustedPhoneDto(_ phone: ICloudTrustedPhoneNumber) -> [String: Any] {
    [
      "id": phone.id,
      "numberWithDialCode": phone.displayNumber,
      "pushMode": phone.pushMode,
    ]
  }

  public static func galleryItemDto(
    _ item: GalleryItem,
    streamResolver: MiniFileStreamResolver?,
    canWrite: Bool = true
  ) -> [String: Any] {
    let canonicalPath: String
    let bucketDir: String?
    switch item.origin {
    case .asset(let localId):
      canonicalPath = MiniFileCanonicalPath.formatPhotoAsset(localId)
      bucketDir = nil
    case .file(let fsId, let path):
      canonicalPath = MiniFileCanonicalPath.format(fsId: fsId, path: path)
      bucketDir = MiniFileCanonicalPath.format(fsId: fsId, path: VfsPath.parent(path))
    }
    let mtimeMs = epochMs(item.modifiedDate ?? item.bestDate)
    let mediaId =
      streamResolver?.mintToken(kind: .thumb, canonicalPath: canonicalPath, mtimeMs: mtimeMs)
      ?? ""
    var dict: [String: Any] = [
      "mediaId": mediaId,
      "path": canonicalPath,
      "name": item.name,
      "kind": item.kind == .video ? "VIDEO" : "IMAGE",
      "mime": item.mime,
      "sizeBytes": item.sizeBytes,
      "bestDateMs": item.bestDateMs,
      "modifiedMs": mtimeMs,
      "width": item.width,
      "height": item.height,
      "orientation": item.orientation,
      "durationMs": item.durationMs,
      "flags": [
        "livePhoto": item.flags.contains(.livePhoto),
        "hdr": item.flags.contains(.hdr),
        "slowMo": item.flags.contains(.slowMo),
        "edited": item.flags.contains(.edited),
        "favorite": item.flags.contains(.favorite),
        "hiddenByNomedia": false,
      ],
      "canWrite": canWrite,
    ]
    if let bucketDir { dict["bucketDir"] = bucketDir }
    if let geo = item.geo, geo.isValid {
      dict["geo"] = ["lat": geo.lat, "lon": geo.lon]
    }
    return dict
  }

  public static func galleryAlbumDto(
    _ album: GalleryAlbum, streamResolver: MiniFileStreamResolver?
  ) -> [String: Any] {
    var dict: [String: Any] = [
      "id": album.id,
      "title": album.title,
      "count": album.count,
      "isSmartAlbum": album.isSmartAlbum,
    ]
    if let cover = album.coverAssetId, !cover.isEmpty,
      let token = streamResolver?.mintToken(
        kind: .thumb, canonicalPath: MiniFileCanonicalPath.formatPhotoAsset(cover))
    {
      dict["coverMediaId"] = token
    }
    return dict
  }

  public static func peerInfoDto(_ peer: PeerInfo) -> [String: Any] {
    let source: String
    switch peer.source {
    case .lan: source = "LAN"
    case .bonjour, .p2p: source = "NSD"
    case .ble: source = "BLE"
    case .qr: source = "QR"
    case .manual: source = "MANUAL"
    case .beacon, .probe: source = peer.isHotspot ? "HOTSPOT" : "LAN"
    }
    var dict: [String: Any] = [
      "id": peer.id,
      "name": peer.name,
      "host": peer.host,
      "port": Int(peer.port),
      "source": source,
      "readOnly": peer.readOnly,
      "isHotspotSubnet": peer.isHotspot,
      "bleDirectOnly": peer.source == .ble && peer.host.isEmpty,
    ]
    if let platform = peer.platform, !platform.isEmpty {
      dict["platform"] = platform
    }
    return dict
  }

  public static func activityLogRowDto(_ row: ActivityLogEntry) -> [String: Any] {
    [
      "id": row.id,
      "timestampMs": row.timestampMs,
      "formattedTime": row.formattedTime,
      "protocol": row.proto,
      "clientIp": row.clientIp,
      "summary": row.summary,
    ]
  }

  public static func unifiedSettingsDto(_ s: AppSettings) -> [String: Any] {
    let sortBy: String
    switch s.sortField {
    case .name: sortBy = "NAME"
    case .size: sortBy = "SIZE"
    case .date: sortBy = "DATE"
    case .type: sortBy = "TYPE"
    }
    let groupBy: String
    switch s.galleryGroupMode {
    case .day: groupBy = "DAY"
    case .month: groupBy = "MONTH"
    case .year: groupBy = "YEAR"
    case .place: groupBy = "PLACE"
    case .album: groupBy = "ALBUM"
    }
    let density: String
    switch s.galleryGridDensity {
    case .large: density = "LARGE"
    case .medium: density = "MEDIUM"
    case .small: density = "SMALL"
    }
    let videoSort: String
    switch s.galleryVideoSort {
    case .recent: videoSort = "RECENT"
    case .largest: videoSort = "LARGEST"
    case .longest: videoSort = "LONGEST"
    }
    let exportFormat = s.galleryExportFormat == .compatible ? "MOST_COMPATIBLE" : "ORIGINAL"
    let conflict = s.peerConflict.rawValue.uppercased()
    let resolvedLang = AppLanguage.resolve(s.appLanguage).rawValue

    let httpRoot: Any =
      (s.httpShareRootPath.isEmpty || s.httpShareRootPath == "/")
      ? NSNull()
      : MiniFileCanonicalPath.format(fsId: "local", path: s.httpShareRootPath)
    let ftpRoot: Any =
      (s.ftpShareRootPath == nil || s.ftpShareRootPath == "" || s.ftpShareRootPath == "/")
      ? NSNull()
      : MiniFileCanonicalPath.format(fsId: "local", path: s.ftpShareRootPath!)
    let lastFolder: Any =
      s.lastFolder.isEmpty
      ? NSNull()
      : (s.lastFolder.contains("://") || s.lastFolder.hasPrefix("ext:")
        ? s.lastFolder : MiniFileCanonicalPath.format(fsId: "local", path: s.lastFolder))

    // SECURITY (P1-5): NEVER return plaintext `httpPin` or `ftpPassword` in UnifiedSettingsDto!
    return [
      "appLanguage": s.appLanguage.rawValue,
      "resolvedLanguage": resolvedLang,
      "themeMode": s.themeMode,
      "dynamicColor": false,
      "showHidden": s.showHidden,
      "viewMode": s.gridMode ? "GRID" : "LIST",
      "sort": [
        "by": sortBy,
        "ascending": s.sortAscending,
        "foldersFirst": s.foldersFirst,
      ],
      "showThumbnails": s.showThumbnails,
      "confirmOverwrite": s.confirmOverwrite,
      "openTextInBuiltInEditor": s.openTextInBuiltInEditor,
      "editorFontSp": s.editorFontSize,
      "editorWrap": s.editorWrap,
      "editorLineNumbers": s.editorLineNumbers,
      "rememberLastFolder": s.rememberLastFolder,
      "lastFolder": lastFolder,
      "onboardingDone": s.onboardingDone,
      "favoritePickerSortByRecency": s.favoritePickerSortByRecency,
      "httpPort": Int(s.httpPort),
      "httpRoot": httpRoot,
      "httpReadOnly": s.httpReadOnly,
      "hasHttpPin": !s.httpPin.isEmpty,
      "ftpPort": Int(s.ftpPort),
      "ftpRoot": ftpRoot,
      "ftpAnonymous": s.ftpAnonymous,
      "ftpUsername": s.ftpUsername,
      "hasFtpPassword": !s.ftpPassword.isEmpty,
      "ftpReadOnly": s.ftpReadOnly,
      "ftpPasvStart": s.ftpPasvStart,
      "ftpPasvEnd": s.ftpPasvEnd,
      "ftpIdleTimeoutSec": s.ftpIdleTimeoutSec,
      "ftpKeepScreenOn": s.ftpKeepScreenOn,
      "peerDeviceId": s.deviceId,
      "peerDeviceName": s.deviceName,
      "peerDiscoverable": s.nearbyDiscoverable,
      "peerConflictPolicy": conflict,
      "peerConfirmReceive": s.peerConfirmReceive,
      "galleryAutoOpenMediaFolders": s.galleryAutoOpenMediaFolders,
      "galleryShowRecentOnHome": s.galleryShowOnHome,
      "galleryGroupBy": groupBy,
      "galleryGridDensity": density,
      "galleryVideoSort": videoSort,
      "galleryExportFormat": exportFormat,
      "galleryRemoveLocationOnExport": s.galleryRemoveLocation,
      "galleryIncludeLivePhotoVideo": s.galleryIncludeLivePhotoVideo,
      "galleryOnlinePlaceNames": s.galleryUseOnlinePlaceNames,
      "diagnosticLoggingEnabled": s.diagnosticLoggingEnabled,
      "agentFeedbackEmail": s.agentFeedbackEmail,
      "updateAutoCheck": false,
      "updateIncludePre": false,
    ]
  }

  public static func iosCapabilitiesDto(bundle: Bundle = .main) -> [String: Any] {
    let info = AppPlugin.info(bundle: bundle)
    let version = (info["version"] as? String) ?? AppPlugin.fallbackVersion
    let buildStr = (info["build"] as? String) ?? AppPlugin.fallbackBuild
    let buildNum = Int(buildStr) ?? 20001
    let pkg = (info["id"] as? String) ?? AppPlugin.defaultBundleId
    return [
      "platform": "ios",
      "appVersion": version,
      "buildNumber": buildNum,
      "hasAllFilesAccessFlow": false,
      "hasSafVolumeMount": false,
      "hasIosExternalFolderMount": true,
      "hasPhotoKitLibrary": true,
      "hasMediaStoreGallery": false,
      "hasNomediaTools": false,
      "hasAndroidApkUpdater": false,
      "hasPassiveWebOta": true,
      "hasNativeFeedbackSheet": true,
      "hasAndroidAccountGDrive": false,
      "hasIosPersonalHotspotSetup": true,
      "hasAndroidLohsHotspot": false,
      "hasHttpPinAuth": true,
      "hasPdfTextSearch": true,
      "hasNativePdfQuickLook": true,
      "hasLivePhotoVideoOption": true,
      "hasDynamicColor": false,
      "useNativeVideoPlayer": false,
      "packageName": pkg,
    ]
  }
}
