using Toki.Core;

namespace Toki.Windows;

internal sealed partial class MainForm {
    private static readonly TimeSpan AttentionInterval = TimeSpan.FromSeconds(15);
    private readonly AgentAttentionTracker _attention = new();
    private readonly System.Windows.Forms.Timer _attentionTimer = new() { Interval = (int)AttentionInterval.TotalMilliseconds };
    private Task _activeAttentionScan = Task.CompletedTask;
    private IReadOnlyList<WaitingAgent> _waitingAgents = [];

    private void StartAttention() {
        _attentionTimer.Tick += async (_, _) => await ScanAttentionAsync();
        _attentionTimer.Start();
        _ = ScanAttentionAsync();
    }

    private Task ScanAttentionAsync() {
        if (_activeAttentionScan.IsCompleted) {
            _activeAttentionScan = RunAttentionScanAsync();
        }
        return _activeAttentionScan;
    }

    private async Task RunAttentionScanAsync() {
        if (_smokeTest || _exitRequested || IsDisposed || Disposing) {
            return;
        }
        var settings = _settings;
        IReadOnlyList<WaitingAgent> agents;
        try {
            agents = await Task.Run(() => LiveAgentScanner.Scan(settings, DateTimeOffset.UtcNow, _lifetime.Token), _lifetime.Token);
        } catch (OperationCanceledException) {
            return;
        } catch (Exception) {
            return;
        }
        if (!CanApplyRefreshResults() || settings != _settings) {
            return;
        }
        _waitingAgents = agents;
        var fresh = _attention.NewlyWaiting(agents);
        if (fresh.Count > 0) {
            DeliverAttentionNotifications(fresh);
        }
        RenderWaitingAgents();
    }

    private void DeliverAttentionNotifications(IReadOnlyList<WaitingAgent> fresh) {
        var now = DateTimeOffset.UtcNow;
        var hidden = _settings.HideSensitiveInfo;
        foreach (var agent in fresh) {
            var title = hidden ? "An agent is waiting" : $"{agent.Title} is waiting";
            var body = hidden ? "An agent needs your input." : agent.Attention.Summary;
            var suppression = _settings.DoNotDisturb ? " (DND)" : _settings.NotificationsEnabled ? "" : " (notifications disabled)";
            _activity.Record("Waiting", $"{title}: {body}{suppression}", now);
            if (_settings.NotificationsEnabled && !_settings.DoNotDisturb) {
                _trayIcon.ShowBalloonTip(8000, "Toki - agent waiting", Clip(title + ". " + body), ToolTipIcon.Info);
            }
        }
        RenderActivity();
    }

    private void RenderWaitingAgents() {
        var count = _waitingAgents.Count;
        // Available, not Visible: a ToolStripItem reports Visible only while its menu is open.
        _waitingMenuItem.Available = count > 0;
        _waitingMenuItem.Text = count == 1 ? "1 agent waiting" : $"{count} agents waiting";
        RenderSessionList();
    }

    private static string Clip(string text) => text.Length > 240 ? text[..237] + "..." : text;
}
