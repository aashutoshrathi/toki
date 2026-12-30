namespace Toki.Windows;

internal static class BrandIcon {
    internal static PictureBox AddHeading(TableLayoutPanel header, Image image, string logoName) {
        var title = Theme.CreateLabel("Toki", 17, Theme.Text, true);
        title.Anchor = AnchorStyles.Left;
        title.Margin = Padding.Empty;
        var logo = new PictureBox {
            Name = logoName,
            Image = image,
            SizeMode = PictureBoxSizeMode.Zoom,
            Margin = new Padding(0, 0, 8, 0),
            Anchor = AnchorStyles.Left
        };
        void FitMark() {
            var size = Math.Max(1, title.Height);
            logo.Size = new Size(size, size);
        }
        title.SizeChanged += (_, _) => FitMark();
        FitMark();
        header.Controls.Add(logo, 0, 0);
        header.Controls.Add(title, 1, 0);
        return logo;
    }

    internal static Icon Load() {
        using var stream = typeof(BrandIcon).Assembly.GetManifestResourceStream("Toki.ico")
            ?? throw new InvalidOperationException("The Toki application icon is missing.");
        using var icon = new Icon(stream);
        return (Icon)icon.Clone();
    }
}
