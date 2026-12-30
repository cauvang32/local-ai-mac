using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Text.Json;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Media.Imaging;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.Wpf;
using Microsoft.Win32;
using Drawing = System.Drawing;

namespace LocalAI;

public sealed class NativeBridge
{
    private readonly AppController _app;
    private CoreWebView2Environment? _sharedEnv;

    public NativeBridge(AppController app)
    {
        _app = app;
    }

    public async Task InitializeWebViewAsync(WebView2 webView, string sessionToken, Action onNavigationCompleted)
    {
        if (_sharedEnv == null)
        {
            string userDataDir = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "LocalAI",
                "WebView2"
            );
            Directory.CreateDirectory(userDataDir);
            _sharedEnv = await CoreWebView2Environment.CreateAsync(userDataFolder: userDataDir);
        }

        webView.DefaultBackgroundColor = Drawing.Color.Transparent;
        await webView.EnsureCoreWebView2Async(_sharedEnv);

        var core = webView.CoreWebView2;
        core.Settings.AreDevToolsEnabled = true;
        core.Settings.AreDefaultContextMenusEnabled = true;
        core.Settings.IsStatusBarEnabled = false;

        string safeToken = JsonSerializer.Serialize(sessionToken);
        string bootstrapJs = $$"""
        (function() {
          window.__LOCALAI_NATIVE__ = true;
          window.__LOCALAI_PLATFORM__ = "windows";
          window.__LOCALAI_TOKEN__ = {{safeToken}};
          const origFetch = window.fetch.bind(window);
          window.fetch = function(input, init) {
            try {
              const urlStr = typeof input === "string" ? input : (input && input.url ? input.url : "");
              if (urlStr.startsWith("/api/") || urlStr.startsWith(window.location.origin + "/api/")) {
                init = Object.assign({}, init);
                const hdrs = new Headers(init.headers || (typeof input !== "string" && input.headers ? input.headers : undefined));
                hdrs.set("X-LocalAI-Token", window.__LOCALAI_TOKEN__);
                init.headers = hdrs;
              }
            } catch (e) {}
            return origFetch(input, init);
          };
        })();
        """;
        await core.AddScriptToExecuteOnDocumentCreatedAsync(bootstrapJs);

        core.WebMessageReceived += (_, e) => HandleWebMessage(webView, e.WebMessageAsJson);

        core.NavigationStarting += (_, e) =>
        {
            if (ShouldOpenExternally(e.Uri))
            {
                e.Cancel = true;
                OpenExternalUrl(e.Uri);
            }
        };

        core.NewWindowRequested += (_, e) =>
        {
            if (ShouldOpenExternally(e.Uri))
            {
                e.Handled = true;
                OpenExternalUrl(e.Uri);
            }
        };

        core.NavigationCompleted += (_, _) => onNavigationCompleted();
    }

    private bool ShouldOpenExternally(string? uriStr)
    {
        if (string.IsNullOrWhiteSpace(uriStr)) return false;
        if (!Uri.TryCreate(uriStr, UriKind.Absolute, out var uri)) return false;
        string scheme = uri.Scheme.ToLowerInvariant();
        if (scheme == "about" || scheme == "data" || scheme == "blob") return false;
        if ((uri.Host == "127.0.0.1" || uri.Host == "localhost") && uri.Port == _app.Backend.Port)
        {
            return false;
        }
        return scheme is "http" or "https" or "mailto";
    }

    private static void OpenExternalUrl(string uri)
    {
        try
        {
            Process.Start(new ProcessStartInfo(uri) { UseShellExecute = true });
        }
        catch
        {
        }
    }

    public static void CallJs(WebView2? webView, string script)
    {
        if (webView == null) return;
        Application.Current.Dispatcher.BeginInvoke(async () =>
        {
            try
            {
                if (webView.CoreWebView2 != null)
                {
                    await webView.CoreWebView2.ExecuteScriptAsync(script);
                }
            }
            catch
            {
            }
        });
    }

    public static void ResolveRequest(WebView2? webView, string? reqId, object payload)
    {
        if (string.IsNullOrEmpty(reqId)) return;
        string idJson = JsonSerializer.Serialize(reqId);
        string payloadJson = JsonSerializer.Serialize(payload);
        CallJs(webView, $"window.__resolveNative && window.__resolveNative({idJson}, {payloadJson});");
    }

    private async void HandleWebMessage(WebView2 senderWebView, string json)
    {
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object) return;
            if (!root.TryGetProperty("action", out var actEl)) return;

            string action = actEl.GetString() ?? string.Empty;
            string? reqId = root.TryGetProperty("reqId", out var rEl) ? rEl.GetString() : null;

            switch (action)
            {
                case "hideHud":
                    _app.HideHud();
                    break;

                case "openMain":
                    _app.HideHud();
                    _app.ShowMainWindow();
                    break;

                case "openImageInScan":
                    {
                        string dataUrl = GetString(root, "image_data_url");
                        if (!string.IsNullOrEmpty(dataUrl))
                        {
                            _app.OpenImageInMainScan(dataUrl);
                        }
                        else
                        {
                            _app.HideHud();
                            _app.ShowMainWindow();
                        }
                        break;
                    }

                case "openConversationInMain":
                    _app.OpenConversationInMain(GetString(root, "conv_id"));
                    break;

                case "openExternalUrl":
                    {
                        string extUrl = GetString(root, "url");
                        if (ShouldOpenExternally(extUrl))
                        {
                            OpenExternalUrl(extUrl);
                        }
                        break;
                    }

                case "retryBackend":
                    _ = _app.RestartBackendAndReloadAsync();
                    break;

                case "voiceStart":
                    {
                        string engine = GetString(root, "engine", "windows");
                        string language = GetString(root, "language");
                        _app.VoiceManager.Start(engine, language, senderWebView);
                        break;
                    }

                case "voiceStop":
                    _app.VoiceManager.Stop();
                    break;

                case "captureArea":
                    {
                        var res = await _app.CaptureAreaInteractiveAsync();
                        ResolveRequest(senderWebView, reqId, new
                        {
                            ok = res.Ok,
                            data_url = res.DataUrl,
                            error = res.Error,
                            cancelled = res.Cancelled,
                        });
                        break;
                    }

                case "capturePicker":
                    {
                        var res = await _app.CaptureWindowPickerAsync();
                        ResolveRequest(senderWebView, reqId, new
                        {
                            ok = res.Ok,
                            data_url = res.DataUrl,
                            error = res.Error,
                            cancelled = res.Cancelled,
                        });
                        break;
                    }

                case "pickFolder":
                    {
                        var dlg = new OpenFolderDialog
                        {
                            Title = "Select Folder for My Files",
                            Multiselect = false,
                        };
                        bool? ok = _app.MainWin.IsVisible ? dlg.ShowDialog(_app.MainWin) : dlg.ShowDialog();
                        if (ok == true && !string.IsNullOrEmpty(dlg.FolderName))
                        {
                            ResolveRequest(senderWebView, reqId, new { ok = true, path = dlg.FolderName });
                        }
                        else
                        {
                            ResolveRequest(senderWebView, reqId, new { ok = false, cancelled = true });
                        }
                        break;
                    }

                case "exportMarkdown":
                    {
                        string convId = GetString(root, "convId");
                        string title = GetString(root, "title", $"chat-{convId}");
                        var (ok, msg) = await ExportMarkdownAsync(convId, title);
                        ResolveRequest(senderWebView, reqId, new { ok, message = msg });
                        break;
                    }

                case "readClipboardImage":
                    {
                        string? dataUrl = ReadClipboardImageAsDataUrl();
                        if (!string.IsNullOrEmpty(dataUrl))
                        {
                            ResolveRequest(senderWebView, reqId, new { ok = true, data_url = dataUrl });
                        }
                        else
                        {
                            ResolveRequest(senderWebView, reqId, new { ok = false, error = "No image found on Windows clipboard." });
                        }
                        break;
                    }

                case "checkPermissions":
                    ResolveRequest(senderWebView, reqId, new
                    {
                        screen_recording = "granted",
                        microphone = ShellIntegration.CheckWindowsMicrophonePolicy(),
                        speech = ShellIntegration.CheckWindowsSpeechPolicy(),
                        notifications = ShellIntegration.CheckWindowsNotificationsPolicy(),
                        launch_at_login = ShellIntegration.IsLaunchAtLoginEnabled(),
                        explorer_context_menu = ShellIntegration.IsExplorerContextMenuEnabled(),
                    });
                    break;

                case "openSystemSettings":
                    ShellIntegration.OpenWindowsSettingsPane(GetString(root, "pane", "microphone"));
                    break;

                case "setLoginItem":
                    {
                        bool enabled = GetBool(root, "enabled", false);
                        var (ok, msg, active) = ShellIntegration.SetLaunchAtLogin(enabled);
                        ResolveRequest(senderWebView, reqId, new { ok, message = msg, launch_at_login = active });
                        break;
                    }

                case "setGlobalCaptureShortcut":
                    {
                        string shortcut = GetString(root, "shortcut", "alt+shift+s");
                        var (ok, msg) = _app.SetGlobalCaptureShortcut(shortcut);
                        ResolveRequest(senderWebView, reqId, new { ok, message = msg, shortcut });
                        break;
                    }

                case "setSnippingToolHud":
                    {
                        bool enabled = GetBool(root, "enabled", false);
                        _app.SetSnippingToolHudEnabled(enabled);
                        ResolveRequest(senderWebView, reqId, new { ok = true, enabled });
                        break;
                    }

                case "setExplorerContextMenu":
                    {
                        bool enabled = GetBool(root, "enabled", false);
                        var (ok, msg, active) = ShellIntegration.SetExplorerContextMenu(enabled);
                        ResolveRequest(senderWebView, reqId, new { ok, message = msg, enabled = active });
                        break;
                    }

                case "syncToolbarState":
                    {
                        var providers = new List<(string Id, string Name)>();
                        if (root.TryGetProperty("providers", out var pArr) && pArr.ValueKind == JsonValueKind.Array)
                        {
                            foreach (var item in pArr.EnumerateArray())
                            {
                                string pid = GetString(item, "id");
                                string pname = GetString(item, "name");
                                if (!string.IsNullOrEmpty(pid) && !string.IsNullOrEmpty(pname))
                                {
                                    providers.Add((pid, pname));
                                }
                            }
                        }
                        string selectedEngine = GetString(root, "selectedEngine");
                        bool hasFiles = GetBool(root, "hasIndexedFiles", false);
                        bool useDocs = GetBool(root, "hudUseDocs", hasFiles);
                        string statusLabel = GetString(root, "statusLabel");

                        if (senderWebView == _app.MainWin.WebView)
                        {
                            _app.MainWin.UpdateEngines(providers, selectedEngine);
                            if (!string.IsNullOrEmpty(statusLabel))
                            {
                                _app.UpdateTrayStatus(statusLabel);
                            }
                        }
                        else if (senderWebView == _app.HudWin.WebView)
                        {
                            _app.HudWin.UpdateEngines(providers, selectedEngine);
                            _app.HudWin.UpdateDocs(hasFiles, useDocs);
                        }
                        break;
                    }

                case "notify":
                    _app.ShowNotification(GetString(root, "title", "Local AI"), GetString(root, "body"));
                    break;
            }
        }
        catch
        {
        }
    }

    private async Task<(bool Ok, string Message)> ExportMarkdownAsync(string convId, string suggestedTitle)
    {
        if (string.IsNullOrWhiteSpace(convId))
        {
            return (false, "Start a conversation first.");
        }
        string? md = await _app.Backend.FetchMarkdownExportAsync(convId);
        if (string.IsNullOrEmpty(md))
        {
            return (false, "Could not export conversation.");
        }

        string safeName = suggestedTitle;
        foreach (char c in Path.GetInvalidFileNameChars())
        {
            safeName = safeName.Replace(c, '-');
        }
        safeName = safeName.Trim();
        if (string.IsNullOrEmpty(safeName)) safeName = "chat";
        if (safeName.Length > 48) safeName = safeName[..48];

        var dlg = new SaveFileDialog
        {
            Title = "Export Chat as Markdown",
            FileName = $"{safeName}.md",
            DefaultExt = ".md",
            Filter = "Markdown (*.md)|*.md|Text File (*.txt)|*.txt|All Files (*.*)|*.*",
        };

        bool? ok = _app.MainWin.IsVisible ? dlg.ShowDialog(_app.MainWin) : dlg.ShowDialog();
        if (ok != true || string.IsNullOrEmpty(dlg.FileName))
        {
            return (false, "Export cancelled");
        }

        try
        {
            await File.WriteAllTextAsync(dlg.FileName, md);
            return (true, $"Saved {Path.GetFileName(dlg.FileName)}");
        }
        catch (Exception ex)
        {
            return (false, $"Save failed: {ex.Message}");
        }
    }

    public static string? ReadClipboardImageAsDataUrl()
    {
        try
        {
            // 1. Direct PNG stream on clipboard (Chromium/Edge/Snipping Tool)
            if (Clipboard.ContainsData("PNG"))
            {
                if (Clipboard.GetData("PNG") is MemoryStream pngMs && pngMs.Length > 0)
                {
                    pngMs.Position = 0;
                    var dec = BitmapDecoder.Create(pngMs, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
                    if (dec.Frames.Count > 0)
                    {
                        return ScreenCaptureManager.EncodeBitmapSourceToPngDataUrl(dec.Frames[0]);
                    }
                }
            }

            // 2. Standard WPF / Win32 Bitmap (Snipping Tool, PrintScreen, Paint, Office)
            if (Clipboard.ContainsImage())
            {
                BitmapSource? bmp = Clipboard.GetImage();
                if (bmp != null)
                {
                    return ScreenCaptureManager.EncodeBitmapSourceToPngDataUrl(bmp);
                }
            }

            // 3. Copied image file from Windows Explorer
            if (Clipboard.ContainsFileDropList())
            {
                var files = Clipboard.GetFileDropList();
                foreach (string? path in files)
                {
                    if (string.IsNullOrEmpty(path) || !File.Exists(path)) continue;
                    try
                    {
                        using var fs = File.OpenRead(path);
                        var dec = BitmapDecoder.Create(fs, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
                        if (dec.Frames.Count > 0)
                        {
                            return ScreenCaptureManager.EncodeBitmapSourceToPngDataUrl(dec.Frames[0]);
                        }
                    }
                    catch
                    {
                    }
                }
            }
        }
        catch
        {
        }
        return null;
    }

    private static string GetString(JsonElement el, string name, string fallback = "")
    {
        return el.TryGetProperty(name, out var prop) && prop.ValueKind == JsonValueKind.String
            ? (prop.GetString() ?? fallback)
            : fallback;
    }

    private static bool GetBool(JsonElement el, string name, bool fallback)
    {
        if (!el.TryGetProperty(name, out var prop)) return fallback;
        return prop.ValueKind switch
        {
            JsonValueKind.True => true,
            JsonValueKind.False => false,
            _ => fallback,
        };
    }
}
