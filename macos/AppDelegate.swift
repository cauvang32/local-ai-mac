import Cocoa
import WebKit
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let backend = BackendManager()
    let screenCapture = ScreenCaptureManager()
    private(set) var voiceManager: VoiceInputManager!
    private var hotKeyManager: GlobalHotKeyManager!
    private var nativeBridge: NativeBridge!
    private var serviceProvider: ServiceProvider!

    var mainWindow: NSWindow!
    var mainWebView: WKWebView!
    var mainToolbar: MainToolbarController?

    var hudPanel: HUDPanel!
    var hudWebView: WKWebView!
    var hudHeader: HUDHeaderView?

    private var statusItem: NSStatusItem!
    private var statusEngineItem: NSMenuItem!
    private var statusPinMenuItem: NSMenuItem!
    private var viewPinMenuItem: NSMenuItem!
    private var isPinned = false

    private var mainLoaded = false
    private var hudLoaded = false
    private var pendingMainJS: [() -> Void] = []
    private var pendingHudPayload: [String: Any]?
    private var previousFrontApp: NSRunningApplication?
    private var accentObserver: NSObjectProtocol?

    // MARK: - Application Lifecycle
    func applicationDidFinishLaunching(_ notification: Notification) {
        let startHidden = CommandLine.arguments.contains("--background")

        nativeBridge = NativeBridge(appDelegate: self)
        voiceManager = VoiceInputManager(
            backend: backend,
            onTranscript: { webView, text, isFinal in
                NativeBridge.callJS(
                    webView,
                    body: "window.onVoiceTranscript && window.onVoiceTranscript(text, isFinal);",
                    arguments: ["text": text, "isFinal": isFinal]
                )
            },
            onError: { webView, message in
                NativeBridge.callJS(
                    webView,
                    body: "window.onVoiceError && window.onVoiceError(msg);",
                    arguments: ["msg": message]
                )
            }
        )

        setupMenus()
        setupStatusBar()
        setupWindows(showMainImmediately: !startHidden)
        observeSystemAccentColor()

        hotKeyManager = GlobalHotKeyManager { [weak self] action in
            self?.handleGlobalHotKey(action)
        }
        let enableCmdShiftS = UserDefaults.standard.object(forKey: "LocalAIGlobalCmdShiftS") as? Bool ?? true
        hotKeyManager.registerAll(includeCmdShiftS: enableCmdShiftS)

        serviceProvider = ServiceProvider(delegate: self)
        NSApplication.shared.servicesProvider = serviceProvider
        NSUpdateDynamicServices()

        if Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }

        startBackendAndLoad()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let obs = accentObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        voiceManager.stopAll()
        hotKeyManager.unregisterAll()
        backend.stop()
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

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "New Chat", action: #selector(triggerNewChat), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Quick Ask HUD", action: #selector(toggleHud), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Capture Screen Area", action: #selector(triggerQuickOcr), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Pick Window or Display…", action: #selector(triggerWindowPickerScan), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Settings…", action: #selector(openSettingsTab), keyEquivalent: ""))
        return menu
    }

    // MARK: - NSWindowDelegate
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender == hudPanel {
            hideHud()
            return false
        }
        sender.orderOut(nil)
        return false
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let win = notification.object as? NSWindow else { return }
        if win == mainWindow {
            NativeBridge.callJS(mainWebView, body: "document.body.classList.remove('window-inactive');")
        } else if win == hudPanel {
            NativeBridge.callJS(hudWebView, body: "document.body.classList.remove('window-inactive');")
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        guard let win = notification.object as? NSWindow else { return }
        if win == mainWindow {
            NativeBridge.callJS(mainWebView, body: "document.body.classList.add('window-inactive');")
        } else if win == hudPanel {
            NativeBridge.callJS(hudWebView, body: "document.body.classList.add('window-inactive');")
        }
    }

    // MARK: - localai:// URL Scheme (Apple Shortcuts, Spotlight, CLI)
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first, url.scheme?.lowercased() == "localai" else { return }
        let host = (url.host ?? "").lowercased()
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let q = comps?.queryItems?.first(where: { $0.name == "q" })?.value ?? ""

        switch host {
        case "hud", "ask":
            openHud(payload: ["mode": "ask", "prompt": q, "auto_run": !q.isEmpty])
        case "ocr":
            triggerHeadlessOcr()
        case "writing-tools":
            triggerWritingToolsHud()
        case "visual":
            triggerVisualIntelligence()
        case "scan":
            triggerQuickOcr()
        case "docs", "settings":
            openSettingsTab()
        default:
            openHud(payload: ["mode": "ask", "prompt": q, "auto_run": !q.isEmpty])
        }
    }

    // MARK: - Window Setup & Backend Boot
    private func setupWindows(showMainImmediately: Bool) {
        mainWebView = nativeBridge.makeWebView(frame: NSRect(x: 0, y: 0, width: 1120, height: 760), token: backend.sessionToken)
        hudWebView = nativeBridge.makeWebView(frame: NSRect(x: 0, y: 0, width: 680, height: 420), token: backend.sessionToken)

        let (win, tb) = WindowChromeBuilder.makeMainWindow(delegate: self, webView: mainWebView)
        mainWindow = win
        mainToolbar = tb

        let (panel, hdr) = WindowChromeBuilder.makeHudPanel(delegate: self, webView: hudWebView)
        hudPanel = panel
        hudHeader = hdr

        hdr.onEngineSelected = { [weak self] providerID in
            NativeBridge.callJS(
                self?.hudWebView,
                body: "window.setHudEngine && window.setHudEngine(id);",
                arguments: ["id": providerID]
            )
        }
        hdr.onDocsToggled = { [weak self] enabled in
            NativeBridge.callJS(
                self?.hudWebView,
                body: "window.setHudUseDocs && window.setHudUseDocs(enabled);",
                arguments: ["enabled": enabled]
            )
        }
        hdr.onOpenMainApp = { [weak self] in
            self?.hideHud(restorePreviousApp: false)
            self?.showMainWindow()
        }
        hdr.onClose = { [weak self] in
            self?.hideHud()
        }

        showLoadingPage(message: "Starting Local AI…", isError: false)
        if showMainImmediately {
            mainWindow.makeKeyAndOrderFront(nil)
        }
    }

    private func showLoadingPage(message: String, isError: Bool) {
        let escaped = message
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let retryBlock = isError
            ? """
              <button onclick="window.webkit.messageHandlers.localai.postMessage({action:'retryBackend'})"
                style="margin-top:14px;padding:7px 16px;border-radius:999px;border:0;background:#0a84ff;color:#fff;font-size:13px;font-weight:500;cursor:pointer;">
                Retry Starting Backend
              </button>
              """
            : ""
        let color = isError ? "#ff453a" : "#8e8e93"
        let html = """
        <!DOCTYPE html><html><body style="font-family:-apple-system,BlinkMacSystemFont,sans-serif;display:flex;flex-direction:column;align-items:center;justify-content:center;height:100vh;margin:0;padding:24px;text-align:center;color:\(color);background:transparent;-webkit-user-select:none;">
          <div style="font-size:14px;font-weight:500;max-width:460px;line-height:1.5;">\(escaped)</div>
          \(retryBlock)
        </body></html>
        """
        mainWebView.loadHTMLString(html, baseURL: nil)
    }

    private func startBackendAndLoad() {
        mainLoaded = false
        hudLoaded = false
        backend.start()
        backend.waitUntilReady(retries: 45) { [weak self] ready, errMsg in
            guard let self = self else { return }
            if ready {
                if let mainURL = URL(string: "\(self.backend.baseURLString)/"),
                   let hudURL = URL(string: "\(self.backend.baseURLString)/hud") {
                    self.mainWebView.load(URLRequest(url: mainURL))
                    self.hudWebView.load(URLRequest(url: hudURL))
                }
            } else {
                self.showLoadingPage(message: errMsg ?? "Could not start Local AI backend.", isError: true)
            }
        }
    }

    func restartBackendAndReload() {
        showLoadingPage(message: "Restarting Local AI…", isError: false)
        startBackendAndLoad()
    }

    func webViewDidFinishLoad(_ webView: WKWebView) {
        pushSystemAccentColor(to: webView)
        if webView == mainWebView, webView.url?.host == "127.0.0.1" {
            mainLoaded = true
            let actions = pendingMainJS
            pendingMainJS.removeAll()
            actions.forEach { $0() }
        } else if webView == hudWebView, webView.url?.host == "127.0.0.1" {
            hudLoaded = true
            if let payload = pendingHudPayload {
                pendingHudPayload = nil
                deliverHudPayload(payload)
            }
        }
    }

    private func runOnMainWebView(_ block: @escaping () -> Void) {
        if mainLoaded {
            block()
        } else {
            pendingMainJS.append(block)
        }
    }

    // MARK: - Live System Accent Color Sync
    private func observeSystemAccentColor() {
        accentObserver = NotificationCenter.default.addObserver(
            forName: NSColor.systemColorsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.pushSystemAccentColor(to: self.mainWebView)
            self.pushSystemAccentColor(to: self.hudWebView)
        }
    }

    private func pushSystemAccentColor(to webView: WKWebView) {
        guard let rgb = NSColor.controlAccentColor.usingColorSpace(.sRGB) else { return }
        let r = Int((rgb.redComponent * 255).rounded())
        let g = Int((rgb.greenComponent * 255).rounded())
        let b = Int((rgb.blueComponent * 255).rounded())
        NativeBridge.callJS(
            webView,
            body: "window.applyNativeTheme && window.applyNativeTheme(r, g, b);",
            arguments: ["r": r, "g": g, "b": b]
        )
    }

    func updateStatusBarLabel(_ text: String) {
        statusEngineItem?.title = "Local AI — \(text)"
    }

    // MARK: - Native Notifications
    func sendNativeNotification(title: String, body: String) {
        let trimmed = String(body.replacingOccurrences(of: "\n", with: " ").prefix(180))
        guard Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = trimmed
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    // MARK: - Menus & Status Bar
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
        statusEngineItem = NSMenuItem(title: "Local AI", action: nil, keyEquivalent: "")
        statusEngineItem.isEnabled = false
        menu.addItem(statusEngineItem)
        menu.addItem(NSMenuItem.separator())

        let items: [(String, Selector, String)] = [
            ("Quick Ask (⌘⌥Space)", #selector(toggleHud), "sparkles"),
            ("Capture Screen to HUD (⌘⇧S)", #selector(triggerQuickOcr), "viewfinder"),
            ("Pick Window or Display to HUD (⌘⇧D)", #selector(triggerWindowPickerScan), "macwindow.on.rectangle"),
            ("Scan Screen to Clipboard (⌘⇧⌥O)", #selector(triggerHeadlessOcr), "doc.text.viewfinder"),
            ("Writing Tools (⌘⇧⌥W)", #selector(triggerWritingToolsHud), "wand.and.stars"),
            ("Ask About Screen (⌘⇧⌥E)", #selector(triggerVisualIntelligence), "eye"),
        ]
        for (title, sel, sym) in items {
            let mi = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            mi.target = self
            mi.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)
            menu.addItem(mi)
        }

        menu.addItem(NSMenuItem.separator())

        let openItem = NSMenuItem(title: "Open Local AI", action: #selector(showMainWindowObjc), keyEquivalent: "")
        openItem.target = self
        openItem.image = NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)
        menu.addItem(openItem)

        let newChatItem = NSMenuItem(title: "New Chat", action: #selector(triggerNewChat), keyEquivalent: "")
        newChatItem.target = self
        newChatItem.image = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: nil)
        menu.addItem(newChatItem)

        statusPinMenuItem = NSMenuItem(title: "Float Window on Top", action: #selector(toggleAlwaysOnTop), keyEquivalent: "")
        statusPinMenuItem.target = self
        statusPinMenuItem.image = NSImage(systemSymbolName: "pin", accessibilityDescription: nil)
        menu.addItem(statusPinMenuItem)

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettingsTab), keyEquivalent: "")
        settingsItem.target = self
        settingsItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        menu.addItem(settingsItem)

        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit Local AI", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    private func setupMenus() {
        let mainMenu = NSMenu()

        // 1. Application Menu
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu(title: "Local AI")
        appMenu.addItem(NSMenuItem(title: "About Local AI", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""))
        appMenu.addItem(NSMenuItem.separator())
        let prefsItem = NSMenuItem(title: "Settings…", action: #selector(openSettingsTab), keyEquivalent: ",")
        prefsItem.target = self
        appMenu.addItem(prefsItem)
        appMenu.addItem(NSMenuItem.separator())
        let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "Services")
        servicesItem.submenu = servicesMenu
        appMenu.addItem(servicesItem)
        NSApp.servicesMenu = servicesMenu
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(title: "Hide Local AI", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        let hideOthers = NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(NSMenuItem(title: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: ""))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(title: "Quit Local AI", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu

        // 2. File Menu
        let fileItem = NSMenuItem()
        mainMenu.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        let newChatItem = NSMenuItem(title: "New Chat", action: #selector(triggerNewChat), keyEquivalent: "n")
        newChatItem.target = self
        fileMenu.addItem(newChatItem)
        let exportItem = NSMenuItem(title: "Export Chat as Markdown…", action: #selector(triggerExportChat), keyEquivalent: "e")
        exportItem.target = self
        fileMenu.addItem(exportItem)
        fileMenu.addItem(NSMenuItem.separator())
        // Uses responder chain performClose: so ⌘W closes whichever window (Main or HUD) is currently key!
        fileMenu.addItem(NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        fileItem.submenu = fileMenu

        // 3. Edit Menu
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

        // 4. View Menu
        let viewItem = NSMenuItem()
        mainMenu.addItem(viewItem)
        let viewMenu = NSMenu(title: "View")
        let chatTab = NSMenuItem(title: "Chat", action: #selector(openChatTab), keyEquivalent: "1")
        chatTab.target = self
        viewMenu.addItem(chatTab)
        let scanTab = NSMenuItem(title: "Scan", action: #selector(openScanTab), keyEquivalent: "2")
        scanTab.target = self
        viewMenu.addItem(scanTab)
        let setTab = NSMenuItem(title: "Settings", action: #selector(openSettingsTab), keyEquivalent: "3")
        setTab.target = self
        viewMenu.addItem(setTab)
        viewMenu.addItem(NSMenuItem.separator())
        let toggleSide = NSMenuItem(title: "Toggle Sidebar", action: #selector(triggerToggleSidebar), keyEquivalent: "\\")
        toggleSide.target = self
        viewMenu.addItem(toggleSide)
        let palette = NSMenuItem(title: "Command Palette", action: #selector(triggerPalette), keyEquivalent: "k")
        palette.target = self
        viewMenu.addItem(palette)
        viewMenu.addItem(NSMenuItem.separator())
        viewPinMenuItem = NSMenuItem(title: "Float Window on Top", action: #selector(toggleAlwaysOnTop), keyEquivalent: "t")
        viewPinMenuItem.keyEquivalentModifierMask = [.command, .option]
        viewPinMenuItem.target = self
        viewMenu.addItem(viewPinMenuItem)
        let fullScreen = NSMenuItem(title: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        viewMenu.addItem(fullScreen)
        viewItem.submenu = viewMenu

        // 5. Capture & Tools Menu
        let capItem = NSMenuItem()
        mainMenu.addItem(capItem)
        let capMenu = NSMenu(title: "Capture")
        let hudItem = NSMenuItem(title: "Quick Ask HUD", action: #selector(toggleHud), keyEquivalent: " ")
        hudItem.keyEquivalentModifierMask = [.command, .option]
        hudItem.target = self
        capMenu.addItem(hudItem)
        let areaItem = NSMenuItem(title: "Capture Screen to HUD", action: #selector(triggerQuickOcr), keyEquivalent: "s")
        areaItem.keyEquivalentModifierMask = [.command, .shift]
        areaItem.target = self
        capMenu.addItem(areaItem)
        let pickerItem = NSMenuItem(title: "Pick Window or Display to HUD…", action: #selector(triggerWindowPickerScan), keyEquivalent: "d")
        pickerItem.keyEquivalentModifierMask = [.command, .shift]
        pickerItem.target = self
        capMenu.addItem(pickerItem)
        capMenu.addItem(NSMenuItem.separator())
        let headlessItem = NSMenuItem(title: "Scan Screen to Clipboard", action: #selector(triggerHeadlessOcr), keyEquivalent: "o")
        headlessItem.keyEquivalentModifierMask = [.command, .shift, .option]
        headlessItem.target = self
        capMenu.addItem(headlessItem)
        let writingItem = NSMenuItem(title: "Writing Tools", action: #selector(triggerWritingToolsHud), keyEquivalent: "w")
        writingItem.keyEquivalentModifierMask = [.command, .shift, .option]
        writingItem.target = self
        capMenu.addItem(writingItem)
        let visualItem = NSMenuItem(title: "Ask About Screen", action: #selector(triggerVisualIntelligence), keyEquivalent: "e")
        visualItem.keyEquivalentModifierMask = [.command, .shift, .option]
        visualItem.target = self
        capMenu.addItem(visualItem)
        capItem.submenu = capMenu

        // 6. Window Menu
        let winItem = NSMenuItem()
        mainMenu.addItem(winItem)
        let winMenu = NSMenu(title: "Window")
        winMenu.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        winMenu.addItem(NSMenuItem(title: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""))
        winMenu.addItem(NSMenuItem.separator())
        winMenu.addItem(NSMenuItem(title: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: ""))
        winItem.submenu = winMenu
        NSApp.windowsMenu = winMenu

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Window & HUD Controls
    func showMainWindow() {
        mainWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func showMainWindowObjc() { showMainWindow() }

    private func positionHudIfNeeded() {
        // Keep user's saved/dragged position if it's visible on any connected screen
        let current = hudPanel.frame
        let onAnyScreen = NSScreen.screens.contains { $0.visibleFrame.intersects(current) }
        let hasSaved = UserDefaults.standard.string(forKey: "NSWindow Frame LocalAIHUDPanel") != nil
        if hasSaved && onAnyScreen {
            return
        }
        // Otherwise place cleanly in the upper-center of the screen where the mouse cursor is
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens.first
        if let vf = screen?.visibleFrame {
            let x = vf.midX - current.width / 2
            let y = vf.minY + vf.height * 0.58 - current.height / 2
            hudPanel.setFrameOrigin(NSPoint(x: x.rounded(), y: max(vf.minY + 24, y.rounded())))
        } else {
            hudPanel.center()
        }
    }

    func openHud(payload: [String: Any]) {
        DispatchQueue.main.async {
            if let front = NSWorkspace.shared.frontmostApplication,
               front.bundleIdentifier != Bundle.main.bundleIdentifier {
                self.previousFrontApp = front
            }
            self.positionHudIfNeeded()
            self.hudPanel.makeKeyAndOrderFront(nil)
            // Note: because HUDPanel is .nonactivatingPanel, calling makeKeyAndOrderFront
            // gives keyboard focus WITHOUT yanking the main window from another Space!
            if self.hudLoaded {
                self.deliverHudPayload(payload)
            } else {
                self.pendingHudPayload = payload
            }
        }
    }

    private func deliverHudPayload(_ payload: [String: Any]) {
        NativeBridge.callJS(
            hudWebView,
            body: "window.hudLoad && window.hudLoad(payload);",
            arguments: ["payload": payload]
        )
    }

    func hideHud(restorePreviousApp: Bool = true) {
        DispatchQueue.main.async {
            self.hudPanel.orderOut(nil)
            if restorePreviousApp, let prev = self.previousFrontApp, !prev.isTerminated {
                prev.activate(options: [])
            }
            self.previousFrontApp = nil
        }
    }

    @objc func toggleHud() {
        if hudPanel.isVisible {
            hideHud()
        } else {
            openHud(payload: ["mode": "ask"])
        }
    }

    @objc func toggleAlwaysOnTop() {
        isPinned.toggle()
        mainWindow.level = isPinned ? .floating : .normal
        statusPinMenuItem?.state = isPinned ? .on : .off
        viewPinMenuItem?.state = isPinned ? .on : .off
        mainToolbar?.updatePinState(isPinned)
    }

    func mainEngineSelectedFromToolbar(providerID: String) {
        runOnMainWebView {
            NativeBridge.callJS(
                self.mainWebView,
                body: "window.setMainEngine && window.setMainEngine(id);",
                arguments: ["id": providerID]
            )
        }
    }

    func setGlobalCmdShiftSEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: "LocalAIGlobalCmdShiftS")
        hotKeyManager.registerAll(includeCmdShiftS: enabled)
    }

    func openImageInMainScan(dataURL: String) {
        hideHud(restorePreviousApp: false)
        showMainWindow()
        runOnMainWebView {
            NativeBridge.callJS(
                self.mainWebView,
                body: "window.onNativeCapturedScan && window.onNativeCapturedScan(url, false);",
                arguments: ["url": dataURL]
            )
        }
    }

    func openConversationInMainWindow(convId: String) {
        hideHud(restorePreviousApp: false)
        showMainWindow()
        runOnMainWebView {
            NativeBridge.callJS(
                self.mainWebView,
                body: "window.openSavedConversation && window.openSavedConversation(cid);",
                arguments: ["cid": convId]
            )
        }
    }

    func replacePreviousAppSelection(with text: String, completion: @escaping (Bool, String) -> Void) {
        let targetApp = previousFrontApp
        hideHud(restorePreviousApp: false)
        SelectionBridge.replaceSelection(with: text, targetApp: targetApp, completion: completion)
    }

    // MARK: - Actions & Native Screen Capture Flows
    private func handleGlobalHotKey(_ action: GlobalHotKeyAction) {
        switch action {
        case .quickHUD:
            toggleHud()
        case .headlessOCR:
            triggerHeadlessOcr()
        case .writingTools:
            triggerWritingToolsHud()
        case .visualIntelligence, .hudScreenCapture:
            triggerQuickOcr()
        }
    }

    @objc func triggerHeadlessOcr() {
        let hideList = [mainWindow, hudPanel].compactMap { $0 }
        screenCapture.captureInteractiveArea(hideWindows: hideList) { [weak self] result in
            guard let self = self else { return }
            guard result.ok, !result.dataURL.isEmpty else {
                if !result.cancelled && !result.error.isEmpty {
                    self.sendNativeNotification(title: "Local AI Screen Capture", body: result.error)
                }
                return
            }

            // Instant on-device Apple Vision OCR (<200ms, 0 VRAM!)
            DispatchQueue.global(qos: .userInitiated).async {
                let ocr = VisionOCRManager.shared.recognize(dataURL: result.dataURL)
                if ocr.ok {
                    let combined = !ocr.text.isEmpty ? ocr.text : ocr.barcodes.joined(separator: "\n")
                    DispatchQueue.main.async {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(combined, forType: .string)
                        self.sendNativeNotification(
                            title: "Instant OCR Copied (\(combined.count) chars · \(ocr.elapsedMs)ms)",
                            body: combined
                        )
                    }
                    return
                }
                // Fallback to LLM Vision OCR if Apple Vision detected nothing (e.g. dense math/handwriting)
                DispatchQueue.main.async {
                    self.sendNativeNotification(title: "Local AI OCR", body: "Reading with AI Vision…")
                }
                self.backend.postJSON(path: "/api/capture/headless-ocr-image", body: ["image_data_url": result.dataURL], timeout: 120) { obj in
                    let ok = (obj?["ok"] as? Bool) ?? false
                    let txt = (obj?["text"] as? String) ?? ""
                    if ok && !txt.isEmpty {
                        self.sendNativeNotification(title: "OCR Copied (\(txt.count) chars)", body: txt)
                    } else {
                        let err = (obj?["error"] as? String) ?? "No text detected."
                        self.sendNativeNotification(title: "Local AI OCR Error", body: err)
                    }
                }
            }
        }
    }

    @objc func triggerWritingToolsHud() {
        // Record frontmost app before opening HUD so ⌘↩ Replace returns focus accurately
        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            self.previousFrontApp = front
        }
        SelectionBridge.captureSelectedText { [weak self] text, canReplace, fromSelection in
            DispatchQueue.main.async {
                self?.openHud(payload: [
                    "mode": "writing",
                    "text": text,
                    "can_replace": canReplace,
                    "from_selection": fromSelection,
                ])
            }
        }
    }

    @objc func triggerVisualIntelligence() {
        let hideList = [mainWindow, hudPanel].compactMap { $0 }
        screenCapture.captureInteractiveArea(hideWindows: hideList) { [weak self] result in
            guard let self = self else { return }
            guard result.ok, !result.dataURL.isEmpty else {
                if !result.cancelled && !result.error.isEmpty {
                    self.sendNativeNotification(title: "Local AI Screen Capture", body: result.error)
                }
                return
            }
            self.openHud(payload: [
                "mode": "visual",
                "image_data_url": result.dataURL,
                "barcodes": result.barcodes,
                "prompt": "Explain what is on my screen and help me with it.",
                "auto_run": false,
            ])
        }
    }

    @objc func triggerQuickOcr() {
        let hideList = [mainWindow, hudPanel].compactMap { $0 }
        screenCapture.captureInteractiveArea(hideWindows: hideList) { [weak self] result in
            guard let self = self else { return }
            guard result.ok, !result.dataURL.isEmpty else {
                if !result.cancelled && !result.error.isEmpty {
                    self.sendNativeNotification(title: "Local AI Screen Capture", body: result.error)
                }
                return
            }
            self.openHud(payload: [
                "mode": "visual",
                "image_data_url": result.dataURL,
                "image_label": "Screen capture",
                "barcodes": result.barcodes,
                "prompt": "",
                "auto_run": false,
            ])
        }
    }

    @objc func triggerWindowPickerScan() {
        screenCapture.captureWithSystemPicker { [weak self] result in
            guard let self = self else { return }
            guard result.ok, !result.dataURL.isEmpty else { return }
            self.openHud(payload: [
                "mode": "visual",
                "image_data_url": result.dataURL,
                "image_label": "Window / Display capture",
                "prompt": "",
                "auto_run": false,
            ])
        }
    }

    func runFileOcr(path: String) {
        sendNativeNotification(title: "Local AI OCR", body: "Scanning \((path as NSString).lastPathComponent)…")
        backend.postJSON(path: "/api/capture/file-ocr", body: ["path": path], timeout: 120) { [weak self] obj in
            let ok = (obj?["ok"] as? Bool) ?? false
            let txt = (obj?["text"] as? String) ?? ""
            let name = (obj?["name"] as? String) ?? (path as NSString).lastPathComponent
            if ok && !txt.isEmpty {
                self?.sendNativeNotification(title: "OCR Copied: \(name)", body: txt)
            } else {
                self?.sendNativeNotification(title: "Local AI OCR Error", body: (obj?["error"] as? String) ?? "Failed to scan file.")
            }
        }
    }

    func openFileInHud(filePath: String) {
        backend.postJSON(path: "/api/capture/read-file", body: ["path": filePath], timeout: 30) { [weak self] obj in
            guard let obj = obj,
                  let ok = obj["ok"] as? Bool, ok,
                  let content = obj["content"] as? String else { return }
            let name = (obj["name"] as? String) ?? "File"
            self?.openHud(payload: [
                "mode": "inspect",
                "prompt": "Explain and summarize \(name):",
                "text": content,
                "auto_run": true,
            ])
        }
    }

    // MARK: - Navigation & UI Actions
    @objc func triggerNewChat() {
        showMainWindow()
        runOnMainWebView {
            NativeBridge.callJS(self.mainWebView, body: "window.newChat && window.newChat();")
        }
    }

    @objc func triggerExportChat() {
        showMainWindow()
        runOnMainWebView {
            NativeBridge.callJS(self.mainWebView, body: "window.exportCurrentChat && window.exportCurrentChat();")
        }
    }

    @objc func triggerPalette() {
        showMainWindow()
        runOnMainWebView {
            NativeBridge.callJS(self.mainWebView, body: "window.togglePalette && window.togglePalette();")
        }
    }

    @objc func triggerToggleSidebar() {
        showMainWindow()
        runOnMainWebView {
            NativeBridge.callJS(self.mainWebView, body: "window.toggleSidebar && window.toggleSidebar();")
        }
    }

    @objc func openChatTab() {
        showMainWindow()
        runOnMainWebView {
            NativeBridge.callJS(self.mainWebView, body: "window.switchTab && window.switchTab('chat');")
        }
    }

    @objc func openScanTab() {
        showMainWindow()
        runOnMainWebView {
            NativeBridge.callJS(self.mainWebView, body: "window.switchTab && window.switchTab('scan');")
        }
    }

    @objc func openSettingsTab() {
        showMainWindow()
        runOnMainWebView {
            NativeBridge.callJS(self.mainWebView, body: "window.switchTab && window.switchTab('settings');")
        }
    }
}
