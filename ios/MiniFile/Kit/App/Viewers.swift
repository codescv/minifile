import AVFoundation
import AVKit
import PDFKit
import QuickLook
import SwiftUI
import UIKit

/// Full-screen viewer: downloads remote files to a cache, then routes by file kind to the
/// built-in PDF, text, image, media, archive viewers or QuickLook.
struct FileViewerScreen: View {
  @EnvironmentObject var model: AppModel
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared
  let file: OpenedFile
  let siblings: [VfsNode]

  @State private var localURL: URL?
  @State private var streamingRequest: URLRequest?
  @State private var error: String?
  @State private var quickLook = false
  @State private var showProperties = false
  @State private var textDirty = false
  @State private var confirmDiscardChanges = false

  var body: some View {
    let _ = l10n.resolved
    ZStack {
      NavigationStack {
        ZStack {
          LuminousCanvasBackground()

          if let e = error {
            VStack(spacing: 12) {
              Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundStyle(LuminousPalette.crimson(scheme))
              Text(L10n.tr(.viewerCantOpenFile))
                .font(.headline.weight(.bold))
                .foregroundStyle(LuminousPalette.ink(scheme))
              Text(e)
                .font(.subheadline)
                .foregroundStyle(LuminousPalette.ink3(scheme))
                .multilineTextAlignment(.center)
            }
            .padding(24)
            .luminousGlassCard(cornerRadius: 22, emphasis: .standard, shadowRadius: 10)
            .padding(24)
          } else if let req = streamingRequest, let streamURL = req.url {
            MediaPlayerView(
              url: streamURL,
              isAudio: file.node.kind == .audio,
              httpHeaders: req.allHTTPHeaderFields,
              displayTitle: file.node.name
            )
          } else if let url = localURL {
            viewer(for: url)
          } else {
            VStack(spacing: 12) {
              ProgressView().tint(LuminousPalette.brandBlue)
              Text(L10n.fmt(.viewerOpeningFmt, file.node.name))
                .font(.callout)
                .foregroundStyle(LuminousPalette.ink3(scheme))
            }
          }
        }
        .navigationTitle(textDirty ? "\(file.node.name) •" : file.node.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button(L10n.tr(.close)) {
              if textDirty {
                confirmDiscardChanges = true
              } else {
                dismiss()
              }
            }
          }
          ToolbarItemGroup(placement: .primaryAction) {
            Button {
              showProperties = true
            } label: {
              Image(systemName: "info.circle")
            }
            .accessibilityLabel(L10n.tr(.actionProperties))

            if let url = localURL {
              ShareLink(item: url)
              Button {
                quickLook = true
              } label: {
                Image(systemName: "eye")
              }
              .accessibilityLabel(L10n.tr(.a11yQuickLook))
            }
          }
        }
        .sheet(isPresented: $quickLook) {
          if let url = localURL { QuickLookView(url: url).ignoresSafeArea() }
        }
        .sheet(isPresented: $showProperties) {
          PropertiesSheet(node: file.node, fs: file.item.fs)
            .environmentObject(model)
            .presentationDetents([.medium, .large])
        }
      }

      if confirmDiscardChanges {
        LuminousConfirmOverlay(
          state: LuminousConfirmModalState(
            title: L10n.tr(.viewerUnsavedTitle),
            message: L10n.fmt(.viewerDiscardMessageFmt, file.node.name),
            targetTitle: file.node.name,
            targetSubtitle: VfsPath.parent(file.node.path),
            targetBadge: LuminousFileTypeBadge.classify(
              name: file.node.name, isDirectory: false, kind: file.node.kind),
            confirmTitle: L10n.tr(.viewerDiscardBtn),
            cancelTitle: L10n.tr(.viewerKeepEditingBtn),
            isDestructive: true
          ),
          onConfirm: {
            confirmDiscardChanges = false
            dismiss()
          },
          onCancel: {
            confirmDiscardChanges = false
          }
        )
      }
    }
    .animation(.spring(response: 0.28, dampingFraction: 0.84), value: confirmDiscardChanges)
    .task {
      do {
        if file.node.kind == .video || file.node.kind == .audio,
          let provider = file.item.fs as? ICloudThumbnailProviding,
          let req = try await provider.streamingMediaRequest(for: file.item.path)
        {
          streamingRequest = req
        } else {
          localURL = try await AppModel.materialize(file.item)
        }
      } catch {
        self.error = error.localizedDescription
      }
    }
  }

  @ViewBuilder private func viewer(for url: URL) -> some View {
    switch file.node.kind {
    case .pdf:
      PDFViewerScreen(url: url, bookmarkKey: "\(file.item.fs.id)|\(file.item.path)")
    case .image:
      ImageViewer(url: url)
    case .video, .audio:
      MediaPlayerView(url: url, isAudio: file.node.kind == .audio)
    case .text:
      TextEditorView(item: file.item, url: url, isDirty: $textDirty)
    case .archive:
      ArchivePreview(item: file.item, url: url)
    default:
      if TextCodec.looksLikeText(url) {
        TextEditorView(item: file.item, url: url, isDirty: $textDirty)
      } else {
        QuickLookView(url: url)
      }
    }
  }
}

// MARK: - PDF

/// PDFKit viewer with continuous/page modes, thumbnail strip, page jump, in-document search
/// and a remembered "last read" page per file.
struct PDFViewerScreen: View {
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared
  let url: URL
  let bookmarkKey: String
  @StateObject private var state = PDFViewerState()
  @State private var showThumbs = true
  @State private var jumping = false
  @State private var searchText = ""

  var body: some View {
    let _ = l10n.resolved
    ZStack {
      VStack(spacing: 0) {
        if state.document == nil {
          ContentUnavailableView(L10n.tr(.pdfInvalid), systemImage: "doc.badge.ellipsis")
        } else {
          HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
              .font(.caption)
              .foregroundStyle(LuminousPalette.ink3(scheme))
            TextField(L10n.tr(.pdfSearchPlaceholder), text: $searchText)
              .font(.subheadline)
              .onSubmit { state.search(searchText) }
            if !state.matches.isEmpty {
              Text("\(state.matchIndex + 1)/\(state.matches.count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(LuminousPalette.ink2(scheme))
              Button {
                state.step(-1)
              } label: {
                Image(systemName: "chevron.up")
              }
              Button {
                state.step(1)
              } label: {
                Image(systemName: "chevron.down")
              }
            }
          }
          .padding(.horizontal, 12)
          .padding(.vertical, 8)
          .luminousGlassCard(cornerRadius: 14, emphasis: .standard, shadowRadius: 4)
          .padding(.horizontal, 12)
          .padding(.vertical, 6)

          PDFKitView(state: state)

          if showThumbs {
            PDFThumbnailStrip(state: state).frame(height: 64)
          }

          HStack {
            Button {
              state.continuous.toggle()
            } label: {
              Label(
                state.continuous ? L10n.tr(.pdfModeScroll) : L10n.tr(.pdfModePages),
                systemImage: state.continuous ? "arrow.up.and.down" : "book"
              )
              .font(.caption.weight(.semibold))
            }
            .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))

            Spacer()

            Button("\(state.currentPage + 1) / \(state.pageCount)") {
              jumping = true
            }
            .font(.callout.weight(.semibold).monospacedDigit())
            .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))

            Spacer()

            Button {
              showThumbs.toggle()
            } label: {
              Image(systemName: "rectangle.grid.1x2")
            }
            .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 9)
          .luminousGlassCard(cornerRadius: 20, emphasis: .strong, shadowRadius: 8)
          .padding(.horizontal, 12)
          .padding(.vertical, 8)
        }
      }

      if jumping {
        LuminousInputOverlay(
          state: LuminousInputModalState(
            title: L10n.tr(.pdfGoToPageTitle),
            message: L10n.fmt(.pdfGoToPageMsgFmt, max(1, state.pageCount)),
            placeholder: L10n.tr(.pdfPagePlaceholder),
            initialValue: "\(state.currentPage + 1)",
            submitTitle: L10n.tr(.go),
            isNumeric: true,
            iconSystemName: "book.pages"
          ),
          onSubmit: { val, _ in
            if let n = Int(val.trimmingCharacters(in: .whitespacesAndNewlines)) {
              state.go(to: n - 1)
            }
            jumping = false
          },
          onCancel: { jumping = false }
        )
      }
    }
    .animation(.spring(response: 0.26, dampingFraction: 0.84), value: jumping)
    .onAppear { state.open(url: url, bookmarkKey: bookmarkKey) }
    .onDisappear { state.saveBookmark() }
  }
}

@MainActor
final class PDFViewerState: ObservableObject {
  @Published var document: PDFDocument?
  @Published var currentPage = 0
  @Published var pageCount = 0
  @Published var continuous = true { didSet { applyMode() } }
  @Published var matches: [PDFSelection] = []
  @Published var matchIndex = 0
  weak var view: PDFView?
  private var bookmarkKey = ""

  static func bookmarkDefaultsKey(_ key: String) -> String { "pdf.lastPage.\(key)" }

  func open(url: URL, bookmarkKey: String) {
    self.bookmarkKey = bookmarkKey
    document = PDFDocument(url: url)
    pageCount = document?.pageCount ?? 0
    currentPage = min(
      max(0, UserDefaults.standard.integer(forKey: Self.bookmarkDefaultsKey(bookmarkKey))),
      max(0, pageCount - 1))
  }

  func attach(_ v: PDFView) {
    view = v
    v.document = document
    applyMode()
    if currentPage > 0, let page = document?.page(at: currentPage) {
      DispatchQueue.main.async { v.go(to: page) }
    }
  }

  func applyMode() {
    guard let v = view else { return }
    v.displayMode = continuous ? .singlePageContinuous : .singlePage
    v.usePageViewController(!continuous, withViewOptions: nil)
    v.displayDirection = continuous ? .vertical : .horizontal
    v.autoScales = true
  }

  func pageChanged() {
    guard let v = view, let page = v.currentPage, let doc = document else { return }
    currentPage = doc.index(for: page)
  }

  func go(to index: Int) {
    guard let doc = document, let page = doc.page(at: min(max(0, index), doc.pageCount - 1)) else {
      return
    }
    view?.go(to: page)
  }

  func search(_ text: String) {
    guard let doc = document, !text.isEmpty else {
      matches = []
      return
    }
    matches = doc.findString(text, withOptions: [.caseInsensitive, .diacriticInsensitive])
    matchIndex = 0
    highlight()
  }

  func step(_ delta: Int) {
    guard !matches.isEmpty else { return }
    matchIndex = (matchIndex + delta + matches.count) % matches.count
    highlight()
  }

  private func highlight() {
    guard let v = view, matchIndex < matches.count else { return }
    let sel = matches[matchIndex]
    sel.color = .systemYellow
    v.highlightedSelections = matches
    v.setCurrentSelection(sel, animate: true)
    v.go(to: sel)
  }

  func saveBookmark() {
    UserDefaults.standard.set(currentPage, forKey: Self.bookmarkDefaultsKey(bookmarkKey))
  }
}

struct PDFKitView: UIViewRepresentable {
  @ObservedObject var state: PDFViewerState

  func makeUIView(context: Context) -> PDFView {
    let v = PDFView()
    v.backgroundColor = .secondarySystemBackground
    state.attach(v)
    context.coordinator.observe(v, state: state)
    return v
  }

  func updateUIView(_ uiView: PDFView, context: Context) {}

  func makeCoordinator() -> Coordinator { Coordinator() }

  final class Coordinator: NSObject {
    private var token: NSObjectProtocol?
    func observe(_ v: PDFView, state: PDFViewerState) {
      token = NotificationCenter.default.addObserver(
        forName: .PDFViewPageChanged, object: v, queue: .main
      ) { [weak state] _ in
        MainActor.assumeIsolated { state?.pageChanged() }
      }
    }
    deinit { if let t = token { NotificationCenter.default.removeObserver(t) } }
  }
}

struct PDFThumbnailStrip: UIViewRepresentable {
  @ObservedObject var state: PDFViewerState
  func makeUIView(context: Context) -> PDFThumbnailView {
    let t = PDFThumbnailView()
    t.layoutMode = .horizontal
    t.thumbnailSize = CGSize(width: 36, height: 50)
    t.backgroundColor = .systemBackground
    t.pdfView = state.view
    return t
  }
  func updateUIView(_ t: PDFThumbnailView, context: Context) {
    if t.pdfView !== state.view { t.pdfView = state.view }
  }
}

// MARK: - Image

struct ImageViewer: View {
  @ObservedObject private var l10n = L10nStore.shared
  let url: URL
  @State private var decodedImage: UIImage?
  @State private var failed = false

  var body: some View {
    let _ = l10n.resolved
    Group {
      if let image = decodedImage {
        ZoomableImage(image: image).ignoresSafeArea(edges: .bottom).background(Color.black)
      } else if failed {
        ContentUnavailableView(L10n.tr(.imageUnsupported), systemImage: "photo")
      } else {
        ZStack {
          Color.black.ignoresSafeArea()
          ProgressView().tint(.white)
        }
      }
    }
    .task(id: url) {
      let maxPx = ThumbnailPipeline.screenMaxPixelSize()
      let targetURL = url
      let img = await Task.detached(priority: .userInitiated) {
        ThumbnailPipeline.downsampleImage(at: targetURL, maxPixelSize: maxPx)
      }.value
      if let img = img {
        decodedImage = img
        failed = false
      } else {
        failed = true
      }
    }
  }
}

/// UIScrollView-backed pinch/double-tap zoom with iOS 17 HDR dynamic range support.
struct ZoomableImage: UIViewRepresentable {
  let image: UIImage
  var onSingleTap: (() -> Void)? = nil
  var onZoomStateChanged: ((Bool) -> Void)? = nil

  func makeUIView(context: Context) -> UIScrollView {
    let scroll = UIScrollView()
    scroll.minimumZoomScale = 1
    scroll.maximumZoomScale = 8
    scroll.delegate = context.coordinator
    scroll.showsHorizontalScrollIndicator = false
    scroll.showsVerticalScrollIndicator = false
    let iv = UIImageView(image: image)
    iv.contentMode = .scaleAspectFit
    iv.preferredImageDynamicRange = .high
    iv.translatesAutoresizingMaskIntoConstraints = false
    scroll.addSubview(iv)
    NSLayoutConstraint.activate([
      iv.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
      iv.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
      iv.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
      iv.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
      iv.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
      iv.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
    ])
    context.coordinator.imageView = iv
    context.coordinator.onSingleTap = onSingleTap
    context.coordinator.onZoomStateChanged = onZoomStateChanged
    let doubleTap = UITapGestureRecognizer(
      target: context.coordinator, action: #selector(Coordinator.doubleTap(_:)))
    doubleTap.numberOfTapsRequired = 2
    scroll.addGestureRecognizer(doubleTap)

    if onSingleTap != nil {
      let singleTap = UITapGestureRecognizer(
        target: context.coordinator, action: #selector(Coordinator.singleTap(_:)))
      singleTap.numberOfTapsRequired = 1
      singleTap.require(toFail: doubleTap)
      scroll.addGestureRecognizer(singleTap)
    }
    return scroll
  }

  func updateUIView(_ uiView: UIScrollView, context: Context) {
    context.coordinator.onSingleTap = onSingleTap
    context.coordinator.onZoomStateChanged = onZoomStateChanged
    if context.coordinator.imageView?.image !== image {
      context.coordinator.imageView?.image = image
    }
  }
  func makeCoordinator() -> Coordinator { Coordinator() }

  final class Coordinator: NSObject, UIScrollViewDelegate {
    weak var imageView: UIImageView?
    var onSingleTap: (() -> Void)?
    var onZoomStateChanged: ((Bool) -> Void)?
    private var lastZoomed = false

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    func scrollViewDidZoom(_ scrollView: UIScrollView) {
      let zoomed = scrollView.zoomScale > 1.02
      if zoomed != lastZoomed {
        lastZoomed = zoomed
        onZoomStateChanged?(zoomed)
      }
    }
    @objc func singleTap(_ g: UITapGestureRecognizer) {
      onSingleTap?()
    }
    @objc func doubleTap(_ g: UITapGestureRecognizer) {
      guard let s = g.view as? UIScrollView else { return }
      if s.zoomScale > 1 {
        s.setZoomScale(1, animated: true)
      } else {
        let p = g.location(in: imageView)
        s.zoom(to: CGRect(x: p.x - 50, y: p.y - 50, width: 100, height: 100), animated: true)
      }
    }
  }
}

// MARK: - Media

struct MediaPlayerView: View {
  let url: URL
  let isAudio: Bool
  var httpHeaders: [String: String]? = nil
  var displayTitle: String? = nil
  @State private var player: AVPlayer?

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      if let p = player {
        VideoPlayer(player: p) {
          if isAudio {
            VStack {
              Image(systemName: "music.note").font(.system(size: 72)).foregroundStyle(
                .white.opacity(0.8))
              Text(displayTitle ?? url.lastPathComponent).foregroundStyle(.white).padding(.top, 8)
            }
          }
        }
      }
    }
    .onAppear {
      try? AVAudioSession.sharedInstance().setCategory(.playback)
      try? AVAudioSession.sharedInstance().setActive(true)
      let p: AVPlayer
      if let headers = httpHeaders, !headers.isEmpty {
        // Never pass cookies into AVURLAsset; only safe non-secret headers (e.g. User-Agent).
        let safeHeaders = headers.filter { $0.key.caseInsensitiveCompare("Cookie") != .orderedSame }
        let asset = AVURLAsset(
          url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": safeHeaders])
        p = AVPlayer(playerItem: AVPlayerItem(asset: asset))
      } else {
        p = AVPlayer(url: url)
      }
      player = p
      p.play()
    }
    .onDisappear { player?.pause() }
  }
}

// MARK: - Text (Concept C Screen 04)

/// Charset detection for the text viewer/editor (UTF-8/16 BOMs, GB18030, Shift-JIS, Latin-1).
enum TextCodec {
  static func decode(_ data: Data) -> (String, String.Encoding) {
    if data.starts(with: [0xEF, 0xBB, 0xBF]),
      let s = String(data: data.dropFirst(3), encoding: .utf8)
    {
      return (s, .utf8)
    }
    if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]),
      let s = String(data: data, encoding: .utf16)
    {
      return (s, .utf16)
    }
    if let s = String(data: data, encoding: .utf8) { return (s, .utf8) }
    let gb = String.Encoding(
      rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
    if let s = String(data: data, encoding: gb) { return (s, gb) }
    if let s = String(data: data, encoding: .shiftJIS) { return (s, .shiftJIS) }
    return (String(decoding: data, as: UTF8.self), .isoLatin1)
  }

  static func looksLikeText(_ url: URL) -> Bool {
    guard let h = try? FileHandle(forReadingFrom: url) else { return false }
    defer { try? h.close() }
    guard let d = try? h.read(upToCount: 4096), !d.isEmpty else { return false }
    let control = d.filter { $0 < 0x09 || ($0 > 0x0D && $0 < 0x20) }.count
    return !d.contains(0) && control * 50 < d.count
  }
}

enum EditorEncoding: String, CaseIterable, Identifiable {
  case utf8 = "UTF-8"
  case utf16 = "UTF-16"
  case isoLatin1 = "ISO-8859-1"
  case ascii = "ASCII"

  var id: String { rawValue }

  var stringEncoding: String.Encoding {
    switch self {
    case .utf8: return .utf8
    case .utf16: return .utf16
    case .isoLatin1: return .isoLatin1
    case .ascii: return .ascii
    }
  }

  static func from(_ enc: String.Encoding) -> EditorEncoding {
    switch enc {
    case .utf16: return .utf16
    case .isoLatin1: return .isoLatin1
    case .ascii: return .ascii
    default: return .utf8
    }
  }
}

enum EditorLineEnding: String, CaseIterable, Identifiable {
  case lf = "LF"
  case crlf = "CRLF"

  var id: String { rawValue }
  var separator: String { self == .crlf ? "\r\n" : "\n" }
  var label: String { rawValue }
}

struct TextEditorView: View {
  @EnvironmentObject var model: AppModel
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared
  let item: VfsItem
  let url: URL
  @Binding var isDirty: Bool

  @State private var activePath: String = ""
  @State private var rawData = Data()
  @State private var text = ""
  @State private var original = ""
  @State private var undoStack: [String] = []
  @State private var redoStack: [String] = []
  @State private var editorEncoding: EditorEncoding = .utf8
  @State private var lineEnding: EditorLineEnding = .lf
  @State private var selectedRange = NSRange(location: 0, length: 0)
  @State private var scrollToken = 0

  @State private var fontSize: CGFloat = 14
  @State private var wordWrap = true
  @State private var showLineNumbers = true
  @State private var monospaced = true
  @State private var tooLarge = false
  @State private var readOnlyMode = false

  @State private var showFindBar = false
  @State private var findQuery = ""
  @State private var replaceQuery = ""
  @State private var caseSensitive = false
  @State private var currentMatchIndex = 0

  @State private var showingSaveAs = false
  @State private var initializedDefaults = false

  private var isJsonFile: Bool {
    (activePath.isEmpty ? item.path : activePath).lowercased().hasSuffix(".json")
  }

  private var canEdit: Bool { !item.fs.isReadOnly(at: item.path) && !readOnlyMode }

  private var matchRanges: [NSRange] {
    guard showFindBar, !findQuery.isEmpty else { return [] }
    let ns = text as NSString
    var ranges: [NSRange] = []
    var start = 0
    let opts: NSString.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
    while start < ns.length {
      let r = ns.range(
        of: findQuery, options: opts, range: NSRange(location: start, length: ns.length - start))
      if r.location == NSNotFound || r.length == 0 { break }
      ranges.append(r)
      start = r.location + r.length
    }
    return ranges
  }

  private var cursorPosition: (line: Int, col: Int, totalLines: Int) {
    let utf16 = text.utf16
    let loc = min(max(0, selectedRange.location), utf16.count)
    var line = 1
    var lastNewlineOffset = -1
    var totalLines = 1
    var idx = 0
    for codeUnit in utf16 {
      if codeUnit == 0x0A {
        totalLines += 1
        if idx < loc {
          line += 1
          lastNewlineOffset = idx
        }
      }
      idx += 1
    }
    return (line, loc - lastNewlineOffset, totalLines)
  }

  var body: some View {
    let _ = l10n.resolved
    ZStack {
      VStack(spacing: 8) {
        if readOnlyMode {
          HStack {
            Text(tooLarge ? L10n.tr(.editorTooLargeReadOnly) : L10n.tr(.editorReadOnlyFile))
              .font(.caption.weight(.medium))
              .foregroundStyle(LuminousPalette.ink2(scheme))
            Spacer()
            if !item.fs.isReadOnly(at: item.path) && !tooLarge {
              Button(L10n.tr(.editorEditAnyway)) { readOnlyMode = false }
                .font(.caption.weight(.semibold))
                .foregroundStyle(LuminousPalette.brandAccentText(scheme))
            }
          }
          .padding(.horizontal, 12)
          .padding(.vertical, 7)
          .luminousGlassCard(cornerRadius: 12, emphasis: .subtle, shadowRadius: 3)
          .padding(.horizontal, 14)
        }

        // Concept C Frosted Editor Pill Bar
        editorPillBar
          .padding(.horizontal, 14)

        if showFindBar {
          findAndReplaceBar
            .padding(.horizontal, 14)
            .transition(.move(edge: .top).combined(with: .opacity))
        }

        // Frosted Glass Code Surface + Status Footer
        VStack(spacing: 0) {
          CodeTextView(
            text: Binding(
              get: { text },
              set: { applyEdit($0) }),
            selectedRange: $selectedRange,
            scrollToken: scrollToken,
            fontSize: fontSize,
            monospaced: monospaced,
            wordWrap: wordWrap,
            showLineNumbers: showLineNumbers,
            isEditable: canEdit
          )
          .frame(maxWidth: .infinity, maxHeight: .infinity)

          Divider().overlay(LuminousPalette.divider(scheme))
          statusBar
        }
        .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 8)
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
      }
      .padding(.top, 6)

      if showingSaveAs {
        let currentName = VfsPath.name(activePath.isEmpty ? item.path : activePath)
        LuminousInputOverlay(
          state: LuminousInputModalState(
            title: L10n.tr(.editorSaveAsTitle),
            message: VfsPath.parent(activePath.isEmpty ? item.path : activePath),
            placeholder: L10n.tr(.modalFileNamePlaceholder),
            initialValue: currentName,
            submitTitle: L10n.tr(.save),
            iconSystemName: "square.and.arrow.down"
          ),
          onSubmit: { name, _ in
            showingSaveAs = false
            saveAs(name: name)
          },
          onCancel: { showingSaveAs = false }
        )
      }
    }
    .animation(.spring(response: 0.25, dampingFraction: 0.84), value: showFindBar)
    .animation(.spring(response: 0.26, dampingFraction: 0.84), value: showingSaveAs)
    .onChange(of: text) { _, _ in
      isDirty = (text != original)
    }
    .onDisappear {
      isDirty = false
    }
    .task {
      if !initializedDefaults {
        initializedDefaults = true
        fontSize = CGFloat(min(28, max(10, model.settings.editorFontSize)))
        wordWrap = model.settings.editorWrap
        showLineNumbers = model.settings.editorLineNumbers
      }
      load()
    }
  }

  private var editorPillBar: some View {
    HStack(spacing: 5) {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 5) {
          if isJsonFile && canEdit {
            editorToolPill(
              title: L10n.tr(.editorPrettyJson),
              icon: "curlybraces",
              active: true
            ) {
              prettyPrintJson()
            }
          }

          editorToolPill(title: L10n.tr(.editorFind), icon: "magnifyingglass", active: showFindBar)
          {
            showFindBar.toggle()
          }

          editorToolPill(title: L10n.tr(.editorWrap), icon: "text.word.spacing", active: wordWrap) {
            wordWrap.toggle()
          }

          Button {
            undo()
          } label: {
            Image(systemName: "arrow.uturn.backward")
              .font(.caption.weight(.semibold))
              .foregroundStyle(LuminousPalette.ink2(scheme))
              .padding(.horizontal, 8)
              .padding(.vertical, 6)
          }
          .buttonStyle(.plain)
          .disabled(undoStack.isEmpty || !canEdit)
          .opacity(undoStack.isEmpty || !canEdit ? 0.35 : 1)

          Button {
            redo()
          } label: {
            Image(systemName: "arrow.uturn.forward")
              .font(.caption.weight(.semibold))
              .foregroundStyle(LuminousPalette.ink2(scheme))
              .padding(.horizontal, 8)
              .padding(.vertical, 6)
          }
          .buttonStyle(.plain)
          .disabled(redoStack.isEmpty || !canEdit)
          .opacity(redoStack.isEmpty || !canEdit ? 0.35 : 1)

          Menu {
            Section(L10n.tr(.editorMenuView)) {
              Button(
                L10n.fmt(.editorIncreaseFontFmt, Int(fontSize)),
                systemImage: "textformat.size.larger"
              ) {
                fontSize = min(28, fontSize + 1)
              }
              Button(
                L10n.fmt(.editorDecreaseFontFmt, Int(fontSize)),
                systemImage: "textformat.size.smaller"
              ) {
                fontSize = max(10, fontSize - 1)
              }
              Toggle(L10n.tr(.editorLineNumbers), isOn: $showLineNumbers)
              Toggle(L10n.tr(.editorWordWrap), isOn: $wordWrap)
              Toggle(L10n.tr(.editorMonospacedFont), isOn: $monospaced)
            }
            Picker(
              L10n.tr(.editorEncoding),
              selection: Binding(
                get: { editorEncoding },
                set: { switchEncoding($0) })
            ) {
              ForEach(EditorEncoding.allCases) { enc in
                Text(enc.rawValue).tag(enc)
              }
            }
            Picker(L10n.tr(.editorLineEndings), selection: $lineEnding) {
              ForEach(EditorLineEnding.allCases) { eol in
                Text(eol == .lf ? "LF (\\n)" : "CRLF (\\r\\n)").tag(eol)
              }
            }
            if !item.fs.isReadOnly(at: item.path) && !tooLarge {
              Button(L10n.tr(.editorSaveAsEllipsis), systemImage: "square.and.arrow.down") {
                showingSaveAs = true
              }
            }
          } label: {
            Image(systemName: "ellipsis.circle")
              .font(.caption.weight(.semibold))
              .foregroundStyle(LuminousPalette.ink2(scheme))
              .padding(.horizontal, 8)
              .padding(.vertical, 6)
          }
        }
      }

      if !item.fs.isReadOnly(at: item.path) && !tooLarge {
        Button(L10n.tr(.save)) { save() }
          .buttonStyle(LuminousPrimaryButtonStyle(isCompact: true))
          .disabled(!isDirty)
          .opacity(isDirty ? 1 : 0.45)
      }
    }
    .padding(5)
    .luminousGlassCard(cornerRadius: 999, emphasis: .standard, shadowRadius: 6)
  }

  private func editorToolPill(
    title: String, icon: String, active: Bool, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 4) {
        Image(systemName: icon)
          .font(.system(size: 11, weight: .semibold))
        Text(title)
          .font(.system(size: 11, weight: .semibold))
      }
      .foregroundStyle(
        active ? LuminousPalette.brandAccentText(scheme) : LuminousPalette.ink2(scheme)
      )
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
      .background(
        active
          ? LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.24 : 0.15)
          : Color.clear,
        in: Capsule()
      )
    }
    .buttonStyle(.plain)
  }

  private var findAndReplaceBar: some View {
    VStack(spacing: 8) {
      HStack(spacing: 6) {
        TextField(L10n.tr(.editorFind), text: $findQuery)
          .font(.subheadline)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .luminousTextField()
          .onChange(of: findQuery) { _, _ in currentMatchIndex = 0 }

        Button {
          caseSensitive.toggle()
          currentMatchIndex = 0
        } label: {
          Text("Aa")
            .font(.caption.bold())
            .foregroundStyle(
              caseSensitive ? LuminousPalette.brandAccentText(scheme) : LuminousPalette.ink2(scheme)
            )
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(
              caseSensitive
                ? LuminousPalette.brandBlue.opacity(0.18) : LuminousPalette.pillMuted(scheme),
              in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)

        let count = matchRanges.count
        Text(count == 0 ? "0/0" : "\(min(currentMatchIndex + 1, count))/\(count)")
          .font(.caption.monospacedDigit())
          .foregroundStyle(LuminousPalette.ink3(scheme))
          .frame(minWidth: 34)

        Button {
          jumpToMatch(currentMatchIndex - 1)
        } label: {
          Image(systemName: "chevron.up")
        }
        .disabled(count == 0)

        Button {
          jumpToMatch(currentMatchIndex + 1)
        } label: {
          Image(systemName: "chevron.down")
        }
        .disabled(count == 0)

        Button {
          showFindBar = false
        } label: {
          Image(systemName: "xmark.circle.fill")
            .foregroundStyle(LuminousPalette.ink4(scheme))
        }
      }

      if canEdit {
        HStack(spacing: 6) {
          TextField(L10n.tr(.editorReplaceWith), text: $replaceQuery)
            .font(.subheadline)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .luminousTextField()
          Button(L10n.tr(.editorReplace)) { replaceCurrent() }
            .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))
            .disabled(matchRanges.isEmpty)
          Button(L10n.tr(.all)) { replaceAll() }
            .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))
            .disabled(matchRanges.isEmpty)
        }
      }
    }
    .padding(10)
    .luminousGlassCard(cornerRadius: 16, emphasis: .strong, shadowRadius: 8)
  }

  private var statusBar: some View {
    let pos = cursorPosition
    return HStack(spacing: 6) {
      Text(
        L10n.fmt(
          .editorStatusBarFmt,
          pos.line,
          pos.col,
          pos.totalLines,
          editorEncoding.rawValue,
          lineEnding.label)
      )
      .font(.system(size: 10.5, design: .monospaced))
      .foregroundStyle(LuminousPalette.ink3(scheme))
      .lineLimit(1)
      Spacer()
      if isDirty {
        Text(L10n.tr(.editorModified))
          .font(.system(size: 10.5, weight: .bold, design: .monospaced))
          .foregroundStyle(LuminousPalette.coral)
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 7)
    .background(LuminousPalette.glassFill(scheme, emphasis: .subtle))
  }

  private func applyEdit(_ newText: String) {
    guard newText != text else { return }
    undoStack.append(text)
    if undoStack.count > 100 { undoStack.removeFirst() }
    redoStack.removeAll()
    text = newText
  }

  private func undo() {
    guard let prev = undoStack.popLast() else { return }
    redoStack.append(text)
    text = prev
    selectedRange = NSRange(
      location: min(selectedRange.location, (prev as NSString).length), length: 0)
  }

  private func redo() {
    guard let next = redoStack.popLast() else { return }
    undoStack.append(text)
    text = next
    selectedRange = NSRange(
      location: min(selectedRange.location, (next as NSString).length), length: 0)
  }

  private func jumpToMatch(_ idx: Int) {
    let matches = matchRanges
    guard !matches.isEmpty else { return }
    let wrapped = ((idx % matches.count) + matches.count) % matches.count
    currentMatchIndex = wrapped
    selectedRange = matches[wrapped]
    scrollToken &+= 1
  }

  private func replaceCurrent() {
    let matches = matchRanges
    guard !matches.isEmpty else { return }
    let idx = min(max(0, currentMatchIndex), matches.count - 1)
    let r = matches[idx]
    let ns = text as NSString
    let updated = ns.replacingCharacters(in: r, with: replaceQuery)
    applyEdit(updated)
    selectedRange = NSRange(location: r.location + (replaceQuery as NSString).length, length: 0)
  }

  private func replaceAll() {
    guard !findQuery.isEmpty else { return }
    let opts: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
    let updated = text.replacingOccurrences(of: findQuery, with: replaceQuery, options: opts)
    applyEdit(updated)
  }

  private func prettyPrintJson() {
    guard let data = text.data(using: .utf8),
      let obj = try? JSONSerialization.jsonObject(with: data),
      let formatted = try? JSONSerialization.data(
        withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    else {
      model.show(L10n.tr(.toastInvalidJson))
      return
    }
    let str = String(decoding: formatted, as: UTF8.self) + "\n"
    applyEdit(str)
  }

  private func switchEncoding(_ newEnc: EditorEncoding) {
    editorEncoding = newEnc
    guard !isDirty, !rawData.isEmpty else { return }
    let decoded =
      String(data: rawData, encoding: newEnc.stringEncoding)
      ?? String(decoding: rawData, as: UTF8.self)
    let normalized = decoded.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(
      of: "\r", with: "\n")
    text = normalized
    original = normalized
    undoStack.removeAll()
    redoStack.removeAll()
  }

  private func load() {
    activePath = item.path
    guard let h = try? FileHandle(forReadingFrom: url) else { return }
    defer { try? h.close() }
    let data = (try? h.read(upToCount: 2 * 1024 * 1024 + 1)) ?? Data()
    tooLarge = data.count > 2 * 1024 * 1024
    readOnlyMode = tooLarge || item.fs.isReadOnly(at: item.path)
    let slice = tooLarge ? Data(data.prefix(2 * 1024 * 1024)) : data
    rawData = slice
    let (decoded, enc) = TextCodec.decode(slice)
    lineEnding = decoded.contains("\r\n") ? .crlf : .lf
    let normalized = decoded.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(
      of: "\r", with: "\n")
    text = normalized
    original = normalized
    editorEncoding = EditorEncoding.from(enc)
    undoStack.removeAll()
    redoStack.removeAll()
    isDirty = false
  }

  private func encodedData() -> Data {
    let outputText =
      lineEnding == .crlf ? text.replacingOccurrences(of: "\n", with: "\r\n") : text
    return outputText.data(using: editorEncoding.stringEncoding) ?? Data(outputText.utf8)
  }

  private func save() {
    let data = encodedData()
    let targetPath = activePath.isEmpty ? item.path : activePath
    let fs = item.fs
    Task {
      do {
        try await fs.writeData(targetPath, data)
        if targetPath == item.path { try? data.write(to: url) }
        rawData = data
        original = text
        isDirty = false
        NotificationCenter.default.post(name: .miniFileDidChange, object: nil)
        model.show(L10n.tr(.toastSaved))
      } catch {
        model.show(L10n.fmt(.toastSaveFailedFmt, error.localizedDescription))
      }
    }
  }

  private func saveAs(name: String) {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard VfsPath.isValidName(trimmed) else {
      model.show(L10n.tr(.errInvalidFileName))
      return
    }
    let dir = VfsPath.parent(activePath.isEmpty ? item.path : activePath)
    let destPath = VfsPath.join(dir, trimmed)
    let data = encodedData()
    let fs = item.fs
    Task {
      do {
        try await fs.writeData(destPath, data)
        activePath = destPath
        rawData = data
        original = text
        isDirty = false
        NotificationCenter.default.post(name: .miniFileDidChange, object: nil)
        model.show(L10n.fmt(.toastSavedAsFmt, trimmed))
      } catch {
        model.show(L10n.fmt(.toastSaveAsFailedFmt, error.localizedDescription))
      }
    }
  }
}

/// TextKit-1 `UITextView` subclass drawing optional line numbers in a left gutter and supporting
/// word-wrap toggle + programmatic range scroll for Find & Replace.
final class LineNumberUITextView: UITextView {
  var showLineNumbers = true {
    didSet {
      if oldValue != showLineNumbers {
        updateInsets()
        setNeedsDisplay()
      }
    }
  }

  override init(frame: CGRect, textContainer: NSTextContainer?) {
    super.init(frame: frame, textContainer: textContainer)
    // Accessing layoutManager ensures TextKit 1 for deterministic glyph line enumeration.
    _ = self.layoutManager
    contentMode = .redraw
    updateInsets()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func updateInsets() {
    let left: CGFloat = showLineNumbers ? 44 : 10
    textContainerInset = UIEdgeInsets(top: 12, left: left, bottom: 12, right: 10)
  }

  override func draw(_ rect: CGRect) {
    super.draw(rect)
    guard showLineNumbers else { return }
    let gutterWidth: CGFloat = 38
    guard let ctx = UIGraphicsGetCurrentContext() else { return }
    let isDark = traitCollection.userInterfaceStyle == .dark
    let gutterColor =
      isDark
      ? UIColor.white.withAlphaComponent(0.03)
      : UIColor(red: 15 / 255, green: 23 / 255, blue: 42 / 255, alpha: 0.03)
    ctx.setFillColor(gutterColor.cgColor)
    ctx.fill(CGRect(x: bounds.minX, y: rect.minY, width: gutterWidth, height: rect.height))
    ctx.setStrokeColor(UIColor.separator.withAlphaComponent(0.45).cgColor)
    ctx.setLineWidth(0.5)
    ctx.move(to: CGPoint(x: bounds.minX + gutterWidth, y: rect.minY))
    ctx.addLine(to: CGPoint(x: bounds.minX + gutterWidth, y: rect.maxY))
    ctx.strokePath()

    let nsText = (text ?? "") as NSString
    let textRect = rect.offsetBy(dx: -textContainerInset.left, dy: -textContainerInset.top)
    let glyphRange = layoutManager.glyphRange(forBoundingRect: textRect, in: textContainer)
    let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)

    var lineNum = 1
    if charRange.location > 0 {
      let prefixLen = min(charRange.location, nsText.length)
      for i in 0..<prefixLen where nsText.character(at: i) == 0x0A {
        lineNum += 1
      }
    }

    let fontSize = max(10, (font?.pointSize ?? 14) - 2)
    let attrs: [NSAttributedString.Key: Any] = [
      .font: UIFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .regular),
      .foregroundColor: UIColor.tertiaryLabel,
    ]

    layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) {
      [weak self] fragRect, _, _, fragGlyphRange, _ in
      guard let self = self else { return }
      let fragCharRange = self.layoutManager.characterRange(
        forGlyphRange: fragGlyphRange, actualGlyphRange: nil)
      let isLineStart =
        fragCharRange.location == 0
        || (fragCharRange.location <= nsText.length
          && nsText.character(at: fragCharRange.location - 1) == 0x0A)
      if isLineStart {
        let label = "\(lineNum)" as NSString
        let size = label.size(withAttributes: attrs)
        let y = fragRect.minY + self.textContainerInset.top + (fragRect.height - size.height) / 2
        let x = bounds.minX + gutterWidth - size.width - 6
        label.draw(at: CGPoint(x: x, y: y), withAttributes: attrs)
        lineNum += 1
      }
    }
  }
}

struct CodeTextView: UIViewRepresentable {
  @Binding var text: String
  @Binding var selectedRange: NSRange
  let scrollToken: Int
  let fontSize: CGFloat
  let monospaced: Bool
  let wordWrap: Bool
  let showLineNumbers: Bool
  let isEditable: Bool

  func makeUIView(context: Context) -> LineNumberUITextView {
    let tv = LineNumberUITextView()
    tv.delegate = context.coordinator
    tv.autocorrectionType = .no
    tv.autocapitalizationType = .none
    tv.smartQuotesType = .no
    tv.smartDashesType = .no
    tv.smartInsertDeleteType = .no
    tv.backgroundColor = .clear
    tv.alwaysBounceVertical = true
    applyConfig(tv, context: context)
    return tv
  }

  func updateUIView(_ tv: LineNumberUITextView, context: Context) {
    context.coordinator.parent = self
    applyConfig(tv, context: context)
  }

  private func applyConfig(_ tv: LineNumberUITextView, context: Context) {
    let desiredFont =
      monospaced
      ? UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
      : UIFont.systemFont(ofSize: fontSize)
    if tv.font != desiredFont { tv.font = desiredFont }
    tv.isEditable = isEditable
    tv.showLineNumbers = showLineNumbers
    tv.textContainer.widthTracksTextView = wordWrap
    if wordWrap {
      let width = max(
        120, tv.bounds.width - tv.textContainerInset.left - tv.textContainerInset.right)
      if tv.textContainer.size.width != width {
        tv.textContainer.size = CGSize(width: width, height: .greatestFiniteMagnitude)
      }
    } else {
      tv.textContainer.size = CGSize(
        width: CGFloat(100_000), height: CGFloat.greatestFiniteMagnitude)
    }

    if tv.text != text {
      context.coordinator.isProgrammaticUpdate = true
      tv.text = text
      context.coordinator.isProgrammaticUpdate = false
    }
    let len = (tv.text as NSString).length
    let clampedLoc = min(max(0, selectedRange.location), len)
    let clampedLen = min(max(0, selectedRange.length), len - clampedLoc)
    let clampedRange = NSRange(location: clampedLoc, length: clampedLen)
    if tv.selectedRange != clampedRange {
      context.coordinator.isProgrammaticUpdate = true
      tv.selectedRange = clampedRange
      context.coordinator.isProgrammaticUpdate = false
    }
    if context.coordinator.lastScrollToken != scrollToken {
      context.coordinator.lastScrollToken = scrollToken
      tv.scrollRangeToVisible(clampedRange)
    }
    tv.setNeedsDisplay()
  }

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  final class Coordinator: NSObject, UITextViewDelegate {
    var parent: CodeTextView
    var isProgrammaticUpdate = false
    var lastScrollToken = 0

    init(_ parent: CodeTextView) { self.parent = parent }

    func textViewDidChange(_ textView: UITextView) {
      guard !isProgrammaticUpdate else { return }
      parent.text = textView.text
      textView.setNeedsDisplay()
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
      guard !isProgrammaticUpdate else { return }
      let range = textView.selectedRange
      if parent.selectedRange != range {
        DispatchQueue.main.async {
          self.parent.selectedRange = range
        }
      }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
      scrollView.setNeedsDisplay()
    }
  }
}

// MARK: - Archive

struct ArchivePreview: View {
  @EnvironmentObject var model: AppModel
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared
  let item: VfsItem
  let url: URL
  @State private var entries: [ZipEntry] = []
  @State private var totalUncompressed: UInt64 = 0
  @State private var selectedNames = Set<String>()
  @State private var selecting = false
  @State private var error: String?

  private var unsafeEntries: [ZipEntry] {
    entries.filter { VfsPath.safeRelativePath($0.name) == nil }
  }

  private var safeEntryNames: Set<String> {
    Set(entries.filter { VfsPath.safeRelativePath($0.name) != nil }.map(\.name))
  }

  var body: some View {
    let _ = l10n.resolved
    ZStack(alignment: .bottom) {
      VStack(spacing: 8) {
        if !entries.isEmpty {
          HStack {
            Text(
              L10n.fmt(
                .archiveSummaryFmt, entries.count,
                ByteFormat.string(Int64(clamping: totalUncompressed)))
            )
            .font(.caption.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(LuminousPalette.ink3(scheme))
            Spacer()
            if !item.fs.isReadOnly(at: item.path) {
              if selecting {
                Button(
                  selectedNames.count == safeEntryNames.count ? L10n.tr(.none) : L10n.tr(.all)
                ) {
                  selectedNames =
                    selectedNames.count == safeEntryNames.count ? [] : safeEntryNames
                }
                .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))
                Button(L10n.tr(.done)) {
                  selecting = false
                  selectedNames.removeAll()
                }
                .buttonStyle(LuminousPrimaryButtonStyle(isCompact: true))
              } else {
                Button(L10n.tr(.select)) { selecting = true }
                  .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))
              }
            }
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 8)
          .luminousGlassCard(cornerRadius: 16, emphasis: .standard, shadowRadius: 6)
          .padding(.horizontal, 14)
        }

        if !unsafeEntries.isEmpty {
          HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(L10n.tr(.archiveUnsafeWarning))
              .font(.caption.weight(.semibold))
          }
          .foregroundStyle(.white)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 14)
          .padding(.vertical, 9)
          .background(
            LuminousPalette.crimson(scheme),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
          )
          .padding(.horizontal, 14)
        }

        ScrollView {
          LazyVStack(spacing: 7) {
            if let e = error {
              Text(e)
                .font(.caption)
                .foregroundStyle(LuminousPalette.crimson(scheme))
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .luminousGlassCard(cornerRadius: 14, emphasis: .standard, shadowRadius: 4)
            }
            ForEach(entries, id: \.name) { e in
              let isSafe = VfsPath.safeRelativePath(e.name) != nil
              let isSelected = selectedNames.contains(e.name)
              Button {
                guard isSafe && !item.fs.isReadOnly(at: item.path) else { return }
                if !selecting { selecting = true }
                if isSelected {
                  selectedNames.remove(e.name)
                } else {
                  selectedNames.insert(e.name)
                }
              } label: {
                HStack(spacing: 10) {
                  if selecting || !selectedNames.isEmpty {
                    Image(
                      systemName: isSafe
                        ? (isSelected ? "checkmark.circle.fill" : "circle")
                        : "exclamationmark.triangle"
                    )
                    .foregroundStyle(
                      isSafe
                        ? (isSelected ? LuminousPalette.brandBlue : LuminousPalette.ink4(scheme))
                        : LuminousPalette.crimson(scheme)
                    )
                  }
                  LuminousFileMedallion(
                    name: VfsPath.name(e.name),
                    isDirectory: e.isDirectory,
                    kind: FileKind.classify(name: e.name, isDirectory: e.isDirectory),
                    size: 34
                  )
                  Text(e.name)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(LuminousPalette.ink(scheme))
                    .lineLimit(1)
                    .truncationMode(.middle)
                  Spacer()
                  if !e.isDirectory {
                    Text(ByteFormat.string(Int64(clamping: e.uncompressedSize)))
                      .font(.caption2.monospacedDigit())
                      .foregroundStyle(LuminousPalette.ink3(scheme))
                  }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .luminousGlassCard(
                  cornerRadius: 14,
                  emphasis: .standard,
                  isSelected: isSelected,
                  shadowRadius: 4
                )
              }
              .buttonStyle(.plain)
            }
          }
          .padding(.horizontal, 14)
          .padding(.bottom, 92)
        }
      }
      .padding(.top, 8)

      // Floating Extract Bar
      let extractDisabled = item.fs.isReadOnly(at: VfsPath.parent(item.path))
      HStack(spacing: 10) {
        if !selectedNames.isEmpty {
          Button(L10n.tr(.archiveExtractHereShort)) {
            let chosen = selectedNames
            let node = VfsNode(path: item.path, isDirectory: false)
            model.extract(node, in: item.fs, intoSubfolder: false, onlyEntries: chosen)
            dismiss()
          }
          .buttonStyle(LuminousSecondaryButtonStyle())
          .disabled(extractDisabled)

          Button {
            let chosen = selectedNames
            let node = VfsNode(path: item.path, isDirectory: false)
            model.extract(node, in: item.fs, intoSubfolder: true, onlyEntries: chosen)
            dismiss()
          } label: {
            Text(L10n.fmt(.archiveExtractSelectedFmt, selectedNames.count))
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(LuminousPrimaryButtonStyle())
          .disabled(extractDisabled)
        } else {
          Button {
            let node = VfsNode(path: item.path, isDirectory: false)
            model.extract(node, in: item.fs, intoSubfolder: false, onlyEntries: nil)
            dismiss()
          } label: {
            Text(L10n.tr(.actionExtractHere))
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(LuminousSecondaryButtonStyle())
          .disabled(extractDisabled || entries.isEmpty)

          Button {
            let node = VfsNode(path: item.path, isDirectory: false)
            model.extract(node, in: item.fs, intoSubfolder: true, onlyEntries: nil)
            dismiss()
          } label: {
            Text(L10n.tr(.archiveExtractToFolder))
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(LuminousPrimaryButtonStyle())
          .disabled(extractDisabled || entries.isEmpty)
        }
      }
      .padding(12)
      .luminousGlassCard(cornerRadius: 22, emphasis: .strong, shadowRadius: 14)
      .padding(.horizontal, 14)
      .padding(.bottom, 10)
    }
    .task {
      do {
        let reader = try ZipArchiveReader(url: url)
        entries = reader.entries
        totalUncompressed = reader.totalUncompressedSize
      } catch {
        self.error = error.localizedDescription
      }
    }
  }
}

// MARK: - QuickLook

struct QuickLookView: UIViewControllerRepresentable {
  let url: URL
  func makeUIViewController(context: Context) -> QLPreviewController {
    let c = QLPreviewController()
    c.dataSource = context.coordinator
    return c
  }
  func updateUIViewController(_ c: QLPreviewController, context: Context) {}
  func makeCoordinator() -> Coordinator { Coordinator(url: url) }

  final class Coordinator: NSObject, QLPreviewControllerDataSource {
    let url: URL
    init(url: URL) { self.url = url }
    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
    func previewController(_ controller: QLPreviewController, previewItemAt index: Int)
      -> QLPreviewItem
    {
      url as NSURL
    }
  }
}
