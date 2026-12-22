import XCTest
@testable import CCBar

final class OpenKodoQuotaTests: XCTestCase {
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
        XCTAssertNil(QuotaApp.openKodo.usageApp, "OpenKodo 额度不作为本地用量数据源")

        let desc = QuotaProviderDescriptor.descriptor(for: .openKodo)
        XCTAssertEqual(desc?.title, "OpenKodo")
        XCTAssertEqual(desc?.vendor, "OpenKodo")
        XCTAssertEqual(desc?.logoName, "openkodo")
        XCTAssertEqual(desc?.showsCost, false)
        XCTAssertEqual(desc?.supportsMenuBar, true)
        XCTAssertEqual(desc?.supportsPopover, true)
        XCTAssertEqual(desc?.supportsFloatingHUD, true)

        let order = QuotaProviderDescriptor.allProviders.map(\.app)
        XCTAssertEqual(order.last, .openKodo)
        XCTAssertEqual(order.firstIndex(of: .openKodo), order.firstIndex(of: .opencodeGo).map { $0 + 1 })
    }

    func testDefaultsMatchOtherRemoteProviders() {
        let defaults = ProviderDisplaySettings.defaults(for: .openKodo)
        XCTAssertFalse(defaults.enabled, "首次默认关闭，开启前不联网")
        XCTAssertTrue(defaults.menuBar)
        XCTAssertTrue(defaults.popover)
        XCTAssertTrue(defaults.floatingHUD)
    }

    func testRefreshPlanFollowsSwitch() {
        let off = QuotaRefreshPlan.make(showCodex: false, showClaude: false, showCursor: false, hasVisibleImported: false)
        XCTAssertFalse(off.refreshOpenKodo)
        let on = QuotaRefreshPlan.make(
            showCodex: false, showClaude: false, showCursor: false, showOpenKodo: true, hasVisibleImported: false
        )
        XCTAssertTrue(on.refreshOpenKodo)
    }

    // MARK: - 凭据

    func testReadsCLIConfigFile() throws {
        try writeJSON(
            #"{"base_url": "https://api.openkodo.ai", "api_key": "  ok_live_cli_key_12345  ", "email": "user@example.com", "plan": "Go"}"#,
            to: "Library/Application Support/openkodo/config.json"
        )
        let session = OpenKodoAuth.load(homeDirectory: tempHome, environment: [:])
        XCTAssertEqual(session?.source, .cli)
        XCTAssertEqual(session?.apiKey, "ok_live_cli_key_12345")
        XCTAssertEqual(session?.email, "user@example.com")
    }

    func testEnvironmentOverridesCLIConfigAndKeychain() throws {
        try writeJSON(
            #"{"api_key": "ok_live_cli_key_12345", "email": "user@example.com"}"#,
            to: "Library/Application Support/openkodo/config.json"
        )
        OpenKodoAuth.keychainLoadOverride = { "ok_live_keychain_key_12345" }
        defer { OpenKodoAuth.keychainLoadOverride = nil }

        let env = OpenKodoAuth.load(
            homeDirectory: tempHome,
            environment: ["OPENKODO_API_KEY": "ok_live_env_key_123456"],
            preference: .automatic
        )
        XCTAssertEqual(env?.source, .environment)
        XCTAssertEqual(env?.apiKey, "ok_live_env_key_123456")

        let config = OpenKodoAuth.load(homeDirectory: tempHome, environment: [:], preference: .automatic)
        XCTAssertEqual(config?.source, .cli)
        XCTAssertEqual(config?.apiKey, "ok_live_cli_key_12345")

        let manual = OpenKodoAuth.load(homeDirectory: tempHome, environment: [:], preference: .manual)
        XCTAssertEqual(manual?.source, .manualKeychain)
        XCTAssertEqual(manual?.apiKey, "ok_live_keychain_key_12345")
    }

    func testManualPreferenceDoesNotFallBackToEnvironmentOrConfig() throws {
        try writeJSON(
            #"{"api_key": "ok_live_cli_key_12345"}"#,
            to: "Library/Application Support/openkodo/config.json"
        )
        OpenKodoAuth.keychainLoadOverride = { nil }
        defer { OpenKodoAuth.keychainLoadOverride = nil }

        let manual = OpenKodoAuth.load(
            homeDirectory: tempHome,
            environment: ["OPENKODO_API_KEY": "ok_live_env_key_123456"],
            preference: .manual
        )
        XCTAssertNil(manual)
    }

    func testFallsBackToKeychainWhenLocalSourcesMissing() {
        OpenKodoAuth.keychainLoadOverride = { "ok_live_keychain_key_12345" }
        defer { OpenKodoAuth.keychainLoadOverride = nil }

        let session = OpenKodoAuth.load(homeDirectory: tempHome, environment: [:])
        XCTAssertEqual(session?.source, .manualKeychain)
        XCTAssertEqual(session?.apiKey, "ok_live_keychain_key_12345")
    }

    func testRejectsInvalidKeysAndContinuesToNextSource() throws {
        XCTAssertNil(OpenKodoAuth.sanitizeKey("short"))
        XCTAssertNil(OpenKodoAuth.sanitizeKey("ok_live_has\u{0}control"))
        XCTAssertEqual(OpenKodoAuth.sanitizeKey("\n ok_live_key_123456 \t"), "ok_live_key_123456")

        try writeJSON(
            #"{"api_key": "short"}"#,
            to: "Library/Application Support/openkodo/config.json"
        )
        OpenKodoAuth.keychainLoadOverride = { "ok_live_keychain_key_12345" }
        defer { OpenKodoAuth.keychainLoadOverride = nil }
        let session = OpenKodoAuth.load(homeDirectory: tempHome, environment: [:])
        XCTAssertEqual(session?.source, .manualKeychain)
    }

    func testAccountKeyIsFullDigestWithoutKeyFragments() {
        let session = OpenKodoAuthSession(apiKey: "ok_live_key_123456", email: nil, source: .cli)
        XCTAssertEqual(session.accountKey.count, 64)
        XCTAssertFalse(session.accountKey.contains("ok_live"))
        XCTAssertNotEqual(session.accountKey, OpenKodoAuthSession(apiKey: "ok_live_key_123457", email: nil, source: .cli).accountKey)
    }

    // MARK: - 响应解析

    private let usageFixture = """
    {
      "api_version": 1,
      "plan": "Pro",
      "plan_code": "pro",
      "email": "pro@example.com",
      "credits_remaining_micros": 201731189,
      "credits_included_micros": 250000000,
      "credits_per_5h_micros": 37500000,
      "cost_5h_micros": 35400000,
      "credits_per_week_micros": 75000000,
      "cost_7d_micros": 28968811,
      "plan_used_pct": 19.3,
      "window_5h_used_pct": 94.4,
      "window_7d_used_pct": 38.6,
      "resets_5h_at": "2026-11-30T16:11:44Z",
      "resets_7d_at": "2026-12-07T10:02:22Z",
      "period_end": "2026-12-30T10:02:22Z"
    }
    """

    func testParsesAllThreeWindows() throws {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(usageFixture.utf8)) as? [String: Any])
        let result = try XCTUnwrap(OpenKodoQuotaClient.parse(root: root))
        let snapshot = result.snapshot
        XCTAssertEqual(snapshot.app, .openKodo)
        XCTAssertEqual(snapshot.planType, "Pro")
        XCTAssertEqual(result.email, "pro@example.com")

        let fiveHour = try XCTUnwrap(snapshot.primaryLimit)
        XCTAssertEqual(fiveHour.id, "openkodo-five-hour")
        XCTAssertEqual(fiveHour.kind, .fiveHour)
        XCTAssertEqual(fiveHour.window.usedPercent, 94.4, accuracy: 0.001)
        XCTAssertEqual(fiveHour.window.remainingPercent, 5.6, accuracy: 0.001)
        XCTAssertEqual(fiveHour.window.windowSeconds, 18_000)
        XCTAssertEqual(try XCTUnwrap(fiveHour.window.resetsAt).timeIntervalSince1970, 1_796_055_104, accuracy: 0.001)

        let weekly = try XCTUnwrap(snapshot.secondaryLimit)
        XCTAssertEqual(weekly.id, "openkodo-weekly")
        XCTAssertEqual(weekly.kind, .weekly)
        XCTAssertEqual(weekly.window.usedPercent, 38.6, accuracy: 0.001)
        XCTAssertEqual(weekly.window.windowSeconds, 604_800)

        let monthly = try XCTUnwrap(snapshot.auxiliaryLimits.first)
        XCTAssertEqual(monthly.id, "openkodo-monthly")
        XCTAssertEqual(monthly.kind, .unknown)
        XCTAssertEqual(monthly.window.usedPercent, 19.3, accuracy: 0.001)
        XCTAssertEqual(monthly.window.windowSeconds, 30 * 86_400)
        XCTAssertEqual(try XCTUnwrap(monthly.window.resetsAt).timeIntervalSince1970, 1_798_624_942, accuracy: 0.001)
    }

    func testFallsBackToMicrosWhenPercentagesMissing() throws {
        let root: [String: Any] = [
            "plan": "Go",
            "credits_remaining_micros": 73_400_000,
            "credits_included_micros": 100_000_000,
            "credits_per_5h_micros": 25_000_000,
            "cost_5h_micros": 4_200_000,
            "credits_per_week_micros": 50_000_000,
            "cost_7d_micros": 18_900_000,
            "resets_5h_at": "2026-11-18T20:00:00Z",
            "resets_7d_at": "2026-11-21T09:30:00Z",
            "period_end": "2026-12-18T00:00:00Z"
        ]
        let result = try XCTUnwrap(OpenKodoQuotaClient.parse(root: root))
        XCTAssertEqual(result.snapshot.primaryWindow?.usedPercent ?? 0, 16.8, accuracy: 0.001)
        XCTAssertEqual(result.snapshot.secondaryWindow?.usedPercent ?? 0, 37.8, accuracy: 0.001)
        XCTAssertEqual(result.snapshot.auxiliaryLimits.first?.window.usedPercent ?? 0, 26.6, accuracy: 0.001)
    }

    func testDerivesResetFromOldestWhenResetsMissing() throws {
        let root: [String: Any] = [
            "window_5h_used_pct": 10,
            "oldest_5h": "2026-11-18T15:00:00Z",
            "window_7d_used_pct": 20,
            "oldest_7d": NSNull()
        ]
        let result = try XCTUnwrap(OpenKodoQuotaClient.parse(root: root))
        let fiveHour: QuotaLimit = try XCTUnwrap(result.snapshot.primaryLimit)
        XCTAssertEqual(
            try XCTUnwrap(fiveHour.window.resetsAt).timeIntervalSince1970,
            1_795_032_000,
            accuracy: 0.001
        )
        XCTAssertNil(result.snapshot.secondaryLimit?.window.resetsAt)
    }

    func testClampsAndSkipsInvalidWindowsWithoutFakingZero() throws {
        let root: [String: Any] = [
            "window_5h_used_pct": 140,
            "window_7d_used_pct": "not-a-number",
            "plan_used_pct": true
        ]
        let result = try XCTUnwrap(OpenKodoQuotaClient.parse(root: root))
        XCTAssertEqual(result.snapshot.primaryWindow?.usedPercent, 100)
        XCTAssertNil(result.snapshot.secondaryLimit, "无法解析的窗口不伪造 0%")
        XCTAssertTrue(result.snapshot.auxiliaryLimits.isEmpty, "布尔值不能当成百分比")

        let negative = try XCTUnwrap(OpenKodoQuotaClient.parse(root: ["window_5h_used_pct": -5]))
        XCTAssertEqual(negative.snapshot.primaryWindow?.usedPercent, 0)
        XCTAssertNil(negative.snapshot.primaryLimit?.window.resetsAt)
    }

    func testReturnsNilWhenNoWindowParses() {
        XCTAssertNil(OpenKodoQuotaClient.parse(root: [:]))
        XCTAssertNil(OpenKodoQuotaClient.parse(root: ["usage": "unexpected"]))
        XCTAssertNil(OpenKodoQuotaClient.parse(root: ["window_5h_used_pct": "bad"]))
    }

    func testPlanNormalization() throws {
        let noPlan = try XCTUnwrap(OpenKodoQuotaClient.parse(root: [
            "plan": "No plan",
            "plan_code": "free",
            "window_5h_used_pct": 1
        ]))
        XCTAssertEqual(noPlan.snapshot.planType, "Free")
        XCTAssertNotNil(noPlan.snapshot.primaryLimit)

        let planCodeOnly = try XCTUnwrap(OpenKodoQuotaClient.parse(root: [
            "plan_code": "go",
            "window_5h_used_pct": 1
        ]))
        XCTAssertEqual(planCodeOnly.snapshot.planType, "Go")
    }

    // MARK: - 请求

    func testFetchUsesOfficialEndpointAndBearerToken() async throws {
        StubURLProtocol.reset()
        defer { StubURLProtocol.reset() }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let result = await OpenKodoQuotaClient.fetch(apiKey: "ok_live_request_key_12345", session: session)
        guard case .success(let usage) = result else {
            return XCTFail("expected success, got \(result)")
        }
        XCTAssertEqual(usage.snapshot.app, .openKodo)

        let request = try XCTUnwrap(StubURLProtocol.lastRequest)
        XCTAssertEqual(request.url?.absoluteString, "https://api.openkodo.ai/api/plugin/usage")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer ok_live_request_key_12345")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "cc-bar")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
    }

    private func writeJSON(_ json: String, to relativePath: String) throws {
        let url = tempHome.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: url)
    }
}

/// 最小 URLProtocol stub：记录请求并返回固定 usage JSON。
private final class StubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var _lastRequest: URLRequest?
    private static let body = Data("""
    {"plan":"Go","email":"stub@example.com","window_5h_used_pct":10,"window_7d_used_pct":20,"plan_used_pct":30}
    """.utf8)

    static var lastRequest: URLRequest? {
        lock.lock(); defer { lock.unlock() }
        return _lastRequest
    }

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        _lastRequest = nil
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self._lastRequest = request
        Self.lock.unlock()
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
