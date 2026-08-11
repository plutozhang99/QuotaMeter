import Foundation

public enum SchemaConstants {
    public static let currentVersion = 4
    public static let maximumWidgetInstances = 4
    public static let maximumRetryAttempt = 31
}

public enum ProductConstants {
    public static let appGroupIdentifier = "group.com.quotameter.shared"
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
    public var latestAlertEpisode: AlertEpisode?

    public init(id: UUID = UUID(), providerID: String, displayName: String, credential: CredentialReference = .none, configuration: ProviderConfiguration? = nil, latestSnapshot: UsageSnapshot? = nil, latestError: ProviderFailure? = nil, latestRefresh: RefreshState? = nil, refreshSchedule: RefreshSchedule? = nil, latestAlertEpisode: AlertEpisode? = nil) {
        self.id = id; self.providerID = providerID; self.displayName = displayName; self.credential = credential; self.configuration = configuration
        self.latestSnapshot = latestSnapshot; self.latestError = latestError; self.latestRefresh = latestRefresh; self.refreshSchedule = refreshSchedule; self.latestAlertEpisode = latestAlertEpisode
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
            return .money(decimal: try Self.decimal(decimal), currency: try Self.nonempty(currency).uppercased(), unit: try Self.nonempty(unit))
        case let .count(decimal, unit):
            return .count(decimal: try Self.decimal(decimal), unit: try Self.nonempty(unit))
        }
    }
    private static func nonempty(_ input: String) throws -> String {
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

public struct AlertEpisode: Codable, Equatable, Sendable {
    public var metricID: String
    public var startedAt: Date
    public var lastNotifiedAt: Date?
    public init(metricID: String, startedAt: Date, lastNotifiedAt: Date? = nil) { self.metricID = metricID; self.startedAt = startedAt; self.lastNotifiedAt = lastNotifiedAt }
}

public enum SchemaError: Error, Equatable, Sendable {
    case unsupportedVersion(Int), tooManyWidgetInstances, duplicateWidgetInstanceID, duplicateInstanceID, unknownWidgetInstance
    case duplicateMetricID, emptyProviderID, providerIdentityMismatch, emptyMetricIdentity, invalidBasisPoints, invalidDecimalString, emptyMetricUnit
    case invalidRefreshSchedule
}
