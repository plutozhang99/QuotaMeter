import Foundation
import QuotaMeterDomain
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum SettingsLocation {
    public static let fileName = ProductConstants.settingsFileName
    public static func appGroupURL(identifier: String = ProductConstants.appGroupIdentifier, fileManager: FileManager = .default) throws -> URL {
        guard let directory = fileManager.containerURL(forSecurityApplicationGroupIdentifier: identifier) else {
            throw StorageError.appGroupUnavailable
        }
        return directory.appendingPathComponent(fileName, isDirectory: false)
    }
}

public enum StorageError: Error, Equatable, Sendable, CustomStringConvertible {
    case appGroupUnavailable, invalidDocument, revisionConflict(expected: UInt64, actual: UInt64), revisionOverflow
    case io(operation: String, code: Int32), postRenameDurability(operation: String, code: Int32), cleanupFailed, injectedFailure

    public var description: String {
        switch self {
        case .appGroupUnavailable: "Shared container unavailable"
        case .invalidDocument: "Stored settings are malformed or unsupported"
        case let .revisionConflict(expected, actual): "Settings revision conflict (expected \(expected), actual \(actual))"
        case .revisionOverflow: "Settings revision exhausted"
        case let .io(operation, code): "Settings I/O failed during \(operation) (errno \(code))"
        case let .postRenameDurability(operation, code): "Settings were renamed but directory durability is uncertain during \(operation) (errno \(code))"
        case .cleanupFailed: "Owned temporary-file cleanup failed"
        case .injectedFailure: "Atomic commit interrupted"
        }
    }
}

private final class PathLock: @unchecked Sendable { let value = NSLock() }
private final class PathLockRegistry: @unchecked Sendable {
    static let shared = PathLockRegistry()
    private let guardLock = NSLock()
    private var locks: [String: PathLock] = [:]
    func lock(for path: String) -> PathLock {
        guardLock.lock(); defer { guardLock.unlock() }
        if let existing = locks[path] { return existing }
        let created = PathLock(); locks[path] = created; return created
    }
}

public actor AtomicSettingsStore {
    public typealias BeforeRename = @Sendable () throws -> Void
    public typealias DirectorySync = @Sendable (URL) throws -> Void

    private let fileURL: URL
    private let migrator: SequentialDocumentMigrator
    private let beforeRename: BeforeRename
    private let directorySync: DirectorySync
    private let staleTemporaryAge: TimeInterval
    private let pathLock: PathLock
    private var hasPerformedStartupCleanup = false

    public init(
        fileURL: URL,
        migrator: SequentialDocumentMigrator = .init(),
        staleTemporaryAge: TimeInterval = 60 * 60,
        beforeRename: @escaping BeforeRename = {},
        directorySync: @escaping DirectorySync = AtomicSettingsStore.syncDirectory
    ) {
        self.fileURL = fileURL
        self.migrator = migrator
        self.staleTemporaryAge = staleTemporaryAge
        self.beforeRename = beforeRename
        self.directorySync = directorySync
        self.pathLock = PathLockRegistry.shared.lock(for: fileURL.standardizedFileURL.path)
    }

    public func read() throws -> SettingsDocument {
        try withPathLock {
            try performStartupCleanupUnlocked()
            return try readUnlocked()
        }
    }

    @discardableResult
    public func replace(with proposed: SettingsDocument) throws -> SettingsDocument {
        try withPathLock {
            try performStartupCleanupUnlocked()
            let current = try readUnlocked()
            return try commitUnlocked(proposed, expectedRevision: current.revision)
        }
    }

    @discardableResult
    public func update(_ mutate: @Sendable (inout SettingsDocument) throws -> Void) throws -> SettingsDocument {
        try withPathLock {
            try performStartupCleanupUnlocked()
            var document = try readUnlocked()
            let expectedRevision = document.revision
            try mutate(&document)
            guard document.revision == expectedRevision else {
                throw StorageError.revisionConflict(expected: expectedRevision, actual: document.revision)
            }
            return try commitUnlocked(document, expectedRevision: expectedRevision)
        }
    }

    private func withPathLock<T>(_ operation: () throws -> T) rethrows -> T {
        pathLock.value.lock(); defer { pathLock.value.unlock() }
        return try operation()
    }

    private func performStartupCleanupUnlocked() throws {
        guard !hasPerformedStartupCleanup else { return }
        let directory = fileURL.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: directory.path) {
            try sweepOwnedTemporaries(in: directory, olderThan: nil)
        }
        hasPerformedStartupCleanup = true
    }

    private func readUnlocked() throws -> SettingsDocument {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return SettingsDocument(revision: 0) }
        do { return try migrator.decode(Data(contentsOf: fileURL, options: .mappedIfSafe)) }
        catch { throw StorageError.invalidDocument }
    }

    private func commitUnlocked(_ proposed: SettingsDocument, expectedRevision: UInt64) throws -> SettingsDocument {
        let actualRevision = try readUnlocked().revision
        guard proposed.revision == expectedRevision, actualRevision == expectedRevision else {
            throw StorageError.revisionConflict(expected: proposed.revision, actual: actualRevision)
        }
        guard actualRevision < UInt64.max else { throw StorageError.revisionOverflow }
        var document = try proposed.validated()
        document.schemaVersion = SchemaConstants.currentVersion
        document.revision = actualRevision + 1
        document.updatedAt = .now
        let data = try DocumentCodec.encoder().encode(document)
        let canonicalDocument = try migrator.decode(data)
        try atomicCommit(data)
        return canonicalDocument
    }

    private func atomicCommit(_ data: Data) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try sweepOwnedTemporaries(in: directory, olderThan: staleTemporaryAge)
        let name = ProductConstants.ownedTemporaryPrefix + UUID().uuidString + ProductConstants.ownedTemporarySuffix
        let temporary = directory.appendingPathComponent(name)
        var descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        guard descriptor >= 0 else { throw StorageError.io(operation: "open-temp", code: errno) }
        var shouldRemove = true
        defer {
            if descriptor >= 0 { _ = close(descriptor) }
            if shouldRemove { try? FileManager.default.removeItem(at: temporary) }
        }
        try data.withUnsafeBytes { rawBuffer in
            guard var pointer = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            while remaining > 0 {
                let count = write(descriptor, pointer, remaining)
                guard count >= 0 else { throw StorageError.io(operation: "write-temp", code: errno) }
                remaining -= count; pointer = pointer.advanced(by: count)
            }
        }
        guard fsync(descriptor) == 0 else { throw StorageError.io(operation: "sync-temp", code: errno) }
        guard close(descriptor) == 0 else { descriptor = -1; throw StorageError.io(operation: "close-temp", code: errno) }
        descriptor = -1
        try beforeRename()
        guard rename(temporary.path, fileURL.path) == 0 else { throw StorageError.io(operation: "rename", code: errno) }
        shouldRemove = false
        try directorySync(directory)
    }

    private func sweepOwnedTemporaries(in directory: URL, olderThan age: TimeInterval?) throws {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        let files: [URL]
        do { files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: []) }
        catch { throw StorageError.cleanupFailed }
        let cutoff = age.map { Date().addingTimeInterval(-max(0, $0)) }
        for candidate in files {
            let name = candidate.lastPathComponent
            guard name.hasPrefix(ProductConstants.ownedTemporaryPrefix), name.hasSuffix(ProductConstants.ownedTemporarySuffix) else { continue }
            do {
                let values = try candidate.resourceValues(forKeys: keys)
                guard values.isRegularFile == true, isRegularFileWithoutFollowingSymlinks(candidate) else { continue }
                if let cutoff {
                    guard let modified = values.contentModificationDate, modified <= cutoff else { continue }
                }
                try manager.removeItem(at: candidate)
            } catch { throw StorageError.cleanupFailed }
        }
    }

    private func isRegularFileWithoutFollowingSymlinks(_ url: URL) -> Bool {
        var information = stat()
        return url.withUnsafeFileSystemRepresentation { path in
            guard let path, lstat(path, &information) == 0 else { return false }
            return (information.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
        }
    }

    public static func syncDirectory(_ directory: URL) throws {
        let descriptor = open(directory.path, O_RDONLY)
        guard descriptor >= 0 else { throw StorageError.postRenameDurability(operation: "open-directory", code: errno) }
        guard fsync(descriptor) == 0 else {
            let code = errno; _ = close(descriptor)
            throw StorageError.postRenameDurability(operation: "sync-directory", code: code)
        }
        guard close(descriptor) == 0 else { throw StorageError.postRenameDurability(operation: "close-directory", code: errno) }
    }
}
