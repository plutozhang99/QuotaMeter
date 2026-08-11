import Foundation
import QuotaMeterDomain
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct AdapterCredential: Sendable, CustomStringConvertible, CustomReflectable {
    fileprivate let value: String
    public init(apiKey: String) { self.value = apiKey }
    public init(reference: CredentialReference) throws {
        guard case let .apiKey(value) = reference else { throw AdapterError.unsafeRequest }
        self.value = value
    }
    public var description: String { "<redacted>" }
    public var customMirror: Mirror { Mirror(self, children: ["value": "<redacted>"]) }
}

public struct SourceProvenance: Equatable, Sendable {
    public let providerID: String
    public let endpoint: URL
    public let fetchedAt: Date
    public init(providerID: String, endpoint: URL, fetchedAt: Date) {
        self.providerID = providerID; self.endpoint = endpoint; self.fetchedAt = fetchedAt
    }
}

public struct AdapterSnapshot: Equatable, Sendable {
    public let stableID: String
    public let metrics: [UsageMetric]
    public let provenance: SourceProvenance
    public init(stableID: String, metrics: [UsageMetric], provenance: SourceProvenance) {
        self.stableID = stableID; self.metrics = metrics; self.provenance = provenance
    }
}

public protocol ProviderAdapter: Sendable {
    var providerID: String { get }
    func fetch(credential: AdapterCredential, using client: any HTTPClient) async throws -> [AdapterSnapshot]
}

public enum RetryAfter: Equatable, Sendable {
    case seconds(Int)
    case date(Date)
}

public enum InvalidResponseReason: String, Equatable, Sendable {
    case malformedJSON, missingField, invalidDecimal, unknownCurrency, duplicateCurrency, emptyBalance, providerRejected, originChanged
}

public enum AdapterError: Error, Equatable, Sendable, CustomStringConvertible {
    case unauthorized, forbidden, insufficient
    case rateLimited(retryAfter: RetryAfter?)
    case serviceUnavailable(status: Int, retryAfter: RetryAfter?)
    case invalidResponse(InvalidResponseReason)
    case unsafeRequest, responseTooLarge, transport

    public var description: String {
        switch self {
        case .unauthorized: "Provider authorization failed"
        case .forbidden: "Provider access forbidden"
        case .insufficient: "Provider balance or quota is insufficient"
        case .rateLimited: "Provider rate limited the request"
        case let .serviceUnavailable(status, _): "Provider service unavailable (HTTP \(status))"
        case let .invalidResponse(reason): "Provider response invalid (\(reason.rawValue))"
        case .unsafeRequest: "Request rejected by safety policy"
        case .responseTooLarge: "Provider response exceeded size limit"
        case .transport: "Provider transport failed"
        }
    }
}

public enum RequestSafety {
    public static let maximumResponseBytes = 1_048_576
    public static let maximumRequestBodyBytes = 16_384
    private static let deniedHeaders = Set(["cookie", "set-cookie", "host", "content-length", "transfer-encoding", "connection", "proxy-authorization"])

    public static func validateHTTPS(_ url: URL) throws {
        guard url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil else { throw AdapterError.unsafeRequest }
    }

    public static func validateHeader(name: String, value: String) throws {
        let token = #"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$"#
        guard name.range(of: token, options: .regularExpression) != nil,
              !deniedHeaders.contains(name.lowercased()),
              value.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else { throw AdapterError.unsafeRequest }
    }

    public static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        func port(_ url: URL) -> Int? { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : nil) }
        return lhs.scheme?.lowercased() == rhs.scheme?.lowercased()
            && lhs.host?.lowercased() == rhs.host?.lowercased()
            && port(lhs) == port(rhs)
    }

    public static func checked(_ response: HTTPResponse, requestedURL: URL, maximumBytes: Int = maximumResponseBytes) throws -> HTTPResponse {
        guard response.data.count <= min(maximumBytes, maximumResponseBytes) else { throw AdapterError.responseTooLarge }
        guard let finalURL = response.response.url, sameOrigin(requestedURL, finalURL) else {
            throw AdapterError.invalidResponse(.originChanged)
        }
        return response
    }

    public static func retryAfter(from response: HTTPURLResponse) -> RetryAfter? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) else { return nil }
        if let seconds = Int(raw), seconds >= 0 { return .seconds(seconds) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        return formatter.date(from: raw).map(RetryAfter.date)
    }

    public static func classifyHTTP(status: Int, retryAfter: RetryAfter?, quota: Bool = false) -> AdapterError? {
        switch status {
        case 200..<300: nil
        case 401: .unauthorized
        case 402: .insufficient
        case 403: .forbidden
        case 429: quota ? .insufficient : .rateLimited(retryAfter: retryAfter)
        case 500, 502, 503, 504: .serviceUnavailable(status: status, retryAfter: retryAfter)
        default: .invalidResponse(.providerRejected)
        }
    }
}

extension AdapterCredential {
    func authorizationValue(prefix: String = "Bearer ") -> String { prefix + value }
    var hasValue: Bool { !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

func perform(_ request: URLRequest, client: any HTTPClient, maximumBytes: Int = RequestSafety.maximumResponseBytes) async throws -> HTTPResponse {
    guard let requestedURL = request.url else { throw AdapterError.unsafeRequest }
    do {
        let response = try await client.send(request, maximumResponseBytes: maximumBytes)
        return try RequestSafety.checked(response, requestedURL: requestedURL, maximumBytes: maximumBytes)
    } catch is CancellationError { throw CancellationError() }
    catch HTTPClientError.responseTooLarge { throw AdapterError.responseTooLarge }
    catch let error as AdapterError { throw error }
    catch { throw AdapterError.transport }
}
