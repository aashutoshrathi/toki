import Foundation
import XCTest
@testable import Toki

final class ProviderQuotaTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let reset = "2027-01-17T04:00:00Z"

    func testGrokParsesUnifiedUsageJSON() throws {
        let account = AccountConfig(id: "grok", name: "Grok Build", provider: .grok)
        let input = Data(#"""
        {
          "status": "ok",
          "plan": "Premium",
          "period": "weekly",
          "usedPercent": 1.9284940411700975,
          "resetsAt": "2027-01-17T04:00:00Z",
          "payAsYouGo": {
            "mode": "unlimited",
            "usedCents": 0
          },
          "partialFailure": null
        }
        """#.utf8)

        let snapshot = try XCTUnwrap(GrokUsageClient.snapshot(
            for: account, data: input, email: "account@example.com", now: now
        ))
        XCTAssertEqual(snapshot.provider, .grok)
        XCTAssertEqual(snapshot.provider.displayName, "Grok Build")
        XCTAssertEqual(try XCTUnwrap(snapshot.remainingRatio), 1 - 1.9284940411700975 / 100, accuracy: 0.0001)
        XCTAssertEqual(snapshot.primaryWindow?.label, "7d")
        XCTAssertEqual(snapshot.primaryWindow?.percentLeft, 98)
        XCTAssertEqual(snapshot.primaryWindow?.resetAt, resetDate(reset))
        XCTAssertEqual(snapshot.primaryWindow?.duration, 7 * 86_400)
        XCTAssertEqual(snapshot.subtitle, "Premium")
        XCTAssertEqual(emailAddress(in: snapshot), "account@example.com")
        XCTAssertEqual(snapshot.accountInfo.first { $0.label == "Plan" }?.value, "Premium")
        XCTAssertTrue(snapshot.metrics.isEmpty, "zero pay-as-you-go spend should not clutter metrics")

        let payload = RemoteControlServer.usagePayload(from: [snapshot], preferences: AppPreferences(), now: now)
        XCTAssertEqual(payload.first?["detail"] as? String, "Premium")
        XCTAssertFalse(String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
            .contains("account@example.com"))
    }

    func testGrokSurfacesPayAsYouGoAndPartialFailureWithoutDroppingQuota() throws {
        let account = AccountConfig(id: "grok", name: "Grok Build", provider: .grok)
        let input = Data(#"""
        {
          "status": "ok",
          "plan": "SuperGrok",
          "period": "weekly",
          "usedPercent": 42.5,
          "resetsAt": "2027-01-17T04:00:00Z",
          "payAsYouGo": {
            "mode": "capped",
            "usedCents": 1250,
            "limitCents": 5000
          },
          "partialFailure": "Billing cache is slightly delayed"
        }
        """#.utf8)

        let snapshot = try XCTUnwrap(GrokUsageClient.snapshot(for: account, data: input, now: now))
        XCTAssertEqual(try XCTUnwrap(snapshot.remainingRatio), 0.575, accuracy: 0.0001)
        XCTAssertEqual(snapshot.primaryWindow?.percentLeft, 58)
        XCTAssertEqual(snapshot.metrics.first { $0.label == "Pay-as-you-go" }?.value, "\(formatUSD(12.5)) / \(formatUSD(50))")
        XCTAssertEqual(snapshot.metrics.first { $0.label == "Notice" }?.value, "Billing cache is slightly delayed")
    }

    func testGrokHandlesModelEndpointAPIKeyMode() throws {
        let account = AccountConfig(id: "grok", name: "Grok Build", provider: .grok)
        let input = Data(#"{"status":"modelEndpoint"}"#.utf8)
        let snapshot = try XCTUnwrap(GrokUsageClient.snapshot(for: account, data: input, now: now))
        XCTAssertTrue(snapshot.isAgentDetectionOnly)
        XCTAssertNil(snapshot.remainingRatio)
        XCTAssertNil(snapshot.primaryWindow)
        XCTAssertEqual(snapshot.primary, "API key mode")
    }

    func testGrokRejectsUnsupportedPeriodsExpiredResetsAndInvalidPercent() {
        let account = AccountConfig(id: "grok", name: "Grok Build", provider: .grok)
        let cases = [
            #"{"status":"ok","period":"daily","usedPercent":10,"resetsAt":"2027-01-17T04:00:00Z"}"#,
            #"{"status":"ok","period":"weekly","usedPercent":10,"resetsAt":"2020-01-01T00:00:00Z"}"#,
            #"{"status":"ok","period":"weekly","usedPercent":-1,"resetsAt":"2027-01-17T04:00:00Z"}"#,
            #"{"status":"error"}"#
        ]
        for json in cases {
            XCTAssertNil(GrokUsageClient.snapshot(for: account, data: Data(json.utf8), now: now), json)
        }
    }

    func testGrokAcceptsMonthlyPeriodAndShowsBothPools() throws {
        let account = AccountConfig(id: "grok", name: "Grok Build", provider: .grok)
        let input = Data(#"""
        {
          "status": "ok",
          "plan": "Team",
          "period": "monthly",
          "usedPercent": 100.0,
          "resetsAt": "2027-01-17T04:00:00Z",
          "payAsYouGo": {"mode": "noPersonalLimit", "usedCents": 0},
          "partialFailure": null
        }
        """#.utf8)
        let cursorModels = (
            window: RateLimitWindow(
                label: "Cursor Models",
                percentLeft: 100,
                resetHint: "resets in 7d",
                resetAt: resetDate("2027-01-17T04:00:00Z"),
                duration: 7 * 86_400
            ),
            ratio: 0.998
        )
        let snapshot = try XCTUnwrap(GrokUsageClient.snapshot(
            for: account, data: input, cursorModels: cursorModels, now: now
        ))
        XCTAssertEqual(snapshot.primaryWindow?.label, "Cursor Models")
        XCTAssertEqual(snapshot.secondaryWindow?.label, "Other Models")
        XCTAssertEqual(try XCTUnwrap(snapshot.remainingRatio), 0.998, accuracy: 0.0001)
        XCTAssertEqual(snapshot.secondaryWindow?.percentLeft, 0)
        XCTAssertEqual(snapshot.subtitle, "Team")
    }

    func testGrokMonthlyWithoutCursorPoolUsesThirtyDayWindow() throws {
        let account = AccountConfig(id: "grok", name: "Grok Build", provider: .grok)
        let input = Data(#"""
        {"status":"ok","plan":"Team","period":"monthly","usedPercent":25,"resetsAt":"2027-01-17T04:00:00Z"}
        """#.utf8)
        let snapshot = try XCTUnwrap(GrokUsageClient.snapshot(for: account, data: input, now: now))
        XCTAssertEqual(snapshot.primaryWindow?.label, "30d")
        XCTAssertEqual(snapshot.primaryWindow?.percentLeft, 75)
        XCTAssertEqual(snapshot.primaryWindow?.duration, 30 * 86_400)
        XCTAssertNil(snapshot.secondaryWindow)
    }

    func testGrokCursorModelsParsesUsageAndRoundsRemaining() throws {
        let input = Data(#"""
        {"usagePercent": 90.5, "nextResetTimestampUtc": "2027-01-17T04:00:00Z", "hasNonZeroIncludedLimit": true}
        """#.utf8)
        let pool = try XCTUnwrap(GrokUsageClient.cursorModelsWindow(from: input, now: now))
        XCTAssertEqual(pool.window.label, "Cursor Models")
        XCTAssertEqual(pool.window.percentLeft, 10)
        XCTAssertEqual(pool.ratio, 0.095, accuracy: 0.0001)
        XCTAssertEqual(pool.window.duration, 7 * 86_400)
        XCTAssertEqual(pool.window.resetAt, resetDate("2027-01-17T04:00:00Z"))
    }

    func testGrokCursorModelsRejectsMissingLimitExpiredResetAndInvalidPercent() {
        let cases = [
            #"{"usagePercent": 10, "nextResetTimestampUtc": "2027-01-17T04:00:00Z", "hasNonZeroIncludedLimit": false}"#,
            #"{"usagePercent": 10, "nextResetTimestampUtc": "2027-01-17T04:00:00Z"}"#,
            #"{"usagePercent": 10, "nextResetTimestampUtc": "2020-01-01T00:00:00Z", "hasNonZeroIncludedLimit": true}"#,
            #"{"usagePercent": -1, "nextResetTimestampUtc": "2027-01-17T04:00:00Z", "hasNonZeroIncludedLimit": true}"#,
            #"{"status": "error"}"#
        ]
        for json in cases {
            XCTAssertNil(GrokUsageClient.cursorModelsWindow(from: Data(json.utf8), now: now), json)
        }
    }

    func testGrokCursorSessionReadsAuthFileAndRejectsMissingSession() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("grok-auth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let auth = root.appendingPathComponent("auth.json")
        try #"{"cursor::session":{"key":"tok","user_id":"uid"}}"#.write(to: auth, atomically: true, encoding: .utf8)

        let session = GrokUsageClient.cursorSession(environment: ["GROK_HOME": root.path])
        XCTAssertEqual(session?.token, "tok")
        XCTAssertEqual(session?.userId, "uid")
        XCTAssertNil(GrokUsageClient.cursorSession(environment: ["GROK_HOME": root.appendingPathComponent("missing").path]))
    }

    func testGrokParsesVersionAndRequiresUnifiedMinimum() {
        let unified = GrokUsageClient.parseVersion("grok 2.0.6 (945b2101f8a1, public 1.0.97) [unified]\n")
        XCTAssertEqual(unified, .init(version: "2.0.6", isUnified: true))
        XCTAssertTrue(unified.map(GrokUsageClient.isSupportedUnified) ?? false)

        let future = GrokUsageClient.parseVersion("grok 2.1.0 (abc123) [unified]")
        XCTAssertTrue(future.map(GrokUsageClient.isSupportedUnified) ?? false)

        let olderUnified = GrokUsageClient.parseVersion("grok 2.0.5 (abc123) [unified]")
        XCTAssertEqual(olderUnified, .init(version: "2.0.5", isUnified: true))
        XCTAssertFalse(olderUnified.map(GrokUsageClient.isSupportedUnified) ?? true)

        let legacy = GrokUsageClient.parseVersion("grok 1.9.4 (abc123)")
        XCTAssertEqual(legacy, .init(version: "1.9.4", isUnified: false))
        XCTAssertFalse(legacy.map(GrokUsageClient.isSupportedUnified) ?? true)

        XCTAssertNil(GrokUsageClient.parseVersion("agent 3.1.0"))
        XCTAssertNil(GrokUsageClient.parseVersion(""))
    }

    func testGrokParsesWhoAmIEmailAndUnauthenticatedErrors() {
        let authenticated = Data(#"""
        {
          "status": "authenticated",
          "isAuthenticated": true,
          "userInfo": {"email": "dev@example.com", "userId": 123}
        }
        """#.utf8)
        XCTAssertEqual(
            GrokUsageClient.parseWhoAmI(authenticated),
            .init(isAuthenticated: true, email: "dev@example.com")
        )
        XCTAssertEqual(GrokUsageClient.parseWhoAmIEmail(authenticated), "dev@example.com")

        let authenticatedNoEmail = Data(#"{"status":"authenticated","isAuthenticated":true}"#.utf8)
        XCTAssertEqual(
            GrokUsageClient.parseWhoAmI(authenticatedNoEmail),
            .init(isAuthenticated: true, email: nil)
        )

        let unauthenticated = Data(#"{"status":"unauthenticated","isAuthenticated":false,"message":"Not logged in"}"#.utf8)
        XCTAssertEqual(
            GrokUsageClient.parseWhoAmI(unauthenticated),
            .init(isAuthenticated: false, email: nil)
        )
        XCTAssertNil(GrokUsageClient.parseWhoAmIEmail(unauthenticated))
        XCTAssertNil(GrokUsageClient.parseWhoAmI(Data(#"{"status":"unknown"}"#.utf8)))

        XCTAssertTrue(GrokUsageClient.isUnauthenticatedError("Error: Not signed in. Run `grok login` to authenticate."))
        XCTAssertTrue(GrokUsageClient.isUnauthenticatedError("Not logged in"))
        XCTAssertFalse(GrokUsageClient.isUnauthenticatedError("network timeout"))
    }

    func testGrokOmitsEmailWhenAuthFileChangesBetweenUsageAndWhoAmI() {
        let before = GrokUsageClient.AuthFileFingerprint(
            modified: Date(timeIntervalSince1970: 1_800_000_000),
            size: 512,
            inode: 1001
        )
        XCTAssertEqual(
            GrokUsageClient.verifiedIdentityEmail("alice@example.com", before: before, after: before),
            "alice@example.com"
        )
        XCTAssertEqual(
            GrokUsageClient.verifiedIdentityEmail("alice@example.com", before: nil, after: nil),
            "alice@example.com"
        )

        let movedMtime = GrokUsageClient.AuthFileFingerprint(
            modified: Date(timeIntervalSince1970: 1_800_000_005),
            size: 512,
            inode: 1001
        )
        let replacedInode = GrokUsageClient.AuthFileFingerprint(
            modified: before.modified,
            size: 512,
            inode: 1002
        )
        XCTAssertNil(GrokUsageClient.verifiedIdentityEmail("bob@example.com", before: before, after: movedMtime))
        XCTAssertNil(GrokUsageClient.verifiedIdentityEmail("bob@example.com", before: before, after: replacedInode))
        XCTAssertNil(GrokUsageClient.verifiedIdentityEmail("bob@example.com", before: nil, after: before))
    }

    func testCLIJSONProcessCapturesStandardErrorOnNonZeroExit() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "echo 'Error: Not signed in. Run grok login.' >&2; exit 1"]
        let command = try CLIJSONProcess(
            process: process,
            label: "Test CLI",
            cancellation: CLIJSONProcess.Cancellation(),
            captureStandardError: true
        )
        defer { command.close() }
        XCTAssertThrowsError(try command.readOutput(timeout: 5)) { error in
            guard let cliError = error as? CLICommandError else {
                return XCTFail("Expected CLICommandError, got \(error)")
            }
            XCTAssertEqual(cliError.exitCode, 1)
            XCTAssertTrue(GrokUsageClient.isUnauthenticatedError(cliError.standardError))
        }
    }

    func testGrokResolverPrefersGrokFallsBackToAgentAndIgnoresUnrelatedAgent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("grok-resolver-\(UUID().uuidString)")
        let binA = root.appendingPathComponent("binA", isDirectory: true)
        let binB = root.appendingPathComponent("binB", isDirectory: true)
        let targetDir = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: binA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func makeExecutable(at url: URL) throws {
            try "#!/bin/sh\nexit 0\n".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        // Unrelated `agent` in binA, real unified `agent` in binB pointing to target/agent-host.
        let fakeAgent = binA.appendingPathComponent("agent")
        let hostBinary = targetDir.appendingPathComponent("agent-host")
        let realAgent = binB.appendingPathComponent("agent")
        try makeExecutable(at: fakeAgent)
        try makeExecutable(at: hostBinary)
        try FileManager.default.createSymbolicLink(at: realAgent, withDestinationURL: hostBinary)

        let searchPath = "\(binA.path):\(binB.path)"
        var probed: [String] = []
        let agentOnly = GrokUsageClient.resolveCLI(searchPath: searchPath) { url in
            probed.append(url.path)
            if url.path == fakeAgent.path { return "some-other-agent 4.0.0" }
            if url.path == realAgent.path { return "grok 2.0.6 (hash, public 1.0.97) [unified]" }
            return nil
        }
        guard case .unified(let resolvedAgent) = agentOnly else {
            return XCTFail("Expected unified agent CLI, got \(agentOnly)")
        }
        XCTAssertEqual(resolvedAgent.commandName, "agent")
        XCTAssertEqual(resolvedAgent.executableURL.path, realAgent.path)
        XCTAssertEqual(probed, [fakeAgent.path, realAgent.path])

        // Adding `grok` symlink to the same target prefers `grok` and deduplicates probes when outdated.
        let realGrok = binA.appendingPathComponent("grok")
        try FileManager.default.createSymbolicLink(at: realGrok, withDestinationURL: hostBinary)

        probed.removeAll()
        let prefersGrok = GrokUsageClient.resolveCLI(searchPath: searchPath) { url in
            probed.append(url.path)
            if url.path == realGrok.path { return "grok 2.0.6 (hash) [unified]" }
            return nil
        }
        guard case .unified(let resolvedGrok) = prefersGrok else {
            return XCTFail("Expected unified grok CLI, got \(prefersGrok)")
        }
        XCTAssertEqual(resolvedGrok.commandName, "grok")
        XCTAssertEqual(probed, [realGrok.path])

        // If the shared target is outdated, it is only probed once across grok + agent symlinks.
        probed.removeAll()
        let outdated = GrokUsageClient.resolveCLI(searchPath: searchPath) { url in
            probed.append(url.path)
            if url.path == realGrok.path { return "grok 2.0.5 (hash) [unified]" }
            if url.path == fakeAgent.path { return "unrelated 1.0" }
            return nil
        }
        XCTAssertEqual(outdated, .outdated(commandName: "grok", version: "2.0.5", isUnified: true))
        XCTAssertEqual(probed, [realGrok.path, fakeAgent.path])
    }

    func testAntigravityEnablesSlashCommandsForUsageProbe() throws {
        let arguments = AntigravityUsageClient.usageArguments
        let index = try XCTUnwrap(arguments.firstIndex(of: "--settings"))
        let settings = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(arguments[index + 1].utf8)) as? [String: Bool])
        XCTAssertEqual(settings["disableSlashCommands"], false)
        XCTAssertTrue(arguments.contains("/usage"))
    }

    func testAntigravityAvailabilityUsesTheBestGroupAfterApplyingItsTightestWindow() throws {
        let input = Data(#"""
        {"status":"SUCCESS","num_turns":0,"command":{"name":"usage","data":{"groups":[
          {"name":"Gemini Models","buckets":[
            {"window":"weekly","remaining_fraction":0.9995}, {"window":"5h","remaining_fraction":0.8}]},
          {"name":"Claude and GPT models","buckets":[
            {"window":"weekly","remaining_fraction":0}, {"window":"5h","remaining_fraction":0,"disabled":true}]}
        ]}}}
        """#.utf8)
        let account = AccountConfig(id: "agy", name: "Antigravity", provider: .antigravity)
        let snapshot = try XCTUnwrap(AntigravityUsageClient.snapshot(for: account, data: input, now: now))
        XCTAssertEqual(snapshot.remainingRatio, 0.8)
        XCTAssertFalse(allTrackedQuotaExhausted([snapshot]))
        let pinned = menuBarEntries(for: [snapshot], mode: .pinned, pinnedProviders: [.antigravity])
        XCTAssertEqual(pinned.first?.provider, .antigravity)
        XCTAssertEqual(pinned.first?.value, "80%")
        let labels = ["Gemini Models 5h", "Gemini Models 7d", "Claude and GPT models 7d"]
        XCTAssertEqual(snapshot.allWindows.map(\.label), labels)
        XCTAssertEqual(snapshot.allWindows.map(\.duration), [18_000, 604_800, 604_800])
        XCTAssertEqual(snapshot.metrics.map(\.label), labels)
        XCTAssertTrue(snapshot.planWindows.isEmpty)

        let payload = RemoteControlServer.usagePayload(from: [snapshot], preferences: AppPreferences(), now: now)
        let remoteWindows = try XCTUnwrap(payload.first?["windows"] as? [[String: Any]])
        XCTAssertEqual(remoteWindows.compactMap { $0["label"] as? String }, labels)
    }
}
