namespace Toki.Windows;

internal static class Theme {
    internal static readonly bool IsDark = Application.ColorMode == SystemColorMode.Dark;
    private static readonly bool Contrast = SystemInformation.HighContrast;

    internal static readonly Color Background = ColorFor(17, 20, 25, 245, 247, 246, SystemColors.Window);
    internal static readonly Color Card = ColorFor(25, 30, 37, 255, 255, 255, SystemColors.Window);
    internal static readonly Color CardHover = ColorFor(37, 45, 54, 232, 237, 234, SystemColors.Control);
    internal static readonly Color Text = ColorFor(244, 241, 234, 24, 33, 30, SystemColors.WindowText);
    internal static readonly Color MutedText = ColorFor(169, 175, 184, 77, 89, 84, SystemColors.WindowText);
    internal static readonly Color Sage = ColorFor(160, 211, 188, 25, 101, 73, SystemColors.HotTrack);
    internal static readonly Color Amber = ColorFor(201, 154, 82, 134, 76, 12, SystemColors.WindowText);
    internal static readonly Color Error = ColorFor(235, 139, 131, 159, 48, 42, SystemColors.WindowText);
    internal static readonly Color Track = ColorFor(55, 59, 67, 223, 229, 226, SystemColors.ControlDark);
    internal static readonly Color Border = ColorFor(43, 51, 61, 212, 221, 216, SystemColors.WindowText);
    private static readonly Color Primary = Contrast ? SystemColors.Highlight : Sage;
    private static readonly Color PrimaryText = Contrast ? SystemColors.HighlightText : IsDark ? Background : Color.White;
    private static readonly Color PrimaryHover = ColorFor(163, 188, 175, 18, 79, 57, SystemColors.Highlight);
    internal static readonly Color Hover = ColorFor(55, 60, 69, 218, 226, 221, SystemColors.Control);

    private static Color ColorFor(int dr, int dg, int db, int lr, int lg, int lb, Color contrast) =>
        Contrast ? contrast : IsDark ? Color.FromArgb(dr, dg, db) : Color.FromArgb(lr, lg, lb);

    internal static Button CreateButton(string text, bool primary = false) {
        var button = new ModernButton {
            AutoSize = true,
            BackColor = primary ? Primary : CardHover,
            Cursor = Cursors.Hand,
            FlatStyle = FlatStyle.Flat,
            ForeColor = primary ? PrimaryText : Text,
            MinimumSize = new Size(92, 38),
            Padding = new Padding(12, 5, 12, 5),
            Text = text,
            Font = new Font("Segoe UI", 9, FontStyle.Regular, GraphicsUnit.Point),
            UseVisualStyleBackColor = false
        };
        button.FlatAppearance.BorderSize = 0;
        button.FlatAppearance.MouseOverBackColor = primary ? PrimaryHover : Hover;
        return button;
    }

    internal static Label CreateLabel(string text, float fontSize, Color color, bool bold = false) {
        return new Label {
            AutoSize = true,
            Font = new Font("Segoe UI", fontSize, bold ? FontStyle.Bold : FontStyle.Regular, GraphicsUnit.Point),
            ForeColor = color,
            Text = text
        };
    }
}
