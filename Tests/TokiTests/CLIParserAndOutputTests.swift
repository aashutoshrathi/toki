import Foundation
import XCTest
@testable import Toki

final class CLIParserAndOutputTests: XCTestCase {
    func testInvocationClassification() {
        XCTAssertEqual(
            CLIInvocationClassifier.classify(arguments: ["/usr/local/bin/toki"]),
            .cli(CLIInvocation(executableName: "toki", arguments: []))
        )
        XCTAssertEqual(
            CLIInvocationClassifier.classify(arguments: ["/opt/homebrew/bin/toki", "usage", "--json"]),
            .cli(CLIInvocation(executableName: "toki", arguments: ["usage", "--json"]))
        )
        XCTAssertEqual(
            CLIInvocationClassifier.classify(arguments: ["/Applications/Toki.app/Contents/MacOS/Toki"]),
            .gui(background: false)
        )
        XCTAssertEqual(
            CLIInvocationClassifier.classify(arguments: ["/Applications/Toki.app/Contents/MacOS/Toki", "-psn_0_12345"]),
            .gui(background: false)
        )
        XCTAssertEqual(
            CLIInvocationClassifier.classify(arguments: ["/Applications/Toki.app/Contents/MacOS/Toki", "--toki-background"]),
            .gui(background: true)
        )
        XCTAssertEqual(
            CLIInvocationClassifier.classify(arguments: ["/Applications/Toki.app/Contents/MacOS/Toki", "status", "--json"]),
            .cli(CLIInvocation(executableName: "toki", arguments: ["status", "--json"]))
        )
    }

    func testBareInvocationDefaultsToStatus() throws {
        let parsed = try CLICommandParser.parse(arguments: []).get()
        XCTAssertEqual(parsed.commandPath, ["status"])
        XCTAssertFalse(parsed.globals.json)
    }

    func testGlobalFlagsBeforeAndAfterSubcommand() throws {
        let parsed = try CLICommandParser.parse(arguments: [
            "--json", "--timeout", "15", "resets", "redeem", "--account", "codex-1", "--next", "--dry-run", "--quiet"
        ]).get()
        XCTAssertEqual(parsed.commandPath, ["resets", "redeem"])
        XCTAssertEqual(parsed.flagValue("account"), "codex-1")
        XCTAssertTrue(parsed.hasFlag("next"))
        XCTAssertTrue(parsed.hasFlag("dry-run"))
        XCTAssertTrue(parsed.globals.json)
        XCTAssertTrue(parsed.globals.quiet)
        XCTAssertEqual(parsed.globals.timeout, 15)
    }

    func testMutuallyExclusiveAppOnlyAndStandaloneRejected() {
        let result = CLICommandParser.parse(arguments: ["--app-only", "--standalone", "status"])
        guard case .failure(let err) = result else {
            return XCTFail("Expected invalid_arguments error")
        }
        XCTAssertEqual(err.code, "invalid_arguments")
        XCTAssertEqual(err.exitCode, .invalidArguments)
    }

    func testDoubleDashPassesNegativePositional() throws {
        let parsed = try CLICommandParser.parse(arguments: ["agents", "open", "--", "-42"]).get()
        XCTAssertEqual(parsed.commandPath, ["agents", "open"])
        XCTAssertEqual(parsed.positionals, ["-42"])
    }

    func testNegativeNumberArgumentToAccountsAdjust() throws {
        let parsed = try CLICommandParser.parse(arguments: ["accounts", "adjust", "manual-1", "--by", "-5"]).get()
        XCTAssertEqual(parsed.commandPath, ["accounts", "adjust"])
        XCTAssertEqual(parsed.positionals, ["manual-1"])
        XCTAssertEqual(parsed.flagValue("by"), "-5")
    }

    func testVersionAndHelpParsing() throws {
        let version = try CLICommandParser.parse(arguments: ["--json", "--version"]).get()
        XCTAssertTrue(version.globals.showVersion)
        XCTAssertTrue(version.globals.json)

        let help = try CLICommandParser.parse(arguments: ["remote", "config", "--help"]).get()
        XCTAssertTrue(help.globals.showHelp)
        XCTAssertEqual(help.commandPath, ["remote", "config"])
        XCTAssertTrue(CLICommandParser.renderHelp(for: ["remote"]).contains("remote status"))
    }

    func testJSONOutputEnvelopeSuccessAndError() throws {
        var globals = CLIGlobalOptions()
        globals.json = true
        let output = CLICommandOutput(
            command: "status",
            requestID: "req-123",
            source: "app",
            completeness: "complete",
            warnings: [],
            data: .object(["app_running": .bool(true)]),
            text: "ok"
        )
        let rendered = try XCTUnwrap(CLIOutputRenderer.renderSuccess(output, globals: globals, now: Date(timeIntervalSince1970: 1_700_000_000)))
        let decoded = try JSONDecoder().decode(CLISuccessEnvelope.self, from: Data(rendered.utf8))
        XCTAssertEqual(decoded.schemaVersion, 1)
        XCTAssertEqual(decoded.command, "status")
        XCTAssertTrue(decoded.ok)
        XCTAssertEqual(decoded.requestID, "req-123")
        XCTAssertEqual(decoded.meta.source, "app")
        XCTAssertEqual(decoded.data["app_running"], .bool(true))

        let failure = CLICommandFailure(
            command: "resets redeem",
            requestID: "req-456",
            source: "cli",
            code: "confirmation_required",
            message: "Needs --yes",
            exitCode: .permissionOrConfirmation
        )
        let errRendered = CLIOutputRenderer.renderFailure(failure, globals: globals, now: Date(timeIntervalSince1970: 1_700_000_000))
        let errDecoded = try JSONDecoder().decode(CLIErrorEnvelope.self, from: Data(errRendered.utf8))
        XCTAssertFalse(errDecoded.ok)
        XCTAssertEqual(errDecoded.error.code, "confirmation_required")
    }

    func testRedactedURLMasksQueryAndFragmentTokens() {
        XCTAssertEqual(
            CLISerializers.redactedURL("https://mac.tail.ts.net:8766/?token=secret123"),
            "https://mac.tail.ts.net:8766/?token=%3Credacted%3E"
        )
        XCTAssertEqual(
            CLISerializers.redactedURL("https://rc.toki.aashutosh.dev/#host=mac.ts.net:8766&token=secret123"),
            "https://rc.toki.aashutosh.dev/#host=mac.ts.net:8766&token=%3Credacted%3E"
        )
    }

    func testAgentSkillFrontmatterAndCommandsValid() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let skillURL = repoRoot.appendingPathComponent("skills/toki/SKILL.md")
        let content = try String(contentsOf: skillURL, encoding: .utf8)
        XCTAssertTrue(content.hasPrefix("---\n"))
        XCTAssertTrue(content.contains("name: toki\n"))
        XCTAssertTrue(content.contains("description:"))
        XCTAssertFalse(content.contains("\u{2014}"), "SKILL.md must not contain em-dashes")

        let examples: [[String]] = [
            ["--json", "--version"],
            ["status", "--json"],
            ["usage", "--json"],
            ["usage", "--account", "codex-1", "--refresh", "--json"],
            ["accounts", "list", "--json"],
            ["resets", "list", "--json"],
            ["resets", "rules", "get", "--json"],
            ["resets", "redeem", "--account", "codex-1", "--next", "--dry-run", "--json"],
            ["resets", "redeem", "--account", "codex-1", "--grant", "g1", "--yes", "--json"],
            ["agents", "attention", "--json"],
            ["agents", "list", "--json"],
            ["agents", "open", "123", "--json"],
            ["usage", "daily", "--days", "7", "--json"],
            ["usage", "spend", "--period", "week", "--json"],
            ["usage", "history", "--limit", "50", "--json"],
            ["remote", "status", "--json"],
            ["remote", "config", "get", "--json"],
            ["remote", "tailscale", "status", "--json"],
            ["open", "accounts", "--json"],
            ["open", "settings", "--section", "remote", "--json"],
            ["highlight", "--json"],
            ["config", "show", "--json"],
            ["config", "validate", "--json"],
            ["prefs", "list", "--json"],
            ["update", "check", "--json"],
            ["update", "status", "--json"]
        ]
        for args in examples {
            let parsed = CLICommandParser.parse(arguments: args)
            if case .failure(let err) = parsed {
                XCTFail("Skill example `toki \(args.joined(separator: " "))` failed to parse: \(err.message)")
            }
        }
    }
}
