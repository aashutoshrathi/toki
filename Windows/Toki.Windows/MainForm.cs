using Microsoft.Win32;
using Toki.Core;

namespace Toki.Windows;

internal sealed partial class MainForm : Form {
    private static readonly TimeSpan RefreshInterval = TimeSpan.FromSeconds(60);
    private static readonly TimeSpan NotificationCooldown = TimeSpan.FromMinutes(90);

    private readonly bool _smokeTest;
    private readonly bool _background;
    private readonly ToolStripMenuItem _privacyMenuItem;
    private readonly TrayFlyout _flyout;
    private IReadOnlyList<ProviderSnapshot> _latestSnapshots = Array.Empty<ProviderSnapshot>();
    private bool _refreshing;
    private SettingsDialog? _openSettings;
    private readonly EventWaitHandle _showSignal;
    private RegisteredWaitHandle? _showRegistration;
    private readonly CancellationTokenSource _lifetime = new();
    private readonly SemaphoreSlim _refreshGate = new(1, 1);
    private readonly Dictionary<string, DateTimeOffset> _notificationHistory = new(StringComparer.OrdinalIgnoreCase);
    private readonly Icon _brandIcon;
    private readonly Image _brandImage;
    private readonly NotifyIcon _trayIcon;
    private readonly ContextMenuStrip _trayMenu;
    private readonly ToolStripMenuItem _showMenuItem;
    private readonly ToolStripMenuItem _refreshMenuItem;
    private readonly ToolStripMenuItem _doNotDisturbMenuItem;
    private readonly ToolStripMenuItem _waitingMenuItem;
    private readonly System.Windows.Forms.Timer _refreshTimer;
    private readonly TableLayoutPanel _cardsPanel;
    private readonly Label _statusLabel;
    private readonly Label _lastCheckedLabel;
    private readonly Button _refreshButton;
    private readonly Button _settingsButton;
    private System.Windows.Forms.Timer? _smokeTimer;
    private AppSettings _settings;
    private bool _settingsLoadFailed;
    private bool _exitRequested;
    private Task _activeRefresh = Task.CompletedTask;

    internal MainForm(bool smokeTest, EventWaitHandle showSignal, bool background) {
        _background = background;
        _smokeTest = smokeTest;
        _showSignal = showSignal;
        _settings = new AppSettings();
        if (!smokeTest) {
            try {
                _settings = SettingsStore.Load();
            } catch (Exception) {
                _settingsLoadFailed = true;
            }
        }

        AutoScaleMode = AutoScaleMode.Dpi;
        AutoScaleDimensions = new SizeF(96, 96);
        BackColor = Theme.Background;
        ClientSize = new Size(1040, 740);
        DoubleBuffered = true;
        Font = new Font("Segoe UI", 9, FontStyle.Regular, GraphicsUnit.Point);
        ForeColor = Theme.Text;
        KeyPreview = true;
        MinimumSize = new Size(680, 440);
        Name = "TokiMainForm";
        StartPosition = FormStartPosition.CenterScreen;
        Text = "Toki - Windows Preview 4.0.0-preview.13";

        _brandIcon = BrandIcon.Load();
        _brandImage = _brandIcon.ToBitmap();
        Icon = _brandIcon;
        _flyout = new TrayFlyout(_brandIcon, _brandImage, FestiveLogo.Visible(_settings.FestiveLogo, DateTimeOffset.Now));
        _flyout.DashboardRequested += ShowDashboard;
        _flyout.SettingsRequested += () => SettingsButton_Click(this, EventArgs.Empty);
        _flyout.RefreshRequested += () => _ = RefreshUsageAsync();

        var root = new BufferedTable {
            BackColor = Theme.Background,
            ColumnCount = 1,
            Dock = DockStyle.Fill,
            Padding = new Padding(24),
            RowCount = 3
        };
        root.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        root.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        root.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        root.RowStyles.Add(new RowStyle(SizeType.Percent, 100));

        var header = BufferedTable.Content(3);
        header.BackColor = Theme.Background;
        header.RowCount = 1;
        header.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        header.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        header.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        header.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        BrandIcon.AddHeading(header, _brandImage, "TokiBrandLogo");

        var headerButtons = new FlowLayoutPanel {
            AutoSize = true,
            BackColor = Theme.Background,
            Dock = DockStyle.Fill,
            FlowDirection = FlowDirection.RightToLeft,
            WrapContents = false
        };
        _settingsButton = Theme.CreateButton("Settings");
        _settingsButton.Name = "SettingsButton";
        _settingsButton.Click += SettingsButton_Click;
        _refreshButton = Theme.CreateButton("Refresh", true);
        _refreshButton.Name = "RefreshButton";
        _refreshButton.Click += async (_, _) => await RefreshUsageAsync();
        headerButtons.Controls.Add(_settingsButton);
        headerButtons.Controls.Add(_refreshButton);
        header.Controls.Add(headerButtons, 2, 0);
        root.Controls.Add(header, 0, 0);

        var statusPanel = BufferedTable.Content(2);
        statusPanel.Margin = new Padding(0, 6, 0, 10);
        statusPanel.RowCount = 1;
        statusPanel.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        statusPanel.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        statusPanel.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        _statusLabel = Theme.CreateLabel(smokeTest ? "Smoke test initialized." : "Usage has not been loaded.", 9.5f, Theme.MutedText);
        _statusLabel.Anchor = AnchorStyles.Left;
        _statusLabel.TextAlign = ContentAlignment.MiddleLeft;
        statusPanel.Controls.Add(_statusLabel, 0, 0);
        _lastCheckedLabel = Theme.CreateLabel("Last checked: never", 9, Theme.MutedText);
        _lastCheckedLabel.Anchor = AnchorStyles.Right;
        _lastCheckedLabel.TextAlign = ContentAlignment.MiddleRight;
        statusPanel.Controls.Add(_lastCheckedLabel, 1, 0);
        void FitStatus() {
            var width = statusPanel.ClientSize.Width - _lastCheckedLabel.PreferredWidth
                - _lastCheckedLabel.Margin.Horizontal - _statusLabel.Margin.Horizontal;
            _statusLabel.MaximumSize = new Size(Math.Max(1, width), 0);
        }
        statusPanel.SizeChanged += (_, _) => FitStatus();
        _lastCheckedLabel.SizeChanged += (_, _) => FitStatus();
        root.Controls.Add(statusPanel, 0, 1);

        _cardsPanel = BufferedTable.Content(2);
        _cardsPanel.BackColor = Theme.Background;
        _cardsPanel.Name = "ProviderCardsPanel";
        _cardsPanel.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 50));
        _cardsPanel.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 50));
        root.Controls.Add(CreateWorkspace(), 0, 2);
        Controls.Add(root);

        AddFullWidthMessage("Loading provider usage...", Theme.MutedText);

        _showMenuItem = new ToolStripMenuItem("Show dashboard");
        _showMenuItem.Click += (_, _) => ToggleDashboard();
        _refreshMenuItem = new ToolStripMenuItem("Refresh usage");
        _refreshMenuItem.Click += async (_, _) => await RefreshUsageAsync();
        _doNotDisturbMenuItem = new ToolStripMenuItem("Do not disturb") {
            CheckOnClick = false,
            Checked = _settings.DoNotDisturb
        };
        _doNotDisturbMenuItem.Click += DoNotDisturbMenuItem_Click;
        var quitMenuItem = new ToolStripMenuItem("Quit Toki");
        quitMenuItem.Click += (_, _) => ExitApplication();

        _trayMenu = new ContextMenuStrip();
        _waitingMenuItem = new ToolStripMenuItem("Agents waiting") { Available = false };
        _waitingMenuItem.Click += (_, _) => {
            ShowDashboard();
            if (_workspaceTabs is not null) {
                _workspaceTabs.SelectedIndex = 2;
            }
        };
        var usageMenuItem = new ToolStripMenuItem("Show usage");
        usageMenuItem.Click += (_, _) => ShowFlyout();
        var settingsMenuItem = new ToolStripMenuItem("Settings");
        settingsMenuItem.Click += SettingsButton_Click;
        _trayMenu.Items.Add(_waitingMenuItem);
        _trayMenu.Items.Add(usageMenuItem);
        _trayMenu.Items.Add(_showMenuItem);
        _trayMenu.Items.Add(settingsMenuItem);
        _trayMenu.Items.Add(_refreshMenuItem);
        _trayMenu.Items.Add(new ToolStripSeparator());
        _trayMenu.Items.Add(_doNotDisturbMenuItem);
        _privacyMenuItem = new ToolStripMenuItem("Hide sensitive info") { Checked = _settings.HideSensitiveInfo };
        _privacyMenuItem.Click += (_, _) => TrySaveSettings(_settings with { HideSensitiveInfo = !_settings.HideSensitiveInfo });
        _trayMenu.Items.Add(_privacyMenuItem);
        _trayMenu.Items.Add(new ToolStripSeparator());
        _trayMenu.Items.Add(quitMenuItem);

        _trayIcon = new NotifyIcon {
            BalloonTipTitle = "Toki",
            ContextMenuStrip = _trayMenu,
            Icon = _brandIcon,
            Text = "Toki - Windows Preview",
            Visible = true
        };
        _trayIcon.BalloonTipClicked += (_, _) => ShowFlyout();
        _trayIcon.MouseClick += (_, e) => {
            if (e.Button == MouseButtons.Left && !_exitRequested) {
                if (_openSettings is not null) {
                    _openSettings.Activate();
                } else {
                    _flyout.ToggleFromTray(Cursor.Position);
                }
            }
        };

        _refreshTimer = new System.Windows.Forms.Timer {
            Interval = (int)RefreshInterval.TotalMilliseconds
        };
        _refreshTimer.Tick += async (_, _) => await RefreshUsageAsync();

        VisibleChanged += (_, _) => UpdateShowMenuText();
        Resize += (_, _) => UpdateShowMenuText();
        KeyDown += MainForm_KeyDown;
        _cardsPanel.SizeChanged += (_, _) => {
            if (_latestSnapshots.Count > 0 && _cardsPanel.ColumnCount != CardColumns()) {
                RenderSnapshots(_latestSnapshots);
            }
        };
    }

    protected override void OnLoad(EventArgs e) {
        base.OnLoad(e);
        var area = Screen.FromControl(this).WorkingArea;
        var ideal = SizeFromClientSize(new Size(LogicalToDeviceUnits(1040), LogicalToDeviceUnits(740)));
        MinimumSize = new Size(Math.Min(Width, Math.Min(LogicalToDeviceUnits(680), area.Width)),
            Math.Min(Height, Math.Min(LogicalToDeviceUnits(440), area.Height)));
        Size = new Size(Math.Min(ideal.Width, area.Width), Math.Min(ideal.Height, area.Height));
        Location = new Point(Math.Clamp(Left, area.Left, area.Right - Width),
            Math.Clamp(Top, area.Top, area.Bottom - Height));
    }

    protected override void OnHandleCreated(EventArgs e) {
        base.OnHandleCreated(e);
        WindowTheme.Apply(Handle);
    }

    internal void Start() {
        _ = Handle;
        BeginInvoke((Action)StartInTray);
    }

    private void StartInTray() {
        if (!_background) {
            ShowFlyout();
        }
        if (_smokeTest) {
            StartSmokeTest();
            return;
        }
        _showRegistration = ThreadPool.RegisterWaitForSingleObject(_showSignal, (_, _) => {
            try {
                if (!IsDisposed && IsHandleCreated) {
                    BeginInvoke((Action)(() => ShowFlyout()));
                }
            } catch (InvalidOperationException) {
            }
        }, null, Timeout.Infinite, false);

        if (_settingsLoadFailed) {
            MessageBox.Show(_flyout,
                "Toki could not read its settings. Default settings are in use, and the existing file was not changed.",
                "Toki Settings", MessageBoxButtons.OK, MessageBoxIcon.Warning);
        }
        _workspaceTimer.Start();
        _ = ScanSessionsAsync();
        _refreshTimer.Start();
        StartAttention();
        SystemEvents.PowerModeChanged += OnPowerModeChanged;
        _ = RefreshUsageAsync();
    }

    private void OnPowerModeChanged(object? sender, PowerModeChangedEventArgs e) {
        if (e.Mode != PowerModes.Resume) {
            return;
        }
        // A sleeping PC does not fire the refresh timer, so catch up as soon as it wakes.
        try {
            if (!IsDisposed && IsHandleCreated && !_exitRequested) {
                BeginInvoke((Action)(() => {
                    _ = RefreshUsageAsync();
                    _ = ScanAttentionAsync();
                }));
            }
        } catch (InvalidOperationException) {
        }
    }

    private void ShowFlyout() {
        if (_exitRequested || IsDisposed) {
            return;
        }
        if (_openSettings is not null) {
            _openSettings.Activate();
            return;
        }
        UpdateFlyout();
        _flyout.ShowAt(null);
    }

    private void UpdateFlyout() {
        var status = _statusLabel.Text;
        if (!_refreshing && _latestSnapshots.Any(snapshot => snapshot.Setup == ProviderSetup.None)) {
            status += $" Checked {_latestSnapshots.Max(snapshot => snapshot.CheckedAt).ToLocalTime():t}.";
        }
        _flyout.SetUsage(_latestSnapshots.Select(DisplaySnapshot).ToArray(), status, _refreshing);
    }

    protected override void OnFormClosing(FormClosingEventArgs e) {
        if (_exitRequested && (!_activeRefresh.IsCompleted || !_activeScan.IsCompleted) && e.CloseReason == CloseReason.UserClosing) {
            e.Cancel = true;
            return;
        }
        if (!_exitRequested && e.CloseReason == CloseReason.UserClosing) {
            e.Cancel = true;
            HideDashboard();
            return;
        }

        _lifetime.Cancel();
        base.OnFormClosing(e);
    }

    protected override void Dispose(bool disposing) {
        if (disposing) {
            SystemEvents.PowerModeChanged -= OnPowerModeChanged;
            _showRegistration?.Unregister(null);
            _flyout.Dispose();
            _openSettings?.Dispose();
            _smokeSettings?.Dispose();
            _workspaceTimer.Dispose();
            _attentionTimer.Dispose();
            _remote.Dispose();
            _refreshTimer.Dispose();
            _smokeTimer?.Dispose();
            _trayIcon.Visible = false;
            _trayIcon.Dispose();
            _trayMenu.Dispose();
            _brandImage.Dispose();
            _brandIcon.Dispose();
        }
        base.Dispose(disposing);
    }

    private Task RefreshUsageAsync() {
        if (!_activeRefresh.IsCompleted) {
            return _activeRefresh;
        }
        _activeRefresh = RunRefreshAsync();
        return _activeRefresh;
    }

    private async Task RunRefreshAsync() {
        if (_smokeTest || _exitRequested || IsDisposed || Disposing) {
            return;
        }
        if (!await _refreshGate.WaitAsync(0)) {
            return;
        }

        var settings = _settings;
        try {
            SetRefreshing(true);
            var refreshStarted = DateTimeOffset.UtcNow;
            var snapshots = await Task.Run(
                () => UsageReader.RefreshAsync(settings, _lifetime.Token),
                _lifetime.Token);
            if (!CanApplyRefreshResults() || settings != _settings) {
                return;
            }

            RenderSnapshots(snapshots);
            var newlyExpired = _activity.Observe(snapshots, DateTimeOffset.UtcNow);
            RenderActivity();
            DeliverSignInExpiryNotifications(newlyExpired);
            PublishRemote();
            _statusLabel.ForeColor = Theme.MutedText;
            var needsSetup = snapshots.Count(snapshot => snapshot.Setup != ProviderSetup.None);
            var failures = snapshots.Count(snapshot => snapshot.Error is not null && snapshot.Setup == ProviderSetup.None);
            _statusLabel.Text = snapshots.Count switch {
                0 => "No provider usage is available.",
                _ when needsSetup == snapshots.Count => "Connect a provider to see your usage.",
                _ when failures > 0 => "Some provider usage is unavailable.",
                _ when needsSetup > 0 => "One provider still needs setup.",
                _ => "Usage is current."
            };
            _lastCheckedLabel.Text = $"Last checked: {DateTimeOffset.Now:g}";
            UpdateTrayTooltip(snapshots);
            DeliverLowQuotaNotifications(snapshots, refreshStarted);
        } catch (OperationCanceledException) when (_exitRequested || _lifetime.IsCancellationRequested) {
        } catch (Exception) {
            if (!CanApplyRefreshResults() || settings != _settings) {
                return;
            }

            ClearCards();
            AddFullWidthMessage("Usage refresh failed. No previous quota values are shown.", Theme.Error);
            _statusLabel.ForeColor = Theme.Error;
            _statusLabel.Text = "Refresh failed. Check provider sign-in and try again.";
            _lastCheckedLabel.Text = $"Refresh failed: {DateTimeOffset.Now:g}";
            _trayIcon.Text = "Toki - Usage unavailable";
            _latestSnapshots = Array.Empty<ProviderSnapshot>();
            PublishRemote();
        } finally {
            if (!IsDisposed && !Disposing) {
                SetRefreshing(false);
            }
            _refreshGate.Release();
            if (settings != _settings && CanApplyRefreshResults()) {
                BeginInvoke((Action)(() => _ = RefreshUsageAsync()));
            }
        }
    }

    private bool CanApplyRefreshResults() {
        return !_exitRequested && !_lifetime.IsCancellationRequested && !IsDisposed && !Disposing;
    }

    private void SetRefreshing(bool refreshing) {
        _refreshing = refreshing;
        _refreshButton.Enabled = !refreshing;
        _refreshMenuItem.Enabled = !refreshing;
        _refreshButton.Text = refreshing ? "Refreshing..." : "Refresh";
        if (refreshing) {
            _statusLabel.ForeColor = Theme.MutedText;
            _statusLabel.Text = "Refreshing provider usage...";
        }
        UpdateFlyout();
    }

    private int CardColumns() => _cardsPanel.ClientSize.Width < LogicalToDeviceUnits(680) ? 1 : 2;

    private void RenderSnapshots(IReadOnlyList<ProviderSnapshot> snapshots) {
        _latestSnapshots = snapshots;
        _cardsPanel.SuspendLayout();
        ClearCards();
        var columns = CardColumns();
        _cardsPanel.ColumnCount = columns;
        _cardsPanel.ColumnStyles.Clear();
        for (var column = 0; column < columns; column++) {
            _cardsPanel.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100f / columns));
        }
        if (snapshots.Count == 0) {
            AddFullWidthMessage("No provider usage is available. Check your sign-in and Settings.", Theme.MutedText);
            _cardsPanel.ResumeLayout();
            return;
        }

        _cardsPanel.RowCount = (snapshots.Count + columns - 1) / columns;
        for (var row = 0; row < _cardsPanel.RowCount; row++) {
            _cardsPanel.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        }
        for (var index = 0; index < snapshots.Count; index++) {
            var card = new ProviderCard(DisplaySnapshot(snapshots[index])) {
                Dock = DockStyle.Fill
            };
            _cardsPanel.Controls.Add(card, index % columns, index / columns);
        }
        _cardsPanel.ResumeLayout();
    }

    private void ClearCards() {
        _cardsPanel.SuspendLayout();
        var controls = _cardsPanel.Controls.Cast<Control>().ToArray();
        foreach (var control in controls) {
            control.Dispose();
        }
        _cardsPanel.Controls.Clear();
        _cardsPanel.RowStyles.Clear();
        _cardsPanel.RowCount = 0;
        _cardsPanel.ResumeLayout();
    }

    private void AddFullWidthMessage(string message, Color color) {
        var label = Theme.CreateLabel(message, 11, color);
        label.Dock = DockStyle.Top;
        label.Margin = new Padding(8);
        label.TextAlign = ContentAlignment.MiddleCenter;
        _cardsPanel.RowCount = 1;
        _cardsPanel.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        _cardsPanel.Controls.Add(label, 0, 0);
        _cardsPanel.SetColumnSpan(label, _cardsPanel.ColumnCount);
    }

    private void UpdateTrayTooltip(IReadOnlyList<ProviderSnapshot> snapshots) {
        if (snapshots.Count == 0) {
            _trayIcon.Text = "Toki - No provider usage";
            return;
        }

        var summaries = new List<string>();
        foreach (var snapshot in snapshots) {
            if (!string.IsNullOrWhiteSpace(snapshot.Error)) {
                summaries.Add($"{snapshot.Name}: error");
                continue;
            }

            var validWindows = snapshot.Windows
                .Where(window => double.IsFinite(window.UsedPercent))
                .OrderBy(window => window.RemainingPercent)
                .ToArray();
            summaries.Add(validWindows.Length == 0
                ? $"{snapshot.Name}: no data"
                : $"{snapshot.Name} {validWindows[0].Label} {validWindows[0].RemainingPercent:0.#}%");
        }

        var text = $"Toki - {string.Join(" | ", summaries)}";
        _trayIcon.Text = text.Length <= 127 ? text : $"{text[..124]}...";
    }

    private void DeliverSignInExpiryNotifications(IReadOnlyList<ProviderSnapshot> expired) {
        if (expired.Count == 0) {
            return;
        }
        var now = DateTimeOffset.UtcNow;
        var suppression = _settings.DoNotDisturb ? " (DND)" : _settings.NotificationsEnabled ? "" : " (notifications disabled)";
        const string detail = "Quota checks for this account are paused. Open Claude Code or try /status, then refresh Toki.";
        foreach (var _ in expired) {
            _activity.Record("Provider", "Claude Code sign-in expired. " + detail + suppression, now);
            if (_settings.NotificationsEnabled && !_settings.DoNotDisturb) {
                _trayIcon.ShowBalloonTip(8000, "Claude Code sign-in expired", detail, ToolTipIcon.Warning);
            }
        }
        RenderActivity();
    }

    private void DeliverLowQuotaNotifications(IReadOnlyList<ProviderSnapshot> snapshots, DateTimeOffset refreshStarted) {
        var now = DateTimeOffset.UtcNow;
        var messages = new List<string>();
        var notificationKeys = new List<string>();
        foreach (var snapshot in snapshots) {
            if (!string.IsNullOrWhiteSpace(snapshot.Error)
                || snapshot.CheckedAt < refreshStarted.AddSeconds(-5)
                || snapshot.CheckedAt > now.AddMinutes(1)
                || now - snapshot.CheckedAt > TimeSpan.FromMinutes(2)) {
                continue;
            }

            foreach (var window in snapshot.Windows) {
                if (!double.IsFinite(window.UsedPercent)) {
                    continue;
                }

                var remaining = window.RemainingPercent;
                if (remaining > 20) {
                    continue;
                }

                var key = $"{snapshot.Id}:{window.Label}";
                if (_notificationHistory.TryGetValue(key, out var lastSent)
                    && now - lastSent < NotificationCooldown) {
                    continue;
                }

                notificationKeys.Add(key);
                messages.Add($"{snapshot.Name} {window.Label}: {remaining:0.#}% left");
            }
        }

        if (messages.Count == 0) {
            return;
        }

        var text = string.Join("; ", messages);
        if (text.Length > 240) {
            text = $"{text[..237]}...";
        }
        var suppression = "";
        if (_settings.DoNotDisturb) {
            suppression = " (DND)";
        } else if (!_settings.NotificationsEnabled) {
            suppression = " (notifications disabled)";
        }
        _activity.Record("Quota", text + suppression, now);
        RenderActivity();
        if (_settings.NotificationsEnabled && !_settings.DoNotDisturb) {
            _trayIcon.ShowBalloonTip(8000, "Toki quota low", text, ToolTipIcon.Warning);
        }
        foreach (var key in notificationKeys) {
            _notificationHistory[key] = now;
        }
    }

    private async void SettingsButton_Click(object? sender, EventArgs e) {
        if (_exitRequested) {
            return;
        }
        if (_openSettings is not null) {
            _openSettings.Activate();
            return;
        }
        _flyout.Hide();
        bool? startupRegistered = null;
        try { startupRegistered = LaunchAtLogin.IsRegistered(); } catch (Exception) { }
        using var dialog = new SettingsDialog(_settings, startupRegistered);
        if (!Visible) {
            dialog.StartPosition = FormStartPosition.CenterScreen;
        }
        _openSettings = dialog;
        DialogResult result;
        try {
            result = dialog.ShowDialog(this);
        } finally {
            _openSettings = null;
        }
        if (_exitRequested || result != DialogResult.OK || dialog.Settings is not { } settings || !TrySaveSettings(settings)) {
            return;
        }
        if (dialog.LaunchAtLoginEnabled is { } enabled) {
            try {
                LaunchAtLogin.SetEnabled(enabled);
            } catch (Exception) {
                MessageBox.Show(this, "Preferences were saved, but the startup registration could not be changed. Keep Toki in a permanent folder with a short path, and check Windows Startup apps and your account permissions.", "Launch at sign-in", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            }
        }
        if (!Visible) {
            ShowFlyout();
        }
        await RefreshUsageAsync();
    }

    private void DoNotDisturbMenuItem_Click(object? sender, EventArgs e) {
        var settings = _settings with { DoNotDisturb = !_settings.DoNotDisturb };
        TrySaveSettings(settings);
    }

    private bool TrySaveSettings(AppSettings settings) {
        if (_settingsLoadFailed) {
            var result = MessageBox.Show(
                this,
                "The existing settings file could not be read. Replace it with these settings?",
                "Toki Settings",
                MessageBoxButtons.YesNo,
                MessageBoxIcon.Warning);
            if (result != DialogResult.Yes) {
                return false;
            }
        }

        try {
            SettingsStore.Save(settings);
        } catch (Exception) {
            MessageBox.Show(
                this,
                "Toki could not save settings. Your previous settings were kept where possible. Check file permissions and available disk space.",
                "Toki Settings",
                MessageBoxButtons.OK,
                MessageBoxIcon.Error);
            return false;
        }

        if (_settings.ClaudeConfigDirectory != settings.ClaudeConfigDirectory || _settings.CodexHome != settings.CodexHome) {
            _remote.Stop();
            _sessions = [];
            _sessionList.Items.Clear();
            RenderRemote();
        }
        _settings = settings;
        _flyout.SetDecoration(FestiveLogo.Visible(settings.FestiveLogo, DateTimeOffset.Now));
        _ = ScanSessionsAsync();
        _settingsLoadFailed = false;
        _doNotDisturbMenuItem.Checked = settings.DoNotDisturb;
        ApplyPrivacy();
        return true;
    }

    private ProviderSnapshot DisplaySnapshot(ProviderSnapshot snapshot) => PrivacyDisplay.Snapshot(snapshot, _settings.HideSensitiveInfo);

    private void ApplyPrivacy() {
        _privacyMenuItem.Checked = _settings.HideSensitiveInfo;
        if (_settings.HideSensitiveInfo) {
            _sessionSearch.Clear();
        }
        _sessionSearch.Enabled = !_settings.HideSensitiveInfo;
        RenderSnapshots(_latestSnapshots);
        UpdateFlyout();
        RenderSessionList();
        RenderActivity();
        RenderRemote();
    }

    protected override bool ProcessCmdKey(ref Message msg, Keys keyData) => _workspaceTabs?.Navigate(keyData) == true || base.ProcessCmdKey(ref msg, keyData);

    private void MainForm_KeyDown(object? sender, KeyEventArgs e) {
        if (e.KeyCode == Keys.F5) {
            e.Handled = true;
            _ = RefreshUsageAsync();
        } else if (e.Control && e.KeyCode == Keys.Oemcomma) {
            e.Handled = true;
            SettingsButton_Click(this, EventArgs.Empty);
        }
    }

    private void ToggleDashboard() {
        if (Visible && WindowState != FormWindowState.Minimized) {
            HideDashboard();
        } else {
            ShowDashboard();
        }
    }

    private void ShowDashboard() {
        if (IsDisposed || Disposing || _exitRequested) {
            return;
        }

        _flyout.Hide();
        Show();
        if (WindowState == FormWindowState.Minimized) {
            WindowState = FormWindowState.Normal;
        }
        Activate();
        UpdateShowMenuText();
        if (_workspaceTabs?.SelectedIndex == 2) {
            _ = ScanSessionsAsync();
        }
    }

    private void HideDashboard() {
        Hide();
        UpdateShowMenuText();
    }

    private void UpdateShowMenuText() {
        _showMenuItem.Text = Visible && WindowState != FormWindowState.Minimized ? "Hide dashboard" : "Show dashboard";
    }

    private async void ExitApplication() {
        if (_exitRequested) {
            return;
        }

        _exitRequested = true;
        Enabled = false;
        _workspaceTimer.Stop();
        _attentionTimer.Stop();
        _remote.Stop();
        _refreshTimer.Stop();
        _smokeTimer?.Stop();
        _lifetime.Cancel();
        _trayIcon.Visible = false;
        _flyout.Hide();
        _openSettings?.Close();
        await _activeRefresh;
        await _activeScan;
        Close();
    }
}
