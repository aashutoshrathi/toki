using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;

namespace Toki.Core;

/// <summary>
/// Finds agents that are running on this PC and blocked on the user.
///
/// The preview has no terminal mirroring, so liveness comes from the provider CLI process itself:
/// a session only counts while a <c>claude</c> or <c>codex</c> process is running and the session
/// file was written recently. That keeps an abandoned conversation from alerting forever.
/// </summary>
public static class LiveAgentScanner {
    /// <summary>A session older than this is history, not a live agent.</summary>
    public static readonly TimeSpan Freshness = TimeSpan.FromMinutes(10);

    private static readonly string[] ProviderProcesses = ["claude", "codex"];

    public static IReadOnlyList<WaitingAgent> Scan(AppSettings settings, DateTimeOffset now, CancellationToken cancellationToken) {
        var running = RunningProviders();
        if (running.Count == 0) {
            return Array.Empty<WaitingAgent>();
        }
        var scan = SessionCatalog.Scan(settings, cancellationToken);
        var result = new List<WaitingAgent>();
        foreach (var session in scan.Sessions) {
            cancellationToken.ThrowIfCancellationRequested();
            if (!running.Contains(session.Provider) || now - session.Modified > Freshness) {
                continue;
            }
            if (AttentionReader.Read(session.Provider, session.Path, now) is not { } attention) {
                continue;
            }
            result.Add(new WaitingAgent(Identity(session), session.Provider, session.Title, attention));
        }
        return result;
    }

    internal static HashSet<string> RunningProviders() {
        var running = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var name in ProviderProcesses) {
            Process[] processes;
            try {
                processes = Process.GetProcessesByName(name);
            } catch (Exception ex) when (ex is InvalidOperationException or Win32Exception or NotSupportedException) {
                continue;
            }
            try {
                if (processes.Length > 0) {
                    running.Add(name);
                }
            } finally {
                foreach (var process in processes) {
                    process.Dispose();
                }
            }
        }
        return running;
    }

    private static string Identity(LocalSession session) =>
        "session:" + session.Provider + ":" + session.Id.ToString("x", CultureInfo.InvariantCulture);
}
