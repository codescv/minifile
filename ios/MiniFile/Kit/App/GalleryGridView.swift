import Photos
import SwiftUI
import UIKit

/// Programmatic scroll request driven by the drift-free `TimelineLayout` scrubber.
struct GalleryScrollRequest: Equatable {
  let token: UInt64
  let sectionIndex: Int
  let itemIndex: Int
}

/// High-performance `UICollectionView` bridge (iOS 17+) powering the Photos gallery grid:
/// - `UICollectionViewDataSourcePrefetching` driving `PHCachingImageManager`
/// - Native iOS 17 two-finger drag-to-select & edge auto-scroll
/// - Luminous Glass cell styling (2pt gap, 6pt continuous corners, brandGradient selection check)
/// - Section headers with multi-select section-toggle button
/// - Pauses prefetch/thumbnail churn during fast scrubber drags (resuming after 60 ms settle)
struct GalleryGridView: UIViewRepresentable {
  let sections: [GallerySection]
  let libraryRevision: UInt64
  let density: GridDensity
  let selecting: Bool
  let selectedIds: Set<String>
  let isScrubbing: Bool
  let scrollRequest: GalleryScrollRequest?
  let photoSource: PhotoLibrarySource
  let colorScheme: ColorScheme

  let onTapItem: (GalleryItem) -> Void
  let onSetItemSelected: (String, Bool) -> Void
  let onEnterSelectionMode: () -> Void
  let onEnterSelectionWithItem: (String) -> Void
  let onToggleSectionSelection: (Int) -> Void
  let onScrollFractionChanged: (Double) -> Void
  let onContextAction: (GalleryContextAction, GalleryItem) -> Void

  enum GalleryContextAction {
    case send
    case share
    case copyTo
    case edit
    case delete
  }

  func makeCoordinator() -> Coordinator {
    Coordinator(parent: self)
  }

  func makeUIView(context: Context) -> UICollectionView {
    let layout = UICollectionViewFlowLayout()
    layout.minimumInteritemSpacing = 2
    layout.minimumLineSpacing = 2
    layout.sectionInset = UIEdgeInsets(top: 2, left: 0, bottom: 10, right: 0)
    layout.sectionHeadersPinToVisibleBounds = true

    let cv = UICollectionView(frame: .zero, collectionViewLayout: layout)
    cv.backgroundColor = .clear
    cv.alwaysBounceVertical = true
    cv.showsVerticalScrollIndicator = false
    cv.allowsMultipleSelection = true
    cv.allowsMultipleSelectionDuringEditing = true
    cv.dataSource = context.coordinator
    cv.delegate = context.coordinator
    cv.prefetchDataSource = context.coordinator
    cv.register(GalleryPhotoCell.self, forCellWithReuseIdentifier: GalleryPhotoCell.reuseId)
    cv.register(
      GallerySectionHeaderView.self,
      forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
      withReuseIdentifier: GallerySectionHeaderView.reuseId)
    context.coordinator.collectionView = cv
    return cv
  }

  func updateUIView(_ uiView: UICollectionView, context: Context) {
    let coord = context.coordinator
    let newSig = Self.signature(for: sections, revision: libraryRevision)
    let sectionsChanged = coord.sectionsSignature != newSig
    let densityChanged = coord.parent.density != density
    let selectingChanged = coord.parent.selecting != selecting
    let selectionChanged = coord.parent.selectedIds != selectedIds
    let schemeChanged = coord.parent.colorScheme != colorScheme
    let scrubbingChanged = coord.parent.isScrubbing != isScrubbing

    coord.parent = self
    coord.sectionsSignature = newSig
    coord.isSelectingLocal = selecting

    let bottomInset: CGFloat = selecting ? 116 : LuminousLayout.floatingDockBottomInset
    if uiView.contentInset.bottom != bottomInset {
      uiView.contentInset.bottom = bottomInset
    }

    if uiView.isEditing != selecting {
      uiView.isEditing = selecting
    }

    if sectionsChanged || densityChanged || schemeChanged {
      coord.cachedColumns = nil
      uiView.reloadData()
      uiView.collectionViewLayout.invalidateLayout()
      coord.syncUIKitSelection(in: uiView)
    } else if selectingChanged || selectionChanged {
      coord.syncUIKitSelection(in: uiView)
      for cell in uiView.visibleCells {
        guard let photoCell = cell as? GalleryPhotoCell,
          let ip = uiView.indexPath(for: cell),
          ip.section < sections.count,
          ip.item < sections[ip.section].items.count
        else { continue }
        let item = sections[ip.section].items[ip.item]
        photoCell.updateSelection(
          selecting: selecting, selected: selectedIds.contains(item.id), dark: colorScheme == .dark)
      }
      for header in uiView.visibleSupplementaryViews(
        ofKind: UICollectionView.elementKindSectionHeader)
      {
        guard let h = header as? GallerySectionHeaderView, h.sectionIndex < sections.count else {
          continue
        }
        let sec = sections[h.sectionIndex]
        let allSel =
          !sec.items.isEmpty && sec.items.allSatisfy { selectedIds.contains($0.id) }
        h.configure(
          sectionIndex: h.sectionIndex,
          title: sec.title,
          subtitle: sec.subtitle,
          selecting: selecting,
          allSelected: allSel,
          dark: colorScheme == .dark)
      }
    }

    if scrubbingChanged && !isScrubbing {
      coord.schedulePostScrubLoad()
    }

    if let req = scrollRequest, req.token != coord.lastHandledScrollToken {
      coord.lastHandledScrollToken = req.token
      if req.sectionIndex < sections.count {
        let secCount = sections[req.sectionIndex].items.count
        if secCount > 0 {
          let clampedItem = min(max(0, req.itemIndex), secCount - 1)
          let ip = IndexPath(item: clampedItem, section: req.sectionIndex)
          uiView.scrollToItem(at: ip, at: .top, animated: false)
        }
      }
    }
  }

  private static func signature(for sections: [GallerySection], revision: UInt64) -> Int {
    var hasher = Hasher()
    hasher.combine(revision)
    hasher.combine(sections.count)
    for s in sections {
      hasher.combine(s.id)
      hasher.combine(s.title)
      hasher.combine(s.items.count)
      for item in s.items {
        hasher.combine(item.id)
      }
    }
    return hasher.finalize()
  }

  // MARK: - Coordinator

  @MainActor
  final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout,
    UICollectionViewDataSourcePrefetching
  {
    var parent: GalleryGridView
    weak var collectionView: UICollectionView?
    var sectionsSignature: Int = 0
    var lastHandledScrollToken: UInt64 = 0
    var cachedColumns: Int?
    var isSelectingLocal: Bool = false
    private var settleWorkItem: DispatchWorkItem?
    private var lastScrollReportTime: CFTimeInterval = 0

    init(parent: GalleryGridView) {
      self.parent = parent
      self.isSelectingLocal = parent.selecting
    }

    /// Synchronizes UIKit's `indexPathsForSelectedItems` with SwiftUI's `selectedIds` without
    /// firing delegate callbacks so two-finger drag-to-select never has inverted state.
    func syncUIKitSelection(in cv: UICollectionView) {
      let currentSelected = Set(cv.indexPathsForSelectedItems ?? [])
      guard parent.selecting else {
        for ip in currentSelected { cv.deselectItem(at: ip, animated: false) }
        return
      }
      var desired = Set<IndexPath>()
      for (sIdx, sec) in parent.sections.enumerated() {
        for (iIdx, item) in sec.items.enumerated() where parent.selectedIds.contains(item.id) {
          desired.insert(IndexPath(item: iIdx, section: sIdx))
        }
      }
      for ip in currentSelected.subtracting(desired) {
        cv.deselectItem(at: ip, animated: false)
      }
      for ip in desired.subtracting(currentSelected) {
        cv.selectItem(at: ip, animated: false, scrollPosition: [])
      }
    }

    private func item(at indexPath: IndexPath) -> GalleryItem? {
      guard indexPath.section < parent.sections.count,
        indexPath.item < parent.sections[indexPath.section].items.count
      else { return nil }
      return parent.sections[indexPath.section].items[indexPath.item]
    }

    private func cellPixelSize(for width: CGFloat) -> CGSize {
      let cols = parent.density.columns(forWidth: Double(width), spacing: 2)
      let side = floor((width - CGFloat(max(0, cols - 1)) * 2) / CGFloat(cols))
      let scale = UIScreen.main.scale
      return CGSize(width: max(60, side * scale), height: max(60, side * scale))
    }

    func schedulePostScrubLoad() {
      settleWorkItem?.cancel()
      let work = DispatchWorkItem { [weak self] in
        guard let self = self, let cv = self.collectionView, !self.parent.isScrubbing else {
          return
        }
        let targetPx = self.cellPixelSize(for: max(320, cv.bounds.width))
        for cell in cv.visibleCells {
          guard let photoCell = cell as? GalleryPhotoCell,
            let ip = cv.indexPath(for: cell),
            let item = self.item(at: ip)
          else { continue }
          if photoCell.hasLoadedThumbnailForCurrentItem { continue }
          photoCell.loadThumbnail(item: item, targetSize: targetPx, source: self.parent.photoSource)
        }
      }
      settleWorkItem = work
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
    }

    // MARK: UICollectionViewDataSource

    func numberOfSections(in collectionView: UICollectionView) -> Int {
      parent.sections.count
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int)
      -> Int
    {
      guard section < parent.sections.count else { return 0 }
      return parent.sections[section].items.count
    }

    func collectionView(
      _ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath
    ) -> UICollectionViewCell {
      let cell =
        collectionView.dequeueReusableCell(
          withReuseIdentifier: GalleryPhotoCell.reuseId, for: indexPath) as! GalleryPhotoCell
      guard let item = item(at: indexPath) else { return cell }
      let dark = parent.colorScheme == .dark
      let isSelected = parent.selectedIds.contains(item.id)
      if isSelectingLocal || parent.selecting {
        if isSelected {
          collectionView.selectItem(at: indexPath, animated: false, scrollPosition: [])
        } else {
          collectionView.deselectItem(at: indexPath, animated: false)
        }
      }
      cell.configure(
        item: item,
        selecting: isSelectingLocal || parent.selecting,
        selected: isSelected,
        dark: dark,
        source: parent.photoSource,
        libraryRevision: parent.libraryRevision)
      if !parent.isScrubbing {
        let targetPx = cellPixelSize(for: max(320, collectionView.bounds.width))
        cell.loadThumbnail(item: item, targetSize: targetPx, source: parent.photoSource)
      }
      return cell
    }

    func collectionView(
      _ collectionView: UICollectionView,
      viewForSupplementaryElementOfKind kind: String,
      at indexPath: IndexPath
    ) -> UICollectionReusableView {
      let header =
        collectionView.dequeueReusableSupplementaryView(
          ofKind: kind,
          withReuseIdentifier: GallerySectionHeaderView.reuseId,
          for: indexPath) as! GallerySectionHeaderView
      guard indexPath.section < parent.sections.count else { return header }
      let sec = parent.sections[indexPath.section]
      let allSel =
        !sec.items.isEmpty && sec.items.allSatisfy { parent.selectedIds.contains($0.id) }
      header.configure(
        sectionIndex: indexPath.section,
        title: sec.title,
        subtitle: sec.subtitle,
        selecting: parent.selecting,
        allSelected: allSel,
        dark: parent.colorScheme == .dark)
      header.onToggleSection = { [weak self] secIdx in
        self?.parent.onToggleSectionSelection(secIdx)
      }
      return header
    }

    // MARK: FlowLayout

    func collectionView(
      _ collectionView: UICollectionView,
      layout collectionViewLayout: UICollectionViewLayout,
      sizeForItemAt indexPath: IndexPath
    ) -> CGSize {
      let width = max(1, collectionView.bounds.width)
      let cols = parent.density.columns(forWidth: Double(width), spacing: 2)
      let side = floor((width - CGFloat(max(0, cols - 1)) * 2) / CGFloat(cols))
      return CGSize(width: max(44, side), height: max(44, side))
    }

    func collectionView(
      _ collectionView: UICollectionView,
      layout collectionViewLayout: UICollectionViewLayout,
      referenceSizeForHeaderInSection section: Int
    ) -> CGSize {
      CGSize(width: collectionView.bounds.width, height: 42)
    }

    // MARK: Selection & Two-Finger Drag-to-Select (iOS 17 Native)

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
      guard let item = item(at: indexPath) else { return }
      if isSelectingLocal || parent.selecting {
        parent.onSetItemSelected(item.id, true)
      } else {
        collectionView.deselectItem(at: indexPath, animated: false)
        parent.onTapItem(item)
      }
    }

    func collectionView(
      _ collectionView: UICollectionView, didDeselectItemAt indexPath: IndexPath
    ) {
      guard isSelectingLocal || parent.selecting, let item = item(at: indexPath) else { return }
      parent.onSetItemSelected(item.id, false)
    }

    func collectionView(
      _ collectionView: UICollectionView,
      shouldBeginMultipleSelectionInteractionAt indexPath: IndexPath
    ) -> Bool {
      true
    }

    func collectionView(
      _ collectionView: UICollectionView,
      didBeginMultipleSelectionInteractionAt indexPath: IndexPath
    ) {
      // Set coordinator-local selecting synchronously BEFORE UIKit fires `didSelectItemAt` so the
      // initial two-finger pan never opens the viewer or double-toggles the starting item.
      if !isSelectingLocal {
        isSelectingLocal = true
        collectionView.isEditing = true
        parent.onEnterSelectionMode()
      }
    }

    // MARK: Context Menu

    func collectionView(
      _ collectionView: UICollectionView,
      contextMenuConfigurationForItemAt indexPath: IndexPath,
      point: CGPoint
    ) -> UIContextMenuConfiguration? {
      guard !parent.selecting, let item = item(at: indexPath) else { return nil }
      return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
        guard let self = self else { return UIMenu() }
        var actions: [UIAction] = [
          UIAction(
            title: L10n.tr(.send),
            image: UIImage(systemName: "dot.radiowaves.left.and.right")
          ) { _ in self.parent.onContextAction(.send, item) },
          UIAction(
            title: L10n.tr(.share),
            image: UIImage(systemName: "square.and.arrow.up")
          ) { _ in self.parent.onContextAction(.share, item) },
          UIAction(
            title: L10n.tr(.actionCopyToEllipsis),
            image: UIImage(systemName: "folder.badge.plus")
          ) { _ in self.parent.onContextAction(.copyTo, item) },
          UIAction(
            title: L10n.tr(.galleryEdit),
            image: UIImage(systemName: "slider.horizontal.3")
          ) { _ in self.parent.onContextAction(.edit, item) },
          UIAction(
            title: L10n.tr(.select),
            image: UIImage(systemName: "checkmark.circle")
          ) { _ in self.parent.onEnterSelectionWithItem(item.id) },
        ]
        actions.append(
          UIAction(
            title: L10n.tr(.delete),
            image: UIImage(systemName: "trash"),
            attributes: .destructive
          ) { _ in self.parent.onContextAction(.delete, item) })
        let menuTitle = DateFormatter.localizedString(
          from: item.bestDate, dateStyle: .medium, timeStyle: .short)
        return UIMenu(title: menuTitle, children: actions)
      }
    }

    // MARK: Prefetching (`PHCachingImageManager`)

    func collectionView(
      _ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]
    ) {
      guard !parent.isScrubbing else { return }
      let ids = indexPaths.compactMap { item(at: $0)?.origin.assetIdentifier }
      guard !ids.isEmpty else { return }
      let targetPx = cellPixelSize(for: max(320, collectionView.bounds.width))
      parent.photoSource.startCaching(assetIds: ids, targetSize: targetPx)
    }

    func collectionView(
      _ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]
    ) {
      let ids = indexPaths.compactMap { item(at: $0)?.origin.assetIdentifier }
      guard !ids.isEmpty else { return }
      let targetPx = cellPixelSize(for: max(320, collectionView.bounds.width))
      parent.photoSource.stopCaching(assetIds: ids, targetSize: targetPx)
    }

    // MARK: Scroll Sync

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
      guard !parent.isScrubbing else { return }
      let now = CACurrentMediaTime()
      guard now - lastScrollReportTime >= 0.032 else { return }
      lastScrollReportTime = now
      let maxOffset = max(1, scrollView.contentSize.height - scrollView.bounds.height)
      let frac = min(1.0, max(0.0, Double(scrollView.contentOffset.y / maxOffset)))
      parent.onScrollFractionChanged(frac)
    }
  }
}

// MARK: - GalleryPhotoCell

private final class GalleryPhotoCell: UICollectionViewCell {
  static let reuseId = "GalleryPhotoCell"

  private let imageView = UIImageView()
  private let durationBadge = UILabel()
  private let liveIcon = UIImageView()
  private let selectionBorder = UIView()
  private let checkBadge = UIView()
  private let checkIcon = UIImageView()

  private var currentItemId: String?
  private var currentRevision: UInt64 = 0
  private var activeRequestId: Int32 = PHInvalidImageRequestID
  private weak var activeSource: PhotoLibrarySource?
  private(set) var hasLoadedThumbnailForCurrentItem = false

  override init(frame: CGRect) {
    super.init(frame: frame)
    contentView.layer.cornerRadius = 6
    contentView.layer.cornerCurve = .continuous
    contentView.clipsToBounds = true
    contentView.backgroundColor = UIColor.secondarySystemFill

    imageView.contentMode = .scaleAspectFill
    imageView.clipsToBounds = true
    imageView.translatesAutoresizingMaskIntoConstraints = false
    contentView.addSubview(imageView)

    // Monospaced duration pill for videos
    durationBadge.font = UIFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
    durationBadge.textColor = .white
    durationBadge.backgroundColor = UIColor.black.withAlphaComponent(0.58)
    durationBadge.layer.cornerRadius = 5
    durationBadge.clipsToBounds = true
    durationBadge.textAlignment = .center
    durationBadge.translatesAutoresizingMaskIntoConstraints = false
    contentView.addSubview(durationBadge)

    // Subtle Live Photo indicator (no fake iCloud icon!)
    liveIcon.image = UIImage(systemName: "livephoto")
    liveIcon.tintColor = UIColor.white.withAlphaComponent(0.88)
    liveIcon.contentMode = .scaleAspectFit
    liveIcon.translatesAutoresizingMaskIntoConstraints = false
    contentView.addSubview(liveIcon)

    // Luminous selection outline & checkmark badge
    selectionBorder.isUserInteractionEnabled = false
    selectionBorder.layer.cornerRadius = 6
    selectionBorder.layer.cornerCurve = .continuous
    selectionBorder.layer.borderWidth = 2.2
    selectionBorder.layer.borderColor =
      UIColor(red: 59 / 255, green: 130 / 255, blue: 246 / 255, alpha: 1).cgColor
    selectionBorder.translatesAutoresizingMaskIntoConstraints = false
    contentView.addSubview(selectionBorder)

    checkBadge.isUserInteractionEnabled = false
    checkBadge.layer.cornerRadius = 11
    checkBadge.clipsToBounds = true
    checkBadge.translatesAutoresizingMaskIntoConstraints = false
    contentView.addSubview(checkBadge)

    checkIcon.image = UIImage(
      systemName: "checkmark",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 10.5, weight: .bold))
    checkIcon.tintColor = .white
    checkIcon.contentMode = .scaleAspectFit
    checkIcon.translatesAutoresizingMaskIntoConstraints = false
    checkBadge.addSubview(checkIcon)

    NSLayoutConstraint.activate([
      imageView.topAnchor.constraint(equalTo: contentView.topAnchor),
      imageView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
      imageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
      imageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),

      durationBadge.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -4),
      durationBadge.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
      durationBadge.heightAnchor.constraint(equalToConstant: 17),

      liveIcon.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 4),
      liveIcon.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
      liveIcon.widthAnchor.constraint(equalToConstant: 14),
      liveIcon.heightAnchor.constraint(equalToConstant: 14),

      selectionBorder.topAnchor.constraint(equalTo: contentView.topAnchor),
      selectionBorder.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
      selectionBorder.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
      selectionBorder.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),

      checkBadge.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 5),
      checkBadge.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -5),
      checkBadge.widthAnchor.constraint(equalToConstant: 22),
      checkBadge.heightAnchor.constraint(equalToConstant: 22),

      checkIcon.centerXAnchor.constraint(equalTo: checkBadge.centerXAnchor),
      checkIcon.centerYAnchor.constraint(equalTo: checkBadge.centerYAnchor),
    ])
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

  override func prepareForReuse() {
    super.prepareForReuse()
    if activeRequestId != PHInvalidImageRequestID {
      activeSource?.cancelRequest(activeRequestId)
      activeRequestId = PHInvalidImageRequestID
    }
    imageView.image = nil
    currentItemId = nil
    hasLoadedThumbnailForCurrentItem = false
  }

  @MainActor
  func configure(
    item: GalleryItem,
    selecting: Bool,
    selected: Bool,
    dark: Bool,
    source: PhotoLibrarySource,
    libraryRevision: UInt64
  ) {
    if currentItemId != item.id || currentRevision != libraryRevision {
      if activeRequestId != PHInvalidImageRequestID {
        activeSource?.cancelRequest(activeRequestId)
        activeRequestId = PHInvalidImageRequestID
      }
      if currentItemId != item.id {
        imageView.image = nil
      }
      hasLoadedThumbnailForCurrentItem = false
      currentItemId = item.id
      currentRevision = libraryRevision
    }
    activeSource = source
    contentView.backgroundColor =
      dark
      ? UIColor(white: 1.0, alpha: 0.06) : UIColor(white: 0.0, alpha: 0.05)

    if item.kind == .video {
      durationBadge.isHidden = false
      durationBadge.text = "  \(item.formattedDuration)  "
    } else {
      durationBadge.isHidden = true
    }
    liveIcon.isHidden = !item.flags.contains(.livePhoto)

    updateSelection(selecting: selecting, selected: selected, dark: dark)

    isAccessibilityElement = true
    let kindLabel =
      item.kind == .video ? L10n.tr(.galleryFilterVideos) : L10n.tr(.galleryFilterPhotos)
    let dateLabel = item.bestDate.formatted(date: .abbreviated, time: .shortened)
    let durLabel = item.kind == .video ? ", \(item.formattedDuration)" : ""
    accessibilityLabel = "\(kindLabel), \(dateLabel)\(durLabel)"
  }

  @MainActor
  func loadThumbnail(item: GalleryItem, targetSize: CGSize, source: PhotoLibrarySource) {
    let expectedId = item.id
    activeRequestId = source.requestThumbnail(for: item, targetSize: targetSize) {
      [weak self] img in
      guard let self = self, self.currentItemId == expectedId else { return }
      if let img = img {
        self.imageView.image = img
        self.hasLoadedThumbnailForCurrentItem = true
      }
    }
  }

  func updateSelection(selecting: Bool, selected: Bool, dark: Bool) {
    selectionBorder.isHidden = !(selecting && selected)
    checkBadge.isHidden = !selecting
    if selected {
      checkBadge.backgroundColor = UIColor(
        red: 59 / 255, green: 130 / 255, blue: 246 / 255, alpha: 1)
      checkBadge.layer.borderWidth = 1.5
      checkBadge.layer.borderColor = UIColor.white.cgColor
      checkIcon.isHidden = false
      imageView.alpha = 0.85
    } else {
      checkBadge.backgroundColor = UIColor.black.withAlphaComponent(dark ? 0.35 : 0.22)
      checkBadge.layer.borderWidth = 1.5
      checkBadge.layer.borderColor = UIColor.white.withAlphaComponent(0.85).cgColor
      checkIcon.isHidden = true
      imageView.alpha = 1.0
    }
  }
}

// MARK: - GallerySectionHeaderView

private final class GallerySectionHeaderView: UICollectionReusableView {
  static let reuseId = "GallerySectionHeaderView"

  private let blurView = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
  private let titleLabel = UILabel()
  private let subtitleLabel = UILabel()
  private let selectButton = UIButton(type: .system)
  private(set) var sectionIndex: Int = 0
  var onToggleSection: ((Int) -> Void)?

  override init(frame: CGRect) {
    super.init(frame: frame)
    blurView.translatesAutoresizingMaskIntoConstraints = false
    addSubview(blurView)

    titleLabel.font = UIFont.systemFont(ofSize: 15, weight: .bold)
    titleLabel.translatesAutoresizingMaskIntoConstraints = false

    subtitleLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
    subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

    selectButton.translatesAutoresizingMaskIntoConstraints = false
    selectButton.addTarget(self, action: #selector(tappedSelect), for: .touchUpInside)

    addSubview(titleLabel)
    addSubview(subtitleLabel)
    addSubview(selectButton)

    NSLayoutConstraint.activate([
      blurView.topAnchor.constraint(equalTo: topAnchor),
      blurView.bottomAnchor.constraint(equalTo: bottomAnchor),
      blurView.leadingAnchor.constraint(equalTo: leadingAnchor),
      blurView.trailingAnchor.constraint(equalTo: trailingAnchor),

      titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
      titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

      subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 8),
      subtitleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
      subtitleLabel.trailingAnchor.constraint(
        lessThanOrEqualTo: selectButton.leadingAnchor, constant: -8),

      selectButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
      selectButton.centerYAnchor.constraint(equalTo: centerYAnchor),
      selectButton.widthAnchor.constraint(equalToConstant: 28),
      selectButton.heightAnchor.constraint(equalToConstant: 28),
    ])
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

  func configure(
    sectionIndex: Int,
    title: String,
    subtitle: String?,
    selecting: Bool,
    allSelected: Bool,
    dark: Bool
  ) {
    self.sectionIndex = sectionIndex
    blurView.effect = UIBlurEffect(
      style: dark ? .systemChromeMaterialDark : .systemUltraThinMaterialLight)
    titleLabel.text = title
    titleLabel.textColor =
      dark
      ? UIColor(red: 248 / 255, green: 250 / 255, blue: 252 / 255, alpha: 1)
      : UIColor(red: 15 / 255, green: 23 / 255, blue: 42 / 255, alpha: 1)
    subtitleLabel.text = subtitle
    subtitleLabel.textColor =
      dark
      ? UIColor(red: 148 / 255, green: 163 / 255, blue: 184 / 255, alpha: 1)
      : UIColor(red: 100 / 255, green: 116 / 255, blue: 139 / 255, alpha: 1)

    selectButton.isHidden = !selecting
    let imgName = allSelected ? "checkmark.circle.fill" : "circle"
    selectButton.setImage(
      UIImage(
        systemName: imgName,
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)),
      for: .normal)
    selectButton.tintColor =
      allSelected
      ? UIColor(red: 59 / 255, green: 130 / 255, blue: 246 / 255, alpha: 1)
      : subtitleLabel.textColor
  }

  @objc private func tappedSelect() {
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    onToggleSection?(sectionIndex)
  }
}
