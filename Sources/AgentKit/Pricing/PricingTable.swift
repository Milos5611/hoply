import Foundation

public struct ModelPrice: Codable, Sendable, Equatable {
    public struct LongContext: Codable, Sendable, Equatable {
        public var above: Int
        public var input: Double
        public var output: Double
        public var cacheRead: Double?
        public var cacheWrite5m: Double?
        public var cacheWrite1h: Double?

        public init(above: Int, input: Double, output: Double, cacheRead: Double? = nil,
                    cacheWrite5m: Double? = nil, cacheWrite1h: Double? = nil) {
            self.above = above
            self.input = input
            self.output = output
            self.cacheRead = cacheRead
            self.cacheWrite5m = cacheWrite5m
            self.cacheWrite1h = cacheWrite1h
        }
    }

    public struct Fast: Codable, Sendable, Equatable {
        public var input: Double
        public var output: Double

        public init(input: Double, output: Double) {
            self.input = input
            self.output = output
        }
    }

    public struct Earlier: Codable, Sendable, Equatable {
        public let until: Date
        public let price: ModelPrice

        private enum CodingKeys: String, CodingKey { case until }

        public init(until: Date, price: ModelPrice) {
            self.until = RemoteHistoryCalendar.start(of: RemoteHistoryCalendar.day(of: until))
            var own = price
            own.earlier = nil
            self.price = own
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard let day = RemoteHistoryCalendar.day(named: try container.decode(String.self, forKey: .until)) else {
                throw DecodingError.dataCorruptedError(forKey: .until, in: container, debugDescription: "until")
            }
            self.init(until: RemoteHistoryCalendar.start(of: day), price: try ModelPrice(from: decoder))
        }

        public func encode(to encoder: any Encoder) throws {
            try price.encode(to: encoder)
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(RemoteHistoryCalendar.name(of: RemoteHistoryCalendar.day(of: until)), forKey: .until)
        }
    }

    public struct Rates: Sendable, Equatable {
        public var input: Double
        public var output: Double
        public var cacheRead: Double
        public var cacheWrite5m: Double
        public var cacheWrite1h: Double

        public func cost(_ tokens: TokenCounts) -> Double {
            (Double(tokens.input) * input + Double(tokens.output) * output + Double(tokens.cacheRead) * cacheRead
                + Double(tokens.cacheWrite5m) * cacheWrite5m + Double(tokens.cacheWrite1h) * cacheWrite1h) / 1_000_000
        }

        func scaled(toInput newInput: Double, output newOutput: Double) -> Rates {
            let factor = input > 0 ? newInput / input : 1
            return Rates(input: newInput, output: newOutput, cacheRead: cacheRead * factor,
                         cacheWrite5m: cacheWrite5m * factor, cacheWrite1h: cacheWrite1h * factor)
        }
    }

    public var input: Double
    public var output: Double
    public var cacheRead: Double?
    public var cacheWrite5m: Double?
    public var cacheWrite1h: Double?
    public var longContext: LongContext?
    public var fast: Fast?
    // Nil (left out of the JSON) without earlier prices, so the table's revision stays what it was.
    public private(set) var earlier: [Earlier]?

    public init(input: Double, output: Double, cacheRead: Double? = nil, cacheWrite5m: Double? = nil,
                cacheWrite1h: Double? = nil, longContext: LongContext? = nil, fast: Fast? = nil,
                earlier: [Earlier] = []) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite5m = cacheWrite5m
        self.cacheWrite1h = cacheWrite1h
        self.longContext = longContext
        self.fast = fast
        self.earlier = earlier.isEmpty ? nil : earlier.sorted { $0.until < $1.until }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let earlier = (try? container.decode([LenientElement<Earlier>].self, forKey: .earlier))?.compactMap(\.value)
        self.init(input: try container.decode(Double.self, forKey: .input),
                  output: try container.decode(Double.self, forKey: .output),
                  cacheRead: try container.decodeIfPresent(Double.self, forKey: .cacheRead),
                  cacheWrite5m: try container.decodeIfPresent(Double.self, forKey: .cacheWrite5m),
                  cacheWrite1h: try container.decodeIfPresent(Double.self, forKey: .cacheWrite1h),
                  longContext: try container.decodeIfPresent(LongContext.self, forKey: .longContext),
                  fast: try container.decodeIfPresent(Fast.self, forKey: .fast),
                  earlier: earlier ?? [])
    }

    public func price(at date: Date) -> ModelPrice {
        earlier?.first { date < $0.until }?.price ?? self
    }

    public var standardRates: Rates {
        Rates(input: input, output: output, cacheRead: cacheRead ?? input * 0.1,
              cacheWrite5m: cacheWrite5m ?? input * 1.25, cacheWrite1h: cacheWrite1h ?? input * 2)
    }

    public func rates(promptTokens: Int, fast isFast: Bool) -> Rates? {
        let standard = standardRates
        if isFast {
            guard let fast else { return nil }
            return standard.scaled(toInput: fast.input, output: fast.output)
        }
        guard let tier = longContext, promptTokens > tier.above else { return standard }
        let scaled = standard.scaled(toInput: tier.input, output: tier.output)
        return Rates(input: tier.input, output: tier.output, cacheRead: tier.cacheRead ?? scaled.cacheRead,
                     cacheWrite5m: tier.cacheWrite5m ?? scaled.cacheWrite5m,
                     cacheWrite1h: tier.cacheWrite1h ?? scaled.cacheWrite1h)
    }
}

public struct CustomModelPrice: Codable, Sendable, Equatable {
    public var input: Double
    public var output: Double

    public init(input: Double, output: Double) {
        self.input = input
        self.output = output
    }

    public var isValid: Bool {
        input.isFinite && output.isFinite && input > 0 && output > 0
    }

    var modelPrice: ModelPrice {
        ModelPrice(input: input, output: output, fast: ModelPrice.Fast(input: input, output: output))
    }
}

public struct PricedUsage: Sendable, Equatable {
    public var costUSD: Double?
    public var apiEquivUSD: Double?
    public var isLocal: Bool

    public init(costUSD: Double?, apiEquivUSD: Double?, isLocal: Bool) {
        self.costUSD = costUSD
        self.apiEquivUSD = apiEquivUSD
        self.isLocal = isLocal
    }
}

public struct PricingTable: Sendable, Equatable {
    public struct Document: Codable, Sendable, Equatable {
        public var models: [String: ModelPrice]
        public var webSearchPerThousand: Double?

        public init(models: [String: ModelPrice], webSearchPerThousand: Double? = nil) {
            self.models = models
            self.webSearchPerThousand = webSearchPerThousand
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: AnyKey.self)
            webSearchPerThousand = AnyKey(stringValue: "webSearchPerThousand")
                .flatMap { try? container.decodeIfPresent(Double.self, forKey: $0) }
            guard let key = AnyKey(stringValue: "models"),
                  let entries = try? container.nestedContainer(keyedBy: AnyKey.self, forKey: key) else {
                models = [:]
                return
            }
            var models: [String: ModelPrice] = [:]
            for entry in entries.allKeys {
                if let price = try? entries.decode(ModelPrice.self, forKey: entry) {
                    models[entry.stringValue.lowercased()] = price
                }
            }
            self.models = models
        }

        public static func decode(_ data: Data) throws -> Document {
            try JSONDecoder().decode(Document.self, from: data)
        }
    }

    public static let defaultLocalModelPatterns = ["qwen"]
    public static let defaultReferenceModel = "claude-sonnet-5-5"

    public let models: [String: ModelPrice]
    public let webSearchPerThousand: Double
    public let localModelPatterns: [String]
    public let referenceModel: String
    public let aliases: [String: String]
    public let customPrices: [String: CustomModelPrice]
    public let revision: String
    private let customModels: [String: ModelPrice]

    public init(models: [String: ModelPrice], webSearchPerThousand: Double = 10,
                localModelPatterns: [String] = PricingTable.defaultLocalModelPatterns,
                referenceModel: String = PricingTable.defaultReferenceModel, aliases: [String: String] = [:],
                customPrices: [String: CustomModelPrice] = [:]) {
        var lowered: [String: ModelPrice] = [:]
        for (key, value) in models { lowered[key.lowercased()] = value }
        self.models = lowered
        self.webSearchPerThousand = webSearchPerThousand
        self.localModelPatterns = localModelPatterns
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
        self.referenceModel = referenceModel.trimmingCharacters(in: .whitespaces).lowercased()
        var cleaned: [String: String] = [:]
        for (model, target) in aliases {
            let from = model.trimmingCharacters(in: .whitespaces).lowercased()
            let to = target.trimmingCharacters(in: .whitespaces).lowercased()
            if !from.isEmpty, !to.isEmpty, from != to { cleaned[from] = to }
        }
        self.aliases = cleaned
        var custom: [String: CustomModelPrice] = [:]
        for (model, price) in customPrices where price.isValid {
            let id = model.trimmingCharacters(in: .whitespaces).lowercased()
            if !id.isEmpty { custom[id] = price }
        }
        self.customPrices = custom
        customModels = custom.mapValues(\.modelPrice)
        revision = Self.hash(Document(models: lowered, webSearchPerThousand: webSearchPerThousand),
                             patterns: self.localModelPatterns, reference: self.referenceModel, aliases: cleaned,
                             customPrices: custom)
    }

    public var pricedModelIDs: [String] { models.keys.sorted() }

    public static func bundled(overrides: Document? = nil,
                               localModelPatterns: [String] = defaultLocalModelPatterns,
                               referenceModel: String = defaultReferenceModel,
                               aliases: [String: String] = [:],
                               customPrices: [String: CustomModelPrice] = [:]) -> PricingTable {
        let bundled = BundledPricing.document
        var models = bundled.models
        for (key, value) in overrides?.models ?? [:] { models[key] = value }
        return PricingTable(models: models,
                            webSearchPerThousand: overrides?.webSearchPerThousand ?? bundled.webSearchPerThousand ?? 10,
                            localModelPatterns: localModelPatterns, referenceModel: referenceModel, aliases: aliases,
                            customPrices: customPrices)
    }

    public func isLocal(_ model: String?) -> Bool {
        Self.localPattern(matching: model, in: localModelPatterns) != nil
    }

    public static let exactPatternPrefix = "="

    public static func exactLocalPattern(for model: String) -> String {
        exactPatternPrefix + model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func localPattern(matching model: String?, in patterns: [String]) -> String? {
        guard let model = model?.lowercased() else { return nil }
        return patterns.first { pattern in
            // "=id" names one model exactly; anything else is a substring, as it always was.
            if pattern.hasPrefix(exactPatternPrefix), pattern.count > 1 { return model == pattern.dropFirst().lowercased() }
            return model.contains(pattern)
        }
    }

    public static func treatingAsLocal(_ model: String, _ local: Bool, patterns: [String]) -> [String] {
        let exact = exactLocalPattern(for: model)
        if local {
            return localPattern(matching: model, in: patterns) == nil ? patterns + [exact] : patterns
        }
        return patterns.filter { $0.lowercased() != exact }
    }

    // The table wins, then an alias that resolves to a table model, and a typed price only when neither has the model.
    public func match(_ model: String) -> (id: String, price: ModelPrice)? {
        let lowered = model.lowercased()
        if let hit = direct(lowered, in: models) { return hit }
        if let target = aliases[lowered] ?? aliases[Self.normalize(lowered)], let hit = direct(target, in: models) {
            return hit
        }
        return direct(lowered, in: customModels)
    }

    public func hasPrice(for model: String) -> Bool {
        match(model.trimmingCharacters(in: .whitespaces)) != nil
    }

    public var priceAliasesInTable: Set<String> {
        Set(aliases.keys.filter { direct($0, in: models) != nil })
    }

    public var customPricesInTable: Set<String> {
        Set(customPrices.keys.filter { direct($0, in: models) != nil })
    }

    public var referenceModelHasPrice: Bool { hasPrice(for: referenceModel) }

    private func direct(_ lowered: String, in models: [String: ModelPrice]) -> (id: String, price: ModelPrice)? {
        if let price = models[lowered] { return (lowered, price) }
        let normalized = Self.normalize(lowered)
        if let price = models[normalized] { return (normalized, price) }
        var best: (id: String, price: ModelPrice)?
        for (id, price) in models where normalized.hasPrefix(id + "-") {
            let next = normalized[normalized.index(normalized.startIndex, offsetBy: id.count + 1)...].first
            guard let next, !next.isNumber else { continue }
            if id.count > (best?.id.count ?? 0) { best = (id, price) }
        }
        return best
    }

    public var contextThresholds: [Int] {
        Set(models.values.flatMap { [$0] + ($0.earlier?.map(\.price) ?? []) }.compactMap { $0.longContext?.above })
            .sorted()
    }

    // `promptTokens` prices a sum of several calls at the tier of one of them: the tier is decided per call.
    public func price(model: String?, tokens: TokenCounts, speed: String?, at date: Date,
                      promptTokens: Int? = nil) -> PricedUsage {
        let isFast = speed?.lowercased() == "fast"
        let prompt = promptTokens ?? tokens.promptTokens
        if isLocal(model) {
            let reference = match(referenceModel)
                .flatMap { $0.price.price(at: date).rates(promptTokens: prompt, fast: false) }
            return PricedUsage(costUSD: 0, apiEquivUSD: reference?.cost(tokens), isLocal: true)
        }
        guard let model,
              let rates = match(model)?.price.price(at: date).rates(promptTokens: prompt, fast: isFast) else {
            return PricedUsage(costUSD: nil, apiEquivUSD: nil, isLocal: false)
        }
        let cost = rates.cost(tokens)
        return PricedUsage(costUSD: cost, apiEquivUSD: cost, isLocal: false)
    }

    static func normalize(_ model: String) -> String {
        var id = model
        if let range = id.range(of: "anthropic.") { id = String(id[range.upperBound...]) }
        if id.hasSuffix("[1m]") { id.removeLast(4) }
        if let at = id.firstIndex(of: "@") { id = String(id[..<at]) }
        if let range = id.range(of: #"-v\d+(:\d+)?$"#, options: .regularExpression) { id.removeSubrange(range) }
        if let range = id.range(of: #"-\d{8}$"#, options: .regularExpression) { id.removeSubrange(range) }
        // Copilot spells Claude versions with dots (`claude-haiku-4.5`).
        if id.hasPrefix("claude-") { id = id.replacingOccurrences(of: ".", with: "-") }
        return id
    }

    private static func hash(_ document: Document, patterns: [String], reference: String,
                             aliases: [String: String], customPrices: [String: CustomModelPrice]) -> String {
        struct Canonical: Encodable {
            var document: Document
            var localModelPatterns: [String]
            var referenceModel: String
            // Nil (left out of the JSON) without aliases, so adding the field re-priced nobody's ledger.
            var aliases: [String: String]?
            var customPrices: [String: CustomModelPrice]?
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(Canonical(document: document, localModelPatterns: patterns.sorted(),
                                                  referenceModel: reference,
                                                  aliases: aliases.isEmpty ? nil : aliases,
                                                  customPrices: customPrices.isEmpty ? nil : customPrices))) ?? Data()
        return FNV1a.hex64(data)
    }
}

struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }

    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}
