import Cocoa
import WebKit
import Foundation

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, WKUIDelegate {
    var window: NSWindow!
    var webView: WKWebView!
    var statusItem: NSStatusItem!
    var pinMenuItem: NSMenuItem!
    var backendProcess: Process?
    var isPinned = false
    let port = 11435

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMenus()
        setupStatusBar()
        startBackend()
        setupWindow()
        waitAndLoadBackend(retries: 35)
    }

    func applicationWillTerminate(_ notification: Notification) {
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

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem.button {
            if let img = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Local AI") {
                img.isTemplate = true
                btn.image = img
            } else {
                btn.title = "AI"
            }
            btn.toolTip = "Local AI (NullMoth RTX 4060)"
        }

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Show / Hide Local AI", action: #selector(toggleWindow), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Quick Screen OCR", action: #selector(triggerQuickOcr), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "New Chat", action: #selector(triggerNewChat), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())

        pinMenuItem = NSMenuItem(title: "Pin Window on Top", action: #selector(toggleAlwaysOnTop), keyEquivalent: "")
        menu.addItem(pinMenuItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit Local AI", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    private func setupMenus() {
        let mainMenu = NSMenu()

        // App menu
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "Hide Window", action: #selector(hideMainWindow), keyEquivalent: "w"))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(title: "Quit Local AI", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu

        // File / Actions menu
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

        // Standard Edit menu so Cmd+C / Cmd+V / Cmd+X / Cmd+A work in WKWebView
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

    private func startBackend() {
        guard let resDir = Bundle.main.resourcePath else { return }
        let backendPath = (resDir as NSString).appendingPathComponent("backend.py")
        guard FileManager.default.fileExists(atPath: backendPath) else { return }

        let pythonCandidates = [
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3",
        ]
        let pythonBin = pythonCandidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/python3"

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pythonBin)
        proc.arguments = [backendPath, "--port", "\(port)"]
        try? proc.run()
        backendProcess = proc
    }

    private func setupWindow() {
        let initialRect = NSRect(x: 0, y: 0, width: 1120, height: 760)
        window = NSWindow(
            contentRect: initialRect,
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

        let container = NSView(frame: initialRect)
        container.autoresizingMask = [.width, .height]

        // Native macOS Tahoe Liquid Glass when available, NSVisualEffectView fallback on macOS 14/15
        if let glassType = NSClassFromString("NSGlassEffectView") as? NSView.Type {
            let glass = glassType.init(frame: container.bounds)
            glass.autoresizingMask = [.width, .height]
            container.addSubview(glass)
        } else {
            let effect = NSVisualEffectView(frame: container.bounds)
            effect.autoresizingMask = [.width, .height]
            effect.material = .underWindowBackground
            effect.blendingMode = .behindWindow
            effect.state = .active
            container.addSubview(effect)
        }

        let config = WKWebViewConfiguration()
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")
        webView = WKWebView(frame: container.bounds, configuration: config)
        webView.autoresizingMask = [.width, .height]
        webView.uiDelegate = self
        webView.setValue(false, forKey: "drawsBackground")
        webView.loadHTMLString(
            """
            <html><body style="font-family:-apple-system;display:flex;align-items:center;justify-content:center;height:100vh;margin:0;color:#8e8e93;background:transparent;">
            <div>Starting Local AI (NullMoth RTX 4060)…</div>
            </body></html>
            """,
            baseURL: nil
        )
        container.addSubview(webView)

        window.contentView = container
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    private func waitAndLoadBackend(retries: Int) {
        let url = URL(string: "http://127.0.0.1:\(port)/api/status")!
        URLSession.shared.dataTask(with: url) { [weak self] _, response, _ in
            guard let self = self else { return }
            if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                DispatchQueue.main.async {
                    self.webView.load(URLRequest(url: URL(string: "http://127.0.0.1:\(self.port)/")!))
                }
            } else if retries > 0 {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
                    self.waitAndLoadBackend(retries: retries - 1)
                }
            }
        }.resume()
    }

    private func showMainWindow() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func hideMainWindow() {
        window.orderOut(nil)
    }

    @objc private func toggleWindow() {
        if window.isVisible && NSApp.isActive {
            window.orderOut(nil)
        } else {
            showMainWindow()
        }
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
