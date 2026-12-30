import XCTest
@testable import Toki

// Guards against the failure mode where adding a preference silently wipes user data.
//
// AppPreferences' synthesized decoder required every CodingKey to be present, so an older
// state file - written before a newly added field existed - failed to decode. StateLoader
// catches that and falls back to an empty state, and the next save overwrites the file. One
// new field therefore destroyed accumulated history. These tests decode state shaped like an
// older release to make sure that stays fixed.
final class StateCompatibilityTests: XCTestCase {
    private func decodeState(_ json: String) throws -> UsageState {
        try JSONDecoder.toki.decode(UsageState.self, from: Data(json.utf8))
    }

    // The exact shape that broke: preferences with no notchModeEnabled key.
    func testStateFromBeforeNotchModeStillDecodes() throws {
        let json = """
        {
          "preferences": {
            "notificationsEnabled": true,
            "dndEnabled": false,
            "lowQuotaThreshold": 0.2,
            "notificationCooldownMinutes": 90,
            "menuBarMode": "smart",
            "historyRetentionDays": 14,
            "sessionWarningThreshold": 0.15
          },
          "history": [
            {"id":"6C7E4C8E-0000-0000-0000-000000000001","timestamp":"2026-07-01T10:00:00Z","accountID":"a","accountName":"A","provider":"claudeCode","remainingRatio":0.5,"primary":"x"}
          ]
        }
        """
        let state = try decodeState(json)
        XCTAssertEqual(state.history.count, 1, "history must survive a preferences field being added")
        XCTAssertEqual(state.preferences.historyRetentionDays, 14, "existing values must be preserved")
        XCTAssertFalse(state.preferences.notchModeEnabled, "a missing field must fall back to its default")
        XCTAssertTrue(state.preferences.aiInsightEnabled, "a missing field must keep the insight visible")
        XCTAssertTrue(state.preferences.quotaRingsEnabled, "a missing field adopts the current default — rings are now on by default")
        XCTAssertTrue(state.preferences.festiveLogoEnabled, "a missing field must keep the festive logo on")
        XCTAssertTrue(state.preferences.quotaDisplayWindows.isEmpty)
        XCTAssertEqual(state.preferences.autoResetWeeklyMinHoursRemaining, 12)
    }

    // The general rule, not just the one field: any subset of preferences must decode.
    func testPreferencesDecodeFromAnEmptyObject() throws {
        let state = try decodeState(#"{"preferences":{}}"#)
        XCTAssertEqual(state.preferences, AppPreferences())
        XCTAssertEqual(AppPreferences().autoResetWeeklyMinHoursRemaining, 12)
        XCTAssertEqual(state.preferences.autoResetWeeklyMinHoursRemaining, 12)
    }

    func testPreferencesDecodeFromASingleKnownField() throws {
        let state = try decodeState(#"{"preferences":{"dndEnabled":true}}"#)
        XCTAssertTrue(state.preferences.dndEnabled)
        XCTAssertEqual(state.preferences.historyRetentionDays, AppPreferences().historyRetentionDays)
    }

    func testStateBeforeWeeklyHoursPreservesAutoResetFields() throws {
        let state = try decodeState(#"{"preferences":{"autoResetEnabled":true,"autoResetWeeklyPercentLeft":15,"autoResetMinutesBeforeExpiry":5},"history":[{"id":"6C7E4C8E-0000-0000-0000-000000000001","timestamp":"2026-07-01T10:00:00Z","accountID":"a","accountName":"A","provider":"claudeCode","remainingRatio":0.5,"primary":"x"}]}"#)
        XCTAssertTrue(state.preferences.autoResetEnabled)
        XCTAssertEqual(state.preferences.autoResetWeeklyPercentLeft, 15)
        XCTAssertEqual(state.preferences.autoResetMinutesBeforeExpiry, 5)
        XCTAssertEqual(state.preferences.autoResetWeeklyMinHoursRemaining, 12)
        XCTAssertEqual(state.history.count, 1)
    }

    func testNullWeeklyHoursUseTheDefault12() throws {
        let state = try decodeState(#"{"preferences":{"autoResetWeeklyMinHoursRemaining":null}}"#)
        XCTAssertEqual(state.preferences.autoResetWeeklyMinHoursRemaining, 12)
    }

    func testUnknownFutureFieldsAreIgnored() throws {
        let state = try decodeState(#"{"preferences":{"somethingFromALaterRelease":42}}"#)
        XCTAssertEqual(state.preferences, AppPreferences())
    }

    func testPreferencesSurviveARoundTrip() throws {
        var preferences = AppPreferences()
        preferences.notchModeEnabled = true
        preferences.historyRetentionDays = 21
        preferences.aiInsightEnabled = false
        preferences.quotaRingsEnabled = true
        preferences.festiveLogoEnabled = false
        preferences.quotaDisplayWindows = ["claudeCode": "5h", "codex": "7d"]
        preferences.autoResetEnabled = true
        preferences.autoResetWeeklyPercentLeft = 15
        preferences.autoResetWeeklyMinHoursRemaining = 24
        preferences.autoResetMinutesBeforeExpiry = 5
        let data = try JSONEncoder.toki.encode(preferences)
        XCTAssertEqual(try JSONDecoder.toki.decode(AppPreferences.self, from: data), preferences)
    }

    func testAutoRedeemGuardsSurviveARoundTrip() throws {
        var state = UsageState()
        state.autoRedeemedWindowEnds = ["claude": Date(timeIntervalSince1970: 1_800_000_000)]
        state.autoRedeemedExpiries = ["codex": Date(timeIntervalSince1970: 1_800_086_400)]
        state.autoRedeemedGrantIDs = ["claude": "grant-123"]
        let data = try JSONEncoder.toki.encode(state)
        let decoded = try JSONDecoder.toki.decode(UsageState.self, from: data)
        XCTAssertEqual(decoded.autoRedeemedWindowEnds, state.autoRedeemedWindowEnds)
        XCTAssertEqual(decoded.autoRedeemedExpiries, state.autoRedeemedExpiries)
        XCTAssertEqual(decoded.autoRedeemedGrantIDs, state.autoRedeemedGrantIDs)
    }

    func testStateFromBeforeAutoRedeemGuardsDecodesWithNone() throws {
        let state = try decodeState(#"{"preferences":{"autoResetEnabled":true}}"#)
        XCTAssertTrue(state.preferences.autoResetEnabled)
        XCTAssertTrue(state.autoRedeemedWindowEnds.isEmpty)
        XCTAssertTrue(state.autoRedeemedExpiries.isEmpty)
        XCTAssertTrue(state.autoRedeemedGrantIDs.isEmpty)
    }

    func testUnknownQuotaChoicesPreserveTheRestOfTheState() throws {
        let state = try decodeState(#"{"preferences":{"quotaDisplayWindows":{"claudeCode":"5h","futureProvider":"14d"},"dndEnabled":true}}"#)
        XCTAssertEqual(state.preferences.quotaDisplayWindows["claudeCode"], "5h")
        XCTAssertTrue(state.preferences.dndEnabled)
    }

    func testOldMenuBarEntriesDecodeWithoutAWindowLabel() throws {
        let data = Data(#"{"provider":"codex","value":"42%"}"#.utf8)
        let entry = try JSONDecoder.toki.decode(MenuBarStatusEntry.self, from: data)
        XCTAssertEqual(entry.value, "42%")
        XCTAssertNil(entry.windowLabel)
    }

    // Retired menu bar modes must map onto their replacements rather than throw. Decoding
    // MenuBarDisplayMode directly would have failed here and taken the whole state file -
    // history included - down with it.
    func testRetiredCombinedMenuBarModeDecodesAsSmart() throws {
        let json = """
        {
          "preferences": {"menuBarMode": "combined"},
          "history": [
            {"id":"6C7E4C8E-0000-0000-0000-000000000001","timestamp":"2026-07-01T10:00:00Z","accountID":"a","accountName":"A","provider":"claudeCode","remainingRatio":0.5,"primary":"x"}
          ]
        }
        """
        let state = try decodeState(json)
        XCTAssertEqual(state.preferences.menuBarMode, .smart, "combined was always identical to smart")
        XCTAssertEqual(state.history.count, 1, "a retired mode must not cost the user their history")
    }

    func testRetiredAccountsMenuBarModeDecodesAsSmart() throws {
        let state = try decodeState(#"{"preferences": {"menuBarMode": "accounts"}}"#)
        XCTAssertEqual(state.preferences.menuBarMode, .smart)
    }

    func testRetiredProviderMenuBarModesBecomePinsForThatProvider() throws {
        // The retired mode matched the whole Claude family, so both survive the migration and
        // the one the user has no account for is skipped at render time.
        let claude = try decodeState(#"{"preferences": {"menuBarMode": "activeClaude"}}"#)
        XCTAssertEqual(claude.preferences.menuBarMode, .pinned)
        XCTAssertEqual(claude.preferences.menuBarPinnedProviders, [.claudeCode, .claude])

        let codex = try decodeState(#"{"preferences": {"menuBarMode": "codex"}}"#)
        XCTAssertEqual(codex.preferences.menuBarMode, .pinned)
        XCTAssertEqual(codex.preferences.menuBarPinnedProviders, [.codex])
    }

    // A state file written by a newer build that knows a provider this one doesn't must lose
    // only that pin, not the whole decode.
    func testUnknownPinnedProviderIsDroppedRatherThanThrown() throws {
        let state = try decodeState(#"{"preferences": {"menuBarMode": "pinned", "menuBarPinnedProviders": ["codex", "cursor", "gemini", "sentientOverlord"]}}"#)
        XCTAssertEqual(state.preferences.menuBarPinnedProviders, [.codex, .grok])
    }

    func testLegacyCursorHistoryEntriesMigrateToGrokBuildAcrossRoundTrip() throws {
        let json = """
        {
          "preferences": {"dndEnabled": true, "menuBarPinnedProviders": ["cursor", "grok"]},
          "history": [
            {"id":"6C7E4C8E-0000-0000-0000-000000000001","timestamp":"2026-07-01T10:00:00Z","accountID":"claude","accountName":"Claude","provider":"claudeCode","remainingRatio":0.5,"primary":"50% left"},
            {"id":"6C7E4C8E-0000-0000-0000-000000000002","timestamp":"2026-07-01T10:05:00Z","accountID":"cursor-auto","accountName":"Cursor","provider":"cursor","remainingRatio":0.8,"primary":"80% left"},
            {"id":"6C7E4C8E-0000-0000-0000-000000000003","timestamp":"2026-07-01T10:06:00Z","accountID":"cursor","accountName":"Cursor & Grok","provider":"cursor","remainingRatio":0.75,"primary":"75% left"},
            {"id":"6C7E4C8E-0000-0000-0000-000000000004","timestamp":"2026-07-01T10:07:00Z","accountID":"cursor-work","accountName":"Work Plan","provider":"cursor","remainingRatio":0.7,"primary":"70% left"},
            {"id":"6C7E4C8E-0000-0000-0000-000000000005","timestamp":"2026-07-01T10:08:00Z","accountID":"gemini","accountName":"Gemini","provider":"gemini","remainingRatio":0.6,"primary":"60% left"},
            {"id":"6C7E4C8E-0000-0000-0000-000000000006","timestamp":"2026-07-01T10:10:00Z","accountID":"grok","accountName":"Grok","provider":"grok","remainingRatio":0.95,"primary":"95% left"}
          ]
        }
        """
        let state = try decodeState(json)
        XCTAssertTrue(state.preferences.dndEnabled)
        XCTAssertEqual(state.preferences.menuBarPinnedProviders, [.grok])
        XCTAssertEqual(state.history.map(\.provider), [.claudeCode, .grok, .grok, .grok, .grok])
        XCTAssertEqual(state.history.map(\.accountID), ["claude", "grok", "grok", "cursor-work", "grok"])
        XCTAssertEqual(state.history.map(\.accountName), ["Claude", "Grok Build", "Grok Build", "Work Plan", "Grok Build"])
        XCTAssertEqual(state.history[1].remainingRatio, 0.8)
        XCTAssertEqual(state.history[1].primary, "80% left")

        // Round-trip save and reload must preserve all migrated Cursor/Grok quota rows.
        let saved = try JSONEncoder.toki.encode(state)
        let reloaded = try JSONDecoder.toki.decode(UsageState.self, from: saved)
        XCTAssertEqual(reloaded.history, state.history)
    }

    func testMalformedHistoryEntryForSupportedOrMigratedProviderStillThrows() {
        let supported = """
        {
          "history": [
            {"id":"6C7E4C8E-0000-0000-0000-000000000001","provider":"grok"}
          ]
        }
        """
        XCTAssertThrowsError(try decodeState(supported))

        let migratedCursor = """
        {
          "history": [
            {"id":"6C7E4C8E-0000-0000-0000-000000000001","provider":"cursor"}
          ]
        }
        """
        XCTAssertThrowsError(try decodeState(migratedCursor))
    }

    // A state file written before the key existed adopts the current default, which is Stacked:
    // the menu bar is contested space and two half-height rows cost about half the width.
    func testStateFromBeforeMenuBarDensityAdoptsTheCurrentDefault() throws {
        let state = try decodeState(#"{"preferences": {"menuBarMode": "smart"}}"#)
        XCTAssertEqual(state.preferences.menuBarDensity, .stacked)
        XCTAssertEqual(state.preferences.menuBarMode, .smart, "a stored mode still wins over the default")
    }

    // An event kind written by a newer build must not take the whole state file down with
    // it on a downgrade. The event survives as `.unknown`, title and detail intact, and
    // everything around it - history included - still loads.
    func testUnknownFutureEventKindDecodesAsUnknownRatherThanThrowing() throws {
        let json = """
        {
          "events": [
            {"id":"6C7E4C8E-0000-0000-0000-000000000001","timestamp":"2026-07-01T10:00:00Z","kind":"somethingFromALaterRelease","title":"Future event","detail":"Written by a newer Toki","deliveredNotification":true},
            {"id":"6C7E4C8E-0000-0000-0000-000000000002","timestamp":"2026-07-01T10:05:00Z","kind":"agentAttention","title":"Fix the parser is waiting","detail":"Which database?","deliveredNotification":true}
          ],
          "history": [
            {"id":"6C7E4C8E-0000-0000-0000-000000000003","timestamp":"2026-07-01T10:00:00Z","accountID":"a","accountName":"A","provider":"claudeCode","remainingRatio":0.5,"primary":"x"}
          ]
        }
        """
        let state = try decodeState(json)
        XCTAssertEqual(state.events.map(\.kind), [.unknown, .agentAttention])
        XCTAssertEqual(state.events.first?.title, "Future event")
        XCTAssertEqual(state.history.count, 1, "an unknown event kind must not cost the user their history")
    }

    func testAgentAttentionEventKindSurvivesARoundTrip() throws {
        var state = UsageState()
        state.events = [TokiEvent(
            kind: .agentAttention,
            title: "Fix the parser is waiting",
            detail: "Which database?",
            deliveredNotification: true
        )]
        let data = try JSONEncoder.toki.encode(state)
        let decoded = try JSONDecoder.toki.decode(UsageState.self, from: data)
        XCTAssertEqual(decoded.events.map(\.kind), [.agentAttention])
        XCTAssertEqual(decoded.events.first?.title, "Fix the parser is waiting")
    }

    // Recording an event saves the whole state, so a test that exercises notifications would
    // otherwise overwrite the state of the Toki the developer is running. Pin the redirect so
    // removing it fails here instead of on someone's history.
    func testTestsNeverWriteToTheRealUserState() {
        XCTAssertNotEqual(StateLoader.path, expandedPath(defaultStatePath))
    }
}

final class ConfigCompatibilityTests: XCTestCase {
    func testConfigSkipsGeminiCLIAccountsWithEitherSavedKey() throws {
        let json = """
        {
          "refreshMinutes": 12,
          "accountLabels": [{"email": "work@example.com", "nickname": "Work"}],
          "accounts": [
            {"id": "codex", "label": "Codex", "type": "codex", "notes": "Keep this"},
            {"label": "Gemini", "type": "gemini"},
            {"name": "Legacy Gemini", "provider": "gemini"},
            {"id": "agy", "name": "Antigravity", "provider": "antigravity"}
          ],
          "aiInstructions": "Keep this too"
        }
        """
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        try ConfigLoader.validate(config)
        XCTAssertEqual(config.accounts.map(\.id), ["codex", "agy"])
        XCTAssertEqual(config.accounts.map(\.provider), [.codex, .antigravity])
        XCTAssertEqual(config.accounts.first?.notes, "Keep this")
        XCTAssertEqual(config.accountLabels?.first?.nickname, "Work")
        XCTAssertEqual(config.refreshMinutes, 12)
        XCTAssertEqual(config.aiInstructions, "Keep this too")
    }

    func testConfigWithOnlyGeminiCLIAccountsLoadsForOnboarding() throws {
        let json = #"{"accounts":[{"label":"Gemini","type":"gemini"}]}"#
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        XCTAssertTrue(config.accounts.isEmpty)
    }

    func testConfigSkipsRetiredCursorAccountsWithEitherSavedKey() throws {
        let json = """
        {
          "accounts": [
            {"id": "cursor", "label": "Cursor", "type": "cursor", "limit": 20},
            {"name": "Legacy Cursor", "provider": "cursor"},
            {"id": "grok", "label": "Grok Build", "type": "grok"}
          ]
        }
        """
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        try ConfigLoader.validate(config)
        XCTAssertEqual(config.accounts.map(\.id), ["grok"])
        XCTAssertEqual(config.accounts.map(\.provider), [.grok])
    }

    func testConfigWithOnlyCursorAccountsLoadsForOnboarding() throws {
        let json = #"{"accounts":[{"label":"Cursor","type":"cursor"}]}"#
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        XCTAssertTrue(config.accounts.isEmpty)
    }

    func testConfigUpgradesLegacyDefaultGrokLabelWhileKeepingCustomNicknames() throws {
        let json = """
        {
          "accounts": [
            {"id": "grok", "label": "Grok", "type": "grok"},
            {"id": "grok-work", "label": "Work Grok", "type": "grok"}
          ]
        }
        """
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        XCTAssertEqual(config.accounts.map(\.name), ["Grok Build", "Work Grok"])
    }

    func testConfigStillRejectsUnknownAccountTypes() {
        let json = #"{"accounts":[{"label":"Other","type":"unrecognized"}]}"#
        XCTAssertThrowsError(try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8)))
    }
}

// The update banner can be snoozed instead of only skipped-for-good. The window is version
// scoped so a newer release is never inherited into someone else's quiet period.
final class UpdateSnoozeTests: XCTestCase {
    private let now = Date()

    func testVersionIsHiddenWhileTheWindowIsOpen() {
        XCTAssertTrue(UpdateChecker.isSnoozed(
            version: "2.5.0",
            snoozedVersion: "2.5.0",
            snoozedUntil: now.addingTimeInterval(3600),
            now: now
        ))
    }

    func testVersionReappearsOnceTheWindowHasPassed() {
        XCTAssertFalse(UpdateChecker.isSnoozed(
            version: "2.5.0",
            snoozedVersion: "2.5.0",
            snoozedUntil: now.addingTimeInterval(-1),
            now: now
        ))
    }

    // The important property: snoozing 2.5.0 must not also silence 2.6.0.
    func testANewerVersionIsNotCoveredByAnEarlierSnooze() {
        XCTAssertFalse(UpdateChecker.isSnoozed(
            version: "2.6.0",
            snoozedVersion: "2.5.0",
            snoozedUntil: now.addingTimeInterval(6 * 3600),
            now: now
        ))
    }

    func testNothingSnoozedMeansNotSnoozed() {
        XCTAssertFalse(UpdateChecker.isSnoozed(
            version: "2.5.0", snoozedVersion: nil, snoozedUntil: nil, now: now
        ))
    }
}

// A prerelease tag (2.5.0-beta.1) must verify against the app's base marketing version (2.5.0).
final class UpdateVerifyVersionTests: XCTestCase {
    func testStableTagMatchesExactly() {
        XCTAssertTrue(UpdateInstaller.versionMatchesRelease(bundleVersion: "2.5.0", releaseVersion: "2.5.0"))
    }

    func testBetaTagMatchesTheBaseVersion() {
        XCTAssertTrue(UpdateInstaller.versionMatchesRelease(bundleVersion: "2.5.0", releaseVersion: "2.5.0-beta.1"))
        XCTAssertTrue(UpdateInstaller.versionMatchesRelease(bundleVersion: "2.5.0", releaseVersion: "2.5.0-rc.2"))
    }

    func testDifferentBaseVersionStillFails() {
        XCTAssertFalse(UpdateInstaller.versionMatchesRelease(bundleVersion: "2.4.4", releaseVersion: "2.5.0-beta.1"))
        XCTAssertFalse(UpdateInstaller.versionMatchesRelease(bundleVersion: "2.5.1", releaseVersion: "2.5.0"))
    }
}
