import Foundation

/// Exact base-10 input. At most 38 significant digits are accepted, matching Foundation Decimal capacity.
public struct ExactDecimal: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public static let maximumSignificantDigits = 38
    public let text: String
    public let sourceText: String
    public let decimal: Decimal

    public init(_ input: String) throws {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.range(of: #"^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$"#, options: .regularExpression) != nil else {
            throw ExactDecimalError.invalid
        }
        let mantissa = value.split(whereSeparator: { $0 == "e" || $0 == "E" })[0]
        let digits = mantissa.filter(\.isNumber)
        let significant = digits.drop(while: { $0 == "0" }).count
        guard max(1, significant) <= Self.maximumSignificantDigits,
              let parsed = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")),
              NSDecimalNumber(decimal: parsed) != .notANumber,
              parsed != 0 || !digits.contains(where: { $0 != "0" }) else { throw ExactDecimalError.invalid }
        // Verify the retained lexeme resolves to exactly the Decimal we expose.
        guard Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")) == parsed else { throw ExactDecimalError.invalid }
        self.sourceText = value
        self.text = value.contains("e") || value.contains("E") ? NSDecimalNumber(decimal: parsed).stringValue : value
        self.decimal = parsed
    }

    public var description: String { text }
    public var isPositive: Bool { decimal > 0 }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        try self.init(container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(text)
    }
}

public enum ExactDecimalError: Error, Equatable, Sendable { case invalid }
