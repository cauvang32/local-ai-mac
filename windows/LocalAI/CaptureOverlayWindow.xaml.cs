using System;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Drawing = System.Drawing;

namespace LocalAI;

public partial class CaptureOverlayWindow : Window
{
    private readonly Drawing.Rectangle _virtualBoundsPx;
    private bool _dragging;
    private Point _startDip;
    private Point _currentDip;
    private Point _startScreenPx;
    private Point _currentScreenPx;

    public Drawing.Rectangle? SelectedPhysicalRect { get; private set; }

    public CaptureOverlayWindow(Drawing.Bitmap frozenDesktop, Drawing.Rectangle virtualBoundsPx, Color accentColor)
    {
        InitializeComponent();
        _virtualBoundsPx = virtualBoundsPx;
        SelectionBorder.BorderBrush = new SolidColorBrush(accentColor);
        FrozenImage.Source = BitmapToImageSource(frozenDesktop);

        Loaded += (_, _) =>
        {
            IntPtr hwnd = new WindowInteropHelper(this).Handle;
            // Position across the full virtual screen in exact physical pixels (handles mixed-DPI monitors cleanly)
            SetWindowPos(
                hwnd,
                new IntPtr(-1), // HWND_TOPMOST
                _virtualBoundsPx.Left,
                _virtualBoundsPx.Top,
                _virtualBoundsPx.Width,
                _virtualBoundsPx.Height,
                SWP_SHOWWINDOW
            );
            UpdateDimMask(Rect.Empty);
            Activate();
            Focus();
        };
    }

    private static BitmapSource BitmapToImageSource(Drawing.Bitmap bmp)
    {
        IntPtr hBitmap = bmp.GetHbitmap();
        try
        {
            var src = Imaging.CreateBitmapSourceFromHBitmap(
                hBitmap,
                IntPtr.Zero,
                Int32Rect.Empty,
                BitmapSizeOptions.FromEmptyOptions()
            );
            src.Freeze();
            return src;
        }
        finally
        {
            DeleteObject(hBitmap);
        }
    }

    private void UpdateDimMask(Rect cutoutDip)
    {
        var full = new RectangleGeometry(new Rect(0, 0, Math.Max(1, ActualWidth), Math.Max(1, ActualHeight)));
        if (cutoutDip.IsEmpty || cutoutDip.Width < 2 || cutoutDip.Height < 2)
        {
            DimMask.Data = full;
            return;
        }
        var cut = new RectangleGeometry(cutoutDip);
        DimMask.Data = new CombinedGeometry(GeometryCombineMode.Exclude, full, cut);
    }

    private void Window_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        _dragging = true;
        _startDip = e.GetPosition(RootGrid);
        _currentDip = _startDip;
        _startScreenPx = PointToScreen(e.GetPosition(this));
        _currentScreenPx = _startScreenPx;
        HintPill.Visibility = Visibility.Collapsed;
        CaptureMouse();
        UpdateVisualSelection();
    }

    private void Window_MouseMove(object sender, MouseEventArgs e)
    {
        if (!_dragging) return;
        _currentDip = e.GetPosition(RootGrid);
        _currentScreenPx = PointToScreen(e.GetPosition(this));
        UpdateVisualSelection();
    }

    private void Window_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (!_dragging) return;
        _dragging = false;
        ReleaseMouseCapture();
        _currentScreenPx = PointToScreen(e.GetPosition(this));

        int left = (int)Math.Round(Math.Min(_startScreenPx.X, _currentScreenPx.X));
        int top = (int)Math.Round(Math.Min(_startScreenPx.Y, _currentScreenPx.Y));
        int right = (int)Math.Round(Math.Max(_startScreenPx.X, _currentScreenPx.X));
        int bottom = (int)Math.Round(Math.Max(_startScreenPx.Y, _currentScreenPx.Y));

        int relX = Math.Clamp(left - _virtualBoundsPx.Left, 0, _virtualBoundsPx.Width);
        int relY = Math.Clamp(top - _virtualBoundsPx.Top, 0, _virtualBoundsPx.Height);
        int w = Math.Clamp(right - left, 0, _virtualBoundsPx.Width - relX);
        int h = Math.Clamp(bottom - top, 0, _virtualBoundsPx.Height - relY);

        if (w >= 8 && h >= 8)
        {
            SelectedPhysicalRect = new Drawing.Rectangle(relX, relY, w, h);
        }
        Close();
    }

    private void Window_MouseRightButtonDown(object sender, MouseButtonEventArgs e)
    {
        SelectedPhysicalRect = null;
        Close();
    }

    private void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape)
        {
            SelectedPhysicalRect = null;
            Close();
        }
    }

    private void UpdateVisualSelection()
    {
        double x = Math.Min(_startDip.X, _currentDip.X);
        double y = Math.Min(_startDip.Y, _currentDip.Y);
        double w = Math.Abs(_currentDip.X - _startDip.X);
        double h = Math.Abs(_currentDip.Y - _startDip.Y);

        int pxW = (int)Math.Round(Math.Abs(_currentScreenPx.X - _startScreenPx.X));
        int pxH = (int)Math.Round(Math.Abs(_currentScreenPx.Y - _startScreenPx.Y));

        if (w < 2 || h < 2)
        {
            SelectionBorder.Visibility = Visibility.Collapsed;
            SizeBadge.Visibility = Visibility.Collapsed;
            UpdateDimMask(Rect.Empty);
            return;
        }

        SelectionBorder.Visibility = Visibility.Visible;
        Canvas.SetLeft(SelectionBorder, x);
        Canvas.SetTop(SelectionBorder, y);
        SelectionBorder.Width = w;
        SelectionBorder.Height = h;

        SizeBadge.Visibility = Visibility.Visible;
        SizeText.Text = $"{pxW} × {pxH} px";
        double badgeTop = y >= 32 ? y - 28 : y + h + 6;
        Canvas.SetLeft(SizeBadge, Math.Max(8, x));
        Canvas.SetTop(SizeBadge, Math.Max(8, badgeTop));

        UpdateDimMask(new Rect(x, y, w, h));
    }

    private const uint SWP_SHOWWINDOW = 0x0040;

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);

    [DllImport("gdi32.dll")]
    private static extern bool DeleteObject(IntPtr hObject);
}
