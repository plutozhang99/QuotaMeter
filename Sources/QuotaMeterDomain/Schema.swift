import Foundation

public enum SchemaConstants {
    public static let currentVersion = 5
    public static let maximumWidgetInstances = 4
    public static let maximumRetryAttempt = 31
}

public enum ProductConstants {
    public static let appGroupIdentifier = "W3XNB8ZJWM.group.com.quotameter.shared"
    public static let settingsFileName = "settings.json"
    public static let ownedTemporaryPrefix = ".settings."
    public static let ownedTemporarySuffix = ".tmp"
}

public struct SettingsDocument: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var revision: UInt64
    public var updatedAt: Date
    public var app: AppSettings
    public var widget: WidgetSettings
    public var instances: [ProviderInstance]

    public init(schemaVersion: Int = SchemaConstants.currentVersion, revision: UInt64 = 0, updatedAt: Date = .now, app: AppSettings = .init(), widget: WidgetSettings = .init(), instances: [ProviderInstance] = []) {
        self.schemaVersion = schemaVersion
        self.revision = revision
        self.updatedAt = updatedAt
        self.app = app
        self.widget = widget
        self.instances = instances
    }

    public func validated() throws -> Self {
        guard schemaVersion == SchemaConstants.currentVersion else { throw SchemaError.unsupportedVersion(schemaVersion) }
        guard widget.selectedInstanceIDs.count <= SchemaConstants.maximumWidgetInstances else { throw SchemaError.tooManyWidgetInstances }
        guard Set(widget.selectedInstanceIDs).count == widget.selectedInstanceIDs.count else { throw SchemaError.duplicateWidgetInstanceID }
        guard Set(instances.map(\.id)).count == instances.count else { throw SchemaError.duplicateInstanceID }
        let known = Set(instances.map(\.id))
        guard widget.selectedInstanceIDs.allSatisfy(known.contains) else { throw SchemaError.unknownWidgetInstance }
        var copy = self
        copy.instances = try instances.map { try $0.validated() }
        return copy
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var launchAtLogin: Bool
    public var notificationsEnabled: Bool
    public init(launchAtLogin: Bool = false, notificationsEnabled: Bool = false) {
        self.launchAtLogin = launchAtLogin
        self.notificationsEnabled = notificationsEnabled
    }
}

public struct WidgetSettings: Codable, Equatable, Sendable {
    public var selectedInstanceIDs: [UUID]
    public init(selectedInstanceIDs: [UUID] = []) { self.selectedInstanceIDs = selectedInstanceIDs }
}

public struct ProviderInstance: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var providerID: String
    public var displayName: String
    public var credential: CredentialReference
    public var configuration: ProviderConfiguration?
    public var latestSnapshot: UsageSnapshot?
    public var latestError: ProviderFailure?
    public var latestRefresh: RefreshState?
    /// Latest-only automatic scheduling state. It contains no request or provider data.
    public var refreshSchedule: RefreshSchedule?
    /// At most one typed rule and one latest-only active episode are retained.
    public var alertRule: AlertRule?
    public var latestAlertEpisode: AlertEpisode?

    public init(id: UUID = UUID(), providerID: String, displayName: String, credential: CredentialReference = .none, configuration: ProviderConfiguration? = nil, latestSnapshot: UsageSnapshot? = nil, latestError: ProviderFailure? = nil, latestRefresh: RefreshState? = nil, refreshSchedule: RefreshSchedule? = nil, alertRule: AlertRule? = nil, latestAlertEpisode: AlertEpisode? = nil) {
        self.id = id; self.providerID = providerID; self.displayName = displayName; self.credential = credential; self.configuration = configuration
        self.latestSnapshot = latestSnapshot; self.latestError = latestError; self.latestRefresh = latestRefresh; self.refreshSchedule = refreshSchedule; self.alertRule = alertRule; self.latestAlertEpisode = latestAlertEpisode
    }

    func validated() throws -> Self {
        guard !providerID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SchemaError.emptyProviderID }
        if let configuration {
            guard providerID == configuration.canonicalProviderID else { throw SchemaError.providerIdentityMismatch }
        }
        if let schedule = refreshSchedule,
           !(0...SchemaConstants.maximumRetryAttempt).contains(schedule.retryAttempt) {
            throw SchemaError.invalidRefreshSchedule
        }
        var copy = self
        if let snapshot = latestSnapshot { copy.latestSnapshot = try snapshot.normalized() }
        if let rule = alertRule { copy.alertRule = try rule.normalized() }
        if let episode = latestAlertEpisode {
            guard let rule = copy.alertRule, episode.ruleID == rule.id else { throw SchemaError.orphanedAlertEpisode }
            let episode = try episode.normalized()
            guard episode.startedAt <= episode.lastObservedAt,
                  episode.observedResetAt.map({ $0 > episode.lastObservedAt }) ?? true,
                  (try? AlertReducer.isBreached(value: episode.latestValue, rule: rule)) == true else {
                throw SchemaError.invalidAlertEpisode
            }
            if case let .claimed(at) = episode.delivery,
               !(episode.startedAt...episode.lastObservedAt).contains(at) { throw SchemaError.invalidAlertEpisode }
            if let snapshot = copy.latestSnapshot,
               let metric = snapshot.metrics.first(where: { $0.id == rule.metricID }),
               let breached = try? AlertReducer.isBreached(value: metric.value, rule: rule) {
                // If the current metric is evaluable, the derived episode must be
                // exactly its latest breached observation. Missing/incompatible
                // metrics remain readable and preserve the prior active episode.
                guard breached, try metric.value.normalized() == episode.latestValue,
                      snapshot.capturedAt.timeIntervalSince(episode.lastObservedAt) < 0.01 else {
                    // A latest provider sample may have a rolled-back wall clock,
                    // but it cannot be logically newer than the episode state.
                    throw SchemaError.invalidAlertEpisode
                }
            }
            copy.latestAlertEpisode = episode
        }
        return copy
    }
}

public enum CredentialReference: Codable, Equatable, Sendable {
    case none
    case apiKey(value: String)
    case keychain(service: String, account: String)

    private enum CodingKeys: String, CodingKey { case type, value, service, account }
    private enum Kind: String, Codable { case none, apiKey, keychain }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .type) {
        case .none: self = .none
        case .apiKey: self = .apiKey(value: try c.decode(String.self, forKey: .value))
        case .keychain: self = .keychain(service: try c.decode(String.self, forKey: .service), account: try c.decode(String.self, forKey: .account))
        }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .none: try c.encode(Kind.none, forKey: .type)
        case let .apiKey(value): try c.encode(Kind.apiKey, forKey: .type); try c.encode(value, forKey: .value)
        case let .keychain(service, account):
            try c.encode(Kind.keychain, forKey: .type); try c.encode(service, forKey: .service); try c.encode(account, forKey: .account)
        }
    }
}

public struct UsageSnapshot: Codable, Equatable, Sendable {
    public var capturedAt: Date
    public var metrics: [UsageMetric]
    public init(capturedAt: Date, metrics: [UsageMetric]) { self.capturedAt = capturedAt; self.metrics = metrics }
    public func normalized() throws -> Self {
        let normalizedMetrics = try metrics.map { try $0.normalized() }
        guard Set(normalizedMetrics.map(\.id)).count == normalizedMetrics.count else { throw SchemaError.duplicateMetricID }
        return .init(capturedAt: capturedAt, metrics: normalizedMetrics)
    }
}

public struct UsageMetric: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var label: String
    public var value: MetricValue
    public var resetsAt: Date?
    public init(id: String, label: String, value: MetricValue, resetsAt: Date? = nil) { self.id = id; self.label = label; self.value = value; self.resetsAt = resetsAt }
    public func normalized() throws -> Self {
        let cleanID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty, !cleanLabel.isEmpty else { throw SchemaError.emptyMetricIdentity }
        return .init(id: cleanID, label: cleanLabel, value: try value.normalized(), resetsAt: resetsAt)
    }
}

public enum MetricValue: Codable, Equatable, Sendable {
    case percentage(basisPoints: Int)
    case money(decimal: String, currency: String, unit: String)
    case count(decimal: String, unit: String)

    private enum CodingKeys: String, CodingKey { case type, basisPoints, decimal, currency, unit }
    private enum Kind: String, Codable { case percentage, money, count }

    public func normalized() throws -> Self {
        switch self {
        case let .percentage(points):
            guard (0...10_000).contains(points) else { throw SchemaError.invalidBasisPoints }
            return self
        case let .money(decimal, currency, unit):
            return .money(decimal: try Self.decimal(decimal), currency: try Self.nonemptyValue(currency).uppercased(), unit: try Self.nonemptyValue(unit))
        case let .count(decimal, unit):
            return .count(decimal: try Self.decimal(decimal), unit: try Self.nonemptyValue(unit))
        }
    }
    static func nonemptyValue(_ input: String) throws -> String {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw SchemaError.emptyMetricUnit }
        return value
    }
    private static func decimal(_ input: String) throws -> String {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.range(of: #"^-?(0|[1-9][0-9]*)(\.[0-9]+)?$"#, options: .regularExpression) != nil else { throw SchemaError.invalidDecimalString }
        return value
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .type) {
        case .percentage: self = .percentage(basisPoints: try c.decode(Int.self, forKey: .basisPoints))
        case .money: self = .money(decimal: try c.decode(String.self, forKey: .decimal), currency: try c.decode(String.self, forKey: .currency), unit: try c.decode(String.self, forKey: .unit))
        case .count: self = .count(decimal: try c.decode(String.self, forKey: .decimal), unit: try c.decode(String.self, forKey: .unit))
        }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .percentage(points): try c.encode(Kind.percentage, forKey: .type); try c.encode(points, forKey: .basisPoints)
        case let .money(decimal, currency, unit): try c.encode(Kind.money, forKey: .type); try c.encode(decimal, forKey: .decimal); try c.encode(currency, forKey: .currency); try c.encode(unit, forKey: .unit)
        case let .count(decimal, unit): try c.encode(Kind.count, forKey: .type); try c.encode(decimal, forKey: .decimal); try c.encode(unit, forKey: .unit)
        }
    }
}

public struct ProviderFailure: Codable, Equatable, Sendable, CustomStringConvertible {
    public var occurredAt: Date
    public var code: String
    public var userMessage: String
    public init(occurredAt: Date = .now, code: String, userMessage: String) { self.occurredAt = occurredAt; self.code = code; self.userMessage = userMessage }
    public var description: String { "ProviderFailure(code: \(code), occurredAt: \(occurredAt.ISO8601Format()))" }
}

public struct RefreshState: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable { case never, succeeded, failed }
    public var attemptedAt: Date?
    public var outcome: Outcome
    public init(attemptedAt: Date? = nil, outcome: Outcome = .never) { self.attemptedAt = attemptedAt; self.outcome = outcome }
}

public struct RefreshSchedule: Codable, Equatable, Sendable {
    public var nextAutomaticRefreshAt: Date?
    public var retryAttempt: Int
    public var serverCooldownUntil: Date?
    public var automaticBlocked: Bool

    public init(nextAutomaticRefreshAt: Date? = nil, retryAttempt: Int = 0, serverCooldownUntil: Date? = nil, automaticBlocked: Bool = false) {
        self.nextAutomaticRefreshAt = nextAutomaticRefreshAt
        self.retryAttempt = retryAttempt
        self.serverCooldownUntil = serverCooldownUntil
        self.automaticBlocked = automaticBlocked
    }
}

public enum AlertComparator: String, Codable, Equatable, Sendable { case atOrBelow, atOrAbove }

public enum AlertThreshold: Codable, Equatable, Sendable {
    case percentage(basisPoints: Int)
    case money(decimal: ExactDecimal, currency: String, unit: String)
    case count(decimal: ExactDecimal, unit: String)

    private enum CodingKeys: String, CodingKey { case type, basisPoints, decimal, currency, unit }
    private enum Kind: String, Codable { case percentage, money, count }

    public func normalized() throws -> Self {
        switch self {
        case let .percentage(points):
            guard (0...10_000).contains(points) else { throw SchemaError.invalidBasisPoints }
            return self
        case let .money(decimal, currency, unit):
            return .money(decimal: decimal, currency: try MetricValue.nonemptyValue(currency).uppercased(), unit: try MetricValue.nonemptyValue(unit))
        case let .count(decimal, unit):
            return .count(decimal: decimal, unit: try MetricValue.nonemptyValue(unit))
        }
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .type) {
        case .percentage: self = .percentage(basisPoints: try c.decode(Int.self, forKey: .basisPoints))
        case .money: self = .money(decimal: try c.decode(ExactDecimal.self, forKey: .decimal), currency: try c.decode(String.self, forKey: .currency), unit: try c.decode(String.self, forKey: .unit))
        case .count: self = .count(decimal: try c.decode(ExactDecimal.self, forKey: .decimal), unit: try c.decode(String.self, forKey: .unit))
        }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .percentage(points): try c.encode(Kind.percentage, forKey: .type); try c.encode(points, forKey: .basisPoints)
        case let .money(decimal, currency, unit): try c.encode(Kind.money, forKey: .type); try c.encode(decimal, forKey: .decimal); try c.encode(currency, forKey: .currency); try c.encode(unit, forKey: .unit)
        case let .count(decimal, unit): try c.encode(Kind.count, forKey: .type); try c.encode(decimal, forKey: .decimal); try c.encode(unit, forKey: .unit)
        }
    }
}

public struct AlertRule: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var metricID: String
    public var comparator: AlertComparator
    public var threshold: AlertThreshold
    public init(id: UUID = UUID(), metricID: String, comparator: AlertComparator, threshold: AlertThreshold) {
        self.id = id; self.metricID = metricID; self.comparator = comparator; self.threshold = threshold
    }
    public func normalized() throws -> Self {
        let metricID = metricID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !metricID.isEmpty else { throw SchemaError.emptyMetricIdentity }
        return .init(id: id, metricID: metricID, comparator: comparator, threshold: try threshold.normalized())
    }

    public func isSemanticallyEquivalent(to other: Self) -> Bool {
        guard id == other.id, metricID == other.metricID, comparator == other.comparator else { return false }
        switch (threshold, other.threshold) {
        case let (.percentage(a), .percentage(b)): return a == b
        case let (.money(a, ac, au), .money(b, bc, bu)): return a.decimal == b.decimal && ac == bc && au == bu
        case let (.count(a, au), .count(b, bu)): return a.decimal == b.decimal && au == bu
        default: return false
        }
    }
}

public enum AlertSuppressionReason: String, Codable, Equatable, Sendable { case appDisabled, systemNotSendCapable }
public enum AlertDeliveryState: Codable, Equatable, Sendable {
    case suppressed(AlertSuppressionReason)
    case claimed(at: Date)
    private enum CodingKeys: String, CodingKey { case type, reason, at }
    private enum Kind: String, Codable { case suppressed, claimed }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .type) {
        case .suppressed: self = .suppressed(try c.decode(AlertSuppressionReason.self, forKey: .reason))
        case .claimed: self = .claimed(at: try c.decode(Date.self, forKey: .at))
        }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .suppressed(reason): try c.encode(Kind.suppressed, forKey: .type); try c.encode(reason, forKey: .reason)
        case let .claimed(at): try c.encode(Kind.claimed, forKey: .type); try c.encode(at, forKey: .at)
        }
    }
}

public struct AlertEpisode: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var ruleID: UUID
    public var startedAt: Date
    public var lastObservedAt: Date
    public var observedResetAt: Date?
    public var latestValue: MetricValue
    public var delivery: AlertDeliveryState
    public init(id: UUID, ruleID: UUID, startedAt: Date, lastObservedAt: Date, observedResetAt: Date? = nil, latestValue: MetricValue, delivery: AlertDeliveryState) {
        self.id = id; self.ruleID = ruleID; self.startedAt = startedAt; self.lastObservedAt = lastObservedAt; self.observedResetAt = observedResetAt; self.latestValue = latestValue; self.delivery = delivery
    }
    public func normalized() throws -> Self { var copy = self; copy.latestValue = try latestValue.normalized(); return copy }
}

public enum SchemaError: Error, Equatable, Sendable {
    case unsupportedVersion(Int), tooManyWidgetInstances, duplicateWidgetInstanceID, duplicateInstanceID, unknownWidgetInstance
    case duplicateMetricID, emptyProviderID, providerIdentityMismatch, emptyMetricIdentity, invalidBasisPoints, invalidDecimalString, emptyMetricUnit
    case invalidRefreshSchedule, orphanedAlertEpisode, invalidAlertEpisode
}
