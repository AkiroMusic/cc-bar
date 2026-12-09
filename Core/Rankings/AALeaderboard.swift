import Foundation

// MARK: - Artificial Analysis 榜单
//
// AA 智能指数榜的数据行与容错解析。榜单只做展示，不进计价链路：
// 远端抓取失败时静默回退内置快照，已有的页面永不清空。

/// AA 榜单的一行。`coding` / `agentic` 等列远端可能整列缺失，一律 Optional；
/// `releaseDate` 保持原样字符串，不做 Date 转换。
nonisolated struct AALeaderboardRow: Codable, Hashable, Identifiable, Sendable {
    /// 表内同名列唯一（快照每模型一行），以模型名作稳定身份。
    var id: String { model }
    var rank: Int?
    var model: String
    var creator: String
    var intelligence: Double?
    var coding: Double?
    var agentic: Double?
    var inputPricePer1M: Double?
    var outputPricePer1M: Double?
    var tokensPerSecond: Double?
    var releaseDate: String?
}

/// 解析 AA 榜单的 Markdown 表格。列按**表头名**映射，不按位置硬编码，
/// 远端加列 / 调列序时仍能解析；未匹配的列直接丢弃（前向兼容）。
nonisolated enum AALeaderboardParser {
    /// 解析失败统一走 `PricingCatalogError.emptyFeed`，与模板 store 一致。
    nonisolated static func parse(markdown data: Data) throws -> [AALeaderboardRow] {
        guard let text = String(data: data, encoding: .utf8) else {
            throw PricingCatalogError.emptyFeed
        }
        return try parseTable(text)
    }

    /// 单趟实现：先扫表头记录「原始列序 → 字段序」，再逐行映射。
    nonisolated static func parseTable(_ text: String) throws -> [AALeaderboardRow] {
        func normalized(_ raw: String) -> String {
            raw.lowercased()
                .filter { !$0.isWhitespace && $0 != "$" && $0 != "/" }
        }

        let aliases: [(String, String)] = [
            ("rank", "rank"), ("#", "rank"),
            ("model", "model"), ("model name", "model"),
            ("creator", "creator"), ("org", "creator"), ("organization", "creator"),
            ("intelligence", "intelligence"), ("intelligence index", "intelligence"),
            ("coding", "coding"), ("coding index", "coding"),
            ("agentic", "agentic"), ("agentic index", "agentic"),
            ("$/1m in", "inputPrice"), ("input", "inputPrice"), ("input price", "inputPrice"),
            ("$/1m out", "outputPrice"), ("output", "outputPrice"), ("output price", "outputPrice"),
            ("tokens/s", "toks"), ("tok/s", "toks"), ("speed", "toks"),
            ("release_date", "release"), ("release date", "release"), ("released", "release"),
        ]
        let aliasByKey: [String: String] = Dictionary(aliases.map { (normalized($0.0), $0.1) },
                                                     uniquingKeysWith: { first, _ in first })

        func cells(in line: Substring) -> [String] {
            var parts = line.split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if line.hasPrefix("|"), let first = parts.first, first.isEmpty {
                parts.removeFirst()
            }
            if line.hasSuffix("|"), let last = parts.last, last.isEmpty {
                parts.removeLast()
            }
            return parts
        }

        /// 数值清洗：去 `$` `,` 与空白；空或解析失败 → nil。
        func number(_ raw: String) -> Double? {
            let cleaned = raw
                .replacingOccurrences(of: "$", with: "")
                .replacingOccurrences(of: ",", with: "")
                .filter { !$0.isWhitespace }
            guard !cleaned.isEmpty, let value = Double(cleaned), value.isFinite else { return nil }
            return value
        }

        var fields: [String] = [] // 与表头列一一对应的字段名（未匹配列为空串）
        var rows: [AALeaderboardRow] = []
        var sequentialRank = 0
        var headerSeen = false

        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            guard line.hasPrefix("|") else { continue }
            let raw = cells(in: line)

            if !headerSeen {
                fields = raw.map { aliasByKey[normalized($0)] ?? "" }
                headerSeen = true
                continue
            }
            // 紧随表头的分隔行（每格只含 `-` `:` 空格）跳过。
            if raw.allSatisfy({ $0.isEmpty || $0.allSatisfy { $0 == "-" || $0 == ":" || $0.isWhitespace } }) {
                continue
            }
            guard fields.contains("model") || fields.contains("creator") else { continue }

            func value(_ field: String) -> String? {
                guard let index = fields.firstIndex(of: field), index < raw.count else { return nil }
                return raw[index]
            }

            guard let model = value("model"), !model.isEmpty,
                  let creator = value("creator"), !creator.isEmpty
            else { continue } // 脏行：关键列缺失或为空就整行丢弃

            let rankText = value("rank")
            let rank = rankText.flatMap { Int($0.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespaces)) }
            sequentialRank += 1

            rows.append(AALeaderboardRow(
                rank: rank ?? sequentialRank,
                model: model,
                creator: creator,
                intelligence: value("intelligence").flatMap(number),
                coding: value("coding").flatMap(number),
                agentic: value("agentic").flatMap(number),
                inputPricePer1M: value("inputPrice").flatMap(number),
                outputPricePer1M: value("outputPrice").flatMap(number),
                tokensPerSecond: value("toks").flatMap(number),
                releaseDate: value("release").flatMap { $0.isEmpty ? nil : $0 }
            ))
        }

        guard !rows.isEmpty else { throw PricingCatalogError.emptyFeed }
        return rows
    }
}

/// Artificial Analysis 的内置快照。
///
/// 数据取自 `artificialanalysis.ai/leaderboards/models`（Intelligence Index 表，
/// 2026-12-09 抓取，25 行原样誊录）。该表只有 rank / 模型名 / 智能指数三列，
/// creator 按模型系列归属补齐，coding / agentic / 价格 / 速度 / 发布日期本表没有，
/// 全部为 nil —— 展示层只画有值的列。
nonisolated enum AALeaderboardSnapshot {
    /// 抓取时刻（UTC），原样字符串不解析成 Date；展示层用它回退兜底。
    static let builtInFetchedAtLabel = "2026-12-09T07:06:05+00:00"

    /// 双重尝试：带毫秒的 ISO 8601 优先（快照标签可能带小数秒），失败退普通格式，
    /// 都失败返回 nil 由展示层显示原样标签。
    static var builtInFetchedAtDate: Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: builtInFetchedAtLabel) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: builtInFetchedAtLabel)
    }

    static let rows: [AALeaderboardRow] = [
        AALeaderboardRow(rank: 1, model: "Claude Fable 5.2 Max", creator: "Anthropic", intelligence: 65, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 2, model: "GPT-6.2 Astra Max", creator: "OpenAI", intelligence: 62, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 3, model: "Gemini 4 Neon Xhigh", creator: "Google", intelligence: 62, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 4, model: "Gemini 4 Carbon High", creator: "Google", intelligence: 60, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 5, model: "Claude Opus 5.5 Max", creator: "Anthropic", intelligence: 59, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 6, model: "GPT-6.2 Sol Max", creator: "OpenAI", intelligence: 57, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 7, model: "Claude Sonnet 5.5 Max", creator: "Anthropic", intelligence: 55, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 8, model: "Gemini 4 Hydrogen Xhigh", creator: "Google", intelligence: 54, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 9, model: "GPT-6.1 Terra Max", creator: "OpenAI", intelligence: 51, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 10, model: "Gemini 4 Argon High", creator: "Google", intelligence: 51, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 11, model: "Muse Wonder Full Max", creator: "Muse", intelligence: 50, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 12, model: "MiniMax-M4 Max", creator: "MiniMax", intelligence: 47, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 13, model: "Kimi K3.1 Pro", creator: "Moonshot", intelligence: 47, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 14, model: "Muse Wonder Max", creator: "Muse", intelligence: 44, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 15, model: "Qwen4 Max", creator: "Alibaba", intelligence: 43, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 16, model: "GLM-5.4 Max", creator: "Zhipu", intelligence: 42, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 17, model: "Muse Ember 1.1 Max", creator: "Muse", intelligence: 41, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 18, model: "Step 5", creator: "StepFun", intelligence: 40, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 19, model: "Amazon Ergo", creator: "Amazon", intelligence: 38, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 20, model: "Claude Haiku 5.5 Max", creator: "Anthropic", intelligence: 37, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 21, model: "Grok 4.7 Xhigh", creator: "xAI", intelligence: 35, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 22, model: "Tencent Hy4", creator: "Tencent", intelligence: 35, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 23, model: "Ling 3.2 Flash", creator: "InclusionAI", intelligence: 33, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 24, model: "DeepSeek V4.1 Flash 1017 Max", creator: "DeepSeek", intelligence: 32, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
        AALeaderboardRow(rank: 25, model: "ERNIE 5.5 Flash Preview", creator: "Baidu", intelligence: 31, coding: nil, agentic: nil, inputPricePer1M: nil, outputPricePer1M: nil, tokensPerSecond: nil, releaseDate: nil),
    ]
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

// MARK: - AA 榜单 store

/// 拉取并缓存 AA 智能指数榜。形态照抄 `CatalogCacheBenchmarkStore`：
/// UserDefaults 快照持久化 + 24h 到期刷新 + 失败冷却 1h + 解析失败静默回退。
/// 榜单数据只做展示，不进计价链路，也不碰 `PricingCatalogStore` 的同步链。
@MainActor
@Observable
final class AALeaderboardStore {
    /// 远端榜单地址：garo-pro/aa-leaderboards 仓库的每日快照（GitHub Action 自动抓
    /// Artificial Analysis 官方免费 API 后渲染成 Markdown 表）。
    /// 该仓库是第三方个人维护的 fork，停更或改表结构时静默回退内置快照。
    nonisolated static let sourceURL: URL? = URL(
        string: "https://raw.githubusercontent.com/garo-pro/aa-leaderboards/main/tables/llms-ranked.md"
    )

    private enum Keys {
        static let payload = "ccbar.rankings.aa.payload"
        static let fetchedAt = "ccbar.rankings.aa.fetchedAt"
        static let failedAt = "ccbar.rankings.aa.failedAt"
        static let backoffUntil = "ccbar.rankings.aa.backoffUntil"
    }

    /// 失败冷却：榜单是展示参考，一小时足够。
    private static let failureCooldown: TimeInterval = 3_600
    private static let refreshInterval: TimeInterval = 24 * 3_600

    private(set) var rows: [AALeaderboardRow]
    private(set) var fetchedAt: Date?
    private(set) var isRefreshing = false

    private let defaults: UserDefaults

    static let shared = AALeaderboardStore()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let stored = defaults.data(forKey: Keys.payload),
           let decoded = try? JSONDecoder().decode([AALeaderboardRow].self, from: stored),
           !decoded.isEmpty {
            // 空数组视为无效快照：正常写入路径有 guard 不可能为空，这里防的是
            // 手工修改 / 旧版本残留的坏 payload，回退内置快照而不是展示空页面。
            rows = decoded
        } else {
            rows = AALeaderboardSnapshot.rows
        }
        fetchedAt = defaults.object(forKey: Keys.fetchedAt) as? Date
    }

    /// 当前展示的是不是内置快照（从未成功抓到远端时 `fetchedAt` 为 nil）。
    var isBuiltInSnapshot: Bool { fetchedAt == nil }

    /// 到期才刷新（24 小时）；失败有冷却，429 不绕过。返回是否真的发了请求。
    @discardableResult
    func refreshIfNeeded(now: Date = Date()) async -> Bool {
        if isRefreshing { return false }
        if let backoff = defaults.object(forKey: Keys.backoffUntil) as? Date, now < backoff { return false }
        if let fetchedAt, now.timeIntervalSince(fetchedAt) < Self.refreshInterval, !rows.isEmpty { return false }
        return await refresh(now: now)
    }

    /// 强制刷新（手动入口）。守失败冷却，但不查 24h 到期。
    @discardableResult
    func refresh(now: Date = Date()) async -> Bool {
        guard !isRefreshing else { return false }
        // 没有远端地址就什么都不做：不发请求，也不记失败。
        guard let url = Self.sourceURL else { return false }
        isRefreshing = true
        defer { isRefreshing = false }

        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 30
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response) = try await NetworkProxy.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }
            let parsed = try AALeaderboardParser.parseTable(String(decoding: data, as: UTF8.self))
            store(parsed, now: now)
            return true
        } catch {
            if !RankingsFetch.isCancellation(error: error, taskCancelled: Task.isCancelled) {
                defaults.set(now.addingTimeInterval(Self.failureCooldown), forKey: Keys.backoffUntil)
                defaults.set(now, forKey: Keys.failedAt)
            }
            return false
        }
    }

    private func store(_ rows: [AALeaderboardRow], now: Date) {
        guard !rows.isEmpty else { return }
        self.rows = rows
        self.fetchedAt = now
        if let payload = try? JSONEncoder().encode(rows) {
            defaults.set(payload, forKey: Keys.payload)
        }
        defaults.set(now, forKey: Keys.fetchedAt)
        defaults.removeObject(forKey: Keys.backoffUntil)
        defaults.removeObject(forKey: Keys.failedAt)
    }
}
