import XCTest
@testable import Toki

/// Idle-cost policy: timer slack, cache bounds, snapshot dedupe, and the
/// ordering shortcut for append-only arrays. These pin the trade-offs so a
/// future change cannot quietly reintroduce exact-wakeup timers, unbounded
/// caches, or a heartbeat gap the companion would expire.
final class ResourcePolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Timer coalescing

    func testAgentScanToleranceStaysSmall() {
        // The 15s/60s scan intervals are the waiting-agent notification
        // latency budget; tolerance must remain a small fraction of them.
        XCTAssertEqual(TimerCoalescing.tolerance(forInterval: 15), 1)
        XCTAssertEqual(TimerCoalescing.tolerance(forInterval: 60), 5)
    }

    func testSlowTimersGetProportionalCappedSlack() {
        XCTAssertEqual(TimerCoalescing.tolerance(forInterval: 300), 30)
        XCTAssertEqual(TimerCoalescing.tolerance(forInterval: 3600), 60)
        XCTAssertEqual(TimerCoalescing.tolerance(forInterval: 0), 0)
        XCTAssertEqual(TimerCoalescing.tolerance(forInterval: -5), 0)
    }

    // MARK: Bounded caches

    func testCacheUnderLimitEvictsNothing() {
        let entries: [(key: String, modified: Date?)] = [(key: "a", modified: now), (key: "b", modified: now)]
        XCTAssertEqual(BoundedCachePolicy.keysToEvict(entries: entries, limit: 2), [])
        XCTAssertEqual(BoundedCachePolicy.keysToEvict(entries: entries, limit: 5), [])
    }

    func testCacheEvictsOldestFirstDownToLimit() {
        let entries: [(key: String, modified: Date?)] = (0..<5).map {
            (key: "k\($0)", modified: now.addingTimeInterval(TimeInterval($0)))
        }
        XCTAssertEqual(
            BoundedCachePolicy.keysToEvict(entries: entries, limit: 2),
            ["k0", "k1", "k2"]
        )
    }

    func testCacheNeverEvictsTheEntryJustWritten() {
        // Re-reading an old historical file must not evict itself.
        let entries: [(key: String, modified: Date?)] = [
            (key: "old", modified: now.addingTimeInterval(-1000)),
            (key: "mid", modified: now.addingTimeInterval(-500)),
            (key: "new", modified: now),
        ]
        XCTAssertEqual(
            BoundedCachePolicy.keysToEvict(entries: entries, limit: 2, keeping: "old"),
            ["mid"]
        )
    }

    func testCacheEvictionDropsToLowWaterMark() {
        // One pass over the limit evicts a batch, so a folder with more
        // files than the limit does not re-sort the cache on every insert.
        XCTAssertEqual(BoundedCachePolicy.lowWaterMark(limit: 512), 448)
        XCTAssertEqual(BoundedCachePolicy.lowWaterMark(limit: 256), 224)
        XCTAssertEqual(BoundedCachePolicy.lowWaterMark(limit: 64), 56)
        XCTAssertEqual(BoundedCachePolicy.lowWaterMark(limit: 8), 8)
        let entries: [(key: String, modified: Date?)] = (0..<513).map {
            (key: "k\($0)", modified: now.addingTimeInterval(TimeInterval($0)))
        }
        let evicted = BoundedCachePolicy.keysToEvict(entries: entries, limit: 512, keeping: "k512")
        XCTAssertEqual(evicted.count, 513 - 448)
        XCTAssertEqual(evicted.first, "k0")
        XCTAssertFalse(evicted.contains("k512"))
    }

    func testCacheTreatsMissingDateAsOldest() {
        let entries: [(key: String, modified: Date?)] = [
            (key: "dated", modified: now),
            (key: "undated", modified: nil),
        ]
        XCTAssertEqual(BoundedCachePolicy.keysToEvict(entries: entries, limit: 1), ["undated"])
    }

    // MARK: Snapshot dedupe

    func testFirstAndChangedSnapshotsAlwaysSend() {
        let data = Data("agents".utf8)
        XCTAssertTrue(SnapshotSendPolicy.shouldSend(
            lastSent: nil, lastSentAt: nil, newData: data, now: now
        ))
        XCTAssertTrue(SnapshotSendPolicy.shouldSend(
            lastSent: Data("other".utf8), lastSentAt: now, newData: data, now: now
        ))
    }

    func testUnchangedSnapshotSkipsUntilHeartbeatDue() {
        let data = Data("agents".utf8)
        XCTAssertFalse(SnapshotSendPolicy.shouldSend(
            lastSent: data, lastSentAt: now, newData: data,
            now: now.addingTimeInterval(SnapshotSendPolicy.resendAfter - 1)
        ))
        // The companion expires snapshots after 90s and the heartbeat timer
        // fires every 30s, so an unchanged payload must go out again well
        // inside that window.
        XCTAssertTrue(SnapshotSendPolicy.shouldSend(
            lastSent: data, lastSentAt: now, newData: data,
            now: now.addingTimeInterval(30)
        ))
        XCTAssertLessThan(SnapshotSendPolicy.resendAfter, 90)
    }

    // MARK: Newest-first ordering

    private struct Entry {
        let name: String
        let timestamp: Date
    }

    private func entries(_ offsets: [TimeInterval]) -> [Entry] {
        offsets.enumerated().map { Entry(name: "e\($0.offset)", timestamp: now.addingTimeInterval($0.element)) }
    }

    func testAppendOnlyArrayReverses() {
        // Equal timestamps keep insertion order, matching the stable sort
        // this replaces: e2 was appended before e3 at the same time, so it
        // stays ahead of it in newest-first order.
        let sorted = NewestFirst.sorted(entries([0, 10, 20, 20])) { $0.timestamp }
        XCTAssertEqual(sorted.map(\.name), ["e2", "e3", "e1", "e0"])
    }

    func testEqualTimestampGroupsKeepInsertionOrder() {
        let sorted = NewestFirst.sorted(entries([0, 0, 10, 10, 10, 20])) { $0.timestamp }
        XCTAssertEqual(sorted.map(\.name), ["e5", "e2", "e3", "e4", "e0", "e1"])
        let allEqual = NewestFirst.sorted(entries([5, 5, 5])) { $0.timestamp }
        XCTAssertEqual(allEqual.map(\.name), ["e0", "e1", "e2"])
    }

    func testAlreadyNewestFirstIsUnchanged() {
        let sorted = NewestFirst.sorted(entries([30, 20, 10])) { $0.timestamp }
        XCTAssertEqual(sorted.map(\.name), ["e0", "e1", "e2"])
    }

    func testUnorderedArrayStillSorts() {
        let sorted = NewestFirst.sorted(entries([10, 30, 20])) { $0.timestamp }
        XCTAssertEqual(sorted.map(\.timestamp), [now.addingTimeInterval(30),
                                                   now.addingTimeInterval(20),
                                                   now.addingTimeInterval(10)])
    }

    func testEmptyAndSingleElementArrays() {
        XCTAssertTrue(NewestFirst.sorted([Entry]()) { $0.timestamp }.isEmpty)
        XCTAssertEqual(NewestFirst.sorted(entries([5])) { $0.timestamp }.map(\.name), ["e0"])
    }
}

/// The combined OpenCode row that replaced four sqlite3 processes per agent
/// per scan. Field order: title, activity ms, cost, tokens in, tokens out,
/// running tool, running-part ms, unit-separated.
final class OpenCodeFieldsRowTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let separator = "\u{1f}"

    private func row(_ fields: [String]) -> String {
        fields.joined(separator: separator)
    }

    func testFullRowParsesEveryField() {
        let activityMs = String(Int(now.timeIntervalSince1970 * 1000) - 60_000)
        let fields = AgentSessionResolver.openCodeFields(
            fromRow: row(["Fix the | parser", activityMs, "1.25", "1200", "340", "bash", activityMs]),
            now: now
        )
        XCTAssertEqual(fields.title, "Fix the | parser")
        XCTAssertEqual(fields.lastActivity, Date(timeIntervalSince1970: now.timeIntervalSince1970 - 60))
        XCTAssertEqual(fields.usage?.cost, 1.25)
        XCTAssertEqual(fields.usage?.tokensInput, 1200)
        XCTAssertEqual(fields.usage?.tokensOutput, 340)
        XCTAssertEqual(fields.attention?.kind, .permission)
        XCTAssertEqual(fields.attention?.prompt, "Allow bash?")
    }

    func testEmptyRowMeansNoSession() {
        let fields = AgentSessionResolver.openCodeFields(
            fromRow: row(["", "", "", "", "", "", ""]),
            now: now
        )
        XCTAssertNil(fields.title)
        XCTAssertNil(fields.lastActivity)
        XCTAssertNil(fields.usage)
        XCTAssertNil(fields.attention)
    }

    func testRunningToolInsideQuietPeriodIsNotAttention() {
        let recentMs = String(Int(now.timeIntervalSince1970 * 1000) - 2_000)
        let fields = AgentSessionResolver.openCodeFields(
            fromRow: row(["Title", recentMs, "", "10", "5", "bash", recentMs]),
            now: now
        )
        XCTAssertNil(fields.attention)
        // A missing cost still yields usage, as the standalone query did.
        XCTAssertNil(fields.usage?.cost)
        XCTAssertEqual(fields.usage?.tokensInput, 10)
    }

    func testSeparatorInTitleDoesNotDiscardFields() {
        // The query sanitises separators out of the title, but if one ever
        // reaches the parser the trailing fields, attention included, must
        // still land in the right places.
        let staleMs = String(Int(now.timeIntervalSince1970 * 1000) - 60_000)
        let fields = AgentSessionResolver.openCodeFields(
            fromRow: row(["Fix\(separator)the parser", staleMs, "1.25", "1200", "340", "bash", staleMs]),
            now: now
        )
        XCTAssertEqual(fields.title, "Fix the parser")
        XCTAssertEqual(fields.usage?.cost, 1.25)
        XCTAssertEqual(fields.usage?.tokensInput, 1200)
        XCTAssertEqual(fields.attention?.prompt, "Allow bash?")
    }

    func testMalformedRowYieldsNoFields() {
        let fields = AgentSessionResolver.openCodeFields(fromRow: "only|three|fields", now: now)
        XCTAssertNil(fields.title)
        XCTAssertNil(fields.usage)
        XCTAssertNil(fields.attention)
    }
}
