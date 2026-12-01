using Toki.Core;

namespace Toki.Windows;

internal sealed class ResetCreditsView : Panel {
    internal ResetCreditsView(string providerId, CodexResetCredits credits) {
        AccessibleName = "Reset credits";
        AutoSize = true;
        AutoSizeMode = AutoSizeMode.GrowAndShrink;
        BackColor = Theme.Card;
        Dock = DockStyle.Top;
        Name = $"{providerId}ResetCredits";
        Margin = new Padding(0, 4, 0, 0);

        var rows = ResetCreditPresentation.Rows(credits);
        var layout = BufferedTable.Content(2);
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        layout.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));

        var title = Theme.CreateLabel("Reset credits", 9.5f, Theme.Text, true);
        var summary = Theme.CreateLabel(ResetCreditPresentation.Summary(credits), 9, rows.Count == 0 ? Theme.MutedText : Theme.Sage, rows.Count > 0);
        AddRow(layout, title, summary);
        summary.TextAlign = ContentAlignment.MiddleRight;

        foreach (var row in rows) {
            var label = Theme.CreateLabel(row.Label, 8.5f, Theme.MutedText);
            var detail = Theme.CreateLabel(row.Detail, 8.5f, row.HasExpiry ? Theme.Text : Theme.MutedText);
            AddRow(layout, label, detail);
        }
        if (ResetCreditPresentation.OverflowNote(credits) is { } overflow) {
            var note = Theme.CreateLabel(overflow, 8.5f, Theme.MutedText);
            note.Dock = DockStyle.Top;
            layout.AddContentRow(note);
            layout.SetColumnSpan(note, 2);
        }
        Controls.Add(layout);
    }

    private static void AddRow(BufferedTable panel, Label label, Label detail) {
        var row = panel.RowCount;
        panel.AddContentRow(label);
        label.Margin = new Padding(3, 2, 10, 2);
        detail.Dock = DockStyle.Top;
        detail.Margin = new Padding(0, 2, 3, 2);
        panel.Controls.Add(detail, 1, row);
    }
}
