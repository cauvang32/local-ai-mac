import Cocoa
import SwiftUI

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
    let enginePopup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 180, height: 26), pullsDown: false)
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

    func updateEngines(_ providers: [CloudProvider], selectedID: String) {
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
        Task { @MainActor in
            AppState.shared.chatProviderID = id
        }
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

// MARK: - Pure SwiftUI + AppKit Window & Liquid Glass Factory
enum WindowChromeBuilder {
    @MainActor
    static func makeMainWindow(delegate: AppDelegate, state: AppState) -> (NSWindow, MainToolbarController) {
        let rect = NSRect(x: 0, y: 0, width: 1140, height: 760)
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

        let hosting = NSHostingView(rootView: MainAppView(state: state))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(hosting)
        window.contentView = rootView

        NSLayoutConstraint.activate([
            backdrop.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            backdrop.topAnchor.constraint(equalTo: rootView.topAnchor),
            backdrop.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
        ])

        if let layoutGuide = window.contentLayoutGuide as? NSLayoutGuide {
            NSLayoutConstraint.activate([
                hosting.leadingAnchor.constraint(equalTo: layoutGuide.leadingAnchor),
                hosting.trailingAnchor.constraint(equalTo: layoutGuide.trailingAnchor),
                hosting.topAnchor.constraint(equalTo: layoutGuide.topAnchor),
                hosting.bottomAnchor.constraint(equalTo: layoutGuide.bottomAnchor),
            ])
        } else {
            NSLayoutConstraint.activate([
                hosting.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
                hosting.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
                hosting.topAnchor.constraint(equalTo: rootView.topAnchor),
                hosting.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            ])
        }

        if !window.setFrameUsingName("LocalAIMainWindow") {
            window.center()
        }
        window.setFrameAutosaveName("LocalAIMainWindow")
        return (window, toolbarController)
    }

    @MainActor
    static func makeHudPanel(delegate: AppDelegate, state: AppState) -> HUDPanel {
        let rect = NSRect(x: 0, y: 0, width: 660, height: 460)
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

        let hosting = NSHostingView(rootView: HUDView(state: state))
        hosting.autoresizingMask = [.width, .height]
        hosting.frame = rect

        if #available(macOS 26.0, *) {
            // Native macOS 26 Tahoe Liquid Glass HUD
            let glass = NSGlassEffectView(frame: rect)
            glass.autoresizingMask = [.width, .height]
            glass.style = .regular
            glass.cornerRadius = 18.0
            glass.contentView = hosting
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
            hosting.translatesAutoresizingMaskIntoConstraints = false
            effect.addSubview(hosting)
            NSLayoutConstraint.activate([
                hosting.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
                hosting.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
                hosting.topAnchor.constraint(equalTo: effect.topAnchor),
                hosting.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
            ])
            panel.contentView = effect
        }

        panel.setFrameAutosaveName("LocalAIHUDPanel")
        return panel
    }

    @MainActor
    static func makeSettingsWindow(delegate: AppDelegate, state: AppState) -> NSWindow {
        let rect = NSRect(x: 0, y: 0, width: 760, height: 610)
        let win = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Local AI Settings"
        win.isReleasedWhenClosed = false
        win.delegate = delegate
        win.contentView = NSHostingView(rootView: SettingsView(state: state))
        win.center()
        return win
    }
}
