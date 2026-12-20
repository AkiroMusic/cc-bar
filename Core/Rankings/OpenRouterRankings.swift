import Foundation

// MARK: - OpenRouter 用量榜
//
// `datasets/rankings-daily` 返回近 30 天按模型 × 日的 token 用量（`data` 行数组 +
// `meta`，官方 api-reference 确认无分页字段）。客户端按模型聚合出 top 25 展示。
// 端点已核对（2026-12-09）：不带 Bearer GET 返回 401，需要 OpenRouter API key。
// 榜单数据只做展示，不进计价链路。

/// 每日明细行：一个模型一天的 token 总量。
nonisolated struct OpenRouterDailyRow: Sendable, Equatable {
    var date: String
    var modelPermaslug: String
    var tokens: Int
}

/// 聚合后的一行：一个模型的窗口内总 token。
nonisolated struct OpenRouterUsageRow: Codable, Hashable, Identifiable, Sendable {
    var id: String { model }
    var model: String
    var totalTokens: Int
}

/// 键名容错解码 + 聚合。
///
/// - 官方把 `total_tokens` 编码为十进制字符串避免 64 位截断，数字字面量也兼容
///   （字符串优先，其次 NSNumber 走 Int64，防溢出丢行）。
/// - `other` 行是官方把 top 50 之外所有模型汇成的一条日聚合，不属于单个模型，
///   解码层与聚合层双重跳过。
nonisolated enum OpenRouterRankingsParser {
    /// 必需键的别名表（键序即优先级）。缺任一必需键的行丢弃。
    private static let dateKeys = ["date", "day"]
    private static let slugKeys = ["model_permaslug", "modelPermaslug", "model"]
    private static let tokenKeys = ["tokens", "total_tokens", "tokens_total"]

    /// `total_tokens`：字符串优先解码再 Int 转换；数字字面量走 NSNumber 兜底。
    private static func tokens(_ raw: Any?) -> Int? {
        if let text = raw as? String {
            let cleaned = text.trimmingCharacters(in: .whitespaces)
            guard !cleaned.isEmpty, let value = Int64(cleaned) else { return nil }
            return value <= Int64(Int.max) ? Int(value) : nil
        }
        if let number = raw as? NSNumber {
            let value = number.int64Value
            return value <= Int64(Int.max) ? Int(value) : nil
        }
        return nil
    }

    /// 解析响应的 `data` 行数组。信封错误（无 `data` 或不是行数组）整批 throw。
    nonisolated static func decodeDaily(data: Data) throws -> [OpenRouterDailyRow] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["data"] as? [[String: Any]]
        else { throw PricingCatalogError.emptyFeed }

        var result: [OpenRouterDailyRow] = []
        for row in rows {
            let date = dateKeys.lazy.compactMap { row[$0] as? String }.first
            let slug = slugKeys.lazy.compactMap { row[$0] as? String }.first
            // Self. 前缀：局部常量 `tokens` 与静态函数 `tokens` 同名，
            // 新版编译器（Xcode 26.3）会把闭包里的 `tokens` 解析成尚未初始化的局部
            // 常量，泛型推断报错；限定后两种工具链行为一致。
            let tokens = tokenKeys.lazy.compactMap { Self.tokens(row[$0]) }.first
            guard let date, !date.isEmpty, let slug, !slug.isEmpty, let tokens else { continue }
            // 汇总行不属于任何模型，直接跳过。
            if slug.caseInsensitiveCompare("other") == .orderedSame { continue }
            result.append(OpenRouterDailyRow(date: date, modelPermaslug: slug, tokens: tokens))
        }
        return result
    }

    /// `meta.as_of`：官方标注的数据期。响应里没有时返回 nil。
    nonisolated static func decodeAsOf(data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let meta = root["meta"] as? [String: Any]
        else { return nil }
        let candidates = ["as_of", "asOf"]
        return candidates.lazy.compactMap { meta[$0] as? String }.first
    }

    /// 按模型聚合 token、降序、取前 `top`。防御性再滤一次 `other`。
    nonisolated static func aggregate(daily: [OpenRouterDailyRow], top: Int) -> [OpenRouterUsageRow] {
        var totals: [String: Int] = [:]
        for row in daily where row.modelPermaslug.caseInsensitiveCompare("other") != .orderedSame {
            totals[row.modelPermaslug, default: 0] += row.tokens
        }
        return totals
            .map { OpenRouterUsageRow(model: $0.key, totalTokens: $0.value) }
            .sorted {
                if $0.totalTokens != $1.totalTokens { return $0.totalTokens > $1.totalTokens }
                return $0.model.localizedStandardCompare($1.model) == .orderedAscending
            }
            .prefix(top)
            .map { $0 }
    }
}

// MARK: - OpenRouter 用量榜 store

/// 拉取并缓存 OpenRouter 用量榜。形态与 `CatalogCacheBenchmarkStore` 同款：
/// 24h 到期刷新 + 失败冷却 1h + 失败不清空已有行。
@MainActor
@Observable
final class OpenRouterRankingsStore {
    /// 已核对存在的官方端点；不带 Bearer 返回 401，请求前必须先读到 key。
    nonisolated static let endpointURL = URL(string: "https://openrouter.ai/api/v1/datasets/rankings-daily")!

    private enum Keys {
        static let payload = "ccbar.rankings.openrouter.payload"
        static let fetchedAt = "ccbar.rankings.openrouter.fetchedAt"
        static let failedAt = "ccbar.rankings.openrouter.failedAt"
        static let backoffUntil = "ccbar.rankings.openrouter.backoffUntil"
    }

    /// 聚合后保留的行数，与 Arena 榜单一致。
    static let topCount = 25

    /// 失败冷却：429 与其他失败同走 1h，不绕过退避。
    private static let failureCooldown: TimeInterval = 3_600
    private static let refreshInterval: TimeInterval = 24 * 3_600

    /// 持久化信封：行 + 窗口 + 官方数据期。窗口与 asOf 不再单独设 UserDefaults 键，
    /// 全部随 payload 一起读写，restore 也只认这一份。
    nonisolated struct StoredPayload: Codable {
        var rows: [OpenRouterUsageRow]
        var windowStart: String
        var windowEnd: String
        var asOf: String?
    }

    private(set) var rows: [OpenRouterUsageRow] = []
    private(set) var windowStart: String?
    private(set) var windowEnd: String?
    /// 官方 `meta.as_of`；响应缺失时为 nil。
    private(set) var asOf: String?
    private(set) var fetchedAt: Date?
    private(set) var isRefreshing = false

    private let defaults: UserDefaults

    static let shared = OpenRouterRankingsStore()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        restore()
    }

    private func restore() {
        if let stored = defaults.data(forKey: Keys.payload),
           let decoded = try? JSONDecoder().decode(StoredPayload.self, from: stored) {
            rows = decoded.rows
            windowStart = decoded.windowStart
            windowEnd = decoded.windowEnd
            asOf = decoded.asOf
        }
        fetchedAt = defaults.object(forKey: Keys.fetchedAt) as? Date
    }

    /// 到期才刷新（24 小时）；失败有冷却，429 不绕过。返回是否真的发了请求。
    /// 没有 key 时直接不发请求、不记失败。
    @discardableResult
    func refreshIfNeeded(now: Date = Date()) async -> Bool {
        guard OpenRouterAuth.loadFromKeychain() != nil else { return false }
        if isRefreshing { return false }
        if let backoff = defaults.object(forKey: Keys.backoffUntil) as? Date, now < backoff { return false }
        if let fetchedAt, now.timeIntervalSince(fetchedAt) < Self.refreshInterval, !rows.isEmpty { return false }
        return await refresh(now: now)
    }

    /// 手动重试入口：绕过 24h 到期，但**守失败冷却**——
    /// 「不为了手动刷新绕过限流」；修复 key 后先调 `clearBackoff()` 再刷新。
    @discardableResult
    func retry(now: Date = Date()) async -> Bool {
        guard OpenRouterAuth.loadFromKeychain() != nil else { return false }
        if let backoff = defaults.object(forKey: Keys.backoffUntil) as? Date, now < backoff { return false }
        return await refresh(now: now)
    }

    /// 清掉失败冷却。仅在用户修复了凭据（保存 key）之后调用，
    /// 不作为日常刷新入口，避免绕过 429 退避。
    func clearBackoff() {
        defaults.removeObject(forKey: Keys.backoffUntil)
        defaults.removeObject(forKey: Keys.failedAt)
    }

    @discardableResult
    func refresh(now: Date = Date()) async -> Bool {
        guard !isRefreshing else { return false }
        guard let apiKey = OpenRouterAuth.loadFromKeychain() else { return false }
        isRefreshing = true
        defer { isRefreshing = false }

        do {
            let window = Self.makeWindow(now: now)
            var request = URLRequest(url: window.url)
            request.httpMethod = "GET"
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.timeoutInterval = 30
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response) = try await NetworkProxy.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }
            let daily = try OpenRouterRankingsParser.decodeDaily(data: data)
            let asOf = OpenRouterRankingsParser.decodeAsOf(data: data)
            let aggregated = OpenRouterRankingsParser.aggregate(daily: daily, top: Self.topCount)
            store(aggregated, window: (window.start, window.end), asOf: asOf, now: now)
            return true
        } catch {
            if !RankingsFetch.isCancellation(error: error, taskCancelled: Task.isCancelled) {
                defaults.set(now.addingTimeInterval(Self.failureCooldown), forKey: Keys.backoffUntil)
                defaults.set(now, forKey: Keys.failedAt)
            }
            return false
        }
    }

    /// 请求 URL 的 UTC 30 自然日窗口：end = 今天 UTC 的前一天，start = end − 29 天。
    /// 同时返回窗口两端字符串，展示层与持久化共用同一份，不二次推算。
    nonisolated static func makeWindow(now: Date) -> (url: URL, start: String, end: String) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        let todayUTC = calendar.startOfDay(for: now)
        let end = calendar.date(byAdding: .day, value: -1, to: todayUTC) ?? todayUTC
        let start = calendar.date(byAdding: .day, value: -29, to: end) ?? end
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        let startLabel = formatter.string(from: start)
        let endLabel = formatter.string(from: end)
        var components = URLComponents(url: endpointURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "start_date", value: startLabel),
            URLQueryItem(name: "end_date", value: endLabel),
        ]
        return (components.url!, startLabel, endLabel)
    }

    private func store(_ rows: [OpenRouterUsageRow], window: (start: String, end: String), asOf: String?, now: Date) {
        guard !rows.isEmpty else { return }
        self.rows = rows
        self.windowStart = window.start
        self.windowEnd = window.end
        self.asOf = asOf
        self.fetchedAt = now
        if let payload = try? JSONEncoder().encode(
            StoredPayload(rows: rows, windowStart: window.start, windowEnd: window.end, asOf: asOf)
        ) {
            defaults.set(payload, forKey: Keys.payload)
        }
        defaults.set(now, forKey: Keys.fetchedAt)
        defaults.removeObject(forKey: Keys.backoffUntil)
        defaults.removeObject(forKey: Keys.failedAt)
    }
}
