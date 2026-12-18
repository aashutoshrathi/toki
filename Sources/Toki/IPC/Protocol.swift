import Foundation

enum JSONValue: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let int = try? container.decode(Int.self) {
            self = .int(int)
        } else if let double = try? container.decode(Double.self) {
            self = .double(double)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: JSONValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .int(let value): return value
        case .double(let value) where value.rounded() == value: return Int(value)
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        default: return nil
        }
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    subscript(_ key: String) -> JSONValue? {
        guard case .object(let dict) = self else { return nil }
        return dict[key]
    }
}

enum IPCProtocol {
    static let currentMajorVersion = 1
    static let schemaVersion = 1

    static let supportedCapabilities: [String] = [
        "status",
        "usage",
        "resets",
        "agents",
        "remote",
        "ui",
        "sessions",
        "events",
        "services",
        "config",
        "prefs",
        "updates",
        "accounts",
        "doctor"
    ]
}

enum IPCOperationStatus: String, Codable, Sendable {
    case completed
    case accepted
    case outcomeUnknown = "outcome_unknown"
}

struct IPCRequest: Codable, Sendable, Equatable {
    let protocolVersion: Int
    let requestID: String
    let method: String
    let params: [String: JSONValue]

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case requestID = "request_id"
        case method
        case params
    }

    init(
        protocolVersion: Int = IPCProtocol.currentMajorVersion,
        requestID: String = UUID().uuidString.lowercased(),
        method: String,
        params: [String: JSONValue] = [:]
    ) {
        self.protocolVersion = protocolVersion
        self.requestID = requestID
        self.method = method
        self.params = params
    }
}

struct IPCErrorPayload: Codable, Sendable, Equatable {
    let code: String
    let message: String
    let exitCode: Int
    let details: [String: JSONValue]?

    enum CodingKeys: String, CodingKey {
        case code
        case message
        case exitCode = "exit_code"
        case details
    }
}

struct IPCResponse: Codable, Sendable, Equatable {
    let protocolVersion: Int
    let requestID: String
    let ok: Bool
    let status: IPCOperationStatus
    let completeness: String
    let warnings: [JSONValue]
    let data: JSONValue?
    let error: IPCErrorPayload?

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case requestID = "request_id"
        case ok
        case status
        case completeness
        case warnings
        case data
        case error
    }

    static func success(
        requestID: String,
        data: JSONValue,
        status: IPCOperationStatus = .completed,
        completeness: String = "complete",
        warnings: [JSONValue] = []
    ) -> IPCResponse {
        IPCResponse(
            protocolVersion: IPCProtocol.currentMajorVersion,
            requestID: requestID,
            ok: true,
            status: status,
            completeness: completeness,
            warnings: warnings,
            data: data,
            error: nil
        )
    }

    static func failure(
        requestID: String,
        code: String,
        message: String,
        exitCode: Int,
        status: IPCOperationStatus = .completed,
        details: [String: JSONValue]? = nil
    ) -> IPCResponse {
        IPCResponse(
            protocolVersion: IPCProtocol.currentMajorVersion,
            requestID: requestID,
            ok: false,
            status: status,
            completeness: "complete",
            warnings: [],
            data: nil,
            error: IPCErrorPayload(code: code, message: message, exitCode: exitCode, details: details)
        )
    }
}

struct IPCMutationCache: Sendable {
    private var entries: [String: IPCResponse] = [:]
    private var order: [String] = []
    private let capacity: Int

    init(capacity: Int = 128) {
        self.capacity = max(1, capacity)
    }

    func cachedResponse(for requestID: String) -> IPCResponse? {
        entries[requestID]
    }

    mutating func store(_ response: IPCResponse, for requestID: String) {
        if entries[requestID] == nil {
            order.append(requestID)
            if order.count > capacity {
                let evicted = order.removeFirst()
                entries.removeValue(forKey: evicted)
            }
        }
        entries[requestID] = response
    }
}

enum CLIDateFormatter {
    static func iso8601UTC(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func parseISO8601(_ raw: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: raw) { return date }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        if let date = standard.date(from: raw) { return date }
        let dateOnly = DateFormatter()
        dateOnly.locale = Locale(identifier: "en_US_POSIX")
        dateOnly.timeZone = Calendar.current.timeZone
        dateOnly.dateFormat = "yyyy-MM-dd"
        return dateOnly.date(from: raw)
    }

    static func localDayString(_ date: Date, calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
