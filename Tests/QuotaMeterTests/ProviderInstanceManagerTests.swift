import Foundation
import Testing
@testable import QuotaMeterDomain
@testable import QuotaMeterAppCore

private let managerRuleID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
private let managerEpisodeID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
private func managerRule() throws -> AlertRule { .init(id: managerRuleID, metricID: "x", comparator: .atOrBelow, threshold: .count(decimal: try ExactDecimal("2"), unit: "x")) }
private func managerEpisode(at date: Date = .now) -> AlertEpisode { .init(id: managerEpisodeID, ruleID: managerRuleID, startedAt: date, lastObservedAt: date, latestValue: .count(decimal: "1", unit: "x"), delivery: .suppressed(.appDisabled)) }

private func managerStore(directorySync: @escaping AtomicSettingsStore.DirectorySync = AtomicSettingsStore.syncDirectory) -> (ProviderInstanceManager, AtomicSettingsStore, URL) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let store = AtomicSettingsStore(fileURL: directory.appendingPathComponent(ProductConstants.settingsFileName), directorySync: directorySync)
    return (ProviderInstanceManager(store: store), store, directory)
}

@Suite(.serialized) struct ProviderInstanceManagerTests {
    @Test func addEditPreservesKeyAndDeleteReloads() async throws {
        let (manager, _, directory) = managerStore(); defer { try? FileManager.default.removeItem(at: directory) }
        var document = try await manager.load()
        document = try await manager.save(.init(displayName: "DeepSeek", configuration: .preset(.deepSeek), credential: .replace("secret")), expectedRevision: document.revision)
        let id = try #require(document.instances.first?.id)
        #expect(document.instances[0].providerID == ProviderIdentifiers.deepSeek)
        document = try await manager.save(.init(id: id, displayName: "Renamed", configuration: .preset(.deepSeek), credential: .preserve), expectedRevision: document.revision)
        #expect(document.instances[0].credential == .apiKey(value: "secret"))
        #expect(document.instances[0].displayName == "Renamed")
        document = try await manager.delete(id: id, expectedRevision: document.revision)
        #expect(document.instances.isEmpty)
        #expect(try await manager.load() == document)
    }

    @Test func replacementAndClearAreExplicitAndIdentityChangeClearsProviderState() async throws {
        let (manager, store, directory) = managerStore(); defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        let snapshot = UsageSnapshot(capturedAt: .now, metrics: [.init(id: "x", label: "X", value: .count(decimal: "1", unit: "x"))])
        var document = try await store.replace(with: SettingsDocument(instances: [.init(id: id, providerID: ProviderIdentifiers.deepSeek,
            displayName: "Old", credential: .apiKey(value: "old-secret"), configuration: .preset(.deepSeek), latestSnapshot: snapshot,
            latestError: .init(code: "old", userMessage: "Old"), latestRefresh: .init(outcome: .failed),
            alertRule: try managerRule(), latestAlertEpisode: managerEpisode())]))
        document = try await manager.save(.init(id: id, displayName: "Kimi", configuration: .preset(.kimiChina), credential: .replace("new-secret")), expectedRevision: document.revision)
        let changed = document.instances[0]
        #expect(changed.providerID == ProviderIdentifiers.kimiChina)
        #expect(changed.credential == .apiKey(value: "new-secret"))
        #expect(changed.latestSnapshot == nil && changed.latestError == nil && changed.latestRefresh == nil && changed.alertRule == nil && changed.latestAlertEpisode == nil)
        document = try await manager.save(.init(id: id, displayName: "Kimi", configuration: .preset(.kimiChina), credential: .clear), expectedRevision: document.revision)
        #expect(document.instances[0].credential == .none)
    }

    @Test func genericValidationCanonicalIdentityAndCredentialRedaction() async throws {
        let (manager, _, directory) = managerStore(); defer { try? FileManager.default.removeItem(at: directory) }
        let invalid = GenericProviderConfiguration(name: "Bad", url: URL(string: "http://unsafe.test")!, valuePath: "$.x", unit: "x")
        await #expect(throws: ProviderInstanceManagerError.invalidConfiguration) {
            try await manager.save(.init(displayName: "Bad", configuration: .generic(invalid), credential: .replace("canary")), expectedRevision: 0)
        }
        let valid = GenericProviderConfiguration(name: "Good", url: URL(string: "https://safe.test")!, valuePath: "$.x", unit: "credits")
        let saved = try await manager.save(.init(displayName: "Good", configuration: .generic(valid), credential: .replace("canary")), expectedRevision: 0)
        #expect(saved.instances[0].providerID == ProviderIdentifiers.genericJSON)
        #expect(!ProviderInstanceManagerError.invalidConfiguration.description.contains("canary"))
    }

    @Test func staleRevisionSurfacesConflictAndWidgetEnforcesFour() async throws {
        let (manager, _, directory) = managerStore(); defer { try? FileManager.default.removeItem(at: directory) }
        var document = try await manager.load()
        for index in 0..<5 {
            document = try await manager.save(.init(displayName: "P\(index)", configuration: .preset(.deepSeek), credential: .replace("k")), expectedRevision: document.revision)
        }
        let staleRevision = document.revision
        for instance in document.instances.prefix(4) {
            document = try await manager.setWidgetSelection(id: instance.id, selected: true, expectedRevision: document.revision)
        }
        await #expect(throws: ProviderInstanceManagerError.widgetLimit) {
            try await manager.setWidgetSelection(id: document.instances[4].id, selected: true, expectedRevision: document.revision)
        }
        await #expect(throws: StorageError.revisionConflict(expected: staleRevision, actual: document.revision)) {
            try await manager.delete(id: document.instances[0].id, expectedRevision: staleRevision)
        }
    }

    @Test func preserveFailsClosedAcrossPresetAndGenericSecurityBoundaries() async throws {
        let (manager, _, directory) = managerStore(); defer { try? FileManager.default.removeItem(at: directory) }
        var document = try await manager.save(.init(displayName: "DeepSeek", configuration: .preset(.deepSeek), credential: .replace("old-key")), expectedRevision: 0)
        let id = document.instances[0].id
        await #expect(throws: ProviderInstanceManagerError.credentialBoundaryChanged) {
            try await manager.save(.init(id: id, displayName: "Kimi", configuration: .preset(.kimiChina), credential: .preserve), expectedRevision: document.revision)
        }
        let generic = GenericProviderConfiguration(name: "Map", url: URL(string: "https://safe.test/a")!, valuePath: "$.x", unit: "x")
        await #expect(throws: ProviderInstanceManagerError.credentialBoundaryChanged) {
            try await manager.save(.init(id: id, displayName: "Generic", configuration: .generic(generic), credential: .preserve), expectedRevision: document.revision)
        }
        document = try await manager.load()
        #expect(document.instances[0].credential == .apiKey(value: "old-key"))
        #expect(document.instances[0].providerID == ProviderIdentifiers.deepSeek)
    }

    @Test func genericBoundaryControlsKeyReuseWhileFullConfigurationControlsStateInvalidation() async throws {
        let (manager, store, directory) = managerStore(); defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        let body = Data(#"{"scope":"balance"}"#.utf8)
        let original = GenericProviderConfiguration(name: "Independent mapping", url: URL(string: "https://safe.test:443/first?public=1")!, method: .post,
            jsonBody: body, headers: ["X-Static": "value"], credentialHeader: "X-API-Key", credentialPrefix: "Token ",
            valuePath: "$.old", unitPath: "$.unit", currencyPath: "$.currency", resetPath: "$.reset", maximumResponseBytes: 4096)
        let snapshot = UsageSnapshot(capturedAt: .now, metrics: [.init(id: "x", label: "X", value: .count(decimal: "1", unit: "x"))])
        var document = try await store.replace(with: SettingsDocument(instances: [.init(id: id, providerID: ProviderIdentifiers.genericJSON,
            displayName: "Display", credential: .apiKey(value: "old-key"), configuration: .generic(original), latestSnapshot: snapshot,
            latestError: .init(code: "old", userMessage: "Old"), latestRefresh: .init(outcome: .failed), alertRule: try managerRule(), latestAlertEpisode: managerEpisode())]))
        let canonicalSnapshot = document.instances[0].latestSnapshot
        #expect(document.instances[0].configuration == .generic(original))

        for changed in [
            GenericProviderConfiguration(name: original.name, url: URL(string: "https://other.test/first")!, method: original.method, jsonBody: body,
                headers: original.headers, credentialHeader: original.credentialHeader, credentialPrefix: original.credentialPrefix,
                valuePath: original.valuePath, unitPath: original.unitPath, currencyPath: original.currencyPath, resetPath: original.resetPath, maximumResponseBytes: original.maximumResponseBytes),
            GenericProviderConfiguration(name: original.name, url: original.url, method: original.method, jsonBody: body,
                headers: original.headers, credentialHeader: "Authorization", credentialPrefix: original.credentialPrefix,
                valuePath: original.valuePath, unitPath: original.unitPath, currencyPath: original.currencyPath, resetPath: original.resetPath, maximumResponseBytes: original.maximumResponseBytes),
            GenericProviderConfiguration(name: original.name, url: original.url, method: original.method, jsonBody: body,
                headers: original.headers, credentialHeader: original.credentialHeader, credentialPrefix: "Bearer ",
                valuePath: original.valuePath, unitPath: original.unitPath, currencyPath: original.currencyPath, resetPath: original.resetPath, maximumResponseBytes: original.maximumResponseBytes),
        ] {
            await #expect(throws: ProviderInstanceManagerError.credentialBoundaryChanged) {
                try await manager.save(.init(id: id, displayName: "Display", configuration: .generic(changed), credential: .preserve), expectedRevision: document.revision)
            }
        }

        // A true display-only edit has byte/equality-identical configuration and
        // credential, so all provider-derived state remains valid.
        document = try await manager.save(.init(id: id, displayName: "Renamed display", configuration: .generic(original), credential: .preserve), expectedRevision: document.revision)
        #expect(document.instances[0].displayName == "Renamed display")
        #expect(document.instances[0].credential == .apiKey(value: "old-key"))
        #expect(document.instances[0].latestSnapshot == canonicalSnapshot)
        #expect(document.instances[0].latestError?.code == "old" && document.instances[0].latestRefresh?.outcome == .failed && document.instances[0].alertRule?.id == managerRuleID && document.instances[0].latestAlertEpisode?.ruleID == managerRuleID)

        // Same-boundary edits may reuse the key, but every configuration inequality
        // must clear stale provider-derived state.
        let variants: [GenericProviderConfiguration] = [
            { var value = original; value.url = URL(string: "https://safe.test:443/second?public=2")!; return value }(),
            { var value = original; value.jsonBody = Data(#"{"scope":"other"}"#.utf8); return value }(),
            { var value = original; value.headers = ["X-Static": "new-value"]; return value }(),
            { var value = original; value.valuePath = "$.new[0]"; return value }(),
            { var value = original; value.unitPath = nil; value.unit = "credits"; return value }(),
            { var value = original; value.currencyPath = nil; value.currency = "USD"; return value }(),
            { var value = original; value.name = "New mapping name"; return value }(),
            { var value = original; value.resetPath = "$.nextReset"; return value }(),
            { var value = original; value.maximumResponseBytes = 8192; return value }(),
        ]
        for variant in variants {
            var reset = document
            reset.instances[0].configuration = .generic(original)
            reset.instances[0].latestSnapshot = canonicalSnapshot
            reset.instances[0].latestError = .init(code: "old", userMessage: "Old")
            reset.instances[0].latestRefresh = .init(outcome: .failed)
            reset.instances[0].alertRule = try managerRule()
            reset.instances[0].latestAlertEpisode = managerEpisode(at: try #require(canonicalSnapshot?.capturedAt))
            document = try await store.replace(with: reset)

            document = try await manager.save(.init(id: id, displayName: "Renamed display", configuration: .generic(variant), credential: .preserve), expectedRevision: document.revision)
            let saved = document.instances[0]
            #expect(saved.configuration == .generic(variant))
            #expect(saved.credential == .apiKey(value: "old-key"))
            #expect(saved.latestSnapshot == nil)
            #expect(saved.latestError == nil && saved.latestRefresh == nil && saved.alertRule == nil && saved.latestAlertEpisode == nil)
        }
    }

    @Test func acceptedCancellationCannotCommitSave() async throws {
        let (manager, _, directory) = managerStore(); defer { try? FileManager.default.removeItem(at: directory) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await manager.save(.init(displayName: "Must not save", configuration: .preset(.deepSeek), credential: .replace("key")), expectedRevision: 0)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try await manager.load().instances.isEmpty)
    }

    @Test func refreshAvailabilityGatesMissingLegacyInvalidAndFiltersRefreshAllCandidates() throws {
        let valid = ProviderInstance(providerID: ProviderIdentifiers.deepSeek, displayName: "Valid", credential: .apiKey(value: "key"), configuration: .preset(.deepSeek))
        let missing = ProviderInstance(providerID: ProviderIdentifiers.deepSeek, displayName: "Missing", credential: .none, configuration: .preset(.deepSeek))
        let blank = ProviderInstance(providerID: ProviderIdentifiers.deepSeek, displayName: "Blank", credential: .apiKey(value: "  "), configuration: .preset(.deepSeek))
        let legacy = ProviderInstance(providerID: ProviderIdentifiers.deepSeek, displayName: "Legacy", credential: .keychain(service: "s", account: "a"), configuration: .preset(.deepSeek))
        let invalid = ProviderInstance(providerID: ProviderIdentifiers.kimiChina, displayName: "Mismatch", credential: .apiKey(value: "key"), configuration: .preset(.deepSeek))
        #expect(ProviderInstancePolicy.refreshAvailability(for: valid) == .available)
        #expect(ProviderInstancePolicy.refreshAvailability(for: missing) == .apiKeyRequired)
        #expect(ProviderInstancePolicy.refreshAvailability(for: blank) == .apiKeyRequired)
        #expect(ProviderInstancePolicy.refreshAvailability(for: legacy) == .unsupportedCredential)
        #expect(ProviderInstancePolicy.refreshAvailability(for: invalid) == .unsupportedConfiguration)
        let refreshAll = [valid, missing, blank, legacy, invalid].filter { ProviderInstancePolicy.refreshAvailability(for: $0).canRefresh }
        #expect(refreshAll.map(\.id) == [valid.id])
    }

    @Test func postRenameDurabilityIsReconciledFromVisibleCommit() async throws {
        let (manager, _, directory) = managerStore(directorySync: { _ in
            throw StorageError.postRenameDurability(operation: "sync-directory", code: 5)
        }); defer { try? FileManager.default.removeItem(at: directory) }
        let committed = try await manager.save(.init(displayName: "DeepSeek", configuration: .preset(.deepSeek), credential: .replace("key")), expectedRevision: 0)
        #expect(committed.revision == 1)
        #expect(committed.instances.count == 1)
    }
}
