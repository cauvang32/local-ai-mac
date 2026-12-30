using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using Microsoft.Win32;
using Windows.UI.ViewManagement;

namespace LocalAI;

public enum BackdropKind
{
    Mica,
    Acrylic,
    Solid,
}

public sealed class SavedWindowBounds
{
    public double Left { get; set; }
    public double Top { get; set; }
    public double Width { get; set; }
    public double Height { get; set; }
    public bool Maximized { get; set; }
}

public static class NativeWindowChrome
{
    private const int DWMWA_USE_IMMERSIVE_DARK_MODE_BEFORE_20H1 = 19;
    private const int DWMWA_USE_IMMERSIVE_DARK_MODE = 20;
    private const int DWMWA_WINDOW_CORNER_PREFERENCE = 33;
    private const int DWMWA_SYSTEMBACKDROP_TYPE = 38;
    private const int DWMWA_MICA_EFFECT = 1029;

    private const int DWMWCP_ROUND = 2;
    private const int DWMSBT_MAINWINDOW = 2;      // Mica
    private const int DWMSBT_TRANSIENTWINDOW = 3; // Acrylic

    private const int WCA_ACCENT_POLICY = 19;
    private const int ACCENT_DISABLED = 0;
    private const int ACCENT_ENABLE_BLURBEHIND = 3;
    private const int ACCENT_ENABLE_ACRYLICBLURBEHIND = 4;

    private const int GWL_EXSTYLE = -20;
    private const int WS_EX_TOOLWINDOW = 0x00000080;

    private static readonly string WindowStatePath = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "LocalAI",
        "window-state.json"
    );

    public static int OsBuildNumber => Environment.OSVersion.Version.Build;
    public static bool IsWindows11 => OsBuildNumber >= 22000;
    public static bool IsWindows11_22H2OrNewer => OsBuildNumber >= 22621;

    public static string GlyphFontFamily => IsWindows11 ? "Segoe Fluent Icons" : "Segoe MDL2 Assets";

    public static bool IsSystemDarkMode()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
            if (key?.GetValue("AppsUseLightTheme") is int v)
            {
                return v == 0;
            }
        }
        catch
        {
            // Fallback to WinRT UISettings
        }

        try
        {
            var ui = new UISettings();
            var bg = ui.GetColorValue(UIColorType.Background);
            return bg.R < 128 && bg.G < 128 && bg.B < 128;
        }
        catch
        {
            return false;
        }
    }

    public static bool IsTransparencyEnabled()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
            if (key?.GetValue("EnableTransparency") is int v)
            {
                return v != 0;
            }
        }
        catch
        {
        }
        return true;
    }

    public static (byte R, byte G, byte B) GetSystemAccentRgb()
    {
        try
        {
            var ui = new UISettings();
            var accent = ui.GetColorValue(UIColorType.Accent);
            return (accent.R, accent.G, accent.B);
        }
        catch
        {
            return (0, 120, 212); // Fluent blue default
        }
    }

    public static void ApplyWindowMaterial(Window window, BackdropKind kind, bool isDark)
    {
        var hwnd = new WindowInteropHelper(window).Handle;
        if (hwnd == IntPtr.Zero)
        {
            return;
        }

        // 1. Immersive dark mode (Windows 10 1903+ and Windows 11)
        int darkVal = isDark ? 1 : 0;
        int darkAttr = OsBuildNumber >= 18985
            ? DWMWA_USE_IMMERSIVE_DARK_MODE
            : DWMWA_USE_IMMERSIVE_DARK_MODE_BEFORE_20H1;
        _ = DwmSetWindowAttribute(hwnd, darkAttr, ref darkVal, sizeof(int));

        // 2. Native rounded corners on Windows 11
        if (IsWindows11)
        {
            int corner = DWMWCP_ROUND;
            _ = DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, ref corner, sizeof(int));
        }

        bool transparency = IsTransparencyEnabled() && kind != BackdropKind.Solid;

        // 3. Backdrop material: Win11 22H2+ DWM Mica/Acrylic -> Win11 21H2 Mica -> Win10 Acrylic
        if (IsWindows11_22H2OrNewer && transparency)
        {
            var margins = new MARGINS { cxLeftWidth = -1, cxRightWidth = -1, cyTopHeight = -1, cyBottomHeight = -1 };
            _ = DwmExtendFrameIntoClientArea(hwnd, ref margins);
            int backdropType = kind == BackdropKind.Acrylic ? DWMSBT_TRANSIENTWINDOW : DWMSBT_MAINWINDOW;
            _ = DwmSetWindowAttribute(hwnd, DWMWA_SYSTEMBACKDROP_TYPE, ref backdropType, sizeof(int));
            window.Background = Brushes.Transparent;
        }
        else if (IsWindows11 && transparency)
        {
            var margins = new MARGINS { cxLeftWidth = -1, cxRightWidth = -1, cyTopHeight = -1, cyBottomHeight = -1 };
            _ = DwmExtendFrameIntoClientArea(hwnd, ref margins);
            if (kind == BackdropKind.Acrylic)
            {
                ApplyWin10Acrylic(hwnd, isDark, enable: true);
            }
            else
            {
                int mica = 1;
                _ = DwmSetWindowAttribute(hwnd, DWMWA_MICA_EFFECT, ref mica, sizeof(int));
            }
            window.Background = Brushes.Transparent;
        }
        else if (transparency && kind == BackdropKind.Acrylic)
        {
            // Windows 10 Acrylic blur-behind on floating HUD
            ApplyWin10Acrylic(hwnd, isDark, enable: true);
            window.Background = Brushes.Transparent;
        }
        else
        {
            // Crisp Fluent solid backdrop for Windows 10 Main Window or Transparency-Off mode
            ApplyWin10Acrylic(hwnd, isDark, enable: false);
            window.Background = new SolidColorBrush(isDark
                ? Color.FromRgb(0x1E, 0x1E, 0x22)
                : Color.FromRgb(0xF3, 0xF3, 0xF6));
        }
    }

    public static void SetToolWindowStyle(Window window)
    {
        var hwnd = new WindowInteropHelper(window).Handle;
        if (hwnd == IntPtr.Zero) return;
        int ex = GetWindowLong(hwnd, GWL_EXSTYLE);
        _ = SetWindowLong(hwnd, GWL_EXSTYLE, ex | WS_EX_TOOLWINDOW);
    }

    public static void EnableWindowDropShadow(Window window)
    {
        var hwnd = new WindowInteropHelper(window).Handle;
        if (hwnd == IntPtr.Zero) return;
        var margins = new MARGINS { cxLeftWidth = 1, cxRightWidth = 1, cyTopHeight = 1, cyBottomHeight = 1 };
        _ = DwmExtendFrameIntoClientArea(hwnd, ref margins);
    }

    private static void ApplyWin10Acrylic(IntPtr hwnd, bool isDark, bool enable)
    {
        try
        {
            var policy = new AccentPolicy
            {
                AccentState = enable ? ACCENT_ENABLE_ACRYLICBLURBEHIND : ACCENT_DISABLED,
                AccentFlags = 2,
                // ABGR hex: subtle translucent dark or light tint
                GradientColor = isDark ? 0xCC1C1C20u : 0xD8F5F5F8u,
            };
            int size = Marshal.SizeOf<AccentPolicy>();
            IntPtr ptr = Marshal.AllocHGlobal(size);
            try
            {
                Marshal.StructureToPtr(policy, ptr, false);
                var data = new WindowCompositionAttributeData
                {
                    Attribute = WCA_ACCENT_POLICY,
                    SizeOfData = size,
                    Data = ptr,
                };
                _ = SetWindowCompositionAttribute(hwnd, ref data);
            }
            finally
            {
                Marshal.FreeHGlobal(ptr);
            }
        }
        catch
        {
            // Older/sandboxed Windows builds without undocumented WCA support fall back safely
        }
    }

    public static void RestoreBounds(Window window, string key, double defaultW, double defaultH)
    {
        var dict = LoadBoundsMap();
        if (dict.TryGetValue(key, out var b) && b.Width >= 320 && b.Height >= 220)
        {
            Rect workArea = GetWorkAreaContaining(b.Left + b.Width / 2.0, b.Top + b.Height / 2.0);
            double w = Math.Min(b.Width, workArea.Width);
            double h = Math.Min(b.Height, workArea.Height);
            double left = Math.Clamp(b.Left, workArea.Left, Math.Max(workArea.Left, workArea.Right - w));
            double top = Math.Clamp(b.Top, workArea.Top, Math.Max(workArea.Top, workArea.Bottom - h));
            window.WindowStartupLocation = WindowStartupLocation.Manual;
            window.Left = left;
            window.Top = top;
            window.Width = w;
            window.Height = h;
            if (b.Maximized && window.ResizeMode != ResizeMode.NoResize)
            {
                window.WindowState = WindowState.Maximized;
            }
            return;
        }

        window.Width = defaultW;
        window.Height = defaultH;
        window.WindowStartupLocation = WindowStartupLocation.CenterScreen;
    }

    public static void SaveBounds(Window window, string key)
    {
        try
        {
            var dict = LoadBoundsMap();
            var rect = window.WindowState == WindowState.Normal
                ? new Rect(window.Left, window.Top, window.Width, window.Height)
                : window.RestoreBounds;
            if (rect.Width < 200 || rect.Height < 150) return;

            dict[key] = new SavedWindowBounds
            {
                Left = rect.Left,
                Top = rect.Top,
                Width = rect.Width,
                Height = rect.Height,
                Maximized = window.WindowState == WindowState.Maximized,
            };

            Directory.CreateDirectory(Path.GetDirectoryName(WindowStatePath)!);
            File.WriteAllText(WindowStatePath, JsonSerializer.Serialize(dict, new JsonSerializerOptions { WriteIndented = true }));
        }
        catch
        {
        }
    }

    public static Rect GetWorkAreaForCursor(Visual referenceVisual)
    {
        GetCursorPos(out var pt);
        var screen = System.Windows.Forms.Screen.FromPoint(new System.Drawing.Point(pt.X, pt.Y));
        var wa = screen.WorkingArea;
        var source = PresentationSource.FromVisual(referenceVisual);
        double dpiX = source?.CompositionTarget?.TransformFromDevice.M11 ?? 1.0;
        double dpiY = source?.CompositionTarget?.TransformFromDevice.M22 ?? 1.0;
        return new Rect(wa.Left * dpiX, wa.Top * dpiY, wa.Width * dpiX, wa.Height * dpiY);
    }

    private static Rect GetWorkAreaContaining(double dipX, double dipY)
    {
        var vRect = new Rect(
            SystemParameters.VirtualScreenLeft,
            SystemParameters.VirtualScreenTop,
            SystemParameters.VirtualScreenWidth,
            SystemParameters.VirtualScreenHeight
        );
        if (vRect.Contains(dipX, dipY))
        {
            return vRect;
        }
        return SystemParameters.WorkArea;
    }

    private static Dictionary<string, SavedWindowBounds> LoadBoundsMap()
    {
        try
        {
            if (File.Exists(WindowStatePath))
            {
                var parsed = JsonSerializer.Deserialize<Dictionary<string, SavedWindowBounds>>(File.ReadAllText(WindowStatePath));
                if (parsed != null) return parsed;
            }
        }
        catch
        {
        }
        return new Dictionary<string, SavedWindowBounds>();
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MARGINS
    {
        public int cxLeftWidth;
        public int cxRightWidth;
        public int cyTopHeight;
        public int cyBottomHeight;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct AccentPolicy
    {
        public int AccentState;
        public int AccentFlags;
        public uint GradientColor;
        public int AnimationId;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct WindowCompositionAttributeData
    {
        public int Attribute;
        public IntPtr Data;
        public int SizeOfData;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct POINT
    {
        public int X;
        public int Y;
    }

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int dwAttribute, ref int pvAttribute, int cbAttribute);

    [DllImport("dwmapi.dll")]
    private static extern int DwmExtendFrameIntoClientArea(IntPtr hwnd, ref MARGINS pMarInset);

    [DllImport("user32.dll")]
    private static extern int SetWindowCompositionAttribute(IntPtr hwnd, ref WindowCompositionAttributeData data);

    [DllImport("user32.dll")]
    private static extern int GetWindowLong(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll")]
    private static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);

    [DllImport("user32.dll")]
    private static extern bool GetCursorPos(out POINT lpPoint);
}
