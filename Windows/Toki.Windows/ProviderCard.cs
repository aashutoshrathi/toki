using Toki.Core;

namespace Toki.Windows;

internal sealed class ProviderCard : UserControl {
    private const int NameHeight = 36;
    private const int DetailHeight = 38;
    private const int FooterHeight = 26;
    private const int CardPadding = 18;
    private const int CardMargin = 8;
    private const int WindowRowHeight = 82;
    private const int EmptyContentHeight = 40;
    private const int MinimumCardHeight = 310;

    internal ProviderCard(ProviderSnapshot snapshot) {
        AutoScaleDimensions = new SizeF(96, 96);
        AutoScaleMode = AutoScaleMode.Dpi;
        AccessibleName = $"{snapshot.Name} usage";
        DoubleBuffered = true;
        BackColor = Theme.Card;
        Height = MinimumCardHeight;
        Margin = new Padding(CardMargin);
        MinimumSize = new Size(300, 280);
        Name = $"{snapshot.Id}ProviderCard";
        Padding = new Padding(CardPadding);

        var layout = new BufferedTable {
            BackColor = Theme.Card,
            ColumnCount = 1,
            Dock = DockStyle.Fill,
            RowCount = 4
        };
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        layout.RowStyles.Add(new RowStyle(SizeType.Absolute, NameHeight));
        layout.RowStyles.Add(new RowStyle(SizeType.Absolute, DetailHeight));
        layout.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        layout.RowStyles.Add(new RowStyle(SizeType.Absolute, FooterHeight));

        var nameLabel = Theme.CreateLabel(snapshot.Name, 15, Theme.Text, true);
        nameLabel.Dock = DockStyle.Fill;
        nameLabel.TextAlign = ContentAlignment.MiddleLeft;
        layout.Controls.Add(nameLabel, 0, 0);

        var detailLabel = Theme.CreateLabel(snapshot.Setup != ProviderSetup.None ? "Setup needed" : snapshot.Detail, 9, Theme.MutedText);
        detailLabel.AutoEllipsis = true;
        detailLabel.AutoSize = false;
        detailLabel.Dock = DockStyle.Fill;
        detailLabel.TextAlign = ContentAlignment.MiddleLeft;
        layout.Controls.Add(detailLabel, 0, 1);

        var content = new Panel {
            Margin = Padding.Empty,
            BackColor = Theme.Card,
            Dock = DockStyle.Fill
        };
        if (snapshot.Setup != ProviderSetup.None) {
            var (instructions, guide) = ProviderSetupView.Create(snapshot.Setup);
            var setup = new BufferedTable { ColumnCount = 1, RowCount = 2, Dock = DockStyle.Fill };
            setup.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            setup.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
            setup.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            setup.Controls.Add(instructions, 0, 0);
            setup.Controls.Add(guide, 0, 1);
            content.Controls.Add(setup);
        } else if (!string.IsNullOrWhiteSpace(snapshot.Error)) {
            content.Controls.Add(new Label {
                AutoSize = false,
                Dock = DockStyle.Fill,
                Font = new Font("Segoe UI", 10, FontStyle.Regular, GraphicsUnit.Point),
                ForeColor = Theme.Error,
                Text = $"Usage unavailable\n\n{snapshot.Error}",
                TextAlign = ContentAlignment.MiddleLeft,
                UseMnemonic = false
            });
        } else {
            content.Controls.Add(CreateContent(snapshot));
        }
        layout.Controls.Add(content, 0, 2);

        var checkedLabel = Theme.CreateLabel(snapshot.Setup == ProviderSetup.None ? $"Checked {snapshot.CheckedAt.ToLocalTime():g}" : "", 8.5f, Theme.MutedText);
        checkedLabel.Dock = DockStyle.Fill;
        checkedLabel.TextAlign = ContentAlignment.MiddleLeft;
        layout.Controls.Add(checkedLabel, 0, 3);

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

    internal static int PreferredRowHeight(ProviderSnapshot snapshot) {
        var cardHeight = NameHeight + DetailHeight + FooterHeight + CardPadding * 2 + ContentHeight(snapshot);
        return Math.Max(MinimumCardHeight, cardHeight) + CardMargin * 2;
    }

    private static int ContentHeight(ProviderSnapshot snapshot) {
        if (!string.IsNullOrWhiteSpace(snapshot.Error)) {
            return EmptyContentHeight;
        }
        var height = snapshot.Windows.Count == 0 ? EmptyContentHeight : snapshot.Windows.Count * WindowRowHeight;
        return snapshot.ResetCredits is { } credits ? height + ResetCreditsView.MeasureHeight(credits) : height;
    }

    private static Control CreateContent(ProviderSnapshot snapshot) {
        var panel = new TableLayoutPanel {
            AutoScroll = true,
            BackColor = Theme.Card,
            ColumnCount = 1,
            Dock = DockStyle.Fill,
            Margin = new Padding(0),
            RowCount = 0
        };
        panel.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));

        if (snapshot.Windows.Count == 0) {
            AddRow(panel, CreateMessage("No usage windows were reported.", Theme.MutedText, 10), EmptyContentHeight);
        } else {
            foreach (var window in snapshot.Windows) {
                AddRow(panel, CreateWindowRow(window), WindowRowHeight);
            }
        }
        if (snapshot.ResetCredits is { } credits) {
            AddRow(panel, new ResetCreditsView(snapshot.Id, credits) { Dock = DockStyle.Top }, ResetCreditsView.MeasureHeight(credits));
        }

        return panel;
    }

    private static Control CreateWindowRow(QuotaWindow window) {
        return double.IsFinite(window.UsedPercent)
            ? new QuotaWindowView(window) { Dock = DockStyle.Top }
            : CreateMessage($"{window.Label}: invalid usage data", Theme.Error);
    }

    private static Label CreateMessage(string text, Color color, float fontSize = 9.5f) {
        return new Label {
            AutoSize = false,
            Dock = DockStyle.Fill,
            Font = new Font("Segoe UI", fontSize, FontStyle.Regular, GraphicsUnit.Point),
            ForeColor = color,
            Text = text,
            TextAlign = ContentAlignment.MiddleLeft
        };
    }

    private static void AddRow(TableLayoutPanel panel, Control control, int height) {
        var row = panel.RowCount++;
        panel.RowStyles.Add(new RowStyle(SizeType.Absolute, height));
        panel.Controls.Add(control, 0, row);
    }
}

internal sealed class QuotaWindowView : UserControl {
    internal QuotaWindowView(QuotaWindow window) {
        AutoScaleDimensions = new SizeF(96, 96);
        AutoScaleMode = AutoScaleMode.Dpi;
        DoubleBuffered = true;
        BackColor = Theme.Card;
        Height = 78;
        Margin = new Padding(0, 0, 0, 4);
        Padding = new Padding(0, 4, 0, 0);

        var remaining = window.RemainingPercent;
        var label = string.IsNullOrWhiteSpace(window.Label) ? "Usage window" : window.Label;

        var layout = new BufferedTable {
            BackColor = Theme.Card,
            ColumnCount = 2,
            Dock = DockStyle.Fill,
            RowCount = 3
        };
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        layout.RowStyles.Add(new RowStyle(SizeType.Absolute, 26));
        layout.RowStyles.Add(new RowStyle(SizeType.Absolute, 14));
        layout.RowStyles.Add(new RowStyle(SizeType.Percent, 100));

        var windowLabel = Theme.CreateLabel(label, 10, Theme.Text, true);
        windowLabel.Dock = DockStyle.Fill;
        windowLabel.TextAlign = ContentAlignment.MiddleLeft;
        layout.Controls.Add(windowLabel, 0, 0);

        var remainingLabel = Theme.CreateLabel($"{remaining:0.#}% remaining", 10, remaining <= 20 ? Theme.Amber : Theme.Sage, true);
        remainingLabel.Dock = DockStyle.Fill;
        remainingLabel.TextAlign = ContentAlignment.MiddleRight;
        layout.Controls.Add(remainingLabel, 1, 0);

        var bar = new QuotaBar {
            AccessibleName = $"{label} remaining quota",
            Dock = DockStyle.Fill,
            RemainingPercent = remaining
        };
        layout.Controls.Add(bar, 0, 1);
        layout.SetColumnSpan(bar, 2);

        var resetText = window.ResetsAt is { } resetsAt
            ? $"Resets {resetsAt.ToLocalTime():ddd, MMM d, h:mm tt} (local)"
            : "Reset time unavailable";
        var resetLabel = Theme.CreateLabel(resetText, 8.5f, Theme.MutedText);
        resetLabel.Dock = DockStyle.Fill;
        resetLabel.TextAlign = ContentAlignment.MiddleLeft;
        layout.Controls.Add(resetLabel, 0, 2);
        layout.SetColumnSpan(resetLabel, 2);

        Controls.Add(layout);
    }
}
