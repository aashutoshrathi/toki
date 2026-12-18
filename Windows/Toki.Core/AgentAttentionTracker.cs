namespace Toki.Core;

/// <summary>An agent that is currently blocked on the user, with the prompt it is blocked on.</summary>
public sealed record WaitingAgent(string Identity, string Provider, string Title, AgentAttention Attention);

/// <summary>
/// Turns successive attention scans into waiting <em>episodes</em>.
///
/// The unit is the agent, not the count: comparing counts misses the scan where one agent stops
/// waiting and another starts. An identity stays in the set while it keeps needing input, so one
/// episode notifies once however long it lasts; it leaves the set when the agent stops needing
/// input or disappears, so the next episode notifies again.
///
/// The first scan only seeds the set. Launching Toki next to agents that are already waiting is
/// not news, and notifying for all of them at once would train people to turn the feature off.
/// </summary>
public sealed class AgentAttentionTracker {
    private readonly HashSet<string> _waiting = new(StringComparer.Ordinal);
    private bool _seeded;

    public IReadOnlyList<WaitingAgent> NewlyWaiting(IEnumerable<WaitingAgent> agents) {
        var current = new HashSet<string>(StringComparer.Ordinal);
        var fresh = new List<WaitingAgent>();
        foreach (var agent in agents) {
            // Two rows can resolve to one identity; the episode is still one episode.
            if (!current.Add(agent.Identity)) {
                continue;
            }
            if (_seeded && !_waiting.Contains(agent.Identity)) {
                fresh.Add(agent);
            }
        }
        _waiting.Clear();
        _waiting.UnionWith(current);
        _seeded = true;
        return fresh;
    }

    /// <summary>Forgets every episode, so the next scan seeds again instead of notifying.</summary>
    public void Reset() {
        _waiting.Clear();
        _seeded = false;
    }
}
