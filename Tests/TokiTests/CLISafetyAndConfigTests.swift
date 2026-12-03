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

    func testUpdateOperationReconcilesCaskSwitchAndFailures() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let opsURL = dir.appendingPathComponent("ops.json")

        let switchRec = UpdateOperationRecord(
            id: "op-switch",
            kind: "cask_switch",
            fromVersion: "3.4.9",
            targetVersion: nil,
            targetChannel: "beta",
            status: "accepted",
            message: "Switching",
            createdAt: "2026-12-03T00:00:00Z",
            updatedAt: "2026-12-03T00:00:00Z"
        )
        UpdateOperationStore.save(switchRec, at: opsURL)
        UpdateOperationStore.reconcilePending(
            currentVersion: "3.4.9",
            installedCask: BrewCask.betaCask,
            currentChannel: .beta,
            at: opsURL
        )
        XCTAssertEqual(UpdateOperationStore.record(id: "op-switch", at: opsURL)?.status, "completed")

        let failedInstall = UpdateOperationRecord(
            id: "op-fail",
            kind: "install",
            fromVersion: "3.4.9",
            targetVersion: "3.5.0",
            targetChannel: "stable",
            status: "accepted",
            message: "Installing",
            createdAt: "2026-12-03T00:00:00Z",
            updatedAt: "2026-12-03T00:00:00Z"
        )
        let unrelatedInstall = UpdateOperationRecord(
            id: "op-other",
            kind: "install",
            fromVersion: "3.4.9",
            targetVersion: "3.6.0",
            targetChannel: "stable",
            status: "accepted",
            message: "Other",
            createdAt: "2026-12-03T00:00:00Z",
            updatedAt: "2026-12-03T00:00:00Z"
        )
        UpdateOperationStore.save(failedInstall, at: opsURL)
        UpdateOperationStore.save(unrelatedInstall, at: opsURL)
        UpdateOperationStore.reconcilePending(
            currentVersion: "3.4.9",
            installFailureMessage: "Toki did not start the expected update.",
            failedOperationID: "op-fail",
            failedTargetVersion: "3.5.0",
            at: opsURL
        )
        XCTAssertEqual(UpdateOperationStore.record(id: "op-fail", at: opsURL)?.status, "failed")
        XCTAssertEqual(UpdateOperationStore.record(id: "op-other", at: opsURL)?.status, "accepted")

        // Cask switch must NOT complete during Brew's uninstall-then-install gap (installedCask == nil).
        let midSwitch = UpdateOperationRecord(
            id: "op-switch-gap",
            kind: "cask_switch",
            fromVersion: "3.4.9",
            targetVersion: nil,
            targetChannel: "beta",
            status: "accepted",
            message: "Switching",
            createdAt: "2026-12-03T00:00:00Z",
            updatedAt: "2026-12-03T00:00:00Z",
            ownerPID: ProcessInfo.processInfo.processIdentifier
        )
        UpdateOperationStore.save(midSwitch, at: opsURL)
        UpdateOperationStore.reconcilePending(
            currentVersion: "3.4.9",
            installedCask: nil,
            currentChannel: .beta,
            at: opsURL
        )
        XCTAssertEqual(UpdateOperationStore.record(id: "op-switch-gap", at: opsURL)?.status, "accepted")

        // Crash before handoff (dead owner PID while still accepted) must reconcile to failed.
        let crashedPreHandoff = UpdateOperationRecord(
            id: "op-crashed",
            kind: "install",
            fromVersion: "3.4.9",
            targetVersion: "3.5.1",
            targetChannel: "stable",
            status: "accepted",
            message: "Installing",
            createdAt: "2026-12-03T00:00:00Z",
            updatedAt: "2026-12-03T00:00:00Z",
            ownerPID: 999_999
        )
        UpdateOperationStore.save(crashedPreHandoff, at: opsURL)
        UpdateOperationStore.reconcilePending(
            currentVersion: "3.4.9",
            isProcessAlive: { _ in false },
            at: opsURL
        )
        XCTAssertEqual(UpdateOperationStore.record(id: "op-crashed", at: opsURL)?.status, "failed")

        // Live helper (dead ownerPID, alive handoffPID) stays in_progress during standalone polling;
        // once handoffPID exits after replacing the bundle on disk, an old-build poll must NOT mark it
        // failed while waiting for the new app to start; only when on-disk bundle is still old does it fail.
        let liveHandoff = UpdateOperationRecord(
            id: "op-live-helper",
            kind: "install",
            fromVersion: "3.4.9",
            targetVersion: "3.5.2",
            targetChannel: "stable",
            status: "in_progress",
            message: "Handed off",
            createdAt: "2026-12-03T00:00:00Z",
            updatedAt: "2026-12-03T00:00:00Z",
            ownerPID: 999_991,
            handoffPID: 999_992,
            targetAppPath: "/Applications/Toki.app"
        )
        UpdateOperationStore.save(liveHandoff, at: opsURL)
        UpdateOperationStore.reconcilePending(
            currentVersion: "3.4.9",
            isProcessAlive: { pid in pid == 999_992 },
            installedBundleVersion: { _ in "3.4.9" },
            at: opsURL
        )
        XCTAssertEqual(UpdateOperationStore.record(id: "op-live-helper", at: opsURL)?.status, "in_progress")

        // If the old app reopens while the helper is still running, startup must leave it in_progress.
        UpdateOperationStore.reconcilePending(
            currentVersion: "3.4.9",
            installFailureMessage: "Toki did not start the expected update to 3.5.2.",
            failedOperationID: "op-live-helper",
            failedTargetVersion: "3.5.2",
            isAppStartup: true,
            isProcessAlive: { pid in pid == 999_992 },
            installedBundleVersion: { _ in "3.4.9" },
            at: opsURL
        )
        XCTAssertEqual(UpdateOperationStore.record(id: "op-live-helper", at: opsURL)?.status, "in_progress")

        // Helper exited after replacing bundle on disk with 3.5.2; poll from old 3.4.9 build waits for new app.
        UpdateOperationStore.reconcilePending(
            currentVersion: "3.4.9",
            isProcessAlive: { _ in false },
            installedBundleVersion: { _ in "3.5.2" },
            at: opsURL
        )
        XCTAssertEqual(UpdateOperationStore.record(id: "op-live-helper", at: opsURL)?.status, "in_progress")

        // New 3.5.2 app starts and confirms completion.
        UpdateOperationStore.reconcilePending(
            currentVersion: "3.5.2",
            isAppStartup: true,
            isProcessAlive: { _ in false },
            installedBundleVersion: { _ in "3.5.2" },
            at: opsURL
        )
        XCTAssertEqual(UpdateOperationStore.record(id: "op-live-helper", at: opsURL)?.status, "completed")

        // Helper exited while bundle on disk is still 3.4.9 -> dead handoff fails immediately.
        let failedHandoff = UpdateOperationRecord(
            id: "op-dead-helper",
            kind: "install",
            fromVersion: "3.4.9",
            targetVersion: "3.5.2",
            targetChannel: "stable",
            status: "in_progress",
            message: "Handed off",
            createdAt: "2026-12-03T00:00:00Z",
            updatedAt: "2026-12-03T00:00:00Z",
            ownerPID: 999_991,
            handoffPID: 999_992,
            targetAppPath: "/Applications/Toki.app"
        )
        UpdateOperationStore.save(failedHandoff, at: opsURL)
        UpdateOperationStore.reconcilePending(
            currentVersion: "3.4.9",
            isProcessAlive: { _ in false },
            installedBundleVersion: { _ in "3.4.9" },
            at: opsURL
        )
        XCTAssertEqual(UpdateOperationStore.record(id: "op-dead-helper", at: opsURL)?.status, "failed")

        // Explicit helper failure persistence records the exact failure message.
        let helperFail = UpdateOperationRecord(
            id: "op-helper-fail",
            kind: "install",
            fromVersion: "3.4.9",
            targetVersion: "3.5.3",
            targetChannel: "stable",
            status: "in_progress",
            message: "Handed off",
            createdAt: "2026-12-03T00:00:00Z",
            updatedAt: "2026-12-03T00:00:00Z",
            ownerPID: 999_993,
            handoffPID: 999_994
        )
        UpdateOperationStore.save(helperFail, at: opsURL)
        UpdateOperationStore.markFailedForHandoff(
            parentPID: 999_993,
            targetVersion: "3.5.3",
            message: "staged verification failed",
            at: opsURL
        )
        let failedRec = UpdateOperationStore.record(id: "op-helper-fail", at: opsURL)
        XCTAssertEqual(failedRec?.status, "failed")
        XCTAssertEqual(failedRec?.message, "staged verification failed")
    }

    func testClaudeCodeBlocksAPIKeyCommandWhenDisabled() {
        var account = AccountConfig(id: "claude-1", name: "Claude", provider: .claudeCode)
        account.apiKeyCommand = "echo should-not-run"
        XCTAssertThrowsError(
            try ClaudeCodeCredentialReader.readCredentials(account: account, allowsKeychain: false, allowsKeyCommands: false)
        ) { error in
            XCTAssertTrue(error is CredentialAccessRestrictedError)
        }
    }

    func testCodexStandaloneKeychainGuard() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let emptyHome = dir.appendingPathComponent("codex-empty", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyHome, withIntermediateDirectories: true)
        var emptyAccount = AccountConfig(id: "codex-empty", name: "Codex Empty", provider: .codex)
        emptyAccount.codexAuthPath = emptyHome.appendingPathComponent("auth.json").path
        XCTAssertFalse(CodexAppServerClient.hasFileOnlyAuth(for: emptyAccount))

        do {
            _ = try await CodexAppServerClient.fetch(account: emptyAccount, allowsKeychain: false)
            XCTFail("Expected CredentialAccessRestrictedError when auth.json is absent and allowsKeychain is false")
        } catch is CredentialAccessRestrictedError {
            // Expected
        }

        let fileHome = dir.appendingPathComponent("codex-file", isDirectory: true)
        try FileManager.default.createDirectory(at: fileHome, withIntermediateDirectories: true)
        try Data(#"{"tokens":{"access_token":"x"}}"#.utf8).write(to: fileHome.appendingPathComponent("auth.json"))
        var fileAccount = AccountConfig(id: "codex-file", name: "Codex File", provider: .codex)
        fileAccount.codexAuthPath = fileHome.appendingPathComponent("auth.json").path
        XCTAssertTrue(CodexAppServerClient.hasFileOnlyAuth(for: fileAccount))

        try Data("cli_auth_credentials_store = \"file\" # not \"keyring\"\n".utf8).write(to: fileHome.appendingPathComponent("config.toml"))
        XCTAssertTrue(CodexAppServerClient.hasFileOnlyAuth(for: fileAccount, managedConfigPaths: []))

        try Data("[profiles.work]\ncli_auth_credentials_store = \"keyring\"\n".utf8).write(to: fileHome.appendingPathComponent("config.toml"))
        XCTAssertTrue(CodexAppServerClient.hasFileOnlyAuth(for: fileAccount, managedConfigPaths: []))

        try Data("cli_auth_credentials_store = \"keyring\"\n".utf8).write(to: fileHome.appendingPathComponent("config.toml"))
        XCTAssertFalse(CodexAppServerClient.hasFileOnlyAuth(for: fileAccount, managedConfigPaths: []))

        // Quoted TOML key must still be parsed.
        try Data("\"cli_auth_credentials_store\" = \"keyring\"\n".utf8).write(to: fileHome.appendingPathComponent("config.toml"))
        XCTAssertFalse(CodexAppServerClient.hasFileOnlyAuth(for: fileAccount, managedConfigPaths: []))

        try Data("cli_auth_credentials_store = \"file\"\n".utf8).write(to: fileHome.appendingPathComponent("config.toml"))
        let managed = dir.appendingPathComponent("requirements.toml")
        try Data("cli_auth_credentials_store_mode = \"keyring\"\n".utf8).write(to: managed)
        XCTAssertFalse(CodexAppServerClient.hasFileOnlyAuth(for: fileAccount, managedConfigPaths: [managed.path]))

        // Metadata-only tokens dict without real token fields must not pass.
        try Data(#"{"tokens":{"account_id":"acct_123"}}"#.utf8).write(to: fileHome.appendingPathComponent("auth.json"))
        XCTAssertFalse(CodexAppServerClient.hasFileOnlyAuth(for: fileAccount, managedConfigPaths: []))

        // Non-JSON or empty auth.json must not pass.
        try Data("not-json".utf8).write(to: fileHome.appendingPathComponent("auth.json"))
        XCTAssertFalse(CodexAppServerClient.hasFileOnlyAuth(for: fileAccount, managedConfigPaths: []))

        // Custom filename outside $CODEX_HOME/auth.json must not satisfy hasFileOnlyAuth.
        let customHome = dir.appendingPathComponent("codex-custom", isDirectory: true)
        try FileManager.default.createDirectory(at: customHome, withIntermediateDirectories: true)
        let altFile = customHome.appendingPathComponent("other.json")
        try Data(#"{"OPENAI_API_KEY":"sk-test"}"#.utf8).write(to: altFile)
        var customAccount = AccountConfig(id: "codex-custom", name: "Codex Custom", provider: .codex)
        customAccount.codexAuthPath = altFile.path
        XCTAssertFalse(CodexAppServerClient.hasFileOnlyAuth(for: customAccount, managedConfigPaths: []))
    }

    func testDryRunLaunchDoesNotLaunchApp() async throws {
        let req = try CLICommandParser.parse(arguments: [
            "resets", "redeem", "--account", "codex-1", "--next", "--dry-run", "--launch", "--json"
        ]).get()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        setenv("TOKI_RUNTIME_DIR", dir.path, 1)
        defer { unsetenv("TOKI_RUNTIME_DIR") }

        let result = await CLIRunner.execute(req)
        guard case .failure(let failure) = result else {
            return XCTFail("Expected app_required failure without launching app")
        }
        XCTAssertEqual(failure.code, "app_required")
        XCTAssertEqual(failure.exitCode, .unavailable)
        XCTAssertTrue(failure.message.contains("never launches"))
    }

    func testConfirmationGatesCoverWeeklyMinHoursEnableServeAndCLIUninstall() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stateURL = dir.appendingPathComponent("state.json")
        var state = UsageState()
        state.preferences.autoResetEnabled = true
        state.preferences.autoResetWeeklyPercentLeft = 10
        state.preferences.autoResetWeeklyMinHoursRemaining = 24
        try JSONEncoder.toki.encode(state).write(to: stateURL)
        setenv("TOKI_STATE", stateURL.path, 1)
        defer { unsetenv("TOKI_STATE") }

        let broadenHours = try CLICommandParser.parse(arguments: [
            "resets", "rules", "set", "--weekly-min-hours", "12", "--json"
        ]).get()
        XCTAssertEqual(CLIRunner.checkConfirmationGate(req: broadenHours)?.code, "confirmation_required")

        let tightenHours = try CLICommandParser.parse(arguments: [
            "resets", "rules", "set", "--weekly-min-hours", "48", "--json"
        ]).get()
        XCTAssertNil(CLIRunner.checkConfirmationGate(req: tightenHours))

        let enableServe = try CLICommandParser.parse(arguments: [
            "remote", "tailscale", "enable-serve", "--json"
        ]).get()
        XCTAssertEqual(CLIRunner.checkConfirmationGate(req: enableServe)?.code, "confirmation_required")

        let cliUninstall = try CLICommandParser.parse(arguments: [
            "cli", "uninstall", "--json"
        ]).get()
        XCTAssertEqual(CLIRunner.checkConfirmationGate(req: cliUninstall)?.code, "confirmation_required")
    }

    func testCLILinkManagerProtectsIntelHomebrewLink() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakePrefix = dir.appendingPathComponent("usr-local", isDirectory: true)
        let fakeBin = fakePrefix.appendingPathComponent("bin", isDirectory: true)
        let fakeCaskroom = fakePrefix.appendingPathComponent("Caskroom", isDirectory: true)
        let fakeCaskVersion = fakeCaskroom.appendingPathComponent("toki/3.4.9", isDirectory: true)
        let fakeApp = dir.appendingPathComponent("Applications/Toki.app", isDirectory: true)
        let fakeExec = fakeApp.appendingPathComponent("Contents/MacOS/Toki")

        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeCaskVersion, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeExec.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: fakeExec.path, contents: Data())

        try FileManager.default.createSymbolicLink(
            at: fakeCaskVersion.appendingPathComponent("Toki.app"),
            withDestinationURL: fakeApp
        )
        let brewLink = fakeBin.appendingPathComponent("toki")
        try FileManager.default.createSymbolicLink(at: brewLink, withDestinationURL: fakeExec)

        let inspected = CLILinkManager.inspect(
            linkPath: brewLink.path,
            currentExecutable: fakeExec.path,
            caskroomBases: [fakeCaskroom]
        )
        XCTAssertTrue(inspected.brewOwned)
        XCTAssertThrowsError(try CLILinkManager.uninstall(
            binDir: fakeBin.path,
            executablePath: fakeExec.path,
            caskroomBases: [fakeCaskroom]
        ))

        // Symlinked --bin-dir aliasing the Homebrew bin directory must also be protected.
        let aliasBin = dir.appendingPathComponent("bin-alias")
        try FileManager.default.createSymbolicLink(at: aliasBin, withDestinationURL: fakeBin)
        XCTAssertThrowsError(try CLILinkManager.uninstall(
            binDir: aliasBin.path,
            executablePath: fakeExec.path,
            caskroomBases: [fakeCaskroom]
        ))

        // A separately installed app linked in another bin with an unrelated Caskroom/toki dir must not be brewOwned.
        let otherPrefix = dir.appendingPathComponent("other-prefix", isDirectory: true)
        let otherBin = otherPrefix.appendingPathComponent("bin", isDirectory: true)
        let otherCaskroom = otherPrefix.appendingPathComponent("Caskroom", isDirectory: true)
        try FileManager.default.createDirectory(at: otherBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherCaskroom.appendingPathComponent("toki"), withIntermediateDirectories: true)
        let standaloneExec = dir.appendingPathComponent("Standalone/Toki.app/Contents/MacOS/Toki")
        try FileManager.default.createDirectory(at: standaloneExec.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: standaloneExec.path, contents: Data())
        let manualLink = otherBin.appendingPathComponent("toki")
        try FileManager.default.createSymbolicLink(at: manualLink, withDestinationURL: standaloneExec)
        let manualInspected = CLILinkManager.inspect(
            linkPath: manualLink.path,
            currentExecutable: standaloneExec.path,
            caskroomBases: [otherCaskroom]
        )
        XCTAssertFalse(manualInspected.brewOwned)
    }

    func testUpdateDefaultsKeysMatchGUIKeys() {
        XCTAssertEqual(UpdateChecker.updateChannelDefaultsKey, "updateChannel")
        XCTAssertEqual(UpdateChecker.automaticUpdatesDefaultsKey, "automaticUpdatesEnabled")
    }

    @MainActor
    func testUpdateCheckerRejectsConcurrentInstallAcceptance() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let opsURL = dir.appendingPathComponent("ops.json")
        let defaults = UserDefaults(suiteName: "toki.test.concurrent.\(UUID().uuidString)")!
        let checker = UpdateChecker(
            currentVersion: "3.4.9",
            defaults: defaults,
            mockVersion: "3.5.0",
            installHandler: { _ in
                try? await Task.sleep(for: .milliseconds(300))
            }
        )

        let first = await checker.startInstallFromCLI(expectedVersion: "3.5.0", operationsURL: opsURL)
        guard case .success = first else {
            return XCTFail("Expected first install acceptance to succeed")
        }
        let second = await checker.startInstallFromCLI(expectedVersion: "3.5.0", operationsURL: opsURL)
        guard case .failure(let err) = second else {
            return XCTFail("Expected second concurrent install acceptance to be rejected as busy")
        }
        XCTAssertEqual(err.code, "busy")
    }

    func testTerminalStatusEmitsRexAndGhosttySequencesOnlyForInteractiveHumanStderr() {
        let plain = CLIGlobalOptions()
        let rexGhosttyEnv = ["REX_BLOCK": "blk-1", "TERM_PROGRAM": "ghostty", "TERM": "xterm-ghostty"]
        let working = CLITerminalStatus.sequences(for: .working, environment: rexGhosttyEnv, globals: plain, stderrIsTTY: true)
        XCTAssertEqual(working, ["\u{1B}]7501;state=working:app=toki\u{1B}\\", "\u{1B}]9;4;3\u{1B}\\"])

        let blocked = CLITerminalStatus.sequences(for: .blockedPermission, environment: rexGhosttyEnv, globals: plain, stderrIsTTY: true)
        XCTAssertEqual(blocked, ["\u{1B}]7501;state=blocked:kind=permission:app=toki\u{1B}\\", "\u{1B}]9;4;4\u{1B}\\"])

        let cleared = CLITerminalStatus.sequences(for: .clear, environment: rexGhosttyEnv, globals: plain, stderrIsTTY: true)
        XCTAssertEqual(cleared, ["\u{1B}]7501;state=clear\u{1B}\\", "\u{1B}]9;4;0\u{1B}\\"])

        // Suppressed in JSON, quiet, no-color, NO_COLOR, TERM=dumb, or non-TTY.
        var jsonOpts = CLIGlobalOptions(); jsonOpts.json = true
        XCTAssertTrue(CLITerminalStatus.sequences(for: .working, environment: rexGhosttyEnv, globals: jsonOpts, stderrIsTTY: true).isEmpty)
        XCTAssertTrue(CLITerminalStatus.sequences(for: .working, environment: rexGhosttyEnv, globals: plain, stderrIsTTY: false).isEmpty)
        var noColorEnv = rexGhosttyEnv; noColorEnv["NO_COLOR"] = "1"
        XCTAssertTrue(CLITerminalStatus.sequences(for: .working, environment: noColorEnv, globals: plain, stderrIsTTY: true).isEmpty)

        // Signal-handler clear writes exact literal byte counts including the trailing OSC ST backslash.
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        CLITerminalStatus.writeSignalClear(to: fds[1], mask: 3)
        _ = close(fds[1])
        var buf = [UInt8](repeating: 0, count: 64)
        let readCount = read(fds[0], &buf, buf.count)
        _ = close(fds[0])
        XCTAssertEqual(readCount, 29)
        XCTAssertEqual(
            String(decoding: buf.prefix(max(0, readCount)), as: UTF8.self),
            CLITerminalStatus.rexClearLiteral + CLITerminalStatus.ghosttyClearLiteral
        )
    }

    func testOutputWriterHandlesClosedPipeWithoutAborting() {
        _ = signal(SIGPIPE, SIG_IGN)
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        _ = close(fds[0])
        defer { _ = close(fds[1]) }
        let wrote = CLIOutputRenderer.writeAll(fd: fds[1], data: Data(repeating: 0x41, count: 4096))
        XCTAssertFalse(wrote)
    }
}
