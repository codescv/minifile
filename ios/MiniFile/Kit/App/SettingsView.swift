import AuthenticationServices
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private struct ExportedDiagnosticFile: Identifiable {
  let id = UUID()
  let url: URL
}

struct SettingsView: View {
  @ObservedObject private var l10n = L10nStore.shared
  @EnvironmentObject var model: AppModel
  @EnvironmentObject var services: ServicesModel
  @EnvironmentObject var chrome: LuminousChromeState
  @Environment(\.colorScheme) private var scheme

  @State private var showingFeedback = false
  @State private var diagBytes: Int64 = DiagnosticLog.shared.totalBytes
  @State private var diagBusy = false
  @State private var exportedLogFile: ExportedDiagnosticFile?

  private var appVersion: String {
    Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.3.5"
  }

  private var appBuild: Int {
    if let s = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
      let n = Int(s)
    {
      return n
    }
    return 10306
  }

  var body: some View {
    let _ = l10n.resolved
    ZStack {
      LuminousCanvasBackground()

      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          HStack {
            Text(L10n.tr(.tabSettings))
              .font(.system(size: 30, weight: .bold))
              .tracking(-0.7)
              .foregroundStyle(LuminousPalette.ink(scheme))
            Spacer()
            Text("v\(appVersion)")
              .font(.caption.weight(.bold).monospaced())
              .foregroundStyle(LuminousPalette.ink3(scheme))
              .padding(.horizontal, 10)
              .padding(.vertical, 5)
              .luminousGlassCard(cornerRadius: 999, emphasis: .subtle, shadowRadius: 4)
          }
          .padding(.horizontal, 2)

          languageSection
          photosSection
          deviceSection
          diagnosticsSection
          feedbackSection
          aboutSection
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, LuminousLayout.floatingDockBottomInset)
      }
      .scrollIndicators(.hidden)
    }
    .toolbar(.hidden, for: .navigationBar)
    .onAppear {
      diagBytes = DiagnosticLog.shared.totalBytes
    }
    .onReceive(NotificationCenter.default.publisher(for: DiagnosticLog.didChangeNotification)) {
      _ in
      diagBytes = DiagnosticLog.shared.totalBytes
    }
    .onChange(of: model.settings.diagnosticLoggingEnabled) { _, _ in
      Task { @MainActor in
        try? await Task.sleep(nanoseconds: 100_000_000)
        diagBytes = DiagnosticLog.shared.totalBytes
      }
    }
    .sheet(isPresented: $showingFeedback) {
      AgentFeedbackSheet(appVersion: appVersion, appBuild: appBuild)
        .environmentObject(model)
        .environmentObject(services)
    }
    .sheet(item: $exportedLogFile) { exported in
      ActivityView(items: [exported.url])
        .presentationDetents([.medium, .large])
    }
  }

  // MARK: - Language

  private var languageSection: some View {
    VStack(alignment: .leading, spacing: 9) {
      LuminousSectionHeader(L10n.tr(.settingsLanguageHeader))
      VStack(spacing: 0) {
        ForEach(Array(AppLanguage.allCases.enumerated()), id: \.element.id) { idx, option in
          let isSelected = model.settings.appLanguage == option
          Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            model.settings.appLanguage = option
          } label: {
            HStack(spacing: 12) {
              Text(option.displayName(in: l10n.resolved))
                .font(.subheadline.weight(isSelected ? .semibold : .medium))
                .foregroundStyle(LuminousPalette.ink(scheme))
              Spacer()
              if isSelected {
                Image(systemName: "checkmark.circle.fill")
                  .font(.body.weight(.semibold))
                  .foregroundStyle(LuminousPalette.brandBlue)
              }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          if idx < AppLanguage.allCases.count - 1 {
            Divider()
              .overlay(LuminousPalette.divider(scheme))
              .padding(.leading, 14)
          }
        }
      }
      .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 10)

      Text(L10n.tr(.settingsLanguageHint))
        .font(.caption2)
        .foregroundStyle(LuminousPalette.ink3(scheme))
        .padding(.horizontal, 4)
    }
  }

  // MARK: - Photos

  private var photosSection: some View {
    VStack(alignment: .leading, spacing: 9) {
      LuminousSectionHeader(L10n.tr(.settingsPhotosHeader))
      VStack(spacing: 12) {
        HStack {
          Text(L10n.tr(.settingsPhotosShowOnHome))
            .font(.subheadline.weight(.medium))
            .foregroundStyle(LuminousPalette.ink(scheme))
          Spacer()
          LuminousGlassSwitch(
            isOn: $model.settings.galleryShowOnHome,
            label: L10n.tr(.settingsPhotosShowOnHome)
          )
        }

        Divider().overlay(LuminousPalette.divider(scheme))

        HStack {
          Text(L10n.tr(.settingsPhotosDefaultGroup))
            .font(.subheadline.weight(.medium))
            .foregroundStyle(LuminousPalette.ink(scheme))
          Spacer()
          Picker(L10n.tr(.settingsPhotosDefaultGroup), selection: $model.settings.galleryGroupMode)
          {
            Text(L10n.tr(.galleryGroupDay)).tag(GalleryGroupMode.day)
            Text(L10n.tr(.galleryGroupMonth)).tag(GalleryGroupMode.month)
            Text(L10n.tr(.galleryGroupYear)).tag(GalleryGroupMode.year)
            Text(L10n.tr(.galleryGroupPlace)).tag(GalleryGroupMode.place)
            Text(L10n.tr(.galleryGroupAlbum)).tag(GalleryGroupMode.album)
          }
          .pickerStyle(.menu)
          .tint(LuminousPalette.brandAccentText(scheme))
        }

        Divider().overlay(LuminousPalette.divider(scheme))

        HStack {
          Text(L10n.tr(.settingsPhotosExportFormat))
            .font(.subheadline.weight(.medium))
            .foregroundStyle(LuminousPalette.ink(scheme))
          Spacer()
          Picker(
            L10n.tr(.settingsPhotosExportFormat), selection: $model.settings.galleryExportFormat
          ) {
            Text(L10n.tr(.galleryFormatOriginal)).tag(PhotoExportFormat.original)
            Text(L10n.tr(.galleryFormatCompatible)).tag(PhotoExportFormat.compatible)
          }
          .pickerStyle(.menu)
          .tint(LuminousPalette.brandAccentText(scheme))
        }

        Divider().overlay(LuminousPalette.divider(scheme))

        HStack {
          Text(L10n.tr(.settingsPhotosRemoveLocation))
            .font(.subheadline.weight(.medium))
            .foregroundStyle(LuminousPalette.ink(scheme))
          Spacer()
          LuminousGlassSwitch(
            isOn: $model.settings.galleryRemoveLocation,
            label: L10n.tr(.settingsPhotosRemoveLocation)
          )
        }

        Divider().overlay(LuminousPalette.divider(scheme))

        HStack {
          Text(L10n.tr(.settingsPhotosIncludeLiveVideo))
            .font(.subheadline.weight(.medium))
            .foregroundStyle(LuminousPalette.ink(scheme))
          Spacer()
          LuminousGlassSwitch(
            isOn: $model.settings.galleryIncludeLivePhotoVideo,
            label: L10n.tr(.settingsPhotosIncludeLiveVideo)
          )
        }

        Divider().overlay(LuminousPalette.divider(scheme))

        HStack(spacing: 12) {
          VStack(alignment: .leading, spacing: 2) {
            Text(L10n.tr(.settingsPhotosOnlinePlaces))
              .font(.subheadline.weight(.medium))
              .foregroundStyle(LuminousPalette.ink(scheme))
            Text(L10n.tr(.settingsPhotosOnlinePlacesSub))
              .font(.caption2)
              .foregroundStyle(LuminousPalette.ink3(scheme))
          }
          Spacer()
          LuminousGlassSwitch(
            isOn: $model.settings.galleryUseOnlinePlaceNames,
            label: L10n.tr(.settingsPhotosOnlinePlaces)
          )
        }
      }
      .padding(14)
      .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 10)

      if !model.settings.galleryUseOnlinePlaceNames {
        Text(L10n.tr(.settingsPhotosOfflineHint))
          .font(.caption2)
          .foregroundStyle(LuminousPalette.ink3(scheme))
          .padding(.horizontal, 4)
      }
    }
  }

  // MARK: - Device

  private var deviceSection: some View {
    VStack(alignment: .leading, spacing: 9) {
      LuminousSectionHeader(L10n.tr(.settingsDeviceHeader))
      VStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 5) {
          Text(L10n.tr(.settingsDeviceName))
            .font(.caption.weight(.semibold))
            .foregroundStyle(LuminousPalette.ink3(scheme))
          TextField(L10n.tr(.settingsDeviceNamePlaceholder), text: $model.settings.deviceName)
            .luminousTextField()
        }

        Divider().overlay(LuminousPalette.divider(scheme))

        HStack {
          Text(L10n.tr(.settingsDeviceId))
            .font(.subheadline.weight(.medium))
            .foregroundStyle(LuminousPalette.ink2(scheme))
          Spacer()
          Text(String(model.settings.deviceId.prefix(8)))
            .font(.subheadline.monospaced())
            .foregroundStyle(LuminousPalette.ink3(scheme))
        }
      }
      .padding(14)
      .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 10)
    }
  }

  // MARK: - Diagnostics

  private var diagnosticStatusText: String {
    if model.settings.diagnosticLoggingEnabled {
      return L10n.fmt(.settingsDiagRecordingFmt, ByteFormat.string(diagBytes))
    }
    if diagBytes > 0 {
      return L10n.fmt(.settingsDiagOffSavedFmt, ByteFormat.string(diagBytes))
    }
    return L10n.tr(.off)
  }

  private var diagnosticsSection: some View {
    VStack(alignment: .leading, spacing: 9) {
      LuminousSectionHeader(L10n.tr(.settingsDiagnosticsHeader))
      VStack(spacing: 12) {
        HStack(spacing: 12) {
          VStack(alignment: .leading, spacing: 2) {
            Text(L10n.tr(.settingsDiagLogging))
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(LuminousPalette.ink(scheme))
            Text(diagnosticStatusText)
              .font(.caption)
              .foregroundStyle(
                model.settings.diagnosticLoggingEnabled
                  ? LuminousPalette.emerald : LuminousPalette.ink3(scheme))
          }
          Spacer()
          LuminousGlassSwitch(
            isOn: $model.settings.diagnosticLoggingEnabled,
            label: L10n.tr(.settingsDiagLogging)
          )
        }

        Divider().overlay(LuminousPalette.divider(scheme))

        HStack(spacing: 8) {
          Button {
            guard !diagBusy else { return }
            diagBusy = true
            let header = services.diagnosticExportHeader()
            Task {
              let bundle = await Task.detached(priority: .userInitiated) {
                DiagnosticLog.shared.exportText(header: header)
              }.value
              UIPasteboard.general.string = bundle
              diagBusy = false
              model.show(L10n.tr(.toastDiagCopied))
            }
          } label: {
            Label(L10n.tr(.copy), systemImage: "doc.on.doc")
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))
          .disabled(diagBusy || diagBytes == 0)
          .opacity(diagBusy || diagBytes == 0 ? 0.45 : 1)

          Button {
            guard !diagBusy else { return }
            diagBusy = true
            let header = services.diagnosticExportHeader()
            Task {
              let result: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
                Result { try DiagnosticLog.shared.writeExportFile(header: header) }
              }.value
              diagBusy = false
              switch result {
              case .success(let url):
                exportedLogFile = ExportedDiagnosticFile(url: url)
              case .failure(let error):
                model.show(L10n.fmt(.toastExportFailedFmt, error.localizedDescription))
              }
            }
          } label: {
            Label(L10n.tr(.export), systemImage: "square.and.arrow.up")
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))
          .disabled(diagBusy || diagBytes == 0)
          .opacity(diagBusy || diagBytes == 0 ? 0.45 : 1)

          Button {
            confirmClearDiagnosticLogs()
          } label: {
            Label(L10n.tr(.clear), systemImage: "trash")
              .foregroundStyle(LuminousPalette.crimson(scheme))
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))
          .disabled(diagBusy || diagBytes == 0)
          .opacity(diagBusy || diagBytes == 0 ? 0.45 : 1)
        }
      }
      .padding(14)
      .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 10)

      Text(L10n.tr(.settingsDiagFooter))
        .font(.caption2)
        .foregroundStyle(LuminousPalette.ink3(scheme))
        .padding(.horizontal, 4)
    }
  }

  private func confirmClearDiagnosticLogs() {
    chrome.presentConfirm(
      LuminousConfirmModalState(
        title: L10n.tr(.modalClearDiagTitle),
        message: L10n.tr(.modalClearDiagMessage),
        targetTitle: L10n.tr(.modalClearDiagTarget),
        targetSubtitle: ByteFormat.string(diagBytes),
        targetBadge: LuminousFileTypeBadge(label: "LOG", systemImage: "doc.text", tone: .rose),
        confirmTitle: L10n.tr(.modalClearDiagConfirm),
        cancelTitle: L10n.tr(.cancel),
        isDestructive: true
      )
    ) {
      guard !diagBusy else { return }
      diagBusy = true
      Task {
        await Task.detached(priority: .userInitiated) {
          DiagnosticLog.shared.clear()
        }.value
        diagBytes = DiagnosticLog.shared.totalBytes
        diagBusy = false
        model.show(L10n.tr(.toastDiagCleared))
      }
    }
  }

  // MARK: - Agent Feedback

  private var feedbackSection: some View {
    VStack(alignment: .leading, spacing: 9) {
      LuminousSectionHeader(L10n.tr(.settingsAgentFeedbackHeader))
      Button {
        showingFeedback = true
      } label: {
        HStack(spacing: 12) {
          ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
              .fill(LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.22 : 0.14))
            Image(systemName: "paperplane.fill")
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(LuminousPalette.brandAccentText(scheme))
          }
          .frame(width: 38, height: 38)

          VStack(alignment: .leading, spacing: 2) {
            Text(L10n.tr(.settingsSendFeedback))
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(LuminousPalette.ink(scheme))
            Text(
              model.settings.agentFeedbackEmail.isEmpty
                ? L10n.tr(.settingsConfigureFeedbackEmail) : model.settings.agentFeedbackEmail
            )
            .font(.caption)
            .foregroundStyle(LuminousPalette.ink3(scheme))
          }
          Spacer()
          Image(systemName: "chevron.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(LuminousPalette.ink4(scheme))
        }
        .padding(14)
        .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 10)
      }
      .buttonStyle(.plain)
    }
  }

  // MARK: - About

  private var aboutSection: some View {
    VStack(alignment: .leading, spacing: 9) {
      LuminousSectionHeader(L10n.tr(.settingsAboutHeader))
      VStack(spacing: 12) {
        HStack {
          Text(L10n.tr(.settingsAppRow))
            .font(.subheadline.weight(.medium))
            .foregroundStyle(LuminousPalette.ink2(scheme))
          Spacer()
          Text(L10n.tr(.settingsAppValue))
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(LuminousPalette.ink(scheme))
        }
        Divider().overlay(LuminousPalette.divider(scheme))

        HStack {
          Text(L10n.tr(.settingsVersionRow))
            .font(.subheadline.weight(.medium))
            .foregroundStyle(LuminousPalette.ink2(scheme))
          Spacer()
          Text("\(appVersion) (\(String(appBuild)))")
            .font(.subheadline.monospacedDigit())
            .foregroundStyle(LuminousPalette.ink3(scheme))
        }
        Divider().overlay(LuminousPalette.divider(scheme))

        HStack {
          Link(
            L10n.tr(.settingsProjectGitHub),
            destination: URL(string: "https://github.com/codescv/minifile")!
          )
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(LuminousPalette.brandAccentText(scheme))
          Spacer()
          Image(systemName: "arrow.up.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(LuminousPalette.ink4(scheme))
        }
      }
      .padding(14)
      .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 10)
    }
  }
}

/// Builds unified `VibeFeedbackPayload` instances for MiniFile Agent Feedback, bundling loaded JPEG
/// screenshots, the 10-minute in-memory diagnostic ring buffer, and (when present) the recent
/// 10-minute tail of MiniFile's opt-in verbose disk log.
public enum MiniFileFeedbackSupport {
  public static let maxScreenshots = 6

  /// Wires MiniFile's Apple/iCloud secret redactor into `VibeDiagnosticLog` so ring-buffer,
  /// crash-log, `OSLogStore`, and exported feedback lines are scrubbed before escaping or
  /// truncation.
  public static func installDiagnosticRedactor(on diagnosticLog: VibeDiagnosticLog = .shared) {
    diagnosticLog.setExtraRedactor(DiagnosticLogRedactor.redact)
  }

  public static func buildPayload(
    to: String,
    versionName: String,
    versionCode: Int,
    title: String,
    feedbackText: String,
    imageAttachments: [(fileName: String, jpegData: Data)],
    includeRecentLogs: Bool,
    sessionSummary: String = "",
    deviceModel: String = "iPhone",
    osRelease: String = "iOS",
    diagnosticLog: VibeDiagnosticLog = .shared,
    verboseDiskLog: DiagnosticLog = .shared,
    includeOSLog: Bool = true,
    osLogLines: [String]? = nil,
    crashFileURL: URL? = nil
  ) async -> VibeFeedbackPayload {
    let cleanEmail = VibeFeedbackPresenter.normalizeEmail(to)
    let attachmentNames = imageAttachments.map(\.fileName)
    let redactedTitle = DiagnosticLogRedactor.redact(title)
    let redactedFeedback = DiagnosticLogRedactor.redact(feedbackText)
    let built = AgentFeedbackBuilder.build(
      to: cleanEmail,
      versionName: versionName,
      versionCode: versionCode,
      title: redactedTitle,
      feedbackText: redactedFeedback,
      attachmentNames: attachmentNames,
      deviceModel: deviceModel,
      osRelease: osRelease
    )

    let jpegMime = UTType.jpeg.preferredMIMEType ?? "image/jpeg"
    var attachments: [VibeFeedbackAttachment] = imageAttachments.map { img in
      VibeFeedbackAttachment(data: img.jpegData, mimeType: jpegMime, fileName: img.fileName)
    }

    if includeRecentLogs {
      let diskTail = await Task.detached(priority: .utility) {
        verboseDiskLog.recentDiskTail(windowSeconds: 600)
      }.value
      var extraSections: [VibeDiagnosticExtraSection] = []
      if !diskTail.isEmpty {
        extraSections.append(
          VibeDiagnosticExtraSection(
            title: "VERBOSE DISK LOG TAIL — last 10m",
            content: diskTail,
            maxBytes: 64 * 1024
          )
        )
      }
      var stateLines: [String] = []
      if !sessionSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        stateLines.append(sessionSummary)
      }
      let exportContext = VibeDiagnosticExportContext(
        appName: "Files",
        appSlug: AgentFeedbackBuilder.appId,
        projectAlias: AgentFeedbackBuilder.appId,
        appVersion: versionName,
        appBuild: String(versionCode),
        subject: built.subject,
        userTitle: redactedTitle,
        userDescription: redactedFeedback,
        stateLines: stateLines,
        extraSections: extraSections
      )
      let logText = await diagnosticLog.exportRecentLogAsync(
        context: exportContext,
        includeOSLog: includeOSLog,
        osLogLines: osLogLines,
        crashFileURL: crashFileURL,
        extraRedactor: DiagnosticLogRedactor.redact
      )
      attachments.append(
        VibeFeedbackAttachment(
          data: Data(logText.utf8),
          mimeType: UTType.plainText.preferredMIMEType ?? "text/plain",
          fileName: VibeDiagnosticLog.makeLogFileName(appSlug: AgentFeedbackBuilder.appId)
        )
      )
    }

    return VibeFeedbackPayload(
      recipient: cleanEmail,
      projectAlias: AgentFeedbackBuilder.appId,
      subject: built.subject,
      body: built.body,
      attachments: attachments
    )
  }
}

private struct MiniFilePickedImage: Identifiable {
  let id = UUID()
  let fileName: String
  let jpegData: Data
  let thumbnail: UIImage
}

struct AgentFeedbackSheet: View {
  @ObservedObject private var l10n = L10nStore.shared
  @EnvironmentObject var model: AppModel
  @EnvironmentObject var services: ServicesModel
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var scheme
  let appVersion: String
  let appBuild: Int

  @State private var emailDraft = ""
  @State private var title = ""
  @State private var feedbackText = ""
  @State private var includeRecentLogs = true
  @State private var selectedPhotos: [PhotosPickerItem] = []
  @State private var pickedImages: [MiniFilePickedImage] = []
  @State private var loadingImages = false
  @State private var isSending = false
  @State private var statusBanner: String?
  @State private var statusIsError = false
  @State private var initialized = false

  private var normalizedEmail: String { VibeFeedbackPresenter.normalizeEmail(emailDraft) }
  private var emailValid: Bool { VibeFeedbackPresenter.isValidEmail(normalizedEmail) }
  private var hasContent: Bool {
    !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || !feedbackText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || !pickedImages.isEmpty
  }
  private var canSend: Bool {
    emailValid && hasContent && !loadingImages && !isSending
  }
  private var willUseShareSheet: Bool {
    !VibeFeedbackPresenter.shared.canSendMail && (!pickedImages.isEmpty || includeRecentLogs)
  }

  var body: some View {
    let _ = l10n.resolved
    NavigationStack {
      ZStack {
        LuminousCanvasBackground()
        ScrollView {
          VStack(alignment: .leading, spacing: 16) {
            if let banner = statusBanner {
              HStack(alignment: .top, spacing: 10) {
                Image(
                  systemName: statusIsError
                    ? "exclamationmark.triangle.fill" : "doc.on.clipboard.fill"
                )
                .foregroundStyle(
                  statusIsError
                    ? LuminousPalette.crimson(scheme) : LuminousPalette.brandAccentText(scheme)
                )
                .padding(.top, 2)
                Text(banner)
                  .font(.footnote)
                  .foregroundStyle(LuminousPalette.ink(scheme))
              }
              .padding(14)
              .frame(maxWidth: .infinity, alignment: .leading)
              .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 8)
            } else if willUseShareSheet {
              HStack(alignment: .top, spacing: 10) {
                Image(systemName: "envelope.badge.shield.half.filled")
                  .foregroundStyle(LuminousPalette.brandAccentText(scheme))
                  .padding(.top, 2)
                Text(L10n.tr(.feedbackGmailPreShareNote))
                  .font(.footnote)
                  .foregroundStyle(LuminousPalette.ink2(scheme))
              }
              .padding(14)
              .frame(maxWidth: .infinity, alignment: .leading)
              .luminousGlassCard(cornerRadius: 20, emphasis: .subtle, shadowRadius: 6)
            }

            VStack(alignment: .leading, spacing: 8) {
              LuminousSectionHeader(L10n.tr(.feedbackRecipientHeader))
              VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                  TextField(VibeFeedbackStrings.placeholderEmail, text: $emailDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.emailAddress)
                    .luminousTextField()
                  Button(L10n.tr(.save)) { saveEmail() }
                    .buttonStyle(LuminousSecondaryButtonStyle(isCompact: true))
                    .disabled(!normalizedEmail.isEmpty && !emailValid)
                }
                if !normalizedEmail.isEmpty && !emailValid {
                  Text(L10n.tr(.feedbackInvalidEmail))
                    .font(.caption)
                    .foregroundStyle(LuminousPalette.crimson(scheme))
                }
                Text(
                  L10n.fmt(
                    .feedbackSubjectPrefixHintFmt, AgentFeedbackBuilder.appId,
                    AgentFeedbackBuilder.normalizeVersionTag(appVersion))
                )
                .font(.caption2)
                .foregroundStyle(LuminousPalette.ink3(scheme))
              }
              .padding(14)
              .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 8)
            }

            VStack(alignment: .leading, spacing: 8) {
              LuminousSectionHeader(L10n.tr(.feedbackContentHeader))
              VStack(spacing: 10) {
                TextField(L10n.tr(.feedbackTitleOptional), text: $title)
                  .luminousTextField()

                ZStack(alignment: .topLeading) {
                  if feedbackText.isEmpty {
                    Text(L10n.tr(.feedbackDescPlaceholder))
                      .font(.subheadline)
                      .foregroundStyle(LuminousPalette.ink4(scheme))
                      .padding(.top, 12)
                      .padding(.leading, 14)
                  }
                  TextEditor(text: $feedbackText)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 120)
                    .padding(6)
                }
                .background(
                  LuminousPalette.pillMuted(scheme),
                  in: RoundedRectangle(cornerRadius: 13, style: .continuous))
              }
              .padding(14)
              .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 8)
            }

            VStack(alignment: .leading, spacing: 8) {
              LuminousSectionHeader(L10n.tr(.feedbackAttachmentsHeader))
              VStack(alignment: .leading, spacing: 10) {
                PhotosPicker(
                  selection: $selectedPhotos,
                  maxSelectionCount: max(
                    1, MiniFileFeedbackSupport.maxScreenshots - pickedImages.count),
                  matching: .images
                ) {
                  HStack {
                    Label(L10n.tr(.feedbackPickImages), systemImage: "photo.on.rectangle.angled")
                      .font(.subheadline.weight(.semibold))
                      .foregroundStyle(LuminousPalette.brandAccentText(scheme))
                    Spacer()
                    if loadingImages {
                      ProgressView().controlSize(.small)
                    }
                  }
                }
                .disabled(pickedImages.count >= MiniFileFeedbackSupport.maxScreenshots)

                if !pickedImages.isEmpty {
                  ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                      ForEach(pickedImages) { img in
                        ZStack(alignment: .topTrailing) {
                          Image(uiImage: img.thumbnail)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 72, height: 72)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                          Button {
                            pickedImages.removeAll { $0.id == img.id }
                          } label: {
                            Image(systemName: "xmark.circle.fill")
                              .symbolRenderingMode(.palette)
                              .foregroundStyle(.white, .black.opacity(0.65))
                              .font(.system(size: 20))
                          }
                          .buttonStyle(.plain)
                          .padding(3)
                        }
                      }
                    }
                    .padding(.vertical, 2)
                  }
                }

                Divider().overlay(LuminousPalette.divider(scheme))

                HStack(spacing: 12) {
                  Text(L10n.tr(.feedbackIncludeRecentLogs))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(LuminousPalette.ink(scheme))
                  Spacer()
                  LuminousGlassSwitch(
                    isOn: $includeRecentLogs,
                    label: L10n.tr(.feedbackIncludeRecentLogs)
                  )
                }

                Text(L10n.tr(.feedbackIncludeRecentLogsFooter))
                  .font(.caption2)
                  .foregroundStyle(LuminousPalette.ink3(scheme))
              }
              .padding(14)
              .frame(maxWidth: .infinity, alignment: .leading)
              .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 8)
            }

            Button {
              Task { await sendFeedback() }
            } label: {
              HStack(spacing: 8) {
                if isSending {
                  ProgressView().controlSize(.small)
                } else {
                  Image(systemName: "paperplane.fill")
                }
                Text(L10n.tr(.feedbackSendBtn))
              }
              .frame(maxWidth: .infinity)
            }
            .buttonStyle(LuminousPrimaryButtonStyle())
            .disabled(!canSend)
            .opacity(canSend ? 1 : 0.45)
          }
          .padding(16)
        }
      }
      .navigationTitle(L10n.tr(.feedbackNavTitle))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.tr(.close)) { dismiss() }
        }
      }
      .onAppear {
        if !initialized {
          initialized = true
          emailDraft = model.settings.agentFeedbackEmail
        }
      }
      .onChange(of: selectedPhotos) { _, items in
        guard !items.isEmpty else { return }
        Task { await loadPickedImages(items) }
      }
    }
  }

  private func saveEmail() {
    let clean = normalizedEmail
    guard clean.isEmpty || VibeFeedbackPresenter.isValidEmail(clean) else {
      model.show(L10n.tr(.feedbackInvalidEmail))
      return
    }
    model.settings.agentFeedbackEmail = clean
    model.show(
      clean.isEmpty ? L10n.tr(.toastFeedbackEmailCleared) : L10n.tr(.toastFeedbackEmailSaved))
  }

  private func loadPickedImages(_ items: [PhotosPickerItem]) async {
    loadingImages = true
    defer {
      loadingImages = false
      selectedPhotos = []
    }
    for item in items {
      guard pickedImages.count < MiniFileFeedbackSupport.maxScreenshots else { break }
      guard let rawData = try? await item.loadTransferable(type: Data.self) else { continue }
      let nextIndex = pickedImages.count + 1
      let processed: (Data, UIImage)? = await Task.detached(priority: .userInitiated) {
        guard let image = UIImage(data: rawData) else { return nil }
        let jpeg = image.jpegData(compressionQuality: 0.82) ?? rawData
        let thumb = image.preparingThumbnail(of: CGSize(width: 160, height: 160)) ?? image
        return (jpeg, thumb)
      }.value
      if let processed {
        pickedImages.append(
          MiniFilePickedImage(
            fileName: "screenshot-\(nextIndex).jpg",
            jpegData: processed.0,
            thumbnail: processed.1
          )
        )
      }
    }
  }

  private func sendFeedback() async {
    let cleanEmail = normalizedEmail
    guard VibeFeedbackPresenter.isValidEmail(cleanEmail) else {
      statusIsError = true
      statusBanner = L10n.tr(.toastFeedbackConfigureEmailFirst)
      model.show(L10n.tr(.toastFeedbackConfigureEmailFirst))
      return
    }
    model.settings.agentFeedbackEmail = cleanEmail
    isSending = true
    defer { isSending = false }

    let payload = await MiniFileFeedbackSupport.buildPayload(
      to: cleanEmail,
      versionName: appVersion,
      versionCode: appBuild,
      title: title,
      feedbackText: feedbackText,
      imageAttachments: pickedImages.map { (fileName: $0.fileName, jpegData: $0.jpegData) },
      includeRecentLogs: includeRecentLogs,
      sessionSummary: services.diagnosticSessionSummary(),
      deviceModel: UIDevice.current.model,
      osRelease: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
    )

    if !VibeFeedbackPresenter.shared.canSendMail && !payload.attachments.isEmpty {
      statusIsError = false
      statusBanner = L10n.tr(.feedbackGmailShareHint)
    }

    let result = await VibeFeedbackPresenter.shared.present(payload)
    switch result {
    case .mailSent:
      model.show(L10n.tr(.feedbackSentBanner))
      dismiss()
    case .mailSavedDraft:
      statusIsError = false
      statusBanner = L10n.tr(.feedbackSavedDraftBanner)
      model.show(L10n.tr(.feedbackSavedDraftBanner))
    case .mailCancelled:
      break
    case .mailFailed:
      statusIsError = true
      statusBanner = L10n.tr(.feedbackSendFailedBanner)
    case .sharedViaActivitySheet:
      statusIsError = false
      statusBanner = L10n.tr(.feedbackGmailShareHint)
    case .openedGmailCompose, .openedMailto:
      dismiss()
    case .noEmailAppAvailable:
      statusIsError = true
      statusBanner = L10n.tr(.feedbackNoMailAppBanner)
    case .invalidRecipient:
      statusIsError = true
      statusBanner = L10n.tr(.feedbackInvalidEmail)
    }
  }
}

/// Add / edit a remote FTP server, with a "Test connection" probe.
struct FtpServerEditor: View {
  @ObservedObject private var l10n = L10nStore.shared
  @EnvironmentObject var model: AppModel
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var scheme
  @State var config: FtpServerConfig
  @State private var portText = ""
  @State private var testing = false
  @State private var testResult: String?

  init(config: FtpServerConfig) {
    _config = State(initialValue: config)
    _portText = State(initialValue: String(config.port))
  }

  var body: some View {
    let _ = l10n.resolved
    NavigationStack {
      ZStack {
        LuminousCanvasBackground()
        ScrollView {
          VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
              LuminousSectionHeader(L10n.tr(.ftpServerHeader))
              VStack(spacing: 10) {
                TextField(L10n.tr(.ftpNameOptional), text: $config.name)
                  .luminousTextField()
                TextField(L10n.tr(.ftpHostOrIp), text: $config.host)
                  .textInputAutocapitalization(.never)
                  .autocorrectionDisabled()
                  .keyboardType(.URL)
                  .luminousTextField()
                TextField(L10n.tr(.ftpPort), text: $portText)
                  .keyboardType(.numberPad)
                  .luminousTextField()
                TextField(L10n.tr(.ftpRemoteFolderOptional), text: $config.initialPath)
                  .textInputAutocapitalization(.never)
                  .autocorrectionDisabled()
                  .luminousTextField()
              }
              .padding(14)
              .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 8)
            }

            VStack(alignment: .leading, spacing: 8) {
              LuminousSectionHeader(L10n.tr(.ftpLoginHeader))
              VStack(spacing: 12) {
                HStack {
                  Text(L10n.tr(.ftpAnonymous))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(LuminousPalette.ink(scheme))
                  Spacer()
                  LuminousGlassSwitch(isOn: $config.anonymous, label: L10n.tr(.ftpAnonymous))
                }
                if !config.anonymous {
                  TextField(L10n.tr(.ftpUsername), text: $config.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .luminousTextField()
                  SecureField(L10n.tr(.ftpPassword), text: $config.password)
                    .luminousTextField()
                }
                HStack {
                  Text(L10n.tr(.ftpUtf8Names))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(LuminousPalette.ink(scheme))
                  Spacer()
                  LuminousGlassSwitch(isOn: $config.useUTF8, label: L10n.tr(.ftpUtf8Names))
                }
              }
              .padding(14)
              .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 8)
            }

            VStack(alignment: .leading, spacing: 10) {
              Button {
                test()
              } label: {
                HStack(spacing: 8) {
                  if testing { ProgressView().controlSize(.small) }
                  Text(testing ? L10n.tr(.testingEllipsis) : L10n.tr(.ftpTestConnection))
                }
                .frame(maxWidth: .infinity)
              }
              .buttonStyle(LuminousSecondaryButtonStyle())
              .disabled(
                testing || config.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

              if let r = testResult {
                Text(r)
                  .font(.footnote)
                  .foregroundStyle(LuminousPalette.ink2(scheme))
                  .padding(.horizontal, 4)
              }
            }
          }
          .padding(16)
        }
      }
      .navigationTitle(config.host.isEmpty ? L10n.tr(.ftpAddServerTitle) : config.displayName)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button(L10n.tr(.cancel)) { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button(L10n.tr(.save)) {
            apply()
            model.saveFtpServer(config)
            dismiss()
          }
          .bold()
          .disabled(config.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
    }
  }

  private func apply() {
    // Accepts `ftp://user:pass@host:2121/dir`, `host:2121`, `[fe80::1]:21`, stray spaces /
    // newlines and full-width punctuation; the port typed in the host field wins.
    let parsed = FtpHostInput.parse(config.host)
    if let p = parsed.port { portText = String(p) }
    let typedPort = UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 21
    config.port = typedPort == 0 ? 21 : typedPort
    config = config.normalized()
    portText = String(config.port)
  }

  private func test() {
    apply()
    testing = true
    testResult = nil
    let fs = FtpClientFileSystem(config: config)
    // Virtual `/` already maps to the remote folder, so always list the VFS root (listing
    // `initialPath` again would address `<initialPath>/<initialPath>` and fail with 550).
    let shown = config.initialPath.isEmpty ? "/" : config.initialPath
    Task {
      do {
        let items = try await fs.list("/")
        testResult = L10n.fmt(.ftpTestConnectedFmt, items.count, shown)
      } catch {
        testResult = L10n.fmt(.ftpTestFailedFmt, error.localizedDescription)
      }
      await fs.disconnect()
      testing = false
    }
  }
}

/// Adds a Google Drive account via browser OAuth (PKCE) or a pasted token / rclone config.
struct DriveAccountEditor: View {
  @ObservedObject private var l10n = L10nStore.shared
  @EnvironmentObject var model: AppModel
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var scheme
  @State private var mode: DriveAccountConfig.AuthMode = .oauthPKCE
  @State private var name = "Google Drive"
  @State private var clientId = ""
  @State private var clientSecret = ""
  @State private var showAdvancedOAuth = false
  @State private var pasted = ""
  @State private var working = false
  @State private var message: String?
  @StateObject private var auth = WebAuthPresenter()

  var body: some View {
    let _ = l10n.resolved
    NavigationStack {
      ZStack {
        LuminousCanvasBackground()
        ScrollView {
          VStack(alignment: .leading, spacing: 16) {
            if !model.driveAccounts.isEmpty {
              VStack(alignment: .leading, spacing: 10) {
                Text(L10n.tr(.driveConnectedAccounts))
                  .font(.caption.weight(.semibold))
                  .foregroundStyle(LuminousPalette.ink2(scheme))
                ForEach(model.driveAccounts) { account in
                  HStack(spacing: 10) {
                    Image(systemName: "icloud.fill")
                      .foregroundStyle(LuminousPalette.emerald)
                    VStack(alignment: .leading, spacing: 2) {
                      Text(account.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(LuminousPalette.ink(scheme))
                      Text(account.email ?? "Google Drive")
                        .font(.caption2.monospaced())
                        .foregroundStyle(LuminousPalette.ink3(scheme))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    }
                    Spacer()
                    Button(L10n.tr(.disconnect), role: .destructive) {
                      model.removeDriveAccount(account)
                      model.show(L10n.fmt(.toastDisconnectedFmt, account.email ?? account.name))
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .tint(LuminousPalette.crimson(scheme))
                  }
                  .padding(.vertical, 2)
                }
              }
              .padding(14)
              .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 8)
            }

            if mode == .oauthPKCE {
              let effectiveId = OAuthPKCE.effectiveClientId(clientId)
              let hasCustomClientId = !clientId.trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
              VStack(alignment: .leading, spacing: 12) {
                Button {
                  signIn()
                } label: {
                  Text(working ? L10n.tr(.signingInEllipsis) : L10n.tr(.driveSignInGoogle))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(LuminousPrimaryButtonStyle())
                .disabled(working)
                .opacity(working ? 0.5 : 1)

                Text(L10n.tr(.driveOAuthHint))
                  .font(.caption2)
                  .foregroundStyle(LuminousPalette.ink3(scheme))

                Button {
                  withAnimation(.easeInOut(duration: 0.18)) { showAdvancedOAuth.toggle() }
                } label: {
                  HStack(spacing: 6) {
                    Image(systemName: showAdvancedOAuth ? "chevron.down" : "chevron.right")
                      .font(.caption.weight(.semibold))
                    Text(L10n.tr(.driveAdvancedOptions))
                      .font(.caption.weight(.medium))
                    Spacer()
                    if hasCustomClientId {
                      Text(L10n.tr(.driveCustomIdBadge))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(LuminousPalette.brandAccentText(scheme))
                    }
                  }
                  .foregroundStyle(LuminousPalette.ink2(scheme))
                }
                .buttonStyle(.plain)

                if showAdvancedOAuth {
                  VStack(alignment: .leading, spacing: 10) {
                    TextField(L10n.tr(.driveAccountLabel), text: $name)
                      .luminousTextField()
                    TextField(L10n.tr(.driveCustomClientId), text: $clientId)
                      .textInputAutocapitalization(.never)
                      .autocorrectionDisabled()
                      .luminousTextField()
                    SecureField(L10n.tr(.driveClientSecret), text: $clientSecret)
                      .luminousTextField()
                    HStack(alignment: .center, spacing: 8) {
                      Text(
                        L10n.fmt(
                          .driveRedirectFmt, OAuthPKCE.redirectURI(clientId: effectiveId))
                      )
                      .font(.caption2.monospaced())
                      .foregroundStyle(LuminousPalette.ink3(scheme))
                      .lineLimit(1)
                      .truncationMode(.middle)
                      Spacer()
                      if hasCustomClientId {
                        Button(L10n.tr(.reset)) {
                          clientId = ""
                          clientSecret = ""
                        }
                        .font(.caption.weight(.semibold))
                      }
                    }
                    Button {
                      mode = .pastedToken
                    } label: {
                      Label(L10n.tr(.driveUsePastedToken), systemImage: "key")
                        .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(LuminousPalette.brandAccentText(scheme))
                  }
                }
              }
              .padding(14)
              .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 8)
            } else {
              VStack(alignment: .leading, spacing: 10) {
                HStack {
                  Text(L10n.tr(.drivePasteTokenTitle))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(LuminousPalette.ink2(scheme))
                  Spacer()
                  Button(L10n.tr(.driveBackToGoogleSignIn)) {
                    mode = .oauthPKCE
                  }
                  .font(.caption.weight(.semibold))
                  .foregroundStyle(LuminousPalette.brandAccentText(scheme))
                }
                TextField(L10n.tr(.driveAccountLabel), text: $name)
                  .luminousTextField()
                TextEditor(text: $pasted)
                  .scrollContentBackground(.hidden)
                  .font(.system(.footnote, design: .monospaced))
                  .frame(minHeight: 140)
                  .textInputAutocapitalization(.never)
                  .autocorrectionDisabled()
                  .padding(8)
                  .background(
                    LuminousPalette.pillMuted(scheme),
                    in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                Button {
                  addPasted()
                } label: {
                  Text(working ? L10n.tr(.verifyingEllipsis) : L10n.tr(.driveAddAccount))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(LuminousPrimaryButtonStyle())
                .disabled(working || pasted.isEmpty)
                .opacity(working || pasted.isEmpty ? 0.5 : 1)

                Text(L10n.tr(.drivePasteHint))
                  .font(.caption2)
                  .foregroundStyle(LuminousPalette.ink3(scheme))
              }
              .padding(14)
              .luminousGlassCard(cornerRadius: 20, emphasis: .standard, shadowRadius: 8)
            }

            if let m = message {
              Text(m)
                .font(.footnote)
                .foregroundStyle(LuminousPalette.ink2(scheme))
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .luminousGlassCard(cornerRadius: 14, emphasis: .standard, shadowRadius: 6)
            }
          }
          .padding(16)
        }
      }
      .navigationTitle("Google Drive")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button(L10n.tr(.cancel)) { dismiss() } }
      }
    }
  }

  private func finish(_ config: DriveAccountConfig) {
    working = true
    Task {
      var c = config
      let tokens = AccountTokenProvider(config: c)
      do {
        let about = try await DriveClient(tokens: tokens).about()
        c = tokens.current
        c.email = about.email
        model.storeDriveAccount(c)
        model.show(L10n.fmt(.toastAddedFmt, about.email ?? name))
        dismiss()
      } catch {
        message = L10n.fmt(.driveVerifyFailedFmt, error.localizedDescription)
      }
      working = false
    }
  }

  private func addPasted() {
    guard let creds = DriveTokenParser.parse(pasted) else {
      message = L10n.tr(.driveTokenNotFound)
      return
    }
    finish(
      DriveAccountConfig(
        name: name, authMode: .pastedToken, clientId: creds.clientId,
        clientSecret: creds.clientSecret,
        accessToken: creds.accessToken, refreshToken: creds.refreshToken, expiry: creds.expiry))
  }

  private func signIn() {
    let id = OAuthPKCE.effectiveClientId(clientId)
    let hasCustom = !clientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let secret = hasCustom ? clientSecret : ""
    let pkce = OAuthPKCE()
    let redirect = OAuthPKCE.redirectURI(clientId: id)
    let url = pkce.authorizationURL(clientId: id, redirectURI: redirect)
    working = true
    auth.start(url: url, scheme: OAuthPKCE.callbackScheme(clientId: id)) { result in
      Task { @MainActor in
        switch result {
        case .failure(let e):
          message = e.localizedDescription
          working = false
        case .success(let callback):
          do {
            let code = try pkce.code(fromRedirect: callback)
            let req = pkce.tokenExchangeRequest(
              code: code, clientId: id, clientSecret: secret, redirectURI: redirect)
            let (data, _) = try await URLSession.shared.data(for: req)
            let tok = try OAuthPKCE.parseTokenResponse(data)
            finish(
              DriveAccountConfig(
                name: name, authMode: .oauthPKCE, clientId: id, clientSecret: secret,
                accessToken: tok.access, refreshToken: tok.refresh ?? "", expiry: tok.expiry))
          } catch {
            message = error.localizedDescription
            working = false
          }
        }
      }
    }
  }
}

/// Hosts `ASWebAuthenticationSession` for the OAuth PKCE browser flow.
@MainActor
final class WebAuthPresenter: NSObject, ObservableObject,
  ASWebAuthenticationPresentationContextProviding
{
  private var session: ASWebAuthenticationSession?

  func start(url: URL, scheme: String, completion: @escaping @Sendable (Result<URL, Error>) -> Void)
  {
    let s = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { callback, error in
      if let callback = callback {
        completion(.success(callback))
      } else {
        completion(.failure(error ?? DriveError.badResponse(L10n.tr(.driveSignInCancelled))))
      }
    }
    s.presentationContextProvider = self
    s.prefersEphemeralWebBrowserSession = false
    session = s
    s.start()
  }

  nonisolated func presentationAnchor(for session: ASWebAuthenticationSession)
    -> ASPresentationAnchor
  {
    MainActor.assumeIsolated {
      UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        ?? ASPresentationAnchor()
    }
  }
}
