using System.Drawing.Drawing2D;

namespace Toki.Windows;

internal static class Shapes {
    internal static GraphicsPath Rounded(RectangleF bounds, float radius) {
        var path = new GraphicsPath();
        var diameter = Math.Min(radius * 2, Math.Min(bounds.Width, bounds.Height));
        if (diameter <= 0) {
            return path;
        }
        path.AddArc(bounds.Left, bounds.Top, diameter, diameter, 180, 90);
        path.AddArc(bounds.Right - diameter, bounds.Top, diameter, diameter, 270, 90);
        path.AddArc(bounds.Right - diameter, bounds.Bottom - diameter, diameter, diameter, 0, 90);
        path.AddArc(bounds.Left, bounds.Bottom - diameter, diameter, diameter, 90, 90);
        path.CloseFigure();
        return path;
    }
}

internal sealed class ModernButton : Button {
    private bool _hovered;
    private bool _pressed;
    private readonly bool _dismissGlyph;

    internal ModernButton(bool dismissGlyph = false) {
        _dismissGlyph = dismissGlyph;
        DoubleBuffered = true;
        ResizeRedraw = true;
    }

    protected override void OnMouseEnter(EventArgs e) { _hovered = true; Invalidate(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { _hovered = false; _pressed = false; Invalidate(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { _pressed = true; Invalidate(); base.OnMouseDown(e); }
    protected override void OnMouseUp(MouseEventArgs e) { _pressed = false; Invalidate(); base.OnMouseUp(e); }
    protected override void OnGotFocus(EventArgs e) { base.OnGotFocus(e); Invalidate(); }
    protected override void OnLostFocus(EventArgs e) { base.OnLostFocus(e); Invalidate(); }

    protected override void OnPaint(PaintEventArgs e) {
        e.Graphics.Clear(Parent?.BackColor ?? Theme.Background);
        e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
        var color = _hovered && Enabled ? FlatAppearance.MouseOverBackColor : BackColor;
        if (_pressed && Enabled) {
            color = ControlPaint.Dark(color, .12f);
        }
        if (!Enabled) {
            color = Theme.Card;
        }
        using var path = Shapes.Rounded(new RectangleF(1, 1, Width - 2, Height - 2), LogicalToDeviceUnits(9));
        using var brush = new SolidBrush(color);
        e.Graphics.FillPath(brush, path);
        if (Focused && ShowFocusCues) {
            using var pen = new Pen(Theme.Sage, LogicalToDeviceUnits(2));
            e.Graphics.DrawPath(pen, path);
        }
        if (_dismissGlyph) {
            var center = new PointF(Width / 2f, Height / 2f);
            var radius = LogicalToDeviceUnits(5);
            using var glyph = new Pen(ForeColor, LogicalToDeviceUnits(1)) { StartCap = LineCap.Round, EndCap = LineCap.Round };
            e.Graphics.DrawLine(glyph, center.X - radius, center.Y - radius, center.X + radius, center.Y + radius);
            e.Graphics.DrawLine(glyph, center.X + radius, center.Y - radius, center.X - radius, center.Y + radius);
            return;
        }

        var flags = TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis;
        flags |= TextAlign == ContentAlignment.MiddleLeft ? TextFormatFlags.Left : TextFormatFlags.HorizontalCenter;
        if (!ShowKeyboardCues) {
            flags |= TextFormatFlags.HidePrefix;
        }
        var bounds = new Rectangle(Padding.Left, 0, Math.Max(0, Width - Padding.Horizontal), Height);
        TextRenderer.DrawText(e.Graphics, Text, Font, bounds, Enabled ? ForeColor : Theme.MutedText, flags);
    }
}

internal sealed class SurfacePanel : Panel {
    internal SurfacePanel() {
        DoubleBuffered = true;
        ResizeRedraw = true;
        BackColor = Theme.Card;
    }

    protected override void OnPaint(PaintEventArgs e) {
        base.OnPaint(e);
        e.Graphics.Clear(Parent?.BackColor ?? Theme.Background);
        e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
        using var path = Shapes.Rounded(new RectangleF(.5f, .5f, Width - 1, Height - 1), LogicalToDeviceUnits(12));
        using var brush = new SolidBrush(BackColor);
        using var pen = new Pen(Theme.Border);
        e.Graphics.FillPath(brush, path);
        e.Graphics.DrawPath(pen, path);
    }
}

internal sealed class BufferedTable : TableLayoutPanel {
    internal BufferedTable() { DoubleBuffered = true; }

    internal static BufferedTable Content(int columns = 1) => new() {
        AutoSize = true,
        AutoSizeMode = AutoSizeMode.GrowAndShrink,
        ColumnCount = columns,
        Dock = DockStyle.Top,
        Margin = Padding.Empty
    };

    internal void AddContentRow(Control control) {
        var row = RowCount++;
        RowStyles.Add(new RowStyle(SizeType.AutoSize));
        Controls.Add(control, 0, row);
    }
}

internal sealed class DarkComboBox : ComboBox {
    internal DarkComboBox() {
        DrawMode = DrawMode.OwnerDrawFixed;
        FlatStyle = FlatStyle.Flat;
        BackColor = Theme.CardHover;
        ForeColor = Theme.Text;
    }

    protected override void OnDrawItem(DrawItemEventArgs e) {
        var selected = (e.State & DrawItemState.Selected) != 0;
        using var background = new SolidBrush(selected ? Theme.CardHover : Theme.Card);
        e.Graphics.FillRectangle(background, e.Bounds);
        if (e.Index >= 0) {
            var bounds = Rectangle.Inflate(e.Bounds, -6, 0);
            TextRenderer.DrawText(e.Graphics, GetItemText(Items[e.Index]), Font, bounds, Theme.Text,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis);
        }
        e.DrawFocusRectangle();
    }
}

internal sealed class DarkListView : ListView {
    internal DarkListView() {
        DoubleBuffered = true;
        OwnerDraw = true;
        BorderStyle = BorderStyle.None;
        HideSelection = false;
        HeaderStyle = ColumnHeaderStyle.Nonclickable;
    }

    protected override void OnDrawColumnHeader(DrawListViewColumnHeaderEventArgs e) {
        using var brush = new SolidBrush(Theme.CardHover);
        e.Graphics.FillRectangle(brush, e.Bounds);
        TextRenderer.DrawText(e.Graphics, e.Header?.Text, Font, Rectangle.Inflate(e.Bounds, -10, 0), Theme.MutedText,
            TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
    }

    protected override void OnDrawSubItem(DrawListViewSubItemEventArgs e) {
        using var brush = new SolidBrush(e.Item?.Selected == true ? Theme.CardHover : Theme.Card);
        e.Graphics.FillRectangle(brush, e.Bounds);
        TextRenderer.DrawText(e.Graphics, e.SubItem?.Text, Font, Rectangle.Inflate(e.Bounds, -10, 0), Theme.Text,
            TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
        if (e.Item?.Focused == true && Focused) {
            ControlPaint.DrawFocusRectangle(e.Graphics, e.Bounds, Theme.Sage, Theme.CardHover);
        }
    }
}

internal sealed class ModernToggle : CheckBox {
    internal ModernToggle() {
        DoubleBuffered = true;
        FlatStyle = FlatStyle.Flat;
        Cursor = Cursors.Hand;
        ResizeRedraw = true;
    }

    public override Size GetPreferredSize(Size proposedSize) {
        var text = TextRenderer.MeasureText(Text, Font);
        return new Size(text.Width + LogicalToDeviceUnits(48), Math.Max(text.Height + LogicalToDeviceUnits(8), LogicalToDeviceUnits(28)));
    }

    protected override void OnPaint(PaintEventArgs e) {
        e.Graphics.Clear(BackColor);
        e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
        var height = LogicalToDeviceUnits(18);
        var width = LogicalToDeviceUnits(32);
        var y = (Height - height) / 2;
        var trackColor = Checked && Enabled ? Theme.Sage : Theme.Track;
        using var path = Shapes.Rounded(new RectangleF(0, y, width, height), height / 2f);
        using var track = new SolidBrush(trackColor);
        e.Graphics.FillPath(track, path);
        var inset = LogicalToDeviceUnits(3);
        var knob = height - 2 * inset;
        using var thumb = new SolidBrush(Checked && Enabled ? Theme.Background : Theme.MutedText);
        e.Graphics.FillEllipse(thumb, Checked ? width - knob - inset : inset, y + inset, knob, knob);
        var textBounds = new Rectangle(LogicalToDeviceUnits(44), 0, Math.Max(0, Width - LogicalToDeviceUnits(44)), Height);
        var flags = TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis;
        if (!ShowKeyboardCues) { flags |= TextFormatFlags.HidePrefix; }
        TextRenderer.DrawText(e.Graphics, Text, Font, textBounds, Enabled ? ForeColor : Theme.MutedText, flags);
        if (Focused && ShowFocusCues) { ControlPaint.DrawFocusRectangle(e.Graphics, textBounds, Theme.Sage, BackColor); }
    }
}
