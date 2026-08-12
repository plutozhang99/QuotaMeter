import Foundation
import Testing
@testable import QuotaMeterDomain
@testable import QuotaMeterAppCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private actor ScriptedClient: HTTPClient {
    typealias Handler = @Sendable (URLRequest) async throws -> (Int, Data)
    private let handler: Handler
    private(set) var requests = 0
    init(_ handler: @escaping Handler) { self.handler = handler }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
        requests += 1
        let (status, data) = try await handler(request)
        guard data.count <= maximumResponseBytes else { throw HTTPClientError.responseTooLarge }
        return .init(data: data, response: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

private actor Gate {
    private var started = false
    private var released = false
    func waitUntilStarted() async { while !started { await Task.yield() } }
    func markStartedAndWait() async throws {
        started = true
        while !released { try Task.checkCancellation(); await Task.yield() }
    }
    func release() { released = true }
}

private func temporaryStore() -> (AtomicSettingsStore, URL) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    return (AtomicSettingsStore(fileURL: directory.appendingPathComponent(ProductConstants.settingsFileName)), directory)
}

private func response(for url: URL) -> Data {
    switch url.host {
    case "api.deepseek.com":
        Data(#"{"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"2.50","granted_balance":"0","topped_up_balance":"2.50"},{"currency":"CNY","total_balance":"9.75","granted_balance":"1","topped_up_balance":"8.75"}]}"#.utf8)
    case "api.moonshot.cn", "api.moonshot.ai":
        Data(#"{"code":0,"status":true,"data":{"available_balance":3.125,"voucher_balance":1,"cash_balance":2.125}}"#.utf8)
    default:
        Data(#"{"ignored":999999999999999999999999999999999999999999999999999999999999999999999,"data":{"balance":4.5,"unit":"credits"}}"#.utf8)
    }
}

@Suite(.serialized) struct RefreshTests {
    @Test func registryFailsClosedOnIdentityMismatchAndInvalidGenericWithoutRequests() async throws {
        let client = ScriptedClient { _ in (200, Data()) }
        let mismatch = ProviderInstance(providerID: ProviderIdentifiers.kimiChina, displayName: "Mismatch",
            credential: .apiKey(value: "secret"), configuration: .preset(.deepSeek))
        #expect(throws: AdapterRegistryError.providerIdentityMismatch(expected: ProviderIdentifiers.deepSeek, actual: ProviderIdentifiers.kimiChina)) {
            try AdapterRegistry().adapter(for: mismatch)
        }
        #expect(throws: SchemaError.providerIdentityMismatch) { try SettingsDocument(instances: [mismatch]).validated() }
        let invalidGeneric = GenericProviderConfiguration(name: "Bad", url: URL(string: "http://unsafe.test")!, valuePath: "$.x", unit: "x")
        #expect(throws: AdapterRegistryError.invalidConfiguration) { try AdapterRegistry().adapter(for: .generic(invalidGeneric)) }
        #expect(await client.requests == 0)
    }

    @Test func endToEndSaveReloadRefreshAllAdapters() async throws {
        let configurations: [(String, ProviderConfiguration)] = [
            (ProviderIdentifiers.deepSeek, .preset(.deepSeek)),
            (ProviderIdentifiers.kimiChina, .preset(.kimiChina)),
            (ProviderIdentifiers.kimiGlobal, .preset(.kimiGlobal)),
            (ProviderIdentifiers.genericJSON, .generic(.init(name: "Generic", url: URL(string: "https://generic.test/balance")!,
                valuePath: "$.data.balance", unitPath: "$.data.unit"))),
        ]
        for (providerID, configuration) in configurations {
            let (store, directory) = temporaryStore(); defer { try? FileManager.default.removeItem(at: directory) }
            let id = UUID()
            _ = try await store.replace(with: SettingsDocument(instances: [.init(id: id, providerID: providerID, displayName: providerID,
                credential: .apiKey(value: "fixture-key"), configuration: configuration)]))
            #expect(try await store.read().instances[0].configuration == configuration)
            let client = ScriptedClient { request in (200, response(for: request.url!)) }
            _ = try await RefreshCoordinator(store: store, client: client).refresh(instanceID: id)
            let reloaded = try await store.read().instances[0]
            #expect(reloaded.latestRefresh?.outcome == .succeeded)
            #expect(reloaded.latestError == nil)
            #expect(reloaded.latestSnapshot?.metrics.isEmpty == false)
            if providerID == ProviderIdentifiers.deepSeek {
                #expect(reloaded.latestSnapshot?.metrics.map(\.id) == ["total:CNY", "total:USD"])
                #expect(reloaded.latestSnapshot?.metrics.count == 2)
            }
        }
    }

    @Test func inFlightEditAndDeleteRejectStaleResults() async throws {
        for delete in [false, true] {
            let (store, directory) = temporaryStore(); defer { try? FileManager.default.removeItem(at: directory) }
            let id = UUID()
            _ = try await store.replace(with: SettingsDocument(instances: [.init(id: id, providerID: ProviderIdentifiers.deepSeek,
                displayName: "DeepSeek", credential: .apiKey(value: "key"), configuration: .preset(.deepSeek))]))
            let gate = Gate()
            let client = ScriptedClient { request in try await gate.markStartedAndWait(); return (200, response(for: request.url!)) }
            let task = Task { try await RefreshCoordinator(store: store, client: client).refresh(instanceID: id) }
            await gate.waitUntilStarted()
            _ = try await store.update { document in
                if delete { document.instances.removeAll() }
                else {
                    document.instances[0].providerID = ProviderIdentifiers.kimiChina
                    document.instances[0].configuration = .preset(.kimiChina)
                }
            }
            await gate.release()
            await #expect(throws: RefreshCoordinatorError.staleResult) { try await task.value }
            let current = try await store.read()
            #expect(current.instances.first?.latestSnapshot == nil)
        }
    }

    @Test func failureRetainsLastKnownAndWritesOnlyRedactedTypedError() async throws {
        let (store, directory) = temporaryStore(); defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        let old = UsageSnapshot(capturedAt: Date(timeIntervalSince1970: 10), metrics: [.init(id: "old", label: "Old", value: .count(decimal: "1", unit: "x"))])
        _ = try await store.replace(with: SettingsDocument(instances: [.init(id: id, providerID: ProviderIdentifiers.deepSeek,
            displayName: "DeepSeek", credential: .apiKey(value: "secret-canary"), configuration: .preset(.deepSeek), latestSnapshot: old)]))
        let client = ScriptedClient { _ in (401, Data("secret-canary echoed".utf8)) }
        await #expect(throws: AdapterError.unauthorized) { try await RefreshCoordinator(store: store, client: client).refresh(instanceID: id) }
        let current = try await store.read().instances[0]
        #expect(current.latestSnapshot == old)
        #expect(current.latestRefresh?.outcome == .failed)
        #expect(current.latestError?.code == "unauthorized")
        #expect(current.latestError?.userMessage == "Refresh failed")
        #expect(!String(describing: current.latestError).contains("secret-canary"))
    }

    @Test func cancellationPropagatesAndDoesNotWriteFailure() async throws {
        let (store, directory) = temporaryStore(); defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        _ = try await store.replace(with: SettingsDocument(instances: [.init(id: id, providerID: ProviderIdentifiers.deepSeek,
            displayName: "DeepSeek", credential: .apiKey(value: "key"), configuration: .preset(.deepSeek))]))
        let gate = Gate()
        let client = ScriptedClient { _ in try await gate.markStartedAndWait(); throw CancellationError() }
        let task = Task { try await RefreshCoordinator(store: store, client: client).refresh(instanceID: id) }
        await gate.waitUntilStarted(); task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        let current = try await store.read().instances[0]
        #expect(current.latestError == nil)
        #expect(current.latestRefresh?.outcome != .failed)
        #expect(current.latestSnapshot == nil)
    }

    @Test func simultaneousSameInstanceRefreshIsDeduplicated() async throws {
        let (store, directory) = temporaryStore(); defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        _ = try await store.replace(with: SettingsDocument(instances: [.init(id: id, providerID: ProviderIdentifiers.deepSeek,
            displayName: "DeepSeek", credential: .apiKey(value: "key"), configuration: .preset(.deepSeek))]))
        let gate = Gate()
        let client = ScriptedClient { request in try await gate.markStartedAndWait(); return (200, response(for: request.url!)) }
        let coordinator = RefreshCoordinator(store: store, client: client)
        let first = Task { try await coordinator.refresh(instanceID: id) }
        await gate.waitUntilStarted()
        let second = Task { try await coordinator.refresh(instanceID: id) }
        await Task.yield()
        #expect(await client.requests == 1)
        await gate.release()
        #expect(try await first.value == second.value)
        #expect(await client.requests == 1)
    }

    @Test func refreshReconcilesPostRenameDurabilityAndValidatesProvenanceIDs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(ProductConstants.settingsFileName)
        let id = UUID()
        let rule = AlertRule(metricID: "total:USD", comparator: .atOrBelow,
            threshold: .money(decimal: try ExactDecimal("100"), currency: "USD", unit: "balance"))
        _ = try await AtomicSettingsStore(fileURL: url).replace(with: SettingsDocument(instances: [.init(id: id,
            providerID: ProviderIdentifiers.deepSeek, displayName: "DeepSeek", credential: .apiKey(value: "key"), configuration: .preset(.deepSeek), alertRule: rule)]))
        let uncertainStore = AtomicSettingsStore(fileURL: url, directorySync: { _ in
            throw StorageError.postRenameDurability(operation: "sync-directory", code: 5)
        })
        let client = ScriptedClient { request in (200, response(for: request.url!)) }
        _ = try await RefreshCoordinator(store: uncertainStore, client: client).refresh(instanceID: id)
        let reconciled = try await uncertainStore.read().instances[0]
        #expect(reconciled.latestRefresh?.outcome == .succeeded)
        #expect(reconciled.latestAlertEpisode?.ruleID == rule.id)
        #expect(reconciled.latestAlertEpisode?.delivery == .suppressed(.appDisabled))

        let metric = UsageMetric(id: "x", label: "X", value: .count(decimal: "1", unit: "x"))
        let wrongStable = AdapterSnapshot(stableID: "wrong", metrics: [metric], provenance: .init(providerID: ProviderIdentifiers.deepSeek,
            endpoint: DeepSeekBalanceAdapter.endpoint, fetchedAt: .now))
        #expect(throws: RefreshCoordinatorError.invalidAdapterOutput) {
            try RefreshCoordinator.persistedSnapshot(from: [wrongStable], adapter: DeepSeekBalanceAdapter(), configuration: .preset(.deepSeek))
        }
        let wrongProvenance = AdapterSnapshot(stableID: ProviderIdentifiers.deepSeek, metrics: [metric], provenance: .init(providerID: "wrong",
            endpoint: DeepSeekBalanceAdapter.endpoint, fetchedAt: .now))
        #expect(throws: RefreshCoordinatorError.invalidAdapterOutput) {
            try RefreshCoordinator.persistedSnapshot(from: [wrongProvenance], adapter: DeepSeekBalanceAdapter(), configuration: .preset(.deepSeek))
        }
    }

    @Test func unrelatedHugeNumberDoesNotBlockSelectedGenericValue() async throws {
        let configuration = GenericProviderConfiguration(name: "Selected", url: URL(string: "https://generic.test")!,
            valuePath: "$.data.balance", unitPath: "$.data.unit")
        let adapter = GenericJSONAdapter(configuration: configuration)
        let result = try await adapter.fetch(credential: .init(apiKey: "key"), using: ScriptedClient { request in (200, response(for: request.url!)) })
        #expect(result[0].metrics[0].value == .count(decimal: "4.5", unit: "credits"))
    }
}
