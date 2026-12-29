import SwiftUI

@main
struct MiniFileMain: App {
  @StateObject private var model = AppModel()

  init() {
    MiniFileFeedbackSupport.installDiagnosticRedactor()
    VibeDiagnosticLog.shared.installCrashHandler(storageSubdir: "MiniFile")
    let ver =
      Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.3.5"
    let build =
      Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "10306"
    VibeDiagnosticLog.shared.log("APP", "launch version=\(ver) build=\(build)")
  }

  var body: some Scene {
    WindowGroup {
      RootView()
        .environmentObject(model)
    }
  }
}
