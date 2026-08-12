import Foundation
import QuotaMeterDomain

public enum AlertThresholdInputError: Error, Equatable, Sendable {
    case invalidPercentage
    case percentageOutOfRange
    case invalidDecimal
    case negativeDecimal
}

/// Exact, locale-independent parsing for the threshold editor. No binary
/// floating-point conversion is performed.
public enum AlertThresholdInput {
    public static func parse(_ input: String, matching metric: MetricValue) throws -> AlertThreshold {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        switch metric {
        case .percentage:
            guard value.range(of: #"^(0|[1-9][0-9]*)(\.[0-9]{1,2})?$"#, options: .regularExpression) != nil else {
                throw AlertThresholdInputError.invalidPercentage
            }
            let pieces = value.split(separator: ".", omittingEmptySubsequences: false)
            guard let whole = Int(pieces[0]) else { throw AlertThresholdInputError.invalidPercentage }
            let fractionText = pieces.count == 2 ? String(pieces[1]) : ""
            guard let fraction = Int(fractionText.padding(toLength: 2, withPad: "0", startingAt: 0).prefix(2)) else {
                throw AlertThresholdInputError.invalidPercentage
            }
            guard whole <= 100, !(whole == 100 && fraction != 0) else {
                throw AlertThresholdInputError.percentageOutOfRange
            }
            return .percentage(basisPoints: whole * 100 + fraction)
        case let .money(_, currency, unit):
            let decimal: ExactDecimal
            do { decimal = try ExactDecimal(value) } catch { throw AlertThresholdInputError.invalidDecimal }
            guard decimal.decimal >= 0 else { throw AlertThresholdInputError.negativeDecimal }
            return .money(decimal: decimal, currency: currency, unit: unit)
        case let .count(_, unit):
            let decimal: ExactDecimal
            do { decimal = try ExactDecimal(value) } catch { throw AlertThresholdInputError.invalidDecimal }
            guard decimal.decimal >= 0 else { throw AlertThresholdInputError.negativeDecimal }
            return .count(decimal: decimal, unit: unit)
        }
    }

    public static func editorText(for threshold: AlertThreshold) -> String {
        switch threshold {
        case let .percentage(points):
            let whole = points / 100
            let fraction = points % 100
            if fraction == 0 { return String(whole) }
            if fraction % 10 == 0 { return "\(whole).\(fraction / 10)" }
            return String(format: "%d.%02d", whole, fraction)
        case let .money(decimal, _, _), let .count(decimal, _): return decimal.text
        }
    }
}

public enum ActiveAlertRecency: Equatable, Sendable {
    case none
    case pausedMetricUnavailable
    case current
    case lastKnown
}

public enum AlertPresentationPolicy {
    public static let automaticRefreshInterval: TimeInterval = 30 * 60

    /// A failed latest refresh or an episode older than two normal refresh
    /// intervals cannot truthfully be presented as a current alert.
    public static func recency(for instance: ProviderInstance, now: Date) -> ActiveAlertRecency {
        guard let episode = instance.latestAlertEpisode else { return .none }
        guard metricIsEvaluable(for: instance) else { return .pausedMetricUnavailable }
        if instance.latestError != nil || now.timeIntervalSince(episode.lastObservedAt) > 2 * automaticRefreshInterval {
            return .lastKnown
        }
        return .current
    }

    public static func metricIsEvaluable(for instance: ProviderInstance) -> Bool {
        guard let rule = instance.alertRule,
              let metric = instance.latestSnapshot?.metrics.first(where: { $0.id == rule.metricID }) else { return false }
        do {
            _ = try AlertReducer.isBreached(value: metric.value, rule: rule)
            return true
        } catch { return false }
    }
}

public enum AlertHumanFormat {
    public static func value(_ value: MetricValue) -> String {
        switch value {
        case let .percentage(points): return percentage(points)
        case let .money(decimal, currency, unit): return money(decimal, currency: currency, unit: unit)
        case let .count(decimal, unit): return "\(decimal) \(unit)"
        }
    }

    public static func threshold(_ value: AlertThreshold) -> String {
        switch value {
        case let .percentage(points): return percentage(points)
        case let .money(decimal, currency, unit): return money(decimal.text, currency: currency, unit: unit)
        case let .count(decimal, unit): return "\(decimal.text) \(unit)"
        }
    }

    public static func condition(_ comparator: AlertComparator) -> String {
        comparator == .atOrBelow ? "At or below" : "At or above"
    }

    private static func percentage(_ points: Int) -> String {
        let whole = points / 100, fraction = points % 100
        if fraction == 0 { return "\(whole)%" }
        if fraction % 10 == 0 { return "\(whole).\(fraction / 10)%" }
        return String(format: "%d.%02d%%", whole, fraction)
    }

    private static func money(_ decimal: String, currency: String, unit: String) -> String {
        unit.caseInsensitiveCompare("balance") == .orderedSame
            ? "\(decimal) \(currency)"
            : "\(decimal) \(currency) \(unit)"
    }
}

public enum AlertPersistedDeliveryPresentation {
    public static func text(for delivery: AlertDeliveryState, currentlySendCapable: Bool) -> String {
        switch delivery {
        case .claimed:
            return "Notification claimed for delivery; this episode will not be retried"
        case .suppressed(.appDisabled):
            let base = "Notification was not sent · App notifications were off for this episode"
            return currentlySendCapable ? "\(base) · Fresh observation required" : base
        case .suppressed(.systemNotSendCapable):
            let base = "Notification was not sent · macOS delivery was unavailable for this episode"
            return currentlySendCapable ? "\(base) · Fresh observation required" : base
        }
    }
}
