using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Windows.Interop;

namespace LocalAI;

public enum GlobalHotKeyAction : int
{
    QuickHud = 1,
    HeadlessOcr = 2,
    WritingTools = 3,
    VisualIntelligence = 4,
    HudScreenCapture = 5,
    WindowPicker = 6,
}

public sealed class GlobalHotKeyManager : IDisposable
{
    private const int WM_HOTKEY = 0x0312;
    private const int WM_CLIPBOARDUPDATE = 0x031D;

    private const uint MOD_ALT = 0x0001;
    private const uint MOD_CONTROL = 0x0002;
    private const uint MOD_SHIFT = 0x0004;
    private const uint MOD_NOREPEAT = 0x4000;

    private const uint VK_SPACE = 0x20;
    private const uint VK_D = 0x44;
    private const uint VK_E = 0x45;
    private const uint VK_O = 0x4F;
    private const uint VK_S = 0x53;
    private const uint VK_W = 0x57;

    private readonly HwndSource _hwndSource;
    private readonly Action<GlobalHotKeyAction> _onHotKey;
    private readonly Action? _onClipboardUpdated;
    private readonly HashSet<int> _registeredIds = new();
    private bool _clipboardListenerActive;
    private long _suppressClipboardUntilTick;

    public string CurrentCaptureShortcut { get; private set; } = "alt+shift+s";
    public bool CaptureShortcutRegistered { get; private set; }

    public GlobalHotKeyManager(Action<GlobalHotKeyAction> onHotKey, Action? onClipboardUpdated = null)
    {
        _onHotKey = onHotKey;
        _onClipboardUpdated = onClipboardUpdated;

        var parameters = new HwndSourceParameters("LocalAI_HotKeySink")
        {
            Width = 0,
            Height = 0,
            PositionX = 0,
            PositionY = 0,
            WindowStyle = 0,
            ParentWindow = new IntPtr(-3), // HWND_MESSAGE (message-only window)
        };
        _hwndSource = new HwndSource(parameters);
        _hwndSource.AddHook(WndProc);
    }

    public (bool CaptureOk, string Message) RegisterAll(string captureShortcut = "alt+shift+s")
    {
        UnregisterAll();
        CurrentCaptureShortcut = string.IsNullOrWhiteSpace(captureShortcut) ? "alt+shift+s" : captureShortcut.Trim().ToLowerInvariant();
        IntPtr hwnd = _hwndSource.Handle;

        TryRegister(hwnd, GlobalHotKeyAction.QuickHud, MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, VK_SPACE);
        TryRegister(hwnd, GlobalHotKeyAction.HeadlessOcr, MOD_CONTROL | MOD_ALT | MOD_SHIFT | MOD_NOREPEAT, VK_O);
        TryRegister(hwnd, GlobalHotKeyAction.WritingTools, MOD_CONTROL | MOD_ALT | MOD_SHIFT | MOD_NOREPEAT, VK_W);
        TryRegister(hwnd, GlobalHotKeyAction.VisualIntelligence, MOD_CONTROL | MOD_ALT | MOD_SHIFT | MOD_NOREPEAT, VK_E);
        TryRegister(hwnd, GlobalHotKeyAction.WindowPicker, MOD_CONTROL | MOD_ALT | MOD_SHIFT | MOD_NOREPEAT, VK_D);

        if (CurrentCaptureShortcut == "off")
        {
            CaptureShortcutRegistered = false;
            return (true, "Global capture shortcut disabled (in-app Ctrl+Shift+S still active)");
        }

        uint capMods = CurrentCaptureShortcut switch
        {
            "ctrl+alt+s" => MOD_CONTROL | MOD_ALT | MOD_NOREPEAT,
            "ctrl+shift+s" => MOD_CONTROL | MOD_SHIFT | MOD_NOREPEAT,
            _ => MOD_ALT | MOD_SHIFT | MOD_NOREPEAT,
        };
        string pretty = CurrentCaptureShortcut switch
        {
            "ctrl+alt+s" => "Ctrl+Alt+S",
            "ctrl+shift+s" => "Ctrl+Shift+S",
            _ => "Alt+Shift+S",
        };

        CaptureShortcutRegistered = TryRegister(hwnd, GlobalHotKeyAction.HudScreenCapture, capMods, VK_S);
        return CaptureShortcutRegistered
            ? (true, $"Global screen capture set to {pretty}")
            : (false, $"{pretty} is already used by another app. Choose a different shortcut in Settings.");
    }

    public void SetClipboardWatcherEnabled(bool enabled)
    {
        IntPtr hwnd = _hwndSource.Handle;
        if (enabled && !_clipboardListenerActive)
        {
            _clipboardListenerActive = AddClipboardFormatListener(hwnd);
        }
        else if (!enabled && _clipboardListenerActive)
        {
            RemoveClipboardFormatListener(hwnd);
            _clipboardListenerActive = false;
        }
    }

    public void SuppressClipboardNotifications(int milliseconds = 1200)
    {
        _suppressClipboardUntilTick = Environment.TickCount64 + milliseconds;
    }

    private bool TryRegister(IntPtr hwnd, GlobalHotKeyAction action, uint modifiers, uint vk)
    {
        int id = (int)action;
        if (RegisterHotKey(hwnd, id, modifiers, vk))
        {
            _registeredIds.Add(id);
            return true;
        }
        return false;
    }

    public void UnregisterAll()
    {
        IntPtr hwnd = _hwndSource.Handle;
        foreach (int id in _registeredIds)
        {
            UnregisterHotKey(hwnd, id);
        }
        _registeredIds.Clear();
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg == WM_HOTKEY)
        {
            int id = wParam.ToInt32();
            if (Enum.IsDefined(typeof(GlobalHotKeyAction), id))
            {
                handled = true;
                _onHotKey((GlobalHotKeyAction)id);
            }
        }
        else if (msg == WM_CLIPBOARDUPDATE && _clipboardListenerActive)
        {
            if (Environment.TickCount64 >= _suppressClipboardUntilTick)
            {
                _onClipboardUpdated?.Invoke();
            }
        }
        return IntPtr.Zero;
    }

    public void Dispose()
    {
        SetClipboardWatcherEnabled(false);
        UnregisterAll();
        _hwndSource.RemoveHook(WndProc);
        _hwndSource.Dispose();
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool UnregisterHotKey(IntPtr hWnd, int id);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool AddClipboardFormatListener(IntPtr hwnd);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool RemoveClipboardFormatListener(IntPtr hwnd);
}
