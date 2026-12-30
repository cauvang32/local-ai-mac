using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Drawing = System.Drawing;
using Drawing2D = System.Drawing.Drawing2D;
using DrawingImaging = System.Drawing.Imaging;
using Forms = System.Windows.Forms;

namespace LocalAI;

public readonly record struct ScreenCaptureResult(bool Ok, string DataUrl, string Error, bool Cancelled);

public sealed class ScreenCaptureManager
{
    public async Task<ScreenCaptureResult> CaptureInteractiveAreaAsync(IEnumerable<Window> hideWindows)
    {
        var hidden = new List<Window>();
        foreach (var w in hideWindows)
        {
            if (w.IsVisible)
            {
                hidden.Add(w);
                w.Hide();
            }
        }

        // Wait briefly for DWM compositor to settle after hiding Local AI windows
        await Task.Delay(110);

        Drawing.Rectangle vBounds = Forms.SystemInformation.VirtualScreen;
        if (vBounds.Width <= 0 || vBounds.Height <= 0)
        {
            RestoreWindows(hidden);
            return new ScreenCaptureResult(false, string.Empty, "No active display detected.", false);
        }

        using var desktopBmp = new Drawing.Bitmap(vBounds.Width, vBounds.Height, DrawingImaging.PixelFormat.Format32bppArgb);
        using (var g = Drawing.Graphics.FromImage(desktopBmp))
        {
            g.CopyFromScreen(
                vBounds.Left,
                vBounds.Top,
                0,
                0,
                vBounds.Size,
                Drawing.CopyPixelOperation.SourceCopy | Drawing.CopyPixelOperation.CaptureBlt
            );
        }

        var (r, gCol, b) = NativeWindowChrome.GetSystemAccentRgb();
        var overlay = new CaptureOverlayWindow(desktopBmp, vBounds, Color.FromRgb(r, gCol, b));
        overlay.ShowDialog();

        Drawing.Rectangle? sel = overlay.SelectedPhysicalRect;
        if (sel == null || sel.Value.Width < 4 || sel.Value.Height < 4)
        {
            RestoreWindows(hidden);
            return new ScreenCaptureResult(false, string.Empty, string.Empty, true);
        }

        try
        {
            using var cropped = desktopBmp.Clone(sel.Value, DrawingImaging.PixelFormat.Format32bppArgb);
            string dataUrl = EncodeResizedPngDataUrl(cropped, maxDim: 1600);
            return new ScreenCaptureResult(true, dataUrl, string.Empty, false);
        }
        catch (Exception ex)
        {
            return new ScreenCaptureResult(false, string.Empty, $"Capture failed: {ex.Message}", false);
        }
    }

    public async Task<ScreenCaptureResult> CaptureWithWindowPickerAsync(IEnumerable<Window> hideWindows)
    {
        var hidden = new List<Window>();
        foreach (var w in hideWindows)
        {
            if (w.IsVisible)
            {
                hidden.Add(w);
                w.Hide();
            }
        }
        await Task.Delay(80);

        var picker = new WindowPickerWindow(EnumerateCaptureTargets);
        bool? accepted = picker.ShowDialog();
        var target = picker.SelectedTarget;

        if (accepted != true || target == null)
        {
            RestoreWindows(hidden);
            return new ScreenCaptureResult(false, string.Empty, string.Empty, true);
        }

        await Task.Delay(60);

        try
        {
            using var bmp = target.IsDisplay
                ? CaptureDisplayBitmap(target.DisplayBounds)
                : CaptureWindowBitmap(target.WindowHandle);
            if (bmp == null)
            {
                RestoreWindows(hidden);
                return new ScreenCaptureResult(false, string.Empty, "Could not capture the selected window.", false);
            }
            string dataUrl = EncodeResizedPngDataUrl(bmp, maxDim: 1600);
            return new ScreenCaptureResult(true, dataUrl, string.Empty, false);
        }
        catch (Exception ex)
        {
            RestoreWindows(hidden);
            return new ScreenCaptureResult(false, string.Empty, $"Window capture failed: {ex.Message}", false);
        }
    }

    private static void RestoreWindows(List<Window> hidden)
    {
        foreach (var w in hidden)
        {
            try
            {
                w.Show();
            }
            catch
            {
            }
        }
    }

    private static List<CaptureTargetItem> EnumerateCaptureTargets()
    {
        var items = new List<CaptureTargetItem>();

        // 1. All physical displays
        int idx = 1;
        foreach (var screen in Forms.Screen.AllScreens)
        {
            using var bmp = CaptureDisplayBitmap(screen.Bounds);
            items.Add(new CaptureTargetItem
            {
                Title = screen.Primary ? $"Display {idx} (Primary)" : $"Display {idx}",
                Subtitle = $"{screen.Bounds.Width} × {screen.Bounds.Height}",
                IsDisplay = true,
                DisplayBounds = screen.Bounds,
                Thumbnail = bmp != null ? MakeThumbnail(bmp, 320, 200) : null,
            });
            idx++;
        }

        // 2. All visible non-cloaked top-level windows
        int selfPid = Environment.ProcessId;
        EnumWindows((hwnd, lParam) =>
        {
            if (!IsWindowVisible(hwnd) || IsIconic(hwnd)) return true;

            _ = GetWindowThreadProcessId(hwnd, out uint pid);
            if (pid == (uint)selfPid) return true;

            int cloaked = 0;
            if (DwmGetWindowAttribute(hwnd, DWMWA_CLOAKED, out cloaked, sizeof(int)) == 0 && cloaked != 0)
            {
                return true;
            }

            int len = GetWindowTextLength(hwnd);
            if (len <= 0) return true;
            var sb = new StringBuilder(len + 1);
            _ = GetWindowText(hwnd, sb, sb.Capacity);
            string title = sb.ToString().Trim();
            if (string.IsNullOrEmpty(title) || title == "Program Manager") return true;

            if (!GetWindowRect(hwnd, out RECT rect)) return true;
            int w = rect.Right - rect.Left;
            int h = rect.Bottom - rect.Top;
            if (w < 120 || h < 80) return true;

            string procName = string.Empty;
            try
            {
                using var p = Process.GetProcessById((int)pid);
                procName = p.ProcessName;
            }
            catch
            {
            }

            using var bmp = CaptureWindowBitmap(hwnd);
            if (bmp == null) return true;

            items.Add(new CaptureTargetItem
            {
                Title = title,
                Subtitle = string.IsNullOrEmpty(procName) ? $"{w} × {h}" : $"{procName} · {w} × {h}",
                IsDisplay = false,
                WindowHandle = hwnd,
                Thumbnail = MakeThumbnail(bmp, 320, 200),
            });
            return true;
        }, IntPtr.Zero);

        return items;
    }

    private static Drawing.Bitmap? CaptureDisplayBitmap(Drawing.Rectangle bounds)
    {
        if (bounds.Width <= 0 || bounds.Height <= 0) return null;
        var bmp = new Drawing.Bitmap(bounds.Width, bounds.Height, DrawingImaging.PixelFormat.Format32bppArgb);
        using var g = Drawing.Graphics.FromImage(bmp);
        g.CopyFromScreen(
            bounds.Left,
            bounds.Top,
            0,
            0,
            bounds.Size,
            Drawing.CopyPixelOperation.SourceCopy | Drawing.CopyPixelOperation.CaptureBlt
        );
        return bmp;
    }

    private static Drawing.Bitmap? CaptureWindowBitmap(IntPtr hwnd)
    {
        if (!GetWindowRect(hwnd, out RECT rect)) return null;
        int w = rect.Right - rect.Left;
        int h = rect.Bottom - rect.Top;
        if (w <= 0 || h <= 0) return null;

        var bmp = new Drawing.Bitmap(w, h, DrawingImaging.PixelFormat.Format32bppArgb);
        using var g = Drawing.Graphics.FromImage(bmp);
        IntPtr hdc = g.GetHdc();
        bool ok;
        try
        {
            // PW_RENDERFULLCONTENT (2) captures DirectComposition/Chrome/Edge/UWP windows cleanly on Win10/11
            ok = PrintWindow(hwnd, hdc, PW_RENDERFULLCONTENT);
            if (!ok)
            {
                ok = PrintWindow(hwnd, hdc, 0);
            }
        }
        finally
        {
            g.ReleaseHdc(hdc);
        }

        if (!ok)
        {
            g.CopyFromScreen(rect.Left, rect.Top, 0, 0, new Drawing.Size(w, h), Drawing.CopyPixelOperation.SourceCopy);
        }
        return bmp;
    }

    private static ImageSource MakeThumbnail(Drawing.Bitmap source, int maxW, int maxH)
    {
        double scale = Math.Min(1.0, Math.Min((double)maxW / source.Width, (double)maxH / source.Height));
        int tw = Math.Max(1, (int)Math.Round(source.Width * scale));
        int th = Math.Max(1, (int)Math.Round(source.Height * scale));
        using var thumb = new Drawing.Bitmap(tw, th, DrawingImaging.PixelFormat.Format32bppArgb);
        using (var g = Drawing.Graphics.FromImage(thumb))
        {
            g.InterpolationMode = Drawing2D.InterpolationMode.HighQualityBicubic;
            g.DrawImage(source, 0, 0, tw, th);
        }
        IntPtr hBitmap = thumb.GetHbitmap();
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

    public static string EncodeResizedPngDataUrl(Drawing.Bitmap source, int maxDim = 1600)
    {
        Drawing.Bitmap target = source;
        bool disposeTarget = false;

        int maxSide = Math.Max(source.Width, source.Height);
        if (maxSide > maxDim)
        {
            double scale = (double)maxDim / maxSide;
            int nw = Math.Max(1, (int)Math.Round(source.Width * scale));
            int nh = Math.Max(1, (int)Math.Round(source.Height * scale));
            target = new Drawing.Bitmap(nw, nh, DrawingImaging.PixelFormat.Format32bppArgb);
            disposeTarget = true;
            using var g = Drawing.Graphics.FromImage(target);
            g.InterpolationMode = Drawing2D.InterpolationMode.HighQualityBicubic;
            g.SmoothingMode = Drawing2D.SmoothingMode.HighQuality;
            g.PixelOffsetMode = Drawing2D.PixelOffsetMode.HighQuality;
            g.DrawImage(source, 0, 0, nw, nh);
        }

        try
        {
            using var ms = new MemoryStream();
            target.Save(ms, DrawingImaging.ImageFormat.Png);
            return "data:image/png;base64," + Convert.ToBase64String(ms.ToArray());
        }
        finally
        {
            if (disposeTarget) target.Dispose();
        }
    }

    public static string EncodeBitmapSourceToPngDataUrl(BitmapSource source, int maxDim = 1600)
    {
        BitmapSource frame = source;
        int maxSide = Math.Max(frame.PixelWidth, frame.PixelHeight);
        if (maxSide > maxDim)
        {
            double scale = (double)maxDim / maxSide;
            var transformed = new TransformedBitmap(frame, new ScaleTransform(scale, scale));
            transformed.Freeze();
            frame = transformed;
        }
        var enc = new PngBitmapEncoder();
        enc.Frames.Add(BitmapFrame.Create(frame));
        using var ms = new MemoryStream();
        enc.Save(ms);
        return "data:image/png;base64," + Convert.ToBase64String(ms.ToArray());
    }

    private const int DWMWA_CLOAKED = 14;
    private const uint PW_RENDERFULLCONTENT = 0x00000002;

    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    private struct RECT
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

    [DllImport("user32.dll")]
    private static extern int GetWindowTextLength(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll")]
    private static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll")]
    private static extern bool PrintWindow(IntPtr hwnd, IntPtr hdcBlt, uint nFlags);

    [DllImport("dwmapi.dll")]
    private static extern int DwmGetWindowAttribute(IntPtr hwnd, int dwAttribute, out int pvAttribute, int cbAttribute);

    [DllImport("gdi32.dll")]
    private static extern bool DeleteObject(IntPtr hObject);
}
