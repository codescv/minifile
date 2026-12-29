import SwiftUI

private struct SaveFolderRoute: Hashable {
  let fsId: String
  let path: String
}

/// "Save to Files" destination picker sheet for external files shared / opened into MiniFile,
/// styled in Concept C Luminous Glass.
struct SaveToFilesSheet: View {
  @EnvironmentObject var model: AppModel
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared
  let sessionId: UUID
  let onSaved: (IncomingShareDestination, String) -> Void

  @State private var selectedDestination: IncomingShareDestination
  @State private var navPath: [SaveFolderRoute] = []
  @State private var progress: OperationProgress?
  @State private var saveError: String?
  @State private var saveTask: Task<Void, Never>?
  @State private var cancelledByUser = false

  init(
    sessionId: UUID,
    initialDestination: IncomingShareDestination,
    onSaved: @escaping (IncomingShareDestination, String) -> Void
  ) {
    self.sessionId = sessionId
    self.onSaved = onSaved
    _selectedDestination = State(initialValue: initialDestination)
  }

  private var items: [IncomingSharedItem] {
    model.pendingIncomingShare?.items ?? []
  }

  private var isSingleItem: Bool { items.count == 1 }

  private var singleItemName: String? {
    model.pendingIncomingShare?.singleItemEditableName
  }

  private var nameValidationError: String? {
    guard let name = singleItemName else { return nil }
    return IncomingShareName.validationError(for: name)
  }

  private var canSave: Bool {
    guard !items.isEmpty, !model.isSavingIncomingShare else { return false }
    if isSingleItem && nameValidationError != nil { return false }
    guard let fs = model.fileSystem(selectedDestination.fsId),
      !fs.isReadOnly(at: selectedDestination.path)
    else { return false }
    return true
  }

  private var quickDestinations: [QuickDestination] {
    model.quickIncomingShareDestinations()
  }

  private var displayDestination: IncomingShareDestination {
    if selectedDestination.fsId == model.localFS.id {
      return IncomingShareDestination(
        fsId: selectedDestination.fsId,
        path: selectedDestination.path,
        backendName: model.localDisplayName,
        kind: selectedDestination.kind)
    }
    return selectedDestination
  }

  var body: some View {
    let _ = l10n.resolved
    NavigationStack(path: $navPath) {
      ZStack {
        LuminousCanvasBackground()

        ScrollView {
          VStack(alignment: .leading, spacing: 16) {
            if model.isSavingIncomingShare, let p = progress {
              savingProgressSection(p)
            }
            if let err = saveError, !model.isSavingIncomingShare {
              errorBannerSection(err)
            }
            incomingItemsSection
            selectedDestinationSection
            locationsSection
          }
          .padding(16)
        }
      }
      .navigationTitle(L10n.tr(.saveToFilesTitle))
      .navigationBarTitleDisplayMode(.inline)
      .navigationDestination(for: SaveFolderRoute.self) { route in
        SaveDestinationFolderBrowser(
          fsId: route.fsId,
          path: route.path,
          canSaveImmediately: !items.isEmpty && (!isSingleItem || nameValidationError == nil)
            && !model.isSavingIncomingShare,
          onSelectFolder: { dest in
            selectedDestination = dest
            saveError = nil
            navPath.removeAll()
          },
          onSaveHere: { dest in
            selectedDestination = dest
            saveError = nil
            navPath.removeAll()
            startSave()
          }
        )
        .environmentObject(model)
      }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.tr(.cancel)) { handleCancel() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(L10n.tr(.save)) { startSave() }
            .bold()
            .disabled(!canSave)
        }
      }
    }
    .interactiveDismissDisabled(model.isSavingIncomingShare)
    .onDisappear {
      saveTask?.cancel()
    }
  }

  // MARK: - Sections

  @ViewBuilder
  private func savingProgressSection(_ p: OperationProgress) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(L10n.fmt(.savingToFmt, displayDestination.shortToastLabel))
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(LuminousPalette.ink(scheme))
          .lineLimit(1)
        Spacer()
        if p.totalBytes > 0 {
          Text("\(Int((p.fraction * 100).rounded()))%")
            .font(.caption.weight(.bold).monospacedDigit())
            .foregroundStyle(LuminousPalette.brandAccentText(scheme))
        }
      }
      if p.totalBytes > 0 || p.totalItems > 0 {
        ProgressView(value: p.fraction)
          .tint(LuminousPalette.brandBlue)
      } else {
        ProgressView().tint(LuminousPalette.brandBlue)
      }
      HStack {
        Text(p.currentItem.isEmpty ? L10n.tr(.preparingEllipsis) : p.currentItem)
          .font(.caption)
          .foregroundStyle(LuminousPalette.ink3(scheme))
          .lineLimit(1)
          .truncationMode(.middle)
        Spacer()
        if p.totalBytes > 0 {
          Text("\(ByteFormat.string(p.processedBytes)) / \(ByteFormat.string(p.totalBytes))")
            .font(.caption.monospacedDigit())
            .foregroundStyle(LuminousPalette.ink3(scheme))
        } else if p.totalItems > 0 {
          Text("\(p.processedItems) / \(p.totalItems)")
            .font(.caption.monospacedDigit())
            .foregroundStyle(LuminousPalette.ink3(scheme))
        }
      }
    }
    .padding(14)
    .luminousGlassCard(cornerRadius: 20, emphasis: .strong, shadowRadius: 10)
  }

  @ViewBuilder
  private func errorBannerSection(_ message: String) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Label {
        Text(message)
          .font(.callout)
          .foregroundStyle(LuminousPalette.ink(scheme))
      } icon: {
        Image(systemName: "exclamationmark.triangle.fill")
          .foregroundStyle(LuminousPalette.crimson(scheme))
      }
      Button(L10n.tr(.saveRetryBtn)) { startSave() }
        .buttonStyle(LuminousPrimaryButtonStyle(isCompact: true))
        .disabled(!canSave)
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .luminousGlassCard(cornerRadius: 18, emphasis: .strong, shadowRadius: 8)
  }

  @ViewBuilder
  private var incomingItemsSection: some View {
    if let single = items.first, items.count == 1 {
      VStack(alignment: .leading, spacing: 8) {
        LuminousSectionHeader(L10n.tr(.saveItemHeader))
        VStack(alignment: .leading, spacing: 10) {
          HStack(spacing: 12) {
            LuminousFileMedallion(
              name: single.sanitizedName, isDirectory: single.isDirectory, kind: single.kind,
              size: 42)
            VStack(alignment: .leading, spacing: 4) {
              TextField(
                L10n.tr(.modalFileNamePlaceholder),
                text: Binding(
                  get: {
                    model.pendingIncomingShare?.editableName(for: single) ?? single.sanitizedName
                  },
                  set: { model.setPendingIncomingItemName($0, for: single.id) }
                )
              )
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled()
              .disabled(model.isSavingIncomingShare)
              .luminousTextField()

              Text(single.isDirectory ? L10n.tr(.folder) : ByteFormat.string(single.size))
                .font(.caption)
                .foregroundStyle(LuminousPalette.ink3(scheme))
            }
          }
          if let err = nameValidationError {
            Text(err)
              .font(.caption)
              .foregroundStyle(LuminousPalette.crimson(scheme))
          }
        }
        .padding(14)
        .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 8)
      }
    } else if items.count > 1 {
      let summary = IncomingShareSummary.from(items)
      VStack(alignment: .leading, spacing: 8) {
        LuminousSectionHeader(L10n.tr(.saveItemsHeader))
        VStack(alignment: .leading, spacing: 10) {
          HStack(spacing: 12) {
            ZStack {
              RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.22 : 0.14))
              Image(systemName: "doc.on.doc.fill")
                .font(.title3)
                .foregroundStyle(LuminousPalette.brandAccentText(scheme))
            }
            .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
              Text(L10n.fmt(.saveItemsReadyFmt, items.count))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(LuminousPalette.ink(scheme))
              Text(summary.formattedSubtitle)
                .font(.caption)
                .foregroundStyle(LuminousPalette.ink3(scheme))
            }
          }

          Divider().overlay(LuminousPalette.divider(scheme))

          ScrollView {
            VStack(spacing: 8) {
              ForEach(items) { item in
                HStack(spacing: 10) {
                  LuminousFileMedallion(
                    name: item.sanitizedName, isDirectory: item.isDirectory, kind: item.kind,
                    size: 32)
                  VStack(alignment: .leading, spacing: 1) {
                    Text(item.sanitizedName)
                      .font(.callout)
                      .foregroundStyle(LuminousPalette.ink(scheme))
                      .lineLimit(1)
                      .truncationMode(.middle)
                    Text(item.isDirectory ? L10n.tr(.folder) : ByteFormat.string(item.size))
                      .font(.caption2)
                      .foregroundStyle(LuminousPalette.ink3(scheme))
                  }
                  Spacer()
                  if !model.isSavingIncomingShare {
                    Button {
                      model.removePendingIncomingItem(id: item.id)
                    } label: {
                      Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(LuminousPalette.ink4(scheme))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.fmt(.a11yRemoveItemFmt, item.sanitizedName))
                  }
                }
              }
            }
          }
          .frame(maxHeight: 140)
        }
        .padding(14)
        .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 8)
      }
    }
  }

  private var selectedDestinationSection: some View {
    let dest = displayDestination
    return VStack(alignment: .leading, spacing: 8) {
      LuminousSectionHeader(L10n.tr(.saveDestinationHeader))
      VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 12) {
          ZStack {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
              .fill(LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.22 : 0.14))
            Image(systemName: dest.systemImage)
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(LuminousPalette.brandAccentText(scheme))
          }
          .frame(width: 38, height: 38)

          VStack(alignment: .leading, spacing: 2) {
            Text(dest.folderDisplayName)
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(LuminousPalette.ink(scheme))
              .lineLimit(1)
            Text(dest.fullDisplayPath)
              .font(.caption)
              .foregroundStyle(LuminousPalette.ink3(scheme))
              .lineLimit(1)
              .truncationMode(.middle)
          }
          Spacer()
          Image(systemName: "checkmark.circle.fill")
            .foregroundStyle(LuminousPalette.brandBlue)
        }

        if !quickDestinations.isEmpty {
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
              ForEach(quickDestinations) { chip in
                let isSelected = chip.destination == selectedDestination
                Button {
                  selectedDestination = chip.destination
                  saveError = nil
                  if chip.isFavorite {
                    model.touchFavorite(fsId: chip.destination.fsId, path: chip.destination.path)
                  }
                } label: {
                  HStack(spacing: 5) {
                    Image(systemName: chip.systemImage)
                      .font(.caption)
                      .foregroundStyle(
                        isSelected
                          ? .white
                          : (chip.isFavorite
                            ? LuminousPalette.amber : LuminousPalette.brandAccentText(scheme))
                      )
                    Text(chip.label)
                      .font(.caption.weight(.semibold))
                      .lineLimit(1)
                  }
                  .padding(.horizontal, 12)
                  .padding(.vertical, 7)
                  .background(
                    isSelected
                      ? AnyShapeStyle(LuminousPalette.brandGradient)
                      : AnyShapeStyle(LuminousPalette.pillMuted(scheme)),
                    in: Capsule()
                  )
                  .foregroundStyle(isSelected ? .white : LuminousPalette.ink(scheme))
                }
                .buttonStyle(.plain)
                .disabled(model.isSavingIncomingShare)
              }
            }
          }
        }
      }
      .padding(14)
      .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 8)
    }
  }

  @ViewBuilder
  private var locationsSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      LuminousSectionHeader(L10n.tr(.saveBrowseLocationsHeader))
      VStack(spacing: 8) {
        destinationLinkRow(
          route: SaveFolderRoute(fsId: model.localFS.id, path: "/"),
          icon: "iphone",
          tint: LuminousPalette.brandBlue,
          title: model.localDisplayName,
          subtitle: L10n.tr(.saveBrowseLocalSub)
        )

        ForEach(model.mounts) { mount in
          destinationLinkRow(
            route: SaveFolderRoute(fsId: "ext:\(mount.id)", path: "/"),
            icon: "externaldrive",
            tint: LuminousPalette.violet,
            title: mount.name,
            subtitle: L10n.tr(.saveExternalSub)
          )
        }
      }
      if model.ftpServers.isEmpty && model.driveAccounts.isEmpty && model.icloudAccounts.isEmpty {
        Text(L10n.tr(.saveRemoteHint))
          .font(.caption2)
          .foregroundStyle(LuminousPalette.ink3(scheme))
          .padding(.horizontal, 4)
      }
    }

    if !model.icloudAccounts.isEmpty {
      VStack(alignment: .leading, spacing: 8) {
        LuminousSectionHeader(L10n.tr(.serverICloudTitle))
        VStack(spacing: 8) {
          ForEach(model.icloudAccounts) { account in
            destinationLinkRow(
              route: SaveFolderRoute(
                fsId: "icloud:\(account.id)", path: ICloudVirtualPath.driveRoot),
              icon: "icloud.fill",
              tint: LuminousPalette.brandBlue,
              title: account.displayTitle,
              subtitle: account.appleId
            )
          }
        }
      }
    }

    if !model.ftpServers.isEmpty {
      VStack(alignment: .leading, spacing: 8) {
        LuminousSectionHeader(L10n.tr(.saveFtpServersHeader))
        VStack(spacing: 8) {
          ForEach(model.ftpServers, id: \.id) { server in
            destinationLinkRow(
              route: SaveFolderRoute(fsId: "ftp:\(server.id)", path: "/"),
              icon: "server.rack",
              tint: LuminousPalette.brandBlue,
              title: server.displayName,
              subtitle: "ftp://\(server.host):\(server.port)"
            )
          }
        }
      }
    }

    if !model.driveAccounts.isEmpty {
      VStack(alignment: .leading, spacing: 8) {
        LuminousSectionHeader("Google Drive")
        VStack(spacing: 8) {
          ForEach(model.driveAccounts) { account in
            destinationLinkRow(
              route: SaveFolderRoute(fsId: "gdrive:\(account.id)", path: "/"),
              icon: "icloud",
              tint: LuminousPalette.emerald,
              title: account.name,
              subtitle: account.email ?? "Google Drive"
            )
          }
        }
      }
    }
  }

  private func destinationLinkRow(
    route: SaveFolderRoute, icon: String, tint: Color, title: String, subtitle: String
  ) -> some View {
    NavigationLink(value: route) {
      HStack(spacing: 12) {
        ZStack {
          RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(tint.opacity(scheme == .dark ? 0.22 : 0.14))
          Image(systemName: icon)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(tint)
        }
        .frame(width: 36, height: 36)

        VStack(alignment: .leading, spacing: 2) {
          Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(LuminousPalette.ink(scheme))
          Text(subtitle)
            .font(.caption)
            .foregroundStyle(LuminousPalette.ink3(scheme))
            .lineLimit(1)
        }
        Spacer()
        Image(systemName: "chevron.right")
          .font(.caption.weight(.semibold))
          .foregroundStyle(LuminousPalette.ink4(scheme))
      }
      .padding(12)
      .luminousGlassCard(cornerRadius: 16, emphasis: .standard, shadowRadius: 6)
    }
    .buttonStyle(.plain)
    .disabled(model.isSavingIncomingShare)
  }

  // MARK: - Actions

  private func handleCancel() {
    let wasSaving = model.isSavingIncomingShare
    let savedSoFar = progress?.processedItems ?? 0
    cancelledByUser = true
    saveTask?.cancel()
    saveTask = nil
    model.cancelPendingIncomingShare(sessionId: sessionId)
    if wasSaving {
      if savedSoFar > 0 {
        NotificationCenter.default.post(name: .miniFileDidChange, object: nil)
        model.show(L10n.fmt(.toastCancelledWithCountFmt, savedSoFar))
      } else {
        model.show(L10n.tr(.cancelled))
      }
    }
  }

  private func startSave() {
    guard canSave else { return }
    let destination = displayDestination
    guard let destFS = model.fileSystem(destination.fsId) else {
      saveError = L10n.fmt(.saveErrorUnavailableFmt, destination.backendName)
      return
    }
    let snapshotItems = items
    let customName = snapshotItems.count == 1 ? singleItemName : nil

    cancelledByUser = false
    saveError = nil
    model.isSavingIncomingShare = true
    progress = OperationProgress(title: L10n.tr(.opSaving), totalItems: snapshotItems.count)

    saveTask = Task {
      let progressHandler: FileOperations.ProgressHandler = { p in
        Task { @MainActor in
          self.progress = p
        }
      }
      do {
        let result = try await IncomingShareBatch.transfer(
          snapshotItems,
          to: destFS,
          destDir: destination.path,
          singleItemCustomName: customName,
          policy: .rename,
          ensureLocalReceived: true,
          progress: progressHandler)
        try Task.checkCancellation()
        await MainActor.run {
          self.saveTask = nil
          if result.succeeded > 0 {
            let toastMsg = IncomingShareBatch.completionToastMessage(
              result: result, items: snapshotItems, destination: destination)
            model.completePendingIncomingShare()
            onSaved(destination, toastMsg)
          } else {
            self.progress = nil
            self.saveError = result.failures.first ?? L10n.tr(.saveErrorFailed)
            model.handleIncomingShareFailure()
          }
        }
      } catch is CancellationError {
        await MainActor.run {
          self.saveTask = nil
          if !self.cancelledByUser {
            let savedSoFar = self.progress?.processedItems ?? 0
            model.cancelPendingIncomingShare(sessionId: sessionId)
            if savedSoFar > 0 {
              NotificationCenter.default.post(name: .miniFileDidChange, object: nil)
              model.show(L10n.fmt(.toastCancelledWithCountFmt, savedSoFar))
            } else {
              model.show(L10n.tr(.cancelled))
            }
          }
        }
      } catch VfsError.cancelled {
        await MainActor.run {
          self.saveTask = nil
          if !self.cancelledByUser {
            let savedSoFar = self.progress?.processedItems ?? 0
            model.cancelPendingIncomingShare(sessionId: sessionId)
            if savedSoFar > 0 {
              NotificationCenter.default.post(name: .miniFileDidChange, object: nil)
              model.show(L10n.fmt(.toastCancelledWithCountFmt, savedSoFar))
            } else {
              model.show(L10n.tr(.cancelled))
            }
          }
        }
      } catch {
        await MainActor.run {
          self.saveTask = nil
          self.progress = nil
          self.saveError = error.localizedDescription
          model.handleIncomingShareFailure()
        }
      }
    }
  }
}

/// Interactive subfolder browser inside `SaveToFilesSheet` styled in Luminous Glass.
private struct SaveDestinationFolderBrowser: View {
  @EnvironmentObject var model: AppModel
  @Environment(\.colorScheme) private var scheme
  @ObservedObject private var l10n = L10nStore.shared
  let fsId: String
  let path: String
  let canSaveImmediately: Bool
  let onSelectFolder: (IncomingShareDestination) -> Void
  let onSaveHere: (IncomingShareDestination) -> Void

  @State private var folders: [VfsNode] = []
  @State private var loading = false
  @State private var errorMessage: String?
  @State private var creatingFolder = false
  @State private var creatingBusy = false
  @State private var folderCreationError: String?

  private var fs: VirtualFileSystem? { model.fileSystem(fsId) }

  private var currentDestination: IncomingShareDestination? {
    guard let fs = fs else { return nil }
    return IncomingShareDestination(
      fsId: fs.id, path: path, backendName: model.displayName(for: fs), kind: fs.kind)
  }

  private var isRemote: Bool {
    guard let kind = fs?.kind else { return false }
    return kind == .ftp || kind == .gdrive || kind == .icloud
  }

  var body: some View {
    let _ = l10n.resolved
    ZStack(alignment: .bottom) {
      LuminousCanvasBackground()

      VStack(spacing: 8) {
        if let dest = currentDestination {
          HStack(spacing: 6) {
            Image(systemName: dest.systemImage)
              .font(.caption.weight(.semibold))
              .foregroundStyle(LuminousPalette.brandAccentText(scheme))
            Text(dest.fullDisplayPath)
              .font(.caption.weight(.medium))
              .foregroundStyle(LuminousPalette.ink2(scheme))
              .lineLimit(1)
              .truncationMode(.middle)
            Spacer()
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 8)
          .luminousGlassCard(cornerRadius: 999, emphasis: .standard, shadowRadius: 4)
          .padding(.horizontal, 16)
          .padding(.top, 6)
        }

        content
      }

      if let dest = currentDestination, let fs = fs, !fs.isReadOnly(at: path) {
        HStack(spacing: 10) {
          Button {
            onSelectFolder(dest)
          } label: {
            Text(L10n.tr(.saveUseFolder)).frame(maxWidth: .infinity)
          }
          .buttonStyle(LuminousSecondaryButtonStyle())
          .disabled(errorMessage != nil && isRemote)

          Button {
            onSaveHere(dest)
          } label: {
            Text(L10n.tr(.saveHere)).frame(maxWidth: .infinity)
          }
          .buttonStyle(LuminousPrimaryButtonStyle())
          .disabled(!canSaveImmediately || loading || (errorMessage != nil && isRemote))
        }
        .padding(12)
        .luminousGlassCard(cornerRadius: 22, emphasis: .strong, shadowRadius: 14)
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
      }

      if creatingFolder {
        LuminousInputOverlay(
          state: LuminousInputModalState(
            title: L10n.tr(.modalNewFolderTitle),
            message: L10n.fmt(.saveCreateFolderInFmt, currentDestination?.fullDisplayPath ?? path),
            placeholder: L10n.tr(.modalFolderNamePlaceholder),
            initialValue: L10n.tr(.modalNewFolderDefault),
            submitTitle: L10n.tr(.create),
            iconSystemName: "folder.badge.plus"
          ),
          onSubmit: { name, _ in
            creatingFolder = false
            createFolder(named: name)
          },
          onCancel: { creatingFolder = false }
        )
      }
    }
    .animation(.spring(response: 0.26, dampingFraction: 0.84), value: creatingFolder)
    .navigationTitle(
      VfsPath.isRoot(path)
        ? (fs.map { model.displayName(for: $0) } ?? L10n.tr(.folder)) : VfsPath.name(path)
    )
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        if let fs = fs, !fs.isReadOnly(at: path) {
          Button {
            folderCreationError = nil
            creatingFolder = true
          } label: {
            if creatingBusy {
              ProgressView()
            } else {
              Label(L10n.tr(.modalNewFolderTitle), systemImage: "folder.badge.plus")
            }
          }
          .disabled(loading || creatingBusy || errorMessage != nil)
        }
      }
    }
    .task(id: "\(fsId):\(path)") {
      await loadFolders()
    }
  }

  @ViewBuilder
  private var content: some View {
    if fs == nil {
      ContentUnavailableView(
        L10n.tr(.emptyLocationUnavailable),
        systemImage: "externaldrive.badge.xmark",
        description: Text(L10n.tr(.saveLocationUnavailableMsg)))
    } else if loading && folders.isEmpty {
      VStack(spacing: 12) {
        ProgressView().tint(LuminousPalette.brandBlue)
        Text(
          isRemote
            ? L10n.fmt(
              .saveConnectingToFmt,
              fs.map { model.displayName(for: $0) } ?? L10n.tr(.ftpServerHeader))
            : L10n.tr(.saveLoadingFolders)
        )
        .font(.callout)
        .foregroundStyle(LuminousPalette.ink3(scheme))
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if let err = errorMessage {
      VStack(spacing: 12) {
        Image(systemName: "exclamationmark.triangle")
          .font(.largeTitle)
          .foregroundStyle(LuminousPalette.crimson(scheme))
        Text(L10n.tr(.saveCouldntLoadFolders))
          .font(.headline.weight(.bold))
          .foregroundStyle(LuminousPalette.ink(scheme))
        Text(err)
          .font(.caption)
          .foregroundStyle(LuminousPalette.ink3(scheme))
          .multilineTextAlignment(.center)
        Button(L10n.tr(.retry)) { Task { await loadFolders() } }
          .buttonStyle(LuminousPrimaryButtonStyle(isCompact: true))
      }
      .padding(24)
      .luminousGlassCard(cornerRadius: 22, emphasis: .standard, shadowRadius: 10)
      .padding(24)
      .frame(maxHeight: .infinity)
    } else {
      ScrollView {
        LazyVStack(spacing: 8) {
          if let creationErr = folderCreationError {
            Text(creationErr)
              .font(.caption)
              .foregroundStyle(LuminousPalette.crimson(scheme))
              .padding(10)
              .frame(maxWidth: .infinity, alignment: .leading)
              .luminousGlassCard(cornerRadius: 12, emphasis: .standard, shadowRadius: 4)
          }
          if folders.isEmpty {
            VStack(spacing: 8) {
              Image(systemName: "folder")
                .font(.title2)
                .foregroundStyle(LuminousPalette.ink3(scheme))
              Text(L10n.tr(.destNoSubfolders))
                .font(.callout.weight(.semibold))
                .foregroundStyle(LuminousPalette.ink2(scheme))
              Text(L10n.tr(.saveNoSubfoldersMsg))
                .font(.caption)
                .foregroundStyle(LuminousPalette.ink3(scheme))
                .multilineTextAlignment(.center)
            }
            .padding(24)
            .frame(maxWidth: .infinity)
            .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 6)
          } else {
            ForEach(folders) { folder in
              NavigationLink(value: SaveFolderRoute(fsId: fsId, path: folder.path)) {
                HStack(spacing: 12) {
                  LuminousFileMedallion(node: folder, size: 36)
                  Text(folder.name)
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
        .padding(.top, 6)
        .padding(.bottom, 96)
      }
      .refreshable { await loadFolders() }
    }
  }

  private func loadFolders() async {
    guard let fs = fs else { return }
    loading = true
    errorMessage = nil
    defer { loading = false }
    do {
      let entries = try await fs.list(path)
      let showHidden = model.settings.showHidden
      folders =
        entries
        .filter { $0.isDirectory && (showHidden || !$0.isHidden) }
        .sorted(by: .name, ascending: true)
    } catch is CancellationError {
      // Ignore cancellation when navigating away.
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  private func createFolder(named raw: String) {
    guard let fs = fs else { return }
    guard let valid = IncomingShareName.validateUserInput(raw) else {
      folderCreationError =
        IncomingShareName.validationError(for: raw) ?? L10n.tr(.errInvalidFolderName)
      return
    }
    creatingBusy = true
    folderCreationError = nil
    Task {
      defer { creatingBusy = false }
      do {
        let existing = Set(folders.map { $0.name.lowercased() })
        let unique = VfsPath.uniqueName(valid, isDirectory: true) {
          existing.contains($0.lowercased())
        }
        _ = try await FileOperations.makeFolder(fs: fs, dir: path, name: unique)
        await loadFolders()
      } catch {
        folderCreationError = error.localizedDescription
      }
    }
  }
}
