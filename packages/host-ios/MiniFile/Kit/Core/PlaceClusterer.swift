import Foundation

/// A geographically clustered group of photos/videos (or the trailing `No location` bucket).
public struct PlaceCluster: Identifiable, Hashable, Sendable {
  public let id: String
  public var label: String
  public let centroid: GeoPoint?
  public let isNoLocation: Bool
  public let items: [GalleryItem]
  public let earliestDate: Date?
  public let latestDate: Date?

  public init(
    id: String,
    label: String,
    centroid: GeoPoint?,
    isNoLocation: Bool,
    items: [GalleryItem],
    earliestDate: Date?,
    latestDate: Date?
  ) {
    self.id = id
    self.label = label
    self.centroid = centroid
    self.isNoLocation = isNoLocation
    self.items = items
    self.earliestDate = earliestDate
    self.latestDate = latestDate
  }
}

/// Pure-Swift spatial clusterer: 0.1° grid quantization + 8-neighbor union-find merging (<= 15 km)
/// with antimeridian (±180°) & polar wraparound handling, offline Gazetteer labeling, and 100%
/// item-count reconciliation via trailing `No location`.
public enum PlaceClusterer {
  public static let noLocationClusterId = "no-location"
  public static let gridStepDegrees: Double = 0.1
  public static let mergeRadiusKm: Double = 15.0

  private struct GridCell: Hashable {
    let latBucket: Int
    let lonBucket: Int
  }

  private static let lonBucketCount = 3600  // [-180, 180) at 0.1°
  private static let latBucketCount = 1800  // [-90, 90] at 0.1°

  /// Clusters `items` into spatial groups + optional trailing `No location` cluster. Guarantees
  /// `clusters.reduce(0) { $0 + $1.items.count } == items.count`.
  public static func cluster(
    _ items: [GalleryItem],
    mergeRadiusKm: Double = PlaceClusterer.mergeRadiusKm,
    language: ResolvedLanguage? = nil,
    customNames: [String: String] = [:]
  ) -> [PlaceCluster] {
    let lang = language ?? L10n.currentLanguage
    var cellItems: [GridCell: [GalleryItem]] = [:]
    var noLocationItems: [GalleryItem] = []

    for item in items {
      guard let geo = item.geo, geo.isValid else {
        noLocationItems.append(item)
        continue
      }
      let cell = quantize(geo)
      cellItems[cell, default: []].append(item)
    }

    let cells = Array(cellItems.keys)
    let cellToIndex = Dictionary(uniqueKeysWithValues: cells.enumerated().map { ($1, $0) })

    // Compute per-cell Cartesian centroids for accurate distance checks across ±180°.
    let cellCentroids: [GeoPoint] = cells.map { cell in
      sphericalCentroid(cellItems[cell]!.compactMap(\.geo))
    }

    // Union-Find over grid cells.
    var parent = Array(0..<cells.count)
    func find(_ x: Int) -> Int {
      var cur = x
      while parent[cur] != cur {
        parent[cur] = parent[parent[cur]]
        cur = parent[cur]
      }
      return cur
    }
    func union(_ a: Int, _ b: Int) {
      let ra = find(a)
      let rb = find(b)
      if ra != rb { parent[rb] = ra }
    }

    for (idx, cell) in cells.enumerated() {
      let cA = cellCentroids[idx]
      // At high latitudes (|lat| > 85°), longitude cells converge tightly; inspect all nearby
      // high-lat cells.
      if abs(cA.lat) > 85.0 {
        for (otherIdx, otherCell) in cells.enumerated() where otherIdx > idx {
          if abs(otherCell.latBucket - cell.latBucket) <= 2 {
            if cA.distanceKm(to: cellCentroids[otherIdx]) <= mergeRadiusKm {
              union(idx, otherIdx)
            }
          }
        }
        continue
      }

      for dLat in -1...1 {
        let nLat = cell.latBucket + dLat
        guard nLat >= 0 && nLat < latBucketCount else { continue }
        for dLon in -1...1 {
          if dLat == 0 && dLon == 0 { continue }
          let nLon = (cell.lonBucket + dLon + lonBucketCount) % lonBucketCount
          let neighbor = GridCell(latBucket: nLat, lonBucket: nLon)
          if let nIdx = cellToIndex[neighbor], nIdx > idx {
            if cA.distanceKm(to: cellCentroids[nIdx]) <= mergeRadiusKm {
              union(idx, nIdx)
            }
          }
        }
      }
    }

    var componentItems: [Int: [GalleryItem]] = [:]
    for (idx, cell) in cells.enumerated() {
      let root = find(idx)
      componentItems[root, default: []].append(contentsOf: cellItems[cell] ?? [])
    }

    var clusters: [PlaceCluster] = []
    clusters.reserveCapacity(componentItems.count + (noLocationItems.isEmpty ? 0 : 1))

    for (_, group) in componentItems {
      let sortedGroup = group.sorted { a, b in
        if a.bestDate != b.bestDate { return a.bestDate > b.bestDate }
        return a.id < b.id
      }
      let centroid = sphericalCentroid(sortedGroup.compactMap(\.geo))
      let clusterId = "place:\(Gazetteer.coordinateCacheKey(for: centroid))"
      let label = Gazetteer.resolveLabel(
        for: centroid,
        clusterId: clusterId,
        language: lang,
        customNames: customNames)
      clusters.append(
        PlaceCluster(
          id: clusterId,
          label: label,
          centroid: centroid,
          isNoLocation: false,
          items: sortedGroup,
          earliestDate: sortedGroup.last?.bestDate,
          latestDate: sortedGroup.first?.bestDate))
    }

    clusters.sort { a, b in
      if a.items.count != b.items.count { return a.items.count > b.items.count }
      let da = a.latestDate ?? .distantPast
      let db = b.latestDate ?? .distantPast
      if da != db { return da > db }
      return a.id < b.id
    }

    if !noLocationItems.isEmpty {
      let sortedNoLoc = noLocationItems.sorted { a, b in
        if a.bestDate != b.bestDate { return a.bestDate > b.bestDate }
        return a.id < b.id
      }
      clusters.append(
        PlaceCluster(
          id: noLocationClusterId,
          label: L10n.tr(.galleryNoLocation, lang: lang),
          centroid: nil,
          isNoLocation: true,
          items: sortedNoLoc,
          earliestDate: sortedNoLoc.last?.bestDate,
          latestDate: sortedNoLoc.first?.bestDate))
    }

    return clusters
  }

  /// Dominant place label for a date section's items (used for section subtitles like
  /// `48 items · Shanghai`).
  public static func dominantPlaceLabel(
    for items: [GalleryItem],
    language: ResolvedLanguage? = nil,
    customNames: [String: String] = [:]
  ) -> String? {
    let located = items.filter { $0.geo?.isValid == true }
    guard !located.isEmpty else { return nil }
    let clusters = cluster(located, language: language, customNames: customNames)
      .filter { !$0.isNoLocation }
    return clusters.first?.label
  }

  private static func quantize(_ point: GeoPoint) -> GridCell {
    let clampedLat = min(89.999999, max(-90.0, point.lat))
    var normLon = point.lon.truncatingRemainder(dividingBy: 360.0)
    if normLon >= 180.0 { normLon -= 360.0 }
    if normLon < -180.0 { normLon += 360.0 }
    let latB = min(latBucketCount - 1, max(0, Int(floor((clampedLat + 90.0) / gridStepDegrees))))
    let lonB = min(lonBucketCount - 1, max(0, Int(floor((normLon + 180.0) / gridStepDegrees))))
    return GridCell(latBucket: latB, lonBucket: lonB)
  }

  /// Computes spherical centroid via 3D unit vectors so ±180° antimeridian clusters never average
  /// to 0°.
  public static func sphericalCentroid(_ points: [GeoPoint]) -> GeoPoint {
    guard !points.isEmpty else { return GeoPoint(lat: 0, lon: 0) }
    var x = 0.0
    var y = 0.0
    var z = 0.0
    for p in points {
      let latR = p.lat * .pi / 180.0
      let lonR = p.lon * .pi / 180.0
      let cosLat = cos(latR)
      x += cosLat * cos(lonR)
      y += cosLat * sin(lonR)
      z += sin(latR)
    }
    let n = Double(points.count)
    x /= n
    y /= n
    z /= n
    let hyp = sqrt(x * x + y * y)
    let lat = atan2(z, hyp) * 180.0 / .pi
    let lon = atan2(y, x) * 180.0 / .pi
    return GeoPoint(lat: lat, lon: lon)
  }
}
