using Toki.Core;

namespace Toki.Windows;

internal sealed partial class MainForm {
    private int _smokeStep;
    private int _remoteSmokeWait;
    private Task? _remoteSmokeCheck;
    private SettingsDialog? _smokeSettings;

    private void StartSmokeTest() {
        Require(!Visible && _flyout.Visible != _background, "Startup visibility must respect --background.");
        VerifyStartupRegistration();
        RenderSnapshots(SmokeSnapshots());
        _statusLabel.Text = "Smoke test fixtures - not live usage.";
        ShowFlyout();
        Require(!Visible, "Startup must not show the full dashboard.");
        _smokeTimer = new System.Windows.Forms.Timer { Interval = 400 };
        _smokeTimer.Tick += (_, _) => RunSmokeStep();
        _smokeTimer.Start();
    }

    private static ProviderSnapshot[] SmokeSnapshots() {
        var now = DateTimeOffset.UtcNow;
        var firstExpiry = new DateTimeOffset(now.Year, now.Month, now.Day, 9, 30, 0, now.Offset).AddDays(2);
        return [
            new ProviderSnapshot("claude-code", "Claude Code", "Offline fixture", new[] {
                new QuotaWindow("5h", 25, now.AddHours(2)),
                new QuotaWindow("7d", 80, now.AddDays(3))
            }, null, now),
            new ProviderSnapshot("codex", "Codex", "Offline fixture", new[] {
                new QuotaWindow("5h", 40, now.AddHours(4)),
                new QuotaWindow("7d", 15, now.AddDays(6))
            }, null, now) {
                ResetCredits = new CodexResetCredits(3, new DateTimeOffset?[] { firstExpiry, null, firstExpiry.AddDays(4) })
            }
        ];
    }

    private void RunSmokeStep() {
        switch (_smokeStep++) {
            case 0:
                Require(_flyout.Visible && !_flyout.ShowInTaskbar, "Compact usage must be visible without a taskbar button.");
                Require(Screen.FromControl(_flyout).WorkingArea.Contains(_flyout.Bounds), "Flyout must fit within the display working area.");
                VerifyFlyoutContent();
                VerifyBrandHeading(_flyout, "FlyoutBrandLogo");
                var previousBars = Descendants(_flyout).OfType<QuotaBar>().ToArray();
                var initial = _latestSnapshots;
                _flyout.SetUsage(initial.Select(snapshot => snapshot with {
                    CheckedAt = snapshot.CheckedAt.AddMinutes(1),
                    Windows = snapshot.Windows.ToArray()
                }).ToArray(), _statusLabel.Text, false);
                Require(previousBars.SequenceEqual(Descendants(_flyout).OfType<QuotaBar>()), "Unchanged tray data should preserve controls.");
                _flyout.SetDecoration(LogoDecoration.Both);
                _flyout.Refresh();
                SaveSmokeImage(_flyout, "TOKI_SMOKE_FLYOUT_SCREENSHOT");
                _flyout.SetDecoration(FestiveLogo.Visible(_settings.FestiveLogo, DateTimeOffset.Now));
                ShowDashboard();
                break;
            case 1:
                Require(Visible && !_flyout.Visible, "Dashboard action must switch to the full dashboard.");
                WindowTheme.VerifySupportedAttributes(Handle);
                var navigation = Descendants(_workspaceTabs!).OfType<Button>().Where(b => b.Name.StartsWith("WorkspaceNavigation")).ToArray();
                Require(navigation.Length == 4, "All four workspace destinations must be present.");
                for (var index = 0; index < navigation.Length; index++) {
                    navigation[index].PerformClick();
                    Require(_workspaceTabs!.SelectedIndex == index, "Sidebar navigation must select its page.");
                    VerifyReadable(navigation[index], "Dashboard navigation");
                    VerifyWorkspaceText();
                }
                navigation[0].PerformClick();
                Require(_workspaceTabs!.Navigate(Keys.Control | Keys.Tab) && _workspaceTabs.SelectedIndex == 1, "Ctrl+Tab must advance the workspace.");
                Require(_workspaceTabs.Navigate(Keys.Control | Keys.Shift | Keys.Tab) && _workspaceTabs.SelectedIndex == 0, "Ctrl+Shift+Tab must return to the previous workspace.");
                var previousSize = Size;
                Size = new Size(LogicalToDeviceUnits(780), LogicalToDeviceUnits(640));
                PerformLayout();
                Require(_cardsPanel.ColumnCount == 1, "Narrow windows must stack provider cards.");
                Size = previousSize;
                PerformLayout();
                Require(_cardsPanel.ColumnCount == 2, "Wide windows must show providers side by side.");
                VerifyResetCredits();
                VerifyBrandHeading(this, "TokiBrandLogo");
                VerifyEnlargedDashboardText();
                SaveSmokeImage(this, "TOKI_SMOKE_SCREENSHOT");
                Close();
                Require(!IsDisposed && !Visible, "Dashboard X must hide to tray rather than exit.");
                _smokeSettings = new SettingsDialog(new AppSettings(), false);
                _smokeSettings.Show();
                break;
            case 2:
                WindowTheme.VerifySupportedAttributes(_smokeSettings!.Handle);
                foreach (var control in Descendants(_smokeSettings).Where(c => (c is Label or CheckBox or Button) && c.Visible)) {
                    VerifyReadable(control, "Settings");
                }
                SaveSmokeImage(_smokeSettings, "TOKI_SMOKE_SETTINGS_SCREENSHOT");
                _smokeSettings.Close();
                _smokeSettings.Dispose();
                _smokeSettings = null;
                RenderSnapshots(new[] {
                    new ProviderSnapshot("codex", "Codex", "private@example.test", Array.Empty<QuotaWindow>(), "Test connection error - no quota available.", DateTimeOffset.UtcNow)
                });
                ShowFlyout();
                break;
            case 3:
                Require(_flyout.Visible && !Visible, "Reopening usage must keep the dashboard hidden.");
                VerifyFreshInstall();
                Show();
                Activate();
                break;
            case 4:
                Require(!_flyout.Visible, "Clicking away must dismiss the usage panel.");
                _workspaceTabs!.SelectedIndex = 1;
                _activity.Start(_latestSnapshots, DateTimeOffset.UtcNow);
                RenderActivity();
                break;
            case 5:
                Require(_sessionSummary.Visible && _eventList.Items.Count > 0, "Session tracking and Events must be visible.");
                SaveSmokeImage(this, "TOKI_SMOKE_ACTIVITY_SCREENSHOT");
                VerifyDesktopFeatures();
                _workspaceTabs!.SelectedIndex = 2;
                break;
            case 6:
                SaveSmokeImage(this, "TOKI_SMOKE_PRIVACY_SCREENSHOT");
                _settings = _settings with { HideSensitiveInfo = false };
                ApplyPrivacy();
                _workspaceTabs!.SelectedIndex = 3;
                break;
            case 7:
                Require(!_remote.Running && !_shareTranscripts.Checked && _remoteToggle.Visible, "Remote sharing must start off with transcript sharing disabled.");
                SaveSmokeImage(this, "TOKI_SMOKE_REMOTE_SCREENSHOT");
                _remote.Start("loopback");
                break;
            case 8:
                Require(++_remoteSmokeWait < 50, "Packaged companion must become ready within 20 seconds.");
                if (_remote.Token is null || _remote.PairingCode is null) {
                    _smokeStep--;
                    break;
                }
                _remoteSmokeCheck = VerifyRemoteSmokeAsync();
                break;
            case 9:
                Require(++_remoteSmokeWait < 75, "Packaged companion protocol test must complete.");
                if (!_remoteSmokeCheck!.IsCompleted) {
                    _smokeStep--;
                    break;
                }
                _remoteSmokeCheck.GetAwaiter().GetResult();
                _remote.Stop();
                Require(!_remote.Running, "Stop sharing must stop the companion.");
                HideDashboard();
                _smokeTimer!.Stop();
                ExitApplication();
                break;
        }
    }

    private void VerifyDesktopFeatures() {
        _sessions = [
            new LocalSession(1, "claude", "Private launch plan", "fixture1.jsonl", @"C:\private-project", DateTimeOffset.UtcNow),
            new LocalSession(2, "codex", "Fix the parser", "fixture2.jsonl", @"C:\project-two", DateTimeOffset.UtcNow)
        ];
        RenderSessionList();
        _sessionSearch.Text = "PARSER";
        Require(_sessionList.Items.Count == 1 && _sessionList.Items[0].Text == "Codex", "Search must filter conversations case-insensitively.");
        _sessionProvider.SelectedIndex = 1;
        Require(_sessionList.Items.Count == 0, "Provider and query filters must combine.");
        _sessionProvider.SelectedIndex = 0;
        _settings = _settings with { HideSensitiveInfo = true };
        ApplyPrivacy();
        Require(_sessionSearch.Text == "" && !_sessionSearch.Enabled, "Privacy must clear and disable title searches.");
        Require(_sessionList.Items.Count == 2 && _sessionList.Items.Cast<ListViewItem>().All(i => i.SubItems[1].Text == "Conversation hidden"), "Privacy must mask every conversation title.");
        Require(!Descendants(this).Concat(Descendants(_flyout)).Any(c => c.Text.Contains("private@example.test")), "Private account details must not reach controls.");
        Require(_latestSnapshots.Single().Detail == "private@example.test", "Privacy must preserve the original provider data.");
        using var settings = new SettingsDialog(new AppSettings(ClaudeConfigDirectory: @"C:\private", HideSensitiveInfo: true), false);
        Require(Descendants(settings).OfType<TextBox>().All(t => t.UseSystemPasswordChar), "Private settings paths must be masked.");

        _waitingAgents = [
            new WaitingAgent("session:claude:1", "claude", "Private launch plan",
                new AgentAttention("permission", "Allow Bash?", "npm test", Array.Empty<AttentionQuestion>()))
        ];
        RenderWaitingAgents();
        Require(_waitingMenuItem.Available && _waitingMenuItem.Text == "1 agent waiting", "A waiting agent must surface in the tray menu.");
        Require(_scanStatus.Text.Contains("1 agent waiting for input", StringComparison.Ordinal), "A waiting agent must surface in Conversations.");
        _settings = _settings with { NotificationsEnabled = false };
        DeliverAttentionNotifications(_waitingAgents);
        Require(_activity.Events.Any(entry => entry.Category == "Waiting" && entry.Detail.Contains("An agent is waiting", StringComparison.Ordinal)),
            "Waiting alerts must mask conversation titles under privacy.");
        Require(!_activity.Events.Any(entry => entry.Detail.Contains("Private launch plan", StringComparison.Ordinal)),
            "Waiting alerts must not leak conversation titles.");
        _waitingAgents = [];
        RenderWaitingAgents();
        Require(!_waitingMenuItem.Available, "The waiting menu item must hide when nothing is waiting.");
    }

    private void VerifyResetCredits() {
        var now = DateTimeOffset.UtcNow;
        var firstExpiry = new DateTimeOffset(now.Year, now.Month, now.Day, 9, 30, 0, now.Offset).AddDays(2);
        RenderSnapshots([
            new ProviderSnapshot("codex", "Codex", "Offline fixture", [new QuotaWindow("5h", 40, now.AddHours(4))], null, now) {
                ResetCredits = new CodexResetCredits(3, new DateTimeOffset?[] { firstExpiry, null, firstExpiry.AddDays(4) })
            },
            new ProviderSnapshot("claude-code", "Claude Code", "Offline fixture", [new QuotaWindow("5h", 25, now.AddHours(2))], null, now)
        ]);
        PerformLayout();
        var codex = Descendants(_cardsPanel).OfType<ProviderCard>().Single(card => card.Name == "codexProviderCard");
        var reset = Descendants(codex).OfType<ResetCreditsView>().Single();
        Require(reset.Visible, "Codex reset credits must be visible on the dashboard.");
        var labels = Descendants(reset).OfType<Label>().ToArray();
        Require(labels.Any(label => label.Text == "Reset credits"), "Reset credits must be labelled.");
        Require(labels.Any(label => label.Text == "3 available"), "The reset credit count must be shown.");
        Require(labels.Any(label => label.Text == $"expires {firstExpiry.ToLocalTime():ddd, MMM d, h:mm tt} (local)"), "A known reset credit expiry must be shown in local time.");
        Require(labels.Any(label => label.Text == "no expiry reported"), "A missing reset credit expiry must be stated.");
        Require(labels.Count(label => label.Text.StartsWith("Credit ", StringComparison.Ordinal)) == 3, "Each reset credit must have its own row.");
        foreach (var label in labels) {
            Require(label.Visible, $"Reset credit text '{label.Text}' must be visible.");
            VerifyReadable(label, "Reset credits", allowScrolling: true);
        }
        var claude = Descendants(_cardsPanel).OfType<ProviderCard>().Single(card => card.Name == "claude-codeProviderCard");
        Require(!Descendants(claude).OfType<ResetCreditsView>().Any(), "Providers without reset credit data must not show the section.");

        RenderSnapshots([
            new ProviderSnapshot("codex", "Codex", "Offline fixture", [new QuotaWindow("5h", 40, now.AddHours(4))], null, now) {
                ResetCredits = new CodexResetCredits(0, [])
            }
        ]);
        PerformLayout();
        var zero = Descendants(_cardsPanel).OfType<ResetCreditsView>().Single();
        var zeroLabels = Descendants(zero).OfType<Label>().ToArray();
        Require(zeroLabels.Any(label => label.Text == "None available"), "Zero reset credits must be stated plainly.");
        Require(!zeroLabels.Any(label => label.Text.StartsWith("Credit ", StringComparison.Ordinal)), "Zero reset credits must not list rows.");

        RenderSnapshots([
            new ProviderSnapshot("codex", "Codex", "Offline fixture", [new QuotaWindow("5h", 40, now.AddHours(4))], "Test connection error - no quota available.", now) {
                ResetCredits = new CodexResetCredits(2, new DateTimeOffset?[] { firstExpiry, null })
            }
        ]);
        PerformLayout();
        Require(!Descendants(_cardsPanel).OfType<ResetCreditsView>().Any(), "A failed provider must not show stale reset credits.");

        var manyExpiries = Enumerable.Range(0, 5000).Select(index => (DateTimeOffset?)firstExpiry.AddMinutes(index)).ToArray();
        RenderSnapshots([
            new ProviderSnapshot("codex", "Codex", "Offline fixture", [new QuotaWindow("5h", 40, now.AddHours(4))], null, now) {
                ResetCredits = new CodexResetCredits(5000, manyExpiries)
            }
        ]);
        PerformLayout();
        var huge = Descendants(_cardsPanel).OfType<ResetCreditsView>().Single();
        var hugeLabels = Descendants(huge).OfType<Label>().ToArray();
        Require(hugeLabels.Count(label => label.Text.StartsWith("Credit ", StringComparison.Ordinal)) == ResetCreditPresentation.MaxListedCredits, "Huge reset credit inventories must list a bounded number of rows.");
        Require(hugeLabels.Any(label => label.Text == $"+ {5000 - ResetCreditPresentation.MaxListedCredits:N0} more credits not listed"), "Huge reset credit inventories must state how many are not listed.");

        RenderSnapshots(SmokeSnapshots());
        PerformLayout();
    }

    private static void VerifyStartupRegistration() {
        var path = @"Software\Toki\Smoke-" + Guid.NewGuid().ToString("N");
        try {
            using var key = Microsoft.Win32.Registry.CurrentUser.CreateSubKey(path);
            key.SetValue("Unrelated", "keep");
            LaunchAtLogin.SetRegistration(key, true, Application.ExecutablePath);
            Require((string?)key.GetValue(LaunchAtLogin.ValueName) == $"\"{Application.ExecutablePath}\" --background", "Startup must quote the executable path and launch quietly.");
            var rejected = false;
            try { LaunchAtLogin.SetRegistration(key, true, "relative.exe"); } catch (InvalidOperationException) { rejected = true; }
            Require(rejected && key.GetValue(LaunchAtLogin.ValueName) is string, "Invalid startup paths must preserve the existing registration.");
            LaunchAtLogin.SetRegistration(key, false, Application.ExecutablePath);
            Require(key.GetValue(LaunchAtLogin.ValueName) is null && (string?)key.GetValue("Unrelated") == "keep", "Removing startup must preserve other entries.");
        } finally {
            Microsoft.Win32.Registry.CurrentUser.DeleteSubKeyTree(path, throwOnMissingSubKey: false);
        }
    }

    private async Task VerifyRemoteSmokeAsync() {
        using var client = new HttpClient { BaseAddress = new Uri("http://127.0.0.1:8765"), Timeout = TimeSpan.FromSeconds(5) };
        client.DefaultRequestHeaders.Add("Origin", "http://127.0.0.1:8765");
        using var body = new StringContent(System.Text.Json.JsonSerializer.Serialize(new { code = _remote.PairingCode }), System.Text.Encoding.UTF8, "application/json");
        using var paired = await client.PostAsync("/api/pair?token=" + _remote.Token, body);
        paired.EnsureSuccessStatusCode();
        using var pairing = System.Text.Json.JsonDocument.Parse(await paired.Content.ReadAsStringAsync());
        client.DefaultRequestHeaders.Authorization = new System.Net.Http.Headers.AuthenticationHeaderValue("Bearer", pairing.RootElement.GetProperty("token").GetString());
        _remote.Publish([new ProviderSnapshot("codex", "Codex", "", [new QuotaWindow("5h", 25, null)], null, DateTimeOffset.UtcNow)], [], false);
        for (var attempt = 0; attempt < 20; attempt++) {
            using var usage = System.Text.Json.JsonDocument.Parse(await client.GetStringAsync("/api/usage"));
            var accounts = usage.RootElement.GetProperty("accounts");
            if (accounts.GetArrayLength() > 0) {
                Require(accounts[0].GetProperty("windows")[0].GetProperty("left").GetDouble() == 75, "C# quota snapshots must use the phone's wire format.");
                using var send = await client.PostAsync("/api/send", new StringContent("{}"));
                Require(send.StatusCode == System.Net.HttpStatusCode.Forbidden, "Packaged companion must reject writes.");
                return;
            }
            await Task.Delay(50);
        }
        throw new InvalidOperationException("C# snapshots did not reach the packaged companion.");
    }

    private static void Require(bool condition, string message) {
        if (!condition) {
            throw new InvalidOperationException(message);
        }
    }

    private void VerifyFreshInstall() {
        var previous = _latestSnapshots;
        var now = DateTimeOffset.UtcNow;
        const string diagnostic = @"Missing C:\Users\Private\.credentials.json";
        RenderSnapshots([
            new ProviderSnapshot("claude-code", "Claude Code", "Unavailable", [], diagnostic, now) { Setup = ProviderSetup.ClaudeCode },
            new ProviderSnapshot("codex", "Codex", "Unavailable", [], diagnostic, now) { Setup = ProviderSetup.CodexInstall }
        ]);
        _flyout.SetUsage(_latestSnapshots, "Connect a provider to see your usage.", false);
        _flyout.PerformLayout();
        var providers = Descendants(_flyout).OfType<FlyoutProviderList>().Single();
        Require(!providers.CanScroll, "Both setup cards must fit on the smoke-test display.");
        Require(Descendants(_flyout).OfType<PictureBox>().Any(logo => logo.Visible && logo.Image is not null),
            "The flyout header must show the Toki logo.");
        var controls = Descendants(_flyout).ToArray();
        Require(controls.OfType<LinkLabel>().Count() == 2, "Both provider setup guides must be available.");
        Require(controls.All(control => !control.Text.Contains(diagnostic, StringComparison.Ordinal)), "Setup must not show credential paths.");
        foreach (var control in controls.Where(c => (c is Label or Button) && c.Visible)) {
            VerifyReadable(control, "Fresh install");
        }
        SaveSmokeImage(_flyout, "TOKI_SMOKE_SETUP_SCREENSHOT");
        var fullHeight = _flyout.Height;
        _flyout.Height -= _flyout.LogicalToDeviceUnits(130);
        Require(providers.CanScroll, "Smaller displays must have a scrollable provider area.");
        var lastCard = providers.Cards[providers.Cards.Count - 1];
        var initialTop = lastCard.Top;
        Require(providers.ScrollPage(1) && lastCard.Top < initialTop, "Page Down must scroll the provider area.");
        for (var page = 0; page < 3 && lastCard.Bottom > lastCard.Parent!.ClientSize.Height; page++) {
            providers.ScrollPage(1);
        }
        Require(lastCard.Bottom <= lastCard.Parent!.ClientSize.Height, "Scrolling down must reveal the last card.");
        _flyout.Height = fullHeight;
        Require(!providers.CanScroll && providers.Cards[0].Top == 0, "Growing the flyout must hide the scrollbar and reset scrolling.");
        RenderSnapshots(previous);
        UpdateFlyout();
    }

    private static void VerifyBrandHeading(Form form, string logoName) {
        var logo = Descendants(form).OfType<PictureBox>().Single(control => control.Name == logoName);
        var title = logo.Parent!.Controls.OfType<Label>().Single(label => label.Text == "Toki");
        VerifyReadable(title, "Brand heading");
        Require(logo.Visible && logo.Image is not null && logo.Width == logo.Height && Math.Abs(logo.Height - title.Height) <= 1,
            "The logo must be square and match the title's rendered height.");
        Require(Math.Abs((logo.Top + logo.Height / 2) - (title.Top + title.Height / 2)) <= 1,
            "The brand mark and title must be vertically aligned.");
    }

    private void VerifyWorkspaceText() {
        foreach (var label in Descendants(_workspaceTabs!).OfType<Label>().Where(label => label.Visible)) {
            VerifyReadable(label, "Dashboard", allowScrolling: true);
        }
    }

    private void VerifyEnlargedDashboardText() {
        var previousSize = Size;
        Size = new Size(LogicalToDeviceUnits(780), previousSize.Height);
        var controls = Descendants(this).Where(control => control.Visible && (control is Label or Button))
            .Select(control => (Control: control, Original: control.Font, Enlarged: new Font(control.Font.FontFamily,
                control.Font.Size * 1.5f, control.Font.Style, control.Font.Unit))).ToArray();
        try {
            foreach (var (control, _, enlarged) in controls) {
                if (!control.IsDisposed) {
                    control.Font = enlarged;
                }
            }
            PerformLayout();
            VerifyBrandHeading(this, "TokiBrandLogo");
            VerifyWorkspaceText();
        } finally {
            foreach (var (control, original, enlarged) in controls) {
                if (!control.IsDisposed) {
                    control.Font = original;
                }
                enlarged.Dispose();
            }
            Size = previousSize;
            PerformLayout();
        }
    }

    private static void VerifyReadable(Control control, string surface, bool allowScrolling = false) {
        Require(control.GetPreferredSize(new Size(control.Width, 0)).Height <= control.Height,
            $"{surface} text '{control.Text}' must fit vertically ({control.Bounds}).");
        if (control is Button or CheckBox || control is Label { AutoSize: true, Dock: not DockStyle.Top }) {
            Require(control.GetPreferredSize(Size.Empty).Width <= control.Width || control.MaximumSize.Width > 0,
                $"{surface} text '{control.Text}' must fit horizontally.");
        }
        for (Control? child = control; child?.Parent is { } parent; child = parent) {
            if (allowScrolling && parent is ScrollableControl { AutoScroll: true }) {
                break;
            }
            Require(parent.ClientRectangle.Contains(child.Bounds),
                $"{surface} control '{control.Text}' must not be clipped: {child.GetType().Name} {child.Bounds} in {parent.GetType().Name} {parent.ClientRectangle}.");
        }
    }

    private void VerifyFlyoutContent() {
        var controls = Descendants(_flyout).ToArray();
        foreach (var text in new[] { "Claude Code", "Codex", "75% left", "20% left", "60% left", "85% left" }) {
            var label = controls.OfType<Label>().Single(control => control.Text == text);
            Require(label.Visible && label.Width >= label.PreferredWidth, $"Flyout label '{text}' must be readable.");
            VerifyReadable(label, "Flyout");
        }
        var bars = controls.OfType<QuotaBar>().ToArray();
        Require(bars.Length == 4 && bars.All(bar => bar.Visible && bar.Width >= _flyout.LogicalToDeviceUnits(200)), "All four fixture quota bars must be visible at usable widths.");
    }

    private static IEnumerable<Control> Descendants(Control root) {
        foreach (Control child in root.Controls) {
            yield return child;
            foreach (var descendant in Descendants(child)) {
                yield return descendant;
            }
        }
    }

    private static void SaveSmokeImage(Form form, string variable) {
        var path = Environment.GetEnvironmentVariable(variable);
        if (!string.IsNullOrWhiteSpace(path)) {
            using var bitmap = new Bitmap(form.Width, form.Height);
            form.DrawToBitmap(bitmap, new Rectangle(Point.Empty, form.Size));
            bitmap.Save(path, System.Drawing.Imaging.ImageFormat.Png);
        }
    }
}
