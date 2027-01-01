import Foundation

/// MiniFile OTA configuration matching `packages/platform/src/ota-pubkey.ts` and
/// `packages/host-android/ota-config.json`.
public enum MiniFileOtaConfig {
  public static let appId = "com.minifile.explorer"
  public static let nativeBridgeVersion = 2
  public static let manifestUrl =
    "https://github.com/codescv/minifile/releases/download/ota-latest/ota-manifest.json"
  public static let publicKeySpkiBase64 =
    "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEYu1wiEZPbNe+dub+DxAuBG1myCLOPOj8F17Chg7hDaKtn5ec7tWNAsyNBVC7H119/+j9dDI1BRRWYfGTMyUXfQ=="
  public static let allowedBundleHosts: [String] = VibeOtaHostHelpers.defaultGitHubReleaseHosts

  public static func defaultOtaRoot(dataRoot: URL? = nil) -> URL {
    VibeOtaHostHelpers.defaultOtaRoot(dataRoot: dataRoot)
  }

  @MainActor
  public static func makeManager(
    bundledVersion: String? = nil,
    otaRoot: URL? = nil,
    http: VibeOtaHttpClient = URLSessionVibeOtaHttpClient()
  ) -> VibeOtaManager {
    let resolvedBundled =
      bundledVersion
      ?? VibeOtaHostHelpers.resolveBundledWebVersion(
        fallback: (AppPlugin.info()["version"] as? String) ?? AppPlugin.fallbackVersion)
    let cfg = VibeOtaConfig(
      appId: appId,
      bundledWebVersion: resolvedBundled,
      nativeBridgeVersion: nativeBridgeVersion,
      manifestUrl: manifestUrl,
      publicKeySpkiBase64: publicKeySpkiBase64,
      allowedBundleHosts: allowedBundleHosts,
      otaRootDir: otaRoot ?? defaultOtaRoot()
    )
    return VibeOtaManager(
      config: cfg,
      http: http,
      logger: { msg in VibeDiagnosticLog.shared.log("OTA", DiagnosticLogRedactor.redact(msg)) }
    )
  }
}

/// `MiniFileOta`: Passive-only ECDSA P-256 signed Web OTA Capacitor plugin bridged to `VibeOtaKit`.
///
/// SECURITY / APP STORE POLICY:
/// Exposes ONLY `getStatus`, `confirmBootHealthy`, `applyPendingUpdate`, and `resetToBundled` —
/// structurally forbidding any manual update check trigger on iOS.
@MainActor
public final class MiniFileOtaPlugin: CapacitorPlugin {
  public let manager: VibeOtaManager
  public var onAppReady: (() -> Void)?
  public var onDisarmWatchdog: (() -> Void)?
  private var lastError: String?

  public init(manager: VibeOtaManager) {
    self.manager = manager
    super.init(pluginId: "MiniFileOta")
  }

  public override var promiseMethods: [String] {
    [
      "getStatus",
      "confirmBootHealthy",
      "applyPendingUpdate",
      "resetToBundled",
    ]
  }

  public func statusPayload() -> [String: Any] {
    let status = manager.getStatus()
    let state: String
    if status.pendingVersion != nil {
      state = "pending-restart"
    } else if status.isOtaActive {
      state = "active-ota"
    } else {
      state = "bundled"
    }
    return [
      "bundledVersion": status.bundledVersion,
      "activeWebVersion": status.activeVersion,
      "pendingWebVersion": status.pendingVersion ?? NSNull(),
      "nativeBridgeVersion": status.nativeBridgeVersion,
      "state": state,
      "lastError": lastError ?? NSNull(),
    ]
  }

  public func recordPassiveSyncResult(_ result: VibeOtaSyncResult) {
    lastError = result.error
  }

  public override func handle(_ call: CapacitorPluginCall) {
    switch call.methodName {
    case "getStatus":
      call.resolve(statusPayload())

    case "applyPendingUpdate":
      // Staged iOS OTA bundles take effect on the next cold launch (not hot-applied in-process).
      let hasPending = manager.getStatus().pendingVersion != nil
      call.resolve(["applied": false, "pendingOnNextLaunch": hasPending])

    case "confirmBootHealthy":
      _ = manager.notifyAppReady()
      onDisarmWatchdog?()
      onAppReady?()
      call.resolve()

    case "resetToBundled":
      manager.resetToBundled()
      lastError = nil
      onDisarmWatchdog?()
      call.resolve()

    default:
      call.unimplemented()
    }
  }
}
