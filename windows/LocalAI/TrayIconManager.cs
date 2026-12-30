using System;
using System.IO;
using System.Runtime.InteropServices;
using Drawing = System.Drawing;
using Drawing2D = System.Drawing.Drawing2D;
using Forms = System.Windows.Forms;

namespace LocalAI;

public sealed class TrayIconManager : IDisposable
{
    private readonly Forms.NotifyIcon _notifyIcon;
    private readonly Forms.ToolStripMenuItem _statusItem;
    private readonly Forms.ToolStripMenuItem _pinItem;
    private Drawing.Icon? _ownedIcon;

    public event Action? OpenMainRequested;
    public event Action? QuickHudRequested;
    public event Action? CaptureAreaRequested;
    public event Action? PickWindowRequested;
    public event Action? HeadlessOcrRequested;
    public event Action? WritingToolsRequested;
    public event Action? TogglePinRequested;
    public event Action? OpenSettingsRequested;
    public event Action? QuitRequested;

    public TrayIconManager()
    {
        _ownedIcon = LoadOrCreateTrayIcon();

        var menu = new Forms.ContextMenuStrip();

        _statusItem = new Forms.ToolStripMenuItem("Local AI — Starting…") { Enabled = false };
        menu.Items.Add(_statusItem);
        menu.Items.Add(new Forms.ToolStripSeparator());

        menu.Items.Add("Quick Ask HUD (Ctrl+Alt+Space)", null, (_, _) => QuickHudRequested?.Invoke());
        menu.Items.Add("Capture Screen to HUD (Alt+Shift+S)", null, (_, _) => CaptureAreaRequested?.Invoke());
        menu.Items.Add("Pick Window or Display…", null, (_, _) => PickWindowRequested?.Invoke());
        menu.Items.Add("Scan Area to Clipboard (Ctrl+Alt+Shift+O)", null, (_, _) => HeadlessOcrRequested?.Invoke());
        menu.Items.Add("Writing Tools (Ctrl+Alt+Shift+W)", null, (_, _) => WritingToolsRequested?.Invoke());
        menu.Items.Add(new Forms.ToolStripSeparator());

        _pinItem = new Forms.ToolStripMenuItem("Float Main Window on Top", null, (_, _) => TogglePinRequested?.Invoke())
        {
            CheckOnClick = false,
        };
        menu.Items.Add(_pinItem);
        menu.Items.Add("Open Local AI", null, (_, _) => OpenMainRequested?.Invoke());
        menu.Items.Add("Settings…", null, (_, _) => OpenSettingsRequested?.Invoke());
        menu.Items.Add(new Forms.ToolStripSeparator());
        menu.Items.Add("Quit Local AI", null, (_, _) => QuitRequested?.Invoke());

        _notifyIcon = new Forms.NotifyIcon
        {
            Icon = _ownedIcon,
            Text = "Local AI",
            ContextMenuStrip = menu,
            Visible = true,
        };
        _notifyIcon.DoubleClick += (_, _) => OpenMainRequested?.Invoke();
    }

    public void UpdateStatusLabel(string label)
    {
        _statusItem.Text = $"Local AI — {label}";
        string tip = $"Local AI ({label})";
        _notifyIcon.Text = tip.Length > 63 ? tip[..63] : tip;
    }

    public void UpdatePinState(bool pinned)
    {
        _pinItem.Checked = pinned;
    }

    public void ShowNotification(string title, string body)
    {
        string cleanBody = (body ?? string.Empty).Replace("\r", " ").Replace("\n", " ").Trim();
        if (cleanBody.Length > 200) cleanBody = cleanBody[..197] + "…";
        if (string.IsNullOrEmpty(cleanBody)) cleanBody = "Done";
        _notifyIcon.ShowBalloonTip(3500, title, cleanBody, Forms.ToolTipIcon.None);
    }

    private static Drawing.Icon LoadOrCreateTrayIcon()
    {
        try
        {
            string exePath = ShellIntegration.ExecutablePath;
            if (File.Exists(exePath))
            {
                var extracted = Drawing.Icon.ExtractAssociatedIcon(exePath);
                if (extracted != null) return extracted;
            }
        }
        catch
        {
        }

        // Crisp programmatic fallback matching icon.svg gradient badge
        using var bmp = new Drawing.Bitmap(32, 32);
        using (var g = Drawing.Graphics.FromImage(bmp))
        {
            g.SmoothingMode = Drawing2D.SmoothingMode.AntiAlias;
            using var brush = new Drawing2D.LinearGradientBrush(
                new Drawing.Point(0, 0),
                new Drawing.Point(32, 32),
                Drawing.Color.FromArgb(0x0A, 0x84, 0xFF),
                Drawing.Color.FromArgb(0x30, 0xD1, 0x58)
            );
            using var path = RoundedRect(new Drawing.Rectangle(2, 2, 28, 28), 7);
            g.FillPath(brush, path);
            using var dotBrush = new Drawing.SolidBrush(Drawing.Color.White);
            g.FillEllipse(dotBrush, 11, 11, 10, 10);
        }
        IntPtr hIcon = bmp.GetHicon();
        try
        {
            return (Drawing.Icon)Drawing.Icon.FromHandle(hIcon).Clone();
        }
        finally
        {
            DestroyIcon(hIcon);
        }
    }

    private static Drawing2D.GraphicsPath RoundedRect(Drawing.Rectangle bounds, int radius)
    {
        int d = radius * 2;
        var path = new Drawing2D.GraphicsPath();
        path.AddArc(bounds.X, bounds.Y, d, d, 180, 90);
        path.AddArc(bounds.Right - d, bounds.Y, d, d, 270, 90);
        path.AddArc(bounds.Right - d, bounds.Bottom - d, d, d, 0, 90);
        path.AddArc(bounds.X, bounds.Bottom - d, d, d, 90, 90);
        path.CloseFigure();
        return path;
    }

    public void Dispose()
    {
        _notifyIcon.Visible = false;
        _notifyIcon.Dispose();
        _ownedIcon?.Dispose();
        _ownedIcon = null;
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool DestroyIcon(IntPtr hIcon);
}
