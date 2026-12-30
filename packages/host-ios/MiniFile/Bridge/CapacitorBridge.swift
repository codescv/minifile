import Foundation
import UIKit
import WebKit

/// Structured Capacitor bridge error carrying machine-readable `code` and optional structured
/// `data` (surfaced in JS as `err.code` and `err.data`, matching Android Capacitor 8).
public struct CapacitorPluginError: Error, LocalizedError, @unchecked Sendable {
  public let message: String
  public let code: String
  public let data: [String: Any]?

  public init(_ message: String, code: String = "INTERNAL_ERROR", data: [String: Any]? = nil) {
    self.message = message
    self.code = code
    self.data = data
  }

  public var errorDescription: String? { message }
}

/// Wraps a non-`Sendable` reference for hopping between queues (main-thread use only).
final class UncheckedBox<T>: @unchecked Sendable {
  let value: T
  init(_ value: T) { self.value = value }
}

/// Runs `body` on the main actor (synchronously when already on the main thread).
func onMain(_ body: @escaping @MainActor () -> Void) {
  if Thread.isMainThread {
    MainActor.assumeIsolated(body)
  } else {
    DispatchQueue.main.async { body() }
  }
}

/// One JS -> native plugin invocation. `resolve` / `reject` may be called from any thread.
public final class CapacitorPluginCall: @unchecked Sendable {
  public let callbackId: String
  public let pluginId: String
  public let methodName: String
  public let options: [String: Any]
  weak var bridge: CapacitorBridge?
  private let lock = NSLock()
  private var completed = false

  init(message: CapacitorCallMessage, bridge: CapacitorBridge?) {
    self.callbackId = message.callbackId
    self.pluginId = message.pluginId
    self.methodName = message.methodName
    self.options = message.options
    self.bridge = bridge
  }

  public func string(_ key: String) -> String? { options[key] as? String }
  public func bool(_ key: String) -> Bool? {
    if let b = options[key] as? Bool { return b }
    if let n = options[key] as? NSNumber { return n.boolValue }
    return nil
  }
  public func double(_ key: String) -> Double? { (options[key] as? NSNumber)?.doubleValue }
  public func int(_ key: String) -> Int? { (options[key] as? NSNumber)?.intValue }
  public func int64(_ key: String) -> Int64? { (options[key] as? NSNumber)?.int64Value }
  public func object(_ key: String) -> [String: Any]? { options[key] as? [String: Any] }
  public func array(_ key: String) -> [Any]? { options[key] as? [Any] }
  public func stringArray(_ key: String) -> [String]? { options[key] as? [String] }

  private func markCompleted() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if completed { return false }
    completed = true
    return true
  }

  public func resolve(_ data: [String: Any] = [:]) {
    guard markCompleted() else { return }
    let box = UncheckedBox(data)
    onMain { [self] in
      bridge?.sendResult(
        callbackId: callbackId, pluginId: pluginId, methodName: methodName, success: true,
        payload: box.value, save: false)
    }
  }

  /// Rejects the call with `message`, optional `code`, and optional structured `data`
  /// (`err.data` in JS, matching Android `PluginCall.reject(msg, code, null, jsData)`).
  public func reject(_ message: String, code: String? = nil, data: [String: Any]? = nil) {
    guard markCompleted() else { return }
    var error: [String: Any] = ["message": message]
    if let code { error["code"] = code }
    if let data { error["data"] = data }
    let box = UncheckedBox(error)
    onMain { [self] in
      bridge?.sendResult(
        callbackId: callbackId, pluginId: pluginId, methodName: methodName, success: false,
        payload: box.value, save: false)
    }
  }

  public func reject(_ error: Error) {
    if let pluginError = error as? CapacitorPluginError {
      reject(pluginError.message, code: pluginError.code, data: pluginError.data)
    } else {
      let mapped = BridgeErrorMapper.map(error)
      reject(mapped.message, code: mapped.code, data: mapped.data)
    }
  }

  public func unimplemented() {
    reject("\"\(pluginId).\(methodName)()\" is not implemented on ios", code: "UNIMPLEMENTED")
  }

  public func runAsync(
    on queue: DispatchQueue = .global(qos: .userInitiated),
    _ work: @escaping @Sendable () throws -> [String: Any]
  ) {
    queue.async { [self] in
      do { resolve(try work()) } catch { reject(error) }
    }
  }

  public func runTask(
    priority: TaskPriority = .userInitiated,
    _ work: @escaping @Sendable () async throws -> [String: Any]
  ) {
    Task.detached(priority: priority) { [self] in
      do {
        let out = try await work()
        resolve(out)
      } catch {
        reject(error)
      }
    }
  }
}

/// Base class for native plugins: listener bookkeeping + method dispatch.
@MainActor
open class CapacitorPlugin: NSObject {
  public let pluginId: String
  public weak var bridge: CapacitorBridge?
  public private(set) var listeners: [String: [String]] = [:]

  public init(pluginId: String) {
    self.pluginId = pluginId
    super.init()
  }

  open var promiseMethods: [String] { [] }

  public var header: CapacitorPluginHeader {
    CapacitorPluginHeader(name: pluginId, promiseMethods: promiseMethods)
  }

  open func load() {}

  final func dispatch(_ call: CapacitorPluginCall) {
    switch call.methodName {
    case "addListener":
      guard let event = call.string("eventName"), call.callbackId != "-1" else { return }
      listeners[event, default: []].append(call.callbackId)
      listenerAdded(event)
    case "removeListener":
      let target = call.string("callbackId")
      if let event = call.string("eventName") {
        listeners[event]?.removeAll { $0 == target }
      } else {
        for key in listeners.keys { listeners[key]?.removeAll { $0 == target } }
      }
    case "removeAllListeners":
      listeners.removeAll()
      call.resolve()
    case "checkPermissions", "requestPermissions":
      call.resolve(permissions())
    default:
      handle(call)
    }
  }

  open func listenerAdded(_ eventName: String) {}

  public func clearListeners() {
    listeners.removeAll()
  }

  open func permissions() -> [String: Any] { [:] }

  open func handle(_ call: CapacitorPluginCall) {
    call.unimplemented()
  }

  public func hasListeners(_ eventName: String) -> Bool {
    !(listeners[eventName] ?? []).isEmpty
  }

  nonisolated public func notifyListeners(_ eventName: String, data: [String: Any]) {
    let box = UncheckedBox(data)
    onMain { [weak self] in
      guard let self, let bridge = self.bridge else { return }
      for callbackId in self.listeners[eventName] ?? [] {
        bridge.sendResult(
          callbackId: callbackId, pluginId: self.pluginId, methodName: "addListener", success: true,
          payload: box.value, save: true, eventName: eventName)
      }
    }
  }
}

/// Swallows `console.*` mirroring from `native-bridge.js` (redacted in DEBUG builds).
@MainActor
final class ConsolePlugin: CapacitorPlugin {
  init() { super.init(pluginId: "Console") }
  override var promiseMethods: [String] { ["log"] }
  override func handle(_ call: CapacitorPluginCall) {
    #if DEBUG
      if call.methodName == "log" {
        let msg = DiagnosticLogRedactor.redact(
          VibeLogRedactor.redact(call.string("message") ?? ""))
        print("[minifile:web:\(call.string("level") ?? "log")] \(msg)")
      }
    #endif
    if call.callbackId != "-1" { call.resolve() }
  }
}

/// Custom zero-CocoaPods Capacitor 8 iOS bridge. Strictly enforces `capacitor://localhost` main-frame
/// origin and NEVER logs payloads of `sensitiveMethods` or `sensitiveEvents`.
@MainActor
public final class CapacitorBridge: NSObject {
  public static let uiLocaleDefaultsKey = "minifile.uiLocale"
  public private(set) var plugins: [String: CapacitorPlugin] = [:]
  private var order: [String] = []
  public weak var webView: WKWebView?
  public weak var viewController: UIViewController?
  public let assets: CapacitorWebAssetResolver
  public var uiLocaleSetting: String? {
    didSet {
      if let val = uiLocaleSetting {
        UserDefaults.standard.set(val, forKey: CapacitorBridge.uiLocaleDefaultsKey)
      } else {
        UserDefaults.standard.removeObject(forKey: CapacitorBridge.uiLocaleDefaultsKey)
      }
    }
  }
  public var evaluateJavaScript: ((String) -> Void)?
  public var openExternalURL: (URL) -> Void = { url in UIApplication.shared.open(url) }
  /// Optional diagnostic hook for testing bridge non-logging redaction invariants.
  public var bridgeTraceLogger: ((String) -> Void)?

  /// §5.2 Methods whose arguments and results MUST NEVER be logged by the bridge layer.
  public nonisolated static let sensitiveMethods: Set<String> = [
    "saveFtpServer",
    "testFtpConnection",
    "gdriveStartBrowserSignIn",
    "gdriveSubmitPastedToken",
    "icloudStartSignIn",
    "icloudSubmit2FA",
    "updateSettings",
    "saveIosHotspotCredentials",
    "startHotspotDirect",
    "getTransferSnapshot",
    "handleQrPayload",
    "scanQrCode",
    "addPeerByAddress",
    "readTextFile",
    "saveTextFile",
    "saveTextFileAs",
    "sendAndroidFeedbackEmail",
    "revealLocalFtpPassword",
    "revealHotspotPassword",
  ]

  /// §5.2 Events whose payloads MUST NEVER be logged by the bridge layer.
  public nonisolated static let sensitiveEvents: Set<String> = [
    "hotspotStateChanged",
    "joinStateChanged",
    "bleLinkUiChanged",
    "gdriveSignInState",
    "icloudSignInState",
  ]

  public init(assets: CapacitorWebAssetResolver) {
    self.assets = assets
    self.uiLocaleSetting = UserDefaults.standard.string(forKey: CapacitorBridge.uiLocaleDefaultsKey)
    super.init()
    register(ConsolePlugin())
  }

  nonisolated public static func isTrustedOrigin(
    isMainFrame: Bool,
    scheme: String,
    host: String
  ) -> Bool {
    isMainFrame
      && scheme.lowercased() == CapacitorServer.scheme
      && host.lowercased() == CapacitorServer.host
  }

  nonisolated public static func formatTraceLine(
    direction: String,
    pluginId: String,
    methodName: String,
    eventName: String? = nil,
    payloadSummary: String? = nil
  ) -> String {
    if let eventName, sensitiveEvents.contains(eventName) {
      return "[\(direction)] \(pluginId).event(\(eventName)) <redacted>"
    }
    if sensitiveMethods.contains(methodName) {
      return "[\(direction)] \(pluginId).\(methodName) <redacted>"
    }
    if let payloadSummary, !payloadSummary.isEmpty {
      return "[\(direction)] \(pluginId).\(methodName) \(DiagnosticLogRedactor.redact(payloadSummary))"
    }
    return "[\(direction)] \(pluginId).\(methodName)"
  }

  nonisolated public static func resolveAlertLocale(
    setting: String?, preferredLanguages: [String] = Locale.preferredLanguages
  ) -> String {
    let trimmed = (setting ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if trimmed == "zh" || trimmed.hasPrefix("zh-") || trimmed.hasPrefix("zh_") { return "zh-CN" }
    if trimmed == "ja" || trimmed.hasPrefix("ja-") || trimmed.hasPrefix("ja_") { return "ja" }
    if trimmed == "en" || trimmed.hasPrefix("en-") || trimmed.hasPrefix("en_") { return "en" }
    let sys = (preferredLanguages.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    if sys == "zh" || sys.hasPrefix("zh-") || sys.hasPrefix("zh_") { return "zh-CN" }
    if sys == "ja" || sys.hasPrefix("ja-") || sys.hasPrefix("ja_") { return "ja" }
    return "en"
  }

  nonisolated public static func alertButtonTitles(forLocale locale: String) -> (
    cancel: String, ok: String
  ) {
    switch resolveAlertLocale(setting: locale, preferredLanguages: []) {
    case "zh-CN": return ("取消", "确定")
    case "ja": return ("キャンセル", "OK")
    default: return ("Cancel", "OK")
    }
  }

  public func activeAlertButtonTitles() -> (cancel: String, ok: String) {
    let resolved = CapacitorBridge.resolveAlertLocale(setting: uiLocaleSetting)
    return CapacitorBridge.alertButtonTitles(forLocale: resolved)
  }

  public func register(_ plugin: CapacitorPlugin) {
    if plugins[plugin.pluginId] == nil { order.append(plugin.pluginId) }
    plugins[plugin.pluginId] = plugin
    plugin.bridge = self
    plugin.load()
  }

  public func plugin<T: CapacitorPlugin>(_ type: T.Type) -> T? {
    plugins.values.first { $0 is T } as? T
  }

  public var pluginHeaders: [CapacitorPluginHeader] {
    order.filter { $0 != "Console" }.compactMap { plugins[$0]?.header }
  }

  public func nativeBridgeSource() -> String {
    guard let url = assets.nativeBridgeURL(), let js = try? String(contentsOf: url, encoding: .utf8)
    else {
      return "console.error('[minifile] native-bridge.js missing from the app bundle');"
    }
    return js
  }

  public func userScriptSource() -> String {
    CapacitorBridgeScript.userScript(
      nativeBridgeJS: nativeBridgeSource(), headers: pluginHeaders)
  }

  /// Fresh `WKWebViewConfiguration` with `capacitor://` scheme handler, inline media playback,
  /// and document-start Capacitor bridge script.
  public func makeConfiguration(schemeHandler: CapacitorSchemeHandler) -> WKWebViewConfiguration {
    let config = WKWebViewConfiguration()
    config.allowsInlineMediaPlayback = true
    config.mediaTypesRequiringUserActionForPlayback = []
    config.allowsAirPlayForMediaPlayback = true
    config.allowsPictureInPictureMediaPlayback = true
    config.suppressesIncrementalRendering = false
    config.websiteDataStore = .default()
    config.preferences.javaScriptCanOpenWindowsAutomatically = true
    config.defaultWebpagePreferences.allowsContentJavaScript = true
    config.setURLSchemeHandler(schemeHandler, forURLScheme: CapacitorServer.scheme)
    let controller = WKUserContentController()
    controller.add(WeakScriptMessageHandler(self), name: "bridge")
    controller.addUserScript(
      WKUserScript(
        source: userScriptSource(), injectionTime: .atDocumentStart, forMainFrameOnly: true))
    config.userContentController = controller
    return config
  }

  public func dispatch(_ message: CapacitorCallMessage) {
    if let logger = bridgeTraceLogger {
      logger(
        Self.formatTraceLine(
          direction: "CALL",
          pluginId: message.pluginId,
          methodName: message.methodName))
    }
    let call = CapacitorPluginCall(message: message, bridge: self)
    guard let plugin = plugins[message.pluginId] else {
      if message.callbackId != "-1" {
        call.reject(
          "\"\(message.pluginId)\" plugin is not implemented on ios", code: "UNIMPLEMENTED")
      }
      return
    }
    plugin.dispatch(call)
  }

  public func clearAllPluginListeners() {
    for plugin in plugins.values { plugin.clearListeners() }
  }

  func sendResult(
    callbackId: String,
    pluginId: String,
    methodName: String,
    success: Bool,
    payload: [String: Any],
    save: Bool,
    eventName: String? = nil
  ) {
    guard callbackId != "-1" else { return }
    if let logger = bridgeTraceLogger {
      logger(
        Self.formatTraceLine(
          direction: save ? "EVENT" : (success ? "RESOLVE" : "REJECT"),
          pluginId: pluginId,
          methodName: methodName,
          eventName: eventName))
    }
    var result: [String: Any] = [
      "callbackId": callbackId,
      "pluginId": pluginId,
      "methodName": methodName,
      "success": success,
      "save": save,
    ]
    result[success ? "data" : "error"] = payload
    evaluate(CapacitorBridgeScript.fromNativeJS(result))
  }

  public func evaluate(_ js: String) {
    if let evaluateJavaScript {
      evaluateJavaScript(js)
    } else {
      webView?.evaluateJavaScript(js, completionHandler: nil)
    }
  }

  public func presentingViewController() -> UIViewController? {
    var top = viewController ?? webView?.window?.rootViewController
    while let presented = top?.presentedViewController, !presented.isBeingDismissed {
      top = presented
    }
    return top
  }
}

final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
  weak var bridge: CapacitorBridge?
  init(_ bridge: CapacitorBridge) { self.bridge = bridge }

  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    let msgBox = UncheckedBox(message)
    let body = UncheckedBox(message.body)
    MainActor.assumeIsolated {
      let frameInfo = msgBox.value.frameInfo
      let origin = frameInfo.securityOrigin
      guard
        CapacitorBridge.isTrustedOrigin(
          isMainFrame: frameInfo.isMainFrame,
          scheme: origin.`protocol`,
          host: origin.host)
      else {
        return
      }
      guard let bridge else { return }
      if let call = CapacitorCallMessage(body: body.value) {
        bridge.dispatch(call)
      } else if let dict = body.value as? [String: Any], (dict["type"] as? String) == "js.error" {
        #if DEBUG
          let errText = DiagnosticLogRedactor.redact(
            VibeLogRedactor.redact("\(dict["error"] ?? "")"))
          print("[minifile:web:error] \(errText)")
        #endif
      }
    }
  }
}

extension CapacitorBridge: WKUIDelegate {
  public func webView(
    _ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
    defaultText: String?,
    initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void
  ) {
    if let answer = CapacitorBridgeScript.promptResponse(for: prompt) {
      completionHandler(answer)
      return
    }
    guard let presenter = presentingViewController() else {
      completionHandler(defaultText)
      return
    }
    let titles = activeAlertButtonTitles()
    let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
    alert.addTextField { $0.text = defaultText }
    alert.addAction(
      UIAlertAction(title: titles.cancel, style: .cancel) { _ in completionHandler(nil) })
    alert.addAction(
      UIAlertAction(title: titles.ok, style: .default) { [weak alert] _ in
        completionHandler(alert?.textFields?.first?.text ?? "")
      })
    presenter.present(alert, animated: true)
  }

  public func webView(
    _ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor () -> Void
  ) {
    guard let presenter = presentingViewController() else {
      completionHandler()
      return
    }
    let titles = activeAlertButtonTitles()
    let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: titles.ok, style: .default) { _ in completionHandler() })
    presenter.present(alert, animated: true)
  }

  public func webView(
    _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor (Bool) -> Void
  ) {
    guard let presenter = presentingViewController() else {
      completionHandler(false)
      return
    }
    let titles = activeAlertButtonTitles()
    let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
    alert.addAction(
      UIAlertAction(title: titles.cancel, style: .cancel) { _ in completionHandler(false) })
    alert.addAction(
      UIAlertAction(title: titles.ok, style: .default) { _ in completionHandler(true) })
    presenter.present(alert, animated: true)
  }

  public func webView(
    _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    if let url = navigationAction.request.url, url.scheme?.lowercased() != CapacitorServer.scheme {
      openExternalURL(url)
    }
    return nil
  }
}

extension CapacitorBridge: WKNavigationDelegate {
  public func webView(
    _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
  ) {
    guard let url = navigationAction.request.url else {
      decisionHandler(.allow)
      return
    }
    let scheme = url.scheme?.lowercased() ?? ""
    let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
    if scheme == CapacitorServer.scheme || scheme == "about" || scheme == "blob" || scheme == "data"
    {
      decisionHandler(.allow)
      return
    }
    if isMainFrame || !(scheme == "http" || scheme == "https") {
      openExternalURL(url)
      decisionHandler(.cancel)
      return
    }
    decisionHandler(.allow)
  }

  public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    clearAllPluginListeners()
    webView.reload()
  }

  public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    (viewController as? MiniFileWebViewController)?.syncSafeArea(force: true)
  }
}
