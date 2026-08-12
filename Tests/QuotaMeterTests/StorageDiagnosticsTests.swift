import Foundation
import Testing
@testable import QuotaMeterAppCore

@Test func storageDiagnosticsCoverActionableLoadAndSaveCauses() {
    let cases: [(StorageError, SettingsStorageOperation, [String])] = [
        (.appGroupUnavailable, .load, ["load", "shared container", "reinstall"]),
        (.invalidDocument, .load, ["load", "corrupt or unsupported", "backup"]),
        (.io(operation: "read-settings", code: 13), .load, ["reading the settings file", "errno 13", "permissions"]),
        (.io(operation: "write-temp", code: 28), .save, ["writing a temporary file", "errno 28", "disk space"]),
        (.postRenameDurability(operation: "sync-directory", code: 5), .save, ["may have been saved", "syncing the settings directory", "errno 5", "Reload"]),
        (.cleanupFailed(stage: .directoryScan, code: 13), .save, ["temporary-file directory scan", "errno 13", "permissions"]),
        (.revisionConflict(expected: 4, actual: 5), .save, ["changed elsewhere", "latest version was loaded", "saving again"]),
        (.revisionOverflow, .save, ["revision limit", "Replace"]),
    ]

    for (error, operation, expectedFragments) in cases {
        let message = SettingsStorageDiagnostics.message(for: error, operation: operation)
        for fragment in expectedFragments { #expect(message.localizedCaseInsensitiveContains(fragment)) }
    }
}

@Test func storageDiagnosticsNeverEchoUntrustedOperationOrSettingsContents() {
    let canary = "api-key-SUPER-SECRET"
    let message = SettingsStorageDiagnostics.message(
        for: .io(operation: canary, code: 5), operation: .save)
    #expect(!message.contains(canary))
    #expect(message.contains("settings file operation"))
    #expect(message.contains("errno 5"))
}

@Test func legacyCleanupFailureSpellingHasDocumentedStableFallback() {
    let legacy: StorageError = .cleanupFailed
    #expect(legacy == .cleanupFailed(stage: .directoryScan, code: 5))
}

@Test func cleanupDiagnosticsExposeOnlyAllowListedStageAndErrno() {
    let stages: [(SettingsCleanupStage, String)] = [
        (.directoryScan, "directory scan"),
        (.candidateMetadata, "metadata inspection"),
        (.candidateRemoval, "removal"),
    ]
    let canaries = ["api-key-SUPER-SECRET", "/private/group/container", "quotameter-write-UUID.tmp"]
    for (stage, label) in stages {
        for operation in [SettingsStorageOperation.load, .save] {
            let message = SettingsStorageDiagnostics.message(
                for: .cleanupFailed(stage: stage, code: 13), operation: operation)
            #expect(message.contains("temporary-file \(label) failed (errno 13)"))
            for canary in canaries { #expect(!message.contains(canary)) }
        }
    }
}

@Test func cleanupDirectoryScanFailureRetainsSafeCode() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let nonDirectory = directory.appendingPathComponent("not-a-directory")
    try Data().write(to: nonDirectory)
    let store = AtomicSettingsStore(fileURL: nonDirectory.appendingPathComponent("settings.json"))

    do {
        _ = try await store.read()
        Issue.record("Expected cleanup directory scan failure")
    } catch let error as StorageError {
        guard case let .cleanupFailed(stage, code) = error else {
            Issue.record("Expected typed cleanup failure, got \(error)")
            return
        }
        #expect(stage == .directoryScan)
        #expect(code != 0)
    }
}

@Test func storeDistinguishesReadIOFailureFromInvalidDocument() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    let malformedURL = directory.appendingPathComponent("malformed.json")
    try Data("not-json".utf8).write(to: malformedURL)
    let malformedStore = AtomicSettingsStore(fileURL: malformedURL)
    await #expect(throws: StorageError.invalidDocument) { try await malformedStore.read() }

    let unreadableURL = directory.appendingPathComponent("directory-instead-of-file", isDirectory: true)
    try FileManager.default.createDirectory(at: unreadableURL, withIntermediateDirectories: false)
    let unreadableStore = AtomicSettingsStore(fileURL: unreadableURL)
    do {
        _ = try await unreadableStore.read()
        Issue.record("Expected an I/O read failure")
    } catch let error as StorageError {
        guard case let .io(operation, code) = error else {
            Issue.record("Expected StorageError.io, got \(error)")
            return
        }
        #expect(operation == "read-settings")
        #expect(code != 0)
    }
}

@Test func appSourceRetainsInitializationErrorAndStopsNotificationLoadingOnLoadFailure() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let source = try String(contentsOf: root.appendingPathComponent("App/QuotaMeterApp.swift"), encoding: .utf8)
    #expect(!source.contains("try? SettingsLocation.appGroupURL()"))
    #expect(source.contains("initializationError = error as? StorageError"))
    #expect(source.contains("if let loadError = model.loadError"))
    #expect(source.contains("SettingsStorageDiagnostics.message(for: error, operation: .load)"))
}

@Test func appSourcePropagatesReconciliationStorageErrorsAndSeparatesLaunchServiceFailures() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let source = try String(contentsOf: root.appendingPathComponent("App/QuotaMeterApp.swift"), encoding: .utf8)

    #expect(!source.contains("try? await loginCoordinator.reconcileAndLoad()"))
    #expect(source.contains("let reconciled = try await loginCoordinator.reconcileAndLoad()"))

    let functionStart = try #require(source.range(of: "func setLaunchAtLogin(_ enabled: Bool) async"))
    let functionEnd = try #require(source.range(of: "\n    func refreshNotificationAuthorization()", range: functionStart.lowerBound..<source.endIndex))
    let functionSource = String(source[functionStart.lowerBound..<functionEnd.lowerBound])
    let storageCatch = try #require(functionSource.range(of: "catch let error as StorageError"))
    let genericCatch = try #require(functionSource.range(of: "catch {", range: storageCatch.upperBound..<functionSource.endIndex))

    #expect(storageCatch.lowerBound < genericCatch.lowerBound)
    #expect(functionSource.contains("Self.safeMessage(error, operation: .save)"))
    #expect(functionSource.contains("message = \"Could not update launch at login\""))
}

@Test func revisionConflictDiagnosticReflectsAlreadyReloadedState() {
    let message = SettingsStorageDiagnostics.message(
        for: .revisionConflict(expected: 1, actual: 2), operation: .save)
    #expect(message.contains("latest version was loaded"))
    #expect(!message.localizedCaseInsensitiveContains("reload"))
}

@Test func appSourceGatesLaunchAtLoginOnSuccessfulSettingsReadiness() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let source = try String(contentsOf: root.appendingPathComponent("App/QuotaMeterApp.swift"), encoding: .utf8)

    #expect(source.contains("var settingsReady: Bool { settingsLoaded && !isLoading && loadError == nil }"))
    #expect(source.contains(".disabled(!model.settingsReady)"))

    let functionStart = try #require(source.range(of: "func setLaunchAtLogin(_ enabled: Bool) async"))
    let functionEnd = try #require(source.range(of: "\n    func refreshNotificationAuthorization()", range: functionStart.lowerBound..<source.endIndex))
    let functionSource = String(source[functionStart.lowerBound..<functionEnd.lowerBound])
    #expect(functionSource.contains("guard !shuttingDown, settingsReady, let loginCoordinator else { return }"))
}
