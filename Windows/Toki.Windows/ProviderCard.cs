using Toki.Core;

namespace Toki.Windows;

internal sealed class ProviderCard : Panel {
    internal ProviderCard(ProviderSnapshot snapshot) {
        AccessibleName = $"{snapshot.Name} usage";
        AutoSize = true;
        AutoSizeMode = AutoSizeMode.GrowAndShrink;
        DoubleBuffered = true;
        BackColor = Theme.Card;
        Margin = new Padding(8);
        Name = $"{snapshot.Id}ProviderCard";
        Padding = new Padding(16);

        var layout = BufferedTable.Content();
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));

        var name = Theme.CreateLabel(snapshot.Name, 15, Theme.Text, true);
        name.Dock = DockStyle.Top;
        layout.AddContentRow(name);
        var detail = Theme.CreateLabel(snapshot.Setup != ProviderSetup.None ? "Setup needed" : snapshot.Detail, 9, Theme.MutedText);
        detail.Dock = DockStyle.Top;
        detail.Margin = new Padding(3, 0, 3, 12);
        detail.UseMnemonic = false;
        layout.AddContentRow(detail);

        if (snapshot.Setup != ProviderSetup.None) {
            var (instructions, guide) = ProviderSetupView.Create(snapshot.Setup);
            instructions.AutoSize = true;
            instructions.Dock = DockStyle.Top;
            layout.AddContentRow(instructions);
            layout.AddContentRow(guide);
        } else {
            if (snapshot.Error is { } error && !string.IsNullOrWhiteSpace(error)) {
                var message = Theme.CreateLabel(error, 10, Theme.Error);
                message.Dock = DockStyle.Top;
                message.UseMnemonic = false;
                layout.AddContentRow(message);
            } else {
                if (snapshot.Windows.Count == 0) {
                    layout.AddContentRow(Theme.CreateLabel("No usage windows were reported.", 10, Theme.MutedText));
                }
                foreach (var window in snapshot.Windows) {
                    var row = double.IsFinite(window.UsedPercent)
                        ? (Control)new QuotaWindowView(window)
                        : Theme.CreateLabel($"{window.Label}: invalid usage data", 10, Theme.Error);
                    layout.AddContentRow(row);
                }
                if (snapshot.ResetCredits is { } credits) {
                    layout.AddContentRow(new ResetCreditsView(snapshot.Id, credits));
                }
            }
            var checkedLabel = Theme.CreateLabel($"Checked {snapshot.CheckedAt.ToLocalTime():g}", 8.5f, Theme.MutedText);
            checkedLabel.Dock = DockStyle.Top;
            checkedLabel.Margin = new Padding(3, 10, 3, 0);
            layout.AddContentRow(checkedLabel);
        }
        Controls.Add(layout);
    }

    protected override void OnPaint(PaintEventArgs e) {
        base.OnPaint(e);
        e.Graphics.Clear(Parent?.BackColor ?? Theme.Background);
        e.Graphics.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
        using var path = Shapes.Rounded(new RectangleF(.5f, .5f, Width - 1, Height - 1), LogicalToDeviceUnits(14));
        using var brush = new SolidBrush(Theme.Card);
        using var pen = new Pen(Theme.Border);
        e.Graphics.FillPath(brush, path);
        e.Graphics.DrawPath(pen, path);
    }
}

internal sealed class QuotaWindowView : Panel {
    internal QuotaWindowView(QuotaWindow window) {
        AutoSize = true;
        AutoSizeMode = AutoSizeMode.GrowAndShrink;
        DoubleBuffered = true;
        BackColor = Theme.Card;
        Dock = DockStyle.Top;
        Margin = new Padding(0, 0, 0, 10);

        var remaining = window.RemainingPercent;
        var label = string.IsNullOrWhiteSpace(window.Label) ? "Usage window" : window.Label;

        var layout = BufferedTable.Content(2);
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        layout.RowCount = 3;
        for (var row = 0; row < layout.RowCount; row++) {
            layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        }

        var windowLabel = Theme.CreateLabel(label, 10, Theme.Text, true);
        windowLabel.Dock = DockStyle.Top;
        layout.Controls.Add(windowLabel, 0, 0);

        var remainingLabel = Theme.CreateLabel($"{remaining:0.#}% remaining", 10, remaining <= 20 ? Theme.Amber : Theme.Sage, true);
        remainingLabel.Anchor = AnchorStyles.Right;
        layout.Controls.Add(remainingLabel, 1, 0);

        var bar = new QuotaBar {
            AccessibleName = $"{label} remaining quota",
            Dock = DockStyle.Top,
            Height = 8,
            Margin = new Padding(3, 3, 3, 3),
            RemainingPercent = remaining
        };
        layout.Controls.Add(bar, 0, 1);
        layout.SetColumnSpan(bar, 2);

        var resetText = window.ResetsAt is { } resetsAt
            ? $"Resets {resetsAt.ToLocalTime():ddd, MMM d, h:mm tt} (local)"
            : "Reset time unavailable";
        var resetLabel = Theme.CreateLabel(resetText, 8.5f, Theme.MutedText);
        resetLabel.Dock = DockStyle.Top;
        layout.Controls.Add(resetLabel, 0, 2);
        layout.SetColumnSpan(resetLabel, 2);
        Controls.Add(layout);
    }
}
