import Cocoa
import WebKit
import Foundation
import Carbon
import Speech
import AVFoundation

private let kHotKeySignature: OSType = 0x4C414932 // 'LAI2'
private let kHotKeyQuickHUD: UInt32 = 1
private let kHotKeyHeadlessOCR: UInt32 = 2
private let kHotKeyWritingTools: UInt32 = 3
private let kHotKeyVisualIntel: UInt32 = 4

final class ServiceProvider: NSObject {
    weak var delegate: AppDelegate?

    init(delegate: AppDelegate) {
        self.delegate = delegate
    }

    private func runTransform(mode: String, pboard: NSPasteboard, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let text = pboard.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error.pointee = "No text selected." as NSString
            return
        }
        guard let result = delegate?.syncTransform(mode: mode, text: text) else {
            error.pointee = "Local AI backend unavailable or failed." as NSString
            return
        }
        pboard.clearContents()
        pboard.setString(result, forType: .string)
    }

    @objc func proofreadText(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        runTransform(mode: "proofread", pboard: pboard, error: error)
    }

    @objc func rewriteText(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        runTransform(mode: "rewrite", pboard: pboard, error: error)
    }

    @objc func conciseText(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        runTransform(mode: "concise", pboard: pboard, error: error)
    }

    @objc func translateText(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        runTransform(mode: "translate", pboard: pboard, error: error)
    }

    @objc func summarizeText(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        if let text = pboard.string(forType: .string), !text.isEmpty {
            DispatchQueue.main.async {
                self.delegate?.openHud(payload: ["mode": "inspect", "text": text, "tool": "summarize", "auto_run": true])
            }
        }
    }

    @objc func explainCodeText(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        if let text = pboard.string(forType: .string), !text.isEmpty {
            DispatchQueue.main.async {
                self.delegate?.openHud(payload: ["mode": "inspect", "text": text, "tool": "explain", "auto_run": true])
            }
        }
    }

    private func extractFilePaths(_ pboard: NSPasteboard) -> [String] {
        if let urls = pboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] {
            return urls.map { $0.path }
        }
        if let list = pboard.propertyList(forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")) as? [String] {
            return list
        }
        return []
    }

    @objc func ocrFiles(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        if let first = extractFilePaths(pboard).first {
            delegate?.postBackendAsync(path: "/api/capture/file-ocr", body: ["path": first])
        }
    }

    @objc func explainFiles(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        if let first = extractFilePaths(pboard).first {
            delegate?.openFileInHud(filePath: first)
        }
    }

    @objc func indexFolders(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        for path in extractFilePaths(pboard) {
            var isDir: ObjCBool = false
            let target = (FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue)
                ? path
                : (path as NSString).deletingLastPathComponent
            delegate?.postBackendAsync(path: "/api/docs/add-folder", body: ["path": target])
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, WKUIDelegate, WKScriptMessageHandler {
    var window: NSWindow!
    var webView: WKWebView!
    var hudPanel: NSPanel!
    var hudWebView: WKWebView!
    var statusItem: NSStatusItem!
    var pinMenuItem: NSMenuItem!
    var serviceProvider: ServiceProvider!
    var backendProcess: Process?
    var isPinned = false
    let port = 11435

    private var hotKeyRefs: [EventHotKeyRef] = []
    private var hotKeyHandler: EventHandlerRef?

    // Native Apple Speech Recognition + Optional External CLI WAV Recording
    private let audioEngine = AVAudioEngine()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var audioRecorder: AVAudioRecorder?
    private var recordingWavURL: URL?
    private var activeVoiceEngine: String = "apple"
    private var activeVoiceLanguage: String = ""
    private weak var voiceTargetWebView: WKWebView?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let startHidden = CommandLine.arguments.contains("--background")
        setupMenus()
        setupStatusBar()
        startBackend()
        setupMainWindow(showImmediately: !startHidden)
        setupHudPanel()
        registerGlobalHotkeys()

        serviceProvider = ServiceProvider(delegate: self)
        NSApplication.shared.servicesProvider = serviceProvider
        NSUpdateDynamicServices()

        waitAndLoadBackend(retries: 35)
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopVoiceRecognition()
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        if let h = hotKeyHandler {
            RemoveEventHandler(h)
        }
        if let proc = backendProcess, proc.isRunning {
            proc.terminate()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showMainWindow()
        }
        return true
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }

    // Handle localai:// URL scheme for Apple Shortcuts, Spotlight, & CLI
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first, url.scheme?.lowercased() == "localai" else { return }
        let host = (url.host ?? "").lowercased()
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let q = comps?.queryItems?.first(where: { $0.name == "q" })?.value ?? ""

        switch host {
        case "hud":
            openHud(payload: ["mode": "ask", "prompt": q, "auto_run": !q.isEmpty])
        case "ocr":
            triggerHeadlessOcr()
        case "writing-tools":
            triggerWritingToolsHud()
        case "visual":
            triggerVisualIntelligence()
        case "docs", "settings":
            showMainWindow()
            webView.evaluateJavaScript("window.switchTab && window.switchTab('settings')", completionHandler: nil)
        default:
            openHud(payload: ["mode": "ask", "prompt": q, "auto_run": !q.isEmpty])
        }
    }

    // MARK: - Global Carbon Hotkeys (Zero Accessibility Prompt!)
    private func registerGlobalHotkeys() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        InstallEventHandler(
            GetApplicationEventTarget(),
            { (_nextHandler, event, userData) -> OSStatus in
                guard let event = event, let userData = userData else { return noErr }
                var hkID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                guard status == noErr, hkID.signature == kHotKeySignature else { return noErr }
                let appDel = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async {
                    appDel.handleGlobalHotKey(id: hkID.id)
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &hotKeyHandler
        )

        let specs: [(UInt32, UInt32, UInt32)] = [
            (kHotKeyQuickHUD, UInt32(kVK_Space), UInt32(cmdKey | optionKey)),
            (kHotKeyHeadlessOCR, UInt32(kVK_ANSI_O), UInt32(cmdKey | shiftKey | optionKey)),
            (kHotKeyWritingTools, UInt32(kVK_ANSI_W), UInt32(cmdKey | shiftKey | optionKey)),
            (kHotKeyVisualIntel, UInt32(kVK_ANSI_E), UInt32(cmdKey | shiftKey | optionKey)),
        ]
        for (id, keyCode, mods) in specs {
            var hkID = EventHotKeyID(signature: kHotKeySignature, id: id)
            var ref: EventHotKeyRef?
            let st = RegisterEventHotKey(keyCode, mods, hkID, GetApplicationEventTarget(), 0, &ref)
            if st == noErr, let r = ref {
                hotKeyRefs.append(r)
            }
        }
    }

    private func handleGlobalHotKey(id: UInt32) {
        switch id {
        case kHotKeyQuickHUD:
            toggleHud()
        case kHotKeyHeadlessOCR:
            triggerHeadlessOcr()
        case kHotKeyWritingTools:
            triggerWritingToolsHud()
        case kHotKeyVisualIntel:
            triggerVisualIntelligence()
        default:
            break
        }
    }

    // MARK: - Status Bar & Menus
    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem.button {
            if let img = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Local AI") {
                img.isTemplate = true
                btn.image = img
            } else {
                btn.title = "AI"
            }
            btn.toolTip = "Local AI"
        }

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Quick Ask (⌘⌥Space)", action: #selector(toggleHud), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Scan Screen to Clipboard (⌘⇧⌥O)", action: #selector(triggerHeadlessOcr), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Writing Tools (⌘⇧⌥W)", action: #selector(triggerWritingToolsHud), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Ask About Screen (⌘⇧⌥E)", action: #selector(triggerVisualIntelligence), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Open Local AI", action: #selector(showMainWindowObjc), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "New Chat", action: #selector(triggerNewChat), keyEquivalent: ""))
        pinMenuItem = NSMenuItem(title: "Keep Window on Top", action: #selector(toggleAlwaysOnTop), keyEquivalent: "")
        menu.addItem(pinMenuItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit Local AI", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    private func setupMenus() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "Hide Window", action: #selector(hideMainWindow), keyEquivalent: "w"))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(title: "Quit Local AI", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu

        let fileItem = NSMenuItem()
        mainMenu.addItem(fileItem)
        let fileMenu = NSMenu(title: "Actions")
        fileMenu.addItem(NSMenuItem(title: "New Chat", action: #selector(triggerNewChat), keyEquivalent: "n"))
        fileMenu.addItem(NSMenuItem(title: "Command Palette", action: #selector(triggerPalette), keyEquivalent: "k"))
        let ocrItem = NSMenuItem(title: "Quick Screen OCR", action: #selector(triggerQuickOcr), keyEquivalent: "S")
        ocrItem.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(ocrItem)
        fileMenu.addItem(NSMenuItem(title: "Pin Window on Top", action: #selector(toggleAlwaysOnTop), keyEquivalent: "p"))
        fileItem.submenu = fileMenu

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        editMenu.addItem(NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z"))
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Windows & Liquid Glass Backdrop
    private func makeBackdrop(frame: NSRect) -> NSView {
        if let glassType = NSClassFromString("NSGlassEffectView") as? NSView.Type {
            let glass = glassType.init(frame: frame)
            glass.autoresizingMask = [.width, .height]
            return glass
        }
        let effect = NSVisualEffectView(frame: frame)
        effect.autoresizingMask = [.width, .height]
        effect.material = .underWindowBackground
        effect.blendingMode = .behindWindow
        effect.state = .active
        return effect
    }

    private func makeWebView(frame: NSRect) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "localai")
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")
        let wv = WKWebView(frame: frame, configuration: config)
        wv.autoresizingMask = [.width, .height]
        wv.uiDelegate = self
        wv.setValue(false, forKey: "drawsBackground")
        return wv
    }

    private func setupMainWindow(showImmediately: Bool) {
        let rect = NSRect(x: 0, y: 0, width: 1120, height: 760)
        window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Local AI"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 820, height: 560)
        window.delegate = self

        let container = NSView(frame: rect)
        container.autoresizingMask = [.width, .height]
        container.addSubview(makeBackdrop(frame: container.bounds))

        webView = makeWebView(frame: container.bounds)
        webView.loadHTMLString(
            """
            <html><body style="font-family:-apple-system;display:flex;align-items:center;justify-content:center;height:100vh;margin:0;color:#8e8e93;background:transparent;">
            <div>Starting Local AI…</div>
            </body></html>
            """,
            baseURL: nil
        )
        container.addSubview(webView)
        window.contentView = container
        window.center()
        if showImmediately {
            window.makeKeyAndOrderFront(nil)
        }
    }

    private func setupHudPanel() {
        let rect = NSRect(x: 0, y: 0, width: 680, height: 460)
        hudPanel = NSPanel(
            contentRect: rect,
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        hudPanel.title = "Local AI HUD"
        hudPanel.titleVisibility = .hidden
        hudPanel.titlebarAppearsTransparent = true
        hudPanel.isFloatingPanel = true
        hudPanel.level = .floating
        hudPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hudPanel.isReleasedWhenClosed = false
        hudPanel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        hudPanel.standardWindowButton(.zoomButton)?.isHidden = true
        hudPanel.delegate = self

        let container = NSView(frame: rect)
        container.autoresizingMask = [.width, .height]
        container.addSubview(makeBackdrop(frame: container.bounds))

        hudWebView = makeWebView(frame: container.bounds)
        container.addSubview(hudWebView)
        hudPanel.contentView = container
        hudPanel.center()
    }

    // MARK: - Backend Lifecycle & Bridge Helpers
    private func startBackend() {
        guard let resDir = Bundle.main.resourcePath else { return }
        let backendPath = (resDir as NSString).appendingPathComponent("backend.py")
        guard FileManager.default.fileExists(atPath: backendPath) else { return }

        let pythonCandidates = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
        let pythonBin = pythonCandidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/python3"

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pythonBin)
        proc.arguments = [backendPath, "--port", "\(port)"]
        try? proc.run()
        backendProcess = proc
    }

    private func waitAndLoadBackend(retries: Int) {
        let url = URL(string: "http://127.0.0.1:\(port)/api/status")!
        URLSession.shared.dataTask(with: url) { [weak self] _, response, _ in
            guard let self = self else { return }
            if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                DispatchQueue.main.async {
                    self.webView.load(URLRequest(url: URL(string: "http://127.0.0.1:\(self.port)/")!))
                    self.hudWebView.load(URLRequest(url: URL(string: "http://127.0.0.1:\(self.port)/hud")!))
                }
            } else if retries > 0 {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
                    self.waitAndLoadBackend(retries: retries - 1)
                }
            }
        }.resume()
    }

    func syncTransform(mode: String, text: String) -> String? {
        let url = URL(string: "http://127.0.0.1:\(port)/api/transform")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 90
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["mode": mode, "text": text])

        let sem = DispatchSemaphore(value: 0)
        var out: String?
        URLSession.shared.dataTask(with: req) { data, _, _ in
            if let data = data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let ok = obj["ok"] as? Bool, ok,
               let result = obj["result"] as? String {
                out = result
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 92)
        return out
    }

    func postBackendAsync(path: String, body: [String: Any]) {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: req).resume()
    }

    func openFileInHud(filePath: String) {
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/capture/read-file") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["path": filePath])
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let ok = obj["ok"] as? Bool, ok,
                  let content = obj["content"] as? String else { return }
            let name = (obj["name"] as? String) ?? "File"
            DispatchQueue.main.async {
                self?.openHud(payload: [
                    "mode": "inspect",
                    "prompt": "Explain and summarize \(name):",
                    "text": content,
                    "auto_run": true,
                ])
            }
        }.resume()
    }

    // MARK: - Window & HUD Actions
    func showMainWindow() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func showMainWindowObjc() { showMainWindow() }
    @objc private func hideMainWindow() { window.orderOut(nil) }

    func openHud(payload: [String: Any]) {
        hudPanel.center()
        hudPanel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let jsonData = try? JSONSerialization.data(withJSONObject: payload),
           let jsonStr = String(data: jsonData, encoding: .utf8) {
            hudWebView.evaluateJavaScript("window.hudLoad && window.hudLoad(\(jsonStr))", completionHandler: nil)
        }
    }

    @objc func toggleHud() {
        if hudPanel.isVisible {
            hudPanel.orderOut(nil)
        } else {
            openHud(payload: ["mode": "ask"])
        }
    }

    @objc func triggerHeadlessOcr() {
        postBackendAsync(path: "/api/capture/headless-ocr", body: [:])
    }

    @objc func triggerWritingToolsHud() {
        let clip = NSPasteboard.general.string(forType: .string) ?? ""
        openHud(payload: ["mode": "writing", "text": clip])
    }

    @objc func triggerVisualIntelligence() {
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/capture/screen") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let ok = obj["ok"] as? Bool, ok,
                  let dataUrl = obj["data_url"] as? String else { return }
            DispatchQueue.main.async {
                self?.openHud(payload: [
                    "mode": "visual",
                    "image_data_url": dataUrl,
                    "prompt": "Explain what is on my screen and help me with it.",
                    "auto_run": false,
                ])
            }
        }.resume()
    }

    @objc private func toggleAlwaysOnTop() {
        isPinned.toggle()
        window.level = isPinned ? .floating : .normal
        pinMenuItem.state = isPinned ? .on : .off
    }

    @objc private func triggerQuickOcr() {
        showMainWindow()
        webView.evaluateJavaScript("window.quickScreenOcr && window.quickScreenOcr()", completionHandler: nil)
    }

    @objc private func triggerNewChat() {
        showMainWindow()
        webView.evaluateJavaScript("window.newChat && window.newChat()", completionHandler: nil)
    }

    @objc private func triggerPalette() {
        showMainWindow()
        webView.evaluateJavaScript("window.togglePalette && window.togglePalette()", completionHandler: nil)
    }

    // MARK: - JS Bridge (WKScriptMessageHandler) + Native On-Device Voice
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any],
              let action = dict["action"] as? String else { return }
        switch action {
        case "hideHud":
            hudPanel.orderOut(nil)
        case "openMain":
            hudPanel.orderOut(nil)
            showMainWindow()
        case "voiceStart":
            voiceTargetWebView = message.webView
            let engine = (dict["engine"] as? String) ?? "apple"
            let language = (dict["language"] as? String) ?? ""
            startVoiceInput(engine: engine, language: language)
        case "voiceStop":
            stopVoiceInput()
        default:
            break
        }
    }

    private func emitVoiceTranscript(_ text: String, isFinal: Bool) {
        if let encoded = try? JSONSerialization.data(withJSONObject: [text]),
           let arrStr = String(data: encoded, encoding: .utf8) {
            let fin = isFinal ? "true" : "false"
            DispatchQueue.main.async {
                self.voiceTargetWebView?.evaluateJavaScript(
                    "window.onVoiceTranscript && window.onVoiceTranscript((\(arrStr))[0], \(fin))",
                    completionHandler: nil
                )
            }
        }
    }

    private func emitVoiceError(_ message: String) {
        if let encoded = try? JSONSerialization.data(withJSONObject: [message]),
           let arrStr = String(data: encoded, encoding: .utf8) {
            DispatchQueue.main.async {
                self.voiceTargetWebView?.evaluateJavaScript(
                    "window.onVoiceError && window.onVoiceError((\(arrStr))[0])",
                    completionHandler: nil
                )
            }
        }
    }

    private func startVoiceInput(engine: String, language: String) {
        stopVoiceRecognition()
        activeVoiceEngine = engine
        activeVoiceLanguage = language
        if engine == "apple" || engine.isEmpty {
            startAppleSpeech(language: language)
        } else {
            startWavRecording()
        }
    }

    private func stopVoiceInput() {
        if let recorder = audioRecorder {
            recorder.stop()
            audioRecorder = nil
            if let wavURL = recordingWavURL {
                recordingWavURL = nil
                transcribeRecordedWav(wavURL: wavURL, engine: activeVoiceEngine, language: activeVoiceLanguage)
                return
            }
        }
        stopVoiceRecognition()
    }

    private func startAppleSpeech(language: String) {
        SFSpeechRecognizer.requestAuthorization { [weak self] auth in
            guard let self = self else { return }
            guard auth == .authorized else {
                self.emitVoiceError("Speech Recognition permission is required in System Settings.")
                return
            }
            DispatchQueue.main.async {
                let recognizer: SFSpeechRecognizer? = language.isEmpty
                    ? SFSpeechRecognizer()
                    : (SFSpeechRecognizer(locale: Locale(identifier: language)) ?? SFSpeechRecognizer())
                guard let recognizer = recognizer, recognizer.isAvailable else {
                    self.emitVoiceError("Apple Speech Recognition is currently unavailable.")
                    return
                }
                let req = SFSpeechAudioBufferRecognitionRequest()
                req.shouldReportPartialResults = true
                if recognizer.supportsOnDeviceRecognition {
                    req.requiresOnDeviceRecognition = true
                }
                self.recognitionRequest = req

                let inputNode = self.audioEngine.inputNode
                let format = inputNode.outputFormat(forBus: 0)
                inputNode.removeTap(onBus: 0)
                inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                    req.append(buffer)
                }
                self.audioEngine.prepare()
                do {
                    try self.audioEngine.start()
                } catch {
                    self.emitVoiceError("Could not start microphone input.")
                    self.stopVoiceRecognition()
                    return
                }

                self.recognitionTask = recognizer.recognitionTask(with: req) { [weak self] result, error in
                    guard let self = self else { return }
                    if let res = result {
                        self.emitVoiceTranscript(res.bestTranscription.formattedString, isFinal: res.isFinal)
                        if res.isFinal {
                            self.stopVoiceRecognition()
                        }
                    } else if error != nil {
                        self.stopVoiceRecognition()
                    }
                }
            }
        }
    }

    private func startWavRecording() {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            guard let self = self else { return }
            guard granted else {
                self.emitVoiceError("Microphone permission is required in System Settings.")
                return
            }
            DispatchQueue.main.async {
                let tmpURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("localai-voice-\(UUID().uuidString).wav")
                let settings: [String: Any] = [
                    AVFormatIDKey: Int(kAudioFormatLinearPCM),
                    AVSampleRateKey: 16000.0,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsFloatKey: false,
                ]
                do {
                    let rec = try AVAudioRecorder(url: tmpURL, settings: settings)
                    rec.prepareToRecord()
                    guard rec.record() else {
                        self.emitVoiceError("Could not start audio recording.")
                        return
                    }
                    self.audioRecorder = rec
                    self.recordingWavURL = tmpURL
                } catch {
                    self.emitVoiceError("Microphone recording failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func transcribeRecordedWav(wavURL: URL, engine: String, language: String) {
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/voice/transcribe") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 65
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "wav_path": wavURL.path,
            "engine": engine,
            "language": language,
        ])
        URLSession.shared.dataTask(with: req) { [weak self] data, _, err in
            guard let self = self else { return }
            if let err = err {
                self.emitVoiceError(err.localizedDescription)
                return
            }
            guard let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                self.emitVoiceError("Voice transcription failed.")
                return
            }
            if let ok = obj["ok"] as? Bool, ok, let txt = obj["text"] as? String {
                self.emitVoiceTranscript(txt, isFinal: true)
            } else {
                let msg = (obj["error"] as? String) ?? "Voice transcription failed."
                self.emitVoiceError(msg)
            }
        }.resume()
    }

    private func stopVoiceRecognition() {
        if let rec = audioRecorder {
            rec.stop()
            audioRecorder = nil
        }
        if let wav = recordingWavURL {
            try? FileManager.default.removeItem(at: wav)
            recordingWavURL = nil
        }
        if audioEngine.isRunning {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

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
        panel.begin { resp in
            completionHandler(resp == .OK ? panel.urls : nil)
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.activate(ignoringOtherApps: true)
app.run()
