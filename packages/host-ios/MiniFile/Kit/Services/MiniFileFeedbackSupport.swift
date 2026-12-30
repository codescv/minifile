import Foundation
import UniformTypeIdentifiers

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
