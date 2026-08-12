import Foundation

public enum DocumentCodec {
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(makeTimestampFormatter().string(from: date))
        }
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            guard let date = makeTimestampFormatter().date(from: value) ?? makeFallbackFormatter().date(from: value) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Expected RFC3339 UTC timestamp")
            }
            return date
        }
        return decoder
    }

    private static func makeTimestampFormatter() -> ISO8601DateFormatter {
        let value = ISO8601DateFormatter()
        value.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        value.timeZone = TimeZone(secondsFromGMT: 0)
        return value
    }
    private static func makeFallbackFormatter() -> ISO8601DateFormatter {
        let value = ISO8601DateFormatter()
        value.formatOptions = [.withInternetDateTime]
        value.timeZone = TimeZone(secondsFromGMT: 0)
        return value
    }
}

public enum MigrationError: Error, Equatable, Sendable {
    case malformedEnvelope
    case futureVersion(found: Int, current: Int)
    case missingMigration(from: Int)
    case invalidCurrentDocument
}

public protocol DocumentMigration: Sendable {
    var sourceVersion: Int { get }
    var destinationVersion: Int { get }
    func migrate(_ data: Data) throws -> Data
}

private struct V1ToV2CredentialTagMigration: DocumentMigration {
    let sourceVersion = 1
    let destinationVersion = 2
    func migrate(_ data: Data) throws -> Data {
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MigrationError.malformedEnvelope
        }
        object["schemaVersion"] = destinationVersion
        return try JSONSerialization.data(withJSONObject: object)
    }
}

private struct V2ToV3ProviderConfigurationMigration: DocumentMigration {
    let sourceVersion = 2
    let destinationVersion = 3
    func migrate(_ data: Data) throws -> Data {
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MigrationError.malformedEnvelope
        }
        object["schemaVersion"] = destinationVersion
        return try JSONSerialization.data(withJSONObject: object)
    }
}

/// A missing schedule means "due now". This gives existing installations one
/// best-effort catch-up on launch without inventing a persisted wall-clock value.
private struct V3ToV4RefreshScheduleMigration: DocumentMigration {
    let sourceVersion = 3
    let destinationVersion = 4
    func migrate(_ data: Data) throws -> Data {
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MigrationError.malformedEnvelope
        }
        object["schemaVersion"] = destinationVersion
        return try JSONSerialization.data(withJSONObject: object)
    }
}

/// v4's singular episode did not identify a rule and cannot safely be attached
/// to the v5 typed-rule model. Remove it and never invent a rule.
private struct V4ToV5TypedAlertMigration: DocumentMigration {
    let sourceVersion = 4
    let destinationVersion = 5
    func migrate(_ data: Data) throws -> Data {
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MigrationError.malformedEnvelope
        }
        if var instances = object["instances"] as? [[String: Any]] {
            for index in instances.indices {
                instances[index].removeValue(forKey: "latestAlertEpisode")
                instances[index].removeValue(forKey: "alertRule")
            }
            object["instances"] = instances
        }
        object["schemaVersion"] = destinationVersion
        return try JSONSerialization.data(withJSONObject: object)
    }
}

public struct SequentialDocumentMigrator: Sendable {
    private let migrations: [Int: any DocumentMigration]
    public init(migrations: [any DocumentMigration] = []) {
        var indexed: [Int: any DocumentMigration] = [
            1: V1ToV2CredentialTagMigration(),
            2: V2ToV3ProviderConfigurationMigration(),
            3: V3ToV4RefreshScheduleMigration(),
            4: V4ToV5TypedAlertMigration(),
        ]
        for migration in migrations { indexed[migration.sourceVersion] = migration }
        self.migrations = indexed
    }

    public func decode(_ data: Data) throws -> SettingsDocument {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = object["schemaVersion"] as? Int else { throw MigrationError.malformedEnvelope }
        guard version <= SchemaConstants.currentVersion else {
            throw MigrationError.futureVersion(found: version, current: SchemaConstants.currentVersion)
        }
        var currentData = data
        var currentVersion = version
        while currentVersion < SchemaConstants.currentVersion {
            guard let migration = migrations[currentVersion], migration.destinationVersion == currentVersion + 1 else {
                throw MigrationError.missingMigration(from: currentVersion)
            }
            currentData = try migration.migrate(currentData)
            currentVersion += 1
        }
        do { return try DocumentCodec.decoder().decode(SettingsDocument.self, from: currentData).validated() }
        catch let error as MigrationError { throw error }
        catch { throw MigrationError.invalidCurrentDocument }
    }
}
