import Foundation
import QuotaMeterDomain

public enum CredentialEdit: Equatable, Sendable {
    /// Keep the persisted credential without returning it to the UI.
    case preserve
    case replace(String)
    case clear
}

public struct ProviderInstanceInput: Equatable, Sendable {
    public var id: UUID?
    public var displayName: String
    public var configuration: ProviderConfiguration
    public var credential: CredentialEdit

    public init(id: UUID? = nil, displayName: String, configuration: ProviderConfiguration, credential: CredentialEdit) {
        self.id = id; self.displayName = displayName; self.configuration = configuration; self.credential = credential
    }
}

public enum ProviderInstanceManagerError: Error, Equatable, Sendable, CustomStringConvertible {
    case instanceNotFound
    case emptyDisplayName
    case credentialRequired
    case credentialBoundaryChanged
    case invalidConfiguration
    case widgetLimit

    public var description: String {
        switch self {
        case .instanceNotFound: "Provider instance no longer exists"
        case .emptyDisplayName: "Display name is required"
        case .credentialRequired: "Enter an API key"
        case .credentialBoundaryChanged: "The credential destination changed. Explicitly replace or clear the API key."
        case .invalidConfiguration: "Provider configuration is invalid"
        case .widgetLimit: "The widget can show at most four instances"
        }
    }
}

public enum RefreshAvailability: Equatable, Sendable {
    case available
    case apiKeyRequired
    case unsupportedCredential
    case unsupportedConfiguration

    public var canRefresh: Bool { self == .available }
    public var reason: String? {
        switch self {
        case .available: nil
        case .apiKeyRequired: "API key required"
        case .unsupportedCredential: "Unsupported credential"
        case .unsupportedConfiguration: "Unsupported provider configuration"
        }
    }
}

public enum ProviderInstancePolicy {
    /// Preservation is only safe within one credential destination. Generic URL
    /// paths and response mappings may change, but origin/header/prefix may not.
    public static func canPreserveCredential(from old: ProviderConfiguration?, to new: ProviderConfiguration) -> Bool {
        switch (old, new) {
        case let (.preset(lhs)?, .preset(rhs)): return lhs == rhs
        case let (.generic(lhs)?, .generic(rhs)):
            return normalizedOrigin(lhs.url) == normalizedOrigin(rhs.url)
                && lhs.credentialHeader.lowercased() == rhs.credentialHeader.lowercased()
                && lhs.credentialPrefix == rhs.credentialPrefix
        default: return false
        }
    }

    public static func refreshAvailability(for instance: ProviderInstance, registry: AdapterRegistry = .init()) -> RefreshAvailability {
        switch instance.credential {
        case let .apiKey(value):
            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .apiKeyRequired }
        case .none: return .apiKeyRequired
        case .keychain: return .unsupportedCredential
        }
        do { _ = try registry.adapter(for: instance); return .available }
        catch { return .unsupportedConfiguration }
    }

    private static func normalizedOrigin(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return nil }
        return "https://\(host):\(url.port ?? 443)"
    }
}

/// CAS-oriented CRUD boundary shared by the Settings UI and tests. API key values
/// only enter through `CredentialEdit.replace`; reads return the domain document,
/// but UI code must never copy an existing key into an editable field.
public actor ProviderInstanceManager {
    private let store: AtomicSettingsStore
    private let registry: AdapterRegistry

    public init(store: AtomicSettingsStore, registry: AdapterRegistry = .init()) {
        self.store = store; self.registry = registry
    }

    public func load() async throws -> SettingsDocument { try await store.read() }

    @discardableResult
    public func save(_ input: ProviderInstanceInput, expectedRevision: UInt64) async throws -> SettingsDocument {
        let current = try await store.read()
        guard current.revision == expectedRevision else {
            throw StorageError.revisionConflict(expected: expectedRevision, actual: current.revision)
        }
        let name = input.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ProviderInstanceManagerError.emptyDisplayName }
        do { _ = try registry.adapter(for: input.configuration) }
        catch { throw ProviderInstanceManagerError.invalidConfiguration }

        var proposed = current
        if let id = input.id {
            guard let index = proposed.instances.firstIndex(where: { $0.id == id }) else {
                throw ProviderInstanceManagerError.instanceNotFound
            }
            let old = proposed.instances[index]
            if input.credential == .preserve,
               !ProviderInstancePolicy.canPreserveCredential(from: old.configuration, to: input.configuration) {
                throw ProviderInstanceManagerError.credentialBoundaryChanged
            }
            let credential = try resolvedCredential(input.credential, existing: old.credential)
            var replacement = old
            replacement.providerID = input.configuration.canonicalProviderID
            replacement.displayName = name
            replacement.configuration = input.configuration
            replacement.credential = credential
            // Boundary equivalence governs only whether an existing key may be
            // reused. Any configuration change invalidates provider-derived data.
            if old.configuration != replacement.configuration || old.credential != credential {
                replacement.latestSnapshot = nil
                replacement.latestError = nil
                replacement.latestRefresh = nil
                replacement.refreshSchedule = nil
                replacement.latestAlertEpisode = nil
                // Configuration equality is the only established stable-metric
                // identity guarantee. Credential-only edits retain the rule.
                if old.configuration != replacement.configuration { replacement.alertRule = nil }
            }
            proposed.instances[index] = replacement
        } else {
            let credential = try resolvedCredential(input.credential, existing: nil)
            proposed.instances.append(.init(id: UUID(), providerID: input.configuration.canonicalProviderID,
                displayName: name, credential: credential, configuration: input.configuration))
        }
        do { _ = try proposed.validated() }
        catch { throw ProviderInstanceManagerError.invalidConfiguration }
        try Task.checkCancellation()
        let expectedInstances = proposed.instances
        let editedID = input.id
        return try await replaceReconciling(proposed) { visible in
            guard let id = editedID else {
                return visible.instances.count == expectedInstances.count && visible.instances.last == expectedInstances.last
            }
            return visible.instances.first(where: { $0.id == id }) == expectedInstances.first(where: { $0.id == id })
        }
    }

    @discardableResult
    public func delete(id: UUID, expectedRevision: UInt64) async throws -> SettingsDocument {
        let current = try await store.read()
        guard current.revision == expectedRevision else {
            throw StorageError.revisionConflict(expected: expectedRevision, actual: current.revision)
        }
        guard current.instances.contains(where: { $0.id == id }) else { throw ProviderInstanceManagerError.instanceNotFound }
        var proposed = current
        proposed.instances.removeAll { $0.id == id }
        proposed.widget.selectedInstanceIDs.removeAll { $0 == id }
        return try await replaceReconciling(proposed) { !$0.instances.contains(where: { $0.id == id }) }
    }

    @discardableResult
    public func setWidgetSelection(id: UUID, selected: Bool, expectedRevision: UInt64) async throws -> SettingsDocument {
        let current = try await store.read()
        guard current.revision == expectedRevision else {
            throw StorageError.revisionConflict(expected: expectedRevision, actual: current.revision)
        }
        guard current.instances.contains(where: { $0.id == id }) else { throw ProviderInstanceManagerError.instanceNotFound }
        var proposed = current
        proposed.widget.selectedInstanceIDs.removeAll { $0 == id }
        if selected {
            guard proposed.widget.selectedInstanceIDs.count < SchemaConstants.maximumWidgetInstances else {
                throw ProviderInstanceManagerError.widgetLimit
            }
            proposed.widget.selectedInstanceIDs.append(id)
        }
        let expectedSelection = proposed.widget.selectedInstanceIDs
        return try await replaceReconciling(proposed) { $0.widget.selectedInstanceIDs == expectedSelection }
    }

    @discardableResult
    public func setAlertRule(instanceID: UUID, rule: AlertRule?, expectedRevision: UInt64) async throws -> SettingsDocument {
        let current = try await store.read()
        guard current.revision == expectedRevision else {
            throw StorageError.revisionConflict(expected: expectedRevision, actual: current.revision)
        }
        guard let index = current.instances.firstIndex(where: { $0.id == instanceID }) else {
            throw ProviderInstanceManagerError.instanceNotFound
        }
        let normalized: AlertRule?
        do { normalized = try rule?.normalized() }
        catch { throw ProviderInstanceManagerError.invalidConfiguration }
        var proposed = current
        let existing = proposed.instances[index].alertRule
        let equivalent = existing.flatMap { old in normalized.map { old.isSemanticallyEquivalent(to: $0) } } == true
        if !equivalent, existing != normalized {
            proposed.instances[index].alertRule = normalized
            proposed.instances[index].latestAlertEpisode = nil
        }
        let expectedRule = proposed.instances[index].alertRule
        let expectedEpisode = proposed.instances[index].latestAlertEpisode
        return try await replaceReconciling(proposed) { visible in
            guard let value = visible.instances.first(where: { $0.id == instanceID }) else { return false }
            return value.alertRule == expectedRule && value.latestAlertEpisode == expectedEpisode
        }
    }

    @discardableResult
    public func setNotificationsEnabled(_ enabled: Bool, expectedRevision: UInt64) async throws -> SettingsDocument {
        let current = try await store.read()
        guard current.revision == expectedRevision else {
            throw StorageError.revisionConflict(expected: expectedRevision, actual: current.revision)
        }
        var proposed = current
        proposed.app.notificationsEnabled = enabled
        return try await replaceReconciling(proposed) { $0.app.notificationsEnabled == enabled }
    }

    private func resolvedCredential(_ edit: CredentialEdit, existing: CredentialReference?) throws -> CredentialReference {
        switch edit {
        case .preserve:
            guard let existing else { throw ProviderInstanceManagerError.credentialRequired }
            return existing
        case let .replace(key):
            let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { throw ProviderInstanceManagerError.credentialRequired }
            return .apiKey(value: key)
        case .clear:
            return .none
        }
    }

    private func replaceReconciling(
        _ proposed: SettingsDocument,
        matches: @Sendable (SettingsDocument) -> Bool
    ) async throws -> SettingsDocument {
        do { return try await store.replace(with: proposed) }
        catch let error as StorageError {
            guard case .postRenameDurability = error else { throw error }
            let visible = try await store.read()
            guard visible.revision == proposed.revision + 1, matches(visible) else { throw error }
            return visible
        }
    }
}
