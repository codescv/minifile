import AVFoundation
import PhotosUI
import UIKit
import UniformTypeIdentifiers
import Vision

/// Result returned from the pure UIKit QR scanner modal (`MiniFileQrScannerController`).
public enum QrScannerOutcome: Equatable, Sendable {
  case scanned(String)
  case manual
  case cancelled
}

/// Pure UIKit `AVCaptureSession` + `Vision` QR scanner modal (ZERO SwiftUI).
/// Supports live camera scanning with torch toggle, Photo Library QR decoding via `Vision`,
/// clipboard paste, and a manual-entry handoff back to the web `QrManualFallbackDialog`.
@MainActor
public final class MiniFileQrScannerController: UIViewController,
  AVCaptureMetadataOutputObjectsDelegate, PHPickerViewControllerDelegate,
  UIAdaptivePresentationControllerDelegate
{
  private let scannerTitle: String
  private let onFinish: (QrScannerOutcome) -> Void
  private var didFinish = false

  private let session = AVCaptureSession()
  private let sessionQueue = DispatchQueue(label: "com.minifile.ios.qr.capture")
  private var previewLayer: AVCaptureVideoPreviewLayer?
  private var torchOn = false

  private let previewContainer = UIView()
  private let reticleView = UIView()
  private let statusLabel = UILabel()
  private var torchButton: UIBarButtonItem?

  public init(title: String? = nil, onFinish: @escaping (QrScannerOutcome) -> Void) {
    self.scannerTitle = title ?? L10n.tr(.qrDefaultTitle)
    self.onFinish = onFinish
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  public static func present(
    from presenter: UIViewController,
    title: String? = nil
  ) async -> QrScannerOutcome {
    await withCheckedContinuation { cont in
      let scanner = MiniFileQrScannerController(title: title) { outcome in
        cont.resume(returning: outcome)
      }
      let nav = UINavigationController(rootViewController: scanner)
      nav.modalPresentationStyle = .pageSheet
      nav.presentationController?.delegate = scanner
      presenter.present(nav, animated: true)
    }
  }

  public override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = UIColor(
      red: 0x1E / 255.0, green: 0x1F / 255.0, blue: 0x24 / 255.0, alpha: 1.0)
    navigationItem.title = scannerTitle
    navigationItem.leftBarButtonItem = UIBarButtonItem(
      title: L10n.tr(.cancel), style: .plain, target: self, action: #selector(handleCancel))

    if AVCaptureDevice.default(for: .video)?.hasTorch == true {
      let btn = UIBarButtonItem(
        image: UIImage(systemName: "flashlight.off.fill"),
        style: .plain, target: self, action: #selector(handleToggleTorch))
      torchButton = btn
      navigationItem.rightBarButtonItem = btn
    }

    setupLayout()
    Task { await startCameraIfAvailable() }
  }

  public override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    previewLayer?.frame = previewContainer.bounds
  }

  public override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    stopSession()
  }

  public func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    complete(.cancelled, dismissModal: false)
  }

  private func setupLayout() {
    previewContainer.translatesAutoresizingMaskIntoConstraints = false
    previewContainer.backgroundColor = .black
    previewContainer.layer.cornerRadius = 18
    previewContainer.clipsToBounds = true
    view.addSubview(previewContainer)

    reticleView.translatesAutoresizingMaskIntoConstraints = false
    reticleView.layer.borderColor = UIColor.white.withAlphaComponent(0.85).cgColor
    reticleView.layer.borderWidth = 2
    reticleView.layer.cornerRadius = 16
    reticleView.isUserInteractionEnabled = false
    previewContainer.addSubview(reticleView)

    statusLabel.translatesAutoresizingMaskIntoConstraints = false
    statusLabel.text = L10n.tr(.qrPointAtCode)
    statusLabel.textColor = UIColor(red: 0xC5 / 255.0, green: 0xC6 / 255.0, blue: 0xD0 / 255.0, alpha: 1)
    statusLabel.font = .preferredFont(forTextStyle: .footnote)
    statusLabel.textAlignment = .center
    statusLabel.numberOfLines = 0
    view.addSubview(statusLabel)

    let photoBtn = makeActionButton(
      title: L10n.tr(.qrPhotoBtn), systemImage: "photo", action: #selector(handlePickPhoto))
    let pasteBtn = makeActionButton(
      title: L10n.tr(.paste), systemImage: "doc.on.clipboard", action: #selector(handlePaste))
    let manualBtn = makeActionButton(
      title: L10n.tr(.qrEnterManually), systemImage: "keyboard", action: #selector(handleManual))

    let stack = UIStackView(arrangedSubviews: [photoBtn, pasteBtn, manualBtn])
    stack.translatesAutoresizingMaskIntoConstraints = false
    stack.axis = .horizontal
    stack.spacing = 10
    stack.distribution = .fillEqually
    view.addSubview(stack)

    let guide = view.safeAreaLayoutGuide
    NSLayoutConstraint.activate([
      previewContainer.topAnchor.constraint(equalTo: guide.topAnchor, constant: 16),
      previewContainer.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 16),
      previewContainer.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -16),
      previewContainer.heightAnchor.constraint(equalTo: guide.heightAnchor, multiplier: 0.52),

      reticleView.centerXAnchor.constraint(equalTo: previewContainer.centerXAnchor),
      reticleView.centerYAnchor.constraint(equalTo: previewContainer.centerYAnchor),
      reticleView.widthAnchor.constraint(equalToConstant: 204),
      reticleView.heightAnchor.constraint(equalToConstant: 204),

      statusLabel.topAnchor.constraint(equalTo: previewContainer.bottomAnchor, constant: 14),
      statusLabel.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 20),
      statusLabel.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -20),

      stack.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 18),
      stack.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 16),
      stack.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -16),
      stack.heightAnchor.constraint(equalToConstant: 48),
    ])
  }

  private func makeActionButton(title: String, systemImage: String, action: Selector) -> UIButton {
    var cfg = UIButton.Configuration.filled()
    cfg.title = title
    cfg.image = UIImage(systemName: systemImage)
    cfg.imagePadding = 6
    cfg.baseBackgroundColor = UIColor(
      red: 0x2B / 255.0, green: 0x2E / 255.0, blue: 0x36 / 255.0, alpha: 1.0)
    cfg.baseForegroundColor = UIColor(
      red: 0xE3 / 255.0, green: 0xE2 / 255.0, blue: 0xE9 / 255.0, alpha: 1.0)
    cfg.cornerStyle = .medium
    let btn = UIButton(configuration: cfg)
    btn.addTarget(self, action: action, for: .touchUpInside)
    return btn
  }

  private func startCameraIfAvailable() async {
    guard AVCaptureDevice.default(for: .video) != nil else {
      statusLabel.text = L10n.tr(.qrCameraUnavailableMsg)
      reticleView.isHidden = true
      return
    }
    let status = AVCaptureDevice.authorizationStatus(for: .video)
    let granted: Bool
    switch status {
    case .authorized:
      granted = true
    case .notDetermined:
      granted = await AVCaptureDevice.requestAccess(for: .video)
    default:
      granted = false
    }
    guard granted else {
      statusLabel.text = L10n.tr(.qrCameraOffMsg)
      reticleView.isHidden = true
      return
    }

    let preview = AVCaptureVideoPreviewLayer(session: session)
    preview.videoGravity = .resizeAspectFill
    preview.frame = previewContainer.bounds
    previewContainer.layer.insertSublayer(preview, at: 0)
    previewLayer = preview

    let captureSession = session
    sessionQueue.async { [weak self] in
      guard let self else { return }
      captureSession.beginConfiguration()
      if let device = AVCaptureDevice.default(for: .video),
        let input = try? AVCaptureDeviceInput(device: device),
        captureSession.canAddInput(input)
      {
        captureSession.addInput(input)
      }
      let output = AVCaptureMetadataOutput()
      if captureSession.canAddOutput(output) {
        captureSession.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
        if output.availableMetadataObjectTypes.contains(.qr) {
          output.metadataObjectTypes = [.qr]
        }
      }
      captureSession.commitConfiguration()
      captureSession.startRunning()
    }
  }

  private func stopSession() {
    let captureSession = session
    sessionQueue.async {
      if captureSession.isRunning {
        captureSession.stopRunning()
      }
    }
  }

  public nonisolated func metadataOutput(
    _ output: AVCaptureMetadataOutput,
    didOutput metadataObjects: [AVMetadataObject],
    from connection: AVCaptureConnection
  ) {
    guard
      let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
      let raw = obj.stringValue, !raw.isEmpty
    else { return }
    onMain { [weak self] in
      self?.deliverScanned(raw)
    }
  }

  private func deliverScanned(_ raw: String) {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    let feedback = UINotificationFeedbackGenerator()
    feedback.notificationOccurred(.success)
    complete(.scanned(trimmed), dismissModal: true)
  }

  private func complete(_ outcome: QrScannerOutcome, dismissModal: Bool) {
    guard !didFinish else { return }
    didFinish = true
    stopSession()
    if dismissModal {
      dismiss(animated: true) { [onFinish] in
        onFinish(outcome)
      }
    } else {
      onFinish(outcome)
    }
  }

  @objc private func handleCancel() {
    complete(.cancelled, dismissModal: true)
  }

  @objc private func handleManual() {
    complete(.manual, dismissModal: true)
  }

  @objc private func handlePaste() {
    guard
      let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
      !clip.isEmpty
    else {
      statusLabel.text = L10n.tr(.qrClipboardNoText)
      return
    }
    deliverScanned(clip)
  }

  @objc private func handleToggleTorch() {
    guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else { return }
    torchOn.toggle()
    sessionQueue.async { [torchOn] in
      try? device.lockForConfiguration()
      device.torchMode = torchOn ? .on : .off
      device.unlockForConfiguration()
    }
    torchButton?.image = UIImage(
      systemName: torchOn ? "flashlight.on.fill" : "flashlight.off.fill")
  }

  @objc private func handlePickPhoto() {
    var config = PHPickerConfiguration()
    config.selectionLimit = 1
    config.filter = .images
    let picker = PHPickerViewController(configuration: config)
    picker.delegate = self
    present(picker, animated: true)
  }

  public func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    guard let provider = results.first?.itemProvider else { return }
    provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) {
      [weak self] data, _ in
      guard let data, let image = UIImage(data: data), let cgImage = image.cgImage else {
        onMain { self?.statusLabel.text = L10n.tr(.qrCouldntLoadImage) }
        return
      }
      let req = VNDetectBarcodesRequest()
      req.symbologies = [.qr]
      let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
      try? handler.perform([req])
      let decoded = req.results?.compactMap(\.payloadStringValue).first(where: { !$0.isEmpty })
      onMain { [weak self] in
        if let decoded {
          self?.deliverScanned(decoded)
        } else {
          self?.statusLabel.text = L10n.tr(.qrNoCodeFound)
        }
      }
    }
  }
}
