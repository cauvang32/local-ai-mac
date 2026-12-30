using System;
using System.Collections.Generic;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace LocalAI;

public sealed class CaptureTargetItem
{
    public string Title { get; init; } = string.Empty;
    public string Subtitle { get; init; } = string.Empty;
    public bool IsDisplay { get; init; }
    public IntPtr WindowHandle { get; init; }
    public System.Drawing.Rectangle DisplayBounds { get; init; }
    public ImageSource? Thumbnail { get; init; }
}

public partial class WindowPickerWindow : Window
{
    private readonly Func<List<CaptureTargetItem>> _loader;
    public CaptureTargetItem? SelectedTarget { get; private set; }

    public WindowPickerWindow(Func<List<CaptureTargetItem>> loader)
    {
        InitializeComponent();
        _loader = loader;

        SourceInitialized += (_, _) =>
        {
            bool dark = NativeWindowChrome.IsSystemDarkMode();
            Foreground = dark ? Brushes.White : new SolidColorBrush(Color.FromRgb(0x1D, 0x1D, 0x1F));
            NativeWindowChrome.ApplyWindowMaterial(this, BackdropKind.Acrylic, dark);
            if (!NativeWindowChrome.IsWindows11_22H2OrNewer)
            {
                Background = dark
                    ? new SolidColorBrush(Color.FromRgb(0x1E, 0x1E, 0x22))
                    : new SolidColorBrush(Color.FromRgb(0xF5, 0xF5, 0xF8));
            }
        };

        Loaded += (_, _) => LoadTargets();
    }

    private void LoadTargets()
    {
        TargetsList.ItemsSource = _loader();
    }

    private void Refresh_Click(object sender, RoutedEventArgs e) => LoadTargets();

    private void TargetCard_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && btn.Tag is CaptureTargetItem item)
        {
            SelectedTarget = item;
            DialogResult = true;
            Close();
        }
    }

    private void Cancel_Click(object sender, RoutedEventArgs e)
    {
        SelectedTarget = null;
        DialogResult = false;
        Close();
    }

    private void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape)
        {
            SelectedTarget = null;
            DialogResult = false;
            Close();
        }
    }
}
