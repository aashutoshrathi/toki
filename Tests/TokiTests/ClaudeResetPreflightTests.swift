import XCTest
@testable import Toki

final class ClaudeResetPreflightTests: XCTestCase {
    func testThrottledCheckIsDistinctFromAnUnconfirmedRedemption() throws {
        let http = HTTPStatusError(statusCode: 429, body: "private response", retryAfterSeconds: 120)
        let failure = CLICommandFailure.resetRedemption(ClaudeCodeUsageClient.preflightFailure(http))
        XCTAssertEqual(failure.code, "provider_unavailable")
        XCTAssertEqual(failure.exitCode, .operationFailed)
        let json = CLIOutputRenderer.renderFailure(failure, globals: CLIGlobalOptions(json: true))
        let output = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        XCTAssertEqual(output["error"]?["details"]?["reset_request_sent"], .bool(false))
        XCTAssertEqual(output["error"]?["details"]?["preflight_reason"], .string("rate_limited"))
        XCTAssertEqual(output["error"]?["details"]?["retry_after_seconds"], .int(120))
        XCTAssertFalse(json.contains("private response"))
    }

    func testUnknownOutcomeNeverAdvertisesASafeRetry() {
        let http = HTTPStatusError(statusCode: 429, body: "rate limited")
        XCTAssertNil(CLICommandFailure.resetRedemption(http).details)
        XCTAssertNil(CLICommandFailure.resetRedemption(URLError(.timedOut)).details)
        XCTAssertNil(CLICommandFailure.resetRedemption(LocalizedErrorMessage("HTTP 429")).details)
    }

    func testClassifiedPreflightPreservesConnectivityErrorsForAutoRedeem() {
        let preflight = ClaudeCodeUsageClient.preflightFailure(URLError(.timedOut))
        XCTAssertTrue(isConnectivityFailure(preflight))
        XCTAssertEqual(preflight.preflightFailure, .validationFailed)
    }

    func testSignInAndGrantFailuresAreNotThrottleSignals() {
        let expired = ClaudeSignInExpiredError(accountLabel: nil, isActiveAccount: true)
        let rejected = HTTPStatusError(statusCode: 401, body: "denied")
        for error in [expired, rejected] as [Error] {
            let failure = CLICommandFailure.resetRedemption(ClaudeCodeUsageClient.preflightFailure(error))
            XCTAssertEqual(failure.details?["preflight_reason"], .string("sign_in_required"))
            XCTAssertNil(failure.details?["retry_after_seconds"])
        }
        let changed = LocalizedErrorMessage("Grant 429 is no longer available")
        XCTAssertEqual(ClaudeCodeUsageClient.preflightFailure(changed).preflightFailure, .validationFailed)
    }

    @MainActor
    func testThrottledManualCheckDoesNotQueueAnotherForcedGet() {
        let store = UsageStore(startsAutomatically: false)
        store.isRefreshing = true
        store.manualResetPending.insert("account")
        let refreshStartedAt = Date().addingTimeInterval(-1)
        XCTAssertTrue(store.discardRefreshForManualResets(startedAt: refreshStartedAt))
        XCTAssertFalse(store.refreshAfterCurrent)
        let http = HTTPStatusError(statusCode: 429, body: "")
        store.finishManualReset(accountID: "account", result: .failure(ClaudeCodeUsageClient.preflightFailure(http)))
        XCTAssertTrue(store.discardRefreshForManualResets(startedAt: refreshStartedAt))
        XCTAssertFalse(store.refreshAfterCurrent)
        XCTAssertTrue(store.manualResetPending.contains("account"))
        XCTAssertNotNil(store.manualResetCompletedAt["account"])
        store.finishManualReset(accountID: "account", result: .failure(URLError(.timedOut)))
        XCTAssertTrue(store.refreshAfterCurrent)
    }
}
