import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Root: 3 tabs (Browse / Transfer / Settings) hosted over a Luminous Glass canvas with a floating
/// frosted-glass capsule bottom dock and global glass modals.
public struct RootView: View {
  @EnvironmentObject var model: AppModel
  @Environment(\.scenePhase) private var scenePhase
  @ObservedObject private var l10n = L10nStore.shared
  @StateObject private var services = ServicesModel()
  @StateObject private var chrome = LuminousChromeState()
  @State private var tab = 0

  public init() {}

  public var body: some View {
    let _ = l10n.resolved
    ZStack {
      LuminousCanvasBackground()

      // Keep all three tab navigation stacks mounted so switching preserves stack & scroll state.
      ZStack {
        NavigationStack(path: $model.browsePath) {
          HomeView(onSwitchTab: { target in
            withAnimation(.spring(response: 0.30, dampingFraction: 0.78)) {
              tab = target
            }
          })
        }
        .opacity(tab == 0 ? 1 : 0)
        .allowsHitTesting(tab == 0)
        .accessibilityHidden(tab != 0)

        NavigationStack {
          TransferView()
        }
        .opacity(tab == 1 ? 1 : 0)
        .allowsHitTesting(tab == 1)
        .accessibilityHidden(tab != 1)

        NavigationStack {
          SettingsView()
        }
        .opacity(tab == 2 ? 1 : 0)
        .allowsHitTesting(tab == 2)
        .accessibilityHidden(tab != 2)
      }
      .tint(LuminousPalette.brandBlue)

      // Floating Frosted-Glass Capsule Bottom Dock (auto-hides seamlessly during Browser
      // multi-select).
      if !chrome.hideMainDock {
        VStack {
          Spacer()
          LuminousFloatingTabDock(selection: $tab)
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .transition(.move(edge: .bottom).combined(with: .opacity))
      }

      // Top floating frosted-glass Toast.
      VStack {
        ToastView()
        Spacer()
      }
      .allowsHitTesting(model.toast != nil)

      // Global Luminous Glass Modals (always above nav bar and floating dock).
      if let confirmState = chrome.activeConfirm {
        LuminousConfirmOverlay(
          state: confirmState,
          onConfirm: { chrome.executeConfirm() },
          onCancel: { chrome.dismissConfirm() }
        )
        .zIndex(90)
      }

      if let inputState = chrome.activeInput {
        LuminousInputOverlay(
          state: inputState,
          onSubmit: { text, toggleVal in chrome.executeInput(text: text, toggleValue: toggleVal) },
          onCancel: { chrome.dismissInput() }
        )
        .zIndex(92)
      }

      if let sheetState = chrome.activeActionSheet {
        LuminousActionSheetOverlay(
          state: sheetState,
          onDismiss: { chrome.dismissActionSheet() }
        )
        .zIndex(91)
      }
    }
    .animation(.spring(response: 0.28, dampingFraction: 0.82), value: chrome.hideMainDock)
    .animation(.spring(response: 0.28, dampingFraction: 0.84), value: chrome.activeConfirm?.id)
    .animation(.spring(response: 0.28, dampingFraction: 0.84), value: chrome.activeInput?.id)
    .animation(.spring(response: 0.28, dampingFraction: 0.84), value: chrome.activeActionSheet?.id)
    .environmentObject(services)
    .environmentObject(chrome)
    .task {
      services.attach(model)
      Task.detached(priority: .utility) {
        _ = PhotoAssetExporter.cleanupStaleSessions()
      }
      // Foreground-wide BLE presence on every tab (Browse / Transfer / Settings).
      if scenePhase == .active { services.setForegroundPresence(true) }
      if model.settings.rememberLastFolder && model.settings.lastFolder != "/"
        && model.browsePath.isEmpty
      {
        let last = model.settings.lastFolder
        if last.hasPrefix("photos:") {
          let sub = String(last.dropFirst("photos:".count))
          model.navigate(to: BrowseLocation(fsId: "photos", path: sub.isEmpty ? "/" : sub))
        } else if await model.localFS.exists(last) {
          model.navigate(to: BrowseLocation(fsId: model.localFS.id, path: last))
        }
      }
    }
    .onChange(of: scenePhase) { _, newPhase in
      services.handleScenePhaseChange(newPhase)
      switch newPhase {
      case .active:
        services.setForegroundPresence(true)
        services.handleAppBecameActive()
      case .background:
        services.setForegroundPresence(false)
      default:
        break
      }
    }
    .onChange(of: model.settings.deviceName) { _, _ in
      services.syncIdentity()
    }
    .onChange(of: model.settings.diagnosticLoggingEnabled) { _, newValue in
      services.handleDiagnosticLoggingChanged(enabled: newValue)
    }
    .onOpenURL { url in importOpened(url) }
    .sheet(item: $services.pendingOffer) { offer in
      IncomingOfferSheet(offer: offer)
        .environmentObject(services)
        .presentationDetents([.medium])
    }
    .sheet(item: $services.pendingBleOffer) { bleOffer in
      IncomingBleOfferSheet(offer: bleOffer) { accepted in
        services.respondToBleOffer(accept: accepted)
      }
      .presentationDetents([.medium])
    }
    .sheet(item: $services.activeHotspotJoinTask) { joinTask in
      HotspotJoinGuideView(
        task: joinTask,
        selfId: model.settings.deviceId,
        deviceName: model.settings.deviceName,
        onFoundHostPeer: { peer, task in
          try await services.completeHotspotJoin(foundPeer: peer, task: task)
        },
        onAnnounceReceiverToHost: { task, ownIp in
          try await services.announceReceiverToHotspotHost(task: task, ownIp: ownIp)
        },
        onCancel: {
          services.cancelHotspotJoin()
        }
      )
    }
    .sheet(
      isPresented: Binding(
        get: { model.operation != nil }, set: { if !$0 { model.cancelOperation() } })
    ) {
      OperationSheet()
        .environmentObject(model)
        .presentationDetents([.height(230)])
        .interactiveDismissDisabled()
    }
    .sheet(
      item: Binding(
        get: { model.pendingIncomingShare },
        set: { newValue in
          if newValue == nil && !model.isSavingIncomingShare {
            model.cancelPendingIncomingShare()
          }
        })
    ) { session in
      SaveToFilesSheet(
        sessionId: session.id,
        initialDestination: model.defaultIncomingShareDestination(),
        onSaved: { destination, toastMessage in
          let targetLoc = BrowseLocation(fsId: destination.fsId, path: destination.path)
          let alreadyViewing = (tab == 0 && model.browsePath.last == targetLoc)
          if alreadyViewing {
            model.show(toastMessage)
          } else {
            model.show(toastMessage, actionLabel: L10n.tr(.open)) {
              tab = 0
              model.openBrowseLocation(targetLoc)
            }
          }
        }
      )
      .environmentObject(model)
      .presentationDetents([.large])
    }
  }

  /// "Open in Files" / share-to-app, or `minifile://` hotspot/peer deep-links.
  private func importOpened(_ url: URL) {
    if let qr = QrPayloads.parse(url.absoluteString) {
      tab = 1
      services.handleScannedQr(qr)
      return
    }
    guard url.isFileURL else { return }
    model.enqueueIncomingURL(url)
  }
}

struct ToastView: View {
  @EnvironmentObject var model: AppModel
  var body: some View {
    Group {
      if let t = model.toast {
        LuminousToastCapsule(
          message: t,
          actionLabel: model.toastActionLabel,
          onAction: { model.invokeToastAction() },
          onDismiss: { model.dismissToast() }
        )
        .transition(.move(edge: .top).combined(with: .opacity))
      }
    }
    .animation(.spring(response: 0.30, dampingFraction: 0.80), value: model.toast)
  }
}

struct OperationSheet: View {
  @EnvironmentObject var model: AppModel
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared

  var body: some View {
    let _ = l10n.resolved
    ZStack {
      LuminousCanvasBackground()
      VStack(alignment: .leading, spacing: 16) {
        if let p = model.operation {
          HStack(spacing: 10) {
            ProgressView()
              .tint(LuminousPalette.brandBlue)
            Text(p.title)
              .font(.headline.weight(.bold))
              .foregroundStyle(LuminousPalette.ink(scheme))
            Spacer()
            if p.totalBytes > 0 || p.totalItems > 0 {
              Text("\(Int((p.fraction * 100).rounded()))%")
                .font(.caption.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(LuminousPalette.brandAccentText(scheme))
            }
          }

          GeometryReader { geo in
            ZStack(alignment: .leading) {
              Capsule()
                .fill(LuminousPalette.pillMuted(scheme))
              Capsule()
                .fill(LuminousPalette.brandGradient)
                .frame(width: max(6, geo.size.width * CGFloat(min(max(0, p.fraction), 1))))
                .animation(.easeOut(duration: 0.2), value: p.fraction)
            }
          }
          .frame(height: 6)

          HStack {
            Text(p.currentItem.isEmpty ? L10n.tr(.workingEllipsis) : p.currentItem)
              .font(.caption)
              .lineLimit(1)
              .truncationMode(.middle)
            Spacer()
            if p.totalBytes > 0 {
              Text("\(ByteFormat.string(p.processedBytes)) / \(ByteFormat.string(p.totalBytes))")
                .font(.caption.monospacedDigit())
            } else if p.totalItems > 0 {
              Text("\(p.processedItems) / \(p.totalItems)")
                .font(.caption.monospacedDigit())
            }
          }
          .foregroundStyle(LuminousPalette.ink3(scheme))
        }

        Button(role: .cancel) {
          model.cancelOperation()
        } label: {
          Text(L10n.tr(.cancel)).frame(maxWidth: .infinity)
        }
        .buttonStyle(LuminousSecondaryButtonStyle())
      }
      .padding(20)
      .luminousGlassCard(cornerRadius: 24, emphasis: .strong, shadowRadius: 16)
      .padding(18)
    }
  }
}

/// Reusable floating frosted-glass clipboard bar for Home and Browser screens.
struct ClipboardBar: View {
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared
  @ObservedObject var model: AppModel
  let fs: VirtualFileSystem
  let currentPath: String
  var pasteLabel: String? = nil

  var body: some View {
    let _ = l10n.resolved
    if let clip = model.clipboard {
      HStack(spacing: 10) {
        ZStack {
          Circle()
            .fill(LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.24 : 0.14))
          Image(systemName: clip.move ? "scissors" : "doc.on.doc")
            .font(.caption.weight(.semibold))
            .foregroundStyle(LuminousPalette.brandAccentText(scheme))
        }
        .frame(width: 30, height: 30)

        Text(
          L10n.fmt(clip.move ? .clipboardItemsMoveFmt : .clipboardItemsCopyFmt, clip.items.count)
        )
          .font(.footnote.weight(.semibold))
          .foregroundStyle(LuminousPalette.ink(scheme))
          .lineLimit(1)

        Spacer()

        Button(L10n.tr(.cancel)) {
          withAnimation(.spring(response: 0.25, dampingFraction: 0.82)) {
            model.clipboard = nil
          }
        }
        .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))

        Button(pasteLabel ?? L10n.tr(.clipboardPasteHere)) {
          model.paste(into: fs, dir: currentPath)
        }
        .buttonStyle(LuminousPrimaryButtonStyle(isCompact: true))
        .disabled(fs.isReadOnly(at: currentPath))
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)
      .luminousGlassCard(cornerRadius: 20, emphasis: .strong, shadowRadius: 14)
      .padding(.horizontal, 16)
    }
  }
}

/// Browse tab home (Concept C Screen 01): Bento storage ring hero, quick action strip, swipeable
/// frosted Favorites cards, 2-column Servers Bento grid, and External mounts.
struct HomeView: View {
  @EnvironmentObject var model: AppModel
  @EnvironmentObject var services: ServicesModel
  @EnvironmentObject var chrome: LuminousChromeState
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared
  @ObservedObject private var photoSource = PhotoLibrarySource.shared
  var onSwitchTab: (Int) -> Void = { _ in }

  @StateObject private var swipeCoordinator = SwipeRowCoordinator()
  @State private var importingFolder = false
  @State private var importingFiles = false
  @State private var editingFtp: FtpServerConfig?
  @State private var addingDrive = false
  @State private var icloudEditorRequest: ICloudEditorRequest?
  @State private var showingFavorites = false

  private var connectedServerCount: Int {
    model.icloudAccounts.count + model.driveAccounts.count + model.ftpServers.count
  }

  var body: some View {
    let _ = l10n.resolved
    ZStack(alignment: .bottom) {
      LuminousCanvasBackground()

      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          editorialHeader
          storageHeroCard
          if model.settings.galleryShowOnHome {
            photosHomeSection
          }
          quickActionStrip
          favoritesSection
          serversSection
          externalSection
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, model.clipboard != nil ? 168 : LuminousLayout.floatingDockBottomInset)
      }
      .scrollIndicators(.hidden)
      .refreshable { await model.refreshUsage() }
      .onTapGesture {
        if swipeCoordinator.openRowId != nil {
          swipeCoordinator.close()
        }
      }

      if model.clipboard != nil {
        ClipboardBar(
          model: model, fs: model.localFS, currentPath: "/Received",
          pasteLabel: L10n.tr(.clipboardPasteToReceived)
        )
        .padding(.bottom, 84)
        .transition(.move(edge: .bottom).combined(with: .opacity))
      }
    }
    .toolbar(.hidden, for: .navigationBar)
    .navigationDestination(for: BrowseLocation.self) { loc in
      if loc.fsId == "photos" {
        PhotoGalleryView(path: loc.path)
      } else {
        BrowserView(location: loc)
      }
    }
    .fileImporter(isPresented: $importingFolder, allowedContentTypes: [.folder]) { result in
      if case .success(let url) = result { model.addMount(url) }
    }
    .fileImporter(
      isPresented: $importingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true
    ) { result in
      if case .success(let urls) = result { importFilesToReceived(urls) }
    }
    .sheet(item: $editingFtp) { cfg in
      FtpServerEditor(config: cfg)
    }
    .sheet(isPresented: $addingDrive) {
      DriveAccountEditor()
    }
    .sheet(item: $icloudEditorRequest) { req in
      ICloudAccountEditor(request: req)
    }
    .sheet(isPresented: $showingFavorites) {
      FavoritesView(model: model) { loc in
        showingFavorites = false
        model.navigate(to: loc)
      }
    }
  }

  // MARK: - Editorial Header

  private var editorialHeader: some View {
    HStack(alignment: .center) {
      HStack(spacing: 10) {
        Image(systemName: "folder.fill")
          .font(.system(size: 24, weight: .semibold))
          .foregroundStyle(LuminousPalette.brandGradient)
        Text("Files")
          .font(.system(size: 30, weight: .bold, design: .default))
          .tracking(-0.7)
          .foregroundStyle(LuminousPalette.ink(scheme))
      }

      Spacer()

      Button {
        onSwitchTab(1)
      } label: {
        HStack(spacing: 6) {
          Circle()
            .fill(services.isDiscoverable ? LuminousPalette.emerald : LuminousPalette.ink4(scheme))
            .frame(width: 7, height: 7)
            .shadow(
              color: services.isDiscoverable ? LuminousPalette.emerald.opacity(0.6) : .clear,
              radius: 4
            )
          Text(
            services.fileSharingRunning
              ? L10n.tr(.statusServerLive)
              : (services.isDiscoverable ? L10n.tr(.statusBleReady) : L10n.tr(.statusHidden))
          )
          .font(.caption.weight(.semibold))
          .foregroundStyle(LuminousPalette.ink2(scheme))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .luminousGlassCard(cornerRadius: 999, emphasis: .standard, shadowRadius: 6)
      }
      .buttonStyle(.plain)
      .accessibilityLabel(L10n.tr(.a11yTransferStatus))
    }
    .padding(.horizontal, 2)
  }

  // MARK: - Bento Storage Hero Card

  private var storageHeroCard: some View {
    let usage = model.localUsage
    let fraction = usage?.fraction ?? 0
    return Button {
      swipeCoordinator.close()
      model.navigate(to: BrowseLocation(fsId: model.localFS.id))
    } label: {
      HStack(spacing: 14) {
        LuminousStorageRing(fraction: fraction, size: 70)

        VStack(alignment: .leading, spacing: 5) {
          HStack {
            Text(model.localDisplayName)
              .font(.system(size: 16.5, weight: .bold))
              .foregroundStyle(LuminousPalette.ink(scheme))
              .lineLimit(1)
            Spacer()
            Image(systemName: "chevron.right")
              .font(.caption.weight(.semibold))
              .foregroundStyle(LuminousPalette.ink4(scheme))
          }

          if let u = usage {
            Text(
              L10n.fmt(
                .storageUsageSummaryFmt,
                ByteFormat.string(u.used),
                ByteFormat.string(u.total),
                ByteFormat.string(u.free))
            )
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(LuminousPalette.ink3(scheme))
            .lineLimit(1)
            .minimumScaleFactor(0.85)
          } else {
            Text(L10n.tr(.storageTapToBrowse))
              .font(.caption)
              .foregroundStyle(LuminousPalette.ink3(scheme))
          }

          // Luminous segmented capacity bar
          GeometryReader { geo in
            let (seg1, seg2, seg3) = LuminousCapacityBarMath.segments(
              width: geo.size.width, fraction: fraction)
            HStack(spacing: LuminousCapacityBarMath.spacing) {
              Capsule().fill(LuminousPalette.brandBlue).frame(width: seg1)
              Capsule().fill(LuminousPalette.violet).frame(width: seg2)
              Capsule().fill(LuminousPalette.emerald).frame(width: seg3)
              Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(LuminousPalette.pillMuted(scheme), in: Capsule())
          }
          .frame(height: 5.5)
          .padding(.top, 2)

          HStack(spacing: 10) {
            legendDot(L10n.tr(.legendUsed), color: LuminousPalette.brandBlue)
            legendDot(L10n.tr(.legendLocal), color: LuminousPalette.violet)
            legendDot(L10n.tr(.legendReceived), color: LuminousPalette.emerald)
          }
          .padding(.top, 2)
        }
      }
      .padding(15)
      .luminousGlassCard(cornerRadius: 22, emphasis: .standard, shadowRadius: 12)
    }
    .buttonStyle(.plain)
  }

  private func legendDot(_ title: String, color: Color) -> some View {
    HStack(spacing: 4) {
      Circle().fill(color).frame(width: 6, height: 6)
      Text(title)
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(LuminousPalette.ink2(scheme))
    }
  }

  // MARK: - Photos Home Card (Zero Cold-Launch Permission Prompt)

  private var photosHomeSection: some View {
    VStack(alignment: .leading, spacing: 9) {
      LuminousSectionHeader(L10n.tr(.galleryPhotos)) {
        Button(L10n.tr(.gallerySeeAll)) {
          swipeCoordinator.close()
          model.navigate(to: BrowseLocation(fsId: "photos", path: "/"))
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(LuminousPalette.brandAccentText(scheme))
        .buttonStyle(.plain)
      }

      Button {
        swipeCoordinator.close()
        model.navigate(to: BrowseLocation(fsId: "photos", path: "/"))
      } label: {
        VStack(alignment: .leading, spacing: 10) {
          HStack(spacing: 12) {
            ZStack {
              RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.22 : 0.14))
              Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(LuminousPalette.brandGradient)
            }
            .frame(width: 42, height: 42)

            VStack(alignment: .leading, spacing: 2) {
              HStack(spacing: 6) {
                Text(L10n.tr(.galleryPhotos))
                  .font(.subheadline.weight(.bold))
                  .foregroundStyle(LuminousPalette.ink(scheme))
                if photoSource.authState == .limited {
                  Circle()
                    .fill(LuminousPalette.amber)
                    .frame(width: 7, height: 7)
                }
              }
              Text(photosHomeSubtitle)
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(LuminousPalette.ink3(scheme))
                .lineLimit(1)
            }

            Spacer(minLength: 4)

            Image(systemName: "chevron.right")
              .font(.caption.weight(.semibold))
              .foregroundStyle(LuminousPalette.ink4(scheme))
          }

          if photoSource.authState.canBrowseLibrary && !photoSource.recentPreview.isEmpty {
            // Width-bounded square strip: fill-mode thumbnails of landscape / panoramic photos
            // used to report their natural width and blow the whole Home screen out sideways.
            LuminousSquareThumbRow(
              items: Array(photoSource.recentPreview.prefix(5)), slots: 5, spacing: 6,
              cornerRadius: 12
            ) { item in
              PhotoAssetThumbView(item: item, photoSource: photoSource, size: 64)
            }
          }
        }
        .padding(14)
        .luminousGlassCard(cornerRadius: 22, emphasis: .standard, shadowRadius: 10)
      }
      .buttonStyle(.plain)
    }
  }

  private var photosHomeSubtitle: String {
    switch photoSource.authState {
    case .authorized:
      return L10n.fmt(.galleryHomeSubtitleCountFmt, photoSource.totalCount)
    case .limited:
      return L10n.fmt(.galleryHomeSubtitleLimitedFmt, photoSource.totalCount)
    case .denied, .restricted:
      return L10n.tr(.galleryHomeSubtitleDenied)
    case .notDetermined:
      return L10n.tr(.galleryHomeSubtitleNotDetermined)
    }
  }

  // MARK: - 4-Tile Quick Action Strip

  private var quickActionStrip: some View {
    HStack(spacing: 8) {
      quickTile(
        title: L10n.tr(.quickNewFolder), icon: "folder.badge.plus", tint: LuminousPalette.brandBlue
      ) {
        promptCreateRootFolder()
      }
      quickTile(
        title: L10n.tr(.quickImport), icon: "square.and.arrow.down",
        tint: LuminousPalette.brandIndigo
      ) {
        importingFiles = true
      }
      quickTile(
        title: L10n.tr(.quickAddServer), icon: "server.rack", tint: LuminousPalette.emerald
      ) {
        promptAddServer()
      }
      quickTile(
        title: L10n.tr(.quickUsbMount), icon: "externaldrive.badge.plus",
        tint: LuminousPalette.violet
      ) {
        importingFolder = true
      }
    }
  }

  private func quickTile(
    title: String, icon: String, tint: Color, action: @escaping () -> Void
  ) -> some View {
    Button {
      swipeCoordinator.close()
      action()
    } label: {
      VStack(spacing: 6) {
        Image(systemName: icon)
          .font(.system(size: 17, weight: .semibold))
          .foregroundStyle(tint)
        Text(title)
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(LuminousPalette.ink2(scheme))
          .lineLimit(1)
          .minimumScaleFactor(0.8)
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 11)
      .padding(.horizontal, 4)
      .luminousGlassCard(cornerRadius: 15, emphasis: .standard, shadowRadius: 6)
    }
    .buttonStyle(.plain)
  }

  // MARK: - Favorites Section (Custom Swipeable Glass Rows)

  private var favoritesSection: some View {
    VStack(alignment: .leading, spacing: 9) {
      LuminousSectionHeader(L10n.tr(.sectionFavorites)) {
        if !model.favorites.isEmpty {
          Button(L10n.tr(.favoritesManage)) {
            swipeCoordinator.close()
            showingFavorites = true
          }
          .font(.caption.weight(.semibold))
          .foregroundStyle(LuminousPalette.brandAccentText(scheme))
          .buttonStyle(.plain)
        }
      }

      if model.favorites.isEmpty {
        HStack {
          VStack(alignment: .leading, spacing: 3) {
            Text(L10n.tr(.favoritesEmptyTitle))
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(LuminousPalette.ink(scheme))
            Text(L10n.tr(.favoritesEmptySubtitle))
              .font(.caption)
              .foregroundStyle(LuminousPalette.ink3(scheme))
          }
          Spacer()
          Button(L10n.tr(.favoritesRestoreDefaults)) {
            model.restoreDefaultFavorites()
          }
          .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))
        }
        .padding(14)
        .luminousGlassCard(cornerRadius: 18, emphasis: .standard, shadowRadius: 8)
      } else {
        VStack(spacing: 8) {
          ForEach(Array(model.favorites.enumerated()), id: \.element.id) { idx, fav in
            let targetPath = fav.isDirectory ? fav.path : VfsPath.parent(fav.path)
            LuminousSwipeRow(
              id: "fav:\(fav.id)",
              coordinator: swipeCoordinator,
              actions: [
                LuminousSwipeAction(
                  title: L10n.tr(.rename),
                  systemImage: "pencil",
                  tint: .cobalt
                ) {
                  promptRenameFavorite(fav)
                },
                LuminousSwipeAction(
                  title: L10n.tr(.remove),
                  systemImage: "star.slash",
                  tint: .crimson
                ) {
                  confirmRemoveFavorite(fav)
                },
              ],
              cornerRadius: 17,
              onTap: {
                model.touchFavorite(fsId: fav.fsId, path: fav.path)
                model.navigate(to: BrowseLocation(fsId: fav.fsId, path: targetPath))
              }
            ) {
              favoriteCardContent(fav)
            }
            .contextMenu {
              favoriteMenuItems(fav, index: idx)
            }
          }
        }
      }
    }
  }

  private func favoriteCardContent(_ fav: FavoriteItem) -> some View {
    let isReceived = (fav.fsId == model.localFS.id && fav.path == "/Received")
    let iconColor: Color =
      isReceived
      ? LuminousPalette.brandBlue
      : (fav.isDirectory ? LuminousPalette.amber : LuminousPalette.violet)
    let iconName =
      isReceived
      ? "tray.and.arrow.down"
      : (fav.isDirectory ? "folder.fill" : "doc.text.fill")

    return HStack(spacing: 12) {
      ZStack {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
          .fill(iconColor.opacity(scheme == .dark ? 0.22 : 0.14))
        Image(systemName: iconName)
          .font(.system(size: 17, weight: .semibold))
          .foregroundStyle(iconColor)
      }
      .frame(width: 40, height: 40)

      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 5) {
          Text(fav.name)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(LuminousPalette.ink(scheme))
            .lineLimit(1)
          Image(systemName: "star.fill")
            .font(.system(size: 10))
            .foregroundStyle(LuminousPalette.amber)
        }
        Text(isReceived ? L10n.tr(.favoritesReceivedSubtitle) : fav.path)
          .font(.caption)
          .foregroundStyle(LuminousPalette.ink3(scheme))
          .lineLimit(1)
          .truncationMode(.middle)
      }

      Spacer(minLength: 4)

      Image(systemName: "chevron.right")
        .font(.caption.weight(.semibold))
        .foregroundStyle(LuminousPalette.ink4(scheme))
    }
    .padding(.horizontal, 13)
    .padding(.vertical, 11)
    .luminousGlassCard(cornerRadius: 17, emphasis: .standard, shadowRadius: 8)
  }

  // MARK: - Servers Section (2-Column Frosted Bento Grid)

  private var serversSection: some View {
    VStack(alignment: .leading, spacing: 9) {
      LuminousSectionHeader(L10n.tr(.sectionServers)) {
        HStack(spacing: 10) {
          if connectedServerCount > 0 {
            Text(L10n.fmt(.serversConnectedCountFmt, connectedServerCount))
              .font(.caption.weight(.medium))
              .foregroundStyle(LuminousPalette.ink3(scheme))
          }
          Button {
            swipeCoordinator.close()
            promptAddServer()
          } label: {
            Label(L10n.tr(.add), systemImage: "plus")
              .font(.caption.weight(.semibold))
              .foregroundStyle(LuminousPalette.brandAccentText(scheme))
          }
          .buttonStyle(.plain)
        }
      }

      let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
      ]

      if connectedServerCount == 0 {
        LazyVGrid(columns: columns, spacing: 10) {
          emptyServerTile(
            title: L10n.tr(.serverICloudTitle),
            subtitle: L10n.tr(.serverICloudSubtitle),
            icon: "icloud.fill",
            badgeText: "iCloud",
            tint: LuminousPalette.brandBlue
          ) {
            icloudEditorRequest = .add()
          }
          emptyServerTile(
            title: "Google Drive",
            subtitle: L10n.tr(.serverDriveSubtitle),
            icon: "icloud",
            badgeText: L10n.tr(.serverCloudBadge),
            tint: LuminousPalette.emerald
          ) {
            addingDrive = true
          }
          emptyServerTile(
            title: L10n.tr(.serverFtpTitle),
            subtitle: L10n.tr(.serverFtpSubtitle),
            icon: "server.rack",
            badgeText: "FTP",
            tint: LuminousPalette.brandIndigo
          ) {
            editingFtp = FtpServerConfig(name: "", host: "", port: 21)
          }
        }
      } else {
        LazyVGrid(columns: columns, spacing: 10) {
          ForEach(model.icloudAccounts) { account in
            icloudServerTile(account)
          }
          ForEach(model.driveAccounts) { account in
            driveServerTile(account)
          }
          ForEach(model.ftpServers, id: \.id) { server in
            ftpServerTile(server)
          }
        }
      }
    }
  }

  private func emptyServerTile(
    title: String, subtitle: String, icon: String, badgeText: String, tint: Color,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          ZStack {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
              .fill(tint.opacity(scheme == .dark ? 0.22 : 0.14))
            Image(systemName: icon)
              .font(.system(size: 16, weight: .semibold))
              .foregroundStyle(tint)
          }
          .frame(width: 36, height: 36)
          Spacer()
          Text(badgeText)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(tint.opacity(scheme == .dark ? 0.20 : 0.12), in: Capsule())
        }

        VStack(alignment: .leading, spacing: 2) {
          Text(title)
            .font(.subheadline.weight(.bold))
            .foregroundStyle(LuminousPalette.ink(scheme))
            .lineLimit(1)
          Text(subtitle)
            .font(.caption2)
            .foregroundStyle(LuminousPalette.ink3(scheme))
            .lineLimit(1)
        }
      }
      .padding(13)
      .frame(maxWidth: .infinity, alignment: .leading)
      .luminousGlassCard(cornerRadius: 18, emphasis: .standard, shadowRadius: 8)
    }
    .buttonStyle(.plain)
  }

  private func icloudServerTile(_ account: ICloudAccountConfig) -> some View {
    Button {
      swipeCoordinator.close()
      model.navigate(to: BrowseLocation(fsId: "icloud:\(account.id)"))
    } label: {
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          ZStack {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
              .fill(LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.22 : 0.14))
            Image(systemName: "icloud.fill")
              .font(.system(size: 16, weight: .semibold))
              .foregroundStyle(LuminousPalette.brandAccentText(scheme))
          }
          .frame(width: 36, height: 36)
          Spacer()
          HStack(spacing: 4) {
            Circle()
              .fill(LuminousPalette.brandBlue)
              .frame(width: 6, height: 6)
            Text(account.isChinaMainland ? "CN" : L10n.tr(.live))
              .font(.system(size: 10, weight: .bold))
              .foregroundStyle(LuminousPalette.brandAccentText(scheme))
          }
          .padding(.horizontal, 8)
          .padding(.vertical, 3.5)
          .background(
            LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.22 : 0.12), in: Capsule())
          Menu {
            Button(L10n.tr(.open), systemImage: "folder") {
              swipeCoordinator.close()
              model.navigate(to: BrowseLocation(fsId: "icloud:\(account.id)"))
            }
            Button(L10n.tr(.icloudReauthAction), systemImage: "person.badge.key") {
              icloudEditorRequest = .reauth(account)
            }
            Button(L10n.tr(.disconnect), systemImage: "trash", role: .destructive) {
              confirmRemoveICloud(account)
            }
          } label: {
            Image(systemName: "ellipsis")
              .font(.system(size: 12, weight: .semibold))
              .foregroundStyle(LuminousPalette.ink2(scheme))
              .frame(width: 24, height: 24)
              .background(LuminousPalette.pillMuted(scheme), in: Circle())
          }
        }

        VStack(alignment: .leading, spacing: 2) {
          Text(account.displayTitle)
            .font(.subheadline.weight(.bold))
            .foregroundStyle(LuminousPalette.ink(scheme))
            .lineLimit(1)
          Text(account.appleId)
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(LuminousPalette.ink3(scheme))
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }
      .padding(13)
      .frame(maxWidth: .infinity, alignment: .leading)
      .luminousGlassCard(cornerRadius: 18, emphasis: .standard, shadowRadius: 8)
    }
    .buttonStyle(.plain)
    .contextMenu {
      Button(L10n.tr(.open), systemImage: "folder") {
        model.navigate(to: BrowseLocation(fsId: "icloud:\(account.id)"))
      }
      Button(L10n.tr(.icloudReauthAction), systemImage: "person.badge.key") {
        icloudEditorRequest = .reauth(account)
      }
      Button(L10n.tr(.actionRemoveAccount), systemImage: "trash", role: .destructive) {
        confirmRemoveICloud(account)
      }
    }
  }

  private func driveServerTile(_ account: DriveAccountConfig) -> some View {
    Button {
      swipeCoordinator.close()
      model.navigate(to: BrowseLocation(fsId: "gdrive:\(account.id)"))
    } label: {
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          ZStack {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
              .fill(LuminousPalette.emerald.opacity(scheme == .dark ? 0.22 : 0.14))
            Image(systemName: "icloud.fill")
              .font(.system(size: 16, weight: .semibold))
              .foregroundStyle(LuminousPalette.emerald)
          }
          .frame(width: 36, height: 36)
          Spacer()
          HStack(spacing: 4) {
            Circle()
              .fill(LuminousPalette.emerald)
              .frame(width: 6, height: 6)
            Text(L10n.tr(.live))
              .font(.system(size: 10, weight: .bold))
              .foregroundStyle(LuminousPalette.emerald)
          }
          .padding(.horizontal, 8)
          .padding(.vertical, 3.5)
          .background(LuminousPalette.emerald.opacity(scheme == .dark ? 0.20 : 0.12), in: Capsule())
          Menu {
            Button(L10n.tr(.open), systemImage: "folder") {
              swipeCoordinator.close()
              model.navigate(to: BrowseLocation(fsId: "gdrive:\(account.id)"))
            }
            Button(L10n.tr(.disconnect), systemImage: "trash", role: .destructive) {
              confirmRemoveDrive(account)
            }
          } label: {
            Image(systemName: "ellipsis")
              .font(.system(size: 12, weight: .semibold))
              .foregroundStyle(LuminousPalette.ink2(scheme))
              .frame(width: 24, height: 24)
              .background(LuminousPalette.pillMuted(scheme), in: Circle())
          }
        }

        VStack(alignment: .leading, spacing: 2) {
          Text(account.name)
            .font(.subheadline.weight(.bold))
            .foregroundStyle(LuminousPalette.ink(scheme))
            .lineLimit(1)
          Text(account.email ?? "Google Drive")
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(LuminousPalette.ink3(scheme))
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }
      .padding(13)
      .frame(maxWidth: .infinity, alignment: .leading)
      .luminousGlassCard(cornerRadius: 18, emphasis: .standard, shadowRadius: 8)
    }
    .buttonStyle(.plain)
    .contextMenu {
      Button(L10n.tr(.open), systemImage: "folder") {
        model.navigate(to: BrowseLocation(fsId: "gdrive:\(account.id)"))
      }
      Button(L10n.tr(.actionRemoveAccount), systemImage: "trash", role: .destructive) {
        confirmRemoveDrive(account)
      }
    }
  }

  private func ftpServerTile(_ server: FtpServerConfig) -> some View {
    Button {
      swipeCoordinator.close()
      // Virtual `/` of an FTP location already maps to `initialPath` (see FtpClientFileSystem).
      model.navigate(to: BrowseLocation(fsId: "ftp:\(server.id)"))
    } label: {
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          ZStack {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
              .fill(LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.22 : 0.14))
            Image(systemName: "server.rack")
              .font(.system(size: 16, weight: .semibold))
              .foregroundStyle(LuminousPalette.brandAccentText(scheme))
          }
          .frame(width: 36, height: 36)
          Spacer()
          HStack(spacing: 4) {
            Circle()
              .fill(LuminousPalette.brandBlue)
              .frame(width: 6, height: 6)
            Text("FTP")
              .font(.system(size: 10, weight: .bold))
              .foregroundStyle(LuminousPalette.brandAccentText(scheme))
          }
          .padding(.horizontal, 8)
          .padding(.vertical, 3.5)
          .background(
            LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.22 : 0.12), in: Capsule())
        }

        VStack(alignment: .leading, spacing: 2) {
          Text(server.displayName)
            .font(.subheadline.weight(.bold))
            .foregroundStyle(LuminousPalette.ink(scheme))
            .lineLimit(1)
          Text("\(server.host):\(server.port)")
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(LuminousPalette.ink3(scheme))
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }
      .padding(13)
      .frame(maxWidth: .infinity, alignment: .leading)
      .luminousGlassCard(cornerRadius: 18, emphasis: .standard, shadowRadius: 8)
    }
    .buttonStyle(.plain)
    .contextMenu {
      Button(L10n.tr(.open), systemImage: "folder") {
        model.navigate(to: BrowseLocation(fsId: "ftp:\(server.id)"))
      }
      Button(L10n.tr(.actionEditServer), systemImage: "pencil") {
        editingFtp = server
      }
      Button(L10n.tr(.actionDeleteServer), systemImage: "trash", role: .destructive) {
        confirmRemoveFtp(server)
      }
    }
  }

  // MARK: - External Section (Custom Swipeable Glass Rows)

  private var externalSection: some View {
    VStack(alignment: .leading, spacing: 9) {
      LuminousSectionHeader(L10n.tr(.sectionExternal))

      VStack(spacing: 8) {
        ForEach(model.mounts) { mount in
          LuminousSwipeRow(
            id: "mount:\(mount.id)",
            coordinator: swipeCoordinator,
            actions: [
              LuminousSwipeAction(
                title: L10n.tr(.actionUnmount),
                systemImage: "eject.fill",
                tint: .crimson
              ) {
                confirmRemoveMount(mount)
              }
            ],
            cornerRadius: 17,
            onTap: {
              model.navigate(to: BrowseLocation(fsId: "ext:\(mount.id)"))
            }
          ) {
            HStack(spacing: 12) {
              ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                  .fill(LuminousPalette.violet.opacity(scheme == .dark ? 0.22 : 0.14))
                Image(systemName: "externaldrive.fill")
                  .font(.system(size: 16, weight: .semibold))
                  .foregroundStyle(LuminousPalette.violet)
              }
              .frame(width: 38, height: 38)

              VStack(alignment: .leading, spacing: 2) {
                Text(mount.name)
                  .font(.subheadline.weight(.semibold))
                  .foregroundStyle(LuminousPalette.ink(scheme))
                  .lineLimit(1)
                Text(L10n.tr(.externalMountedSubtitle))
                  .font(.caption)
                  .foregroundStyle(LuminousPalette.ink3(scheme))
                  .lineLimit(1)
              }
              Spacer()
              Text("OTG")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(LuminousPalette.ink2(scheme))
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(LuminousPalette.pillMuted(scheme), in: Capsule())
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 11)
            .luminousGlassCard(cornerRadius: 17, emphasis: .standard, shadowRadius: 8)
          }
          .contextMenu {
            Button(L10n.tr(.open), systemImage: "folder") {
              model.navigate(to: BrowseLocation(fsId: "ext:\(mount.id)"))
            }
            Button(L10n.tr(.actionUnmount), systemImage: "eject", role: .destructive) {
              confirmRemoveMount(mount)
            }
          }
        }

        Button {
          swipeCoordinator.close()
          importingFolder = true
        } label: {
          HStack(spacing: 10) {
            Image(systemName: "plus.circle.fill")
              .font(.body)
              .foregroundStyle(LuminousPalette.brandAccentText(scheme))
            Text(L10n.tr(.externalAddFolderOrUsb))
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(LuminousPalette.brandAccentText(scheme))
            Spacer()
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 12)
          .luminousGlassCard(cornerRadius: 16, emphasis: .subtle, shadowRadius: 4)
        }
        .buttonStyle(.plain)
      }

      Text(L10n.tr(.externalFooterHint))
        .font(.caption2)
        .foregroundStyle(LuminousPalette.ink3(scheme))
        .padding(.horizontal, 4)
    }
  }

  // MARK: - Modal Triggers & Actions

  private func promptCreateRootFolder() {
    chrome.presentInput(
      LuminousInputModalState(
        title: L10n.tr(.modalNewFolderTitle),
        message: L10n.fmt(.modalNewFolderInFmt, model.localDisplayName),
        placeholder: L10n.tr(.modalFolderNamePlaceholder),
        initialValue: L10n.tr(.modalNewFolderDefault),
        submitTitle: L10n.tr(.create),
        iconSystemName: "folder.badge.plus"
      )
    ) { raw, _ in
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return }
      Task {
        do {
          let existing = Set(
            ((try? await model.localFS.list("/")) ?? []).map { $0.name.lowercased() })
          let unique = VfsPath.uniqueName(trimmed, isDirectory: true) {
            existing.contains($0.lowercased())
          }
          try await FileOperations.makeFolder(fs: model.localFS, dir: "/", name: unique)
          model.show(L10n.fmt(.toastCreatedFmt, unique))
          model.navigate(to: BrowseLocation(fsId: model.localFS.id, path: "/\(unique)"))
        } catch {
          model.show(error.localizedDescription)
        }
      }
    }
  }

  private func promptAddServer() {
    chrome.presentActionSheet(
      LuminousActionSheetState(
        title: L10n.tr(.modalAddServerTitle),
        message: L10n.tr(.modalAddServerMessage),
        options: [
          LuminousActionSheetOption(
            title: L10n.tr(.serverICloudTitle),
            subtitle: L10n.tr(.modalAddServerICloudSub),
            systemImage: "icloud.fill"
          ) {
            icloudEditorRequest = .add()
          },
          LuminousActionSheetOption(
            title: L10n.tr(.serverFtpTitle),
            subtitle: L10n.tr(.modalAddServerFtpSub),
            systemImage: "server.rack"
          ) {
            editingFtp = FtpServerConfig(name: "", host: "", port: 21)
          },
          LuminousActionSheetOption(
            title: "Google Drive",
            subtitle: L10n.tr(.modalAddServerDriveSub),
            systemImage: "icloud"
          ) {
            addingDrive = true
          },
        ]
      )
    )
  }

  private func promptRenameFavorite(_ fav: FavoriteItem) {
    chrome.presentInput(
      LuminousInputModalState(
        title: L10n.tr(.modalRenameFavoriteTitle),
        message: fav.path,
        placeholder: L10n.tr(.modalNamePlaceholder),
        initialValue: fav.name,
        submitTitle: L10n.tr(.save),
        iconSystemName: "star.fill"
      )
    ) { newName, _ in
      model.renameFavorite(id: fav.id, newName: newName)
    }
  }

  private func confirmRemoveFavorite(_ fav: FavoriteItem) {
    chrome.presentConfirm(
      LuminousConfirmModalState(
        title: L10n.tr(.modalRemoveFavoriteTitle),
        message: L10n.tr(.modalRemoveFavoriteMessage),
        targetTitle: fav.name,
        targetSubtitle: fav.path,
        targetBadge: LuminousFileTypeBadge(label: nil, systemImage: "star.fill", tone: .amber),
        confirmTitle: L10n.tr(.remove),
        cancelTitle: L10n.tr(.cancel),
        isDestructive: true
      )
    ) {
      model.removeFavorite(id: fav.id)
      model.show(L10n.tr(.toastRemovedFromFavorites))
    }
  }

  private func confirmRemoveMount(_ mount: MountedFolder) {
    chrome.presentConfirm(
      LuminousConfirmModalState(
        title: L10n.tr(.modalUnmountTitle),
        message: L10n.tr(.modalUnmountMessage),
        targetTitle: mount.name,
        targetSubtitle: L10n.tr(.modalUnmountSubtitle),
        targetBadge: LuminousFileTypeBadge(
          label: "OTG", systemImage: "externaldrive", tone: .violet),
        confirmTitle: L10n.tr(.actionUnmount),
        cancelTitle: L10n.tr(.cancel),
        isDestructive: true
      )
    ) {
      model.removeMount(mount)
      model.show(L10n.fmt(.toastUnmountedFmt, mount.name))
    }
  }

  private func confirmRemoveFtp(_ server: FtpServerConfig) {
    chrome.presentConfirm(
      LuminousConfirmModalState(
        title: L10n.tr(.modalDeleteFtpTitle),
        message: L10n.tr(.modalDeleteFtpMessage),
        targetTitle: server.displayName,
        targetSubtitle: "ftp://\(server.host):\(server.port)",
        targetBadge: LuminousFileTypeBadge(label: "FTP", systemImage: "server.rack", tone: .cobalt),
        confirmTitle: L10n.tr(.actionDeleteServer),
        cancelTitle: L10n.tr(.cancel),
        isDestructive: true
      )
    ) {
      model.removeFtpServer(server)
      model.show(L10n.fmt(.toastRemovedFmt, server.displayName))
    }
  }

  private func confirmRemoveDrive(_ account: DriveAccountConfig) {
    chrome.presentConfirm(
      LuminousConfirmModalState(
        title: L10n.tr(.modalRemoveDriveTitle),
        message: L10n.tr(.modalRemoveDriveMessage),
        targetTitle: account.name,
        targetSubtitle: account.email ?? "Google Drive",
        targetBadge: LuminousFileTypeBadge(label: nil, systemImage: "icloud.fill", tone: .emerald),
        confirmTitle: L10n.tr(.actionRemoveAccount),
        cancelTitle: L10n.tr(.cancel),
        isDestructive: true
      )
    ) {
      model.removeDriveAccount(account)
      model.show(L10n.fmt(.toastRemovedFmt, account.name))
    }
  }

  private func confirmRemoveICloud(_ account: ICloudAccountConfig) {
    chrome.presentConfirm(
      LuminousConfirmModalState(
        title: L10n.tr(.modalRemoveICloudTitle),
        message: L10n.tr(.modalRemoveICloudMessage),
        targetTitle: account.displayTitle,
        targetSubtitle: account.appleId,
        targetBadge: LuminousFileTypeBadge(label: nil, systemImage: "icloud.fill", tone: .cobalt),
        confirmTitle: L10n.tr(.actionRemoveAccount),
        cancelTitle: L10n.tr(.cancel),
        isDestructive: true
      )
    ) {
      model.removeICloudAccount(account)
      model.show(L10n.fmt(.toastRemovedFmt, account.displayTitle))
    }
  }

  private func importFilesToReceived(_ urls: [URL]) {
    let fs = model.localFS
    model.runOperation(title: L10n.tr(.opImporting)) { progress in
      if !(await fs.exists("/Received")) {
        try? await fs.createDirectory("/Received")
      }
      var count = 0
      for url in urls {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let parent = url.deletingLastPathComponent()
        let src = LocalFileSystem(id: "import", displayName: "import", rootURL: parent)
        let r = try await FileOperations.transfer(
          [VfsItem(fs: src, path: "/" + url.lastPathComponent)], to: fs, destDir: "/Received",
          move: false, progress: progress)
        count += r.succeeded
      }
      return L10n.fmt(.toastImportedToReceivedFmt, count)
    }
  }

  @ViewBuilder
  private func favoriteMenuItems(_ fav: FavoriteItem, index idx: Int) -> some View {
    Button(L10n.tr(.rename), systemImage: "pencil") {
      promptRenameFavorite(fav)
    }
    if idx > 0 {
      Button(L10n.tr(.actionMoveUp), systemImage: "arrow.up") {
        model.moveFavorite(id: fav.id, delta: -1)
      }
    }
    if idx < model.favorites.count - 1 {
      Button(L10n.tr(.actionMoveDown), systemImage: "arrow.down") {
        model.moveFavorite(id: fav.id, delta: 1)
      }
    }
    Divider()
    Button(L10n.tr(.actionRemoveFromFavorites), systemImage: "star.slash", role: .destructive) {
      confirmRemoveFavorite(fav)
    }
  }
}

/// Full management sheet for Favorites (reorder, rename, remove, or open) styled in Luminous Glass.
struct FavoritesView: View {
  @ObservedObject var model: AppModel
  var onOpen: ((BrowseLocation) -> Void)? = nil
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared
  @StateObject private var swipeCoordinator = SwipeRowCoordinator()
  @State private var renaming: FavoriteItem?
  @State private var removing: FavoriteItem?

  var body: some View {
    let _ = l10n.resolved
    ZStack {
      NavigationStack {
        ZStack {
          LuminousCanvasBackground()

          if model.favorites.isEmpty {
            VStack(spacing: 14) {
              Image(systemName: "star")
                .font(.system(size: 36, weight: .semibold))
                .foregroundStyle(LuminousPalette.amber)
              Text(L10n.tr(.favoritesEmptySheetTitle))
                .font(.headline.weight(.bold))
                .foregroundStyle(LuminousPalette.ink(scheme))
              Text(L10n.tr(.favoritesEmptySheetSubtitle))
                .font(.subheadline)
                .foregroundStyle(LuminousPalette.ink3(scheme))
                .multilineTextAlignment(.center)
              Button(L10n.tr(.favoritesRestoreDefaults)) { model.restoreDefaultFavorites() }
                .buttonStyle(LuminousPrimaryButtonStyle(isCompact: true))
            }
            .padding(28)
            .luminousGlassCard(cornerRadius: 24, emphasis: .standard, shadowRadius: 12)
            .padding(24)
          } else {
            ScrollView {
              LazyVStack(spacing: 9) {
                ForEach(Array(model.favorites.enumerated()), id: \.element.id) { idx, fav in
                  let targetPath = fav.isDirectory ? fav.path : VfsPath.parent(fav.path)
                  LuminousSwipeRow(
                    id: "manage-fav:\(fav.id)",
                    coordinator: swipeCoordinator,
                    actions: [
                      LuminousSwipeAction(
                        title: L10n.tr(.rename), systemImage: "pencil", tint: .cobalt
                      ) {
                        renaming = fav
                      },
                      LuminousSwipeAction(
                        title: L10n.tr(.remove), systemImage: "trash", tint: .crimson
                      ) {
                        removing = fav
                      },
                    ],
                    cornerRadius: 16,
                    onTap: {
                      model.touchFavorite(fsId: fav.fsId, path: fav.path)
                      let loc = BrowseLocation(fsId: fav.fsId, path: targetPath)
                      if let onOpen = onOpen {
                        onOpen(loc)
                      } else {
                        dismiss()
                        model.navigate(to: loc)
                      }
                    }
                  ) {
                    HStack(spacing: 12) {
                      ZStack {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                          .fill(LuminousPalette.amber.opacity(scheme == .dark ? 0.22 : 0.14))
                        Image(systemName: fav.isDirectory ? "star.fill" : "doc.text.fill")
                          .font(.subheadline.weight(.semibold))
                          .foregroundStyle(LuminousPalette.amber)
                      }
                      .frame(width: 36, height: 36)

                      VStack(alignment: .leading, spacing: 2) {
                        Text(fav.name)
                          .font(.subheadline.weight(.semibold))
                          .foregroundStyle(LuminousPalette.ink(scheme))
                        Text("\(fav.fsId == "local" ? "" : "\(fav.fsId) · ")\(fav.path)")
                          .font(.caption)
                          .foregroundStyle(LuminousPalette.ink3(scheme))
                          .lineLimit(1)
                          .truncationMode(.middle)
                      }

                      Spacer()

                      Menu {
                        Button(L10n.tr(.rename), systemImage: "pencil") { renaming = fav }
                        if idx > 0 {
                          Button(L10n.tr(.actionMoveUp), systemImage: "arrow.up") {
                            model.moveFavorite(id: fav.id, delta: -1)
                          }
                        }
                        if idx < model.favorites.count - 1 {
                          Button(L10n.tr(.actionMoveDown), systemImage: "arrow.down") {
                            model.moveFavorite(id: fav.id, delta: 1)
                          }
                        }
                        Divider()
                        Button(L10n.tr(.remove), systemImage: "trash", role: .destructive) {
                          removing = fav
                        }
                      } label: {
                        Image(systemName: "ellipsis.circle")
                          .font(.body)
                          .foregroundStyle(LuminousPalette.ink3(scheme))
                          .padding(4)
                      }
                    }
                    .padding(.horizontal, 13)
                    .padding(.vertical, 10)
                    .luminousGlassCard(cornerRadius: 16, emphasis: .standard, shadowRadius: 6)
                  }
                }
              }
              .padding(16)
            }
          }
        }
        .navigationTitle(L10n.tr(.sectionFavorites))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button(L10n.tr(.done)) { dismiss() }
          }
        }
      }

      if let fav = renaming {
        LuminousInputOverlay(
          state: LuminousInputModalState(
            title: L10n.tr(.modalRenameFavoriteTitle),
            message: fav.path,
            placeholder: L10n.tr(.modalNamePlaceholder),
            initialValue: fav.name,
            submitTitle: L10n.tr(.save),
            iconSystemName: "star.fill"
          ),
          onSubmit: { newName, _ in
            model.renameFavorite(id: fav.id, newName: newName)
            renaming = nil
          },
          onCancel: { renaming = nil }
        )
      }

      if let fav = removing {
        LuminousConfirmOverlay(
          state: LuminousConfirmModalState(
            title: L10n.tr(.modalRemoveFavoriteTitle),
            message: L10n.tr(.modalRemoveFavoriteMessage),
            targetTitle: fav.name,
            targetSubtitle: fav.path,
            targetBadge: LuminousFileTypeBadge(label: nil, systemImage: "star.fill", tone: .amber),
            confirmTitle: L10n.tr(.remove),
            cancelTitle: L10n.tr(.cancel),
            isDestructive: true
          ),
          onConfirm: {
            model.removeFavorite(id: fav.id)
            removing = nil
          },
          onCancel: { removing = nil }
        )
      }
    }
    .animation(.spring(response: 0.28, dampingFraction: 0.84), value: renaming?.id)
    .animation(.spring(response: 0.28, dampingFraction: 0.84), value: removing?.id)
  }
}
