import AVFoundation
import AVKit
import Photos
import PhotosUI
import SwiftUI
import UIKit

/// Immersive pure-black full-screen media viewer for PhotoKit gallery items.
/// - Single tap toggles floating dark frosted-glass top/bottom chrome
/// - Horizontal paging, pinch/double-tap zoom (1x-8x, `preferredImageDynamicRange = .high`),
///   drag-down dismiss
/// - Live Photo playback via `PHLivePhotoView`
/// - Video playback via `AVPlayer` (never auto-plays; explicit centered Play button)
/// - Circular iCloud download progress ring (LuminousStorageRing styling) with Cancel
struct MediaViewerScreen: View {
  @EnvironmentObject var model: AppModel
  @EnvironmentObject var chrome: LuminousChromeState
  @Environment(\.dismiss) private var dismiss
  @ObservedObject private var l10n = L10nStore.shared

  let items: [GalleryItem]
  let initialIndex: Int
  @ObservedObject var photoSource: PhotoLibrarySource
  let onSend: (GalleryItem) -> Void
  let onShare: (GalleryItem) -> Void
  let onCopyTo: (GalleryItem) -> Void
  let onEdit: (GalleryItem) -> Void
  let onDelete: (GalleryItem) -> Void

  @State private var currentIndex: Int
  @State private var showChrome = true
  @State private var showDetails = false
  @State private var dragOffsetY: CGFloat = 0
  @State private var isZoomed = false

  /// Caps the `TabView` page count to a centered window around `currentIndex` so 50k-item libraries
  /// never instantiate 50k SwiftUI page views, while retaining seamless paging around the active
  /// item.
  private static let maxWindowRadius = 40

  private var visibleWindowIndices: Range<Int> {
    guard !items.isEmpty else { return 0..<0 }
    if items.count <= Self.maxWindowRadius * 2 + 1 {
      return 0..<items.count
    }
    let lo = max(0, currentIndex - Self.maxWindowRadius)
    let hi = min(items.count, currentIndex + Self.maxWindowRadius + 1)
    return lo..<hi
  }

  init(
    items: [GalleryItem],
    initialIndex: Int,
    photoSource: PhotoLibrarySource,
    onSend: @escaping (GalleryItem) -> Void,
    onShare: @escaping (GalleryItem) -> Void,
    onCopyTo: @escaping (GalleryItem) -> Void,
    onEdit: @escaping (GalleryItem) -> Void,
    onDelete: @escaping (GalleryItem) -> Void
  ) {
    self.items = items
    self.initialIndex = initialIndex
    self.photoSource = photoSource
    self.onSend = onSend
    self.onShare = onShare
    self.onCopyTo = onCopyTo
    self.onEdit = onEdit
    self.onDelete = onDelete
    _currentIndex = State(initialValue: min(max(0, initialIndex), max(0, items.count - 1)))
  }

  private var currentItem: GalleryItem? {
    guard currentIndex >= 0 && currentIndex < items.count else { return nil }
    return items[currentIndex]
  }

  var body: some View {
    let _ = l10n.resolved
    ZStack {
      Color.black.ignoresSafeArea()

      if items.isEmpty {
        VStack(spacing: 12) {
          Image(systemName: "exclamationmark.triangle")
            .font(.largeTitle)
            .foregroundStyle(.white.opacity(0.7))
          Text(L10n.tr(.galleryItemUnavailable))
            .font(.headline)
            .foregroundStyle(.white)
          Button(L10n.tr(.close)) { dismiss() }
            .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))
        }
      } else {
        TabView(selection: $currentIndex) {
          ForEach(visibleWindowIndices, id: \.self) { idx in
            let item = items[idx]
            MediaViewerPage(
              item: item,
              isNearbyActive: abs(idx - currentIndex) <= 1,
              isCurrentPage: idx == currentIndex,
              photoSource: photoSource,
              onSingleTap: {
                withAnimation(.easeInOut(duration: 0.2)) { showChrome.toggle() }
              },
              onZoomStateChanged: { zoomed in
                if idx == currentIndex { isZoomed = zoomed }
              },
              onOfflineError: { msg in model.show(msg) }
            )
            .tag(idx)
          }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .onChange(of: currentIndex) { _, _ in
          isZoomed = false
        }
        .offset(y: dragOffsetY)
        .simultaneousGesture(
          DragGesture(minimumDistance: 24)
            .onChanged { val in
              guard !isZoomed else { return }
              if val.translation.height > 0
                && abs(val.translation.height) > abs(val.translation.width) * 1.4
              {
                dragOffsetY = val.translation.height
              }
            }
            .onEnded { val in
              guard !isZoomed else {
                dragOffsetY = 0
                return
              }
              if dragOffsetY > 110 {
                dismiss()
              } else {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                  dragOffsetY = 0
                }
              }
            }
        )
      }

      if showChrome, let item = currentItem {
        VStack {
          topOverlayBar(for: item)
          Spacer()
          bottomActionBar(for: item)
        }
        .transition(.opacity)
      }
    }
    .statusBarHidden(!showChrome)
    .sheet(isPresented: $showDetails) {
      if let item = currentItem {
        GalleryItemDetailsSheet(
          item: item,
          photoSource: photoSource,
          customNames: model.settings.galleryCustomPlaceNames
        )
        .presentationDetents([.medium])
      }
    }
  }

  private func topOverlayBar(for item: GalleryItem) -> some View {
    HStack(spacing: 10) {
      Button {
        dismiss()
      } label: {
        Image(systemName: "xmark")
          .font(.subheadline.weight(.bold))
          .foregroundStyle(.white)
          .frame(width: 34, height: 34)
          .background(Color.black.opacity(0.45), in: Circle())
      }
      .buttonStyle(.plain)

      VStack(alignment: .leading, spacing: 1) {
        Text(item.bestDate.formatted(date: .abbreviated, time: .shortened))
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.white)
          .lineLimit(1)
        Text("\(currentIndex + 1) / \(items.count)")
          .font(.caption2.monospacedDigit())
          .foregroundStyle(.white.opacity(0.72))
      }

      Spacer()

      Button {
        showDetails = true
      } label: {
        Image(systemName: "info.circle")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.white)
          .frame(width: 34, height: 34)
          .background(Color.black.opacity(0.45), in: Circle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(L10n.tr(.info))
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .background {
      Capsule()
        .fill(.ultraThinMaterial)
        .environment(\.colorScheme, .dark)
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75))
    }
    .padding(.horizontal, 14)
    .padding(.top, 8)
  }

  private func bottomActionBar(for item: GalleryItem) -> some View {
    HStack(spacing: 6) {
      viewerDockBtn(
        title: L10n.tr(.send), icon: "dot.radiowaves.left.and.right",
        tint: Color(red: 147 / 255, green: 197 / 255, blue: 253 / 255)
      ) {
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { onSend(item) }
      }
      viewerDockBtn(title: L10n.tr(.share), icon: "square.and.arrow.up") {
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { onShare(item) }
      }
      viewerDockBtn(title: L10n.tr(.galleryEdit), icon: "slider.horizontal.3") {
        onEdit(item)
      }
      viewerDockBtn(title: L10n.tr(.dockCopyTo), icon: "folder.badge.plus") {
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { onCopyTo(item) }
      }
      viewerDockBtn(title: L10n.tr(.delete), icon: "trash", tint: LuminousPalette.crimsonDark) {
        onDelete(item)
        dismiss()
      }
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 9)
    .background {
      Capsule()
        .fill(.ultraThinMaterial)
        .environment(\.colorScheme, .dark)
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8))
    }
    .padding(.horizontal, 16)
    .padding(.bottom, 12)
  }

  private func viewerDockBtn(
    title: String, icon: String, tint: Color = .white, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      VStack(spacing: 3) {
        Image(systemName: icon)
          .font(.system(size: 16, weight: .semibold))
        Text(title)
          .font(.system(size: 10, weight: .semibold))
          .lineLimit(1)
      }
      .foregroundStyle(tint)
      .frame(maxWidth: .infinity)
      .padding(.vertical, 5)
    }
    .buttonStyle(.plain)
  }
}

// MARK: - Single Viewer Page (Image / Live Photo / Non-Autoplay Video)

private struct MediaViewerPage: View {
  let item: GalleryItem
  /// True only for `currentIndex ± 1`; pages outside this window release hi-res bitmaps, Live
  /// Photos, and AVPlayers to keep memory bounded and prevent Jetsam crashes.
  let isNearbyActive: Bool
  let isCurrentPage: Bool
  @ObservedObject var photoSource: PhotoLibrarySource
  let onSingleTap: () -> Void
  let onZoomStateChanged: (Bool) -> Void
  let onOfflineError: (String) -> Void

  @State private var thumbnailImage: UIImage?
  @State private var hiResImage: UIImage?
  @State private var livePhoto: PHLivePhoto?
  @State private var player: AVPlayer?
  @State private var isPlayingVideo = false
  @State private var cloudProgress: Double?
  @State private var unavailable = false
  @State private var loadTask: Task<Void, Never>?

  private var shownImage: UIImage? { hiResImage ?? thumbnailImage }

  var body: some View {
    ZStack {
      Color.black

      if unavailable {
        VStack(spacing: 10) {
          Image(systemName: "photo.badge.exclamationmark")
            .font(.system(size: 36))
            .foregroundStyle(.white.opacity(0.65))
          Text(L10n.tr(.galleryItemUnavailable))
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.white.opacity(0.8))
        }
      } else if item.kind == .video {
        videoContent
      } else if let lp = livePhoto {
        LivePhotoViewerBridge(livePhoto: lp, onSingleTap: onSingleTap)
      } else if let img = shownImage {
        ZoomableImage(
          image: img,
          onSingleTap: onSingleTap,
          onZoomStateChanged: onZoomStateChanged)
      } else {
        ProgressView().tint(.white)
      }

      // Centered circular iCloud download progress ring with Cancel
      if let frac = cloudProgress {
        VStack(spacing: 10) {
          ZStack {
            Circle()
              .stroke(Color.white.opacity(0.20), lineWidth: 5)
            Circle()
              .trim(from: 0, to: max(0.05, frac))
              .stroke(
                LuminousPalette.brandGradient,
                style: StrokeStyle(lineWidth: 5, lineCap: .round)
              )
              .rotationEffect(.degrees(-90))
            Text("\(Int((frac * 100).rounded()))%")
              .font(.caption.weight(.bold).monospacedDigit())
              .foregroundStyle(.white)
          }
          .frame(width: 64, height: 64)

          Button(L10n.tr(.cancel)) {
            loadTask?.cancel()
            cloudProgress = nil
          }
          .font(.caption.weight(.semibold))
          .foregroundStyle(.white)
          .padding(.horizontal, 12)
          .padding(.vertical, 5)
          .background(Color.black.opacity(0.55), in: Capsule())
        }
        .padding(18)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .environment(\.colorScheme, .dark)
      }
    }
    .onAppear {
      if isNearbyActive { startLoading() }
    }
    .onChange(of: isNearbyActive) { _, nearby in
      if nearby {
        startLoading()
      } else {
        releaseHeavyResources()
      }
    }
    .onChange(of: isCurrentPage) { _, current in
      if !current {
        player?.pause()
        isPlayingVideo = false
      }
    }
    .onDisappear {
      releaseHeavyResources()
    }
  }

  private func releaseHeavyResources() {
    loadTask?.cancel()
    loadTask = nil
    cloudProgress = nil
    hiResImage = nil
    livePhoto = nil
    player?.pause()
    player = nil
    isPlayingVideo = false
  }

  @ViewBuilder private var videoContent: some View {
    if isPlayingVideo, let player = player {
      VideoPlayer(player: player)
        .ignoresSafeArea()
    } else {
      ZStack {
        if let poster = shownImage {
          Image(uiImage: poster)
            .resizable()
            .scaledToFit()
            .onTapGesture { onSingleTap() }
        }
        // Explicit centered Play button (never auto-plays!)
        Button {
          startVideoPlayback()
        } label: {
          ZStack {
            Circle()
              .fill(.ultraThinMaterial)
              .environment(\.colorScheme, .dark)
              .overlay(Circle().strokeBorder(Color.white.opacity(0.28), lineWidth: 1))
            Image(systemName: "play.fill")
              .font(.system(size: 28, weight: .bold))
              .foregroundStyle(.white)
              .offset(x: 2)
          }
          .frame(width: 72, height: 72)
          .shadow(color: Color.black.opacity(0.45), radius: 14, x: 0, y: 6)
        }
        .buttonStyle(.plain)
      }
    }
  }

  private func startLoading() {
    loadTask?.cancel()
    guard let assetId = item.origin.assetIdentifier,
      let asset = photoSource.asset(forLocalIdentifier: assetId)
    else {
      unavailable = true
      return
    }

    // Step 1: fast local thumbnail first (zero network)
    if thumbnailImage == nil {
      let thumbPx: CGFloat = 512
      _ = photoSource.requestThumbnail(
        for: asset, targetSize: CGSize(width: thumbPx, height: thumbPx)
      ) { img in
        if thumbnailImage == nil { thumbnailImage = img }
      }
    }

    // Step 2: for images, fetch screen-sized high-res (off-main decode, released when off-window)
    if item.kind == .image && hiResImage == nil {
      let maxPx = ThumbnailPipeline.screenMaxPixelSize()
      loadTask = Task {
        do {
          let hiRes = try await photoSource.loadFullImage(
            for: asset,
            maxPixelSize: maxPx,
            allowNetwork: true
          ) { prog in
            if prog.isFromCloud && prog.fraction < 1.0 {
              cloudProgress = prog.fraction
            }
          }
          guard !Task.isCancelled && isNearbyActive else { return }
          cloudProgress = nil
          hiResImage = hiRes
          if item.flags.contains(.livePhoto) && isCurrentPage {
            let screen = UIScreen.main.bounds.size
            let scale = UIScreen.main.scale
            let lp = await photoSource.loadLivePhoto(
              for: asset,
              targetSize: CGSize(width: screen.width * scale, height: screen.height * scale),
              allowNetwork: true)
            if !Task.isCancelled && isNearbyActive {
              livePhoto = lp
            }
          }
        } catch MediaSourceError.cancelled {
          cloudProgress = nil
        } catch {
          cloudProgress = nil
          if shownImage == nil {
            onOfflineError(L10n.tr(.galleryCloudOffline))
          }
        }
      }
    }
  }

  private func startVideoPlayback() {
    guard let assetId = item.origin.assetIdentifier,
      let asset = photoSource.asset(forLocalIdentifier: assetId)
    else {
      unavailable = true
      return
    }
    loadTask?.cancel()
    loadTask = Task {
      do {
        let playerItem = try await photoSource.loadPlayerItem(for: asset, allowNetwork: true) {
          prog in
          if prog.isFromCloud && prog.fraction < 1.0 {
            cloudProgress = prog.fraction
          }
        }
        cloudProgress = nil
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let avPlayer = AVPlayer(playerItem: playerItem)
        player = avPlayer
        isPlayingVideo = true
        avPlayer.play()
      } catch MediaSourceError.cancelled {
        cloudProgress = nil
      } catch {
        cloudProgress = nil
        onOfflineError(L10n.tr(.galleryCloudOffline))
      }
    }
  }
}

// MARK: - PHLivePhotoView Bridge

private struct LivePhotoViewerBridge: UIViewRepresentable {
  let livePhoto: PHLivePhoto
  let onSingleTap: () -> Void

  func makeUIView(context: Context) -> PHLivePhotoView {
    let view = PHLivePhotoView()
    view.contentMode = .scaleAspectFit
    view.livePhoto = livePhoto
    let tap = UITapGestureRecognizer(
      target: context.coordinator, action: #selector(Coordinator.tapped))
    view.addGestureRecognizer(tap)
    return view
  }

  func updateUIView(_ uiView: PHLivePhotoView, context: Context) {
    if uiView.livePhoto !== livePhoto {
      uiView.livePhoto = livePhoto
    }
  }

  func makeCoordinator() -> Coordinator { Coordinator(onSingleTap: onSingleTap) }

  final class Coordinator: NSObject {
    let onSingleTap: () -> Void
    init(onSingleTap: @escaping () -> Void) { self.onSingleTap = onSingleTap }
    @objc func tapped() { onSingleTap() }
  }
}

// MARK: - Gallery Item Details Sheet

private struct GalleryItemDetailsSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared
  let item: GalleryItem
  @ObservedObject var photoSource: PhotoLibrarySource
  let customNames: [String: String]

  @State private var resolvedName: String?
  @State private var resolvedSize: Int64?

  var body: some View {
    let _ = l10n.resolved
    let displayName = resolvedName ?? item.name
    let displaySize = resolvedSize ?? item.sizeBytes
    NavigationStack {
      ZStack {
        LuminousCanvasBackground()
        ScrollView {
          VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
              LuminousFileMedallion(
                name: displayName,
                isDirectory: false,
                kind: item.kind == .video ? .video : .image,
                size: 46)
              VStack(alignment: .leading, spacing: 3) {
                Text(displayName)
                  .font(.headline.weight(.bold))
                  .foregroundStyle(LuminousPalette.ink(scheme))
                  .lineLimit(2)
                Text(ByteFormat.string(displaySize))
                  .font(.caption.monospacedDigit())
                  .foregroundStyle(LuminousPalette.ink3(scheme))
              }
              Spacer()
            }
            .padding(14)
            .luminousGlassCard(cornerRadius: 20, emphasis: .strong, shadowRadius: 10)

            LazyVGrid(
              columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
              spacing: 10
            ) {
              detailTile(
                label: L10n.tr(.galleryDetailsCaptured),
                value: item.bestDate.formatted(date: .abbreviated, time: .shortened))
              if item.width > 0 && item.height > 0 {
                detailTile(
                  label: L10n.tr(.galleryDetailsResolution),
                  value: "\(item.width) × \(item.height)")
              }
              if item.kind == .video {
                detailTile(
                  label: L10n.tr(.galleryDetailsDuration),
                  value: item.formattedDuration)
              }
              if let geo = item.geo, geo.isValid {
                let place = Gazetteer.resolveLabel(
                  for: geo, language: l10n.resolved, customNames: customNames)
                detailTile(label: L10n.tr(.galleryDetailsLocation), value: place)
              }
            }
          }
          .padding(16)
        }
      }
      .navigationTitle(L10n.tr(.info))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.tr(.done)) { dismiss() }
        }
      }
      .task {
        guard let assetId = item.origin.assetIdentifier,
          let asset = photoSource.asset(forLocalIdentifier: assetId)
        else { return }
        let meta = await Task.detached(priority: .userInitiated) {
          PhotoLibrarySource.resolveMetadata(for: asset)
        }.value
        resolvedName = meta.name
        resolvedSize = meta.sizeBytes
      }
    }
  }

  private func detailTile(label: String, value: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(label)
        .font(.system(size: 10, weight: .bold))
        .tracking(0.5)
        .foregroundStyle(LuminousPalette.ink3(scheme))
      Text(value)
        .font(.footnote.weight(.semibold))
        .monospacedDigit()
        .foregroundStyle(LuminousPalette.ink(scheme))
        .lineLimit(2)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(12)
    .luminousGlassCard(cornerRadius: 15, emphasis: .standard, shadowRadius: 6)
  }
}
