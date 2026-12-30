import Cocoa
import WebKit

// MARK: - Native Draggable Strip View (Supports Window Drag + macOS Double-Click Titlebar Action)
final class WindowDragStripView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize"
            if action == "Minimize" {
                window?.miniaturize(nil)
            } else if action == "Maximize" {
                window?.zoom(nil)
            }
            return
        }
        window?.performDrag(with: event)
    }
}

// MARK: - Native Floating Quick Ask HUD Panel
final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - Native AppKit Header for Quick Ask HUD (100% Native Dragging + Controls)
final class HUDHeaderView: NSView {
    let dragBackdrop = WindowDragStripView()
    let enginePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let docsCheck = NSButton(checkboxWithTitle: "My Files", target: nil, action: nil)
    let openAppButton = NSButton(frame: .zero)
    let closeButton = NSButton(frame: .zero)

    var onEngineSelected: ((String) -> Void)?
    var onDocsToggled: ((Bool) -> Void)?
    var onOpenMainApp: (() -> Void)?
    var onClose: (() -> Void)?

    private var engineIDs: [String] = [""]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    override var mouseDownCanMoveWindow: Bool { true }

    private func setup() {
        translatesAutoresizingMaskIntoConstraints = false

        dragBackdrop.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dragBackdrop)

        enginePopup.translatesAutoresizingMaskIntoConstraints = false
        enginePopup.controlSize = .small
        enginePopup.font = .systemFont(ofSize: 12, weight: .medium)
        enginePopup.bezelStyle = .rounded
        enginePopup.addItem(withTitle: "On-Device")
        enginePopup.target = self
        enginePopup.action = #selector(engineChanged)
        enginePopup.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        docsCheck.translatesAutoresizingMaskIntoConstraints = false
        docsCheck.controlSize = .small
        docsCheck.font = .systemFont(ofSize: 12)
        docsCheck.isHidden = true
        docsCheck.target = self
        docsCheck.action = #selector(docsChanged)

        openAppButton.translatesAutoresizingMaskIntoConstraints = false
        openAppButton.title = "Open App"
        openAppButton.bezelStyle = .recessed
        openAppButton.isBordered = false
        openAppButton.controlSize = .small
        openAppButton.font = .systemFont(ofSize: 12, weight: .medium)
        openAppButton.contentTintColor = .secondaryLabelColor
        openAppButton.target = self
        openAppButton.action = #selector(openAppClicked)
        if let img = NSImage(systemSymbolName: "macwindow", accessibilityDescription: "Open App") {
            openAppButton.image = img
            openAppButton.imagePosition = .imageLeading
        }

        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.isBordered = false
        closeButton.bezelStyle = .regularSquare
        closeButton.toolTip = "Close (Esc)"
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        if let img = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
            closeButton.image = img.withSymbolConfiguration(cfg)
            closeButton.contentTintColor = .tertiaryLabelColor
        } else {
            closeButton.title = "✕"
        }

        // Subtle drag pill indicator in center
        let grip = NSView()
        grip.translatesAutoresizingMaskIntoConstraints = false
        grip.wantsLayer = true
        grip.layer?.backgroundColor = NSColor.tertiaryLabelColor.withAlphaComponent(0.35).cgColor
        grip.layer?.cornerRadius = 2.0

        let divider = NSBox()
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.boxType = .separator

        addSubview(grip)
        addSubview(enginePopup)
        addSubview(docsCheck)
        addSubview(openAppButton)
        addSubview(closeButton)
        addSubview(divider)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 42),

            dragBackdrop.leadingAnchor.constraint(equalTo: leadingAnchor),
            dragBackdrop.trailingAnchor.constraint(equalTo: trailingAnchor),
            dragBackdrop.topAnchor.constraint(equalTo: topAnchor),
            dragBackdrop.bottomAnchor.constraint(equalTo: bottomAnchor),

            grip.centerXAnchor.constraint(equalTo: centerXAnchor),
            grip.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            grip.widthAnchor.constraint(equalToConstant: 36),
            grip.heightAnchor.constraint(equalToConstant: 4),

            enginePopup.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            enginePopup.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 2),
            enginePopup.widthAnchor.constraint(lessThanOrEqualToConstant: 210),

            docsCheck.leadingAnchor.constraint(equalTo: enginePopup.trailingAnchor, constant: 10),
            docsCheck.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 2),

            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 2),
            closeButton.widthAnchor.constraint(equalToConstant: 24),
            closeButton.heightAnchor.constraint(equalToConstant: 24),

            openAppButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -8),
            openAppButton.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 2),

            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    func updateEngines(_ providers: [(id: String, name: String)], selectedID: String) {
        enginePopup.removeAllItems()
        engineIDs = [""]
        enginePopup.addItem(withTitle: "On-Device")
        for p in providers {
            engineIDs.append(p.id)
            enginePopup.addItem(withTitle: "Cloud · \(p.name)")
        }
        if let idx = engineIDs.firstIndex(of: selectedID) {
            enginePopup.selectItem(at: idx)
        } else {
            enginePopup.selectItem(at: 0)
        }
    }

    func updateDocs(visible: Bool, checked: Bool) {
        docsCheck.isHidden = !visible
        docsCheck.state = checked ? .on : .off
    }

    @objc private func engineChanged() {
        let idx = enginePopup.indexOfSelectedItem
        let id = (idx >= 0 && idx < engineIDs.count) ? engineIDs[idx] : ""
        onEngineSelected?(id)
    }

    @objc private func docsChanged() {
        onDocsToggled?(docsCheck.state == .on)
    }

    @objc private func openAppClicked() {
        onOpenMainApp?()
    }

    @objc private func closeClicked() {
        onClose?()
    }
}

// MARK: - Main Window Native Toolbar Delegate
extension NSToolbarItem.Identifier {
    static let sidebarToggle = NSToolbarItem.Identifier("dev.quocanh.localai.sidebarToggle")
    static let enginePicker = NSToolbarItem.Identifier("dev.quocanh.localai.enginePicker")
    static let captureMenu = NSToolbarItem.Identifier("dev.quocanh.localai.captureMenu")
    static let pinWindow = NSToolbarItem.Identifier("dev.quocanh.localai.pinWindow")
    static let commandPalette = NSToolbarItem.Identifier("dev.quocanh.localai.commandPalette")
}

final class MainToolbarController: NSObject, NSToolbarDelegate {
    let toolbar: NSToolbar
    let enginePopup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 170, height: 26), pullsDown: false)
    private var pinButton: NSButton?
    private var engineIDs: [String] = [""]

    weak var appDelegate: AppDelegate?

    init(appDelegate: AppDelegate) {
        self.appDelegate = appDelegate
        self.toolbar = NSToolbar(identifier: "dev.quocanh.localai.mainToolbar")
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false

        enginePopup.controlSize = .regular
        enginePopup.font = .systemFont(ofSize: 12.5, weight: .medium)
        enginePopup.bezelStyle = .rounded
        enginePopup.addItem(withTitle: "On-Device")
        enginePopup.target = self
        enginePopup.action = #selector(engineSelectionChanged)
    }

    func updateEngines(_ providers: [(id: String, name: String)], selectedID: String) {
        enginePopup.removeAllItems()
        engineIDs = [""]
        enginePopup.addItem(withTitle: "On-Device")
        for p in providers {
            engineIDs.append(p.id)
            enginePopup.addItem(withTitle: "Cloud · \(p.name)")
        }
        if let idx = engineIDs.firstIndex(of: selectedID) {
            enginePopup.selectItem(at: idx)
        } else {
            enginePopup.selectItem(at: 0)
        }
    }

    func updatePinState(_ pinned: Bool) {
        guard let btn = pinButton else { return }
        let sym = pinned ? "pin.fill" : "pin"
        btn.image = NSImage(systemSymbolName: sym, accessibilityDescription: "Float on Top")
        btn.contentTintColor = pinned ? .controlAccentColor : nil
        btn.toolTip = pinned ? "Unpin Window (⌥⌘T)" : "Float Window on Top (⌥⌘T)"
    }

    @objc private func engineSelectionChanged() {
        let idx = enginePopup.indexOfSelectedItem
        let id = (idx >= 0 && idx < engineIDs.count) ? engineIDs[idx] : ""
        appDelegate?.mainEngineSelectedFromToolbar(providerID: id)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        return [
            .sidebarToggle,
            .flexibleSpace,
            .enginePicker,
            .flexibleSpace,
            .captureMenu,
            .pinWindow,
            .commandPalette,
        ]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        return toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch itemIdentifier {
        case .sidebarToggle:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "Sidebar"
            item.paletteLabel = "Toggle Sidebar"
            item.toolTip = "Toggle Sidebar (⌘\\)"
            item.isNavigational = true
            item.image = NSImage(systemSymbolName: "sidebar.leading", accessibilityDescription: "Toggle Sidebar")
            item.target = appDelegate
            item.action = #selector(AppDelegate.triggerToggleSidebar)
            return item

        case .enginePicker:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "Model"
            item.paletteLabel = "Choose Model"
            item.toolTip = "Choose On-Device or Cloud Model"
            item.view = enginePopup
            return item

        case .captureMenu:
            let item = NSMenuToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "Capture"
            item.paletteLabel = "Capture Screen"
            item.toolTip = "Capture Screen Area (⌘⇧S) or Pick Window"
            item.image = NSImage(systemSymbolName: "viewfinder", accessibilityDescription: "Capture Screen")
            item.showsIndicator = true
            item.target = appDelegate
            item.action = #selector(AppDelegate.triggerQuickOcr)

            let menu = NSMenu()
            let areaItem = NSMenuItem(title: "Capture Area (⌘⇧S)", action: #selector(AppDelegate.triggerQuickOcr), keyEquivalent: "")
            areaItem.target = appDelegate
            areaItem.image = NSImage(systemSymbolName: "rectangle.dashed", accessibilityDescription: nil)
            menu.addItem(areaItem)

            let pickerItem = NSMenuItem(title: "Pick Window or Display (No Permission)", action: #selector(AppDelegate.triggerWindowPickerScan), keyEquivalent: "")
            pickerItem.target = appDelegate
            pickerItem.image = NSImage(systemSymbolName: "macwindow.on.rectangle", accessibilityDescription: nil)
            menu.addItem(pickerItem)

            item.menu = menu
            return item

        case .pinWindow:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "Float"
            item.paletteLabel = "Float Window on Top"
            let btn = NSButton(frame: NSRect(x: 0, y: 0, width: 32, height: 26))
            btn.bezelStyle = .texturedRounded
            btn.image = NSImage(systemSymbolName: "pin", accessibilityDescription: "Float on Top")
            btn.toolTip = "Float Window on Top (⌥⌘T)"
            btn.target = appDelegate
            btn.action = #selector(AppDelegate.toggleAlwaysOnTop)
            self.pinButton = btn
            item.view = btn
            return item

        case .commandPalette:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "Commands"
            item.paletteLabel = "Command Palette"
            item.toolTip = "Command Palette (⌘K)"
            item.image = NSImage(systemSymbolName: "command", accessibilityDescription: "Command Palette")
            item.target = appDelegate
            item.action = #selector(AppDelegate.triggerPalette)
            return item

        default:
            return nil
        }
    }
}

// MARK: - Window & Backdrop Factory Helpers
enum WindowChromeBuilder {
    static func makeMainWindow(delegate: AppDelegate, webView: WKWebView) -> (NSWindow, MainToolbarController) {
        let rect = NSRect(x: 0, y: 0, width: 1120, height: 760)
        let window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Local AI"
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.titlebarSeparatorStyle = .automatic
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 780, height: 540)
        window.collectionBehavior = [.fullScreenPrimary]
        window.tabbingMode = .disallowed
        window.delegate = delegate

        let toolbarController = MainToolbarController(appDelegate: delegate)
        window.toolbar = toolbarController.toolbar

        let rootView = NSView(frame: rect)
        rootView.autoresizingMask = [.width, .height]

        let backdrop = NSVisualEffectView(frame: rect)
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        backdrop.material = .underWindowBackground
        backdrop.blendingMode = .behindWindow
        backdrop.state = .followsWindowActiveState
        rootView.addSubview(backdrop)

        webView.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(webView)
        window.contentView = rootView

        NSLayoutConstraint.activate([
            backdrop.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            backdrop.topAnchor.constraint(equalTo: rootView.topAnchor),
            backdrop.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
        ])

        // Anchor WKWebView strictly BELOW the native NSToolbar via contentLayoutGuide
        // so AppKit handles 100% of titlebar dragging, double-click zoom, tiling, and Tahoe Liquid Glass!
        if let layoutGuide = window.contentLayoutGuide as? NSLayoutGuide {
            NSLayoutConstraint.activate([
                webView.leadingAnchor.constraint(equalTo: layoutGuide.leadingAnchor),
                webView.trailingAnchor.constraint(equalTo: layoutGuide.trailingAnchor),
                webView.topAnchor.constraint(equalTo: layoutGuide.topAnchor),
                webView.bottomAnchor.constraint(equalTo: layoutGuide.bottomAnchor),
            ])
        } else {
            NSLayoutConstraint.activate([
                webView.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
                webView.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
                webView.topAnchor.constraint(equalTo: rootView.topAnchor),
                webView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            ])
        }

        if !window.setFrameUsingName("LocalAIMainWindow") {
            window.center()
        }
        window.setFrameAutosaveName("LocalAIMainWindow")
        return (window, toolbarController)
    }

    static func makeHudPanel(delegate: AppDelegate, webView: WKWebView) -> (HUDPanel, HUDHeaderView) {
        let rect = NSRect(x: 0, y: 0, width: 680, height: 470)
        let panel = HUDPanel(
            contentRect: rect,
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = "Local AI Quick Ask"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 480, height: 340)
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.delegate = delegate

        let innerContent = NSView(frame: rect)
        innerContent.translatesAutoresizingMaskIntoConstraints = false

        let header = HUDHeaderView(frame: .zero)
        webView.translatesAutoresizingMaskIntoConstraints = false

        innerContent.addSubview(header)
        innerContent.addSubview(webView)

        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: innerContent.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: innerContent.trailingAnchor),
            header.topAnchor.constraint(equalTo: innerContent.topAnchor),

            webView.leadingAnchor.constraint(equalTo: innerContent.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: innerContent.trailingAnchor),
            webView.topAnchor.constraint(equalTo: header.bottomAnchor),
            webView.bottomAnchor.constraint(equalTo: innerContent.bottomAnchor),
        ])

        if #available(macOS 26.0, *) {
            // Proper macOS 26 Tahoe Liquid Glass usage: assign contentView directly
            let glass = NSGlassEffectView(frame: rect)
            glass.autoresizingMask = [.width, .height]
            glass.style = .regular
            glass.cornerRadius = 18.0
            innerContent.autoresizingMask = [.width, .height]
            innerContent.translatesAutoresizingMaskIntoConstraints = true
            glass.contentView = innerContent
            panel.contentView = glass
        } else {
            let effect = NSVisualEffectView(frame: rect)
            effect.autoresizingMask = [.width, .height]
            effect.material = .hudWindow
            effect.blendingMode = .behindWindow
            effect.state = .active
            effect.wantsLayer = true
            effect.layer?.cornerRadius = 16.0
            effect.layer?.masksToBounds = true
            effect.addSubview(innerContent)
            NSLayoutConstraint.activate([
                innerContent.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
                innerContent.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
                innerContent.topAnchor.constraint(equalTo: effect.topAnchor),
                innerContent.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
            ])
            panel.contentView = effect
        }

        panel.setFrameAutosaveName("LocalAIHUDPanel")
        return (panel, header)
    }
}
