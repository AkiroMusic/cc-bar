import XCTest
@testable import CCBar

final class OpenCodeGoQuotaTests: XCTestCase {
    private var tempHome: URL!

    override func setUpWithError() throws {
        tempHome = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempHome)
    }

    // MARK: - 能力与默认值

    func testQuotaAppCapabilitiesAndOrder() {
        XCTAssertNil(QuotaApp.opencodeGo.usageApp, "OpenCode Go 额度不作为本地用量数据源")

        let desc = QuotaProviderDescriptor.descriptor(for: .opencodeGo)
        XCTAssertEqual(desc?.title, "OpenCode Go")
        XCTAssertEqual(desc?.showsCost, false)
        XCTAssertEqual(desc?.supportsMenuBar, true)
        XCTAssertEqual(desc?.supportsPopover, true)
        XCTAssertEqual(desc?.supportsFloatingHUD, true)

        let order = QuotaProviderDescriptor.allProviders.map(\.app)
        XCTAssertEqual(order.last, .openKodo)
        XCTAssertEqual(order.firstIndex(of: .opencodeGo), order.firstIndex(of: .commandCode).map { $0 + 1 })
        XCTAssertEqual(order.firstIndex(of: .openKodo), order.firstIndex(of: .opencodeGo).map { $0 + 1 })
    }

    func testDefaultsMatchCommandCode() {
        let defaults = ProviderDisplaySettings.defaults(for: .opencodeGo)
        XCTAssertFalse(defaults.enabled, "首次默认关闭，开启前不联网")
        XCTAssertTrue(defaults.menuBar)
        XCTAssertTrue(defaults.popover)
        XCTAssertTrue(defaults.floatingHUD)
    }

    func testRefreshPlanFollowsSwitch() {
        let off = QuotaRefreshPlan.make(showCodex: false, showClaude: false, showCursor: false, hasVisibleImported: false)
        XCTAssertFalse(off.refreshOpenCodeGo)
        let on = QuotaRefreshPlan.make(
            showCodex: false, showClaude: false, showCursor: false, showOpenCodeGo: true, hasVisibleImported: false
        )
        XCTAssertTrue(on.refreshOpenCodeGo)
    }

    // MARK: - 凭据

    func testReadsOpenCodeAuthFile() throws {
        try writeJSON(#"{"opencode-go": {"type": "api", "key": "  sk-opencode-go-111  "}}"#,
                      to: ".local/share/opencode/auth.json")
        let session = OpenCodeGoAuth.load(homeDirectory: tempHome, environment: [:])
        XCTAssertEqual(session?.source, .opencode)
        XCTAssertEqual(session?.apiKey, "sk-opencode-go-111")
    }

    func testOpenCodeTakesPriorityOverPiAndEnvironment() throws {
        try writeJSON(#"{"opencode-go": {"type": "api", "key": "sk-opencode-go-111"}}"#,
                      to: ".local/share/opencode/auth.json")
        try writeJSON(#"{"opencode-go": {"type": "api_key", "key": "sk-pi-go-222222"}}"#,
                      to: ".pi/agent/auth.json")
        let session = OpenCodeGoAuth.load(homeDirectory: tempHome, environment: ["OPENCODE_API_KEY": "sk-env-go-333333"])
        XCTAssertEqual(session?.source, .opencode)
    }

    func testFallsBackToPiThenEnvironment() throws {
        try writeJSON(#"{"anthropic": {"type": "api", "key": "sk-ant-unrelated"}}"#,
                      to: ".local/share/opencode/auth.json")
        try writeJSON(#"{"opencode-go": {"type": "api_key", "apiKey": "sk-pi-go-222222"}}"#,
                      to: ".pi/agent/auth.json")
        var session = OpenCodeGoAuth.load(homeDirectory: tempHome, environment: ["OPENCODE_API_KEY": "sk-env-go-333333"])
        XCTAssertEqual(session?.source, .pi)
        XCTAssertEqual(session?.apiKey, "sk-pi-go-222222")

        try FileManager.default.removeItem(at: tempHome.appendingPathComponent(".pi/agent/auth.json"))
        session = OpenCodeGoAuth.load(homeDirectory: tempHome, environment: ["OPENCODE_API_KEY": "sk-env-go-333333"])
        XCTAssertEqual(session?.source, .environment)
        XCTAssertEqual(session?.apiKey, "sk-env-go-333333")
    }

    func testHonorsXDGDataHome() throws {
        let xdg = tempHome.appendingPathComponent("xdg-data")
        try writeJSON(#"{"opencode-go": {"type": "api", "key": "sk-xdg-go-444444"}}"#,
                      to: "xdg-data/opencode/auth.json")
        let session = OpenCodeGoAuth.load(homeDirectory: tempHome, environment: ["XDG_DATA_HOME": xdg.path])
        XCTAssertEqual(session?.source, .opencode)
        XCTAssertEqual(session?.apiKey, "sk-xdg-go-444444")
        XCTAssertEqual(
            OpenCodeGoAuth.openCodeAuthURL(homeDirectory: tempHome, environment: ["XDG_DATA_HOME": "relative/path"]),
            tempHome.appendingPathComponent(".local/share/opencode/auth.json"),
            "相对路径的 XDG_DATA_HOME 不可信，回到默认位置"
        )
    }

    func testRejectsInvalidKeys() throws {
        XCTAssertNil(OpenCodeGoAuth.sanitizeKey("short"))
        XCTAssertNil(OpenCodeGoAuth.sanitizeKey("sk-has\u{0}control-char"))
        XCTAssertEqual(OpenCodeGoAuth.sanitizeKey("\n sk-opencode-go-111 \t"), "sk-opencode-go-111")

        try writeJSON(#"{"opencode-go": {"type": "api", "key": "short"}}"#, to: ".local/share/opencode/auth.json")
        let session = OpenCodeGoAuth.load(homeDirectory: tempHome, environment: ["OPENCODE_API_KEY": "sk-env-go-333333"])
        XCTAssertEqual(session?.source, .environment, "无效 key 不采用，继续找下一个来源")
    }

    func testAccountKeyIsFullDigestWithoutKeyFragments() {
        let session = OpenCodeGoAuthSession(apiKey: "sk-opencode-go-111", source: .opencode)
        XCTAssertEqual(session.accountKey.count, 64)
        XCTAssertFalse(session.accountKey.contains("opencode"))
        XCTAssertNotEqual(session.accountKey, OpenCodeGoAuthSession(apiKey: "sk-opencode-go-112", source: .opencode).accountKey)
    }

    // MARK: - 响应解析

    func testParsesAllThreeWindows() throws {
        let snapshot = try XCTUnwrap(OpenCodeGoQuotaClient.parse(root: usage(
            rolling: ["status": "ok", "percent": 4, "resetsAt": "2026-08-13T16:27:38.287Z"],
            weekly: ["status": "ok", "percent": 3.5, "resetsAt": "2026-08-17T00:00:00Z"],
            monthly: ["status": "ok", "percent": 1, "resetsAt": "2026-09-13T06:06:01.287Z"]
        )))
        XCTAssertEqual(snapshot.app, .opencodeGo)
        XCTAssertNil(snapshot.planType)

        let rolling = try XCTUnwrap(snapshot.primaryLimit)
        XCTAssertEqual(rolling.id, "opencode-go-rolling")
        XCTAssertEqual(rolling.kind, .fiveHour)
        XCTAssertEqual(rolling.window.usedPercent, 4)
        XCTAssertEqual(rolling.window.remainingPercent, 96)
        XCTAssertEqual(rolling.window.windowSeconds, 18_000)
        XCTAssertEqual(try XCTUnwrap(rolling.window.resetsAt).timeIntervalSince1970, 1_786_638_458.287, accuracy: 0.001)

        let weekly = try XCTUnwrap(snapshot.secondaryLimit)
        XCTAssertEqual(weekly.id, "opencode-go-weekly")
        XCTAssertEqual(weekly.kind, .weekly)
        XCTAssertEqual(weekly.window.usedPercent, 3.5)
        XCTAssertNotNil(weekly.window.resetsAt, "不带毫秒的 ISO8601 也要能解析")

        XCTAssertEqual(snapshot.auxiliaryLimits.map(\.id), ["opencode-go-monthly"])
        XCTAssertEqual(snapshot.auxiliaryLimits.first?.kind, .unknown)
        XCTAssertEqual(snapshot.auxiliaryLimits.first?.displayName, "MONTHLY")
    }

    func testRateLimitedWindowIsFullyUsed() throws {
        let snapshot = try XCTUnwrap(OpenCodeGoQuotaClient.parse(root: usage(
            rolling: ["status": "rate-limited", "percent": 87],
            weekly: ["status": "rate-limited"],
            monthly: ["status": "ok", "percent": 20]
        )))
        XCTAssertEqual(snapshot.primaryLimit?.window.usedPercent, 100)
        XCTAssertEqual(snapshot.secondaryLimit?.window.usedPercent, 100, "rate-limited 即使缺 percent 也按用完处理")
        XCTAssertEqual(snapshot.auxiliaryLimits.first?.window.usedPercent, 20)
    }

    func testClampsAndSkipsInvalidWindows() throws {
        let snapshot = try XCTUnwrap(OpenCodeGoQuotaClient.parse(root: usage(
            rolling: ["status": "ok", "percent": 140],
            weekly: ["status": "ok", "percent": "not-a-number"],
            monthly: ["status": "ok", "percent": true]
        )))
        XCTAssertEqual(snapshot.primaryLimit?.window.usedPercent, 100)
        XCTAssertNil(snapshot.secondaryLimit, "无法解析的窗口不伪造 0%")
        XCTAssertTrue(snapshot.auxiliaryLimits.isEmpty, "布尔值不能当成百分比")

        let negative = try XCTUnwrap(OpenCodeGoQuotaClient.parse(root: usage(rolling: ["percent": -5])))
        XCTAssertEqual(negative.primaryLimit?.window.usedPercent, 0)
        XCTAssertNil(negative.primaryLimit?.window.resetsAt)
    }

    func testReturnsNilWhenNoWindowParses() {
        XCTAssertNil(OpenCodeGoQuotaClient.parse(root: [:]))
        XCTAssertNil(OpenCodeGoQuotaClient.parse(root: ["usage": "unexpected"]))
        XCTAssertNil(OpenCodeGoQuotaClient.parse(root: usage(rolling: ["status": "ok"])))
    }

    // MARK: - Go 模型与价格目录

    private let modelsFixture = """
    {
      "object": "list",
      "data": [
        {
          "id": "deepseek-v4.1-flash",
          "name": "DeepSeek V4.1 Flash 1017",
          "type": "chat",
          "canonical_id": "deepseek/deepseek-v4.1-flash-1017",
          "limit": { "context": 1000000, "output": 384000 },
          "cost": {
            "text": {
              "input": { "price": 0.15, "cache": { "read": 0.003 } },
              "output": { "price": 0.6 }
            },
            "multipliers": [ { "factor": 2 } ]
          },
          "go": { "monthly_usage": { "go": 100, "go-plus": 200, "go-teams": 105 }, "featured": true }
        },
        {
          "id": "jev-1.14",
          "name": "Jev 1.14",
          "type": "decision",
          "limit": { "context": 64000, "output": null },
          "cost": {
            "text": {
              "input": { "price": 0.042 },
              "output": { "price": 0 }
            }
          },
          "go": { "monthly_usage": { "go": 10, "go-plus": 40, "go-teams": 15 } }
        },
        {
          "id": "iceman-contributor-free",
          "name": "Iceman Contributor Free",
          "type": "chat",
          "cost": {
            "text": {
              "input": { "price": 0, "cache": { "read": 0 } },
              "output": { "price": 0 }
            }
          },
          "go": { "monthly_usage": { "go": 0, "go-plus": 0, "go-teams": 0 } }
        }
      ]
    }
    """

    func testModelsParseFullEntry() throws {
        let result = OpenCodeGoModelsClient.parse(data: Data(modelsFixture.utf8))
        let models = try XCTUnwrap(try? result.get())
        XCTAssertEqual(models.count, 3)

        let deepseek = try XCTUnwrap(models.first { $0.id == "deepseek-v4.1-flash" })
        XCTAssertEqual(deepseek.displayName, "DeepSeek V4.1 Flash 1017")
        XCTAssertEqual(deepseek.type, "chat")
        XCTAssertEqual(deepseek.inputPrice, 0.15)
        XCTAssertEqual(deepseek.outputPrice, 0.6)
        XCTAssertEqual(deepseek.cacheReadPrice, 0.003)
        XCTAssertEqual(deepseek.limit?.context, 1_000_000)
        XCTAssertEqual(deepseek.limit?.output, 384_000)
        XCTAssertEqual(deepseek.peakMultiplier, 2)
        XCTAssertEqual(deepseek.go?.featured, true)
    }

    func testModelsParseTolerantOfMissingFields() throws {
        let result = OpenCodeGoModelsClient.parse(data: Data(modelsFixture.utf8))
        let models = try XCTUnwrap(try? result.get())
        // cache.read 缺失只让该字段为 nil，模型本身保留。
        let jev = try XCTUnwrap(models.first { $0.id == "jev-1.14" })
        XCTAssertNil(jev.cacheReadPrice)
        XCTAssertEqual(jev.inputPrice, 0.042)
        XCTAssertEqual(jev.outputPrice, 0)
        // limit.output 为 JSON null 时不影响解析。
        XCTAssertNil(jev.limit?.output)
        XCTAssertEqual(jev.limit?.context, 64_000)
        // 免费模型保留，价格读作 0 而不是 nil（0 = 免费，nil = 未标注）。
        let free = try XCTUnwrap(models.first { $0.id == "iceman-contributor-free" })
        XCTAssertEqual(free.outputPrice, 0)
        XCTAssertEqual(free.cacheReadPrice, 0)
    }

    func testModelsTierAllowanceReadsHyphenatedKeys() throws {
        let result = OpenCodeGoModelsClient.parse(data: Data(modelsFixture.utf8))
        let models = try XCTUnwrap(try? result.get())
        let deepseek = try XCTUnwrap(models.first { $0.id == "deepseek-v4.1-flash" })

        XCTAssertEqual(OpenCodeGoTier.go.monthlyAllowance(deepseek), 100)
        XCTAssertEqual(OpenCodeGoTier.goPlus.monthlyAllowance(deepseek), 200)
        XCTAssertEqual(OpenCodeGoTier.goTeams.monthlyAllowance(deepseek), 105)
    }

    func testModelsDisplayNameFallsBackToID() throws {
        let json = """
        { "data": [ { "id": "bare-model" } ] }
        """
        let result = OpenCodeGoModelsClient.parse(data: Data(json.utf8))
        let models = try XCTUnwrap(try? result.get())
        XCTAssertEqual(models.count, 1)
        XCTAssertEqual(models[0].displayName, "bare-model")
        XCTAssertNil(models[0].outputPrice)
        XCTAssertNil(OpenCodeGoTier.go.monthlyAllowance(models[0]))
    }

    func testModelsParseRejectsEmptyOrInvalidPayload() {
        for payload in ["{}", "not json", #"{ "data": [] }"#, #"{ "data": [ { "id": "" } ] }"#] {
            switch OpenCodeGoModelsClient.parse(data: Data(payload.utf8)) {
            case .success(let models):
                XCTFail("expected failure for payload \(payload), got \(models.count) models")
            case .failure:
                break
            }
        }
    }

    func testModelsRefreshIntervalIsFiveHours() {
        XCTAssertEqual(OpenCodeGoModelsStore.refreshInterval, 5 * 3600)
    }

    // MARK: - 倍率调度算法

    /// 与 DeepSeek 官方文档一致：工作日 01–04 / 06–10 UTC，共 35 小时 / 168。
    private var weekdayPeakMultipliers: [OpenCodeGoModel.Cost.Multiplier] {
        func hour(_ gte: String?, _ lt: String?) -> OpenCodeGoModel.Cost.Multiplier.Clause {
            OpenCodeGoModel.Cost.Multiplier.Clause(
                utcDays: nil,
                utcHours: OpenCodeGoModel.Cost.Multiplier.HourCondition(gte: gte, lt: lt),
                any: nil,
                all: nil
            )
        }
        func window(_ start: String, _ end: String) -> OpenCodeGoModel.Cost.Multiplier.Clause {
            OpenCodeGoModel.Cost.Multiplier.Clause(
                utcDays: nil,
                utcHours: nil,
                any: nil,
                all: [hour(start, nil), hour(nil, end)]
            )
        }
        return [
            OpenCodeGoModel.Cost.Multiplier(
                factor: 2,
                when: OpenCodeGoModel.Cost.Multiplier.When(
                    utcDays: OpenCodeGoModel.Cost.Multiplier.DayCondition(
                        `in`: ["mon", "tue", "wed", "thu", "fri"]
                    ),
                    any: [window("01:00", "04:00"), window("06:00", "10:00")],
                    all: nil
                )
            )
        ]
    }

    func testMultiplierScheduleMatchesDeepSeekPeakHours() {
        // 5 天 × (3 + 4) 小时 = 35 槽，占 168 槽的 20.83%。
        XCTAssertEqual(
            OpenCodeGoMultiplierSchedule.peakShare(for: weekdayPeakMultipliers),
            35.0 / 168.0,
            accuracy: 0.0001
        )
    }

    func testMultiplierScheduleMaxFactor() {
        XCTAssertEqual(OpenCodeGoMultiplierSchedule.maxFactor(for: weekdayPeakMultipliers), 2)
        XCTAssertNil(OpenCodeGoMultiplierSchedule.maxFactor(for: nil))
        XCTAssertNil(OpenCodeGoMultiplierSchedule.maxFactor(for: []))
    }

    /// 有倍率的模型在详情里展示「高峰时段可得 1/N」；N 由数据驱动，不写死。
    func testMultiplierFactorScalesShortfall() {
        for factor in [2.0, 3.0, 5.0] {
            let model = Self.model(factor: factor)
            XCTAssertEqual(model.peakFactor, factor)
            // 红段占比 = 1 - 1/factor（×2 → 一半，×3 → 2/3）。
            XCTAssertEqual(1 - 1 / factor, 1 - 1 / model.peakFactor!, accuracy: 0.0001)
        }
    }

    func testMultiplierScheduleIgnoresInvalidRules() {
        XCTAssertEqual(OpenCodeGoMultiplierSchedule.peakShare(for: nil), 0)
        XCTAssertEqual(OpenCodeGoMultiplierSchedule.peakShare(for: []), 0)
        // factor 缺失 / 为 0 / 为负都不能产生高峰标记。
        let bogus = [
            OpenCodeGoModel.Cost.Multiplier(factor: nil, when: nil),
            OpenCodeGoModel.Cost.Multiplier(factor: 0, when: nil),
            OpenCodeGoModel.Cost.Multiplier(factor: -2, when: nil),
        ]
        XCTAssertEqual(OpenCodeGoMultiplierSchedule.peakShare(for: bogus), 0)
        XCTAssertNil(OpenCodeGoMultiplierSchedule.maxFactor(for: bogus))
    }

    /// 构造一个只有倍率的最小模型，用于验证倍率相关纯逻辑。
    private static func model(factor: Double) -> OpenCodeGoModel {
        let json = """
        {
          "data": [{
            "id": "probe",
            "type": "chat",
            "cost": {
              "text": { "input": { "price": 1 }, "output": { "price": 2 } },
              "multipliers": [{ "factor": \(factor) }]
            }
          }]
        }
        """
        let result = OpenCodeGoModelsClient.parse(data: Data(json.utf8))
        return (try? result.get())?.first ?? OpenCodeGoModel(
            id: "fallback", name: nil, type: "chat", canonicalId: nil,
            limit: nil, cost: nil, go: nil, family: nil, knowledge: nil,
            releaseDate: nil, lastUpdated: nil, description: nil, openWeights: nil
        )
    }

    // MARK: - 购买力（含高峰倍率）

    func testEffectivePricesUseOffPeakBaseline() throws {
        let result = OpenCodeGoModelsClient.parse(data: Data(modelsFixture.utf8))
        let models = try XCTUnwrap(try? result.get())
        let deepseek = try XCTUnwrap(models.first { $0.id == "deepseek-v4.1-flash" })

        // 排序与条形统一按低谷价：API 的 price 就是基准价，倍率只在高峰时段加成。
        // 因此有 ×2 的模型有效价仍等于 0.15 / 0.6，展示不随当前时间变化。
        XCTAssertEqual(deepseek.effectiveInputPrice, 0.15)
        XCTAssertEqual(deepseek.effectiveOutputPrice, 0.6)
        XCTAssertTrue(deepseek.hasPeakMultiplier)
        XCTAssertEqual(deepseek.peakFactor, 2)

        // 无倍率的模型有效价等于基础价。
        let jev = try XCTUnwrap(models.first { $0.id == "jev-1.14" })
        XCTAssertEqual(jev.effectiveInputPrice, 0.042)
        XCTAssertFalse(jev.hasPeakMultiplier)
    }

    func testIsFreeRequiresBothPricesZero() throws {
        let result = OpenCodeGoModelsClient.parse(data: Data(modelsFixture.utf8))
        let models = try XCTUnwrap(try? result.get())

        // iceman 输入输出都为 0 → 免费。
        XCTAssertTrue(try XCTUnwrap(models.first { $0.id == "iceman-contributor-free" }).isFree)

        // jev 输入 0.042、输出 0 → 不是免费（输出不单独收费，但输入要钱）。
        XCTAssertFalse(try XCTUnwrap(models.first { $0.id == "jev-1.14" }).isFree)

        // deepseek 两者都非 0 → 不是免费。
        XCTAssertFalse(try XCTUnwrap(models.first { $0.id == "deepseek-v4.1-flash" }).isFree)
    }

    func testPurchasingPowerSortsCheapestFirst() throws {
        let result = OpenCodeGoModelsClient.parse(data: Data(modelsFixture.utf8))
        let models = try XCTUnwrap(try? result.get())
        let rows = models.map { CatalogRowModel(go: $0, tier: .go) }
        let sorted = CatalogRanking.rows(models: rows, sort: .outputValue, cacheHitRate: CatalogCacheAssumption.publicAverage)

        // 输出口径：iceman 完全免费（+∞）最前；deepseek 输出价 $0.6/M 最贵，排最后。
        XCTAssertEqual(sorted.first?.displayName, "Iceman Contributor Free")
        XCTAssertEqual(sorted.last?.displayName, "DeepSeek V4.1 Flash 1017")
    }

    func testBlendedPurchasingPowerUsesWeightedPrice() throws {
        let result = OpenCodeGoModelsClient.parse(data: Data(modelsFixture.utf8))
        let models = try XCTUnwrap(try? result.get())
        let deepseek = try XCTUnwrap(models.first { $0.id == "deepseek-v4.1-flash" })

        // 低谷价 in 0.15 / out 0.6，按 75:25 加权 = 0.1125 + 0.15 = 0.2625。
        let blended = try XCTUnwrap(CatalogSort.blendedUnitPrice(input: 0.15, output: 0.6))
        XCTAssertEqual(blended, 0.2625, accuracy: 0.0001)

        let row = CatalogRowModel(go: deepseek, tier: .go)
        let power = try XCTUnwrap(CatalogSort.blendedValue.value(for: row, cacheHitRate: CatalogCacheAssumption.publicAverage))
        XCTAssertEqual(power, 1_000_000 / 0.2625, accuracy: 1)
    }

    func testCodingValueIsDefaultFirstCase() {
        // 默认口径从 Chat 改为 Coding 是有意的产品变更：代码对话绝大多数输入来自缓存。
        XCTAssertEqual(CatalogSort.allCases.first, .codingValue)
    }

    func testSpecialModelsAreNotRanked() throws {
        let result = OpenCodeGoModelsClient.parse(data: Data(modelsFixture.utf8))
        let models = try XCTUnwrap(try? result.get())

        // 只有 chat 参与排名。
        XCTAssertTrue(try XCTUnwrap(models.first { $0.id == "deepseek-v4.1-flash" }).isRankedLLM)
        XCTAssertFalse(try XCTUnwrap(models.first { $0.id == "jev-1.14" }).isRankedLLM)
    }

    func testPurchasingPowerFallsBackToInputWhenOutputIsZero() throws {
        let result = OpenCodeGoModelsClient.parse(data: Data(modelsFixture.utf8))
        let models = try XCTUnwrap(try? result.get())
        let jev = try XCTUnwrap(models.first { $0.id == "jev-1.14" })

        // 输出价 0 时按输入价 0.042 计算购买力，而不是当成免费。
        let row = CatalogRowModel(go: jev, tier: .go)
        let power = try XCTUnwrap(CatalogSort.outputValue.value(for: row, cacheHitRate: CatalogCacheAssumption.publicAverage))
        XCTAssertTrue(power.isFinite, "输出不单独收费时不应返回 +∞")
        XCTAssertEqual(power, 1_000_000 / 0.042, accuracy: 1)
    }

    /// 输出价**缺失**（未标注）时不能回退按输入价算：否则同一行会一边显示
    /// `out —`、一边给出「输出每美元 1M token」，两个数字互相矛盾。
    /// 只有输出价明确为 0（不单独收输出费）才回退。
    func testOutputPowerIsUnrankedWhenOutputPriceIsMissing() {
        let missingOutput = Self.catalogRow(input: 1, output: nil)
        XCTAssertNil(CatalogSort.outputValue.value(for: missingOutput, cacheHitRate: CatalogCacheAssumption.publicAverage),
                     "未标注输出价时不应凭空给出输出购买力")

        let zeroOutput = Self.catalogRow(input: 1, output: 0)
        let power = CatalogSort.outputValue.value(for: zeroOutput, cacheHitRate: CatalogCacheAssumption.publicAverage)
        XCTAssertEqual(power, 1_000_000, "输出价明确为 0 时按输入价回退")

        let quoted = Self.catalogRow(input: 1, output: 4)
        XCTAssertEqual(CatalogSort.outputValue.value(for: quoted, cacheHitRate: CatalogCacheAssumption.publicAverage), 250_000,
                       "有输出报价时用自己的价格")
    }

    /// 综合口径同样不能在价格不完整时凭空造数：缺一边就是未知，不是免费。
    /// 输入 $0 / 输出未标注的模型曾算出综合价 0 → 购买力 `+∞` → 排最前并显示
    /// `free`，而 `isFree` 明明是 false。
    func testBlendedPriceRequiresBothQuotes() throws {
        XCTAssertNil(CatalogSort.blendedUnitPrice(input: 0, output: nil),
                     "输出未标注时不能假设免费")
        XCTAssertNil(CatalogSort.blendedUnitPrice(input: nil, output: 4),
                     "输入未标注时不能假设免费")
        XCTAssertNil(CatalogSort.blendedUnitPrice(input: nil, output: nil))

        // 不完整的价格对购买力为 nil：不排名，也不显示 free。
        let halfQuoted = Self.catalogRow(input: 0, output: nil)
        XCTAssertFalse(halfQuoted.isFree)
        XCTAssertNil(CatalogSort.blendedValue.value(for: halfQuoted, cacheHitRate: CatalogCacheAssumption.publicAverage),
                     "缺报价的行不应得到 +∞ 购买力")

        // 明确为 0 的那一边正常参与加权，不需要特判。
        XCTAssertEqual(
            try XCTUnwrap(CatalogSort.blendedUnitPrice(input: 2, output: 0)), 1.5, accuracy: 0.0001)
        XCTAssertEqual(
            try XCTUnwrap(CatalogSort.blendedUnitPrice(input: 0, output: 4)), 1.0, accuracy: 0.0001)
        XCTAssertEqual(
            try XCTUnwrap(CatalogSort.blendedUnitPrice(input: 2, output: 10)), 4.0, accuracy: 0.0001)
    }

    // MARK: - Coding 口径（缓存感知）

    /// 默认命中率是产品决定值，不随公开样本漂移。
    /// 它与统计页 `cacheHitRate` 的分母不同（那里含未缓存 input），不要互相套用。
    func testCodingAssumptionsAreLockedValues() {
        XCTAssertEqual(CatalogCacheAssumption.publicAverage, 0.9280)
        XCTAssertEqual(CatalogCacheAssumption.sliderRange, 0...1)
        XCTAssertEqual(CatalogCacheAssumption.minimumCachedInputTokens, 1_000_000)
        XCTAssertEqual(CatalogCacheAssumption.minimumRequests, 50)
        XCTAssertEqual(CatalogCacheAssumption.windowDays, 30)
    }

    /// 模型单价：input 3 / cache read 0.3 / cache write 3.75 / output 15。
    /// - h = 0.9280 → effInput = 0.9280×0.3 + 0.0720×3.75 = 0.5484；
    ///   unit = (1−o)×0.5484 + o×15（o = 实测输出占比 0.004）= 0.6062064
    /// - h = 1 → effInput = read，unit = 0.3588
    /// - h = 0 → effInput = write，unit = 3.795
    func testCodingUnitPriceUsesCacheReadWriteSplit() throws {
        let h = CatalogCacheAssumption.publicAverage
        let unit = try XCTUnwrap(
            CatalogSort.codingUnitPrice(input: 3, cacheRead: 0.3, cacheWrite: 3.75, output: 15, hitRate: h)
        )
        XCTAssertEqual(unit, 0.6062064, accuracy: 0.000001)
        XCTAssertEqual(
            try XCTUnwrap(CatalogSort.codingUnitPrice(input: 3, cacheRead: 0.3, cacheWrite: 3.75, output: 15, hitRate: 1)),
            0.3588,
            accuracy: 0.0000001
        )
        XCTAssertEqual(
            try XCTUnwrap(CatalogSort.codingUnitPrice(input: 3, cacheRead: 0.3, cacheWrite: 3.75, output: 15, hitRate: 0)),
            3.795,
            accuracy: 0.0000001
        )
    }

    /// 输出权重取实测 Coding 负载占比（0.4%，arXiv 2611.20873 等四份独立样本），
    /// Chat 口径保持声明性的 75:25。旧常量 0.75/0.25 把输出权重放大 ~60 倍，
    /// 排序被输出价主导，与真实 Coding 负载的量级不符。
    func testCodingWeightsComeFromMeasuredWorkload() {
        XCTAssertEqual(CatalogCodingValue.outputShare, CatalogCacheAssumption.codingOutputShare)
        XCTAssertEqual(CatalogCodingValue.outputShare, 0.004, accuracy: 0.0000001)
        XCTAssertEqual(CatalogCodingValue.inputShare, 1 - CatalogCodingValue.outputShare, accuracy: 0.0000001)
        XCTAssertEqual(CatalogSort.blendedInputShare, 0.75, accuracy: 0.0000001)
        XCTAssertEqual(CatalogSort.blendedOutputShare, 0.25, accuracy: 0.0000001)
    }

    /// 纯函数把 h 夹到 0...1，不套用滑杆范围：h = 0 必须真的按全写计价，
    /// 否则边界用例和「用户明确设 0」都会被静默改写。
    func testCodingUnitPriceClampsHitRateToUnitInterval() {
        XCTAssertEqual(
            CatalogSort.codingUnitPrice(input: 3, cacheRead: 0.3, cacheWrite: 3.75, output: 15, hitRate: -1),
            CatalogSort.codingUnitPrice(input: 3, cacheRead: 0.3, cacheWrite: 3.75, output: 15, hitRate: 0)
        )
        XCTAssertEqual(
            CatalogSort.codingUnitPrice(input: 3, cacheRead: 0.3, cacheWrite: 3.75, output: 15, hitRate: 5),
            CatalogSort.codingUnitPrice(input: 3, cacheRead: 0.3, cacheWrite: 3.75, output: 15, hitRate: 1)
        )
    }

    /// OpenCode Go 没有 cache write 价：未命中部分按 input 价降级，
    /// 不能按 0 算（那样会把真实写溢价抹掉）。
    func testCodingUnitPriceFallsBackToInputWhenCacheWriteIsMissing() throws {
        let h = CatalogCacheAssumption.publicAverage
        let unit = try XCTUnwrap(
            CatalogSort.codingUnitPrice(input: 0.15, cacheRead: 0.003, cacheWrite: nil, output: 0.6, hitRate: h)
        )
        // effInput = 0.9280×0.003 + 0.0720×0.15 = 0.013584；unit = 0.996×effInput + 0.004×0.6
        XCTAssertEqual(unit, 0.0159297, accuracy: 0.000001)
        // 显式给出更高的 cache write 价会算出更高的单价，证明降级分支不是巧合。
        let withWrite = try XCTUnwrap(
            CatalogSort.codingUnitPrice(input: 0.15, cacheRead: 0.003, cacheWrite: 0.3, output: 0.6, hitRate: h)
        )
        XCTAssertGreaterThan(withWrite, unit)
    }

    /// 没有缓存报价时，Coding 仍按实测负载权重计价：(1−o)×input + o×output。
    /// 与 Chat 的 75:25 刻意不同——Chat 是声明性假设，Coding 用实测占比。
    func testCodingWithoutCacheQuotesUsesMeasuredShare() throws {
        for h in [0.0, 0.42, 1.0] {
            XCTAssertEqual(
                try XCTUnwrap(CatalogSort.codingUnitPrice(input: 2, cacheRead: nil, cacheWrite: nil, output: 10, hitRate: h)),
                2.032,
                accuracy: 0.0000001
            )
        }
        // 只有 read、没有 write 且 input=2：h=0 时 effInput=2，同样是实测权重。
        XCTAssertEqual(
            try XCTUnwrap(CatalogSort.codingUnitPrice(input: 2, cacheRead: 0.2, cacheWrite: nil, output: 10, hitRate: 0)),
            2.032,
            accuracy: 0.0000001
        )
    }

    /// read 价缺失时 `effInput = input`，不能把缺失当 0。
    /// 若把 read 当 0 参与加权，得到的是 0.1396 而不是 2.032。
    func testCodingFallsBackToInputWhenCacheReadIsMissing() throws {
        let unit = try XCTUnwrap(
            CatalogSort.codingUnitPrice(input: 2, cacheRead: nil, cacheWrite: 1, output: 10, hitRate: 0.9)
        )
        XCTAssertEqual(unit, 2.032, accuracy: 0.0000001, "缺 read 价时不能按 0 计入缓存成本")
    }

    /// 缺 input 或 output 就是未知，不能当作 0 造出购买力。
    func testCodingReturnsNilWhenPricesAreIncomplete() {
        XCTAssertNil(CatalogSort.codingUnitPrice(input: nil, cacheRead: 0.3, cacheWrite: 3.75, output: 15, hitRate: 0.9))
        XCTAssertNil(CatalogSort.codingUnitPrice(input: 3, cacheRead: 0.3, cacheWrite: 3.75, output: nil, hitRate: 0.9))

        let noOutput = Self.catalogRow(input: 2, output: nil, cacheRead: 0.2, cacheWrite: 2.5)
        XCTAssertNil(CatalogSort.codingValue.value(for: noOutput, cacheHitRate: 0.9),
                     "缺输出价的行不参与 Coding 排名")
    }

    /// 全零价格（cache read / write / output 都是 0）是真正的免费，购买力为 +∞。
    func testCodingZeroUnitPriceIsFree() {
        let row = Self.catalogRow(input: 2, output: 0, cacheRead: 0, cacheWrite: 2)
        XCTAssertEqual(CatalogSort.codingValue.value(for: row, cacheHitRate: 1), .infinity)
    }

    /// 三口径互不影响：Chat 的 75:25 仍按标价算，Input / Output 口径不变。
    func testThreeSortModesStayIndependent() throws {
        let row = Self.catalogRow(input: 2, output: 10, cacheRead: 0.2, cacheWrite: 2.5)
        let h = CatalogCacheAssumption.publicAverage

        XCTAssertEqual(
            try XCTUnwrap(CatalogSort.blendedValue.value(for: row, cacheHitRate: h)),
            250_000,
            accuracy: 1
        )
        XCTAssertEqual(
            try XCTUnwrap(CatalogSort.inputValue.value(for: row, cacheHitRate: h)),
            500_000,
            accuracy: 1
        )
        XCTAssertEqual(
            try XCTUnwrap(CatalogSort.outputValue.value(for: row, cacheHitRate: h)),
            100_000,
            accuracy: 1
        )
        // Coding 与 Chat 必须不同：缓存价 0.2/2.5 与 input 2 不同。
        let coding = try XCTUnwrap(CatalogSort.codingValue.value(for: row, cacheHitRate: h))
        XCTAssertNotEqual(coding, 250_000)
    }

    // MARK: - 缓存样本与建议值

    private func conversationBucket(
        app: UsageApp = .claude,
        model: String = "claude-sonnet-4-6",
        day: Date = Date(),
        read: Int,
        write: Int,
        requests: Int = 10
    ) -> ConversationUsageBucket {
        ConversationUsageBucket(
            conversationKey: "\(app.rawValue)-\(model)",
            app: app,
            day: day,
            model: model,
            speed: .standard,
            firstAt: day,
            lastAt: day,
            inputTokens: 0,
            outputTokens: 0,
            cacheReadTokens: read,
            cacheCreationTokens: write,
            requestCount: requests,
            costUSD: 0,
            inputCostUSD: 0,
            outputCostUSD: 0,
            cacheReadCostUSD: 0,
            cacheCreationCostUSD: 0,
            hasUnpricedUsage: false
        )
    }

    private func conversationInfo(
        key: String,
        cacheCreationAvailable: Bool = true
    ) -> ConversationInfo {
        ConversationInfo(
            key: key,
            conversationID: key,
            app: .claude,
            title: nil,
            projectKey: "p",
            projectName: "P",
            projectPath: "/p",
            projectStatus: .unassigned,
            projectSource: .unassigned,
            gitBranch: nil,
            sourcePaths: [],
            firstAt: Date(),
            lastAt: Date(),
            includesSubtasks: false,
            cacheCreationAvailable: cacheCreationAvailable
        )
    }

    /// 零写守卫按 (app, 模型族) 分组：同一 app 下 Gemini 的 implicit caching 只读不写，
    /// 不能让它的 read 把 h 推向 1，也不能连带剔除同 app 的 Claude 样本。
    func testCacheSampleGuardIsPerModelFamilyNotPerApp() throws {
        let buckets = [
            conversationBucket(app: .antigravity, model: "gemini-3.1-pro", read: 9_000_000, write: 0),
            conversationBucket(app: .antigravity, model: "claude-sonnet-4-6", read: 750_000, write: 250_000),
        ]
        let sample = CatalogCacheSample.build(
            buckets: buckets,
            infos: [],
            enabledApps: [.antigravity]
        )
        XCTAssertEqual(sample.excludedImplicitCachingGroups, 1)
        XCTAssertEqual(sample.cacheReadTokens, 750_000)
        XCTAssertEqual(sample.cacheCreationTokens, 250_000)
        XCTAssertEqual(try XCTUnwrap(sample.hitRate), 0.75, accuracy: 0.0000001)
    }

    /// 只统计窗口内、已启用数据源的桶；窗口外的旧数据不进入建议值。
    func testCacheSampleRespectsWindowAndEnabledApps() {
        let old = Date().addingTimeInterval(-45 * 86_400)
        let buckets = [
            conversationBucket(day: Date(), read: 600_000, write: 400_000),
            conversationBucket(day: old, read: 9_000_000, write: 1_000_000),
            conversationBucket(app: .codex, model: "gpt-5", day: Date(), read: 500_000, write: 500_000),
        ]
        let sample = CatalogCacheSample.build(
            buckets: buckets,
            infos: [],
            enabledApps: [.claude]
        )
        XCTAssertEqual(sample.cacheReadTokens, 600_000)
        XCTAssertEqual(sample.cacheCreationTokens, 400_000)
    }

    /// 对话档案明确标记「不报缓存写入」时整条跳过，避免 read 被当成全命中。
    func testCacheSampleSkipsConversationsWithoutCacheCreation() {
        let bucket = conversationBucket(read: 900_000, write: 100_000)
        let sample = CatalogCacheSample.build(
            buckets: [bucket],
            infos: [conversationInfo(key: bucket.conversationKey, cacheCreationAvailable: false)],
            enabledApps: [.claude]
        )
        XCTAssertEqual(sample, .empty)
    }

    /// 样本够门槛用本机值；token 不足或请求不足回落公开平均值，并带回落原因。
    func testHitRateEstimateFallsBackWhenSampleIsSmall() {
        let enough = CatalogCacheSample(
            cacheReadTokens: 900_000,
            cacheCreationTokens: 100_000,
            requestCount: 60,
            excludedImplicitCachingGroups: 0
        )
        let local = CatalogHitRateEstimate.evaluate(enough, providerID: "anthropic")
        XCTAssertEqual(local.source, .localUsage)
        XCTAssertEqual(local.rate, 0.9, accuracy: 0.0000001)
        XCTAssertNil(local.fallbackReason)

        let fewTokens = CatalogCacheSample(
            cacheReadTokens: 90_000,
            cacheCreationTokens: 10_000,
            requestCount: 60,
            excludedImplicitCachingGroups: 0
        )
        let tokensFallback = CatalogHitRateEstimate.evaluate(fewTokens, providerID: "anthropic")
        XCTAssertEqual(tokensFallback.source, .publicAverage)
        XCTAssertEqual(tokensFallback.rate, CatalogCacheBenchmarks.average(for: "anthropic") ?? 0)
        XCTAssertEqual(tokensFallback.fallbackReason, .insufficientTokens)

        let fewRequests = CatalogCacheSample(
            cacheReadTokens: 900_000,
            cacheCreationTokens: 100_000,
            requestCount: 3,
            excludedImplicitCachingGroups: 0
        )
        let requestsFallback = CatalogHitRateEstimate.evaluate(fewRequests, providerID: "anthropic")
        XCTAssertEqual(requestsFallback.source, .publicAverage)
        XCTAssertEqual(requestsFallback.fallbackReason, .insufficientRequests)

        let none = CatalogHitRateEstimate.evaluate(.empty, providerID: "anthropic")
        XCTAssertEqual(none.rate, CatalogCacheBenchmarks.average(for: "anthropic") ?? 0)
        XCTAssertEqual(none.fallbackReason, .noUsage)
    }

    /// 公开样本按供应商归档；只有同口径条目才进建议值均值，
    /// 口径冲突或只有单点实测的供应商诚实声明不可用。
    func testCacheBenchmarksArePerProvider() {
        // anthropic：23 条同口径（Oct+Nov 两期 21 条 harness + arXiv + 官方示例），均值 0.9280；外加 provider 级展示条。
        XCTAssertEqual(CatalogCacheBenchmarks.samples(for: "anthropic").count, 24)
        XCTAssertEqual(
            CatalogCacheBenchmarks.average(for: "anthropic") ?? 0,
            CatalogCacheAssumption.publicAverage,
            accuracy: 0.0001
        )

        // openai：2 条 Codex 观测 + 1 条 provider 级全 workload；只有「全部请求」同口径。
        XCTAssertEqual(CatalogCacheBenchmarks.samples(for: "openai").count, 3)
        XCTAssertEqual(CatalogCacheBenchmarks.average(for: "openai") ?? 0, 0.93, accuracy: 0.0000001)

        // google：5 条口径彼此冲突（provider 级 45% vs coding benchmark 95%），
        // 平均它们是伪科学，因此不给建议值。
        XCTAssertEqual(CatalogCacheBenchmarks.samples(for: "google").count, 5)
        XCTAssertNil(CatalogCacheBenchmarks.average(for: "google"))

        // commandcode / openCodeGo：只有单点或口径不匹配的观测。
        XCTAssertEqual(CatalogCacheBenchmarks.samples(for: "commandcode").count, 2)
        XCTAssertNil(CatalogCacheBenchmarks.average(for: "commandcode"))
        XCTAssertEqual(CatalogCacheBenchmarks.samples(for: "openCodeGo").count, 2)
        XCTAssertNil(CatalogCacheBenchmarks.average(for: "openCodeGo"))

        // 所有公开条目都应落在合理区间内，防止录入错误。
        let all = CatalogCacheBenchmarks.samples(for: "anthropic")
            + CatalogCacheBenchmarks.samples(for: "openai")
            + CatalogCacheBenchmarks.samples(for: "google")
            + CatalogCacheBenchmarks.samples(for: "commandcode")
            + CatalogCacheBenchmarks.samples(for: "openCodeGo")
        XCTAssertEqual(all.count, 36)
        for entry in all {
            XCTAssertTrue((0.4...1.0).contains(entry.hitRate), "\(entry.harness): \(entry.hitRate)")
            XCTAssertFalse(entry.note.isEmpty)
        }
    }

    /// 本机样本不足且供应商没有同口径公开样本时，估计结果必须声明不可用，
    /// rate 只允许是全局冷启动起点。
    func testHitRateEstimateDeclaresUnavailableWithoutProviderSample() {
        let fewRequests = CatalogCacheSample(
            cacheReadTokens: 900_000,
            cacheCreationTokens: 100_000,
            requestCount: 3,
            excludedImplicitCachingGroups: 0
        )
        for provider in ["google", "commandcode", "openCodeGo"] {
            let estimate = CatalogHitRateEstimate.evaluate(fewRequests, providerID: provider)
            XCTAssertEqual(estimate.source, .unavailable, "provider: \(provider)")
            XCTAssertEqual(estimate.rate, CatalogCacheAssumption.publicAverage)
            XCTAssertEqual(estimate.fallbackReason, .insufficientRequests)
        }

        // openai 有同口径样本：建议值就是它本身，而不是全局起点。
        let openAI = CatalogHitRateEstimate.evaluate(fewRequests, providerID: "openai")
        XCTAssertEqual(openAI.source, .publicAverage)
        XCTAssertEqual(openAI.rate, 0.93, accuracy: 0.0000001)
    }

    /// data.json 解析：rows 结构、0-1 区间校验、无对应页的 provider 忽略。
    func testBenchmarkPayloadParsing() throws {
        let json = """
        {
          "schemaVersion": 2,
          "id": "provider-cache-hit-rate/2026-11",
          "period": "2026-11",
          "is_latest": true,
          "next": null,
          "rows": [
            {"provider": "anthropic", "provider_label": "Anthropic", "cache_hit_rate": 0.8041},
            {"provider": "vertex_gemini", "provider_label": "Vertex (Gemini)", "cache_hit_rate": 0.4521},
            {"provider": "melious", "provider_label": "Melious", "cache_hit_rate": 0.9429},
            {"provider": "bogus", "provider_label": "Bogus", "cache_hit_rate": "not-a-number"}
          ]
        }
        """
        let rows = try CatalogCacheBenchmarkStore.parsePayload(Data(json.utf8), fallbackPeriod: nil)
        // melious 无对应页、bogus 脏数据被跳过。
        XCTAssertEqual(Set(rows.map(\.providerKey)), ["anthropic", "vertex_gemini"])
        let anthropicRow = try XCTUnwrap(rows.first { $0.providerKey == "anthropic" })
        XCTAssertEqual(anthropicRow.displayLabel, "Anthropic")
        XCTAssertEqual(anthropicRow.catalogSourceID, "anthropic")
        XCTAssertEqual(anthropicRow.periodLabel, "2026-11")

        let geminiRow = try XCTUnwrap(rows.first { $0.providerKey == "vertex_gemini" })
        XCTAssertEqual(geminiRow.catalogSourceID, "google")
        XCTAssertEqual(geminiRow.hitRate, 0.4521, accuracy: 0.0000001)
    }

    /// `next` 可以是绝对 URL，也可以是仓库根相对路径；空串 / nil 停链。
    func testBenchmarkNextResolution() throws {
        let base = URL(string: "https://www.requesty.ai/data/provider-cache-hit-rate/2026-11/data.json")!
        XCTAssertNil(CatalogCacheBenchmarkStore.resolve(nil, from: base))
        XCTAssertNil(CatalogCacheBenchmarkStore.resolve("", from: base))
        XCTAssertEqual(
            CatalogCacheBenchmarkStore.resolve("2026-12/data.json", from: base)?.absoluteString,
            "https://www.requesty.ai/data/provider-cache-hit-rate/2026-12/data.json"
        )
        XCTAssertEqual(
            CatalogCacheBenchmarkStore.resolve(
                "https://www.requesty.ai/data/provider-cache-hit-rate/2026-12/data.json", from: base
            ),
            URL(string: "https://www.requesty.ai/data/provider-cache-hit-rate/2026-12/data.json")
        )
        // 从 URL 路径里还原月份标签。
        XCTAssertEqual(CatalogCacheBenchmarkStore.periodLabel(from: base), "2026-11")
    }

    /// 远端行替换同 key 的内置 provider 级条目（不重复追加），新 key 追加到对应页；
    /// agent 级实测（remoteKey == nil）不受影响；远端条目全部 inAverage == false，
    /// 因此建议值均值不被自动抓取改变。
    func testBenchmarkRemoteRowsReplaceAndAppend() {
        let remote = [
            CatalogBenchmarkProviderRow(
                providerKey: "anthropic", displayLabel: "Anthropic", hitRate: 0.7999,
                catalogSourceID: "anthropic", periodLabel: "2026-12"
            ),
            CatalogBenchmarkProviderRow(
                providerKey: "bedrock", displayLabel: "Bedrock", hitRate: 0.872,
                catalogSourceID: "anthropic", periodLabel: "2026-12"
            ),
        ]

        let merged = CatalogCacheBenchmarks.samples(for: "anthropic", remote: remote)
        // 内置 anthropic provider 级（remoteKey: "anthropic"）被替换，不再出现 0.8041。
        XCTAssertFalse(merged.contains { $0.hitRate == 0.8041 })
        XCTAssertEqual(merged.filter { $0.hitRate == 0.7999 }.count, 1)
        // 新 key（bedrock）追加。
        XCTAssertEqual(merged.filter { $0.harness == "Bedrock" }.count, 1)
        // agent 级实测保留：Kilo Code 2026-11 仍在。
        XCTAssertTrue(merged.contains { $0.harness == "Kilo Code" && $0.hitRate == 0.9563 })
        // 远端条目全部不进均值。
        XCTAssertTrue(merged.filter { $0.hitRate == 0.7999 || $0.hitRate == 0.872 }
            .allSatisfy { !$0.inAverage })
        // 建议值不受远端影响。
        XCTAssertEqual(
            CatalogCacheBenchmarks.average(for: "anthropic") ?? 0,
            CatalogCacheAssumption.publicAverage,
            accuracy: 0.0001
        )

        // 无远端数据时保持内置快照原样。
        let bundled = CatalogCacheBenchmarks.samples(for: "anthropic")
        XCTAssertTrue(bundled.contains { $0.hitRate == 0.8041 })
    }

    /// 模型族取 provider 前缀或首个 `-` 段；同族不同版本共用一个守卫组。
    func testCacheSampleModelFamilyKey() {
        XCTAssertEqual(CatalogCacheSample.modelFamily("anthropic/claude-sonnet-4-6"), "anthropic")
        XCTAssertEqual(CatalogCacheSample.modelFamily("claude-sonnet-4-6"), "claude")
        XCTAssertEqual(CatalogCacheSample.modelFamily("Claude-Opus-4-6"), "claude")
    }

    // MARK: - models.dev 规范模型目录

    /// 解码器从 `catalog.json`（顶层 `providers` + `models`）按规范模型聚合 provider 报价：
    /// `canonical_model_id` → 裸 ID → `provider/model` 三级解析；deprecated / alpha 不进活跃报价；
    /// 参考报价「实验室自有优先、其次最低 Chat 混合价、完整报价优先于不完整」。
    func testModelsDevCatalogResolvesCanonicalModelsAndReferenceOffers() throws {
        let json = """
        {
          "providers": {
            "anthropic": {
              "name": "Anthropic",
              "models": {
                "claude-sonnet-5": {
                  "name": "Claude Sonnet 5",
                  "canonical_model_id": "anthropic/claude-sonnet-5",
                  "cost": {"input": 2, "output": 10, "cache_read": 0.2, "cache_write": 2.5},
                  "limit": {"context": 1000000, "output": 128000},
                  "modalities": {"input": ["text"], "output": ["text"]},
                  "release_date": "2026-06-29",
                  "open_weights": false
                },
                "claude-old": {
                  "name": "Claude Old",
                  "status": "deprecated",
                  "canonical_model_id": "anthropic/claude-old",
                  "cost": {"input": 9, "output": 9}
                }
              }
            },
            "reseller": {
              "name": "Reseller",
              "models": {
                "claude-sonnet-5": {
                  "name": "Claude Sonnet 5 (cheap)",
                  "canonical_model_id": "anthropic/claude-sonnet-5",
                  "cost": {"input": 0.5, "output": 2.0}
                },
                "alias-only": {
                  "name": "Alias Only",
                  "cost": {"input": 1, "output": 1}
                }
              }
            },
            "other": {
              "name": "Other Lab",
              "models": {
                "gemma-free": {
                  "name": "Gemma Free",
                  "cost": {"input": 0, "output": 0},
                  "modalities": {"input": ["text"], "output": ["text"]}
                }
              }
            }
          },
          "models": {
            "anthropic/claude-sonnet-5": {
              "name": "Claude Sonnet 5", "limit": {"context": 1000000, "output": 128000},
              "modalities": {"input": ["text"], "output": ["text"]}, "release_date": "2026-06-29",
              "open_weights": false
            },
            "anthropic/claude-old": {
              "name": "Claude Old", "modalities": {"input": ["text"], "output": ["text"]}
            },
            "other/gemma-free": {
              "name": "Gemma Free", "modalities": {"input": ["text"], "output": ["text"]}
            }
          }
        }
        """

        let decoded = try ModelsDevPricingDecoder.decode(Data(json.utf8))
        let catalog = decoded.modelsDevCatalog
        // 顶层 models 的三条都保留（含零活跃报价的 claude-old）；
        // reseller 的两个未登记规范模型，alias-only 也没有规范条目 → 不列出。
        XCTAssertEqual(Set(catalog.map(\.id)), ["anthropic/claude-sonnet-5", "anthropic/claude-old", "other/gemma-free"])

        let sonnet = try XCTUnwrap(catalog.first { $0.id == "anthropic/claude-sonnet-5" })
        XCTAssertEqual(sonnet.name, "Claude Sonnet 5")
        XCTAssertEqual(sonnet.labID, "anthropic")
        XCTAssertEqual(sonnet.labName, "Anthropic")
        XCTAssertEqual(sonnet.type, "chat")
        XCTAssertEqual(sonnet.contextLimit, 1_000_000)
        XCTAssertEqual(sonnet.outputLimit, 128_000)
        XCTAssertEqual(sonnet.releaseDate, "2026-06-29")
        XCTAssertEqual(sonnet.openWeights, false)
        // 实验室自有报价优先，即使 reseller 更便宜（$0.5/$2 vs $2/$10）。
        XCTAssertEqual(sonnet.offers.count, 2)
        XCTAssertEqual(sonnet.referenceProviderID, "anthropic")
        XCTAssertEqual(sonnet.referenceProviderName, "Anthropic")
        XCTAssertEqual(sonnet.referenceModelID, "claude-sonnet-5")
        XCTAssertEqual(sonnet.inputPrice, 2)
        XCTAssertEqual(sonnet.outputPrice, 10)
        XCTAssertEqual(sonnet.cacheReadPrice, 0.2)
        XCTAssertEqual(sonnet.cacheWritePrice, 2.5)
        XCTAssertEqual(sonnet.providerCount, 2)
        XCTAssertEqual(sonnet.offers.first?.isPreferred, true, "参考报价排第一并带星标")
        XCTAssertEqual(sonnet.offers.last?.providerID, "reseller")

        // deprecated 的条目只保留元数据，不进活跃报价。
        let old = try XCTUnwrap(catalog.first { $0.id == "anthropic/claude-old" })
        XCTAssertTrue(old.offers.isEmpty)
        XCTAssertNil(old.inputPrice)
        XCTAssertEqual(old.providerCount, 0)

        // 没有实验室自有报价时：完整报价里最低 Chat 混合价；免费报价（0/0）在付费报价存在时不选。
        let gemma = try XCTUnwrap(catalog.first { $0.id == "other/gemma-free" })
        // `other` 不是 `other/gemma-free` 的 labID；该模型 labID 为 other，provider `other` 即自有报价 → 选它。
        XCTAssertEqual(gemma.referenceProviderID, "other")
        XCTAssertEqual(gemma.inputPrice, 0)
        XCTAssertEqual(gemma.outputPrice, 0)
        XCTAssertEqual(gemma.type, "chat", "未标 type 且有文本输出按 chat 归一")
    }

    /// 没有自有报价时：付费完整报价里选 Chat 混合价最低；只有免费 / 不完整时才退到它们；
    /// 同一 provider/modelID 完全重复项去重。
    func testModelsDevOfferSelectionAndDeduplication() throws {
        let json = """
        {
          "providers": {
            "anthropic": {"name": "Anthropic", "models": {"base": {"cost": {"input": 1, "output": 2}}}},
            "reseller-a": {
              "name": "Reseller A",
              "models": {
                "x": {"canonical_model_id": "lab/x", "cost": {"input": 0, "output": 0}},
                "y": {"canonical_model_id": "lab/y", "cost": {"input": 1.0, "output": 2.0}},
                "z": {"canonical_model_id": "lab/z", "cost": {"input": 0, "output": 0}},
                "w": {"canonical_model_id": "lab/w", "cost": {"input": 3.0, "output": 4.0}},
                "w2": {"canonical_model_id": "lab/w", "cost": {"input": 3.0, "output": 4.0}},
                "partial": {"canonical_model_id": "lab/partial", "cost": {"input": 1.0}}
              }
            },
            "reseller-b": {
              "name": "Reseller B",
              "models": {
                "x": {"canonical_model_id": "lab/x", "cost": {"input": 2.0, "output": 4.0}},
                "y": {"canonical_model_id": "lab/y", "cost": {"input": 0.25, "output": 0.5}},
                "z": {"canonical_model_id": "lab/z", "cost": {"input": 0, "output": 0.5}},
                "w": {"canonical_model_id": "lab/w", "cost": {"input": 2.0, "output": 20.0}}
              }
            }
          },
          "models": {
            "lab/x": {"name": "X", "modalities": {"input": ["text"], "output": ["text"]}},
            "lab/y": {"name": "Y", "modalities": {"input": ["text"], "output": ["text"]}},
            "lab/z": {"name": "Z", "modalities": {"input": ["text"], "output": ["text"]}},
            "lab/w": {"name": "W", "modalities": {"input": ["text"], "output": ["text"]}},
            "lab/partial": {"name": "Partial", "modalities": {"input": ["text"], "output": ["text"]}}
          }
        }
        """
        let decoded = try ModelsDevPricingDecoder.decode(Data(json.utf8))
        func model(_ id: String) throws -> ModelsDevCanonicalModel {
            try XCTUnwrap(decoded.modelsDevCatalog.first { $0.id == id })
        }
        // x：存在付费完整报价（reseller-b 2/4）→ 不选免费报价。
        XCTAssertEqual(try model("lab/x").referenceProviderID, "reseller-b")
        XCTAssertEqual(try model("lab/x").inputPrice, 2.0)
        // y：Chat 混合价 reseller-b 0.25×.75+0.5×.25=0.3125 < reseller-a 1.25 → 选 b。
        XCTAssertEqual(try model("lab/y").referenceProviderID, "reseller-b")
        // z：只有免费 + 不完整报价 → 取免费完整报价。
        XCTAssertEqual(try model("lab/z").referenceProviderID, "reseller-b")
        XCTAssertEqual(try model("lab/z").inputPrice, 0)
        XCTAssertEqual(try model("lab/z").outputPrice, 0.5)
        // w：同 provider/modelID/价格完全重复（reseller-a 的 w 与 w2）去重 → 只剩 3 条报价；
        // Chat 混合价 reseller-b 2×.75+20×.25=6.5 < reseller-a 3×.75+4×.25=3.25 → 选 a。
        let w = try model("lab/w")
        XCTAssertEqual(w.offers.count, 3)
        XCTAssertEqual(w.referenceProviderID, "reseller-a")
        // partial：只有 input 缺失 output 的不完整报价 → 参考价为 nil。
        let partial = try model("lab/partial")
        XCTAssertNil(partial.referenceProviderID)
        XCTAssertNil(partial.inputPrice)
        XCTAssertNil(partial.outputPrice)
        XCTAssertEqual(partial.offers.count, 1)
    }

    /// 规范模型解析的三级顺序：`canonical_model_id` → 裸 modelID（顶层 key 无 slash）→
    /// `providerID/modelID`；都解析不到的 provider 条目忽略（与网站一致）。
    func testModelsDevCanonicalIDResolutionOrder() throws {
        let json = """
        {
          "providers": {
            "anthropic": {"name": "Anthropic", "models": {"base": {"cost": {"input": 1, "output": 2}}}},
            "p1": {"name": "P1", "models": {
              "by-declared": {"canonical_model_id": "lab/explicit", "cost": {"input": 1, "output": 2}}
            }},
            "p2": {"name": "P2", "models": {
              "bare": {"cost": {"input": 1, "output": 2}}
            }},
            "p3": {"name": "P3", "models": {
              "scoped": {"cost": {"input": 1, "output": 2}},
              "nowhere": {"cost": {"input": 1, "output": 2}}
            }}
          },
          "models": {
            "lab/explicit": {"name": "Explicit", "modalities": {"input": ["text"], "output": ["text"]}},
            "bare": {"name": "Bare", "modalities": {"input": ["text"], "output": ["text"]}},
            "p3/scoped": {"name": "Scoped", "modalities": {"input": ["text"], "output": ["text"]}}
          }
        }
        """
        let decoded = try ModelsDevPricingDecoder.decode(Data(json.utf8))
        XCTAssertEqual(Set(decoded.modelsDevCatalog.map(\.id)), ["lab/explicit", "bare", "p3/scoped"])
        XCTAssertEqual(decoded.modelsDevCatalog.first { $0.id == "lab/explicit" }?.providerCount, 1)
        XCTAssertEqual(decoded.modelsDevCatalog.first { $0.id == "bare" }?.providerCount, 1)
        XCTAssertEqual(decoded.modelsDevCatalog.first { $0.id == "p3/scoped" }?.providerCount, 1)
    }

    /// 规范模型类型：显式 `type` 沿用，缺 `type` 且有文本输出视为 chat，否则 other；
    /// `catalog.json` 顶层无 `providers` 包装时（旧 api.json 结构）目录为空但不报错。
    func testModelsDevCatalogTypeNormalizationAndLegacyEnvelope() throws {
        let json = """
        {
          "providers": {
            "anthropic": {"name": "Anthropic", "models": {"base": {"cost": {"input": 1, "output": 2}}}},
            "p": {"name": "P", "models": {
              "img": {"canonical_model_id": "lab/img", "cost": {"input": 0.1, "output": 0.2}},
              "vid": {"canonical_model_id": "lab/vid", "cost": {"input": 0.1, "output": 0.2}}
            }}
          },
          "models": {
            "lab/img": {"name": "Img", "type": "image", "modalities": {"input": ["text"], "output": ["image"]}},
            "lab/vid": {"name": "Vid", "modalities": {"input": ["text"], "output": ["video"]}}
          }
        }
        """
        let decoded = try ModelsDevPricingDecoder.decode(Data(json.utf8))
        XCTAssertEqual(decoded.modelsDevCatalog.first { $0.id == "lab/img" }?.type, "image")
        XCTAssertEqual(decoded.modelsDevCatalog.first { $0.id == "lab/vid" }?.type, "other")

        let legacy = try ModelsDevPricingDecoder.decode(Data("""
        {"anthropic": {"name": "Anthropic", "models": {"claude-x": {"cost": {"input": 1, "output": 2}}}}}
        """.utf8))
        XCTAssertTrue(legacy.modelsDevCatalog.isEmpty)
        XCTAssertEqual(legacy.standard["claude-x"]?.input, 1)
    }

    /// 模型页两种数据源的可选维度：只有 OpenCode Go 支持月额度。
    func testModelCatalogSourceCapabilities() {
        XCTAssertFalse(ModelCatalogSource.modelsDev.supportsTierAllowance)
        XCTAssertTrue(ModelCatalogSource.openCodeGo.supportsTierAllowance)
        XCTAssertEqual(ModelCatalogSource.modelsDev.rawValue, "modelsDev")
        XCTAssertEqual(ModelCatalogSource.modelsDev.label, "models.dev")
        XCTAssertEqual(ModelCatalogSource.allCases.map(\.rawValue), ["openCodeGo", "modelsDev"])
    }

    /// 规范模型行进入统一行模型后，只有 chat 参与排名，免费模型购买力为 +∞。
    func testModelsDevCatalogRowsNormalizeIntoCatalogRowModel() throws {
        let json = """
        {
          "providers": {
            "anthropic": {"name": "Anthropic", "models": {
              "claude-sonnet-5": {"name": "Claude Sonnet 5", "canonical_model_id": "anthropic/claude-sonnet-5",
                "cost": {"input": 2, "output": 10}, "modalities": {"input": ["text"], "output": ["text"]}}
            }},
            "google": {"name": "Google", "models": {
              "gemma-free": {"name": "Gemma Free", "canonical_model_id": "google/gemma-free",
                "cost": {"input": 0, "output": 0}, "modalities": {"input": ["text"], "output": ["text"]}}
            }}
          },
          "models": {
            "anthropic/claude-sonnet-5": {"name": "Claude Sonnet 5", "limit": {"context": 1000000, "output": 128000},
              "modalities": {"input": ["text"], "output": ["text"]}},
            "google/gemma-free": {"name": "Gemma Free", "modalities": {"input": ["text"], "output": ["text"]}}
          }
        }
        """

        let decoded = try ModelsDevPricingDecoder.decode(Data(json.utf8))
        let sonnet = CatalogRowModel(dev: try XCTUnwrap(decoded.modelsDevCatalog.first { $0.id == "anthropic/claude-sonnet-5" }))
        XCTAssertTrue(sonnet.isRankedLLM)
        XCTAssertFalse(sonnet.isFree)
        XCTAssertNil(sonnet.monthlyAllowance)
        XCTAssertEqual(sonnet.labName, "Anthropic")
        XCTAssertEqual(sonnet.referenceProviderName, "Anthropic")
        XCTAssertEqual(sonnet.providerCount, 1)
        XCTAssertEqual(sonnet.offers.count, 1)
        XCTAssertNil(sonnet.canonicalId, "rawID 已是规范模型 ID，canonicalId 不再重复")
        // 输入 $2 / 输出 $10，按 75:25 加权 = 2 × 0.75 + 10 × 0.25 = $4/M，
        // 购买力 = 1,000,000 / 4 = 250,000。
        XCTAssertEqual(
            try XCTUnwrap(CatalogSort.blendedValue.value(for: sonnet, cacheHitRate: CatalogCacheAssumption.publicAverage)),
            1_000_000 / (2 * 0.75 + 10 * 0.25),
            accuracy: 1
        )

        let free = CatalogRowModel(dev: try XCTUnwrap(decoded.modelsDevCatalog.first { $0.id == "google/gemma-free" }))
        XCTAssertTrue(free.isFree)
        XCTAssertEqual(CatalogSort.blendedValue.value(for: free, cacheHitRate: CatalogCacheAssumption.publicAverage), .infinity)
    }

    /// 缓存编解码策略必须成对：`save` 用 `.iso8601`，`load` 也必须是 `.iso8601`。
    /// 只用默认 decoder 会期望数字时间戳，把自己写出的缓存当成 miss，
    /// 表现是每次重启都重新联网、离线时页面为空。
    func testGoModelsCacheRoundTripsWithISO8601Dates() throws {
        let result = OpenCodeGoModelsClient.parse(data: Data(modelsFixture.utf8))
        let models = try XCTUnwrap(try? result.get())
        let fetchedAt = Date(timeIntervalSince1970: 1_800_000_000)

        let data = try OpenCodeGoModelsCache.encodeForTesting(models, fetchedAt: fetchedAt)
        let decoded = try XCTUnwrap(OpenCodeGoModelsCache.decodeForTesting(data))
        XCTAssertEqual(decoded.models.count, models.count)
        XCTAssertEqual(decoded.models.first { $0.id == "deepseek-v4.1-flash" }?.peakFactor, 2)
        // `.iso8601` 精确到秒，比较时容忍亚秒差。
        XCTAssertEqual(decoded.fetchedAt.timeIntervalSince1970,
                       fetchedAt.timeIntervalSince1970, accuracy: 1)

        // 用默认解码策略读同一份数据会因为 `fetchedAt` 是字符串而失败。
        // 这证明上面的往返确实覆盖了策略差异，而不是两边碰巧都能解。
        XCTAssertThrowsError(try JSONDecoder().decode(CacheDateProbe.self, from: data))

        // 版本不符按无缓存处理，避免旧结构混进新代码。
        XCTAssertNil(try OpenCodeGoModelsCache.decodeForTesting(Data(#"{"version":1,"fetchedAt":"2026-01-01T00:00:00Z","models":[]}"#.utf8)))
    }

    /// 只用于证明「默认策略解不了这份数据」的最小探针。
    private struct CacheDateProbe: Decodable {
        var version: Int
        var fetchedAt: Date
    }

    /// 只关心价格的目录行测试替身。
    private static func catalogRow(
        input: Double?,
        output: Double?,
        cacheRead: Double? = nil,
        cacheWrite: Double? = nil
    ) -> CatalogRowModel {
        CatalogRowModel(
            id: "test", rawID: "test", displayName: "Test", type: "chat",
            canonicalId: nil, inputPrice: input, outputPrice: output,
            cacheReadPrice: cacheRead, cacheWritePrice: cacheWrite, peakFactor: nil, peakHoursShare: 0,
            contextLimit: nil, outputLimit: nil, family: nil, knowledge: nil,
            releaseDate: nil, lastUpdated: nil, description: nil,
            openWeights: nil, featured: nil, monthlyAllowance: nil,
            labName: nil, referenceProviderName: nil, providerCount: 0, offers: []
        )
    }

    // MARK: - Helpers



    private func usage(        rolling: [String: Any]? = nil,
        weekly: [String: Any]? = nil,
        monthly: [String: Any]? = nil
    ) -> [String: Any] {
        var usage: [String: Any] = [:]
        usage["rolling"] = rolling
        usage["weekly"] = weekly
        usage["monthly"] = monthly
        return ["usage": usage]
    }

    private func writeJSON(_ json: String, to relativePath: String) throws {
        let url = tempHome.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: url)
    }
}
