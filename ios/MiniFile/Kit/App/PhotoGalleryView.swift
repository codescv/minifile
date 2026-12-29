import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Zero-RAM `Transferable` file bridge for `PhotosPickerItem` so picking multi-GB 4K videos copies
/// straight to disk instead of loading the entire payload into heap via `Data.self`. Declares
/// explicit `.movie` and `.image` representations so Live Photos resolve cleanly to single files
/// instead of Live Photo bundles.
struct PickedMediaFile: Transferable {
  let url: URL

  private static func stageCopy(from received: ReceivedTransferredFile, fallbackName: String) throws
    -> PickedMediaFile
  {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("mf-pick-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let name =
      received.file.lastPathComponent.isEmpty ? fallbackName : received.file.lastPathComponent
    let dst = dir.appendingPathComponent(name)
    try FileManager.default.copyItem(at: received.file, to: dst)
    return PickedMediaFile(url: dst)
  }

  /// Removes the staged file AND its empty `mf-pick-*` temporary parent directory.
  func cleanup() {
    let parent = url.deletingLastPathComponent()
    if parent.lastPathComponent.hasPrefix("mf-pick-") {
      try? FileManager.default.removeItem(at: parent)
    } else {
      try? FileManager.default.removeItem(at: url)
    }
  }

  static var transferRepresentation: some TransferRepresentation {
    FileRepresentation(importedContentType: .movie) { received in
      try stageCopy(from: received, fallbackName: "video.mov")
    }
    FileRepresentation(importedContentType: .image) { received in
      try stageCopy(from: received, fallbackName: "photo.jpg")
    }
  }
}

/// Photos Gallery view pushed onto the Browse `NavigationStack` when `location.fsId == "photos"`.
/// Implements Concept C Luminous Glass:
/// - Full PhotoKit authorization state machine (`NotDetermined / Authorized / Limited / Denied`)
/// - Zero-permission `PhotosPicker` fallback
/// - Single-row `LuminousSegmentedCapsule` (`All · Photos · Videos`) + `Group by` sheet + Videos
///   sort
/// - Offline-first `Places` clustering & custom rename + `Albums` drill-down
/// - Drift-free right-edge `TimelineScrubber` (> 60 items)
/// - `PhotosMultiSelectDock` + materialize-before-send + single-prompt PhotoKit deletion
struct PhotoGalleryView: View {
  @EnvironmentObject var model: AppModel
  @EnvironmentObject var services: ServicesModel
  @EnvironmentObject var chrome: LuminousChromeState
  @Environment(\.colorScheme) private var scheme
  @Environment(\.scenePhase) private var scenePhase
  @ObservedObject private var l10n = L10nStore.shared
  @ObservedObject private var photoSource = PhotoLibrarySource.shared

  /// Virtual path under `photos`: `"/"` = main library, `"/album/<id>"`, or `"/place/<id>"`.
  let path: String

  @State private var filter: MediaFilter = .all
  @State private var allItems: [GalleryItem] = []
  @State private var sections: [GallerySection] = []
  @State private var placeClusters: [PlaceCluster] = []
  @State private var albums: [GalleryAlbum] = []
  @State private var onlineResolvedLabels: [String: String] = [:]

  @State private var selecting = false
  @State private var selectedIds = Set<String>()
  @State private var isScrubbing = false
  @State private var scrubFraction: Double = 0
  @State private var scrubLabel: String = ""
  @State private var scrollRequest: GalleryScrollRequest?
  @State private var scrollRequestToken: UInt64 = 0

  @State private var showingGroupSheet = false
  @State private var viewerState: GalleryViewerPresentation?
  @State private var editingItem: GalleryItem?
  @State private var activeOutboxSession: PhotoAssetExporter.ExportSession?
  @State private var sendingItems: [VfsItem]?
  @State private var shareURLs: [URL]?
  @State private var copyToItems: [VfsItem]?
  @State private var pickerSelection: [PhotosPickerItem] = []
  @State private var showZeroPermPicker = false
  @State private var activeAlbumTitle: String?
  @State private var activePlaceClusterId: String?
  @State private var loadGeneration: UInt64 = 0
  @State private var deriveGeneration: UInt64 = 0
  @State private var lastLoadedRevision: UInt64 = .max
  @State private var loadTask: Task<Void, Never>?
  @State private var deriveTask: Task<Void, Never>?

  private var albumIdFromPath: String? {
    let comps = VfsPath.components(path)
    if comps.count == 2 && comps[0] == "album" { return comps[1] }
    return nil
  }

  private var placeIdFromPath: String? {
    let comps = VfsPath.components(path)
    if comps.count == 2 && comps[0] == "place" { return comps[1] }
    return nil
  }

  private var isDrillDown: Bool {
    albumIdFromPath != nil || placeIdFromPath != nil
  }

  private var effectiveGroupMode: GalleryGroupMode {
    if isDrillDown {
      return model.settings.galleryGroupMode.timeGranularity != nil
        ? model.settings.galleryGroupMode : .day
    }
    return model.settings.galleryGroupMode
  }

  private var filteredItemsFlat: [GalleryItem] {
    sections.flatMap(\.items)
  }

  private var selectedGalleryItems: [GalleryItem] {
    filteredItemsFlat.filter { selectedIds.contains($0.id) }
  }

  private var navTitle: String {
    if let albumTitle = activeAlbumTitle { return albumTitle }
    if let placeId = placeIdFromPath,
      let match = placeClusters.first(where: { $0.id == placeId })
    {
      return match.label
    }
    return L10n.tr(.galleryPhotos)
  }

  var body: some View {
    let _ = l10n.resolved
    galleryWithCovers
      .sheet(
        isPresented: Binding(
          get: { sendingItems != nil },
          set: {
            if !$0 {
              sendingItems = nil
              cleanupOutboxIfIdle()
            }
          })
      ) {
        SendToDeviceSheet(
          items: sendingItems ?? [],
          scratchDir: activeOutboxSession?.sessionDir,
          onRetainedScratch: {
            // Ownership transferred to ServicesModel for the full lifetime of direct or LOHS send.
            activeOutboxSession = nil
          }
        )
        .environmentObject(services)
        .environmentObject(model)
      }
      .sheet(
        isPresented: Binding(
          get: { shareURLs != nil },
          set: {
            if !$0 {
              shareURLs = nil
              cleanupOutboxIfIdle()
            }
          })
      ) {
        ActivityView(items: shareURLs ?? [])
      }
      .sheet(
        isPresented: Binding(
          get: { copyToItems != nil },
          set: {
            if !$0 {
              copyToItems = nil
              cleanupOutboxIfIdle()
            }
          })
      ) {
        DestinationPicker(move: false) { destFS, dir in
          let itemsToCopy = copyToItems ?? []
          copyToItems = nil
          let session = activeOutboxSession
          activeOutboxSession = nil
          let verb = L10n.tr(.opCopiedVerb)
          model.runOperation(title: L10n.tr(.opCopying)) { progress in
            defer { session?.cleanup() }
            let r = try await FileOperations.transfer(
              itemsToCopy, to: destFS, destDir: dir, move: false, policy: .rename,
              progress: progress)
            return AppModel.summary(r, verb: verb)
          }
          exitSelection()
        }
        .environmentObject(model)
      }
  }

  private var galleryBaseView: some View {
    ZStack(alignment: .bottom) {
      LuminousCanvasBackground()

      switch photoSource.authState {
      case .notDetermined:
        permissionExplainerView
      case .denied, .restricted:
        permissionDeniedView
      case .authorized, .limited:
        authorizedContentView
      }

      if selecting && photoSource.authState.canBrowseLibrary {
        photosMultiSelectDock
          .ignoresSafeArea(.keyboard, edges: .bottom)
          .transition(.move(edge: .bottom).combined(with: .opacity))
      }
    }
    .animation(.spring(response: 0.28, dampingFraction: 0.82), value: selecting)
    .navigationTitle(navTitle)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar { toolbarContent }
  }

  private var galleryWithLifecycle: some View {
    galleryBaseView
      .onAppear {
        photoSource.refreshAuthorizationStatus()
        chrome.hideMainDock = selecting && photoSource.authState.canBrowseLibrary
        if model.settings.rememberLastFolder {
          model.settings.lastFolder = "photos:\(path)"
        }
        reloadContent(force: false)
      }
      .onDisappear {
        loadTask?.cancel()
        deriveTask?.cancel()
        if selecting { chrome.hideMainDock = false }
      }
      .onChange(of: photoSource.authState) { _, state in
        if !state.canBrowseLibrary {
          exitSelection()
        }
        reloadContent(force: true)
      }
      .onChange(of: scenePhase) { _, phase in
        if phase == .active {
          photoSource.refreshAuthorizationStatus()
          reloadContent(force: false)
        }
      }
      .onChange(of: photoSource.revision) { _, _ in
        reloadContent(force: true)
      }
  }

  private var galleryWithDerivedTriggers: some View {
    galleryWithLifecycle
      .onChange(of: filter) { _, _ in
        rebuildDerivedViews()
      }
      .onChange(of: model.settings.galleryGroupMode) { _, _ in
        rebuildDerivedViews()
      }
      .onChange(of: model.settings.galleryVideoSort) { _, _ in
        rebuildDerivedViews()
      }
      .onChange(of: model.settings.galleryCustomPlaceNames) { _, _ in
        rebuildDerivedViews()
      }
      .onChange(of: model.settings.galleryUseOnlinePlaceNames) { _, _ in
        rebuildDerivedViews()
      }
      .onChange(of: selecting) { _, active in
        chrome.hideMainDock = active && photoSource.authState.canBrowseLibrary
        if !active { selectedIds.removeAll() }
      }
  }

  private var galleryWithCovers: some View {
    galleryWithDerivedTriggers
      .photosPicker(
        isPresented: $showZeroPermPicker,
        selection: $pickerSelection,
        maxSelectionCount: 50,
        matching: .any(of: [.images, .videos]),
        preferredItemEncoding: .current
      )
      .onChange(of: pickerSelection) { _, picked in
        guard !picked.isEmpty else { return }
        let itemsToExport = picked
        pickerSelection = []
        handleZeroPermissionPickedItems(itemsToExport)
      }
      .sheet(isPresented: $showingGroupSheet) {
        GalleryGroupOptionsSheet(
          groupMode: $model.settings.galleryGroupMode,
          density: $model.settings.galleryGridDensity,
          isDrillDown: isDrillDown
        )
        .presentationDetents([.medium])
      }
      .fullScreenCover(item: $viewerState) { state in
        MediaViewerScreen(
          items: state.items,
          initialIndex: state.initialIndex,
          photoSource: photoSource,
          onSend: { item in materializeAndSend([item]) },
          onShare: { item in materializeAndShare([item]) },
          onCopyTo: { item in materializeAndCopyTo([item]) },
          onEdit: { item in
            viewerState = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
              editingItem = item
            }
          },
          onDelete: { item in deletePhotoItems([item]) }
        )
        .environmentObject(model)
        .environmentObject(chrome)
      }
      .fullScreenCover(item: $editingItem) { item in
        MediaEditorHostView(item: item, photoSource: photoSource) {
          photoSource.reload()
        }
        .environmentObject(model)
      }
  }

  // MARK: - Toolbar

  @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
    ToolbarItemGroup(placement: .topBarTrailing) {
      if photoSource.authState.canBrowseLibrary {
        if selecting {
          let totalFlat = filteredItemsFlat.count
          Button(selectedIds.count == totalFlat && totalFlat > 0 ? L10n.tr(.none) : L10n.tr(.all)) {
            if selectedIds.count == totalFlat {
              selectedIds.removeAll()
            } else {
              selectedIds = Set(filteredItemsFlat.map(\.id))
            }
          }
          .font(.subheadline.weight(.semibold))

          Button(L10n.tr(.done)) { exitSelection() }
            .font(.subheadline.weight(.bold))
        } else if effectiveGroupMode != .place && effectiveGroupMode != .album {
          Button(L10n.tr(.select)) {
            selecting = true
          }
          .font(.subheadline.weight(.semibold))
        }
      }
    }
  }

  // MARK: - Authorized / Limited Content

  private var authorizedContentView: some View {
    VStack(spacing: 0) {
      if photoSource.authState == .limited {
        limitedAccessBanner
          .padding(.horizontal, 16)
          .padding(.top, 6)
      }

      filterAndGroupHeader
        .padding(.horizontal, 16)
        .padding(.vertical, 8)

      if effectiveGroupMode == .place && !isDrillDown {
        placesListView
      } else if effectiveGroupMode == .album && !isDrillDown {
        albumsListView
      } else if sections.isEmpty {
        emptyLibraryView
      } else {
        GeometryReader { geo in
          ZStack(alignment: .trailing) {
            GalleryGridView(
              sections: sections,
              libraryRevision: photoSource.revision,
              density: model.settings.galleryGridDensity,
              selecting: selecting,
              selectedIds: selectedIds,
              isScrubbing: isScrubbing,
              scrollRequest: scrollRequest,
              photoSource: photoSource,
              colorScheme: scheme,
              onTapItem: { item in openViewer(startingAt: item) },
              onSetItemSelected: { id, isSelected in
                if isSelected {
                  selectedIds.insert(id)
                } else {
                  selectedIds.remove(id)
                }
              },
              onEnterSelectionMode: {
                if !selecting {
                  UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                  selecting = true
                }
              },
              onEnterSelectionWithItem: { id in
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                selecting = true
                selectedIds.insert(id)
              },
              onToggleSectionSelection: { secIdx in toggleSection(secIdx) },
              onScrollFractionChanged: { frac in
                if !isScrubbing { scrubFraction = frac }
              },
              onContextAction: { action, item in
                handleContextAction(action, item: item)
              }
            )

            // Drift-free timeline scrubber when > 60 items
            let totalCount = filteredItemsFlat.count
            if totalCount > 60 {
              let cols = model.settings.galleryGridDensity.columns(
                forWidth: Double(geo.size.width), spacing: 2)
              let side = floor((geo.size.width - CGFloat(max(0, cols - 1)) * 2) / CGFloat(cols))
              let layout = TimelineLayout(
                sections: sections,
                columns: cols,
                headerHeight: 42,
                cellHeight: Double(max(44, side)),
                rowSpacing: 2,
                sectionSpacing: 10)
              TimelineScrubberView(
                fraction: $scrubFraction,
                isScrubbing: $isScrubbing,
                bubbleLabel: $scrubLabel,
                layout: layout,
                onSeek: { target in
                  scrollRequestToken &+= 1
                  scrollRequest = GalleryScrollRequest(
                    token: scrollRequestToken,
                    sectionIndex: target.sectionIndex,
                    itemIndex: target.itemIndex)
                }
              )
              .padding(.trailing, 4)
              .padding(.vertical, 16)
              .padding(.bottom, selecting ? 90 : 72)
            }
          }
        }
      }
    }
  }

  private var limitedAccessBanner: some View {
    HStack(spacing: 10) {
      Circle()
        .fill(LuminousPalette.amber)
        .frame(width: 8, height: 8)
      Text(L10n.fmt(.galleryLimitedBannerFmt, photoSource.totalCount))
        .font(.caption.weight(.semibold))
        .monospacedDigit()
        .foregroundStyle(LuminousPalette.ink(scheme))
        .lineLimit(1)
      Spacer()
      Button(L10n.tr(.galleryManage)) {
        presentLimitedManageSheet()
      }
      .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .luminousGlassCard(cornerRadius: 16, emphasis: .standard, shadowRadius: 6)
  }

  private var filterAndGroupHeader: some View {
    VStack(spacing: 8) {
      HStack(spacing: 8) {
        LuminousSegmentedCapsule(
          options: MediaFilter.allCases,
          selection: $filter
        ) { opt in
          switch opt {
          case .all: return L10n.tr(.galleryFilterAll)
          case .photos: return L10n.tr(.galleryFilterPhotos)
          case .videos: return L10n.tr(.galleryFilterVideos)
          }
        }

        Button {
          showingGroupSheet = true
        } label: {
          HStack(spacing: 4) {
            Text(groupModeLabel(effectiveGroupMode))
              .font(.caption.weight(.semibold))
              .lineLimit(1)
            Image(systemName: "chevron.down")
              .font(.system(size: 9.5, weight: .bold))
          }
          .foregroundStyle(LuminousPalette.ink2(scheme))
          .padding(.horizontal, 11)
          .padding(.vertical, 8)
          .luminousGlassCard(cornerRadius: 999, emphasis: .standard, shadowRadius: 4)
        }
        .buttonStyle(.plain)
      }

      // Videos-specific sort bar (Recent / Largest / Longest)
      if filter == .videos && effectiveGroupMode != .place && effectiveGroupMode != .album {
        HStack(spacing: 8) {
          Text(L10n.fmt(.browserItemsCountFmt, filteredItemsFlat.count))
            .font(.caption.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(LuminousPalette.ink3(scheme))
          Spacer()
          Menu {
            Picker(L10n.tr(.sortByTitle), selection: $model.settings.galleryVideoSort) {
              Text(L10n.tr(.galleryVideoSortRecent)).tag(VideoSort.recent)
              Text(L10n.tr(.galleryVideoSortLargest)).tag(VideoSort.largest)
              Text(L10n.tr(.galleryVideoSortLongest)).tag(VideoSort.longest)
            }
          } label: {
            HStack(spacing: 4) {
              Image(systemName: "arrow.up.arrow.down")
                .font(.caption2.weight(.bold))
              Text(videoSortLabel(model.settings.galleryVideoSort))
                .font(.caption.weight(.semibold))
            }
            .foregroundStyle(LuminousPalette.brandAccentText(scheme))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .luminousGlassCard(cornerRadius: 999, emphasis: .subtle, shadowRadius: 3)
          }
        }
      }
    }
  }

  // MARK: - Places View (Offline-first + Rename + 100% No-location Reconciliation)

  private var placesListView: some View {
    ScrollView {
      LazyVStack(spacing: 12) {
        if placeClusters.isEmpty {
          emptyLibraryView
        } else {
          ForEach(placeClusters) { cluster in
            let displayName = onlineResolvedLabels[cluster.id] ?? cluster.label
            VStack(alignment: .leading, spacing: 10) {
              HStack {
                HStack(spacing: 7) {
                  Image(systemName: cluster.isNoLocation ? "location.slash" : "mappin.and.ellipse")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(
                      cluster.isNoLocation
                        ? LuminousPalette.ink3(scheme)
                        : LuminousPalette.brandAccentText(scheme))
                  Text(displayName)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(LuminousPalette.ink(scheme))
                    .lineLimit(1)
                }
                Spacer()
                Button(L10n.fmt(.gallerySeeAllCountFmt, cluster.items.count)) {
                  model.navigate(to: BrowseLocation(fsId: "photos", path: "/place/\(cluster.id)"))
                }
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(LuminousPalette.brandAccentText(scheme))
                .buttonStyle(.plain)
              }

              // Single-row preview thumbnails (up to 4), strictly bounded to the card width.
              LuminousSquareThumbRow(
                items: Array(cluster.items.prefix(4)), slots: 4, spacing: 6, cornerRadius: 10
              ) { item in
                PhotoAssetThumbView(item: item, photoSource: photoSource, size: 72)
                  .onTapGesture {
                    viewerState = GalleryViewerPresentation(
                      items: cluster.items,
                      initialIndex: cluster.items.firstIndex(of: item) ?? 0)
                  }
              }
            }
            .padding(14)
            .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 8)
            .contextMenu {
              if !cluster.isNoLocation {
                Button(L10n.tr(.galleryRenamePlace), systemImage: "pencil") {
                  promptRenamePlace(cluster: cluster, currentName: displayName)
                }
              }
            }
          }
        }
      }
      .padding(.horizontal, 16)
      .padding(.top, 4)
      .padding(.bottom, LuminousLayout.floatingDockBottomInset)
    }
    .scrollIndicators(.hidden)
  }

  // MARK: - Albums View

  private var albumsListView: some View {
    ScrollView {
      LazyVStack(spacing: 10) {
        if albums.isEmpty {
          emptyLibraryView
        } else {
          ForEach(albums) { album in
            Button {
              model.navigate(to: BrowseLocation(fsId: "photos", path: "/album/\(album.id)"))
            } label: {
              HStack(spacing: 12) {
                if let coverId = album.coverAssetId,
                  let asset = photoSource.asset(forLocalIdentifier: coverId)
                {
                  PhotoAssetThumbView(
                    item: PhotoLibrarySource.makeItem(from: asset),
                    photoSource: photoSource,
                    size: 52
                  )
                  .frame(width: 52, height: 52)
                  .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else {
                  ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                      .fill(LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.22 : 0.14))
                    Image(systemName: "photo.on.rectangle")
                      .foregroundStyle(LuminousPalette.brandAccentText(scheme))
                  }
                  .frame(width: 52, height: 52)
                }

                VStack(alignment: .leading, spacing: 3) {
                  Text(album.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(LuminousPalette.ink(scheme))
                    .lineLimit(1)
                  Text(
                    album.count == 1
                      ? L10n.tr(.browserItemOne)
                      : L10n.fmt(.browserItemsCountFmt, album.count)
                  )
                  .font(.caption)
                  .monospacedDigit()
                  .foregroundStyle(LuminousPalette.ink3(scheme))
                }
                Spacer()
                Image(systemName: "chevron.right")
                  .font(.caption.weight(.semibold))
                  .foregroundStyle(LuminousPalette.ink4(scheme))
              }
              .padding(12)
              .luminousGlassCard(cornerRadius: 18, emphasis: .standard, shadowRadius: 8)
            }
            .buttonStyle(.plain)
          }
        }
      }
      .padding(.horizontal, 16)
      .padding(.top, 4)
      .padding(.bottom, LuminousLayout.floatingDockBottomInset)
    }
    .scrollIndicators(.hidden)
  }

  // MARK: - Permission & Empty States

  private var permissionExplainerView: some View {
    VStack {
      Spacer()
      VStack(spacing: 14) {
        ZStack {
          Circle()
            .fill(LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.22 : 0.14))
          Image(systemName: "photo.on.rectangle.angled")
            .font(.system(size: 30, weight: .semibold))
            .foregroundStyle(LuminousPalette.brandGradient)
        }
        .frame(width: 68, height: 68)

        Text(L10n.tr(.galleryPermTitle))
          .font(.headline.weight(.bold))
          .foregroundStyle(LuminousPalette.ink(scheme))
        Text(L10n.tr(.galleryPermBody))
          .font(.subheadline)
          .foregroundStyle(LuminousPalette.ink3(scheme))
          .multilineTextAlignment(.center)

        VStack(spacing: 10) {
          Button {
            Task {
              _ = await photoSource.requestReadWriteAccess()
              reloadContent(force: true)
            }
          } label: {
            Text(L10n.tr(.galleryPermContinue)).frame(maxWidth: .infinity)
          }
          .buttonStyle(LuminousPrimaryButtonStyle())

          Button {
            showZeroPermPicker = true
          } label: {
            Text(L10n.tr(.galleryPermPickInstead)).frame(maxWidth: .infinity)
          }
          .buttonStyle(LuminousSecondaryButtonStyle())
        }
        .padding(.top, 4)
      }
      .padding(24)
      .frame(maxWidth: 340)
      .luminousGlassCard(cornerRadius: 26, emphasis: .strong, shadowRadius: 16)
      .padding(.horizontal, 20)
      Spacer()
    }
    .padding(.bottom, LuminousLayout.floatingDockBottomInset)
  }

  private var permissionDeniedView: some View {
    VStack {
      Spacer()
      VStack(spacing: 14) {
        ZStack {
          Circle()
            .fill(LuminousPalette.amber.opacity(scheme == .dark ? 0.22 : 0.14))
          Image(systemName: "photo.badge.exclamationmark")
            .font(.system(size: 28, weight: .semibold))
            .foregroundStyle(LuminousPalette.amber)
        }
        .frame(width: 68, height: 68)

        Text(L10n.tr(.galleryPermDeniedTitle))
          .font(.headline.weight(.bold))
          .foregroundStyle(LuminousPalette.ink(scheme))
        Text(L10n.tr(.galleryPermDeniedBody))
          .font(.subheadline)
          .foregroundStyle(LuminousPalette.ink3(scheme))
          .multilineTextAlignment(.center)

        VStack(spacing: 10) {
          Button {
            openAppSettings()
          } label: {
            Text(L10n.tr(.galleryPermOpenSettings)).frame(maxWidth: .infinity)
          }
          .buttonStyle(LuminousPrimaryButtonStyle())

          Button {
            showZeroPermPicker = true
          } label: {
            Text(L10n.tr(.galleryPermPickPhotos)).frame(maxWidth: .infinity)
          }
          .buttonStyle(LuminousSecondaryButtonStyle())
        }
        .padding(.top, 4)
      }
      .padding(24)
      .frame(maxWidth: 340)
      .luminousGlassCard(cornerRadius: 26, emphasis: .strong, shadowRadius: 16)
      .padding(.horizontal, 20)
      Spacer()
    }
    .padding(.bottom, LuminousLayout.floatingDockBottomInset)
  }

  private var emptyLibraryView: some View {
    VStack {
      Spacer()
      VStack(spacing: 12) {
        ZStack {
          Circle()
            .fill(LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.20 : 0.12))
          Image(systemName: "photo.on.rectangle")
            .font(.system(size: 26, weight: .semibold))
            .foregroundStyle(LuminousPalette.brandAccentText(scheme))
        }
        .frame(width: 60, height: 60)

        Text(L10n.tr(.galleryEmptyTitle))
          .font(.headline.weight(.bold))
          .foregroundStyle(LuminousPalette.ink(scheme))
        Text(L10n.tr(.galleryEmptyMsg))
          .font(.subheadline)
          .foregroundStyle(LuminousPalette.ink3(scheme))
          .multilineTextAlignment(.center)

        if photoSource.authState == .limited {
          Button(L10n.tr(.gallerySelectMorePhotos)) {
            presentLimitedManageSheet()
          }
          .buttonStyle(LuminousPrimaryButtonStyle(isCompact: true))
          .padding(.top, 4)
        }
      }
      .padding(24)
      .frame(maxWidth: 320)
      .luminousGlassCard(cornerRadius: 24, emphasis: .standard, shadowRadius: 12)
      Spacer()
    }
    .padding(.bottom, LuminousLayout.floatingDockBottomInset)
  }

  // MARK: - Photos Multi-Select Dock + Export Options Strip

  private var exportOptionsSummary: String {
    let fmtLabel =
      model.settings.galleryExportFormat == .original
      ? L10n.tr(.galleryFormatOriginal) : L10n.tr(.galleryFormatCompatible)
    let locLabel =
      model.settings.galleryRemoveLocation
      ? L10n.tr(.galleryLocationRemoved) : L10n.tr(.galleryLocationKept)
    return "\(fmtLabel) · \(locLabel)"
  }

  private var photosMultiSelectDock: some View {
    let items = selectedGalleryItems
    let disabled = items.isEmpty
    let singleItem = items.count == 1 ? items.first : nil
    let dockShape = RoundedRectangle(cornerRadius: 26, style: .continuous)

    return VStack(spacing: 8) {
      // Compact tappable export options strip above the dock
      Button {
        presentExportOptionsSheet()
      } label: {
        HStack(spacing: 6) {
          Image(systemName: "slider.horizontal.3")
            .font(.caption2.weight(.bold))
            .foregroundStyle(LuminousPalette.brandAccentText(scheme))
          Text(exportOptionsSummary)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(LuminousPalette.ink2(scheme))
          if !disabled {
            Text("· \(L10n.fmt(.selectedCountFmt, items.count))")
              .font(.caption2.weight(.bold))
              .monospacedDigit()
              .foregroundStyle(LuminousPalette.brandAccentText(scheme))
          }
          Image(systemName: "chevron.up.chevron.down")
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(LuminousPalette.ink4(scheme))
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 7)
        .luminousGlassCard(cornerRadius: 999, emphasis: .strong, shadowRadius: 8)
      }
      .buttonStyle(.plain)

      HStack(spacing: 4) {
        photoDockButton(
          title: L10n.tr(.send),
          icon: "dot.radiowaves.left.and.right",
          disabled: disabled,
          tint: LuminousPalette.brandAccentText(scheme)
        ) {
          materializeAndSend(items)
        }

        photoDockButton(
          title: L10n.tr(.share),
          icon: "square.and.arrow.up",
          disabled: disabled
        ) {
          materializeAndShare(items)
        }

        photoDockButton(
          title: L10n.tr(.dockCopyTo),
          icon: "folder.badge.plus",
          disabled: disabled
        ) {
          materializeAndCopyTo(items)
        }

        photoDockButton(
          title: L10n.tr(.galleryEdit),
          icon: "slider.horizontal.3",
          disabled: singleItem == nil
        ) {
          if let one = singleItem {
            exitSelection()
            editingItem = one
          }
        }

        photoDockButton(
          title: L10n.tr(.delete),
          icon: "trash",
          disabled: disabled,
          tint: LuminousPalette.crimson(scheme)
        ) {
          // Single-prompt PhotoKit delete: NO LuminousConfirmOverlay stacked on top!
          deletePhotoItems(items)
        }
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 9)
      .background {
        ZStack {
          dockShape.fill(.ultraThinMaterial)
          dockShape.fill(LuminousPalette.dockFill(scheme))
        }
      }
      .overlay {
        dockShape.strokeBorder(LuminousPalette.outerBorder(scheme), lineWidth: 0.85)
      }
      .overlay {
        dockShape
          .inset(by: 0.5)
          .strokeBorder(LuminousPalette.specularRim(scheme), lineWidth: 1)
      }
      .shadow(
        color: scheme == .dark
          ? Color.black.opacity(0.48)
          : Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.12),
        radius: 20, x: 0, y: 10
      )
      .padding(.horizontal, 16)
      .padding(.bottom, 6)
    }
  }

  private func photoDockButton(
    title: String,
    icon: String,
    disabled: Bool,
    tint: Color? = nil,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      VStack(spacing: 4) {
        Image(systemName: icon)
          .font(.system(size: 16.5, weight: .semibold))
        Text(title)
          .font(.system(size: 10.5, weight: .semibold))
          .lineLimit(1)
      }
      .foregroundStyle(tint ?? LuminousPalette.ink2(scheme))
      .frame(maxWidth: .infinity)
      .padding(.vertical, 6)
      .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
    .buttonStyle(.plain)
    .disabled(disabled)
    .opacity(disabled ? 0.36 : 1.0)
  }

  // MARK: - Data Loading & Grouping (Off-Main-Actor Snapshot + Generation Guard)

  private func reloadContent(force: Bool = false) {
    guard photoSource.authState.canBrowseLibrary else {
      loadTask?.cancel()
      deriveTask?.cancel()
      lastLoadedRevision = .max
      allItems = []
      sections = []
      placeClusters = []
      albums = []
      return
    }
    let rev = photoSource.revision
    if !force && lastLoadedRevision == rev && !allItems.isEmpty {
      return
    }
    lastLoadedRevision = rev
    loadGeneration &+= 1
    let gen = loadGeneration
    loadTask?.cancel()

    let albumId = albumIdFromPath
    let fetchSnapshot = photoSource.fetchResultSnapshot()
    let photosTitle = L10n.tr(.galleryPhotos)
    let albumTitle = L10n.tr(.galleryGroupAlbum)

    loadTask = Task.detached(priority: .userInitiated) {
      let fetchedItems = PhotoLibrarySource.fetchItemsSnapshot(
        inAlbum: albumId, allAssetsResult: fetchSnapshot)
      let fetchedAlbums = PhotoLibrarySource.fetchAlbumsSnapshot(
        photosTitle: photosTitle, albumTitle: albumTitle)
      if Task.isCancelled { return }
      await MainActor.run {
        guard gen == loadGeneration else { return }
        if let aid = albumId {
          activeAlbumTitle = fetchedAlbums.first(where: { $0.id == aid })?.title
          allItems = fetchedItems
        } else {
          activeAlbumTitle = nil
          allItems = fetchedItems
          albums = fetchedAlbums
        }
        rebuildDerivedViews()
      }
    }
  }

  private func rebuildDerivedViews() {
    deriveGeneration &+= 1
    let gen = deriveGeneration
    deriveTask?.cancel()

    let snapshotItems = allItems
    let currentFilter = filter
    let videoSort = model.settings.galleryVideoSort
    let currentGroupMode = effectiveGroupMode
    let rawGroupMode = model.settings.galleryGroupMode
    let placeId = placeIdFromPath
    let customNames = model.settings.galleryCustomPlaceNames
    let lang = l10n.resolved
    let useOnline = model.settings.galleryUseOnlinePlaceNames
    let needsPlaces = (currentGroupMode == .place || placeId != nil)

    deriveTask = Task.detached(priority: .userInitiated) {
      let workingItems: [GalleryItem]
      if currentFilter == .videos && videoSort == .largest {
        workingItems = PhotoLibrarySource.resolveVideoSizes(for: snapshotItems)
      } else {
        workingItems = snapshotItems
      }
      if Task.isCancelled { return }

      let computedClusters: [PlaceCluster]
      if needsPlaces {
        let filtered = TimelineBuilder.filterAndSort(
          workingItems, filter: currentFilter, videoSort: videoSort)
        computedClusters = PlaceClusterer.cluster(
          filtered, language: lang, customNames: customNames)
      } else {
        computedClusters = []
      }
      if Task.isCancelled { return }

      let computedSections: [GallerySection]
      if let targetPlaceId = placeId {
        let targetItems = computedClusters.first(where: { $0.id == targetPlaceId })?.items ?? []
        let gran = rawGroupMode.timeGranularity ?? .day
        computedSections = TimelineBuilder.buildSections(
          targetItems,
          filter: currentFilter,
          granularity: gran,
          videoSort: videoSort,
          language: lang)
      } else if currentGroupMode == .place || currentGroupMode == .album {
        computedSections = []
      } else {
        let gran = currentGroupMode.timeGranularity ?? .day
        computedSections = TimelineBuilder.buildSections(
          workingItems,
          filter: currentFilter,
          granularity: gran,
          videoSort: videoSort,
          language: lang
        ) { secItems in
          PlaceClusterer.dominantPlaceLabel(
            for: secItems, language: lang, customNames: customNames)
        }
      }
      if Task.isCancelled { return }

      await MainActor.run {
        guard gen == deriveGeneration else { return }
        if needsPlaces {
          placeClusters = computedClusters
        }
        sections = computedSections

        // Optional online place refinement (strictly opt-in; default OFF -> zero network calls!)
        if useOnline && currentGroupMode == .place {
          let snapshot = computedClusters.filter { !$0.isNoLocation }
          Task {
            for cluster in snapshot {
              if Task.isCancelled { break }
              guard let pt = cluster.centroid else { continue }
              let resolved = await PlaceNameResolver.shared.resolve(
                point: pt,
                clusterId: cluster.id,
                customNames: customNames,
                allowOnline: true,
                language: lang)
              await MainActor.run {
                onlineResolvedLabels[cluster.id] = resolved
              }
            }
          }
        }
      }
    }
  }

  // MARK: - Actions (Materialize-Before-Send, Share, Copy, Delete)

  private func currentExportOptions() -> PhotoAssetExporter.Options {
    PhotoAssetExporter.Options(
      format: model.settings.galleryExportFormat,
      removeLocation: model.settings.galleryRemoveLocation,
      includeLivePhotoVideo: model.settings.galleryIncludeLivePhotoVideo)
  }

  private func materializeAndSend(_ items: [GalleryItem]) {
    let assets = photoSource.assets(for: items)
    guard !assets.isEmpty else { return }
    let opts = currentExportOptions()
    let title = L10n.fmt(.galleryPreparingItemsFmt, assets.count)
    model.runOperation(title: title) { progress in
      let session = try await PhotoAssetExporter.export(
        assets: assets, options: opts, progress: progress)
      await MainActor.run {
        activeOutboxSession?.cleanup()
        activeOutboxSession = session
        sendingItems = session.items
        exitSelection()
      }
      if !session.failures.isEmpty {
        return L10n.fmt(.opSummaryFailedFmt, session.failures.count, session.failures[0])
      }
      return nil
    }
  }

  private func materializeAndShare(_ items: [GalleryItem]) {
    let assets = photoSource.assets(for: items)
    guard !assets.isEmpty else { return }
    let opts = currentExportOptions()
    let title = L10n.fmt(.galleryPreparingItemsFmt, assets.count)
    model.runOperation(title: title) { progress in
      let session = try await PhotoAssetExporter.export(
        assets: assets, options: opts, progress: progress)
      await MainActor.run {
        activeOutboxSession?.cleanup()
        activeOutboxSession = session
        shareURLs = session.urls
        exitSelection()
      }
      return nil
    }
  }

  private func materializeAndCopyTo(_ items: [GalleryItem]) {
    let assets = photoSource.assets(for: items)
    guard !assets.isEmpty else { return }
    let opts = currentExportOptions()
    let title = L10n.fmt(.galleryPreparingItemsFmt, assets.count)
    model.runOperation(title: title) { progress in
      let session = try await PhotoAssetExporter.export(
        assets: assets, options: opts, progress: progress)
      await MainActor.run {
        activeOutboxSession?.cleanup()
        activeOutboxSession = session
        copyToItems = session.items
      }
      return nil
    }
  }

  /// Deletes PhotoKit assets directly without stacking a second `LuminousConfirmOverlay`.
  private func deletePhotoItems(_ items: [GalleryItem]) {
    guard !items.isEmpty else { return }
    Task {
      do {
        try await photoSource.deleteItems(items)
        await MainActor.run {
          for item in items { selectedIds.remove(item.id) }
          if selectedIds.isEmpty { exitSelection() }
          photoSource.reload()
        }
      } catch {
        // User cancelling iOS system delete prompt throws PHPhotosError.userCancelled; ignore
        // quietly.
        let ns = error as NSError
        if ns.domain == PHPhotosErrorDomain && ns.code == PHPhotosError.userCancelled.rawValue {
          return
        }
        model.show(error.localizedDescription)
      }
    }
  }

  private func handleZeroPermissionPickedItems(_ picked: [PhotosPickerItem]) {
    model.runOperation(title: L10n.fmt(.galleryPreparingItemsFmt, picked.count)) { progress in
      let sessionDir = PhotoAssetExporter.defaultOutboxBaseURL()
        .appendingPathComponent("picker-\(UUID().uuidString.lowercased())", isDirectory: true)
      try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
      var urls: [URL] = []
      var usedNames = Set<String>()
      for (idx, item) in picked.enumerated() {
        try Task.checkCancellation()
        if let pickedFile = try? await item.loadTransferable(type: PickedMediaFile.self) {
          defer { pickedFile.cleanup() }
          let ext =
            pickedFile.url.pathExtension.isEmpty
            ? (item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg")
            : pickedFile.url.pathExtension
          let base = pickedFile.url.deletingPathExtension().lastPathComponent
          let stem = base.isEmpty ? "Photo_\(idx + 1)" : base
          let name = VfsPath.uniqueName("\(stem).\(ext)") {
            usedNames.contains($0.lowercased())
          }
          usedNames.insert(name.lowercased())
          let dst = sessionDir.appendingPathComponent(name)
          do {
            try FileManager.default.moveItem(at: pickedFile.url, to: dst)
          } catch {
            try FileManager.default.copyItem(at: pickedFile.url, to: dst)
          }
          urls.append(dst)
        }
        progress(
          OperationProgress(
            title: L10n.fmt(.galleryPreparingItemsFmt, picked.count),
            currentItem: urls.last?.lastPathComponent ?? "",
            processedItems: idx + 1,
            totalItems: picked.count))
      }
      guard !urls.isEmpty else {
        try? FileManager.default.removeItem(at: sessionDir)
        throw MediaSourceError.exportFailed(L10n.tr(.galleryItemUnavailable))
      }
      let fs = LocalFileSystem(
        id: "photos-picker-\(sessionDir.lastPathComponent.prefix(8))",
        displayName: L10n.tr(.galleryPhotos),
        rootURL: sessionDir,
        readOnly: true)
      let vfsItems = urls.map { VfsItem(fs: fs, path: "/" + $0.lastPathComponent) }
      let session = PhotoAssetExporter.ExportSession(
        sessionDir: sessionDir, fileSystem: fs, items: vfsItems, urls: urls, failures: [])
      await MainActor.run {
        activeOutboxSession?.cleanup()
        activeOutboxSession = session
        sendingItems = session.items
      }
      return nil
    }
  }

  private func handleContextAction(
    _ action: GalleryGridView.GalleryContextAction, item: GalleryItem
  ) {
    switch action {
    case .send: materializeAndSend([item])
    case .share: materializeAndShare([item])
    case .copyTo: materializeAndCopyTo([item])
    case .edit: editingItem = item
    case .delete: deletePhotoItems([item])
    }
  }

  private func openViewer(startingAt item: GalleryItem) {
    let flat = filteredItemsFlat
    let idx = flat.firstIndex(of: item) ?? 0
    viewerState = GalleryViewerPresentation(items: flat, initialIndex: idx)
  }

  private func toggleSelect(_ id: String) {
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    if selectedIds.contains(id) {
      selectedIds.remove(id)
    } else {
      selectedIds.insert(id)
    }
  }

  private func toggleSection(_ sectionIndex: Int) {
    guard sectionIndex < sections.count else { return }
    let ids = sections[sectionIndex].items.map(\.id)
    let allSelected = !ids.isEmpty && ids.allSatisfy { selectedIds.contains($0) }
    if allSelected {
      for id in ids { selectedIds.remove(id) }
    } else {
      for id in ids { selectedIds.insert(id) }
    }
  }

  private func exitSelection() {
    selecting = false
    selectedIds.removeAll()
    chrome.hideMainDock = false
  }

  private func cleanupOutboxIfIdle() {
    if sendingItems == nil && shareURLs == nil && copyToItems == nil {
      if !services.hasActiveOrQueuedSend {
        activeOutboxSession?.cleanup()
        activeOutboxSession = nil
      }
    }
  }

  // MARK: - Action Sheets & Helpers

  private func presentLimitedManageSheet() {
    chrome.presentActionSheet(
      LuminousActionSheetState(
        title: L10n.tr(.galleryManage),
        message: L10n.fmt(.galleryLimitedBannerFmt, photoSource.totalCount),
        options: [
          LuminousActionSheetOption(
            title: L10n.tr(.gallerySelectMorePhotos),
            systemImage: "photo.badge.plus"
          ) {
            if let topVC = Self.topViewController() {
              photoSource.presentLimitedLibraryPicker(from: topVC)
            }
          },
          LuminousActionSheetOption(
            title: L10n.tr(.galleryAllowFullAccess),
            systemImage: "gearshape"
          ) {
            openAppSettings()
          },
        ]
      )
    )
  }

  private func presentExportOptionsSheet() {
    let isOrig = model.settings.galleryExportFormat == .original
    let rmLoc = model.settings.galleryRemoveLocation
    let incLive = model.settings.galleryIncludeLivePhotoVideo
    chrome.presentActionSheet(
      LuminousActionSheetState(
        title: L10n.tr(.galleryExportOptionsTitle),
        message: exportOptionsSummary,
        options: [
          LuminousActionSheetOption(
            title: L10n.tr(.galleryFormatOriginal),
            subtitle: L10n.tr(.galleryFormatOriginalSub),
            systemImage: isOrig ? "checkmark.circle.fill" : "circle"
          ) {
            model.settings.galleryExportFormat = .original
          },
          LuminousActionSheetOption(
            title: L10n.tr(.galleryFormatCompatible),
            subtitle: L10n.tr(.galleryFormatCompatibleSub),
            systemImage: !isOrig ? "checkmark.circle.fill" : "circle"
          ) {
            model.settings.galleryExportFormat = .compatible
          },
          LuminousActionSheetOption(
            title: L10n.tr(.galleryRemoveLocation),
            subtitle: rmLoc ? L10n.tr(.on) : L10n.tr(.off),
            systemImage: rmLoc ? "location.slash.fill" : "location"
          ) {
            model.settings.galleryRemoveLocation.toggle()
          },
          LuminousActionSheetOption(
            title: L10n.tr(.galleryIncludeLiveVideo),
            subtitle: incLive ? L10n.tr(.on) : L10n.tr(.off),
            systemImage: incLive ? "livephoto.play" : "livephoto"
          ) {
            model.settings.galleryIncludeLivePhotoVideo.toggle()
          },
        ]
      )
    )
  }

  private func promptRenamePlace(cluster: PlaceCluster, currentName: String) {
    chrome.presentInput(
      LuminousInputModalState(
        title: L10n.tr(.galleryRenamePlace),
        placeholder: L10n.tr(.galleryPlaceNamePlaceholder),
        initialValue: currentName,
        submitTitle: L10n.tr(.save),
        iconSystemName: "mappin.and.ellipse"
      )
    ) { newName, _ in
      let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !clean.isEmpty else { return }
      model.settings.galleryCustomPlaceNames[cluster.id] = clean
      if let pt = cluster.centroid {
        model.settings.galleryCustomPlaceNames[Gazetteer.coordinateCacheKey(for: pt)] = clean
      }
      onlineResolvedLabels[cluster.id] = clean
    }
  }

  private func openAppSettings() {
    guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
    UIApplication.shared.open(url)
  }

  private func groupModeLabel(_ mode: GalleryGroupMode) -> String {
    switch mode {
    case .day: return L10n.tr(.galleryGroupDay)
    case .month: return L10n.tr(.galleryGroupMonth)
    case .year: return L10n.tr(.galleryGroupYear)
    case .place: return L10n.tr(.galleryGroupPlace)
    case .album: return L10n.tr(.galleryGroupAlbum)
    }
  }

  private func videoSortLabel(_ sort: VideoSort) -> String {
    switch sort {
    case .recent: return L10n.tr(.galleryVideoSortRecent)
    case .largest: return L10n.tr(.galleryVideoSortLargest)
    case .longest: return L10n.tr(.galleryVideoSortLongest)
    }
  }

  private static func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let keyWindow = scenes.flatMap(\.windows).first(where: \.isKeyWindow)
    var vc = keyWindow?.rootViewController
    while let presented = vc?.presentedViewController { vc = presented }
    return vc
  }
}

private struct GalleryViewerPresentation: Identifiable {
  let id = UUID()
  let items: [GalleryItem]
  let initialIndex: Int
}

// MARK: - Group By & Grid Density Sheet

private struct GalleryGroupOptionsSheet: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared
  @Binding var groupMode: GalleryGroupMode
  @Binding var density: GridDensity
  let isDrillDown: Bool

  private var availableModes: [GalleryGroupMode] {
    isDrillDown ? [.day, .month, .year] : GalleryGroupMode.allCases
  }

  var body: some View {
    let _ = l10n.resolved
    NavigationStack {
      ZStack {
        LuminousCanvasBackground()
        ScrollView {
          VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
              LuminousSectionHeader(L10n.tr(.galleryGroupBy))
              VStack(spacing: 0) {
                ForEach(Array(availableModes.enumerated()), id: \.element.id) { idx, mode in
                  let active = groupMode == mode
                  Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    groupMode = mode
                    dismiss()
                  } label: {
                    HStack(spacing: 12) {
                      Image(systemName: icon(for: mode))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(
                          active
                            ? LuminousPalette.brandAccentText(scheme)
                            : LuminousPalette.ink3(scheme)
                        )
                        .frame(width: 24)
                      Text(label(for: mode))
                        .font(.subheadline.weight(active ? .semibold : .medium))
                        .foregroundStyle(LuminousPalette.ink(scheme))
                      Spacer()
                      if active {
                        Image(systemName: "checkmark.circle.fill")
                          .foregroundStyle(LuminousPalette.brandBlue)
                      }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                  }
                  .buttonStyle(.plain)
                  if idx < availableModes.count - 1 {
                    Divider().overlay(LuminousPalette.divider(scheme)).padding(.leading, 50)
                  }
                }
              }
              .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 8)
            }

            VStack(alignment: .leading, spacing: 8) {
              LuminousSectionHeader(L10n.tr(.galleryDensityTitle))
              LuminousSegmentedCapsule(
                options: GridDensity.allCases,
                selection: $density
              ) { opt in
                switch opt {
                case .large: return L10n.tr(.galleryDensityLarge)
                case .medium: return L10n.tr(.galleryDensityMedium)
                case .small: return L10n.tr(.galleryDensitySmall)
                }
              }
            }
          }
          .padding(16)
        }
      }
      .navigationTitle(L10n.tr(.galleryGroupBy))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.tr(.done)) { dismiss() }
        }
      }
    }
  }

  private func label(for mode: GalleryGroupMode) -> String {
    switch mode {
    case .day: return L10n.tr(.galleryGroupDay)
    case .month: return L10n.tr(.galleryGroupMonth)
    case .year: return L10n.tr(.galleryGroupYear)
    case .place: return L10n.tr(.galleryGroupPlace)
    case .album: return L10n.tr(.galleryGroupAlbum)
    }
  }

  private func icon(for mode: GalleryGroupMode) -> String {
    switch mode {
    case .day: return "calendar"
    case .month: return "calendar.badge.clock"
    case .year: return "clock"
    case .place: return "mappin.and.ellipse"
    case .album: return "rectangle.stack"
    }
  }
}

// MARK: - Drift-Free Right-Edge Timeline Scrubber

private struct TimelineScrubberView: View {
  @Environment(\.colorScheme) private var scheme
  @Binding var fraction: Double
  @Binding var isScrubbing: Bool
  @Binding var bubbleLabel: String
  let layout: TimelineLayout
  let onSeek: (TimelineLayout.ScrollTarget) -> Void

  @State private var lastBubble = ""

  var body: some View {
    GeometryReader { geo in
      let trackH = max(44, geo.size.height - 32)
      let thumbY = 16 + CGFloat(min(1, max(0, fraction))) * trackH

      ZStack(alignment: .topTrailing) {
        if isScrubbing && !bubbleLabel.isEmpty {
          Text(bubbleLabel)
            .font(.caption.weight(.bold))
            .monospacedDigit()
            .foregroundStyle(LuminousPalette.ink(scheme))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .luminousGlassCard(cornerRadius: 999, emphasis: .strong, shadowRadius: 10)
            .offset(x: -44, y: max(4, min(geo.size.height - 34, thumbY - 14)))
            .transition(.opacity)
        }

        // Scrubber pill handle
        Capsule()
          .fill(
            isScrubbing
              ? AnyShapeStyle(LuminousPalette.brandGradient)
              : AnyShapeStyle(LuminousPalette.ink3(scheme).opacity(0.45))
          )
          .frame(width: isScrubbing ? 8 : 5, height: 34)
          .offset(x: -2, y: max(0, min(geo.size.height - 34, thumbY - 17)))
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
      .contentShape(Rectangle())
      .gesture(
        DragGesture(minimumDistance: 0)
          .onChanged { val in
            if !isScrubbing { isScrubbing = true }
            let p = min(1.0, max(0.0, Double((val.location.y - 16) / trackH)))
            fraction = p
            if let target = layout.target(forFraction: p) {
              if target.label != lastBubble {
                lastBubble = target.label
                bubbleLabel = target.label
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
              }
              onSeek(target)
            }
          }
          .onEnded { _ in
            isScrubbing = false
          }
      )
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(L10n.tr(.galleryGroupMonth))
      .accessibilityValue(bubbleLabel)
      .accessibilityAdjustableAction { direction in
        let step = direction == .increment ? 0.08 : -0.08
        let next = min(1.0, max(0.0, fraction + step))
        fraction = next
        if let target = layout.target(forFraction: next) {
          bubbleLabel = target.label
          onSeek(target)
        }
      }
    }
    .frame(width: 34)
  }
}

// MARK: - Reusable PhotoKit Thumbnail Tile (Home Card / Places / Albums)

struct PhotoAssetThumbView: View {
  let item: GalleryItem
  @ObservedObject var photoSource: PhotoLibrarySource
  var size: CGFloat = 76
  @State private var image: UIImage?
  @State private var reqId: Int32 = PHInvalidImageRequestID

  var body: some View {
    // `Color.clear` takes exactly the proposed size; the fill-mode image is drawn in an overlay
    // and clipped, so its natural (e.g. panoramic) width never leaks into the parent layout.
    Color.clear
      .overlay {
        if let img = image {
          Image(uiImage: img)
            .resizable()
            .scaledToFill()
        } else {
          Rectangle()
            .fill(Color.gray.opacity(0.16))
        }
      }
      .overlay(alignment: .bottomTrailing) {
        if item.kind == .video {
          Text(item.formattedDuration)
            .font(.system(size: 9.5, weight: .bold).monospacedDigit())
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(
              Color.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 4, style: .continuous)
            )
            .padding(4)
        }
      }
      .clipped()
      .contentShape(Rectangle())
    .onAppear {
      let px = size * UIScreen.main.scale
      reqId = photoSource.requestThumbnail(for: item, targetSize: CGSize(width: px, height: px)) {
        img in
        self.image = img
      }
    }
    .onDisappear {
      if reqId != PHInvalidImageRequestID {
        photoSource.cancelRequest(reqId)
        reqId = PHInvalidImageRequestID
      }
    }
  }
}
