import Foundation

/// OpenKodo 订阅额度结果：额度快照 + 账号回填字段（email / plan）。
nonisolated struct OpenKodoUsageResult: Sendable, Equatable {
    var snapshot: QuotaSnapshot
    var email: String?
    var plan: String?
}

/// OpenKodo 订阅额度：`GET https://api.openkodo.ai/api/plugin/usage`，
/// Bearer 为 OpenKodo API key（`ok_live_...`）。
///
/// 官方 `/docs/api` 的「Subscription usage (for quota plugins)」公开此只读接口，
/// 每账号每分钟 60 次、服务端缓存 10 秒。响应字段：
/// - `window_5h_used_pct` / `resets_5h_at` / `oldest_5h`
/// - `window_7d_used_pct` / `resets_7d_at` / `oldest_7d`
/// - `plan_used_pct` / `period_end`
/// - `plan` / `plan_code` / `email`
/// 百分比缺失时用 micros 字段换算（与官方 Magpie 插件一致）；`*_micros` 是套餐份额，不是美元余额。
nonisolated enum OpenKodoQuotaClient {
    private static let usageURL = URL(string: "https://api.openkodo.ai/api/plugin/usage")!

    static func fetch(
        apiKey: String,
        session: URLSession? = nil
    ) async -> Result<OpenKodoUsageResult, QuotaError> {
        var request = URLRequest(url: usageURL)
        request.httpMethod = "GET"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("cc-bar", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 10

        let data: Data
        do {
            let (body, response) = try await NetworkProxy.data(for: request, session: session)
            guard let http = response as? HTTPURLResponse else {
                return .failure(.transport("non-http response"))
            }
            guard (200...299).contains(http.statusCode) else {
                let msg = String(data: body, encoding: .utf8) ?? "status \(http.statusCode)"
                return .failure(.http(http.statusCode, msg))
            }
            data = body
        } catch {
            return .failure(.from(transport: error))
        }

        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .failure(.decode("response is not a JSON object"))
        }
        guard let result = parse(root: root) else {
            return .failure(.decode("missing usage windows"))
        }
        return .success(result)
    }

    /// 三个窗口都无法解析时返回 nil；单个窗口缺失不影响其他窗口，也不伪造 0%。
    static func parse(root: [String: Any], fetchedAt: Date = Date()) -> OpenKodoUsageResult? {
        let plan = normalizedPlan(root)
        let email = (root["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        let fiveHour = parseWindow(
            root: root,
            percentKey: "window_5h_used_pct",
            costMicrosKey: "cost_5h_micros",
            limitMicrosKey: "credits_per_5h_micros",
            resetKey: "resets_5h_at",
            oldestKey: "oldest_5h",
            id: "openkodo-five-hour",
            displayName: "5HOUR",
            kind: .fiveHour,
            windowSeconds: 5 * 60 * 60
        )
        let weekly = parseWindow(
            root: root,
            percentKey: "window_7d_used_pct",
            costMicrosKey: "cost_7d_micros",
            limitMicrosKey: "credits_per_week_micros",
            resetKey: "resets_7d_at",
            oldestKey: "oldest_7d",
            id: "openkodo-weekly",
            displayName: "WEEKLY",
            kind: .weekly,
            windowSeconds: 7 * 24 * 60 * 60
        )
        let monthly = parsePlanWindow(root: root)

        guard fiveHour != nil || weekly != nil || monthly != nil else { return nil }

        let snapshot = QuotaSnapshot(
            app: .openKodo,
            primaryLimit: fiveHour,
            secondaryLimit: weekly,
            auxiliaryLimits: monthly.map { [$0] } ?? [],
            modelLimits: [],
            planType: plan,
            fetchedAt: fetchedAt
        )
        return OpenKodoUsageResult(
            snapshot: snapshot,
            email: email?.isEmpty == false ? email : nil,
            plan: plan
        )
    }

    private static func normalizedPlan(_ root: [String: Any]) -> String? {
        let plan = (root["plan"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let plan, !plan.isEmpty, plan.caseInsensitiveCompare("no plan") != .orderedSame {
            return plan
        }
        let code = (root["plan_code"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let code, !code.isEmpty {
            return code.capitalized
        }
        return nil
    }

    private static func parseWindow(
        root: [String: Any],
        percentKey: String,
        costMicrosKey: String,
        limitMicrosKey: String,
        resetKey: String,
        oldestKey: String,
        id: String,
        displayName: String,
        kind: QuotaLimitKind,
        windowSeconds: Int
    ) -> QuotaLimit? {
        let percent: Double?
        if let explicit = parseNumber(root[percentKey]), explicit.isFinite {
            percent = clampPercent(explicit)
        } else {
            let limit = parseNumber(root[limitMicrosKey]) ?? 0
            guard limit > 0 else { return nil }
            let cost = parseNumber(root[costMicrosKey]) ?? 0
            percent = clampPercent(cost / limit * 100)
        }
        guard let usedPercent = percent else { return nil }

        var resetsAt = parseDate(root[resetKey])
        if resetsAt == nil, let oldest = parseDate(root[oldestKey]) {
            resetsAt = oldest.addingTimeInterval(TimeInterval(windowSeconds))
        }
        return QuotaLimit(
            id: id,
            kind: kind,
            displayName: displayName,
            window: QuotaWindow(
                usedPercent: usedPercent,
                resetsAt: resetsAt,
                windowSeconds: windowSeconds
            )
        )
    }

    private static func parsePlanWindow(root: [String: Any]) -> QuotaLimit? {
        let percent: Double?
        if let explicit = parseNumber(root["plan_used_pct"]), explicit.isFinite {
            percent = clampPercent(explicit)
        } else {
            let included = parseNumber(root["credits_included_micros"]) ?? 0
            guard included > 0 else { return nil }
            let remaining = parseNumber(root["credits_remaining_micros"]) ?? 0
            percent = clampPercent((included - remaining) / included * 100)
        }
        guard let usedPercent = percent else { return nil }

        return QuotaLimit(
            id: "openkodo-monthly",
            kind: .unknown,
            displayName: "MONTHLY",
            window: QuotaWindow(
                usedPercent: usedPercent,
                resetsAt: parseDate(root["period_end"]),
                windowSeconds: 30 * 86_400
            )
        )
    }

    private static func clampPercent(_ value: Double) -> Double {
        min(100, max(0, value))
    }

    private static func parseNumber(_ value: Any?) -> Double? {
        // JSONSerialization 把 true / false 解成 NSNumber，不能当成 1 / 0。
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.doubleValue
        }
        if let string = value as? String { return Double(string) }
        return nil
    }

    private static func parseDate(_ value: Any?) -> Date? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: trimmed) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: trimmed)
    }
}
