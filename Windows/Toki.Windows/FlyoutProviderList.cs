namespace Toki.Windows;

internal sealed class FlyoutProviderList : Panel {
    private readonly Panel _viewport = new() { Dock = DockStyle.Fill };
    private readonly FlyoutScrollBar _scroll = new() { Dock = DockStyle.Right, Visible = false };

    internal FlyoutProviderList() {
        _scroll.ValueChanged += () => LayoutCards();
        _viewport.SizeChanged += (_, _) => LayoutCards();
        Controls.Add(_viewport);
        Controls.Add(_scroll);
    }

    internal ControlCollection Cards => _viewport.Controls;
    internal int ContentHeight => Cards.Cast<Control>().Sum(card => card.Height + card.Margin.Bottom);
    internal bool CanScroll => _scroll.Visible;

    internal void FitCards() {
        _scroll.Width = LogicalToDeviceUnits(12);
        _scroll.UpdateRange(ContentHeight, ClientSize.Height);
        _scroll.Visible = ContentHeight > ClientSize.Height;
        PerformLayout();
        LayoutCards();
    }

    internal bool ScrollPage(int direction) {
        if (!CanScroll) {
            return false;
        }
        _scroll.ScrollBy(direction * Math.Max(1, ClientSize.Height - LogicalToDeviceUnits(24)));
        return true;
    }

    internal void ScrollWheel(int delta) {
        var lines = SystemInformation.MouseWheelScrollLines;
        if (lines == -1) {
            ScrollPage(-Math.Sign(delta));
        } else {
            _scroll.ScrollBy(-delta * lines * LogicalToDeviceUnits(16) / SystemInformation.MouseWheelScrollDelta);
        }
    }

    internal void Reveal(Control child, Control card) {
        if (!CanScroll) {
            return;
        }
        var bounds = _viewport.RectangleToClient(child.RectangleToScreen(child.ClientRectangle));
        if (bounds.Top < 0) {
            _scroll.ScrollBy(bounds.Top);
        } else if (bounds.Bottom > _viewport.Height) {
            _scroll.ScrollBy(Math.Min(card.Top + card.Height, bounds.Bottom + LogicalToDeviceUnits(8)) - _viewport.Height);
        }
    }

    private void LayoutCards() {
        var width = Math.Max(1, _viewport.ClientSize.Width - (CanScroll ? LogicalToDeviceUnits(4) : 0));
        var top = -_scroll.Value;
        foreach (Control card in Cards) {
            card.SetBounds(0, top, width, card.Height);
            top += card.Height + card.Margin.Bottom;
        }
    }

    private sealed class FlyoutScrollBar : Control {
        private int _maximum;
        private int _page;
        private int _dragOffset = -1;
        internal int Value { get; private set; }
        internal event Action? ValueChanged;

        internal FlyoutScrollBar() {
            SetStyle(ControlStyles.Selectable | ControlStyles.ResizeRedraw, true);
            DoubleBuffered = true;
            TabStop = true;
            AccessibleRole = AccessibleRole.ScrollBar;
            AccessibleName = "Scroll provider cards";
        }

        internal void UpdateRange(int contentHeight, int viewportHeight) {
            _page = Math.Max(1, viewportHeight);
            _maximum = Math.Max(0, contentHeight - _page);
            SetValue(Value);
            Invalidate();
        }

        internal void ScrollBy(int amount) => SetValue(Value + amount);

        private void SetValue(int position) {
            var value = Math.Clamp(position, 0, _maximum);
            if (value != Value) {
                Value = value;
                Invalidate();
                ValueChanged?.Invoke();
            }
        }

        private int ThumbHeight => Math.Min(Height, Math.Max(LogicalToDeviceUnits(24),
            (int)((long)Height * _page / (_maximum + _page))));
        private int Travel => Math.Max(0, Height - ThumbHeight);
        private int ThumbTop => _maximum == 0 ? 0 : Travel * Value / _maximum;

        protected override void OnPaint(PaintEventArgs e) {
            base.OnPaint(e);
            if (_maximum == 0 || Height < 2 || Width < 2) {
                return;
            }
            e.Graphics.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
            var inset = LogicalToDeviceUnits(3);
            var width = Math.Max(1, Width - 2 * inset);
            using var track = new SolidBrush(Theme.Track);
            using var thumb = new SolidBrush(Theme.MutedText);
            using var trackShape = Shapes.Rounded(new RectangleF(inset, 0, width, Height), width / 2f);
            using var thumbShape = Shapes.Rounded(new RectangleF(inset, ThumbTop, width, ThumbHeight), width / 2f);
            e.Graphics.FillPath(track, trackShape);
            e.Graphics.FillPath(thumb, thumbShape);
            if (Focused && ShowFocusCues) {
                ControlPaint.DrawFocusRectangle(e.Graphics, ClientRectangle, Theme.Text, BackColor);
            }
        }

        protected override void OnMouseDown(MouseEventArgs e) {
            base.OnMouseDown(e);
            if (e.Button != MouseButtons.Left) {
                return;
            }
            Focus();
            if (e.Y >= ThumbTop && e.Y < ThumbTop + ThumbHeight) {
                _dragOffset = e.Y - ThumbTop;
                Capture = true;
            } else {
                ScrollBy(Math.Sign(e.Y - ThumbTop) * _page);
            }
        }

        protected override void OnMouseMove(MouseEventArgs e) {
            base.OnMouseMove(e);
            if (Capture && _dragOffset >= 0 && Travel > 0) {
                SetValue((int)((long)(e.Y - _dragOffset) * _maximum / Travel));
            }
        }

        protected override void OnMouseUp(MouseEventArgs e) {
            base.OnMouseUp(e);
            if (e.Button == MouseButtons.Left) {
                Capture = false;
            }
        }

        protected override void OnMouseCaptureChanged(EventArgs e) {
            base.OnMouseCaptureChanged(e);
            _dragOffset = -1;
        }

        protected override bool IsInputKey(Keys keyData) =>
            keyData is Keys.Up or Keys.Down or Keys.Home or Keys.End || base.IsInputKey(keyData);

        protected override void OnKeyDown(KeyEventArgs e) {
            base.OnKeyDown(e);
            switch (e.KeyData) {
                case Keys.Up: ScrollBy(-LogicalToDeviceUnits(24)); break;
                case Keys.Down: ScrollBy(LogicalToDeviceUnits(24)); break;
                case Keys.Home: SetValue(0); break;
                case Keys.End: SetValue(_maximum); break;
                default: return;
            }
            e.Handled = true;
        }

        protected override void OnGotFocus(EventArgs e) { base.OnGotFocus(e); Invalidate(); }
        protected override void OnLostFocus(EventArgs e) { base.OnLostFocus(e); Invalidate(); }
    }
}
