import Foundation
import QuotaMeterDomain

public enum RefreshCoordinatorError: Error, Equatable, Sendable {
    case instanceNotFound
    case staleResult
    case invalidAdapterOutput
    case notDue(until: Date)
    case serverCooldown(until: Date)
    case automaticBlocked
    case shuttingDown
}

private actor RefreshArbiter {
    private var held = false
    private var order: [UUID] = []
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    func acquire() async throws {
        let id = UUID()
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if !held {
                    held = true
                    continuation.resume()
                } else {
                    order.append(id)
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    func release() {
        while let id = order.first {
            order.removeFirst()
            if let continuation = waiters.removeValue(forKey: id) {
                continuation.resume()
                return
            }
        }
        held = false
    }

    private func cancelWaiter(_ id: UUID) {
        guard let continuation = waiters.removeValue(forKey: id) else { return }
        order.removeAll { $0 == id }
        continuation.resume(throwing: CancellationError())
    }
}

/// Serializes every manual and automatic request globally (limit one), while
/// preserving same-instance deduplication. Networking remains outside storage;
/// commits retain the original revision and provider identity CAS boundary.
public actor RefreshCoordinator {
    private struct Flight: Sendable {
        let token: UUID
        let task: Task<UsageSnapshot, Error>
    }

    private let store: AtomicSettingsStore
    private let registry: AdapterRegistry
    private let client: any HTTPClient
    private let timing: RefreshTiming
    private let notifications: any AlertNotificationClient
    private let makeAlertEpisodeID: @Sendable () -> UUID
    private enum Admission { case accepting, draining, shutDown }
    private let arbiter = RefreshArbiter()
    private var flights: [UUID: Flight] = [:]
    private var admission = Admission.accepting

    public init(store: AtomicSettingsStore, registry: AdapterRegistry = .init(), client: any HTTPClient = URLSessionHTTPClient(), timing: RefreshTiming = .init(), notifications: any AlertNotificationClient = NoOpAlertNotificationClient(), makeAlertEpisodeID: @escaping @Sendable () -> UUID = { UUID() }) {
        self.store = store; self.registry = registry; self.client = client; self.timing = timing
        self.notifications = notifications; self.makeAlertEpisodeID = makeAlertEpisodeID
    }

    @discardableResult
    public func refresh(instanceID: UUID, trigger: RefreshTrigger = .manual) async throws -> UsageSnapshot {
        guard case .accepting = admission else { throw RefreshCoordinatorError.shuttingDown }
        if let flight = flights[instanceID] {
            return try await awaitFlight(flight, instanceID: instanceID, ownsCleanup: false)
        }
        let token = UUID()
        let store = self.store, registry = self.registry, client = self.client, timing = self.timing, arbiter = self.arbiter
        let notifications = self.notifications, makeAlertEpisodeID = self.makeAlertEpisodeID
        let task = Task {
            try await arbiter.acquire()
            do {
                try Task.checkCancellation()
                let result = try await Self.performRefresh(instanceID: instanceID, trigger: trigger, store: store,
                                                           registry: registry, client: client, timing: timing,
                                                           notifications: notifications, makeAlertEpisodeID: makeAlertEpisodeID)
                await arbiter.release()
                return result
            } catch {
                await arbiter.release()
                throw error
            }
        }
        let flight = Flight(token: token, task: task)
        flights[instanceID] = flight
        return try await awaitFlight(flight, instanceID: instanceID, ownsCleanup: true)
    }

    public func cancel(instanceID: UUID) { flights[instanceID]?.task.cancel() }

    /// Closes admission before canceling and joining every submitted request,
    /// including arbiter waiters. Admission reopens only after the drain is done.
    public func cancelAllAndWait() async {
        switch admission {
        case .shutDown: return
        case .draining:
            while case .draining = admission { await Task.yield() }
            return
        case .accepting: admission = .draining
        }
        await drainFlights()
        if case .draining = admission { admission = .accepting }
    }

    /// Permanent application shutdown boundary. Calls queued before or during
    /// this method are either joined or rejected; admission never reopens.
    public func shutdownAndWait() async {
        while case .draining = admission { await Task.yield() }
        guard case .accepting = admission else { return }
        admission = .shutDown
        await drainFlights()
    }

    public func isAcceptingRefreshes() -> Bool {
        if case .accepting = admission { return true }
        return false
    }
    public func isRefreshing(instanceID: UUID) -> Bool { flights[instanceID] != nil }

    private func drainFlights() async {
        let pending = flights
        for flight in pending.values { flight.task.cancel() }
        for flight in pending.values { _ = await flight.task.result }
        for (id, flight) in pending where flights[id]?.token == flight.token { flights[id] = nil }
    }

    private func awaitFlight(_ flight: Flight, instanceID: UUID, ownsCleanup: Bool) async throws -> UsageSnapshot {
        defer { if ownsCleanup, flights[instanceID]?.token == flight.token { flights[instanceID] = nil } }
        return try await withTaskCancellationHandler { try await flight.task.value } onCancel: { flight.task.cancel() }
    }

    private static func performRefresh(instanceID: UUID, trigger: RefreshTrigger, store: AtomicSettingsStore,
                                       registry: AdapterRegistry, client: any HTTPClient, timing: RefreshTiming,
                                       notifications: any AlertNotificationClient,
                                       makeAlertEpisodeID: @Sendable () -> UUID) async throws -> UsageSnapshot {
        let initial = try await store.read()
        guard let source = initial.instances.first(where: { $0.id == instanceID }) else { throw RefreshCoordinatorError.instanceNotFound }
        let now = timing.now()
        switch RefreshSchedulePolicy.decision(for: source.refreshSchedule, trigger: trigger, now: now) {
        case .refresh: break
        case let .wait(until):
            if source.refreshSchedule?.serverCooldownUntil == until { throw RefreshCoordinatorError.serverCooldown(until: until) }
            throw RefreshCoordinatorError.notDue(until: until)
        case .automaticBlocked: throw RefreshCoordinatorError.automaticBlocked
        }
        let identity = Identity(instance: source)
        let attemptedAt = now

        do {
            let adapter = try registry.adapter(for: source)
            let credential = try AdapterCredential(reference: source.credential)
            let output = try await adapter.fetch(credential: credential, using: client)
            try Task.checkCancellation()
            let snapshot = try persistedSnapshot(from: output, adapter: adapter, configuration: source.configuration)
            let completedAt = timing.now()
            let schedule = RefreshSchedulePolicy.success(at: completedAt)
            var disposition: AlertDeliveryDisposition = .suppress(.appDisabled)
            if initial.app.notificationsEnabled {
                disposition = .claim // Irrelevant for recovery/missing/claimed continuation.
                if let rule = source.alertRule,
                   AlertReducer.needsDeliveryDecision(rule: rule, previous: source.latestAlertEpisode, snapshot: snapshot) {
                    let authorization = await notifications.authorizationSnapshot()
                    try Task.checkCancellation()
                    disposition = authorization.isSendCapable ? .claim : .suppress(.systemNotSendCapable)
                }
            }
            let reduction = source.alertRule.map {
                AlertReducer.reduce(rule: $0, previous: source.latestAlertEpisode, snapshot: snapshot,
                                    disposition: disposition, newEpisodeID: makeAlertEpisodeID())
            }
            try Task.checkCancellation()
            do {
                _ = try await store.update { document in
                    guard document.revision == initial.revision,
                          let index = document.instances.firstIndex(where: { $0.id == instanceID }),
                          Identity(instance: document.instances[index]) == identity else { throw RefreshCoordinatorError.staleResult }
                    document.instances[index].latestSnapshot = snapshot
                    document.instances[index].latestError = nil
                    document.instances[index].latestRefresh = .init(attemptedAt: attemptedAt, outcome: .succeeded)
                    document.instances[index].refreshSchedule = schedule
                    if reduction != nil { document.instances[index].latestAlertEpisode = reduction?.episode }
                }
            } catch let error as StorageError {
                guard case .postRenameDurability = error else { throw error }
                let visible = try await store.read()
                guard let instance = visible.instances.first(where: { $0.id == instanceID }), Identity(instance: instance) == identity,
                      snapshotsMatch(instance.latestSnapshot, snapshot), instance.latestError == nil,
                      instance.latestRefresh?.outcome == .succeeded, datesMatch(instance.latestRefresh?.attemptedAt, attemptedAt),
                      schedulesMatch(instance.refreshSchedule, schedule), episodesMatch(instance.latestAlertEpisode, reduction?.episode) else { throw error }
            }
            if reduction?.shouldDeliver == true, let rule = source.alertRule, let episode = reduction?.episode,
               let metricLabel = snapshot.metrics.first(where: { $0.id == rule.metricID })?.label {
                let request = AlertNotificationContent.request(instanceID: source.id, displayName: source.displayName,
                                                               metricLabel: metricLabel, rule: rule, episode: episode)
                // The claim is already durable. Delivery errors remain advisory.
                try? await notifications.add(request)
            }
            return snapshot
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            let originalError = error
            let failure = safeFailure(for: error, at: attemptedAt)
            let schedule = RefreshSchedulePolicy.failure(error, previous: source.refreshSchedule, at: timing.now(), jitter: timing.jitter())
            do {
                _ = try await store.update { document in
                    guard document.revision == initial.revision,
                          let index = document.instances.firstIndex(where: { $0.id == instanceID }),
                          Identity(instance: document.instances[index]) == identity else { throw RefreshCoordinatorError.staleResult }
                    document.instances[index].latestError = failure
                    document.instances[index].latestRefresh = .init(attemptedAt: attemptedAt, outcome: .failed)
                    document.instances[index].refreshSchedule = schedule
                }
            } catch let stale as RefreshCoordinatorError { throw stale }
            catch let storage as StorageError {
                if case .postRenameDurability = storage {
                    let visible = try await store.read()
                    guard let instance = visible.instances.first(where: { $0.id == instanceID }), Identity(instance: instance) == identity,
                          instance.latestError?.code == failure.code, instance.latestError?.userMessage == failure.userMessage,
                          instance.latestRefresh?.outcome == .failed, datesMatch(instance.latestRefresh?.attemptedAt, attemptedAt),
                          schedulesMatch(instance.refreshSchedule, schedule) else { throw storage }
                } else { throw storage }
            }
            throw originalError
        }
    }

    nonisolated static func persistedSnapshot(from output: [AdapterSnapshot], adapter: any ProviderAdapter,
                                              configuration: ProviderConfiguration?) throws -> UsageSnapshot {
        let expectedStableID: String
        switch configuration {
        case .preset(.deepSeek): expectedStableID = ProviderIdentifiers.deepSeek
        case .preset(.kimiChina): expectedStableID = "kimi.cn.balance.CNY"
        case .preset(.kimiGlobal): expectedStableID = "kimi.global.balance.USD"
        case .generic: expectedStableID = ProviderIdentifiers.genericJSON
        case nil: throw RefreshCoordinatorError.invalidAdapterOutput
        }
        guard output.count == 1, output[0].stableID == expectedStableID,
              output[0].provenance.providerID == adapter.providerID else { throw RefreshCoordinatorError.invalidAdapterOutput }
        let metrics = output.flatMap(\.metrics).sorted { $0.id < $1.id }
        guard !metrics.isEmpty, Set(metrics.map(\.id)).count == metrics.count else { throw RefreshCoordinatorError.invalidAdapterOutput }
        return try UsageSnapshot(capturedAt: output.map(\.provenance.fetchedAt).max() ?? .now, metrics: metrics).normalized()
    }

    private static func datesMatch(_ lhs: Date?, _ rhs: Date) -> Bool {
        guard let lhs else { return false }; return abs(lhs.timeIntervalSince(rhs)) < 0.01
    }
    private static func snapshotsMatch(_ lhs: UsageSnapshot?, _ rhs: UsageSnapshot) -> Bool {
        guard let lhs else { return false }; return lhs.metrics == rhs.metrics && datesMatch(lhs.capturedAt, rhs.capturedAt)
    }
    private static func episodesMatch(_ lhs: AlertEpisode?, _ rhs: AlertEpisode?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (lhs?, rhs?):
            guard lhs.id == rhs.id, lhs.ruleID == rhs.ruleID, lhs.latestValue == rhs.latestValue,
                  datesMatch(lhs.startedAt, rhs.startedAt), datesMatch(lhs.lastObservedAt, rhs.lastObservedAt) else { return false }
            switch (lhs.observedResetAt, rhs.observedResetAt) {
            case let (a?, b?) where !datesMatch(a, b): return false
            case (nil, nil), (_?, _?): break
            default: return false
            }
            switch (lhs.delivery, rhs.delivery) {
            case let (.suppressed(a), .suppressed(b)): return a == b
            case let (.claimed(a), .claimed(b)): return datesMatch(a, b)
            default: return false
            }
        default: return false
        }
    }
    private static func datesMatch(_ lhs: Date, _ rhs: Date) -> Bool { abs(lhs.timeIntervalSince(rhs)) < 0.01 }
    private static func schedulesMatch(_ lhs: RefreshSchedule?, _ rhs: RefreshSchedule) -> Bool {
        guard let lhs else { return false }
        func close(_ a: Date?, _ b: Date?) -> Bool {
            switch (a, b) {
            case let (a?, b?): abs(a.timeIntervalSince(b)) < 0.01
            case (nil, nil): true
            default: false
            }
        }
        return close(lhs.nextAutomaticRefreshAt, rhs.nextAutomaticRefreshAt)
            && lhs.retryAttempt == rhs.retryAttempt
            && close(lhs.serverCooldownUntil, rhs.serverCooldownUntil)
            && lhs.automaticBlocked == rhs.automaticBlocked
    }
    private static func safeFailure(for error: Error, at date: Date) -> ProviderFailure {
        let code: String = switch error {
        case AdapterError.unauthorized: "unauthorized"
        case AdapterError.forbidden: "forbidden"
        case AdapterError.insufficient: "insufficient"
        case AdapterError.rateLimited: "rate_limited"
        case AdapterError.serviceUnavailable: "service_unavailable"
        case AdapterError.responseTooLarge: "response_too_large"
        case AdapterError.unsafeRequest: "unsafe_request"
        case AdapterError.transport: "transport"
        case AdapterError.invalidResponse: "invalid_response"
        default: "refresh_failed"
        }
        return .init(occurredAt: date, code: code, userMessage: "Refresh failed")
    }

    private struct Identity: Equatable, Sendable {
        let providerID: String; let configuration: ProviderConfiguration?; let credential: CredentialReference
        init(instance: ProviderInstance) { providerID = instance.providerID; configuration = instance.configuration; credential = instance.credential }
    }
}
