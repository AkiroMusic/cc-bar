import Foundation

/// 价格目录与缓存指纹的最小查价身份。model 在初始化时统一归一化。
nonisolated struct PricingUsageKey: Sendable, Hashable {
    let app: UsageApp
    let model: String
    let speed: UsageSpeed

    init(app: UsageApp, model: String, speed: UsageSpeed) {
        self.app = app
        self.model = Pricing.pricingKey(model: model)
        self.speed = speed
    }

    var persistedKey: String {
        "\(app.rawValue)|\(speed.rawValue)|\(model)"
    }
}

/// models.dev 目录里某 provider 的一条模型报价（provider × model）。
/// 只服务「模型」页的 Models.dev 视图展示与详情，不参与本地计价。
nonisolated struct ModelsDevOffer: Sendable, Codable, Equatable, Hashable, Identifiable {
    var id: String { "\(providerID)|\(modelID)" }
    var providerID: String
    var providerName: String
    var modelID: String
    /// 与 `referenceProviderID` 同一规则（实验室自有优先、其余按低价），详情列表据此排序。
    var isPreferred: Bool
    var inputPrice: Double?
    var outputPrice: Double?
    var cacheReadPrice: Double?
    var cacheWritePrice: Double?
}

/// models.dev 目录里按规范模型（canonical model）聚合后的一行。
///
/// `inputPrice` 等参考价由 `ModelsDevPricingDecoder` 选定：优先实验室自己的 provider 报价，
/// 其次最低价的付费完整报价；`offers` 保留全部活跃报价供详情面板查看。
nonisolated struct ModelsDevCanonicalModel: Sendable, Codable, Equatable, Identifiable {
    /// 规范模型 ID，如 `openai/gpt-6.3-astra`。
    var id: String
    var name: String
    var labID: String
    var labName: String
    /// `chat` / `image` / `embedding` / `video` / `speech` / `transcription` / `reranking` / `realtime` / `other`。
    var type: String
    var inputPrice: Double?
    var outputPrice: Double?
    var cacheReadPrice: Double?
    var cacheWritePrice: Double?
    /// 参考报价对应的 provider 与 model ID；nil 表示该模型没有可用完整报价。
    var referenceProviderID: String?
    var referenceProviderName: String?
    var referenceModelID: String?
    /// 活跃报价的 provider 数（`offers` 按 provider 去重后计数，用于列表副标与详情）。
    var providerCount: Int
    var contextLimit: Int?
    var outputLimit: Int?
    var family: String?
    var knowledge: String?
    var releaseDate: String?
    var lastUpdated: String?
    var description: String?
    var openWeights: Bool?
    var offers: [ModelsDevOffer]
}

/// 单次远端解码结果。Standard 与两种 App 的 Fast 必须分开保存，不能跨档位或跨 App 兜底。
nonisolated struct DecodedPricingRates: Sendable, Equatable {
    var standard: [String: ModelPrice] = [:]
    var codexFast: [String: ModelPrice] = [:]
    var claudeFast: [String: ModelPrice] = [:]
    /// models.dev 规范模型目录，仅 models.dev 解码器填充；计价链路不读它。
    var modelsDevCatalog: [ModelsDevCanonicalModel] = []
}

/// 单个远端价格源（LiteLLM / models.dev）的内存态与磁盘态。
/// 三份 rates 的 key 都是归一化后的模型名（`Pricing.normalize(model:)`），value 已换算成
/// 「USD / 百万 token」，与本地 `Pricing` 同单位，可直接比较、直接用于计价。
nonisolated struct PricingSourceState: Sendable, Codable {
    var etag: String?
    var fetchedAt: Date?
    var failedAt: Date?
    /// 429 退避截止时间。与 `failedAt` 分开：普通失败可被用户手动重试，
    /// 429 是服务端限流，任何入口都不得绕过（见 `AGENTS.md`）。
    var backoffUntil: Date?
    var standardRates: [String: ModelPrice] = [:]
    /// Fast 价格采用 last-known 合并语义：上游移除已下线型号时仍保留历史日志计价能力。
    var codexFastRates: [String: ModelPrice] = [:]
    var claudeFastRates: [String: ModelPrice] = [:]
    /// models.dev 规范模型目录。缓存里缺这个字段时按空处理（老缓存的 `providerCatalogs`
    /// 键会被忽略），下一次刷新时由补拉机制自动补上，不需要因此升级版本号。
    var modelsDevCatalog: [ModelsDevCanonicalModel] = []

    /// 显式解码：`modelsDevCatalog` 是后加字段，老缓存没有这个键。
    /// 合成的 `Decodable` 不会在缺键时使用属性默认值，会让整份缓存解码失败、
    /// 连带丢掉已缓存的计价数据；这里对新增字段用 `decodeIfPresent` 保持向后兼容。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        etag = try container.decodeIfPresent(String.self, forKey: .etag)
        fetchedAt = try container.decodeIfPresent(Date.self, forKey: .fetchedAt)
        failedAt = try container.decodeIfPresent(Date.self, forKey: .failedAt)
        backoffUntil = try container.decodeIfPresent(Date.self, forKey: .backoffUntil)
        standardRates = try container.decodeIfPresent([String: ModelPrice].self, forKey: .standardRates) ?? [:]
        codexFastRates = try container.decodeIfPresent([String: ModelPrice].self, forKey: .codexFastRates) ?? [:]
        claudeFastRates = try container.decodeIfPresent([String: ModelPrice].self, forKey: .claudeFastRates) ?? [:]
        modelsDevCatalog = try container.decodeIfPresent([ModelsDevCanonicalModel].self, forKey: .modelsDevCatalog) ?? []
    }

    init() {}

    init(
        etag: String? = nil,
        fetchedAt: Date? = nil,
        failedAt: Date? = nil,
        backoffUntil: Date? = nil,
        standardRates: [String: ModelPrice] = [:],
        codexFastRates: [String: ModelPrice] = [:],
        claudeFastRates: [String: ModelPrice] = [:],
        modelsDevCatalog: [ModelsDevCanonicalModel] = []
    ) {
        self.etag = etag
        self.fetchedAt = fetchedAt
        self.failedAt = failedAt
        self.backoffUntil = backoffUntil
        self.standardRates = standardRates
        self.codexFastRates = codexFastRates
        self.claudeFastRates = claudeFastRates
        self.modelsDevCatalog = modelsDevCatalog
    }
}

/// `pricing-catalog.json` 的持久化结构。
nonisolated struct PricingCatalogCachePayload: Sendable, Codable {
    /// version 管结构兼容性；内容是否可信由各源自身的 etag/fetchedAt 判断，不需要额外指纹。
    static let currentVersion = 2

    var version: Int = PricingCatalogCachePayload.currentVersion
    var liteLLM: PricingSourceState = .init()
    var modelsDev: PricingSourceState = .init()
    /// 缺价触发刷新的持久化冷却，key 为 `app|speed|normalizedModel`。
    var missingRefreshAttempts: [String: Date] = [:]
}

/// 解码远端 JSON 失败或结果为空时抛出，触发调用方「不覆盖旧缓存」的保护逻辑。
nonisolated enum PricingCatalogError: Error {
    case notAnObject
    case emptyFeed
}
