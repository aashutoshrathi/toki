using Toki.Core;
using Toki.Core.Codex;

namespace Toki.Windows;

internal sealed class SettingsDialog : Form {
    private readonly TextBox _claudeDirectoryTextBox = new();
    private readonly TextBox _codexHomeTextBox = new();
    private readonly TextBox _codexExecutableTextBox = new();
    private readonly CheckBox _notificationsCheckBox = new ModernToggle();
    private readonly CheckBox _doNotDisturbCheckBox = new ModernToggle();
    private readonly Label _errorLabel = new();
    private readonly CheckBox _privacyCheckBox = new ModernToggle();
    private readonly CheckBox _startupCheckBox = new ModernToggle();
    private readonly CheckBox _festiveCheckBox = new ModernToggle();
    private readonly bool? _startupRegistered;
    private readonly Button _saveButton;
    private readonly Button _cancelButton;

    internal SettingsDialog(AppSettings settings, bool? startupRegistered) {
        _startupRegistered = startupRegistered;
        AutoScaleMode = AutoScaleMode.Dpi;
        AutoScaleDimensions = new SizeF(96, 96);
        DoubleBuffered = true;
        BackColor = Theme.Background;
        ClientSize = new Size(640, 560);
        Font = new Font("Segoe UI", 9, FontStyle.Regular, GraphicsUnit.Point);
        ForeColor = Theme.Text;
        FormBorderStyle = FormBorderStyle.FixedDialog;
        KeyPreview = true;
        MaximizeBox = false;
        MinimizeBox = false;
        Name = "TokiSettingsDialog";
        ShowInTaskbar = false;
        StartPosition = FormStartPosition.CenterParent;
        Text = "Toki Settings";

        var root = new BufferedTable {
            ColumnCount = 1,
            Dock = DockStyle.Fill,
            Padding = new Padding(18),
            RowCount = 3
        };
        root.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        root.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        root.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        root.RowStyles.Add(new RowStyle(SizeType.AutoSize));

        var viewport = new Panel { AutoScroll = true, Dock = DockStyle.Fill, Margin = Padding.Empty };
        var content = new BufferedTable {
            AutoSize = true,
            AutoSizeMode = AutoSizeMode.GrowAndShrink,
            ColumnCount = 1,
            Dock = DockStyle.Top,
            RowCount = 6
        };
        content.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        for (var row = 0; row < content.RowCount; row++) {
            content.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        }
        var heading = Theme.CreateLabel("Provider paths", 13, Theme.Text, true);
        heading.Margin = new Padding(3, 0, 3, 4);
        content.Controls.Add(heading, 0, 0);
        var hint = Theme.CreateLabel("Leave paths blank for automatic discovery. Codex uses a CLI for usage and a separate data folder for sign-in and history.", 9, Theme.MutedText);
        hint.Margin = new Padding(3, 0, 3, 10);
        content.Controls.Add(hint, 0, 1);

        var fields = new BufferedTable {
            AutoSize = true,
            AutoSizeMode = AutoSizeMode.GrowAndShrink,
            ColumnCount = 3,
            Dock = DockStyle.Top,
            Margin = new Padding(0, 0, 4, 12),
            RowCount = 3
        };
        fields.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        fields.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        fields.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        for (var row = 0; row < 3; row++) {
            fields.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        }

        ConfigureTextBox(_claudeDirectoryTextBox, "ClaudeDirectoryTextBox", settings.ClaudeConfigDirectory);
        ConfigureTextBox(_codexHomeTextBox, "CodexHomeTextBox", settings.CodexHome);
        ConfigureTextBox(_codexExecutableTextBox, "CodexExecutableTextBox", settings.CodexExecutable);

        AddDirectoryRow(fields, 0, "&Claude directory", _claudeDirectoryTextBox, "ClaudeConfigDirectory");
        _codexHomeTextBox.PlaceholderText = "%USERPROFILE%\\.codex";
        _codexExecutableTextBox.PlaceholderText = "CLI file or installation folder";
        AddDirectoryRow(fields, 1, "Codex &data folder", _codexHomeTextBox, "CodexHome");
        AddExecutableRow(fields, 2, "Codex &CLI location", _codexExecutableTextBox);
        content.Controls.Add(fields, 0, 2);

        var options = new FlowLayoutPanel {
            AutoSize = true,
            AutoSizeMode = AutoSizeMode.GrowAndShrink,
            Dock = DockStyle.Top,
            FlowDirection = FlowDirection.TopDown,
            WrapContents = false
        };
        _notificationsCheckBox.AutoSize = true;
        _notificationsCheckBox.Checked = settings.NotificationsEnabled;
        _notificationsCheckBox.ForeColor = Theme.Text;
        _notificationsCheckBox.Margin = new Padding(0, 0, 0, 4);
        _notificationsCheckBox.Name = "NotificationsCheckBox";
        _notificationsCheckBox.Text = "Show &low-quota notifications";
        _doNotDisturbCheckBox.AutoSize = true;
        _doNotDisturbCheckBox.Checked = settings.DoNotDisturb;
        _doNotDisturbCheckBox.ForeColor = Theme.Text;
        _doNotDisturbCheckBox.Margin = new Padding(0, 0, 0, 4);
        _doNotDisturbCheckBox.Name = "DoNotDisturbCheckBox";
        _doNotDisturbCheckBox.Text = "&Do not disturb";
        options.Controls.Add(_notificationsCheckBox);
        options.Controls.Add(_doNotDisturbCheckBox);
        _privacyCheckBox.AutoSize = true;
        _privacyCheckBox.Text = "Hide sensitive info on this PC";
        _privacyCheckBox.Name = "PrivacyCheckBox";
        _privacyCheckBox.Checked = settings.HideSensitiveInfo;
        _privacyCheckBox.CheckedChanged += (_, _) => MaskPaths();
        options.Controls.Add(_privacyCheckBox);
        _startupCheckBox.AutoSize = true;
        _startupCheckBox.Text = "Launch at Windows sign-in (tray only)";
        _startupCheckBox.Name = "StartupCheckBox";
        _startupCheckBox.Checked = startupRegistered == true;
        _startupCheckBox.Enabled = startupRegistered is not null;
        options.Controls.Add(_startupCheckBox);
        var startupNote = Theme.CreateLabel(startupRegistered is null
            ? "Startup registration could not be read. Check Windows Startup apps."
            : "Windows Startup apps can override this registration.", 9, Theme.MutedText);
        options.Controls.Add(startupNote);
        MaskPaths();
        content.Controls.Add(options, 0, 3);
        var cosmeticsHeading = Theme.CreateLabel("Cosmetics", 13, Theme.Text, true);
        cosmeticsHeading.Margin = new Padding(3, 12, 3, 4);
        content.Controls.Add(cosmeticsHeading, 0, 4);
        _festiveCheckBox.AutoSize = true;
        _festiveCheckBox.Text = "Add festive decor to logo";
        _festiveCheckBox.Name = "FestiveLogoCheckBox";
        _festiveCheckBox.Checked = settings.FestiveLogo;
        _festiveCheckBox.ForeColor = Theme.Text;
        _festiveCheckBox.Margin = new Padding(0, 0, 0, 4);
        content.Controls.Add(_festiveCheckBox, 0, 5);
        viewport.Controls.Add(content);
        root.Controls.Add(viewport, 0, 0);

        _errorLabel.AutoSize = true;
        _errorLabel.Anchor = AnchorStyles.Left;
        _errorLabel.Visible = false;
        _errorLabel.ForeColor = Theme.Error;
        _errorLabel.Name = "SettingsErrorLabel";
        _errorLabel.TextAlign = ContentAlignment.MiddleLeft;
        root.Controls.Add(_errorLabel, 0, 1);
        root.SizeChanged += (_, _) => {
            var width = Math.Max(1, root.DisplayRectangle.Width - _errorLabel.Margin.Horizontal);
            _errorLabel.MaximumSize = new Size(width, 0);
            hint.MaximumSize = new Size(Math.Max(1, width - LogicalToDeviceUnits(20)), 0);
            startupNote.MaximumSize = hint.MaximumSize;
        };

        var buttons = new FlowLayoutPanel {
            AutoSize = true,
            AutoSizeMode = AutoSizeMode.GrowAndShrink,
            Dock = DockStyle.Fill,
            FlowDirection = FlowDirection.RightToLeft,
            Margin = new Padding(0, 10, 0, 0),
            WrapContents = false
        };
        _saveButton = Theme.CreateButton("Save", true);
        _saveButton.Name = "SaveSettingsButton";
        _saveButton.Click += SaveButton_Click;
        _cancelButton = Theme.CreateButton("Cancel");
        _cancelButton.DialogResult = DialogResult.Cancel;
        foreach (var button in new[] { _saveButton, _cancelButton }) {
            button.AutoSizeMode = AutoSizeMode.GrowAndShrink;
            button.MinimumSize = Size.Empty;
        }
        _cancelButton.Name = "CancelSettingsButton";
        buttons.Controls.Add(_saveButton);
        buttons.Controls.Add(_cancelButton);
        root.Controls.Add(buttons, 0, 2);

        Controls.Add(root);
        AcceptButton = _saveButton;
        CancelButton = _cancelButton;
    }

    protected override void OnLoad(EventArgs e) {
        base.OnLoad(e);
        var area = Screen.FromControl(this).WorkingArea;
        var ideal = SizeFromClientSize(new Size(LogicalToDeviceUnits(640), LogicalToDeviceUnits(560)));
        var inset = LogicalToDeviceUnits(12);
        Size = new Size(Math.Min(ideal.Width, area.Width - inset), Math.Min(ideal.Height, area.Height - inset));
        Location = new Point(Math.Clamp(Left, area.Left, area.Right - Width),
            Math.Clamp(Top, area.Top, area.Bottom - Height));
    }

    protected override void OnHandleCreated(EventArgs e) {
        base.OnHandleCreated(e);
        WindowTheme.Apply(Handle);
    }

    internal AppSettings? Settings { get; private set; }
    internal bool? LaunchAtLoginEnabled {
        get {
            if (_startupRegistered is null || (_startupRegistered == false && !_startupCheckBox.Checked)) {
                return null;
            }
            return _startupCheckBox.Checked;
        }
    }

    private void MaskPaths() {
        foreach (var box in new[] { _claudeDirectoryTextBox, _codexHomeTextBox, _codexExecutableTextBox }) {
            box.UseSystemPasswordChar = _privacyCheckBox.Checked;
        }
    }

    private static void ConfigureTextBox(TextBox textBox, string name, string? value) {
        textBox.Margin = new Padding(0, 3, 0, 3);
        textBox.BackColor = Theme.Card;
        textBox.BorderStyle = BorderStyle.FixedSingle;
        textBox.Anchor = AnchorStyles.Left | AnchorStyles.Right;
        textBox.ForeColor = Theme.Text;
        textBox.Name = name;
        textBox.Text = value ?? string.Empty;
    }

    private static Label CreateFieldLabel(string text) {
        var label = Theme.CreateLabel(text, 9.5f, Theme.Text);
        label.Anchor = AnchorStyles.Left;
        label.Margin = new Padding(3, 3, 10, 3);
        label.TextAlign = ContentAlignment.MiddleLeft;
        return label;
    }

    private static Button CreateBrowseButton() {
        var button = Theme.CreateButton("Browse…");
        button.Margin = new Padding(8, 2, 0, 2);
        button.MinimumSize = Size.Empty;
        button.AutoSizeMode = AutoSizeMode.GrowAndShrink;
        return button;
    }

    private static void AddDirectoryRow(TableLayoutPanel fields, int row, string label, TextBox textBox, string dialogTitle) {
        var browseButton = CreateBrowseButton();
        browseButton.Click += (_, _) => {
            using var dialog = new FolderBrowserDialog {
                Description = $"Select {dialogTitle}",
                ShowNewFolderButton = false,
                UseDescriptionForTitle = true
            };
            if (Directory.Exists(textBox.Text)) {
                dialog.SelectedPath = textBox.Text;
            }
            if (dialog.ShowDialog() == DialogResult.OK) {
                textBox.Text = dialog.SelectedPath;
            }
        };
        fields.Controls.Add(CreateFieldLabel(label), 0, row);
        fields.Controls.Add(textBox, 1, row);
        fields.Controls.Add(browseButton, 2, row);
    }

    private static void AddExecutableRow(TableLayoutPanel fields, int row, string label, TextBox textBox) {
        var browseButton = CreateBrowseButton();
        browseButton.Click += (_, _) => {
            using var dialog = new OpenFileDialog {
                CheckFileExists = true,
                CheckPathExists = true,
                Filter = "Codex CLI or npm launcher|*.exe;*.js;*.mjs;*.cjs;*.cmd;*.ps1|All files|*.*",
                Title = "Select Codex CLI file"
            };
            if (File.Exists(textBox.Text)) {
                dialog.FileName = textBox.Text;
            }
            if (dialog.ShowDialog() == DialogResult.OK) {
                textBox.Text = dialog.FileName;
            }
        };
        fields.Controls.Add(CreateFieldLabel(label), 0, row);
        fields.Controls.Add(textBox, 1, row);
        fields.Controls.Add(browseButton, 2, row);
    }

    private void SaveButton_Click(object? sender, EventArgs e) {
        var claudeDirectory = NormalizeInput(_claudeDirectoryTextBox.Text);
        var codexHome = NormalizeInput(_codexHomeTextBox.Text);
        var codexExecutable = NormalizeInput(_codexExecutableTextBox.Text);

        if (!TryValidateDirectory(claudeDirectory, "Claude directory", out claudeDirectory, out var error)) {
            ShowValidationError(error, _claudeDirectoryTextBox);
            return;
        }
        if (!TryValidateDirectory(codexHome, "Codex data folder", out codexHome, out error)) {
            ShowValidationError(error, _codexHomeTextBox);
            return;
        }
        if (!TryValidateExecutable(codexExecutable, out codexExecutable, out error)) {
            ShowValidationError(error, _codexExecutableTextBox);
            return;
        }

        Settings = new AppSettings(
            claudeDirectory,
            codexHome,
            codexExecutable,
            _notificationsCheckBox.Checked,
            _doNotDisturbCheckBox.Checked,
            _privacyCheckBox.Checked,
            _festiveCheckBox.Checked);
        DialogResult = DialogResult.OK;
        Close();
    }

    private static string? NormalizeInput(string value) {
        var trimmed = value.Trim();
        if (trimmed.Length >= 2 && trimmed[0] == '"' && trimmed[^1] == '"') {
            trimmed = trimmed[1..^1];
        }
        return trimmed.Length == 0 ? null : Environment.ExpandEnvironmentVariables(trimmed);
    }

    private static bool TryValidateDirectory(string? value, string displayName, out string? normalized, out string error) {
        normalized = value;
        error = string.Empty;
        if (value is null) {
            return true;
        }

        try {
            if (!Path.IsPathFullyQualified(value)) {
                error = $"{displayName} must be an absolute path.";
                return false;
            }
            if (!Directory.Exists(value)) {
                error = $"{displayName} does not exist or is not a directory.";
                return false;
            }
            normalized = Path.GetFullPath(value);
            return true;
        } catch (Exception) {
            error = $"{displayName} is not a valid directory path.";
            normalized = null;
            return false;
        }
    }

    private static bool TryValidateExecutable(string? value, out string? normalized, out string error) {
        normalized = value;
        error = string.Empty;
        if (value is null) {
            return true;
        }

        try {
            CodexBinaryResolver.ResolveExplicit(value, EnvironmentSnapshot.Read(),
                Environment.GetFolderPath(Environment.SpecialFolder.UserProfile));
            normalized = Path.GetFullPath(PathHelpers.ExpandPath(value, Environment.GetFolderPath(Environment.SpecialFolder.UserProfile)));
            return true;
        } catch (ProviderException ex) {
            error = ex.Message;
            return false;
        } catch (Exception ex) when (ex is IOException or ArgumentException or UnauthorizedAccessException or NotSupportedException) {
            error = "Codex CLI location is not a valid Windows path.";
            normalized = null;
            return false;
        }
    }

    private void ShowValidationError(string error, TextBox textBox) {
        _errorLabel.Text = error;
        _errorLabel.Visible = true;
        textBox.Focus();
        textBox.SelectAll();
    }
}
