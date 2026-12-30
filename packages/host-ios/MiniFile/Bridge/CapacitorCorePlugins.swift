import Foundation
import UIKit

/// `@capacitor/app`: info & lifecycle events (`appStateChange`, `pause`, `resume`).
@MainActor
public final class AppPlugin: CapacitorPlugin {
  public nonisolated static let appName = "Files"
  public nonisolated static let defaultBundleId = "com.minifile.explorer"
  public nonisolated static let fallbackVersion = "2.0.1"
  public nonisolated static let fallbackBuild = "20001"
  private var observers: [NSObjectProtocol] = []

  public init() { super.init(pluginId: "App") }

  public override var promiseMethods: [String] {
    ["exitApp", "getInfo", "getLaunchUrl", "getState", "minimizeApp", "toggleBackButtonHandler"]
  }

  public nonisolated static func info(bundle: Bundle = .main) -> [String: Any] {
    let rawDict = bundle.infoDictionary ?? [:]
    let sceneManifest = rawDict["UIApplicationSceneManifest"] as? [String: Any]
    let sceneConfigs = sceneManifest?["UISceneConfigurations"] as? [String: Any]
    let appScenes = sceneConfigs?["UIWindowSceneSessionRoleApplication"] as? [[String: Any]] ?? []
    let isApp = appScenes.contains {
      ($0["UISceneDelegateClassName"] as? String) == "MiniFileSceneDelegate"
    }
    let dict = isApp ? rawDict : [:]
    func value(_ key: String, _ fallback: String) -> String {
      guard let v = dict[key] as? String, !v.isEmpty, !v.hasPrefix("$(") else { return fallback }
      return v
    }
    return [
      "name": value("CFBundleDisplayName", appName),
      "id": (isApp ? bundle.bundleIdentifier : nil) ?? defaultBundleId,
      "build": value("CFBundleVersion", fallbackBuild),
      "version": value("CFBundleShortVersionString", fallbackVersion),
    ]
  }

  public override func load() {
    let center = NotificationCenter.default
    observers.append(
      center.addObserver(
        forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
      ) { [weak self] _ in
        self?.notifyListeners("appStateChange", data: ["isActive": true])
        self?.notifyListeners("resume", data: [:])
      })
    observers.append(
      center.addObserver(
        forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
      ) { [weak self] _ in
        self?.notifyListeners("appStateChange", data: ["isActive": false])
        self?.notifyListeners("pause", data: [:])
      })
  }

  deinit {
    let obs = observers
    for o in obs { NotificationCenter.default.removeObserver(o) }
  }

  public override func handle(_ call: CapacitorPluginCall) {
    switch call.methodName {
    case "getInfo":
      call.resolve(AppPlugin.info())
    case "getState":
      call.resolve(["isActive": UIApplication.shared.applicationState == .active])
    case "getLaunchUrl":
      call.resolve([:])
    case "minimizeApp", "exitApp", "toggleBackButtonHandler":
      call.resolve()
    default:
      call.unimplemented()
    }
  }
}
