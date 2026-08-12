import Foundation

public enum DocumentCodec {
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            do { try container.encode(try RFC3339DateCodec.encode(date)) }
            catch {
                throw EncodingError.invalidValue(date, .init(codingPath: encoder.codingPath,
                    debugDescription: "Date is not finite or is outside RFC3339's four-digit year range"))
            }
        }
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            guard let date = RFC3339DateCodec.decode(value) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Expected RFC3339 timestamp")
            }
            return date
        }
        return decoder
    }
}

/// A deterministic RFC3339 codec that never combines the Unix epoch offset with
/// a `Double`. Keeping all floating-point work in Date's reference coordinates
/// is what makes adjacent representable dates round-trip exactly.
private enum RFC3339DateCodec {
    private static let minimumReferenceSeconds = -63_113_904_000.0 // 0001-01-01T00:00:00Z
    private static let maximumReferenceSeconds = 252_423_993_600.0 // 10000-01-01T00:00:00Z
    private static let referenceDaysFrom1970: Int64 = 11_323
    /// Shortest decimal Double text needs at most 324 fixed secfrac digits
    /// (`Double.leastNonzeroMagnitude`); 1,024 leaves deliberate headroom while
    /// bounding untrusted timestamp parsing.
    private static let maximumFractionDigits = 1_024
    private static let maximumTimestampBytes = 19 + 1 + maximumFractionDigits + 6

    private enum CodecError: Error { case unsupportedDate }

    static func encode(_ date: Date) throws -> String {
        let value = date.timeIntervalSinceReferenceDate
        guard value.isFinite, value >= minimumReferenceSeconds, value < maximumReferenceSeconds else {
            throw CodecError.unsupportedDate
        }

        let towardZero = Int64(value)
        let negativeFraction = value < 0 && value != Double(towardZero)
        let whole = negativeFraction ? towardZero - 1 : towardZero
        let magnitude = negativeFraction ? Double(towardZero) - value : value - Double(towardZero)
        var fraction = fixedFractionDigits(of: magnitude)
        if negativeFraction { fraction = decimalComplement(fraction) }
        while fraction.count < 3 { fraction.append("0") }
        guard fraction.count <= maximumFractionDigits else { throw CodecError.unsupportedDate }

        let day = floorDiv(whole, 86_400)
        let secondOfDay = whole - day * 86_400
        let civil = civilFromDays(day + referenceDaysFrom1970)
        let hour = secondOfDay / 3_600
        let minute = secondOfDay % 3_600 / 60
        let second = secondOfDay % 60
        return four(civil.year) + "-" + two(civil.month) + "-" + two(civil.day) + "T"
            + two(hour) + ":" + two(minute) + ":" + two(second) + "." + fraction + "Z"
    }

    static func decode(_ string: String) -> Date? {
        // Bound untrusted input before materializing the UTF-8 parser buffer.
        guard string.utf8.count <= maximumTimestampBytes else { return nil }
        let bytes = Array(string.utf8)
        guard bytes.count >= 20,
              bytes[4] == 45, bytes[7] == 45, bytes[10] == 84,
              bytes[13] == 58, bytes[16] == 58,
              let year = number(bytes, 0, 4), (1...9999).contains(year),
              let month = number(bytes, 5, 2), (1...12).contains(month),
              let day = number(bytes, 8, 2), day >= 1, day <= daysInMonth(year, month),
              let hour = number(bytes, 11, 2), hour < 24,
              let minute = number(bytes, 14, 2), minute < 60,
              let second = number(bytes, 17, 2), second < 60 else { return nil }

        var index = 19
        var fractionDigits: [UInt8] = []
        if index < bytes.count, bytes[index] == 46 {
            index += 1
            let start = index
            while index < bytes.count, isDigit(bytes[index]) {
                guard index - start < maximumFractionDigits else { return nil }
                fractionDigits.append(bytes[index]); index += 1
            }
            guard index > start else { return nil }
        }

        let offset: Int64
        if index < bytes.count, bytes[index] == 90 {
            offset = 0; index += 1
        } else if index < bytes.count, bytes[index] == 43 || bytes[index] == 45 {
            let sign: Int64 = bytes[index] == 43 ? 1 : -1
            index += 1
            guard let zoneHour = number(bytes, index, 2), zoneHour < 24 else { return nil }
            index += 2
            if index < bytes.count, bytes[index] == 58 { index += 1 }
            guard let zoneMinute = number(bytes, index, 2), zoneMinute < 60 else { return nil }
            index += 2
            offset = sign * Int64(zoneHour * 3_600 + zoneMinute * 60)
        } else { return nil }
        guard index == bytes.count else { return nil }

        let localDays = daysFromCivil(year, month, day) - referenceDaysFrom1970
        let localWhole = localDays * 86_400 + Int64(hour * 3_600 + minute * 60 + second)
        let whole = localWhole - offset
        guard whole >= Int64(minimumReferenceSeconds), whole < Int64(maximumReferenceSeconds) else { return nil }
        guard !fractionDigits.isEmpty else { return Date(timeIntervalSinceReferenceDate: Double(whole)) }

        let digits = String(decoding: fractionDigits, as: UTF8.self)
        let value: Double
        if whole < 0, fractionDigits.contains(where: { $0 != 48 }) {
            let remainderDigits = decimalComplement(digits)
            guard let remainder = Double("0." + remainderDigits) else { return nil }
            value = Double(whole + 1) - remainder
        } else {
            guard let fraction = Double("0." + digits) else { return nil }
            value = Double(whole) + fraction
        }
        guard value.isFinite, value >= minimumReferenceSeconds, value < maximumReferenceSeconds else { return nil }
        return Date(timeIntervalSinceReferenceDate: value)
    }

    /// Converts Double's locale-independent shortest decimal (which may contain
    /// an exponent) into fixed fractional digits without changing its value.
    private static func fixedFractionDigits(of value: Double) -> String {
        guard value != 0 else { return "000" }
        let text = String(value).lowercased()
        let parts = text.split(separator: "e", omittingEmptySubsequences: false)
        let mantissa = String(parts[0])
        let exponent = parts.count == 2 ? Int(parts[1])! : 0
        let dot = mantissa.firstIndex(of: ".")
        let decimalPosition = dot.map { mantissa.distance(from: mantissa.startIndex, to: $0) } ?? mantissa.count
        let digits = mantissa.filter { $0 != "." }
        let position = decimalPosition + exponent
        var result: String
        if position <= 0 { result = String(repeating: "0", count: -position) + digits }
        else if position < digits.count { result = String(digits.dropFirst(position)) }
        else { result = "" }
        while result.last == "0" { result.removeLast() }
        return result.isEmpty ? "000" : result
    }

    /// Returns the same-width decimal digits for `1 - 0.<digits>`.
    private static func decimalComplement(_ digits: String) -> String {
        var result = digits.utf8.map { UInt8(9 - ($0 - 48)) }
        var carry: UInt8 = 1
        for index in result.indices.reversed() where carry != 0 {
            let sum = result[index] + carry
            result[index] = sum == 10 ? 0 : sum
            carry = sum == 10 ? 1 : 0
        }
        return String(decoding: result.map { $0 + 48 }, as: UTF8.self)
    }

    private static func number(_ bytes: [UInt8], _ start: Int, _ count: Int) -> Int? {
        guard start >= 0, count > 0, start + count <= bytes.count else { return nil }
        var result = 0
        for byte in bytes[start..<(start + count)] {
            guard isDigit(byte) else { return nil }
            result = result * 10 + Int(byte - 48)
        }
        return result
    }

    private static func isDigit(_ byte: UInt8) -> Bool { byte >= 48 && byte <= 57 }
    private static func two(_ value: Int64) -> String { value < 10 ? "0\(value)" : "\(value)" }
    private static func four(_ value: Int64) -> String { String(repeating: "0", count: 4 - String(value).count) + String(value) }
    private static func floorDiv(_ value: Int64, _ divisor: Int64) -> Int64 {
        let quotient = value / divisor
        return value < 0 && value % divisor != 0 ? quotient - 1 : quotient
    }
    private static func isLeapYear(_ year: Int) -> Bool { year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) }
    private static func daysInMonth(_ year: Int, _ month: Int) -> Int {
        [31, isLeapYear(year) ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
    }

    // Howard Hinnant's civil calendar algorithms, with day zero at 1970-01-01.
    private static func daysFromCivil(_ year: Int, _ month: Int, _ day: Int) -> Int64 {
        var y = Int64(year)
        let m = Int64(month)
        y -= m <= 2 ? 1 : 0
        let era = floorDiv(y, 400)
        let yearOfEra = y - era * 400
        let adjustedMonth = m + (m > 2 ? -3 : 9)
        let dayOfYear = (153 * adjustedMonth + 2) / 5 + Int64(day) - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    private static func civilFromDays(_ days: Int64) -> (year: Int64, month: Int64, day: Int64) {
        let z = days + 719_468
        let era = floorDiv(z, 146_097)
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        var year = yearOfEra + era * 400
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let monthPrime = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * monthPrime + 2) / 5 + 1
        let month = monthPrime + (monthPrime < 10 ? 3 : -9)
        year += month <= 2 ? 1 : 0
        return (year, month, day)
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
