import Foundation

public enum ProviderIdentifiers {
    public static let deepSeek = "deepseek.balance"
    public static let kimiChina = "kimi.cn.balance"
    public static let kimiGlobal = "kimi.global.balance"
    public static let genericJSON = "generic.https-json"
}

public enum ProviderPreset: String, Codable, Equatable, Sendable {
    case deepSeek
    case kimiChina
    case kimiGlobal
}

public enum ProviderHTTPMethod: String, Codable, Equatable, Sendable { case get = "GET", post = "POST" }

public struct GenericProviderConfiguration: Codable, Equatable, Sendable {
    public var name: String
    public var url: URL
    public var method: ProviderHTTPMethod
    public var jsonBody: Data?
    public var headers: [String: String]
    public var credentialHeader: String
    public var credentialPrefix: String
    public var valuePath: String
    public var unit: String?
    public var unitPath: String?
    public var currency: String?
    public var currencyPath: String?
    public var resetPath: String?
    public var maximumResponseBytes: Int

    public init(name: String, url: URL, method: ProviderHTTPMethod = .get, jsonBody: Data? = nil,
                headers: [String: String] = [:], credentialHeader: String = "Authorization", credentialPrefix: String = "Bearer ",
                valuePath: String, unit: String? = nil, unitPath: String? = nil, currency: String? = nil,
                currencyPath: String? = nil, resetPath: String? = nil, maximumResponseBytes: Int = 1_048_576) {
        self.name = name; self.url = url; self.method = method; self.jsonBody = jsonBody; self.headers = headers
        self.credentialHeader = credentialHeader; self.credentialPrefix = credentialPrefix; self.valuePath = valuePath
        self.unit = unit; self.unitPath = unitPath; self.currency = currency; self.currencyPath = currencyPath
        self.resetPath = resetPath; self.maximumResponseBytes = maximumResponseBytes
    }
}

public enum ProviderConfiguration: Codable, Equatable, Sendable {
    public var canonicalProviderID: String {
        switch self {
        case .preset(.deepSeek): ProviderIdentifiers.deepSeek
        case .preset(.kimiChina): ProviderIdentifiers.kimiChina
        case .preset(.kimiGlobal): ProviderIdentifiers.kimiGlobal
        case .generic: ProviderIdentifiers.genericJSON
        }
    }

    case preset(ProviderPreset)
    case generic(GenericProviderConfiguration)

    private enum CodingKeys: String, CodingKey { case type, preset, configuration }
    private enum Kind: String, Codable { case preset, generic }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .type) {
        case .preset: self = .preset(try container.decode(ProviderPreset.self, forKey: .preset))
        case .generic: self = .generic(try container.decode(GenericProviderConfiguration.self, forKey: .configuration))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .preset(preset):
            try container.encode(Kind.preset, forKey: .type)
            try container.encode(preset, forKey: .preset)
        case let .generic(configuration):
            try container.encode(Kind.generic, forKey: .type)
            try container.encode(configuration, forKey: .configuration)
        }
    }
}
