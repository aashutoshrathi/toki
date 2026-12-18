import XCTest
@testable import Toki

/// Hiding a card is keyed by the account's snapshot id, so one of several accounts of a
/// provider can fold away without taking its siblings - or its menu-bar pin - with it.
final class HiddenAccountCardTests: XCTestCase {
    private func snapshot(id: String, provider: Provider) -> AccountSnapshot {
        AccountSnapshot(id: id, name: id, provider: provider, primary: "50%", subtitle: "",
                        remainingRatio: 0.5, metrics: [])
    }

    func testHidingOneAccountLeavesItsSiblingVisible() {
        var preferences = AppPreferences()
        preferences.setAccountHidden("claude-1", hidden: true)

        XCTAssertTrue(preferences.isAccountHidden("claude-1"))
        XCTAssertFalse(preferences.isAccountHidden("claude-2"))

        let partitioned = partitionHiddenAccounts(
            [
                snapshot(id: "claude-1", provider: .claudeCode),
                snapshot(id: "claude-2", provider: .claudeCode),
                snapshot(id: "codex", provider: .codex)
            ],
            hiddenAccountIDs: preferences.hiddenAccountIDs
        )
        XCTAssertEqual(partitioned.visible.map(\.id), ["claude-2", "codex"])
        XCTAssertEqual(partitioned.hidden.map(\.id), ["claude-1"])
        // The surviving Claude account groups as an ordinary single card.
        XCTAssertEqual(accountGroups(for: partitioned.visible).map(\.snapshots.count), [1, 1])
    }

    func testGroupHideAndUnhideMoveEveryAccountTogether() {
        var preferences = AppPreferences()
        preferences.setAccountsHidden(["claude-1", "claude-2"], hidden: true)
        XCTAssertEqual(preferences.hiddenAccountIDs, ["claude-1", "claude-2"])

        // Hiding again is idempotent, and unhiding one account leaves the other folded.
        preferences.setAccountsHidden(["claude-1", "claude-2"], hidden: true)
        XCTAssertEqual(preferences.hiddenAccountIDs, ["claude-1", "claude-2"])
        preferences.setAccountHidden("claude-1", hidden: false)
        XCTAssertEqual(preferences.hiddenAccountIDs, ["claude-2"])
    }

    func testPartitionPreservesOrderAndIgnoresStaleIDs() {
        let snapshots = [
            snapshot(id: "codex", provider: .codex),
            snapshot(id: "claude-1", provider: .claudeCode),
            snapshot(id: "pi", provider: .pi)
        ]
        // "removed-account" no longer exists; it must match nothing rather than break the list.
        let partitioned = partitionHiddenAccounts(
            snapshots,
            hiddenAccountIDs: ["pi", "removed-account", "codex"]
        )
        XCTAssertEqual(partitioned.visible.map(\.id), ["claude-1"])
        XCTAssertEqual(partitioned.hidden.map(\.id), ["codex", "pi"])

        let untouched = partitionHiddenAccounts(snapshots, hiddenAccountIDs: [])
        XCTAssertEqual(untouched.visible.map(\.id), snapshots.map(\.id))
        XCTAssertTrue(untouched.hidden.isEmpty)
    }

    func testHiddenAccountIDsSurviveARoundTrip() throws {
        var preferences = AppPreferences()
        preferences.hiddenAccountIDs = ["claude-1", "codex"]
        let data = try JSONEncoder.toki.encode(preferences)
        XCTAssertEqual(try JSONDecoder.toki.decode(AppPreferences.self, from: data), preferences)
    }

    // State files from before hideable cards have no hiddenAccountIDs key; they must load
    // with nothing hidden and their history intact, not fall back to an empty state.
    func testStateFromBeforeHiddenCardsStillDecodes() throws {
        let json = """
        {
          "preferences": {"dndEnabled": true},
          "history": [
            {"id":"6C7E4C8E-0000-0000-0000-000000000001","timestamp":"2026-07-01T10:00:00Z","accountID":"a","accountName":"A","provider":"claudeCode","remainingRatio":0.5,"primary":"x"}
          ]
        }
        """
        let state = try JSONDecoder.toki.decode(UsageState.self, from: Data(json.utf8))
        XCTAssertTrue(state.preferences.hiddenAccountIDs.isEmpty)
        XCTAssertTrue(state.preferences.dndEnabled)
        XCTAssertEqual(state.history.count, 1)
    }

    func testStoredHiddenIDsAreDedupedAndEmptiesDropped() throws {
        let json = #"{"preferences":{"hiddenAccountIDs":["claude-1","","claude-1","codex"]}}"#
        let state = try JSONDecoder.toki.decode(UsageState.self, from: Data(json.utf8))
        XCTAssertEqual(state.preferences.hiddenAccountIDs, ["claude-1", "codex"])
    }
}

@MainActor
final class HiddenAccountCardStoreTests: XCTestCase {
    func testStoreToggleUpdatesBothPreferenceCopies() {
        let store = UsageStore(startsAutomatically: false)
        var preferences = store.preferences
        preferences.hiddenAccountIDs = []
        store.preferences = preferences
        store.usageState.preferences = preferences

        store.setAccountsHidden(["claude-1"], hidden: true)
        XCTAssertEqual(store.preferences.hiddenAccountIDs, ["claude-1"])
        XCTAssertEqual(store.usageState.preferences.hiddenAccountIDs, ["claude-1"])

        store.setAccountsHidden(["claude-1"], hidden: false)
        XCTAssertTrue(store.preferences.hiddenAccountIDs.isEmpty)
        XCTAssertTrue(store.usageState.preferences.hiddenAccountIDs.isEmpty)
    }
}
