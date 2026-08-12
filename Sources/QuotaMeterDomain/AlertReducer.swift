import Foundation

public enum AlertDeliveryDisposition: Equatable, Sendable {
    case suppress(AlertSuppressionReason)
    case claim
}

public struct AlertReduction: Equatable, Sendable {
    public var episode: AlertEpisode?
    /// True only for the transition that atomically claims this episode.
    public var shouldDeliver: Bool
    public init(episode: AlertEpisode?, shouldDeliver: Bool) {
        self.episode = episode; self.shouldDeliver = shouldDeliver
    }
}

/// Pure latest-only alert state machine. Callers supply an opaque ID only when a
/// new breached episode is required, keeping tests and persistence deterministic.
public enum AlertReducer {
    public static func reduce(
        rule: AlertRule,
        previous: AlertEpisode?,
        snapshot: UsageSnapshot,
        disposition: AlertDeliveryDisposition,
        newEpisodeID: UUID
    ) -> AlertReduction {
        guard let metric = snapshot.metrics.first(where: { $0.id == rule.metricID }),
              let breached = try? isBreached(value: metric.value, rule: rule) else {
            return .init(episode: previous, shouldDeliver: false)
        }
        guard breached else { return .init(episode: nil, shouldDeliver: false) }

        // Provider timestamps are wall-clock observations and may move backward.
        // Episode chronology uses a monotonic logical observation time.
        let observedAt = max(previous?.lastObservedAt ?? snapshot.capturedAt, snapshot.capturedAt)
        let boundaryCrossed = previous?.observedResetAt.map {
            previous!.lastObservedAt < $0 && observedAt >= $0
        } ?? false
        if previous == nil || previous?.ruleID != rule.id || boundaryCrossed {
            let delivery = deliveryState(disposition, at: observedAt)
            // A reset at or before this logical observation has already been
            // consumed. A stale provider reset must not rearm every refresh.
            let futureReset = metric.resetsAt.flatMap { $0 > observedAt ? $0 : nil }
            return .init(episode: .init(id: newEpisodeID, ruleID: rule.id, startedAt: observedAt,
                lastObservedAt: observedAt, observedResetAt: futureReset, latestValue: metric.value,
                delivery: delivery.state), shouldDeliver: delivery.shouldDeliver)
        }

        var episode = previous!
        episode.lastObservedAt = observedAt
        episode.latestValue = metric.value
        // Preserve an unconsumed boundary despite timestamp churn. Once absent,
        // conservatively adopt only a boundary still in the future.
        if episode.observedResetAt == nil, let reset = metric.resetsAt, reset > observedAt {
            episode.observedResetAt = reset
        }
        if case .suppressed = episode.delivery, case .claim = disposition {
            episode.delivery = .claimed(at: observedAt)
            return .init(episode: episode, shouldDeliver: true)
        }
        if case .suppressed = episode.delivery, case let .suppress(reason) = disposition {
            episode.delivery = .suppressed(reason)
        }
        return .init(episode: episode, shouldDeliver: false)
    }

    /// Whether this sample can transition delivery state and therefore needs an
    /// authorization snapshot when app intent is enabled.
    public static func needsDeliveryDecision(rule: AlertRule, previous: AlertEpisode?, snapshot: UsageSnapshot) -> Bool {
        guard let metric = snapshot.metrics.first(where: { $0.id == rule.metricID }),
              (try? isBreached(value: metric.value, rule: rule)) == true else { return false }
        let observedAt = max(previous?.lastObservedAt ?? snapshot.capturedAt, snapshot.capturedAt)
        let crossed = previous?.observedResetAt.map { previous!.lastObservedAt < $0 && observedAt >= $0 } ?? false
        if previous == nil || previous?.ruleID != rule.id || crossed { return true }
        if case .suppressed = previous?.delivery { return true }
        return false
    }

    public static func isBreached(value: MetricValue, rule: AlertRule) throws -> Bool {
        let comparison: ComparisonResult
        switch (try value.normalized(), try rule.threshold.normalized()) {
        case let (.percentage(value), .percentage(threshold)):
            comparison = value == threshold ? .orderedSame : (value < threshold ? .orderedAscending : .orderedDescending)
        case let (.money(value, currency, unit), .money(threshold, expectedCurrency, expectedUnit)):
            guard currency == expectedCurrency, unit == expectedUnit else { throw AlertEvaluationError.incompatibleMetric }
            comparison = compare(try ExactDecimal(value).decimal, threshold.decimal)
        case let (.count(value, unit), .count(threshold, expectedUnit)):
            guard unit == expectedUnit else { throw AlertEvaluationError.incompatibleMetric }
            comparison = compare(try ExactDecimal(value).decimal, threshold.decimal)
        default: throw AlertEvaluationError.incompatibleMetric
        }
        switch rule.comparator {
        case .atOrBelow: return comparison != .orderedDescending
        case .atOrAbove: return comparison != .orderedAscending
        }
    }

    private static func compare(_ lhs: Decimal, _ rhs: Decimal) -> ComparisonResult {
        if lhs == rhs { return .orderedSame }
        return lhs < rhs ? .orderedAscending : .orderedDescending
    }
    private static func deliveryState(_ disposition: AlertDeliveryDisposition, at date: Date) -> (state: AlertDeliveryState, shouldDeliver: Bool) {
        switch disposition {
        case let .suppress(reason): return (.suppressed(reason), false)
        case .claim: return (.claimed(at: date), true)
        }
    }
}

public enum AlertEvaluationError: Error, Equatable, Sendable { case incompatibleMetric }
