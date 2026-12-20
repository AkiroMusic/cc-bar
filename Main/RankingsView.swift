import SwiftUI

// MARK: - 榜单页
//
// 侧栏 RANKINGS 组的两个榜单：Arena 文本榜与 OpenRouter 用量榜。
// 数据来自 `Core/Rankings/` 的两个 store，只做展示，不进计价链路；
// 抓取失败静默回退已有数据，页面永不清空。

/// 页面容器：榜单切换 + 首次进入按需拉取 + 可见期间每小时续刷。
struct RankingsView: View {
    @Binding var source: RankingsSource

    private let arenaStore = ArenaLeaderboardStore.shared
    private let orStore = OpenRouterRankingsStore.shared

    var body: some View {
        ScrollView(.vertical) {
            Group {
                switch source {
                case .arena:
                    ArenaRankingsPanel(store: arenaStore)
                case .openRouter:
                    OpenRouterRankingsPanel(store: orStore)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .onAppear {
            normalizeSource()
        }
        // 切换榜单时重建 task：立刻按新榜单的缓存状态判断是否需要联网。
        // 注意这里不做归一化：页内点击 OpenRouter 必须能落在指引页，
        // 否则无 key 时该侧栏项是死路（归一化只发生在 onAppear）。
        .task(id: source) {
            await refreshCurrentSource()
            while !Task.isCancelled {
                let waited = (try? await Task.sleep(for: .seconds(3600))) != nil
                guard waited else { break }
                await refreshCurrentSource()
            }
        }
    }

    /// 会话里留着 `.openRouter` 但 key 已被清除时，进入页面落回 Arena。
    /// 只在 onAppear 跑：页内点击不做这个归一化。推迟一拍，避免
    /// `onAppear` 期间写 `@Binding` 触发 "Modifying state during view update"
    /// （与模型页 `normalizeSort` 同坑）。
    private func normalizeSource() {
        guard source == .openRouter, OpenRouterAuth.loadFromKeychain() == nil else { return }
        DispatchQueue.main.async { source = .arena }
    }

    private func refreshCurrentSource() async {
        switch source {
        case .arena: await arenaStore.refreshIfNeeded()
        case .openRouter: await orStore.refreshIfNeeded()
        }
    }
}

// MARK: - Arena 文本榜

/// Arena 榜单面板：标题 + 分类切换（Overall / Coding）+ 数据期 + 行列表。
private struct ArenaRankingsPanel: View {
    let store: ArenaLeaderboardStore

    /// 详情面板的当前模型，nil 即关闭。item 形式与模型页详情一致。
    @State private var detailModel: ArenaLeaderboardRow?
    /// 当前展示的 Arena 分类（会话态，切页不丢）。
    @State private var category: ArenaCategory = .overall

    private var rows: [ArenaLeaderboardRow] {
        store.boards[category] ?? []
    }

    /// 条形归一化用的 Min-Max 区间：只取有值的行（`isFinite && > 0`），
    /// 与模型页 `rebuildRanking` 的取值口径一致。
    private var scaleBounds: (min: Double, max: Double)? {
        let values = rows.map(\.rating).filter { $0.isFinite && $0 > 0 }
        guard let min = values.min(), let max = values.max() else { return nil }
        return (min, max)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider()
            ForEach(rows, id: \.self) { row in
                Row(row: row, scaleBounds: scaleBounds)
                    .contentShape(Rectangle())
                    .onTapGesture { detailModel = row }
            }
        }
        .padding(16)
        .ccPanel(cornerRadius: 12)
        // 挂在面板而不是子行：行在 ForEach 里重建，sheet 挂子行会随行销毁而丢失。
        .sheet(item: $detailModel) { model in
            RankingsDetailSheet(model: .arena(model))
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(tr("Arena Leaderboard", "Arena 榜单"))
                    .font(.system(size: 12.5, weight: .semibold))
                if store.isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer(minLength: 0)
                SegmentedBar(
                    items: ArenaCategory.allCases,
                    label: { $0.label },
                    selection: $category
                )
            }
            Text(caption)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
        }
    }

    private var caption: String {
        let date = rows.first?.publishDate ?? ArenaLeaderboardSnapshot.publishDate
        let source = store.isBuiltInSnapshot
            ? tr("Built-in snapshot", "内置快照")
            : tr("Synced", "已同步")
        return tr(
            "\(source) · \(category.caption) · published \(date)",
            "\(source) · \(category.caption) · 数据期 \(date)"
        )
    }

    private struct Row: View {
        let row: ArenaLeaderboardRow
        let scaleBounds: (min: Double, max: Double)?

        var body: some View {
            HStack(alignment: .center, spacing: 10) {
                Text(String(row.rank))
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 24, alignment: .leading)

                Text(row.model)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: 320, alignment: .leading)

                Text(ArenaOrganization.displayName(row.organization))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: 90, alignment: .leading)

                if let ratio {
                    PeakAwareBar(value: ratio, peakShare: 0)
                        .frame(maxWidth: .infinity)
                } else {
                    Color.clear
                        .frame(maxWidth: .infinity)
                }

                Text(CatalogPriceFormat.value(row.rating, isCurrency: false))
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .frame(width: 66, alignment: .trailing)
            }
            .padding(.vertical, 7)
        }

        /// 评分条：Min-Max 线性归一化到 0.05...0.95（口径同模型页购买力条）。
        private var ratio: Double? {
            guard let scale = scaleBounds, row.rating.isFinite, row.rating > 0 else { return nil }
            guard scale.max > scale.min else { return 0.5 }
            let normalized = (row.rating - scale.min) / (scale.max - scale.min)
            return min(0.95, max(0.05, normalized * 0.90 + 0.05))
        }
    }
}

// MARK: - OpenRouter 用量榜

/// OpenRouter 榜单面板：有 key 显示 top 25 用量列表，无 key 显示填 key 指引。
private struct OpenRouterRankingsPanel: View {
    let store: OpenRouterRankingsStore

    /// keychain 不是可观察状态：进入页面与存 / 删 key 后各刷一次。
    @State private var hasKey = false

    /// 详情面板的当前行，nil 即关闭。
    @State private var detailModel: OpenRouterUsageRow?
    /// 「管理 key」面板开关：有 key 后从这里换 / 删。
    @State private var showingKeyManager = false

    var body: some View {
        if hasKey {
            listPanel
        } else {
            OpenRouterKeyGuidance(store: store) {
                hasKey = OpenRouterAuth.loadFromKeychain() != nil
            }
            .onAppear { hasKey = OpenRouterAuth.loadFromKeychain() != nil }
        }
    }

    private var listPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider()
            if store.rows.isEmpty {
                emptyState
            } else {
                ForEach(store.rows, id: \.self) { row in
                    HStack(alignment: .center, spacing: 10) {
                        Text(row.model)
                            .font(.system(size: 12.5, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(width: 320, alignment: .leading)

                        PeakAwareBar(value: ratio(for: row), peakShare: 0)
                            .frame(maxWidth: .infinity)

                        Text(StatsFormatter.compactToken(row.totalTokens))
                            .font(.system(size: 12, weight: .semibold))
                            .monospacedDigit()
                            .lineLimit(1)
                            .frame(width: 92, alignment: .trailing)
                    }
                    // OpenRouter 行没有第二行明细，固定行距防止贴在一起；
                    // 内容在行高内垂直居中。
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                    .onTapGesture { detailModel = row }
                }
                // 官方许可要求的归属行（CC BY 4.0），不可删除。
                Text(attribution)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
                    .lineLimit(2)
            }
        }
        .padding(16)
        .ccPanel(cornerRadius: 12)
        // sheet 挂面板层，与 AA 面板同一模式。
        .sheet(item: $detailModel) { model in
            RankingsDetailSheet(model: .openRouter(model))
        }
        .sheet(isPresented: $showingKeyManager) {
            OpenRouterKeyManager(store: store) {
                hasKey = OpenRouterAuth.loadFromKeychain() != nil
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(tr("OpenRouter usage", "OpenRouter 用量"))
                    .font(.system(size: 12.5, weight: .semibold))
                if store.isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer(minLength: 0)
                // 有 key 后的换 / 删入口：key 是用户自己的凭据，必须随时可达。
                Button(tr("Key…", "Key…")) {
                    showingKeyManager = true
                }
                .buttonStyle(.plain)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .pointingHandCursor()
            }
            Text(caption)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
        }
    }

    private var caption: String {
        let window = windowText
        return tr(
            "\(window) · 30-day window",
            "\(window) · 30 天窗口"
        )
    }

    private var windowText: String {
        switch (store.windowStart, store.windowEnd) {
        case let (start?, end?): return "\(start) – \(end)"
        default: return "—"
        }
    }

    private var attribution: String {
        let asOf = store.asOf
            ?? store.windowEnd
            ?? store.fetchedAt.map { $0.formatted(date: .abbreviated, time: .omitted) }
            ?? "—"
        // 官方要求的格式原文，逐字保留，不本地化。
        return "Source: OpenRouter (openrouter.ai/rankings), as of \(asOf). Licensed under CC BY 4.0."
    }

    /// 用量条：窗口内 token 总量 Min-Max 区间，口径同 AA 榜单（面板层算一次）。
    private var scaleBounds: (min: Double, max: Double)? {
        let values = store.rows.map(\.totalTokens).filter { $0 > 0 }
        guard let low = values.min(), let high = values.max() else { return nil }
        return (min: Double(low), max: Double(high))
    }

    private func ratio(for row: OpenRouterUsageRow) -> Double {
        guard let scale = scaleBounds else { return 0.5 }
        guard scale.max > scale.min else { return 0.5 }
        let normalized = (Double(row.totalTokens) - scale.min) / (scale.max - scale.min)
        return min(0.95, max(0.05, normalized * 0.90 + 0.05))
    }

    /// 有 key 但行是空（刷新失败或数据还没有）时的空态 + 重试。
    private var emptyState: some View {
        VStack(spacing: 8) {
            Text(tr("No data yet.", "暂无数据。"))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Button(tr("Retry", "重试")) {
                Task { await store.retry() }
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11))
        }
        .frame(maxWidth: .infinity)
    }
}

/// OpenRouter 填 key 指引。紧凑版照 `OpenCodeGoCredentialSheet`：
/// key 只进本机钥匙串、只发给 openrouter.ai；任何位置不回显明文。
private struct OpenRouterKeyGuidance: View {
    let store: OpenRouterRankingsStore
    /// 存 / 删 key 后回调，让面板重新判断显示哪一侧。
    let onKeyChanged: () -> Void

    @State private var hasStoredKey = false
    @State private var keyInput = ""
    @State private var failureHint: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(tr("OpenRouter usage", "OpenRouter 用量"))
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer(minLength: 0)
            }

            Text(tr(
                "The OpenRouter leaderboard needs your API key.",
                "OpenRouter 榜单需要你的 API Key。"
            ))
            .font(.system(size: 12, weight: .medium))

            Text(tr(
                "Create one at openrouter.ai/keys and paste it below. The key is stored only in this Mac's Keychain (service ccbar.rankings.openrouter) and is sent only to openrouter.ai for usage data.",
                "在 openrouter.ai/keys 创建后粘贴到下方。Key 只保存在本机钥匙串（ccbar.rankings.openrouter），仅用于向 openrouter.ai 请求用量数据，不写入文件或日志。"
            ))
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 8) {
                if hasStoredKey {
                    HStack {
                        Image(systemName: "checkmark.shield.fill")
                            .foregroundStyle(.green)
                            .font(.system(size: 12))
                        Text(tr("API Key configured in Keychain", "Keychain 中已保存 API Key"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(tr("Remove", "清除")) {
                            OpenRouterAuth.deleteFromKeychain()
                            hasStoredKey = false
                            keyInput = ""
                            onKeyChanged()
                        }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                    }
                }

                SecureField(
                    hasStoredKey
                        ? tr("Enter new API Key to replace", "输入新的 API Key 以替换")
                        : tr("Paste OpenRouter API Key", "粘贴 OpenRouter API Key"),
                    text: $keyInput
                )
                .textFieldStyle(.roundedBorder)

                if let failureHint {
                    Text(failureHint)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.red)
                }

                HStack {
                    Spacer()
                    Button(tr("Save", "保存")) { saveKey() }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11))
                        .disabled(keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.06))
            .cornerRadius(8)
        }
        .padding(16)
        .ccPanel(cornerRadius: 12)
        .onAppear {
            hasStoredKey = OpenRouterAuth.loadFromKeychain() != nil
        }
    }

    /// 保存成功后：清掉可能残留的失败冷却再刷新，避免错误 key 的修复路径被 1h 冷却锁死。
    /// 失败必须提示：sanitize 拒绝与钥匙串写入失败是两回事，静默 return 会让用户以为已保存。
    private func saveKey() {
        if OpenRouterAuth.sanitizeKey(keyInput) == nil {
            failureHint = tr(
                "Key rejected: at least 10 printable ASCII characters.",
                "Key 无效：至少 10 个可打印 ASCII 字符。"
            )
            return
        }
        guard OpenRouterAuth.saveToKeychain(apiKey: keyInput) else {
            failureHint = tr(
                "Keychain write failed. Try again.",
                "写入钥匙串失败，请重试。"
            )
            return
        }
        hasStoredKey = true
        keyInput = ""
        failureHint = nil
        onKeyChanged()
        Task {
            store.clearBackoff()
            await store.refreshIfNeeded()
        }
    }
}

// MARK: - 详情面板

/// RANKINGS 两榜共用的详情弹窗。460×600，与模型页 `CatalogDetailSheet` 等高——
/// 用户明确要求两边一致；宽度同源，视觉上是一个体系。
private struct RankingsDetailSheet: View {
    enum Content {
        case arena(ArenaLeaderboardRow)
        case openRouter(OpenRouterUsageRow)

        var title: String {
            switch self {
            case .arena(let row): return row.model
            case .openRouter(let row): return row.model
            }
        }

        var subtitle: String {
            switch self {
            case .arena(let row):
                return "\(ArenaOrganization.displayName(row.organization)) · \(row.category.label)"
            case .openRouter:
                return tr("OpenRouter usage", "OpenRouter 用量")
            }
        }
    }

    let model: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Divider()
            ScrollView(.vertical) {
                switch model {
                case .arena(let row): arenaSections(row)
                case .openRouter(let row): openRouterSections(row)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(width: 460, height: 600)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.title)
                    .font(.system(size: 15, weight: .semibold))
                Text(model.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(tr("Done", "完成")) { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
    }

    // MARK: Arena sections

    private func arenaSections(_ row: ArenaLeaderboardRow) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            section(tr("Rating", "评分")) {
                VStack(spacing: 6) {
                    detailRow(tr("Rank", "名次"), String(row.rank), mono: true)
                    detailRow(tr("Arena score", "Arena 评分"), CatalogPriceFormat.value(row.rating, isCurrency: false), emphasized: true)
                    detailRow(tr("95% confidence interval", "95% 置信区间"), confidenceInterval(row), mono: true)
                    detailRow(tr("Votes", "投票数"), row.voteCount.map { $0.formatted() } ?? "—", mono: true)
                }
            }
            section(tr("Identity", "身份")) {
                VStack(spacing: 6) {
                    detailRow(tr("Organization", "厂商"), ArenaOrganization.displayName(row.organization))
                    detailRow(tr("License", "许可证"), row.license ?? "—")
                    detailRow(tr("Category", "分类"), row.category.caption)
                    detailRow(tr("Published", "数据期"), row.publishDate.isEmpty ? "—" : row.publishDate, mono: true)
                }
            }
            section(tr("Data source", "数据来源")) {
                Text(tr(
                    "Arena Leaderboard Dataset (lmarena-ai/leaderboard-dataset), style-controlled text board, overall and coding categories. Source text licensed CC BY 4.0. Scores are human-preference ratings; never enters cost calculation.",
                    "Arena 榜单数据集（lmarena-ai/leaderboard-dataset），文本榜风格控制口径，Overall 与 Coding 分类。数据遵循 CC BY 4.0。评分为人类偏好胜率估算，不进入任何费用计算。"
                ))
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func confidenceInterval(_ row: ArenaLeaderboardRow) -> String {
        guard let lower = row.ratingLower, let upper = row.ratingUpper else { return "—" }
        return "\(CatalogPriceFormat.value(lower, isCurrency: false)) – \(CatalogPriceFormat.value(upper, isCurrency: false))"
    }

    // MARK: OpenRouter sections

    private func openRouterSections(_ row: OpenRouterUsageRow) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            section(tr("Usage", "用量")) {
                VStack(spacing: 6) {
                    orRow(tr("Total tokens (30-day window)", "总 Tokens（30 天窗口）"), StatsFormatter.compactToken(row.totalTokens), mono: true)
                    orRow(tr("Exact tokens", "精确 Tokens"), row.totalTokens.formatted(), mono: true)
                }
            }
            section(tr("Identity", "身份")) {
                VStack(spacing: 6) {
                    orRow(tr("Model ID", "模型 ID"), row.model, mono: true)
                }
            }
            section(tr("Data source", "数据来源")) {
                Text(tr(
                    "Real token usage from OpenRouter (openrouter.ai/rankings), 30-day window via the official Data API, CC BY 4.0. Usage reflects real traffic and never enters cost calculation.",
                    "OpenRouter 真实用量（openrouter.ai/rankings），经官方 Data API 取 30 天窗口，CC BY 4.0。用量反映真实流量，不进入任何费用计算。"
                ))
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: helpers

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

    private func detailRow(_ label: String, _ value: String, emphasized: Bool = false, mono: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 11.5, weight: emphasized ? .semibold : .regular,
                              design: mono ? .monospaced : .default))
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
                .lineLimit(2)
                .truncationMode(.middle)
        }
    }

    private func orRow(_ label: String, _ value: String, mono: Bool = false) -> some View {
        detailRow(label, value, mono: mono)
    }
}

// MARK: - 管理 key（换 / 删）

/// 有 key 之后的换 / 删入口。与 `OpenRouterKeyGuidance` 同一存储逻辑：
/// 保存由 CCBar 自己 `SecItemAdd`，item 属主是本 App，读取永不触发钥匙串授权。
private struct OpenRouterKeyManager: View {
    let store: OpenRouterRankingsStore
    let onChanged: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var keyInput = ""
    @State private var failureHint: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(tr("Manage OpenRouter key", "管理 OpenRouter Key"))
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button(tr("Done", "完成")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }

            Text(tr(
                "Paste a new key to replace the stored one, or delete it to fall back to the guidance view. The key is stored only in this Mac's Keychain (service ccbar.rankings.openrouter) and is sent only to openrouter.ai.",
                "粘贴新 key 即替换已保存的 key；删除后回到指引页。Key 只保存在本机钥匙串（ccbar.rankings.openrouter），仅用于向 openrouter.ai 请求用量数据，不写入文件或日志。"
            ))
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            SecureField(tr("sk-or-v1-…", "sk-or-v1-…"), text: $keyInput)
                .textFieldStyle(.roundedBorder)

            if let failureHint {
                Text(failureHint)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
            }

            HStack(spacing: 10) {
                Button(tr("Save & replace", "保存并替换")) { save() }
                    .disabled(keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(tr("Delete stored key", "删除已存 Key"), role: .destructive) { delete() }
            }

            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(width: 460)
    }

    private func save() {
        if OpenRouterAuth.sanitizeKey(keyInput) == nil {
            failureHint = tr(
                "Key rejected: at least 10 printable ASCII characters.",
                "Key 无效：至少 10 个可打印 ASCII 字符。"
            )
            return
        }
        guard OpenRouterAuth.saveToKeychain(apiKey: keyInput) else {
            failureHint = tr(
                "Keychain write failed. Try again.",
                "写入钥匙串失败，请重试。"
            )
            return
        }
        finish()
    }

    private func delete() {
        OpenRouterAuth.deleteFromKeychain()
        finish()
    }

    private func finish() {
        keyInput = ""
        failureHint = nil
        store.clearBackoff()
        Task { await store.refreshIfNeeded() }
        onChanged()
        dismiss()
    }
}

private extension ArenaCategory {
    var label: String {
        switch self {
        case .overall: return tr("Overall", "总榜")
        case .coding: return tr("Coding", "编程")
        }
    }

    var caption: String {
        switch self {
        case .overall: return tr("Overall", "Overall")
        case .coding: return tr("Coding", "Coding")
        }
    }
}
