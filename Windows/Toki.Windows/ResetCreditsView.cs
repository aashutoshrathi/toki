using Toki.Core;

namespace Toki.Windows;

internal sealed class ResetCreditsView : UserControl {
    private const int TopGap = 6;
    private const int HeaderHeight = 22;
    private const int RowHeight = 22;
    private const int OverflowHeight = 18;

    internal ResetCreditsView(string providerId, CodexResetCredits credits) {
        AutoScaleDimensions = new SizeF(96, 96);
        AutoScaleMode = AutoScaleMode.Dpi;
        AccessibleName = "Reset credits";
        BackColor = Theme.Card;
        DoubleBuffered = true;
        Name = $"{providerId}ResetCredits";
        Padding = new Padding(0, TopGap, 0, 0);
        Margin = Padding.Empty;
        Height = MeasureHeight(credits);

        var rows = ResetCreditPresentation.Rows(credits);
        var overflow = ResetCreditPresentation.OverflowNote(credits);

        var layout = new BufferedTable {
            BackColor = Theme.Card,
            ColumnCount = 2,
            Dock = DockStyle.Fill,
            Margin = Padding.Empty,
            RowCount = 0
        };
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));

        var title = Theme.CreateLabel("Reset credits", 9.5f, Theme.Text, true);
        var summary = Theme.CreateLabel(ResetCreditPresentation.Summary(credits), 9, rows.Count == 0 ? Theme.MutedText : Theme.Sage, rows.Count > 0);
        AddRow(layout, title, summary, HeaderHeight);
        summary.TextAlign = ContentAlignment.MiddleRight;

        foreach (var row in rows) {
            var label = Theme.CreateLabel(row.Label, 8.5f, Theme.MutedText);
            var detail = Theme.CreateLabel(row.Detail, 8.5f, row.HasExpiry ? Theme.Text : Theme.MutedText);
            AddRow(layout, label, detail, RowHeight);
        }
        if (overflow is not null) {
            var note = Theme.CreateLabel(overflow, 8.5f, Theme.MutedText);
            var index = layout.RowCount++;
            layout.RowStyles.Add(new RowStyle(SizeType.Absolute, OverflowHeight));
            note.Dock = DockStyle.Fill;
            note.Margin = Padding.Empty;
            layout.Controls.Add(note, 0, index);
            layout.SetColumnSpan(note, 2);
        }

        Controls.Add(layout);
    }

    internal static int MeasureHeight(CodexResetCredits credits) {
        var rows = ResetCreditPresentation.Rows(credits).Count;
        var overflow = ResetCreditPresentation.OverflowNote(credits) is null ? 0 : OverflowHeight;
        return TopGap + HeaderHeight + rows * RowHeight + overflow;
    }

    private static void AddRow(TableLayoutPanel panel, Label label, Label detail, int height) {
        var row = panel.RowCount++;
        panel.RowStyles.Add(new RowStyle(SizeType.Absolute, height));
        label.Dock = DockStyle.Fill;
        label.Margin = new Padding(0, 0, 8, 0);
        label.TextAlign = ContentAlignment.MiddleLeft;
        detail.Dock = DockStyle.Fill;
        detail.AutoSize = false;
        detail.AutoEllipsis = true;
        detail.Margin = Padding.Empty;
        detail.TextAlign = ContentAlignment.MiddleLeft;
        panel.Controls.Add(label, 0, row);
        panel.Controls.Add(detail, 1, row);
    }
}
