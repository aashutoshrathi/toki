import Foundation

/// A stable name for one agent across scans, for deciding whether it has *started* waiting
/// or was already waiting last time we looked.
///
/// A bare PID is not quite enough: macOS reuses PIDs, so a process identity also carries a
/// hash of its command line (hashed, not stored, because a command line can contain a
/// prompt). Processless rows have no PID at all - their `id` is already a negative synthetic
/// hash of the conversation - so they are named by the conversation itself: the T3 thread
/// id when there is one, otherwise the provider, synthetic id, and folder that produced it.
struct AgentAttentionIdentity: Hashable, Sendable {
    let rawValue: String

    init(agent: ActiveAgent) {
        switch agent.origin {
        case .process:
            rawValue = "process:\(agent.provider.rawValue):\(agent.processID):\(Self.fingerprint(of: agent.command))"
        case .threadStore:
            if let threadID = agent.t3Thread?.id {
                rawValue = "t3:\(threadID)"
            } else {
                rawValue = "thread:\(agent.provider.rawValue):\(agent.id):\(agent.sessionPath ?? agent.directory ?? "")"
            }
        }
    }

    init(rawValue: String) {
        self.rawValue = rawValue
    }

    // FNV-1a, the same family as the scanner's synthetic ids. This only has to tell two
    // command lines apart for the life of one waiting episode, not resist attack.
    private static func fingerprint(of command: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in command.utf8 {
            hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }
}

/// What a waiting-agent notification says, factored out of delivery so the wording can be
/// tested without a notification centre.
struct WaitingAgentNotification: Equatable, Sendable {
    let identity: AgentAttentionIdentity
    let title: String
    let body: String

    init?(agent: ActiveAgent) {
        guard let attention = agent.attention else { return nil }
        identity = AgentAttentionIdentity(agent: agent)
        title = "\(agent.title) is waiting"
        body = attention.summary
    }
}

/// Turns successive agent scans into waiting *episodes*.
///
/// The unit is the agent, not the awaiting count: comparing counts misses the scan where
/// one agent stops waiting and another starts. An identity stays in the set for as long as
/// it keeps needing input, so one episode notifies once however long it lasts; it leaves
/// the set when the agent stops needing input or disappears, so the next episode - or a
/// return after vanishing - notifies again.
///
/// The first scan only seeds the set. Launching Toki next to agents that are already
/// waiting is not news, and notifying for all of them at once would train people to turn
/// the feature off. This matches the Remote Control web app, which seeds its notified set
/// on first sight for the same reason.
struct AgentAttentionTracker {
    private var waiting: Set<AgentAttentionIdentity> = []
    private var hasSeeded = false

    mutating func newlyWaiting(in agents: [ActiveAgent]) -> [WaitingAgentNotification] {
        var current: Set<AgentAttentionIdentity> = []
        var fresh: [WaitingAgentNotification] = []
        for agent in agents {
            guard let notification = WaitingAgentNotification(agent: agent) else { continue }
            // Two rows can resolve to one identity (a duplicated scan row, a synthetic-id
            // collision); the episode is still one episode.
            guard current.insert(notification.identity).inserted else { continue }
            if hasSeeded, !waiting.contains(notification.identity) {
                fresh.append(notification)
            }
        }
        waiting = current
        hasSeeded = true
        return fresh
    }
}
