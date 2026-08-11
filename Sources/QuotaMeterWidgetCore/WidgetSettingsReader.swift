import Foundation
import QuotaMeterDomain

public enum WidgetReadError: Error, Equatable, Sendable {
    case notConfigured
    case corruptOrUnsupported
}

/// Read-only projection used by the widget target. This module intentionally has no write or HTTP API.
public struct WidgetSettingsReader: Sendable {
    private let fileURL: URL
    private let migrator: SequentialDocumentMigrator
    public init(fileURL: URL, migrator: SequentialDocumentMigrator = .init()) {
        self.fileURL = fileURL; self.migrator = migrator
    }
    public func read() throws -> SettingsDocument {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { throw WidgetReadError.notConfigured }
        do { return try migrator.decode(Data(contentsOf: fileURL, options: .mappedIfSafe)) }
        catch { throw WidgetReadError.corruptOrUnsupported }
    }
    public func selectedInstances() throws -> [ProviderInstance] {
        let document = try read()
        let selected = Set(document.widget.selectedInstanceIDs)
        return document.instances.filter { selected.contains($0.id) }
    }
}
