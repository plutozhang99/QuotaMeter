import Foundation
import QuotaMeterDomain
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public typealias GenericHTTPMethod = ProviderHTTPMethod
public typealias GenericJSONConfiguration = GenericProviderConfiguration

public struct GenericJSONAdapter: ProviderAdapter {
    public let configuration: GenericJSONConfiguration
    public var providerID: String { ProviderIdentifiers.genericJSON }
    public init(configuration: GenericJSONConfiguration) { self.configuration = configuration }

    public func fetch(credential: AdapterCredential, using client: any HTTPClient) async throws -> [AdapterSnapshot] {
        let request = try makeRequest(credential: credential)
        let response = try await perform(request, client: client, maximumBytes: configuration.maximumResponseBytes)
        if let error = RequestSafety.classifyHTTP(status: response.response.statusCode,
                                                   retryAfter: RequestSafety.retryAfter(from: response.response)) { throw error }
        let root = try ExactJSONParser.parse(response.data)
        let value = try exactValue(try JSONPathLite(configuration.valuePath).evaluate(root))
        guard let unit = try resolvedString(literal: configuration.unit, path: configuration.unitPath, root: root) else {
            throw AdapterError.invalidResponse(.missingField)
        }
        let currency = try resolvedString(literal: configuration.currency, path: configuration.currencyPath, root: root)?.uppercased()
        let reset = try configuration.resetPath.map { try dateValue(try JSONPathLite($0).evaluate(root)) }
        let metricValue: MetricValue = if let currency {
            .money(decimal: value.text, currency: currency, unit: unit)
        } else {
            .count(decimal: value.text, unit: unit)
        }
        let metric = try UsageMetric(id: "value", label: configuration.name, value: metricValue, resetsAt: reset).normalized()
        let snapshot = AdapterSnapshot(stableID: "generic.https-json", metrics: [metric],
            provenance: .init(providerID: providerID, endpoint: configuration.url, fetchedAt: .now))
        return [snapshot]
    }

    public func makeRequest(credential: AdapterCredential) throws -> URLRequest {
        try validateConfiguration()
        guard credential.hasValue else { throw AdapterError.unsafeRequest }
        let credentialValue = credential.authorizationValue(prefix: configuration.credentialPrefix)
        try RequestSafety.validateHeader(name: configuration.credentialHeader, value: credentialValue)
        var request = URLRequest(url: configuration.url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.httpMethod = configuration.method.rawValue
        for (name, value) in configuration.headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue(credentialValue, forHTTPHeaderField: configuration.credentialHeader)
        if configuration.method == .post, let body = configuration.jsonBody {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    public func validateConfiguration() throws {
        try RequestSafety.validateHTTPS(configuration.url)
        guard !configuration.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              (1...RequestSafety.maximumResponseBytes).contains(configuration.maximumResponseBytes),
              (configuration.unit == nil) != (configuration.unitPath == nil),
              !(configuration.currency != nil && configuration.currencyPath != nil) else { throw AdapterError.unsafeRequest }
        _ = try JSONPathLite(configuration.valuePath)
        for path in [configuration.unitPath, configuration.currencyPath, configuration.resetPath].compactMap({ $0 }) { _ = try JSONPathLite(path) }
        for literal in [configuration.unit, configuration.currency].compactMap({ $0 }) {
            guard !literal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AdapterError.unsafeRequest }
        }
        try RequestSafety.validateHeader(name: configuration.credentialHeader, value: configuration.credentialPrefix)
        let credentialName = configuration.credentialHeader.lowercased()
        let transportOwned = Set(["authorization", "content-type", "content-length", "host", "cookie", "transfer-encoding", "connection"])
        guard credentialName == "authorization" || !transportOwned.contains(credentialName),
              !configuration.headers.keys.contains(where: { $0.lowercased() == credentialName }) else { throw AdapterError.unsafeRequest }
        var seenHeaders = Set<String>()
        for (name, value) in configuration.headers {
            let normalized = name.lowercased()
            guard !transportOwned.contains(normalized), seenHeaders.insert(normalized).inserted else { throw AdapterError.unsafeRequest }
            try RequestSafety.validateHeader(name: name, value: value)
        }
        switch configuration.method {
        case .get: guard configuration.jsonBody == nil else { throw AdapterError.unsafeRequest }
        case .post:
            if let body = configuration.jsonBody {
                guard body.count <= RequestSafety.maximumRequestBodyBytes else { throw AdapterError.unsafeRequest }
                do { _ = try ExactJSONParser.parse(body) } catch { throw AdapterError.unsafeRequest }
            }
        }
    }

    private func resolvedString(literal: String?, path: String?, root: ExactJSONValue) throws -> String? {
        guard !(literal != nil && path != nil) else { throw AdapterError.unsafeRequest }
        if let literal { return literal }
        if let path {
            guard case let .string(value) = try JSONPathLite(path).evaluate(root), !value.isEmpty else {
                throw AdapterError.invalidResponse(.missingField)
            }
            return value
        }
        return nil
    }

    private func exactValue(_ value: ExactJSONValue) throws -> ExactDecimal {
        do {
            if case let .string(string) = value { return try ExactDecimal(string) }
            if case let .number(lexeme) = value { return try ExactDecimal(lexeme) }
        } catch { throw AdapterError.invalidResponse(.invalidDecimal) }
        throw AdapterError.invalidResponse(.invalidDecimal)
    }

    private func dateValue(_ value: ExactJSONValue) throws -> Date {
        guard case let .string(string) = value else { throw AdapterError.invalidResponse(.missingField) }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        guard let date = formatter.date(from: string) else { throw AdapterError.invalidResponse(.missingField) }
        return date
    }
}

public struct JSONPathLite: Equatable, Sendable {
    private enum Component: Equatable, Sendable { case property(String), index(Int) }
    private let components: [Component]

    public init(_ path: String) throws {
        guard path.first == "$" else { throw AdapterError.unsafeRequest }
        var index = path.index(after: path.startIndex)
        var result: [Component] = []
        while index < path.endIndex {
            if path[index] == "." {
                index = path.index(after: index)
                let start = index
                while index < path.endIndex, path[index].isLetter || path[index].isNumber || path[index] == "_" || path[index] == "-" {
                    index = path.index(after: index)
                }
                guard start < index else { throw AdapterError.unsafeRequest }
                result.append(.property(String(path[start..<index])))
            } else if path[index] == "[" {
                index = path.index(after: index)
                let start = index
                while index < path.endIndex, path[index].isNumber { index = path.index(after: index) }
                guard start < index, index < path.endIndex, path[index] == "]", let value = Int(path[start..<index]) else {
                    throw AdapterError.unsafeRequest
                }
                index = path.index(after: index)
                result.append(.index(value))
            } else { throw AdapterError.unsafeRequest }
        }
        self.components = result
    }

    public func evaluate(_ root: ExactJSONValue) throws -> ExactJSONValue {
        var current = root
        for component in components {
            switch component {
            case let .property(name):
                guard case let .object(dictionary) = current, let next = dictionary[name] else {
                    throw AdapterError.invalidResponse(.missingField)
                }
                current = next
            case let .index(index):
                guard case let .array(array) = current, array.indices.contains(index) else {
                    throw AdapterError.invalidResponse(.missingField)
                }
                current = array[index]
            }
        }
        return current
    }
}
