import Foundation

// MARK: - MFL2 v1 (BLE L2CAP CoC direct transfer, cross-OS wire protocol)
//
// Every control frame (both directions) is `[uint32 big-endian N (1...65536)][N bytes UTF-8 JSON]`.
//
//   Sender → Receiver                                       Receiver → Sender
//   {"t":"begin","v":1,"tok","id","name","files","bytes"}   {"t":"ok"} | {"t":"err","msg"}
//   {"t":"mkdir","path"}                                    {"t":"ok"} | {"t":"err","msg"}
//   {"t":"file","path","size","mtime"} + <size> raw bytes   {"t":"ok","saved"} | {"t":"err","msg"}
//   {"t":"end","ok":true}                                   {"t":"done","ok":true,"files","bytes"}
//
// Any `err` frame terminates the session: both sides close the channel.

/// Reliable, ordered, bidirectional byte channel (an L2CAP CoC socket, or an in-memory pipe in tests).
public protocol MFL2Channel: AnyObject, Sendable {
  /// Returns `1...maxLength` bytes, or an empty `Data` at EOF.
  func read(maxLength: Int) async throws -> Data
  /// Writes all of `data` (suspends until fully accepted by the transport).
  func write(_ data: Data) async throws
  /// Closes both directions and fails any pending read / write.
  func close()
}

public enum MFL2Error: Error, LocalizedError, Equatable {
  case badFrameLength(UInt32)
  case invalidFrame(String)
  case unexpectedFrame(expected: String, got: String)
  case unsupportedVersion(Int)
  case tokenRejected
  case remote(String)
  case connectionClosed
  case shortFile(String)
  case cancelled
  case io(String)

  public var errorDescription: String? {
    switch self {
    case .badFrameLength(let n): return "Bluetooth transfer: invalid frame length \(n)"
    case .invalidFrame(let m): return "Bluetooth transfer: invalid frame (\(m))"
    case .unexpectedFrame(let e, let g):
      return "Bluetooth transfer: expected '\(e)' but received '\(g)'"
    case .unsupportedVersion(let v): return "Bluetooth transfer: unsupported protocol v\(v)"
    case .tokenRejected: return "Bluetooth transfer rejected: invalid or expired session token"
    case .remote(let m): return m.isEmpty ? "The other device aborted the transfer" : m
    case .connectionClosed: return "Bluetooth connection closed"
    case .shortFile(let p): return "File changed while sending: \(p)"
    case .cancelled: return "Cancelled"
    case .io(let m): return m
    }
  }
}

public enum MFL2Protocol {
  public static let version = 1
  public static let maxFrameBytes = 65_536
  public static let chunkBytes = 32 * 1024
  /// Payloads above this size fall back to the Wi-Fi hotspot link (`lohs-r` / `lohs-s`).
  public static let autoMaxBytes: Int64 = 50 * 1024 * 1024
  /// Max time to wait for `CBPeripheral.openL2CAPChannel` before falling back.
  public static let openTimeoutSeconds: TimeInterval = 8

  /// Encodes one control frame. Throws if the JSON payload is empty or exceeds 64 KiB.
  public static func encodeFrame(_ object: [String: Any]) throws -> Data {
    let json = try JSONSerialization.data(
      withJSONObject: object, options: [.withoutEscapingSlashes])
    guard !json.isEmpty, json.count <= maxFrameBytes else {
      throw MFL2Error.badFrameLength(UInt32(clamping: json.count))
    }
    var out = Data(capacity: 4 + json.count)
    let n = UInt32(json.count)
    out.append(UInt8((n >> 24) & 0xFF))
    out.append(UInt8((n >> 16) & 0xFF))
    out.append(UInt8((n >> 8) & 0xFF))
    out.append(UInt8(n & 0xFF))
    out.append(json)
    return out
  }

  /// Validates and decodes a 4-byte big-endian length header.
  public static func decodeLength(_ header: Data) throws -> Int {
    guard header.count == 4 else { throw MFL2Error.invalidFrame("short header") }
    let b = [UInt8](header)
    let n = (UInt32(b[0]) << 24) | (UInt32(b[1]) << 16) | (UInt32(b[2]) << 8) | UInt32(b[3])
    guard n >= 1, n <= UInt32(maxFrameBytes) else { throw MFL2Error.badFrameLength(n) }
    return Int(n)
  }

  public static func decodeJSON(_ data: Data) throws -> [String: Any] {
    guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
      throw MFL2Error.invalidFrame("malformed JSON")
    }
    guard let t = obj["t"] as? String, !t.isEmpty else {
      throw MFL2Error.invalidFrame("missing 't'")
    }
    return obj
  }

  /// Whether the BLE negotiator should pick the L2CAP link for this payload.
  public static func shouldUseL2cap(psm: UInt16, bytes: Int64) -> Bool {
    psm > 0 && bytes >= 0 && bytes <= autoMaxBytes
  }
}

/// Exact-length frame reader/writer on top of an `MFL2Channel`.
public final class MFL2FrameIO: @unchecked Sendable {
  public let channel: MFL2Channel

  public init(channel: MFL2Channel) {
    self.channel = channel
  }

  /// Reads exactly `count` bytes or throws `.connectionClosed`.
  public func readExactly(_ count: Int) async throws -> Data {
    var out = Data()
    out.reserveCapacity(count)
    while out.count < count {
      let chunk = try await channel.read(maxLength: count - out.count)
      if chunk.isEmpty { throw MFL2Error.connectionClosed }
      out.append(chunk)
    }
    return out
  }

  /// Reads one control frame. Returns `nil` on a clean EOF at a frame boundary.
  public func readFrame(allowEOF: Bool = false) async throws -> [String: Any]? {
    let first = try await channel.read(maxLength: 4)
    if first.isEmpty {
      if allowEOF { return nil }
      throw MFL2Error.connectionClosed
    }
    var header = first
    if header.count < 4 { header.append(try await readExactly(4 - header.count)) }
    let n = try MFL2Protocol.decodeLength(header)
    let body = try await readExactly(n)
    return try MFL2Protocol.decodeJSON(body)
  }

  public func writeFrame(_ object: [String: Any]) async throws {
    try await channel.write(try MFL2Protocol.encodeFrame(object))
  }

  /// Best-effort `{"t":"err","msg":...}` before closing.
  public func sendErrorAndClose(_ message: String) async {
    try? await writeFrame(["t": "err", "msg": message])
    channel.close()
  }
}

/// Thread-safe cancellation flag shared between the UI and an MFL2 engine run.
public final class MFL2CancelToken: @unchecked Sendable {
  private let lock = NSLock()
  private var cancelled = false
  private var onCancel: [() -> Void] = []

  public init() {}

  public var isCancelled: Bool { lock.withLock { cancelled } }

  public func cancel() {
    let handlers: [() -> Void] = lock.withLock {
      if cancelled { return [] }
      cancelled = true
      let h = onCancel
      onCancel.removeAll()
      return h
    }
    handlers.forEach { $0() }
  }

  /// Registers `handler`, invoking it immediately if already cancelled.
  public func whenCancelled(_ handler: @escaping () -> Void) {
    let runNow: Bool = lock.withLock {
      if cancelled { return true }
      onCancel.append(handler)
      return false
    }
    if runNow { handler() }
  }
}

// MARK: - Sender

public struct MFL2SendResult: Sendable, Equatable {
  public var files = 0
  public var dirs = 0
  public var bytes: Int64 = 0
  public var savedPaths: [String] = []
  public init() {}
}

public enum MFL2Sender {
  /// Streams `items` (dirs precede children, as produced by `PeerSender.collectItems`) over `channel`.
  /// The channel is closed on return (success or failure).
  public static func send(
    items rawItems: [PeerSendItem],
    token: String,
    senderId: String,
    senderName: String,
    channel: MFL2Channel,
    cancel: MFL2CancelToken = MFL2CancelToken(),
    progress: (@Sendable (PeerSendProgress) -> Void)? = nil
  ) async throws -> MFL2SendResult {
    let io = MFL2FrameIO(channel: channel)
    cancel.whenCancelled { channel.close() }
    defer { channel.close() }
    do {
      let items = try await materializeUnknownSizes(rawItems)
      let files = items.filter { !$0.isDirectory }
      let totalBytes = files.reduce(Int64(0)) { $0 + max(0, $1.size) }
      var result = MFL2SendResult()

      try await io.writeFrame([
        "t": "begin", "v": MFL2Protocol.version, "tok": token, "id": senderId,
        "name": senderName, "files": files.count, "bytes": totalBytes,
      ])
      _ = try await expectOk(io, step: "begin")

      var bytesDone: Int64 = 0
      func report(_ current: String) {
        progress?(
          PeerSendProgress(
            filesDone: result.files, totalFiles: files.count, bytesDone: bytesDone,
            totalBytes: totalBytes, currentItem: current))
      }
      report(files.first?.relPath ?? "")

      for item in items {
        if cancel.isCancelled { throw MFL2Error.cancelled }
        if item.isDirectory {
          try await io.writeFrame(["t": "mkdir", "path": item.relPath])
          _ = try await expectOk(io, step: "mkdir")
          result.dirs += 1
          continue
        }
        let size = max(0, item.size)
        let mtime = item.modified.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) } ?? 0
        try await io.writeFrame([
          "t": "file", "path": item.relPath, "size": size, "mtime": max(0, mtime),
        ])
        var remaining = size
        if remaining > 0 {
          guard let open = item.open else { throw MFL2Error.shortFile(item.relPath) }
          let stream = try await open()
          do {
            var lastReport = Date.distantPast
            while remaining > 0 {
              if cancel.isCancelled { throw MFL2Error.cancelled }
              let want = Int(min(Int64(MFL2Protocol.chunkBytes), remaining))
              let chunk = try await stream.read(maxLength: want)
              if chunk.isEmpty { throw MFL2Error.shortFile(item.relPath) }
              let slice = chunk.count > want ? chunk.prefix(want) : chunk
              try await channel.write(Data(slice))
              remaining -= Int64(slice.count)
              bytesDone += Int64(slice.count)
              let now = Date()
              if now.timeIntervalSince(lastReport) >= 0.1 || remaining == 0 {
                lastReport = now
                report(item.relPath)
              }
            }
            await stream.close()
          } catch {
            await stream.close()
            throw error
          }
        }
        let reply = try await expectOk(io, step: "file")
        result.files += 1
        result.bytes += size
        if let saved = reply["saved"] as? String { result.savedPaths.append(saved) }
        report(item.relPath)
      }

      try await io.writeFrame(["t": "end", "ok": true])
      let done = try await readReply(io)
      guard (done["t"] as? String) == "done" else {
        throw MFL2Error.unexpectedFrame(expected: "done", got: (done["t"] as? String) ?? "?")
      }
      return result
    } catch {
      if cancel.isCancelled { throw MFL2Error.cancelled }
      throw error
    }
  }

  private static func readReply(_ io: MFL2FrameIO) async throws -> [String: Any] {
    guard let reply = try await io.readFrame() else { throw MFL2Error.connectionClosed }
    if (reply["t"] as? String) == "err" {
      throw MFL2Error.remote((reply["msg"] as? String) ?? "")
    }
    return reply
  }

  private static func expectOk(_ io: MFL2FrameIO, step: String) async throws -> [String: Any] {
    let reply = try await readReply(io)
    let t = (reply["t"] as? String) ?? "?"
    guard t == "ok" else { throw MFL2Error.unexpectedFrame(expected: "ok", got: t) }
    return reply
  }

  /// Unknown-size items (`size < 0`, e.g. streamed Drive exports) are buffered so `file.size` is exact.
  private static func materializeUnknownSizes(_ items: [PeerSendItem]) async throws
    -> [PeerSendItem]
  {
    var out: [PeerSendItem] = []
    out.reserveCapacity(items.count)
    for var item in items {
      if !item.isDirectory, item.size < 0, let open = item.open {
        let data = try await open().readAll(limit: Int(MFL2Protocol.autoMaxBytes) + 1)
        item.size = Int64(data.count)
        item.open = { DataReadStream(data) }
      }
      out.append(item)
    }
    return out
  }
}

// MARK: - Receiver

public struct MFL2ReceiveResult: Sendable, Equatable {
  public var senderId = ""
  public var senderName = ""
  public var files = 0
  public var dirs = 0
  public var bytes: Int64 = 0
  /// Saved virtual paths (e.g. `/Received/dir/a (1).txt`).
  public var savedPaths: [String] = []
  public init() {}
}

public enum MFL2Receiver {
  /// Runs one MFL2 receive session into `<fs>/<inboxDir>`. The channel is closed on return.
  /// `expectedToken` is the single-use BLE `hello.tok` the user accepted.
  public static func receive(
    channel: MFL2Channel,
    fileSystem fs: VirtualFileSystem,
    inboxDir: String = "Received",
    expectedToken: String,
    cancel: MFL2CancelToken = MFL2CancelToken(),
    onBegin: (@Sendable (_ name: String, _ files: Int, _ bytes: Int64) -> Void)? = nil,
    progress: (@Sendable (PeerReceiveProgress) -> Void)? = nil
  ) async throws -> MFL2ReceiveResult {
    let io = MFL2FrameIO(channel: channel)
    cancel.whenCancelled { channel.close() }
    defer { channel.close() }
    var result = MFL2ReceiveResult()
    do {
      // 1) Handshake
      guard let begin = try await io.readFrame() else {
        throw MFL2Error.connectionClosed
      }
      let t = (begin["t"] as? String) ?? "?"
      guard t == "begin" else {
        await io.sendErrorAndClose("Expected begin")
        throw MFL2Error.unexpectedFrame(expected: "begin", got: t)
      }
      let v = (begin["v"] as? NSNumber)?.intValue ?? 1
      guard v == MFL2Protocol.version else {
        await io.sendErrorAndClose("Unsupported protocol version \(v)")
        throw MFL2Error.unsupportedVersion(v)
      }
      let tok = ((begin["tok"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !expectedToken.isEmpty, !tok.isEmpty,
        HotspotToken.constantTimeEqual(tok, expectedToken)
      else {
        await io.sendErrorAndClose("Invalid or expired session token")
        throw MFL2Error.tokenRejected
      }
      let senderId = PeerPathPolicy.sanitizeDisplayName((begin["id"] as? String) ?? "", maxLen: 128)
      var senderName = PeerPathPolicy.sanitizeDisplayName(
        (begin["name"] as? String) ?? "", maxLen: 64)
      if senderName.isEmpty { senderName = senderId.isEmpty ? "Nearby device" : senderId }
      let totalFiles = max(0, (begin["files"] as? NSNumber)?.intValue ?? 0)
      let totalBytes = max(0, (begin["bytes"] as? NSNumber)?.int64Value ?? 0)
      result.senderId = senderId
      result.senderName = senderName

      let inboxSegs: [String]
      let inboxTrim = inboxDir.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
      if inboxTrim.isEmpty {
        inboxSegs = []
      } else if let segs = PeerPathPolicy.validateRelPath(inboxTrim) {
        inboxSegs = segs
      } else {
        await io.sendErrorAndClose("Receiver inbox unavailable")
        throw MFL2Error.io("Invalid inbox folder")
      }
      let inboxPath = try await ensureDirChain(fs, inboxSegs)
      onBegin?(senderName, totalFiles, totalBytes)
      try await io.writeFrame(["t": "ok"])

      func report(_ current: String, extra: Int64 = 0) {
        progress?(
          PeerReceiveProgress(
            sessionId: "l2cap", device: senderName, filesDone: result.files,
            totalFiles: totalFiles, bytesDone: result.bytes + extra, totalBytes: totalBytes,
            currentItem: current))
      }
      report("")

      // 2..4) Items until `end`
      while true {
        if cancel.isCancelled { throw MFL2Error.cancelled }
        guard let frame = try await io.readFrame() else {
          throw MFL2Error.connectionClosed
        }
        let type = (frame["t"] as? String) ?? "?"
        switch type {
        case "mkdir":
          guard let raw = frame["path"] as? String,
            let segs = PeerPathPolicy.validateRelPath(raw)
          else {
            await io.sendErrorAndClose("Invalid or traversal relative path")
            throw MFL2Error.invalidFrame("bad mkdir path")
          }
          do {
            _ = try await ensureDirChain(fs, inboxSegs + segs)
          } catch {
            await io.sendErrorAndClose("Cannot create folder: \(error.localizedDescription)")
            throw error
          }
          result.dirs += 1
          try await io.writeFrame(["t": "ok"])

        case "file":
          guard let sizeNum = frame["size"] as? NSNumber, sizeNum.int64Value >= 0 else {
            await io.sendErrorAndClose("Invalid file size")
            throw MFL2Error.invalidFrame("bad file size")
          }
          let size = sizeNum.int64Value
          guard let raw = frame["path"] as? String,
            let segs = PeerPathPolicy.validateRelPath(raw), let leaf = segs.last
          else {
            await io.sendErrorAndClose("Invalid or traversal relative path")
            throw MFL2Error.invalidFrame("bad file path")
          }
          let mtimeMs = (frame["mtime"] as? NSNumber)?.int64Value ?? 0
          let rel = segs.joined(separator: "/")
          let slice = MFL2SliceStream(io: io, length: size, cancel: cancel) { n in
            report(rel, extra: n)
          }
          let saved: String
          do {
            let dir = try await ensureDirChain(fs, inboxSegs + Array(segs.dropLast()))
            saved = try await storeFile(fs, dir: dir, leaf: leaf, source: slice, size: size)
          } catch {
            if cancel.isCancelled { throw MFL2Error.cancelled }
            if (error as? MFL2Error) == .connectionClosed { throw error }
            // Keep the stream in sync, then abort the session per spec (`err` ⇒ close).
            try? await slice.drain()
            await io.sendErrorAndClose("Cannot save \(leaf): \(error.localizedDescription)")
            throw error
          }
          if mtimeMs >= 1,
            Double(mtimeMs) <= Date().addingTimeInterval(86_400).timeIntervalSince1970 * 1000
          {
            await fs.setModified(saved, date: Date(timeIntervalSince1970: Double(mtimeMs) / 1000))
          }
          result.files += 1
          result.bytes += size
          result.savedPaths.append(saved)
          let savedRel = relativeToInbox(saved, inboxPath: inboxPath)
          try await io.writeFrame(["t": "ok", "saved": savedRel])
          report(rel)

        case "end":
          try await io.writeFrame([
            "t": "done", "ok": true, "files": result.files, "bytes": result.bytes,
          ])
          await awaitPeerClose(channel, timeout: 2)
          return result

        case "err":
          throw MFL2Error.remote((frame["msg"] as? String) ?? "")

        default:
          await io.sendErrorAndClose("Unexpected frame '\(type)'")
          throw MFL2Error.unexpectedFrame(expected: "mkdir|file|end", got: type)
        }
      }
    } catch {
      if cancel.isCancelled { throw MFL2Error.cancelled }
      throw error
    }
  }

  /// Lets the final `done` frame drain over the radio: waits for the sender to close (EOF) or `timeout`.
  static func awaitPeerClose(_ channel: MFL2Channel, timeout: TimeInterval) async {
    let timer = Task {
      try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
      if !Task.isCancelled { channel.close() }
    }
    while true {
      guard let d = try? await channel.read(maxLength: 4096), !d.isEmpty else { break }
    }
    timer.cancel()
  }

  static func relativeToInbox(_ path: String, inboxPath: String) -> String {
    if inboxPath == "/" { return String(path.drop(while: { $0 == "/" })) }
    let prefix = inboxPath.hasSuffix("/") ? inboxPath : inboxPath + "/"
    if path.hasPrefix(prefix) { return String(path.dropFirst(prefix.count)) }
    return VfsPath.name(path)
  }

  /// `mkdir -p <root>/<segments>` (merging into existing folders); returns the virtual path.
  static func ensureDirChain(_ fs: VirtualFileSystem, _ segs: [String]) async throws -> String {
    var cur = "/"
    for seg in segs {
      cur = VfsPath.join(cur, seg)
      if let n = try? await fs.stat(cur) {
        if !n.isDirectory { throw VfsError.alreadyExists(cur) }
      } else {
        do {
          try await fs.createDirectory(cur)
        } catch VfsError.alreadyExists {
        }
      }
    }
    return cur
  }

  /// Streams into a hidden temp file, then renames to a unique (never overwritten) leaf.
  static func storeFile(
    _ fs: VirtualFileSystem, dir: String, leaf: String, source: MFL2SliceStream, size: Int64
  ) async throws -> String {
    let temp = VfsPath.join(
      dir, PeerPathPolicy.tempPartName(leaf, session8: String(UUID().uuidString.prefix(8))))
    do {
      try await fs.writeFile(temp, from: source, expectedSize: size, progress: nil)
      guard source.remaining == 0 else { throw MFL2Error.connectionClosed }
      let names = Set((try await fs.list(dir)).map { $0.name.lowercased() })
      var target = VfsPath.join(dir, VfsPath.uniqueName(leaf) { names.contains($0.lowercased()) })
      do {
        try await fs.move(temp, to: target)
      } catch VfsError.alreadyExists {
        let again = Set((try await fs.list(dir)).map { $0.name.lowercased() })
        target = VfsPath.join(dir, VfsPath.uniqueName(leaf) { again.contains($0.lowercased()) })
        try await fs.move(temp, to: target)
      }
      return target
    } catch {
      try? await fs.delete(temp)
      throw error
    }
  }
}

/// `VfsReadStream` yielding exactly `length` raw bytes from the MFL2 channel.
public final class MFL2SliceStream: VfsReadStream, @unchecked Sendable {
  private let io: MFL2FrameIO
  private let length: Int64
  private let cancel: MFL2CancelToken
  private let onProgress: (Int64) -> Void
  private let lock = NSLock()
  private var consumed: Int64 = 0
  private var lastReport = Date.distantPast

  init(
    io: MFL2FrameIO, length: Int64, cancel: MFL2CancelToken,
    onProgress: @escaping (Int64) -> Void
  ) {
    self.io = io
    self.length = length
    self.cancel = cancel
    self.onProgress = onProgress
  }

  public var remaining: Int64 { lock.withLock { length - consumed } }

  public func read(maxLength: Int) async throws -> Data {
    if cancel.isCancelled { throw MFL2Error.cancelled }
    let left = remaining
    guard left > 0 else { return Data() }
    let want = Int(min(Int64(max(1, min(maxLength, MFL2Protocol.chunkBytes))), left))
    let chunk = try await io.channel.read(maxLength: want)
    if chunk.isEmpty { throw MFL2Error.connectionClosed }
    let (total, shouldReport): (Int64, Bool) = lock.withLock {
      consumed += Int64(chunk.count)
      let now = Date()
      let r = now.timeIntervalSince(lastReport) >= 0.1 || consumed == length
      if r { lastReport = now }
      return (consumed, r)
    }
    if shouldReport { onProgress(total) }
    return chunk
  }

  /// Discards the unread remainder so the next control frame stays aligned.
  public func drain() async throws {
    while remaining > 0 {
      _ = try await read(maxLength: MFL2Protocol.chunkBytes)
    }
  }

  public func close() async {}
}

// MARK: - Foundation Stream channel (CBL2CAPChannel streams / Stream.getBoundStreams)

/// Wraps an `InputStream`/`OutputStream` pair on a dedicated I/O thread with its own run loop,
/// exposing async `read`/`write` so neither the main actor nor the cooperative pool ever blocks.
public final class StreamMFL2Channel: NSObject, MFL2Channel, StreamDelegate, @unchecked Sendable {
  private struct PendingWrite {
    var data: Data
    var offset: Int
    let cont: CheckedContinuation<Void, Error>
  }

  private let input: InputStream
  private let output: OutputStream
  private let lock = NSLock()
  private var inBuffer = Data()
  private var inEOF = false
  private var failure: Error?
  private var closed = false
  private var readWaiter: (max: Int, cont: CheckedContinuation<Data, Error>)?
  private var writes: [PendingWrite] = []
  private var runLoop: CFRunLoop?
  private var thread: Thread?
  private static let maxBuffered = 1 << 20

  public init(input: InputStream, output: OutputStream, name: String = "minifile.mfl2.io") {
    self.input = input
    self.output = output
    super.init()
    let ready = DispatchSemaphore(value: 0)
    let t = Thread { [weak self] in
      guard let self = self else {
        ready.signal()
        return
      }
      self.lock.withLock { self.runLoop = CFRunLoopGetCurrent() }
      self.input.delegate = self
      self.output.delegate = self
      self.input.schedule(in: .current, forMode: .default)
      self.output.schedule(in: .current, forMode: .default)
      if self.input.streamStatus == .notOpen { self.input.open() }
      if self.output.streamStatus == .notOpen { self.output.open() }
      ready.signal()
      while !self.isClosed {
        _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.25))
      }
      self.input.remove(from: .current, forMode: .default)
      self.output.remove(from: .current, forMode: .default)
      self.input.close()
      self.output.close()
    }
    t.name = name
    t.qualityOfService = .userInitiated
    thread = t
    t.start()
    ready.wait()
  }

  private var isClosed: Bool { lock.withLock { closed } }

  private func onIOThread(_ block: @escaping () -> Void) {
    guard let rl = lock.withLock({ runLoop }) else { return }
    CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue, block)
    CFRunLoopWakeUp(rl)
  }

  public func read(maxLength: Int) async throws -> Data {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
      enum Outcome {
        case data(Data)
        case fail(Error)
        case wait
      }
      let outcome: Outcome = lock.withLock {
        if !inBuffer.isEmpty {
          let n = min(maxLength, inBuffer.count)
          let out: Data
          if n >= inBuffer.count {
            out = Data(inBuffer)
            inBuffer = Data()
          } else {
            out = Data(inBuffer.prefix(n))
            inBuffer = Data(inBuffer.dropFirst(n))
          }
          return .data(out)
        }
        if let f = failure { return .fail(f) }
        if inEOF || closed { return closed ? .fail(MFL2Error.connectionClosed) : .data(Data()) }
        readWaiter = (max(1, maxLength), cont)
        return .wait
      }
      switch outcome {
      case .data(let d):
        cont.resume(returning: d)
        onIOThread { [weak self] in self?.pumpInput() }
      case .fail(let e):
        cont.resume(throwing: e)
      case .wait:
        onIOThread { [weak self] in self?.pumpInput() }
      }
    }
  }

  public func write(_ data: Data) async throws {
    if data.isEmpty { return }
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      let err: Error? = lock.withLock {
        if let f = failure { return f }
        if closed { return MFL2Error.connectionClosed }
        writes.append(PendingWrite(data: data, offset: 0, cont: cont))
        return nil
      }
      if let e = err {
        cont.resume(throwing: e)
      } else {
        onIOThread { [weak self] in self?.pumpOutput() }
      }
    }
  }

  public func close() {
    let (waiter, pending): (CheckedContinuation<Data, Error>?, [PendingWrite]) =
      lock.withLock {
        if closed { return (nil, []) }
        closed = true
        let w = readWaiter?.cont
        readWaiter = nil
        let p = writes
        writes.removeAll()
        return (w, p)
      }
    waiter?.resume(throwing: MFL2Error.connectionClosed)
    pending.forEach { $0.cont.resume(throwing: MFL2Error.connectionClosed) }
    onIOThread {}
  }

  // MARK: I/O thread

  private func pumpInput() {
    var buf = [UInt8](repeating: 0, count: 64 * 1024)
    while input.hasBytesAvailable {
      let full = lock.withLock { inBuffer.count >= StreamMFL2Channel.maxBuffered || closed }
      if full { break }
      let n = input.read(&buf, maxLength: buf.count)
      if n > 0 {
        lock.withLock { inBuffer.append(buf, count: n) }
      } else if n == 0 {
        lock.withLock { inEOF = true }
        break
      } else {
        fail(input.streamError ?? MFL2Error.io("Bluetooth read failed"))
        return
      }
    }
    deliverToReader()
  }

  private func deliverToReader() {
    let delivery: (CheckedContinuation<Data, Error>, Result<Data, Error>)? = lock.withLock {
      guard let w = readWaiter else { return nil }
      if !inBuffer.isEmpty {
        let n = min(w.max, inBuffer.count)
        let out: Data
        if n >= inBuffer.count {
          out = Data(inBuffer)
          inBuffer = Data()
        } else {
          out = Data(inBuffer.prefix(n))
          inBuffer = Data(inBuffer.dropFirst(n))
        }
        readWaiter = nil
        return (w.cont, .success(out))
      }
      if let f = failure {
        readWaiter = nil
        return (w.cont, .failure(f))
      }
      if inEOF {
        readWaiter = nil
        return (w.cont, .success(Data()))
      }
      return nil
    }
    if let (cont, res) = delivery { cont.resume(with: res) }
  }

  private func pumpOutput() {
    while output.hasSpaceAvailable {
      let next: (Data, Int)? = lock.withLock {
        guard let w = writes.first else { return nil }
        return (w.data, w.offset)
      }
      guard let (data, offset) = next else { return }
      let remaining = data.count - offset
      let n = data.withUnsafeBytes { raw -> Int in
        guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
        return output.write(base + offset, maxLength: min(remaining, 64 * 1024))
      }
      if n < 0 {
        fail(output.streamError ?? MFL2Error.io("Bluetooth write failed"))
        return
      }
      if n == 0 { return }
      let finished: CheckedContinuation<Void, Error>? = lock.withLock {
        guard !writes.isEmpty else { return nil }
        writes[0].offset += n
        if writes[0].offset >= writes[0].data.count {
          return writes.removeFirst().cont
        }
        return nil
      }
      finished?.resume()
    }
  }

  private func fail(_ error: Error) {
    let (waiter, pending): (CheckedContinuation<Data, Error>?, [PendingWrite]) = lock.withLock {
      if failure == nil { failure = error }
      let w = readWaiter?.cont
      readWaiter = nil
      let p = writes
      writes.removeAll()
      return (w, p)
    }
    waiter?.resume(throwing: error)
    pending.forEach { $0.cont.resume(throwing: error) }
  }

  public func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
    switch eventCode {
    case .hasBytesAvailable:
      pumpInput()
    case .hasSpaceAvailable:
      pumpOutput()
    case .endEncountered:
      if aStream === input {
        pumpInput()
        lock.withLock { inEOF = true }
        deliverToReader()
      } else {
        fail(MFL2Error.connectionClosed)
      }
    case .errorOccurred:
      fail(aStream.streamError ?? MFL2Error.io("Bluetooth stream error"))
    default:
      break
    }
  }
}

// MARK: - In-memory pipe (tests / loopback)

/// One-directional in-memory byte pipe with bounded buffering (back-pressure on writers).
public final class MFL2MemoryPipe: @unchecked Sendable {
  private let lock = NSLock()
  private var buffer = Data()
  private var closed = false
  private var readers: [(Int, CheckedContinuation<Data, Error>)] = []
  private var writers: [CheckedContinuation<Void, Never>] = []
  private let capacity: Int

  public init(capacity: Int = 128 * 1024) {
    self.capacity = capacity
  }

  public func read(maxLength: Int) async throws -> Data {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
      let res: Data? = lock.withLock {
        if !buffer.isEmpty {
          let n = min(maxLength, buffer.count)
          let out = Data(buffer.prefix(n))
          buffer.removeFirst(n)
          return out
        }
        if closed { return Data() }
        readers.append((max(1, maxLength), cont))
        return nil
      }
      if let d = res {
        cont.resume(returning: d)
        wakeWriters()
      }
    }
  }

  public func write(_ data: Data) async throws {
    var offset = 0
    while offset < data.count {
      let isClosed = lock.withLock { closed }
      if isClosed { throw MFL2Error.connectionClosed }
      let accepted: Int = lock.withLock {
        let space = capacity - buffer.count
        guard space > 0 else { return 0 }
        let n = min(space, data.count - offset)
        buffer.append(data.subdata(in: (data.startIndex + offset)..<(data.startIndex + offset + n)))
        return n
      }
      if accepted == 0 {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
          let resumeNow: Bool = lock.withLock {
            if closed || buffer.count < capacity { return true }
            writers.append(c)
            return false
          }
          if resumeNow { c.resume() }
        }
        continue
      }
      offset += accepted
      serveReaders()
    }
  }

  public func close() {
    let (rs, ws): ([(Int, CheckedContinuation<Data, Error>)], [CheckedContinuation<Void, Never>]) =
      lock.withLock {
        closed = true
        let r = buffer.isEmpty ? readers : []
        if buffer.isEmpty { readers.removeAll() }
        let w = writers
        writers.removeAll()
        return (r, w)
      }
    rs.forEach { $0.1.resume(returning: Data()) }
    ws.forEach { $0.resume() }
    serveReaders()
  }

  private func serveReaders() {
    while true {
      let next: (CheckedContinuation<Data, Error>, Data)? = lock.withLock {
        guard !readers.isEmpty else { return nil }
        if !buffer.isEmpty {
          let (max, c) = readers.removeFirst()
          let n = min(max, buffer.count)
          let out = Data(buffer.prefix(n))
          buffer.removeFirst(n)
          return (c, out)
        }
        if closed {
          let (_, c) = readers.removeFirst()
          return (c, Data())
        }
        return nil
      }
      guard let (c, d) = next else { break }
      c.resume(returning: d)
    }
    wakeWriters()
  }

  private func wakeWriters() {
    let ws: [CheckedContinuation<Void, Never>] = lock.withLock {
      guard buffer.count < capacity else { return [] }
      let w = writers
      writers.removeAll()
      return w
    }
    ws.forEach { $0.resume() }
  }
}

/// Bidirectional in-memory channel endpoint built from two pipes.
public final class MFL2MemoryChannel: MFL2Channel, @unchecked Sendable {
  private let inbound: MFL2MemoryPipe
  private let outbound: MFL2MemoryPipe

  init(inbound: MFL2MemoryPipe, outbound: MFL2MemoryPipe) {
    self.inbound = inbound
    self.outbound = outbound
  }

  /// Returns two connected endpoints `(a, b)`: bytes written to `a` are read from `b` and vice versa.
  public static func pair(capacity: Int = 128 * 1024) -> (MFL2MemoryChannel, MFL2MemoryChannel) {
    let ab = MFL2MemoryPipe(capacity: capacity)
    let ba = MFL2MemoryPipe(capacity: capacity)
    return (
      MFL2MemoryChannel(inbound: ba, outbound: ab), MFL2MemoryChannel(inbound: ab, outbound: ba)
    )
  }

  public func read(maxLength: Int) async throws -> Data {
    try await inbound.read(maxLength: maxLength)
  }

  public func write(_ data: Data) async throws {
    try await outbound.write(data)
  }

  public func close() {
    inbound.close()
    outbound.close()
  }
}
