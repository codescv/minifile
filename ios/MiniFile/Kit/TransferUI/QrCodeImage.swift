import CoreImage
import SwiftUI
import UIKit

/// Crisp nearest-neighbor QR code view backed by CoreImage's `CIQRCodeGenerator` (zero external deps).
public struct QrCodeImage: View {
  @ObservedObject private var l10n = L10nStore.shared
  public let text: String
  public var correctionLevel: String = "M"
  public var size: CGFloat = 210

  public init(text: String, correctionLevel: String = "M", size: CGFloat = 210) {
    self.text = text
    self.correctionLevel = correctionLevel
    self.size = size
  }

  public var body: some View {
    let _ = l10n.resolved
    Group {
      if let uiImage = QrCodeImage.renderUIImage(
        text: text, correctionLevel: correctionLevel, scale: 10)
      {
        Image(uiImage: uiImage)
          .interpolation(.none)
          .resizable()
          .scaledToFit()
          .frame(width: size, height: size)
          .padding(14)
          .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white)
          )
          .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
              .strokeBorder(Color.black.opacity(0.08), lineWidth: 1)
          )
          .accessibilityLabel(L10n.tr(.a11yQrCode))
      } else {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
          .fill(Color.secondary.opacity(0.12))
          .frame(width: size, height: size)
          .overlay {
            Label(L10n.tr(.qrUnavailable), systemImage: "qrcode")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
      }
    }
  }

  public static func renderUIImage(
    text: String, correctionLevel: String = "M", scale: CGFloat = 10
  ) -> UIImage? {
    guard !text.isEmpty, let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    filter.setValue(Data(text.utf8), forKey: "inputMessage")
    filter.setValue(correctionLevel, forKey: "inputCorrectionLevel")
    guard let rawOutput = filter.outputImage else { return nil }

    // Ensure opaque black-on-white contrast in both light and dark UI modes.
    let falseColor = CIFilter(name: "CIFalseColor")
    falseColor?.setValue(rawOutput, forKey: kCIInputImageKey)
    falseColor?.setValue(CIColor(red: 0, green: 0, blue: 0, alpha: 1), forKey: "inputColor0")
    falseColor?.setValue(CIColor(red: 1, green: 1, blue: 1, alpha: 1), forKey: "inputColor1")
    let colored = falseColor?.outputImage ?? rawOutput

    let factor = max(1, scale)
    let transformed = colored.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
    let context = CIContext(options: nil)
    guard let cgImage = context.createCGImage(transformed, from: transformed.extent) else {
      return nil
    }
    return UIImage(cgImage: cgImage)
  }
}
