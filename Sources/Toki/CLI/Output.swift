import Darwin
import Foundation

struct CLIMeta: Codable, Sendable, Equatable {
    let source: String
    let completeness: String
    let generatedAt: String
    let warnings: [JSONValue]

    enum CodingKeys: String, CodingKey {
        case source
        case completeness
        case generatedAt = "generated_at"
        case warnings
    }
}

struct CLISuccessEnvelope: Codable, Sendable, Equatable {
    let schemaVersion: Int
    let command: String
    let ok: Bool
    let requestID: String
    let meta: CLIMeta
    let data: JSONValue

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case command
        case ok
        case requestID = "request_id"
        case meta
        case data
    }
}

struct CLIErrorDetail: Codable, Sendable, Equatable {
    let code: String
    let message: String
    let details: [String: JSONValue]?
}

struct CLIErrorEnvelope: Codable, Sendable, Equatable {
    let schemaVersion: Int
    let command: String
    let ok: Bool
    let requestID: String
    let meta: CLIMeta
    let error: CLIErrorDetail

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case command
        case ok
        case requestID = "request_id"
        case meta
        case error
    }
}

struct CLICommandOutput: Sendable {
    let command: String
    let requestID: String
    let source: String
    let completeness: String
    let warnings: [JSONValue]
    let data: JSONValue
    let text: String
    let quietText: String?

    init(
        command: String,
        requestID: String = UUID().uuidString.lowercased(),
        source: String,
        completeness: String = "complete",
        warnings: [JSONValue] = [],
        data: JSONValue,
        text: String,
        quietText: String? = nil
    ) {
        self.command = command
        self.requestID = requestID
        self.source = source
        self.completeness = completeness
        self.warnings = warnings
        self.data = data
        self.text = text
        self.quietText = quietText
    }
}

struct CLICommandFailure: Error, Sendable {
    let command: String
    let requestID: String
    let source: String
    let code: String
    let message: String
    let exitCode: CLIExitCode
    let details: [String: JSONValue]?

    init(
        command: String,
        requestID: String = UUID().uuidString.lowercased(),
        source: String = "cli",
        code: String,
        message: String,
        exitCode: CLIExitCode,
        details: [String: JSONValue]? = nil
    ) {
        self.command = command
        self.requestID = requestID
        self.source = source
        self.code = code
        self.message = message
        self.exitCode = exitCode
        self.details = details
    }
}

enum CLIOutputRenderer {
    static func encodeJSON<T: Encodable>(_ value: T, pretty: Bool = false) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else {
            return #"{"ok":false,"error":{"code":"encode_failed","message":"Failed to encode JSON output"}}"#
        }
        return text
    }

    static func renderSuccess(_ output: CLICommandOutput, globals: CLIGlobalOptions, now: Date = Date()) -> String? {
        if globals.json {
            let envelope = CLISuccessEnvelope(
                schemaVersion: IPCProtocol.schemaVersion,
                command: output.command,
                ok: true,
                requestID: output.requestID,
                meta: CLIMeta(
                    source: output.source,
                    completeness: output.completeness,
                    generatedAt: CLIDateFormatter.iso8601UTC(now),
                    warnings: output.warnings
                ),
                data: output.data
            )
            return encodeJSON(envelope, pretty: isatty(STDOUT_FILENO) == 1)
        }
        if globals.quiet {
            return output.quietText
        }
        return output.text
    }

    static func renderFailure(_ failure: CLICommandFailure, globals: CLIGlobalOptions, now: Date = Date()) -> String {
        if globals.json {
            let envelope = CLIErrorEnvelope(
                schemaVersion: IPCProtocol.schemaVersion,
                command: failure.command,
                ok: false,
                requestID: failure.requestID,
                meta: CLIMeta(
                    source: failure.source,
                    completeness: "complete",
                    generatedAt: CLIDateFormatter.iso8601UTC(now),
                    warnings: []
                ),
                error: CLIErrorDetail(
                    code: failure.code,
                    message: failure.message,
                    details: failure.details
                )
            )
            return encodeJSON(envelope, pretty: isatty(STDERR_FILENO) == 1)
        }
        return "Error (\(failure.code)): \(failure.message)"
    }

    static func writeStdout(_ text: String) {
        let output = text.hasSuffix("\n") ? text : text + "\n"
        if let data = output.data(using: .utf8) {
            FileHandle.standardOutput.write(data)
        }
    }

    static func writeStderr(_ text: String) {
        let output = text.hasSuffix("\n") ? text : text + "\n"
        if let data = output.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}
