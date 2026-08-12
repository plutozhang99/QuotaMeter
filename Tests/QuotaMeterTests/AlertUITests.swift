import XCTest
@testable import QuotaMeterDomain
@testable import QuotaMeterAppCore

final class AlertUITests: XCTestCase {
    func testPercentageThresholdParsingIsExact() throws {
        XCTAssertEqual(try AlertThresholdInput.parse("12.34", matching: .percentage(basisPoints: 0)), .percentage(basisPoints: 1_234))
        XCTAssertEqual(try AlertThresholdInput.parse("100", matching: .percentage(basisPoints: 0)), .percentage(basisPoints: 10_000))
        XCTAssertThrowsError(try AlertThresholdInput.parse("100.01", matching: .percentage(basisPoints: 0)))
        XCTAssertThrowsError(try AlertThresholdInput.parse("1.234", matching: .percentage(basisPoints: 0)))
        XCTAssertThrowsError(try AlertThresholdInput.parse("1e2", matching: .percentage(basisPoints: 0)))
    }

    func testDecimalThresholdRetainsMetricTypeAndRejectsNegative() throws {
        XCTAssertEqual(
            try AlertThresholdInput.parse("0.0100", matching: .money(decimal: "3", currency: "USD", unit: "credits")),
            .money(decimal: try ExactDecimal("0.0100"), currency: "USD", unit: "credits")
        )
        XCTAssertEqual(
            try AlertThresholdInput.parse("2e3", matching: .count(decimal: "3", unit: "requests")),
            .count(decimal: try ExactDecimal("2e3"), unit: "requests")
        )
        XCTAssertThrowsError(try AlertThresholdInput.parse("-0.1", matching: .count(decimal: "3", unit: "requests")))
    }

    func testThresholdEditorFormatting() throws {
        XCTAssertEqual(AlertThresholdInput.editorText(for: .percentage(basisPoints: 1_230)), "12.3")
        XCTAssertEqual(AlertThresholdInput.editorText(for: .percentage(basisPoints: 1_234)), "12.34")
        XCTAssertEqual(AlertThresholdInput.editorText(for: .count(decimal: try ExactDecimal("5.00"), unit: "items")), "5.00")
    }

    func testAlertRecencyFailsClosed() {
        let now = Date(timeIntervalSince1970: 10_000)
        let ruleID = UUID()
        let episode = AlertEpisode(id: UUID(), ruleID: ruleID, startedAt: now.addingTimeInterval(-100),
                                   lastObservedAt: now.addingTimeInterval(-100), latestValue: .percentage(basisPoints: 100),
                                   delivery: .suppressed(.appDisabled))
        var instance = ProviderInstance(providerID: "test", displayName: "Test",
                                        latestSnapshot: .init(capturedAt: now, metrics: [.init(id: "m", label: "Percent", value: .percentage(basisPoints: 100))]),
                                        alertRule: .init(id: ruleID, metricID: "m", comparator: .atOrBelow, threshold: .percentage(basisPoints: 100)), latestAlertEpisode: episode)
        XCTAssertEqual(AlertPresentationPolicy.recency(for: instance, now: now), .current)
        instance.latestError = .init(occurredAt: now, code: "failed", userMessage: "Refresh failed")
        XCTAssertEqual(AlertPresentationPolicy.recency(for: instance, now: now), .lastKnown)
        instance.latestError = nil
        instance.latestAlertEpisode?.lastObservedAt = now.addingTimeInterval(-3_601)
        XCTAssertEqual(AlertPresentationPolicy.recency(for: instance, now: now), .lastKnown)
    }

    func testExistingEpisodePausesForMissingOrIncompatibleLatestMetric() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let rule = AlertRule(metricID: "balance", comparator: .atOrBelow,
                             threshold: .money(decimal: try ExactDecimal("10"), currency: "USD", unit: "balance"))
        let episode = AlertEpisode(id: UUID(), ruleID: rule.id, startedAt: now, lastObservedAt: now,
                                   latestValue: .money(decimal: "5", currency: "USD", unit: "balance"),
                                   delivery: .suppressed(.systemNotSendCapable))
        var instance = ProviderInstance(providerID: "test", displayName: "Test",
                                        latestSnapshot: .init(capturedAt: now, metrics: [.init(id: "other", label: "Other", value: .count(decimal: "1", unit: "calls"))]),
                                        alertRule: rule, latestAlertEpisode: episode)
        XCTAssertEqual(AlertPresentationPolicy.recency(for: instance, now: now), .pausedMetricUnavailable)
        XCTAssertFalse(AlertPresentationPolicy.metricIsEvaluable(for: instance))

        instance.latestSnapshot = .init(capturedAt: now, metrics: [.init(id: "balance", label: "Balance", value: .money(decimal: "5", currency: "EUR", unit: "balance"))])
        XCTAssertEqual(AlertPresentationPolicy.recency(for: instance, now: now), .pausedMetricUnavailable)
        XCTAssertFalse(AlertPresentationPolicy.metricIsEvaluable(for: instance))
    }

    func testHumanAlertFormattingAvoidsInternalRepresentations() throws {
        XCTAssertEqual(AlertHumanFormat.value(.percentage(basisPoints: 8_000)), "80%")
        XCTAssertEqual(AlertHumanFormat.value(.money(decimal: "5.00", currency: "USD", unit: "balance")), "5.00 USD")
        XCTAssertEqual(AlertHumanFormat.value(.money(decimal: "5.00", currency: "USD", unit: "per month")), "5.00 USD per month")
        XCTAssertEqual(AlertHumanFormat.threshold(.count(decimal: try ExactDecimal("10"), unit: "requests")), "10 requests")
    }

    func testPersistedSuppressionPresentationAcrossCapabilityTransitions() {
        let appOff = AlertDeliveryState.suppressed(.appDisabled)
        XCTAssertEqual(AlertPersistedDeliveryPresentation.text(for: appOff, currentlySendCapable: false),
                       "Notification was not sent · App notifications were off for this episode")
        XCTAssertEqual(AlertPersistedDeliveryPresentation.text(for: appOff, currentlySendCapable: true),
                       "Notification was not sent · App notifications were off for this episode · Fresh observation required")

        let systemOff = AlertDeliveryState.suppressed(.systemNotSendCapable)
        XCTAssertEqual(AlertPersistedDeliveryPresentation.text(for: systemOff, currentlySendCapable: false),
                       "Notification was not sent · macOS delivery was unavailable for this episode")
        XCTAssertEqual(AlertPersistedDeliveryPresentation.text(for: systemOff, currentlySendCapable: true),
                       "Notification was not sent · macOS delivery was unavailable for this episode · Fresh observation required")

        let claimed = AlertDeliveryState.claimed(at: Date(timeIntervalSince1970: 1))
        XCTAssertEqual(AlertPersistedDeliveryPresentation.text(for: claimed, currentlySendCapable: false),
                       "Notification claimed for delivery; this episode will not be retried")
        XCTAssertEqual(AlertPersistedDeliveryPresentation.text(for: claimed, currentlySendCapable: true),
                       "Notification claimed for delivery; this episode will not be retried")
    }
}
