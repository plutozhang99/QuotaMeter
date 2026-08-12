import Foundation
import QuotaMeterDomain

public enum NotificationAuthorizationStatus: String, Codable, Equatable, Sendable {
    case notDetermined, denied, authorized, provisional, unknown
}

public struct NotificationAuthorizationSnapshot: Equatable, Sendable {
    public var status: NotificationAuthorizationStatus
    public var alertsEnabled: Bool
    public init(status: NotificationAuthorizationStatus, alertsEnabled: Bool) {
        self.status = status; self.alertsEnabled = alertsEnabled
    }
    public var isSendCapable: Bool {
        alertsEnabled && (status == .authorized || status == .provisional)
    }
}

public struct AdvisoryNotificationRequest: Equatable, Sendable {
    public var identifier: String
    public var title: String
    public var body: String
    public init(identifier: String, title: String, body: String) {
        self.identifier = identifier; self.title = title; self.body = body
    }
}

public protocol AlertNotificationClient: Sendable {
    func authorizationSnapshot() async -> NotificationAuthorizationSnapshot
    func requestAuthorization() async throws -> NotificationAuthorizationSnapshot
    func add(_ request: AdvisoryNotificationRequest) async throws
}

public struct NoOpAlertNotificationClient: AlertNotificationClient {
    public init() {}
    public func authorizationSnapshot() async -> NotificationAuthorizationSnapshot { .init(status: .unknown, alertsEnabled: false) }
    public func requestAuthorization() async throws -> NotificationAuthorizationSnapshot { .init(status: .unknown, alertsEnabled: false) }
    public func add(_ request: AdvisoryNotificationRequest) async throws {}
}

public enum AlertNotificationContent {
    public static let maximumTitleLength = 120
    public static let maximumBodyLength = 400

    public static func request(instanceID: UUID, displayName: String, metricLabel: String, rule: AlertRule, episode: AlertEpisode) -> AdvisoryNotificationRequest {
        let name = safeField(displayName, limit: 80)
        let metric = safeField(metricLabel, limit: 80)
        let title = bounded("\(name) threshold reached", limit: maximumTitleLength)
        let condition = rule.comparator == .atOrBelow ? "At or below" : "At or above"
        let body = bounded("\(metric) is \(format(episode.latestValue)). Alert condition: \(condition) \(format(rule.threshold)).", limit: maximumBodyLength)
        return .init(identifier: "quotameter.alert.\(instanceID.uuidString.lowercased()).\(rule.id.uuidString.lowercased()).\(episode.id.uuidString.lowercased())",
            title: title, body: body)
    }

    private static func safeField(_ value: String, limit: Int) -> String {
        let scalars = value.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined()
        let collapsed = scalars.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return bounded(collapsed, limit: limit)
    }
    private static func bounded(_ value: String, limit: Int) -> String { String(value.prefix(limit)) }
    private static func percentage(_ points: Int) -> String {
        let whole = points / 100
        let fraction = points % 100
        if fraction == 0 { return "\(whole)%" }
        if fraction % 10 == 0 { return "\(whole).\(fraction / 10)%" }
        return String(format: "%d.%02d%%", whole, fraction)
    }
    private static func format(_ value: MetricValue) -> String {
        switch value {
        case let .percentage(points): return percentage(points)
        case let .money(decimal, currency, unit):
            return money(decimal, currency: currency, unit: unit)
        case let .count(decimal, unit): return "\(safeField(decimal, limit: 64)) \(safeField(unit, limit: 48))"
        }
    }
    private static func format(_ value: AlertThreshold) -> String {
        switch value {
        case let .percentage(points): return percentage(points)
        case let .money(decimal, currency, unit):
            return money(decimal.text, currency: currency, unit: unit)
        case let .count(decimal, unit): return "\(safeField(decimal.text, limit: 64)) \(safeField(unit, limit: 48))"
        }
    }
    private static func money(_ decimal: String, currency: String, unit: String) -> String {
        let safeDecimal = safeField(decimal, limit: 64)
        let safeCurrency = safeField(currency, limit: 24)
        let safeUnit = safeField(unit, limit: 48)
        return safeUnit.caseInsensitiveCompare("balance") == .orderedSame
            ? "\(safeDecimal) \(safeCurrency)"
            : "\(safeDecimal) \(safeCurrency) \(safeUnit)"
    }
}
