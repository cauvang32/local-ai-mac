using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using System.Windows;
using Microsoft.Win32;

namespace LocalAI;

public static class ShellIntegration
{
    private const string RunKeyPath = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string RunValueName = "LocalAI";
    private const string ProtocolKeyPath = @"Software\Classes\localai";

    private const string FileScanMenuKey = @"Software\Classes\*\shell\LocalAI_Scan";
    private const string FileExplainMenuKey = @"Software\Classes\*\shell\LocalAI_Explain";
    private const string DirIndexMenuKey = @"Software\Classes\Directory\shell\LocalAI_Index";
    private const string DirBgIndexMenuKey = @"Software\Classes\Directory\Background\shell\LocalAI_Index";

    public static string ExecutablePath =>
        Environment.ProcessPath ?? Path.Combine(AppContext.BaseDirectory, "LocalAI.exe");

    public static bool IsLaunchAtLoginEnabled()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(RunKeyPath, writable: false);
            return key?.GetValue(RunValueName) is string s && !string.IsNullOrWhiteSpace(s);
        }
        catch
        {
            return false;
        }
    }

    public static (bool Ok, string Message, bool Active) SetLaunchAtLogin(bool enabled)
    {
        try
        {
            using var key = Registry.CurrentUser.CreateSubKey(RunKeyPath, writable: true);
            if (key == null)
            {
                return (false, "Could not open Windows Startup registry key.", IsLaunchAtLoginEnabled());
            }

            if (enabled)
            {
                key.SetValue(RunValueName, $"\"{ExecutablePath}\" --background", RegistryValueKind.String);
                return (true, "Launch at Sign-in enabled (starts silently in System Tray)", true);
            }
            else
            {
                key.DeleteValue(RunValueName, throwOnMissingValue: false);
                return (true, "Launch at Sign-in disabled", false);
            }
        }
        catch (Exception ex)
        {
            return (false, $"Failed to update startup: {ex.Message}", IsLaunchAtLoginEnabled());
        }
    }

    public static void EnsureProtocolRegistered()
    {
        try
        {
            using var root = Registry.CurrentUser.CreateSubKey(ProtocolKeyPath, writable: true);
            if (root == null) return;
            root.SetValue(string.Empty, "URL:Local AI Protocol");
            root.SetValue("URL Protocol", string.Empty);

            using (var iconKey = root.CreateSubKey("DefaultIcon", writable: true))
            {
                iconKey?.SetValue(string.Empty, $"\"{ExecutablePath}\",0");
            }
            using (var cmdKey = root.CreateSubKey(@"shell\open\command", writable: true))
            {
                cmdKey?.SetValue(string.Empty, $"\"{ExecutablePath}\" \"%1\"");
            }
        }
        catch
        {
        }
    }

    public static bool IsExplorerContextMenuEnabled()
    {
        try
        {
            using var k = Registry.CurrentUser.OpenSubKey(FileScanMenuKey, writable: false);
            return k != null;
        }
        catch
        {
            return false;
        }
    }

    public static (bool Ok, string Message, bool Enabled) SetExplorerContextMenu(bool enabled)
    {
        try
        {
            if (enabled)
            {
                string exe = ExecutablePath;
                RegisterMenuEntry(FileScanMenuKey, "Scan with Local AI (OCR)", $"\"{exe}\" --scan-file \"%1\"", exe);
                RegisterMenuEntry(FileExplainMenuKey, "Explain with Local AI", $"\"{exe}\" --explain-file \"%1\"", exe);
                RegisterMenuEntry(DirIndexMenuKey, "Add Folder to Local AI My Files", $"\"{exe}\" --index-folder \"%1\"", exe);
                RegisterMenuEntry(DirBgIndexMenuKey, "Add Folder to Local AI My Files", $"\"{exe}\" --index-folder \"%V\"", exe);
                return (true, "Windows Explorer context menu enabled", true);
            }
            else
            {
                Registry.CurrentUser.DeleteSubKeyTree(FileScanMenuKey, throwOnMissingSubKey: false);
                Registry.CurrentUser.DeleteSubKeyTree(FileExplainMenuKey, throwOnMissingSubKey: false);
                Registry.CurrentUser.DeleteSubKeyTree(DirIndexMenuKey, throwOnMissingSubKey: false);
                Registry.CurrentUser.DeleteSubKeyTree(DirBgIndexMenuKey, throwOnMissingSubKey: false);
                return (true, "Windows Explorer context menu removed", false);
            }
        }
        catch (Exception ex)
        {
            return (false, $"Failed to update Explorer menu: {ex.Message}", IsExplorerContextMenuEnabled());
        }
    }

    private static void RegisterMenuEntry(string keyPath, string label, string command, string iconExe)
    {
        using var key = Registry.CurrentUser.CreateSubKey(keyPath, writable: true);
        if (key == null) return;
        key.SetValue(string.Empty, label);
        key.SetValue("Icon", $"\"{iconExe}\",0");
        using var cmd = key.CreateSubKey("command", writable: true);
        cmd?.SetValue(string.Empty, command);
    }

    public static void OpenWindowsSettingsPane(string pane)
    {
        string uri = pane switch
        {
            "microphone" => "ms-settings:privacy-microphone",
            "speech" => "ms-settings:privacy-speech",
            "notifications" => "ms-settings:notifications",
            "loginItems" => "ms-settings:startupapps",
            _ => "ms-settings:privacy",
        };
        try
        {
            Process.Start(new ProcessStartInfo(uri) { UseShellExecute = true });
        }
        catch
        {
        }
    }

    public static string CheckWindowsMicrophonePolicy()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(
                @"Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone");
            string? val = key?.GetValue("Value") as string;
            if (string.Equals(val, "Deny", StringComparison.OrdinalIgnoreCase))
            {
                return "denied";
            }
            return "granted";
        }
        catch
        {
            return "granted";
        }
    }

    public static string CheckWindowsSpeechPolicy()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(
                @"Software\Microsoft\Speech_OneCore\Settings\OnlineSpeechPrivacy");
            if (key?.GetValue("HasAccepted") is int v)
            {
                return v == 1 ? "granted" : "not_determined";
            }
        }
        catch
        {
        }
        return "not_determined";
    }

    public static string CheckWindowsNotificationsPolicy()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(
                @"Software\Microsoft\Windows\CurrentVersion\PushNotifications");
            if (key?.GetValue("ToastEnabled") is int v && v == 0)
            {
                return "denied";
            }
        }
        catch
        {
        }
        return "granted";
    }

    /// <summary>
    /// Reads selected text from the currently focused Windows app via standard Ctrl+C while restoring prior clipboard text.
    /// </summary>
    public static async Task<string> GrabSelectedTextAsync(Action? suppressClipboardWatcher = null)
    {
        string? priorText = null;
        bool hadText = false;
        uint seqBefore = GetClipboardSequenceNumber();

        await Application.Current.Dispatcher.InvokeAsync(() =>
        {
            try
            {
                if (Clipboard.ContainsText())
                {
                    priorText = Clipboard.GetText();
                    hadText = true;
                }
            }
            catch
            {
            }
        });

        suppressClipboardWatcher?.Invoke();

        // Release any held Alt/Shift/Ctrl modifier keys from the triggering global hotkey before sending Ctrl+C
        SendCopyShortcut();
        await Task.Delay(170);

        uint seqAfter = GetClipboardSequenceNumber();
        string captured = string.Empty;

        await Application.Current.Dispatcher.InvokeAsync(() =>
        {
            try
            {
                if (seqAfter != seqBefore && Clipboard.ContainsText())
                {
                    captured = Clipboard.GetText()?.Trim() ?? string.Empty;
                }
                else if (hadText && !string.IsNullOrEmpty(priorText))
                {
                    // Fallback: if nothing new was selected, offer existing clipboard text
                    captured = priorText.Trim();
                }

                if (seqAfter != seqBefore && hadText && priorText != null)
                {
                    suppressClipboardWatcher?.Invoke();
                    Clipboard.SetText(priorText);
                }
            }
            catch
            {
            }
        });

        return captured;
    }

    private static void SendCopyShortcut()
    {
        const ushort VK_SHIFT = 0x10;
        const ushort VK_CONTROL = 0x11;
        const ushort VK_MENU = 0x12; // Alt
        const ushort VK_C = 0x43;

        var inputs = new INPUT[]
        {
            MakeKeyInput(VK_MENU, keyUp: true),
            MakeKeyInput(VK_SHIFT, keyUp: true),
            MakeKeyInput(VK_CONTROL, keyUp: false),
            MakeKeyInput(VK_C, keyUp: false),
            MakeKeyInput(VK_C, keyUp: true),
            MakeKeyInput(VK_CONTROL, keyUp: true),
        };
        _ = SendInput((uint)inputs.Length, inputs, Marshal.SizeOf<INPUT>());
    }

    private static INPUT MakeKeyInput(ushort vk, bool keyUp)
    {
        return new INPUT
        {
            type = 1, // INPUT_KEYBOARD
            u = new InputUnion
            {
                ki = new KEYBDINPUT
                {
                    wVk = vk,
                    dwFlags = keyUp ? 0x0002u : 0u, // KEYEVENTF_KEYUP
                },
            },
        };
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct INPUT
    {
        public uint type;
        public InputUnion u;
    }

    [StructLayout(LayoutKind.Explicit)]
    private struct InputUnion
    {
        [FieldOffset(0)] public MOUSEINPUT mi;
        [FieldOffset(0)] public KEYBDINPUT ki;
        [FieldOffset(0)] public HARDWAREINPUT hi;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MOUSEINPUT
    {
        public int dx;
        public int dy;
        public uint mouseData;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct KEYBDINPUT
    {
        public ushort wVk;
        public ushort wScan;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct HARDWAREINPUT
    {
        public uint uMsg;
        public ushort wParamL;
        public ushort wParamH;
    }

    [DllImport("user32.dll")]
    private static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

    [DllImport("user32.dll")]
    private static extern uint GetClipboardSequenceNumber();
}
