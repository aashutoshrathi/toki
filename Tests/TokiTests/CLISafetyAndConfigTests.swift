import Foundation
import XCTest
@testable import Toki

final class CLISafetyAndConfigTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("toki-cli-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testJSONPointerPreservesUnknownKeysAndEscapes() throws {
        let doc: JSONValue = .object([
            "refreshMinutes": .int(5),
            "custom/field~1": .string("keep-me"),
            "accounts": .array([
                .object(["id": .string("codex"), "label": .string("Codex"), "type": .string("codex")])
            ])
        ])
        XCTAssertEqual(try JSONPointer.get("/custom~1field~01", in: doc), .string("keep-me"))
        let updated = try JSONPointer.set("/refreshMinutes", value: .int(10), in: doc)
        XCTAssertEqual(try JSONPointer.get("/refreshMinutes", in: updated), .int(10))
        XCTAssertEqual(try JSONPointer.get("/custom~1field~01", in: updated), .string("keep-me"))

        let appended = try JSONPointer.set("/accounts/-", value: .object(["label": .string("Claude"), "type": .string("claudeCode")]), in: updated)
        XCTAssertEqual(appended["accounts"]?.arrayValue?.count, 2)

        let removed = try JSONPointer.unset("/refreshMinutes", in: appended)
        XCTAssertNil(removed["refreshMinutes"])
    }

    func testConfigSecretRedactionAndPointerDetection() {
        let doc: JSONValue = .object([
            "accounts": .array([
                .object([
                    "label": .string("OpenAI"),
                    "type": .string("openai"),
                    "apiKey": .string("sk-proj-secret"),
                    "apiKeyCommand": .string("op read op://vault/key")
                ])
            ])
        ])
        let redacted = ConfigDocument.redactSecrets(doc)
        let first = redacted["accounts"]?.arrayValue?.first
        XCTAssertEqual(first?["apiKey"], .string("<redacted>"))
        XCTAssertEqual(first?["apiKeyCommand"], .string("<redacted>"))
        XCTAssertTrue(ConfigDocument.pointerTouchesSecret("/accounts/0/apiKey"))
        XCTAssertTrue(ConfigDocument.pointerTouchesSecret("/accounts/0/apiKeyCommand"))
        XCTAssertFalse(ConfigDocument.pointerTouchesSecret("/refreshMinutes"))
    }

    func testReadOnlyLoadersDoNotMutateFilesOnDisk() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let legacyConfigURL = dir.appendingPathComponent("config.json")
        let legacyJSON = Data(#"{"accounts":[{"name":"Work","provider":"codex"}]}"#.utf8)
        try legacyJSON.write(to: legacyConfigURL)
        let (_, rawData, _) = try ConfigLoader.loadReadOnly(at: legacyConfigURL.path)
        XCTAssertEqual(rawData, legacyJSON)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyConfigURL.path + ".bak"))

        let corruptStateURL = dir.appendingPathComponent("usage-state.json")
        try Data("{corrupt".utf8).write(to: corruptStateURL)
        XCTAssertThrowsError(try StateLoader.loadReadOnly(at: corruptStateURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: corruptStateURL.path + ".unreadable"))
    }

    func testSecretResolverBlocksKeyCommandsWhenDisabled() {
        var account = AccountConfig(id: "openai-1", name: "OpenAI", provider: .openai)
        account.apiKeyCommand = "echo should-not-run"
        XCTAssertThrowsError(try SecretResolver.resolve(account: account, allowsKeyCommands: false)) { error in
            XCTAssertTrue(error is CredentialAccessRestrictedError)
        }
    }

    func testAutoResetRulesValidationAndExpansionDetection() throws {
        let base = AppPreferences()
        let (enabled, expands1) = try CLIPrefsHelper.applyAutoResetRules(
            enabledRaw: "on",
            weeklyLeftRaw: "10",
            weeklyMinHoursRaw: "12",
            expiryMinutesRaw: "15",
            to: base
        ).get()
        XCTAssertTrue(enabled.autoResetEnabled)
        XCTAssertEqual(enabled.autoResetWeeklyPercentLeft, 10)
        XCTAssertEqual(enabled.autoResetWeeklyMinHoursRemaining, 12)
        XCTAssertEqual(enabled.autoResetMinutesBeforeExpiry, 15)
        XCTAssertTrue(expands1)

        let (disabled, expands2) = try CLIPrefsHelper.applyAutoResetRules(
            enabledRaw: "off",
            weeklyLeftRaw: nil,
            weeklyMinHoursRaw: nil,
            expiryMinutesRaw: nil,
            to: enabled
        ).get()
        XCTAssertFalse(disabled.autoResetEnabled)
        XCTAssertFalse(expands2)

        if case .success = CLIPrefsHelper.applyAutoResetRules(
            enabledRaw: nil,
            weeklyLeftRaw: "100",
            weeklyMinHoursRaw: nil,
            expiryMinutesRaw: nil,
            to: base
        ) {
            XCTFail("100% weekly-left should be rejected")
        }
    }

    func testCLILinkManagerInstallRepairRefusalAndUninstall() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let binDir = dir.appendingPathComponent("bin", isDirectory: true)
        let fakeExec = dir.appendingPathComponent("Toki.app/Contents/MacOS/Toki")
        try FileManager.default.createDirectory(at: fakeExec.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: fakeExec.path, contents: Data())

        let installed = try CLILinkManager.install(binDir: binDir.path, executablePath: fakeExec.path)
        XCTAssertEqual(installed.status, "installed")

        let idempotent = try CLILinkManager.install(binDir: binDir.path, executablePath: fakeExec.path)
        XCTAssertEqual(idempotent.status, "already_installed")

        let removed = try CLILinkManager.uninstall(binDir: binDir.path, executablePath: fakeExec.path)
        XCTAssertEqual(removed.status, "removed")

        // Dangling symlink gets repaired cleanly.
        try FileManager.default.createSymbolicLink(atPath: binDir.appendingPathComponent("toki").path, withDestinationPath: "/nonexistent/Toki.app/Contents/MacOS/Toki")
        let repaired = try CLILinkManager.install(binDir: binDir.path, executablePath: fakeExec.path)
        XCTAssertEqual(repaired.status, "replaced")
        _ = try CLILinkManager.uninstall(binDir: binDir.path, executablePath: fakeExec.path)

        // Regular unrelated file must never be overwritten.
        FileManager.default.createFile(atPath: binDir.appendingPathComponent("toki").path, contents: Data("other".utf8))
        XCTAssertThrowsError(try CLILinkManager.install(binDir: binDir.path, executablePath: fakeExec.path))
    }

    func testRemoteControlListeningAndRevokeParsers() {
        XCTAssertTrue(RemoteControlServer.parseListeningLine(#"listening={"bind":"127.0.0.1","port":8765,"access":"loopback"}"#))
        XCTAssertFalse(RemoteControlServer.parseListeningLine("pairing_code=123456"))

        let parsed = RemoteControlServer.parseRevokeResultLine(#"revoke_result={"request_id":"r1","id":"dev-1","revoked":true}"#)
        XCTAssertEqual(parsed, RemoteControlServer.RevokeResult(requestID: "r1", id: "dev-1", revoked: true))
    }

    func testUpdateOperationStoreReconcilesOnMatchingVersion() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let opsURL = dir.appendingPathComponent("ops.json")

        let rec = UpdateOperationRecord(
            id: "op-1",
            kind: "install",
            fromVersion: "3.4.9",
            targetVersion: "3.5.0",
            targetChannel: "stable",
            status: "accepted",
            message: "Installing",
            createdAt: "2026-12-03T00:00:00Z",
            updatedAt: "2026-12-03T00:00:00Z"
        )
        UpdateOperationStore.save(rec, at: opsURL)
        UpdateOperationStore.reconcilePending(currentVersion: "3.4.9", at: opsURL)
        XCTAssertEqual(UpdateOperationStore.record(id: "op-1", at: opsURL)?.status, "accepted")

        UpdateOperationStore.reconcilePending(currentVersion: "3.5.0", at: opsURL)
        XCTAssertEqual(UpdateOperationStore.record(id: "op-1", at: opsURL)?.status, "completed")
    }
}
