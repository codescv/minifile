import Foundation
import SwiftUI
import UIKit

/// Minimalist iOS **Hotspot Direct** sheet (Spec §4.7):
/// - `Wi-Fi QR` (default): a camera-scannable `WIFI:T:WPA;S:<ssid>;P:<pass>;;` for this iPhone's
///   Personal Hotspot. iOS hides the hotspot password from apps, so the user saves it once
///   (Keychain only); Android / iPhone Camera then joins in one tap.
/// - `Files QR` (`minifile://peer?...`) and `Browser` (`http://172.20.10.1:<port>/`) once joined.
/// - Polls `bridge100` (`172.20.10.1`) every 2 s, keeps the HTTP receiver up, and lists
///   `Joined Devices` (Android auto-announces after joining) with a `Send…` button.
public struct HotspotDirectView: View {
  @ObservedObject private var l10n = L10nStore.shared
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase

  public let deviceId: String
  public let deviceName: String
  public let httpPort: UInt16
  public let httpRunning: Bool
  public let joinedPeers: [PeerInfo]
  public let credentials: PersonalHotspotCredentials
  public let onEnsureHttpStarted: @MainActor () -> Void
  public let onOpenQrScanner: @MainActor () -> Void
  public let onRefresh: @MainActor () -> Void
  public let onPresentedChanged: @MainActor (Bool) -> Void
  public let onSendToPeer: (@MainActor (PeerInfo) -> Void)?

  public enum QrMode: String, CaseIterable, Sendable {
    case wifiQr = "Wi-Fi QR"
    case filesQr = "Files QR"
    case browser = "Browser"

    public var localizedTitle: String {
      switch self {
      case .wifiQr: return L10n.tr(.hotspotQrWifi)
      case .filesQr: return L10n.tr(.hotspotQrFiles)
      case .browser: return L10n.tr(.hotspotQrBrowser)
      }
    }
  }

  @State private var qrMode: QrMode = .wifiQr
  @State private var bridgeAddress: NetworkInterfaces.Address?
  @State private var copiedUrl = false

  // Wi-Fi QR state (password is only ever held in memory while editing + in the Keychain).
  @State private var wifiPayload: String?
  @State private var wifiSsid = ""
  @State private var editingHotspot = false
  @State private var ssidDraft = ""
  @State private var passwordDraft = ""
  @State private var showPassword = false
  @State private var credentialsLoaded = false

  public init(
    deviceId: String,
    deviceName: String,
    httpPort: UInt16,
    httpRunning: Bool,
    joinedPeers: [PeerInfo] = [],
    credentials: PersonalHotspotCredentials = .shared,
    onEnsureHttpStarted: @escaping @MainActor () -> Void,
    onOpenQrScanner: @escaping @MainActor () -> Void,
    onRefresh: @escaping @MainActor () -> Void = {},
    onPresentedChanged: @escaping @MainActor (Bool) -> Void = { _ in },
    onSendToPeer: (@MainActor (PeerInfo) -> Void)? = nil
  ) {
    self.deviceId = deviceId
    self.deviceName = deviceName
    self.httpPort = httpPort
    self.httpRunning = httpRunning
    self.joinedPeers = joinedPeers
    self.credentials = credentials
    self.onEnsureHttpStarted = onEnsureHttpStarted
    self.onOpenQrScanner = onOpenQrScanner
    self.onRefresh = onRefresh
    self.onPresentedChanged = onPresentedChanged
    self.onSendToPeer = onSendToPeer
  }

  private var hostIP: String {
    bridgeAddress?.address ?? "172.20.10.1"
  }

  private var browserURLString: String {
    "http://\(hostIP):\(httpPort)/"
  }

  private var peerURIString: String {
    QrPayloads.buildPeerUri(
      QrPayload.Peer(
        ip: hostIP,
        port: httpPort,
        id: BleAdvCodec.normalizeId6(deviceId),
        name: deviceName))
  }

  private var showingSetup: Bool { editingHotspot || wifiPayload == nil }

  private var draftIssue: PersonalHotspotQr.PassphraseIssue? {
    PersonalHotspotQr.validatePassphrase(passwordDraft)
  }

  public var body: some View {
    let _ = l10n.resolved
    NavigationStack {
      ScrollView {
        VStack(spacing: 18) {
          hotspotStatusBanner
          qrCard
          joinedDevicesCard
          nearbyTipsCard
        }
        .padding(18)
      }
      .navigationTitle(L10n.tr(.hotspotDirectTitle))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.tr(.done)) { dismiss() }
        }
      }
      .onAppear {
        onPresentedChanged(true)
        if !credentialsLoaded {
          credentialsLoaded = true
          reloadCredentials()
        }
      }
      .onDisappear { onPresentedChanged(false) }
      .task {
        onEnsureHttpStarted()
        refreshBridgeStatus()
        while !Task.isCancelled {
          try? await Task.sleep(nanoseconds: 2_000_000_000)
          refreshBridgeStatus()
        }
      }
      .onChange(of: scenePhase) { _, newPhase in
        if newPhase == .active {
          onEnsureHttpStarted()
          refreshBridgeStatus()
        }
      }
    }
  }

  // MARK: Status

  private var hotspotStatusBanner: some View {
    HStack(spacing: 12) {
      Image(
        systemName: bridgeAddress != nil
          ? "personalhotspot.circle.fill" : "personalhotspot"
      )
      .font(.system(size: 32))
      .foregroundStyle(bridgeAddress != nil ? .green : .orange)

      VStack(alignment: .leading, spacing: 3) {
        Text(
          bridgeAddress != nil
            ? L10n.fmt(.hotspotActiveFmt, hostIP)
            : L10n.tr(.hotspotWaitingInterface)
        )
        .font(.headline)
        Text(
          bridgeAddress != nil
            ? (httpRunning
              ? L10n.fmt(.hotspotReachablePortFmt, Int(httpPort))
              : L10n.tr(.hotspotStartingReceiver))
            : L10n.tr(.hotspotTurnOnHint)
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      Spacer(minLength: 0)
    }
    .padding(14)
    .background(
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .fill(Color(uiColor: .secondarySystemGroupedBackground))
    )
  }

  // MARK: QR

  private var qrCard: some View {
    VStack(spacing: 14) {
      Picker(L10n.tr(.hotspotQrModeLabel), selection: $qrMode) {
        ForEach(QrMode.allCases, id: \.self) { m in
          Text(m.localizedTitle).tag(m)
        }
      }
      .pickerStyle(.segmented)

      switch qrMode {
      case .wifiQr:
        if showingSetup {
          wifiSetupCard
        } else if let payload = wifiPayload {
          wifiQrContent(payload)
        }
      case .filesQr:
        QrCodeImage(text: peerURIString, size: 220)
        Text(L10n.tr(.hotspotFilesQrHint))
          .font(.caption)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
        urlRow
      case .browser:
        QrCodeImage(text: browserURLString, size: 220)
        Text(L10n.tr(.hotspotBrowserQrHint))
          .font(.caption)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
        urlRow
      }
    }
    .padding(16)
    .background(
      RoundedRectangle(cornerRadius: 18, style: .continuous)
        .fill(Color(uiColor: .secondarySystemGroupedBackground))
    )
  }

  private func wifiQrContent(_ payload: String) -> some View {
    VStack(spacing: 12) {
      QrCodeImage(text: payload, size: 220)
      Text(L10n.fmt(.hotspotJoinSsidFmt, wifiSsid))
        .font(.headline)
        .multilineTextAlignment(.center)
      VStack(alignment: .leading, spacing: 6) {
        Text(L10n.tr(.hotspotGuideStep1))
        Text(L10n.fmt(.hotspotGuideStep2Fmt, wifiSsid))
        Text(L10n.tr(.hotspotGuideStep3))
      }
      .font(.footnote)
      .frame(maxWidth: .infinity, alignment: .leading)
      HStack(spacing: 10) {
        Button {
          beginEditing()
        } label: {
          Label(L10n.tr(.hotspotEditInfo), systemImage: "pencil")
            .font(.caption.weight(.semibold))
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        Button(role: .destructive) {
          credentials.clearPassword()
          passwordDraft = ""
          reloadCredentials()
          beginEditing()
        } label: {
          Label(L10n.tr(.clear), systemImage: "trash")
            .font(.caption.weight(.semibold))
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }
    }
  }

  private var wifiSetupCard: some View {
    VStack(alignment: .leading, spacing: 12) {
      Label(L10n.tr(.hotspotSetupTitle), systemImage: "wifi")
        .font(.subheadline.weight(.semibold))
      Text(L10n.tr(.hotspotSetupHint))
        .font(.caption)
        .foregroundStyle(.secondary)

      VStack(alignment: .leading, spacing: 4) {
        Text(L10n.tr(.hotspotSsidLabel))
          .font(.caption.weight(.semibold))
        TextField(deviceName, text: $ssidDraft)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .textFieldStyle(.roundedBorder)
        Text(L10n.tr(.hotspotSsidMatchesHint))
          .font(.caption2)
          .foregroundStyle(.secondary)
      }

      VStack(alignment: .leading, spacing: 4) {
        Text(L10n.tr(.hotspotWifiPasswordLabel))
          .font(.caption.weight(.semibold))
        HStack(spacing: 8) {
          Group {
            if showPassword {
              TextField(L10n.tr(.hotspotPasswordPlaceholder), text: $passwordDraft)
            } else {
              SecureField(L10n.tr(.hotspotPasswordPlaceholder), text: $passwordDraft)
            }
          }
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .textFieldStyle(.roundedBorder)
          Button {
            showPassword.toggle()
          } label: {
            Image(systemName: showPassword ? "eye.slash" : "eye")
          }
          .buttonStyle(.borderless)
          .accessibilityLabel(
            showPassword ? L10n.tr(.a11yHidePassword) : L10n.tr(.a11yShowPassword))
          PasteButton(payloadType: String.self) { strings in
            let pasted = (strings.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            Task { @MainActor in passwordDraft = pasted }
          }
          .labelStyle(.titleOnly)
          .buttonBorderShape(.capsule)
          .controlSize(.small)
        }
        if !passwordDraft.isEmpty, let issue = draftIssue {
          Text(issue.message)
            .font(.caption2)
            .foregroundStyle(.red)
        }
      }

      HStack(spacing: 10) {
        if wifiPayload != nil {
          Button(L10n.tr(.cancel)) {
            editingHotspot = false
            passwordDraft = ""
            showPassword = false
          }
          .buttonStyle(.bordered)
        }
        Button {
          saveCredentials()
        } label: {
          Label(L10n.tr(.hotspotSaveShowQr), systemImage: "qrcode")
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .disabled(draftIssue != nil)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var urlRow: some View {
    HStack {
      Text(browserURLString)
        .font(.callout.monospaced())
        .textSelection(.enabled)
      Spacer()
      Button {
        UIPasteboard.general.string = browserURLString
        copiedUrl = true
      } label: {
        Label(
          copiedUrl ? L10n.tr(.hotspotCopied) : L10n.tr(.hotspotCopyUrl),
          systemImage: copiedUrl ? "checkmark" : "doc.on.doc"
        )
        .font(.caption.weight(.semibold))
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
    }
    .padding(10)
    .background(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(Color(uiColor: .tertiarySystemGroupedBackground))
    )
  }

  // MARK: Joined Devices

  private var joinedDevicesCard: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(L10n.tr(.hotspotJoinedDevices))
          .font(.subheadline.weight(.semibold))
        Spacer()
        if bridgeAddress != nil && joinedPeers.isEmpty {
          ProgressView().controlSize(.small)
        }
      }
      if joinedPeers.isEmpty {
        Text(
          bridgeAddress == nil
            ? L10n.tr(.hotspotJoinedEmptyIdle)
            : L10n.tr(.hotspotJoinedEmptyWaiting)
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      ForEach(joinedPeers) { p in
        HStack(spacing: 12) {
          Image(systemName: p.platform == "android" ? "apps.iphone" : "iphone")
            .foregroundStyle(.tint)
          VStack(alignment: .leading, spacing: 2) {
            Text(p.name)
              .font(.callout)
              .lineLimit(1)
            HStack(spacing: 6) {
              Text(p.host)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
              if let os = p.platform, !os.isEmpty {
                Text(os == "android" ? "Android" : (os == "ios" ? "iOS" : os))
                  .font(.caption2.weight(.semibold))
                  .padding(.horizontal, 6)
                  .padding(.vertical, 2)
                  .background(Color.accentColor.opacity(0.14), in: Capsule())
                  .foregroundStyle(Color.accentColor)
              }
            }
          }
          Spacer(minLength: 0)
          if let onSend = onSendToPeer {
            Button(L10n.tr(.sendEllipsis)) { onSend(p) }
              .buttonStyle(.borderedProminent)
              .controlSize(.small)
              .disabled(p.readOnly)
          }
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(16)
    .background(
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .fill(Color(uiColor: .secondarySystemGroupedBackground))
    )
  }

  private var nearbyTipsCard: some View {
    VStack(alignment: .leading, spacing: 12) {
      Label {
        VStack(alignment: .leading, spacing: 2) {
          Text(L10n.tr(.hotspotIphoneTipTitle))
            .font(.footnote.weight(.semibold))
          Text(L10n.tr(.hotspotIphoneTipBody))
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      } icon: {
        Image(systemName: "iphone.radiowaves.left.and.right")
          .foregroundStyle(.tint)
      }

      Divider()

      Button {
        dismiss()
        Task { @MainActor in
          try? await Task.sleep(nanoseconds: 250_000_000)
          onOpenQrScanner()
        }
      } label: {
        Label(L10n.tr(.hotspotScanQrInstead), systemImage: "qrcode.viewfinder")
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.bordered)
    }
    .padding(16)
    .background(
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .fill(Color(uiColor: .secondarySystemGroupedBackground))
    )
  }

  // MARK: Actions

  private func refreshBridgeStatus() {
    bridgeAddress = NetworkInterfaces.personalHotspotAddress()
    onRefresh()
  }

  private func reloadCredentials() {
    wifiPayload = credentials.qrPayload(deviceName: deviceName)
    wifiSsid = credentials.effectiveSsid(deviceName: deviceName)
    if wifiPayload == nil {
      ssidDraft = wifiSsid
    }
  }

  private func beginEditing() {
    ssidDraft = credentials.effectiveSsid(deviceName: deviceName)
    passwordDraft = credentials.password ?? ""
    showPassword = false
    editingHotspot = true
  }

  private func saveCredentials() {
    guard credentials.save(ssid: ssidDraft, password: passwordDraft, deviceName: deviceName) == nil
    else { return }
    passwordDraft = ""
    showPassword = false
    editingHotspot = false
    reloadCredentials()
  }
}
