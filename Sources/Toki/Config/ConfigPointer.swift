import CryptoKit
import Foundation

enum JSONPointerError: Error, LocalizedError, Equatable {
    case invalidPointer(String)
    case notFound(String)
    case typeMismatch(String)

    var errorDescription: String? {
        switch self {
        case .invalidPointer(let msg), .notFound(let msg), .typeMismatch(let msg):
            return msg
        }
    }
}

enum JSONPointer {
    static func parseTokens(_ pointer: String) throws -> [String] {
        if pointer.isEmpty { return [] }
        guard pointer.hasPrefix("/") else {
            throw JSONPointerError.invalidPointer("JSON Pointer must be empty or start with `/`: \(pointer)")
        }
        return try pointer.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map { raw in
            var result = ""
            var index = raw.startIndex
            while index < raw.endIndex {
                let ch = raw[index]
                if ch == "~" {
                    let next = raw.index(after: index)
                    guard next < raw.endIndex else {
                        throw JSONPointerError.invalidPointer("Dangling `~` escape in JSON Pointer: \(pointer)")
                    }
                    switch raw[next] {
                    case "0": result.append("~")
                    case "1": result.append("/")
                    default:
                        throw JSONPointerError.invalidPointer("Invalid escape `~\(raw[next])` in JSON Pointer: \(pointer)")
                    }
                    index = raw.index(after: next)
                } else {
                    result.append(ch)
                    index = raw.index(after: index)
                }
            }
            return result
        }
    }

    static func get(_ pointer: String, in root: JSONValue) throws -> JSONValue {
        let tokens = try parseTokens(pointer)
        var current = root
        for token in tokens {
            switch current {
            case .object(let dict):
                guard let next = dict[token] else {
                    throw JSONPointerError.notFound("Path `\(pointer)` not found (missing key `\(token)`).")
                }
                current = next
            case .array(let list):
                guard let idx = parseArrayIndex(token), idx >= 0, idx < list.count else {
                    throw JSONPointerError.notFound("Path `\(pointer)` not found (invalid array index `\(token)`).")
                }
                current = list[idx]
            default:
                throw JSONPointerError.typeMismatch("Cannot traverse scalar value at `\(token)` in `\(pointer)`.")
            }
        }
        return current
    }

    static func set(_ pointer: String, value: JSONValue, in root: JSONValue) throws -> JSONValue {
        let tokens = try parseTokens(pointer)
        if tokens.isEmpty { return value }
        return try setRecursive(tokens: tokens[...], value: value, in: root, fullPointer: pointer)
    }

    static func unset(_ pointer: String, in root: JSONValue) throws -> JSONValue {
        let tokens = try parseTokens(pointer)
        guard !tokens.isEmpty else {
            throw JSONPointerError.invalidPointer("Cannot unset the root document.")
        }
        return try unsetRecursive(tokens: tokens[...], in: root, fullPointer: pointer)
    }

    private static func setRecursive(
        tokens: ArraySlice<String>,
        value: JSONValue,
        in current: JSONValue,
        fullPointer: String
    ) throws -> JSONValue {
        guard let head = tokens.first else { return value }
        let tail = tokens.dropFirst()
        switch current {
        case .object(var dict):
            if tail.isEmpty {
                dict[head] = value
                return .object(dict)
            }
            let child = dict[head] ?? .object([:])
            dict[head] = try setRecursive(tokens: tail, value: value, in: child, fullPointer: fullPointer)
            return .object(dict)
        case .array(var list):
            if head == "-" {
                guard tail.isEmpty else {
                    throw JSONPointerError.invalidPointer("Array append `-` must be the final segment in `\(fullPointer)`.")
                }
                list.append(value)
                return .array(list)
            }
            guard let idx = parseArrayIndex(head), idx >= 0, idx < list.count else {
                throw JSONPointerError.notFound("Invalid array index `\(head)` in `\(fullPointer)`.")
            }
            if tail.isEmpty {
                list[idx] = value
                return .array(list)
            }
            list[idx] = try setRecursive(tokens: tail, value: value, in: list[idx], fullPointer: fullPointer)
            return .array(list)
        default:
            throw JSONPointerError.typeMismatch("Cannot descend into scalar at `\(head)` in `\(fullPointer)`.")
        }
    }

    private static func unsetRecursive(
        tokens: ArraySlice<String>,
        in current: JSONValue,
        fullPointer: String
    ) throws -> JSONValue {
        guard let head = tokens.first else { return current }
        let tail = tokens.dropFirst()
        switch current {
        case .object(var dict):
            guard let existing = dict[head] else {
                throw JSONPointerError.notFound("Path `\(fullPointer)` not found (missing key `\(head)`).")
            }
            if tail.isEmpty {
                dict.removeValue(forKey: head)
                return .object(dict)
            }
            dict[head] = try unsetRecursive(tokens: tail, in: existing, fullPointer: fullPointer)
            return .object(dict)
        case .array(var list):
            guard let idx = parseArrayIndex(head), idx >= 0, idx < list.count else {
                throw JSONPointerError.notFound("Invalid array index `\(head)` in `\(fullPointer)`.")
            }
            if tail.isEmpty {
                list.remove(at: idx)
                return .array(list)
            }
            list[idx] = try unsetRecursive(tokens: tail, in: list[idx], fullPointer: fullPointer)
            return .array(list)
        default:
            throw JSONPointerError.typeMismatch("Cannot descend into scalar at `\(head)` in `\(fullPointer)`.")
        }
    }

    private static func parseArrayIndex(_ token: String) -> Int? {
        if token == "0" { return 0 }
        guard !token.isEmpty, token.first != "0", token.allSatisfy(\.isASCII), token.allSatisfy(\.isNumber) else {
            return nil
        }
        return Int(token)
    }
}

enum ConfigDocument {
    static let secretKeys: Set<String> = ["apiKey", "apiKeyCommand"]

    static func revision(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func redactSecrets(_ value: JSONValue, keyName: String? = nil) -> JSONValue {
        if let keyName, secretKeys.contains(keyName) {
            if case .null = value { return .null }
            return .string("<redacted>")
        }
        switch value {
        case .object(let dict):
            var redacted: [String: JSONValue] = [:]
            for (k, v) in dict {
                redacted[k] = redactSecrets(v, keyName: k)
            }
            return .object(redacted)
        case .array(let list):
            return .array(list.map { redactSecrets($0) })
        default:
            return value
        }
    }

    static func pointerTouchesSecret(_ pointer: String) -> Bool {
        guard let tokens = try? JSONPointer.parseTokens(pointer) else { return false }
        return tokens.contains { secretKeys.contains($0) }
    }

    static func encodePretty(_ value: JSONValue) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}
