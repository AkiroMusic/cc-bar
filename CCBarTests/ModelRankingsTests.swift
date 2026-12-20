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

    // MARK: - Arena 数据集解析

    private func arenaFilterPayload(_ rows: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["rows": rows.map { ["row": $0] }])
    }

    func testArenaFilterURLUsesStyleControlledTextBoard() {
        let url = ArenaLeaderboardParser.makeURL(category: .overall)
        XCTAssertTrue(url.absoluteString.hasPrefix("https://datasets-server.huggingface.co/filter?"))
        XCTAssertTrue(url.absoluteString.contains("dataset=lmarena-ai/leaderboard-dataset"))
        XCTAssertTrue(url.absoluteString.contains("config=text_style_control"))
        XCTAssertTrue(url.absoluteString.contains("split=latest"))
        XCTAssertTrue(url.absoluteString.contains("category"))
        XCTAssertTrue(url.absoluteString.contains("overall"))
        XCTAssertTrue(url.absoluteString.contains("length=100"), "多取再客户端截断，避免服务端顺序变化缺名次")
        XCTAssertTrue(ArenaLeaderboardParser.makeURL(category: .coding).absoluteString.contains("coding"))
    }

    func testArenaDecodeFiltersCategorySortsAndDeduplicates() throws {
        let data = try arenaFilterPayload([
            // 乱序：rank 2 在前。
            ["model_name": "Beta", "organization": "google", "license": "Proprietary",
             "rating": 1520.5, "rating_lower": 1510.0, "rating_upper": 1530.0,
             "vote_count": 900, "rank": 2, "category": "overall",
             "leaderboard_publish_date": "2026-12-18"],
            // 标准 rank 1，字段混用字符串数字。
            ["model_name": "Alpha", "organization": "openai", "license": "Proprietary",
             "rating": "1549.64", "rating_lower": "1538.58", "rating_upper": "1560.69",
             "vote_count": "4143.0", "rank": "1", "category": "overall",
             "leaderboard_publish_date": "2026-12-18"],
            // 同模型重复行：只保留第一条。
            ["model_name": "Alpha", "organization": "openai", "license": "Proprietary",
             "rating": 1500.0, "rank": 3, "category": "overall",
             "leaderboard_publish_date": "2026-12-18"],
            // 其它分类混入：丢弃。
            ["model_name": "Gamma", "organization": "anthropic", "rating": 1575.0, "rank": 1,
             "category": "coding", "leaderboard_publish_date": "2026-12-18"],
            // 缺 model / rating / rank：丢弃。
            ["organization": "meta", "rating": 1500, "rank": 4, "category": "overall"],
            ["model_name": "NoRating", "organization": "meta", "rank": 4, "category": "overall"],
            ["model_name": "NoRank", "organization": "meta", "rating": 1500, "category": "overall"],
        ])
        let rows = try ArenaLeaderboardParser.decode(data: data, category: .overall, top: 25)
        XCTAssertEqual(rows.map(\.model), ["Alpha", "Beta"])
        XCTAssertEqual(rows[0].rank, 1)
        XCTAssertEqual(rows[0].rating, 1549.64)
        XCTAssertEqual(rows[0].voteCount, 4143)
        XCTAssertEqual(rows[0].category, .overall)
        XCTAssertEqual(rows[1].rating, 1520.5)
        XCTAssertEqual(rows[1].ratingLower, 1510.0)
        XCTAssertEqual(rows[1].ratingUpper, 1530.0)
        XCTAssertEqual(rows[1].voteCount, 900)
        XCTAssertEqual(rows[0].publishDate, "2026-12-18")

        // top 截断保留名次靠前的。
        let topOne = try ArenaLeaderboardParser.decode(data: data, category: .overall, top: 1)
        XCTAssertEqual(topOne.map(\.model), ["Alpha"])
    }

    func testArenaDecodeDropsWrongCategoryAndThrowsWhenEmpty() {
        let wrongCategory = try? arenaFilterPayload([
            ["model_name": "Gamma", "organization": "anthropic", "rating": 1575.0, "rank": 1,
             "category": "coding", "leaderboard_publish_date": "2026-12-18"],
        ])
        XCTAssertNotNil(wrongCategory)
        XCTAssertThrowsError(try ArenaLeaderboardParser.decode(data: wrongCategory!, category: .overall, top: 25))
        XCTAssertThrowsError(try ArenaLeaderboardParser.decode(data: Data("{\"rows\":[]}".utf8), category: .overall, top: 25))
        XCTAssertThrowsError(try ArenaLeaderboardParser.decode(data: Data("not json".utf8), category: .coding, top: 25))
    }

    func testArenaBuiltInSnapshotIsCompletePerCategory() throws {
        let all = ArenaLeaderboardSnapshot.rows
        XCTAssertEqual(all.count, 50)
        for category in ArenaCategory.allCases {
            let rows = ArenaLeaderboardSnapshot.rows(for: category)
            XCTAssertEqual(rows.count, 25, "\(category.rawValue) 各 25 行")
            for (index, row) in rows.enumerated() {
                XCTAssertEqual(row.rank, index + 1, "举例：名次从 1 连续递增")
                XCTAssertEqual(row.category, category)
                XCTAssertFalse(row.model.isEmpty)
                XCTAssertFalse(row.organization.isEmpty)
                XCTAssertGreaterThan(row.rating, 0)
                XCTAssertEqual(row.publishDate, ArenaLeaderboardSnapshot.publishDate)
            }
            // 同一分类内模型名唯一（同行 id 不会冲突）。
            XCTAssertEqual(Set(rows.map(\.model)).count, 25)
        }
        // 跨分类允许同名模型，但 id 带分类区分。
        let overallFirst = ArenaLeaderboardSnapshot.rows(for: .overall)[0]
        let codingFirst = ArenaLeaderboardSnapshot.rows(for: .coding)[0]
        XCTAssertEqual(overallFirst.model, codingFirst.model)
        XCTAssertNotEqual(overallFirst.id, codingFirst.id)
        // Codable 往返（restore 持久化走同一编码器）。
        let data = try JSONEncoder().encode(all)
        let decoded = try JSONDecoder().decode([ArenaLeaderboardRow].self, from: data)
        XCTAssertEqual(decoded, all)
        XCTAssertEqual(ArenaOrganization.displayName("openai"), "OpenAI")
        XCTAssertEqual(ArenaOrganization.displayName("some-new-lab"), "some-new-lab")
    }

    // MARK: - Arena store 分支

    func testArenaStoreFallsBackToSnapshotWithoutPersistedPayload() {
        let store = ArenaLeaderboardStore(defaults: defaults)
        XCTAssertTrue(store.isBuiltInSnapshot)
        XCTAssertEqual(store.boards[.overall], ArenaLeaderboardSnapshot.rows(for: .overall))
        XCTAssertEqual(store.boards[.coding], ArenaLeaderboardSnapshot.rows(for: .coding))
    }

    func testArenaStoreRestoresPersistedPayload() throws {
        let remoteOverall = [ArenaLeaderboardSnapshot.rows(for: .overall)[0]]
        let remoteCoding = [ArenaLeaderboardSnapshot.rows(for: .coding)[0]]
        let payload = ["overall": remoteOverall, "coding": remoteCoding]
        defaults.set(try JSONEncoder().encode(payload), forKey: "ccbar.rankings.arena.payload")
        defaults.set(Date(), forKey: "ccbar.rankings.arena.fetchedAt")
        let store = ArenaLeaderboardStore(defaults: defaults)
        XCTAssertEqual(store.boards[.overall], remoteOverall)
        XCTAssertEqual(store.boards[.coding], remoteCoding)
        XCTAssertFalse(store.isBuiltInSnapshot)
    }

    func testArenaStorePartialPayloadKeepsSnapshotAndStaysUnsynced() throws {
        // 只有 overall 一份历史脏缓存：缺失分类保留内置快照，且不当作已同步
        //（否则 24h 内不会补拉缺失分类）。
        let remoteOverall = [ArenaLeaderboardSnapshot.rows(for: .overall)[0]]
        defaults.set(try JSONEncoder().encode(["overall": remoteOverall]), forKey: "ccbar.rankings.arena.payload")
        defaults.set(Date(), forKey: "ccbar.rankings.arena.fetchedAt")
        let store = ArenaLeaderboardStore(defaults: defaults)
        XCTAssertEqual(store.boards[.overall], remoteOverall)
        XCTAssertEqual(store.boards[.coding], ArenaLeaderboardSnapshot.rows(for: .coding))
        XCTAssertTrue(store.isBuiltInSnapshot)
    }

    func testArenaStoreRefreshHonorsBackoffWithoutNetwork() async {
        let store = ArenaLeaderboardStore(defaults: defaults)
        defaults.set(Date().addingTimeInterval(3600), forKey: "ccbar.rankings.arena.backoffUntil")
        let refreshed = await store.refreshIfNeeded()
        XCTAssertFalse(refreshed, "冷却期内不发请求")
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

    // MARK: - OpenRouter store 分支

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
