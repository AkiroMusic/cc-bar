import SwiftUI

// MARK: - 数学说明页
//
// 侧栏「数学 → 公式」：集中解释模型页排序口径、命中率建议值与条形映射的
// 公式、常量与数据来源。纯静态参考页：不读 store、不发网络请求；正文数字一律
// 从代码常量插值（`CatalogCacheAssumption` / `CatalogSort` / `CatalogCodingValue`），
// 调常量时本页自动跟随，不出现第二份会漂移的数字。公式行可选中复制。

struct MathNotesView: View {
    private var blendedInPercent: Int { Int((CatalogSort.blendedInputShare * 100).rounded()) }
    private var blendedOutPercent: Int { Int((CatalogSort.blendedOutputShare * 100).rounded()) }
    /// 实测 Coding 负载的输入 / 输出占比。
    private var codingInputPercent: String { String(format: "%.1f%%", CatalogCodingValue.inputShare * 100) }
    private var codingOutputPercent: String { String(format: "%.1f%%", CatalogCodingValue.outputShare * 100) }
    /// 同口径公开均值（anthropic 23 条 / openai wokey 全请求口径）。
    private var anthropicAveragePercent: String {
        String(format: "%.1f%%", (CatalogCacheBenchmarks.average(for: "anthropic") ?? CatalogCacheAssumption.publicAverage) * 100)
    }
    private var openAIAveragePercent: String {
        String(format: "%.1f%%", (CatalogCacheBenchmarks.average(for: "openai") ?? CatalogCacheAssumption.publicAverage) * 100)
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 16) {
                purchasingSection
                chatSection
                codingSection
                suggestionSection
                barsSection
                sourcesSection
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(16)
            .ccPanel(cornerRadius: 12)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: Sections

    private var purchasingSection: some View {
        section(tr("Purchasing power", "购买力")) {
            VStack(alignment: .leading, spacing: 6) {
                paragraph(
                    "Every sort option on the Models page reduces to one yardstick: how many tokens you get per $1. Larger is better; free models sort first.",
                    "模型页所有排序口径最终都换算成同一把尺子：每 $1 能买到的 token 数。数值越大越靠前，免费模型排最前。"
                )
                formulas([
                    "tokens per $1 = 1,000,000 ÷ unit      (unit = USD / 1M tokens)",
                ])
                paragraph(
                    "Rows with any unlisted price are excluded from the ranking — unknown is never treated as zero.",
                    "任一价格未标注的行不参与排名——未知不能当作 0。"
                )
            }
        }
    }

    private var chatSection: some View {
        section(tr("Chat blend", "Chat 口径")) {
            VStack(alignment: .leading, spacing: 6) {
                formulas([
                    "unit = \(blendedInPercent)% × P_in + \(blendedOutPercent)% × P_out",
                ])
                paragraph(
                    "The 3:1 split is a declared assumption: coding sessions read far more context than they write, and it matches the examples on vendor pricing pages. Cache prices are not counted, so this answers “same non-cached usage — which model is cheaper”.",
                    "3:1 是声明性假设：读的上下文远多于写的代码，也与各家定价页的举例比例一致。不计缓存价，适合比较「同样是非缓存用量」的横向差异。"
                )
            }
        }
    }

    private var codingSection: some View {
        section(tr("Coding blend (default)", "Coding 口径（默认）")) {
            VStack(alignment: .leading, spacing: 6) {
                paragraph(
                    "Default sort. Same yardstick, but the input side is priced the way coding sessions actually pay: most input tokens are served from cache.",
                    "默认口径。同一把尺子，但输入侧按编程会话真实付费的方式计价：绝大多数输入 token 走缓存。"
                )
                formulas([
                    "h = cacheRead / (cacheRead + cacheWrite)",
                    "effInput = h × P_read + (1 − h) × P_write",
                    "unit = \(codingInputPercent) × effInput + \(codingOutputPercent) × P_out",
                ])
                paragraph(
                    "Missing cache write quote (OpenCode Go, most Gemini models): the uncached share is billed at the input price. Missing cache read quote: effective input falls back to the list input price, weights unchanged. Missing input or output price: the row is excluded.",
                    "缺缓存写入报价（OpenCode Go、多数 Gemini 模型）：未命中部分按输入价计。缺缓存读取报价：有效输入价取标价，权重不变。缺输入或输出价：该行不参与排名。"
                )
                paragraph(
                    "The \(codingOutputPercent) output weight is measured, not assumed: arXiv 2611.20873 logged ten weeks of real Claude Code usage (≈1B tokens) where output was 0.365%, and three independent personal samples land at 0.27%–0.4% — the upper edge is kept as headroom. A fixed 25% would hand the ranking to output prices; real coding workloads do not look like that.",
                    "输出权重 \(codingOutputPercent) 是实测值而不是假设：arXiv 2611.20873 记录了十周真实 Claude Code 用量（约 10 亿 token），输出只占 0.365%；另有三份独立个人样本落在 0.27%–0.4%，取上沿留余量。固定 25% 会把排序交给输出价——真实编程负载不是那个形态。"
                )
                paragraph(
                    "h comes from the slider on the Models page and persists across launches; the Suggested button fills it from the sources below.",
                    "h 由模型页的「缓存命中」滑杆控制，跨启动保留；「建议」按钮按下方的来源填入。"
                )
            }
        }
    }

    private var suggestionSection: some View {
        section(tr("Suggested hit rate", "命中率建议值")) {
            VStack(alignment: .leading, spacing: 6) {
                paragraph(
                    "Suggested rates fall back in three steps: ① your own logs over the last \(CatalogCacheAssumption.windowDays) days (needs ≥ \(StatsFormatter.compactToken(CatalogCacheAssumption.minimumCachedInputTokens)) cached tokens and ≥ \(CatalogCacheAssumption.minimumRequests) requests); ② the arithmetic mean of same-methodology public measurements for this provider (Anthropic \(anthropicAveragePercent), OpenAI \(openAIAveragePercent)); ③ if neither exists, the control honestly shows “no public data” and keeps your own value.",
                    "建议值按三级回落：① 本机近 \(CatalogCacheAssumption.windowDays) 天样本（门槛：缓存读写 ≥ \(StatsFormatter.compactToken(CatalogCacheAssumption.minimumCachedInputTokens)) token 且 ≥ \(CatalogCacheAssumption.minimumRequests) 次请求）；② 该供应商同口径公开实测的算术平均（Anthropic \(anthropicAveragePercent)、OpenAI \(openAIAveragePercent)）；③ 都没有就如实显示「无公开实测」，滑杆保持你自己的值。"
                )
                paragraph(
                    "The h here divides cache reads by reads + writes; the overview hit rate also divides by uncached input, so the two differ by a few points. That is methodology, not a bug.",
                    "这里的 h 分母是「读取 + 写入」；概览页的命中率分母还含未缓存输入，两处会差几个百分点——是口径不同，不是 bug。"
                )
                paragraph(
                    "Model groups that only report cache reads (implicit caching) are dropped entirely, and remotely fetched provider-level rows are display-only — they never enter the average.",
                    "只报读取、不报写入的模型组（隐式缓存）整组剔除；自动抓取的 provider 级数据仅展示，永不进入均值。"
                )
            }
        }
    }

    private var barsSection: some View {
        section(tr("Bars & colors", "条形与颜色")) {
            VStack(alignment: .leading, spacing: 6) {
                formulas([
                    "y = (x − min) / (max − min) × 0.90 + 0.05      (5% … 95%)",
                ])
                paragraph(
                    "Min-Max linear normalization keeps true price proportions; a ranking-based mapping would draw a 0.1 gap and a 50 gap the same length. Identical values take 50%. Cheaper is greener, pricier is redder — one tone per bar.",
                    "Min-Max 线性归一化完整保留真实价差比例；按名次映射会把「差 0.1」和「差 50」画成同样长。数值全部相同时取 50%。越划算越绿、越贵越红，整条一个色调。"
                )
                formulas([
                    "peak shortfall = 1 − 1 / peak factor      (×2 → 50%)",
                ])
                paragraph(
                    "Models with a peak factor add a dark-red segment on the left: the share of tokens the same budget cannot buy during peak hours. No time weighting — if the server switches to ×3/×5, the formula still holds.",
                    "有高峰倍率的模型在最左侧多一段深酒红：高峰时段同样的预算买不到的部分。不做时间加权——服务端换成 ×3/×5，公式同样成立。"
                )
            }
        }
    }

    private var sourcesSection: some View {
        section(tr("Data sources", "数据来源")) {
            VStack(alignment: .leading, spacing: 6) {
                paragraph(
                    "Hit-rate measurements: requesty.ai (CC BY 4.0), wokey.ai and others; every entry carries its own methodology note, and entries with a different methodology are display-only.",
                    "命中率实测：requesty.ai（CC BY 4.0）、wokey.ai 等；每条自带口径标注，口径不符的条目只展示、不进均值。"
                )
                paragraph(
                    "Output share: arXiv 2611.20873 “Re-Reading Is Not Free” (TWT GmbH / NTUA / Harvard, 2026-11).",
                    "输出占比：arXiv 2611.20873《Re-Reading Is Not Free》（TWT GmbH / NTUA / Harvard，2026-11）。"
                )
                paragraph(
                    "Everything on the Models page is a price index under a stated workload, for cross-model comparison — not any real bill. Your own session costs are computed independently from the built-in pricing rules, which update online.",
                    "模型页的所有数字是「给定负载假设下的价格指数」，用于横向比较，不等于任何真实账单。本机会话的真实成本由内置价格规则独立计算，规则可在线更新。"
                )
            }
        }
    }

    // MARK: Building blocks

    private func section<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .kerning(0.4)
                .foregroundStyle(.tertiary)
            content()
        }
    }

    private func paragraph(_ en: String, _ zh: String) -> some View {
        Text(tr(en, zh))
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func formula(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
            .foregroundStyle(.primary.opacity(0.85))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// 公式块：等宽 + 浅底色卡片，行内可选中复制（口径与 `OpenRouterKeyGuidance` 的说明框一致）。
    private func formulas(_ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(lines, id: \.self) { line in
                formula(line)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.06))
        .cornerRadius(8)
    }
}
