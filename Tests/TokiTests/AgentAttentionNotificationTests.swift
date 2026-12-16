import XCTest
@testable import Toki

/// The waiting-agent notification is an edge detector, not a state readout: these tests pin
/// down when an episode starts, because getting it wrong either spams on every scan or
/// stays silent for the second agent to block.
final class AgentAttentionTrackerTests: XCTestCase {
    private func agent(
        pid: Int32,
        title: String = "Fix the parser",
        command: String = "claude",
        attention: AgentAttention? = AgentAttention(kind: .question, prompt: "Which database?")
    ) -> ActiveAgent {
        ActiveAgent(
            id: pid, provider: .claudeCode, directory: "/tmp/project", chatTitle: title,
            hostApp: nil, hostProcessID: nil, lastActivity: nil, processID: pid, runtime: "1:00",
            terminalTTY: "/dev/ttys00\(pid)", memoryKB: 1000, command: command,
            sessionUsage: nil, attention: attention
        )
    }

    private var working: AgentAttention? { nil }

    // Launching Toki beside agents that are already waiting is not news. The first scan
    // seeds the set, exactly as the Remote Control web app seeds its notified set.
    func testFirstScanSeedsWithoutNotifying() {
        var tracker = AgentAttentionTracker()
        XCTAssertTrue(tracker.newlyWaiting(in: [agent(pid: 1), agent(pid: 2)]).isEmpty)
        // And they stay quiet for as long as that same episode lasts.
        XCTAssertTrue(tracker.newlyWaiting(in: [agent(pid: 1), agent(pid: 2)]).isEmpty)
    }

    func testTransitionIntoWaitingNotifiesOncePerEpisode() {
        var tracker = AgentAttentionTracker()
        XCTAssertTrue(tracker.newlyWaiting(in: [agent(pid: 1, attention: working)]).isEmpty)

        let fresh = tracker.newlyWaiting(in: [agent(pid: 1)])
        XCTAssertEqual(fresh.count, 1)
        XCTAssertEqual(fresh.first?.title, "Fix the parser is waiting")
        XCTAssertEqual(fresh.first?.body, "Which database?")

        // Still waiting on the next scans: same episode, no repeat.
        XCTAssertTrue(tracker.newlyWaiting(in: [agent(pid: 1)]).isEmpty)
        XCTAssertTrue(tracker.newlyWaiting(in: [agent(pid: 1)]).isEmpty)
    }

    // The count-based check this replaces missed exactly this scan: one agent stops
    // waiting, another starts, and the awaiting total never moves.
    func testSwapOfOneWaitingAgentForAnotherNotifies() {
        var tracker = AgentAttentionTracker()
        _ = tracker.newlyWaiting(in: [agent(pid: 1), agent(pid: 2, attention: working)])

        let fresh = tracker.newlyWaiting(in: [
            agent(pid: 1, attention: working),
            agent(pid: 2, title: "Write the tests"),
        ])
        XCTAssertEqual(fresh.map(\.title), ["Write the tests is waiting"])
    }

    func testStoppingAndWaitingAgainIsANewEpisode() {
        var tracker = AgentAttentionTracker()
        _ = tracker.newlyWaiting(in: [agent(pid: 1, attention: working)])
        XCTAssertEqual(tracker.newlyWaiting(in: [agent(pid: 1)]).count, 1)
        _ = tracker.newlyWaiting(in: [agent(pid: 1, attention: working)])
        XCTAssertEqual(tracker.newlyWaiting(in: [agent(pid: 1)]).count, 1)
    }

    func testDisappearingAndReturningIsANewEpisode() {
        var tracker = AgentAttentionTracker()
        _ = tracker.newlyWaiting(in: [agent(pid: 1, attention: working)])
        XCTAssertEqual(tracker.newlyWaiting(in: [agent(pid: 1)]).count, 1)
        // Gone entirely - closed, crashed, or the scan lost it.
        _ = tracker.newlyWaiting(in: [])
        XCTAssertEqual(tracker.newlyWaiting(in: [agent(pid: 1)]).count, 1)
    }

    func testSeveralAgentsStartingTogetherEachNotify() {
        var tracker = AgentAttentionTracker()
        _ = tracker.newlyWaiting(in: [])
        let fresh = tracker.newlyWaiting(in: [agent(pid: 1), agent(pid: 2), agent(pid: 3, attention: working)])
        XCTAssertEqual(fresh.count, 2)
    }

    // A duplicated row for one agent is one episode, not two notifications.
    func testDuplicateRowsForOneAgentNotifyOnce() {
        var tracker = AgentAttentionTracker()
        _ = tracker.newlyWaiting(in: [])
        XCTAssertEqual(tracker.newlyWaiting(in: [agent(pid: 1), agent(pid: 1)]).count, 1)
    }

    func testBodyFallsBackWhenThereIsNoPromptText() {
        let question = WaitingAgentNotification(
            agent: agent(pid: 1, attention: AgentAttention(kind: .question, prompt: nil))
        )
        XCTAssertEqual(question?.body, "Waiting on your answer")

        let permission = WaitingAgentNotification(
            agent: agent(pid: 1, attention: AgentAttention(kind: .permission, prompt: ""))
        )
        XCTAssertEqual(permission?.body, "Waiting for permission")

        XCTAssertNil(WaitingAgentNotification(agent: agent(pid: 1, attention: working)))
    }

    // macOS reuses PIDs. The same PID running a different command is a different agent,
    // and must not inherit the previous one's already-announced episode.
    func testReusedPIDWithADifferentCommandIsANewAgent() {
        var tracker = AgentAttentionTracker()
        _ = tracker.newlyWaiting(in: [agent(pid: 7, command: "claude --resume a")])
        let fresh = tracker.newlyWaiting(in: [agent(pid: 7, command: "claude --resume b")])
        XCTAssertEqual(fresh.count, 1)
    }

    func testIdentityIsStableAcrossScansOfTheSameAgent() {
        let first = AgentAttentionIdentity(agent: agent(pid: 7))
        let second = AgentAttentionIdentity(agent: agent(pid: 7, title: "Renamed chat"))
        XCTAssertEqual(first, second, "a title change mid-episode must not re-notify")
    }

    // Processless rows carry a negative synthetic id. Their identity comes from the
    // conversation, so two T3 chats never collapse into one episode.
    func testThreadStoreIdentityUsesTheConversation() {
        func t3Agent(threadID: String) -> ActiveAgent {
            var agent = ActiveAgent(
                id: -42, provider: .claudeCode, directory: "/tmp/project", chatTitle: "Chat",
                hostApp: nil, hostProcessID: 99, lastActivity: nil, processID: -42, runtime: "",
                terminalTTY: nil, memoryKB: 0, command: "", sessionUsage: nil,
                attention: AgentAttention(kind: .question, prompt: "Continue?"),
                origin: .threadStore
            )
            agent.t3Thread = T3CodeThreadStore.Thread(id: threadID, title: "Chat", url: nil, mobileOSes: [])
            return agent
        }

        var tracker = AgentAttentionTracker()
        _ = tracker.newlyWaiting(in: [])
        let fresh = tracker.newlyWaiting(in: [t3Agent(threadID: "a"), t3Agent(threadID: "b")])
        XCTAssertEqual(fresh.count, 2)
        XCTAssertEqual(
            AgentAttentionIdentity(agent: t3Agent(threadID: "a")),
            AgentAttentionIdentity(agent: t3Agent(threadID: "a"))
        )
    }

    // The click path reads the identity back out of userInfo; pin the round trip so a
    // renamed key cannot silently break navigation.
    func testIdentitySurvivesTheNotificationUserInfoRoundTrip() {
        let identity = AgentAttentionIdentity(agent: agent(pid: 7))
        let userInfo: [AnyHashable: Any] = [
            NotificationDelivery.agentIdentityUserInfoKey: identity.rawValue
        ]
        XCTAssertEqual(NotificationDelivery.agentIdentity(fromUserInfo: userInfo), identity.rawValue)
        XCTAssertNil(NotificationDelivery.agentIdentity(fromUserInfo: [:]))
    }
}

@MainActor
final class WaitingAgentNotificationStoreTests: XCTestCase {
    private func agent(pid: Int32, waiting: Bool) -> ActiveAgent {
        ActiveAgent(
            id: pid, provider: .claudeCode, directory: "/tmp/project", chatTitle: "Agent \(pid)",
            hostApp: nil, hostProcessID: nil, lastActivity: nil, processID: pid, runtime: "1:00",
            terminalTTY: "/dev/ttys00\(pid)", memoryKB: 1000, command: "claude",
            sessionUsage: nil,
            attention: waiting ? AgentAttention(kind: .permission, prompt: "Allow Bash?") : nil
        )
    }

    // With notifications off, announcements are recorded but not delivered - which is also
    // what makes this testable without a notification centre. The point under test is the
    // cooldown: a second episode minutes later must still be announced, where the
    // 90-minute quota cooldown would have swallowed it.
    func testEpisodesAreRecordedWithoutTheQuotaCooldown() {
        let store = UsageStore(startsAutomatically: false)
        var preferences = store.preferences
        preferences.notificationsEnabled = false
        preferences.notificationCooldownMinutes = 90
        store.preferences = preferences
        // appendEvent resyncs the published preferences from usageState, so set both
        // copies or the first recorded event silently restores the defaults.
        store.usageState.preferences = preferences

        let start = Date()
        // Seeding scan, then the first episode.
        store.notifyNewlyWaitingAgents(in: [agent(pid: 1, waiting: false)], at: start)
        store.notifyNewlyWaitingAgents(in: [agent(pid: 1, waiting: true)], at: start.addingTimeInterval(60))
        XCTAssertEqual(store.usageState.events.count, 1)
        XCTAssertEqual(store.usageState.events.first?.kind, .agentAttention)
        XCTAssertEqual(store.usageState.events.first?.title, "Agent 1 is waiting")
        XCTAssertEqual(store.usageState.events.first?.deliveredNotification, false)

        // Same episode, next scan: nothing new.
        store.notifyNewlyWaitingAgents(in: [agent(pid: 1, waiting: true)], at: start.addingTimeInterval(120))
        XCTAssertEqual(store.usageState.events.count, 1)

        // A new episode five minutes later is well inside the quota cooldown and must
        // still be announced.
        store.notifyNewlyWaitingAgents(in: [agent(pid: 1, waiting: false)], at: start.addingTimeInterval(180))
        store.notifyNewlyWaitingAgents(in: [agent(pid: 1, waiting: true)], at: start.addingTimeInterval(300))
        XCTAssertEqual(store.usageState.events.count, 2)
        XCTAssertTrue(
            store.usageState.eventLastRecordedAt.isEmpty,
            "episode-deduped announcements must not spend or consult the cooldown ledger"
        )
    }

    func testDNDRecordsTheEpisodeWithoutDelivering() {
        let store = UsageStore(startsAutomatically: false)
        var preferences = store.preferences
        preferences.notificationsEnabled = true
        preferences.dndEnabled = true
        store.preferences = preferences
        // appendEvent resyncs the published preferences from usageState, so set both
        // copies or the first recorded event silently restores the defaults.
        store.usageState.preferences = preferences

        store.notifyNewlyWaitingAgents(in: [agent(pid: 1, waiting: false)])
        store.notifyNewlyWaitingAgents(in: [agent(pid: 1, waiting: true)])

        XCTAssertEqual(store.usageState.events.count, 1)
        XCTAssertEqual(store.usageState.events.first?.kind, .agentAttention)
        XCTAssertEqual(store.usageState.events.first?.detail, "DND: Allow Bash?")
        XCTAssertEqual(store.usageState.events.first?.deliveredNotification, false)
    }

    func testClickLookupFindsOnlyAgentsStillInTheScan() {
        // The click also kicks off a rescan; give it an empty one rather than the real
        // process table.
        let store = UsageStore(agentScan: { [] }, startsAutomatically: false)
        let waiting = agent(pid: 1, waiting: true)
        store.activeAgents = [waiting]

        // A gone agent reports false so the caller can show the Agents tab instead. The
        // present-agent path navigates to a real terminal, so it is not exercised here.
        XCTAssertFalse(store.openWaitingAgent(identityRawValue: "process:claudeCode:999:deadbeef"))
    }
}
