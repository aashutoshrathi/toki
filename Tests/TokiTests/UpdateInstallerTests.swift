import XCTest
@testable import Toki

final class UpdateInstallerTests: XCTestCase {
    func testTrustedDownloadURLRequiresTheTokiReleasePath() {
        XCTAssertTrue(UpdateInstaller.isTrustedDownloadURL(URL(
            string: "https://github.com/aashutoshrathi/toki/releases/download/v3.4.8/Toki_3.4.8_arm64.dmg"
        )!))
        XCTAssertFalse(UpdateInstaller.isTrustedDownloadURL(URL(
            string: "https://github.com/other/repo/releases/download/v3.4.8/Toki_3.4.8_arm64.dmg"
        )!))
        XCTAssertFalse(UpdateInstaller.isTrustedDownloadURL(URL(
            string: "https://example.com/aashutoshrathi/toki/releases/download/v3.4.8/Toki.dmg"
        )!))
        XCTAssertFalse(UpdateInstaller.isTrustedDownloadURL(URL(
            string: "http://github.com/aashutoshrathi/toki/releases/download/v3.4.8/Toki.dmg"
        )!))
        XCTAssertFalse(UpdateInstaller.isTrustedDownloadURL(URL(
            string: "https://github.com/aashutoshrathi/toki/releases/download/v3.4.8/Toki.zip"
        )!))
        XCTAssertFalse(UpdateInstaller.isTrustedDownloadURL(URL(
            string: "https://github.com/aashutoshrathi/toki/releases/download/../../evil.dmg"
        )!))
    }

    func testTrustedAssetHostsCoverGitHubAndItsAssetCDN() {
        XCTAssertTrue(UpdateInstaller.isTrustedAssetURL(URL(string: "https://github.com/a/b.dmg")!))
        XCTAssertTrue(UpdateInstaller.isTrustedAssetURL(URL(string: "https://release-assets.githubusercontent.com/a.dmg")!))
        XCTAssertTrue(UpdateInstaller.isTrustedAssetURL(URL(string: "https://objects.githubusercontent.com/a.dmg")!))
        XCTAssertFalse(UpdateInstaller.isTrustedAssetURL(URL(string: "https://example.com/a.dmg")!))
        XCTAssertFalse(UpdateInstaller.isTrustedAssetURL(URL(string: "http://release-assets.githubusercontent.com/a.dmg")!))
    }

    func testDigestNormalizationRejectsMalformedValues() {
        let hex = String(repeating: "a1", count: 32)
        XCTAssertEqual(UpdateInstaller.normalizedSHA256Digest("sha256:\(hex.uppercased())"), hex)
        XCTAssertEqual(UpdateInstaller.normalizedSHA256Digest(hex), hex)
        XCTAssertNil(UpdateInstaller.normalizedSHA256Digest(nil))
        XCTAssertNil(UpdateInstaller.normalizedSHA256Digest("md5:\(hex)"))
        XCTAssertNil(UpdateInstaller.normalizedSHA256Digest("sha256:not-hex"))
        XCTAssertNil(UpdateInstaller.normalizedSHA256Digest(String(repeating: "a", count: 63)))
    }

    func testSHA256MatchesKnownDigest() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("UpdateInstallerTests-\(UUID().uuidString)")
        try Data("hello".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(
            try UpdateInstaller.sha256Hex(of: url),
            "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        )
    }

    func testHelperValidationAcceptsThePreparedStagingLayout() throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("UpdateInstallerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let staging = temp.appendingPathComponent("TokiUpdate-ABC", isDirectory: true)
        let staged = staging.appendingPathComponent("Toki.app", isDirectory: true)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        let target = temp.appendingPathComponent("Applications/Toki.app", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)

        XCTAssertNil(UpdateInstaller.validateHelperRequest(
            stagedApp: staged,
            targetApp: target,
            parentPID: 123,
            expectedVersion: "3.4.8",
            temporaryDirectory: temp,
            runningBundle: target
        ))
    }

    func testHelperValidationRejectsUnsafeInputs() throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("UpdateInstallerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let staging = temp.appendingPathComponent("TokiUpdate-ABC", isDirectory: true)
        let staged = staging.appendingPathComponent("Toki.app", isDirectory: true)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        let target = temp.appendingPathComponent("Applications/Toki.app", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)

        func error(
            stagedOverride: URL? = nil,
            targetOverride: URL? = nil,
            pid: Int32 = 123,
            version: String = "3.4.8",
            tempOverride: URL? = nil,
            runningOverride: URL? = nil
        ) -> String? {
            UpdateInstaller.validateHelperRequest(
                stagedApp: stagedOverride ?? staged,
                targetApp: targetOverride ?? target,
                parentPID: pid,
                expectedVersion: version,
                temporaryDirectory: tempOverride ?? temp,
                runningBundle: runningOverride ?? target
            )
        }

        XCTAssertNotNil(error(pid: 0))
        XCTAssertNotNil(error(pid: -1))
        XCTAssertNotNil(error(version: ""))
        XCTAssertNotNil(error(targetOverride: staged))
        XCTAssertNotNil(error(runningOverride: temp))
        XCTAssertNotNil(error(stagedOverride: temp.appendingPathComponent("Other.app")))
        XCTAssertNotNil(error(stagedOverride: temp.appendingPathComponent("Toki.app")))
        XCTAssertNotNil(error(stagedOverride: temp.appendingPathComponent("NotAnUpdate/Toki.app")))
        XCTAssertNotNil(error(stagedOverride: temp.appendingPathComponent("TokiUpdate-ABC/Missing.app")))
    }

    func testHelperValidationRejectsStagingSymlinkedOutsideTemp() throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("UpdateInstallerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("UpdateInstallerTests-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        let outsideApp = outside.appendingPathComponent("Toki.app", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideApp, withIntermediateDirectories: true)
        let staging = temp.appendingPathComponent("TokiUpdate-ABC", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: staging.appendingPathComponent("Toki.app"),
            withDestinationURL: outsideApp
        )
        let target = temp.appendingPathComponent("Applications/Toki.app", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)

        XCTAssertNotNil(UpdateInstaller.validateHelperRequest(
            stagedApp: staging.appendingPathComponent("Toki.app"),
            targetApp: target,
            parentPID: 123,
            expectedVersion: "3.4.8",
            temporaryDirectory: temp,
            runningBundle: target
        ))
    }

    func testHelperInvocationClassifiesMalformedRequests() {
        XCTAssertEqual(UpdateInstaller.helperInvocation(arguments: ["Toki"]), .notHelper)
        XCTAssertEqual(UpdateInstaller.helperInvocation(arguments: ["Toki", "--other"]), .notHelper)
        guard case .invalid = UpdateInstaller.helperInvocation(arguments: ["Toki", "--install-update"]) else {
            return XCTFail("short helper invocation should be invalid")
        }
        guard case .invalid = UpdateInstaller.helperInvocation(arguments: [
            "Toki", "--install-update", "/tmp/Toki.app", "/Applications/Toki.app", "3.4.8", "0",
        ]) else {
            return XCTFail("non-positive parent pid should be invalid")
        }
    }

    func testParentWaitIsBounded() {
        let start = Date()
        XCTAssertFalse(UpdateInstaller.waitForParentExit(pid: getpid(), timeout: 0.1))
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        XCTAssertFalse(UpdateInstaller.waitForParentExit(pid: 0, timeout: 0.1))
    }
}
