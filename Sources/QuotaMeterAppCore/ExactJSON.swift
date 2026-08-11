import Foundation
import QuotaMeterDomain

public enum ExactJSONValue: Equatable, Sendable {
    case object([String: ExactJSONValue])
    case array([ExactJSONValue])
    case string(String)
    case number(String)
    case bool(Bool)
    case null
}

public enum ExactJSONParser {
    public static func parse(_ data: Data, maximumDepth: Int = 64) throws -> ExactJSONValue {
        var parser = Parser(bytes: Array(data), maximumDepth: maximumDepth)
        let value = try parser.value(depth: 0)
        parser.whitespace()
        guard parser.index == parser.bytes.count else { throw AdapterError.invalidResponse(.malformedJSON) }
        return value
    }

    private struct Parser {
        let bytes: [UInt8]
        let maximumDepth: Int
        var index = 0

        mutating func whitespace() { while index < bytes.count, [9, 10, 13, 32].contains(bytes[index]) { index += 1 } }
        mutating func value(depth: Int) throws -> ExactJSONValue {
            guard depth <= maximumDepth else { throw AdapterError.invalidResponse(.malformedJSON) }
            whitespace(); guard index < bytes.count else { throw AdapterError.invalidResponse(.malformedJSON) }
            switch bytes[index] {
            case 123: return try object(depth: depth + 1)
            case 91: return try array(depth: depth + 1)
            case 34: return .string(try string())
            case 116: try literal("true"); return .bool(true)
            case 102: try literal("false"); return .bool(false)
            case 110: try literal("null"); return .null
            default: return .number(try number())
            }
        }
        mutating func object(depth: Int) throws -> ExactJSONValue {
            index += 1; whitespace(); var result: [String: ExactJSONValue] = [:]
            if consume(125) { return .object(result) }
            while true {
                whitespace(); guard index < bytes.count, bytes[index] == 34 else { throw AdapterError.invalidResponse(.malformedJSON) }
                let key = try string(); whitespace(); guard consume(58) else { throw AdapterError.invalidResponse(.malformedJSON) }
                guard result[key] == nil else { throw AdapterError.invalidResponse(.malformedJSON) }
                result[key] = try value(depth: depth)
                whitespace(); if consume(125) { return .object(result) }
                guard consume(44) else { throw AdapterError.invalidResponse(.malformedJSON) }
            }
        }
        mutating func array(depth: Int) throws -> ExactJSONValue {
            index += 1; whitespace(); var result: [ExactJSONValue] = []
            if consume(93) { return .array(result) }
            while true {
                result.append(try value(depth: depth)); whitespace()
                if consume(93) { return .array(result) }
                guard consume(44) else { throw AdapterError.invalidResponse(.malformedJSON) }
            }
        }
        mutating func string() throws -> String {
            let start = index; index += 1; var escaped = false
            while index < bytes.count {
                let byte = bytes[index]
                if byte < 0x20 { throw AdapterError.invalidResponse(.malformedJSON) }
                index += 1
                if escaped { escaped = false; continue }
                if byte == 92 { escaped = true; continue }
                if byte == 34 {
                    let data = Data(bytes[start..<index])
                    do { return try JSONDecoder().decode(String.self, from: data) }
                    catch { throw AdapterError.invalidResponse(.malformedJSON) }
                }
            }
            throw AdapterError.invalidResponse(.malformedJSON)
        }
        mutating func number() throws -> String {
            let start = index
            while index < bytes.count, [45, 43, 46, 69, 101].contains(bytes[index]) || (48...57).contains(bytes[index]) { index += 1 }
            guard start < index, let lexeme = String(bytes: bytes[start..<index], encoding: .utf8),
                  lexeme.range(of: #"^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$"#, options: .regularExpression) != nil else {
                throw AdapterError.invalidResponse(.malformedJSON)
            }
            return lexeme
        }
        mutating func literal(_ literal: String) throws {
            let expected = Array(literal.utf8)
            guard index + expected.count <= bytes.count, Array(bytes[index..<(index + expected.count)]) == expected else {
                throw AdapterError.invalidResponse(.malformedJSON)
            }
            index += expected.count
        }
        mutating func consume(_ byte: UInt8) -> Bool {
            guard index < bytes.count, bytes[index] == byte else { return false }
            index += 1; return true
        }
    }
}
