import UIKit

/// MiniFile (`Files`) v2.0.0 iOS entry point: custom zero-CocoaPods Swift Capacitor 8 host around
/// `@minifile/ui`.
@main
final class MiniFileAppDelegate: UIResponder, UIApplicationDelegate {
  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return true
  }

  func application(
    _ application: UIApplication,
    configurationForConnecting connectingSceneSession: UISceneSession,
    options: UIScene.ConnectionOptions
  ) -> UISceneConfiguration {
    let config = UISceneConfiguration(
      name: "Default Configuration", sessionRole: connectingSceneSession.role)
    config.delegateClass = MiniFileSceneDelegate.self
    return config
  }
}
