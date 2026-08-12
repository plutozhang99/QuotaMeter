import Foundation
import Testing
@testable import QuotaMeterDomain
@testable import QuotaMeterAppCore
@testable import QuotaMeterWidgetCore

private struct DateFixture: Codable { var date: Date }

private func encodedTimestamp(_ date: Date) throws -> String {
    let data = try DocumentCodec.encoder().encode(DateFixture(date: date))
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    return try #require(object["date"] as? String)
}

private func decodedTimestamp(_ value: String) throws -> Date {
    let data = try JSONSerialization.data(withJSONObject: ["date": value])
    return try DocumentCodec.decoder().decode(DateFixture.self, from: data).date
}

private func expectExactDateRoundTrip(_ source: Date, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let decoded = try decodedTimestamp(encodedTimestamp(source))
    #expect(decoded.timeIntervalSinceReferenceDate.bitPattern == source.timeIntervalSinceReferenceDate.bitPattern,
        sourceLocation: sourceLocation)
}

private func sampleDocument() -> SettingsDocument {
    let id = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
    return SettingsDocument(
        revision: 0,
        updatedAt: Date(timeIntervalSince1970: 1_700_000_000.125),
        app: .init(launchAtLogin: true, notificationsEnabled: true),
        widget: .init(selectedInstanceIDs: [id]),
        instances: [.init(id: id, providerID: "fixture", displayName: "Fixture", credential: .keychain(service: "QuotaMeter", account: "fixture"), latestSnapshot: .init(capturedAt: Date(timeIntervalSince1970: 1_700_000_000), metrics: [.init(id: "weekly", label: "Weekly", value: .percentage(basisPoints: 2_500))]))]
    )
}

@Test func productAppGroupIdentifierUsesTeamIDFirstMacOSFormat() {
    #expect(ProductConstants.appGroupIdentifier == "W3XNB8ZJWM.group.com.quotameter.shared")
}

@Test func schemaRoundTripUsesTaggedValuesAndRFC3339() throws {
    let source = sampleDocument()
    let data = try DocumentCodec.encoder().encode(source)
    let json = String(decoding: data, as: UTF8.self)
    #expect(json.contains("\"type\" : \"percentage\""))
    #expect(json.contains("Z\""))
    let decoded = try SequentialDocumentMigrator().decode(data)
    #expect(decoded == source)
}

@Test func exactRFC3339CodecCanonicalAndLegacyCompatibility() throws {
    #expect(try encodedTimestamp(Date(timeIntervalSinceReferenceDate: 0)) == "2001-01-01T00:00:00.000Z")
    #expect(try encodedTimestamp(Date(timeIntervalSinceReferenceDate: 0.125)) == "2001-01-01T00:00:00.125Z")
    #expect(try decodedTimestamp("2001-01-01T00:00:00Z").timeIntervalSinceReferenceDate == 0)
    #expect(try decodedTimestamp("2001-01-01T00:00:00.125Z").timeIntervalSinceReferenceDate == 0.125)
    #expect(try decodedTimestamp("2001-01-01T01:30:00+01:30").timeIntervalSinceReferenceDate == 0)
    #expect(try decodedTimestamp("2000-12-31T22:30:00-0130").timeIntervalSinceReferenceDate == 0)
    #expect(try decodedTimestamp("2001-01-01T00:00:00.125000000000000000Z").timeIntervalSinceReferenceDate == 0.125)
}

@Test func exactRFC3339CodecPreservesAdjacentAndBoundaryDoubles() throws {
    let currentEra = Date().timeIntervalSinceReferenceDate
    let values: [Double] = [
        0, Double.leastNonzeroMagnitude, -Double.leastNonzeroMagnitude,
        1.nextDown, 1, 1.nextUp, (-1.0).nextDown, -1, (-1.0).nextUp,
        currentEra.nextDown, currentEra, currentEra.nextUp,
        -63_113_904_000, (-63_113_904_000.0).nextUp,
        252_423_993_600.0.nextDown,
    ]
    for value in values {
        let date = Date(timeIntervalSinceReferenceDate: value)
        do { try expectExactDateRoundTrip(date) }
        catch {
            let timestamp = (try? encodedTimestamp(date)) ?? "encoding failed"
            Issue.record("Failed \(value): \(timestamp)")
            throw error
        }
    }
    #expect(try encodedTimestamp(Date(timeIntervalSinceReferenceDate: -63_113_904_000)) == "0001-01-01T00:00:00.000Z")
    let maximumTimestamp = try encodedTimestamp(Date(timeIntervalSinceReferenceDate: 252_423_993_600.0.nextDown))
    #expect(maximumTimestamp.hasPrefix("9999-12-31T23:59:"))
    #expect(try decodedTimestamp(maximumTimestamp).timeIntervalSinceReferenceDate.bitPattern
        == 252_423_993_600.0.nextDown.bitPattern)
}

@Test func exactRFC3339CodecRejectsInvalidInputAndUnsupportedDates() throws {
    let invalid = [
        "0000-01-01T00:00:00Z", "10000-01-01T00:00:00Z", "2023-02-29T00:00:00Z",
        "2024-02-30T00:00:00Z", "2024-01-01T24:00:00Z", "2024-01-01T00:60:00Z",
        "2024-01-01T00:00:60Z", "2024-01-01T00:00:00.Z", "2024-01-01T00:00:00",
        "2024-01-01t00:00:00z", "2024-01-01T00:00:00Zjunk", "2024-01-01T00:00:00+24:00",
        "2024-01-01T00:00:00+00:60", "0001-01-01T00:00:00+00:01",
        "9999-12-31T23:59:59-00:01",
    ]
    for value in invalid {
        #expect(throws: (any Error).self) { try decodedTimestamp(value) }
    }
    for value in [Double.nan, Double.infinity, -Double.infinity,
                  (-63_113_904_000.0).nextDown, 252_423_993_600] {
        #expect(throws: EncodingError.self) {
            try DocumentCodec.encoder().encode(DateFixture(date: Date(timeIntervalSinceReferenceDate: value)))
        }
    }
}

@Test func exactRFC3339CodecLowerTransitionIsBijectiveAndMonotonic() throws {
    let minimum = -63_113_904_000.0
    #expect(throws: EncodingError.self) {
        try DocumentCodec.encoder().encode(DateFixture(date: Date(timeIntervalSinceReferenceDate: minimum.nextDown)))
    }
    try expectExactDateRoundTrip(Date(timeIntervalSinceReferenceDate: minimum))
    try expectExactDateRoundTrip(Date(timeIntervalSinceReferenceDate: minimum.nextUp))

    let timestamps = try (0..<4).map {
        try encodedTimestamp(Date(timeIntervalSinceReferenceDate: minimum + Double($0 * 86_400)))
    }
    #expect(timestamps == [
        "0001-01-01T00:00:00.000Z", "0001-01-02T00:00:00.000Z",
        "0001-01-03T00:00:00.000Z", "0001-01-04T00:00:00.000Z",
    ])
    #expect(Set(timestamps).count == timestamps.count)
    #expect(timestamps == timestamps.sorted())
}

@Test func exactRFC3339CodecBoundsFractionLength() throws {
    let accepted = "2001-01-01T00:00:00." + String(repeating: "0", count: 1_024) + "Z"
    let rejected = "2001-01-01T00:00:00." + String(repeating: "0", count: 1_025) + "Z"
    #expect(try decodedTimestamp(accepted).timeIntervalSinceReferenceDate == 0)
    #expect(throws: (any Error).self) { try decodedTimestamp(rejected) }

    let longestEncoderFraction = try encodedTimestamp(Date(timeIntervalSinceReferenceDate: Double.leastNonzeroMagnitude))
        .split(separator: ".")[1].dropLast().count
    #expect(longestEncoderFraction <= 324)
    #expect(longestEncoderFraction <= 1_024)
}

@Test func exactRFC3339CodecDeterministicRandomizedBitRoundTrips() throws {
    var state: UInt64 = 0xD1B5_4A32_D192_ED03
    var checked = 0
    while checked < 2_000 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        let value = Double(bitPattern: state)
        guard value.isFinite, value >= -63_113_904_000, value < 252_423_993_600 else { continue }
        let date = Date(timeIntervalSinceReferenceDate: value)
        let first = try encodedTimestamp(date)
        #expect(try encodedTimestamp(date) == first)
        do { try expectExactDateRoundTrip(date) }
        catch { Issue.record("Failed random \(value): \(first)"); throw error }
        checked += 1
    }
}

@Test func subMillisecondAlertResetChronologySurvivesStoreRoundTrip() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent(ProductConstants.settingsFileName)
    let observed = Date(timeIntervalSinceReferenceDate: 800_000_000)
    let reset = Date(timeIntervalSinceReferenceDate: observed.timeIntervalSinceReferenceDate.nextUp)
    let rule = AlertRule(metricID: "balance", comparator: .atOrBelow,
        threshold: .count(decimal: try ExactDecimal("10"), unit: "credits"))
    let episode = AlertEpisode(id: UUID(), ruleID: rule.id, startedAt: observed, lastObservedAt: observed,
        observedResetAt: reset, latestValue: .count(decimal: "5", unit: "credits"),
        delivery: .claimed(at: observed))
    let document = SettingsDocument(instances: [.init(providerID: "fixture", displayName: "Fixture",
        latestSnapshot: .init(capturedAt: observed, metrics: [
            .init(id: "balance", label: "Balance", value: .count(decimal: "5", unit: "credits"), resetsAt: reset)
        ]), alertRule: rule, latestAlertEpisode: episode)])

    let store = AtomicSettingsStore(fileURL: url)
    _ = try await store.replace(with: document)
    let persistedData = try Data(contentsOf: url)
    let persistedObject = try #require(JSONSerialization.jsonObject(with: persistedData) as? [String: Any])
    let persistedInstances = try #require(persistedObject["instances"] as? [[String: Any]])
    let persistedEpisode = try #require(persistedInstances.first?["latestAlertEpisode"] as? [String: Any])
    let persistedObserved = try #require(persistedEpisode["lastObservedAt"] as? String)
    let persistedReset = try #require(persistedEpisode["observedResetAt"] as? String)
    #expect(persistedObserved != persistedReset)
    #expect(persistedObserved.hasSuffix("Z") && persistedReset.hasSuffix("Z"))

    let reloaded = try await store.read()
    let reloadedEpisode = try #require(reloaded.instances.first?.latestAlertEpisode)
    let reloadedReset = try #require(reloadedEpisode.observedResetAt)
    #expect(reloadedReset > reloadedEpisode.lastObservedAt)
    _ = try reloaded.validated()
}

@Test func futureVersionIsRefused() throws {
    let data = Data(#"{"schemaVersion":6}"#.utf8)
    #expect(throws: MigrationError.futureVersion(found: 6, current: 5)) {
        try SequentialDocumentMigrator().decode(data)
    }
}

@Test func widgetSelectionRejectsMoreThanFourAndDuplicates() throws {
    var document = SettingsDocument()
    document.widget.selectedInstanceIDs = (0..<5).map { _ in UUID() }
    #expect(throws: SchemaError.tooManyWidgetInstances) { try document.validated() }

    let id = UUID()
    document = SettingsDocument(widget: .init(selectedInstanceIDs: [id, id]), instances: [.init(id: id, providerID: "fixture", displayName: "Fixture")])
    #expect(throws: SchemaError.duplicateWidgetInstanceID) { try document.validated() }
}

@Test func metricValidationAndNormalization() throws {
    let normalized = try UsageMetric(id: " spend ", label: " Spend ", value: .money(decimal: " 12.50 ", currency: " usd ", unit: " month ")).normalized()
    #expect(normalized.id == "spend")
    #expect(normalized.value == .money(decimal: "12.50", currency: "USD", unit: "month"))
    #expect(throws: SchemaError.invalidBasisPoints) { try MetricValue.percentage(basisPoints: 10_001).normalized() }
    #expect(throws: SchemaError.invalidDecimalString) { try MetricValue.count(decimal: "1e3", unit: "requests").normalized() }

    let duplicateMetrics = UsageSnapshot(capturedAt: .now, metrics: [
        .init(id: " quota ", label: "One", value: .percentage(basisPoints: 1)),
        .init(id: "quota", label: "Two", value: .percentage(basisPoints: 2)),
    ])
    let instance = ProviderInstance(providerID: "fixture", displayName: "Fixture", latestSnapshot: duplicateMetrics)
    #expect(throws: SchemaError.duplicateMetricID) { try SettingsDocument(instances: [instance]).validated() }
}

private struct V0ToV1: DocumentMigration {
    let sourceVersion = 0
    let destinationVersion = 1
    func migrate(_ data: Data) throws -> Data {
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["schemaVersion"] = 1
        return try JSONSerialization.data(withJSONObject: object)
    }
}

@Test func migrationBoundaryIsSequentialAndExplicit() throws {
    let current = try DocumentCodec.encoder().encode(SettingsDocument())
    var object = try #require(JSONSerialization.jsonObject(with: current) as? [String: Any])
    object["schemaVersion"] = 0
    let old = try JSONSerialization.data(withJSONObject: object)
    #expect(throws: MigrationError.missingMigration(from: 0)) { try SequentialDocumentMigrator().decode(old) }
    let migrated = try SequentialDocumentMigrator(migrations: [V0ToV1()]).decode(old)
    #expect(migrated.schemaVersion == 5)
}

@Test func atomicFailureLeavesOldDocumentReadable() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("settings.json")
    let store = AtomicSettingsStore(fileURL: url)
    let old = try await store.replace(with: sampleDocument())
    let failing = AtomicSettingsStore(fileURL: url, beforeRename: { throw StorageError.injectedFailure })
    var replacement = old
    replacement.app.notificationsEnabled.toggle()
    do { _ = try await failing.replace(with: replacement); Issue.record("Expected commit failure") }
    catch { #expect(error as? StorageError == .injectedFailure) }
    let reread = try await store.read()
    #expect(reread == old)
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".tmp") }
    #expect(leftovers.isEmpty)
}

@Test(arguments: [Data(#"{"schemaVersion":99,"secret":"keep"}"#.utf8), Data([0xFF, 0x00, 0x7B])])
func storeNeverOverwritesMalformedOrFutureData(original: Data) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(ProductConstants.settingsFileName)
    try original.write(to: url)
    let store = AtomicSettingsStore(fileURL: url)
    do { _ = try await store.replace(with: SettingsDocument()); Issue.record("Expected refusal") }
    catch { #expect(error as? StorageError == .invalidDocument) }
    #expect(try Data(contentsOf: url) == original)
}

@Test func revisionsAreMonotonicAcrossStoreInstancesAndRejectStaleWrites() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent(ProductConstants.settingsFileName)
    let firstStore = AtomicSettingsStore(fileURL: url)
    let secondStore = AtomicSettingsStore(fileURL: url)
    let revisionOne = try await firstStore.replace(with: sampleDocument())
    let stale = try await secondStore.read()
    #expect(revisionOne.revision == 1)

    async let firstUpdate = firstStore.update { $0.app.notificationsEnabled = false }
    async let secondUpdate = secondStore.update { $0.app.launchAtLogin = false }
    _ = try await (firstUpdate, secondUpdate)
    let current = try await firstStore.read()
    #expect(current.revision == 3)
    #expect(current.app.notificationsEnabled == false)
    #expect(current.app.launchAtLogin == false)

    await #expect(throws: StorageError.revisionConflict(expected: stale.revision, actual: current.revision)) {
        try await secondStore.replace(with: stale)
    }
}

@Test func revisionOverflowAndCallerRevisionMutationAreRefused() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(ProductConstants.settingsFileName)
    var exhausted = SettingsDocument(revision: UInt64.max)
    try DocumentCodec.encoder().encode(exhausted).write(to: url)
    let store = AtomicSettingsStore(fileURL: url)
    await #expect(throws: StorageError.revisionOverflow) { try await store.update { _ in } }
    #expect(try await store.read().revision == UInt64.max)

    exhausted.revision = UInt64.max - 1
    await #expect(throws: StorageError.revisionConflict(expected: UInt64.max, actual: UInt64.max - 1)) {
        try await store.update { $0.revision = UInt64.max - 1 }
    }
}

@Test func postRenameDirectoryFailureIsSurfacedButNewDocumentIsVisible() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent(ProductConstants.settingsFileName)
    let store = AtomicSettingsStore(fileURL: url, directorySync: { _ in
        throw StorageError.postRenameDurability(operation: "sync-directory", code: 5)
    })
    await #expect(throws: StorageError.postRenameDurability(operation: "sync-directory", code: 5)) {
        try await store.replace(with: sampleDocument())
    }
    let visible = try await store.read()
    #expect(visible.revision == 1)
    #expect(visible.instances.count == 1)
}

@Test func relaunchReadWithProductionDefaultsSweepsRecentOwnedTempsWithoutWritingSettings() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let settingsURL = directory.appendingPathComponent(ProductConstants.settingsFileName)
    let settingsData = try DocumentCodec.encoder().encode(SettingsDocument())
    try settingsData.write(to: settingsURL)
    let recentOrphan = directory.appendingPathComponent(".settings.just-crashed.tmp")
    let unrelated = directory.appendingPathComponent("unrelated.tmp")
    let symlink = directory.appendingPathComponent(".settings.link.tmp")
    let danglingSymlink = directory.appendingPathComponent(".settings.dangling-link.tmp")
    let ownedNamedDirectory = directory.appendingPathComponent(".settings.directory.tmp", isDirectory: true)
    try Data("partial".utf8).write(to: recentOrphan)
    try Data("keep".utf8).write(to: unrelated)
    try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: unrelated)
    try FileManager.default.createSymbolicLink(at: danglingSymlink, withDestinationURL: directory.appendingPathComponent("missing"))
    try FileManager.default.createDirectory(at: ownedNamedDirectory, withIntermediateDirectories: false)

    let relaunchedStore = AtomicSettingsStore(fileURL: settingsURL)
    #expect(try await relaunchedStore.read().revision == 0)
    #expect(!FileManager.default.fileExists(atPath: recentOrphan.path))
    #expect(FileManager.default.fileExists(atPath: unrelated.path))
    #expect(FileManager.default.fileExists(atPath: ownedNamedDirectory.path))
    #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: symlink.path)) != nil)
    #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: danglingSymlink.path)) != nil)
    #expect(try Data(contentsOf: settingsURL) == settingsData)
}

@Test func staleOwnedTempsAreSweptAndCommittedFileIsMode0600() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let stale = directory.appendingPathComponent(".settings.crashed.tmp")
    let unrelated = directory.appendingPathComponent("unrelated.tmp")
    try Data("partial".utf8).write(to: stale)
    try Data("keep".utf8).write(to: unrelated)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: stale.path)

    let url = directory.appendingPathComponent(ProductConstants.settingsFileName)
    let store = AtomicSettingsStore(fileURL: url, staleTemporaryAge: 0)
    _ = try await store.replace(with: sampleDocument())
    #expect(!FileManager.default.fileExists(atPath: stale.path))
    #expect(FileManager.default.fileExists(atPath: unrelated.path))
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
}

private actor FakeLoginService: LaunchAtLoginServicing {
    private var enabled: Bool
    private let acceptsChanges: Bool
    init(enabled: Bool, acceptsChanges: Bool = true) { self.enabled = enabled; self.acceptsChanges = acceptsChanges }
    func isEnabled() async -> Bool { enabled }
    func setEnabled(_ enabled: Bool) async throws { if acceptsChanges { self.enabled = enabled } }
}

@Test func launchAtLoginReconcilesAndPersistsServiceState() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = AtomicSettingsStore(fileURL: directory.appendingPathComponent(ProductConstants.settingsFileName))
    let service = FakeLoginService(enabled: true)
    let coordinator = LaunchAtLoginCoordinator(store: store, service: service)
    #expect(try await coordinator.reconcile() == true)
    #expect(try await store.read().app.launchAtLogin == true)
    try await coordinator.setEnabled(false)
    #expect(await service.isEnabled() == false)
    #expect(try await store.read().app.launchAtLogin == false)
}

@Test func reconcileAndLoadReturnsPostCommitRevision() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = AtomicSettingsStore(fileURL: directory.appendingPathComponent(ProductConstants.settingsFileName))
    let service = FakeLoginService(enabled: true)
    let result = try await LaunchAtLoginCoordinator(store: store, service: service).reconcileAndLoad()
    #expect(result.enabled)
    #expect(result.document.app.launchAtLogin)
    #expect(result.document.revision == 1)
    #expect(result.document == (try await store.read()))
}

@Test func launchAtLoginPersistsObservedStatusWhenRequestRequiresApproval() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = AtomicSettingsStore(fileURL: directory.appendingPathComponent(ProductConstants.settingsFileName))
    let service = FakeLoginService(enabled: false, acceptsChanges: false)
    let coordinator = LaunchAtLoginCoordinator(store: store, service: service)
    let observed = try await coordinator.setEnabled(true)
    #expect(observed == false)
    #expect(try await store.read().app.launchAtLogin == false)
}

@Test func launchAtLoginRollsServiceBackWhenPersistenceFailsBeforeRename() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(ProductConstants.settingsFileName)
    try Data("malformed".utf8).write(to: url)
    let service = FakeLoginService(enabled: false)
    let coordinator = LaunchAtLoginCoordinator(store: AtomicSettingsStore(fileURL: url), service: service)
    do { try await coordinator.setEnabled(true); Issue.record("Expected persistence failure") }
    catch { #expect(error as? StorageError == .invalidDocument) }
    #expect(await service.isEnabled() == false)
}

@Test func widgetReaderDistinguishesMissingAndCorruptSettings() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(ProductConstants.settingsFileName)
    let reader = WidgetSettingsReader(fileURL: url)
    #expect(throws: WidgetReadError.notConfigured) { try reader.read() }
    try Data("broken".utf8).write(to: url)
    #expect(throws: WidgetReadError.corruptOrUnsupported) { try reader.read() }
}

@Test func errorDescriptionsDoNotLeakProviderMessage() {
    let secret = "Bearer super-secret-token"
    let failure = ProviderFailure(code: "unauthorized", userMessage: secret)
    #expect(!failure.description.contains(secret))
    #expect(!StorageError.io(operation: "read", code: 5).description.contains("settings.json"))
}
