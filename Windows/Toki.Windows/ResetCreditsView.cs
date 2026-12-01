using Toki.Core;

namespace Toki.Windows;

internal sealed class ResetCreditsView : UserControl {
    private const int TopGap = 6;
    private const int HeaderHeight = 22;
    private const int RowHeight = 18;
    private const int OverflowHeight = 18;

    internal ResetCreditsView(string providerId, CodexResetCredits credits) {
        AutoScaleDimensions = new SizeF(96, 96);
        AutoScaleMode = AutoScaleMode.Dpi;
        AccessibleName = "Reset credits";
        BackColor = Theme.Card;
        DoubleBuffered = true;
        Name = $"{providerId}ResetCredits";
        Padding = new Padding(0, TopGap, 0, 0);
        Height = MeasureHeight(credits);

        var rows = ResetCreditPresentation.Rows(credits);
        var overflow = ResetCreditPresentation.OverflowNote(credits);

        var layout = new BufferedTable {
            BackColor = Theme.Card,
            ColumnCount = 1,
            Dock = DockStyle.Fill,
            Margin = new Padding(0),
            RowCount = 0
        };
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));

        var header = new BufferedTable {
            BackColor = Theme.Card,
            ColumnCount = 2,
            Dock = DockStyle.Fill,
            Margin = new Padding(0),
            RowCount = 1
        };
        header.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        header.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        var title = Theme.CreateLabel("Reset credits", 9.5f, Theme.Text, true);
        title.Dock = DockStyle.Fill;
        title.TextAlign = ContentAlignment.MiddleLeft;
        header.Controls.Add(title, 0, 0);
        var summary = Theme.CreateLabel(ResetCreditPresentation.Summary(credits), 9, rows.Count == 0 ? Theme.MutedText : Theme.Sage, rows.Count > 0);
        summary.Dock = DockStyle.Fill;
        summary.TextAlign = ContentAlignment.MiddleRight;
        header.Controls.Add(summary, 1, 0);
        AddRow(layout, header, HeaderHeight);

        foreach (var row in rows) {
            AddRow(layout, CreateRow(row), RowHeight);
        }
        if (overflow is not null) {
            var note = Theme.CreateLabel(overflow, 8.5f, Theme.MutedText);
            note.AutoSize = false;
            note.AutoEllipsis = true;
            note.Dock = DockStyle.Fill;
            note.TextAlign = ContentAlignment.MiddleLeft;
            AddRow(layout, note, OverflowHeight);
        }

        Controls.Add(layout);
    }

    internal static int MeasureHeight(CodexResetCredits credits) {
        var rows = ResetCreditPresentation.Rows(credits).Count;
        var overflow = ResetCreditPresentation.OverflowNote(credits) is null ? 0 : OverflowHeight;
        return TopGap + HeaderHeight + rows * RowHeight + overflow;
    }

    private static Control CreateRow(ResetCreditRow row) {
        var layout = new BufferedTable {
            BackColor = Theme.Card,
            ColumnCount = 2,
            Dock = DockStyle.Fill,
            Margin = new Padding(0),
            RowCount = 1
        };
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        var label = Theme.CreateLabel(row.Label, 8.5f, Theme.MutedText);
        label.Dock = DockStyle.Fill;
        label.Margin = new Padding(0, 0, 8, 0);
        label.TextAlign = ContentAlignment.MiddleLeft;
        layout.Controls.Add(label, 0, 0);
        var detail = Theme.CreateLabel(row.Detail, 8.5f, row.HasExpiry ? Theme.Text : Theme.MutedText);
        detail.AutoSize = false;
        detail.AutoEllipsis = true;
        detail.Dock = DockStyle.Fill;
        detail.TextAlign = ContentAlignment.MiddleLeft;
        layout.Controls.Add(detail, 1, 0);
        return layout;
    }

    private static void AddRow(TableLayoutPanel panel, Control control, int height) {
        var row = panel.RowCount++;
        panel.RowStyles.Add(new RowStyle(SizeType.Absolute, height));
        panel.Controls.Add(control, 0, row);
    }
}
