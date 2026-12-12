import Foundation
import XCTest
@testable import Toki

@MainActor
final class AutomaticUpdateTests: XCTestCase {
    private final class Recorder {
        var installs = 0
        var installedVersions: [String] = []
        var notifications = 0
    }

    private var defaultsSuites: [String] = []
    private var fixtureIDs: [String] = []
    private var sessions: [URLSession] = []

    override func tearDown() async throws {
        await MainActor.run {
            // Do not invalidate these sessions. A check that outlived its test can still have
            // a task in flight, and invalidating the session under it raises an Objective-C
            // exception the test runner cannot catch. Ephemeral sessions clean themselves up.
            sessions.removeAll()
            fixtureIDs.forEach { urlProtocolFixtureRegistry.remove($0) }
            defaultsSuites.forEach { UserDefaults.standard.removePersistentDomain(forName: $0) }
            fixtureIDs.removeAll()
            defaultsSuites.removeAll()
        }
        try await super.tearDown()
    }

    private func defaults() -> UserDefaults {
        let suite = "AutomaticUpdateTests-\(UUID().uuidString)"
        defaultsSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func releaseData(
        version: String = "3.4.8",
        prerelease: Bool = false,
        digest: String? = nil
    ) -> Data {
        let assetVersion = version.split(separator: "-", maxSplits: 1).first.map(String.init) ?? version
        var asset: [String: Any] = [
            "name": "Toki_\(assetVersion)_all.dmg",
            "browser_download_url": "https://github.com/aashutoshrathi/toki/releases/download/v\(version)/Toki_\(assetVersion)_all.dmg",
        ]
        if let digest { asset["digest"] = digest }
        let release: [String: Any] = [
            "tag_name": "v\(version)",
            "html_url": "https://github.com/aashutoshrathi/toki/releases/tag/v\(version)",
            "prerelease": prerelease,
            "draft": false,
            "body": "",
            "assets": [asset],
        ]
        return try! JSONSerialization.data(withJSONObject: release)
    }

    private func releaseListData(_ releases: [(version: String, prerelease: Bool)]) -> Data {
        let objects = releases.map { release -> [String: Any] in
            let assetVersion = release.version.split(separator: "-", maxSplits: 1).first.map(String.init) ?? release.version
            return [
                "tag_name": "v\(release.version)",
                "html_url": "https://github.com/aashutoshrathi/toki/releases/tag/v\(release.version)",
                "prerelease": release.prerelease,
                "draft": false,
                "body": "",
                "assets": [[
                    "name": "Toki_\(assetVersion)_all.dmg",
                    "browser_download_url": "https://github.com/aashutoshrathi/toki/releases/download/v\(release.version)/Toki_\(assetVersion)_all.dmg",
                ]],
            ]
        }
        return try! JSONSerialization.data(withJSONObject: objects)
    }

    private func session(data: Data) -> URLSession {
        session { _ in URLProtocolFixture(data: data) }
    }

    private func session(
        handler: @escaping (URLRequest) -> URLProtocolFixture
    ) -> URLSession {
        let fixtureID = urlProtocolFixtureRegistry.add(handler)
        fixtureIDs.append(fixtureID)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolStub.self]
        configuration.httpAdditionalHeaders = [URLProtocolStub.fixtureHeader: fixtureID]
        let session = URLSession(configuration: configuration)
        sessions.append(session)
        return session
    }

    func testAutomaticUpdatesDefaultOnAndPersist() async {
        let store = defaults()
        let checker = UpdateChecker(
            session: session(data: releaseData()),
            currentVersion: "9.0.0",
            apiBaseURL: URL(string: "https://example.test/api")!,
            defaults: store,
            mockVersion: nil,
            installHandler: { _ in }
        )
        XCTAssertTrue(checker.automaticUpdatesEnabled)

        checker.setAutomaticUpdatesEnabled(false)
        XCTAssertFalse(checker.automaticUpdatesEnabled)
        XCTAssertEqual(store.object(forKey: "automaticUpdatesEnabled") as? Bool, false)
        XCTAssertFalse(UpdateChecker(currentVersion: "9.0.0", defaults: store, mockVersion: nil).automaticUpdatesEnabled)

        checker.setAutomaticUpdatesEnabled(true)
        let checked = await waitFor { !checker.isChecking }

        XCTAssertTrue(checked)
        XCTAssertTrue(checker.automaticUpdatesEnabled)
        XCTAssertEqual(store.object(forKey: "automaticUpdatesEnabled") as? Bool, true)
        XCTAssertTrue(UpdateChecker(currentVersion: "9.0.0", defaults: store, mockVersion: nil).automaticUpdatesEnabled)
    }

    func testReleaseDigestIsCarriedIntoTheAvailableUpdate() async {
        let digest = "sha256:" + String(repeating: "ab", count: 32)
        let checker = UpdateChecker(
            session: session(data: releaseData(digest: digest)),
            currentVersion: "3.4.7",
            apiBaseURL: URL(string: "https://example.test/api")!,
            defaults: defaults(),
            mockVersion: nil,
            installHandler: { _ in }
        )
        checker.startAutomaticChecks()
        let appeared = await waitFor { checker.availableUpdate != nil }
        XCTAssertTrue(appeared)
        XCTAssertEqual(checker.availableUpdate?.digest, digest)
    }

    func testMockPreviewNeverInstallsAutomatically() async {
        let recorder = Recorder()
        let store = defaults()
        store.set(true, forKey: "automaticUpdatesEnabled")
        let checker = UpdateChecker(
            currentVersion: "3.4.7",
            defaults: store,
            mockVersion: "3.4.8",
            installHandler: { _ in recorder.installs += 1 }
        )

        checker.startAutomaticChecks()
        let checked = await waitFor { !checker.isChecking }
        XCTAssertTrue(checked)

        XCTAssertEqual(recorder.installs, 0)
        XCTAssertEqual(checker.availableUpdate?.version, "3.4.8")
    }

    func testFlagOffStillAllowsManualInstall() async {
        let recorder = Recorder()
        let checker = UpdateChecker(
            currentVersion: "3.4.7",
            defaults: defaults(),
            mockVersion: "3.4.8",
            installHandler: { _ in recorder.installs += 1 }
        )
        checker.startAutomaticChecks()
        let updateAppeared = await waitFor { checker.availableUpdate != nil }
        XCTAssertTrue(updateAppeared)

        checker.installUpdate()
        let manuallyInstalled = await waitFor { recorder.installs == 1 }
        XCTAssertTrue(manuallyInstalled)
    }

    func testManualInstallWaitsForAnInFlightCheck() async {
        let recorder = Recorder()
        let store = defaults()
        // This test is about the manual path; keep the automatic installer out of it.
        store.set(false, forKey: "automaticUpdatesEnabled")
        let checker = UpdateChecker(
            session: session(data: releaseData()),
            currentVersion: "3.4.7",
            defaults: store,
            mockVersion: nil,
            installHandler: { _ in recorder.installs += 1 }
        )
        checker.checkNow()
        let offered = await waitFor { !checker.isChecking }
        XCTAssertTrue(offered)
        XCTAssertNotNil(checker.availableUpdate)

        checker.checkNow()
        XCTAssertTrue(checker.isChecking)
        checker.installUpdate()
        XCTAssertFalse(checker.isInstalling)
        let refreshed = await waitFor { !checker.isChecking }
        XCTAssertTrue(refreshed)
        XCTAssertEqual(recorder.installs, 0)

        checker.installUpdate()
        let installed = await waitFor { recorder.installs == 1 }
        XCTAssertTrue(installed)
    }

    func testAutomaticInstallPersistsAttemptAndDoesNotRetry() async {
        let recorder = Recorder()
        let store = defaults()
        store.set(true, forKey: "automaticUpdatesEnabled")
        store.set("3.4.8", forKey: "dismissedUpdateVersion")
        store.set("3.4.8", forKey: "snoozedUpdateVersion")
        store.set(Date().addingTimeInterval(3600), forKey: "snoozedUpdateUntil")
        let checker = UpdateChecker(
            session: session(data: releaseData()),
            currentVersion: "3.4.7",
            apiBaseURL: URL(string: "https://example.test/api")!,
            defaults: store,
            mockVersion: nil,
            installHandler: { _ in recorder.installs += 1 }
        )

        checker.startAutomaticChecks()
        let attempted = await waitFor { recorder.installs == 1 }
        XCTAssertTrue(attempted)
        XCTAssertEqual(store.string(forKey: "attemptedUpdateVersion"), "3.4.8")

        let installFinished = await waitFor { !checker.isInstalling && !checker.isChecking }
        XCTAssertTrue(installFinished)
        checker.checkNow()
        XCTAssertTrue(checker.isChecking)
        let checkedAgain = await waitFor { !checker.isChecking }
        XCTAssertTrue(checkedAgain)
        XCTAssertEqual(recorder.installs, 1)
    }

    func testBetaChannelInstallsPrereleaseAutomatically() async {
        let recorder = Recorder()
        let store = defaults()
        store.set(true, forKey: "automaticUpdatesEnabled")
        store.set(UpdateChannel.beta.rawValue, forKey: "updateChannel")
        let checker = UpdateChecker(
            session: session(data: releaseListData([
                (version: "3.5.0-beta.1", prerelease: true),
                (version: "3.4.8", prerelease: false),
            ])),
            currentVersion: "3.4.7",
            apiBaseURL: URL(string: "https://example.test/api")!,
            defaults: store,
            mockVersion: nil,
            installHandler: { update in
                XCTAssertTrue(update.isPrerelease)
                recorder.installs += 1
            }
        )

        checker.startAutomaticChecks()
        let installed = await waitFor { recorder.installs == 1 && !checker.isInstalling }

        XCTAssertTrue(installed)
        XCTAssertEqual(checker.availableUpdate?.version, "3.5.0-beta.1")
        XCTAssertEqual(store.string(forKey: "attemptedUpdateVersion"), "3.5.0-beta.1")
    }

    func testChannelSwitchRejectsDelayedResponseAndRechecksNewChannel() async {
        let requests = RequestRecorder()
        let recorder = Recorder()
        let store = defaults()
        store.set(true, forKey: "automaticUpdatesEnabled")
        let stableData = releaseData(version: "3.4.8")
        let betaData = releaseListData([
            (version: "3.5.0-beta.1", prerelease: true),
        ])
        let checker = UpdateChecker(
            session: session { request in
                requests.append(request.url!)
                if request.url?.path.hasSuffix("/releases/latest") == true {
                    return URLProtocolFixture(data: stableData, delay: 0.1)
                }
                return URLProtocolFixture(data: betaData)
            },
            currentVersion: "3.4.7",
            apiBaseURL: URL(string: "https://example.test/api")!,
            defaults: store,
            mockVersion: nil,
            installHandler: { update in
                recorder.installs += 1
                recorder.installedVersions.append(update.version)
            }
        )

        checker.checkNow()
        XCTAssertTrue(checker.isChecking)
        checker.setChannel(.beta)

        let rechecked = await waitFor {
            !checker.isChecking && !checker.isInstalling
                && checker.availableUpdate?.version == "3.5.0-beta.1"
        }

        XCTAssertTrue(rechecked)
        XCTAssertEqual(checker.channel, .beta)
        XCTAssertTrue(requests.paths.contains("/api/releases/latest"))
        XCTAssertTrue(requests.paths.contains("/api/releases"))
        XCTAssertEqual(recorder.installedVersions, ["3.5.0-beta.1"])
    }

    func testConcurrentInstallRequestsRunOneInstaller() async {
        let recorder = Recorder()
        let gate = AsyncGate()
        let store = defaults()
        let checker = UpdateChecker(
            currentVersion: " v3.4.7 ",
            defaults: store,
            mockVersion: " V3.4.8 ",
            installHandler: { _ in
                recorder.installs += 1
                await gate.wait()
            }
        )
        checker.startAutomaticChecks()
        let offered = await waitFor { checker.availableUpdate != nil }
        XCTAssertTrue(offered)

        checker.installUpdate()
        checker.installUpdate()
        checker.checkNow()
        checker.setChannel(.beta)

        let installing = await waitFor { checker.isInstalling && recorder.installs == 1 }
        XCTAssertTrue(installing)
        XCTAssertFalse(checker.isChecking)
        XCTAssertEqual(checker.channel, .stable)
        XCTAssertEqual(store.string(forKey: "pendingUpdateFromVersion"), "3.4.7")
        XCTAssertEqual(store.string(forKey: "pendingUpdateTargetVersion"), "3.4.8")

        await gate.open()
        let finished = await waitFor { !checker.isInstalling }
        XCTAssertTrue(finished)
        XCTAssertEqual(recorder.installs, 1)
    }

    func testFailedAutomaticInstallKeepsAttemptMarkerAcrossRestart() async {
        let store = defaults()
        store.set(true, forKey: "automaticUpdatesEnabled")
        let firstRecorder = Recorder()
        let first = UpdateChecker(
            session: session(data: releaseData()),
            currentVersion: "3.4.7",
            apiBaseURL: URL(string: "https://example.test/api")!,
            defaults: store,
            mockVersion: nil,
            installHandler: { _ in
                firstRecorder.installs += 1
                throw LocalizedErrorMessage("failed")
            }
        )
        first.startAutomaticChecks()
        let firstAttempted = await waitFor { firstRecorder.installs == 1 }
        XCTAssertTrue(firstAttempted)
        let firstFailed = await waitFor { !first.isInstalling && first.installError == "failed" }
        XCTAssertTrue(firstFailed)
        XCTAssertNil(store.string(forKey: "pendingUpdateFromVersion"))
        XCTAssertNil(store.string(forKey: "pendingUpdateTargetVersion"))

        let secondRecorder = Recorder()
        let second = UpdateChecker(
            session: session(data: releaseData()),
            currentVersion: "3.4.7",
            apiBaseURL: URL(string: "https://example.test/api")!,
            defaults: store,
            mockVersion: nil,
            installHandler: { _ in secondRecorder.installs += 1 }
        )
        second.checkNow()
        let secondChecked = await waitFor { !second.isChecking }
        XCTAssertTrue(secondChecked)

        XCTAssertEqual(store.string(forKey: "attemptedUpdateVersion"), "3.4.8")
        XCTAssertEqual(secondRecorder.installs, 0)
    }

    func testFailedRestartChecksImmediatelyWithoutRetryingAutomaticInstall() async {
        let recorder = Recorder()
        let store = defaults()
        store.set(true, forKey: "automaticUpdatesEnabled")
        store.set("3.4.8", forKey: "attemptedUpdateVersion")
        store.set("3.4.7", forKey: "pendingUpdateFromVersion")
        store.set("3.4.8", forKey: "pendingUpdateTargetVersion")
        store.set(Date(), forKey: "lastUpdateCheckAt")
        let checker = UpdateChecker(
            session: session(data: releaseData()),
            currentVersion: "3.4.7",
            apiBaseURL: URL(string: "https://example.test/api")!,
            defaults: store,
            mockVersion: nil,
            installHandler: { _ in recorder.installs += 1 }
        )

        XCTAssertNotNil(checker.installError)
        XCTAssertNil(store.string(forKey: "pendingUpdateFromVersion"))
        XCTAssertNil(store.string(forKey: "pendingUpdateTargetVersion"))

        checker.startAutomaticChecks()
        let offered = await waitFor { !checker.isChecking && checker.availableUpdate?.version == "3.4.8" }

        XCTAssertTrue(offered)
        XCTAssertEqual(recorder.installs, 0)
        XCTAssertEqual(store.string(forKey: "attemptedUpdateVersion"), "3.4.8")
    }

    func testSnoozeIsRespectedAfterAutomaticInstallFails() async {
        let recorder = Recorder()
        let store = defaults()
        store.set(true, forKey: "automaticUpdatesEnabled")
        let checker = UpdateChecker(
            session: session(data: releaseData()),
            currentVersion: "3.4.7",
            apiBaseURL: URL(string: "https://example.test/api")!,
            defaults: store,
            mockVersion: nil,
            installHandler: { _ in
                recorder.installs += 1
                throw LocalizedErrorMessage("failed")
            }
        )
        checker.startAutomaticChecks()
        let failed = await waitFor { !checker.isInstalling && checker.installError == "failed" }
        XCTAssertTrue(failed)

        checker.snooze()
        XCTAssertNil(checker.installError)
        checker.checkNow()
        let snoozed = await waitFor { !checker.isChecking && checker.checkMessage == "Toki 3.4.8 is snoozed." }

        XCTAssertTrue(snoozed)
        XCTAssertNil(checker.availableUpdate)
        XCTAssertEqual(recorder.installs, 1)
    }

    func testSkipIsRespectedAfterAutomaticInstallFails() async {
        let recorder = Recorder()
        let store = defaults()
        store.set(true, forKey: "automaticUpdatesEnabled")
        let checker = UpdateChecker(
            session: session(data: releaseData()),
            currentVersion: "3.4.7",
            apiBaseURL: URL(string: "https://example.test/api")!,
            defaults: store,
            mockVersion: nil,
            installHandler: { _ in
                recorder.installs += 1
                throw LocalizedErrorMessage("failed")
            }
        )
        checker.startAutomaticChecks()
        let failed = await waitFor { !checker.isInstalling && checker.installError == "failed" }
        XCTAssertTrue(failed)

        checker.dismiss()
        XCTAssertNil(checker.installError)
        checker.checkNow()
        let skipped = await waitFor { !checker.isChecking && checker.checkMessage == "Toki 3.4.8 was dismissed." }

        XCTAssertTrue(skipped)
        XCTAssertNil(checker.availableUpdate)
        XCTAssertEqual(recorder.installs, 1)
    }

    func testChannelChangeClearsStaleInstallError() async {
        let store = defaults()
        store.set("3.4.7", forKey: "pendingUpdateFromVersion")
        store.set("3.4.8", forKey: "pendingUpdateTargetVersion")
        let checker = UpdateChecker(
            currentVersion: "3.4.7",
            defaults: store,
            mockVersion: "3.5.0-beta.1"
        )
        XCTAssertNotNil(checker.installError)

        checker.setChannel(.beta)
        let checked = await waitFor { !checker.isChecking }

        XCTAssertTrue(checked)
        XCTAssertNil(checker.installError)
    }

    func testUpToDateCheckClearsStaleInstallError() async {
        let store = defaults()
        store.set("3.4.7", forKey: "pendingUpdateFromVersion")
        store.set("3.4.8", forKey: "pendingUpdateTargetVersion")
        let checker = UpdateChecker(
            session: session(data: releaseData(version: "3.4.7")),
            currentVersion: "3.4.7",
            apiBaseURL: URL(string: "https://example.test/api")!,
            defaults: store,
            mockVersion: nil
        )
        XCTAssertNotNil(checker.installError)

        checker.checkNow()
        let checked = await waitFor { !checker.isChecking }

        XCTAssertTrue(checked)
        XCTAssertNil(checker.installError)
        XCTAssertEqual(checker.checkMessage, "Toki is up to date.")
    }

    func testSuccessfulPendingUpdateCompletesAndNotifiesOnceAfterLaunch() async {
        let recorder = Recorder()
        let store = defaults()
        store.set("3.4.7", forKey: "pendingUpdateFromVersion")
        store.set("3.4.8", forKey: "pendingUpdateTargetVersion")
        store.set(Date(), forKey: "lastUpdateCheckAt")
        let checker = UpdateChecker(
            session: session(data: releaseData()),
            currentVersion: "3.4.8",
            defaults: store,
            mockVersion: nil,
            installHandler: { _ in },
            notificationHandler: { _, _ in recorder.notifications += 1; return nil }
        )

        XCTAssertEqual(checker.completedUpdateVersion, "3.4.8")
        await Task.yield()
        XCTAssertEqual(recorder.notifications, 0)

        checker.startAutomaticChecks()
        let notified = await waitFor { recorder.notifications == 1 }
        XCTAssertTrue(notified)
        checker.startAutomaticChecks()
        await Task.yield()
        XCTAssertEqual(recorder.notifications, 1)

        checker.dismissCompletedUpdate()
        XCTAssertNil(checker.completedUpdateVersion)
    }

    func testNotificationFailureStillLeavesDismissibleCompletion() async {
        let store = defaults()
        store.set("3.4.7", forKey: "pendingUpdateFromVersion")
        store.set("3.4.8", forKey: "pendingUpdateTargetVersion")
        store.set(Date(), forKey: "lastUpdateCheckAt")
        let recorder = Recorder()
        let checker = UpdateChecker(
            currentVersion: "3.4.8",
            defaults: store,
            mockVersion: nil,
            notificationHandler: { _, _ in recorder.notifications += 1; return "denied" }
        )

        XCTAssertEqual(checker.completedUpdateVersion, "3.4.8")
        checker.startAutomaticChecks()
        let notified = await waitFor { recorder.notifications == 1 }
        XCTAssertTrue(notified)
        XCTAssertEqual(store.string(forKey: "completedUpdateNotificationVersion"), "3.4.8")
        checker.dismissCompletedUpdate()
        XCTAssertNil(checker.completedUpdateVersion)
    }

    func testPendingCompletionNormalizesStoredVersions() async {
        let recorder = Recorder()
        let store = defaults()
        store.set(" v3.4.7 ", forKey: "pendingUpdateFromVersion")
        store.set(" V3.4.8\n", forKey: "pendingUpdateTargetVersion")
        store.set(Date(), forKey: "lastUpdateCheckAt")
        let checker = UpdateChecker(
            session: session(data: releaseData()),
            currentVersion: "v3.4.8",
            defaults: store,
            mockVersion: nil,
            notificationHandler: { _, _ in recorder.notifications += 1; return nil }
        )

        XCTAssertEqual(checker.completedUpdateVersion, "3.4.8")
        XCTAssertEqual(store.string(forKey: "completedUpdateVersion"), "3.4.8")
        XCTAssertNil(store.string(forKey: "pendingUpdateFromVersion"))
        XCTAssertNil(store.string(forKey: "pendingUpdateTargetVersion"))
        await Task.yield()
        XCTAssertEqual(recorder.notifications, 0)

        checker.startAutomaticChecks()
        let notified = await waitFor { recorder.notifications == 1 }
        XCTAssertTrue(notified)
    }

    func testOldCompletionNoticeIsClearedAfterVersionChanges() {
        let store = defaults()
        store.set("3.4.8", forKey: "completedUpdateVersion")
        store.set("3.4.8", forKey: "completedUpdateNotificationVersion")
        let checker = UpdateChecker(currentVersion: "3.4.7", defaults: store, mockVersion: nil)

        XCTAssertNil(checker.completedUpdateVersion)
        XCTAssertNil(store.string(forKey: "completedUpdateVersion"))
        XCTAssertNil(store.string(forKey: "completedUpdateNotificationVersion"))
    }

    func testMismatchedPendingUpdateDoesNotComplete() {
        let store = defaults()
        store.set("3.4.7", forKey: "pendingUpdateFromVersion")
        store.set("3.4.8", forKey: "pendingUpdateTargetVersion")

        let checker = UpdateChecker(currentVersion: "3.4.7", defaults: store, mockVersion: nil)

        XCTAssertNil(checker.completedUpdateVersion)
        XCTAssertNotNil(checker.installError)
        XCTAssertNil(store.string(forKey: "pendingUpdateFromVersion"))
        XCTAssertNil(store.string(forKey: "pendingUpdateTargetVersion"))
    }

    private func waitFor(
        timeout: TimeInterval = 3,
        condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
}

private struct URLProtocolFixture: Sendable {
    let data: Data
    var statusCode = 200
    var delay: TimeInterval = 0
}

private final class URLProtocolFixtureRegistry: @unchecked Sendable {
    typealias Handler = (URLRequest) -> URLProtocolFixture

    private let lock = NSLock()
    private var handlers: [String: Handler] = [:]

    func add(_ handler: @escaping Handler) -> String {
        let id = UUID().uuidString
        lock.withLock { handlers[id] = handler }
        return id
    }

    func fixture(id: String, request: URLRequest) -> URLProtocolFixture? {
        lock.withLock { handlers[id]?(request) }
    }

    func remove(_ id: String) {
        _ = lock.withLock { handlers.removeValue(forKey: id) }
    }
}

private let urlProtocolFixtureRegistry = URLProtocolFixtureRegistry()

private final class URLProtocolStub: URLProtocol, @unchecked Sendable {
    static let fixtureHeader = "X-Toki-Test-Fixture"

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let fixtureID = request.value(forHTTPHeaderField: Self.fixtureHeader),
              let fixture = urlProtocolFixtureRegistry.fixture(id: fixtureID, request: request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        let deliver: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            let response = HTTPURLResponse(
                url: self.request.url!, statusCode: fixture.statusCode, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: fixture.data)
            self.client?.urlProtocolDidFinishLoading(self)
        }
        if fixture.delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + fixture.delay, execute: deliver)
        } else {
            deliver()
        }
    }

    override func stopLoading() {}
}

private final class RequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    var paths: [String] {
        lock.withLock { urls.map(\.path) }
    }

    func append(_ url: URL) {
        lock.withLock { urls.append(url) }
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuations.append($0) }
    }

    func open() {
        isOpen = true
        continuations.forEach { $0.resume() }
        continuations.removeAll()
    }
}
