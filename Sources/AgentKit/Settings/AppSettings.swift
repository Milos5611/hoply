import Foundation

public struct AppSettings: Codable, Equatable, Sendable {
    public var port = 4318
    public var modelServers: [ModelServer] = []
    public var claudeLimitsEnabled = false
    public var notificationsEnabled = true
    public var localModelPatterns = PricingTable.defaultLocalModelPatterns
    public var referenceModel = PricingTable.defaultReferenceModel
    public var claudeConfigDir = ""
    public var copilotHome = ""
    public var codexHome = ""
    public var geminiHome = ""
    public var quietHoursEnabled = false
    public var quietHoursStart = 22 * 60
    public var quietHoursEnd = 8 * 60
    public var mutedProjectRoots: [String] = []
    public var limitAlertsEnabled = true
    public var localModelAlertsEnabled = true
    public var copilotMonthlyAllowance = 300
    public var copilotUSDPerPremiumRequest = 0.04
    public var priceAliases: [String: String] = [:]
    public var customPrices: [String: CustomModelPrice] = [:]
    public var paletteEnabled = true
    public var paletteHotKey = HotKeyCombo.optionSpace
    public var approveFromHoply = false
    public var awayMode = false
    public var iCloudLink = false
    public var iPhoneLaunch = false
    public var iPhoneConversations = true
    public var iCloudHistory = true
    public var turnNotificationDelay: Double = 10
    public var budgets: [Budget] = []
    public var providerAccounts: [ProviderAccount] = []

    public static let turnNotificationDelays: [Double] = [0, 10, 30, 60, 120]

    public init() {}

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AppSettings()
        port = container.lenient(Int.self, .port) ?? defaults.port
        if let servers = container.lenient([LenientElement<ModelServer>].self, .modelServers) {
            var seen: Set<String> = []
            modelServers = servers.compactMap(\.value).filter { seen.insert($0.id).inserted }
        } else {
            // Settings saved before several servers existed: the one server keeps a fixed id, so its
            // un-keyed `model.*` sample series stay attached to it.
            let legacy = try? decoder.container(keyedBy: LegacyKeys.self)
            let url = legacy?.lenient(String.self, .vllmBaseURL) ?? ""
            let name = legacy?.lenient(String.self, .vllmName) ?? ""
            if !url.isEmpty || !name.isEmpty {
                modelServers = [ModelServer(id: ModelServer.legacyID, name: name, baseURL: url)]
            }
        }
        claudeLimitsEnabled = container.lenient(Bool.self, .claudeLimitsEnabled) ?? defaults.claudeLimitsEnabled
        notificationsEnabled = container.lenient(Bool.self, .notificationsEnabled) ?? defaults.notificationsEnabled
        localModelPatterns = container.lenient([String].self, .localModelPatterns) ?? defaults.localModelPatterns
        referenceModel = container.lenient(String.self, .referenceModel) ?? defaults.referenceModel
        claudeConfigDir = container.lenient(String.self, .claudeConfigDir) ?? defaults.claudeConfigDir
        copilotHome = container.lenient(String.self, .copilotHome) ?? defaults.copilotHome
        codexHome = container.lenient(String.self, .codexHome) ?? defaults.codexHome
        geminiHome = container.lenient(String.self, .geminiHome) ?? defaults.geminiHome
        quietHoursEnabled = container.lenient(Bool.self, .quietHoursEnabled) ?? defaults.quietHoursEnabled
        quietHoursStart = container.lenient(Int.self, .quietHoursStart) ?? defaults.quietHoursStart
        quietHoursEnd = container.lenient(Int.self, .quietHoursEnd) ?? defaults.quietHoursEnd
        mutedProjectRoots = container.lenient([String].self, .mutedProjectRoots) ?? defaults.mutedProjectRoots
        limitAlertsEnabled = container.lenient(Bool.self, .limitAlertsEnabled) ?? defaults.limitAlertsEnabled
        localModelAlertsEnabled = container.lenient(Bool.self, .localModelAlertsEnabled) ?? defaults.localModelAlertsEnabled
        copilotMonthlyAllowance = container.lenient(Int.self, .copilotMonthlyAllowance) ?? defaults.copilotMonthlyAllowance
        copilotUSDPerPremiumRequest = container.lenient(Double.self, .copilotUSDPerPremiumRequest)
            ?? defaults.copilotUSDPerPremiumRequest
        priceAliases = container.lenient([String: String].self, .priceAliases) ?? defaults.priceAliases
        if let entries = container.lenient([String: LenientElement<CustomModelPrice>].self, .customPrices) {
            for (model, entry) in entries {
                let id = model.trimmingCharacters(in: .whitespaces).lowercased()
                if !id.isEmpty, let price = entry.value, price.isValid { customPrices[id] = price }
            }
        }
        paletteEnabled = container.lenient(Bool.self, .paletteEnabled) ?? defaults.paletteEnabled
        paletteHotKey = container.lenient(HotKeyCombo.self, .paletteHotKey).flatMap { $0.isValid ? $0 : nil }
            ?? defaults.paletteHotKey
        approveFromHoply = container.lenient(Bool.self, .approveFromHoply) ?? defaults.approveFromHoply
        awayMode = container.lenient(Bool.self, .awayMode) ?? defaults.awayMode
        iCloudLink = container.lenient(Bool.self, .iCloudLink) ?? defaults.iCloudLink
        iPhoneLaunch = container.lenient(Bool.self, .iPhoneLaunch) ?? defaults.iPhoneLaunch
        iPhoneConversations = container.lenient(Bool.self, .iPhoneConversations) ?? defaults.iPhoneConversations
        iCloudHistory = container.lenient(Bool.self, .iCloudHistory) ?? defaults.iCloudHistory
        turnNotificationDelay = container.lenient(Double.self, .turnNotificationDelay)
            .flatMap { Self.turnNotificationDelays.contains($0) ? $0 : nil } ?? defaults.turnNotificationDelay
        if let entries = container.lenient([LenientElement<Budget>].self, .budgets) {
            var seen: Set<String> = []
            budgets = entries.compactMap(\.value).filter { $0.isValid && seen.insert($0.id).inserted }
        }
        if let entries = container.lenient([LenientElement<ProviderAccount>].self, .providerAccounts) {
            var seen: Set<String> = []
            providerAccounts = entries.compactMap(\.value).filter { seen.insert($0.id).inserted }
        }
    }

    private enum LegacyKeys: String, CodingKey {
        case vllmBaseURL, vllmName
    }

    public var sharesHistory: Bool { iCloudLink && iCloudHistory }

    public var legacyModelServer: ModelServer? { modelServers.first { $0.isLegacy } }
    public var activeModelServers: [ModelServer] { modelServers.filter(\.isActive) }

    public func modelServer(id: String) -> ModelServer? { modelServers.first { $0.id == id } }

    public static func decode(_ data: Data?) -> AppSettings {
        guard let data, let settings = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return settings
    }

    public func encoded() -> Data? {
        try? JSONEncoder().encode(self)
    }
}

extension KeyedDecodingContainer {
    func lenient<T: Decodable>(_ type: T.Type, _ key: Key) -> T? {
        (try? decodeIfPresent(type, forKey: key)) ?? nil
    }
}

struct LenientElement<Value: Decodable>: Decodable {
    var value: Value?

    init(from decoder: any Decoder) throws {
        value = try? Value(from: decoder)
    }
}
