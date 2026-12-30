using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;

namespace LocalAI;

public partial class MainWindow : Window
{
    private const int WM_NCHITTEST = 0x0084;
    private const int WM_NCLBUTTONDOWN = 0x00A1;
    private const int WM_NCLBUTTONUP = 0x00A2;
    private const int HTMAXBUTTON = 9;

    private readonly List<string> _engineIds = new() { string.Empty };
    private bool _updatingEngines;
    private bool _allowClose;
    private bool _isPinned;
    private Color _accentColor = Color.FromRgb(0x00, 0x78, 0xD4);
    private bool _isDark;

    public event Action? SidebarToggleRequested;
    public event Action<string>? EngineSelected;
    public event Action? CaptureAreaRequested;
    public event Action? PickWindowRequested;
    public event Action? PinToggleRequested;
    public event Action? CommandPaletteRequested;
    public event Action<bool>? ActiveStateChanged;

    public MainWindow()
    {
        InitializeComponent();

        var glyphFont = new FontFamily(NativeWindowChrome.GlyphFontFamily);
        SidebarGlyph.FontFamily = glyphFont;
        CaptureGlyph.FontFamily = glyphFont;
        PinGlyph.FontFamily = glyphFont;
        PaletteGlyph.FontFamily = glyphFont;
        MinGlyph.FontFamily = glyphFont;
        MaxGlyph.FontFamily = glyphFont;
        CloseGlyph.FontFamily = glyphFont;

        EngineCombo.Items.Add("On-Device");
        EngineCombo.SelectedIndex = 0;

        NativeWindowChrome.RestoreBounds(this, "main", 1120, 760);

        SourceInitialized += OnSourceInitialized;
        StateChanged += OnWindowStateChanged;
        Activated += (_, _) => ActiveStateChanged?.Invoke(true);
        Deactivated += (_, _) => ActiveStateChanged?.Invoke(false);
        LocationChanged += (_, _) => { if (IsLoaded && WindowState == WindowState.Normal) NativeWindowChrome.SaveBounds(this, "main"); };
        SizeChanged += (_, _) => { if (IsLoaded && WindowState == WindowState.Normal) NativeWindowChrome.SaveBounds(this, "main"); };
    }

    private void OnSourceInitialized(object? sender, EventArgs e)
    {
        var source = HwndSource.FromHwnd(new WindowInteropHelper(this).Handle);
        source?.AddHook(WndProc);
        ApplyTheme(NativeWindowChrome.IsSystemDarkMode(), NativeWindowChrome.GetSystemAccentRgb());
        UpdateMaximizeChrome();
    }

    public void ApplyTheme(bool isDark, (byte R, byte G, byte B) accent)
    {
        _isDark = isDark;
        _accentColor = Color.FromRgb(accent.R, accent.G, accent.B);
        NativeWindowChrome.ApplyWindowMaterial(this, BackdropKind.Mica, isDark);

        var fg = isDark
            ? new SolidColorBrush(Color.FromRgb(0xF5, 0xF5, 0xF7))
            : new SolidColorBrush(Color.FromRgb(0x1D, 0x1D, 0x1F));

        Foreground = fg;
        AppTitleText.Foreground = fg;
        SidebarButton.Foreground = fg;
        CaptureButton.Foreground = fg;
        PaletteButton.Foreground = fg;
        MinimizeButton.Foreground = fg;
        MaximizeButton.Foreground = fg;
        CloseButton.Foreground = fg;
        DividerLine.Background = new SolidColorBrush(isDark ? Color.FromArgb(0x22, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x18, 0x00, 0x00, 0x00));
        UpdatePinVisual();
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

    public void SetPinned(bool pinned)
    {
        _isPinned = pinned;
        Topmost = pinned;
        UpdatePinVisual();
    }

    private void UpdatePinVisual()
    {
        PinGlyph.Text = _isPinned ? "\uE840" : "\uE718";
        PinButton.Foreground = _isPinned
            ? new SolidColorBrush(_accentColor)
            : (_isDark ? new SolidColorBrush(Color.FromRgb(0xF5, 0xF5, 0xF7)) : new SolidColorBrush(Color.FromRgb(0x1D, 0x1D, 0x1F)));
        PinButton.ToolTip = _isPinned ? "Unpin Window" : "Float Window on Top";
    }

    public void AllowRealClose() => _allowClose = true;

    protected override void OnClosing(CancelEventArgs e)
    {
        NativeWindowChrome.SaveBounds(this, "main");
        if (!_allowClose)
        {
            e.Cancel = true;
            Hide();
            return;
        }
        base.OnClosing(e);
    }

    private void OnWindowStateChanged(object? sender, EventArgs e)
    {
        UpdateMaximizeChrome();
        NativeWindowChrome.SaveBounds(this, "main");
    }

    private void UpdateMaximizeChrome()
    {
        bool max = WindowState == WindowState.Maximized;
        MaxGlyph.Text = max ? "\uE923" : "\uE922";
        MaximizeButton.ToolTip = max ? "Restore" : "Maximize";
        RootGrid.Margin = max ? new Thickness(7) : new Thickness(0);
    }

    private void ToggleMaximize()
    {
        WindowState = WindowState == WindowState.Maximized ? WindowState.Normal : WindowState.Maximized;
    }

    // Native Windows 11 Snap Layouts support on Maximize button hover
    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg == WM_NCHITTEST && NativeWindowChrome.IsWindows11 && MaximizeButton.IsVisible)
        {
            int x = (short)(lParam.ToInt64() & 0xFFFF);
            int y = (short)((lParam.ToInt64() >> 16) & 0xFFFF);
            try
            {
                Point topLeft = MaximizeButton.PointToScreen(new Point(0, 0));
                Point bottomRight = MaximizeButton.PointToScreen(new Point(MaximizeButton.ActualWidth, MaximizeButton.ActualHeight));
                if (x >= topLeft.X && x <= bottomRight.X && y >= topLeft.Y && y <= bottomRight.Y)
                {
                    handled = true;
                    return new IntPtr(HTMAXBUTTON);
                }
            }
            catch
            {
            }
        }
        else if (msg == WM_NCLBUTTONDOWN && wParam.ToInt32() == HTMAXBUTTON)
        {
            handled = true;
            return IntPtr.Zero;
        }
        else if (msg == WM_NCLBUTTONUP && wParam.ToInt32() == HTMAXBUTTON)
        {
            handled = true;
            ToggleMaximize();
            return IntPtr.Zero;
        }

        return IntPtr.Zero;
    }

    private void SidebarButton_Click(object sender, RoutedEventArgs e) => SidebarToggleRequested?.Invoke();

    private void EngineCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_updatingEngines) return;
        int idx = EngineCombo.SelectedIndex;
        string id = (idx >= 0 && idx < _engineIds.Count) ? _engineIds[idx] : string.Empty;
        EngineSelected?.Invoke(id);
    }

    private void CaptureButton_Click(object sender, RoutedEventArgs e) => CaptureAreaRequested?.Invoke();

    private void CaptureButton_RightClick(object sender, MouseButtonEventArgs e)
    {
        if (CaptureContextMenu != null)
        {
            CaptureContextMenu.PlacementTarget = CaptureButton;
            CaptureContextMenu.IsOpen = true;
        }
    }

    private void CaptureAreaMenu_Click(object sender, RoutedEventArgs e) => CaptureAreaRequested?.Invoke();
    private void PickWindowMenu_Click(object sender, RoutedEventArgs e) => PickWindowRequested?.Invoke();
    private void PinButton_Click(object sender, RoutedEventArgs e) => PinToggleRequested?.Invoke();
    private void PaletteButton_Click(object sender, RoutedEventArgs e) => CommandPaletteRequested?.Invoke();
    private void MinimizeButton_Click(object sender, RoutedEventArgs e) => WindowState = WindowState.Minimized;
    private void MaximizeButton_Click(object sender, RoutedEventArgs e) => ToggleMaximize();
    private void CloseButton_Click(object sender, RoutedEventArgs e) => Close();
}
