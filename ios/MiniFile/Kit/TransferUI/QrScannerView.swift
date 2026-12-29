import AVFoundation
import PhotosUI
import SwiftUI
import UIKit
import Vision

/// Scans `WIFI:`, `minifile://hotspot`, `minifile://peer`, and `http(s)://` QR codes using
/// `AVFoundation`, with Photo Library (`Vision`), Clipboard Paste, and Manual Entry fallbacks
/// so Simulator / CloudSims and camera-denied devices work smoothly.
public struct QrScannerView: View {
  @ObservedObject private var l10n = L10nStore.shared
  @Environment(\.dismiss) private var dismiss

  public let title: String?
  public let onPayload: (QrPayload, String) -> Void

  private enum ManualMode: String, CaseIterable {
    case wifi
    case address

    var localizedTitle: String {
      switch self {
      case .wifi: return L10n.tr(.qrModeWifiHotspot)
      case .address: return L10n.tr(.qrModeDeviceAddress)
      }
    }
  }

  @State private var cameraState: CameraAvailability = .checking
  @State private var torchOn = false
  @State private var showManual = false
  @State private var manualMode: ManualMode = .wifi
  @State private var manualSsid = ""
  @State private var manualPassword = ""
  @State private var manualWpa3 = false
  @State private var manualAddress = ""
  @State private var selectedPhoto: PhotosPickerItem?
  @State private var errorMessage: String?
  @State private var didDeliver = false

  private enum CameraAvailability: Equatable {
    case checking
    case authorized
    case denied
    case unavailable
  }

  public init(
    title: String? = nil,
    onPayload: @escaping (QrPayload, String) -> Void
  ) {
    self.title = title
    self.onPayload = onPayload
  }

  public var body: some View {
    let _ = l10n.resolved
    NavigationStack {
      ScrollView {
        VStack(spacing: 18) {
          cameraCard
          quickActionsRow
          if let err = errorMessage {
            Label(err, systemImage: "exclamationmark.triangle.fill")
              .font(.footnote)
              .foregroundStyle(.orange)
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(.horizontal, 4)
          }
          if showManual || cameraState != .authorized {
            manualEntryCard
          }
        }
        .padding(16)
      }
      .navigationTitle(title ?? L10n.tr(.qrDefaultTitle))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(L10n.tr(.cancel)) { dismiss() }
        }
        if cameraState == .authorized && hasTorch {
          ToolbarItem(placement: .primaryAction) {
            Button {
              torchOn.toggle()
            } label: {
              Image(systemName: torchOn ? "flashlight.on.fill" : "flashlight.off.fill")
            }
            .accessibilityLabel(torchOn ? L10n.tr(.a11yTorchOff) : L10n.tr(.a11yTorchOn))
          }
        }
      }
      .task {
        await checkCameraPermission()
      }
      .task {
        try? await Task.sleep(nanoseconds: 8_000_000_000)
        if !didDeliver && cameraState == .authorized {
          withAnimation { showManual = true }
        }
      }
      .onChange(of: selectedPhoto) { _, newItem in
        guard let item = newItem else { return }
        Task { await decodePhotoItem(item) }
      }
    }
  }

  private var hasTorch: Bool {
    guard let dev = AVCaptureDevice.default(for: .video) else { return false }
    return dev.hasTorch
  }

  @ViewBuilder
  private var cameraCard: some View {
    switch cameraState {
    case .checking:
      RoundedRectangle(cornerRadius: 18, style: .continuous)
        .fill(Color.secondary.opacity(0.12))
        .frame(height: 260)
        .overlay { ProgressView(L10n.tr(.qrPreparingCamera)) }

    case .authorized:
      ZStack {
        CameraQrRepresentable(torchOn: torchOn) { code in
          handleScannedString(code)
        }
        .frame(height: 280)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))

        RoundedRectangle(cornerRadius: 16, style: .continuous)
          .strokeBorder(Color.white.opacity(0.85), lineWidth: 2)
          .frame(width: 196, height: 196)
          .shadow(radius: 4)

        VStack {
          Spacer()
          Text(L10n.tr(.qrPointAtCode))
            .font(.caption.weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.black.opacity(0.55), in: Capsule())
            .padding(.bottom, 12)
        }
      }

    case .denied:
      VStack(spacing: 12) {
        Image(systemName: "camera.fill")
          .font(.system(size: 32))
          .foregroundStyle(.secondary)
        Text(L10n.tr(.qrCameraOffTitle))
          .font(.headline)
        Text(L10n.tr(.qrCameraOffMsg))
          .font(.footnote)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
        if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
          Button(L10n.tr(.qrOpenSettings)) {
            UIApplication.shared.open(settingsURL)
          }
          .buttonStyle(.bordered)
        }
      }
      .padding(20)
      .frame(maxWidth: .infinity)
      .background(
        RoundedRectangle(cornerRadius: 18, style: .continuous)
          .fill(Color(uiColor: .secondarySystemGroupedBackground))
      )

    case .unavailable:
      VStack(spacing: 10) {
        Image(systemName: "qrcode.viewfinder")
          .font(.system(size: 34))
          .foregroundStyle(.tint)
        Text(L10n.tr(.qrCameraUnavailableTitle))
          .font(.headline)
        Text(L10n.tr(.qrCameraUnavailableMsg))
          .font(.footnote)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
      }
      .padding(20)
      .frame(maxWidth: .infinity)
      .background(
        RoundedRectangle(cornerRadius: 18, style: .continuous)
          .fill(Color(uiColor: .secondarySystemGroupedBackground))
      )
    }
  }

  private var quickActionsRow: some View {
    HStack(spacing: 10) {
      PhotosPicker(selection: $selectedPhoto, matching: .images) {
        Label(L10n.tr(.qrPhotoBtn), systemImage: "photo")
          .font(.subheadline.weight(.medium))
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.bordered)

      Button {
        if let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
          !clip.isEmpty
        {
          handleScannedString(clip, allowBareAddress: true)
        } else {
          errorMessage = L10n.tr(.qrClipboardNoText)
        }
      } label: {
        Label(L10n.tr(.paste), systemImage: "doc.on.clipboard")
          .font(.subheadline.weight(.medium))
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.bordered)

      if cameraState == .authorized {
        Button {
          withAnimation { showManual.toggle() }
        } label: {
          Label(
            showManual ? L10n.tr(.qrHideManual) : L10n.tr(.qrEnterManually),
            systemImage: "keyboard"
          )
          .font(.subheadline.weight(.medium))
          .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
      }
    }
  }

  private var manualEntryCard: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text(L10n.tr(.sendSheetManualHeader))
        .font(.headline)

      Picker(L10n.tr(.qrConnectionType), selection: $manualMode) {
        ForEach(ManualMode.allCases, id: \.self) { m in
          Text(m.localizedTitle).tag(m)
        }
      }
      .pickerStyle(.segmented)

      if manualMode == .wifi {
        TextField(L10n.tr(.qrSsidPlaceholder), text: $manualSsid)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .textFieldStyle(.roundedBorder)

        SecureField(L10n.tr(.qrPasswordPlaceholder), text: $manualPassword)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .textFieldStyle(.roundedBorder)

        Toggle(L10n.tr(.qrWpa3Toggle), isOn: $manualWpa3)
          .font(.subheadline)

        Button {
          let ssid = manualSsid.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !ssid.isEmpty else { return }
          let sec = manualPassword.isEmpty ? "nopass" : (manualWpa3 ? "wpa3" : "wpa2")
          let raw = QrPayloads.buildWifi(ssid: ssid, password: manualPassword, sec: sec)
          handleScannedString(raw)
        } label: {
          Text(L10n.tr(.qrContinueGuide))
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .disabled(manualSsid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      } else {
        TextField(L10n.tr(.qrAddressPlaceholder), text: $manualAddress)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .keyboardType(.URL)
          .textFieldStyle(.roundedBorder)

        Button {
          handleScannedString(manualAddress, allowBareAddress: true)
        } label: {
          Text(L10n.tr(.qrConnectAddress))
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .disabled(manualAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .padding(16)
    .background(
      RoundedRectangle(cornerRadius: 18, style: .continuous)
        .fill(Color(uiColor: .secondarySystemGroupedBackground))
    )
  }

  private func checkCameraPermission() async {
    guard AVCaptureDevice.default(for: .video) != nil else {
      cameraState = .unavailable
      return
    }
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized:
      cameraState = .authorized
    case .notDetermined:
      let granted = await AVCaptureDevice.requestAccess(for: .video)
      cameraState = granted ? .authorized : .denied
    case .denied, .restricted:
      cameraState = .denied
    @unknown default:
      cameraState = .denied
    }
  }

  private func decodePhotoItem(_ item: PhotosPickerItem) async {
    errorMessage = nil
    guard let data = try? await item.loadTransferable(type: Data.self),
      let image = UIImage(data: data),
      let cgImage = image.cgImage
    else {
      errorMessage = L10n.tr(.qrCouldntLoadImage)
      return
    }
    let decoded: String? = await Task.detached(priority: .userInitiated) {
      let req = VNDetectBarcodesRequest()
      req.symbologies = [.qr]
      let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
      try? handler.perform([req])
      return req.results?.compactMap(\.payloadStringValue).first(where: { !$0.isEmpty })
    }.value

    if let text = decoded {
      handleScannedString(text, allowBareAddress: true)
    } else {
      errorMessage = L10n.tr(.qrNoCodeFound)
    }
  }

  private func handleScannedString(_ rawInput: String, allowBareAddress: Bool = false) {
    guard !didDeliver else { return }
    let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }

    if let payload = QrPayloads.parse(trimmed) {
      deliver(payload, raw: trimmed)
      return
    }
    if allowBareAddress, let ep = try? PeerEndpointParser.parse(trimmed) {
      let hostFormatted = ep.host.contains(":") ? "[\(ep.host)]" : ep.host
      let normalized = "http://\(hostFormatted):\(ep.port)/"
      if let payload = QrPayloads.parse(normalized) {
        deliver(payload, raw: normalized)
        return
      }
    }
    errorMessage = L10n.tr(.qrUnrecognized)
  }

  private func deliver(_ payload: QrPayload, raw: String) {
    guard !didDeliver else { return }
    didDeliver = true
    let feedback = UINotificationFeedbackGenerator()
    feedback.notificationOccurred(.success)
    onPayload(payload, raw)
    dismiss()
  }
}

// MARK: - AVFoundation Camera Preview

private struct CameraQrRepresentable: UIViewControllerRepresentable {
  let torchOn: Bool
  let onCode: (String) -> Void

  func makeUIViewController(context: Context) -> CameraQrViewController {
    let vc = CameraQrViewController()
    vc.onCode = onCode
    return vc
  }

  func updateUIViewController(_ uiViewController: CameraQrViewController, context: Context) {
    uiViewController.onCode = onCode
    uiViewController.setTorch(enabled: torchOn)
  }

  static func dismantleUIViewController(_ uiViewController: CameraQrViewController, coordinator: ())
  {
    uiViewController.stopSession()
  }
}

private final class CameraQrViewController: UIViewController,
  AVCaptureMetadataOutputObjectsDelegate
{
  var onCode: ((String) -> Void)?

  private let session = AVCaptureSession()
  private let sessionQueue = DispatchQueue(label: "minifile.qr.capture")
  private var previewLayer: AVCaptureVideoPreviewLayer?

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .black
    let layer = AVCaptureVideoPreviewLayer(session: session)
    layer.videoGravity = .resizeAspectFill
    view.layer.addSublayer(layer)
    previewLayer = layer

    let session = self.session
    sessionQueue.async { [weak self] in
      guard let self = self else { return }
      if self.configureSession(session), !session.isRunning {
        session.startRunning()
      }
    }
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    previewLayer?.frame = view.bounds
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    stopSession()
  }

  private nonisolated func configureSession(_ session: AVCaptureSession) -> Bool {
    guard let videoDevice = AVCaptureDevice.default(for: .video),
      let videoInput = try? AVCaptureDeviceInput(device: videoDevice)
    else { return false }

    session.beginConfiguration()
    guard session.canAddInput(videoInput) else {
      session.commitConfiguration()
      return false
    }
    session.addInput(videoInput)
    let metadataOutput = AVCaptureMetadataOutput()
    guard session.canAddOutput(metadataOutput) else {
      session.commitConfiguration()
      return false
    }
    session.addOutput(metadataOutput)
    metadataOutput.setMetadataObjectsDelegate(self, queue: .main)
    if metadataOutput.availableMetadataObjectTypes.contains(.qr) {
      metadataOutput.metadataObjectTypes = [.qr]
    }
    session.commitConfiguration()
    return true
  }

  func setTorch(enabled: Bool) {
    sessionQueue.async {
      guard let dev = AVCaptureDevice.default(for: .video), dev.hasTorch else { return }
      do {
        try dev.lockForConfiguration()
        dev.torchMode = enabled ? .on : .off
        dev.unlockForConfiguration()
      } catch {}
    }
  }

  func stopSession() {
    let session = self.session
    sessionQueue.async {
      if let dev = AVCaptureDevice.default(for: .video), dev.hasTorch, dev.torchMode == .on {
        if (try? dev.lockForConfiguration()) != nil {
          dev.torchMode = .off
          dev.unlockForConfiguration()
        }
      }
      if session.isRunning {
        session.stopRunning()
      }
    }
  }

  nonisolated func metadataOutput(
    _ output: AVCaptureMetadataOutput,
    didOutput metadataObjects: [AVMetadataObject],
    from connection: AVCaptureConnection
  ) {
    for obj in metadataObjects {
      if let readable = obj as? AVMetadataMachineReadableCodeObject,
        readable.type == .qr,
        let str = readable.stringValue, !str.isEmpty
      {
        Task { @MainActor [weak self] in
          self?.onCode?(str)
        }
        break
      }
    }
  }
}
