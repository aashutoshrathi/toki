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

    @discardableResult
    static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return true }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written > 0 {
                    offset += written
                    remaining -= written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    static func writeStdout(_ text: String) {
        let output = text.hasSuffix("\n") ? text : text + "\n"
        if let data = output.data(using: .utf8) {
            _ = writeAll(fd: STDOUT_FILENO, data: data)
        }
    }

    static func writeStderr(_ text: String) {
        let output = text.hasSuffix("\n") ? text : text + "\n"
        if let data = output.data(using: .utf8) {
            _ = writeAll(fd: STDERR_FILENO, data: data)
        }
    }
}

enum CLITerminalStatus {
    enum State: Equatable, Sendable {
        case working
        case blockedPermission
        case clear
    }

    static func sequences(
        for state: State,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        globals: CLIGlobalOptions,
        stderrIsTTY: Bool = isatty(STDERR_FILENO) == 1
    ) -> [String] {
        guard stderrIsTTY,
              !globals.json,
              !globals.quiet,
              !globals.noColor,
              environment["NO_COLOR"] == nil,
              environment["TERM"]?.lowercased() != "dumb" else {
            return []
        }
        var out: [String] = []
        if let rexBlock = environment["REX_BLOCK"], !rexBlock.isEmpty {
            switch state {
            case .working:
                out.append("\u{1B}]7501;state=working:app=toki\u{1B}\\")
            case .blockedPermission:
                out.append("\u{1B}]7501;state=blocked:kind=permission:app=toki\u{1B}\\")
            case .clear:
                out.append("\u{1B}]7501;state=clear\u{1B}\\")
            }
        }
        let isGhostty = environment["TERM_PROGRAM"]?.lowercased() == "ghostty"
            || (environment["GHOSTTY_RESOURCES_DIR"].map { !$0.isEmpty } ?? false)
        if isGhostty {
            switch state {
            case .working:
                out.append("\u{1B}]9;4;3\u{1B}\\")
            case .blockedPermission:
                out.append("\u{1B}]9;4;4\u{1B}\\")
            case .clear:
                out.append("\u{1B}]9;4;0\u{1B}\\")
            }
        }
        return out
    }

    static let rexClearLiteral = "\u{1B}]7501;state=clear\u{1B}\\"
    static let ghosttyClearLiteral = "\u{1B}]9;4;0\u{1B}\\"
    private static let rexClearBytes: [UInt8] = Array(rexClearLiteral.utf8)
    private static let ghosttyClearBytes: [UInt8] = Array(ghosttyClearLiteral.utf8)
    private nonisolated(unsafe) static var signalClearMask: UInt8 = 0

    static func emit(_ state: State, globals: CLIGlobalOptions) {
        let seqs = sequences(for: state, globals: globals)
        if state == .clear {
            signalClearMask = 0
        } else if !seqs.isEmpty {
            _ = rexClearBytes.count
            _ = ghosttyClearBytes.count
            var mask: UInt8 = 0
            if seqs.contains(where: { $0.contains("]7501;") }) { mask |= 1 }
            if seqs.contains(where: { $0.contains("]9;4;") }) { mask |= 2 }
            signalClearMask = mask
        }
        let joined = seqs.joined()
        guard !joined.isEmpty, let data = joined.data(using: .utf8) else { return }
        _ = CLIOutputRenderer.writeAll(fd: STDERR_FILENO, data: data)
    }

    static func writeSignalClear(to fd: Int32, mask: UInt8) {
        if (mask & 1) != 0 {
            rexClearBytes.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    _ = Darwin.write(fd, base, buf.count)
                }
            }
        }
        if (mask & 2) != 0 {
            ghosttyClearBytes.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    _ = Darwin.write(fd, base, buf.count)
                }
            }
        }
    }

    static func clearFromSignalHandler() {
        let mask = signalClearMask
        signalClearMask = 0
        writeSignalClear(to: STDERR_FILENO, mask: mask)
    }
}
