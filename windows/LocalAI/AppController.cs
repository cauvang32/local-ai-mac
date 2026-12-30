using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Pipes;
using System.Linq;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using Microsoft.Win32;
using Windows.UI.ViewManagement;

namespace LocalAI;

public sealed class AppController : IDisposable
{
    private readonly App _app;
    private readonly UISettings? _uiSettings;
    private readonly CancellationTokenSource _ipcCts = new();
    private readonly List<Action> _pendingMainJs = new();

    public BackendManager Backend { get; } = new();
    public ScreenCaptureManager ScreenCapture { get; } = new();
    public VoiceInputManager VoiceManager { get; }
    public NativeBridge Bridge { get; }
    public MainWindow MainWin { get; }
    public HudWindow HudWin { get; }
    public TrayIconManager Tray { get; }
    public GlobalHotKeyManager HotKeys { get; }

    private bool _mainWebViewReady;
    private bool _hudWebViewReady;
    private bool _mainPageLoaded;
    private bool _hudPageLoaded;
    private bool _isPinned;
    private object? _pendingHudPayload;
    private string? _lastClipboardImageHash;

    public AppController(App app)
    {
        _app = app;
        try { _uiSettings = new UISettings(); } catch { _uiSettings = null; }
        Bridge = new NativeBridge(this);
        VoiceManager = new VoiceInputManager(
            Backend,
            onTranscript: (wv, text, isFinal) =>
            {
                string t = JsonSerializer.Serialize(text);
                string f = isFinal ? "true" : "false";
                NativeBridge.CallJs(wv, $"window.onVoiceTranscript && window.onVoiceTranscript({t}, {f});");
            },
            onError: (wv, msg) =>
            {
                string m = JsonSerializer.Serialize(msg);
                NativeBridge.CallJs(wv, $"window.onVoiceError && window.onVoiceError({m});");
            }
        );

        MainWin = new MainWindow();
        HudWin = new HudWindow();
        Tray = new TrayIconManager();
        HotKeys = new GlobalHotKeyManager(OnGlobalHotKey, OnClipboardUpdated);

        WireEvents();
    }

    private void WireEvents()
    {
        MainWin.SidebarToggleRequested += () => RunOnMainWebView(() => NativeBridge.CallJs(MainWin.WebView, "window.toggleSidebar && window.toggleSidebar();"));
        MainWin.EngineSelected += id => RunOnMainWebView(() => NativeBridge.CallJs(MainWin.WebView, $"window.setMainEngine && window.setMainEngine({JsonSerializer.Serialize(id)});"));
        MainWin.CaptureAreaRequested += () => _ = TriggerCaptureToHudAsync();
        MainWin.PickWindowRequested += () => _ = TriggerWindowPickerToHudAsync();
        MainWin.PinToggleRequested += ToggleAlwaysOnTop;
        MainWin.CommandPaletteRequested += () => RunOnMainWebView(() => NativeBridge.CallJs(MainWin.WebView, "window.togglePalette && window.togglePalette();"));
        MainWin.ActiveStateChanged += active =>
        {
            if (_mainPageLoaded)
            {
                NativeBridge.CallJs(MainWin.WebView, active
                    ? "document.body.classList.remove('window-inactive');"
                    : "document.body.classList.add('window-inactive');");
            }
        };

        HudWin.EngineSelected += id => NativeBridge.CallJs(HudWin.WebView, $"window.setHudEngine && window.setHudEngine({JsonSerializer.Serialize(id)});");
        HudWin.DocsToggled += enabled => NativeBridge.CallJs(HudWin.WebView, $"window.setHudUseDocs && window.setHudUseDocs({(enabled ? "true" : "false")});");
        HudWin.OpenMainRequested += () => { HideHud(); ShowMainWindow(); };
        HudWin.DismissRequested += HideHud;
        HudWin.ActiveStateChanged += active =>
        {
            if (_hudPageLoaded)
            {
                NativeBridge.CallJs(HudWin.WebView, active
                    ? "document.body.classList.remove('window-inactive');"
                    : "document.body.classList.add('window-inactive');");
            }
        };

        Tray.OpenMainRequested += ShowMainWindow;
        Tray.QuickHudRequested += ToggleHud;
        Tray.CaptureAreaRequested += () => _ = TriggerCaptureToHudAsync();
        Tray.PickWindowRequested += () => _ = TriggerWindowPickerToHudAsync();
        Tray.HeadlessOcrRequested += () => _ = TriggerHeadlessOcrAsync();
        Tray.WritingToolsRequested += () => _ = TriggerWritingToolsHudAsync();
        Tray.TogglePinRequested += ToggleAlwaysOnTop;
        Tray.OpenSettingsRequested += OpenSettingsTab;
        Tray.QuitRequested += QuitApplication;

        if (_uiSettings != null)
        {
            _uiSettings.ColorValuesChanged += (_, _) =>
            {
                _app.Dispatcher.BeginInvoke(RefreshSystemTheme);
            };
        }
        SystemEvents.UserPreferenceChanged += OnUserPreferenceChanged;
    }

    private void OnUserPreferenceChanged(object sender, UserPreferenceChangedEventArgs e)
    {
        if (e.Category is UserPreferenceCategory.General or UserPreferenceCategory.Color)
        {
            _app.Dispatcher.BeginInvoke(RefreshSystemTheme);
        }
    }

    public async void Start(string[] startupArgs)
    {
        ShellIntegration.EnsureProtocolRegistered();
        StartSingleInstancePipeServer();

        bool startHidden = startupArgs.Any(a => string.Equals(a, "--background", StringComparison.OrdinalIgnoreCase));

        // Register default global shortcuts immediately; refined once backend settings load
        HotKeys.RegisterAll("alt+shift+s");

        if (!startHidden)
        {
            MainWin.Show();
        }
        else
        {
            // Force HWND creation without showing
            _ = new System.Windows.Interop.WindowInteropHelper(MainWin).EnsureHandle();
        }

        try
        {
            await Bridge.InitializeWebViewAsync(MainWin.WebView, Backend.SessionToken, OnMainNavigationCompleted);
            _mainWebViewReady = true;
            ShowLoadingPage("Starting Local AI…", isError: false);

            // Prepare HUD WebView lazily in background once its handle exists
            _ = new System.Windows.Interop.WindowInteropHelper(HudWin).EnsureHandle();
            await Bridge.InitializeWebViewAsync(HudWin.WebView, Backend.SessionToken, OnHudNavigationCompleted);
            _hudWebViewReady = true;
        }
        catch (Exception ex)
        {
            MessageBox.Show(
                $"Microsoft Edge WebView2 Runtime is required to run Local AI.\n\nDetails: {ex.Message}",
                "Local AI — WebView2 Required",
                MessageBoxButton.OK,
                MessageBoxImage.Error
            );
            QuitApplication();
            return;
        }

        await StartBackendAndLoadAsync();
        HandleCliArgs(startupArgs, fromColdStart: true);
    }

    private async Task StartBackendAndLoadAsync()
    {
        _mainPageLoaded = false;
        _hudPageLoaded = false;
        Backend.Start();

        var (ready, err) = await Backend.WaitUntilReadyAsync(retries: 55);
        if (!ready)
        {
            ShowLoadingPage(err ?? "Could not start Local AI backend.", isError: true);
            UpdateTrayStatus("Backend Error");
            return;
        }

        await ApplyPersistedWindowsSettingsAsync();

        if (_mainWebViewReady)
        {
            MainWin.WebView.CoreWebView2.Navigate($"{Backend.BaseUrl}/");
        }
        if (_hudWebViewReady)
        {
            HudWin.WebView.CoreWebView2.Navigate($"{Backend.BaseUrl}/hud");
        }
    }

    public async Task RestartBackendAndReloadAsync()
    {
        ShowLoadingPage("Restarting Local AI…", isError: false);
        await StartBackendAndLoadAsync();
    }

    private async Task ApplyPersistedWindowsSettingsAsync()
    {
        try
        {
            using var doc = await Backend.GetJsonAsync("/api/settings");
            if (doc == null) return;
            var root = doc.RootElement;
            string shortcut = root.TryGetProperty("global_capture_shortcut", out var sEl) && sEl.ValueKind == JsonValueKind.String
                ? (sEl.GetString() ?? "alt+shift+s")
                : "alt+shift+s";
            bool snipHud = root.TryGetProperty("snipping_tool_hud", out var snEl) && snEl.ValueKind == JsonValueKind.True;
            HotKeys.RegisterAll(shortcut);
            HotKeys.SetClipboardWatcherEnabled(snipHud);
        }
        catch
        {
        }
    }

    private void OnMainNavigationCompleted()
    {
        PushThemeToWebView(MainWin.WebView);
        string? src = MainWin.WebView.Source?.Host;
        if (string.Equals(src, "127.0.0.1", StringComparison.OrdinalIgnoreCase))
        {
            _mainPageLoaded = true;
            var actions = _pendingMainJs.ToArray();
            _pendingMainJs.Clear();
            foreach (var act in actions) act();
        }
    }

    private void OnHudNavigationCompleted()
    {
        PushThemeToWebView(HudWin.WebView);
        string? src = HudWin.WebView.Source?.Host;
        if (string.Equals(src, "127.0.0.1", StringComparison.OrdinalIgnoreCase))
        {
            _hudPageLoaded = true;
            if (_pendingHudPayload != null)
            {
                var p = _pendingHudPayload;
                _pendingHudPayload = null;
                DeliverHudPayload(p);
            }
        }
    }

    private void RunOnMainWebView(Action action)
    {
        if (_mainPageLoaded)
        {
            action();
        }
        else
        {
            _pendingMainJs.Add(action);
        }
    }

    private void ShowLoadingPage(string message, bool isError)
    {
        if (!_mainWebViewReady) return;
        string esc = System.Net.WebUtility.HtmlEncode(message);
        string retry = isError
            ? "<button onclick=\"window.chrome.webview.postMessage({action:'retryBackend'})\" style=\"margin-top:14px;padding:7px 16px;border-radius:999px;border:0;background:#0078d4;color:#fff;font-size:13px;font-weight:500;cursor:pointer;\">Retry Starting Backend</button>"
            : string.Empty;
        string color = isError ? "#ff453a" : "#8e8e93";
        string html = $$"""
        <!DOCTYPE html><html><body style="font-family:'Segoe UI Variable Text','Segoe UI',sans-serif;display:flex;flex-direction:column;align-items:center;justify-content:center;height:100vh;margin:0;padding:24px;text-align:center;color:{{color}};background:transparent;user-select:none;">
          <div style="font-size:14px;font-weight:500;max-width:460px;line-height:1.5;">{{esc}}</div>
          {{retry}}
        </body></html>
        """;
        MainWin.WebView.NavigateToString(html);
    }

    private void RefreshSystemTheme()
    {
        bool dark = NativeWindowChrome.IsSystemDarkMode();
        var accent = NativeWindowChrome.GetSystemAccentRgb();
        MainWin.ApplyTheme(dark, accent);
        HudWin.ApplyTheme(dark);
        if (_mainWebViewReady) PushThemeToWebView(MainWin.WebView);
        if (_hudWebViewReady) PushThemeToWebView(HudWin.WebView);
    }

    private static void PushThemeToWebView(Microsoft.Web.WebView2.Wpf.WebView2 wv)
    {
        var (r, g, b) = NativeWindowChrome.GetSystemAccentRgb();
        NativeBridge.CallJs(wv, $"window.applyNativeTheme && window.applyNativeTheme({r}, {g}, {b});");
    }

    // MARK: - Window & HUD Operations
    public void ShowMainWindow()
    {
        if (MainWin.WindowState == WindowState.Minimized)
        {
            MainWin.WindowState = WindowState.Normal;
        }
        MainWin.Show();
        MainWin.Activate();
    }

    public void OpenSettingsTab()
    {
        ShowMainWindow();
        RunOnMainWebView(() => NativeBridge.CallJs(MainWin.WebView, "window.switchTab && window.switchTab('settings');"));
    }

    public void OpenImageInMainScan(string dataUrl)
    {
        HideHud();
        ShowMainWindow();
        RunOnMainWebView(() =>
        {
            string arg = JsonSerializer.Serialize(dataUrl);
            NativeBridge.CallJs(MainWin.WebView, $"window.onNativeCapturedScan && window.onNativeCapturedScan({arg}, false);");
        });
    }

    public void OpenConversationInMain(string convId)
    {
        HideHud();
        ShowMainWindow();
        RunOnMainWebView(() =>
        {
            string arg = JsonSerializer.Serialize(convId);
            NativeBridge.CallJs(MainWin.WebView, $"window.openSavedConversation && window.openSavedConversation({arg});");
        });
    }

    public void ToggleAlwaysOnTop()
    {
        _isPinned = !_isPinned;
        MainWin.SetPinned(_isPinned);
        Tray.UpdatePinState(_isPinned);
    }

    public void ToggleHud()
    {
        if (HudWin.IsVisible)
        {
            HideHud();
        }
        else
        {
            OpenHud(new { mode = "ask", prompt = "", auto_run = false });
        }
    }

    public void OpenHud(object payload)
    {
        HudWin.PositionForDisplay();
        HudWin.Show();
        HudWin.Activate();

        if (_hudPageLoaded)
        {
            DeliverHudPayload(payload);
        }
        else
        {
            _pendingHudPayload = payload;
        }
    }

    private void DeliverHudPayload(object payload)
    {
        string json = JsonSerializer.Serialize(payload);
        NativeBridge.CallJs(HudWin.WebView, $"window.hudLoad && window.hudLoad({json});");
    }

    public void HideHud()
    {
        VoiceManager.Stop();
        if (HudWin.IsVisible)
        {
            HudWin.Hide();
        }
    }

    public void UpdateTrayStatus(string label) => Tray.UpdateStatusLabel(label);

    public void ShowNotification(string title, string body) => Tray.ShowNotification(title, body);

    public (bool Ok, string Message) SetGlobalCaptureShortcut(string shortcut) => HotKeys.RegisterAll(shortcut);

    public void SetSnippingToolHudEnabled(bool enabled) => HotKeys.SetClipboardWatcherEnabled(enabled);

    // MARK: - Capture Workflows
    public Task<ScreenCaptureResult> CaptureAreaInteractiveAsync()
    {
        return ScreenCapture.CaptureInteractiveAreaAsync(new Window[] { MainWin, HudWin });
    }

    public Task<ScreenCaptureResult> CaptureWindowPickerAsync()
    {
        return ScreenCapture.CaptureWithWindowPickerAsync(new Window[] { MainWin, HudWin });
    }

    private async Task TriggerCaptureToHudAsync(string? initialPrompt = null)
    {
        var res = await CaptureAreaInteractiveAsync();
        if (res.Ok && !string.IsNullOrEmpty(res.DataUrl))
        {
            OpenHud(new
            {
                mode = "visual",
                image_data_url = res.DataUrl,
                image_label = "Screen capture",
                prompt = initialPrompt ?? string.Empty,
                auto_run = false,
            });
        }
        else if (!res.Cancelled && !string.IsNullOrEmpty(res.Error))
        {
            ShowNotification("Local AI Capture", res.Error);
        }
    }

    private async Task TriggerWindowPickerToHudAsync()
    {
        var res = await CaptureWindowPickerAsync();
        if (res.Ok && !string.IsNullOrEmpty(res.DataUrl))
        {
            OpenHud(new
            {
                mode = "visual",
                image_data_url = res.DataUrl,
                image_label = "Window / Display capture",
                prompt = string.Empty,
                auto_run = false,
            });
        }
        else if (!res.Cancelled && !string.IsNullOrEmpty(res.Error))
        {
            ShowNotification("Local AI Capture", res.Error);
        }
    }

    private async Task TriggerHeadlessOcrAsync()
    {
        var res = await CaptureAreaInteractiveAsync();
        if (!res.Ok || string.IsNullOrEmpty(res.DataUrl))
        {
            if (!res.Cancelled && !string.IsNullOrEmpty(res.Error))
            {
                ShowNotification("Local AI OCR", res.Error);
            }
            return;
        }

        ShowNotification("Local AI OCR", "Reading captured area…");
        try
        {
            HotKeys.SuppressClipboardNotifications(3000);
            using var doc = await Backend.PostJsonAsync("/api/capture/headless-ocr-image", new { image_data_url = res.DataUrl });
            if (doc != null && doc.RootElement.TryGetProperty("ok", out var okEl) && okEl.GetBoolean())
            {
                string txt = doc.RootElement.TryGetProperty("text", out var tEl) ? (tEl.GetString() ?? string.Empty) : string.Empty;
                ShowNotification($"OCR Copied ({txt.Length} chars)", txt);
            }
            else
            {
                string err = doc != null && doc.RootElement.TryGetProperty("error", out var eEl) ? (eEl.GetString() ?? "No text detected") : "OCR failed";
                ShowNotification("Local AI OCR Error", err);
            }
        }
        catch (Exception ex)
        {
            ShowNotification("Local AI OCR Error", ex.Message);
        }
    }

    private async Task TriggerWritingToolsHudAsync()
    {
        string text = await ShellIntegration.GrabSelectedTextAsync(() => HotKeys.SuppressClipboardNotifications(1200));
        OpenHud(new
        {
            mode = "writing",
            text,
            prompt = string.Empty,
            auto_run = false,
        });
    }

    private void OnGlobalHotKey(GlobalHotKeyAction action)
    {
        switch (action)
        {
            case GlobalHotKeyAction.QuickHud:
                ToggleHud();
                break;
            case GlobalHotKeyAction.HudScreenCapture:
                _ = TriggerCaptureToHudAsync();
                break;
            case GlobalHotKeyAction.WindowPicker:
                _ = TriggerWindowPickerToHudAsync();
                break;
            case GlobalHotKeyAction.HeadlessOcr:
                _ = TriggerHeadlessOcrAsync();
                break;
            case GlobalHotKeyAction.WritingTools:
                _ = TriggerWritingToolsHudAsync();
                break;
            case GlobalHotKeyAction.VisualIntelligence:
                _ = TriggerCaptureToHudAsync("Explain what is on my screen and help me with it.");
                break;
        }
    }

    private void OnClipboardUpdated()
    {
        // Optional Snipping Tool bridge: if a new bitmap/PNG lands on clipboard, pop HUD with it
        string? dataUrl = NativeBridge.ReadClipboardImageAsDataUrl();
        if (string.IsNullOrEmpty(dataUrl)) return;

        string sig = $"{dataUrl.Length}:{dataUrl[..Math.Min(64, dataUrl.Length)]}:{dataUrl[^Math.Min(32, dataUrl.Length)..]}";
        if (sig == _lastClipboardImageHash) return;
        _lastClipboardImageHash = sig;

        OpenHud(new
        {
            mode = "visual",
            image_data_url = dataUrl,
            image_label = "Clipboard screenshot",
            prompt = string.Empty,
            auto_run = false,
        });
    }

    // MARK: - Single-Instance IPC, localai:// URI & Explorer Context Menu Actions
    private void StartSingleInstancePipeServer()
    {
        Task.Run(async () =>
        {
            while (!_ipcCts.IsCancellationRequested)
            {
                try
                {
                    using var server = new NamedPipeServerStream(
                        Program.SingleInstancePipeName,
                        PipeDirection.In,
                        1,
                        PipeTransmissionMode.Byte,
                        PipeOptions.Asynchronous
                    );
                    await server.WaitForConnectionAsync(_ipcCts.Token);
                    using var ms = new MemoryStream();
                    await server.CopyToAsync(ms, _ipcCts.Token);
                    string json = Encoding.UTF8.GetString(ms.ToArray());
                    var args = JsonSerializer.Deserialize<string[]>(json) ?? Array.Empty<string>();
                    _ = _app.Dispatcher.BeginInvoke(() => HandleCliArgs(args, fromColdStart: false));
                }
                catch (OperationCanceledException)
                {
                    break;
                }
                catch
                {
                    await Task.Delay(150);
                }
            }
        });
    }

    private void HandleCliArgs(string[] args, bool fromColdStart)
    {
        if (args.Length == 0)
        {
            if (!fromColdStart) ShowMainWindow();
            return;
        }

        // 1. localai:// URL scheme
        string? uriArg = args.FirstOrDefault(a => a.StartsWith("localai://", StringComparison.OrdinalIgnoreCase));
        if (!string.IsNullOrEmpty(uriArg))
        {
            HandleLocalAiUri(uriArg);
            return;
        }

        // 2. Explorer Context Menu actions
        for (int i = 0; i < args.Length - 1; i++)
        {
            string flag = args[i];
            string target = args[i + 1];
            if (string.Equals(flag, "--scan-file", StringComparison.OrdinalIgnoreCase))
            {
                _ = RunFileOcrAsync(target);
                return;
            }
            if (string.Equals(flag, "--explain-file", StringComparison.OrdinalIgnoreCase))
            {
                _ = OpenFileInHudAsync(target);
                return;
            }
            if (string.Equals(flag, "--index-folder", StringComparison.OrdinalIgnoreCase))
            {
                _ = IndexFolderAsync(target);
                return;
            }
        }

        if (!fromColdStart && !args.Any(a => string.Equals(a, "--background", StringComparison.OrdinalIgnoreCase)))
        {
            ShowMainWindow();
        }
    }

    private void HandleLocalAiUri(string uriStr)
    {
        if (!Uri.TryCreate(uriStr, UriKind.Absolute, out var uri)) return;
        string host = (uri.Host ?? string.Empty).ToLowerInvariant();
        string q = ParseQueryParam(uri.Query, "q");

        switch (host)
        {
            case "hud":
            case "ask":
                OpenHud(new { mode = "ask", prompt = q, auto_run = !string.IsNullOrEmpty(q) });
                break;
            case "ocr":
                _ = TriggerHeadlessOcrAsync();
                break;
            case "writing-tools":
                _ = TriggerWritingToolsHudAsync();
                break;
            case "visual":
                _ = TriggerCaptureToHudAsync("Explain what is on my screen and help me with it.");
                break;
            case "scan":
                _ = TriggerCaptureToHudAsync();
                break;
            case "docs":
            case "settings":
                OpenSettingsTab();
                break;
            default:
                OpenHud(new { mode = "ask", prompt = q, auto_run = !string.IsNullOrEmpty(q) });
                break;
        }
    }

    private static string ParseQueryParam(string query, string key)
    {
        string trimmed = query.TrimStart('?');
        foreach (string part in trimmed.Split('&', StringSplitOptions.RemoveEmptyEntries))
        {
            int eq = part.IndexOf('=');
            if (eq < 0) continue;
            string k = Uri.UnescapeDataString(part[..eq]);
            if (string.Equals(k, key, StringComparison.OrdinalIgnoreCase))
            {
                return Uri.UnescapeDataString(part[(eq + 1)..].Replace('+', ' '));
            }
        }
        return string.Empty;
    }

    private async Task RunFileOcrAsync(string filePath)
    {
        ShowNotification("Local AI OCR", $"Scanning {Path.GetFileName(filePath)}…");
        try
        {
            HotKeys.SuppressClipboardNotifications(3000);
            using var doc = await Backend.PostJsonAsync("/api/capture/file-ocr", new { path = filePath });
            if (doc != null && doc.RootElement.TryGetProperty("ok", out var okEl) && okEl.GetBoolean())
            {
                string txt = doc.RootElement.TryGetProperty("text", out var tEl) ? (tEl.GetString() ?? string.Empty) : string.Empty;
                ShowNotification($"OCR Copied ({txt.Length} chars)", txt);
            }
            else
            {
                string err = doc != null && doc.RootElement.TryGetProperty("error", out var eEl) ? (eEl.GetString() ?? "Scan failed") : "Scan failed";
                ShowNotification("Local AI OCR Error", err);
            }
        }
        catch (Exception ex)
        {
            ShowNotification("Local AI OCR Error", ex.Message);
        }
    }

    private async Task OpenFileInHudAsync(string filePath)
    {
        try
        {
            using var doc = await Backend.PostJsonAsync("/api/capture/read-file", new { path = filePath });
            string name = Path.GetFileName(filePath);
            string content = doc != null && doc.RootElement.TryGetProperty("content", out var cEl)
                ? (cEl.GetString() ?? string.Empty)
                : string.Empty;
            OpenHud(new
            {
                mode = "inspect",
                text = content,
                prompt = $"Explain {name}:",
                auto_run = !string.IsNullOrEmpty(content),
            });
        }
        catch (Exception ex)
        {
            ShowNotification("Local AI", ex.Message);
        }
    }

    private async Task IndexFolderAsync(string folderPath)
    {
        string target = Directory.Exists(folderPath)
            ? folderPath
            : (Path.GetDirectoryName(folderPath) ?? folderPath);
        try
        {
            using var doc = await Backend.PostJsonAsync("/api/docs/add-folder", new { path = target });
            if (doc != null && doc.RootElement.TryGetProperty("ok", out var okEl) && okEl.GetBoolean())
            {
                ShowNotification("Local AI — My Files", $"Indexed folder: {Path.GetFileName(target.TrimEnd('\\', '/'))}");
            }
        }
        catch (Exception ex)
        {
            ShowNotification("Local AI — My Files", ex.Message);
        }
    }

    public void QuitApplication()
    {
        MainWin.AllowRealClose();
        HudWin.AllowRealClose();
        MainWin.Close();
        HudWin.Close();
        _app.Shutdown();
    }

    public void Dispose()
    {
        SystemEvents.UserPreferenceChanged -= OnUserPreferenceChanged;
        _ipcCts.Cancel();
        _ipcCts.Dispose();
        VoiceManager.Dispose();
        HotKeys.Dispose();
        Tray.Dispose();
        Backend.Dispose();
    }
}
