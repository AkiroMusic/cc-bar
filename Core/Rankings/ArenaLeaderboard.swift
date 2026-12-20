import Foundation

// MARK: - Arena 榜单（LMArena Leaderboard）
//
// 官方数据集 `lmarena-ai/leaderboard-dataset`（CC BY 4.0）的文本榜最新快照：
// 风格控制口径 `text_style_control`（2025-05-16 起为文本榜默认口径）的 `latest` split。
// 通过 Hugging Face datasets-server 的 `filter` JSON API 按 category 过滤，无需 API key。
// 榜单只做展示，不进计价链路；抓取失败静默回退内置快照，页面永不清空。

/// Arena 文本榜分类。
nonisolated enum ArenaCategory: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case overall
    case coding

    var id: String { rawValue }
}

/// Arena 榜单的一行。同一模型可能同时出现在 Overall 与 Coding 两个分类里，
/// 身份要带分类，不能只用模型名。
nonisolated struct ArenaLeaderboardRow: Codable, Hashable, Identifiable, Sendable {
    var id: String { "\(category.rawValue)|\(model)" }
    var rank: Int
    var model: String
    var organization: String
    var license: String?
    var rating: Double
    var ratingLower: Double?
    var ratingUpper: Double?
    var voteCount: Int?
    var category: ArenaCategory
    var publishDate: String
}

/// 解析 datasets-server `/filter` 响应。
nonisolated enum ArenaLeaderboardParser {
    /// 单次请求行数：接口按 rank 升序返回，多取一些再客户端排序截断，
    /// 避免服务端顺序变化或同分类混入脏行时缺少名次。
    nonisolated static let fetchLength = 100

    /// 构造 `/filter` 请求 URL。`where` 是 datasets-server 的过滤语法：`"category"='overall'`。
    nonisolated static func makeURL(category: ArenaCategory) -> URL {
        var components = URLComponents(string: "https://datasets-server.huggingface.co/filter")!
        components.queryItems = [
            URLQueryItem(name: "dataset", value: "lmarena-ai/leaderboard-dataset"),
            URLQueryItem(name: "config", value: "text_style_control"),
            URLQueryItem(name: "split", value: "latest"),
            URLQueryItem(name: "where", value: "\"category\"='\(category.rawValue)'"),
            URLQueryItem(name: "offset", value: "0"),
            URLQueryItem(name: "length", value: String(fetchLength)),
        ]
        return components.url!
    }

    /// 解析响应并按 rank 升序返回该分类前 `top` 行；信封或结果不对时 throw。
    nonisolated static func decode(data: Data, category: ArenaCategory, top: Int) throws -> [ArenaLeaderboardRow] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["rows"] as? [[String: Any]]
        else { throw PricingCatalogError.emptyFeed }

        let parsed = items.compactMap { item -> ArenaLeaderboardRow? in
            guard let row = item["row"] as? [String: Any] else { return nil }
            return parseRow(row, expected: category)
        }
        let ranked = parsed.sorted { $0.rank < $1.rank }
        var seen = Set<String>()
        var result: [ArenaLeaderboardRow] = []
        for row in ranked where seen.insert(row.model).inserted {
            result.append(row)
            if result.count == top { break }
        }
        guard !result.isEmpty else { throw PricingCatalogError.emptyFeed }
        return result
    }

    private nonisolated static func parseRow(_ row: [String: Any], expected: ArenaCategory) -> ArenaLeaderboardRow? {
        guard let model = nonEmptyString(row["model_name"]),
              let organization = nonEmptyString(row["organization"]),
              let rating = double(row["rating"]),
              let rank = integer(row["rank"]), rank > 0
        else { return nil }
        let categoryText = nonEmptyString(row["category"]) ?? expected.rawValue
        guard let category = ArenaCategory(rawValue: categoryText), category == expected else { return nil }
        return ArenaLeaderboardRow(
            rank: rank,
            model: model,
            organization: organization,
            license: nonEmptyString(row["license"]),
            rating: rating,
            ratingLower: double(row["rating_lower"]),
            ratingUpper: double(row["rating_upper"]),
            voteCount: integer(row["vote_count"]).map { max(0, $0) },
            category: category,
            publishDate: nonEmptyString(row["leaderboard_publish_date"]) ?? ""
        )
    }

    private nonisolated static func nonEmptyString(_ raw: Any?) -> String? {
        guard let text = raw as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// datasets-server 可能把数字编码成 JSON number 或字符串，两种都接受；
    /// 排除 Bool（NSNumber 桥接会把 true/false 也当成数字）。
    private nonisolated static func double(_ raw: Any?) -> Double? {
        if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let value = number.doubleValue
            return value.isFinite ? value : nil
        }
        if let text = raw as? String,
           let value = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)),
           value.isFinite {
            return value
        }
        return nil
    }

    private nonisolated static func integer(_ raw: Any?) -> Int? {
        guard let value = double(raw),
              value >= Double(Int.min), value <= Double(Int.max)
        else { return nil }
        return Int(value.rounded())
    }
}

/// Arena 数据集里的 organization 是小写 slug，展示时换成品牌写法；未知值原样展示。
nonisolated enum ArenaOrganization {
    private static let displayNames: [String: String] = [
        "openai": "OpenAI",
        "anthropic": "Anthropic",
        "google": "Google",
        "meta": "Meta",
        "moonshot": "Moonshot",
        "xiaomi": "Xiaomi",
        "deepseek": "DeepSeek",
        "alibaba": "Alibaba",
        "xai": "xAI",
        "zai": "Z.ai",
        "minimax": "MiniMax",
        "bytedance": "ByteDance",
        "baidu": "Baidu",
        "tencent": "Tencent",
        "stepfun": "StepFun",
    ]

    nonisolated static func displayName(_ raw: String) -> String {
        displayNames[raw.lowercased()] ?? raw
    }
}

/// Arena 文本榜的内置快照。
///
/// 数据取自 HF datasets-server `filter` 接口（`config=text_style_control`、`split=latest`、
/// `category=overall` / `coding`，2026-12-20 抓取，`leaderboard_publish_date = 2026-12-18`），
/// 各取 Top 25 原样誊录；rating 与置信区间四舍五入到两位小数，票数取整。
/// 抓取失败、无网络或接口结构变化时静默回退这份快照，页面不空。
nonisolated enum ArenaLeaderboardSnapshot {
    static let publishDate = "2026-12-18"

    static let rows: [ArenaLeaderboardRow] = [
        // Overall
        ArenaLeaderboardRow(rank: 1, model: "GPT-6.3 Astra (Max)", organization: "openai", license: "Proprietary", rating: 1549.64, ratingLower: 1538.58, ratingUpper: 1560.69, voteCount: 4143, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 2, model: "Gemini 4 Carbon (High)", organization: "google", license: "Proprietary", rating: 1527.01, ratingLower: 1520.4, ratingUpper: 1533.62, voteCount: 12069, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 3, model: "Gemini 4 Argon (High)", organization: "google", license: "Proprietary", rating: 1522.66, ratingLower: 1518.12, ratingUpper: 1527.21, voteCount: 44564, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 4, model: "Gemini 4 Neon (xHigh)", organization: "google", license: "Proprietary", rating: 1513.53, ratingLower: 1507.17, ratingUpper: 1519.89, voteCount: 13829, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 5, model: "Muse Wonder (Max)", organization: "meta", license: "Proprietary", rating: 1513.16, ratingLower: 1507.97, ratingUpper: 1518.35, voteCount: 24740, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 6, model: "Claude Fable 5.2 (Max)", organization: "anthropic", license: "Proprietary", rating: 1506.55, ratingLower: 1499.52, ratingUpper: 1513.58, voteCount: 10305, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 7, model: "Claude Fable 5 (High)", organization: "anthropic", license: "Proprietary", rating: 1503.91, ratingLower: 1499.73, ratingUpper: 1508.09, voteCount: 45001, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 8, model: "Claude Opus 5.5 (High)", organization: "anthropic", license: "Proprietary", rating: 1503.72, ratingLower: 1498.48, ratingUpper: 1508.96, voteCount: 24236, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 9, model: "Claude Opus 4.6 (High)", organization: "anthropic", license: "Proprietary", rating: 1502.9, ratingLower: 1499.64, ratingUpper: 1506.16, voteCount: 83742, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 10, model: "Claude Opus 4.7 (High)", organization: "anthropic", license: "Proprietary", rating: 1501.27, ratingLower: 1497.5, ratingUpper: 1505.04, voteCount: 63760, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 11, model: "Claude Fable 5.1 (Max)", organization: "anthropic", license: "Proprietary", rating: 1500.95, ratingLower: 1495.95, ratingUpper: 1505.94, voteCount: 27156, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 12, model: "Muse Spark 1.3 (Max)", organization: "meta", license: "Proprietary", rating: 1497.42, ratingLower: 1492.9, ratingUpper: 1501.94, voteCount: 38714, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 13, model: "Claude Opus 4.6", organization: "anthropic", license: "Proprietary", rating: 1496.38, ratingLower: 1493.19, ratingUpper: 1499.56, voteCount: 88547, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 14, model: "Gemini 3.8 Flash (High)", organization: "google", license: "Proprietary", rating: 1496.05, ratingLower: 1492.36, ratingUpper: 1499.74, voteCount: 108650, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 15, model: "Gemini Helium (xHigh)", organization: "google", license: "Proprietary", rating: 1495.51, ratingLower: 1485.96, ratingUpper: 1505.06, voteCount: 5582, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 16, model: "Gemini 4 Hydrogen (xHigh)", organization: "google", license: "Proprietary", rating: 1494.49, ratingLower: 1488.15, ratingUpper: 1500.83, voteCount: 12936, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 17, model: "Claude Opus 4.7", organization: "anthropic", license: "Proprietary", rating: 1494, ratingLower: 1490.23, ratingUpper: 1497.78, voteCount: 64820, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 18, model: "Muse Spark 1.2 (xHigh)", organization: "meta", license: "Proprietary", rating: 1493.92, ratingLower: 1488.85, ratingUpper: 1498.99, voteCount: 24527, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 19, model: "Muse Spark 1.1", organization: "meta", license: "Proprietary", rating: 1491.46, ratingLower: 1487.29, ratingUpper: 1495.64, voteCount: 45060, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 20, model: "Gemini 3.7 Flash (High)", organization: "google", license: "Proprietary", rating: 1490.18, ratingLower: 1485.48, ratingUpper: 1494.88, voteCount: 32829, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 21, model: "Muse Spark", organization: "meta", license: "Proprietary", rating: 1489.95, ratingLower: 1484.18, ratingUpper: 1495.72, voteCount: 13921, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 22, model: "Claude Opus 5 (High)", organization: "anthropic", license: "Proprietary", rating: 1489.61, ratingLower: 1485.98, ratingUpper: 1493.24, voteCount: 72828, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 23, model: "Claude Opus 5 (Max)", organization: "anthropic", license: "Proprietary", rating: 1488.69, ratingLower: 1483.96, ratingUpper: 1493.41, voteCount: 35311, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 24, model: "Kimi K3 (Max)", organization: "moonshot", license: "Kimi K3 license", rating: 1488, ratingLower: 1484.02, ratingUpper: 1491.98, voteCount: 51763, category: .overall, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 25, model: "Gemini 3.1 Pro Preview", organization: "google", license: "Proprietary", rating: 1486.95, ratingLower: 1484.03, ratingUpper: 1489.88, voteCount: 131202, category: .overall, publishDate: "2026-12-18"),
        // Coding
        ArenaLeaderboardRow(rank: 1, model: "GPT-6.3 Astra (Max)", organization: "openai", license: "Proprietary", rating: 1575.29, ratingLower: 1550.02, ratingUpper: 1600.55, voteCount: 574, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 2, model: "Gemini 4 Argon (High)", organization: "google", license: "Proprietary", rating: 1557.31, ratingLower: 1549.63, ratingUpper: 1564.99, voteCount: 9454, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 3, model: "Gemini 4 Carbon (High)", organization: "google", license: "Proprietary", rating: 1555.27, ratingLower: 1542.42, ratingUpper: 1568.11, voteCount: 2408, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 4, model: "Gemini 4 Neon (xHigh)", organization: "google", license: "Proprietary", rating: 1553.46, ratingLower: 1541.39, ratingUpper: 1565.53, voteCount: 2865, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 5, model: "Muse Wonder (Max)", organization: "meta", license: "Proprietary", rating: 1551.25, ratingLower: 1542.14, ratingUpper: 1560.36, voteCount: 5512, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 6, model: "Claude Opus 4.7 (High)", organization: "anthropic", license: "Proprietary", rating: 1551.2, ratingLower: 1545.35, ratingUpper: 1557.05, voteCount: 18208, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 7, model: "Claude Fable 5 (High)", organization: "anthropic", license: "Proprietary", rating: 1551.03, ratingLower: 1544.61, ratingUpper: 1557.45, voteCount: 11537, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 8, model: "GPT-6 Astra (Max)", organization: "openai", license: "Proprietary", rating: 1549.74, ratingLower: 1541, ratingUpper: 1558.47, voteCount: 5687, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 9, model: "Gemini Helium (xHigh)", organization: "google", license: "Proprietary", rating: 1548.66, ratingLower: 1527.11, ratingUpper: 1570.2, voteCount: 825, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 10, model: "Claude Opus 4.6 (High)", organization: "anthropic", license: "Proprietary", rating: 1547.58, ratingLower: 1542.26, ratingUpper: 1552.91, voteCount: 21555, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 11, model: "Claude Opus 4.6", organization: "anthropic", license: "Proprietary", rating: 1546.78, ratingLower: 1541.67, ratingUpper: 1551.89, voteCount: 24351, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 12, model: "Claude Opus 4.7", organization: "anthropic", license: "Proprietary", rating: 1546.47, ratingLower: 1540.66, ratingUpper: 1552.27, voteCount: 18431, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 13, model: "GPT-6.1 Sol (Max)", organization: "openai", license: "Proprietary", rating: 1544.92, ratingLower: 1534.71, ratingUpper: 1555.13, voteCount: 4338, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 14, model: "Claude Opus 5.5 (High)", organization: "anthropic", license: "Proprietary", rating: 1542.67, ratingLower: 1533.16, ratingUpper: 1552.18, voteCount: 5065, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 15, model: "Muse Spark 1.2 (xHigh)", organization: "meta", license: "Proprietary", rating: 1542.48, ratingLower: 1533.48, ratingUpper: 1551.48, voteCount: 5699, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 16, model: "Muse Ember 1.0 (Max)", organization: "meta", license: "Proprietary", rating: 1541.4, ratingLower: 1528.89, ratingUpper: 1553.9, voteCount: 2762, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 17, model: "MiMo-V2.6-Pro", organization: "xiaomi", license: "MIT", rating: 1537.64, ratingLower: 1519.52, ratingUpper: 1555.76, voteCount: 1072, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 18, model: "Kimi K3 (Max)", organization: "moonshot", license: "Kimi K3 license", rating: 1537.22, ratingLower: 1530.9, ratingUpper: 1543.55, voteCount: 12173, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 19, model: "GPT-6.1 Terra (Max)", organization: "openai", license: "Proprietary", rating: 1536.74, ratingLower: 1524.75, ratingUpper: 1548.73, voteCount: 2970, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 20, model: "Kimi K3.1 Pro (Max)", organization: "moonshot", license: "Kimi K3.1 Pro License", rating: 1536.05, ratingLower: 1524.07, ratingUpper: 1548.04, voteCount: 2842, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 21, model: "Muse Spark 1.3 (Max)", organization: "meta", license: "Proprietary", rating: 1535, ratingLower: 1527.71, ratingUpper: 1542.3, voteCount: 9179, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 22, model: "Muse Spark 1.1", organization: "meta", license: "Proprietary", rating: 1534.27, ratingLower: 1527.91, ratingUpper: 1540.62, voteCount: 12364, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 23, model: "Claude Opus 4.8 (High)", organization: "anthropic", license: "Proprietary", rating: 1533.57, ratingLower: 1527.79, ratingUpper: 1539.36, voteCount: 17044, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 24, model: "Claude Fable 5.1 (Max)", organization: "anthropic", license: "Proprietary", rating: 1533.44, ratingLower: 1524.28, ratingUpper: 1542.59, voteCount: 5041, category: .coding, publishDate: "2026-12-18"),
        ArenaLeaderboardRow(rank: 25, model: "GPT-5.6 Sol (xHigh)", organization: "openai", license: "Proprietary", rating: 1532.96, ratingLower: 1526.36, ratingUpper: 1539.56, voteCount: 11455, category: .coding, publishDate: "2026-12-18"),
    ]

    nonisolated static func rows(for category: ArenaCategory) -> [ArenaLeaderboardRow] {
        rows.filter { $0.category == category }
    }
}

// MARK: - 抓取取消判定（两个榜单 store 共用）

/// 模板 store 的 catch-all 会把任务取消也记进冷却（切页取消后 1h 内停在旧数据）；
/// 这里先判取消再走失败分支，规则与 `PricingCatalogStore` 的既有教训一致。
nonisolated enum RankingsFetch {
    /// 请求是否因取消而失败：任务本身被取消、`CancellationError` 或
    /// `URLError(.cancelled)`（URLSession 把取消包装成它抛出）。
    nonisolated static func isCancellation(error: Error, taskCancelled: Bool) -> Bool {
        if taskCancelled { return true }
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }
}

// MARK: - Arena 榜单 store

/// 拉取并缓存 Arena 文本榜（Overall / Coding 两份分类）。形态照抄 `CatalogCacheBenchmarkStore`：
/// UserDefaults 快照持久化 + 24h 到期刷新 + 失败冷却 1h + 解析失败静默回退内置快照。
/// 榜单数据只做展示，不进计价链路，也不碰 `PricingCatalogStore` 的同步链。
@MainActor
@Observable
final class ArenaLeaderboardStore {
    static let topCount = 25

    private enum Keys {
        static let payload = "ccbar.rankings.arena.payload"
        static let fetchedAt = "ccbar.rankings.arena.fetchedAt"
        static let failedAt = "ccbar.rankings.arena.failedAt"
        static let backoffUntil = "ccbar.rankings.arena.backoffUntil"
    }

    /// 失败冷却：榜单是展示参考，一小时足够。
    private static let failureCooldown: TimeInterval = 3_600
    private static let refreshInterval: TimeInterval = 24 * 3_600

    private(set) var boards: [ArenaCategory: [ArenaLeaderboardRow]]
    private(set) var fetchedAt: Date?
    private(set) var isRefreshing = false

    private let defaults: UserDefaults

    static let shared = ArenaLeaderboardStore()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        boards = Dictionary(uniqueKeysWithValues: ArenaCategory.allCases.map {
            ($0, ArenaLeaderboardSnapshot.rows(for: $0))
        })
        restore()
    }

    /// 当前展示的是不是内置快照（从未成功抓到远端时 `fetchedAt` 为 nil）。
    var isBuiltInSnapshot: Bool { fetchedAt == nil }

    private func restore() {
        guard let stored = defaults.data(forKey: Keys.payload),
              let decoded = try? JSONDecoder().decode([String: [ArenaLeaderboardRow]].self, from: stored)
        else { return }
        var restored: [ArenaCategory: [ArenaLeaderboardRow]] = [:]
        for category in ArenaCategory.allCases {
            if let rows = decoded[category.rawValue], !rows.isEmpty {
                restored[category] = rows
            }
        }
        guard !restored.isEmpty else { return }
        for (category, rows) in restored {
            boards[category] = rows
        }
        // 只恢复了一半（历史脏缓存）不当作已刷新，下次进入自动补拉。
        if restored.count == ArenaCategory.allCases.count {
            fetchedAt = defaults.object(forKey: Keys.fetchedAt) as? Date
        }
    }

    /// 到期才刷新（24 小时）；失败有冷却，429 不绕过。返回是否真的拿到新数据。
    @discardableResult
    func refreshIfNeeded(now: Date = Date()) async -> Bool {
        if isRefreshing { return false }
        if let backoff = defaults.object(forKey: Keys.backoffUntil) as? Date, now < backoff { return false }
        if let fetchedAt, now.timeIntervalSince(fetchedAt) < Self.refreshInterval { return false }
        return await refresh(now: now)
    }

    /// 强制刷新（守失败冷却）。两份分类都成功后一起提交；任一份失败保留旧数据并记 1h 冷却。
    @discardableResult
    func refresh(now: Date = Date()) async -> Bool {
        guard !isRefreshing else { return false }
        isRefreshing = true
        defer { isRefreshing = false }

        do {
            async let overall = Self.fetchBoard(category: .overall)
            async let coding = Self.fetchBoard(category: .coding)
            let (overallRows, codingRows) = try await (overall, coding)
            store([.overall: overallRows, .coding: codingRows], now: now)
            return true
        } catch {
            if !RankingsFetch.isCancellation(error: error, taskCancelled: Task.isCancelled) {
                defaults.set(now.addingTimeInterval(Self.failureCooldown), forKey: Keys.backoffUntil)
                defaults.set(now, forKey: Keys.failedAt)
            }
            return false
        }
    }

    private nonisolated static func fetchBoard(category: ArenaCategory) async throws -> [ArenaLeaderboardRow] {
        var request = URLRequest(url: ArenaLeaderboardParser.makeURL(category: category))
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await NetworkProxy.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try ArenaLeaderboardParser.decode(data: data, category: category, top: topCount)
    }

    private func store(_ boards: [ArenaCategory: [ArenaLeaderboardRow]], now: Date) {
        guard ArenaCategory.allCases.allSatisfy({ !(boards[$0] ?? []).isEmpty }) else { return }
        self.boards = boards
        fetchedAt = now
        let payload = Dictionary(uniqueKeysWithValues: boards.map { ($0.key.rawValue, $0.value) })
        if let data = try? JSONEncoder().encode(payload) {
            defaults.set(data, forKey: Keys.payload)
        }
        defaults.set(now, forKey: Keys.fetchedAt)
        defaults.removeObject(forKey: Keys.backoffUntil)
        defaults.removeObject(forKey: Keys.failedAt)
    }
}
