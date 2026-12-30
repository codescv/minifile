import AVFoundation
import Foundation
import UIKit
import WebKit

/// Full-screen `WKWebView` hosting `@minifile/ui` on the zero-CocoaPods Capacitor 8 iOS bridge.
@MainActor
public final class MiniFileWebViewController: UIViewController {
  public let appModel: AppModel
  public let servicesModel: ServicesModel
  public let hotspotJoinController: HotspotJoinController
  public let streamToken: MiniFileStreamToken
  public let streamResolver: MiniFileStreamResolver
  public let bridge: CapacitorBridge
  public let schemeHandler: CapacitorSchemeHandler
  public let bundledAssets: CapacitorWebAssetResolver
  public let otaManager: VibeOtaManager
  public let otaLaunch: VibeOtaLaunchDecision
  public let otaWatchdog: VibeOtaWatchdog
  public let vfsPlugin: MiniFileVfsPlugin
  public let galleryPlugin: MiniFileGalleryPlugin
  public let transferPlugin: MiniFileTransferPlugin
  public let systemPlugin: MiniFileSystemPlugin
  public let otaPlugin: MiniFileOtaPlugin
  public private(set) var webView: WKWebView!

  private var statusBarDark = true
  private var lastInsets: UIEdgeInsets?

  public init(
    bundles: [Bundle]? = nil,
    otaManager: VibeOtaManager? = nil,
    appModel: AppModel? = nil,
    servicesModel: ServicesModel? = nil
  ) {
    var searchBundles = bundles ?? [Bundle.main, Bundle(for: CapacitorBridge.self)]
    if searchBundles.isEmpty { searchBundles = [Bundle.main] }
    let bundled = CapacitorWebAssetResolver(bundles: searchBundles)

    let resolvedAppModel = appModel ?? AppModel()
    let resolvedServices = servicesModel ?? ServicesModel()
    resolvedServices.attach(resolvedAppModel)

    let joinController = HotspotJoinController()
    joinController.attach(model: resolvedAppModel, services: resolvedServices)

    let tokenMinter = MiniFileStreamToken()
    let resolver = MiniFileStreamResolver(
      appModel: resolvedAppModel,
      tokens: tokenMinter,
      localDocumentsURL: resolvedAppModel.localFS.rootURL)

    let resolvedOtaManager = otaManager ?? MiniFileOtaConfig.makeManager()
    let launchDecision = resolvedOtaManager.prepareLaunch()
    let schemeAssets: CapacitorWebAssetResolver =
      launchDecision.otaDirectory.map {
        CapacitorWebAssetResolver(roots: [$0], flatFallbackBundles: [])
      } ?? bundled

    self.appModel = resolvedAppModel
    self.servicesModel = resolvedServices
    self.hotspotJoinController = joinController
    self.streamToken = tokenMinter
    self.streamResolver = resolver
    self.bundledAssets = bundled
    self.otaManager = resolvedOtaManager
    self.otaLaunch = launchDecision
    self.otaWatchdog = VibeOtaWatchdog(
      needsConfirmation: launchDecision.needsConfirmation,
      timeoutSeconds: resolvedOtaManager.config.watchdogTimeoutSeconds)
    self.bridge = CapacitorBridge(assets: bundled)
    self.schemeHandler = CapacitorSchemeHandler(assets: schemeAssets, streamResolver: resolver)

    self.vfsPlugin = MiniFileVfsPlugin(appModel: resolvedAppModel, streamResolver: resolver)
    self.galleryPlugin = MiniFileGalleryPlugin(appModel: resolvedAppModel, streamResolver: resolver)
    self.transferPlugin = MiniFileTransferPlugin(
      appModel: resolvedAppModel,
      servicesModel: resolvedServices,
      hotspotJoinController: joinController)
    self.systemPlugin = MiniFileSystemPlugin(
      appModel: resolvedAppModel, servicesModel: resolvedServices)
    self.otaPlugin = MiniFileOtaPlugin(manager: resolvedOtaManager)

    super.init(nibName: nil, bundle: nil)

    self.systemPlugin.hostController = self
    self.otaPlugin.onDisarmWatchdog = { [weak self] in
      self?.otaWatchdog.disarm()
    }
    self.otaPlugin.onAppReady = { [weak self] in
      guard resolvedOtaManager.tryClaimPassiveSyncWindow() else { return }
      Task.detached(priority: .utility) {
        let syncResult = await resolvedOtaManager.sync()
        await MainActor.run { [weak self] in
          self?.otaPlugin.recordPassiveSyncResult(syncResult)
        }
      }
    }
    self.otaWatchdog.bindRollback(manager: resolvedOtaManager) { [weak self] rb in
      self?.applyOtaRollback(rb)
    }

    // Register AppPlugin + all 5 MiniFile Capacitor plugins.
    bridge.register(AppPlugin())
    bridge.register(vfsPlugin)
    bridge.register(galleryPlugin)
    bridge.register(transferPlugin)
    bridge.register(systemPlugin)
    bridge.register(otaPlugin)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  private func applyOtaRollback(_ rb: VibeOtaRollbackResult) {
    bridge.clearAllPluginListeners()
    schemeHandler.assets =
      rb.targetDirectory.map {
        CapacitorWebAssetResolver(roots: [$0], flatFallbackBundles: [])
      } ?? bundledAssets
    if let url = URL(string: CapacitorServer.serverURL + "/") {
      webView?.load(VibeOtaHostHelpers.makeNoCacheReloadRequest(url: url))
    }
  }

  public override func loadView() {
    let config = bridge.makeConfiguration(schemeHandler: schemeHandler)
    let webView = WKWebView(frame: UIScreen.main.bounds, configuration: config)
    let charcoal = UIColor(red: 0x1E / 255.0, green: 0x1F / 255.0, blue: 0x24 / 255.0, alpha: 1.0)
    webView.isOpaque = true
    webView.backgroundColor = charcoal
    webView.scrollView.backgroundColor = charcoal
    webView.scrollView.contentInsetAdjustmentBehavior = .never
    webView.scrollView.bounces = false
    webView.scrollView.alwaysBounceVertical = false
    webView.allowsBackForwardNavigationGestures = false
    webView.allowsLinkPreview = false
    #if DEBUG
      if #available(iOS 16.4, *) { webView.isInspectable = true }
    #endif
    webView.uiDelegate = bridge
    webView.navigationDelegate = bridge
    bridge.webView = webView
    bridge.viewController = self
    self.webView = webView
    view = webView
  }

  public override func viewDidLoad() {
    super.viewDidLoad()
    // P1-9: Enable playback audio session for background <video>/<audio> (UIBackgroundModes: audio).
    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
    try? AVAudioSession.sharedInstance().setActive(true, options: [])

    otaWatchdog.armIfNeeded()
    webView.load(URLRequest(url: URL(string: CapacitorServer.serverURL + "/")!))
  }

  public override func viewSafeAreaInsetsDidChange() {
    super.viewSafeAreaInsetsDidChange()
    syncSafeArea()
  }

  public override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    syncSafeArea()
  }

  public override func viewWillTransition(
    to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator
  ) {
    super.viewWillTransition(to: size, with: coordinator)
    coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.syncSafeArea() }
  }

  public var hardwareSafeAreaInsets: UIEdgeInsets {
    guard let webView else { return .zero }
    let raw = webView.window?.safeAreaInsets ?? webView.safeAreaInsets
    let c = CapacitorBridgeScript.clampedSafeArea(
      top: Double(raw.top), right: Double(raw.right), bottom: Double(raw.bottom),
      left: Double(raw.left))
    return UIEdgeInsets(
      top: CGFloat(c.top), left: CGFloat(c.left), bottom: CGFloat(c.bottom),
      right: CGFloat(c.right))
  }

  public func syncSafeArea(force: Bool = false) {
    guard isViewLoaded, let webView else { return }
    let insets = hardwareSafeAreaInsets
    if !force, insets == lastInsets, !webView.isLoading { return }
    lastInsets = insets
    webView.evaluateJavaScript(
      CapacitorBridgeScript.safeAreaJS(
        top: Double(insets.top), right: Double(insets.right), bottom: Double(insets.bottom),
        left: Double(insets.left)),
      completionHandler: nil)
  }

  // MARK: - Scene Lifecycle & External URLs

  public func handleDidBecomeActive() {
    syncSafeArea(force: true)
    otaWatchdog.armIfNeeded()
    PhotoLibrarySource.shared.refreshAuthorizationStatus()
    servicesModel.setForegroundPresence(true)
    servicesModel.handleAppBecameActive()
    servicesModel.handleScenePhaseChange(.active)
    hotspotJoinController.handleAppBecameActive()
  }

  public func handleWillResignActive() {
    otaWatchdog.pause()
    servicesModel.handleScenePhaseChange(.inactive)
  }

  public func handleDidEnterBackground() {
    otaWatchdog.pause()
    servicesModel.setForegroundPresence(false)
    servicesModel.handleScenePhaseChange(.background)
    hotspotJoinController.handleDidEnterBackground()
  }

  public func handleIncomingFileURL(_ url: URL) {
    if appModel.enqueueIncomingURL(url) {
      vfsPlugin.emitIncomingShareState()
    }
  }

  public func handleDeepLinkURL(_ url: URL) {
    let raw = url.absoluteString
    guard let payload = QrPayloads.parse(raw) else { return }
    servicesModel.handleScannedQr(payload)
    transferPlugin.notifyListeners(
      "deepLinkTransferTab",
      data: ["qrHandled": true, "message": L10n.tr(.hotspotJoinTitle)])
    systemPlugin.emitOpenTabIntent(openTab: "TRANSFER")
  }

  // MARK: - Status Bar Theme

  public override var preferredStatusBarStyle: UIStatusBarStyle {
    statusBarDark ? .lightContent : .darkContent
  }

  public func setStatusBarDarkTheme(_ dark: Bool) {
    statusBarDark = dark
    setNeedsStatusBarAppearanceUpdate()
  }
}
