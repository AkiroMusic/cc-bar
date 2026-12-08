import Foundation

// MARK: - 缓存感知口径（Coding）
//
// 模型页除「按标价混合」的 Chat 口径外，还有一个考虑缓存读写占比的 Coding 口径：
// 一次请求里，输入侧 token 只有未命中部分按 input 价、命中部分按 cache read 价、
// 写入部分按 cache write 价。命中率 h = read / (read + write)，先算有效输入单价，
// 再按 75:25 与输出价加权，最后取倒数得到每美元 token 数。
//
// 本文件只放纯计算与样本聚合：
// - `CatalogCacheAssumption`：假设值 / 滑杆范围 / 建议值门槛
// - `CatalogCacheMix`：把外部传入的命中率夹到合法区间
// - `CatalogCodingValue`：有效输入单价与购买力
// - `CatalogCacheSample` / `CatalogHitRateEstimate`：本机 30 天样本的聚合与门槛判断
// - `CatalogCacheHitRateEstimator`：按聚合器 revision 记忆，供模型页每帧读取
//
// 视图层只负责本地化与控件，不在这里调用 `tr`（`tr` 是 @MainActor）。

/// Coding 口径用到的假设值。集中一处，便于调参与测试引用同一份数字。
nonisolated enum CatalogCacheAssumption {
    /// 公开样本的缓存命中率算术平均值。
    ///
    /// 这是产品决定值：本机样本不足时用它，保证不同机器首次进入模型页看到的排序一致。
    /// 注意它与统计页 `UsageTotals.cacheHitRate` 的分母不同（后者含未缓存 input），
    /// 两处数字会差几个百分点，UI 需要同时给出解释。
    ///
    /// 样本共 14 条，**两组的原始分母不同**：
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
    /// 算术平均 ≈ 0.9259。用平均值而不是中位数：用户明确要求平均值；
    /// 这 14 条的中位数 0.9420 与平均值相差约 1.6 个百分点，两种取法不改变排序结论。
    static let publicAverage: Double = 0.9259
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
    /// 输入/输出权重与 Chat 口径一致，保证两个口径只差在缓存这一层。
    static let inputShare: Double = 0.75
    static let outputShare: Double = 0.25

    /// Coding 综合单价：
    ///
    ///     effInput = h × cacheRead + (1 − h) × cacheWrite
    ///     unit = 0.75 × effInput + 0.25 × output
    ///
    /// 降级规则：
    /// - 缺 cache write 价：未命中部分按 input 价计，即 `h × read + (1 − h) × input`
    /// - 缺 cache read 价：无法区分缓存，`effInput = input`（退化为 Chat）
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
        /// 公开样本平均值。
        case publicAverage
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

    /// 按门槛判断用本机样本还是公开平均值。建议值只在用户点击时写入设置，
    /// 不会自动跟随用量刷新。
    static func evaluate(_ sample: CatalogCacheSample) -> CatalogHitRateEstimate {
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
            return CatalogHitRateEstimate(
                rate: CatalogCacheAssumption.publicAverage,
                source: .publicAverage,
                sample: sample,
                fallbackReason: .insufficientRequests
            )
        }
        let reason: FallbackReason = sample.cachedInputTokens == 0 && sample.requestCount == 0
            ? .noUsage
            : .insufficientTokens
        return CatalogHitRateEstimate(
            rate: CatalogCacheAssumption.publicAverage,
            source: .publicAverage,
            sample: sample,
            fallbackReason: reason
        )
    }
}

/// 建议值估计器。放进视图的 `@State`；不是 `@Observable`，body 内读写不会额外触发刷新。
/// 输入（聚合器 revision + 数据源集合）不变就复用上次结果，每次 body 求值不会重扫快照。
@MainActor
final class CatalogCacheHitRateEstimator {
    private struct Key: Equatable {
        var revision: UInt64
        var apps: Set<UsageApp>
        /// 窗口按自然日滑动：跨零点后即使没有新用量也要重算一次。
        var day: Date
    }

    private var cachedKey: Key?
    private var cachedValue: CatalogHitRateEstimate?

    func estimate(
        conversationAggregator: ConversationAggregator,
        enabledApps: Set<UsageApp>,
        now: Date = Date()
    ) -> CatalogHitRateEstimate {
        let key = Key(
            revision: conversationAggregator.revision,
            apps: enabledApps,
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
        let value = CatalogHitRateEstimate.evaluate(sample)
        cachedKey = key
        cachedValue = value
        return value
    }
}
