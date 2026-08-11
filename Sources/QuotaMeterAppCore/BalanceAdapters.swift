import Foundation
import QuotaMeterDomain
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private func bearerRequest(url: URL, credential: AdapterCredential) throws -> URLRequest {
    try RequestSafety.validateHTTPS(url)
    guard credential.hasValue else { throw AdapterError.unsafeRequest }
    try RequestSafety.validateHeader(name: "Authorization", value: credential.authorizationValue())
    try RequestSafety.validateHeader(name: "Accept", value: "application/json")
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
    request.httpMethod = "GET"
    request.httpBody = nil
    request.setValue(credential.authorizationValue(), forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    return request
}

private func moneyMetric(id: String, label: String, value: ExactDecimal, currency: String) -> UsageMetric {
    .init(id: id, label: label, value: .money(decimal: value.text, currency: currency, unit: "balance"))
}

public struct DeepSeekBalanceAdapter: ProviderAdapter {
    public let providerID = ProviderIdentifiers.deepSeek
    public static let endpoint = URL(string: "https://api.deepseek.com/user/balance")!
    public init() {}

    public func fetch(credential: AdapterCredential, using client: any HTTPClient) async throws -> [AdapterSnapshot] {
        let request = try bearerRequest(url: Self.endpoint, credential: credential)
        let response = try await perform(request, client: client)
        if let error = RequestSafety.classifyHTTP(status: response.response.statusCode, retryAfter: RequestSafety.retryAfter(from: response.response)) { throw error }
        let payload: Payload
        do { payload = try JSONDecoder().decode(Payload.self, from: response.data) }
        catch { throw AdapterError.invalidResponse(.malformedJSON) }
        guard payload.isAvailable else { throw AdapterError.insufficient }
        guard !payload.balanceInfos.isEmpty else { throw AdapterError.invalidResponse(.emptyBalance) }
        let now = Date()
        var currencies = Set<String>()
        let metrics = try payload.balanceInfos.map { info in
            guard ["CNY", "USD"].contains(info.currency) else { throw AdapterError.invalidResponse(.unknownCurrency) }
            guard currencies.insert(info.currency).inserted else { throw AdapterError.invalidResponse(.duplicateCurrency) }
            let total = try exact(info.totalBalance)
            // Validate secondary provider fields but intentionally expose only primary total_balance.
            _ = try exact(info.grantedBalance)
            _ = try exact(info.toppedUpBalance)
            return moneyMetric(id: "total:\(info.currency)", label: "Total balance (\(info.currency))", value: total, currency: info.currency)
        }.sorted { $0.id < $1.id }
        return [AdapterSnapshot(stableID: ProviderIdentifiers.deepSeek, metrics: metrics,
            provenance: .init(providerID: providerID, endpoint: Self.endpoint, fetchedAt: now))]
    }

    private struct Payload: Decodable {
        let isAvailable: Bool
        let balanceInfos: [Balance]
        enum CodingKeys: String, CodingKey { case isAvailable = "is_available", balanceInfos = "balance_infos" }
    }
    private struct Balance: Decodable {
        let currency, totalBalance, grantedBalance, toppedUpBalance: String
        enum CodingKeys: String, CodingKey {
            case currency, totalBalance = "total_balance", grantedBalance = "granted_balance", toppedUpBalance = "topped_up_balance"
        }
    }
}

public enum KimiRegion: String, Sendable {
    case china, global
    var endpoint: URL {
        switch self {
        case .china: URL(string: "https://api.moonshot.cn/v1/users/me/balance")!
        case .global: URL(string: "https://api.moonshot.ai/v1/users/me/balance")!
        }
    }
    var currency: String { self == .china ? "CNY" : "USD" }
    var stableComponent: String { self == .china ? "cn" : "global" }
}

public struct KimiBalanceAdapter: ProviderAdapter {
    public let region: KimiRegion
    public var providerID: String { region == .china ? ProviderIdentifiers.kimiChina : ProviderIdentifiers.kimiGlobal }
    public init(region: KimiRegion) { self.region = region }

    public func fetch(credential: AdapterCredential, using client: any HTTPClient) async throws -> [AdapterSnapshot] {
        let request = try bearerRequest(url: region.endpoint, credential: credential)
        let response = try await perform(request, client: client)
        let quota = Self.containsQuotaError(response.data)
        if quota, response.response.statusCode == 400 { throw AdapterError.insufficient }
        if let error = RequestSafety.classifyHTTP(status: response.response.statusCode,
                                                   retryAfter: RequestSafety.retryAfter(from: response.response), quota: quota) { throw error }
        if quota { throw AdapterError.insufficient }
        let root = try ExactJSONParser.parse(response.data)
        guard case let .object(payload) = root,
              case let .number(codeText)? = payload["code"], let code = try? ExactDecimal(codeText), code.decimal == 0,
              case .bool(true)? = payload["status"] else { throw AdapterError.invalidResponse(.providerRejected) }
        guard case let .object(data)? = payload["data"],
              case let .number(availableText)? = data["available_balance"],
              case let .number(voucherText)? = data["voucher_balance"],
              case let .number(cashText)? = data["cash_balance"] else { throw AdapterError.invalidResponse(.missingField) }
        let available = try exact(availableText), voucher = try exact(voucherText), cash = try exact(cashText)
        guard available.isPositive else { throw AdapterError.insufficient }
        let metrics = [
            moneyMetric(id: "available", label: "Available balance", value: available, currency: region.currency),
            moneyMetric(id: "voucher", label: "Voucher balance", value: voucher, currency: region.currency),
            moneyMetric(id: "cash", label: "Cash balance", value: cash, currency: region.currency),
        ]
        return [.init(stableID: "kimi.\(region.stableComponent).balance.\(region.currency)", metrics: metrics,
                      provenance: .init(providerID: providerID, endpoint: region.endpoint, fetchedAt: .now))]
    }

    private static func containsQuotaError(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) else { return false }
        func contains(_ value: Any) -> Bool {
            if let string = value as? String { return string == "exceeded_current_quota_error" }
            if let array = value as? [Any] { return array.contains(where: contains) }
            if let dictionary = value as? [String: Any] { return dictionary.values.contains(where: contains) }
            return false
        }
        return contains(object)
    }
}

private func exact(_ value: String) throws -> ExactDecimal {
    do { return try ExactDecimal(value) }
    catch { throw AdapterError.invalidResponse(.invalidDecimal) }
}
