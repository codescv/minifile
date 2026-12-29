import SwiftUI
import UIKit

// MARK: - Concept C: Luminous Glass / Editorial Fluid Tokens

/// Adaptive Light ("Soft Cloud Mist") and Dark ("Deep Obsidian Slate") palette for Files.
public enum LuminousPalette {
  public static let brandBlue = Color(red: 59 / 255, green: 130 / 255, blue: 246 / 255)
  public static let brandIndigo = Color(red: 99 / 255, green: 102 / 255, blue: 241 / 255)
  public static let emerald = Color(red: 16 / 255, green: 185 / 255, blue: 129 / 255)
  public static let amber = Color(red: 245 / 255, green: 158 / 255, blue: 11 / 255)
  public static let violet = Color(red: 139 / 255, green: 92 / 255, blue: 246 / 255)
  public static let coral = Color(red: 251 / 255, green: 113 / 255, blue: 48 / 255)
  public static let crimsonLight = Color(red: 239 / 255, green: 68 / 255, blue: 68 / 255)
  public static let crimsonDark = Color(red: 248 / 255, green: 113 / 255, blue: 113 / 255)

  public static var brandGradient: LinearGradient {
    LinearGradient(
      colors: [brandBlue, brandIndigo],
      startPoint: .topLeading,
      endPoint: .bottomTrailing
    )
  }

  public static func crimson(_ scheme: ColorScheme) -> Color {
    scheme == .dark ? crimsonDark : crimsonLight
  }

  public static func brandAccentText(_ scheme: ColorScheme) -> Color {
    scheme == .dark ? Color(red: 147 / 255, green: 197 / 255, blue: 253 / 255) : brandBlue
  }

  public static func canvas(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color(red: 14 / 255, green: 17 / 255, blue: 23 / 255)
      : Color(red: 242 / 255, green: 244 / 255, blue: 248 / 255)
  }

  public static func ink(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color(red: 248 / 255, green: 250 / 255, blue: 252 / 255)
      : Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255)
  }

  public static func ink2(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color(red: 203 / 255, green: 213 / 255, blue: 225 / 255)
      : Color(red: 71 / 255, green: 85 / 255, blue: 105 / 255)
  }

  public static func ink3(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color(red: 148 / 255, green: 163 / 255, blue: 184 / 255)
      : Color(red: 100 / 255, green: 116 / 255, blue: 139 / 255)
  }

  public static func ink4(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color(red: 100 / 255, green: 116 / 255, blue: 139 / 255)
      : Color(red: 148 / 255, green: 163 / 255, blue: 184 / 255)
  }

  public static func glassFill(_ scheme: ColorScheme, emphasis: LuminousSurfaceEmphasis = .standard)
    -> Color
  {
    switch (scheme, emphasis) {
    case (.light, .standard):
      return Color.white.opacity(0.76)
    case (.light, .strong):
      return Color.white.opacity(0.88)
    case (.light, .subtle):
      return Color.white.opacity(0.56)
    case (.dark, .standard):
      return Color(red: 0.11, green: 0.125, blue: 0.165).opacity(0.72)
    case (.dark, .strong):
      return Color(red: 0.125, green: 0.145, blue: 0.192).opacity(0.86)
    case (.dark, .subtle):
      return Color(red: 0.11, green: 0.125, blue: 0.165).opacity(0.48)
    @unknown default:
      return Color.white.opacity(0.76)
    }
  }

  public static func dockFill(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color(red: 24 / 255, green: 28 / 255, blue: 38 / 255).opacity(0.80)
      : Color.white.opacity(0.84)
  }

  public static func outerBorder(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color.white.opacity(0.10)
      : Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.065)
  }

  public static func specularRim(_ scheme: ColorScheme) -> LinearGradient {
    if scheme == .dark {
      return LinearGradient(
        colors: [Color.white.opacity(0.16), Color.white.opacity(0.04), Color.clear],
        startPoint: .top,
        endPoint: .bottom
      )
    }
    return LinearGradient(
      colors: [Color.white.opacity(0.95), Color.white.opacity(0.35), Color.clear],
      startPoint: .top,
      endPoint: .bottom
    )
  }

  public static func cardShadow(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color.black.opacity(0.38)
      : Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.06)
  }

  public static func pillMuted(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color.white.opacity(0.08)
      : Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.055)
  }

  public static func divider(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color.white.opacity(0.08)
      : Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.07)
  }
}

public enum LuminousSurfaceEmphasis {
  case standard
  case strong
  case subtle
}

// MARK: - Ambient Chromatic Canvas Background

public struct LuminousCanvasBackground: View {
  @Environment(\.colorScheme) private var scheme

  public init() {}

  public var body: some View {
    ZStack {
      LuminousPalette.canvas(scheme)

      // Top-left cobalt wash
      RadialGradient(
        colors: [
          LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.24 : 0.14),
          Color.clear,
        ],
        center: UnitPoint(x: 0.18, y: 0.04),
        startRadius: 10,
        endRadius: 320
      )

      // Top-right indigo wash
      RadialGradient(
        colors: [
          LuminousPalette.brandIndigo.opacity(scheme == .dark ? 0.20 : 0.12),
          Color.clear,
        ],
        center: UnitPoint(x: 0.88, y: 0.14),
        startRadius: 10,
        endRadius: 290
      )

      // Bottom subtle sky glow
      RadialGradient(
        colors: [
          Color(red: 56 / 255, green: 189 / 255, blue: 248 / 255)
            .opacity(scheme == .dark ? 0.12 : 0.08),
          Color.clear,
        ],
        center: UnitPoint(x: 0.5, y: 0.96),
        startRadius: 10,
        endRadius: 300
      )
    }
    // Purely decorative: always exactly the container size, never contributes width.
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .ignoresSafeArea()
  }
}

// MARK: - Width-Bounded Square Thumbnails

/// Square cell whose layout size comes only from the width proposed by its container: a flexible
/// `Color.clear` square drives layout and `content` is drawn in an overlay and clipped. Fill-mode
/// images (`resizable().scaledToFill()` of landscape / panoramic photos) can therefore never report
/// a size wider than their slot and push a `ScrollView` / screen wider than the device.
public struct LuminousSquareCell<Content: View>: View {
  let cornerRadius: CGFloat
  @ViewBuilder let content: () -> Content

  public init(cornerRadius: CGFloat = 12, @ViewBuilder content: @escaping () -> Content) {
    self.cornerRadius = cornerRadius
    self.content = content
  }

  public var body: some View {
    let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    Color.clear
      .aspectRatio(1, contentMode: .fit)
      .frame(maxWidth: .infinity)
      .overlay { content() }
      .clipShape(shape)
      .contentShape(shape)
  }
}

/// One row of `slots` equal square cells. Rows with fewer items are padded with empty slots so 1…N
/// items keep identical cell sizes; extra items are dropped. The row is strictly bounded by the
/// proposed width in every state.
public struct LuminousSquareThumbRow<Item: Identifiable, Cell: View>: View {
  let items: [Item]
  let slots: Int
  let spacing: CGFloat
  let cornerRadius: CGFloat
  let cell: (Item) -> Cell

  public init(
    items: [Item], slots: Int, spacing: CGFloat = 6, cornerRadius: CGFloat = 12,
    @ViewBuilder cell: @escaping (Item) -> Cell
  ) {
    self.items = items
    self.slots = max(1, slots)
    self.spacing = spacing
    self.cornerRadius = cornerRadius
    self.cell = cell
  }

  public var body: some View {
    let shown = Array(items.prefix(slots))
    HStack(spacing: spacing) {
      ForEach(shown) { item in
        LuminousSquareCell(cornerRadius: cornerRadius) { cell(item) }
      }
      ForEach(0..<(slots - shown.count), id: \.self) { _ in
        Color.clear
          .aspectRatio(1, contentMode: .fit)
          .frame(maxWidth: .infinity)
          .accessibilityHidden(true)
      }
    }
    .frame(maxWidth: .infinity)
  }
}

/// Pure geometry for the storage hero's 3-segment capacity bar: segment widths that always fit
/// inside `width` (2pt spacing between the 3 capsules and before the trailing spacer).
public enum LuminousCapacityBarMath {
  public static let spacing: CGFloat = 2

  public static func segments(width: CGFloat, fraction: Double) -> (CGFloat, CGFloat, CGFloat) {
    let w = max(0, width)
    let gaps = spacing * 3
    let avail = max(0, w - gaps)
    guard avail > 0 else { return (0, 0, 0) }
    let used = min(avail, max(min(8, avail), avail * CGFloat(min(max(0.02, fraction), 1.0))))
    let seg1 = used * 0.52
    let seg2 = used * 0.28
    let seg3 = max(0, used - seg1 - seg2)
    return (seg1, seg2, seg3)
  }
}

// MARK: - Frosted Glass Surface Modifier

public struct LuminousGlassCardModifier: ViewModifier {
  @Environment(\.colorScheme) private var scheme
  let cornerRadius: CGFloat
  let emphasis: LuminousSurfaceEmphasis
  let isSelected: Bool
  let shadowRadius: CGFloat

  public func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    content
      .background {
        ZStack {
          shape.fill(.ultraThinMaterial)
          if isSelected {
            shape.fill(
              LinearGradient(
                colors: [
                  LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.22 : 0.14),
                  LuminousPalette.brandIndigo.opacity(scheme == .dark ? 0.18 : 0.10),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
              )
            )
          } else {
            shape.fill(LuminousPalette.glassFill(scheme, emphasis: emphasis))
          }
        }
      }
      .overlay {
        shape
          .strokeBorder(
            isSelected
              ? AnyShapeStyle(LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.55 : 0.42))
              : AnyShapeStyle(LuminousPalette.outerBorder(scheme)),
            lineWidth: isSelected ? 1.2 : 0.75
          )
      }
      .overlay {
        shape
          .inset(by: 0.5)
          .strokeBorder(LuminousPalette.specularRim(scheme), lineWidth: 1)
      }
      .compositingGroup()
      .clipShape(shape)
      .shadow(
        color: isSelected
          ? LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.18 : 0.12)
          : LuminousPalette.cardShadow(scheme),
        radius: shadowRadius,
        x: 0,
        y: shadowRadius > 0 ? 5 : 0
      )
  }
}

extension View {
  public func luminousGlassCard(
    cornerRadius: CGFloat = 18,
    emphasis: LuminousSurfaceEmphasis = .standard,
    isSelected: Bool = false,
    shadowRadius: CGFloat = 10
  ) -> some View {
    modifier(
      LuminousGlassCardModifier(
        cornerRadius: cornerRadius,
        emphasis: emphasis,
        isSelected: isSelected,
        shadowRadius: shadowRadius
      ))
  }
}

// MARK: - Editorial Headers & Glass Controls

public struct LuminousSectionHeader<Trailing: View>: View {
  @Environment(\.colorScheme) private var scheme
  let title: String
  @ViewBuilder let trailing: () -> Trailing

  public init(_ title: String, @ViewBuilder trailing: @escaping () -> Trailing) {
    self.title = title
    self.trailing = trailing
  }

  public init(_ title: String) where Trailing == EmptyView {
    self.title = title
    self.trailing = { EmptyView() }
  }

  public var body: some View {
    HStack(alignment: .center) {
      Text(title)
        .font(.system(size: 11.5, weight: .bold, design: .default))
        .tracking(0.8)
        .textCase(.uppercase)
        .foregroundStyle(LuminousPalette.ink3(scheme))
      Spacer()
      trailing()
    }
    .padding(.horizontal, 4)
  }
}

/// Bespoke tactile glass switch (no stock UIKit UISwitch chrome).
public struct LuminousGlassSwitch: View {
  @ObservedObject private var l10n = L10nStore.shared
  @Environment(\.colorScheme) private var scheme
  @Binding var isOn: Bool
  var isDisabled: Bool = false
  var accessibilityLabelText: String?

  public init(isOn: Binding<Bool>, isDisabled: Bool = false, label: String? = nil) {
    _isOn = isOn
    self.isDisabled = isDisabled
    self.accessibilityLabelText = label
  }

  public var body: some View {
    let _ = l10n.resolved
    Button {
      guard !isDisabled else { return }
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      withAnimation(.spring(response: 0.26, dampingFraction: 0.72)) {
        isOn.toggle()
      }
    } label: {
      ZStack(alignment: isOn ? .trailing : .leading) {
        Capsule()
          .fill(
            isOn
              ? AnyShapeStyle(LuminousPalette.brandGradient)
              : AnyShapeStyle(
                scheme == .dark
                  ? Color.white.opacity(0.16)
                  : Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.14))
          )
          .overlay(
            Capsule()
              .strokeBorder(LuminousPalette.outerBorder(scheme), lineWidth: 0.8)
          )
          .shadow(
            color: isOn ? LuminousPalette.brandBlue.opacity(0.36) : .clear,
            radius: 8, x: 0, y: 2
          )

        Circle()
          .fill(Color.white)
          .frame(width: 22, height: 22)
          .shadow(color: Color.black.opacity(0.20), radius: 3, x: 0, y: 1.5)
          .padding(3)
      }
      .frame(width: 48, height: 28)
      .opacity(isDisabled ? 0.45 : 1.0)
    }
    .buttonStyle(.plain)
    .disabled(isDisabled)
    .accessibilityLabel(accessibilityLabelText ?? L10n.tr(.toggle))
    .accessibilityValue(isOn ? L10n.tr(.on) : L10n.tr(.off))
    .accessibilityAddTraits(.isButton)
  }
}

/// Tactile glass button styles.
public struct LuminousPrimaryButtonStyle: ButtonStyle {
  var isCompact: Bool = false

  public init(isCompact: Bool = false) {
    self.isCompact = isCompact
  }

  public func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(isCompact ? .caption.weight(.bold) : .callout.weight(.semibold))
      .foregroundStyle(.white)
      .padding(.horizontal, isCompact ? 14 : 18)
      .padding(.vertical, isCompact ? 7 : 12)
      .background(
        LuminousPalette.brandGradient,
        in: RoundedRectangle(cornerRadius: isCompact ? 999 : 14, style: .continuous)
      )
      .overlay(
        RoundedRectangle(cornerRadius: isCompact ? 999 : 14, style: .continuous)
          .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.8)
      )
      .shadow(
        color: LuminousPalette.brandBlue.opacity(configuration.isPressed ? 0.16 : 0.30),
        radius: configuration.isPressed ? 4 : 10, x: 0, y: 4
      )
      .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
      .animation(.spring(response: 0.22, dampingFraction: 0.78), value: configuration.isPressed)
  }
}

public struct LuminousDestructiveButtonStyle: ButtonStyle {
  @Environment(\.colorScheme) private var scheme

  public init() {}

  public func makeBody(configuration: Configuration) -> some View {
    let crimson = LuminousPalette.crimson(scheme)
    configuration.label
      .font(.callout.weight(.semibold))
      .foregroundStyle(.white)
      .padding(.horizontal, 18)
      .padding(.vertical, 12)
      .background(
        LinearGradient(
          colors: [
            crimson,
            Color(red: 220 / 255, green: 38 / 255, blue: 38 / 255),
          ],
          startPoint: .topLeading,
          endPoint: .bottomTrailing
        ),
        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 14, style: .continuous)
          .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.8)
      )
      .shadow(
        color: crimson.opacity(configuration.isPressed ? 0.18 : 0.34),
        radius: configuration.isPressed ? 4 : 10, x: 0, y: 4
      )
      .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
      .animation(.spring(response: 0.22, dampingFraction: 0.78), value: configuration.isPressed)
  }
}

public struct LuminousSecondaryButtonStyle: ButtonStyle {
  @Environment(\.colorScheme) private var scheme
  var isCompact: Bool = false

  public init(isCompact: Bool = false) {
    self.isCompact = isCompact
  }

  public func makeBody(configuration: Configuration) -> some View {
    let radius: CGFloat = isCompact ? 999 : 14
    configuration.label
      .font(isCompact ? .caption.weight(.semibold) : .callout.weight(.semibold))
      .foregroundStyle(LuminousPalette.ink(scheme))
      .padding(.horizontal, isCompact ? 12 : 16)
      .padding(.vertical, isCompact ? 7 : 12)
      .background {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
          .fill(LuminousPalette.pillMuted(scheme))
      }
      .overlay {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
          .strokeBorder(LuminousPalette.outerBorder(scheme), lineWidth: 0.8)
      }
      .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
      .animation(.spring(response: 0.22, dampingFraction: 0.78), value: configuration.isPressed)
  }
}

public struct LuminousGlassTextFieldStyle: ViewModifier {
  @Environment(\.colorScheme) private var scheme

  public func body(content: Content) -> some View {
    content
      .font(.body)
      .foregroundStyle(LuminousPalette.ink(scheme))
      .padding(.horizontal, 14)
      .padding(.vertical, 11)
      .background {
        RoundedRectangle(cornerRadius: 13, style: .continuous)
          .fill(
            scheme == .dark
              ? Color.white.opacity(0.07)
              : Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.045)
          )
      }
      .overlay {
        RoundedRectangle(cornerRadius: 13, style: .continuous)
          .strokeBorder(LuminousPalette.outerBorder(scheme), lineWidth: 0.9)
      }
  }
}

extension View {
  public func luminousTextField() -> some View {
    modifier(LuminousGlassTextFieldStyle())
  }
}

// MARK: - File Type Medallion Badges

/// Pure classification helper for file-type medallions (tested directly in unit tests).
public struct LuminousFileTypeBadge: Equatable, Sendable {
  public enum Tone: Equatable, Sendable {
    case cobalt
    case rose
    case violet
    case amber
    case emerald
    case coral
    case slate
  }

  public let label: String?
  public let systemImage: String
  public let tone: Tone

  public static func classify(name: String, isDirectory: Bool, kind: FileKind)
    -> LuminousFileTypeBadge
  {
    if isDirectory || kind == .folder {
      return LuminousFileTypeBadge(label: nil, systemImage: "folder.fill", tone: .cobalt)
    }
    let ext = VfsPath.fileExtension(name).lowercased()
    switch ext {
    case "pdf":
      return LuminousFileTypeBadge(label: "PDF", systemImage: "doc.richtext", tone: .rose)
    case "flac", "wav", "aiff":
      return LuminousFileTypeBadge(
        label: ext.uppercased(), systemImage: "music.note", tone: .violet)
    case "mp3", "m4a", "aac", "ogg", "opus":
      return LuminousFileTypeBadge(
        label: ext.uppercased(), systemImage: "music.note", tone: .coral)
    case "zip", "jar", "ipa", "apk", "cbz", "epub":
      return LuminousFileTypeBadge(
        label: ext.uppercased(), systemImage: "doc.zipper", tone: .amber)
    case "json", "yaml", "yml", "xml", "toml":
      return LuminousFileTypeBadge(
        label: ext.uppercased(), systemImage: "curlybraces", tone: .emerald)
    case "txt", "md", "log", "csv", "swift", "py", "js", "ts", "html", "css", "sh":
      let short = ext.count <= 4 ? ext.uppercased() : "TXT"
      return LuminousFileTypeBadge(label: short, systemImage: "doc.text", tone: .cobalt)
    case "jpg", "jpeg", "png", "heic", "webp", "gif":
      let short = ext == "jpeg" ? "JPG" : ext.uppercased()
      return LuminousFileTypeBadge(label: short, systemImage: "photo", tone: .coral)
    case "mp4", "mov", "mkv", "webm", "m4v":
      return LuminousFileTypeBadge(
        label: ext.uppercased(), systemImage: "film", tone: .violet)
    default:
      switch kind {
      case .pdf:
        return LuminousFileTypeBadge(label: "PDF", systemImage: "doc.richtext", tone: .rose)
      case .audio:
        return LuminousFileTypeBadge(label: "AUD", systemImage: "music.note", tone: .coral)
      case .video:
        return LuminousFileTypeBadge(label: "VID", systemImage: "film", tone: .violet)
      case .image:
        return LuminousFileTypeBadge(label: "IMG", systemImage: "photo", tone: .coral)
      case .archive:
        return LuminousFileTypeBadge(label: "ZIP", systemImage: "doc.zipper", tone: .amber)
      case .text:
        return LuminousFileTypeBadge(label: "TXT", systemImage: "doc.text", tone: .cobalt)
      default:
        let upper = ext.isEmpty ? nil : String(ext.prefix(4)).uppercased()
        return LuminousFileTypeBadge(label: upper, systemImage: kind.systemImage, tone: .slate)
      }
    }
  }
}

public struct LuminousFileMedallion: View {
  @Environment(\.colorScheme) private var scheme
  let badge: LuminousFileTypeBadge
  var size: CGFloat = 40

  public init(node: VfsNode, size: CGFloat = 40) {
    self.badge = LuminousFileTypeBadge.classify(
      name: node.name, isDirectory: node.isDirectory, kind: node.kind)
    self.size = size
  }

  public init(name: String, isDirectory: Bool, kind: FileKind, size: CGFloat = 40) {
    self.badge = LuminousFileTypeBadge.classify(name: name, isDirectory: isDirectory, kind: kind)
    self.size = size
  }

  public init(badge: LuminousFileTypeBadge, size: CGFloat = 40) {
    self.badge = badge
    self.size = size
  }

  private var colors: (bg: Color, fg: Color) {
    switch badge.tone {
    case .cobalt:
      return (
        LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.22 : 0.14),
        scheme == .dark
          ? Color(red: 147 / 255, green: 197 / 255, blue: 253 / 255)
          : Color(red: 37 / 255, green: 99 / 255, blue: 235 / 255)
      )
    case .rose:
      return (
        Color(red: 244 / 255, green: 63 / 255, blue: 94 / 255).opacity(
          scheme == .dark ? 0.22 : 0.14),
        scheme == .dark
          ? Color(red: 253 / 255, green: 164 / 255, blue: 175 / 255)
          : Color(red: 225 / 255, green: 29 / 255, blue: 72 / 255)
      )
    case .violet:
      return (
        LuminousPalette.violet.opacity(scheme == .dark ? 0.22 : 0.15),
        scheme == .dark
          ? Color(red: 196 / 255, green: 181 / 255, blue: 253 / 255)
          : Color(red: 124 / 255, green: 58 / 255, blue: 237 / 255)
      )
    case .amber:
      return (
        LuminousPalette.amber.opacity(scheme == .dark ? 0.22 : 0.16),
        scheme == .dark
          ? Color(red: 252 / 255, green: 211 / 255, blue: 77 / 255)
          : Color(red: 217 / 255, green: 119 / 255, blue: 6 / 255)
      )
    case .emerald:
      return (
        LuminousPalette.emerald.opacity(scheme == .dark ? 0.22 : 0.15),
        scheme == .dark
          ? Color(red: 110 / 255, green: 231 / 255, blue: 183 / 255)
          : Color(red: 5 / 255, green: 150 / 255, blue: 105 / 255)
      )
    case .coral:
      return (
        LuminousPalette.coral.opacity(scheme == .dark ? 0.22 : 0.16),
        scheme == .dark
          ? Color(red: 253 / 255, green: 186 / 255, blue: 116 / 255)
          : Color(red: 234 / 255, green: 88 / 255, blue: 12 / 255)
      )
    case .slate:
      return (
        LuminousPalette.pillMuted(scheme),
        LuminousPalette.ink2(scheme)
      )
    }
  }

  public var body: some View {
    let pair = colors
    let radius = size * 0.30
    ZStack {
      RoundedRectangle(cornerRadius: radius, style: .continuous)
        .fill(pair.bg)
      RoundedRectangle(cornerRadius: radius, style: .continuous)
        .strokeBorder(Color.white.opacity(scheme == .dark ? 0.12 : 0.55), lineWidth: 0.75)

      if let text = badge.label, !text.isEmpty {
        Text(text)
          .font(.system(size: max(9, size * 0.24), weight: .heavy, design: .monospaced))
          .foregroundStyle(pair.fg)
          .lineLimit(1)
          .minimumScaleFactor(0.7)
          .padding(.horizontal, 3)
      } else {
        Image(systemName: badge.systemImage)
          .font(.system(size: size * 0.44, weight: .semibold))
          .foregroundStyle(pair.fg)
      }
    }
    .frame(width: size, height: size)
  }
}

// MARK: - Animated Storage Capacity Ring & Sonar Radar

public struct LuminousStorageRing: View {
  @ObservedObject private var l10n = L10nStore.shared
  @Environment(\.colorScheme) private var scheme
  let fraction: Double
  var size: CGFloat = 70
  @State private var animatedFraction: Double = 0

  public init(fraction: Double, size: CGFloat = 70) {
    self.fraction = min(max(0, fraction), 1)
    self.size = size
  }

  private var percentText: String {
    "\(Int((fraction * 100).rounded()))%"
  }

  public var body: some View {
    ZStack {
      Circle()
        .stroke(LuminousPalette.pillMuted(scheme), lineWidth: 6.5)

      Circle()
        .trim(from: 0, to: animatedFraction)
        .stroke(
          fraction > 0.9
            ? AnyShapeStyle(
              LinearGradient(
                colors: [LuminousPalette.crimson(scheme), LuminousPalette.coral],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
              ))
            : AnyShapeStyle(LuminousPalette.brandGradient),
          style: StrokeStyle(lineWidth: 6.5, lineCap: .round)
        )
        .rotationEffect(.degrees(-90))
        .shadow(
          color: (fraction > 0.9 ? LuminousPalette.crimson(scheme) : LuminousPalette.brandBlue)
            .opacity(0.28),
          radius: 4, x: 0, y: 1
        )

      VStack(spacing: 1) {
        let _ = l10n.resolved
        Text(percentText)
          .font(.system(size: size * 0.23, weight: .bold, design: .rounded))
          .monospacedDigit()
          .foregroundStyle(LuminousPalette.ink(scheme))
        Text(L10n.tr(.storageUsedCaps))
          .font(.system(size: max(7.5, size * 0.115), weight: .bold))
          .tracking(0.5)
          .foregroundStyle(LuminousPalette.ink3(scheme))
      }
    }
    .frame(width: size, height: size)
    .onAppear {
      withAnimation(.spring(response: 0.75, dampingFraction: 0.82)) {
        animatedFraction = fraction
      }
    }
    .onChange(of: fraction) { _, newValue in
      withAnimation(.spring(response: 0.55, dampingFraction: 0.82)) {
        animatedFraction = newValue
      }
    }
  }
}

public struct LuminousSonarBeacon: View {
  @Environment(\.colorScheme) private var scheme
  let isActive: Bool
  @State private var pulse = false

  public init(isActive: Bool) {
    self.isActive = isActive
  }

  public var body: some View {
    ZStack {
      ForEach(0..<3, id: \.self) { idx in
        Circle()
          .stroke(
            LuminousPalette.brandBlue.opacity(isActive ? 0.45 : 0.16),
            lineWidth: 1.4
          )
          .scaleEffect(isActive && pulse ? 1.18 : 0.38)
          .opacity(isActive ? (pulse ? 0.0 : 0.82) : 0.25)
          .animation(
            isActive
              ? .easeOut(duration: 2.6)
                .repeatForever(autoreverses: false)
                .delay(Double(idx) * 0.85)
              : .easeOut(duration: 0.2),
            value: pulse
          )
      }

      Circle()
        .fill(
          isActive
            ? AnyShapeStyle(LuminousPalette.brandGradient)
            : AnyShapeStyle(LuminousPalette.ink4(scheme))
        )
        .frame(width: 14, height: 14)
        .shadow(
          color: isActive ? LuminousPalette.brandBlue.opacity(0.55) : .clear,
          radius: 8, x: 0, y: 0
        )
    }
    .frame(width: 44, height: 44)
    .onAppear {
      if isActive { pulse = true }
    }
    .onChange(of: isActive) { _, active in
      pulse = active
    }
  }
}

// MARK: - Floating Frosted-Glass Capsule Bottom Dock

public enum LuminousMainTab: Int, CaseIterable, Identifiable {
  case browse = 0
  case transfer = 1
  case settings = 2

  public var id: Int { rawValue }

  public var title: String {
    switch self {
    case .browse: return L10n.tr(.tabBrowse)
    case .transfer: return L10n.tr(.tabTransfer)
    case .settings: return L10n.tr(.tabSettings)
    }
  }

  public var systemImage: String {
    switch self {
    case .browse: return "folder"
    case .transfer: return "arrow.up.arrow.down"
    case .settings: return "gearshape"
    }
  }

  public var activeSystemImage: String {
    switch self {
    case .browse: return "folder.fill"
    case .transfer: return "arrow.up.arrow.down"
    case .settings: return "gearshape.fill"
    }
  }
}

public struct LuminousFloatingTabDock: View {
  @ObservedObject private var l10n = L10nStore.shared
  @Environment(\.colorScheme) private var scheme
  @Binding var selection: Int
  @Namespace private var activePillNS

  public init(selection: Binding<Int>) {
    _selection = selection
  }

  public var body: some View {
    let _ = l10n.resolved
    HStack(spacing: 4) {
      ForEach(LuminousMainTab.allCases) { tab in
        let isActive = selection == tab.rawValue
        Button {
          if selection != tab.rawValue {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(.spring(response: 0.30, dampingFraction: 0.78)) {
              selection = tab.rawValue
            }
          }
        } label: {
          VStack(spacing: 3) {
            Image(systemName: isActive ? tab.activeSystemImage : tab.systemImage)
              .font(.system(size: 16.5, weight: isActive ? .semibold : .medium))
            Text(tab.title)
              .font(.system(size: 10.5, weight: .semibold))
          }
          .foregroundStyle(
            isActive ? LuminousPalette.brandAccentText(scheme) : LuminousPalette.ink3(scheme)
          )
          .frame(maxWidth: .infinity)
          .frame(height: 48)
          .background {
            if isActive {
              Capsule()
                .fill(
                  LinearGradient(
                    colors: [
                      LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.24 : 0.16),
                      LuminousPalette.brandIndigo.opacity(scheme == .dark ? 0.22 : 0.15),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                  )
                )
                .overlay(
                  Capsule()
                    .strokeBorder(
                      Color.white.opacity(scheme == .dark ? 0.16 : 0.65),
                      lineWidth: 0.8
                    )
                )
                .matchedGeometryEffect(id: "luminousActiveTab", in: activePillNS)
            }
          }
          .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
      }
    }
    .padding(5)
    .background {
      ZStack {
        Capsule().fill(.ultraThinMaterial)
        Capsule().fill(LuminousPalette.dockFill(scheme))
      }
    }
    .overlay {
      Capsule()
        .strokeBorder(LuminousPalette.outerBorder(scheme), lineWidth: 0.85)
    }
    .overlay {
      Capsule()
        .inset(by: 0.5)
        .strokeBorder(LuminousPalette.specularRim(scheme), lineWidth: 1)
    }
    .shadow(
      color: scheme == .dark
        ? Color.black.opacity(0.48)
        : Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.11),
      radius: 20, x: 0, y: 10
    )
    .padding(.horizontal, 18)
    .padding(.bottom, 6)
  }
}

/// Reusable Luminous Glass segmented capsule control matching `LuminousFloatingTabDock`'s
/// cobalt/indigo gradient active pill and `.matchedGeometryEffect` spring motion.
public struct LuminousSegmentedCapsule<Option: Hashable & Identifiable>: View {
  @Environment(\.colorScheme) private var scheme
  let options: [Option]
  @Binding var selection: Option
  let titleForOption: (Option) -> String
  @Namespace private var pillNS

  public init(
    options: [Option],
    selection: Binding<Option>,
    titleForOption: @escaping (Option) -> String
  ) {
    self.options = options
    _selection = selection
    self.titleForOption = titleForOption
  }

  public var body: some View {
    HStack(spacing: 3) {
      ForEach(options) { option in
        let isActive = selection == option
        Button {
          if selection != option {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
              selection = option
            }
          }
        } label: {
          Text(titleForOption(option))
            .font(.caption.weight(isActive ? .bold : .semibold))
            .foregroundStyle(
              isActive ? LuminousPalette.brandAccentText(scheme) : LuminousPalette.ink3(scheme)
            )
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background {
              if isActive {
                Capsule()
                  .fill(
                    LinearGradient(
                      colors: [
                        LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.24 : 0.16),
                        LuminousPalette.brandIndigo.opacity(scheme == .dark ? 0.22 : 0.15),
                      ],
                      startPoint: .topLeading,
                      endPoint: .bottomTrailing
                    )
                  )
                  .overlay(
                    Capsule()
                      .strokeBorder(
                        Color.white.opacity(scheme == .dark ? 0.16 : 0.65),
                        lineWidth: 0.8
                      )
                  )
                  .matchedGeometryEffect(id: "luminousSegmentedPill", in: pillNS)
              }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
      }
    }
    .padding(3)
    .luminousGlassCard(cornerRadius: 999, emphasis: .standard, shadowRadius: 5)
  }
}

/// Shared UI chrome state for coordinating the floating main tab dock and bespoke global modals.
@MainActor
public final class LuminousChromeState: ObservableObject {
  @Published public var hideMainDock = false
  @Published public var activeConfirm: LuminousConfirmModalState?
  @Published public var activeInput: LuminousInputModalState?
  @Published public var activeActionSheet: LuminousActionSheetState?

  private var confirmAction: (() -> Void)?
  private var inputSubmitAction: ((String, Bool) -> Void)?

  public init() {}

  public func presentConfirm(
    _ state: LuminousConfirmModalState,
    onConfirm: @escaping () -> Void
  ) {
    confirmAction = onConfirm
    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
      activeConfirm = state
    }
  }

  public func dismissConfirm() {
    confirmAction = nil
    withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
      activeConfirm = nil
    }
  }

  public func executeConfirm() {
    let action = confirmAction
    confirmAction = nil
    withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
      activeConfirm = nil
    }
    action?()
  }

  public func presentInput(
    _ state: LuminousInputModalState,
    onSubmit: @escaping (String, Bool) -> Void
  ) {
    inputSubmitAction = onSubmit
    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
      activeInput = state
    }
  }

  public func dismissInput() {
    inputSubmitAction = nil
    withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
      activeInput = nil
    }
  }

  public func executeInput(text: String, toggleValue: Bool) {
    let action = inputSubmitAction
    inputSubmitAction = nil
    withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
      activeInput = nil
    }
    action?(text, toggleValue)
  }

  public func presentActionSheet(_ state: LuminousActionSheetState) {
    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
      activeActionSheet = state
    }
  }

  public func dismissActionSheet() {
    withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
      activeActionSheet = nil
    }
  }
}

// MARK: - Bespoke Swipe-to-Reveal Gesture Engine (Zero Stock List Swipe Boxes)

/// Pure swipe math isolated for deterministic unit testing and silky vertical-scroll coexistence.
public enum SwipeGestureMath {
  public static let defaultMinimumDistance: CGFloat = 12
  public static let defaultDominanceRatio: CGFloat = 1.25

  /// Returns true only when a drag is unmistakably horizontal, so vertical `ScrollView` pans are
  /// NEVER hijacked.
  public static func isHorizontalDominant(
    dx: CGFloat,
    dy: CGFloat,
    minimumDistance: CGFloat = defaultMinimumDistance,
    dominanceRatio: CGFloat = defaultDominanceRatio
  ) -> Bool {
    let absX = abs(dx)
    let absY = abs(dy)
    guard absX >= minimumDistance else { return false }
    return absX > absY * dominanceRatio
  }

  /// Returns true when a UIKit pan recognizer's initial velocity should claim horizontal row swipe
  /// rather than letting the enclosing `UIScrollView` scroll vertically or navigate back.
  public static func shouldBeginHorizontalPan(
    velocityX: CGFloat,
    velocityY: CGFloat,
    isOpen: Bool,
    dominanceRatio: CGFloat = defaultDominanceRatio
  ) -> Bool {
    let absX = abs(velocityX)
    let absY = abs(velocityY)
    guard absX > 0, absX > absY * dominanceRatio else { return false }
    return isOpen || velocityX < 0
  }

  /// Clamps drag translation with subtle rubber-band resistance past `0` or `-revealWidth`.
  public static func clampedOffset(
    translationX: CGFloat,
    startOffset: CGFloat,
    revealWidth: CGFloat
  ) -> CGFloat {
    guard revealWidth > 0 else { return 0 }
    let raw = startOffset + translationX
    if raw > 0 {
      return min(18, raw * 0.18)
    }
    if raw < -revealWidth {
      let extra = -revealWidth - raw
      return -revealWidth - min(28, extra * 0.24)
    }
    return raw
  }

  /// Decides whether releasing a drag should snap open or spring back closed.
  public static func shouldSnapOpen(
    currentOffset: CGFloat,
    predictedEndOffset: CGFloat,
    revealWidth: CGFloat
  ) -> Bool {
    guard revealWidth > 0 else { return false }
    let openThreshold = -revealWidth * 0.42
    let flickThreshold = -revealWidth * 0.65
    return currentOffset <= openThreshold || predictedEndOffset <= flickThreshold
  }

  /// Computes total reveal tray width for `actionCount` floating frosted action pills.
  public static func revealWidth(
    actionCount: Int,
    buttonWidth: CGFloat = 68,
    spacing: CGFloat = 8,
    leadingGap: CGFloat = 8
  ) -> CGFloat {
    guard actionCount > 0 else { return 0 }
    return leadingGap + CGFloat(actionCount) * buttonWidth + CGFloat(actionCount - 1) * spacing
  }
}

/// Ensures only one `LuminousSwipeRow` is open at a time across a scroll view.
@MainActor
public final class SwipeRowCoordinator: ObservableObject {
  @Published public private(set) var openRowId: String?

  public init() {}

  public func isOpen(_ id: String) -> Bool {
    openRowId == id
  }

  public func open(_ id: String) {
    if openRowId != id {
      openRowId = id
    }
  }

  public func close(id: String? = nil) {
    if let id {
      if openRowId == id { openRowId = nil }
    } else if openRowId != nil {
      openRowId = nil
    }
  }
}

public enum LuminousSwipeTint: Equatable, Sendable {
  case cobalt
  case amber
  case crimson
  case neutral
}

public struct LuminousSwipeAction: Identifiable {
  public let id: String
  public let title: String
  public let systemImage: String
  public let tint: LuminousSwipeTint
  public let action: () -> Void

  public init(
    id: String? = nil,
    title: String,
    systemImage: String,
    tint: LuminousSwipeTint = .cobalt,
    action: @escaping () -> Void
  ) {
    self.id = id ?? title
    self.title = title
    self.systemImage = systemImage
    self.tint = tint
    self.action = action
  }
}

/// Custom frosted-glass swipeable card row revealing floating rounded glass action pills.
public struct LuminousSwipeRow<Content: View>: View {
  @Environment(\.colorScheme) private var scheme
  let id: String
  @ObservedObject var coordinator: SwipeRowCoordinator
  let actions: [LuminousSwipeAction]
  var isSwipeEnabled: Bool = true
  var cornerRadius: CGFloat = 16
  let onTap: (() -> Void)?
  @ViewBuilder let content: () -> Content

  @State private var offsetX: CGFloat = 0
  @State private var dragStartOffset: CGFloat?
  @State private var axisLock: AxisLock = .undecided
  @State private var didHapticOnSnap = false

  private enum AxisLock {
    case undecided
    case horizontal
    case vertical
  }

  private let buttonWidth: CGFloat = 68
  private let buttonSpacing: CGFloat = 8
  private let leadingGap: CGFloat = 8

  private var revealWidth: CGFloat {
    SwipeGestureMath.revealWidth(
      actionCount: actions.count,
      buttonWidth: buttonWidth,
      spacing: buttonSpacing,
      leadingGap: leadingGap
    )
  }

  private var revealProgress: CGFloat {
    guard revealWidth > 0 else { return 0 }
    return min(1, max(0, -offsetX / revealWidth))
  }

  public init(
    id: String,
    coordinator: SwipeRowCoordinator,
    actions: [LuminousSwipeAction],
    isSwipeEnabled: Bool = true,
    cornerRadius: CGFloat = 16,
    onTap: (() -> Void)? = nil,
    @ViewBuilder content: @escaping () -> Content
  ) {
    self.id = id
    self.coordinator = coordinator
    self.actions = actions
    self.isSwipeEnabled = isSwipeEnabled
    self.cornerRadius = cornerRadius
    self.onTap = onTap
    self.content = content
  }

  public var body: some View {
    ZStack(alignment: .trailing) {
      swipeableContent
        .offset(x: offsetX)
        .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .onTapGesture {
          if coordinator.isOpen(id) || offsetX < -4 {
            closeAnimated()
          } else if coordinator.openRowId != nil {
            coordinator.close()
          } else {
            onTap?()
          }
        }
        .zIndex(1)

      if isSwipeEnabled && !actions.isEmpty && offsetX < -1 {
        let visibleTrayWidth = max(0, -offsetX - leadingGap + 2)
        HStack(spacing: buttonSpacing) {
          ForEach(actions) { item in
            swipeActionPill(item)
          }
        }
        .padding(.leading, leadingGap)
        .opacity(Double(min(1, revealProgress * 1.35)))
        .scaleEffect(0.88 + 0.12 * revealProgress, anchor: .trailing)
        .mask(alignment: .trailing) {
          Rectangle()
            .frame(width: visibleTrayWidth)
        }
        .allowsHitTesting(offsetX < -20)
        .zIndex(2)
      }
    }
    .onChange(of: coordinator.openRowId) { _, newOpenId in
      if newOpenId != id && offsetX != 0 {
        withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
          offsetX = 0
        }
      }
    }
  }

  @ViewBuilder
  private var swipeableContent: some View {
    let swipeActive = isSwipeEnabled && !actions.isEmpty
    if #available(iOS 18.0, *) {
      content()
        .gesture(
          HorizontalSwipePanGesture(
            isEnabled: swipeActive,
            isOpen: { coordinator.isOpen(id) || offsetX < -4 },
            onBegan: {
              dragStartOffset = offsetX
              didHapticOnSnap = false
              if coordinator.openRowId != nil && coordinator.openRowId != id {
                coordinator.close()
              }
            },
            onChanged: { dx in
              let base = dragStartOffset ?? offsetX
              offsetX = SwipeGestureMath.clampedOffset(
                translationX: dx,
                startOffset: base,
                revealWidth: revealWidth
              )
            },
            onEnded: { dx, vx in
              let base = dragStartOffset ?? 0
              dragStartOffset = nil
              let predicted = base + dx + vx * 0.18
              finishSwipe(predictedEndOffset: predicted)
            }
          )
        )
    } else {
      content()
        .simultaneousGesture(
          swipeActive ? fallbackDragGesture : nil
        )
    }
  }

  private func finishSwipe(predictedEndOffset: CGFloat) {
    let open = SwipeGestureMath.shouldSnapOpen(
      currentOffset: offsetX,
      predictedEndOffset: predictedEndOffset,
      revealWidth: revealWidth
    )
    if open {
      if !didHapticOnSnap && !coordinator.isOpen(id) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        didHapticOnSnap = true
      }
      coordinator.open(id)
      withAnimation(.spring(response: 0.32, dampingFraction: 0.78)) {
        offsetX = -revealWidth
      }
    } else {
      closeAnimated()
    }
  }

  private var fallbackDragGesture: some Gesture {
    DragGesture(minimumDistance: SwipeGestureMath.defaultMinimumDistance, coordinateSpace: .local)
      .onChanged { value in
        let dx = value.translation.width
        let dy = value.translation.height

        if axisLock == .undecided {
          if SwipeGestureMath.isHorizontalDominant(dx: dx, dy: dy) {
            guard coordinator.isOpen(id) || offsetX < -4 || dx < 0 else {
              axisLock = .vertical
              return
            }
            axisLock = .horizontal
            dragStartOffset = offsetX
            didHapticOnSnap = false
            if coordinator.openRowId != nil && coordinator.openRowId != id {
              coordinator.close()
            }
          } else if abs(dy) >= SwipeGestureMath.defaultMinimumDistance {
            axisLock = .vertical
          }
        }

        guard axisLock == .horizontal else { return }
        let base = dragStartOffset ?? 0
        offsetX = SwipeGestureMath.clampedOffset(
          translationX: dx,
          startOffset: base,
          revealWidth: revealWidth
        )
      }
      .onEnded { value in
        defer {
          axisLock = .undecided
          dragStartOffset = nil
        }
        guard axisLock == .horizontal else { return }
        let base = dragStartOffset ?? 0
        finishSwipe(predictedEndOffset: base + value.predictedEndTranslation.width)
      }
  }

  private func closeAnimated() {
    coordinator.close(id: id)
    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
      offsetX = 0
    }
  }

  private func swipeActionPill(_ item: LuminousSwipeAction) -> some View {
    let style = pillStyle(for: item.tint)
    let pillShape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    return Button {
      UIImpactFeedbackGenerator(style: item.tint == .crimson ? .medium : .light).impactOccurred()
      closeAnimated()
      item.action()
    } label: {
      VStack(spacing: 4) {
        Image(systemName: item.systemImage)
          .font(.system(size: 16, weight: .semibold))
        Text(item.title)
          .font(.system(size: 10.5, weight: .semibold))
          .lineLimit(1)
      }
      .foregroundStyle(style.fg)
      .frame(width: buttonWidth)
      .frame(maxHeight: .infinity)
      .background {
        ZStack {
          pillShape.fill(.ultraThinMaterial)
          pillShape.fill(style.bg)
        }
      }
      .overlay {
        pillShape.strokeBorder(style.border, lineWidth: 0.9)
      }
      .overlay {
        pillShape
          .inset(by: 0.5)
          .strokeBorder(
            LinearGradient(
              colors: [Color.white.opacity(scheme == .dark ? 0.18 : 0.75), .clear],
              startPoint: .top,
              endPoint: .bottom
            ),
            lineWidth: 0.9
          )
      }
      .clipShape(pillShape)
      .shadow(color: style.shadow, radius: 8, x: 0, y: 4)
    }
    .buttonStyle(.plain)
    .accessibilityLabel(item.title)
  }

  private func pillStyle(for tint: LuminousSwipeTint)
    -> (bg: Color, fg: Color, border: Color, shadow: Color)
  {
    switch tint {
    case .crimson:
      let c = LuminousPalette.crimson(scheme)
      return (
        c.opacity(scheme == .dark ? 0.28 : 0.18),
        scheme == .dark
          ? Color(red: 254 / 255, green: 202 / 255, blue: 202 / 255)
          : Color(red: 220 / 255, green: 38 / 255, blue: 38 / 255),
        c.opacity(scheme == .dark ? 0.45 : 0.34),
        c.opacity(0.18)
      )
    case .cobalt:
      let c = LuminousPalette.brandBlue
      return (
        c.opacity(scheme == .dark ? 0.26 : 0.16),
        LuminousPalette.brandAccentText(scheme),
        c.opacity(scheme == .dark ? 0.42 : 0.30),
        c.opacity(0.15)
      )
    case .amber:
      let c = LuminousPalette.amber
      return (
        c.opacity(scheme == .dark ? 0.24 : 0.16),
        scheme == .dark
          ? Color(red: 253 / 255, green: 230 / 255, blue: 138 / 255)
          : Color(red: 180 / 255, green: 83 / 255, blue: 9 / 255),
        c.opacity(scheme == .dark ? 0.40 : 0.30),
        c.opacity(0.14)
      )
    case .neutral:
      return (
        LuminousPalette.glassFill(scheme, emphasis: .strong),
        LuminousPalette.ink(scheme),
        LuminousPalette.outerBorder(scheme),
        LuminousPalette.cardShadow(scheme)
      )
    }
  }
}

/// UIKit pan recognizer that only begins on horizontal row swipes so vertical `ScrollView`
/// scrolling and interactive back-swipe navigation are never blocked.
@available(iOS 18.0, *)
private struct HorizontalSwipePanGesture: UIGestureRecognizerRepresentable {
  let isEnabled: Bool
  let isOpen: () -> Bool
  let onBegan: () -> Void
  let onChanged: (CGFloat) -> Void
  let onEnded: (CGFloat, CGFloat) -> Void

  func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
    Coordinator(isEnabled: isEnabled, isOpen: isOpen)
  }

  func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
    let pan = UIPanGestureRecognizer()
    pan.cancelsTouchesInView = true
    pan.delegate = context.coordinator
    return pan
  }

  func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
    context.coordinator.isEnabled = isEnabled
    context.coordinator.isOpen = isOpen
    recognizer.isEnabled = isEnabled
  }

  func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
    let dx = recognizer.translation(in: recognizer.view).x
    let vx = recognizer.velocity(in: recognizer.view).x
    switch recognizer.state {
    case .began:
      onBegan()
      onChanged(dx)
    case .changed:
      onChanged(dx)
    case .ended, .cancelled, .failed:
      onEnded(dx, vx)
    default:
      break
    }
  }

  final class Coordinator: NSObject, UIGestureRecognizerDelegate {
    var isEnabled: Bool
    var isOpen: () -> Bool

    init(isEnabled: Bool, isOpen: @escaping () -> Bool) {
      self.isEnabled = isEnabled
      self.isOpen = isOpen
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
      guard isEnabled, let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
      let v = pan.velocity(in: pan.view)
      return SwipeGestureMath.shouldBeginHorizontalPan(
        velocityX: v.x, velocityY: v.y, isOpen: isOpen())
    }

    func gestureRecognizer(
      _ gestureRecognizer: UIGestureRecognizer,
      shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
      false
    }

    func gestureRecognizer(
      _ gestureRecognizer: UIGestureRecognizer,
      shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
      (otherGestureRecognizer is UIPanGestureRecognizer)
        && !(otherGestureRecognizer is UIScreenEdgePanGestureRecognizer)
    }
  }
}

// MARK: - Bespoke Luminous Glass Modals (Zero Stock .alert / .confirmationDialog)

public struct LuminousConfirmModalState: Equatable, Identifiable, Sendable {
  public let id: UUID
  public var title: String
  public var message: String
  public var targetTitle: String?
  public var targetSubtitle: String?
  public var targetBadge: LuminousFileTypeBadge?
  public var confirmTitle: String
  public var cancelTitle: String
  public var isDestructive: Bool

  public init(
    id: UUID = UUID(),
    title: String,
    message: String,
    targetTitle: String? = nil,
    targetSubtitle: String? = nil,
    targetBadge: LuminousFileTypeBadge? = nil,
    confirmTitle: String? = nil,
    cancelTitle: String? = nil,
    isDestructive: Bool = true
  ) {
    self.id = id
    self.title = title
    self.message = message
    self.targetTitle = targetTitle
    self.targetSubtitle = targetSubtitle
    self.targetBadge = targetBadge
    self.confirmTitle = confirmTitle ?? L10n.tr(.delete)
    self.cancelTitle = cancelTitle ?? L10n.tr(.cancel)
    self.isDestructive = isDestructive
  }

  /// Helper building a consistent Luminous confirmation state for single or batch file deletion.
  public static func forFileDeletion(
    nodes: [VfsNode], isGoogleDrive: Bool, isICloud: Bool = false
  ) -> LuminousConfirmModalState {
    let body: String
    if isICloud {
      body = L10n.tr(.deleteBodyICloud)
    } else if isGoogleDrive {
      body = L10n.tr(.deleteBodyDrive)
    } else {
      body = L10n.tr(.deleteBodyPermanent)
    }
    if let single = nodes.first, nodes.count == 1 {
      var subParts: [String] = []
      if single.isDirectory {
        subParts.append(L10n.tr(.folder))
      } else if single.size >= 0 {
        subParts.append(ByteFormat.string(single.size))
      }
      subParts.append(VfsPath.parent(single.path))
      return LuminousConfirmModalState(
        title: single.isDirectory ? L10n.tr(.deleteFolderTitle) : L10n.tr(.deleteFileTitle),
        message: body,
        targetTitle: single.name,
        targetSubtitle: subParts.joined(separator: " · "),
        targetBadge: LuminousFileTypeBadge.classify(
          name: single.name, isDirectory: single.isDirectory, kind: single.kind),
        confirmTitle: L10n.tr(.delete),
        cancelTitle: L10n.tr(.cancel),
        isDestructive: true
      )
    }
    let count = nodes.count
    let previewNames = nodes.prefix(2).map(\.name).joined(separator: ", ")
    let extra = count > 2 ? L10n.fmt(.deleteMoreFmt, count - 2) : ""
    let totalBytes = nodes.filter { !$0.isDirectory && $0.size >= 0 }.reduce(Int64(0)) {
      $0 + $1.size
    }
    let subtitle =
      totalBytes > 0
      ? L10n.fmt(.deleteItemsCountSizeFmt, count, ByteFormat.string(totalBytes))
      : L10n.fmt(.deleteItemsSelectedFmt, count)
    return LuminousConfirmModalState(
      title: L10n.fmt(.deleteItemsTitleFmt, count),
      message: body,
      targetTitle: previewNames.isEmpty
        ? L10n.fmt(.deleteSelectedItemsFmt, count) : "\(previewNames)\(extra)",
      targetSubtitle: subtitle,
      targetBadge: LuminousFileTypeBadge(label: "\(count)", systemImage: "doc.on.doc", tone: .rose),
      confirmTitle: L10n.fmt(.deleteItemsConfirmFmt, count),
      cancelTitle: L10n.tr(.cancel),
      isDestructive: true
    )
  }
}

public struct LuminousInputModalState: Equatable, Identifiable, Sendable {
  public let id: UUID
  public var title: String
  public var message: String?
  public var placeholder: String
  public var initialValue: String
  public var submitTitle: String
  public var cancelTitle: String
  public var isNumeric: Bool
  public var toggleTitle: String?
  public var initialToggleValue: Bool
  public var iconSystemName: String

  public init(
    id: UUID = UUID(),
    title: String,
    message: String? = nil,
    placeholder: String,
    initialValue: String = "",
    submitTitle: String? = nil,
    cancelTitle: String? = nil,
    isNumeric: Bool = false,
    toggleTitle: String? = nil,
    initialToggleValue: Bool = false,
    iconSystemName: String = "pencil"
  ) {
    self.id = id
    self.title = title
    self.message = message
    self.placeholder = placeholder
    self.initialValue = initialValue
    self.submitTitle = submitTitle ?? L10n.tr(.save)
    self.cancelTitle = cancelTitle ?? L10n.tr(.cancel)
    self.isNumeric = isNumeric
    self.toggleTitle = toggleTitle
    self.initialToggleValue = initialToggleValue
    self.iconSystemName = iconSystemName
  }

  public static func isSubmittable(_ value: String) -> Bool {
    !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }
}

public struct LuminousActionSheetOption: Identifiable {
  public let id: String
  public let title: String
  public let subtitle: String?
  public let systemImage: String
  public let isDestructive: Bool
  public let action: () -> Void

  public init(
    id: String? = nil,
    title: String,
    subtitle: String? = nil,
    systemImage: String,
    isDestructive: Bool = false,
    action: @escaping () -> Void
  ) {
    self.id = id ?? title
    self.title = title
    self.subtitle = subtitle
    self.systemImage = systemImage
    self.isDestructive = isDestructive
    self.action = action
  }
}

public struct LuminousActionSheetState: Identifiable {
  public let id = UUID()
  public let title: String
  public let message: String?
  public let options: [LuminousActionSheetOption]

  public init(title: String, message: String? = nil, options: [LuminousActionSheetOption]) {
    self.title = title
    self.message = message
    self.options = options
  }
}

/// Floating frosted-glass confirmation dialog with target preview pill.
public struct LuminousConfirmOverlay: View {
  @Environment(\.colorScheme) private var scheme
  let state: LuminousConfirmModalState
  let onConfirm: () -> Void
  let onCancel: () -> Void

  public init(
    state: LuminousConfirmModalState,
    onConfirm: @escaping () -> Void,
    onCancel: @escaping () -> Void
  ) {
    self.state = state
    self.onConfirm = onConfirm
    self.onCancel = onCancel
  }

  public var body: some View {
    ZStack {
      Color.black.opacity(scheme == .dark ? 0.56 : 0.34)
        .ignoresSafeArea()
        .onTapGesture { onCancel() }

      VStack(spacing: 16) {
        if let targetTitle = state.targetTitle {
          HStack(spacing: 11) {
            if let badge = state.targetBadge {
              LuminousFileMedallion(badge: badge, size: 38)
            } else {
              ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                  .fill(
                    (state.isDestructive
                      ? LuminousPalette.crimson(scheme) : LuminousPalette.brandBlue)
                      .opacity(0.16)
                  )
                Image(systemName: state.isDestructive ? "trash.fill" : "exclamationmark.circle")
                  .font(.system(size: 16, weight: .semibold))
                  .foregroundStyle(
                    state.isDestructive
                      ? LuminousPalette.crimson(scheme)
                      : LuminousPalette.brandAccentText(scheme)
                  )
              }
              .frame(width: 38, height: 38)
            }

            VStack(alignment: .leading, spacing: 2) {
              Text(targetTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(LuminousPalette.ink(scheme))
                .lineLimit(1)
                .truncationMode(.middle)
              if let sub = state.targetSubtitle, !sub.isEmpty {
                Text(sub)
                  .font(.caption)
                  .foregroundStyle(LuminousPalette.ink3(scheme))
                  .lineLimit(1)
                  .truncationMode(.middle)
              }
            }
            Spacer(minLength: 0)
          }
          .padding(10)
          .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
              .fill(LuminousPalette.pillMuted(scheme))
          }
          .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
              .strokeBorder(LuminousPalette.outerBorder(scheme), lineWidth: 0.75)
          }
        }

        VStack(spacing: 6) {
          Text(state.title)
            .font(.headline.weight(.bold))
            .foregroundStyle(LuminousPalette.ink(scheme))
            .multilineTextAlignment(.center)
          Text(state.message)
            .font(.subheadline)
            .foregroundStyle(LuminousPalette.ink2(scheme))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 4)

        VStack(spacing: 9) {
          if state.isDestructive {
            Button {
              UIImpactFeedbackGenerator(style: .medium).impactOccurred()
              onConfirm()
            } label: {
              HStack(spacing: 7) {
                Image(systemName: "trash.fill")
                  .font(.subheadline.weight(.semibold))
                Text(state.confirmTitle)
              }
              .frame(maxWidth: .infinity)
            }
            .buttonStyle(LuminousDestructiveButtonStyle())
          } else {
            Button {
              onConfirm()
            } label: {
              Text(state.confirmTitle)
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(LuminousPrimaryButtonStyle())
          }

          Button {
            onCancel()
          } label: {
            Text(state.cancelTitle)
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(LuminousSecondaryButtonStyle())
        }
      }
      .padding(20)
      .frame(maxWidth: 332)
      .luminousGlassCard(cornerRadius: 26, emphasis: .strong, shadowRadius: 24)
      .padding(.horizontal, 24)
      .transition(.scale(scale: 0.92).combined(with: .opacity))
    }
  }
}

/// Floating frosted-glass text input modal (Rename, New Folder, New File, Archive, Go to Page, Save
/// As).
public struct LuminousInputOverlay: View {
  @Environment(\.colorScheme) private var scheme
  let state: LuminousInputModalState
  let onSubmit: (String, Bool) -> Void
  let onCancel: () -> Void

  @State private var text: String
  @State private var toggleValue: Bool
  @FocusState private var isFieldFocused: Bool

  public init(
    state: LuminousInputModalState,
    onSubmit: @escaping (String, Bool) -> Void,
    onCancel: @escaping () -> Void
  ) {
    self.state = state
    self.onSubmit = onSubmit
    self.onCancel = onCancel
    _text = State(initialValue: state.initialValue)
    _toggleValue = State(initialValue: state.initialToggleValue)
  }

  private var canSubmit: Bool {
    LuminousInputModalState.isSubmittable(text)
  }

  public var body: some View {
    ZStack {
      Color.black.opacity(scheme == .dark ? 0.56 : 0.34)
        .ignoresSafeArea()
        .onTapGesture { onCancel() }

      VStack(spacing: 16) {
        HStack(spacing: 10) {
          ZStack {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
              .fill(LuminousPalette.brandBlue.opacity(scheme == .dark ? 0.24 : 0.14))
            Image(systemName: state.iconSystemName)
              .font(.system(size: 16, weight: .semibold))
              .foregroundStyle(LuminousPalette.brandAccentText(scheme))
          }
          .frame(width: 36, height: 36)

          VStack(alignment: .leading, spacing: 2) {
            Text(state.title)
              .font(.headline.weight(.bold))
              .foregroundStyle(LuminousPalette.ink(scheme))
            if let message = state.message, !message.isEmpty {
              Text(message)
                .font(.caption)
                .foregroundStyle(LuminousPalette.ink3(scheme))
                .lineLimit(2)
            }
          }
          Spacer(minLength: 0)
        }

        TextField(state.placeholder, text: $text)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .keyboardType(state.isNumeric ? .numberPad : .default)
          .focused($isFieldFocused)
          .onSubmit {
            if canSubmit { onSubmit(text, toggleValue) }
          }
          .luminousTextField()

        if let toggleLabel = state.toggleTitle {
          HStack {
            Text(toggleLabel)
              .font(.subheadline.weight(.medium))
              .foregroundStyle(LuminousPalette.ink(scheme))
            Spacer()
            LuminousGlassSwitch(isOn: $toggleValue, label: toggleLabel)
          }
          .padding(.horizontal, 4)
        }

        HStack(spacing: 10) {
          Button {
            onCancel()
          } label: {
            Text(state.cancelTitle)
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(LuminousSecondaryButtonStyle())

          Button {
            onSubmit(text, toggleValue)
          } label: {
            Text(state.submitTitle)
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(LuminousPrimaryButtonStyle())
          .disabled(!canSubmit)
          .opacity(canSubmit ? 1 : 0.5)
        }
      }
      .padding(20)
      .frame(maxWidth: 344)
      .luminousGlassCard(cornerRadius: 26, emphasis: .strong, shadowRadius: 24)
      .padding(.horizontal, 22)
      .transition(.scale(scale: 0.92).combined(with: .opacity))
    }
    .onAppear {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
        isFieldFocused = true
      }
    }
  }
}

/// Floating frosted-glass action sheet modal.
public struct LuminousActionSheetOverlay: View {
  @ObservedObject private var l10n = L10nStore.shared
  @Environment(\.colorScheme) private var scheme
  let state: LuminousActionSheetState
  let onDismiss: () -> Void

  public init(state: LuminousActionSheetState, onDismiss: @escaping () -> Void) {
    self.state = state
    self.onDismiss = onDismiss
  }

  public var body: some View {
    ZStack(alignment: .bottom) {
      Color.black.opacity(scheme == .dark ? 0.54 : 0.32)
        .ignoresSafeArea()
        .onTapGesture { onDismiss() }

      VStack(spacing: 12) {
        Capsule()
          .fill(LuminousPalette.ink4(scheme).opacity(0.45))
          .frame(width: 38, height: 4)
          .padding(.top, 2)

        VStack(spacing: 3) {
          Text(state.title)
            .font(.headline.weight(.bold))
            .foregroundStyle(LuminousPalette.ink(scheme))
          if let msg = state.message, !msg.isEmpty {
            Text(msg)
              .font(.caption)
              .foregroundStyle(LuminousPalette.ink3(scheme))
              .multilineTextAlignment(.center)
          }
        }

        VStack(spacing: 8) {
          ForEach(state.options) { opt in
            Button {
              onDismiss()
              opt.action()
            } label: {
              HStack(spacing: 12) {
                ZStack {
                  RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(
                      (opt.isDestructive
                        ? LuminousPalette.crimson(scheme) : LuminousPalette.brandBlue)
                        .opacity(scheme == .dark ? 0.22 : 0.14)
                    )
                  Image(systemName: opt.systemImage)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(
                      opt.isDestructive
                        ? LuminousPalette.crimson(scheme)
                        : LuminousPalette.brandAccentText(scheme)
                    )
                }
                .frame(width: 36, height: 36)

                VStack(alignment: .leading, spacing: 2) {
                  Text(opt.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(
                      opt.isDestructive
                        ? LuminousPalette.crimson(scheme)
                        : LuminousPalette.ink(scheme)
                    )
                  if let sub = opt.subtitle, !sub.isEmpty {
                    Text(sub)
                      .font(.caption)
                      .foregroundStyle(LuminousPalette.ink3(scheme))
                  }
                }
                Spacer()
                Image(systemName: "chevron.right")
                  .font(.caption.weight(.semibold))
                  .foregroundStyle(LuminousPalette.ink4(scheme))
              }
              .padding(.horizontal, 12)
              .padding(.vertical, 10)
              .background {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                  .fill(LuminousPalette.pillMuted(scheme))
              }
            }
            .buttonStyle(.plain)
          }
        }

        Button {
          onDismiss()
        } label: {
          let _ = l10n.resolved
          Text(L10n.tr(.cancel))
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(LuminousSecondaryButtonStyle())
      }
      .padding(18)
      .luminousGlassCard(cornerRadius: 28, emphasis: .strong, shadowRadius: 24)
      .padding(.horizontal, 16)
      .padding(.bottom, 16)
      .transition(.move(edge: .bottom).combined(with: .opacity))
    }
  }
}

/// Top floating glass capsule toast.
public struct LuminousToastCapsule: View {
  @Environment(\.colorScheme) private var scheme
  let message: String
  let actionLabel: String?
  let onAction: () -> Void
  let onDismiss: () -> Void

  public init(
    message: String,
    actionLabel: String? = nil,
    onAction: @escaping () -> Void = {},
    onDismiss: @escaping () -> Void
  ) {
    self.message = message
    self.actionLabel = actionLabel
    self.onAction = onAction
    self.onDismiss = onDismiss
  }

  public var body: some View {
    HStack(spacing: 10) {
      Circle()
        .fill(LuminousPalette.brandGradient)
        .frame(width: 8, height: 8)
      Text(message)
        .font(.footnote.weight(.semibold))
        .foregroundStyle(LuminousPalette.ink(scheme))
        .lineLimit(2)
      if let label = actionLabel {
        Button(label) {
          onAction()
        }
        .font(.footnote.weight(.bold))
        .foregroundStyle(LuminousPalette.brandAccentText(scheme))
        .buttonStyle(.plain)
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
    .background {
      ZStack {
        Capsule().fill(.ultraThinMaterial)
        Capsule().fill(LuminousPalette.glassFill(scheme, emphasis: .strong))
      }
    }
    .overlay {
      Capsule().strokeBorder(LuminousPalette.outerBorder(scheme), lineWidth: 0.85)
    }
    .overlay {
      Capsule()
        .inset(by: 0.5)
        .strokeBorder(LuminousPalette.specularRim(scheme), lineWidth: 0.9)
    }
    .shadow(color: LuminousPalette.cardShadow(scheme), radius: 14, x: 0, y: 6)
    .padding(.horizontal, 18)
    .padding(.top, 8)
    .onTapGesture { onDismiss() }
  }
}

/// Shared bottom clearance so ScrollView content never hides behind the floating capsule dock.
public enum LuminousLayout {
  public static let floatingDockBottomInset: CGFloat = 92
}
