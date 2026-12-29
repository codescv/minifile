import AVFoundation
import AVKit
import Photos
import SwiftUI
import UIKit

/// Routes to the lightweight Photo Editor or Video Editor depending on `item.kind`.
struct MediaEditorHostView: View {
  let item: GalleryItem
  @ObservedObject var photoSource: PhotoLibrarySource
  let onSaved: () -> Void

  var body: some View {
    if item.kind == .video {
      VideoEditorView(item: item, photoSource: photoSource, onSaved: onSaved)
    } else {
      PhotoEditorView(item: item, photoSource: photoSource, onSaved: onSaved)
    }
  }
}

// MARK: - Lightweight Photo Editor (Crop + Aspect + Rotate + Flip + Reset + Save copy / Save)

struct PhotoEditorView: View {
  @EnvironmentObject var model: AppModel
  @Environment(\.dismiss) private var dismiss
  @ObservedObject private var l10n = L10nStore.shared

  let item: GalleryItem
  @ObservedObject var photoSource: PhotoLibrarySource
  let onSaved: () -> Void

  @State private var previewImage: UIImage?
  @State private var cachedTransformedPreview: UIImage?
  @State private var rotateDegrees: Int = 0
  @State private var flipH = false
  @State private var cropRect: NormalizedRect = .full
  @State private var aspectPreset: AspectPreset = .free
  @State private var isDraggingCrop = false
  @State private var saving = false
  @State private var showSaveOptions = false
  @State private var confirmDiscard = false

  private var recipe: EditRecipe {
    EditRecipe(
      kind: .image,
      rotate: rotateDegrees,
      flipH: flipH,
      crop: cropRect.isFull ? nil : cropRect)
  }

  private var displayedAspect: Double {
    guard let img = previewImage, img.size.height > 0 else { return 1.0 }
    let base = Double(img.size.width / img.size.height)
    return (rotateDegrees == 90 || rotateDegrees == 270) ? (1.0 / max(0.05, base)) : base
  }

  private func rebuildTransformedPreview() {
    guard let img = previewImage else {
      cachedTransformedPreview = nil
      return
    }
    if rotateDegrees == 0 && !flipH {
      cachedTransformedPreview = img
      return
    }
    guard let ci = CIImage(image: img) else {
      cachedTransformedPreview = img
      return
    }
    let partial = EditRecipe(kind: .image, rotate: rotateDegrees, flipH: flipH, crop: nil)
    let out = PhotoEditEngine.applyRecipe(partial, to: ci)
    if let cg = PhotoEditEngine.sharedContext.createCGImage(out, from: out.extent) {
      cachedTransformedPreview = UIImage(cgImage: cg)
    } else {
      cachedTransformedPreview = img
    }
  }

  var body: some View {
    let _ = l10n.resolved
    ZStack {
      Color.black.ignoresSafeArea()

      VStack(spacing: 12) {
        editorTopBar

        // Main crop canvas
        GeometryReader { geo in
          ZStack {
            if let img = cachedTransformedPreview {
              let fitted = aspectFitSize(imageSize: img.size, container: geo.size)
              ZStack {
                Image(uiImage: img)
                  .resizable()
                  .frame(width: fitted.width, height: fitted.height)

                CropOverlayView(
                  cropRect: $cropRect,
                  isDragging: $isDraggingCrop,
                  imageAspect: Double(fitted.width / max(1, fitted.height)),
                  targetAspect: aspectPreset.ratio(originalAspect: displayedAspect)
                )
                .frame(width: fitted.width, height: fitted.height)
              }
              .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
              ProgressView().tint(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
          }
        }
        .padding(.horizontal, 16)

        // Aspect ratio chip row
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 8) {
            ForEach(AspectPreset.allCases) { preset in
              let active = aspectPreset == preset
              Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                aspectPreset = preset
                if let target = preset.ratio(originalAspect: displayedAspect) {
                  cropRect = CoreCropMath.constrainToAspect(
                    rect: cropRect, targetAspect: target, imageAspect: displayedAspect)
                }
              } label: {
                Text(preset.shortLabel)
                  .font(.caption.weight(.semibold))
                  .foregroundStyle(active ? .white : .white.opacity(0.75))
                  .padding(.horizontal, 12)
                  .padding(.vertical, 6)
                  .background(
                    active
                      ? AnyShapeStyle(LuminousPalette.brandGradient)
                      : AnyShapeStyle(Color.white.opacity(0.12)),
                    in: Capsule()
                  )
              }
              .buttonStyle(.plain)
            }
          }
          .padding(.horizontal, 16)
        }

        // Bottom tools: Rotate 90° · Flip · Reset
        HStack(spacing: 12) {
          editorToolBtn(title: L10n.tr(.galleryEditRotate), icon: "rotate.right") {
            rotateDegrees = EditRecipe.normalizeRotation(rotateDegrees + 90)
            cropRect = .full
          }
          editorToolBtn(
            title: L10n.tr(.galleryEditFlip),
            icon: "arrow.left.and.right.righttriangle.left.righttriangle.right"
          ) {
            flipH.toggle()
          }
          editorToolBtn(title: L10n.tr(.reset), icon: "arrow.counterclockwise") {
            rotateDegrees = 0
            flipH = false
            cropRect = .full
            aspectPreset = .free
          }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
      }

      if saving {
        Color.black.opacity(0.55).ignoresSafeArea()
        VStack(spacing: 12) {
          ProgressView().tint(.white)
          Text(L10n.tr(.opSaving))
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
        }
        .padding(24)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .environment(\.colorScheme, .dark)
      }

      if showSaveOptions {
        LuminousActionSheetOverlay(
          state: LuminousActionSheetState(
            title: L10n.tr(.save),
            message: item.flags.contains(.livePhoto)
              ? L10n.tr(.galleryEditLivePhotoNotice) : nil,
            options: [
              LuminousActionSheetOption(
                title: L10n.tr(.galleryEditSaveCopy),
                systemImage: "doc.on.doc"
              ) {
                commitSave(saveCopy: true)
              },
              LuminousActionSheetOption(
                title: L10n.tr(.galleryEditSaveOverwrite),
                subtitle: L10n.tr(.galleryEditSaveOverwriteSub),
                systemImage: "checkmark.circle"
              ) {
                commitSave(saveCopy: false)
              },
            ]
          ),
          onDismiss: { showSaveOptions = false }
        )
      }

      if confirmDiscard {
        LuminousConfirmOverlay(
          state: LuminousConfirmModalState(
            title: L10n.tr(.galleryEditDiscardTitle),
            message: L10n.tr(.galleryEditDiscardMsg),
            confirmTitle: L10n.tr(.viewerDiscardBtn),
            cancelTitle: L10n.tr(.viewerKeepEditingBtn),
            isDestructive: true
          ),
          onConfirm: {
            confirmDiscard = false
            dismiss()
          },
          onCancel: { confirmDiscard = false }
        )
      }
    }
    .task {
      guard let assetId = item.origin.assetIdentifier,
        let asset = photoSource.asset(forLocalIdentifier: assetId)
      else { return }
      // Check for an existing MiniFile recipe FIRST: if present, load `.original` so re-applying
      // the recipe renders an exact 1× WYSIWYG preview matching Save (no double-rotate/crop!).
      let existing = await PhotoEditEngine.loadExistingRecipe(for: asset)
      if let existing = existing {
        rotateDegrees = existing.rotate
        flipH = existing.flipH
        cropRect = existing.crop ?? .full
      }
      if let img = try? await photoSource.loadFullImage(
        for: asset,
        maxPixelSize: 2048,
        allowNetwork: true,
        version: existing != nil ? .original : .current,
        onProgress: { _ in })
      {
        previewImage = img
        rebuildTransformedPreview()
      }
    }
    .onChange(of: rotateDegrees) { _, _ in
      rebuildTransformedPreview()
    }
    .onChange(of: flipH) { _, _ in
      rebuildTransformedPreview()
    }
  }

  private var editorTopBar: some View {
    HStack {
      Button(L10n.tr(.cancel)) {
        if recipe.isIdentity {
          dismiss()
        } else {
          confirmDiscard = true
        }
      }
      .font(.subheadline.weight(.semibold))
      .foregroundStyle(.white)

      Spacer()

      if let img = cachedTransformedPreview {
        let px = CoreCropMath.pixelCropRect(
          normalized: cropRect,
          imageWidth: Int(img.size.width),
          imageHeight: Int(img.size.height))
        Text("\(px.width) × \(px.height)")
          .font(.caption.monospacedDigit())
          .foregroundStyle(.white.opacity(0.72))
      }

      Spacer()

      Button(L10n.tr(.save)) {
        showSaveOptions = true
      }
      .buttonStyle(LuminousPrimaryButtonStyle(isCompact: true))
      .disabled(recipe.isIdentity || saving)
      .opacity(recipe.isIdentity ? 0.45 : 1)
    }
    .padding(.horizontal, 16)
    .padding(.top, 10)
  }

  private func editorToolBtn(title: String, icon: String, action: @escaping () -> Void) -> some View
  {
    Button(action: action) {
      VStack(spacing: 5) {
        Image(systemName: icon)
          .font(.system(size: 17, weight: .semibold))
        Text(title)
          .font(.caption2.weight(.semibold))
      }
      .foregroundStyle(.white)
      .frame(maxWidth: .infinity)
      .padding(.vertical, 10)
      .background(
        Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
    .buttonStyle(.plain)
  }

  private func commitSave(saveCopy: Bool) {
    guard let assetId = item.origin.assetIdentifier,
      let asset = photoSource.asset(forLocalIdentifier: assetId)
    else { return }
    saving = true
    let currentRecipe = recipe
    Task {
      do {
        try await PhotoEditEngine.saveToPhotoLibrary(
          asset: asset, recipe: currentRecipe, saveCopy: saveCopy)
        await MainActor.run {
          saving = false
          model.show(saveCopy ? L10n.tr(.galleryEditSavedCopy) : L10n.tr(.galleryEditSaved))
          onSaved()
          dismiss()
        }
      } catch {
        await MainActor.run {
          saving = false
          model.show(L10n.fmt(.galleryEditFailedFmt, error.localizedDescription))
        }
      }
    }
  }
}

// MARK: - Lightweight Video Editor (Trim + Single Outward Cut + Mute + Rotate + Optional Crop)

struct VideoEditorView: View {
  @EnvironmentObject var model: AppModel
  @Environment(\.dismiss) private var dismiss
  @ObservedObject private var l10n = L10nStore.shared

  let item: GalleryItem
  @ObservedObject var photoSource: PhotoLibrarySource
  let onSaved: () -> Void

  @State private var avAsset: AVAsset?
  @State private var player: AVPlayer?
  @State private var isPlaying = false
  @State private var filmstrip: [UIImage] = []
  @State private var keyframesMs: [Int64] = []
  @State private var keyframesLoaded = false
  @State private var keyframeRefreshTask: Task<Void, Never>?
  @State private var durationMs: Int64 = 0
  @State private var sourceRotation: Int = 0
  @State private var naturalAspect: Double = 16.0 / 9.0

  @State private var trimStartFrac: Double = 0
  @State private var trimEndFrac: Double = 1
  @State private var hasCut = false
  @State private var cutStartFrac: Double = 0.35
  @State private var cutEndFrac: Double = 0.65
  @State private var muted = false
  @State private var rotateDegrees = 0
  @State private var showCropOverlay = false
  @State private var cropRect: NormalizedRect = .full
  @State private var isDraggingCrop = false

  @State private var saving = false
  @State private var saveProgress: Double = 0
  @State private var showSaveOptions = false
  @State private var confirmDiscard = false

  private var rotatedAspect: Double {
    (rotateDegrees == 90 || rotateDegrees == 270) ? (1.0 / max(0.05, naturalAspect)) : naturalAspect
  }

  private var recipe: EditRecipe {
    let startMs = Int64((trimStartFrac * Double(durationMs)).rounded())
    let endMs = Int64((trimEndFrac * Double(durationMs)).rounded())
    let segments: [VideoKeepSegment]
    if hasCut {
      let cStart = Int64((cutStartFrac * Double(durationMs)).rounded())
      let cEnd = Int64((cutEndFrac * Double(durationMs)).rounded())
      segments = [
        VideoKeepSegment(startMs: startMs, endMs: max(startMs + 500, cStart)),
        VideoKeepSegment(startMs: min(endMs - 500, cEnd), endMs: endMs),
      ]
    } else {
      segments = [VideoKeepSegment(startMs: startMs, endMs: endMs)]
    }
    return EditRecipe(
      kind: .video,
      rotate: rotateDegrees,
      flipH: false,
      crop: cropRect.isFull ? nil : cropRect,
      video: VideoEditSpec(keep: segments, mute: muted))
  }

  private var currentPlan: VideoEditPlan {
    EditPlanner.planVideo(
      recipe: recipe,
      durationMs: max(1, durationMs),
      sourceRotation: sourceRotation,
      keyframeMs: keyframesMs,
      containerSupported: avAsset != nil)
  }

  private var canSave: Bool {
    if hasCut && !recipe.hasSpatialCrop && !keyframesLoaded { return false }
    switch currentPlan.mode {
    case .losslessPassthrough, .renderWithVideoComposition: return !saving
    default: return false
    }
  }

  var body: some View {
    let _ = l10n.resolved
    ZStack {
      Color.black.ignoresSafeArea()

      VStack(spacing: 12) {
        topBar

        // Video preview + optional spatial crop overlay (aligned to rotated bounds)
        GeometryReader { geo in
          ZStack {
            if let player = player {
              let fitted = aspectFitSize(
                imageSize: CGSize(width: rotatedAspect * 100, height: 100), container: geo.size)
              let isQuarterTurn = (rotateDegrees == 90 || rotateDegrees == 270)
              ZStack {
                VideoPlayer(player: player)
                  .frame(
                    width: isQuarterTurn ? fitted.height : fitted.width,
                    height: isQuarterTurn ? fitted.width : fitted.height
                  )
                  .rotationEffect(.degrees(Double(rotateDegrees)))
                  .frame(width: fitted.width, height: fitted.height)
                  .clipped()

                if showCropOverlay {
                  CropOverlayView(
                    cropRect: $cropRect,
                    isDragging: $isDraggingCrop,
                    imageAspect: rotatedAspect,
                    targetAspect: nil
                  )
                  .frame(width: fitted.width, height: fitted.height)
                }
              }
              .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
              ProgressView().tint(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
          }
        }
        .padding(.horizontal, 16)

        // WYSIWYG keyframe / actual cut notice
        statusBadge

        // Filmstrip + Trim / Cut interactive bar
        filmstripTrimmer
          .padding(.horizontal, 16)

        // Tool row: Cut · Mute · Rotate 90° · Crop
        HStack(spacing: 10) {
          videoToolBtn(
            title: hasCut ? L10n.tr(.galleryEditClearCut) : L10n.tr(.galleryEditCut),
            icon: "scissors",
            active: hasCut
          ) {
            toggleCut()
          }
          videoToolBtn(
            title: muted ? L10n.tr(.galleryEditUnmute) : L10n.tr(.galleryEditMute),
            icon: muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
            active: muted
          ) {
            muted.toggle()
            player?.isMuted = muted
          }
          videoToolBtn(
            title: L10n.tr(.galleryEditRotate),
            icon: "rotate.right",
            active: rotateDegrees != 0
          ) {
            rotateDegrees = EditRecipe.normalizeRotation(rotateDegrees + 90)
            cropRect = .full
          }
          videoToolBtn(
            title: L10n.tr(.galleryEditCrop),
            icon: "crop",
            active: showCropOverlay || !cropRect.isFull
          ) {
            showCropOverlay.toggle()
            if !showCropOverlay && !cropRect.isFull {
              // Keep active crop; toggling hides/shows handles
            }
          }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
      }

      if saving {
        Color.black.opacity(0.60).ignoresSafeArea()
        VStack(spacing: 12) {
          ProgressView(value: saveProgress)
            .tint(LuminousPalette.brandBlue)
            .frame(width: 180)
          Text("\(L10n.tr(.opSaving)) \(Int((saveProgress * 100).rounded()))%")
            .font(.subheadline.weight(.semibold).monospacedDigit())
            .foregroundStyle(.white)
        }
        .padding(22)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .environment(\.colorScheme, .dark)
      }

      if showSaveOptions {
        LuminousActionSheetOverlay(
          state: LuminousActionSheetState(
            title: L10n.tr(.save),
            message: currentPlan.mode == .renderWithVideoComposition
              ? L10n.tr(.galleryEditCropReencodeNote)
              : L10n.tr(.galleryEditKeyframesAligned),
            options: [
              LuminousActionSheetOption(
                title: L10n.tr(.galleryEditSaveCopy),
                systemImage: "doc.on.doc"
              ) { commitVideoSave(saveCopy: true) },
              LuminousActionSheetOption(
                title: L10n.tr(.galleryEditSaveOverwrite),
                subtitle: L10n.tr(.galleryEditSaveOverwriteSub),
                systemImage: "checkmark.circle"
              ) { commitVideoSave(saveCopy: false) },
            ]
          ),
          onDismiss: { showSaveOptions = false }
        )
      }

      if confirmDiscard {
        LuminousConfirmOverlay(
          state: LuminousConfirmModalState(
            title: L10n.tr(.galleryEditDiscardTitle),
            message: L10n.tr(.galleryEditDiscardMsg),
            confirmTitle: L10n.tr(.viewerDiscardBtn),
            cancelTitle: L10n.tr(.viewerKeepEditingBtn),
            isDestructive: true
          ),
          onConfirm: {
            confirmDiscard = false
            player?.pause()
            dismiss()
          },
          onCancel: { confirmDiscard = false }
        )
      }
    }
    .task { await loadVideo() }
    .onDisappear {
      keyframeRefreshTask?.cancel()
      player?.pause()
    }
  }

  private var topBar: some View {
    HStack {
      Button(L10n.tr(.cancel)) {
        if currentPlan.mode == .noOp {
          player?.pause()
          dismiss()
        } else {
          confirmDiscard = true
        }
      }
      .font(.subheadline.weight(.semibold))
      .foregroundStyle(.white)

      Spacer()

      let outSecs = Double(currentPlan.totalOutputDurationMs) / 1000.0
      Text(GalleryItem.formatDuration(outSecs > 0 ? outSecs : item.durationSeconds))
        .font(.caption.weight(.bold).monospacedDigit())
        .foregroundStyle(.white.opacity(0.8))

      Spacer()

      Button(L10n.tr(.save)) {
        showSaveOptions = true
      }
      .buttonStyle(LuminousPrimaryButtonStyle(isCompact: true))
      .disabled(!canSave)
      .opacity(canSave ? 1 : 0.45)
    }
    .padding(.horizontal, 16)
    .padding(.top, 10)
  }

  @ViewBuilder private var statusBadge: some View {
    let plan = currentPlan
    Group {
      if case .clipTooShort = plan.mode {
        Text(L10n.tr(.galleryEditClipTooShort))
          .foregroundStyle(LuminousPalette.amber)
      } else if case .unsupported(let reason) = plan.mode {
        Text(reason)
          .foregroundStyle(LuminousPalette.amber)
      } else if let cStart = plan.actualCutStartMs, let cEnd = plan.actualCutEndMs {
        Text(
          L10n.fmt(
            .galleryEditActualCutFmt,
            GalleryItem.formatDuration(Double(cStart) / 1000.0),
            GalleryItem.formatDuration(Double(cEnd) / 1000.0))
        )
        .foregroundStyle(LuminousPalette.brandAccentText(.dark))
      } else if plan.mode == .renderWithVideoComposition {
        Text(L10n.tr(.galleryEditCropReencodeNote))
          .foregroundStyle(.white.opacity(0.75))
      } else {
        Text(L10n.tr(.galleryEditKeyframesAligned))
          .foregroundStyle(.white.opacity(0.68))
      }
    }
    .font(.caption2.weight(.semibold).monospacedDigit())
    .padding(.horizontal, 12)
    .padding(.vertical, 5)
    .background(Color.white.opacity(0.10), in: Capsule())
  }

  private var filmstripTrimmer: some View {
    GeometryReader { geo in
      let w = max(1, geo.size.width)
      let startX = CGFloat(trimStartFrac) * w
      let endX = CGFloat(trimEndFrac) * w
      let cutSX = CGFloat(cutStartFrac) * w
      let cutEX = CGFloat(cutEndFrac) * w

      ZStack(alignment: .leading) {
        // Filmstrip frames
        HStack(spacing: 0) {
          if filmstrip.isEmpty {
            Color.white.opacity(0.12)
          } else {
            ForEach(Array(filmstrip.enumerated()), id: \.offset) { _, frame in
              Image(uiImage: frame)
                .resizable()
                .scaledToFill()
                .frame(width: w / CGFloat(filmstrip.count), height: 52)
                .clipped()
            }
          }
        }
        .frame(width: w, height: 52)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

        // Trimmed-out left/right dim overlays
        Rectangle()
          .fill(Color.black.opacity(0.68))
          .frame(width: max(0, startX), height: 52)
        Rectangle()
          .fill(Color.black.opacity(0.68))
          .frame(width: max(0, w - endX), height: 52)
          .offset(x: endX)

        // Cut-out middle dim overlay
        if hasCut {
          Rectangle()
            .fill(LuminousPalette.crimsonDark.opacity(0.55))
            .frame(width: max(0, cutEX - cutSX), height: 52)
            .offset(x: cutSX)
          trimHandle(color: LuminousPalette.crimsonDark)
            .offset(x: cutSX - 8)
            .gesture(
              DragGesture()
                .onChanged { val in
                  let f = min(
                    cutEndFrac - 0.05, max(trimStartFrac + 0.05, Double(val.location.x / w)))
                  cutStartFrac = f
                  seekPlayer(fraction: f)
                }
                .onEnded { _ in scheduleTargetedKeyframeRefresh() }
            )
          trimHandle(color: LuminousPalette.crimsonDark)
            .offset(x: cutEX - 8)
            .gesture(
              DragGesture()
                .onChanged { val in
                  let f = max(
                    cutStartFrac + 0.05, min(trimEndFrac - 0.05, Double(val.location.x / w)))
                  cutEndFrac = f
                  seekPlayer(fraction: f)
                }
                .onEnded { _ in scheduleTargetedKeyframeRefresh() }
            )
        }

        // Active range border
        RoundedRectangle(cornerRadius: 6, style: .continuous)
          .strokeBorder(LuminousPalette.brandBlue, lineWidth: 2.5)
          .frame(width: max(12, endX - startX), height: 52)
          .offset(x: startX)

        // Start trim handle
        trimHandle(color: LuminousPalette.brandBlue)
          .offset(x: max(0, startX - 8))
          .gesture(
            DragGesture()
              .onChanged { val in
                let upper = hasCut ? (cutStartFrac - 0.05) : (trimEndFrac - 0.05)
                let f = min(upper, max(0, Double(val.location.x / w)))
                trimStartFrac = f
                seekPlayer(fraction: f)
              }
              .onEnded { _ in scheduleTargetedKeyframeRefresh() }
          )

        // End trim handle
        trimHandle(color: LuminousPalette.brandBlue)
          .offset(x: min(w - 16, endX - 8))
          .gesture(
            DragGesture()
              .onChanged { val in
                let lower = hasCut ? (cutEndFrac + 0.05) : (trimStartFrac + 0.05)
                let f = max(lower, min(1.0, Double(val.location.x / w)))
                trimEndFrac = f
                seekPlayer(fraction: f)
              }
              .onEnded { _ in scheduleTargetedKeyframeRefresh() }
          )
      }
    }
    .frame(height: 56)
  }

  private func trimHandle(color: Color) -> some View {
    RoundedRectangle(cornerRadius: 5, style: .continuous)
      .fill(color)
      .overlay(
        RoundedRectangle(cornerRadius: 1.5).fill(.white).frame(width: 2.5, height: 22)
      )
      .frame(width: 16, height: 56)
  }

  private func videoToolBtn(
    title: String, icon: String, active: Bool, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      VStack(spacing: 4) {
        Image(systemName: icon)
          .font(.system(size: 16, weight: .semibold))
        Text(title)
          .font(.system(size: 10.5, weight: .semibold))
          .lineLimit(1)
      }
      .foregroundStyle(active ? .white : .white.opacity(0.8))
      .frame(maxWidth: .infinity)
      .padding(.vertical, 9)
      .background(
        active
          ? AnyShapeStyle(LuminousPalette.brandGradient)
          : AnyShapeStyle(Color.white.opacity(0.12)),
        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
      )
    }
    .buttonStyle(.plain)
  }

  private func toggleCut() {
    if hasCut {
      hasCut = false
    } else {
      let span = trimEndFrac - trimStartFrac
      guard span > 0.2 else { return }
      cutStartFrac = trimStartFrac + span * 0.35
      cutEndFrac = trimStartFrac + span * 0.65
      hasCut = true
      scheduleTargetedKeyframeRefresh()
    }
  }

  /// Debounced targeted keyframe refresh for long clips (> 90s) so the live `Actual cut` UI badge
  /// stays 100% consistent with the final export's windowed keyframe alignment.
  private func scheduleTargetedKeyframeRefresh() {
    guard durationMs > 90_000, let asset = avAsset else { return }
    let targets = (recipe.video?.keep ?? []).flatMap { [$0.startMs, $0.endMs] }
    let currentRecipe = recipe
    let durMs = durationMs
    keyframeRefreshTask?.cancel()
    keyframeRefreshTask = Task {
      try? await Task.sleep(nanoseconds: 180_000_000)
      if Task.isCancelled { return }
      let resolved = await VideoEditEngine.extractCoveredKeyframes(
        asset: asset, recipe: currentRecipe, durationMs: durMs)
      if Task.isCancelled { return }
      await MainActor.run {
        if !resolved.keys.isEmpty {
          let merged = Set(keyframesMs).union(resolved.keys).sorted()
          keyframesMs = merged
        } else if !targets.isEmpty {
          // Keep existing sampled keyframes
        }
      }
    }
  }

  private func seekPlayer(fraction: Double) {
    guard durationMs > 0 else { return }
    let targetSec = fraction * (Double(durationMs) / 1000.0)
    player?.seek(
      to: CMTime(seconds: targetSec, preferredTimescale: 600),
      toleranceBefore: .zero,
      toleranceAfter: .zero)
  }

  private func loadVideo() async {
    guard let assetId = item.origin.assetIdentifier,
      let phAsset = photoSource.asset(forLocalIdentifier: assetId)
    else { return }
    do {
      let loaded = try await photoSource.loadAVAsset(for: phAsset, allowNetwork: true)
      avAsset = loaded
      let dur = try await loaded.load(.duration)
      durationMs = Int64((CMTimeGetSeconds(dur) * 1000.0).rounded())
      if let track = try await loaded.loadTracks(withMediaType: .video).first {
        sourceRotation = await VideoEditEngine.sourceRotationDegrees(of: track)
        let nat = try await track.load(.naturalSize)
        let t = try await track.load(.preferredTransform)
        let transformed = CGRect(origin: .zero, size: nat).applying(t)
        let w = abs(transformed.width)
        let h = abs(transformed.height)
        if h > 0 { naturalAspect = Double(w / h) }
      }
      let p = AVPlayer(playerItem: AVPlayerItem(asset: loaded))
      player = p
      filmstrip = await VideoEditEngine.extractFilmstrip(asset: loaded, frameCount: 10)
      keyframesMs = await VideoEditEngine.extractKeyframeTimesMs(asset: loaded)
      keyframesLoaded = true
    } catch {
      model.show(error.localizedDescription)
    }
  }

  private func commitVideoSave(saveCopy: Bool) {
    guard let assetId = item.origin.assetIdentifier,
      let phAsset = photoSource.asset(forLocalIdentifier: assetId),
      let avAsset = avAsset
    else { return }
    player?.pause()
    saving = true
    saveProgress = 0
    let currentRecipe = recipe
    Task {
      do {
        // Pass `keyframesMs: nil` so export ALWAYS runs bounded windowed keyframe extraction
        // around the exact final trim/cut timestamps (even on 2h+ 4K videos).
        try await VideoEditEngine.saveToPhotoLibrary(
          asset: phAsset,
          avAsset: avAsset,
          recipe: currentRecipe,
          saveCopy: saveCopy,
          keyframesMs: nil
        ) { p in
          Task { @MainActor in saveProgress = p }
        }
        await MainActor.run {
          saving = false
          model.show(saveCopy ? L10n.tr(.galleryEditSavedCopy) : L10n.tr(.galleryEditSaved))
          onSaved()
          dismiss()
        }
      } catch {
        await MainActor.run {
          saving = false
          model.show(L10n.fmt(.galleryEditFailedFmt, error.localizedDescription))
        }
      }
    }
  }
}

// MARK: - Interactive Rule-of-Thirds Crop Overlay (48pt Corner Touch Targets)

private struct CropOverlayView: View {
  @Binding var cropRect: NormalizedRect
  @Binding var isDragging: Bool
  let imageAspect: Double
  let targetAspect: Double?

  @State private var dragStartRect: NormalizedRect?

  var body: some View {
    GeometryReader { geo in
      let w = max(1, geo.size.width)
      let h = max(1, geo.size.height)
      let rx = CGFloat(cropRect.x) * w
      let ry = CGFloat(cropRect.y) * h
      let rw = CGFloat(cropRect.w) * w
      let rh = CGFloat(cropRect.h) * h

      ZStack(alignment: .topLeading) {
        // Outer dimmed scrim outside crop box
        Path { path in
          path.addRect(CGRect(origin: .zero, size: geo.size))
          path.addRect(CGRect(x: rx, y: ry, width: rw, height: rh))
        }
        .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
        .allowsHitTesting(false)

        // Crop frame + rule-of-thirds grid (highlights while dragging)
        ZStack {
          Rectangle()
            .stroke(Color.white, lineWidth: 1.5)

          Path { path in
            for frac in [1.0 / 3.0, 2.0 / 3.0] {
              let x = rw * CGFloat(frac)
              let y = rh * CGFloat(frac)
              path.move(to: CGPoint(x: x, y: 0))
              path.addLine(to: CGPoint(x: x, y: rh))
              path.move(to: CGPoint(x: 0, y: y))
              path.addLine(to: CGPoint(x: rw, y: y))
            }
          }
          .stroke(Color.white.opacity(isDragging ? 0.65 : 0.25), lineWidth: 0.75)
        }
        .frame(width: rw, height: rh)
        .offset(x: rx, y: ry)
        .contentShape(Rectangle())
        .gesture(
          DragGesture()
            .onChanged { val in
              if dragStartRect == nil {
                dragStartRect = cropRect
                isDragging = true
              }
              guard let base = dragStartRect else { return }
              let dx = Double(val.translation.width / w)
              let dy = Double(val.translation.height / h)
              let nx = min(1.0 - base.w, max(0.0, base.x + dx))
              let ny = min(1.0 - base.h, max(0.0, base.y + dy))
              cropRect = NormalizedRect(x: nx, y: ny, w: base.w, h: base.h)
            }
            .onEnded { _ in
              dragStartRect = nil
              isDragging = false
            }
        )

        // 4 corner handles with 48pt hit targets
        cornerHandle(.topLeft, x: rx, y: ry, containerW: w, containerH: h)
        cornerHandle(.topRight, x: rx + rw, y: ry, containerW: w, containerH: h)
        cornerHandle(.bottomLeft, x: rx, y: ry + rh, containerW: w, containerH: h)
        cornerHandle(.bottomRight, x: rx + rw, y: ry + rh, containerW: w, containerH: h)
      }
      .coordinateSpace(name: "cropCanvas")
    }
  }

  private func cornerHandle(
    _ corner: CropCorner, x: CGFloat, y: CGFloat, containerW: CGFloat, containerH: CGFloat
  ) -> some View {
    ZStack {
      Circle()
        .fill(Color.white)
        .frame(width: 14, height: 14)
        .shadow(color: Color.black.opacity(0.45), radius: 3)
    }
    .frame(width: 48, height: 48)
    .contentShape(Rectangle())
    .position(x: x, y: y)
    .gesture(
      DragGesture(coordinateSpace: .named("cropCanvas"))
        .onChanged { val in
          if dragStartRect == nil {
            dragStartRect = cropRect
            isDragging = true
          }
          guard let base = dragStartRect else { return }
          let tx = Double(val.location.x / containerW)
          let ty = Double(val.location.y / containerH)
          cropRect = CoreCropMath.resizeCorner(
            rect: base,
            corner: corner,
            targetX: tx,
            targetY: ty,
            targetAspect: targetAspect,
            imageAspect: imageAspect)
        }
        .onEnded { _ in
          dragStartRect = nil
          isDragging = false
        }
    )
  }
}

private func aspectFitSize(imageSize: CGSize, container: CGSize) -> CGSize {
  guard imageSize.width > 0, imageSize.height > 0, container.width > 0, container.height > 0 else {
    return container
  }
  let scale = min(container.width / imageSize.width, container.height / imageSize.height)
  return CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
}
