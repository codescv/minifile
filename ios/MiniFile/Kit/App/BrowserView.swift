import CryptoKit
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// A file to open in a viewer.
struct OpenedFile: Identifiable {
  let id = UUID()
  let item: VfsItem
  let node: VfsNode
}

/// Directory browser for any backend styled in Concept C (Luminous Glass): translucent breadcrumb
/// capsule, frosted glass rows with custom swipe pills, bespoke glass modals, and floating
/// frosted-glass Multi-Select Action Dock.
struct BrowserView: View {
  @EnvironmentObject var model: AppModel
  @EnvironmentObject var services: ServicesModel
  @EnvironmentObject var chrome: LuminousChromeState
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared
  let location: BrowseLocation

  @StateObject private var swipeCoordinator = SwipeRowCoordinator()
  @State private var nodes: [VfsNode] = []
  @State private var loading = false
  @State private var error: String?
  @State private var icloudActionError: ICloudError?
  @State private var sharedAlbumsSoftHint: String?
  @State private var icloudEditorRequest: ICloudEditorRequest?
  @State private var search = ""
  @State private var showSearchBar = false
  @State private var searchResults: [VfsNode]?
  @State private var searching = false
  @State private var selecting = false
  @State private var selection = Set<String>()
  @State private var opened: OpenedFile?
  @State private var importing = false
  @State private var importingPhotos = false
  @State private var pickedPhotoItems: [PhotosPickerItem] = []
  @State private var destinationMove: Bool?
  @State private var pendingItems: [VfsItem] = []
  @State private var properties: VfsNode?
  @State private var sendingItems: [VfsItem]?
  @State private var shareURLs: [URL]?
  @FocusState private var searchFieldFocused: Bool

  private var fs: VirtualFileSystem? { model.fileSystem(location.fsId) }

  private var isCurrentLocationReadOnly: Bool {
    fs?.isReadOnly(at: location.path) ?? true
  }

  private func canMutateNode(_ node: VfsNode) -> Bool {
    guard let fs = fs else { return false }
    if fs.isReadOnly(at: node.path) { return false }
    if fs.kind == .icloud && node.path == ICloudVirtualPath.driveRoot { return false }
    return true
  }

  private var displayed: [VfsNode] {
    let base: [VfsNode]
    if let results = searchResults {
      base = results
    } else if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      base = nodes.filter { VfsSearch.matches($0.name, query: search) }
    } else {
      base = nodes
    }
    let visible = model.settings.showHidden ? base : base.filter { !$0.isHidden }
    return visible.sorted(
      by: model.settings.sortField, ascending: model.settings.sortAscending,
      foldersFirst: model.settings.foldersFirst)
  }

  private var selectedNodes: [VfsNode] {
    displayed.filter { selection.contains($0.path) }
  }

  private var selectedItems: [VfsItem] {
    guard let fs = fs else { return [] }
    return selectedNodes.map { VfsItem(fs: fs, path: $0.path) }
  }

  private var sortSummary: String {
    let fieldLabel: String
    switch model.settings.sortField {
    case .name: fieldLabel = L10n.tr(.sortName)
    case .size: fieldLabel = L10n.tr(.sortSize)
    case .date: fieldLabel = L10n.tr(.sortDate)
    case .type: fieldLabel = L10n.tr(.sortType)
    }
    return L10n.fmt(.sortSummaryFmt, fieldLabel, model.settings.sortAscending ? "↑" : "↓")
  }

  var body: some View {
    let _ = l10n.resolved
    ZStack(alignment: .bottom) {
      LuminousCanvasBackground()

      VStack(spacing: 0) {
        VStack(spacing: 9) {
          BreadcrumbBar(
            location: location, rootName: fs.map { model.displayName(for: $0) } ?? "",
            kind: fs?.kind ?? .local)
          if showSearchBar {
            searchCapsule
              .transition(.move(edge: .top).combined(with: .opacity))
          }
          browserSubbar
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 8)

        content
      }

      if selecting {
        multiSelectDock
          .ignoresSafeArea(.keyboard, edges: .bottom)
          .transition(.move(edge: .bottom).combined(with: .opacity))
      } else if model.clipboard != nil, let fs = fs {
        ClipboardBar(model: model, fs: fs, currentPath: location.path)
          .padding(.bottom, 84)
          .ignoresSafeArea(.keyboard, edges: .bottom)
          .transition(.move(edge: .bottom).combined(with: .opacity))
      }
    }
    .animation(.spring(response: 0.28, dampingFraction: 0.82), value: selecting)
    .animation(.spring(response: 0.26, dampingFraction: 0.84), value: showSearchBar)
    .navigationTitle(
      VfsPath.isRoot(location.path)
        ? (fs.map { model.displayName(for: $0) } ?? "") : VfsPath.name(location.path)
    )
    .navigationBarTitleDisplayMode(.inline)
    .toolbar { toolbarContent }
    .task(id: location) { await load() }
    .onDisappear {
      if selecting {
        chrome.hideMainDock = false
      }
    }
    .onChange(of: selecting) { _, isSelecting in
      chrome.hideMainDock = isSelecting
      if isSelecting {
        swipeCoordinator.close()
      }
    }
    .onChange(of: search) { _, v in
      if v.isEmpty { searchResults = nil }
    }
    .onReceive(NotificationCenter.default.publisher(for: .miniFileDidChange)) { _ in
      Task { await load() }
    }
    .fullScreenCover(item: $opened) { f in
      FileViewerScreen(file: f, siblings: displayed.filter { !$0.isDirectory })
        .environmentObject(model)
    }
    .fileImporter(
      isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true
    ) { result in
      if case .success(let urls) = result { importFiles(urls) }
    }
    .photosPicker(
      isPresented: $importingPhotos,
      selection: $pickedPhotoItems,
      maxSelectionCount: 50,
      matching: .any(of: [.images, .videos]),
      preferredItemEncoding: .current
    )
    .onChange(of: pickedPhotoItems) { _, items in
      guard !items.isEmpty else { return }
      let toImport = items
      pickedPhotoItems = []
      importFromPhotosPicker(toImport)
    }
    .sheet(
      isPresented: Binding(
        get: { destinationMove != nil }, set: { if !$0 { destinationMove = nil } })
    ) {
      let hasMedia = pendingItems.contains {
        ExportNaming.isSupportedMediaFilename(VfsPath.name($0.path))
      }
      DestinationPicker(
        move: destinationMove ?? false,
        onSaveToPhotos: (!(destinationMove ?? false) && hasMedia)
          ? {
            let items = pendingItems
            destinationMove = nil
            saveItemsToPhotos(items)
            exitSelection()
          } : nil
      ) { destFS, dir in
        model.transfer(pendingItems, to: destFS, dir: dir, move: destinationMove ?? false)
        destinationMove = nil
        exitSelection()
      }
      .environmentObject(model)
    }
    .sheet(item: $properties) { node in
      PropertiesSheet(node: node, fs: fs)
        .environmentObject(model)
        .presentationDetents([.medium, .large])
    }
    .sheet(
      isPresented: Binding(get: { sendingItems != nil }, set: { if !$0 { sendingItems = nil } })
    ) {
      SendToDeviceSheet(items: sendingItems ?? [])
        .environmentObject(services)
        .environmentObject(model)
    }
    .sheet(isPresented: Binding(get: { shareURLs != nil }, set: { if !$0 { shareURLs = nil } })) {
      ActivityView(items: shareURLs ?? [])
    }
    .sheet(item: $icloudEditorRequest) { req in
      ICloudAccountEditor(request: req) {
        Task { await load(forceClearCaches: true) }
      }
      .environmentObject(model)
    }
  }

  // MARK: - Search & Subbar

  private var searchCapsule: some View {
    HStack(spacing: 8) {
      Image(systemName: "magnifyingglass")
        .font(.footnote.weight(.semibold))
        .foregroundStyle(LuminousPalette.ink3(scheme))
      TextField(L10n.tr(.searchInFolderPlaceholder), text: $search)
        .font(.subheadline)
        .foregroundStyle(LuminousPalette.ink(scheme))
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .focused($searchFieldFocused)
        .submitLabel(.search)
        .onSubmit { runSearch() }
      if !search.isEmpty {
        Button {
          search = ""
          searchResults = nil
        } label: {
          Image(systemName: "xmark.circle.fill")
            .font(.subheadline)
            .foregroundStyle(LuminousPalette.ink4(scheme))
        }
        .buttonStyle(.plain)
      }
      Button(L10n.tr(.cancel)) {
        search = ""
        searchResults = nil
        searchFieldFocused = false
        showSearchBar = false
      }
      .font(.caption.weight(.semibold))
      .foregroundStyle(LuminousPalette.brandAccentText(scheme))
      .buttonStyle(.plain)
    }
    .padding(.horizontal, 13)
    .padding(.vertical, 9)
    .luminousGlassCard(cornerRadius: 999, emphasis: .strong, shadowRadius: 6)
  }

  private var browserSubbar: some View {
    HStack(spacing: 8) {
      if selecting {
        Text(L10n.fmt(.selectedCountFmt, selection.count))
          .font(.caption.weight(.bold))
          .monospacedDigit()
          .foregroundStyle(LuminousPalette.brandAccentText(scheme))
          .padding(.horizontal, 11)
          .padding(.vertical, 5.5)
          .background(
            LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.22 : 0.14), in: Capsule()
          )
          .overlay(
            Capsule().strokeBorder(
              LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.40 : 0.28), lineWidth: 0.8)
          )

        Button(L10n.tr(.actionInvert)) {
          selection = Set(displayed.map(\.path)).subtracting(selection)
        }
        .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))

        Menu {
          let items = selectedItems
          let writable = !isCurrentLocationReadOnly
          if writable {
            Button(L10n.tr(.cut), systemImage: "scissors") {
              model.clipboard = Clipboard(items: items, move: true)
              model.show(L10n.fmt(.toastCutItemsFmt, items.count))
              exitSelection()
            }
          }
          Button(L10n.tr(.actionCopyToEllipsis), systemImage: "folder.badge.plus") {
            pendingItems = items
            destinationMove = false
          }
          if items.contains(where: { ExportNaming.isSupportedMediaFilename(VfsPath.name($0.path)) })
          {
            Button(L10n.tr(.gallerySaveToPhotos), systemImage: "photo.badge.arrow.down") {
              saveItemsToPhotos(items)
              exitSelection()
            }
          }
          Button(L10n.tr(.actionShareEllipsis), systemImage: "square.and.arrow.up") {
            share(items)
          }
        } label: {
          Label(L10n.tr(.more), systemImage: "ellipsis")
            .font(.caption.weight(.semibold))
            .foregroundStyle(LuminousPalette.ink2(scheme))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .luminousGlassCard(cornerRadius: 999, emphasis: .standard, shadowRadius: 4)
        }
        .disabled(selectedItems.isEmpty)
      } else {
        Text(
          searchResults != nil
            ? L10n.fmt(.browserResultsCountFmt, displayed.count)
            : (displayed.count == 1
              ? L10n.tr(.browserItemOne)
              : L10n.fmt(.browserItemsCountFmt, displayed.count))
        )
        .font(.caption.weight(.semibold))
        .monospacedDigit()
        .foregroundStyle(LuminousPalette.ink3(scheme))
        .padding(.horizontal, 10)
        .padding(.vertical, 5.5)
        .luminousGlassCard(cornerRadius: 999, emphasis: .subtle, shadowRadius: 3)

        Button {
          showSearchBar.toggle()
          if showSearchBar {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
              searchFieldFocused = true
            }
          }
        } label: {
          Image(systemName: "magnifyingglass")
            .font(.caption.weight(.semibold))
            .foregroundStyle(
              showSearchBar
                ? LuminousPalette.brandAccentText(scheme) : LuminousPalette.ink2(scheme)
            )
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .luminousGlassCard(
              cornerRadius: 999, emphasis: .standard, isSelected: showSearchBar, shadowRadius: 4)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.tr(.a11ySearchFolder))
      }

      Spacer()

      Menu {
        Picker(L10n.tr(.sortByTitle), selection: $model.settings.sortField) {
          Text(L10n.tr(.sortName)).tag(SortField.name)
          Text(L10n.tr(.sortSize)).tag(SortField.size)
          Text(L10n.tr(.sortDate)).tag(SortField.date)
          Text(L10n.tr(.sortType)).tag(SortField.type)
        }
        Toggle(L10n.tr(.sortAscending), isOn: $model.settings.sortAscending)
        Toggle(L10n.tr(.sortFoldersFirst), isOn: $model.settings.foldersFirst)
        Toggle(L10n.tr(.sortShowHidden), isOn: $model.settings.showHidden)
      } label: {
        Text(sortSummary)
          .font(.caption.weight(.semibold))
          .foregroundStyle(LuminousPalette.ink2(scheme))
          .padding(.horizontal, 11)
          .padding(.vertical, 6)
          .luminousGlassCard(cornerRadius: 999, emphasis: .standard, shadowRadius: 4)
      }
    }
  }

  // MARK: - Content

  @ViewBuilder private var content: some View {
    if fs == nil {
      glassEmptyState(
        icon: "externaldrive.badge.xmark",
        title: L10n.tr(.emptyLocationUnavailable),
        message: L10n.tr(.emptyLocationUnavailableMsg)
      )
    } else if let e = error, nodes.isEmpty {
      glassEmptyState(
        icon: "exclamationmark.triangle",
        title: L10n.tr(.emptyCouldntLoadFolder),
        message: e
      ) {
        HStack(spacing: 10) {
          if let icloudErr = icloudActionError,
            let acc = model.icloudAccount(for: location.fsId)
          {
            switch icloudErr {
            case .reauthRequired:
              Button(L10n.tr(.icloudReauthAction)) {
                icloudEditorRequest = .reauth(acc)
              }
              .buttonStyle(LuminousPrimaryButtonStyle(isCompact: true))
            case .pcsRequired(let svc):
              Button(L10n.tr(.icloudApprovePcsAction)) {
                icloudEditorRequest = .pcsApproval(acc, services: [svc])
              }
              .buttonStyle(LuminousPrimaryButtonStyle(isCompact: true))
            default:
              EmptyView()
            }
          }
          Button(L10n.tr(.retry)) { Task { await load(forceClearCaches: true) } }
            .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))
        }
      }
    } else if loading && nodes.isEmpty || searching {
      VStack(spacing: 12) {
        ProgressView()
          .tint(LuminousPalette.brandBlue)
        Text(searching ? L10n.tr(.searchingEllipsis) : L10n.tr(.loadingEllipsis))
          .font(.subheadline.weight(.medium))
          .foregroundStyle(LuminousPalette.ink3(scheme))
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if displayed.isEmpty {
      if let softHint = sharedAlbumsSoftHint, searchResults == nil && search.isEmpty {
        glassEmptyState(
          icon: "exclamationmark.triangle",
          title: softHint,
          message: L10n.tr(.icloudSharedAlbumsLoadFailedMsg)
        ) {
          Button(L10n.tr(.retry)) { Task { await load(forceClearCaches: true) } }
            .buttonStyle(LuminousPrimaryButtonStyle(isCompact: true))
        }
      } else {
        glassEmptyState(
          icon: searchResults != nil || !search.isEmpty ? "magnifyingglass" : "folder",
          title: searchResults != nil || !search.isEmpty
            ? L10n.tr(.emptyNoResults) : L10n.tr(.emptyFolderTitle),
          message: searchResults != nil || !search.isEmpty
            ? L10n.tr(.emptyNoResultsMsg)
            : L10n.tr(.emptyFolderMsg)
        ) {
          if searchResults == nil && search.isEmpty && !isCurrentLocationReadOnly {
            HStack(spacing: 10) {
              Button(L10n.tr(.modalNewFolderTitle)) { promptNewFolder() }
                .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))
              Button(L10n.tr(.actionNewFile)) { promptNewFile() }
                .buttonStyle(LuminousPrimaryButtonStyle(isCompact: true))
            }
          }
        }
      }
    } else if model.settings.gridMode {
      ScrollView {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 152), spacing: 10)], spacing: 10) {
          ForEach(displayed) { node in
            FileGridCell(
              node: node,
              selected: selection.contains(node.path),
              selecting: selecting,
              isFavorite: model.isFavorite(fsId: location.fsId, path: node.path),
              thumbnailProvider: fs as? ICloudThumbnailProviding,
              fsId: location.fsId
            )
            .onTapGesture { tap(node) }
            .contextMenu { contextMenu(node) }
          }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, bottomScrollClearance)
      }
      .refreshable { await load(forceClearCaches: true) }
    } else {
      ScrollView {
        LazyVStack(spacing: 8) {
          ForEach(displayed) { node in
            LuminousSwipeRow(
              id: node.path,
              coordinator: swipeCoordinator,
              actions: swipeActions(for: node),
              isSwipeEnabled: !selecting,
              cornerRadius: 16,
              onTap: { tap(node) }
            ) {
              FileRow(
                node: node,
                selected: selection.contains(node.path),
                selecting: selecting,
                showPath: searchResults != nil,
                isFavorite: model.isFavorite(fsId: location.fsId, path: node.path),
                thumbnailProvider: fs as? ICloudThumbnailProviding,
                fsId: location.fsId
              )
            }
            .contextMenu { contextMenu(node) }
          }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, bottomScrollClearance)
      }
      .refreshable { await load(forceClearCaches: true) }
      .simultaneousGesture(
        TapGesture().onEnded {
          if swipeCoordinator.openRowId != nil {
            swipeCoordinator.close()
          }
        }
      )
    }
  }

  private var bottomScrollClearance: CGFloat {
    if selecting { return 112 }
    if model.clipboard != nil { return 168 }
    return LuminousLayout.floatingDockBottomInset
  }

  private func swipeActions(for node: VfsNode) -> [LuminousSwipeAction] {
    guard fs != nil else { return [] }
    if !canMutateNode(node) {
      return [
        LuminousSwipeAction(title: L10n.tr(.info), systemImage: "info.circle", tint: .cobalt) {
          properties = node
        }
      ]
    }
    return [
      LuminousSwipeAction(title: L10n.tr(.rename), systemImage: "pencil", tint: .cobalt) {
        promptRename(node)
      },
      LuminousSwipeAction(title: L10n.tr(.delete), systemImage: "trash.fill", tint: .crimson) {
        promptDelete(nodes: [node])
      },
    ]
  }

  private func glassEmptyState<Actions: View>(
    icon: String, title: String, message: String, @ViewBuilder actions: () -> Actions
  ) -> some View {
    VStack {
      Spacer(minLength: 40)
      VStack(spacing: 12) {
        ZStack {
          Circle()
            .fill(LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.20 : 0.12))
          Image(systemName: icon)
            .font(.system(size: 26, weight: .semibold))
            .foregroundStyle(LuminousPalette.brandAccentText(scheme))
        }
        .frame(width: 60, height: 60)

        Text(title)
          .font(.headline.weight(.bold))
          .foregroundStyle(LuminousPalette.ink(scheme))
        Text(message)
          .font(.subheadline)
          .foregroundStyle(LuminousPalette.ink3(scheme))
          .multilineTextAlignment(.center)
        actions()
          .padding(.top, 4)
      }
      .padding(24)
      .frame(maxWidth: 320)
      .luminousGlassCard(cornerRadius: 24, emphasis: .standard, shadowRadius: 12)
      .padding(.horizontal, 24)
      Spacer()
    }
    .padding(.bottom, LuminousLayout.floatingDockBottomInset)
  }

  private func glassEmptyState(icon: String, title: String, message: String) -> some View {
    glassEmptyState(icon: icon, title: title, message: message) { EmptyView() }
  }

  // MARK: - Toolbar

  @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
    ToolbarItemGroup(placement: .topBarTrailing) {
      if selecting {
        Button(
          selection.count == displayed.count && !displayed.isEmpty
            ? L10n.tr(.none) : L10n.tr(.all)
        ) {
          selection =
            selection.count == displayed.count ? [] : Set(displayed.map(\.path))
        }
        .font(.subheadline.weight(.semibold))

        Button(L10n.tr(.done)) { exitSelection() }
          .font(.subheadline.weight(.bold))
      } else {
        Button {
          model.settings.gridMode.toggle()
        } label: {
          Image(systemName: model.settings.gridMode ? "list.bullet" : "square.grid.2x2")
        }
        .accessibilityLabel(
          model.settings.gridMode ? L10n.tr(.a11yListView) : L10n.tr(.a11yGridView))

        Menu {
          Button(L10n.tr(.select), systemImage: "checkmark.circle") { selecting = true }
          if !isCurrentLocationReadOnly {
            Button(L10n.tr(.modalNewFolderTitle), systemImage: "folder.badge.plus") {
              promptNewFolder()
            }
            Button(L10n.tr(.actionNewFile), systemImage: "doc.badge.plus") { promptNewFile() }
            Button(L10n.tr(.actionImportFiles), systemImage: "square.and.arrow.down") {
              importing = true
            }
            Button(L10n.tr(.galleryImportFromPhotos), systemImage: "photo.on.rectangle.angled") {
              importingPhotos = true
            }
          }
          if model.clipboard != nil, let fs = fs, !isCurrentLocationReadOnly {
            Button(L10n.tr(.paste), systemImage: "doc.on.clipboard") {
              model.paste(into: fs, dir: location.path)
            }
          }
          let curIsFav = model.isFavorite(fsId: location.fsId, path: location.path)
          Button(
            curIsFav ? L10n.tr(.actionRemoveFromFavorites) : L10n.tr(.actionAddToFavorites),
            systemImage: curIsFav ? "star.slash" : "star"
          ) {
            let label =
              VfsPath.isRoot(location.path)
              ? (fs.map { model.displayName(for: $0) } ?? L10n.tr(.folder))
              : VfsPath.name(location.path)
            let dirNode = VfsNode(path: location.path, name: label, isDirectory: true)
            model.toggleFavorite(node: dirNode, fsId: location.fsId)
          }
        } label: {
          Image(systemName: "ellipsis.circle")
        }
      }
    }
  }

  // MARK: - Floating Frosted-Glass Multi-Select Action Dock (Concept C Screen 02)

  private var multiSelectDock: some View {
    let items = selectedItems
    let disabled = items.isEmpty
    let writable = !isCurrentLocationReadOnly && selectedNodes.allSatisfy { canMutateNode($0) }
    let dockShape = RoundedRectangle(cornerRadius: 26, style: .continuous)

    return HStack(spacing: 4) {
      dockButton(title: L10n.tr(.copy), icon: "doc.on.doc", disabled: disabled) {
        model.clipboard = Clipboard(items: items, move: false)
        model.show(L10n.fmt(.toastCopiedItemsFmt, items.count))
        exitSelection()
      }

      if writable {
        dockButton(title: L10n.tr(.dockMove), icon: "folder", disabled: disabled) {
          pendingItems = items
          destinationMove = true
        }
        dockButton(title: L10n.tr(.dockArchive), icon: "doc.zipper", disabled: disabled) {
          promptCompress(items)
        }
      } else {
        dockButton(title: L10n.tr(.dockCopyTo), icon: "folder.badge.plus", disabled: disabled) {
          pendingItems = items
          destinationMove = false
        }
        dockButton(title: L10n.tr(.share), icon: "square.and.arrow.up", disabled: disabled) {
          share(items)
        }
      }

      dockButton(
        title: L10n.tr(.send),
        icon: "dot.radiowaves.left.and.right",
        disabled: disabled,
        tint: LuminousPalette.brandAccentText(scheme)
      ) {
        sendingItems = items
      }

      if writable {
        dockButton(
          title: L10n.tr(.delete),
          icon: "trash",
          disabled: disabled,
          tint: LuminousPalette.crimson(scheme)
        ) {
          promptDelete(nodes: selectedNodes)
        }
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

  private func dockButton(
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

  // MARK: - Context Menu

  @ViewBuilder private func contextMenu(_ node: VfsNode) -> some View {
    if let fs = fs {
      let item = VfsItem(fs: fs, path: node.path)
      let mutable = canMutateNode(node)
      Button(L10n.tr(.open), systemImage: "arrow.up.forward.app") { tap(node) }
      if mutable {
        Button(L10n.tr(.rename), systemImage: "pencil") { promptRename(node) }
      }
      Button(L10n.tr(.copy), systemImage: "doc.on.doc") {
        model.clipboard = Clipboard(items: [item], move: false)
        model.show(L10n.fmt(.toastCopiedNameFmt, node.name))
      }
      if mutable {
        Button(L10n.tr(.cut), systemImage: "scissors") {
          model.clipboard = Clipboard(items: [item], move: true)
          model.show(L10n.fmt(.toastCutNameFmt, node.name))
        }
      }
      Button(L10n.tr(.actionCopyToEllipsis), systemImage: "folder.badge.plus") {
        pendingItems = [item]
        destinationMove = false
      }
      if mutable {
        Button(L10n.tr(.actionMoveToEllipsis), systemImage: "folder") {
          pendingItems = [item]
          destinationMove = true
        }
        Button(L10n.tr(.actionCompressZip), systemImage: "doc.zipper") {
          promptCompress([item])
        }
      }
      if node.kind == .archive && !isCurrentLocationReadOnly {
        Button(L10n.tr(.actionExtractHere), systemImage: "arrow.up.bin") {
          model.extract(item, into: fs, dir: location.path)
        }
      }
      let nodeIsFav = model.isFavorite(fsId: location.fsId, path: node.path)
      Button(
        nodeIsFav ? L10n.tr(.actionRemoveFromFavorites) : L10n.tr(.actionAddToFavorites),
        systemImage: nodeIsFav ? "star.slash" : "star"
      ) {
        model.toggleFavorite(node: node, fsId: location.fsId)
      }
      if let drive = fs as? GoogleDriveFileSystem,
        node.mimeType.map({ DriveAPI.workspaceExports[$0] != nil }) == true
      {
        Menu(L10n.tr(.actionExportAs), systemImage: "square.and.arrow.up.on.square") {
          ForEach(DriveAPI.workspaceExports[node.mimeType ?? ""]?.formats ?? [], id: \.self) {
            fmt in
            Button(fmt.label) { exportDrive(drive, node, fmt) }
          }
        }
      }
      Button(L10n.tr(.actionSendToDeviceEllipsis), systemImage: "dot.radiowaves.left.and.right") {
        sendingItems = [item]
      }
      if !node.isDirectory {
        if ExportNaming.isSupportedMediaFilename(node.name) {
          Button(L10n.tr(.gallerySaveToPhotos), systemImage: "photo.badge.arrow.down") {
            saveItemsToPhotos([item])
          }
        }
        Button(L10n.tr(.actionShareEllipsis), systemImage: "square.and.arrow.up") { share([item]) }
      }
      Button(L10n.tr(.actionProperties), systemImage: "info.circle") { properties = node }
      if mutable {
        Divider()
        Button(L10n.tr(.delete), systemImage: "trash", role: .destructive) {
          promptDelete(nodes: [node])
        }
      }
    }
  }

  // MARK: - Bespoke Luminous Modals

  private func promptRename(_ node: VfsNode) {
    chrome.presentInput(
      LuminousInputModalState(
        title: L10n.tr(.rename),
        message: VfsPath.parent(node.path),
        placeholder: L10n.tr(.modalNamePlaceholder),
        initialValue: node.name,
        submitTitle: L10n.tr(.rename),
        iconSystemName: "pencil"
      )
    ) { newName, _ in
      rename(node, to: newName)
    }
  }

  private func promptNewFolder() {
    chrome.presentInput(
      LuminousInputModalState(
        title: L10n.tr(.modalNewFolderTitle),
        message: location.path,
        placeholder: L10n.tr(.modalFolderNamePlaceholder),
        initialValue: L10n.tr(.modalNewFolderDefault),
        submitTitle: L10n.tr(.create),
        iconSystemName: "folder.badge.plus"
      )
    ) { folderName, _ in
      makeFolder(folderName)
    }
  }

  private func promptNewFile() {
    chrome.presentInput(
      LuminousInputModalState(
        title: L10n.tr(.modalNewFileTitle),
        message: location.path,
        placeholder: L10n.tr(.modalFileNamePlaceholder),
        initialValue: "untitled.txt",
        submitTitle: L10n.tr(.create),
        toggleTitle: L10n.tr(.modalOpenInTextEditor),
        initialToggleValue: true,
        iconSystemName: "doc.badge.plus"
      )
    ) { fileName, openInEditor in
      Task { await makeNewFile(name: fileName, openInEditor: openInEditor) }
    }
  }

  private func promptCompress(_ items: [VfsItem]) {
    guard let first = items.first else { return }
    let defaultName: String
    if items.count == 1 {
      let leaf = VfsPath.name(first.path)
      let stem = VfsPath.splitExtension(leaf).base
      defaultName = "\(stem.isEmpty ? leaf : stem).zip"
    } else {
      defaultName = "Archive.zip"
    }
    chrome.presentInput(
      LuminousInputModalState(
        title: L10n.tr(.actionCompressZip),
        message: L10n.fmt(.modalCompressMessageFmt, items.count, location.path),
        placeholder: L10n.tr(.modalArchiveNamePlaceholder),
        initialValue: defaultName,
        submitTitle: L10n.tr(.modalCreateZip),
        iconSystemName: "doc.zipper"
      )
    ) { archiveName, _ in
      guard let fs = fs else { return }
      model.compress(items, into: fs, dir: location.path, name: archiveName)
      exitSelection()
    }
  }

  private func promptDelete(nodes targetNodes: [VfsNode]) {
    guard let fs = fs, !targetNodes.isEmpty else { return }
    let items = targetNodes.map { VfsItem(fs: fs, path: $0.path) }
    let modalState = LuminousConfirmModalState.forFileDeletion(
      nodes: targetNodes,
      isGoogleDrive: fs.kind == .gdrive,
      isICloud: fs.kind == .icloud
    )
    chrome.presentConfirm(modalState) {
      model.delete(items)
      exitSelection()
    }
  }

  // MARK: - Actions

  private func load(forceClearCaches: Bool = false) async {
    guard let fs = fs else { return }
    if location.fsId == model.localFS.id && model.settings.rememberLastFolder {
      model.settings.lastFolder = location.path
    }
    if forceClearCaches, let provider = fs as? ICloudThumbnailProviding {
      await provider.clearCaches()
    }
    loading = true
    defer { loading = false }
    do {
      nodes = try await fs.list(location.path)
      error = nil
      icloudActionError = nil
      let isSharedAlbumsPath =
        location.path == ICloudVirtualPath.sharedAlbumsRoot
        || location.path.hasPrefix(ICloudVirtualPath.sharedAlbumsRoot + "/")
      if isSharedAlbumsPath,
        let provider = fs as? ICloudThumbnailProviding
      {
        sharedAlbumsSoftHint = await provider.sharedAlbumsSoftError()
      } else {
        sharedAlbumsSoftHint = nil
      }
      selection = selection.intersection(Set(nodes.map(\.path)))
    } catch let icloudErr as ICloudError {
      self.error = icloudErr.localizedDescription
      self.icloudActionError = icloudErr
      self.sharedAlbumsSoftHint = nil
    } catch {
      self.error = error.localizedDescription
      self.icloudActionError = nil
      self.sharedAlbumsSoftHint = nil
    }
  }

  private func runSearch() {
    guard let fs = fs, !search.isEmpty else { return }
    searching = true
    let q = search
    let path = location.path
    Task {
      let results = (try? await fs.search(path, query: q, limit: 500)) ?? []
      searchResults = results
      searching = false
    }
  }

  private func tap(_ node: VfsNode) {
    if selecting {
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      if selection.contains(node.path) {
        selection.remove(node.path)
      } else {
        selection.insert(node.path)
      }
      return
    }
    guard let fs = fs else { return }
    if node.isDirectory {
      model.navigate(to: BrowseLocation(fsId: location.fsId, path: node.path))
    } else {
      opened = OpenedFile(item: VfsItem(fs: fs, path: node.path), node: node)
    }
  }

  private func exitSelection() {
    selecting = false
    selection = []
    chrome.hideMainDock = false
  }

  private func rename(_ node: VfsNode, to name: String) {
    guard let fs = fs else { return }
    Task {
      do {
        try await FileOperations.rename(fs: fs, path: node.path, newName: name)
        await load()
        model.show(L10n.fmt(.toastRenamedToFmt, name))
      } catch {
        model.show(error.localizedDescription)
      }
    }
  }

  private func makeFolder(_ name: String) {
    guard let fs = fs else { return }
    let dir = location.path
    Task {
      do {
        let existing = Set(nodes.map { $0.name.lowercased() })
        let unique = VfsPath.uniqueName(
          name.trimmingCharacters(in: .whitespaces), isDirectory: true
        ) {
          existing.contains($0.lowercased())
        }
        try await FileOperations.makeFolder(fs: fs, dir: dir, name: unique)
        await load()
        model.show(L10n.fmt(.toastCreatedFmt, unique))
      } catch {
        model.show(error.localizedDescription)
      }
    }
  }

  private func makeNewFile(name: String, openInEditor: Bool) async {
    guard let fs = fs else { return }
    if let created = await model.createFile(in: fs, parent: location.path, name: name) {
      await load()
      if openInEditor {
        opened = OpenedFile(item: VfsItem(fs: fs, path: created.path), node: created)
      } else {
        model.show(L10n.fmt(.toastCreatedFmt, created.name))
      }
    }
  }

  private func importFiles(_ urls: [URL]) {
    guard let fs = fs else { return }
    let dir = location.path
    model.runOperation(title: L10n.tr(.opImporting)) { progress in
      var count = 0
      for url in urls {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let parent = url.deletingLastPathComponent()
        let src = LocalFileSystem(id: "import", displayName: "import", rootURL: parent)
        let r = try await FileOperations.transfer(
          [VfsItem(fs: src, path: "/" + url.lastPathComponent)], to: fs, destDir: dir, move: false,
          progress: progress)
        count += r.succeeded
      }
      return L10n.fmt(.toastImportedFmt, count)
    }
  }

  private func importFromPhotosPicker(_ picked: [PhotosPickerItem]) {
    guard let fs = fs else { return }
    let dir = location.path
    let title = L10n.tr(.opImporting)
    model.runOperation(title: title) { progress in
      var existing = Set(((try? await fs.list(dir)) ?? []).map { $0.name.lowercased() })
      var saved = 0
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
            existing.contains($0.lowercased())
          }
          existing.insert(name.lowercased())
          let targetPath = VfsPath.join(dir, name)
          let stream = try FileReadStream(url: pickedFile.url)
          let size =
            (try? FileManager.default.attributesOfItem(atPath: pickedFile.url.path)[.size]
            as? NSNumber)?.int64Value
          try await fs.writeFile(targetPath, from: stream, expectedSize: size, progress: nil)
          saved += 1
          progress(
            OperationProgress(
              title: title,
              currentItem: name,
              processedItems: idx + 1,
              totalItems: picked.count))
        }
      }
      return L10n.fmt(.toastImportedFmt, saved)
    }
  }

  private func saveItemsToPhotos(_ items: [VfsItem]) {
    model.runOperation(title: L10n.tr(.gallerySaveToPhotos)) { progress in
      let res = try await PhotosImporter.importVfsItems(
        items,
        materialize: { try await AppModel.materialize($0) },
        progress: progress)
      return L10n.fmt(.gallerySavedToPhotosFmt, res.savedCount)
    }
  }

  private func share(_ items: [VfsItem]) {
    let files = items
    model.runOperation(title: L10n.tr(.opPreparing)) { _ in
      var urls: [URL] = []
      for item in files {
        let node = try await item.fs.stat(item.path)
        if node.isDirectory { continue }
        urls.append(try await AppModel.materialize(item))
      }
      let ready = urls
      await MainActor.run { shareURLs = ready }
      return nil
    }
  }

  private func exportDrive(
    _ drive: GoogleDriveFileSystem, _ node: VfsNode, _ fmt: DriveAPI.ExportFormat
  ) {
    let path = node.path
    model.runOperation(title: L10n.fmt(.opExportingFmt, fmt.label)) { _ in
      let url = try await drive.export(path, format: fmt)
      await MainActor.run { shareURLs = [url] }
      return nil
    }
  }
}

/// Translucent sticky breadcrumb capsule matching Concept C Screen 02.
struct BreadcrumbBar: View {
  @EnvironmentObject var model: AppModel
  @Environment(\.colorScheme) private var scheme
  let location: BrowseLocation
  let rootName: String
  var kind: VfsKind = .local

  private var rootIcon: String {
    switch kind {
    case .local: return "iphone"
    case .external: return "externaldrive"
    case .ftp: return "server.rack"
    case .gdrive: return "icloud"
    case .icloud: return "icloud.fill"
    }
  }

  var body: some View {
    let comps = VfsPath.components(location.path)
    ScrollViewReader { proxy in
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 5) {
          Image(systemName: rootIcon)
            .font(.caption.weight(.semibold))
            .foregroundStyle(LuminousPalette.brandAccentText(scheme))
          crumb(rootName.isEmpty ? "/" : rootName, path: "/", isLast: comps.isEmpty).id(0)
          ForEach(Array(comps.enumerated()), id: \.offset) { i, c in
            Image(systemName: "chevron.right")
              .font(.system(size: 9.5, weight: .bold))
              .foregroundStyle(LuminousPalette.ink4(scheme))
            crumb(c, path: "/" + comps[0...i].joined(separator: "/"), isLast: i == comps.count - 1)
              .id(i + 1)
          }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 8)
      }
      .luminousGlassCard(cornerRadius: 999, emphasis: .standard, shadowRadius: 6)
      .onAppear { proxy.scrollTo(comps.count, anchor: .trailing) }
    }
  }

  private func crumb(_ title: String, path: String, isLast: Bool) -> some View {
    Button(title) {
      if !isLast { model.navigateUp(to: BrowseLocation(fsId: location.fsId, path: path)) }
    }
    .font(.caption.weight(isLast ? .bold : .medium))
    .foregroundStyle(isLast ? LuminousPalette.ink(scheme) : LuminousPalette.ink3(scheme))
    .lineLimit(1)
    .buttonStyle(.plain)
  }
}

/// Bounded concurrency limiter for remote thumbnail downloads (max 4 concurrent fetches).
private actor RemoteThumbnailLimiter {
  static let shared = RemoteThumbnailLimiter(limit: 4)
  private let limit: Int
  private var active = 0
  private var waiters: [CheckedContinuation<Void, Never>] = []

  init(limit: Int) { self.limit = max(1, limit) }

  func acquire() async {
    if active < limit {
      active += 1
      return
    }
    await withCheckedContinuation { cont in
      waiters.append(cont)
    }
  }

  func release() {
    if let next = waiters.first {
      waiters.removeFirst()
      next.resume()
    } else {
      active = max(0, active - 1)
    }
  }
}

/// Fixed-size remote thumbnail view backed by `ThumbnailPipeline.shared` (<= 48 MiB `NSCache`) with
/// automatic `.task` cancellation and strict `size × size` bounds.
private struct RemoteThumbnailView: View {
  let node: VfsNode
  let fsId: String
  let provider: ICloudThumbnailProviding
  let size: CGFloat
  @State private var image: UIImage?

  private var cacheKey: String {
    "\(fsId)|\(node.path)#\(Int(size * 3))"
  }

  var body: some View {
    let radius = size * 0.30
    Group {
      if let uiImage = image {
        Image(uiImage: uiImage)
          .resizable()
          .scaledToFill()
          .frame(width: size, height: size)
          .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
      } else {
        LuminousFileMedallion(node: node, size: size)
      }
    }
    .frame(width: size, height: size)
    .task(id: cacheKey) {
      if let hit = ThumbnailPipeline.shared.cachedImage(forKey: cacheKey) {
        image = hit
        return
      }
      await RemoteThumbnailLimiter.shared.acquire()
      defer { Task { await RemoteThumbnailLimiter.shared.release() } }
      guard !Task.isCancelled else { return }
      let maxPx = max(120, Int(size * 3))
      guard let rawData = await provider.thumbnailData(for: node.path, maxPixelSize: maxPx),
        !Task.isCancelled
      else { return }
      let decoded: UIImage? = await Task.detached(priority: .utility) {
        ThumbnailPipeline.downsampleImage(data: rawData, maxPixelSize: maxPx)
      }.value
      guard !Task.isCancelled, let decoded else { return }
      ThumbnailPipeline.shared.store(decoded, forKey: cacheKey)
      image = decoded
    }
  }
}

struct FileRow: View {
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared
  let node: VfsNode
  let selected: Bool
  let selecting: Bool
  var showPath = false
  var isFavorite = false
  var thumbnailProvider: ICloudThumbnailProviding? = nil
  var fsId: String = ""

  var body: some View {
    let _ = l10n.resolved
    HStack(spacing: 11) {
      if selecting {
        selectionCircle
      }

      if let provider = thumbnailProvider,
        !node.isDirectory && (node.kind == .image || node.kind == .video)
      {
        RemoteThumbnailView(node: node, fsId: fsId, provider: provider, size: 40)
      } else {
        LuminousFileMedallion(node: node, size: 40)
      }

      VStack(alignment: .leading, spacing: 2.5) {
        HStack(spacing: 5) {
          Text(node.name)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(LuminousPalette.ink(scheme))
            .lineLimit(1)
            .truncationMode(.middle)
          if isFavorite {
            Image(systemName: "star.fill")
              .font(.system(size: 10))
              .foregroundStyle(LuminousPalette.amber)
          }
        }
        Text(subtitle)
          .font(.caption2.weight(.medium))
          .monospacedDigit()
          .foregroundStyle(LuminousPalette.ink3(scheme))
          .lineLimit(1)
      }

      Spacer(minLength: 4)

      if node.isDirectory && !selecting {
        Image(systemName: "chevron.right")
          .font(.caption.weight(.semibold))
          .foregroundStyle(LuminousPalette.ink4(scheme))
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 10)
    .luminousGlassCard(
      cornerRadius: 16,
      emphasis: .standard,
      isSelected: selecting && selected,
      shadowRadius: selecting && selected ? 10 : 6
    )
  }

  private var selectionCircle: some View {
    ZStack {
      if selected {
        Circle()
          .fill(LuminousPalette.brandGradient)
          .shadow(color: LuminousPalette.brandBlue.opacity(0.35), radius: 5, x: 0, y: 2)
        Image(systemName: "checkmark")
          .font(.system(size: 10.5, weight: .bold))
          .foregroundStyle(.white)
      } else {
        Circle()
          .strokeBorder(LuminousPalette.ink4(scheme), lineWidth: 1.5)
      }
    }
    .frame(width: 21, height: 21)
    .animation(.spring(response: 0.22, dampingFraction: 0.78), value: selected)
  }

  private var subtitle: String {
    var parts: [String] = []
    if showPath { parts.append(VfsPath.parent(node.path)) }
    if node.isDirectory {
      parts.append(L10n.tr(.folder))
    } else if node.size >= 0 {
      parts.append(ByteFormat.string(node.size))
    }
    if let m = node.modified { parts.append(m.formatted(date: .abbreviated, time: .shortened)) }
    return parts.joined(separator: " · ")
  }
}

struct FileGridCell: View {
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared
  let node: VfsNode
  let selected: Bool
  let selecting: Bool
  var isFavorite = false
  var thumbnailProvider: ICloudThumbnailProviding? = nil
  var fsId: String = ""

  var body: some View {
    let _ = l10n.resolved
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .top) {
        if let provider = thumbnailProvider,
          !node.isDirectory && (node.kind == .image || node.kind == .video)
        {
          RemoteThumbnailView(node: node, fsId: fsId, provider: provider, size: 42)
        } else {
          LuminousFileMedallion(node: node, size: 42)
        }
        Spacer()
        if selecting {
          ZStack {
            if selected {
              Circle().fill(LuminousPalette.brandGradient)
              Image(systemName: "checkmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white)
            } else {
              Circle().strokeBorder(LuminousPalette.ink4(scheme), lineWidth: 1.5)
            }
          }
          .frame(width: 20, height: 20)
        } else if isFavorite {
          Image(systemName: "star.fill")
            .font(.caption)
            .foregroundStyle(LuminousPalette.amber)
        }
      }

      Text(node.name)
        .font(.footnote.weight(.semibold))
        .foregroundStyle(LuminousPalette.ink(scheme))
        .lineLimit(2)
        .multilineTextAlignment(.leading)

      Text(
        node.isDirectory
          ? L10n.tr(.folder)
          : (node.size >= 0 ? ByteFormat.string(node.size) : node.kind.rawValue.uppercased())
      )
      .font(.caption2)
      .monospacedDigit()
      .foregroundStyle(LuminousPalette.ink3(scheme))
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .luminousGlassCard(
      cornerRadius: 18,
      emphasis: .standard,
      isSelected: selecting && selected,
      shadowRadius: 8
    )
  }
}

// MARK: - Properties Sheet (Concept C Screen 04 Bottom Sheet)

struct PropertiesSheet: View {
  @EnvironmentObject var model: AppModel
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared
  let node: VfsNode
  let fs: VirtualFileSystem?
  @State private var folderSize: Int64?
  @State private var computingChecksums = false
  @State private var md5Hex: String?
  @State private var sha256Hex: String?
  @State private var checksumError: String?
  @State private var expectedHash = ""

  private var fsId: String { fs?.id ?? "local" }
  private var fsDisplayName: String { fs.map { model.displayName(for: $0) } ?? "" }

  var body: some View {
    let _ = l10n.resolved
    NavigationStack {
      ZStack {
        LuminousCanvasBackground()

        ScrollView {
          VStack(alignment: .leading, spacing: 14) {
            // Hero file card + Copy Path
            HStack(spacing: 12) {
              LuminousFileMedallion(node: node, size: 46)
              VStack(alignment: .leading, spacing: 3) {
                Text(node.name)
                  .font(.headline.weight(.bold))
                  .foregroundStyle(LuminousPalette.ink(scheme))
                  .lineLimit(2)
                Text("\(fsDisplayName)\(VfsPath.parent(node.path))")
                  .font(.caption)
                  .foregroundStyle(LuminousPalette.ink3(scheme))
                  .lineLimit(1)
                  .truncationMode(.middle)
              }
              Spacer()
              Button {
                UIPasteboard.general.string = node.path
                model.show(L10n.tr(.toastPathCopied))
              } label: {
                Label(L10n.tr(.propertiesCopyPath), systemImage: "doc.on.doc")
                  .font(.caption.weight(.semibold))
              }
              .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))
            }
            .padding(14)
            .luminousGlassCard(cornerRadius: 20, emphasis: .strong, shadowRadius: 10)

            // 2-Column KV Grid
            LazyVGrid(
              columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
              spacing: 10
            ) {
              kvTile(
                label: L10n.tr(.propertiesLocationCaps),
                value: "\(fsDisplayName)\(VfsPath.parent(node.path))"
              )
              kvTile(
                label: L10n.tr(.propertiesSizeTypeCaps),
                value: node.isDirectory
                  ? "\(folderSize.map(ByteFormat.string) ?? L10n.tr(.calculatingEllipsis)) · \(L10n.tr(.folder))"
                  : "\(node.size >= 0 ? ByteFormat.string(node.size) : L10n.tr(.unknown)) · \(node.kind.rawValue.uppercased())"

              )
              if let m = node.modified {
                kvTile(
                  label: L10n.tr(.propertiesModifiedCaps),
                  value: m.formatted(date: .abbreviated, time: .shortened))
              }
              kvTile(
                label: L10n.tr(.propertiesKindCaps),
                value: node.isDirectory ? L10n.tr(.folder) : (node.mimeType ?? node.kind.rawValue)
              )
            }

            if let rid = node.remoteId {
              kvTile(label: L10n.tr(.propertiesRemoteIdCaps), value: rid)
            }

            // Favorite toggle pill card
            let isFav = model.isFavorite(fsId: fsId, path: node.path)
            Button {
              model.toggleFavorite(node: node, fsId: fsId)
            } label: {
              HStack {
                Label(
                  isFav ? L10n.tr(.actionRemoveFromFavorites) : L10n.tr(.actionAddToFavorites),
                  systemImage: isFav ? "star.slash" : "star.fill"
                )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isFav ? LuminousPalette.ink2(scheme) : LuminousPalette.amber)
                Spacer()
                Image(systemName: "chevron.right")
                  .font(.caption.weight(.semibold))
                  .foregroundStyle(LuminousPalette.ink4(scheme))
              }
              .padding(14)
              .luminousGlassCard(cornerRadius: 16, emphasis: .standard, shadowRadius: 6)
            }
            .buttonStyle(.plain)

            // Checksums Card
            if !node.isDirectory {
              checksumsCard
            }
          }
          .padding(16)
        }
      }
      .navigationTitle(L10n.tr(.actionProperties))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.tr(.done)) { dismiss() }
        }
      }
    }
    .task {
      guard node.isDirectory, let fs = fs else { return }
      if let local = fs as? LocalFileSystem {
        folderSize = local.directorySize(node.path)
      } else {
        folderSize = ((try? await fs.walk(node.path)) ?? []).filter { !$0.isDirectory }.reduce(0) {
          $0 + $1.knownSize
        }
      }
    }
  }

  private func kvTile(label: String, value: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(label)
        .font(.system(size: 10, weight: .bold))
        .tracking(0.5)
        .foregroundStyle(LuminousPalette.ink3(scheme))
      Text(value)
        .font(.footnote.weight(.semibold))
        .foregroundStyle(LuminousPalette.ink(scheme))
        .lineLimit(2)
        .textSelection(.enabled)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(12)
    .luminousGlassCard(cornerRadius: 15, emphasis: .standard, shadowRadius: 6)
  }

  private var checksumsCard: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(L10n.tr(.propertiesChecksumsCaps))
          .font(.system(size: 11, weight: .bold))
          .tracking(0.6)
          .foregroundStyle(LuminousPalette.ink3(scheme))
        Spacer()
        if md5Hex != nil && sha256Hex != nil {
          let clean = expectedHash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
          if !clean.isEmpty {
            let matched = (clean == md5Hex || clean == sha256Hex)
            Label(
              matched ? L10n.tr(.checksumVerified) : L10n.tr(.checksumMismatch),
              systemImage: matched ? "checkmark.circle.fill" : "xmark.circle.fill"
            )
            .font(.caption2.weight(.bold))
            .foregroundStyle(matched ? LuminousPalette.emerald : LuminousPalette.crimson(scheme))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
              (matched ? LuminousPalette.emerald : LuminousPalette.crimson(scheme))
                .opacity(scheme == .dark ? 0.22 : 0.14),
              in: Capsule()
            )
          }
        }
      }

      if let md5 = md5Hex, let sha = sha256Hex {
        checksumRow(label: "MD5", value: md5)
        checksumRow(label: "SHA-256", value: sha)

        TextField(L10n.tr(.checksumVerifyPlaceholder), text: $expectedHash)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .font(.caption.monospaced())
          .luminousTextField()
      } else {
        Button {
          computeChecksums()
        } label: {
          HStack(spacing: 8) {
            if computingChecksums {
              ProgressView().tint(.white)
            } else {
              Image(systemName: "checkmark.shield")
            }
            Text(
              computingChecksums
                ? L10n.tr(.calculatingEllipsis) : L10n.tr(.checksumCalculateBtn))
          }
          .frame(maxWidth: .infinity)
        }
        .buttonStyle(LuminousPrimaryButtonStyle())
        .disabled(computingChecksums || fs == nil)

        if let err = checksumError {
          Text(err)
            .font(.caption)
            .foregroundStyle(LuminousPalette.crimson(scheme))
        }
      }
    }
    .padding(14)
    .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 8)
  }

  private func checksumRow(label: String, value: String) -> some View {
    HStack(spacing: 8) {
      Text(label)
        .font(.system(size: 10.5, weight: .bold))
        .foregroundStyle(LuminousPalette.ink3(scheme))
        .frame(width: 56, alignment: .leading)
      Text(value)
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(LuminousPalette.ink2(scheme))
        .lineLimit(1)
        .truncationMode(.middle)
        .textSelection(.enabled)
      Spacer(minLength: 4)
      Button {
        UIPasteboard.general.string = value
        model.show(L10n.fmt(.toastHashCopiedFmt, label))
      } label: {
        Image(systemName: "doc.on.doc")
          .font(.caption.weight(.semibold))
          .foregroundStyle(LuminousPalette.brandAccentText(scheme))
          .padding(6)
          .background(LuminousPalette.pillMuted(scheme), in: Circle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(L10n.fmt(.a11yCopyHashFmt, label))
    }
    .padding(.horizontal, 11)
    .padding(.vertical, 8)
    .background(
      LuminousPalette.pillMuted(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
  }

  private func computeChecksums() {
    guard let fs = fs else { return }
    computingChecksums = true
    checksumError = nil
    let path = node.path
    Task {
      do {
        let (md5, sha) = try await Task.detached(priority: .userInitiated) {
          () async throws -> (String, String) in
          let stream = try await fs.openRead(path, offset: 0)
          var md5Hasher = Insecure.MD5()
          var shaHasher = SHA256()
          do {
            while true {
              try Task.checkCancellation()
              let chunk = try await stream.read(maxLength: 256 * 1024)
              if chunk.isEmpty { break }
              md5Hasher.update(data: chunk)
              shaHasher.update(data: chunk)
            }
            await stream.close()
          } catch {
            await stream.close()
            throw error
          }
          let md5Digest = md5Hasher.finalize().map { String(format: "%02x", $0) }.joined()
          let shaDigest = shaHasher.finalize().map { String(format: "%02x", $0) }.joined()
          return (md5Digest, shaDigest)
        }.value
        md5Hex = md5
        sha256Hex = sha
      } catch {
        checksumError = error.localizedDescription
      }
      computingChecksums = false
    }
  }
}

// MARK: - Destination Picker (Copy To / Move To)

struct DestinationPicker: View {
  @EnvironmentObject var model: AppModel
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared
  let move: Bool
  var onSaveToPhotos: (() -> Void)? = nil
  let onPick: (VirtualFileSystem, String) -> Void

  private var writableFavorites: [(FavoriteItem, VirtualFileSystem)] {
    model.favorites.compactMap { fav in
      guard fav.isDirectory, let fs = model.fileSystem(fav.fsId), !fs.isReadOnly(at: fav.path)
      else { return nil }
      return (fav, fs)
    }
  }

  var body: some View {
    let _ = l10n.resolved
    NavigationStack {
      ZStack {
        LuminousCanvasBackground()
        ScrollView {
          VStack(alignment: .leading, spacing: 16) {
            if !writableFavorites.isEmpty {
              VStack(alignment: .leading, spacing: 8) {
                LuminousSectionHeader(L10n.tr(.sectionFavorites))
                ForEach(writableFavorites, id: \.0.id) { fav, destFS in
                  Button {
                    model.touchFavorite(fsId: fav.fsId, path: fav.path)
                    onPick(destFS, fav.path)
                  } label: {
                    HStack(spacing: 12) {
                      ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                          .fill(LuminousPalette.amber.opacity(scheme == .dark ? 0.22 : 0.14))
                        Image(systemName: "star.fill")
                          .foregroundStyle(LuminousPalette.amber)
                      }
                      .frame(width: 36, height: 36)
                      VStack(alignment: .leading, spacing: 2) {
                        Text(fav.name)
                          .font(.subheadline.weight(.semibold))
                          .foregroundStyle(LuminousPalette.ink(scheme))
                        Text("\(model.displayName(for: destFS))\(fav.path)")
                          .font(.caption)
                          .foregroundStyle(LuminousPalette.ink3(scheme))
                          .lineLimit(1)
                          .truncationMode(.middle)
                      }
                      Spacer()
                      Image(systemName: "arrow.right.circle.fill")
                        .foregroundStyle(LuminousPalette.brandAccentText(scheme))
                    }
                    .padding(12)
                    .luminousGlassCard(cornerRadius: 16, emphasis: .standard, shadowRadius: 6)
                  }
                  .buttonStyle(.plain)
                }
              }
            }

            VStack(alignment: .leading, spacing: 8) {
              LuminousSectionHeader(L10n.tr(.destLocations))
              if !move, let saveToPhotos = onSaveToPhotos {
                Button {
                  saveToPhotos()
                } label: {
                  HStack(spacing: 12) {
                    ZStack {
                      RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(LuminousPalette.brandIndigo.opacity(scheme == .dark ? 0.24 : 0.14))
                      Image(systemName: "photo.on.rectangle.angled")
                        .foregroundStyle(LuminousPalette.brandAccentText(scheme))
                    }
                    .frame(width: 36, height: 36)
                    VStack(alignment: .leading, spacing: 2) {
                      Text(L10n.tr(.galleryPhotos))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(LuminousPalette.ink(scheme))
                      Text(L10n.tr(.galleryDestPhotosSub))
                        .font(.caption)
                        .foregroundStyle(LuminousPalette.ink3(scheme))
                        .lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "arrow.right.circle.fill")
                      .foregroundStyle(LuminousPalette.brandAccentText(scheme))
                  }
                  .padding(12)
                  .luminousGlassCard(cornerRadius: 16, emphasis: .standard, shadowRadius: 6)
                }
                .buttonStyle(.plain)
              }
              ForEach(model.allFileSystems.filter { !$0.isReadOnly }, id: \.id) { fs in
                NavigationLink {
                  FolderPickerList(fs: fs, path: "/", move: move, onPick: onPick)
                } label: {
                  HStack(spacing: 12) {
                    ZStack {
                      RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.22 : 0.14))
                      Image(systemName: iconForKind(fs.kind))
                        .foregroundStyle(LuminousPalette.brandAccentText(scheme))
                    }
                    .frame(width: 36, height: 36)
                    Text(model.displayName(for: fs))
                      .font(.subheadline.weight(.semibold))
                      .foregroundStyle(LuminousPalette.ink(scheme))
                    Spacer()
                    Image(systemName: "chevron.right")
                      .font(.caption.weight(.semibold))
                      .foregroundStyle(LuminousPalette.ink4(scheme))
                  }
                  .padding(12)
                  .luminousGlassCard(cornerRadius: 16, emphasis: .standard, shadowRadius: 6)
                }
                .buttonStyle(.plain)
              }
            }
          }
          .padding(16)
        }
      }
      .navigationTitle(move ? L10n.tr(.destMoveTo) : L10n.tr(.destCopyTo))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button(L10n.tr(.cancel)) { dismiss() } }
      }
    }
  }

  private func iconForKind(_ kind: VfsKind) -> String {
    switch kind {
    case .local: return "iphone"
    case .external: return "externaldrive"
    case .ftp: return "server.rack"
    case .gdrive: return "icloud"
    case .icloud: return "icloud.fill"
    }
  }
}

struct FolderPickerList: View {
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared
  let fs: VirtualFileSystem
  let path: String
  let move: Bool
  let onPick: (VirtualFileSystem, String) -> Void
  @State private var folders: [VfsNode] = []
  @State private var error: String?

  private var rootDisplayName: String {
    fs.kind == .local && fs.id == "local" ? L10n.tr(.onMyIphone) : fs.displayName
  }

  private var pathIsReadOnly: Bool {
    fs.isReadOnly(at: path)
  }

  var body: some View {
    let _ = l10n.resolved
    ZStack(alignment: .bottom) {
      LuminousCanvasBackground()
      ScrollView {
        LazyVStack(spacing: 8) {
          if let e = error {
            Text(e)
              .font(.caption)
              .foregroundStyle(LuminousPalette.crimson(scheme))
              .padding(12)
              .frame(maxWidth: .infinity, alignment: .leading)
              .luminousGlassCard(cornerRadius: 14, emphasis: .standard, shadowRadius: 4)
          }
          if folders.isEmpty && error == nil {
            Text(L10n.tr(.destNoSubfolders))
              .font(.subheadline)
              .foregroundStyle(LuminousPalette.ink3(scheme))
              .padding(.top, 36)
          } else {
            ForEach(folders) { f in
              NavigationLink {
                FolderPickerList(fs: fs, path: f.path, move: move, onPick: onPick)
              } label: {
                HStack(spacing: 12) {
                  LuminousFileMedallion(node: f, size: 36)
                  Text(f.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(LuminousPalette.ink(scheme))
                  Spacer()
                  Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(LuminousPalette.ink4(scheme))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .luminousGlassCard(cornerRadius: 16, emphasis: .standard, shadowRadius: 6)
              }
              .buttonStyle(.plain)
            }
          }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 96)
      }

      if pathIsReadOnly {
        Text(
          path == "/" && fs.kind == .icloud
            ? L10n.tr(.icloudRootReadOnly)
            : L10n.tr(.icloudPhotosReadOnly)
        )
        .font(.caption.weight(.semibold))
        .foregroundStyle(LuminousPalette.ink2(scheme))
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .luminousGlassCard(cornerRadius: 18, emphasis: .strong, shadowRadius: 8)
        .padding(.horizontal, 16)
        .padding(.bottom, 14)
      } else {
        Button {
          onPick(fs, path)
        } label: {
          Text(move ? L10n.tr(.destMoveHere) : L10n.tr(.destCopyHere))
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(LuminousPrimaryButtonStyle())
        .padding(.horizontal, 16)
        .padding(.bottom, 14)
      }
    }
    .navigationTitle(VfsPath.isRoot(path) ? rootDisplayName : VfsPath.name(path))
    .navigationBarTitleDisplayMode(.inline)
    .task {
      do {
        folders = try await fs.list(path).filter { $0.isDirectory && !$0.isHidden }
          .sorted(by: .name, ascending: true)
      } catch {
        self.error = error.localizedDescription
      }
    }
  }
}

/// UIKit share sheet.
struct ActivityView: UIViewControllerRepresentable {
  let items: [Any]
  func makeUIViewController(context: Context) -> UIActivityViewController {
    UIActivityViewController(activityItems: items, applicationActivities: nil)
  }
  func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
