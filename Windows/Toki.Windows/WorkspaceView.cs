namespace Toki.Windows;

internal sealed class WorkspaceView : UserControl {
    private readonly TableLayoutPanel _layout;
    private readonly FlowLayoutPanel _navigation;
    private readonly Panel _content;
    private readonly List<Control> _pages = [];
    private readonly List<Button> _buttons = [];
    private int _selectedIndex;

    /// <summary>Raised after the visible page changes, so a page can refresh only when shown.</summary>
    internal event Action<int>? SelectionChanged;

    internal WorkspaceView() {
        AutoScaleMode = AutoScaleMode.Inherit;
        DoubleBuffered = true;
        BackColor = Theme.Background;
        Dock = DockStyle.Fill;
        _layout = new BufferedTable { Dock = DockStyle.Fill, ColumnCount = 2, RowCount = 1, Margin = Padding.Empty };
        _layout.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        _layout.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        _navigation = new FlowLayoutPanel {
            AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink,
            Dock = DockStyle.Top, FlowDirection = FlowDirection.TopDown, WrapContents = false,
            Padding = new Padding(0, 6, 10, 0), Margin = Padding.Empty
        };
        _content = new Panel { Dock = DockStyle.Fill, Margin = Padding.Empty, BackColor = Theme.Background };
        _layout.Controls.Add(_navigation, 0, 0);
        _layout.Controls.Add(_content, 1, 0);
        Controls.Add(_layout);
    }

    internal Panel AddPage(string navigation, string title, string description) {
        var index = _pages.Count;
        var page = new BufferedTable { Dock = DockStyle.Fill, ColumnCount = 1, RowCount = 2, Padding = new Padding(10, 8, 0, 0) };
        page.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        page.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        page.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        var heading = BufferedTable.Content();
        heading.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        heading.Margin = new Padding(0, 0, 0, 12);
        var headingTitle = Theme.CreateLabel(title, 17, Theme.Text, true);
        headingTitle.Dock = DockStyle.Top;
        headingTitle.Margin = new Padding(0, 0, 0, 4);
        var descriptionLabel = Theme.CreateLabel(description, 9, Theme.MutedText);
        descriptionLabel.Dock = DockStyle.Top;
        descriptionLabel.Margin = Padding.Empty;
        heading.AddContentRow(headingTitle);
        heading.AddContentRow(descriptionLabel);
        var body = new Panel { Dock = DockStyle.Fill, Margin = Padding.Empty, AutoScroll = true };
        page.Controls.Add(heading, 0, 0);
        page.Controls.Add(body, 0, 1);
        _pages.Add(page);
        _content.Controls.Add(page);
        var button = Theme.CreateButton(navigation);
        button.AutoSizeMode = AutoSizeMode.GrowAndShrink;
        button.Margin = new Padding(0, 0, 0, 8);
        button.TextAlign = ContentAlignment.MiddleLeft;
        button.Name = $"WorkspaceNavigation{index}";
        button.Click += (_, _) => SelectedIndex = index;
        button.KeyDown += (_, e) => {
            if (e.KeyCode is Keys.Up or Keys.Down) {
                var direction = e.KeyCode == Keys.Down ? 1 : -1;
                SelectedIndex = (_selectedIndex + direction + _pages.Count) % _pages.Count;
                _buttons[_selectedIndex].Focus();
                e.Handled = true;
                e.SuppressKeyPress = true;
            }
        };
        _buttons.Add(button);
        _navigation.Controls.Add(button);
        SelectedIndex = _selectedIndex;
        return body;
    }

    [System.ComponentModel.DesignerSerializationVisibility(System.ComponentModel.DesignerSerializationVisibility.Hidden)]
    internal int SelectedIndex {
        get => _selectedIndex;
        set {
            if (value < 0 || value >= _pages.Count) {
                return;
            }
            SuspendLayout();
            _selectedIndex = value;
            for (var index = 0; index < _pages.Count; index++) {
                var selected = index == value;
                _pages[index].Visible = selected;
                _buttons[index].BackColor = selected ? Theme.CardHover : Theme.Background;
                _buttons[index].ForeColor = selected ? Theme.Sage : Theme.MutedText;
                _buttons[index].AccessibleName = _buttons[index].Text + (selected ? ", selected" : "");
                _buttons[index].Invalidate();
            }
            _pages[value].BringToFront();
            ResumeLayout(true);
            SelectionChanged?.Invoke(value);
        }
    }

    internal bool Navigate(Keys keyData) {
        if (keyData == (Keys.Control | Keys.Tab) || keyData == (Keys.Control | Keys.Shift | Keys.Tab)) {
            var direction = keyData.HasFlag(Keys.Shift) ? -1 : 1;
            SelectedIndex = (_selectedIndex + direction + _pages.Count) % _pages.Count;
            _buttons[_selectedIndex].Focus();
            return true;
        }
        return false;
    }

    protected override bool ProcessCmdKey(ref Message msg, Keys keyData) => Navigate(keyData) || base.ProcessCmdKey(ref msg, keyData);
}
