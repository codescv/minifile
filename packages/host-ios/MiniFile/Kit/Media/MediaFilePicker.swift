import Foundation
import PhotosUI
import UIKit
import UniformTypeIdentifiers

/// Zero-RAM staged file copy picked via UIKit `PHPickerViewController` (never loads multi-GB 4K
/// videos into heap).
public struct PickedMediaFile: Sendable, Hashable {
  public let url: URL
  public let suggestedExtension: String?

  public init(url: URL, suggestedExtension: String? = nil) {
    self.url = url
    self.suggestedExtension = suggestedExtension
  }

  /// Removes the staged file AND its empty `mf-pick-*` temporary parent directory.
  public func cleanup() {
    let parent = url.deletingLastPathComponent()
    if parent.lastPathComponent.hasPrefix("mf-pick-") {
      try? FileManager.default.removeItem(at: parent)
    } else {
      try? FileManager.default.removeItem(at: url)
    }
  }
}

/// Pure UIKit zero-permission `PHPickerViewController` coordinator copying picked photos/videos
/// directly to disk via `NSItemProvider.loadFileRepresentation`.
@MainActor
public final class MediaFilePicker: NSObject, PHPickerViewControllerDelegate,
  UIAdaptivePresentationControllerDelegate
{
  private var continuation: CheckedContinuation<[PickedMediaFile], Never>?
  private var activeRetain: MediaFilePicker?

  public func pickMedia(
    from presenter: UIViewController,
    selectionLimit: Int = 0,
    filter: PHPickerFilter = .any(of: [.images, .videos])
  ) async -> [PickedMediaFile] {
    var config = PHPickerConfiguration()
    config.selectionLimit = selectionLimit
    config.filter = filter
    config.preferredAssetRepresentationMode = .current
    let picker = PHPickerViewController(configuration: config)
    picker.delegate = self
    picker.presentationController?.delegate = self
    return await withCheckedContinuation { cont in
      self.continuation = cont
      self.activeRetain = self
      presenter.present(picker, animated: true)
    }
  }

  public func picker(
    _ picker: PHPickerViewController,
    didFinishPicking results: [PHPickerResult]
  ) {
    picker.dismiss(animated: true) { [weak self] in
      guard let self else { return }
      guard !results.isEmpty else {
        self.finish([])
        return
      }
      let providers = results.map(\.itemProvider)
      Task.detached(priority: .userInitiated) {
        var staged: [PickedMediaFile] = []
        for (idx, provider) in providers.enumerated() {
          if let file = await Self.copyProviderToDisk(provider, index: idx) {
            staged.append(file)
          }
        }
        await MainActor.run {
          self.finish(staged)
        }
      }
    }
  }

  public func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    finish([])
  }

  private func finish(_ files: [PickedMediaFile]) {
    let cont = continuation
    continuation = nil
    activeRetain = nil
    cont?.resume(returning: files)
  }

  private nonisolated static func copyProviderToDisk(
    _ provider: NSItemProvider,
    index: Int
  ) async -> PickedMediaFile? {
    let typeId: String
    let fallbackExt: String
    if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
      typeId = UTType.movie.identifier
      fallbackExt = "mov"
    } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
      typeId = UTType.image.identifier
      fallbackExt = "jpg"
    } else if let first = provider.registeredTypeIdentifiers.first {
      typeId = first
      fallbackExt = UTType(first)?.preferredFilenameExtension ?? "bin"
    } else {
      return nil
    }

    return await withCheckedContinuation { cont in
      provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, _ in
        guard let url else {
          cont.resume(returning: nil)
          return
        }
        let dir = FileManager.default.temporaryDirectory
          .appendingPathComponent("mf-pick-\(UUID().uuidString.prefix(8))", isDirectory: true)
        do {
          try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
          let rawName =
            url.lastPathComponent.isEmpty
            ? "media_\(index + 1).\(fallbackExt)" : url.lastPathComponent
          let safeName = IncomingShareName.sanitize(rawName)
          let dst = dir.appendingPathComponent(safeName)
          try FileManager.default.copyItem(at: url, to: dst)
          cont.resume(returning: PickedMediaFile(url: dst, suggestedExtension: fallbackExt))
        } catch {
          try? FileManager.default.removeItem(at: dir)
          cont.resume(returning: nil)
        }
      }
    }
  }
}

/// Pure UIKit `UIDocumentPickerViewController` coordinator for folder mounting and file imports.
@MainActor
public final class DocumentFilePicker: NSObject, UIDocumentPickerDelegate,
  UIAdaptivePresentationControllerDelegate
{
  private var continuation: CheckedContinuation<[URL], Never>?
  private var activeRetain: DocumentFilePicker?

  public func pickFolder(from presenter: UIViewController) async -> URL? {
    let urls = await pick(
      from: presenter, contentTypes: [.folder], allowsMultipleSelection: false)
    return urls.first
  }

  public func pickFiles(
    from presenter: UIViewController,
    allowsMultipleSelection: Bool = true
  ) async -> [URL] {
    await pick(
      from: presenter, contentTypes: [.item], allowsMultipleSelection: allowsMultipleSelection)
  }

  private func pick(
    from presenter: UIViewController,
    contentTypes: [UTType],
    allowsMultipleSelection: Bool
  ) async -> [URL] {
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes)
    picker.allowsMultipleSelection = allowsMultipleSelection
    picker.delegate = self
    picker.presentationController?.delegate = self
    return await withCheckedContinuation { cont in
      self.continuation = cont
      self.activeRetain = self
      presenter.present(picker, animated: true)
    }
  }

  public func documentPicker(
    _ controller: UIDocumentPickerViewController,
    didPickDocumentsAt urls: [URL]
  ) {
    finish(urls)
  }

  public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    finish([])
  }

  public func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    finish([])
  }

  private func finish(_ urls: [URL]) {
    let cont = continuation
    continuation = nil
    activeRetain = nil
    cont?.resume(returning: urls)
  }
}
