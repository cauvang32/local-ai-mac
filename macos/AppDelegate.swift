import Cocoa
import SwiftUI
import Combine
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let screenCapture = ScreenCaptureManager()
    private(set) var voiceManager: VoiceInputManager!
    private var hotKeyManager: GlobalHotKeyManager!
    private var serviceProvider: ServiceProvider!

    var mainWindow: NSWindow!
    var mainToolbar: MainToolbarController?
    var hudPanel: HUDPanel!
    var settingsWindow: NSWindow?

    private var statusItem: NSStatusItem!
    private var statusPopover: NSPopover!
    private var statusMenu: NSMenu!
    private var statusEngineItem: NSMenuItem!
    private var statusPinMenuItem: NSMenuItem!
    private var viewPinMenuItem: NSMenuItem!
    private var isPinned = false

    private var previousFrontApp: NSRunningApplication?
    private var cancellables: Set<AnyCancellable> = []

    // MARK: - Application Lifecycle
    func applicationDidFinishLaunching(_ notification: Notification) {
        let startHidden = CommandLine.arguments.contains("--background")

        Task { @MainActor in
            let state = AppState.shared
            state.appDelegate = self

            self.voiceManager = VoiceInputManager(
                onTranscript: { text, isFinal in
                    Task { @MainActor in AppState.shared.handleVoiceTranscript(text, isFinal: isFinal) }
                },
                onError: { msg in
                    Task { @MainActor in AppState.shared.handleVoiceError(msg) }
                }
            )

            self.setupMenus()
            self.setupStatusBar(state: state)
            self.setupWindows(state: state, showMainImmediately: !startHidden)
            self.bindToolbarSync(state: state)

            self.hotKeyManager = GlobalHotKeyManager { [weak self] action in
                self?.handleGlobalHotKey(action)
            }
            self.hotKeyManager.registerAll(includeCmdShiftS: state.settings.globalCmdShiftS)

            self.serviceProvider = ServiceProvider(delegate: self)
            NSApplication.shared.servicesProvider = self.serviceProvider
            NSUpdateDynamicServices()

            if Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil {
                _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        voiceManager?.stopAll()
        hotKeyManager?.unregisterAll()
        LlamaEngineManager.shared.shutdown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "New Chat", action: #selector(triggerNewChat), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Quick Ask HUD", action: #selector(toggleHud), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Capture Screen Area", action: #selector(triggerQuickOcr), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Pick Window or Display…", action: #selector(triggerWindowPickerScan), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Settings…", action: #selector(openSettingsWindow), keyEquivalent: ""))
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

    // MARK: - localai:// URL Scheme & Dock / Finder Dropped Files
    func application(_ application: NSApplication, open urls: [URL]) {
        let fileURLs = urls.filter { $0.isFileURL }
        if !fileURLs.isEmpty {
            Task { @MainActor in self.handleDroppedFiles(fileURLs) }
            return
        }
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
        case "visual", "scan":
            triggerQuickOcr()
        case "docs", "settings":
            openSettingsWindow()
        default:
            openHud(payload: ["mode": "ask", "prompt": q, "auto_run": !q.isEmpty])
        }
    }

    @MainActor
    func handleDroppedFiles(_ urls: [URL]) {
        guard let first = urls.first else { return }
        let ext = first.pathExtension.lowercased()
        showMainWindow()
        if urls.count == 1 && (["png", "jpg", "jpeg", "webp", "heic", "pdf"].contains(ext)) {
            AppState.shared.loadScanFile(url: first)
        } else {
            AppState.shared.selectedTab = .chat
            AppState.shared.attachFileURLs(urls)
        }
    }

    // MARK: - Window Setup (Instant Native SwiftUI Launch — Zero WebView, Zero Loading Screen!)
    @MainActor
    private func setupWindows(state: AppState, showMainImmediately: Bool) {
        let (win, tb) = WindowChromeBuilder.makeMainWindow(delegate: self, state: state)
        mainWindow = win
        mainToolbar = tb
        tb.updateEngines(state.providers, selectedID: state.chatProviderID)

        hudPanel = WindowChromeBuilder.makeHudPanel(delegate: self, state: state)

        if showMainImmediately {
            mainWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @MainActor
    private func bindToolbarSync(state: AppState) {
        state.$providers
            .combineLatest(state.$chatProviderID)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] providers, selectedID in
                self?.mainToolbar?.updateEngines(providers, selectedID: selectedID)
            }
            .store(in: &cancellables)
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

    // MARK: - Status Bar (Interactive SwiftUI Popover on Left-Click + Context Menu on Right-Click)
    @MainActor
    private func setupStatusBar(state: AppState) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem.button {
            if let img = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Local AI") {
                img.isTemplate = true
                btn.image = img
            } else {
                btn.title = "AI"
            }
            btn.toolTip = "Local AI"
            btn.target = self
            btn.action = #selector(statusItemClicked(_:))
            btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        statusPopover = NSPopover()
        statusPopover.behavior = .transient
        statusPopover.animates = true
        statusPopover.contentViewController = NSHostingController(rootView: MenuBarPopoverView(state: state))

        let menu = NSMenu()
        statusEngineItem = NSMenuItem(title: "Local AI", action: nil, keyEquivalent: "")
        statusEngineItem.isEnabled = false
        menu.addItem(statusEngineItem)
        menu.addItem(NSMenuItem.separator())

        let items: [(String, Selector, String)] = [
            ("Quick Ask (⌘⌥Space)", #selector(toggleHud), "sparkles"),
            ("Capture Screen to HUD (⌘⇧S)", #selector(triggerQuickOcr), "viewfinder"),
            ("Pick Window or Display (⌘⇧D)", #selector(triggerWindowPickerScan), "macwindow.on.rectangle"),
            ("Instant OCR to Clipboard (⌘⇧⌥O)", #selector(triggerHeadlessOcr), "doc.text.viewfinder"),
            ("Writing Tools (⌘⇧⌥W)", #selector(triggerWritingToolsHud), "wand.and.stars"),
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
        menu.addItem(openItem)

        statusPinMenuItem = NSMenuItem(title: "Float Window on Top", action: #selector(toggleAlwaysOnTop), keyEquivalent: "")
        statusPinMenuItem.target = self
        menu.addItem(statusPinMenuItem)

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettingsWindow), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit Local AI", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusMenu = menu
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        guard let ev = NSApp.currentEvent else {
            toggleMenuBarPopover()
            return
        }
        if ev.type == .rightMouseUp || ev.modifierFlags.contains(.control) {
            closeMenuBarPopover()
            statusItem.menu = statusMenu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            toggleMenuBarPopover()
        }
    }

    func toggleMenuBarPopover() {
        guard let btn = statusItem.button else { return }
        if statusPopover.isShown {
            statusPopover.performClose(nil)
        } else {
            statusPopover.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
            statusPopover.contentViewController?.view.window?.makeKey()
        }
    }

    func closeMenuBarPopover() {
        if statusPopover?.isShown == true {
            statusPopover.performClose(nil)
        }
    }

    // MARK: - Native macOS Menu Bar
    private func setupMenus() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu(title: "Local AI")
        appMenu.addItem(NSMenuItem(title: "About Local AI", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""))
        appMenu.addItem(NSMenuItem.separator())
        let prefsItem = NSMenuItem(title: "Settings…", action: #selector(openSettingsWindow), keyEquivalent: ",")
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
        fileMenu.addItem(NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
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

        let viewItem = NSMenuItem()
        mainMenu.addItem(viewItem)
        let viewMenu = NSMenu(title: "View")
        let chatTab = NSMenuItem(title: "Chat", action: #selector(openChatTab), keyEquivalent: "1")
        chatTab.target = self
        viewMenu.addItem(chatTab)
        let scanTab = NSMenuItem(title: "Scan & OCR", action: #selector(openScanTab), keyEquivalent: "2")
        scanTab.target = self
        viewMenu.addItem(scanTab)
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
        let pickerItem = NSMenuItem(title: "Pick Window or Display…", action: #selector(triggerWindowPickerScan), keyEquivalent: "d")
        pickerItem.keyEquivalentModifierMask = [.command, .shift]
        pickerItem.target = self
        capMenu.addItem(pickerItem)
        capMenu.addItem(NSMenuItem.separator())
        let headlessItem = NSMenuItem(title: "Instant OCR to Clipboard", action: #selector(triggerHeadlessOcr), keyEquivalent: "o")
        headlessItem.keyEquivalentModifierMask = [.command, .shift, .option]
        headlessItem.target = self
        capMenu.addItem(headlessItem)
        let writingItem = NSMenuItem(title: "Writing Tools", action: #selector(triggerWritingToolsHud), keyEquivalent: "w")
        writingItem.keyEquivalentModifierMask = [.command, .shift, .option]
        writingItem.target = self
        capMenu.addItem(writingItem)
        capItem.submenu = capMenu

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

    // MARK: - Window, HUD & Settings Controls
    func showMainWindow() {
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func showMainWindowObjc() { showMainWindow() }

    @objc func openSettingsWindow() {
        Task { @MainActor in
            if self.settingsWindow == nil {
                self.settingsWindow = WindowChromeBuilder.makeSettingsWindow(delegate: self, state: AppState.shared)
            }
            self.settingsWindow?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func positionHudIfNeeded() {
        let current = hudPanel.frame
        let onAnyScreen = NSScreen.screens.contains { $0.visibleFrame.intersects(current) }
        let hasSaved = UserDefaults.standard.string(forKey: "NSWindow Frame LocalAIHUDPanel") != nil
        if hasSaved && onAnyScreen { return }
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
        Task { @MainActor in
            if let front = NSWorkspace.shared.frontmostApplication,
               front.bundleIdentifier != Bundle.main.bundleIdentifier {
                self.previousFrontApp = front
            }
            AppState.shared.loadHudPayload(payload)
            self.positionHudIfNeeded()
            self.hudPanel.makeKeyAndOrderFront(nil)
        }
    }

    func hideHud(restorePreviousApp: Bool = true) {
        DispatchQueue.main.async {
            self.hudPanel?.orderOut(nil)
            if restorePreviousApp, let prev = self.previousFrontApp, !prev.isTerminated {
                prev.activate(options: [])
            }
            self.previousFrontApp = nil
        }
    }

    @objc func toggleHud() {
        if hudPanel?.isVisible == true {
            hideHud()
        } else {
            openHud(payload: ["mode": "ask"])
        }
    }

    @objc func toggleAlwaysOnTop() {
        isPinned.toggle()
        mainWindow?.level = isPinned ? .floating : .normal
        statusPinMenuItem?.state = isPinned ? .on : .off
        viewPinMenuItem?.state = isPinned ? .on : .off
        mainToolbar?.updatePinState(isPinned)
        Task { @MainActor in AppState.shared.isWindowPinned = self.isPinned }
    }

    func setGlobalCmdShiftSEnabled(_ enabled: Bool) {
        hotKeyManager?.registerAll(includeCmdShiftS: enabled)
    }

    func startVoiceInput(engine: String, language: String) {
        voiceManager?.start(engine: engine, language: language)
    }

    func stopVoiceInput() {
        voiceManager?.stop()
    }

    func replacePreviousAppSelection(with text: String, completion: @escaping (Bool, String) -> Void) {
        let targetApp = previousFrontApp
        hideHud(restorePreviousApp: false)
        SelectionBridge.replaceSelection(with: text, targetApp: targetApp, completion: completion)
    }

    // MARK: - Actions & Native Screen Capture Flows
    private func handleGlobalHotKey(_ action: GlobalHotKeyAction) {
        switch action {
        case .quickHUD: toggleHud()
        case .headlessOCR: triggerHeadlessOcr()
        case .writingTools: triggerWritingToolsHud()
        case .visualIntelligence, .hudScreenCapture: triggerQuickOcr()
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

            Task.detached(priority: .userInitiated) {
                let ocr = VisionOCRManager.shared.recognize(dataURL: result.dataURL)
                if ocr.ok {
                    let combined = !ocr.text.isEmpty ? ocr.text : ocr.barcodes.joined(separator: "\n")
                    await MainActor.run {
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

                await MainActor.run {
                    self.sendNativeNotification(title: "Local AI OCR", body: "Reading with AI Vision…")
                }
                var collected = ""
                let req = InferenceRequest(
                    messages: [["role": "user", "content": "Transcribe all visible text cleanly."]],
                    useDocs: false,
                    useTools: false,
                    imageDataURL: result.dataURL,
                    maxTokens: 2000,
                    temperature: 0.05
                )
                await InferenceEngine.shared.streamChat(request: req) { ev in
                    if case .done(let full, _, _) = ev { collected = full }
                }
                let finalText = collected
                await MainActor.run {
                    if !finalText.isEmpty {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(finalText, forType: .string)
                        self.sendNativeNotification(title: "AI OCR Copied (\(finalText.count) chars)", body: finalText)
                    } else {
                        self.sendNativeNotification(title: "Local AI OCR", body: "No text detected.")
                    }
                }
            }
        }
    }

    @objc func triggerWritingToolsHud() {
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
                "barcodes": result.barcodes,
                "prompt": "",
                "auto_run": false,
            ])
        }
    }

    func runFileOcr(path: String) {
        let url = URL(fileURLWithPath: path)
        sendNativeNotification(title: "Local AI OCR", body: "Scanning \(url.lastPathComponent)…")
        Task.detached(priority: .userInitiated) {
            let ext = url.pathExtension.lowercased()
            let txt: String
            if ext == "pdf" {
                txt = SQLiteStore.extractText(from: url)
            } else {
                let r = VisionOCRManager.shared.recognize(fileURL: url)
                txt = !r.text.isEmpty ? r.text : r.barcodes.joined(separator: "\n")
            }
            await MainActor.run {
                if !txt.isEmpty {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(txt, forType: .string)
                    self.sendNativeNotification(title: "OCR Copied: \(url.lastPathComponent)", body: txt)
                } else {
                    self.sendNativeNotification(title: "Local AI OCR", body: "No text found in \(url.lastPathComponent).")
                }
            }
        }
    }

    func openFileInHud(filePath: String) {
        let url = URL(fileURLWithPath: filePath)
        Task.detached(priority: .userInitiated) {
            let content = String(SQLiteStore.extractText(from: url).prefix(30_000))
            guard !content.isEmpty else { return }
            await MainActor.run {
                self.openHud(payload: [
                    "mode": "inspect",
                    "prompt": "Explain and summarize \(url.lastPathComponent):",
                    "text": content,
                    "auto_run": true,
                ])
            }
        }
    }

    // MARK: - Navigation Actions
    @objc func triggerNewChat() {
        showMainWindow()
        Task { @MainActor in AppState.shared.newChat() }
    }

    @objc func triggerExportChat() {
        showMainWindow()
        Task { @MainActor in AppState.shared.exportActiveChatMarkdown() }
    }

    @objc func openChatTab() {
        showMainWindow()
        Task { @MainActor in AppState.shared.selectedTab = .chat }
    }

    @objc func openScanTab() {
        showMainWindow()
        Task { @MainActor in AppState.shared.selectedTab = .scan }
    }

    @objc func triggerToggleSidebar() {
        showMainWindow()
        Task { @MainActor in AppState.shared.sidebarVisible.toggle() }
    }

    @objc func triggerPalette() {
        showMainWindow()
        Task { @MainActor in AppState.shared.showCommandPalette.toggle() }
    }
}
