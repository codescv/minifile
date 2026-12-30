import Combine
import Foundation
import SwiftUI
import UIKit

/// `MiniFileSystem`: capabilities, unified settings, navigation state persistence, diagnostics,
/// native `VibeFeedbackKit` sheet, and OS helpers.
@MainActor
public final class MiniFileSystemPlugin: CapacitorPlugin {
  private static let navStateDefaultsKey = "minifile.persistedNavState"

  public let appModel: AppModel
  public let servicesModel: ServicesModel
  public weak var hostController: MiniFileWebViewController?
  private var cancellables = Set<AnyCancellable>()
  private var pendingOpenTab: String?
  private var pendingOpenOverlay: String?

  public init(appModel: AppModel, servicesModel: ServicesModel) {
    self.appModel = appModel
    self.servicesModel = servicesModel
    super.init(pluginId: "MiniFileSystem")
  }

  public override var promiseMethods: [String] {
    [
      "getCapabilities",
      "getSettings",
      "updateSettings",
      "getDynamicPalette",
      "revealLocalFtpPassword",
      "saveNavigationState",
      "restoreNavigationState",
      "getStoragePermissionState",
      "requestAllFilesAccess",
      "requestMediaLocationPermission",
      "copyToClipboard",
      "openExternalUrl",
      "setKeepScreenOn",
      "setSystemBarTheme",
      "getDiagnosticStats",
      "copyDiagnosticLogs",
      "exportDiagnosticLogs",
      "clearDiagnosticLogs",
      "presentNativeFeedbackSheet",
      "pickFeedbackImage",
      "sendAndroidFeedbackEmail",
      "getApkUpdateState",
      "checkApkUpdate",
      "downloadAndInstallApk",
      "installReadyApk",
      "cancelApkDownload",
      "dismissSilentUpdateNotice",
    ]
  }

  public override func load() {
    bridge?.uiLocaleSetting = appModel.settings.appLanguage.rawValue
    appModel.$settings
      .dropFirst()
      .receive(on: RunLoop.main)
      .sink { [weak self] settings in
        guard let self else { return }
        self.bridge?.uiLocaleSetting = settings.appLanguage.rawValue
        self.notifyListeners("settingsChanged", data: ["settings": BridgeJson.unifiedSettingsDto(settings)])
      }
      .store(in: &cancellables)

    appModel.$toast
      .dropFirst()
      .receive(on: RunLoop.main)
      .sink { [weak self] message in
        guard let self, let message, !message.isEmpty else { return }
        var payload: [String: Any] = ["message": message]
        if let label = self.appModel.toastActionLabel, !label.isEmpty {
          payload["actionLabel"] = label
        }
        self.notifyListeners("toastMessage", data: payload)
      }
      .store(in: &cancellables)
  }

  public func emitOpenTabIntent(openTab: String?, openOverlay: String? = nil) {
    pendingOpenTab = openTab
    pendingOpenOverlay = openOverlay
    var data: [String: Any] = [:]
    if let openTab { data["openTab"] = openTab }
    if let openOverlay { data["openOverlay"] = openOverlay }
    notifyListeners("openTabIntent", data: data)
  }

  public override func handle(_ call: CapacitorPluginCall) {
    switch call.methodName {
    case "getCapabilities":
      call.resolve(BridgeJson.iosCapabilitiesDto())

    case "getSettings":
      call.resolve(["settings": BridgeJson.unifiedSettingsDto(appModel.settings)])

    case "updateSettings":
      handleUpdateSettings(call)

    case "getDynamicPalette":
      call.resolve(["supported": false])

    case "revealLocalFtpPassword":
      call.resolve(["password": appModel.settings.ftpPassword])

    case "saveNavigationState":
      if let state = call.object("state"),
        let data = try? JSONSerialization.data(withJSONObject: state)
      {
        UserDefaults.standard.set(data, forKey: Self.navStateDefaultsKey)
      }
      call.resolve()

    case "restoreNavigationState":
      var result: [String: Any] = ["state": NSNull()]
      if let data = UserDefaults.standard.data(forKey: Self.navStateDefaultsKey),
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      {
        result["state"] = obj
      }
      if let tab = pendingOpenTab {
        result["openTab"] = tab
        pendingOpenTab = nil
      }
      if let overlay = pendingOpenOverlay {
        result["openOverlay"] = overlay
        pendingOpenOverlay = nil
      }
      call.resolve(result)

    case "getStoragePermissionState":
      call.resolve(["hasAllFilesAccess": true, "hasMediaLocation": true])

    case "requestAllFilesAccess", "requestMediaLocationPermission":
      call.resolve(["granted": true])

    case "copyToClipboard":
      let text = call.string("text") ?? ""
      UIPasteboard.general.string = text
      call.resolve()

    case "openExternalUrl":
      guard let raw = call.string("url"), let url = URL(string: raw) else {
        call.reject("Invalid URL", code: "INVALID_ARGUMENT")
        return
      }
      bridge?.openExternalURL(url)
      call.resolve()

    case "setKeepScreenOn":
      let enabled = call.bool("enabled") ?? false
      UIApplication.shared.isIdleTimerDisabled = enabled
      call.resolve()

    case "setSystemBarTheme":
      let dark = call.bool("dark") ?? true
      hostController?.setStatusBarDarkTheme(dark)
      call.resolve()

    case "getDiagnosticStats":
      call.resolve([
        "enabled": servicesModel.diagnosticLog.isEnabled,
        "totalBytes": servicesModel.diagnosticLog.totalBytes,
      ])

    case "copyDiagnosticLogs":
      let header = servicesModel.diagnosticExportHeader()
      let diagLog = servicesModel.diagnosticLog
      call.runAsync {
        diagLog.flush()
        let body = diagLog.exportText(header: header)
        onMain { UIPasteboard.general.string = body }
        return ["ok": true]
      }

    case "exportDiagnosticLogs":
      handleExportDiagnosticLogs(call)

    case "clearDiagnosticLogs":
      servicesModel.diagnosticLog.clear()
      notifyListeners(
        "diagnosticStatsChanged",
        data: ["enabled": servicesModel.diagnosticLog.isEnabled, "totalBytes": 0])
      call.resolve()

    case "presentNativeFeedbackSheet":
      handlePresentNativeFeedbackSheet(call)

    case "pickFeedbackImage", "sendAndroidFeedbackEmail",
      "getApkUpdateState", "checkApkUpdate", "downloadAndInstallApk",
      "installReadyApk", "cancelApkDownload", "dismissSilentUpdateNotice":
      call.unimplemented()

    default:
      call.unimplemented()
    }
  }

  private func handleUpdateSettings(_ call: CapacitorPluginCall) {
    let patch = call.object("patch") ?? [:]
    var s = appModel.settings
    let prevReadOnly = s.httpReadOnly
    let prevDiscoverable = s.nearbyDiscoverable
    let prevDiag = s.diagnosticLoggingEnabled

    if let langRaw = patch["appLanguage"] as? String,
      let lang = AppLanguage(rawValue: langRaw)
    {
      s.appLanguage = lang
    }
    if let theme = patch["themeMode"] as? String, !theme.isEmpty {
      s.themeMode = theme.uppercased()
    }
    if let v = patch["showHidden"] as? Bool { s.showHidden = v }
    if let vm = patch["viewMode"] as? String {
      s.gridMode = (vm.uppercased() == "GRID")
    }
    if let sort = patch["sort"] as? [String: Any] {
      if let by = (sort["by"] as? String)?.uppercased() {
        switch by {
        case "NAME": s.sortField = .name
        case "SIZE": s.sortField = .size
        case "DATE": s.sortField = .date
        case "TYPE": s.sortField = .type
        default: break
        }
      }
      if let asc = sort["ascending"] as? Bool { s.sortAscending = asc }
      if let ff = sort["foldersFirst"] as? Bool { s.foldersFirst = ff }
    }
    if let v = patch["showThumbnails"] as? Bool { s.showThumbnails = v }
    if let v = patch["confirmOverwrite"] as? Bool { s.confirmOverwrite = v }
    if let v = patch["openTextInBuiltInEditor"] as? Bool { s.openTextInBuiltInEditor = v }
    if let v = (patch["editorFontSp"] as? NSNumber)?.intValue {
      s.editorFontSize = max(10, min(28, v))
    }
    if let v = patch["editorWrap"] as? Bool { s.editorWrap = v }
    if let v = patch["editorLineNumbers"] as? Bool { s.editorLineNumbers = v }
    if let v = patch["rememberLastFolder"] as? Bool { s.rememberLastFolder = v }
    if let v = patch["lastFolder"] as? String {
      s.lastFolder = v
    } else if patch["lastFolder"] is NSNull {
      s.lastFolder = "/"
    }
    if let v = patch["onboardingDone"] as? Bool { s.onboardingDone = v }
    if let v = patch["favoritePickerSortByRecency"] as? Bool { s.favoritePickerSortByRecency = v }

    if let p = (patch["httpPort"] as? NSNumber)?.intValue, (1024...65535).contains(p) {
      s.httpPort = UInt16(p)
    }
    if let root = patch["httpRoot"] as? String {
      let trimmed = root.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty {
        s.httpShareRootPath = "/"
      } else {
        guard trimmed.hasPrefix("file://"),
          !MiniFileFileAccessGuard.isDisallowedRawFilePath(trimmed, appModel: appModel),
          case .vfs(let fsId, let vp)? = MiniFileCanonicalPath.parse(
            trimmed, localRootURL: appModel.localFS.rootURL),
          fsId == "local",
          let localURL = appModel.localFS.localURL(for: vp),
          MiniFileFileAccessGuard.isAllowedLocalFile(localURL, appModel: appModel)
        else {
          call.reject(
            "HTTP share root must be a local folder under Documents", code: "INVALID_ARGUMENT")
          return
        }
        s.httpShareRootPath = vp
      }
    } else if patch["httpRoot"] is NSNull {
      s.httpShareRootPath = "/"
    }
    if let v = patch["httpReadOnly"] as? Bool { s.httpReadOnly = v }

    if let p = (patch["ftpPort"] as? NSNumber)?.intValue, (1024...65535).contains(p) {
      s.ftpPort = UInt16(p)
    }
    if let root = patch["ftpRoot"] as? String {
      let trimmed = root.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty {
        s.ftpShareRootPath = nil
      } else {
        guard trimmed.hasPrefix("file://"),
          !MiniFileFileAccessGuard.isDisallowedRawFilePath(trimmed, appModel: appModel),
          case .vfs(let fsId, let vp)? = MiniFileCanonicalPath.parse(
            trimmed, localRootURL: appModel.localFS.rootURL),
          fsId == "local",
          let localURL = appModel.localFS.localURL(for: vp),
          MiniFileFileAccessGuard.isAllowedLocalFile(localURL, appModel: appModel)
        else {
          call.reject(
            "FTP share root must be a local folder under Documents", code: "INVALID_ARGUMENT")
          return
        }
        s.ftpShareRootPath = vp
      }
    } else if patch["ftpRoot"] is NSNull {
      s.ftpShareRootPath = nil
    }
    if let v = patch["ftpAnonymous"] as? Bool { s.ftpAnonymous = v }
    if let v = patch["ftpUsername"] as? String { s.ftpUsername = v }
    if let v = patch["ftpReadOnly"] as? Bool { s.ftpReadOnly = v }
    if let v = (patch["ftpPasvStart"] as? NSNumber)?.intValue { s.ftpPasvStart = v }
    if let v = (patch["ftpPasvEnd"] as? NSNumber)?.intValue { s.ftpPasvEnd = v }
    if let v = (patch["ftpIdleTimeoutSec"] as? NSNumber)?.intValue { s.ftpIdleTimeoutSec = v }
    if let v = patch["ftpKeepScreenOn"] as? Bool { s.ftpKeepScreenOn = v }

    if let v = patch["peerDeviceName"] as? String, !v.trimmingCharacters(in: .whitespaces).isEmpty {
      s.deviceName = v.trimmingCharacters(in: .whitespaces)
    }
    if let v = patch["peerDiscoverable"] as? Bool { s.nearbyDiscoverable = v }
    if let raw = (patch["peerConflictPolicy"] as? String)?.lowercased(),
      let pol = ConflictPolicy(rawValue: raw)
    {
      s.peerConflict = pol
    }
    if let v = patch["peerConfirmReceive"] as? Bool { s.peerConfirmReceive = v }

    if let v = patch["galleryAutoOpenMediaFolders"] as? Bool { s.galleryAutoOpenMediaFolders = v }
    if let v = patch["galleryShowRecentOnHome"] as? Bool { s.galleryShowOnHome = v }
    if let g = (patch["galleryGroupBy"] as? String)?.lowercased(),
      let mode = GalleryGroupMode(rawValue: g)
    {
      s.galleryGroupMode = mode
    }
    if let d = (patch["galleryGridDensity"] as? String)?.lowercased(),
      let dens = GridDensity(rawValue: d)
    {
      s.galleryGridDensity = dens
    }
    if let vs = (patch["galleryVideoSort"] as? String)?.lowercased(),
      let sort = VideoSort(rawValue: vs)
    {
      s.galleryVideoSort = sort
    }
    if let ef = (patch["galleryExportFormat"] as? String)?.uppercased() {
      s.galleryExportFormat = (ef == "MOST_COMPATIBLE") ? .compatible : .original
    }
    if let v = patch["galleryRemoveLocationOnExport"] as? Bool { s.galleryRemoveLocation = v }
    if let v = patch["galleryIncludeLivePhotoVideo"] as? Bool {
      s.galleryIncludeLivePhotoVideo = v
    }
    if let v = patch["galleryOnlinePlaceNames"] as? Bool { s.galleryUseOnlinePlaceNames = v }
    if let v = patch["diagnosticLoggingEnabled"] as? Bool { s.diagnosticLoggingEnabled = v }
    if let v = patch["agentFeedbackEmail"] as? String {
      s.agentFeedbackEmail = AgentFeedbackBuilder.normalizeEmail(v)
    }

    // Secrets updated directly via dedicated options (never echoed back).
    if let clearPin = call.bool("clearHttpPin"), clearPin {
      s.httpPin = ""
    } else if let newPin = call.string("httpPin") {
      s.httpPin = newPin
    }
    if let newFtpPass = call.string("ftpPassword") {
      s.ftpPassword = newFtpPass
    }

    appModel.settings = s
    servicesModel.syncIdentity()
    if s.httpReadOnly != prevReadOnly || s.ftpReadOnly != prevReadOnly {
      servicesModel.setSharedReadOnly(s.httpReadOnly)
    }
    if s.nearbyDiscoverable != prevDiscoverable {
      servicesModel.setDiscoverable(s.nearbyDiscoverable)
    }
    if s.diagnosticLoggingEnabled != prevDiag {
      servicesModel.handleDiagnosticLoggingChanged(enabled: s.diagnosticLoggingEnabled)
      notifyListeners(
        "diagnosticStatsChanged",
        data: [
          "enabled": servicesModel.diagnosticLog.isEnabled,
          "totalBytes": servicesModel.diagnosticLog.totalBytes,
        ])
    }

    call.resolve(["settings": BridgeJson.unifiedSettingsDto(appModel.settings)])
  }

  private func handleExportDiagnosticLogs(_ call: CapacitorPluginCall) {
    guard let presenter = bridge?.presentingViewController() else {
      call.resolve(["ok": false])
      return
    }
    let header = servicesModel.diagnosticExportHeader()
    let diagLog = servicesModel.diagnosticLog
    Task.detached(priority: .userInitiated) {
      diagLog.flush()
      let body = diagLog.exportText(header: header)
      let fileName = VibeDiagnosticLog.makeLogFileName(appSlug: AgentFeedbackBuilder.appId)
      let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
      try? Data(body.utf8).write(to: tmp, options: .atomic)
      await MainActor.run {
        let activity = UIActivityViewController(activityItems: [tmp], applicationActivities: nil)
        if let pop = activity.popoverPresentationController {
          pop.sourceView = presenter.view
          pop.sourceRect = CGRect(
            x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
        }
        presenter.present(activity, animated: true) {
          call.resolve(["ok": true])
        }
      }
    }
  }

  private func handlePresentNativeFeedbackSheet(_ call: CapacitorPluginCall) {
    guard let presenter = bridge?.presentingViewController() else {
      call.reject("No presenting view controller", code: "UNAVAILABLE")
      return
    }
    MiniFileFeedbackSupport.installDiagnosticRedactor()
    let appInfo = AppPlugin.info()
    let version = (appInfo["version"] as? String) ?? AppPlugin.fallbackVersion
    let build = (appInfo["build"] as? String) ?? AppPlugin.fallbackBuild
    let recipient = appModel.settings.agentFeedbackEmail
    let summary = servicesModel.diagnosticSessionSummary()
    let diskLog = servicesModel.diagnosticLog
    let config = VibeAgentFeedbackConfig(
      appName: "Files",
      appSlug: AgentFeedbackBuilder.appId,
      appVersion: version,
      appBuild: build,
      stateLinesProvider: { [summary] },
      extraSectionsProvider: {
        let tail = diskLog.recentDiskTail(windowSeconds: 600)
        return tail.isEmpty
          ? []
          : [
            VibeDiagnosticExtraSection(
              title: "VERBOSE DISK LOG TAIL — last 10m", content: tail, maxBytes: 64 * 1024)
          ]
      }
    )
    let sheet = VibeAgentFeedbackSheet(
      config: config,
      initialEmail: recipient,
      onSaveEmail: { [weak appModel] email in
        appModel?.settings.agentFeedbackEmail = AgentFeedbackBuilder.normalizeEmail(email)
      }
    )
    let host = UIHostingController(rootView: sheet)
    presenter.present(host, animated: true) {
      call.resolve()
    }
  }
}
