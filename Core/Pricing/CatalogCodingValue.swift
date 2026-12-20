import Foundation

// MARK: - 缓存感知口径（Coding）
//
// 模型页除「按标价混合」的 Chat 口径外，还有一个考虑缓存读写占比的 Coding 口径：
// 一次请求里，输入侧 token 只有未命中部分按 input 价、命中部分按 cache read 价、
// 写入部分按 cache write 价。命中率 h = read / (read + write)，先算有效输入单价，
// 再按实测 Coding 负载的输入/输出占比（输出 ≈0.4%，见 `CatalogCacheAssumption.codingOutputShare`）
// 与输出价加权，最后取倒数得到每美元 token 数。
//
// 本文件只放纯计算与样本聚合：
// - `CatalogCacheAssumption`：假设值 / 滑杆范围 / 建议值门槛
// - `CatalogCacheMix`：把外部传入的命中率夹到合法区间
// - `CatalogCodingValue`：有效输入单价与购买力
// - `CatalogCacheSample` / `CatalogHitRateEstimate`：本机 30 天样本的聚合与门槛判断
// - `CatalogCacheHitRateEstimator`：按聚合器 revision 记忆，供模型页每帧读取
//
// 视图层只负责本地化与控件，不在这里调用 `tr`（`tr` 是 @MainActor）。

/// 各供应商生态公开可查的缓存命中率实测，按「后端供应商」归档。
///
/// 口径必须诚实标注，**只有同口径的条目才允许进建议值均值**：
/// - 本口径为 `read / (read + write)`（分母不含 output 与未缓存 input）。
/// - Requesty 的按 harness 表与 wokey 的 Codex 观测原始口径是 `cached_tokens / input_tokens`；
///   编程 agent 的未缓存 input 实测只占 0.017%（arXiv 2611.20873），两种口径差值可忽略，视为同口径。
/// - 「会话内中位数」「repeat-call 单点」「全 workload 的 provider 级」等不同口径只展示、不进均值。
nonisolated enum CatalogCacheBenchmarks {
    /// 单条公开实测。`inAverage` 标记是否与建议值口径一致。
    nonisolated struct Entry: Equatable, Sendable {
        let harness: String
        let hitRate: Double
        let note: String
        let inAverage: Bool
        /// provider 级条目对应的远端行 key（`vertex_gemini` 等）。nil 表示 agent 级实测，
        /// 自动抓取的同名行会**替换**它而不是重复追加。
        let remoteKey: String?

        init(
            _ harness: String,
            _ hitRate: Double,
            note: String,
            inAverage: Bool = true,
            remoteKey: String? = nil
        ) {
            self.harness = harness
            self.hitRate = hitRate
            self.note = note
            self.inAverage = inAverage
            self.remoteKey = remoteKey
        }
    }

    /// key 为 `ModelCatalogSource.rawValue`。
    nonisolated private static let byProvider: [String: [Entry]] = [
        // Requesty 按 harness 实测（全部测在 Anthropic 后端上），Oct / Nov 两期合并；
        // Cline / Pi / Hermes Agent 在 11 月样本量不足退出，保留 10 月值并标注月份。
        // 加 arXiv 十周聚合与官方 /usage 示例两条精确口径派生。
        // 建议值 = 23 条同口径条目的算术平均 0.9280。
        "anthropic": [
            Entry("Cline", 0.9600, note: "Requesty 2026-10"),
            Entry("Roo Code", 0.9557, note: "Requesty 2026-10"),
            Entry("GitHub Copilot", 0.9545, note: "Requesty 2026-10"),
            Entry("Cursor", 0.9542, note: "Requesty 2026-10"),
            Entry("Pi", 0.9458, note: "Requesty 2026-10"),
            Entry("Kilo Code", 0.9382, note: "Requesty 2026-10"),
            Entry("OpenCode", 0.9375, note: "Requesty 2026-10"),
            Entry("Hermes Agent", 0.9278, note: "Requesty 2026-10"),
            Entry("Zed", 0.9198, note: "Requesty 2026-10"),
            Entry("Zoo Code", 0.8966, note: "Requesty 2026-10"),
            Entry("Claude Code", 0.8522, note: "Requesty 2026-10"),
            Entry("Qwen Code", 0.8187, note: "Requesty 2026-10"),
            Entry("Kilo Code", 0.9563, note: "Requesty 2026-11"),
            Entry("OpenCode", 0.9465, note: "Requesty 2026-11"),
            Entry("Cursor", 0.9456, note: "Requesty 2026-11"),
            Entry("GitHub Copilot", 0.9411, note: "Requesty 2026-11"),
            Entry("Zoo Code", 0.9343, note: "Requesty 2026-11"),
            Entry("Zed", 0.9302, note: "Requesty 2026-11"),
            Entry("Roo Code", 0.9174, note: "Requesty 2026-11"),
            Entry("Qwen Code", 0.9161, note: "Requesty 2026-11"),
            Entry("Claude Code", 0.8935, note: "Requesty 2026-11"),
            Entry("Claude Code（十周聚合）", 0.9516, note: "arXiv 2611.20873"),
            Entry("Claude Code（官方 /usage 示例）", 0.9495, note: "官方文档"),
            // Requesty 2026-11 provider 级（全 workload，cached/input 口径同上）。
            // 与 agent 级口径一致，进均值会让建议值偏向「Anthropic 直连全流量」，
            // 所以只展示。Vertex (Claude) 0.8760 与 Bedrock 0.8715 同理（转售链路）。
            Entry("Anthropic provider 级", 0.8041, note: "Requesty 2026-11，全 workload", inAverage: false, remoteKey: "anthropic"),
        ],
        // wokey.ai 按 Codex × GPT 观测（2026-12-01 周，65 个用户，第三方观测站）：
        // 会话内中位数 96.5% 口径排除新会话与路由 miss，与全请求口径不同，只展示；
        // 全请求 93.0% 与 Requesty harness 表同口径，进均值。
        // Requesty 2026-11 的 OpenAI 76.06% 是 provider 级全 workload，口径不同，只展示。
        "openai": [
            Entry("Codex（会话内中位数，65 用户）", 0.9650, note: "wokey.ai 2026-12-01 周", inAverage: false),
            Entry("Codex（全部请求）", 0.9300, note: "wokey.ai 2026-12-01 周"),
            Entry("OpenAI provider 级", 0.7606, note: "Requesty 2026-11，全 workload", inAverage: false, remoteKey: "openai"),
        ],
        // Gemini 生态的观测口径彼此冲突：provider 级（Vertex 全 workload）45.2% 与
        // coding benchmark 95.3% 差 50 个百分点，同一模型在不同流量下结论相反。
        // 平均它们是伪科学，所以 Gemini 页不给建议值。
        "google": [
            Entry("Vertex (Gemini) provider 级", 0.4521, note: "Requesty 2026-11，全 workload，15 家最低", inAverage: false, remoteKey: "vertex_gemini"),
            Entry("Gemini 4 Neon", 0.8460, note: "Requesty rankings 2026-09-28–11-30", inAverage: false),
            Entry("Gemini 4 Argon", 0.7020, note: "Requesty rankings 2026-09-28–11-30", inAverage: false),
            Entry("Gemini 4 Hydrogen", 0.9530, note: "Requesty coding benchmark，129 任务同一 agent", inAverage: false),
            Entry("gemini-4-carbon（Factory 托管）", 0.4400, note: "Factory-AI issue #96，缓存疑似失效", inAverage: false),
        ],
        // Command Code 目录混装 DeepSeek / Step / MiMo / Qwen 等。DeepSeek 有两条：
        // Requesty 网关级是真实 agent 流量但只覆盖 DeepSeek 家模型、不覆盖整页；
        // repeat-call 单点不是 agent 口径。两条都只展示。
        "commandcode": [
            Entry("DeepSeek 网关级", 0.8568, note: "Requesty 2026-11，DeepSeek 家流量", inAverage: false, remoteKey: "deepseek"),
            Entry("DeepSeek V4-Flash（repeat call 单点）", 0.9780, note: "china-llm.com，非 agent 口径", inAverage: false),
        ],
        // OpenCode harness 有实测（Oct / Nov 两期），但口径是 Anthropic 后端；
        // Go 页模型来自多家供应商，该值仅供参口，不作建议值。
        "openCodeGo": [
            Entry("OpenCode", 0.9375, note: "Requesty 2026-10，Anthropic 后端口径", inAverage: false),
            Entry("OpenCode", 0.9465, note: "Requesty 2026-11，Anthropic 后端口径", inAverage: false),
        ],
        // models.dev 页混装所有供应商，单一家族的实测不适用，没有建议值；把已整理的
        // 各生态公开实测汇总展示，口径不符的只展示不进均值。
        "modelsDev": [
            Entry("Claude Code（十周聚合）", 0.9516, note: "arXiv 2611.20873，Anthropic 后端", inAverage: false),
            Entry("Claude Code（官方 /usage 示例）", 0.9495, note: "官方文档，Anthropic 后端", inAverage: false),
            Entry("Claude Code", 0.8522, note: "Requesty 2026-10，Anthropic 后端", inAverage: false),
            Entry("Claude Code", 0.8935, note: "Requesty 2026-11，Anthropic 后端", inAverage: false),
            Entry("Codex（全部请求）", 0.9300, note: "wokey.ai 2026-12-01 周，OpenAI 后端", inAverage: false),
            Entry("Vertex (Gemini) provider 级", 0.4521, note: "Requesty 2026-11，全 workload", inAverage: false),
            Entry("Gemini 4 Hydrogen", 0.9530, note: "Requesty coding benchmark", inAverage: false),
            Entry("DeepSeek 网关级", 0.8568, note: "Requesty 2026-11，DeepSeek 家流量", inAverage: false),
        ],
    ]

    /// 该供应商页可展示的全部公开实测（含口径不符的条目）。
    /// - Parameter remote: 自动抓取的 Requesty provider 级行；nil / 空时只用内置快照。
    ///   同 `remoteKey` 的内置条目被远端值**替换**（否则会重复），远端新 key 追加到对应页。
    nonisolated static func samples(
        for providerID: String,
        remote: [CatalogBenchmarkProviderRow] = []
    ) -> [Entry] {
        var entries = byProvider[providerID] ?? []
        guard !remote.isEmpty else { return entries }
        let remoteByKey = Dictionary(remote.map { ($0.providerKey, $0) }, uniquingKeysWith: { first, _ in first })
        // 远端覆盖内置的 provider 级条目；agent 级实测（remoteKey == nil）不动。
        entries = entries.filter { entry in
            guard let key = entry.remoteKey else { return true }
            return remoteByKey[key] == nil
        }
        let period = remote.first?.periodLabel ?? ""
        for row in remote where row.catalogSourceID == providerID {
            entries.append(.init(
                row.displayLabel,
                row.hitRate,
                note: "Requesty \(period)，全 workload（自动抓取）",
                inAverage: false,
                remoteKey: row.providerKey
            ))
        }
        return entries
    }

    /// 与本口径一致的条目的算术平均；没有同口径条目时返回 nil（该页不给建议值）。
    /// 远端抓取条目全部是 `inAverage: false`，建议值只信任人工核对过的同口径数据，
    /// 因此不受自动抓取影响。
    nonisolated static func average(for providerID: String) -> Double? {
        let entries = byProvider[providerID]?.filter(\.inAverage) ?? []
        guard !entries.isEmpty else { return nil }
        return entries.map(\.hitRate).reduce(0, +) / Double(entries.count)
    }
}

// MARK: - 远端命中率快照

/// Requesty 数据页 provider 级的一行，解析自 `data.json`。
/// `catalogSourceID` 是它在本 App 中归属的模型页（原四 provider 页的 key：
/// `anthropic` / `openai` / `google` / `commandcode`，对应 `CatalogCacheBenchmarks` 的内置样本表）。
nonisolated struct CatalogBenchmarkProviderRow: Sendable, Equatable, Codable {
    var providerKey: String
    var displayLabel: String
    var hitRate: Double
    var catalogSourceID: String
    var periodLabel: String
}

/// 把 Requesty 的 `data.json` 行映射到本 App 的供应商页。
/// `vertex_claude` / `bedrock` 是 Claude 转售链路，归 Claude 页展示；
/// 其余（melious 等无对应页的）忽略。
nonisolated enum CatalogBenchmarkMapping {
    nonisolated static func sourceID(for providerKey: String) -> String? {
        switch providerKey {
        case "anthropic": return "anthropic"
        case "openai": return "openai"
        case "vertex_gemini": return "google"
        case "deepseek": return "commandcode"
        case "vertex_claude", "bedrock": return "anthropic"
        default: return nil
        }
    }

    nonisolated static func displayLabel(for providerKey: String) -> String {
        switch providerKey {
        case "vertex_claude": return "Vertex (Claude)"
        case "vertex_gemini": return "Vertex (Gemini)"
        default:
            return providerKey.capitalized
        }
    }
}

/// 解析 Requesty `data.json` 的 provider 行。
/// 结构：`rows: [{provider, provider_label, cache_hit_rate}]`，`cache_hit_rate` 为 0-1 小数。
nonisolated enum CatalogBenchmarkPayloadParser {
    nonisolated static func parse(
        data: Data,
        period: String
    ) throws -> [CatalogBenchmarkProviderRow] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["rows"] as? [[String: Any]]
        else { throw PricingCatalogError.emptyFeed }
        var result: [CatalogBenchmarkProviderRow] = []
        for row in rows {
            guard let key = row["provider"] as? String,
                  let rate = (row["cache_hit_rate"] as? NSNumber)?.doubleValue,
                  rate.isFinite, rate >= 0, rate <= 1,
                  let sourceID = CatalogBenchmarkMapping.sourceID(for: key)
            else { continue }
            let label = (row["provider_label"] as? String) ?? CatalogBenchmarkMapping.displayLabel(for: key)
            result.append(.init(
                providerKey: key,
                displayLabel: label,
                hitRate: rate,
                catalogSourceID: sourceID,
                periodLabel: period
            ))
        }
        guard !result.isEmpty else { throw PricingCatalogError.emptyFeed }
        return result
    }
}

/// Coding 口径用到的假设值。集中一处，便于调参与测试引用同一份数字。
nonisolated enum CatalogCacheAssumption {
    /// 全局冷启动起点：Claude 生态 23 条同口径实测的算术平均。
    ///
    /// 只在两种情况下被用作滑杆初值：本机样本不足且该供应商**没有**同口径公开样本
    /// （openai 之外的非 Anthropic 页），或设置里还没有存过任何值。
    /// 有供应商专属均值时（anthropic / openai），建议值优先用 `CatalogCacheBenchmarks.average(for:)`。
    /// 注意它与统计页 `UsageTotals.cacheHitRate` 的分母不同（后者含未缓存 input），
    /// 两处数字会差几个百分点，UI 需要同时给出解释。
    ///
    /// 样本共 23 条（Oct 12 + Nov 9 + 精确口径 2），**原始分母不同**：
    /// - Requesty 2026-10 分 agent 实测，原始口径是 `cached_tokens / input_tokens`
    ///   （分母含未缓存 input）：Cline 0.9600、Roo Code 0.9557、GitHub Copilot 0.9545、
    ///   Cursor 0.9542、Pi 0.9458、Kilo Code 0.9382、OpenCode 0.9375、Hermes Agent 0.9278、
    ///   Zed 0.9198、Zoo Code 0.8966、Claude Code 0.8522、Qwen Code 0.8187。
    ///   本口径 `read / (read + write)` 的分母不含未缓存 input，严格说这 12 个值略偏低；
    ///   但编程 agent 的未缓存 input 实测只占 0.017%（arXiv 2611.20873），差值可忽略。
    /// - 精确 `read / (read + write)` 的两条：
    ///   arXiv 2611.20873 十周数据 940936494 / (940936494 + 47824830) ≈ 0.9516；
    ///   官方 Claude Code /usage 示例 940000 / (940000 + 50000) = 0.9495。
    ///
    /// 算术平均 ≈ 0.9280（21 条 agent 级 + arXiv + 官方示例）。用平均值而不是中位数：
    /// 用户明确要求平均值；23 条的中位数 0.9382 与平均值相差约 1.0 个百分点，
    /// 两种取法不改变排序结论。
    static let publicAverage: Double = 0.9280
    /// 实测 Coding 负载的 output token 占比。来源：arXiv 2611.20873《Re-Reading Is Not Free》
    /// （Claude Code 十周真实用量，约 10 亿 token）实测 0.365%；另有三个独立个人样本
    /// 0.27%–0.4%，量级一致。取上沿 0.4% 留余量；输入侧权重即 `1 − codingOutputShare`。
    /// Chat 口径的 75:25 是声明性假设，与本值刻意不同（见 `CatalogSort.blendedInputShare`）。
    static let codingOutputShare: Double = 0.004
    /// 滑杆允许的完整区间。纯函数同样把 h 夹到 0...1；`SettingsStore` 用这一份做持久化 clamp。
    /// 下界取 0：允许用户表达完全无缓存（0）或全命中（1）两种极端，便于验证公式退化。
    static let sliderRange: ClosedRange<Double> = 0...1
    static let sliderStep: Double = 0.005
    /// 本机建议值的最低缓存读写量（read + creation）。低于它回落到公开平均值。
    static let minimumCachedInputTokens: Int = 1_000_000
    /// 本机建议值的最低请求数。token 加权比率不是伯努利试验，这条只用于挡掉极小样本。
    static let minimumRequests: Int = 50
    /// 样本窗口天数。
    static let windowDays: Int = 30
}

/// 当前生效的缓存混合假设。所有入口都经这里夹取，避免 NaN / 越界值流进排序。
nonisolated struct CatalogCacheMix: Equatable, Sendable {
    var hitRate: Double

    init(hitRate: Double) {
        let finite = hitRate.isFinite ? hitRate : CatalogCacheAssumption.publicAverage
        self.hitRate = min(max(finite, 0), 1)
    }
}

nonisolated enum CatalogCodingValue {
    /// 输入/输出权重取实测 Coding 负载（`CatalogCacheAssumption.codingOutputShare`），
    /// 不沿用 Chat 口径的固定 75:25——编程 agent 的输出占比实测约 0.4%，
    /// 固定 25% 会把输出价权重放大数十倍，排序被输出价主导。
    static let inputShare = 1 - CatalogCacheAssumption.codingOutputShare
    static let outputShare = CatalogCacheAssumption.codingOutputShare

    /// Coding 综合单价：
    ///
    ///     effInput = h × cacheRead + (1 − h) × cacheWrite
    ///     unit = (1 − o) × effInput + o × output   （o = 实测输出占比，约 0.4%）
    ///
    /// 降级规则：
    /// - 缺 cache write 价：未命中部分按 input 价计，即 `h × read + (1 − h) × input`
    /// - 缺 cache read 价：无法区分缓存，`effInput = input`（权重仍是实测口径）
    /// - 缺 input 或 output：返回 nil，未知不能当作 0
    static func unitPrice(
        input: Double?,
        cacheRead: Double?,
        cacheWrite: Double?,
        output: Double?,
        hitRate: Double
    ) -> Double? {
        guard let i = sanitized(input), let o = sanitized(output) else { return nil }
        let h = CatalogCacheMix(hitRate: hitRate).hitRate
        let read = sanitized(cacheRead)
        let write = sanitized(cacheWrite)

        let effectiveInput: Double
        switch (read, write) {
        case let (r?, w?):
            effectiveInput = h * r + (1 - h) * w
        case let (r?, nil):
            effectiveInput = h * r + (1 - h) * i
        case (nil, _):
            effectiveInput = i
        }
        return inputShare * effectiveInput + outputShare * o
    }

    /// 每美元能买到的 token 数。`nil` = 价格不完整；`+∞` = 综合单价为 0。
    static func purchasingPower(
        input: Double?,
        cacheRead: Double?,
        cacheWrite: Double?,
        output: Double?,
        hitRate: Double
    ) -> Double? {
        guard let unit = unitPrice(
            input: input,
            cacheRead: cacheRead,
            cacheWrite: cacheWrite,
            output: output,
            hitRate: hitRate
        ) else { return nil }
        if unit == 0 { return .infinity }
        return 1_000_000 / unit
    }

    /// 负数、NaN、无穷都当作未标注，与 `CatalogSort.sanitized` 保持同一判定。
    static func sanitized(_ price: Double?) -> Double? {
        guard let price, price.isFinite, price >= 0 else { return nil }
        return price
    }
}

// MARK: - 本机命中率样本

/// 近 30 天本机日志里可用于估计缓存命中率的聚合样本。
nonisolated struct CatalogCacheSample: Equatable, Sendable {
    var cacheReadTokens: Int
    var cacheCreationTokens: Int
    var requestCount: Int
    /// 被零写守卫剔除的 (app, 模型族) 组数，用于 UI 解释。
    var excludedImplicitCachingGroups: Int

    static let empty = CatalogCacheSample(
        cacheReadTokens: 0,
        cacheCreationTokens: 0,
        requestCount: 0,
        excludedImplicitCachingGroups: 0
    )

    var cachedInputTokens: Int { cacheReadTokens + cacheCreationTokens }

    /// read / (read + write)。分母为 0 时为 nil。
    var hitRate: Double? {
        guard cachedInputTokens > 0 else { return nil }
        return Double(cacheReadTokens) / Double(cachedInputTokens)
    }

    /// 从对话桶聚合样本。
    ///
    /// - 只看 `enabledApps` 里的本机数据源与 `windowDays` 天内的桶；
    /// - 跳过 `cacheCreationAvailable == false` 的对话：那类日志不报缓存写入，
    ///   把 read 当命中会虚高；
    /// - 零写守卫按 (app, 模型族) 分组，而不是按 app 整剔：OpenCode / DSH / Antigravity
    ///   同一 app 下有多个 provider，Gemini 的 implicit caching 只读不写，
    ///   整 app 剔除会连带丢掉同 app 里 Claude / GPT 的有效样本。
    static func build(
        buckets: [ConversationUsageBucket],
        infos: [ConversationInfo],
        enabledApps: Set<UsageApp>,
        now: Date = Date(),
        windowDays: Int = CatalogCacheAssumption.windowDays
    ) -> CatalogCacheSample {
        // 与统计页 `StatsRange.last30` 同口径：含今天在内的 30 个自然日。
        let cutoff = UsageDay.startOfDay(
            for: now.addingTimeInterval(-Double(windowDays - 1) * 86_400)
        )
        let infoByKey = Dictionary(infos.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })

        struct GroupKey: Hashable {
            let app: UsageApp
            let family: String
        }
        struct GroupTotals {
            var read = 0
            var creation = 0
            var requests = 0
        }

        var groups: [GroupKey: GroupTotals] = [:]

        for bucket in buckets where bucket.day >= cutoff {
            guard UsageApp.localApps.contains(bucket.app), enabledApps.contains(bucket.app) else { continue }
            if let info = infoByKey[bucket.conversationKey], !info.cacheCreationAvailable { continue }
            let key = GroupKey(app: bucket.app, family: modelFamily(bucket.model))
            var totals = groups[key] ?? GroupTotals()
            totals.read += bucket.cacheReadTokens
            totals.creation += bucket.cacheCreationTokens
            totals.requests += bucket.requestCount
            groups[key] = totals
        }

        var sample = CatalogCacheSample.empty
        for totals in groups.values {
            // 只读不写 = 该 provider 使用隐式缓存或不报写入价，不能当作「全命中」。
            if totals.read > 0 && totals.creation == 0 {
                sample.excludedImplicitCachingGroups += 1
                continue
            }
            sample.cacheReadTokens += totals.read
            sample.cacheCreationTokens += totals.creation
            sample.requestCount += totals.requests
        }
        return sample
    }

    /// 模型族：`provider/model` 取 provider 前缀，否则取首段（`claude-sonnet-4-6` → `claude`）。
    static func modelFamily(_ model: String) -> String {
        let lower = model.lowercased()
        if let slash = lower.firstIndex(of: "/") {
            return String(lower[..<slash])
        }
        guard let head = lower.split(separator: "-").first else { return lower }
        return String(head)
    }
}

/// 建议命中率的来源与回落原因。文案在视图层本地化，结构本身保持纯数据。
nonisolated struct CatalogHitRateEstimate: Equatable, Sendable {
    enum Source: Equatable, Sendable {
        /// 本机近 30 天样本。
        case localUsage
        /// 该供应商同口径公开样本的算术平均。
        case publicAverage
        /// 本机样本不足且该供应商没有同口径公开实测。
        /// 此时没有任何值得推荐的建议值，`rate` 只是全局冷启动起点。
        case unavailable
    }

    enum FallbackReason: Equatable, Sendable {
        /// 没有可用的本机缓存用量。
        case noUsage
        /// 缓存读写 token 不足门槛。
        case insufficientTokens
        /// 请求数不足门槛。
        case insufficientRequests
    }

    var rate: Double
    var source: Source
    var sample: CatalogCacheSample
    var fallbackReason: FallbackReason?

    /// 按门槛判断建议值来源：本机样本 → 该供应商同口径公开均值 → 不可用。
    /// 建议值只在用户点击时写入设置，不会自动跟随用量刷新。
    /// - Parameter providerID: `ModelCatalogSource.rawValue`，决定用哪份公开样本。
    static func evaluate(
        _ sample: CatalogCacheSample,
        providerID: String
    ) -> CatalogHitRateEstimate {
        if let rate = sample.hitRate,
           sample.cachedInputTokens >= CatalogCacheAssumption.minimumCachedInputTokens {
            if sample.requestCount >= CatalogCacheAssumption.minimumRequests {
                return CatalogHitRateEstimate(
                    rate: rate,
                    source: .localUsage,
                    sample: sample,
                    fallbackReason: nil
                )
            }
            return fallback(reason: .insufficientRequests, sample: sample, providerID: providerID)
        }
        let reason: FallbackReason = sample.cachedInputTokens == 0 && sample.requestCount == 0
            ? .noUsage
            : .insufficientTokens
        return fallback(reason: reason, sample: sample, providerID: providerID)
    }

    /// 本机样本不足时的建议值：优先该供应商的同口径公开均值；
    /// 没有就声明不可用——此时 `rate` 只是全局冷启动起点，不能当建议值推荐。
    private static func fallback(
        reason: FallbackReason,
        sample: CatalogCacheSample,
        providerID: String
    ) -> CatalogHitRateEstimate {
        if let publicRate = CatalogCacheBenchmarks.average(for: providerID) {
            return CatalogHitRateEstimate(
                rate: publicRate,
                source: .publicAverage,
                sample: sample,
                fallbackReason: reason
            )
        }
        return CatalogHitRateEstimate(
            rate: CatalogCacheAssumption.publicAverage,
            source: .unavailable,
            sample: sample,
            fallbackReason: reason
        )
    }
}

/// 建议值估计器。放进视图的 `@State`；不是 `@Observable`，body 内读写不会额外触发刷新。
/// 输入（聚合器 revision + 数据源集合 + 当前供应商）不变就复用上次结果，每次 body 求值不会重扫快照。
@MainActor
final class CatalogCacheHitRateEstimator {
    private struct Key: Equatable {
        var revision: UInt64
        var apps: Set<UsageApp>
        /// 当前供应商页：公开样本按供应商归档，切页要重算。
        var providerID: String
        /// 窗口按自然日滑动：跨零点后即使没有新用量也要重算一次。
        var day: Date
    }

    private var cachedKey: Key?
    private var cachedValue: CatalogHitRateEstimate?

    func estimate(
        conversationAggregator: ConversationAggregator,
        enabledApps: Set<UsageApp>,
        providerID: String,
        now: Date = Date()
    ) -> CatalogHitRateEstimate {
        let key = Key(
            revision: conversationAggregator.revision,
            apps: enabledApps,
            providerID: providerID,
            day: UsageDay.startOfDay(for: now)
        )
        if let cachedValue, cachedKey == key { return cachedValue }

        let snapshot = conversationAggregator.snapshot()
        let sample = CatalogCacheSample.build(
            buckets: snapshot.buckets,
            infos: snapshot.infos,
            enabledApps: enabledApps,
            now: now
        )
        let value = CatalogHitRateEstimate.evaluate(sample, providerID: providerID)
        cachedKey = key
        cachedValue = value
        return value
    }
}

// MARK: - 自动抓取（Requesty provider 级 data.json）

/// 拉取并缓存 Requesty 数据页的 provider 级命中率快照。
///
/// 数据来自 Requesty 生产网关的公开导出（CC BY 4.0）：
/// `https://www.requesty.ai/data/provider-cache-hit-rate/<period>/data.json`。
/// JSON 自带 `is_latest` 与 `next`（下一期 URL），跟随 `next` 至多两跳，不猜 URL。
/// 抓取或解析失败一律静默回退到 `CatalogCacheBenchmarks` 的内置快照——
/// 远端数据只是展示增强，不是建议值的输入，也永远不清空已有页面。
@MainActor
@Observable
final class CatalogCacheBenchmarkStore {
    /// 已知最新一期（2026-12-09 核对时）。后续期次由 `next` 链发现并持久化。
    nonisolated static let knownPeriodURL = URL(
        string: "https://www.requesty.ai/data/provider-cache-hit-rate/2026-11/data.json"
    )!

    private enum Keys {
        static let storedURL = "ccbar.cacheBenchmark.storedURL"
        static let payload = "ccbar.cacheBenchmark.payload"
        static let fetchedAt = "ccbar.cacheBenchmark.fetchedAt"
        static let failedAt = "ccbar.cacheBenchmark.failedAt"
        static let backoffUntil = "ccbar.cacheBenchmark.backoffUntil"
    }

    /// 失败冷却：数据是月更的展示参考，一小时足够。
    private static let failureCooldown: TimeInterval = 3_600
    private static let refreshInterval: TimeInterval = 24 * 3_600
    /// `next` 链最多跟两跳，防止循环引用拖死启动。
    private static let maxRedirects = 2

    private(set) var rows: [CatalogBenchmarkProviderRow] = []
    private(set) var period: String?
    private(set) var fetchedAt: Date?
    private(set) var isRefreshing = false

    private let defaults: UserDefaults
    private var loadTask: Task<Void, Never>?

    static let shared = CatalogCacheBenchmarkStore()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        restore()
    }

    /// 最近一次成功抓取的月份标签，例如 `2026-11`。
    var periodLabel: String? { period }

    private func restore() {
        if let stored = defaults.data(forKey: Keys.payload),
           let decoded = try? JSONDecoder().decode(StoredPayload.self, from: stored) {
            rows = decoded.rows
            period = decoded.period
        }
        fetchedAt = defaults.object(forKey: Keys.fetchedAt) as? Date
    }

    private struct StoredPayload: Codable {
        var period: String
        var rows: [CatalogBenchmarkProviderRow]
    }

    /// 到期才刷新（24 小时）；失败有冷却，429 不绕过。返回是否真的发了请求。
    @discardableResult
    func refreshIfNeeded(now: Date = Date()) async -> Bool {
        if isRefreshing { return false }
        if let backoff = defaults.object(forKey: Keys.backoffUntil) as? Date, now < backoff { return false }
        if let fetchedAt, now.timeIntervalSince(fetchedAt) < Self.refreshInterval, !rows.isEmpty { return false }
        return await refresh(now: now)
    }

    /// 强制刷新（测试与手动入口用）。绕过冷却与到期判断，仍遵守失败冷却。
    @discardableResult
    func refresh(now: Date = Date()) async -> Bool {
        guard !isRefreshing else { return false }
        isRefreshing = true
        defer { isRefreshing = false }

        var url = storedURL() ?? Self.knownPeriodURL
        for _ in 0...Self.maxRedirects {
            do {
                let data = try await fetchData(url)
                let parsed = try Self.parsePayload(data, fallbackPeriod: Self.periodLabel(from: url))
                // `is_latest == false` 时下一期 URL 由 `next` 给出；继续跟。
                let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                let isLatest = (root?["is_latest"] as? Bool) ?? true
                let nextPath = root?["next"] as? String
                store(parsed, at: url, now: now)
                if isLatest || nextPath == nil { return true }
                guard let next = Self.resolve(nextPath, from: url) else { return true }
                url = next
            } catch {
                defaults.set(now.addingTimeInterval(Self.failureCooldown), forKey: Keys.backoffUntil)
                defaults.set(now, forKey: Keys.failedAt)
                return false
            }
        }
        // 跳满仍未到最新期：用已拿到的最后一期数据，不算失败。
        return true
    }

    private func storedURL() -> URL? {
        defaults.string(forKey: Keys.storedURL).flatMap(URL.init(string:))
    }

    private func fetchData(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await NetworkProxy.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    private func store(_ rows: [CatalogBenchmarkProviderRow], at url: URL, now: Date) {
        guard let first = rows.first else { return }
        self.rows = rows
        self.period = first.periodLabel
        self.fetchedAt = now
        defaults.set(url.absoluteString, forKey: Keys.storedURL)
        if let payload = try? JSONEncoder().encode(StoredPayload(period: first.periodLabel, rows: rows)) {
            defaults.set(payload, forKey: Keys.payload)
        }
        defaults.set(now, forKey: Keys.fetchedAt)
        defaults.removeObject(forKey: Keys.backoffUntil)
    }

    nonisolated static func parsePayload(
        _ data: Data,
        fallbackPeriod: String?
    ) throws -> [CatalogBenchmarkProviderRow] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PricingCatalogError.emptyFeed
        }
        let period = (root["period"] as? String) ?? fallbackPeriod ?? ""
        return try CatalogBenchmarkPayloadParser.parse(data: data, period: period)
    }

    /// 解析下一期地址。`next` 为 nil / 空时停链。
    ///
    /// 绝对 URL 直接用；相对路径按 **series 根**拼接而不是 RFC 3986 标准解析——
    /// base 是 `.../provider-cache-hit-rate/<period>/data.json`，标准解析会把
    /// `2026-12/data.json` 拼进 `<period>/` 目录里（RFC 行为正确但语义错误）；
    /// Requesty 的期次 URL 结构固定为「series 根 + 月份 + data.json」。
    nonisolated static func resolve(_ next: String?, from url: URL) -> URL? {
        guard let next, !next.isEmpty else { return nil }
        if let absolute = URL(string: next), absolute.scheme != nil { return absolute }
        // series 根 = scheme://host + 路径里最后一个七位月份段之前的部分。
        // `pathComponents[0]` 是 "/"，joined 后带前导斜杠，补上 scheme 与 host 才是完整地址。
        let components = url.pathComponents
        var seriesPath: String?
        for (index, component) in components.enumerated().reversed() {
            if component.count == 7, component.hasPrefix("20"), component.contains("-") {
                // pathComponents[0] 是根分隔符 "/"，跳过它再拼接，否则会出现 "//data/..."。
                seriesPath = components[1..<index].joined(separator: "/")
                break
            }
        }
        if let seriesPath {
            let scheme = url.scheme ?? "https"
            let host = url.host ?? ""
            return URL(string: scheme + "://" + host + "/" + seriesPath + "/" + next)
        }
        return URL(string: next, relativeTo: url)?.absoluteURL
    }

    nonisolated static func periodLabel(from url: URL) -> String? {
        // …/provider-cache-hit-rate/2026-11/data.json → "2026-11"
        for component in url.pathComponents.reversed() {
            if component.count == 7, component.hasPrefix("20"), component.contains("-") {
                return component
            }
        }
        return nil
    }
}
