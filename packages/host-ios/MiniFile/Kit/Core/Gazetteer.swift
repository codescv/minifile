import Foundation

/// An offline city entry with localized display names (English, Simplified Chinese, Japanese).
public struct GazetteerCity: Hashable, Sendable {
  public let enName: String
  public let zhName: String
  public let jaName: String
  public let countryCode: String
  public let point: GeoPoint

  public init(
    enName: String,
    zhName: String,
    jaName: String,
    countryCode: String,
    lat: Double,
    lon: Double
  ) {
    self.enName = enName
    self.zhName = zhName
    self.jaName = jaName
    self.countryCode = countryCode
    self.point = GeoPoint(lat: lat, lon: lon)
  }

  public func localizedName(for language: ResolvedLanguage) -> String {
    switch language {
    case .en: return enName
    case .zh: return zhName
    case .ja: return jaName
    }
  }
}

/// Offline-first, zero-network city catalog covering major Chinese, Japanese, and global cities
/// with 50 km radius matching and honest coordinate fallback beyond 50 km.
public enum Gazetteer {
  public static let defaultMaxMatchDistanceKm: Double = 50.0

  /// Returns the closest city within `maxDistanceKm` (default 50 km), or `nil` if remote.
  public static func nearestCity(
    to point: GeoPoint,
    maxDistanceKm: Double = defaultMaxMatchDistanceKm,
    cities: [GazetteerCity] = builtInCities
  ) -> GazetteerCity? {
    guard point.isValid else { return nil }
    var bestCity: GazetteerCity?
    var bestDist = maxDistanceKm
    for city in cities {
      // Fast latitude bounding box reject (~111 km per degree).
      if abs(city.point.lat - point.lat) > (maxDistanceKm / 110.0) + 0.2 { continue }
      let d = point.distanceKm(to: city.point)
      if d <= bestDist {
        bestDist = d
        bestCity = city
      }
    }
    return bestCity
  }

  /// Resolves a human-readable offline label for `point`, preferring:
  /// 1. User custom place rename (keyed by cluster ID or rounded grid key)
  /// 2. Built-in offline city catalog (within 50 km) in the active UI language
  /// 3. Coordinate fallback (`Near 31.2°N, 121.5°E`)
  public static func resolveLabel(
    for point: GeoPoint,
    clusterId: String? = nil,
    language: ResolvedLanguage? = nil,
    customNames: [String: String] = [:],
    maxDistanceKm: Double = defaultMaxMatchDistanceKm
  ) -> String {
    let lang = language ?? L10n.currentLanguage
    if let cid = clusterId, let custom = customNames[cid], !custom.isEmpty {
      return custom
    }
    let gridKey = coordinateCacheKey(for: point)
    if let custom = customNames[gridKey], !custom.isEmpty {
      return custom
    }
    if let city = nearestCity(to: point, maxDistanceKm: maxDistanceKm) {
      return city.localizedName(for: lang)
    }
    return L10n.fmt(.galleryNearCoordsFmt, formatCoordinates(point), lang: lang)
  }

  /// Stable `0.01°` (~1.1 km) rounded coordinate key for privacy-safe caching and optional lookup.
  public static func coordinateCacheKey(for point: GeoPoint) -> String {
    let rLat = (point.lat * 100.0).rounded() / 100.0
    let rLon = (point.lon * 100.0).rounded() / 100.0
    return String(format: "%.2f,%.2f", rLat, rLon)
  }

  /// Compact coordinate label such as `31.2°N, 121.5°E`.
  public static func formatCoordinates(_ point: GeoPoint) -> String {
    let latHem = point.lat >= 0 ? "N" : "S"
    let lonHem = point.lon >= 0 ? "E" : "W"
    return String(format: "%.1f°%@, %.1f°%@", abs(point.lat), latHem, abs(point.lon), lonHem)
  }

  /// Built-in offline city dictionary (China, Japan, Asia-Pacific, Americas, Europe, MEA).
  public static let builtInCities: [GazetteerCity] = [
    // China — Municipalities, Provincial Capitals, SARs & Major Cities
    GazetteerCity(
      enName: "Beijing", zhName: "北京", jaName: "北京", countryCode: "CN", lat: 39.9042, lon: 116.4074),
    GazetteerCity(
      enName: "Shanghai", zhName: "上海", jaName: "上海", countryCode: "CN", lat: 31.2304, lon: 121.4737
    ),
    GazetteerCity(
      enName: "Shenzhen", zhName: "深圳", jaName: "深圳", countryCode: "CN", lat: 22.5431, lon: 114.0579
    ),
    GazetteerCity(
      enName: "Guangzhou", zhName: "广州", jaName: "広州", countryCode: "CN", lat: 23.1291,
      lon: 113.2644),
    GazetteerCity(
      enName: "Hangzhou", zhName: "杭州", jaName: "杭州", countryCode: "CN", lat: 30.2741, lon: 120.1551
    ),
    GazetteerCity(
      enName: "Chengdu", zhName: "成都", jaName: "成都", countryCode: "CN", lat: 30.5728, lon: 104.0668),
    GazetteerCity(
      enName: "Chongqing", zhName: "重庆", jaName: "重慶", countryCode: "CN", lat: 29.4316,
      lon: 106.9123),
    GazetteerCity(
      enName: "Wuhan", zhName: "武汉", jaName: "武漢", countryCode: "CN", lat: 30.5928, lon: 114.3055),
    GazetteerCity(
      enName: "Nanjing", zhName: "南京", jaName: "南京", countryCode: "CN", lat: 32.0603, lon: 118.7969),
    GazetteerCity(
      enName: "Suzhou", zhName: "苏州", jaName: "蘇州", countryCode: "CN", lat: 31.2989, lon: 120.5853),
    GazetteerCity(
      enName: "Xi'an", zhName: "西安", jaName: "西安", countryCode: "CN", lat: 34.3416, lon: 108.9398),
    GazetteerCity(
      enName: "Tianjin", zhName: "天津", jaName: "天津", countryCode: "CN", lat: 39.3434, lon: 117.3616),
    GazetteerCity(
      enName: "Changsha", zhName: "长沙", jaName: "長沙", countryCode: "CN", lat: 28.2282, lon: 112.9388
    ),
    GazetteerCity(
      enName: "Zhengzhou", zhName: "郑州", jaName: "鄭州", countryCode: "CN", lat: 34.7466,
      lon: 113.6253),
    GazetteerCity(
      enName: "Qingdao", zhName: "青岛", jaName: "青島", countryCode: "CN", lat: 36.0671, lon: 120.3826),
    GazetteerCity(
      enName: "Xiamen", zhName: "厦门", jaName: "厦門", countryCode: "CN", lat: 24.4798, lon: 118.0894),
    GazetteerCity(
      enName: "Ningbo", zhName: "宁波", jaName: "寧波", countryCode: "CN", lat: 29.8683, lon: 121.5440),
    GazetteerCity(
      enName: "Dalian", zhName: "大连", jaName: "大連", countryCode: "CN", lat: 38.9140, lon: 121.6147),
    GazetteerCity(
      enName: "Shenyang", zhName: "沈阳", jaName: "瀋陽", countryCode: "CN", lat: 41.8057, lon: 123.4315
    ),
    GazetteerCity(
      enName: "Harbin", zhName: "哈尔滨", jaName: "ハルビン", countryCode: "CN", lat: 45.8038,
      lon: 126.5350),
    GazetteerCity(
      enName: "Changchun", zhName: "长春", jaName: "長春", countryCode: "CN", lat: 43.8171,
      lon: 125.3235),
    GazetteerCity(
      enName: "Jinan", zhName: "济南", jaName: "済南", countryCode: "CN", lat: 36.6512, lon: 117.1201),
    GazetteerCity(
      enName: "Hefei", zhName: "合肥", jaName: "合肥", countryCode: "CN", lat: 31.8206, lon: 117.2272),
    GazetteerCity(
      enName: "Fuzhou", zhName: "福州", jaName: "福州", countryCode: "CN", lat: 26.0745, lon: 119.2965),
    GazetteerCity(
      enName: "Kunming", zhName: "昆明", jaName: "昆明", countryCode: "CN", lat: 24.8801, lon: 102.8329),
    GazetteerCity(
      enName: "Guiyang", zhName: "贵阳", jaName: "貴陽", countryCode: "CN", lat: 26.6470, lon: 106.6302),
    GazetteerCity(
      enName: "Nanning", zhName: "南宁", jaName: "南寧", countryCode: "CN", lat: 22.8170, lon: 108.3665),
    GazetteerCity(
      enName: "Haikou", zhName: "海口", jaName: "海口", countryCode: "CN", lat: 20.0440, lon: 110.1999),
    GazetteerCity(
      enName: "Sanya", zhName: "三亚", jaName: "三亜", countryCode: "CN", lat: 18.2528, lon: 109.5120),
    GazetteerCity(
      enName: "Nanchang", zhName: "南昌", jaName: "南昌", countryCode: "CN", lat: 28.6829, lon: 115.8582
    ),
    GazetteerCity(
      enName: "Shijiazhuang", zhName: "石家庄", jaName: "石家荘", countryCode: "CN", lat: 38.0428,
      lon: 114.5149),
    GazetteerCity(
      enName: "Taiyuan", zhName: "太原", jaName: "太原", countryCode: "CN", lat: 37.8706, lon: 112.5489),
    GazetteerCity(
      enName: "Hohhot", zhName: "呼和浩特", jaName: "フフホト", countryCode: "CN", lat: 40.8424,
      lon: 111.7490),
    GazetteerCity(
      enName: "Lanzhou", zhName: "兰州", jaName: "蘭州", countryCode: "CN", lat: 36.0611, lon: 103.8343),
    GazetteerCity(
      enName: "Xining", zhName: "西宁", jaName: "西寧", countryCode: "CN", lat: 36.6171, lon: 101.7782),
    GazetteerCity(
      enName: "Yinchuan", zhName: "银川", jaName: "銀川", countryCode: "CN", lat: 38.4872, lon: 106.2309
    ),
    GazetteerCity(
      enName: "Urumqi", zhName: "乌鲁木齐", jaName: "ウルムチ", countryCode: "CN", lat: 43.8256,
      lon: 87.6168),
    GazetteerCity(
      enName: "Lhasa", zhName: "拉萨", jaName: "ラサ", countryCode: "CN", lat: 29.6500, lon: 91.1000),
    GazetteerCity(
      enName: "Wuxi", zhName: "无锡", jaName: "無錫", countryCode: "CN", lat: 31.4912, lon: 120.3119),
    GazetteerCity(
      enName: "Dongguan", zhName: "东莞", jaName: "東莞", countryCode: "CN", lat: 23.0207, lon: 113.7518
    ),
    GazetteerCity(
      enName: "Foshan", zhName: "佛山", jaName: "仏山", countryCode: "CN", lat: 23.0215, lon: 113.1214),
    GazetteerCity(
      enName: "Zhuhai", zhName: "珠海", jaName: "珠海", countryCode: "CN", lat: 22.2710, lon: 113.5767),
    GazetteerCity(
      enName: "Wenzhou", zhName: "温州", jaName: "温州", countryCode: "CN", lat: 27.9943, lon: 120.6994),
    GazetteerCity(
      enName: "Quanzhou", zhName: "泉州", jaName: "泉州", countryCode: "CN", lat: 24.8741, lon: 118.6757
    ),
    GazetteerCity(
      enName: "Guilin", zhName: "桂林", jaName: "桂林", countryCode: "CN", lat: 25.2740, lon: 110.2993),
    GazetteerCity(
      enName: "Lijiang", zhName: "丽江", jaName: "麗江", countryCode: "CN", lat: 26.8550, lon: 100.2278),
    GazetteerCity(
      enName: "Dali", zhName: "大理", jaName: "大理", countryCode: "CN", lat: 25.6065, lon: 100.2676),
    GazetteerCity(
      enName: "Hong Kong", zhName: "香港", jaName: "香港", countryCode: "HK", lat: 22.3193,
      lon: 114.1694),
    GazetteerCity(
      enName: "Macau", zhName: "澳门", jaName: "マカオ", countryCode: "MO", lat: 22.1987, lon: 113.5439),
    GazetteerCity(
      enName: "Taipei", zhName: "台北", jaName: "台北", countryCode: "TW", lat: 25.0330, lon: 121.5654),
    GazetteerCity(
      enName: "Taichung", zhName: "台中", jaName: "台中", countryCode: "TW", lat: 24.1477, lon: 120.6736
    ),
    GazetteerCity(
      enName: "Kaohsiung", zhName: "高雄", jaName: "高雄", countryCode: "TW", lat: 22.6273,
      lon: 120.3014),

    // Japan
    GazetteerCity(
      enName: "Tokyo", zhName: "东京", jaName: "東京", countryCode: "JP", lat: 35.6762, lon: 139.6503),
    GazetteerCity(
      enName: "Yokohama", zhName: "横滨", jaName: "横浜", countryCode: "JP", lat: 35.4437, lon: 139.6380
    ),
    GazetteerCity(
      enName: "Osaka", zhName: "大阪", jaName: "大阪", countryCode: "JP", lat: 34.6937, lon: 135.5023),
    GazetteerCity(
      enName: "Kyoto", zhName: "京都", jaName: "京都", countryCode: "JP", lat: 35.0116, lon: 135.7681),
    GazetteerCity(
      enName: "Kobe", zhName: "神户", jaName: "神戸", countryCode: "JP", lat: 34.6901, lon: 135.1956),
    GazetteerCity(
      enName: "Nagoya", zhName: "名古屋", jaName: "名古屋", countryCode: "JP", lat: 35.1815, lon: 136.9066
    ),
    GazetteerCity(
      enName: "Sapporo", zhName: "札幌", jaName: "札幌", countryCode: "JP", lat: 43.0618, lon: 141.3545),
    GazetteerCity(
      enName: "Fukuoka", zhName: "福冈", jaName: "福岡", countryCode: "JP", lat: 33.5902, lon: 130.4017),
    GazetteerCity(
      enName: "Sendai", zhName: "仙台", jaName: "仙台", countryCode: "JP", lat: 38.2682, lon: 140.8694),
    GazetteerCity(
      enName: "Hiroshima", zhName: "广岛", jaName: "広島", countryCode: "JP", lat: 34.3853,
      lon: 132.4553),
    GazetteerCity(
      enName: "Naha", zhName: "那霸", jaName: "那覇", countryCode: "JP", lat: 26.2124, lon: 127.6809),
    GazetteerCity(
      enName: "Kanazawa", zhName: "金泽", jaName: "金沢", countryCode: "JP", lat: 36.5613, lon: 136.6562
    ),

    // Asia-Pacific
    GazetteerCity(
      enName: "Seoul", zhName: "首尔", jaName: "ソウル", countryCode: "KR", lat: 37.5665, lon: 126.9780),
    GazetteerCity(
      enName: "Busan", zhName: "釜山", jaName: "釜山", countryCode: "KR", lat: 35.1796, lon: 129.0756),
    GazetteerCity(
      enName: "Jeju", zhName: "济州", jaName: "済州", countryCode: "KR", lat: 33.4996, lon: 126.5312),
    GazetteerCity(
      enName: "Singapore", zhName: "新加坡", jaName: "シンガポール", countryCode: "SG", lat: 1.3521,
      lon: 103.8198),
    GazetteerCity(
      enName: "Bangkok", zhName: "曼谷", jaName: "バンコク", countryCode: "TH", lat: 13.7563,
      lon: 100.5018),
    GazetteerCity(
      enName: "Chiang Mai", zhName: "清迈", jaName: "チェンマイ", countryCode: "TH", lat: 18.7883,
      lon: 98.9853),
    GazetteerCity(
      enName: "Phuket", zhName: "普吉", jaName: "プーケット", countryCode: "TH", lat: 7.8804, lon: 98.3923),
    GazetteerCity(
      enName: "Kuala Lumpur", zhName: "吉隆坡", jaName: "クアラルンプール", countryCode: "MY", lat: 3.1390,
      lon: 101.6869),
    GazetteerCity(
      enName: "Jakarta", zhName: "雅加达", jaName: "ジャカルタ", countryCode: "ID", lat: -6.2088,
      lon: 106.8456),
    GazetteerCity(
      enName: "Bali", zhName: "巴厘岛", jaName: "バリ", countryCode: "ID", lat: -8.6705, lon: 115.2126),
    GazetteerCity(
      enName: "Ho Chi Minh City", zhName: "胡志明市", jaName: "ホーチミン", countryCode: "VN", lat: 10.8231,
      lon: 106.6297),
    GazetteerCity(
      enName: "Hanoi", zhName: "河内", jaName: "ハノイ", countryCode: "VN", lat: 21.0285, lon: 105.8542),
    GazetteerCity(
      enName: "Manila", zhName: "马尼拉", jaName: "マニラ", countryCode: "PH", lat: 14.5995, lon: 120.9842
    ),
    GazetteerCity(
      enName: "New Delhi", zhName: "新德里", jaName: "ニューデリー", countryCode: "IN", lat: 28.6139,
      lon: 77.2090),
    GazetteerCity(
      enName: "Mumbai", zhName: "孟买", jaName: "ムンバイ", countryCode: "IN", lat: 19.0760, lon: 72.8777),
    GazetteerCity(
      enName: "Bengaluru", zhName: "班加罗尔", jaName: "ベンガルール", countryCode: "IN", lat: 12.9716,
      lon: 77.5946),
    GazetteerCity(
      enName: "Hyderabad", zhName: "海得拉巴", jaName: "ハイデラバード", countryCode: "IN", lat: 17.3850,
      lon: 78.4867),
    GazetteerCity(
      enName: "Sydney", zhName: "悉尼", jaName: "シドニー", countryCode: "AU", lat: -33.8688,
      lon: 151.2093),
    GazetteerCity(
      enName: "Melbourne", zhName: "墨尔本", jaName: "メルボルン", countryCode: "AU", lat: -37.8136,
      lon: 144.9631),
    GazetteerCity(
      enName: "Brisbane", zhName: "布里斯班", jaName: "ブリスベン", countryCode: "AU", lat: -27.4698,
      lon: 153.0251),
    GazetteerCity(
      enName: "Auckland", zhName: "奥克兰", jaName: "オークランド", countryCode: "NZ", lat: -36.8485,
      lon: 174.7633),
    GazetteerCity(
      enName: "Queenstown", zhName: "皇后镇", jaName: "クイーンズタウン", countryCode: "NZ", lat: -45.0312,
      lon: 168.6626),

    // North & South America
    GazetteerCity(
      enName: "San Francisco", zhName: "旧金山", jaName: "サンフランシスコ", countryCode: "US", lat: 37.7749,
      lon: -122.4194),
    GazetteerCity(
      enName: "San Jose", zhName: "圣何塞", jaName: "サンノゼ", countryCode: "US", lat: 37.3382,
      lon: -121.8863),
    GazetteerCity(
      enName: "Mountain View", zhName: "山景城", jaName: "マウンテンビュー", countryCode: "US", lat: 37.3861,
      lon: -122.0839),
    GazetteerCity(
      enName: "Los Angeles", zhName: "洛杉矶", jaName: "ロサンゼルス", countryCode: "US", lat: 34.0522,
      lon: -118.2437),
    GazetteerCity(
      enName: "San Diego", zhName: "圣地亚哥", jaName: "サンディエゴ", countryCode: "US", lat: 32.7157,
      lon: -117.1611),
    GazetteerCity(
      enName: "Seattle", zhName: "西雅图", jaName: "シアトル", countryCode: "US", lat: 47.6062,
      lon: -122.3321),
    GazetteerCity(
      enName: "New York", zhName: "纽约", jaName: "ニューヨーク", countryCode: "US", lat: 40.7128,
      lon: -74.0060),
    GazetteerCity(
      enName: "Boston", zhName: "波士顿", jaName: "ボストン", countryCode: "US", lat: 42.3601,
      lon: -71.0589),
    GazetteerCity(
      enName: "Washington, D.C.", zhName: "华盛顿", jaName: "ワシントンD.C.", countryCode: "US",
      lat: 38.9072, lon: -77.0369),
    GazetteerCity(
      enName: "Chicago", zhName: "芝加哥", jaName: "シカゴ", countryCode: "US", lat: 41.8781,
      lon: -87.6298),
    GazetteerCity(
      enName: "Austin", zhName: "奥斯汀", jaName: "オースティン", countryCode: "US", lat: 30.2672,
      lon: -97.7431),
    GazetteerCity(
      enName: "Miami", zhName: "迈阿密", jaName: "マイアミ", countryCode: "US", lat: 25.7617, lon: -80.1918
    ),
    GazetteerCity(
      enName: "Las Vegas", zhName: "拉斯维加斯", jaName: "ラスベガス", countryCode: "US", lat: 36.1699,
      lon: -115.1398),
    GazetteerCity(
      enName: "Denver", zhName: "丹佛", jaName: "デンバー", countryCode: "US", lat: 39.7392,
      lon: -104.9903),
    GazetteerCity(
      enName: "Honolulu", zhName: "檀香山", jaName: "ホノルル", countryCode: "US", lat: 21.3069,
      lon: -157.8583),
    GazetteerCity(
      enName: "Vancouver", zhName: "温哥华", jaName: "バンクーバー", countryCode: "CA", lat: 49.2827,
      lon: -123.1207),
    GazetteerCity(
      enName: "Toronto", zhName: "多伦多", jaName: "トロント", countryCode: "CA", lat: 43.6532,
      lon: -79.3832),
    GazetteerCity(
      enName: "Montreal", zhName: "蒙特利尔", jaName: "モントリオール", countryCode: "CA", lat: 45.5017,
      lon: -73.5673),
    GazetteerCity(
      enName: "Mexico City", zhName: "墨西哥城", jaName: "メキシコシティ", countryCode: "MX", lat: 19.4326,
      lon: -99.1332),
    GazetteerCity(
      enName: "Sao Paulo", zhName: "圣保罗", jaName: "サンパウロ", countryCode: "BR", lat: -23.5505,
      lon: -46.6333),
    GazetteerCity(
      enName: "Rio de Janeiro", zhName: "里约热内卢", jaName: "リオデジャネイロ", countryCode: "BR",
      lat: -22.9068, lon: -43.1729),
    GazetteerCity(
      enName: "Buenos Aires", zhName: "布宜诺斯艾利斯", jaName: "ブエノスアイレス", countryCode: "AR",
      lat: -34.6037, lon: -58.3816),

    // Europe & Middle East & Africa
    GazetteerCity(
      enName: "London", zhName: "伦敦", jaName: "ロンドン", countryCode: "GB", lat: 51.5074, lon: -0.1278),
    GazetteerCity(
      enName: "Edinburgh", zhName: "爱丁堡", jaName: "エディンバラ", countryCode: "GB", lat: 55.9533,
      lon: -3.1883),
    GazetteerCity(
      enName: "Paris", zhName: "巴黎", jaName: "パリ", countryCode: "FR", lat: 48.8566, lon: 2.3522),
    GazetteerCity(
      enName: "Nice", zhName: "尼斯", jaName: "ニース", countryCode: "FR", lat: 43.7102, lon: 7.2620),
    GazetteerCity(
      enName: "Berlin", zhName: "柏林", jaName: "ベルリン", countryCode: "DE", lat: 52.5200, lon: 13.4050),
    GazetteerCity(
      enName: "Munich", zhName: "慕尼黑", jaName: "ミュンヘン", countryCode: "DE", lat: 48.1351,
      lon: 11.5820),
    GazetteerCity(
      enName: "Frankfurt", zhName: "法兰克福", jaName: "フランクフルト", countryCode: "DE", lat: 50.1109,
      lon: 8.6821),
    GazetteerCity(
      enName: "Zurich", zhName: "苏黎世", jaName: "チューリッヒ", countryCode: "CH", lat: 47.3769,
      lon: 8.5417),
    GazetteerCity(
      enName: "Geneva", zhName: "日内瓦", jaName: "ジュネーブ", countryCode: "CH", lat: 46.2044, lon: 6.1432
    ),
    GazetteerCity(
      enName: "Amsterdam", zhName: "阿姆斯特丹", jaName: "アムステルダム", countryCode: "NL", lat: 52.3676,
      lon: 4.9041),
    GazetteerCity(
      enName: "Brussels", zhName: "布鲁塞尔", jaName: "ブリュッセル", countryCode: "BE", lat: 50.8503,
      lon: 4.3517),
    GazetteerCity(
      enName: "Madrid", zhName: "马德里", jaName: "マドリード", countryCode: "ES", lat: 40.4168,
      lon: -3.7038),
    GazetteerCity(
      enName: "Barcelona", zhName: "巴塞罗那", jaName: "バルセロナ", countryCode: "ES", lat: 41.3874,
      lon: 2.1686),
    GazetteerCity(
      enName: "Lisbon", zhName: "里斯本", jaName: "リスボン", countryCode: "PT", lat: 38.7223, lon: -9.1393
    ),
    GazetteerCity(
      enName: "Rome", zhName: "罗马", jaName: "ローマ", countryCode: "IT", lat: 41.9028, lon: 12.4964),
    GazetteerCity(
      enName: "Milan", zhName: "米兰", jaName: "ミラノ", countryCode: "IT", lat: 45.4642, lon: 9.1900),
    GazetteerCity(
      enName: "Venice", zhName: "威尼斯", jaName: "ヴェネツィア", countryCode: "IT", lat: 45.4408,
      lon: 12.3155),
    GazetteerCity(
      enName: "Florence", zhName: "佛罗伦萨", jaName: "フィレンツェ", countryCode: "IT", lat: 43.7696,
      lon: 11.2558),
    GazetteerCity(
      enName: "Vienna", zhName: "维也纳", jaName: "ウィーン", countryCode: "AT", lat: 48.2082, lon: 16.3738
    ),
    GazetteerCity(
      enName: "Prague", zhName: "布拉格", jaName: "プラハ", countryCode: "CZ", lat: 50.0755, lon: 14.4378),
    GazetteerCity(
      enName: "Stockholm", zhName: "斯德哥尔摩", jaName: "ストックホルム", countryCode: "SE", lat: 59.3293,
      lon: 18.0686),
    GazetteerCity(
      enName: "Copenhagen", zhName: "哥本哈根", jaName: "コペンハーゲン", countryCode: "DK", lat: 55.6761,
      lon: 12.5683),
    GazetteerCity(
      enName: "Oslo", zhName: "奥斯陆", jaName: "オスロ", countryCode: "NO", lat: 59.9139, lon: 10.7522),
    GazetteerCity(
      enName: "Helsinki", zhName: "赫尔辛基", jaName: "ヘルシンキ", countryCode: "FI", lat: 60.1699,
      lon: 24.9384),
    GazetteerCity(
      enName: "Reykjavik", zhName: "雷克雅未克", jaName: "レイキャビク", countryCode: "IS", lat: 64.1466,
      lon: -21.9426),
    GazetteerCity(
      enName: "Dublin", zhName: "都柏林", jaName: "ダブリン", countryCode: "IE", lat: 53.3498, lon: -6.2603
    ),
    GazetteerCity(
      enName: "Athens", zhName: "雅典", jaName: "アテネ", countryCode: "GR", lat: 37.9838, lon: 23.7275),
    GazetteerCity(
      enName: "Istanbul", zhName: "伊斯坦布尔", jaName: "イスタンブール", countryCode: "TR", lat: 41.0082,
      lon: 28.9784),
    GazetteerCity(
      enName: "Warsaw", zhName: "华沙", jaName: "ワルシャワ", countryCode: "PL", lat: 52.2297, lon: 21.0122
    ),
    GazetteerCity(
      enName: "Dubai", zhName: "迪拜", jaName: "ドバイ", countryCode: "AE", lat: 25.2048, lon: 55.2708),
    GazetteerCity(
      enName: "Doha", zhName: "多哈", jaName: "ドーハ", countryCode: "QA", lat: 25.2854, lon: 51.5310),
    GazetteerCity(
      enName: "Cairo", zhName: "开罗", jaName: "カイロ", countryCode: "EG", lat: 30.0444, lon: 31.2357),
    GazetteerCity(
      enName: "Cape Town", zhName: "开普敦", jaName: "ケープタウン", countryCode: "ZA", lat: -33.9249,
      lon: 18.4241),
  ]
}
