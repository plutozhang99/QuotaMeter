import Foundation
import Testing
@testable import QuotaMeterDomain
@testable import QuotaMeterAppCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private func decimal(_ text: String) throws -> ExactDecimal { try ExactDecimal(text) }
private let alertRuleID = UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!
private let episodeOne = UUID(uuidString: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB")!
private let episodeTwo = UUID(uuidString: "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC")!
private func snapshot(_ value: MetricValue, at: TimeInterval = 100, reset: TimeInterval? = nil) -> UsageSnapshot {
    .init(capturedAt: Date(timeIntervalSince1970: at), metrics: [.init(id: "value", label: "Safe metric", value: value, resetsAt: reset.map(Date.init(timeIntervalSince1970:)))])
}

@Test func exactComparatorTypeCompatibilityAndEqualityTable() throws {
    let rows: [(MetricValue, AlertThreshold, AlertComparator, Bool)] = [
        (.percentage(basisPoints: 500), .percentage(basisPoints: 500), .atOrBelow, true),
        (.percentage(basisPoints: 500), .percentage(basisPoints: 500), .atOrAbove, true),
        (.percentage(basisPoints: 499), .percentage(basisPoints: 500), .atOrBelow, true),
        (.percentage(basisPoints: 501), .percentage(basisPoints: 500), .atOrBelow, false),
        (.money(decimal: "1.0000000000000000000000000000000000001", currency: "USD", unit: "month"),
         .money(decimal: try decimal("1.0000000000000000000000000000000000000"), currency: "USD", unit: "month"), .atOrAbove, true),
        (.count(decimal: "99999999999999999999999999999999999999", unit: "tokens"),
         .count(decimal: try decimal("99999999999999999999999999999999999999"), unit: "tokens"), .atOrBelow, true),
    ]
    for (value, threshold, comparator, expected) in rows {
        let rule = AlertRule(id: alertRuleID, metricID: "value", comparator: comparator, threshold: threshold)
        #expect(try AlertReducer.isBreached(value: value, rule: rule) == expected)
    }
    #expect(throws: AlertEvaluationError.incompatibleMetric) {
        try AlertReducer.isBreached(value: .count(decimal: "1", unit: "calls"), rule: .init(metricID: "value", comparator: .atOrBelow, threshold: .count(decimal: try decimal("1"), unit: "tokens")))
    }
    #expect(throws: AlertEvaluationError.incompatibleMetric) {
        try AlertReducer.isBreached(value: .money(decimal: "1", currency: "EUR", unit: "month"), rule: .init(metricID: "value", comparator: .atOrBelow, threshold: .money(decimal: try decimal("1"), currency: "USD", unit: "month")))
    }
    #expect(throws: AlertEvaluationError.incompatibleMetric) {
        try AlertReducer.isBreached(value: .percentage(basisPoints: 1), rule: .init(metricID: "value", comparator: .atOrBelow, threshold: .count(decimal: try decimal("1"), unit: "x")))
    }
}

@Test func reducerCoversBreachContinuationRecoveryRebreachResetAndMissing() throws {
    let rule = AlertRule(id: alertRuleID, metricID: "value", comparator: .atOrBelow, threshold: .count(decimal: try decimal("10"), unit: "credits"))
    var result = AlertReducer.reduce(rule: rule, previous: nil, snapshot: snapshot(.count(decimal: "9", unit: "credits"), reset: 200), disposition: .suppress(.appDisabled), newEpisodeID: episodeOne)
    #expect(result.episode?.id == episodeOne && result.shouldDeliver == false)
    let started = result.episode?.startedAt
    result = AlertReducer.reduce(rule: rule, previous: result.episode, snapshot: snapshot(.count(decimal: "8", unit: "credits"), at: 150, reset: 300), disposition: .claim, newEpisodeID: episodeTwo)
    #expect(result.episode?.id == episodeOne && result.episode?.startedAt == started && result.episode?.observedResetAt == Date(timeIntervalSince1970: 200))
    #expect(result.shouldDeliver)
    let claimed = result.episode
    result = AlertReducer.reduce(rule: rule, previous: claimed, snapshot: snapshot(.count(decimal: "7", unit: "credits"), at: 160), disposition: .claim, newEpisodeID: episodeTwo)
    #expect(!result.shouldDeliver && result.episode?.id == episodeOne)
    result = AlertReducer.reduce(rule: rule, previous: result.episode, snapshot: snapshot(.count(decimal: "11", unit: "credits"), at: 170), disposition: .claim, newEpisodeID: episodeTwo)
    #expect(result.episode == nil)
    result = AlertReducer.reduce(rule: rule, previous: nil, snapshot: snapshot(.count(decimal: "10", unit: "credits"), at: 180), disposition: .claim, newEpisodeID: episodeTwo)
    #expect(result.episode?.id == episodeTwo && result.shouldDeliver)
    result = AlertReducer.reduce(rule: rule, previous: claimed, snapshot: snapshot(.count(decimal: "6", unit: "credits"), at: 200, reset: 200), disposition: .claim, newEpisodeID: episodeTwo)
    #expect(result.episode?.id == episodeTwo && result.shouldDeliver && result.episode?.observedResetAt == nil)
    result = AlertReducer.reduce(rule: rule, previous: result.episode, snapshot: snapshot(.count(decimal: "5", unit: "credits"), at: 210, reset: 200), disposition: .claim, newEpisodeID: episodeOne)
    #expect(result.episode?.id == episodeTwo && !result.shouldDeliver && result.episode?.observedResetAt == nil)
    result = AlertReducer.reduce(rule: rule, previous: result.episode, snapshot: snapshot(.count(decimal: "4", unit: "credits"), at: 220, reset: 300), disposition: .claim, newEpisodeID: episodeOne)
    #expect(result.episode?.id == episodeTwo && result.episode?.observedResetAt == Date(timeIntervalSince1970: 300))
    result = AlertReducer.reduce(rule: rule, previous: result.episode, snapshot: snapshot(.count(decimal: "3", unit: "credits"), at: 300, reset: 300), disposition: .claim, newEpisodeID: episodeOne)
    #expect(result.episode?.id == episodeOne && result.shouldDeliver && result.episode?.observedResetAt == nil)
    result = AlertReducer.reduce(rule: rule, previous: result.episode, snapshot: snapshot(.count(decimal: "2", unit: "credits"), at: 310, reset: 300), disposition: .claim, newEpisodeID: episodeTwo)
    #expect(result.episode?.id == episodeOne && !result.shouldDeliver)
    let missing = UsageSnapshot(capturedAt: Date(timeIntervalSince1970: 210), metrics: [.init(id: "other", label: "Other", value: .count(decimal: "1", unit: "credits"))])
    #expect(AlertReducer.reduce(rule: rule, previous: claimed, snapshot: missing, disposition: .claim, newEpisodeID: episodeTwo).episode == claimed)
}

@Test func wallClockRollbackUsesLogicalEpisodeChronologyAndCrossesResetOnce() throws {
    let rule = AlertRule(id: alertRuleID, metricID: "value", comparator: .atOrBelow,
        threshold: .count(decimal: try decimal("10"), unit: "credits"))
    let initial = AlertReducer.reduce(rule: rule, previous: nil,
        snapshot: snapshot(.count(decimal: "5", unit: "credits"), at: 100, reset: 110),
        disposition: .claim, newEpisodeID: episodeOne)
    let active = try #require(initial.episode)

    let rollbackSnapshot = snapshot(.count(decimal: "4", unit: "credits"), at: 90, reset: 110)
    let rollback = AlertReducer.reduce(rule: rule, previous: active, snapshot: rollbackSnapshot,
        disposition: .claim, newEpisodeID: episodeTwo)
    #expect(rollback.episode?.id == episodeOne)
    #expect(rollback.episode?.lastObservedAt == Date(timeIntervalSince1970: 100))
    #expect(rollback.episode?.delivery == active.delivery)
    #expect(!rollback.shouldDeliver)
    _ = try SettingsDocument(instances: [.init(providerID: "fixture", displayName: "Fixture",
        latestSnapshot: rollbackSnapshot, alertRule: rule, latestAlertEpisode: rollback.episode)]).validated()

    let suppressed = AlertReducer.reduce(rule: rule, previous: nil,
        snapshot: snapshot(.count(decimal: "5", unit: "credits"), at: 100, reset: 110),
        disposition: .suppress(.systemNotSendCapable), newEpisodeID: episodeOne).episode
    let claimedAfterRollback = AlertReducer.reduce(rule: rule, previous: suppressed, snapshot: rollbackSnapshot,
        disposition: .claim, newEpisodeID: episodeTwo)
    #expect(claimedAfterRollback.episode?.delivery == .claimed(at: Date(timeIntervalSince1970: 100)))

    let crossed = AlertReducer.reduce(rule: rule, previous: rollback.episode,
        snapshot: snapshot(.count(decimal: "3", unit: "credits"), at: 120, reset: 110),
        disposition: .claim, newEpisodeID: episodeTwo)
    #expect(crossed.episode?.id == episodeTwo && crossed.shouldDeliver)
    #expect(crossed.episode?.startedAt == Date(timeIntervalSince1970: 120))
    #expect(crossed.episode?.observedResetAt == nil)
    let repeated = AlertReducer.reduce(rule: rule, previous: crossed.episode,
        snapshot: snapshot(.count(decimal: "2", unit: "credits"), at: 130, reset: 110),
        disposition: .claim, newEpisodeID: episodeOne)
    #expect(repeated.episode?.id == episodeTwo && !repeated.shouldDeliver)
}

@Test func deliveryDecisionLookupGateTable() throws {
    let rule = AlertRule(id: alertRuleID, metricID: "value", comparator: .atOrBelow, threshold: .count(decimal: try decimal("10"), unit: "credits"))
    let breached = snapshot(.count(decimal: "5", unit: "credits"))
    #expect(AlertReducer.needsDeliveryDecision(rule: rule, previous: nil, snapshot: breached))
    let suppressed = AlertReducer.reduce(rule: rule, previous: nil, snapshot: breached, disposition: .suppress(.systemNotSendCapable), newEpisodeID: episodeOne).episode
    #expect(AlertReducer.needsDeliveryDecision(rule: rule, previous: suppressed, snapshot: breached))
    let claimed = AlertReducer.reduce(rule: rule, previous: nil, snapshot: breached, disposition: .claim, newEpisodeID: episodeOne).episode
    #expect(!AlertReducer.needsDeliveryDecision(rule: rule, previous: claimed, snapshot: breached))
    #expect(!AlertReducer.needsDeliveryDecision(rule: rule, previous: nil, snapshot: snapshot(.count(decimal: "11", unit: "credits"))))
    #expect(!AlertReducer.needsDeliveryDecision(rule: rule, previous: nil, snapshot: snapshot(.count(decimal: "5", unit: "other"))))
    let missing = UsageSnapshot(capturedAt: .now, metrics: [.init(id: "other", label: "Other", value: .count(decimal: "5", unit: "credits"))])
    #expect(!AlertReducer.needsDeliveryDecision(rule: rule, previous: nil, snapshot: missing))
}

@Test func schemaRejectsInvalidActiveEpisodeStateWithoutRejectingMissingMetrics() throws {
    let rule = AlertRule(id: alertRuleID, metricID: "value", comparator: .atOrBelow, threshold: .count(decimal: try decimal("10"), unit: "credits"))
    let observed = Date(timeIntervalSince1970: 100)
    let validEpisode = AlertEpisode(id: episodeOne, ruleID: rule.id, startedAt: observed, lastObservedAt: observed,
        latestValue: .count(decimal: "5", unit: "credits"), delivery: .claimed(at: observed))
    func document(snapshot: UsageSnapshot?, episode: AlertEpisode) -> SettingsDocument {
        .init(instances: [.init(providerID: "fixture", displayName: "Fixture", latestSnapshot: snapshot, alertRule: rule, latestAlertEpisode: episode)])
    }
    _ = try document(snapshot: snapshot(.count(decimal: "5", unit: "credits")), episode: validEpisode).validated()
    let missing = UsageSnapshot(capturedAt: observed, metrics: [.init(id: "other", label: "Other", value: .percentage(basisPoints: 1))])
    _ = try document(snapshot: missing, episode: validEpisode).validated()
    _ = try document(snapshot: UsageSnapshot(capturedAt: observed.addingTimeInterval(-10), metrics: [
        .init(id: "value", label: "Value", value: validEpisode.latestValue)
    ]), episode: validEpisode).validated()

    var invalid = validEpisode
    invalid.latestValue = .count(decimal: "11", unit: "credits")
    #expect(throws: SchemaError.invalidAlertEpisode) { try document(snapshot: nil, episode: invalid).validated() }
    invalid = validEpisode; invalid.latestValue = .count(decimal: "5", unit: "other")
    #expect(throws: SchemaError.invalidAlertEpisode) { try document(snapshot: nil, episode: invalid).validated() }
    invalid = validEpisode; invalid.startedAt = observed.addingTimeInterval(1)
    #expect(throws: SchemaError.invalidAlertEpisode) { try document(snapshot: nil, episode: invalid).validated() }
    invalid = validEpisode; invalid.delivery = .claimed(at: observed.addingTimeInterval(1))
    #expect(throws: SchemaError.invalidAlertEpisode) { try document(snapshot: nil, episode: invalid).validated() }
    invalid = validEpisode; invalid.observedResetAt = observed
    #expect(throws: SchemaError.invalidAlertEpisode) { try document(snapshot: nil, episode: invalid).validated() }
    #expect(throws: SchemaError.invalidAlertEpisode) {
        try document(snapshot: snapshot(.count(decimal: "11", unit: "credits")), episode: validEpisode).validated()
    }
    #expect(throws: SchemaError.invalidAlertEpisode) {
        try document(snapshot: UsageSnapshot(capturedAt: observed.addingTimeInterval(-10), metrics: [
            .init(id: "value", label: "Value", value: .count(decimal: "11", unit: "credits"))
        ]), episode: validEpisode).validated()
    }
}

@Test func notificationContentSanitizesAndBoundsEveryInterpolatedField() throws {
    let controls = "\n\r\t\u{0000}\u{001B}"
    let long = String(repeating: "provider", count: 100)
    let rule = AlertRule(id: alertRuleID, metricID: "metric\(controls)\(long)", comparator: .atOrAbove,
        threshold: .money(decimal: try decimal("1.00"), currency: "U\(controls)SD", unit: "threshold\(controls)\(long)"))
    let episode = AlertEpisode(id: episodeOne, ruleID: rule.id, startedAt: .now, lastObservedAt: .now,
        latestValue: .money(decimal: "2.00", currency: "U\(controls)SD", unit: "value\(controls)\(long)"), delivery: .claimed(at: .now))
    let request = AlertNotificationContent.request(instanceID: UUID(), displayName: "name\(controls)\(long)",
        metricLabel: "visible\(controls)\(long)", rule: rule, episode: episode)
    #expect(request.title.count <= AlertNotificationContent.maximumTitleLength)
    #expect(request.body.count <= AlertNotificationContent.maximumBodyLength)
    #expect(!request.title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains))
    #expect(!request.body.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains))
    #expect(request.title.contains("name provider"))
    #expect(request.title.contains("threshold reached"))
    #expect(request.body.contains("visible provider"))
    #expect(!request.body.contains(rule.metricID))
    #expect(request.body.contains("2.00 U SD"))
    #expect(request.body.contains("Alert condition: At or above 1.00 U SD"))
    #expect(!request.body.contains("/threshold"))
}

@Test func productionNotificationDelegateIsInstalledSynchronouslyInClientInitializer() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let source = try String(contentsOf: root.appendingPathComponent("App/QuotaMeterApp.swift"), encoding: .utf8)
    let actorStart = try #require(source.range(of: "actor MacAlertNotificationClient"))
    let actorEnd = try #require(source.range(of: "\n}\n\n@MainActor", range: actorStart.lowerBound..<source.endIndex))
    let actorSource = String(source[actorStart.lowerBound..<actorEnd.upperBound])
    let initializerStart = try #require(actorSource.range(of: "init() {"))
    let delegateAssignment = try #require(actorSource.range(of: "center.delegate = foregroundDelegate"))
    #expect(initializerStart.lowerBound < delegateAssignment.lowerBound)
    #expect(!actorSource.contains("func installForegroundDelegate"))
    #expect(!source.contains("applicationWillFinishLaunching"))
    #expect(!source.contains("notificationInstallTask"))
}

@Test func notificationContentFormatsHumanPercentAndCount() throws {
    let percentRule = AlertRule(id: alertRuleID, metricID: "internal", comparator: .atOrBelow,
        threshold: .percentage(basisPoints: 8_000))
    let percentEpisode = AlertEpisode(id: episodeOne, ruleID: percentRule.id, startedAt: .now, lastObservedAt: .now,
        latestValue: .percentage(basisPoints: 8_000), delivery: .claimed(at: .now))
    let percent = AlertNotificationContent.request(instanceID: UUID(), displayName: "Account", metricLabel: "Remaining",
        rule: percentRule, episode: percentEpisode)
    #expect(percent.body == "Remaining is 80%. Alert condition: At or below 80%.")
    #expect(!percent.body.contains("bp"))

    let moneyRule = AlertRule(id: alertRuleID, metricID: "internal", comparator: .atOrBelow,
        threshold: .money(decimal: try decimal("10"), currency: "USD", unit: "balance"))
    let moneyEpisode = AlertEpisode(id: episodeOne, ruleID: moneyRule.id, startedAt: .now, lastObservedAt: .now,
        latestValue: .money(decimal: "5", currency: "USD", unit: "balance"), delivery: .claimed(at: .now))
    let money = AlertNotificationContent.request(instanceID: UUID(), displayName: "Account", metricLabel: "Balance",
        rule: moneyRule, episode: moneyEpisode)
    #expect(money.body == "Balance is 5 USD. Alert condition: At or below 10 USD.")
    #expect(!money.body.contains("/balance"))

    let monthlyRule = AlertRule(id: alertRuleID, metricID: "internal", comparator: .atOrBelow,
        threshold: .money(decimal: try decimal("10"), currency: "USD", unit: "per month"))
    let monthlyEpisode = AlertEpisode(id: episodeOne, ruleID: monthlyRule.id, startedAt: .now, lastObservedAt: .now,
        latestValue: .money(decimal: "5", currency: "USD", unit: "per month"), delivery: .claimed(at: .now))
    let monthly = AlertNotificationContent.request(instanceID: UUID(), displayName: "Account", metricLabel: "Spend",
        rule: monthlyRule, episode: monthlyEpisode)
    #expect(monthly.body == "Spend is 5 USD per month. Alert condition: At or below 10 USD per month.")

    let countRule = AlertRule(id: alertRuleID, metricID: "internal", comparator: .atOrAbove,
        threshold: .count(decimal: try decimal("10"), unit: "requests"))
    let countEpisode = AlertEpisode(id: episodeOne, ruleID: countRule.id, startedAt: .now, lastObservedAt: .now,
        latestValue: .count(decimal: "12", unit: "requests"), delivery: .claimed(at: .now))
    let count = AlertNotificationContent.request(instanceID: UUID(), displayName: "Account", metricLabel: "Calls",
        rule: countRule, episode: countEpisode)
    #expect(count.body == "Calls is 12 requests. Alert condition: At or above 10 requests.")
}

private actor AlertHTTPClient: HTTPClient {
    var value = "5"
    var fail = false
    func set(value: String) { self.value = value }
    func setFail(_ value: Bool) { fail = value }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
        if fail { throw HTTPClientError.nonHTTPResponse }
        let data = Data("{\"value\":\(value)}".utf8)
        return .init(data: data, response: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}
private actor AuthorizationGate {
    private var started = false
    private var released = false
    func waitUntilStarted() async { while !started { await Task.yield() } }
    func suspend() async { started = true; while !released { await Task.yield() } }
    func release() { released = true }
}
private actor AlertNotificationFake: AlertNotificationClient {
    var authorization: NotificationAuthorizationSnapshot
    var requests: [AdvisoryNotificationRequest] = []
    var authorizationRequests = 0
    var addAttempts = 0
    var failAdd = false
    let gate: AuthorizationGate?
    init(_ authorization: NotificationAuthorizationSnapshot, gate: AuthorizationGate? = nil) { self.authorization = authorization; self.gate = gate }
    func authorizationSnapshot() async -> NotificationAuthorizationSnapshot {
        authorizationRequests += 1
        if let gate { await gate.suspend() }
        return authorization
    }
    func requestAuthorization() async throws -> NotificationAuthorizationSnapshot { authorization }
    func add(_ request: AdvisoryNotificationRequest) async throws {
        addAttempts += 1
        if failAdd { throw FakeError.failed }
        requests.append(request)
    }
    func setAuthorization(_ value: NotificationAuthorizationSnapshot) { authorization = value }
    func setFailAdd() { failAdd = true }
    enum FakeError: Error { case failed }
}

private actor TwoRequestHTTPClient: HTTPClient {
    private var count = 0
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
        count += 1
        while count < 2 { await Task.yield() }
        return .init(data: Data(#"{"value":5}"#.utf8), response: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

@Suite(.serialized) struct AlertIntegrationTests {
    @Test func suppressionThenClaimClaimedDedupFailureSafetyAndRedaction() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AtomicSettingsStore(fileURL: directory.appendingPathComponent(ProductConstants.settingsFileName))
        let instanceID = UUID(uuidString: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD")!
        let secret = "super-secret-api-key"
        let configuration = GenericProviderConfiguration(name: "Balance", url: URL(string: "https://safe.test/value")!, valuePath: "$.value", unit: "credits")
        let rule = AlertRule(id: alertRuleID, metricID: "value", comparator: .atOrBelow, threshold: .count(decimal: try decimal("10"), unit: "credits"))
        _ = try await store.replace(with: SettingsDocument(app: .init(notificationsEnabled: true), instances: [.init(id: instanceID,
            providerID: ProviderIdentifiers.genericJSON, displayName: "Safe Display", credential: .apiKey(value: secret), configuration: .generic(configuration), alertRule: rule)]))
        let http = AlertHTTPClient()
        let notifications = AlertNotificationFake(.init(status: .denied, alertsEnabled: true))
        let coordinator = RefreshCoordinator(store: store, client: http, notifications: notifications, makeAlertEpisodeID: { episodeOne })
        _ = try await coordinator.refresh(instanceID: instanceID)
        #expect(try await store.read().instances[0].latestAlertEpisode?.delivery == .suppressed(.systemNotSendCapable))
        #expect(await notifications.requests.isEmpty)
        #expect(await notifications.authorizationRequests == 1)

        await notifications.setAuthorization(.init(status: .authorized, alertsEnabled: true))
        _ = try await coordinator.refresh(instanceID: instanceID)
        #expect(await notifications.requests.count == 1)
        let request = try #require(await notifications.requests.first)
        #expect(request.identifier.contains(instanceID.uuidString.lowercased()))
        #expect(!request.title.contains(secret) && !request.body.contains(secret))
        _ = try await coordinator.refresh(instanceID: instanceID)
        #expect(await notifications.requests.count == 1)
        #expect(await notifications.authorizationRequests == 2)

        // Relaunch with already-claimed persisted state never resends.
        let relaunched = RefreshCoordinator(store: store, client: http, notifications: notifications, makeAlertEpisodeID: { episodeTwo })
        _ = try await relaunched.refresh(instanceID: instanceID)
        #expect(await notifications.requests.count == 1)
        #expect(await notifications.authorizationRequests == 2)

        await http.set(value: "20")
        _ = try await relaunched.refresh(instanceID: instanceID)
        #expect(try await store.read().instances[0].latestAlertEpisode == nil)
        await http.set(value: "5")
        await notifications.setFailAdd()
        let addAttemptsBeforeFailure = await notifications.addAttempts
        _ = try await relaunched.refresh(instanceID: instanceID)
        let persisted = try await store.read().instances[0]
        #expect(persisted.latestRefresh?.outcome == .succeeded)
        let failedAddEpisode = try #require(persisted.latestAlertEpisode)
        guard case .claimed = failedAddEpisode.delivery else {
            Issue.record("Notification add failure must retain the durable claim")
            return
        }
        #expect(await notifications.addAttempts == addAttemptsBeforeFailure + 1)
        let status = AlertPersistedDeliveryPresentation.text(for: failedAddEpisode.delivery, currentlySendCapable: true)
        #expect(status == "Notification claimed for delivery; this episode will not be retried")
        #expect(!status.localizedCaseInsensitiveContains("sent"))

        // A later breached observation preserves the claim and does not retry add.
        _ = try await relaunched.refresh(instanceID: instanceID)
        #expect(await notifications.addAttempts == addAttemptsBeforeFailure + 1)

        let beforeFailureEpisode = try await store.read().instances[0].latestAlertEpisode
        await http.setFail(true)
        await #expect(throws: AdapterError.transport) { try await relaunched.refresh(instanceID: instanceID) }
        #expect(try await store.read().instances[0].latestAlertEpisode == beforeFailureEpisode)
    }

    @Test func coordinatorPersistsSuccessfulBreachedRollbackWithoutDuplicateDelivery() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AtomicSettingsStore(fileURL: directory.appendingPathComponent(ProductConstants.settingsFileName))
        let id = UUID()
        let logicalTime = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) + 3_600)
        let configuration = GenericProviderConfiguration(name: "Balance", url: URL(string: "https://safe.test/value")!, valuePath: "$.value", unit: "credits")
        let rule = AlertRule(id: alertRuleID, metricID: "value", comparator: .atOrBelow,
            threshold: .count(decimal: try decimal("10"), unit: "credits"))
        let episode = AlertEpisode(id: episodeOne, ruleID: rule.id, startedAt: logicalTime, lastObservedAt: logicalTime,
            observedResetAt: logicalTime.addingTimeInterval(10), latestValue: .count(decimal: "5", unit: "credits"),
            delivery: .claimed(at: logicalTime))
        _ = try await store.replace(with: SettingsDocument(app: .init(notificationsEnabled: true), instances: [.init(id: id,
            providerID: ProviderIdentifiers.genericJSON, displayName: "Name", credential: .apiKey(value: "key"), configuration: .generic(configuration),
            latestSnapshot: .init(capturedAt: logicalTime, metrics: [.init(id: "value", label: "Balance", value: .count(decimal: "5", unit: "credits"), resetsAt: logicalTime.addingTimeInterval(10))]),
            alertRule: rule, latestAlertEpisode: episode)]))
        let notifications = AlertNotificationFake(.init(status: .authorized, alertsEnabled: true))
        _ = try await RefreshCoordinator(store: store, client: AlertHTTPClient(), notifications: notifications,
            makeAlertEpisodeID: { episodeTwo }).refresh(instanceID: id)
        let visible = try await store.read().instances[0]
        #expect(visible.latestRefresh?.outcome == .succeeded)
        let rolledBackCapturedAt = try #require(visible.latestSnapshot?.capturedAt)
        #expect(rolledBackCapturedAt < logicalTime)
        #expect(visible.latestAlertEpisode?.id == episodeOne)
        #expect(visible.latestAlertEpisode?.lastObservedAt == logicalTime)
        #expect(await notifications.authorizationRequests == 0)
        #expect(await notifications.requests.isEmpty)
    }

    @Test func cancellationDuringAuthorizationWritesNothing() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AtomicSettingsStore(fileURL: directory.appendingPathComponent(ProductConstants.settingsFileName))
        let id = UUID()
        let configuration = GenericProviderConfiguration(name: "Balance", url: URL(string: "https://safe.test/value")!, valuePath: "$.value", unit: "credits")
        let rule = AlertRule(id: alertRuleID, metricID: "value", comparator: .atOrBelow, threshold: .count(decimal: try decimal("10"), unit: "credits"))
        let initial = try await store.replace(with: SettingsDocument(app: .init(notificationsEnabled: true), instances: [.init(id: id,
            providerID: ProviderIdentifiers.genericJSON, displayName: "Name", credential: .apiKey(value: "key"), configuration: .generic(configuration), alertRule: rule)]))
        let gate = AuthorizationGate()
        let notifications = AlertNotificationFake(.init(status: .authorized, alertsEnabled: true), gate: gate)
        let coordinator = RefreshCoordinator(store: store, client: AlertHTTPClient(), notifications: notifications)
        let task = Task { try await coordinator.refresh(instanceID: id) }
        await gate.waitUntilStarted()
        task.cancel()
        await gate.release()
        await #expect(throws: CancellationError.self) { try await task.value }
        let visible = try await store.read()
        #expect(visible.revision == initial.revision)
        #expect(visible.instances[0].latestSnapshot == nil && visible.instances[0].latestRefresh == nil && visible.instances[0].latestAlertEpisode == nil)
        #expect(await notifications.requests.isEmpty)
    }

    @Test func authorizationLookupIsSkippedWithoutRuleAndOnRecovery() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AtomicSettingsStore(fileURL: directory.appendingPathComponent(ProductConstants.settingsFileName))
        let id = UUID()
        let configuration = GenericProviderConfiguration(name: "Balance", url: URL(string: "https://safe.test/value")!, valuePath: "$.value", unit: "credits")
        var document = try await store.replace(with: SettingsDocument(app: .init(notificationsEnabled: true), instances: [.init(id: id,
            providerID: ProviderIdentifiers.genericJSON, displayName: "Name", credential: .apiKey(value: "key"), configuration: .generic(configuration))]))
        let http = AlertHTTPClient()
        let notifications = AlertNotificationFake(.init(status: .authorized, alertsEnabled: true))
        let coordinator = RefreshCoordinator(store: store, client: http, notifications: notifications)
        _ = try await coordinator.refresh(instanceID: id)
        #expect(await notifications.authorizationRequests == 0)
        document = try await store.read()
        let rule = AlertRule(id: alertRuleID, metricID: "value", comparator: .atOrBelow, threshold: .count(decimal: try decimal("10"), unit: "credits"))
        document = try await ProviderInstanceManager(store: store).setAlertRule(instanceID: id, rule: rule, expectedRevision: document.revision)
        await http.set(value: "20")
        _ = try await coordinator.refresh(instanceID: id)
        #expect(await notifications.authorizationRequests == 0)
        #expect(try await store.read().instances[0].latestAlertEpisode == nil)
        await http.set(value: "5")
        _ = try await coordinator.refresh(instanceID: id)
        #expect(await notifications.authorizationRequests == 1)
    }

    @Test func disabledThenEnabledClaimsOnNextFreshBreachWithoutUnneededAuthorization() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AtomicSettingsStore(fileURL: directory.appendingPathComponent(ProductConstants.settingsFileName))
        let id = UUID()
        let configuration = GenericProviderConfiguration(name: "Balance", url: URL(string: "https://safe.test/value")!, valuePath: "$.value", unit: "credits")
        let rule = AlertRule(id: alertRuleID, metricID: "value", comparator: .atOrBelow, threshold: .count(decimal: try decimal("10"), unit: "credits"))
        var document = try await store.replace(with: SettingsDocument(app: .init(notificationsEnabled: false), instances: [.init(id: id,
            providerID: ProviderIdentifiers.genericJSON, displayName: "Name", credential: .apiKey(value: "key"), configuration: .generic(configuration), alertRule: rule)]))
        let notifications = AlertNotificationFake(.init(status: .authorized, alertsEnabled: true))
        let coordinator = RefreshCoordinator(store: store, client: AlertHTTPClient(), notifications: notifications, makeAlertEpisodeID: { episodeOne })
        _ = try await coordinator.refresh(instanceID: id)
        #expect(await notifications.authorizationRequests == 0)
        #expect(try await store.read().instances[0].latestAlertEpisode?.delivery == .suppressed(.appDisabled))
        document = try await store.read()
        _ = try await ProviderInstanceManager(store: store).setNotificationsEnabled(true, expectedRevision: document.revision)
        _ = try await coordinator.refresh(instanceID: id)
        #expect(await notifications.authorizationRequests == 1)
        #expect(await notifications.requests.count == 1)
        _ = try await coordinator.refresh(instanceID: id)
        #expect(await notifications.authorizationRequests == 1)
        #expect(await notifications.requests.count == 1)
    }

    @Test func concurrentCoordinatorsProduceOneClaimAndOneAdd() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(ProductConstants.settingsFileName)
        let firstStore = AtomicSettingsStore(fileURL: url)
        let secondStore = AtomicSettingsStore(fileURL: url)
        let id = UUID()
        let configuration = GenericProviderConfiguration(name: "Balance", url: URL(string: "https://safe.test/value")!, valuePath: "$.value", unit: "credits")
        let rule = AlertRule(id: alertRuleID, metricID: "value", comparator: .atOrBelow, threshold: .count(decimal: try decimal("10"), unit: "credits"))
        _ = try await firstStore.replace(with: SettingsDocument(app: .init(notificationsEnabled: true), instances: [.init(id: id,
            providerID: ProviderIdentifiers.genericJSON, displayName: "Name", credential: .apiKey(value: "key"), configuration: .generic(configuration), alertRule: rule)]))
        let notifications = AlertNotificationFake(.init(status: .authorized, alertsEnabled: true))
        let http = TwoRequestHTTPClient()
        let first = RefreshCoordinator(store: firstStore, client: http, notifications: notifications, makeAlertEpisodeID: { episodeOne })
        let second = RefreshCoordinator(store: secondStore, client: http, notifications: notifications, makeAlertEpisodeID: { episodeTwo })
        let firstTask = Task { try await first.refresh(instanceID: id) }
        let secondTask = Task { try await second.refresh(instanceID: id) }
        let results = [await firstTask.result, await secondTask.result]
        #expect(results.filter { if case .success = $0 { true } else { false } }.count == 1)
        #expect(await notifications.requests.count == 1)
        let concurrentVisible = try await firstStore.read()
        let concurrentEpisode = try #require(concurrentVisible.instances[0].latestAlertEpisode)
        guard case .claimed = concurrentEpisode.delivery else { Issue.record("Expected one durable claim"); return }
    }

    @Test func authorizedPostRenameReconciliationAddsOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(ProductConstants.settingsFileName)
        let normalStore = AtomicSettingsStore(fileURL: url)
        let id = UUID()
        let configuration = GenericProviderConfiguration(name: "Balance", url: URL(string: "https://safe.test/value")!, valuePath: "$.value", unit: "credits")
        let rule = AlertRule(id: alertRuleID, metricID: "value", comparator: .atOrBelow, threshold: .count(decimal: try decimal("10"), unit: "credits"))
        _ = try await normalStore.replace(with: SettingsDocument(app: .init(notificationsEnabled: true), instances: [.init(id: id,
            providerID: ProviderIdentifiers.genericJSON, displayName: "Name", credential: .apiKey(value: "key"), configuration: .generic(configuration), alertRule: rule)]))
        let uncertain = AtomicSettingsStore(fileURL: url, directorySync: { _ in throw StorageError.postRenameDurability(operation: "sync-directory", code: 5) })
        let notifications = AlertNotificationFake(.init(status: .authorized, alertsEnabled: true))
        _ = try await RefreshCoordinator(store: uncertain, client: AlertHTTPClient(), notifications: notifications,
            makeAlertEpisodeID: { episodeOne }).refresh(instanceID: id)
        #expect(await notifications.requests.count == 1)
        let reconciledVisible = try await normalStore.read()
        let reconciledEpisode = try #require(reconciledVisible.instances[0].latestAlertEpisode)
        guard case .claimed = reconciledEpisode.delivery else { Issue.record("Expected reconciled claim"); return }
        _ = try await RefreshCoordinator(store: normalStore, client: AlertHTTPClient(), notifications: notifications).refresh(instanceID: id)
        #expect(await notifications.requests.count == 1)
    }

    @Test func managerRuleMutationGlobalIntentAndSchemaV4Migration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(ProductConstants.settingsFileName)
        let store = AtomicSettingsStore(fileURL: url)
        let id = UUID()
        var document = try await store.replace(with: SettingsDocument(instances: [.init(id: id, providerID: ProviderIdentifiers.deepSeek,
            displayName: "Name", credential: .apiKey(value: "key"), configuration: .preset(.deepSeek))]))
        let manager = ProviderInstanceManager(store: store)
        let first = AlertRule(id: alertRuleID, metricID: "total:USD", comparator: .atOrBelow, threshold: .money(decimal: try decimal("2"), currency: "USD", unit: "balance"))
        document = try await manager.setAlertRule(instanceID: id, rule: first, expectedRevision: document.revision)
        #expect(document.instances[0].alertRule == first)
        document = try await manager.setNotificationsEnabled(true, expectedRevision: document.revision)
        #expect(document.app.notificationsEnabled)
        let observed = Date(timeIntervalSince1970: 500)
        document = try await store.update { value in
            value.instances[0].latestSnapshot = .init(capturedAt: observed, metrics: [.init(id: "total:USD", label: "Balance", value: .money(decimal: "1", currency: "USD", unit: "balance"))])
            value.instances[0].latestAlertEpisode = .init(id: episodeOne, ruleID: first.id, startedAt: observed, lastObservedAt: observed,
                latestValue: .money(decimal: "1", currency: "USD", unit: "balance"), delivery: .suppressed(.appDisabled))
        }
        let equivalent = AlertRule(id: first.id, metricID: first.metricID, comparator: first.comparator,
            threshold: .money(decimal: try decimal("2.00"), currency: "USD", unit: "balance"))
        let priorEpisode = document.instances[0].latestAlertEpisode
        document = try await manager.setAlertRule(instanceID: id, rule: equivalent, expectedRevision: document.revision)
        #expect(document.instances[0].alertRule == first && document.instances[0].latestAlertEpisode == priorEpisode)
        let changed = AlertRule(id: UUID(), metricID: "total:USD", comparator: .atOrAbove, threshold: first.threshold)
        document = try await manager.setAlertRule(instanceID: id, rule: changed, expectedRevision: document.revision)
        #expect(document.instances[0].latestAlertEpisode == nil)
        let editorOpeningRevision = document.revision
        document = try await manager.setNotificationsEnabled(false, expectedRevision: editorOpeningRevision)
        await #expect(throws: StorageError.revisionConflict(expected: editorOpeningRevision, actual: document.revision)) {
            try await manager.setAlertRule(instanceID: id, rule: first, expectedRevision: editorOpeningRevision)
        }

        var old = try JSONSerialization.jsonObject(with: DocumentCodec.encoder().encode(document)) as! [String: Any]
        old["schemaVersion"] = 4
        var instances = old["instances"] as! [[String: Any]]
        instances[0]["latestAlertEpisode"] = ["metricID": "legacy", "startedAt": "2024-01-01T00:00:00Z"]
        instances[0].removeValue(forKey: "alertRule")
        old["instances"] = instances
        let migrated = try SequentialDocumentMigrator().decode(JSONSerialization.data(withJSONObject: old))
        #expect(migrated.schemaVersion == 5 && migrated.instances[0].alertRule == nil && migrated.instances[0].latestAlertEpisode == nil)
    }
}
