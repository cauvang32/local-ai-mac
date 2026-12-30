import Cocoa
import WebKit
import AVFoundation
import Speech
import ServiceManagement
import UserNotifications
import UniformTypeIdentifiers

final class NativeBridge: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    weak var appDelegate: AppDelegate?

    init(appDelegate: AppDelegate) {
        self.appDelegate = appDelegate
    }

    func makeWebView(frame: NSRect, token: String) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "localai")
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")

        // Inject native environment flags & automatic X-LocalAI-Token header for same-origin /api/* fetch calls
        let safeToken = token.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let bootstrapJS = """
        (function() {
          window.__LOCALAI_NATIVE__ = true;
          window.__LOCALAI_PLATFORM__ = "macos";
          window.__LOCALAI_TOKEN__ = "\(safeToken)";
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
        """
        let script = WKUserScript(source: bootstrapJS, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        config.userContentController.addUserScript(script)

        let wv = WKWebView(frame: frame, configuration: config)
        wv.autoresizingMask = [.width, .height]
        wv.uiDelegate = self
        wv.navigationDelegate = self
        wv.setValue(false, forKey: "drawsBackground")
        return wv
    }

    // MARK: - Safe Swift -> JS Invocation
    static func callJS(_ webView: WKWebView?, body: String, arguments: [String: Any] = [:]) {
        guard let webView = webView else { return }
        DispatchQueue.main.async {
            webView.callAsyncJavaScript(body, arguments: arguments, in: nil, in: .page, completionHandler: nil)
        }
    }

    // MARK: - WKScriptMessageHandler
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let app = appDelegate,
              let dict = message.body as? [String: Any],
              let action = dict["action"] as? String else { return }

        let senderWV = message.webView
        let reqId = dict["reqId"] as? String

        switch action {
        case "hideHud":
            app.hideHud()

        case "openMain":
            app.hideHud(restorePreviousApp: false)
            app.showMainWindow()

        case "openImageInScan":
            let dataURL = (dict["image_data_url"] as? String) ?? ""
            if !dataURL.isEmpty {
                app.openImageInMainScan(dataURL: dataURL)
            } else {
                app.hideHud(restorePreviousApp: false)
                app.showMainWindow()
            }

        case "openConversationInMain":
            let convId = (dict["conv_id"] as? String) ?? ""
            app.openConversationInMainWindow(convId: convId)

        case "visionOcr":
            let dataURL = (dict["image_data_url"] as? String) ?? ""
            DispatchQueue.global(qos: .userInitiated).async {
                let res = VisionOCRManager.shared.recognize(dataURL: dataURL)
                Self.resolveRequest(senderWV, reqId: reqId, payload: [
                    "ok": res.ok,
                    "text": res.text,
                    "barcodes": res.barcodes,
                    "elapsed_ms": res.elapsedMs,
                    "error": res.error,
                ])
            }

        case "replaceSelection":
            let text = (dict["text"] as? String) ?? ""
            app.replacePreviousAppSelection(with: text) { ok, msg in
                Self.resolveRequest(senderWV, reqId: reqId, payload: ["ok": ok, "message": msg])
            }

        case "speakText":
            let text = (dict["text"] as? String) ?? ""
            let lang = (dict["language"] as? String) ?? ""
            VisionOCRManager.shared.speak(text, language: lang)

        case "stopSpeaking":
            VisionOCRManager.shared.stopSpeaking()

        case "openExternalUrl":
            let raw = (dict["url"] as? String) ?? ""
            if let url = URL(string: raw),
               let scheme = url.scheme?.lowercased(),
               ["http", "https", "mailto", "weather"].contains(scheme) {
                NSWorkspace.shared.open(url)
            }

        case "setGlobalCmdShiftS":
            let enabled = (dict["enabled"] as? Bool) ?? true
            app.setGlobalCmdShiftSEnabled(enabled)
            Self.resolveRequest(senderWV, reqId: reqId, payload: ["ok": true, "enabled": enabled])

        case "retryBackend":
            app.restartBackendAndReload()

        case "voiceStart":
            let engine = (dict["engine"] as? String) ?? "apple"
            let language = (dict["language"] as? String) ?? ""
            app.voiceManager.start(engine: engine, language: language, target: senderWV)

        case "voiceStop":
            app.voiceManager.stop()

        case "captureArea":
            let hideList = [app.mainWindow, app.hudPanel].compactMap { $0 }
            app.screenCapture.captureInteractiveArea(hideWindows: hideList) { result in
                Self.resolveRequest(senderWV, reqId: reqId, payload: [
                    "ok": result.ok,
                    "data_url": result.dataURL,
                    "barcodes": result.barcodes,
                    "error": result.error,
                    "cancelled": result.cancelled,
                ])
            }

        case "capturePicker":
            app.screenCapture.captureWithSystemPicker { result in
                Self.resolveRequest(senderWV, reqId: reqId, payload: [
                    "ok": result.ok,
                    "data_url": result.dataURL,
                    "error": result.error,
                    "cancelled": result.cancelled,
                ])
            }

        case "pickFolder":
            pickFolderSheet(for: app.mainWindow) { folderPath in
                if let path = folderPath {
                    Self.resolveRequest(senderWV, reqId: reqId, payload: ["ok": true, "path": path])
                } else {
                    Self.resolveRequest(senderWV, reqId: reqId, payload: ["ok": false, "cancelled": true])
                }
            }

        case "exportMarkdown":
            let convId = (dict["convId"] as? String) ?? ""
            let title = (dict["title"] as? String) ?? "chat-\(convId)"
            exportMarkdownSheet(convId: convId, suggestedTitle: title, app: app) { ok, msg in
                Self.resolveRequest(senderWV, reqId: reqId, payload: ["ok": ok, "message": msg])
            }

        case "readClipboardImage":
            if let dataURL = readClipboardImageAsDataURL() {
                Self.resolveRequest(senderWV, reqId: reqId, payload: ["ok": true, "data_url": dataURL])
            } else {
                Self.resolveRequest(senderWV, reqId: reqId, payload: ["ok": false, "error": "No image found on macOS clipboard."])
            }

        case "checkPermissions":
            gatherPermissions { perms in
                Self.resolveRequest(senderWV, reqId: reqId, payload: perms)
            }

        case "openSystemSettings":
            let pane = (dict["pane"] as? String) ?? "screen"
            openSettingsPane(pane)

        case "requestPermission":
            let kind = (dict["kind"] as? String) ?? ""
            requestPermission(kind: kind) { [weak self] in
                self?.gatherPermissions { perms in
                    Self.resolveRequest(senderWV, reqId: reqId, payload: perms)
                }
            }

        case "setLoginItem":
            let enabled = (dict["enabled"] as? Bool) ?? false
            setLoginItem(enabled: enabled) { ok, message, active in
                Self.resolveRequest(senderWV, reqId: reqId, payload: [
                    "ok": ok, "message": message, "launch_at_login": active,
                ])
            }

        case "syncToolbarState":
            let providersRaw = (dict["providers"] as? [[String: Any]]) ?? []
            let providers: [(id: String, name: String)] = providersRaw.compactMap { item in
                guard let id = item["id"] as? String, let name = item["name"] as? String else { return nil }
                return (id: id, name: name)
            }
            let selectedID = (dict["selectedEngine"] as? String) ?? ""
            let hasFiles = (dict["hasIndexedFiles"] as? Bool) ?? false
            let useDocs = (dict["hudUseDocs"] as? Bool) ?? hasFiles
            let statusLabel = dict["statusLabel"] as? String
            DispatchQueue.main.async {
                if senderWV == app.mainWebView {
                    app.mainToolbar?.updateEngines(providers, selectedID: selectedID)
                    if let lbl = statusLabel, !lbl.isEmpty {
                        app.updateStatusBarLabel(lbl)
                    }
                } else if senderWV == app.hudWebView {
                    app.hudHeader?.updateEngines(providers, selectedID: selectedID)
                    app.hudHeader?.updateDocs(visible: hasFiles, checked: useDocs)
                }
            }

        case "notify":
            let title = (dict["title"] as? String) ?? "Local AI"
            let body = (dict["body"] as? String) ?? ""
            app.sendNativeNotification(title: title, body: body)

        case "startWindowDrag":
            if let win = senderWV?.window, let event = NSApp.currentEvent, event.type == .leftMouseDown {
                win.performDrag(with: event)
            }

        default:
            break
        }
    }

    private static func resolveRequest(_ webView: WKWebView?, reqId: String?, payload: [String: Any]) {
        guard let reqId = reqId else { return }
        callJS(
            webView,
            body: "window.__resolveNative && window.__resolveNative(reqId, payload);",
            arguments: ["reqId": reqId, "payload": payload]
        )
    }

    // MARK: - Native Panels (NSOpenPanel / NSSavePanel)
    private func pickFolderSheet(for window: NSWindow?, completion: @escaping (String?) -> Void) {
        DispatchQueue.main.async {
            let panel = NSOpenPanel()
            panel.title = "Select Folder for My Files"
            panel.prompt = "Add Folder"
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            if let win = window, win.isVisible {
                panel.beginSheetModal(for: win) { resp in
                    completion(resp == .OK ? panel.url?.path : nil)
                }
            } else {
                panel.begin { resp in
                    completion(resp == .OK ? panel.url?.path : nil)
                }
            }
        }
    }

    private func exportMarkdownSheet(convId: String, suggestedTitle: String, app: AppDelegate, completion: @escaping (Bool, String) -> Void) {
        guard !convId.isEmpty else {
            completion(false, "Start a conversation first.")
            return
        }
        app.backend.fetchMarkdownExport(convId: convId) { markdown in
            guard let markdown = markdown else {
                DispatchQueue.main.async { completion(false, "Could not export conversation.") }
                return
            }
            DispatchQueue.main.async {
                let panel = NSSavePanel()
                panel.title = "Export Chat as Markdown"
                let sanitized = suggestedTitle
                    .components(separatedBy: CharacterSet(charactersIn: "/:\\?%*|\"<>"))
                    .joined(separator: "-")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                panel.nameFieldStringValue = "\(sanitized.isEmpty ? "chat" : String(sanitized.prefix(48))).md"
                if let mdType = UTType(filenameExtension: "md") {
                    panel.allowedContentTypes = [mdType, .plainText]
                } else {
                    panel.allowedContentTypes = [.plainText]
                }

                let handleResult: (NSApplication.ModalResponse) -> Void = { resp in
                    guard resp == .OK, let dest = panel.url else {
                        completion(false, "Export cancelled")
                        return
                    }
                    do {
                        try markdown.write(to: dest, atomically: true, encoding: .utf8)
                        completion(true, "Saved \(dest.lastPathComponent)")
                    } catch {
                        completion(false, "Save failed: \(error.localizedDescription)")
                    }
                }

                if let win = app.mainWindow, win.isVisible {
                    panel.beginSheetModal(for: win, completionHandler: handleResult)
                } else {
                    panel.begin(completionHandler: handleResult)
                }
            }
        }
    }

    // MARK: - Native Clipboard Image Reader (PNG, TIFF, JPEG, HEIC, PDF, File URLs)
    private func readClipboardImageAsDataURL() -> String? {
        let pb = NSPasteboard.general
        var nsImage: NSImage?

        if let images = pb.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage], let first = images.first {
            nsImage = first
        } else if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            for url in urls {
                if let img = NSImage(contentsOf: url) {
                    nsImage = img
                    break
                }
            }
        }

        guard let image = nsImage else { return nil }
        var rect = NSRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            return nil
        }
        return ScreenCaptureManager.encodeResizedPNGDataURL(cgImage, maxDim: 1600)
    }

    // MARK: - Live macOS Permissions & Login Item (SMAppService)
    private func gatherPermissions(completion: @escaping ([String: Any]) -> Void) {
        let screenGranted = ScreenCaptureManager.hasPermission()
        let micStatus: String = {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: return "granted"
            case .notDetermined: return "not_determined"
            default: return "denied"
            }
        }()
        let speechStatus: String = {
            switch SFSpeechRecognizer.authorizationStatus() {
            case .authorized: return "granted"
            case .notDetermined: return "not_determined"
            default: return "denied"
            }
        }()
        let loginEnabled: Bool = {
            if SMAppService.mainApp.status == .enabled { return true }
            let legacy = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/LaunchAgents/dev.quocanh.localai.plist")
            return FileManager.default.fileExists(atPath: legacy.path)
        }()

        let toolPerms = MacToolsManager.shared.permissionsSnapshot()
        let finish: (String) -> Void = { notifStatus in
            completion([
                "screen_recording": screenGranted ? "granted" : "denied",
                "microphone": micStatus,
                "speech": speechStatus,
                "notifications": notifStatus,
                "accessibility": toolPerms["accessibility"] ?? "denied",
                "calendar": toolPerms["calendar"] ?? "not_determined",
                "reminders": toolPerms["reminders"] ?? "not_determined",
                "contacts": toolPerms["contacts"] ?? "not_determined",
                "launch_at_login": loginEnabled,
            ])
        }

        if Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                let st: String
                switch settings.authorizationStatus {
                case .authorized, .provisional: st = "granted"
                case .notDetermined: st = "not_determined"
                default: st = "denied"
                }
                DispatchQueue.main.async { finish(st) }
            }
        } else {
            finish("not_determined")
        }
    }

    private func openSettingsPane(_ pane: String) {
        let urlStr: String
        switch pane {
        case "screen":
            urlStr = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        case "microphone":
            urlStr = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        case "speech":
            urlStr = "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition"
        case "notifications":
            urlStr = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
        case "loginItems":
            urlStr = "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"
        case "accessibility":
            urlStr = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        case "calendar":
            urlStr = "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars"
        case "reminders":
            urlStr = "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders"
        case "contacts":
            urlStr = "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts"
        case "automation":
            urlStr = "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
        default:
            urlStr = "x-apple.systempreferences:com.apple.preference.security"
        }
        if let url = URL(string: urlStr) {
            NSWorkspace.shared.open(url)
        }
    }

    private func requestPermission(kind: String, completion: @escaping () -> Void) {
        switch kind {
        case "screen":
            _ = ScreenCaptureManager.requestPermission()
            if !ScreenCaptureManager.hasPermission() {
                ScreenCaptureManager.openSystemSettings()
            }
            completion()
        case "microphone":
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                DispatchQueue.main.async { completion() }
            }
        case "speech":
            SFSpeechRecognizer.requestAuthorization { _ in
                DispatchQueue.main.async { completion() }
            }
        case "notifications":
            if Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil {
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in
                    DispatchQueue.main.async { completion() }
                }
            } else {
                completion()
            }
        case "accessibility":
            _ = SelectionBridge.requestAccessibilityPermission()
            completion()
        default:
            completion()
        }
    }

    private func setLoginItem(enabled: Bool, completion: @escaping (Bool, String, Bool) -> Void) {
        // Remove legacy LaunchAgent plist so we don't double-launch
        let legacyPlist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/dev.quocanh.localai.plist")
        try? FileManager.default.removeItem(at: legacyPlist)

        do {
            if enabled {
                try SMAppService.mainApp.register()
                completion(true, "Launch at Login enabled in System Settings", SMAppService.mainApp.status == .enabled)
            } else {
                try SMAppService.mainApp.unregister()
                completion(true, "Launch at Login disabled", false)
            }
        } catch {
            // Fall back to LaunchAgent if running outside /Applications where SMAppService may require approval
            appDelegate?.backend.postJSON(path: "/api/system/launch-agent", body: ["enabled": enabled]) { obj in
                let ok = (obj?["ok"] as? Bool) ?? false
                let msg = (obj?["message"] as? String) ?? error.localizedDescription
                let active = (obj?["launch_at_login"] as? Bool) ?? enabled
                DispatchQueue.main.async {
                    completion(ok, msg, active)
                }
            }
        }
    }

    // MARK: - WKNavigationDelegate (Prevent External Link Trap + Flush Cold-Start Queues)
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let scheme = (url.scheme ?? "").lowercased()
        if scheme == "about" || scheme == "data" {
            decisionHandler(.allow)
            return
        }
        if let port = appDelegate?.backend.port,
           (url.host == "127.0.0.1" || url.host == "localhost") && url.port == port {
            decisionHandler(.allow)
            return
        }
        if scheme == "http" || scheme == "https" || scheme == "mailto" {
            NSWorkspace.shared.open(url)
        }
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        appDelegate?.webViewDidFinishLoad(webView)
    }

    // MARK: - WKUIDelegate (Open Panels & Popups)
    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping ([URL]?) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        if let win = webView.window, win.isVisible {
            panel.beginSheetModal(for: win) { resp in
                completionHandler(resp == .OK ? panel.urls : nil)
            }
        } else {
            panel.begin { resp in
                completionHandler(resp == .OK ? panel.urls : nil)
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            if let port = appDelegate?.backend.port, url.host == "127.0.0.1" && url.port == port {
                return nil
            }
            NSWorkspace.shared.open(url)
        }
        return nil
    }
}
