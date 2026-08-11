import Foundation
import QuotaMeterDomain

public enum RefreshTrigger: Sendable { case manual, automatic }

public enum RefreshScheduleDecision: Equatable, Sendable {
    case refresh
    case wait(until: Date)
    case automaticBlocked
}

/// Pure scheduling/backoff policy. Callers persist the returned state verbatim so
/// relaunch never recomputes jitter or retry deadlines.
public enum RefreshSchedulePolicy {
    public static let productInterval: TimeInterval = 30 * 60
    public static let initialRetryDelay: TimeInterval = 60
    public static let maximumRetryDelay: TimeInterval = 15 * 60

    public static func decision(for schedule: RefreshSchedule?, trigger: RefreshTrigger, now: Date) -> RefreshScheduleDecision {
        if let cooldown = schedule?.serverCooldownUntil, cooldown > now { return .wait(until: cooldown) }
        if trigger == .manual { return .refresh }
        if schedule?.automaticBlocked == true { return .automaticBlocked }
        if let deadline = schedule?.nextAutomaticRefreshAt, deadline > now { return .wait(until: deadline) }
        return .refresh
    }

    public static func success(at now: Date) -> RefreshSchedule {
        .init(nextAutomaticRefreshAt: now.addingTimeInterval(productInterval))
    }

    public static func failure(_ error: Error, previous: RefreshSchedule?, at now: Date, jitter: Double) -> RefreshSchedule {
        let cooldown = retryAfterDeadline(error, now: now)
        guard isRetryable(error) else {
            return .init(nextAutomaticRefreshAt: nil, retryAttempt: 0, serverCooldownUntil: cooldown, automaticBlocked: true)
        }
        // Clamp before adding so even a hostile in-memory Int.max cannot trap.
        let previousAttempt = min(max(0, previous?.retryAttempt ?? 0), SchemaConstants.maximumRetryAttempt - 1)
        let attempt = previousAttempt + 1
        let exponent = min(attempt - 1, 20)
        let raw = min(maximumRetryDelay, initialRetryDelay * pow(2, Double(exponent)))
        let factor = 0.75 + min(1, max(0, jitter)) * 0.5
        let backoff = min(maximumRetryDelay, raw * factor)
        let retry = now.addingTimeInterval(backoff)
        return .init(nextAutomaticRefreshAt: max(retry, cooldown ?? retry), retryAttempt: attempt,
                     serverCooldownUntil: cooldown, automaticBlocked: false)
    }

    public static func isRetryable(_ error: Error) -> Bool {
        switch error {
        case AdapterError.rateLimited, AdapterError.serviceUnavailable, AdapterError.transport: true
        default: false
        }
    }

    private static func retryAfterDeadline(_ error: Error, now: Date) -> Date? {
        let value: RetryAfter?
        switch error {
        case let AdapterError.rateLimited(retryAfter): value = retryAfter
        case let AdapterError.serviceUnavailable(_, retryAfter): value = retryAfter
        default: value = nil
        }
        switch value {
        case let .seconds(seconds): return now.addingTimeInterval(TimeInterval(max(0, seconds)))
        case let .date(date): return max(now, date)
        case nil: return nil
        }
    }
}

public struct RefreshTiming: Sendable {
    public var now: @Sendable () -> Date
    public var sleepUntil: @Sendable (Date) async throws -> Void
    public var jitter: @Sendable () -> Double

    public init(now: @escaping @Sendable () -> Date = { .now },
                sleepUntil: @escaping @Sendable (Date) async throws -> Void = { deadline in
                    let delay = max(0, deadline.timeIntervalSinceNow)
                    try await Task.sleep(for: .seconds(delay))
                },
                jitter: @escaping @Sendable () -> Double = { Double.random(in: 0...1) }) {
        self.now = now; self.sleepUntil = sleepUntil; self.jitter = jitter
    }
}

/// Lifecycle-driven best-effort scheduler. A generation makes shutdown
/// quiescent: stale scans cannot submit or report completion after `stop`.
public enum SchedulerLifecycleState: Equatable, Sendable { case stopped, running, stopping }

/// Linearizes application launch against shutdown around the scheduler actor.
/// The injected checkpoint is a deterministic test seam and is a no-op in the app.
public actor AutomaticRefreshApplicationLifecycle {
    private enum State { case idle, launching, running, shuttingDown, stopped }
    private let scheduler: AutomaticRefreshScheduler
    private let launchCheckpoint: @Sendable () async -> Void
    private var state = State.idle

    public init(scheduler: AutomaticRefreshScheduler,
                launchCheckpoint: @escaping @Sendable () async -> Void = {}) {
        self.scheduler = scheduler
        self.launchCheckpoint = launchCheckpoint
    }

    public func launch(completionHandler: AutomaticRefreshScheduler.CompletionHandler?) async {
        guard case .idle = state, !Task.isCancelled else { return }
        state = .launching
        await scheduler.setCompletionHandler(completionHandler)
        await launchCheckpoint()
        guard case .launching = state, !Task.isCancelled else { return }
        await scheduler.start()
        guard case .launching = state, !Task.isCancelled else {
            await scheduler.stop()
            return
        }
        state = .running
    }

    public func catchUp() async {
        guard case .running = state else { return }
        await scheduler.catchUp()
    }

    public func shutdown() async {
        switch state {
        case .stopped: return
        case .shuttingDown:
            while case .shuttingDown = state { await Task.yield() }
            return
        default: state = .shuttingDown
        }
        await scheduler.setCompletionHandler(nil)
        await scheduler.stop()
        state = .stopped
    }
}

public actor AutomaticRefreshScheduler {
    public typealias CompletionHandler = @Sendable (UUID) async -> Void

    private enum State { case stopped, running(generation: UInt64), stopping }

    private let store: AtomicSettingsStore
    private let coordinator: RefreshCoordinator
    private let timing: RefreshTiming
    private var completionHandler: CompletionHandler?
    private var loopTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var state: State = .stopped
    private var scanningGeneration: UInt64?

    public init(store: AtomicSettingsStore, coordinator: RefreshCoordinator, timing: RefreshTiming = .init(),
                completionHandler: CompletionHandler? = nil) {
        self.store = store; self.coordinator = coordinator; self.timing = timing
        self.completionHandler = completionHandler
    }

    public func setCompletionHandler(_ handler: CompletionHandler?) { completionHandler = handler }

    public func start() {
        guard case .stopped = state else { return }
        generation &+= 1
        let current = generation
        state = .running(generation: current)
        loopTask = Task { [weak self] in await self?.runLoop(generation: current) }
    }

    public func lifecycleState() -> SchedulerLifecycleState {
        switch state {
        case .stopped: .stopped
        case .running: .running
        case .stopping: .stopping
        }
    }

    public func catchUp() async {
        guard case let .running(current) = state else { return }
        guard isRunning(current), scanningGeneration == nil else { return }
        scanningGeneration = current
        defer { if scanningGeneration == current { scanningGeneration = nil } }

        guard let document = try? await store.read(), isRunning(current), !Task.isCancelled else { return }
        for instance in document.instances {
            guard isRunning(current), !Task.isCancelled else { return }
            guard ProviderInstancePolicy.refreshAvailability(for: instance).canRefresh else { continue }
            guard RefreshSchedulePolicy.decision(for: instance.refreshSchedule, trigger: .automatic, now: timing.now()) == .refresh else { continue }
            // This guard is deliberately adjacent to submission; stop changes the
            // generation before canceling/joining all coordinator flights.
            guard isRunning(current), !Task.isCancelled else { return }
            _ = try? await coordinator.refresh(instanceID: instance.id, trigger: .automatic)
            guard isRunning(current), !Task.isCancelled else { return }
            if let completionHandler { await completionHandler(instance.id) }
            guard isRunning(current), !Task.isCancelled else { return }
        }
    }

    public func stop() async {
        switch state {
        case .stopped: return
        case .stopping:
            while case .stopping = state { await Task.yield() }
            return
        case .running: break
        }
        state = .stopping
        generation &+= 1
        let task = loopTask
        loopTask = nil
        task?.cancel()
        await coordinator.cancelAllAndWait()
        while scanningGeneration != nil { await Task.yield() }
        _ = await task?.result
        state = .stopped
    }

    private func runLoop(generation current: UInt64) async {
        while isRunning(current), !Task.isCancelled {
            await catchUp()
            guard isRunning(current), !Task.isCancelled else { break }
            let now = timing.now()
            guard let document = try? await store.read(), isRunning(current), !Task.isCancelled else { break }
            let deadlines = document.instances.compactMap { instance -> Date? in
                guard ProviderInstancePolicy.refreshAvailability(for: instance).canRefresh,
                      instance.refreshSchedule?.automaticBlocked != true else { return nil }
                return instance.refreshSchedule?.nextAutomaticRefreshAt ?? now
            }
            let next = max(now.addingTimeInterval(1), deadlines.min() ?? now.addingTimeInterval(RefreshSchedulePolicy.productInterval))
            guard isRunning(current), !Task.isCancelled else { break }
            do { try await timing.sleepUntil(next) } catch { break }
            guard isRunning(current), !Task.isCancelled else { break }
        }
    }

    private func isRunning(_ expectedGeneration: UInt64) -> Bool {
        if case let .running(current) = state { return current == expectedGeneration }
        return false
    }
}
