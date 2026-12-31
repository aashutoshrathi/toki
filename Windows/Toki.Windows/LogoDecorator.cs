using System.Drawing.Drawing2D;
using Toki.Core;

namespace Toki.Windows;

/// <summary>Draws the holiday decor over the popover logo. Static shapes only, no timer.</summary>
internal static class LogoDecorator {
    private static readonly Color HatRed = Color.FromArgb(222, 43, 48);
    private static readonly Color HatFur = Color.FromArgb(250, 247, 242);
    private static readonly Color Wire = Color.FromArgb(51, 107, 77);
    private static readonly Color[] Bulbs = [
        Color.FromArgb(255, 204, 77),
        Color.FromArgb(255, 92, 107),
        Color.FromArgb(84, 217, 140),
        Color.FromArgb(92, 173, 255)
    ];

    internal static void Paint(Graphics graphics, Rectangle bounds, LogoDecoration decoration) {
        if (decoration == LogoDecoration.None) {
            return;
        }
        var size = Math.Min(bounds.Width, bounds.Height);
        if (size < 8) {
            return;
        }
        var state = graphics.Save();
        graphics.SmoothingMode = SmoothingMode.AntiAlias;
        if (decoration is LogoDecoration.SantaHat or LogoDecoration.Both) {
            DrawHat(graphics, bounds, size);
        }
        if (decoration is LogoDecoration.NewYearLights or LogoDecoration.Both) {
            DrawLights(graphics, bounds, size);
        }
        graphics.Restore(state);
    }

    private static void DrawHat(Graphics graphics, Rectangle bounds, float size) {
        var left = bounds.Left + size * 0.02f;
        var top = bounds.Top - size * 0.04f;
        var width = size * 0.60f;
        var height = size * 0.46f;
        using var cone = new GraphicsPath();
        cone.AddBezier(
            new PointF(left + width * 0.92f, top + height * 0.88f),
            new PointF(left + width * 0.88f, top + height * 0.34f),
            new PointF(left + width * 0.56f, top + height * 0.04f),
            new PointF(left + width * 0.22f, top + height * 0.10f));
        cone.AddBezier(
            new PointF(left + width * 0.22f, top + height * 0.10f),
            new PointF(left + width * 0.04f, top + height * 0.36f),
            new PointF(left + width * 0.02f, top + height * 0.68f),
            new PointF(left + width * 0.08f, top + height * 0.90f));
        cone.CloseFigure();
        using var red = new SolidBrush(HatRed);
        graphics.FillPath(red, cone);

        using var fur = new SolidBrush(HatFur);
        var brim = new RectangleF(left + width * 0.02f, top + height * 0.78f, width * 0.96f, height * 0.28f);
        using var brimPath = Rounded(brim, brim.Height / 2);
        graphics.FillPath(fur, brimPath);

        var pom = size * 0.13f;
        graphics.FillEllipse(fur, left + width * 0.18f - pom / 2, top + height * 0.08f - pom / 2, pom, pom);
    }

    private static void DrawLights(Graphics graphics, Rectangle bounds, float size) {
        var left = bounds.Left + size * 0.04f;
        var top = bounds.Top + size * 0.02f;
        var width = size * 0.92f;
        var height = size * 0.22f;
        var start = new PointF(left, top + height * 0.55f);
        var control1 = new PointF(left + width * 0.30f, top + height * 0.05f);
        var control2 = new PointF(left + width * 0.70f, top + height * 0.05f);
        var end = new PointF(left + width, top + height * 0.55f);
        using var wire = new Pen(Wire, Math.Max(1f, size * 0.035f));
        using var path = new GraphicsPath();
        path.AddBezier(start, control1, control2, end);
        graphics.DrawPath(wire, path);

        const int bulbCount = 6;
        var radius = Math.Max(1.2f, size * 0.055f);
        for (var index = 0; index < bulbCount; index++) {
            var point = Bezier(start, control1, control2, end, (index + 0.5f) / bulbCount);
            using var brush = new SolidBrush(Bulbs[index % Bulbs.Length]);
            graphics.FillEllipse(brush, point.X - radius, point.Y - radius, radius * 2, radius * 2);
        }
    }

    private static PointF Bezier(PointF p0, PointF p1, PointF p2, PointF p3, float t) {
        var u = 1 - t;
        var x = u * u * u * p0.X + 3 * u * u * t * p1.X + 3 * u * t * t * p2.X + t * t * t * p3.X;
        var y = u * u * u * p0.Y + 3 * u * u * t * p1.Y + 3 * u * t * t * p2.Y + t * t * t * p3.Y;
        return new PointF(x, y);
    }

    private static GraphicsPath Rounded(RectangleF rect, float radius) {
        var path = new GraphicsPath();
        var diameter = Math.Min(radius * 2, Math.Min(rect.Width, rect.Height));
        if (diameter <= 0) {
            path.AddRectangle(rect);
            return path;
        }
        var arc = new RectangleF(rect.X, rect.Y, diameter, diameter);
        path.AddArc(arc, 180, 90);
        arc.X = rect.Right - diameter;
        path.AddArc(arc, 270, 90);
        arc.Y = rect.Bottom - diameter;
        path.AddArc(arc, 0, 90);
        arc.X = rect.X;
        path.AddArc(arc, 90, 90);
        path.CloseFigure();
        return path;
    }
}
