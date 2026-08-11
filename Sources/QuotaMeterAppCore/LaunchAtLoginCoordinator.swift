import Foundation
import QuotaMeterDomain

public protocol LaunchAtLoginServicing: Sendable {
    func isEnabled() async -> Bool
    func setEnabled(_ enabled: Bool) async throws
}

public struct ReconciledLaunchSettings: Equatable, Sendable {
    public let enabled: Bool
    public let document: SettingsDocument
    public init(enabled: Bool, document: SettingsDocument) { self.enabled = enabled; self.document = document }
}

/// Reconciles settings with the operating-system service state. The OS is authoritative on load.
public actor LaunchAtLoginCoordinator {
    private let store: AtomicSettingsStore
    private let service: any LaunchAtLoginServicing

    public init(store: AtomicSettingsStore, service: any LaunchAtLoginServicing) {
        self.store = store; self.service = service
    }

    @discardableResult
    public func reconcile() async throws -> Bool {
        let enabled = await service.isEnabled()
        let document = try await store.read()
        if document.app.launchAtLogin != enabled {
            _ = try await store.update { $0.app.launchAtLogin = enabled }
        }
        return enabled
    }

    /// Returns a document read after any reconciliation commit so UI callers use
    /// the current revision for their next compare-and-swap operation.
    public func reconcileAndLoad() async throws -> ReconciledLaunchSettings {
        let enabled = try await reconcile()
        return .init(enabled: enabled, document: try await store.read())
    }

    @discardableResult
    public func setEnabled(_ requested: Bool) async throws -> Bool {
        let previous = await service.isEnabled()
        if previous != requested { try await service.setEnabled(requested) }
        // Registration can remain disabled while macOS reports approval is required.
        let observed = await service.isEnabled()
        do {
            _ = try await store.update { $0.app.launchAtLogin = observed }
            return observed
        } catch {
            // A post-rename error means the observed state is visible; do not roll the service back.
            if case StorageError.postRenameDurability = error,
               (try? await store.read().app.launchAtLogin) == observed { throw error }
            if previous != observed { try? await service.setEnabled(previous) }
            throw error
        }
    }
}
