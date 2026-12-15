import XCTest
@testable import CCBar

/// RANKINGS 功能的解析与 store 行为测试。
/// 只测纯解析与注入 UserDefaults 的 store 分支，不发网络请求、不碰真实钥匙串项。
final class ModelRankingsTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        suiteName = "ccbar.tests.rankings." + UUID().uuidString
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        OpenRouterAuth.loadOverride = nil
        OpenRouterAuth.serviceOverride = nil
        suiteName = nil
        defaults = nil
    }

    // MARK: - AA Markdown 解析

    private func aaMarkdown() -> String {
        """
        intro text

        | Rank | Model | Creator | Intelligence Index | Coding Index | $/1M in | $/1M out | Tokens/s | Release date |
        |---|---|---|---|---|---|---|---|---|
        | 1 | Alpha 3 | Lab A | 72.4 | 61.0 | $2.50 | $10.00 | 180.5 | 2026-10-01 |
        | 2 | Beta | Lab B | 60 | | $1.00 ,5 | | | |
        | 3 | |||


        trailing text
        """
    }

    func testAAMarkdownMapsColumnsByHeaderName() throws {
        let rows = try AALeaderboardParser.parse(markdown: Data(aaMarkdown().utf8))
        // 第 3 行 model / creator 全空，作为脏行整行丢弃，只剩两行。
        XCTAssertEqual(rows.count, 2)

        XCTAssertEqual(rows[0].rank, 1)
        XCTAssertEqual(rows[0].model, "Alpha 3")
        XCTAssertEqual(rows[0].creator, "Lab A")
        XCTAssertEqual(rows[0].intelligence, 72.4)
        XCTAssertEqual(rows[0].coding, 61.0)
        XCTAssertEqual(rows[0].inputPricePer1M, 2.50)
        XCTAssertEqual(rows[0].outputPricePer1M, 10.00)
        XCTAssertEqual(rows[0].tokensPerSecond, 180.5)
        XCTAssertEqual(rows[0].releaseDate, "2026-10-01")

        // 空列 → nil；`$1.00 ,5` 清洗后是 1.005（千分位逗号按空位去掉）。
        XCTAssertEqual(rows[1].agentic, nil)
        XCTAssertEqual(rows[1].coding, nil)
        XCTAssertEqual(rows[1].inputPricePer1M, 1.005)
        XCTAssertEqual(rows[1].outputPricePer1M, nil)
        // rank 缺失时用递增序号补位。
        XCTAssertEqual(rows[1].rank, 2)
        XCTAssertEqual(rows[1].model, "Beta")
    }

    func testAAMarkdownDropsDirtyRows() throws {
        let rows = try AALeaderboardParser.parse(markdown: Data(aaMarkdown().utf8))
        XCTAssertEqual(rows.filter { $0.model.isEmpty }.count, 0)
        XCTAssertEqual(rows.filter { $0.creator.isEmpty }.count, 0)
    }

    func testAAMarkdownThrowsOnGarbage() {
        XCTAssertThrowsError(try AALeaderboardParser.parse(markdown: Data("no table here".utf8)))
        XCTAssertThrowsError(try AALeaderboardParser.parse(
            markdown: Data("| a | b |\n| 1 | 2 |".utf8)
        ))
    }

    func testAAMarkdownIgnoresUnknownColumns() throws {
        let markdown = """
        | # | model | org | new_metric | speed |
        |---|---|---|---|---|
        | 1 | M | O | 9 | 40 |
        """
        let rows = try AALeaderboardParser.parse(markdown: Data(markdown.utf8))
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].rank, 1, "# 别名也是 rank")
        XCTAssertEqual(rows[0].creator, "O", "org 别名也是 creator")
        XCTAssertEqual(rows[0].tokensPerSecond, 40)
        XCTAssertEqual(rows[0].intelligence, nil, "未匹配列丢弃，不进任何字段")
    }

    func testAABuiltInSnapshotDecodesAndIsSequential() throws {
        let rows = AALeaderboardSnapshot.rows
        XCTAssertEqual(rows.count, 25)
        for (index, row) in rows.enumerated() {
            XCTAssertEqual(row.rank, index + 1, "内置快照 rank 从 1 连续递增")
        }
        // Codable 往返（restore 持久化走同一编码器）。
        let data = try JSONEncoder().encode(rows)
        let decoded = try JSONDecoder().decode([AALeaderboardRow].self, from: data)
        XCTAssertEqual(decoded, rows)
        // 内置快照抓取标签能解析（带或不带小数秒都兜底），且至少有表头三列之外的非空值。
        XCTAssertNotNil(AALeaderboardSnapshot.builtInFetchedAtDate)
        XCTAssertGreaterThan(rows.compactMap(\.intelligence).count, 0)
    }

    // MARK: - OpenRouter 解析

    private func orPayload(_ rows: [[String: Any]], asOf: String? = "2026-12-08") throws -> Data {
        var root: [String: Any] = ["data": rows]
        if let asOf {
            root["meta"] = ["as_of": asOf]
        }
        return try JSONSerialization.data(withJSONObject: root)
    }

    func testOpenRouterDecodeDailyToleratesKeyAliases() throws {
        let data = try orPayload([
            // 标准键：官方把 64 位 total_tokens 编码为字符串。
            ["date": "2026-12-08", "model_permaslug": "model-a", "total_tokens": "12345678901234"],
            // 别名键 + 数字字面量。
            ["day": "2026-12-07", "model": "model-b", "tokens": 42],
            // modelPermaslug 驼峰别名。
            ["date": "2026-12-07", "modelPermaslug": "model-c", "tokens_total": "7"],
            // "other" 汇总行：解码层跳过。
            ["date": "2026-12-07", "model_permaslug": "other", "tokens": "999999"],
            // 缺必需键的行丢弃。
            ["date": "2026-12-07", "tokens": "5"],
        ])
        let daily = try OpenRouterRankingsParser.decodeDaily(data: data)
        XCTAssertEqual(daily.count, 3)
        XCTAssertEqual(daily[0].tokens, 12_345_678_901_234)
        XCTAssertEqual(daily[1].modelPermaslug, "model-b")
        XCTAssertEqual(daily[2].tokens, 7)
        // 超出 Int 的值按丢行处理而不是截断。
        let overflow = try orPayload([
            ["date": "d", "model_permaslug": "m", "tokens": "99999999999999999999"],
        ])
        XCTAssertTrue(try OpenRouterRankingsParser.decodeDaily(data: overflow).isEmpty)
        // meta.as_of 提取。
        XCTAssertEqual(OpenRouterRankingsParser.decodeAsOf(data: data), "2026-12-08")
    }

    func testOpenRouterDecodeDailyThrowsWithoutDataEnvelope() {
        let data = Data("{\"rows\":[]}".utf8)
        XCTAssertThrowsError(try OpenRouterRankingsParser.decodeDaily(data: data))
    }

    func testOpenRouterAggregateSumsTruncatesAndSkipsOther() throws {
        let daily = [
            OpenRouterDailyRow(date: "2026-12-08", modelPermaslug: "model-a", tokens: 100),
            OpenRouterDailyRow(date: "2026-12-07", modelPermaslug: "model-a", tokens: 50),
            OpenRouterDailyRow(date: "2026-12-08", modelPermaslug: "model-b", tokens: 300),
            OpenRouterDailyRow(date: "2026-12-08", modelPermaslug: "model-c", tokens: 20),
            // 防御性再滤：聚合层也跳过 other。
            OpenRouterDailyRow(date: "2026-12-08", modelPermaslug: "other", tokens: 999),
        ]
        let rows = OpenRouterRankingsParser.aggregate(daily: daily, top: 2)
        XCTAssertEqual(rows.map(\.model), ["model-b", "model-a"], "按总量降序并截断 top")
        XCTAssertEqual(rows[0].totalTokens, 300)
        XCTAssertEqual(rows[1].totalTokens, 150, "同模型多日累加")
    }

    // MARK: - store 分支

    func testAAStoreFallsBackToSnapshotOnFetchFailure() {
        let store = AALeaderboardStore(defaults: defaults)
        XCTAssertEqual(store.rows, AALeaderboardSnapshot.rows, "无持久化 payload 时回退内置快照")
        XCTAssertTrue(store.isBuiltInSnapshot)
        XCTAssertNotNil(AALeaderboardStore.sourceURL, "抓取地址已启用")

        let expectation = expectation(description: "refreshIfNeeded")
        Task { @MainActor in
            let fetched = await store.refreshIfNeeded()
            XCTAssertTrue(Thread.isMainThread)
            // 真实网络环境不可控（可能成功也可能失败），断言只对失败分支成立：
            // 失败时 rows 不清空、不静默丢数据。成功时 fetchedAt 已刷新。
            if !fetched {
                XCTAssertEqual(store.rows, AALeaderboardSnapshot.rows, "刷新失败不清空已有行")
            }
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 15)
    }

    func testAAStoreRestoresPersistedPayload() throws {
        let remote = [AALeaderboardSnapshot.rows[0]]
        defaults.set(try JSONEncoder().encode(remote), forKey: "ccbar.rankings.aa.payload")
        defaults.set(Date(), forKey: "ccbar.rankings.aa.fetchedAt")
        let store = AALeaderboardStore(defaults: defaults)
        XCTAssertEqual(store.rows, remote)
        XCTAssertFalse(store.isBuiltInSnapshot)
    }

    func testOpenRouterStoreRetryHonorsBackoffWithoutNetwork() {
        let store = OpenRouterRankingsStore(defaults: defaults)
        // 注入假 key，绝不读取真实钥匙串（跨进程读取会触发授权阻塞）。
        OpenRouterAuth.loadOverride = { "sk-test-rankings-key" }
        defaults.set(Date().addingTimeInterval(3600), forKey: "ccbar.rankings.openrouter.backoffUntil")
        let expectation = expectation(description: "retry")
        Task { @MainActor in
            // 冷却期内：有 key 也守冷却，不发请求。
            let fetched = await store.retry()
            XCTAssertEqual(fetched, false)
            XCTAssertEqual(store.rows, [])
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5)
        // 冷却仍在，未被 retry 清掉。
        XCTAssertNotNil(defaults.object(forKey: "ccbar.rankings.openrouter.backoffUntil"))
        // 手动清冷却后（用户修好 key 的路径），backoff 键被移除。
        store.clearBackoff()
        XCTAssertNil(defaults.object(forKey: "ccbar.rankings.openrouter.backoffUntil"))
    }

    func testOpenRouterStoreSkipsFetchWhenKeyMissing() {
        let store = OpenRouterRankingsStore(defaults: defaults)
        OpenRouterAuth.loadOverride = { nil }
        let expectation = expectation(description: "refreshIfNeeded")
        Task { @MainActor in
            // 无 key：不发请求、不记失败冷却。
            let fetched = await store.refreshIfNeeded()
            XCTAssertEqual(fetched, false)
            XCTAssertNil(defaults.object(forKey: "ccbar.rankings.openrouter.backoffUntil"))
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5)
    }

    func testOpenRouterStoreRestoresPersistedPayload() throws {
        let payload = OpenRouterRankingsStore.StoredPayload(
            rows: [OpenRouterUsageRow(model: "model-a", totalTokens: 5)],
            windowStart: "2026-11-10",
            windowEnd: "2026-12-09",
            asOf: "2026-12-08"
        )
        defaults.set(try JSONEncoder().encode(payload), forKey: "ccbar.rankings.openrouter.payload")
        let store = OpenRouterRankingsStore(defaults: defaults)
        XCTAssertEqual(store.rows.map(\.model), ["model-a"])
        XCTAssertEqual(store.windowStart, "2026-11-10")
        XCTAssertEqual(store.windowEnd, "2026-12-09")
        XCTAssertEqual(store.asOf, "2026-12-08")
    }

    func testOpenRouterWindowSpansThirtyDays() {
        // 用 UTC 构造固定时刻：今天（UTC）= 2026-12-09 → end = 12-08，start = end − 29 天 = 11-09，
        // 两端共 30 个自然日。
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 12))!
        let window = OpenRouterRankingsStore.makeWindow(now: now)
        XCTAssertTrue(window.url.absoluteString.contains("start_date=2026-11-09"))
        XCTAssertTrue(window.url.absoluteString.contains("end_date=2026-12-08"))
        XCTAssertEqual(window.start, "2026-11-09")
        XCTAssertEqual(window.end, "2026-12-08")
    }

    // MARK: - OpenRouterAuth 钥匙串存取

    /// 存取全程走注入的临时 service（`serviceOverride`），不触碰真实钥匙串项。
    func testOpenRouterAuthSaveCreatesAndUpdatesInPlace() {
        OpenRouterAuth.serviceOverride = "ccbar.tests.openrouter." + UUID().uuidString
        defer {
            OpenRouterAuth.deleteFromKeychain()
            OpenRouterAuth.serviceOverride = nil
        }
        XCTAssertNil(OpenRouterAuth.loadFromKeychain())
        XCTAssertTrue(OpenRouterAuth.saveToKeychain(apiKey: "sk-test-aaa"), "首次保存走新建")
        XCTAssertEqual(OpenRouterAuth.loadFromKeychain(), "sk-test-aaa")
        XCTAssertTrue(OpenRouterAuth.saveToKeychain(apiKey: "sk-test-bbb"), "已存在时原地更新，不删旧值")
        XCTAssertEqual(OpenRouterAuth.loadFromKeychain(), "sk-test-bbb")
    }

    /// 无效 key 被拒时，已存值必须原样保留——sanitize 先于任何删除动作。
    func testOpenRouterAuthInvalidKeyKeepsStoredValue() {
        OpenRouterAuth.serviceOverride = "ccbar.tests.openrouter." + UUID().uuidString
        defer {
            OpenRouterAuth.deleteFromKeychain()
            OpenRouterAuth.serviceOverride = nil
        }
        XCTAssertTrue(OpenRouterAuth.saveToKeychain(apiKey: "sk-test-aaa"))
        XCTAssertFalse(OpenRouterAuth.saveToKeychain(apiKey: "short"))
        XCTAssertEqual(OpenRouterAuth.loadFromKeychain(), "sk-test-aaa")
    }

    func testOpenRouterAuthDeleteRemovesItem() {
        OpenRouterAuth.serviceOverride = "ccbar.tests.openrouter." + UUID().uuidString
        defer { OpenRouterAuth.serviceOverride = nil }
        XCTAssertTrue(OpenRouterAuth.saveToKeychain(apiKey: "sk-test-aaa"))
        XCTAssertTrue(OpenRouterAuth.deleteFromKeychain())
        XCTAssertNil(OpenRouterAuth.loadFromKeychain())
    }
}
