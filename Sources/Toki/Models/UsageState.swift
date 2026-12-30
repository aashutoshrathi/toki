import Foundation

struct UsageState: Codable {
    var accounts: [String: AccountUsageState] = [:]
    var apiLastCalledAt: [String: Date] = [:]
    var eventLastRecordedAt: [String: Date] = [:]
    var preferences = AppPreferences()
    var events: [TokiEvent] = []
    var history: [UsageHistoryEntry] = []
    var session: SessionState?
    var autoRedeemedWindowEnds: [String: Date] = [:]
    var autoRedeemedExpiries: [String: Date] = [:]
    var autoRedeemedGrantIDs: [String: String] = [:]
    // A second grant can become due before the first one disappears from usage.
    // Keep each attempted ID guarded across refreshes and restarts.
    var guardedResetGrants: [String: [String: Date]] = [:]

    enum CodingKeys: String, CodingKey {
        case accounts
        case apiLastCalledAt
        case eventLastRecordedAt
        case preferences
        case events
        case history
        case session
        case autoRedeemedWindowEnds
        case autoRedeemedExpiries
        case autoRedeemedGrantIDs
        case guardedResetGrants
    }

    init(
        accounts: [String: AccountUsageState] = [:],
        apiLastCalledAt: [String: Date] = [:],
        eventLastRecordedAt: [String: Date] = [:],
        preferences: AppPreferences = AppPreferences(),
        events: [TokiEvent] = [],
        history: [UsageHistoryEntry] = [],
        session: SessionState? = nil,
        autoRedeemedWindowEnds: [String: Date] = [:],
        autoRedeemedExpiries: [String: Date] = [:],
        autoRedeemedGrantIDs: [String: String] = [:]
    ) {
        self.accounts = accounts
        self.apiLastCalledAt = apiLastCalledAt
        self.eventLastRecordedAt = eventLastRecordedAt
        self.preferences = preferences
        self.events = events
        self.history = history
        self.session = session
        self.autoRedeemedWindowEnds = autoRedeemedWindowEnds
        self.autoRedeemedExpiries = autoRedeemedExpiries
        self.autoRedeemedGrantIDs = autoRedeemedGrantIDs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accounts = try container.decodeIfPresent([String: AccountUsageState].self, forKey: .accounts) ?? [:]
        apiLastCalledAt = try container.decodeIfPresent([String: Date].self, forKey: .apiLastCalledAt) ?? [:]
        eventLastRecordedAt = try container.decodeIfPresent([String: Date].self, forKey: .eventLastRecordedAt) ?? [:]
        preferences = try container.decodeIfPresent(AppPreferences.self, forKey: .preferences) ?? AppPreferences()
        events = try container.decodeIfPresent([TokiEvent].self, forKey: .events) ?? []
        history = try Self.decodeHistory(from: container)
        session = try container.decodeIfPresent(SessionState.self, forKey: .session)
        autoRedeemedWindowEnds = try container.decodeIfPresent([String: Date].self, forKey: .autoRedeemedWindowEnds) ?? [:]
        autoRedeemedExpiries = try container.decodeIfPresent([String: Date].self, forKey: .autoRedeemedExpiries) ?? [:]
        autoRedeemedGrantIDs = try container.decodeIfPresent([String: String].self, forKey: .autoRedeemedGrantIDs) ?? [:]
        guardedResetGrants = try container.decodeIfPresent([String: [String: Date]].self, forKey: .guardedResetGrants) ?? [:]
        for (account, grant) in autoRedeemedGrantIDs {
            if let expiry = autoRedeemedExpiries[account] {
                guardedResetGrants[account, default: [:]][grant] = expiry
            }
        }
    }

    // Decodes history one entry at a time:
    // - Legacy "cursor" entries held the shared Cursor & Grok weekly allowance in prior releases,
    //   so migrate them to `.grok` (Grok Build) instead of erasing saved history on the next save.
    // - Other retired or unknown providers (e.g. "gemini", future releases) are skipped cleanly.
    // - Malformed entries for supported or migrated providers still throw so corruption isn't hidden.
    private static func decodeHistory(from container: KeyedDecodingContainer<CodingKeys>) throws -> [UsageHistoryEntry] {
        guard container.contains(.history), !(try container.decodeNil(forKey: .history)) else {
            return []
        }
        var entries = try container.nestedUnkeyedContainer(forKey: .history)
        var decoded: [UsageHistoryEntry] = []
        while !entries.isAtEnd {
            let entryDecoder = try entries.superDecoder()
            let probe = try entryDecoder.container(keyedBy: UsageHistoryEntry.ProviderProbeKeys.self)
            if let rawProvider = try probe.decodeIfPresent(String.self, forKey: .provider) {
                if rawProvider == "cursor" {
                    let legacy = try LegacyCursorHistoryEntry(from: entryDecoder)
                    decoded.append(legacy.migratedToGrokBuild())
                    continue
                }
                if Provider(rawValue: rawProvider) == nil {
                    continue
                }
            }
            var entry = try UsageHistoryEntry(from: entryDecoder)
            if entry.provider == .grok, entry.accountName == "Grok" {
                entry.accountName = Provider.grok.displayName
            }
            decoded.append(entry)
        }
        return decoded
    }
}

private struct LegacyCursorHistoryEntry: Decodable {
    let id: UUID
    let timestamp: Date
    let accountID: String
    let accountName: String
    let remainingRatio: Double?
    let primary: String

    func migratedToGrokBuild() -> UsageHistoryEntry {
        let migratedID = (accountID == "cursor" || accountID == "cursor-auto") ? "grok" : accountID
        let migratedName = (accountName == "Cursor" || accountName == "Cursor & Grok")
            ? Provider.grok.displayName
            : accountName
        return UsageHistoryEntry(
            id: id,
            timestamp: timestamp,
            accountID: migratedID,
            accountName: migratedName,
            provider: .grok,
            remainingRatio: remainingRatio,
            primary: primary
        )
    }
}

struct AccountUsageState: Codable {
    var used: Double
    var lastResetAt: Date?
}

enum MenuBarDisplayMode: String, Codable, CaseIterable, Identifiable {
    case smart
    case lowest
    case pinned
    case logoOnly

    var id: String { rawValue }

    var label: String {
        switch self {
        case .smart: return "Smart"
        case .lowest: return "Lowest"
        case .pinned: return "Pinned"
        case .logoOnly: return "Logo only"
        }
    }

    var detail: String {
        switch self {
        case .smart: return "Your active Claude account, plus the Codex account with the least left"
        case .lowest: return "Whichever quota is closest to running out"
        case .pinned: return "Only the providers you choose"
        case .logoOnly: return "Just the Toki mark, no numbers"
        }
    }

    /// Reads a stored raw value, including ones written by versions before 3.1. `combined`
    /// was an exact duplicate of `smart`, and the two hardcoded provider modes are now
    /// `pinned` with the provider itself carried in `menuBarPinnedProviders`. `accounts` drew
    /// an anonymous grey dot and a count, which told you less than any other mode.
    ///
    /// The retired Claude mode matched the whole Claude family, not just Claude Code, so it
    /// migrates to a pin on both. Pins that match no connected account are skipped, so a user
    /// on one of the two still sees exactly the single segment they saw before.
    static func stored(rawValue: String) -> (mode: MenuBarDisplayMode, pinned: [Provider])? {
        switch rawValue {
        case "combined", "accounts": return (.smart, [])
        case "activeClaude": return (.pinned, [.claudeCode, .claude])
        case "codex": return (.pinned, [.codex])
        default: return MenuBarDisplayMode(rawValue: rawValue).map { ($0, []) }
        }
    }
}

/// How tightly the menu bar readout is packed. Independent of `MenuBarDisplayMode`, which
/// decides *what* is shown - this only decides how much horizontal room it takes, because the
/// status item competes with every other icon on the bar.
enum MenuBarDensity: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Full-size glyphs and numbers on a single row.
    case comfortable
    /// Smaller glyphs and numbers on a single row, with the percent sign dropped.
    case compact
    /// Two half-height rows, so a two-provider readout is about half as wide.
    case stacked

    var id: String { rawValue }

    var label: String {
        switch self {
        case .comfortable: return "Comfortable"
        case .compact: return "Compact"
        case .stacked: return "Stacked"
        }
    }

    /// How many provider segments this density can carry.
    ///
    /// The status item's width grows with every segment, and macOS silently drops an item
    /// that grows too wide for a crowded or notched bar - so the cap is what stops a long pin
    /// list from hiding Toki altogether. Stacked is lower because its two rows are stacked
    /// vertically inside the same 22pt band, and a third would not be legible.
    var maxSegments: Int {
        switch self {
        case .comfortable, .compact: return 3
        case .stacked: return 2
        }
    }
}

/// Where the notch panel rests when it is not expanded.
enum NotchPlacement: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Hangs below the housing, matching its width.
    case hanging
    /// Sits in the menu bar band beside the housing, reading as a wider notch.
    case sideways
    /// Splits across both bands, wrapping the housing on the left and right.
    case around

    var id: String { rawValue }

    var label: String {
        switch self {
        case .hanging: return "Hanging"
        case .sideways: return "Sideways"
        case .around: return "Around"
        }
    }
}

struct AppPreferences: Codable, Equatable {
    var notificationsEnabled = true
    var dndEnabled = false
    var lowQuotaThreshold = 0.20
    var notificationCooldownMinutes = 90
    var menuBarMode = MenuBarDisplayMode.smart
    /// Stacked by default: the menu bar is the most contested space on the screen, and two
    /// half-height rows show the same two providers in roughly half the width.
    var menuBarDensity = MenuBarDensity.stacked
    /// Which providers `MenuBarDisplayMode.pinned` shows, in the order they are shown. Empty
    /// means the mode has nothing to draw, so the readout falls back to Smart rather than
    /// leaving an empty status item behind.
    var menuBarPinnedProviders: [Provider] = [.claudeCode, .codex]
    /// Which account represents a provider in the menu bar, keyed by provider raw value.
    /// Missing - or an account that no longer exists - means automatic: the account with the
    /// least quota left, so a second Codex home can't hide behind a fuller one. Smart and
    /// Pinned use it; Lowest already looks across every account.
    var menuBarAccounts: [String: String] = [:]
    var quotaDisplayWindows: [String: String] = [:]
    var menuBarQuotaWindows: [String: String] = [:]
    /// Account snapshot ids whose cards are hidden in the Accounts list, in the order they
    /// were hidden. Keyed by snapshot id - the config account id, or the claude-swap record
    /// id for a fanned-out Claude account - so hiding one of several accounts of a provider
    /// leaves its siblings visible, and renaming an alias does not unhide it. Display only:
    /// hidden accounts keep refreshing, keep their menu-bar pins, and still notify. An id
    /// whose account no longer exists is inert; if the account comes back it is hidden again,
    /// which is what the user asked for when they hid it.
    var hiddenAccountIDs: [String] = []

    func isAccountHidden(_ id: String) -> Bool {
        hiddenAccountIDs.contains(id)
    }

    mutating func setAccountHidden(_ id: String, hidden: Bool) {
        setAccountsHidden([id], hidden: hidden)
    }

    mutating func setAccountsHidden(_ ids: [String], hidden: Bool) {
        if hidden {
            for id in ids where !id.isEmpty && !hiddenAccountIDs.contains(id) {
                hiddenAccountIDs.append(id)
            }
        } else {
            let removing = Set(ids)
            hiddenAccountIDs.removeAll { removing.contains($0) }
        }
    }
    // 30 days by default so the usage heatmap can fill its full window; it renders
    // min(30, retention), so a shorter retention silently shortens the chart.
    var historyRetentionDays = 30
    var sessionWarningThreshold = 0.15
    /// Redeems a banked Claude or Codex reset once the weekly window has this many percent left,
    /// or once a banked reset is this many minutes from expiring.
    var autoResetEnabled = false
    var autoResetWeeklyPercentLeft: Int?
    var autoResetWeeklyMinHoursRemaining = 12
    var autoResetMinutesBeforeExpiry: Int?
    var autoResetSleepMode = ResetSleepMode.onWake
    /// Shows the recommendation/AI summary card at the top of the main panel.
    var aiInsightEnabled = true
    /// Shows the provider availability rings in the Accounts panel. The standalone macOS
    /// widget is independently opt-in through the system widget gallery.
    var quotaRingsEnabled = true
    var festiveLogoEnabled = true
    /// Experimental: render the status readout at the display notch instead of the menu bar.
    /// Off by default - it relocates the whole app, so it is opt-in.
    var notchModeEnabled = false
    var notchPlacement = NotchPlacement.hanging
    /// Vertical quota rail down the right screen edge. Independent of notch mode: it anchors to
    /// the screen rather than the camera housing, so it runs on any display. Off by default,
    /// like every other surface that puts something permanent on screen.
    var railModeEnabled = false
    /// Whether Toki may read the Claude Code sign-in out of the Keychain, which puts up the
    /// system's Keychain dialog. Off until the setup checklist asks for it, so a fresh install
    /// doesn't raise that dialog just because someone opened the menu.
    var keychainReadsApproved = false
    /// Set the first time Toki launches with nothing configured. It keeps the first-run checklist
    /// on screen after an account is connected - which is when onboarding ends and the permissions
    /// start mattering - without showing it to an install that was already set up.
    var setupChecklistStarted = false
    /// Set once the setup checklist has been worked through, so it stops taking up the panel.
    var setupChecklistCompleted = false

    enum CodingKeys: String, CodingKey {
        case notificationsEnabled
        case dndEnabled
        case lowQuotaThreshold
        case notificationCooldownMinutes
        case menuBarMode
        case menuBarDensity
        case menuBarPinnedProviders
        case menuBarAccounts
        case quotaDisplayWindows
        case menuBarQuotaWindows
        case hiddenAccountIDs
        case historyRetentionDays
        case sessionWarningThreshold
        case autoResetEnabled
        case autoResetWeeklyPercentLeft
        case autoResetWeeklyMinHoursRemaining
        case autoResetMinutesBeforeExpiry
        case autoResetSleepMode
        case aiInsightEnabled
        case quotaRingsEnabled
        case festiveLogoEnabled
        case notchModeEnabled
        case notchPlacement
        case railModeEnabled
        case keychainReadsApproved
        case setupChecklistStarted
        case setupChecklistCompleted
    }

    init() {}

    // Decoded field by field with decodeIfPresent so that every key is optional and a missing
    // one falls back to its default.
    //
    // The synthesized decoder does NOT do this: it calls decode() for each non-optional
    // property and throws keyNotFound when a key is absent, and a property's default value is
    // never consulted. That makes adding a single preference a breaking change for every
    // existing state file - the decode throws, StateLoader falls back to an empty state, and
    // the next save overwrites the user's accumulated history with it. That is exactly what
    // adding notchModeEnabled did, so this decoder exists to make the whole struct additive
    // by construction rather than relying on remembering the hazard next time.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AppPreferences()
        notificationsEnabled = try container.decodeIfPresent(Bool.self, forKey: .notificationsEnabled) ?? defaults.notificationsEnabled
        dndEnabled = try container.decodeIfPresent(Bool.self, forKey: .dndEnabled) ?? defaults.dndEnabled
        lowQuotaThreshold = try container.decodeIfPresent(Double.self, forKey: .lowQuotaThreshold) ?? defaults.lowQuotaThreshold
        notificationCooldownMinutes = try container.decodeIfPresent(Int.self, forKey: .notificationCooldownMinutes) ?? defaults.notificationCooldownMinutes
        // Decoded as a raw string rather than as MenuBarDisplayMode so that a retired mode
        // written by an older build maps onto its replacement instead of throwing, which
        // would take the whole state file down with it.
        let storedMode = try container.decodeIfPresent(String.self, forKey: .menuBarMode)
            .flatMap(MenuBarDisplayMode.stored(rawValue:))
        menuBarMode = storedMode?.mode ?? defaults.menuBarMode
        menuBarDensity = try container.decodeIfPresent(MenuBarDensity.self, forKey: .menuBarDensity) ?? defaults.menuBarDensity
        // Unrecognised provider names are dropped rather than thrown on, so a state file
        // written by a newer build that knows more providers still loads here.
        let migratedPins = storedMode?.pinned ?? []
        menuBarPinnedProviders = try container.decodeIfPresent([String].self, forKey: .menuBarPinnedProviders)
            .map { names in
                var seen: Set<Provider> = []
                return names.compactMap { name in
                    name == "cursor" ? .grok : Provider(rawValue: name)
                }.filter { seen.insert($0).inserted }
            }
            ?? (migratedPins.isEmpty ? defaults.menuBarPinnedProviders : migratedPins)
        menuBarAccounts = try container.decodeIfPresent([String: String].self, forKey: .menuBarAccounts) ?? [:]
        quotaDisplayWindows = try container.decodeIfPresent([String: String].self, forKey: .quotaDisplayWindows) ?? [:]
        menuBarQuotaWindows = try container.decodeIfPresent([String: String].self, forKey: .menuBarQuotaWindows) ?? [:]
        // Missing in state files from before hideable cards: nothing hidden. Duplicates and
        // empty ids are dropped rather than trusted, so a hand-edited file cannot make the
        // Hidden count disagree with the cards actually shown under it.
        hiddenAccountIDs = try container.decodeIfPresent([String].self, forKey: .hiddenAccountIDs)
            .map { ids in
                var seen: Set<String> = []
                return ids.filter { !$0.isEmpty && seen.insert($0).inserted }
            }
            ?? []
        historyRetentionDays = try container.decodeIfPresent(Int.self, forKey: .historyRetentionDays) ?? defaults.historyRetentionDays
        sessionWarningThreshold = try container.decodeIfPresent(Double.self, forKey: .sessionWarningThreshold) ?? defaults.sessionWarningThreshold
        autoResetEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoResetEnabled) ?? defaults.autoResetEnabled
        autoResetWeeklyPercentLeft = try container.decodeIfPresent(Int.self, forKey: .autoResetWeeklyPercentLeft)
        autoResetWeeklyMinHoursRemaining = try container.decodeIfPresent(Int.self, forKey: .autoResetWeeklyMinHoursRemaining) ?? defaults.autoResetWeeklyMinHoursRemaining
        autoResetMinutesBeforeExpiry = try container.decodeIfPresent(Int.self, forKey: .autoResetMinutesBeforeExpiry)
        autoResetSleepMode = (try? container.decode(ResetSleepMode.self, forKey: .autoResetSleepMode)) ?? defaults.autoResetSleepMode
        aiInsightEnabled = try container.decodeIfPresent(Bool.self, forKey: .aiInsightEnabled) ?? defaults.aiInsightEnabled
        quotaRingsEnabled = try container.decodeIfPresent(Bool.self, forKey: .quotaRingsEnabled) ?? defaults.quotaRingsEnabled
        festiveLogoEnabled = try container.decodeIfPresent(Bool.self, forKey: .festiveLogoEnabled) ?? defaults.festiveLogoEnabled
        notchModeEnabled = try container.decodeIfPresent(Bool.self, forKey: .notchModeEnabled) ?? defaults.notchModeEnabled
        notchPlacement = try container.decodeIfPresent(NotchPlacement.self, forKey: .notchPlacement) ?? defaults.notchPlacement
        railModeEnabled = try container.decodeIfPresent(Bool.self, forKey: .railModeEnabled) ?? defaults.railModeEnabled
        keychainReadsApproved = try container.decodeIfPresent(Bool.self, forKey: .keychainReadsApproved) ?? defaults.keychainReadsApproved
        setupChecklistStarted = try container.decodeIfPresent(Bool.self, forKey: .setupChecklistStarted) ?? defaults.setupChecklistStarted
        setupChecklistCompleted = try container.decodeIfPresent(Bool.self, forKey: .setupChecklistCompleted) ?? defaults.setupChecklistCompleted
    }
}

enum TokiEventKind: String, Codable {
    case lowQuota
    case recovered
    case switchAccount
    case session
    case notification
    case refresh
    case reset
    case serviceStatus
    case agentAttention
    /// A kind written by a newer build that this one does not know. Decoding it as a
    /// fallback instead of throwing keeps one future event from invalidating the whole
    /// state file - history, preferences and all - on a downgrade. The original raw value
    /// is not preserved; the event's title and detail still say what happened.
    case unknown

    init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        self = TokiEventKind(rawValue: rawValue) ?? .unknown
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

struct TokiEvent: Codable, Identifiable, Hashable {
    var id = UUID()
    var timestamp = Date()
    var kind: TokiEventKind
    var title: String
    var detail: String
    var deliveredNotification: Bool
}

struct UsageHistoryEntry: Codable, Identifiable, Hashable {
    var id = UUID()
    var timestamp = Date()
    var accountID: String
    var accountName: String
    var provider: Provider
    var remainingRatio: Double?
    var primary: String

    fileprivate enum ProviderProbeKeys: String, CodingKey {
        case provider
    }
}

struct SessionState: Codable, Equatable {
    var startedAt: Date
    var startingRemainingRatios: [String: Double]
    var startingPrimaries: [String: String]
}
