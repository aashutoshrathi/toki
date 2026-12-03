import Foundation
import os

struct CredentialAccessRestrictedError: Error, LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

enum SecretResolver {
    static func resolve(account: AccountConfig, allowsKeyCommands: Bool = true) throws -> String {
        if let apiKey = account.apiKey, !apiKey.isEmpty {
            return apiKey
        }
        if let envName = account.apiKeyEnv, let value = ProcessInfo.processInfo.environment[envName], !value.isEmpty {
            return value
        }
        if let command = account.apiKeyCommand, !command.isEmpty {
            guard allowsKeyCommands else {
                throw CredentialAccessRestrictedError(
                    reason: "API key command blocked in standalone mode; open Toki.app or pass --allow-key-commands."
                )
            }
            let value = try runShell(command).trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { return value }
        }
        throw LocalizedErrorMessage("No API key configured for \(account.name)")
    }

    /// - Parameter timeout: how long the command may run. The default suits a non-interactive
    ///   key-fetching command. A command that can legitimately block on the user - a Keychain
    ///   read, which puts up an access prompt - needs far longer, because the clock is really
    ///   measuring how quickly someone notices a dialog.
    static func runShell(_ command: String, timeout: TimeInterval = 15, loadLoginProfile: Bool = true) throws -> String {
        let process = Process()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        // The login shell (-l) resolves user-managed PATH entries, but login profiles are
        // allowed to print, and anything they emit lands ahead of the command's own output -
        // a Keychain credential read comes back as "banner text\n{json}" and fails parsing.
        // A sentinel printed after the profiles have run marks where real output begins;
        // everything before it is discarded, on stderr too so a profile warning can't
        // garble a surfaced error.
        let sentinel = "__TOKI_OUTPUT_\(UUID().uuidString)__"
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = [loadLoginProfile ? "-lc" : "-fc", "printf '%s' '\(sentinel)'; printf '%s' '\(sentinel)' >&2; \(command)"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        // Register terminationHandler before run() instead of calling waitUntilExit() on another
        // thread: NSConcreteTask's off-thread waitUntilExit() polls slowly and can miss fast child
        // exits under load, causing spurious timeouts.
        let exitSemaphore = DispatchSemaphore(value: 0)
        let terminationStatus = OSAllocatedUnfairLock<Int32?>(initialState: nil)
        process.terminationHandler = { finished in
            terminationStatus.withLock { $0 = finished.terminationStatus }
            exitSemaphore.signal()
        }

        try process.run()
        // Accumulate as bytes arrive rather than waiting for EOF. A background grandchild can
        // inherit the pipe and keep it open after the command exits; readDataToEndOfFile would
        // then discard output the command already produced.
        let outputData = OSAllocatedUnfairLock(initialState: Data())
        let errorData = OSAllocatedUnfairLock(initialState: Data())
        let pipeGroup = DispatchGroup()
        let outputReader = outputPipe.fileHandleForReading
        let errorReader = errorPipe.fileHandleForReading
        pipeGroup.enter()
        outputReader.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                pipeGroup.leave()
            } else {
                outputData.withLock { $0.append(data) }
            }
        }
        pipeGroup.enter()
        errorReader.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                pipeGroup.leave()
            } else {
                errorData.withLock { $0.append(data) }
            }
        }

        // Bounded so a hung process can't block Toki indefinitely.
        let deadline = DispatchTime.now() + timeout
        let exited = exitSemaphore.wait(timeout: deadline) == .success
        if !exited {
            process.terminate()
            if exitSemaphore.wait(timeout: .now() + 1) != .success,
               process.isRunning,
               process.processIdentifier > 0 {
                kill(process.processIdentifier, SIGKILL)
                _ = exitSemaphore.wait(timeout: .now() + 1)
            }
            _ = pipeGroup.wait(timeout: .now() + 2)
            outputReader.readabilityHandler = nil
            errorReader.readabilityHandler = nil
            throw LocalizedErrorMessage("API key command timed out")
        }
        _ = pipeGroup.wait(timeout: .now() + 2)
        outputReader.readabilityHandler = nil
        errorReader.readabilityHandler = nil

        let rawOutput = outputData.withLock { $0 }
        let rawError = errorData.withLock { $0 }
        let output = discardingLoginShellNoise(String(data: rawOutput, encoding: .utf8) ?? "", before: sentinel)
        let error = discardingLoginShellNoise(String(data: rawError, encoding: .utf8) ?? "", before: sentinel)
        let status = terminationStatus.withLock { $0 } ?? process.terminationStatus
        guard status == 0 else {
            let message = error.trimmingCharacters(in: .whitespacesAndNewlines)
            throw LocalizedErrorMessage(message.isEmpty ? "API key command failed" : message)
        }
        return output
    }

    static func discardingLoginShellNoise(_ text: String, before sentinel: String) -> String {
        guard let range = text.range(of: sentinel) else { return text }
        return String(text[range.upperBound...])
    }
}
