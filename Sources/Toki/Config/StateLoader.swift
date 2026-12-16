import Foundation

enum StateLoader {
    static var path: String {
        if let path = ProcessInfo.processInfo.environment["TOKI_STATE"], !path.isEmpty {
            return expandedPath(path)
        }
        if let path = ProcessInfo.processInfo.environment["TOKENBAR_STATE"], !path.isEmpty {
            return expandedPath(path)
        }
        // Every recorded event saves the whole state, so a test that exercises notifications
        // would otherwise replace the state of the Toki the developer is actually running -
        // real history and preferences swapped for a fixture. Tests that assert on the file
        // set TOKI_STATE themselves; the rest get a throwaway path per test process.
        if isRunningTests {
            return expandedPath("\(NSTemporaryDirectory())toki-tests-\(ProcessInfo.processInfo.processIdentifier)/usage-state.json")
        }

        let preferred = expandedPath(defaultStatePath)
        let legacy = expandedPath(legacyStatePath)
        if !FileManager.default.fileExists(atPath: preferred),
           FileManager.default.fileExists(atPath: legacy) {
            return legacy
        }
        return preferred
    }

    // XCTestConfigurationFilePath is set by the XCTest runner; the class check covers a test
    // bundle that loads XCTest without it. Neither is true in the app.
    private static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    static func load() -> UsageState {
        let path = Self.path
        guard FileManager.default.fileExists(atPath: path) else {
            return UsageState()
        }
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            return try JSONDecoder.toki.decode(UsageState.self, from: data)
        } catch {
            DiagnosticLogger.shared.record(.error, component: "state", code: "load_failed", detail: diagnosticErrorDetail(error))
            // Falling back to an empty state means the next save overwrites whatever could not
            // be read - silently destroying accumulated history over what may be a single
            // unrecognized field. Set the unreadable file aside first so it is recoverable.
            preserveUnreadableState(at: path)
            return UsageState()
        }
    }

    private static func preserveUnreadableState(at path: String) {
        let backup = path + ".unreadable"
        try? FileManager.default.removeItem(atPath: backup)
        do {
            try FileManager.default.copyItem(atPath: path, toPath: backup)
            DiagnosticLogger.shared.record(.warning, component: "state", code: "state_preserved", detail: backup)
        } catch {
            DiagnosticLogger.shared.record(.error, component: "state", code: "state_preserve_failed", detail: diagnosticErrorDetail(error))
        }
    }

    static func loadReadOnly(at customPath: String? = nil) throws -> UsageState? {
        let targetPath = customPath ?? Self.path
        guard FileManager.default.fileExists(atPath: targetPath) else {
            return nil
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: targetPath))
        return try JSONDecoder.toki.decode(UsageState.self, from: data)
    }

    static func saveThrowing(_ state: UsageState) throws {
        let path = Self.path
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try SecureStore.write(data: JSONEncoder.toki.encode(state), to: url)
    }

    static func save(_ state: UsageState) {
        do {
            try saveThrowing(state)
        } catch {
            DiagnosticLogger.shared.record(.error, component: "state", code: "save_failed", detail: diagnosticErrorDetail(error))
        }
    }
}
