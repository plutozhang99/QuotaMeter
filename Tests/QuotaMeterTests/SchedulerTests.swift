import Foundation
import Testing
@testable import QuotaMeterDomain
@testable import QuotaMeterAppCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private actor SchedulerClient: HTTPClient {
    struct Reply: Sendable { let status: Int; let headers: [String: String]; let data: Data }
    private var replies: [Reply]
    private let gate: SchedulerGate?
    private(set) var requests = 0
    private(set) var active = 0
    private(set) var maximumActive = 0
    init(_ replies: [Reply], gate: SchedulerGate? = nil) { self.replies = replies; self.gate = gate }
    func waitForRequests(_ count: Int) async { while requests < count { await Task.yield() } }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
        requests += 1; active += 1; maximumActive = max(maximumActive, active)
        defer { active -= 1 }
        if let gate { try await gate.pause() }
        let reply = replies.isEmpty ? Reply(status: 200, headers: [:], data: deepSeekSuccess) : replies.removeFirst()
        return .init(data: reply.data, response: HTTPURLResponse(url: request.url!, statusCode: reply.status,
                                                                 httpVersion: nil, headerFields: reply.headers)!)
    }
}

private actor SchedulerGate {
    private var arrivals = 0
    private var open = false
    func pause() async throws { arrivals += 1; while !open { try Task.checkCancellation(); await Task.yield() } }
    func waitForArrival() async { while arrivals == 0 { await Task.yield() } }
    func release() { open = true }
}

private final class TestWallClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    func now() -> Date { lock.withLock { value } }
    func advance(by interval: TimeInterval) { lock.withLock { value = value.addingTimeInterval(interval) } }
}

private actor TestSleeper {
    private var calls = 0
    private var permits = 0
    func sleep(until: Date) async throws {
        calls += 1
        while permits == 0 { try Task.checkCancellation(); await Task.yield() }
        permits -= 1
    }
    func waitForCall(_ count: Int) async { while calls < count { await Task.yield() } }
    func resume() { permits += 1 }
}

private enum SchedulerSleepError: Error { case injected }

private actor FailingOnceSleeper {
    private var calls = 0
    private var permits = 0
    func sleep(until: Date) async throws {
        calls += 1
        if calls == 1 { throw SchedulerSleepError.injected }
        while permits == 0 { try Task.checkCancellation(); await Task.yield() }
        permits -= 1
    }
    func waitForCall(_ count: Int) async { while calls < count { await Task.yield() } }
    func resume() { permits += 1 }
}

private actor AlwaysFailingSleeper {
    private(set) var calls = 0
    func sleep(until: Date) async throws {
        calls += 1
        throw SchedulerSleepError.injected
    }
    func waitForCall(_ count: Int) async { while calls < count { await Task.yield() } }
}

private actor RecoverySleeper {
    private var calls = 0
    private var permits = 0
    func sleep() async {
        calls += 1
        while permits == 0, !Task.isCancelled { await Task.yield() }
        if permits > 0 { permits -= 1 }
    }
    func waitForCall(_ count: Int) async { while calls < count { await Task.yield() } }
    func resume() { permits += 1 }
}

private actor CompletionRecorder {
    private(set) var ids: [UUID] = []
    func record(_ id: UUID) { ids.append(id) }
    func waitForCount(_ count: Int) async { while ids.count < count { await Task.yield() } }
}

private actor HoldingSleeper {
    private var entered = false
    private var released = false
    func sleep(until: Date) async throws {
        entered = true
        while !released { await Task.yield() } // deliberately ignores cancellation
    }
    func waitUntilEntered() async { while !entered { await Task.yield() } }
    func release() { released = true }
}

private actor UncancellableGate {
    private var entered = false
    private var released = false
    func wait() async {
        entered = true
        while !released { await Task.yield() }
    }
    func waitUntilEntered() async { while !entered { await Task.yield() } }
    func release() { released = true }
}

private actor BlockingSchedulerClient: HTTPClient {
    private let gate: UncancellableGate
    private(set) var requests = 0
    init(gate: UncancellableGate) { self.gate = gate }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
        requests += 1
        await gate.wait()
        return .init(data: deepSeekSuccess, response: HTTPURLResponse(url: request.url!, statusCode: 200,
                                                                      httpVersion: nil, headerFields: nil)!)
    }
}

private let deepSeekSuccess = Data(#"{"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"2.50","granted_balance":"0","topped_up_balance":"2.50"}]}"#.utf8)

private func schedulerStore(instances: [ProviderInstance]) async throws -> (AtomicSettingsStore, URL) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let store = AtomicSettingsStore(fileURL: directory.appendingPathComponent(ProductConstants.settingsFileName))
    _ = try await store.replace(with: SettingsDocument(instances: instances))
    return (store, directory)
}

private func scheduledInstance(id: UUID = UUID(), schedule: RefreshSchedule? = nil) -> ProviderInstance {
    .init(id: id, providerID: ProviderIdentifiers.deepSeek, displayName: "DeepSeek", credential: .apiKey(value: "secret"),
          configuration: .preset(.deepSeek), refreshSchedule: schedule)
}

@Suite(.serialized) struct SchedulerTests {
    @Test func v3MigrationIsExplicitAndExistingInstancesAreDueWithoutInventedHistory() throws {
        let id = UUID()
        let current = SettingsDocument(instances: [scheduledInstance(id: id)])
        var object = try #require(JSONSerialization.jsonObject(with: DocumentCodec.encoder().encode(current)) as? [String: Any])
        object["schemaVersion"] = 3
        if var instances = object["instances"] as? [[String: Any]] {
            instances[0].removeValue(forKey: "refreshSchedule"); object["instances"] = instances
        }
        let migrated = try SequentialDocumentMigrator().decode(JSONSerialization.data(withJSONObject: object))
        #expect(migrated.schemaVersion == 5)
        #expect(migrated.instances[0].refreshSchedule == nil)
        #expect(RefreshSchedulePolicy.decision(for: nil, trigger: .automatic, now: Date(timeIntervalSince1970: 100)) == .refresh)
    }

    @Test func policyHasFixedIntervalBoundedDeterministicBackoffAndManualOverrides() {
        let now = Date(timeIntervalSince1970: 1_000)
        #expect(RefreshSchedulePolicy.success(at: now).nextAutomaticRefreshAt == now.addingTimeInterval(1_800))
        let first = RefreshSchedulePolicy.failure(AdapterError.transport, previous: nil, at: now, jitter: 0)
        #expect(first.retryAttempt == 1)
        #expect(first.nextAutomaticRefreshAt == now.addingTimeInterval(45))
        var state = first
        for _ in 0..<20 { state = RefreshSchedulePolicy.failure(AdapterError.transport, previous: state, at: now, jitter: 1) }
        #expect(state.nextAutomaticRefreshAt == now.addingTimeInterval(900))
        let hostile = RefreshSchedulePolicy.failure(AdapterError.transport,
            previous: .init(retryAttempt: .max), at: now, jitter: 1)
        #expect(hostile.retryAttempt == SchemaConstants.maximumRetryAttempt)
        #expect(throws: SchemaError.invalidRefreshSchedule) {
            try SettingsDocument(instances: [scheduledInstance(schedule: .init(retryAttempt: .max))]).validated()
        }

        let cooldown = RefreshSchedulePolicy.failure(AdapterError.rateLimited(retryAfter: .seconds(120)), previous: nil, at: now, jitter: 0.5)
        #expect(cooldown.serverCooldownUntil == now.addingTimeInterval(120))
        #expect(cooldown.nextAutomaticRefreshAt == now.addingTimeInterval(120))
        #expect(RefreshSchedulePolicy.decision(for: cooldown, trigger: .manual, now: now) == .wait(until: now.addingTimeInterval(120)))

        let permanent = RefreshSchedulePolicy.failure(AdapterError.unauthorized, previous: nil, at: now, jitter: 0.5)
        #expect(permanent.automaticBlocked)
        #expect(RefreshSchedulePolicy.decision(for: permanent, trigger: .automatic, now: now) == .automaticBlocked)
        #expect(RefreshSchedulePolicy.decision(for: permanent, trigger: .manual, now: now) == .refresh)
    }

    @Test func retryAfterIsPersistedManualHonorsItAndRelaunchDoesNotRecompute() async throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let id = UUID(); let (store, directory) = try await schedulerStore(instances: [scheduledInstance(id: id)])
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = SchedulerClient([.init(status: 429, headers: ["Retry-After": "120"], data: Data())])
        let timing = RefreshTiming(now: { now }, sleepUntil: { _ in }, jitter: { 0 })
        let coordinator = RefreshCoordinator(store: store, client: client, timing: timing)
        await #expect(throws: AdapterError.rateLimited(retryAfter: .seconds(120))) {
            try await coordinator.refresh(instanceID: id, trigger: .automatic)
        }
        let persisted = try #require(try await store.read().instances[0].refreshSchedule)
        #expect(persisted.serverCooldownUntil == now.addingTimeInterval(120))
        #expect(persisted.nextAutomaticRefreshAt == now.addingTimeInterval(120))
        await #expect(throws: RefreshCoordinatorError.serverCooldown(until: now.addingTimeInterval(120))) {
            try await RefreshCoordinator(store: store, client: client, timing: RefreshTiming(now: { now }, sleepUntil: { _ in }, jitter: { 1 }))
                .refresh(instanceID: id)
        }
        #expect(await client.requests == 1)
        #expect(try await store.read().instances[0].refreshSchedule == persisted)
    }

    @Test func distinctInstancesAreGloballySerializedAtOneAndSameInstanceStillJoins() async throws {
        let firstID = UUID(), secondID = UUID()
        let (store, directory) = try await schedulerStore(instances: [scheduledInstance(id: firstID), scheduledInstance(id: secondID)])
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = SchedulerGate()
        let client = SchedulerClient([], gate: gate)
        let coordinator = RefreshCoordinator(store: store, client: client)
        let first = Task { try await coordinator.refresh(instanceID: firstID) }
        await gate.waitForArrival()
        let joined = Task { try await coordinator.refresh(instanceID: firstID) }
        let second = Task { try await coordinator.refresh(instanceID: secondID) }
        for _ in 0..<20 { await Task.yield() }
        #expect(await client.requests == 1)
        await gate.release()
        _ = try await (first.value, joined.value, second.value)
        #expect(await client.requests == 2)
        #expect(await client.maximumActive == 1)
    }

    @Test func staleCatchUpRefreshesOnlyDueAvailableInstances() async throws {
        let now = Date(timeIntervalSince1970: 20_000)
        let due = UUID(), future = UUID(), blocked = UUID()
        let instances = [
            scheduledInstance(id: due),
            scheduledInstance(id: future, schedule: .init(nextAutomaticRefreshAt: now.addingTimeInterval(10))),
            scheduledInstance(id: blocked, schedule: .init(automaticBlocked: true)),
        ]
        let (store, directory) = try await schedulerStore(instances: instances)
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = SchedulerClient([])
        let timing = RefreshTiming(now: { now }, sleepUntil: { _ in }, jitter: { 0.5 })
        let coordinator = RefreshCoordinator(store: store, client: client, timing: timing)
        let completion = CompletionRecorder()
        let scheduler = AutomaticRefreshScheduler(store: store, coordinator: coordinator, timing: timing,
            completionHandler: { id in await completion.record(id) })
        // `start`, not a direct catchUp call, models the unconditional launch hook.
        await scheduler.start()
        await completion.waitForCount(1)
        #expect(await client.requests == 1)
        let document = try await store.read()
        #expect(document.instances.first(where: { $0.id == due })?.latestRefresh?.outcome == .succeeded)
        #expect(document.instances.first(where: { $0.id == future })?.latestRefresh == nil)
        #expect(document.instances.first(where: { $0.id == blocked })?.latestRefresh == nil)
        #expect(await completion.ids == [due])
        await scheduler.stop()
    }

    @Test func startDrivesInjectedTimerAndReportsAutomaticCompletion() async throws {
        let initial = Date(timeIntervalSince1970: 30_000)
        let clock = TestWallClock(initial), sleeper = TestSleeper(), completion = CompletionRecorder()
        let id = UUID()
        let (store, directory) = try await schedulerStore(instances: [
            scheduledInstance(id: id, schedule: .init(nextAutomaticRefreshAt: initial.addingTimeInterval(10))),
        ])
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = SchedulerClient([])
        let timing = RefreshTiming(now: { clock.now() }, sleepUntil: { try await sleeper.sleep(until: $0) }, jitter: { 0.5 })
        let coordinator = RefreshCoordinator(store: store, client: client, timing: timing)
        let scheduler = AutomaticRefreshScheduler(store: store, coordinator: coordinator, timing: timing,
            completionHandler: { id in await completion.record(id) })
        await scheduler.start()
        await sleeper.waitForCall(1)
        #expect(await client.requests == 0)
        clock.advance(by: 10); await sleeper.resume()
        await completion.waitForCount(1)
        #expect(await client.requests == 1)
        #expect(await completion.ids == [id])
        await scheduler.stop()
    }

    @Test func persistedEarlierDeadlineInterruptsSleepingTimer() async throws {
        let now = Date(timeIntervalSince1970: 32_000)
        let clock = TestWallClock(now), sleeper = TestSleeper(), completion = CompletionRecorder()
        let id = UUID()
        let (store, directory) = try await schedulerStore(instances: [
            scheduledInstance(id: id, schedule: .init(nextAutomaticRefreshAt: now.addingTimeInterval(600))),
        ])
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = SchedulerClient([])
        let timing = RefreshTiming(now: { clock.now() }, sleepUntil: { try await sleeper.sleep(until: $0) }, jitter: { 0.5 })
        let scheduler = AutomaticRefreshScheduler(store: store,
            coordinator: RefreshCoordinator(store: store, client: client, timing: timing), timing: timing,
            completionHandler: { id in await completion.record(id) })
        await scheduler.start()
        await sleeper.waitForCall(1)
        _ = try await store.update { document in
            document.instances[0].refreshSchedule = .init(nextAutomaticRefreshAt: now)
        }
        await scheduler.reschedule()
        await completion.waitForCount(1)
        #expect(await client.requests == 1)
        #expect(await completion.ids == [id])
        await scheduler.stop()
    }

    @Test func lifecycleLatchesRescheduleAfterSchedulerStartBeforeRunning() async throws {
        let now = Date(timeIntervalSince1970: 32_500)
        let clock = TestWallClock(now), sleeper = TestSleeper(), checkpoint = UncancellableGate()
        let completion = CompletionRecorder(), id = UUID()
        let (store, directory) = try await schedulerStore(instances: [
            scheduledInstance(id: id, schedule: .init(nextAutomaticRefreshAt: now.addingTimeInterval(600))),
        ])
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = SchedulerClient([])
        let timing = RefreshTiming(now: { clock.now() }, sleepUntil: { try await sleeper.sleep(until: $0) }, jitter: { 0.5 })
        let scheduler = AutomaticRefreshScheduler(store: store,
            coordinator: RefreshCoordinator(store: store, client: client, timing: timing), timing: timing)
        let lifecycle = AutomaticRefreshApplicationLifecycle(scheduler: scheduler,
            postStartCheckpoint: { await checkpoint.wait() })
        let launching = Task {
            await lifecycle.launch(completionHandler: { id in await completion.record(id) })
        }
        await checkpoint.waitUntilEntered()
        await sleeper.waitForCall(1)
        _ = try await store.update { document in
            document.instances[0].refreshSchedule = .init(nextAutomaticRefreshAt: now)
        }
        await lifecycle.reschedule()
        #expect(await client.requests == 0)
        await checkpoint.release()
        await launching.value
        await completion.waitForCount(1)
        #expect(await client.requests == 1)
        #expect(await completion.ids == [id])
        await lifecycle.shutdown()
    }

    @Test func transientStoreReadFailureRetriesOnInjectedDeadline() async throws {
        let initial = Date(timeIntervalSince1970: 32_750)
        let clock = TestWallClock(initial), sleeper = TestSleeper(), completion = CompletionRecorder()
        let id = UUID()
        let (store, directory) = try await schedulerStore(instances: [
            scheduledInstance(id: id, schedule: .init(nextAutomaticRefreshAt: initial.addingTimeInterval(10))),
        ])
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent(ProductConstants.settingsFileName)
        let originalData = try Data(contentsOf: fileURL)
        let client = SchedulerClient([])
        let timing = RefreshTiming(now: { clock.now() }, sleepUntil: { try await sleeper.sleep(until: $0) }, jitter: { 0.5 })
        let scheduler = AutomaticRefreshScheduler(store: store,
            coordinator: RefreshCoordinator(store: store, client: client, timing: timing), timing: timing,
            completionHandler: { id in await completion.record(id) })
        await scheduler.start()
        await sleeper.waitForCall(1)
        try Data("{".utf8).write(to: fileURL, options: .atomic)
        clock.advance(by: 10)
        await sleeper.resume()
        await sleeper.waitForCall(2)
        #expect(await scheduler.lifecycleState() == .running)
        #expect(await client.requests == 0)
        try originalData.write(to: fileURL, options: .atomic)
        clock.advance(by: 1)
        await sleeper.resume()
        await completion.waitForCount(1)
        #expect(await client.requests == 1)
        await scheduler.stop()
    }

    @Test func stopStartStopUsesFreshGenerations() async throws {
        let now = Date(timeIntervalSince1970: 32_900), sleeper = TestSleeper()
        let (store, directory) = try await schedulerStore(instances: [
            scheduledInstance(schedule: .init(nextAutomaticRefreshAt: now.addingTimeInterval(600))),
        ])
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = SchedulerClient([])
        let timing = RefreshTiming(now: { now }, sleepUntil: { try await sleeper.sleep(until: $0) }, jitter: { 0.5 })
        let scheduler = AutomaticRefreshScheduler(store: store,
            coordinator: RefreshCoordinator(store: store, client: client, timing: timing), timing: timing)
        await scheduler.start()
        await sleeper.waitForCall(1)
        await scheduler.stop()
        #expect(await scheduler.lifecycleState() == .stopped)
        await scheduler.start()
        await sleeper.waitForCall(2)
        #expect(await scheduler.lifecycleState() == .running)
        await scheduler.stop()
        #expect(await scheduler.lifecycleState() == .stopped)
        #expect(await client.requests == 0)
    }

    @Test func nonCancellationSleepErrorRetriesWithoutStrandingRunningLifecycle() async throws {
        let initial = Date(timeIntervalSince1970: 33_000)
        let clock = TestWallClock(initial), sleeper = FailingOnceSleeper(), recovery = RecoverySleeper()
        let completion = CompletionRecorder(), id = UUID()
        let (store, directory) = try await schedulerStore(instances: [
            scheduledInstance(id: id, schedule: .init(nextAutomaticRefreshAt: initial.addingTimeInterval(10))),
        ])
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = SchedulerClient([])
        let timing = RefreshTiming(now: { clock.now() }, sleepUntil: { try await sleeper.sleep(until: $0) },
            sleepForRecovery: { await recovery.sleep() }, jitter: { 0.5 })
        let scheduler = AutomaticRefreshScheduler(store: store,
            coordinator: RefreshCoordinator(store: store, client: client, timing: timing), timing: timing,
            completionHandler: { id in await completion.record(id) })
        await scheduler.start()
        await recovery.waitForCall(1)
        #expect(await scheduler.lifecycleState() == .running)
        await recovery.resume()
        await sleeper.waitForCall(2)
        clock.advance(by: 10)
        await sleeper.resume()
        await completion.waitForCount(1)
        #expect(await client.requests == 1)
        await scheduler.stop()
    }

    @Test func persistentSleepFailuresArePacedByDistinctRecoveryDelay() async throws {
        let now = Date(timeIntervalSince1970: 33_500)
        let sleeper = AlwaysFailingSleeper(), recovery = RecoverySleeper()
        let (store, directory) = try await schedulerStore(instances: [
            scheduledInstance(schedule: .init(nextAutomaticRefreshAt: now.addingTimeInterval(600))),
        ])
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = SchedulerClient([])
        let timing = RefreshTiming(now: { now }, sleepUntil: { try await sleeper.sleep(until: $0) },
            sleepForRecovery: { await recovery.sleep() }, jitter: { 0.5 })
        let scheduler = AutomaticRefreshScheduler(store: store,
            coordinator: RefreshCoordinator(store: store, client: client, timing: timing), timing: timing)
        await scheduler.start()
        await sleeper.waitForCall(1)
        await recovery.waitForCall(1)
        for _ in 0..<100 { await Task.yield() }
        #expect(await sleeper.calls == 1)
        #expect(await scheduler.lifecycleState() == .running)

        await recovery.resume()
        await sleeper.waitForCall(2)
        await recovery.waitForCall(2)
        for _ in 0..<100 { await Task.yield() }
        #expect(await sleeper.calls == 2)
        #expect(await scheduler.lifecycleState() == .running)
        #expect(await client.requests == 0)
        await scheduler.stop()
        #expect(await scheduler.lifecycleState() == .stopped)
    }

    @Test func independentlyThrownCancellationErrorUsesPacedRecovery() async throws {
        let now = Date(timeIntervalSince1970: 33_750), recovery = RecoverySleeper()
        let (store, directory) = try await schedulerStore(instances: [
            scheduledInstance(schedule: .init(nextAutomaticRefreshAt: now.addingTimeInterval(600))),
        ])
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = SchedulerClient([])
        let timing = RefreshTiming(now: { now }, sleepUntil: { _ in throw CancellationError() },
            sleepForRecovery: { await recovery.sleep() }, jitter: { 0.5 })
        let scheduler = AutomaticRefreshScheduler(store: store,
            coordinator: RefreshCoordinator(store: store, client: client, timing: timing), timing: timing)
        await scheduler.start()
        await recovery.waitForCall(1)
        #expect(await scheduler.lifecycleState() == .running)
        #expect(await client.requests == 0)
        await scheduler.stop()
        #expect(await scheduler.lifecycleState() == .stopped)
    }

    @Test func suspendedApplicationLaunchCannotStartAfterShutdown() async throws {
        let now = Date(timeIntervalSince1970: 34_000), checkpoint = UncancellableGate()
        let (store, directory) = try await schedulerStore(instances: [scheduledInstance()])
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = SchedulerClient([])
        let scheduler = AutomaticRefreshScheduler(store: store, coordinator: RefreshCoordinator(store: store, client: client),
            timing: .init(now: { now }, sleepUntil: { _ in }, jitter: { 0.5 }))
        let lifecycle = AutomaticRefreshApplicationLifecycle(scheduler: scheduler,
            launchCheckpoint: { await checkpoint.wait() })
        let launch = Task { await lifecycle.launch(completionHandler: nil) }
        await checkpoint.waitUntilEntered()
        await lifecycle.shutdown()
        await checkpoint.release(); await launch.value
        #expect(await scheduler.lifecycleState() == .stopped)
        #expect(await client.requests == 0)
    }

    @Test func startDuringSuspendedStopCannotRestartUntilStopCompletes() async throws {
        let now = Date(timeIntervalSince1970: 35_000), sleeper = HoldingSleeper()
        let (store, directory) = try await schedulerStore(instances: [
            scheduledInstance(schedule: .init(nextAutomaticRefreshAt: now.addingTimeInterval(60))),
        ])
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = SchedulerClient([])
        let timing = RefreshTiming(now: { now }, sleepUntil: { try await sleeper.sleep(until: $0) }, jitter: { 0.5 })
        let scheduler = AutomaticRefreshScheduler(store: store,
            coordinator: RefreshCoordinator(store: store, client: client, timing: timing), timing: timing)
        await scheduler.start(); await sleeper.waitUntilEntered()
        let stopping = Task { await scheduler.stop() }
        while await scheduler.lifecycleState() != .stopping { await Task.yield() }
        await scheduler.start()
        #expect(await scheduler.lifecycleState() == .stopping)
        await sleeper.release(); await stopping.value
        #expect(await scheduler.lifecycleState() == .stopped)
        #expect(await client.requests == 0)
    }

    @Test func stopRacingCatchUpIsQuiescentAndCancellationPreservesSchedule() async throws {
        let now = Date(timeIntervalSince1970: 40_000), id = UUID()
        let prior = RefreshSchedule(nextAutomaticRefreshAt: now)
        let (store, directory) = try await schedulerStore(instances: [scheduledInstance(id: id, schedule: prior)])
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = SchedulerGate(), client = SchedulerClient([], gate: gate)
        let timing = RefreshTiming(now: { now }, sleepUntil: { _ in try await Task.sleep(for: .seconds(60)) }, jitter: { 0.5 })
        let coordinator = RefreshCoordinator(store: store, client: client, timing: timing)
        let scheduler = AutomaticRefreshScheduler(store: store, coordinator: coordinator, timing: timing)
        await scheduler.start(); await gate.waitForArrival()
        let stopping = Task { await scheduler.stop() }
        await stopping.value
        await scheduler.catchUp()
        #expect(await client.requests == 1)
        let instance = try await store.read().instances[0]
        #expect(instance.refreshSchedule == prior)
        #expect(instance.latestRefresh == nil)
    }

    @Test func cancelledArbiterWaiterFinishesBeforePermitAndDoesNotBlockQueue() async throws {
        let firstID = UUID(), cancelledID = UUID(), finalID = UUID()
        let (store, directory) = try await schedulerStore(instances: [
            scheduledInstance(id: firstID), scheduledInstance(id: cancelledID), scheduledInstance(id: finalID),
        ])
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = SchedulerGate(), client = SchedulerClient([], gate: gate)
        let coordinator = RefreshCoordinator(store: store, client: client)
        let first = Task { try await coordinator.refresh(instanceID: firstID) }
        await gate.waitForArrival()
        let cancelled = Task { try await coordinator.refresh(instanceID: cancelledID) }
        for _ in 0..<20 { await Task.yield() }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(await client.requests == 1)
        await gate.release(); _ = try await first.value
        _ = try await coordinator.refresh(instanceID: finalID)
        #expect(await client.requests == 2)
    }

    @Test func manyCancelledArbiterWaitersAreRemovedBeforeRelease() async throws {
        let firstID = UUID(), waiterIDs = (0..<50).map { _ in UUID() }, finalID = UUID()
        let instances = ([firstID] + waiterIDs + [finalID]).map { scheduledInstance(id: $0) }
        let (store, directory) = try await schedulerStore(instances: instances)
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = SchedulerGate(), client = SchedulerClient([], gate: gate)
        let coordinator = RefreshCoordinator(store: store, client: client)
        let first = Task { try await coordinator.refresh(instanceID: firstID) }
        await gate.waitForArrival()
        let waiters = waiterIDs.map { id in Task { try await coordinator.refresh(instanceID: id) } }
        for _ in 0..<50 { await Task.yield() }
        for waiter in waiters { waiter.cancel() }
        for waiter in waiters { await #expect(throws: CancellationError.self) { try await waiter.value } }
        #expect(await client.requests == 1)
        await gate.release(); _ = try await first.value
        _ = try await coordinator.refresh(instanceID: finalID)
        #expect(await client.requests == 2)
    }

    @Test func cancelAndWaitClosesAdmissionUntilConcurrentFlightIsJoined() async throws {
        let firstID = UUID(), rejectedID = UUID(), laterID = UUID()
        let (store, directory) = try await schedulerStore(instances: [
            scheduledInstance(id: firstID), scheduledInstance(id: rejectedID), scheduledInstance(id: laterID),
        ])
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = UncancellableGate(), client = BlockingSchedulerClient(gate: gate)
        let coordinator = RefreshCoordinator(store: store, client: client)
        let first = Task { try await coordinator.refresh(instanceID: firstID) }
        await gate.waitUntilEntered()
        let draining = Task { await coordinator.cancelAllAndWait() }
        while await coordinator.isAcceptingRefreshes() { await Task.yield() }
        await #expect(throws: RefreshCoordinatorError.shuttingDown) {
            try await coordinator.refresh(instanceID: rejectedID)
        }
        #expect(await client.requests == 1)
        await gate.release(); await draining.value
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(await coordinator.isAcceptingRefreshes())
        _ = try await coordinator.refresh(instanceID: laterID)
        #expect(await client.requests == 2)
    }

    @Test func absoluteHTTPDateRetryAfterBecomesPersistedDeadline() async throws {
        let now = Date(timeIntervalSince1970: 784_111_777) // before Sun, 06 Nov 1994 08:49:37 GMT
        let deadline = Date(timeIntervalSince1970: 784_111_777 + 120)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        let header = formatter.string(from: deadline)
        let id = UUID(), (store, directory) = try await schedulerStore(instances: [scheduledInstance(id: id)])
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = SchedulerClient([.init(status: 503, headers: ["Retry-After": header], data: Data())])
        let coordinator = RefreshCoordinator(store: store, client: client,
            timing: .init(now: { now }, sleepUntil: { _ in }, jitter: { 0 }))
        await #expect(throws: AdapterError.serviceUnavailable(status: 503, retryAfter: .date(deadline))) {
            try await coordinator.refresh(instanceID: id, trigger: .automatic)
        }
        let schedule = try #require(try await store.read().instances[0].refreshSchedule)
        #expect(schedule.serverCooldownUntil == deadline)
        #expect(schedule.nextAutomaticRefreshAt == deadline)
    }

    @Test func status502IsTransientAndInvalidResultsArePermanent() {
        #expect(RequestSafety.classifyHTTP(status: 502, retryAfter: nil) == .serviceUnavailable(status: 502, retryAfter: nil))
        #expect(RefreshSchedulePolicy.isRetryable(AdapterError.serviceUnavailable(status: 502, retryAfter: nil)))
        #expect(!RefreshSchedulePolicy.isRetryable(AdapterError.invalidResponse(.malformedJSON)))
        #expect(!RefreshSchedulePolicy.isRetryable(AdapterError.forbidden))
    }
}
