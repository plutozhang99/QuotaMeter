import Foundation
import QuotaMeterDomain

public enum AdapterRegistryError: Error, Equatable, Sendable {
    case missingConfiguration
    case providerIdentityMismatch(expected: String, actual: String)
    case invalidConfiguration
}

public struct AdapterRegistry: Sendable {
    public init() {}

    public func adapter(for configuration: ProviderConfiguration) throws -> any ProviderAdapter {
        switch configuration {
        case .preset(.deepSeek): return DeepSeekBalanceAdapter()
        case .preset(.kimiChina): return KimiBalanceAdapter(region: .china)
        case .preset(.kimiGlobal): return KimiBalanceAdapter(region: .global)
        case let .generic(configuration):
            let adapter = GenericJSONAdapter(configuration: configuration)
            do { try adapter.validateConfiguration() }
            catch { throw AdapterRegistryError.invalidConfiguration }
            return adapter
        }
    }

    public func adapter(for instance: ProviderInstance) throws -> any ProviderAdapter {
        guard let configuration = instance.configuration else { throw AdapterRegistryError.missingConfiguration }
        guard instance.providerID == configuration.canonicalProviderID else {
            throw AdapterRegistryError.providerIdentityMismatch(expected: configuration.canonicalProviderID, actual: instance.providerID)
        }
        return try adapter(for: configuration)
    }
}
