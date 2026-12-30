using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;

namespace LocalAI;

public partial class HudWindow : Window
{
    private readonly List<string> _engineIds = new() { string.Empty };
    private bool _updatingEngines;
    private bool _updatingDocs;
    private bool _allowClose;
    private bool _hasSavedPosition;

    public event Action<string>? EngineSelected;
    public event Action<bool>? DocsToggled;
    public event Action? OpenMainRequested;
    public event Action? DismissRequested;
    public event Action<bool>? ActiveStateChanged;

    public HudWindow()
    {
        InitializeComponent();
        CloseGlyph.FontFamily = new FontFamily(NativeWindowChrome.GlyphFontFamily);

        EngineCombo.Items.Add("On-Device");
        EngineCombo.SelectedIndex = 0;

        SourceInitialized += (_, _) =>
        {
            NativeWindowChrome.SetToolWindowStyle(this);
            NativeWindowChrome.EnableWindowDropShadow(this);
            ApplyTheme(NativeWindowChrome.IsSystemDarkMode());
        };

        Activated += (_, _) => ActiveStateChanged?.Invoke(true);
        Deactivated += (_, _) => ActiveStateChanged?.Invoke(false);
        LocationChanged += (_, _) =>
        {
            if (IsLoaded && IsVisible)
            {
                _hasSavedPosition = true;
                NativeWindowChrome.SaveBounds(this, "hud");
            }
        };
        SizeChanged += (_, _) =>
        {
            if (IsLoaded && IsVisible)
            {
                NativeWindowChrome.SaveBounds(this, "hud");
            }
        };
    }

    public void ApplyTheme(bool isDark)
    {
        NativeWindowChrome.ApplyWindowMaterial(this, BackdropKind.Acrylic, isDark);
        var fg = isDark
            ? new SolidColorBrush(Color.FromRgb(0xF5, 0xF5, 0xF7))
            : new SolidColorBrush(Color.FromRgb(0x1D, 0x1D, 0x1F));
        var muted = isDark
            ? new SolidColorBrush(Color.FromRgb(0xA0, 0xA0, 0xA8))
            : new SolidColorBrush(Color.FromRgb(0x5A, 0x5A, 0x62));

        Foreground = fg;
        DocsCheckBox.Foreground = fg;
        OpenAppButton.Foreground = muted;
        CloseButton.Foreground = muted;
        OuterFrame.BorderBrush = new SolidColorBrush(isDark ? Color.FromArgb(0x2A, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x22, 0x00, 0x00, 0x00));
        DividerLine.Background = new SolidColorBrush(isDark ? Color.FromArgb(0x20, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x18, 0x00, 0x00, 0x00));
    }

    public void PositionForDisplay()
    {
        if (_hasSavedPosition)
        {
            return;
        }
        NativeWindowChrome.RestoreBounds(this, "hud", 700, 460);
        if (WindowStartupLocation == WindowStartupLocation.CenterScreen)
        {
            Rect wa = NativeWindowChrome.GetWorkAreaForCursor(this);
            WindowStartupLocation = WindowStartupLocation.Manual;
            Left = wa.Left + (wa.Width - Width) / 2.0;
            Top = wa.Top + Math.Max(48, (wa.Height - Height) * 0.24);
        }
    }

    public void UpdateEngines(IReadOnlyList<(string Id, string Name)> providers, string selectedId)
    {
        _updatingEngines = true;
        try
        {
            EngineCombo.Items.Clear();
            _engineIds.Clear();
            _engineIds.Add(string.Empty);
            EngineCombo.Items.Add("On-Device");
            foreach (var p in providers)
            {
                _engineIds.Add(p.Id);
                EngineCombo.Items.Add($"Cloud · {p.Name}");
            }
            int idx = _engineIds.IndexOf(selectedId);
            EngineCombo.SelectedIndex = idx >= 0 ? idx : 0;
        }
        finally
        {
            _updatingEngines = false;
        }
    }

    public void UpdateDocs(bool visible, bool isChecked)
    {
        _updatingDocs = true;
        try
        {
            DocsCheckBox.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
            DocsCheckBox.IsChecked = isChecked;
        }
        finally
        {
            _updatingDocs = false;
        }
    }

    public void AllowRealClose() => _allowClose = true;

    protected override void OnClosing(CancelEventArgs e)
    {
        if (!_allowClose)
        {
            e.Cancel = true;
            DismissRequested?.Invoke();
            return;
        }
        base.OnClosing(e);
    }

    private void Header_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (e.ButtonState == MouseButtonState.Pressed)
        {
            try { DragMove(); } catch { }
        }
    }

    private void EngineCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_updatingEngines) return;
        int idx = EngineCombo.SelectedIndex;
        string id = (idx >= 0 && idx < _engineIds.Count) ? _engineIds[idx] : string.Empty;
        EngineSelected?.Invoke(id);
    }

    private void DocsCheckBox_Changed(object sender, RoutedEventArgs e)
    {
        if (_updatingDocs) return;
        DocsToggled?.Invoke(DocsCheckBox.IsChecked == true);
    }

    private void OpenAppButton_Click(object sender, RoutedEventArgs e) => OpenMainRequested?.Invoke();
    private void CloseButton_Click(object sender, RoutedEventArgs e) => DismissRequested?.Invoke();

    private void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape)
        {
            e.Handled = true;
            DismissRequested?.Invoke();
        }
    }
}
