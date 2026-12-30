import Foundation

/// Drift-free vertical pixel layout index for multi-column sectioned gallery grids.
///
/// Precomputes exact vertical pixel offsets per section:
/// `Y_s = sum_{k=0}^{s-1} (headerHeight + ceil(N_k / columns) * (cellHeight + rowSpacing))` and
/// maps a normalized scrubber fraction `p in [0, 1]` to `(sectionIndex, itemIndex)` in `O(log S)`
/// via binary search.
public struct TimelineLayout: Equatable, Sendable {
  public struct SectionMetric: Equatable, Sendable {
    public let sectionIndex: Int
    public let title: String
    public let scrubberLabel: String
    public let itemCount: Int
    public let rowCount: Int
    public let yStart: Double
    public let height: Double

    public var yEnd: Double { yStart + height }
  }

  public struct ScrollTarget: Equatable, Sendable {
    public let sectionIndex: Int
    public let itemIndex: Int
    public let label: String
  }

  public let columns: Int
  public let headerHeight: Double
  public let cellHeight: Double
  public let rowSpacing: Double
  public let sectionSpacing: Double
  public let sections: [SectionMetric]
  public let totalHeight: Double
  public let totalItems: Int

  public init(
    sectionCounts: [(title: String, scrubberLabel: String, count: Int)],
    columns: Int,
    headerHeight: Double,
    cellHeight: Double,
    rowSpacing: Double = 2,
    sectionSpacing: Double = 8
  ) {
    let cols = max(1, columns)
    self.columns = cols
    self.headerHeight = max(0, headerHeight)
    self.cellHeight = max(1, cellHeight)
    self.rowSpacing = max(0, rowSpacing)
    self.sectionSpacing = max(0, sectionSpacing)

    var metrics: [SectionMetric] = []
    metrics.reserveCapacity(sectionCounts.count)
    var y: Double = 0
    var itemTotal = 0

    for (idx, entry) in sectionCounts.enumerated() {
      let count = max(0, entry.count)
      let rows = count == 0 ? 0 : (count + cols - 1) / cols
      let gridHeight = Double(rows) * (self.cellHeight + self.rowSpacing)
      let spacing = idx + 1 < sectionCounts.count ? self.sectionSpacing : 0
      let h = self.headerHeight + gridHeight + spacing
      metrics.append(
        SectionMetric(
          sectionIndex: idx,
          title: entry.title,
          scrubberLabel: entry.scrubberLabel,
          itemCount: count,
          rowCount: rows,
          yStart: y,
          height: h))
      y += h
      itemTotal += count
    }

    self.sections = metrics
    self.totalHeight = y
    self.totalItems = itemTotal
  }

  public init(
    sections gallerySections: [GallerySection],
    columns: Int,
    headerHeight: Double,
    cellHeight: Double,
    rowSpacing: Double = 2,
    sectionSpacing: Double = 8,
    timeZone: TimeZone = .current,
    language: ResolvedLanguage? = nil
  ) {
    let counts = gallerySections.map { sec -> (title: String, scrubberLabel: String, count: Int) in
      let label: String
      if let d = sec.anchorDate {
        label = TimelineBuilder.scrubberLabel(for: d, timeZone: timeZone, language: language)
      } else {
        label = sec.title
      }
      return (title: sec.title, scrubberLabel: label, count: sec.items.count)
    }
    self.init(
      sectionCounts: counts,
      columns: columns,
      headerHeight: headerHeight,
      cellHeight: cellHeight,
      rowSpacing: rowSpacing,
      sectionSpacing: sectionSpacing)
  }

  /// Binary-searches the pixel offset corresponding to `fraction` in `[0, 1]` in `O(log S)`.
  public func target(forFraction fraction: Double) -> ScrollTarget? {
    guard !sections.isEmpty, totalHeight > 0 else { return nil }
    let p = min(1.0, max(0.0, fraction))
    let targetY = p * totalHeight

    var lo = 0
    var hi = sections.count - 1
    while lo < hi {
      let mid = lo + (hi - lo) / 2
      if sections[mid].yEnd <= targetY {
        lo = mid + 1
      } else {
        hi = mid
      }
    }

    let sec = sections[lo]
    guard sec.itemCount > 0 else {
      return ScrollTarget(sectionIndex: sec.sectionIndex, itemIndex: 0, label: sec.scrubberLabel)
    }

    let localY = max(0, targetY - sec.yStart - headerHeight)
    let rowStride = cellHeight + rowSpacing
    let row = rowStride > 0 ? Int((localY / rowStride).rounded(.down)) : 0
    let clampedRow = min(max(0, row), max(0, sec.rowCount - 1))
    let itemIndex = min(sec.itemCount - 1, clampedRow * columns)
    return ScrollTarget(
      sectionIndex: sec.sectionIndex,
      itemIndex: itemIndex,
      label: sec.scrubberLabel)
  }

  /// Inverse mapping from `(sectionIndex, itemIndex)` to normalized `[0, 1]` scroll progress.
  public func fraction(forSection sectionIndex: Int, itemIndex: Int) -> Double {
    guard !sections.isEmpty, totalHeight > 0 else { return 0 }
    let sIdx = min(max(0, sectionIndex), sections.count - 1)
    let sec = sections[sIdx]
    let clampedItem = min(max(0, itemIndex), max(0, sec.itemCount - 1))
    let row = clampedItem / columns
    let y = sec.yStart + headerHeight + Double(row) * (cellHeight + rowSpacing)
    return min(1.0, max(0.0, y / totalHeight))
  }
}
