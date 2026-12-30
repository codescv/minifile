import UIKit

/// Window scene delegate for MiniFile (`Files`), adopting the `UIScene` lifecycle for iOS 17+ and
/// routing incoming `file://` shares and `minifile://` QR deep links into the Capacitor WebView.
@MainActor
@objc(MiniFileSceneDelegate)
final class MiniFileSceneDelegate: UIResponder, UIWindowSceneDelegate {
  var window: UIWindow?
  private var controller: MiniFileWebViewController?

  func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    guard let windowScene = scene as? UIWindowScene else { return }
    MiniFileFeedbackSupport.installDiagnosticRedactor()
    VibeDiagnosticLog.shared.installCrashHandler(storageSubdir: "MiniFile")
    let appInfo = AppPlugin.info()
    let version = (appInfo["version"] as? String) ?? AppPlugin.fallbackVersion
    let build = (appInfo["build"] as? String) ?? AppPlugin.fallbackBuild
    VibeDiagnosticLog.shared.log("APP", "Scene willConnect v\(version) (\(build))")

    let controller = MiniFileWebViewController()
    self.controller = controller
    let window = UIWindow(windowScene: windowScene)
    window.backgroundColor = UIColor(
      red: 0x1E / 255.0, green: 0x1F / 255.0, blue: 0x24 / 255.0, alpha: 1.0)
    window.rootViewController = controller
    window.makeKeyAndVisible()
    self.window = window

    if !connectionOptions.urlContexts.isEmpty {
      handleURLContexts(connectionOptions.urlContexts)
    }
  }

  func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    handleURLContexts(URLContexts)
  }

  func sceneDidBecomeActive(_ scene: UIScene) {
    controller?.handleDidBecomeActive()
  }

  func sceneWillResignActive(_ scene: UIScene) {
    controller?.handleWillResignActive()
  }

  func sceneDidEnterBackground(_ scene: UIScene) {
    controller?.handleDidEnterBackground()
  }

  private func handleURLContexts(_ contexts: Set<UIOpenURLContext>) {
    for ctx in contexts {
      let url = ctx.url
      if url.isFileURL {
        controller?.handleIncomingFileURL(url)
      } else if url.scheme?.lowercased() == "minifile" {
        controller?.handleDeepLinkURL(url)
      }
    }
  }
}
