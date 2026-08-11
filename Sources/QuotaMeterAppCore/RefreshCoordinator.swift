import Foundation
import QuotaMeterDomain

public enum RefreshCoordinatorError: Error, Equatable, Sendable {
    case instanceNotFound
    case staleResult
    case invalidAdapterOutput
}

/// Coordinates user-initiated refreshes. Progress is deliberately task-local: no
/// ambiguous "attempting" state is persisted, and cancellation leaves the prior
/// persisted refresh state untouched.
public actor RefreshCoordinator {
    private struct Flight: Sendable {
        let token: UUID
        let task: Task<UsageSnapshot, Error>
    }

    private let store: AtomicSettingsStore
    private let registry: AdapterRegistry
    private let client: any HTTPClient
    private var flights: [UUID: Flight] = [:]

    public init(store: AtomicSettingsStore, registry: AdapterRegistry = .init(), client: any HTTPClient = URLSessionHTTPClient()) {
        self.store = store; self.registry = registry; self.client = client
    }

    /// Simultaneous calls for one instance share one request. Cancelling any waiter
    /// cancels that per-instance request; callers can also use `cancel(instanceID:)`.
    @discardableResult
    public func refresh(instanceID: UUID) async throws -> UsageSnapshot {
        if let flight = flights[instanceID] {
            return try await awaitFlight(flight, instanceID: instanceID, ownsCleanup: false)
        }
        let token = UUID()
        let store = self.store, registry = self.registry, client = self.client
        let task = Task {
            try await Self.performRefresh(instanceID: instanceID, store: store, registry: registry, client: client)
        }
        let flight = Flight(token: token, task: task)
        flights[instanceID] = flight
        return try await awaitFlight(flight, instanceID: instanceID, ownsCleanup: true)
    }

    public func cancel(instanceID: UUID) { flights[instanceID]?.task.cancel() }

    public func isRefreshing(instanceID: UUID) -> Bool { flights[instanceID] != nil }

    private func awaitFlight(_ flight: Flight, instanceID: UUID, ownsCleanup: Bool) async throws -> UsageSnapshot {
        defer {
            if ownsCleanup, flights[instanceID]?.token == flight.token { flights[instanceID] = nil }
        }
        return try await withTaskCancellationHandler {
            try await flight.task.value
        } onCancel: {
            flight.task.cancel()
        }
    }

    private static func performRefresh(
        instanceID: UUID,
        store: AtomicSettingsStore,
        registry: AdapterRegistry,
        client: any HTTPClient
    ) async throws -> UsageSnapshot {
        let initial = try await store.read()
        guard let source = initial.instances.first(where: { $0.id == instanceID }) else { throw RefreshCoordinatorError.instanceNotFound }
        let adapter = try registry.adapter(for: source)
        let credential = try AdapterCredential(reference: source.credential)
        let identity = Identity(instance: source)
        let attemptedAt = Date()

        do {
            let output = try await adapter.fetch(credential: credential, using: client)
            try Task.checkCancellation()
            let snapshot = try persistedSnapshot(from: output, adapter: adapter, configuration: source.configuration)
            do {
                _ = try await store.update { document in
                    guard document.revision == initial.revision,
                          let index = document.instances.firstIndex(where: { $0.id == instanceID }),
                          Identity(instance: document.instances[index]) == identity else { throw RefreshCoordinatorError.staleResult }
                    document.instances[index].latestSnapshot = snapshot
                    document.instances[index].latestError = nil
                    document.instances[index].latestRefresh = .init(attemptedAt: attemptedAt, outcome: .succeeded)
                }
            } catch let error as StorageError {
                guard case .postRenameDurability = error else { throw error }
                let visible = try await store.read()
                guard let instance = visible.instances.first(where: { $0.id == instanceID }),
                      Identity(instance: instance) == identity,
                      snapshotsMatch(instance.latestSnapshot, snapshot),
                      instance.latestError == nil,
                      instance.latestRefresh?.outcome == .succeeded,
                      datesMatch(instance.latestRefresh?.attemptedAt, attemptedAt) else { throw error }
            }
            return snapshot
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let originalError = error
            let failure = safeFailure(for: error)
            do {
                _ = try await store.update { document in
                    guard document.revision == initial.revision,
                          let index = document.instances.firstIndex(where: { $0.id == instanceID }),
                          Identity(instance: document.instances[index]) == identity else { throw RefreshCoordinatorError.staleResult }
                    document.instances[index].latestError = failure
                    document.instances[index].latestRefresh = .init(attemptedAt: attemptedAt, outcome: .failed)
                    // latestSnapshot intentionally remains last-known-good.
                }
            } catch let stale as RefreshCoordinatorError {
                throw stale
            } catch let storage as StorageError {
                if case .postRenameDurability = storage {
                    let visible = try await store.read()
                    guard let instance = visible.instances.first(where: { $0.id == instanceID }),
                          Identity(instance: instance) == identity,
                          instance.latestError?.code == failure.code,
                          instance.latestError?.userMessage == failure.userMessage,
                          instance.latestRefresh?.outcome == .failed,
                          datesMatch(instance.latestRefresh?.attemptedAt, attemptedAt) else { throw storage }
                } else { throw storage }
            }
            throw originalError
        }
    }

    nonisolated static func persistedSnapshot(
        from output: [AdapterSnapshot],
        adapter: any ProviderAdapter,
        configuration: ProviderConfiguration?
    ) throws -> UsageSnapshot {
        let expectedStableID: String
        switch configuration {
        case .preset(.deepSeek): expectedStableID = ProviderIdentifiers.deepSeek
        case .preset(.kimiChina): expectedStableID = "kimi.cn.balance.CNY"
        case .preset(.kimiGlobal): expectedStableID = "kimi.global.balance.USD"
        case .generic: expectedStableID = ProviderIdentifiers.genericJSON
        case nil: throw RefreshCoordinatorError.invalidAdapterOutput
        }
        guard output.count == 1,
              output[0].stableID == expectedStableID,
              output[0].provenance.providerID == adapter.providerID else {
            throw RefreshCoordinatorError.invalidAdapterOutput
        }
        let metrics = output.flatMap(\.metrics).sorted { $0.id < $1.id }
        guard !metrics.isEmpty, Set(metrics.map(\.id)).count == metrics.count else {
            throw RefreshCoordinatorError.invalidAdapterOutput
        }
        return try UsageSnapshot(capturedAt: output.map(\.provenance.fetchedAt).max() ?? .now, metrics: metrics).normalized()
    }

    private static func datesMatch(_ lhs: Date?, _ rhs: Date) -> Bool {
        guard let lhs else { return false }
        return abs(lhs.timeIntervalSince(rhs)) < 0.01
    }

    private static func snapshotsMatch(_ lhs: UsageSnapshot?, _ rhs: UsageSnapshot) -> Bool {
        guard let lhs else { return false }
        return lhs.metrics == rhs.metrics && datesMatch(lhs.capturedAt, rhs.capturedAt)
    }

    private static func safeFailure(for error: Error) -> ProviderFailure {
        let code: String
        switch error {
        case AdapterError.unauthorized: code = "unauthorized"
        case AdapterError.forbidden: code = "forbidden"
        case AdapterError.insufficient: code = "insufficient"
        case AdapterError.rateLimited: code = "rate_limited"
        case AdapterError.serviceUnavailable: code = "service_unavailable"
        case AdapterError.responseTooLarge: code = "response_too_large"
        case AdapterError.unsafeRequest: code = "unsafe_request"
        case AdapterError.transport: code = "transport"
        case AdapterError.invalidResponse: code = "invalid_response"
        default: code = "refresh_failed"
        }
        return .init(code: code, userMessage: "Refresh failed")
    }

    private struct Identity: Equatable, Sendable {
        let providerID: String
        let configuration: ProviderConfiguration?
        let credential: CredentialReference
        init(instance: ProviderInstance) {
            providerID = instance.providerID; configuration = instance.configuration; credential = instance.credential
        }
    }
}
