import Foundation

/// 解析 models.dev 的 `catalog.json`（与 `api.json` 同结构：`{providerId: {models: {modelId: {...}}}}`，
/// 顶层另带 `models` 规范模型元数据）。
///
/// 计价部分：同一 modelId 会在几十个转售商 provider 下重复出现且价格未必相同
/// （如某些 Claude 型号在 venice/azure/aihubmix 等渠道都有条目），必须限定只取官方 provider，
/// 不能随便取第一个匹配。展示目录部分：按规范模型聚合全部活跃 provider 报价，供 Models.dev 页使用。
/// 用 `JSONSerialization` 而非 `Decodable`，单条脏数据跳过即可，不拖垮整个 feed。
nonisolated enum ModelsDevPricingDecoder {
    /// 同名模型跨官方 provider 出现时，保持这个显式优先级；不要使用 Set 遍历顺序。
    nonisolated private static let allowedProviders = ["anthropic", "openai", "deepseek"]

    nonisolated private struct Candidate {
        let key: String
        let providerPriority: Int
        let price: ModelPrice
    }

    /// - Returns: Standard / Fast 两套归一化价格（models.dev 原生单位为 USD / 百万 token）与规范的 Models.dev 目录。
    /// - Throws: `PricingCatalogError.notAnObject` 顶层不是 JSON 对象；
    ///           `PricingCatalogError.emptyFeed` 解析后一条可用条目都没有。
    nonisolated static func decode(_ data: Data) throws -> DecodedPricingRates {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PricingCatalogError.notAnObject
        }

        // catalog.json 把 provider 放在顶层 `providers` 下（另有顶层 `models` 规范模型元数据）；
        // api.json 的 provider 直接在顶层，测试与旧格式两者都接受。
        let providersRoot = (root["providers"] as? [String: Any]) ?? root
        var standardCandidates: [Candidate] = []
        var codexFastCandidates: [Candidate] = []
        var claudeFastCandidates: [Candidate] = []
        for (providerPriority, providerId) in allowedProviders.enumerated() {
            guard let providerEntry = providersRoot[providerId] as? [String: Any],
                  let models = providerEntry["models"] as? [String: Any]
            else { continue }
            for (modelId, value) in models {
                guard let entry = value as? [String: Any] else { continue }
                if let cost = entry["cost"] as? [String: Any],
                   let price = parseRates(cost) {
                    standardCandidates.append(.init(
                        key: modelId,
                        providerPriority: providerPriority,
                        price: price
                    ))
                }
                if let experimental = entry["experimental"] as? [String: Any],
                   let modes = experimental["modes"] as? [String: Any],
                   let fast = modes["fast"] as? [String: Any],
                   let cost = fast["cost"] as? [String: Any],
                   let price = parseRates(cost) {
                    let candidate = Candidate(
                        key: modelId,
                        providerPriority: providerPriority,
                        price: price
                    )
                    switch providerId {
                    case "openai": codexFastCandidates.append(candidate)
                    case "anthropic": claudeFastCandidates.append(candidate)
                    default: break
                    }
                }
            }
        }

        let standard = resolve(standardCandidates)
        let codexFast = resolve(codexFastCandidates)
        let claudeFast = resolve(claudeFastCandidates)
        guard !standard.isEmpty else { throw PricingCatalogError.emptyFeed }
        return DecodedPricingRates(
            standard: standard,
            codexFast: codexFast,
            claudeFast: claudeFast,
            modelsDevCatalog: parseCatalog(providersRoot: providersRoot, canonicalRoot: root["models"] as? [String: Any] ?? [:])
        )
    }

    /// 从同一份 `catalog.json`（与 `api.json` 同结构 + 顶层 `models` 规范模型元数据）里
    /// 切出 Models.dev 目录：按规范模型聚合活跃 provider 报价。
    ///
    /// 规范模型 ID 的解析顺序与 models.dev 网站一致：条目 `canonical_model_id` →
    /// 裸 model ID → `providerID/modelID`；解析不到顶层规范模型的零散条目（多为转售商
    /// 自定义别名）不列出。`status` 为 `deprecated` / `alpha` 的 provider 条目不进活跃报价。
    /// 顶层 `models` 的规范模型即使当前没有活跃报价也保留一行，参考价为 `nil`。
    nonisolated private struct ProviderPayload {
        let name: String
        let models: [(id: String, entry: [String: Any])]
    }

    nonisolated private static func parseCatalog(
        providersRoot: [String: Any],
        canonicalRoot: [String: Any]
    ) -> [ModelsDevCanonicalModel] {
        guard !canonicalRoot.isEmpty else { return [] }
        // providerID → (name, [(modelID, entry)])。
        var providers: [String: ProviderPayload] = [:]
        for (providerID, value) in providersRoot where providerID != "models" {
            guard let providerEntry = value as? [String: Any],
                  let models = providerEntry["models"] as? [String: Any]
            else { continue }
            let entries = models.compactMap { modelID, modelValue -> (id: String, entry: [String: Any])? in
                guard let entry = modelValue as? [String: Any] else { return nil }
                return (modelID, entry)
            }
            let name = nonEmpty(providerEntry["name"] as? String) ?? providerID
            providers[providerID] = ProviderPayload(name: name, models: entries)
        }

        var offersByCanonical: [String: [(providerID: String, modelID: String, entry: [String: Any])]] = [:]
        for (providerID, payload) in providers {
            for (modelID, entry) in payload.models {
                let status = (entry["status"] as? String) ?? ""
                if status == "deprecated" || status == "alpha" { continue }
                guard let canonicalID = resolvedCanonicalID(
                    providerID: providerID,
                    modelID: modelID,
                    entry: entry,
                    canonicalRoot: canonicalRoot
                ) else { continue }
                offersByCanonical[canonicalID, default: []].append((providerID, modelID, entry))
            }
        }

        var models: [ModelsDevCanonicalModel] = []
        models.reserveCapacity(canonicalRoot.count)
        for (canonicalID, value) in canonicalRoot {
            guard let metadata = value as? [String: Any] else { continue }
            let offers = offersByCanonical[canonicalID] ?? []
            models.append(makeCanonicalModel(id: canonicalID, metadata: metadata, offers: offers, providers: providers))
        }
        return models.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            if order != .orderedSame { return order == .orderedAscending }
            return $0.id < $1.id
        }
    }

    /// 规范模型解析：`canonical_model_id` → 裸 model ID → `provider/model`；
    /// 都不命中返回 nil（不列为规范模型，与 models.dev 网站一致）。
    nonisolated private static func resolvedCanonicalID(
        providerID: String,
        modelID: String,
        entry: [String: Any],
        canonicalRoot: [String: Any]
    ) -> String? {
        if let declared = nonEmpty(entry["canonical_model_id"] as? String), canonicalRoot[declared] != nil {
            return declared
        }
        if canonicalRoot[modelID] != nil { return modelID }
        let scoped = "\(providerID)/\(modelID)"
        if canonicalRoot[scoped] != nil { return scoped }
        return nil
    }

    nonisolated private static func makeCanonicalModel(
        id: String,
        metadata: [String: Any],
        offers: [(providerID: String, modelID: String, entry: [String: Any])],
        providers: [String: ProviderPayload]
    ) -> ModelsDevCanonicalModel {
        let labID = id.split(separator: "/").first.map(String.init) ?? id
        let labName = labDisplayName(labID, providers: providers)
        let parsedOffers = parseOffers(offers: offers, providers: providers, labID: labID)
        let reference = preferredOffer(parsedOffers, labID: labID)
        let limit = metadata["limit"] as? [String: Any]
        let modalities = metadata["modalities"] as? [String: Any]
        let outputs = modalities?["output"] as? [String] ?? []
        let declaredType = metadata["type"] as? String
        return ModelsDevCanonicalModel(
            id: id,
            name: nonEmpty(metadata["name"] as? String) ?? id.split(separator: "/").last.map(String.init) ?? id,
            labID: labID,
            labName: labName,
            type: normalizedType(declared: declaredType, outputs: outputs),
            inputPrice: reference?.inputPrice,
            outputPrice: reference?.outputPrice,
            cacheReadPrice: reference?.cacheReadPrice,
            cacheWritePrice: reference?.cacheWritePrice,
            referenceProviderID: reference?.providerID,
            referenceProviderName: reference?.providerName,
            referenceModelID: reference?.modelID,
            providerCount: Set(parsedOffers.map(\.providerID)).count,
            contextLimit: integer(limit?["context"]),
            outputLimit: integer(limit?["output"]),
            family: nonEmpty(metadata["family"] as? String),
            knowledge: nonEmpty(metadata["knowledge"] as? String),
            releaseDate: nonEmpty(metadata["release_date"] as? String),
            lastUpdated: nonEmpty(metadata["last_updated"] as? String),
            description: nonEmpty(metadata["description"] as? String),
            openWeights: boolValue(metadata["open_weights"]),
            offers: parsedOffers
        )
    }

    /// 解析并去重活跃报价（同一 provider 同 modelID 且价格字段全同时只留一条），
    /// 标记参考报价并按「参考报价优先 → 完整报价按 Chat 混合价升序 → 名称」排序。
    ///
    /// 参考报价规则：实验室自有 provider 的完整报价里取最低 Chat 混合价；
    /// 没有自有报价时取全部完整报价里最低的付费报价（input/output 任一 > 0）；
    /// 再没有就用免费或其余完整报价；全部不完整时参考价为 nil。
    nonisolated private static func parseOffers(
        offers: [(providerID: String, modelID: String, entry: [String: Any])],
        providers: [String: ProviderPayload],
        labID: String
    ) -> [ModelsDevOffer] {
        var result: [ModelsDevOffer] = []
        var seen = Set<String>()
        for offer in offers {
            let cost = offer.entry["cost"] as? [String: Any]
            let input = number(cost?["input"])
            let output = number(cost?["output"])
            let read = number(cost?["cache_read"])
            let write = number(cost?["cache_write"])
            let key = "\(offer.providerID)|\(offer.modelID)|\(input ?? -1)|\(output ?? -1)|\(read ?? -1)|\(write ?? -1)"
            guard seen.insert(key).inserted else { continue }
            let providerName = providers[offer.providerID]?.name ?? offer.providerID
            result.append(ModelsDevOffer(
                providerID: offer.providerID,
                providerName: providerName,
                modelID: offer.modelID,
                isPreferred: false,
                inputPrice: input,
                outputPrice: output,
                cacheReadPrice: read,
                cacheWritePrice: write
            ))
        }
        if let preferred = preferredOffer(result, labID: labID),
           let index = result.firstIndex(where: { sameOffer($0, preferred) }) {
            result[index].isPreferred = true
        }
        return result.sorted { lhs, rhs in
            if lhs.isPreferred != rhs.isPreferred { return lhs.isPreferred }
            let left = blendedOfferPrice(lhs)
            let right = blendedOfferPrice(rhs)
            switch (left, right) {
            case let (l?, r?):
                if l != r { return l < r }
            case (nil, _?):
                return false
            case (_?, nil):
                return true
            case (nil, nil):
                break
            }
            let byName = lhs.providerName.localizedStandardCompare(rhs.providerName)
            if byName != .orderedSame { return byName == .orderedAscending }
            if lhs.modelID != rhs.modelID { return lhs.modelID < rhs.modelID }
            return lhs.providerID < rhs.providerID
        }
    }

    nonisolated private static func sameOffer(_ lhs: ModelsDevOffer, _ rhs: ModelsDevOffer) -> Bool {
        lhs.providerID == rhs.providerID
            && lhs.modelID == rhs.modelID
            && lhs.inputPrice == rhs.inputPrice
            && lhs.outputPrice == rhs.outputPrice
            && lhs.cacheReadPrice == rhs.cacheReadPrice
            && lhs.cacheWritePrice == rhs.cacheWritePrice
    }

    nonisolated private static func blendedOfferPrice(_ offer: ModelsDevOffer) -> Double? {
        guard let input = offer.inputPrice, let output = offer.outputPrice else { return nil }
        return input * CatalogSort.blendedInputShare + output * CatalogSort.blendedOutputShare
    }

    nonisolated private static func preferredOffer(_ offers: [ModelsDevOffer], labID: String) -> ModelsDevOffer? {
        let complete = offers.filter { $0.inputPrice != nil && $0.outputPrice != nil }
        func isBetter(_ lhs: ModelsDevOffer, _ rhs: ModelsDevOffer) -> Bool {
            let l = blendedOfferPrice(lhs) ?? 0
            let r = blendedOfferPrice(rhs) ?? 0
            if l != r { return l < r }
            if lhs.providerID != rhs.providerID { return lhs.providerID < rhs.providerID }
            return lhs.modelID < rhs.modelID
        }
        let home = complete.filter { $0.providerID == labID }
        if let best = home.min(by: isBetter) { return best }
        let paid = complete.filter { ($0.inputPrice ?? 0) > 0 || ($0.outputPrice ?? 0) > 0 }
        if let best = paid.min(by: isBetter) { return best }
        if let best = complete.min(by: isBetter) { return best }
        return nil
    }

    /// 实验室显示名：优先同名 provider 的 name，其次内置表，最后原样 id。
    nonisolated private static func labDisplayName(_ labID: String, providers: [String: ProviderPayload]) -> String {
        if let name = providers[labID]?.name { return name }
        return ModelsDevLabNames.displayName(labID)
    }

    /// 规范模型类型：显式 `type` 沿用（`image` / `embedding` / `speech` / `video` / `decision` 等）；
    /// 缺失且有文本输出视为 `chat`，否则 `other`。
    nonisolated private static func normalizedType(declared: String?, outputs: [String]) -> String {
        if let declared, !declared.isEmpty { return declared }
        return outputs.contains("text") ? "chat" : "other"
    }

    nonisolated private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    nonisolated private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }

    nonisolated private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, number.doubleValue.isFinite, number.doubleValue > 0 else {
            return nil
        }
        return number.intValue
    }

    nonisolated private static func boolValue(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func resolve(_ candidates: [Candidate]) -> [String: ModelPrice] {
        let orderedCandidates = candidates.sorted {
            $0.key == $1.key ? $0.providerPriority < $1.providerPriority : $0.key < $1.key
        }
        var result: [String: ModelPrice] = [:]
        // 裸名（normalize 后等于自身）优先写入。
        for candidate in orderedCandidates where Pricing.normalize(model: candidate.key) == candidate.key {
            guard result[candidate.key] == nil else { continue }
            result[candidate.key] = candidate.price
        }
        // 日期后缀等变体只在裸名缺失时兜底填坑，避免多个快照互相覆盖出不确定的价格。
        for candidate in orderedCandidates {
            let normalized = Pricing.normalize(model: candidate.key)
            guard result[normalized] == nil else { continue }
            result[normalized] = candidate.price
        }

        return result
    }

    /// `input`/`output` 必须同时存在才纳入；`cache_read`/`cache_write` 缺失按 0（不猜价格）。
    nonisolated private static func parseRates(_ cost: [String: Any]) -> ModelPrice? {
        guard let input = decimal(cost["input"]), let output = decimal(cost["output"]) else { return nil }
        let cacheRead = decimal(cost["cache_read"]) ?? 0
        let cacheCreation = decimal(cost["cache_write"]) ?? 0
        return ModelPrice(input: input, output: output, cacheRead: cacheRead, cacheCreation: cacheCreation)
    }

    nonisolated private static func decimal(_ value: Any?) -> Decimal? {
        guard let number = value as? NSNumber else { return nil }
        return Decimal(number.doubleValue)
    }
}

/// models.dev 的 labID → 展示名内置表（取自 models.dev 站点 2026-12-20 的 labs 索引）；
/// 同名 provider 存在时优先用 provider 的 `name`，不在表里的 lab 原样显示 id。
nonisolated enum ModelsDevLabNames {
    private static let names: [String: String] = [
        "abacusai": "Abacus.AI",
        "affine": "Affine",
        "ai21": "Ai21",
        "aion-labs": "Aion Labs",
        "aisingapore": "AI Singapore",
        "aleph-alpha": "Aleph Alpha",
        "alibaba": "Alibaba",
        "allenai": "Allenai",
        "amazon": "Amazon",
        "anthracite-org": "Anthracite",
        "anthropic": "Anthropic",
        "apodex": "Apodex",
        "arcee-ai": "Arcee AI",
        "ath-maas": "ATH-MaaS",
        "baai": "BAAI",
        "baichuan": "Baichuan",
        "baidu": "Baidu",
        "black-forest-labs": "Black Forest Labs",
        "bytedance-seed": "ByteDance Seed",
        "canopylabs": "Canopy Labs",
        "cloudflare": "Cloudflare",
        "cognitivecomputations": "Cognitive Computations",
        "cohere": "Cohere",
        "deepreinforce": "DeepReinforce",
        "deepseek": "DeepSeek",
        "elorian-labs": "Elorian",
        "essentialai": "Essential AI",
        "fireworks": "Fireworks AI",
        "gnani": "Gnani AI",
        "google": "Google",
        "gryphe": "Gryphe",
        "huawei": "Huawei",
        "ibm": "IBM",
        "inception": "Inception",
        "inclusionai": "inclusionAI",
        "inference-net": "Inference.net",
        "levanto": "Levanto Labs",
        "lightonai": "LightOn",
        "liquid": "Liquid AI",
        "literal-labs": "Literal Labs",
        "magicpath": "MagicPath",
        "mancer": "Mancer",
        "meituan": "Meituan",
        "meragpt": "meraGPT",
        "meta": "Meta",
        "microsoft": "Microsoft",
        "mindlab": "Mind Lab",
        "minimax": "MiniMax",
        "mistral": "Mistral AI",
        "mixedbread": "Mixedbread",
        "moondream": "Moondream",
        "moonshotai": "Moonshot AI",
        "morph": "Morph",
        "motif-technologies": "Motif Technologies",
        "nace-ai": "Nace.AI",
        "nex-agi": "Nex AGI",
        "nousresearch": "Nous Research",
        "nvidia": "NVIDIA",
        "openai": "OpenAI",
        "openbmb": "OpenBMB",
        "opendatalab": "Opendatalab",
        "ovh": "OVHcloud",
        "paddlepaddle": "PaddlePaddle",
        "paperinstruments": "Paper Instruments",
        "particle-ai": "Particle Ai",
        "perceptron": "Perceptron",
        "perplexity": "Perplexity",
        "phocinae": "Phocinae",
        "pipecat-ai": "Pipecat",
        "poolside": "Poolside",
        "prism-ml": "PrismML",
        "quiverai": "QuiverAI",
        "radixark": "RadixArk",
        "recursive": "Recursive",
        "reflection": "Reflection",
        "rekaai": "Reka",
        "relace": "Relace",
        "respan": "Respan",
        "ricursiveai": "Ricursive Intelligence",
        "sakana": "Sakana AI",
        "sao10k": "Sao10K",
        "sarvam": "Sarvam AI",
        "sdaia": "SDAIA",
        "sensenova": "SenseNova (China)",
        "stepfun": "StepFun",
        "subquadratic": "Subquadratic",
        "substrate-ai": "Substrate AI",
        "swiss-ai": "Swiss AI Initiative",
        "tencent": "Tencent",
        "tether": "Tether",
        "thedrummer": "TheDrummer",
        "thinkingmachines": "Thinking Machines Lab",
        "tngtech": "TNG Technology Consulting",
        "trendyol": "Trendyol",
        "typesafe": "TypeSafe",
        "unbiased": "UnbiasedAI",
        "undi95": "Undi95",
        "upstage": "Upstage",
        "vispark": "Vispark",
        "vivgrid": "Vivgrid",
        "writer": "Writer",
        "xai": "SpaceXSI",
        "xiaomi": "Xiaomi",
        "zhipuai": "Zhipu AI",
    ]

    nonisolated static func displayName(_ labID: String) -> String {
        names[labID.lowercased()] ?? labID
    }
}
