import Foundation

/// A grouped section in the gallery timeline or place view.
public struct GallerySection: Identifiable, Hashable, Sendable {
  public var id: String
  public var title: String
  public var subtitle: String?
  public var anchorDate: Date?
  public var items: [GalleryItem]

  public init(
    id: String,
    title: String,
    subtitle: String? = nil,
    anchorDate: Date? = nil,
    items: [GalleryItem]
  ) {
    self.id = id
    self.title = title
    self.subtitle = subtitle
    self.anchorDate = anchorDate
    self.items = items
  }
}

/// Pure-Swift timeline filter, sorter, and timezone-aware section bucketer.
public enum TimelineBuilder {
  /// Returns `true` when a video item still needs lazy `PHAssetResource` byte-size resolution (used
  /// for `Videos → Largest` so hot-path library scanning never hits the asset resource DB).
  public static func needsVideoSizeResolution(_ item: GalleryItem) -> Bool {
    item.kind == .video && item.sizeBytes <= 0
  }

  /// Extracts unique `PHAsset` local identifiers for videos whose real byte size is unresolved.
  public static func unresolvedVideoAssetIds(in items: [GalleryItem]) -> [String] {
    var seen = Set<String>()
    var ids: [String] = []
    for item in items where needsVideoSizeResolution(item) {
      if let id = item.origin.assetIdentifier, seen.insert(id).inserted {
        ids.append(id)
      }
    }
    return ids
  }

  /// Filters items by `MediaFilter` and orders them according to `VideoSort` (or newest-first).
  public static func filterAndSort(
    _ items: [GalleryItem],
    filter: MediaFilter,
    videoSort: VideoSort = .recent
  ) -> [GalleryItem] {
    let filtered: [GalleryItem]
    switch filter {
    case .all:
      filtered = items
    case .photos:
      filtered = items.filter { $0.kind == .image }
    case .videos:
      filtered = items.filter { $0.kind == .video }
    }

    if filter == .videos {
      switch videoSort {
      case .recent:
        return filtered.sorted { lhs, rhs in
          if lhs.bestDate != rhs.bestDate { return lhs.bestDate > rhs.bestDate }
          return lhs.id < rhs.id
        }
      case .largest:
        return filtered.sorted { lhs, rhs in
          if lhs.sizeBytes != rhs.sizeBytes { return lhs.sizeBytes > rhs.sizeBytes }
          if lhs.bestDate != rhs.bestDate { return lhs.bestDate > rhs.bestDate }
          return lhs.id < rhs.id
        }
      case .longest:
        return filtered.sorted { lhs, rhs in
          if lhs.durationSeconds != rhs.durationSeconds {
            return lhs.durationSeconds > rhs.durationSeconds
          }
          if lhs.bestDate != rhs.bestDate { return lhs.bestDate > rhs.bestDate }
          return lhs.id < rhs.id
        }
      }
    }

    return filtered.sorted { lhs, rhs in
      if lhs.bestDate != rhs.bestDate { return lhs.bestDate > rhs.bestDate }
      return lhs.id < rhs.id
    }
  }

  /// Groups media items into chronological sections using the device's current calendar/timezone.
  ///
  /// When `filter == .videos` and `videoSort != .recent`, returns a single flat section preserving
  /// the requested Largest/Longest ranking so size/duration ordering is never fractured by dates.
  public static func buildSections(
    _ items: [GalleryItem],
    filter: MediaFilter = .all,
    granularity: TimeGranularity = .day,
    videoSort: VideoSort = .recent,
    timeZone: TimeZone = .current,
    now: Date = Date(),
    language: ResolvedLanguage? = nil,
    placeLabelForSection: (([GalleryItem]) -> String?)? = nil
  ) -> [GallerySection] {
    let lang = language ?? L10n.currentLanguage
    let sorted = filterAndSort(items, filter: filter, videoSort: videoSort)
    guard !sorted.isEmpty else { return [] }

    if filter == .videos && videoSort != .recent {
      let title: String
      switch videoSort {
      case .largest: title = L10n.tr(.galleryVideoSortLargest, lang: lang)
      case .longest: title = L10n.tr(.galleryVideoSortLongest, lang: lang)
      case .recent: title = L10n.tr(.galleryFilterVideos, lang: lang)
      }
      let subtitle = sectionSubtitle(count: sorted.count, placeLabel: nil, lang: lang)
      return [
        GallerySection(
          id: "videos-\(videoSort.rawValue)",
          title: title,
          subtitle: subtitle,
          anchorDate: sorted.first?.bestDate,
          items: sorted)
      ]
    }

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    calendar.locale = lang.locale

    let todayComps = calendar.dateComponents([.year, .month, .day], from: now)
    let yesterdayDate = calendar.date(byAdding: .day, value: -1, to: now) ?? now
    let yesterdayComps = calendar.dateComponents([.year, .month, .day], from: yesterdayDate)

    let dayFmt = DateFormatter()
    dayFmt.calendar = calendar
    dayFmt.timeZone = timeZone
    dayFmt.locale = lang.locale
    dayFmt.setLocalizedDateFormatFromTemplate("EEE, MMM d")

    let dayWithYearFmt = DateFormatter()
    dayWithYearFmt.calendar = calendar
    dayWithYearFmt.timeZone = timeZone
    dayWithYearFmt.locale = lang.locale
    dayWithYearFmt.setLocalizedDateFormatFromTemplate("EEE, MMM d, yyyy")

    let monthFmt = DateFormatter()
    monthFmt.calendar = calendar
    monthFmt.timeZone = timeZone
    monthFmt.locale = lang.locale
    monthFmt.setLocalizedDateFormatFromTemplate("MMMM yyyy")

    var orderedKeys: [String] = []
    var buckets: [String: (title: String, date: Date, items: [GalleryItem])] = [:]

    for item in sorted {
      let comps = calendar.dateComponents([.year, .month, .day], from: item.bestDate)
      let y = comps.year ?? 1970
      let m = comps.month ?? 1
      let d = comps.day ?? 1

      let key: String
      let title: String
      switch granularity {
      case .day:
        key = String(format: "%04d-%02d-%02d", y, m, d)
        if y == todayComps.year && m == todayComps.month && d == todayComps.day {
          title = L10n.tr(.galleryToday, lang: lang)
        } else if y == yesterdayComps.year && m == yesterdayComps.month && d == yesterdayComps.day {
          title = L10n.tr(.galleryYesterday, lang: lang)
        } else if y == todayComps.year {
          title = dayFmt.string(from: item.bestDate)
        } else {
          title = dayWithYearFmt.string(from: item.bestDate)
        }
      case .month:
        key = String(format: "%04d-%02d", y, m)
        title = monthFmt.string(from: item.bestDate)
      case .year:
        key = String(format: "%04d", y)
        title = String(y)
      }

      if var existing = buckets[key] {
        existing.items.append(item)
        buckets[key] = existing
      } else {
        orderedKeys.append(key)
        buckets[key] = (title: title, date: item.bestDate, items: [item])
      }
    }

    return orderedKeys.compactMap { key in
      guard let entry = buckets[key] else { return nil }
      let place = placeLabelForSection?(entry.items)
      let subtitle = sectionSubtitle(count: entry.items.count, placeLabel: place, lang: lang)
      return GallerySection(
        id: key,
        title: entry.title,
        subtitle: subtitle,
        anchorDate: entry.date,
        items: entry.items)
    }
  }

  /// Formats scrubber bubble label (e.g., `Nov 2026`).
  public static func scrubberLabel(
    for date: Date,
    timeZone: TimeZone = .current,
    language: ResolvedLanguage? = nil
  ) -> String {
    let lang = language ?? L10n.currentLanguage
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let fmt = DateFormatter()
    fmt.calendar = calendar
    fmt.timeZone = timeZone
    fmt.locale = lang.locale
    fmt.setLocalizedDateFormatFromTemplate("MMM yyyy")
    return fmt.string(from: date)
  }

  private static func sectionSubtitle(
    count: Int,
    placeLabel: String?,
    lang: ResolvedLanguage
  ) -> String {
    let countText =
      count == 1
      ? L10n.tr(.browserItemOne, lang: lang)
      : L10n.fmt(.browserItemsCountFmt, count, lang: lang)
    if let place = placeLabel, !place.isEmpty {
      return "\(countText) · \(place)"
    }
    return countText
  }
}
