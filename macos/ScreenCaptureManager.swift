import Cocoa
import ScreenCaptureKit
import UniformTypeIdentifiers

struct ScreenCaptureResult {
    let ok: Bool
    let dataURL: String
    let error: String
    let cancelled: Bool
    let barcodes: [String]

    init(ok: Bool, dataURL: String, error: String, cancelled: Bool, barcodes: [String] = []) {
        self.ok = ok
        self.dataURL = dataURL
        self.error = error
        self.cancelled = cancelled
        self.barcodes = barcodes
    }
}

// MARK: - Fullscreen Interactive Crosshair Selection Overlay (with Freeze-Frame Backdrop)
private final class RegionSelectionView: NSView {
    var frozenImage: CGImage?
    var startPoint: NSPoint?
    var currentPoint: NSPoint?
    var onSelectionComplete: ((NSRect?, CGImage?) -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        startPoint = pt
        currentPoint = pt
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        currentPoint = convert(event.locationInWindow, from: nil)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let s = startPoint else {
            onSelectionComplete?(nil, nil)
            return
        }
        let e = convert(event.locationInWindow, from: nil)
        let localRect = NSRect(
            x: min(s.x, e.x),
            y: min(s.y, e.y),
            width: abs(e.x - s.x),
            height: abs(e.y - s.y)
        )
        startPoint = nil
        currentPoint = nil
        needsDisplay = true

        guard localRect.width >= 8 && localRect.height >= 8, let win = window else {
            onSelectionComplete?(nil, nil)
            return
        }
        let cropped = cropFromFrozen(localRect: localRect)
        let screenRect = win.convertToScreen(localRect)
        onSelectionComplete?(screenRect, cropped)
    }

    private func cropFromFrozen(localRect: NSRect) -> CGImage? {
        guard let img = frozenImage, bounds.width > 0, bounds.height > 0 else { return nil }
        let sx = CGFloat(img.width) / bounds.width
        let sy = CGFloat(img.height) / bounds.height
        // Cocoa view origin is bottom-left; CGImage cropping origin is top-left
        let cropX = max(0, (localRect.minX * sx).rounded(.down))
        let cropY = max(0, ((bounds.height - localRect.maxY) * sy).rounded(.down))
        let cropW = min(CGFloat(img.width) - cropX, (localRect.width * sx).rounded(.up))
        let cropH = min(CGFloat(img.height) - cropY, (localRect.height * sy).rounded(.up))
        guard cropW >= 2 && cropH >= 2 else { return nil }
        return img.cropping(to: CGRect(x: cropX, y: cropY, width: cropW, height: cropH))
    }

    override func rightMouseDown(with event: NSEvent) {
        onSelectionComplete?(nil, nil)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onSelectionComplete?(nil, nil)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        if let frozen = frozenImage, let ctx = NSGraphicsContext.current?.cgContext {
            ctx.draw(frozen, in: bounds)
        }

        NSColor(calibratedWhite: 0.0, alpha: 0.28).setFill()
        bounds.fill()

        guard let s = startPoint, let c = currentPoint else {
            drawHintPill()
            return
        }
        let rect = NSRect(
            x: min(s.x, c.x),
            y: min(s.y, c.y),
            width: abs(c.x - s.x),
            height: abs(c.y - s.y)
        )
        guard rect.width >= 2 && rect.height >= 2 else { return }

        // Redraw bright crisp frozen content (or clear cutout if live) inside selection
        NSGraphicsContext.saveGraphicsState()
        if let frozen = frozenImage, let ctx = NSGraphicsContext.current?.cgContext {
            ctx.clip(to: rect)
            ctx.draw(frozen, in: bounds)
        } else {
            NSGraphicsContext.current?.compositingOperation = .copy
            NSColor.clear.setFill()
            rect.fill()
        }
        NSGraphicsContext.restoreGraphicsState()

        // Crisp accent border
        NSColor.controlAccentColor.setStroke()
        let border = NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5))
        border.lineWidth = 1.5
        border.stroke()

        // Live dimension badge
        let scale = window?.backingScaleFactor ?? 1.0
        let label = "\(Int((rect.width * scale).rounded())) × \(Int((rect.height * scale).rounded()))"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let textSize = label.size(withAttributes: attrs)
        let padX: CGFloat = 8
        let padY: CGFloat = 4
        let pillW = textSize.width + padX * 2
        let pillH = textSize.height + padY * 2
        let pillX = min(bounds.maxX - pillW - 8, max(8, rect.maxX - pillW))
        let pillY = rect.minY - pillH - 6 >= 8 ? rect.minY - pillH - 6 : rect.maxY + 6
        let pillRect = NSRect(x: pillX, y: pillY, width: pillW, height: pillH)

        NSColor(calibratedWhite: 0.08, alpha: 0.84).setFill()
        NSBezierPath(roundedRect: pillRect, xRadius: 6, yRadius: 6).fill()
        label.draw(at: NSPoint(x: pillRect.minX + padX, y: pillRect.minY + padY), withAttributes: attrs)
    }

    private func drawHintPill() {
        guard let screen = window?.screen, screen == NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main else {
            return
        }
        let text = "Drag to select an area · Press Esc to cancel"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let sz = text.size(withAttributes: attrs)
        let pillRect = NSRect(
            x: (bounds.width - sz.width - 28) / 2,
            y: bounds.height - 86,
            width: sz.width + 28,
            height: sz.height + 16
        )
        NSColor(calibratedWhite: 0.08, alpha: 0.80).setFill()
        NSBezierPath(roundedRect: pillRect, xRadius: pillRect.height / 2, yRadius: pillRect.height / 2).fill()
        text.draw(at: NSPoint(x: pillRect.minX + 14, y: pillRect.minY + 8), withAttributes: attrs)
    }
}

private final class RegionSelectionOverlayWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - In-Process ScreenCaptureKit Manager
final class ScreenCaptureManager: NSObject, SCContentSharingPickerObserver {
    private var overlayWindows: [RegionSelectionOverlayWindow] = []
    private var escMonitor: Any?
    private var activeCompletion: ((ScreenCaptureResult) -> Void)?
    private var pickerCompletion: ((ScreenCaptureResult) -> Void)?
    private var isPickerObserving = false

    static func hasPermission() -> Bool {
        return CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    static func requestPermission() -> Bool {
        return CGRequestScreenCaptureAccess()
    }

    static func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Capture an interactive user-dragged area using in-process ScreenCaptureKit (zero Python/screencapture subprocess).
    func captureInteractiveArea(
        hideWindows: [NSWindow],
        completion: @escaping (ScreenCaptureResult) -> Void
    ) {
        DispatchQueue.main.async {
            guard Self.hasPermission() else {
                _ = Self.requestPermission()
                self.presentPermissionRecoveryAlert(hideWindows: hideWindows, completion: completion)
                return
            }

            // Temporarily hide Local AI windows that would obscure the desktop
            let previouslyVisible = hideWindows.filter { $0.isVisible }
            for win in previouslyVisible {
                win.orderOut(nil)
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
                // Capture freeze-frame snapshots BEFORE showing overlay so hover menus/tooltips stay frozen!
                self.captureAllDisplayFreezeFrames { frozenByDisplay in
                    DispatchQueue.main.async {
                        self.presentSelectionOverlays(frozenByDisplay: frozenByDisplay) { [weak self] selectedCocoaRect, croppedCG in
                            guard let self = self else { return }
                            guard let cocoaRect = selectedCocoaRect else {
                                self.restoreWindows(previouslyVisible)
                                completion(ScreenCaptureResult(ok: false, dataURL: "", error: "Capture cancelled", cancelled: true))
                                return
                            }

                            if let cropped = croppedCG {
                                DispatchQueue.global(qos: .userInitiated).async {
                                    let encoded = Self.encodeResizedPNGDataURL(cropped)
                                    let codes = VisionOCRManager.shared.recognize(cgImage: cropped).barcodes
                                    DispatchQueue.main.async {
                                        self.restoreWindows(previouslyVisible)
                                        if let dataURL = encoded {
                                            completion(ScreenCaptureResult(ok: true, dataURL: dataURL, error: "", cancelled: false, barcodes: codes))
                                        } else {
                                            completion(ScreenCaptureResult(ok: false, dataURL: "", error: "Failed to encode captured area.", cancelled: false))
                                        }
                                    }
                                }
                                return
                            }

                            // Live ScreenCaptureKit fallback if display freeze-frame wasn't available
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                                self.captureQuartzRect(self.cocoaRectToQuartz(cocoaRect)) { result in
                                    DispatchQueue.main.async {
                                        self.restoreWindows(previouslyVisible)
                                        completion(result)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// Capture a single Window or Display using Apple's native Control Center SCContentSharingPicker (requires ZERO standing Screen Recording TCC permission!).
    func captureWithSystemPicker(completion: @escaping (ScreenCaptureResult) -> Void) {
        DispatchQueue.main.async {
            if self.pickerCompletion != nil {
                completion(ScreenCaptureResult(ok: false, dataURL: "", error: "Picker already open", cancelled: true))
                return
            }
            self.pickerCompletion = completion

            let picker = SCContentSharingPicker.shared
            if !self.isPickerObserving {
                picker.add(self)
                self.isPickerObserving = true
            }
            var cfg = SCContentSharingPickerConfiguration()
            cfg.allowedPickerModes = [.singleWindow, .singleDisplay]
            if let bid = Bundle.main.bundleIdentifier {
                cfg.excludedBundleIDs = [bid]
            }
            cfg.allowsChangingSelectedContent = false
            picker.defaultConfiguration = cfg
            picker.isActive = true
            picker.present()
        }
    }

    // MARK: - SCContentSharingPickerObserver
    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        DispatchQueue.main.async {
            picker.isActive = false
            let cb = self.pickerCompletion
            self.pickerCompletion = nil
            cb?(ScreenCaptureResult(ok: false, dataURL: "", error: "Capture cancelled", cancelled: true))
        }
    }

    func contentSharingPickerStartDidFailWithError(_ error: Error) {
        DispatchQueue.main.async {
            SCContentSharingPicker.shared.isActive = false
            let cb = self.pickerCompletion
            self.pickerCompletion = nil
            cb?(ScreenCaptureResult(ok: false, dataURL: "", error: error.localizedDescription, cancelled: false))
        }
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        DispatchQueue.main.async {
            picker.isActive = false
            let cb = self.pickerCompletion
            self.pickerCompletion = nil
            guard let cb = cb else { return }

            let cfg = SCStreamConfiguration()
            let scale = CGFloat(max(1.0, filter.pointPixelScale))
            let rect = filter.contentRect
            cfg.width = max(1, Int((rect.width * scale).rounded()))
            cfg.height = max(1, Int((rect.height * scale).rounded()))
            cfg.showsCursor = false
            cfg.scalesToFit = true

            SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) { image, error in
                if let error = error {
                    DispatchQueue.main.async {
                        cb(ScreenCaptureResult(ok: false, dataURL: "", error: error.localizedDescription, cancelled: false))
                    }
                    return
                }
                guard let cgImage = image, let dataURL = Self.encodeResizedPNGDataURL(cgImage) else {
                    DispatchQueue.main.async {
                        cb(ScreenCaptureResult(ok: false, dataURL: "", error: "Failed to encode captured image.", cancelled: false))
                    }
                    return
                }
                DispatchQueue.main.async {
                    cb(ScreenCaptureResult(ok: true, dataURL: dataURL, error: "", cancelled: false))
                }
            }
        }
    }

    // MARK: - Private Overlay & Capture Helpers
    private func presentPermissionRecoveryAlert(
        hideWindows: [NSWindow],
        completion: @escaping (ScreenCaptureResult) -> Void
    ) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Screen Recording Permission Required"
        alert.informativeText = """
        To drag-select any region of your screen, enable Local AI in System Settings → Privacy & Security → Screen & System Audio Recording, then relaunch Local AI.

        Tip: If Local AI is already listed and turned on from an earlier build, toggle it Off and back On (or remove & re-add it).

        You can also capture a Window or Display right now without granting permanent permission.
        """
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Pick Window Instead")
        alert.addButton(withTitle: "Cancel")

        let resp = alert.runModal()
        switch resp {
        case .alertFirstButtonReturn:
            Self.openSystemSettings()
            completion(ScreenCaptureResult(ok: false, dataURL: "", error: "Enable Screen Recording in System Settings and relaunch Local AI.", cancelled: false))
        case .alertSecondButtonReturn:
            captureWithSystemPicker(completion: completion)
        default:
            completion(ScreenCaptureResult(ok: false, dataURL: "", error: "Capture cancelled", cancelled: true))
        }
    }

    private func restoreWindows(_ windows: [NSWindow]) {
        for win in windows {
            win.orderFront(nil)
        }
    }

    private func displayID(for screen: NSScreen) -> CGDirectDisplayID {
        return (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    private func captureAllDisplayFreezeFrames(completion: @escaping ([CGDirectDisplayID: CGImage]) -> Void) {
        let screens = NSScreen.screens
        let group = DispatchGroup()
        let lock = NSLock()
        var snapshots: [CGDirectDisplayID: CGImage] = [:]

        for screen in screens {
            let did = displayID(for: screen)
            let qRect = cocoaRectToQuartz(screen.frame)
            group.enter()
            captureRawQuartzImage(qRect) { cgImg in
                if let img = cgImg {
                    lock.lock()
                    snapshots[did] = img
                    lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            completion(snapshots)
        }
    }

    private func captureRawQuartzImage(_ quartzRect: CGRect, completion: @escaping (CGImage?) -> Void) {
        if #available(macOS 26.0, *) {
            let cfg = SCScreenshotConfiguration()
            cfg.showsCursor = false
            cfg.dynamicRange = .sdr
            SCScreenshotManager.captureScreenshot(rect: quartzRect, configuration: cfg) { output, _ in
                completion(output?.sdrImage)
            }
            return
        }
        if #available(macOS 15.2, *) {
            SCScreenshotManager.captureImage(in: quartzRect) { cgImage, _ in
                completion(cgImage)
            }
            return
        }
        completion(nil)
    }

    private func presentSelectionOverlays(
        frozenByDisplay: [CGDirectDisplayID: CGImage],
        onComplete: @escaping (NSRect?, CGImage?) -> Void
    ) {
        dismissOverlays()
        var finished = false
        let finish: (NSRect?, CGImage?) -> Void = { [weak self] rect, img in
            guard !finished else { return }
            finished = true
            self?.dismissOverlays()
            onComplete(rect, img)
        }

        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 {
                finish(nil, nil)
                return nil
            }
            return event
        }

        // Activate briefly (while Local AI windows are hidden) so crosshair cursor & Esc work reliably from any app
        NSApp.activate(ignoringOtherApps: true)
        NSCursor.crosshair.push()
        for screen in NSScreen.screens {
            let panel = RegionSelectionOverlayWindow(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .screenSaver
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

            let selView = RegionSelectionView(frame: NSRect(origin: .zero, size: screen.frame.size))
            selView.frozenImage = frozenByDisplay[displayID(for: screen)]
            selView.onSelectionComplete = finish
            panel.contentView = selView
            panel.orderFrontRegardless()
            overlayWindows.append(panel)
        }

        // Focus overlay on the screen under the mouse cursor
        let mouseScreen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        if let target = overlayWindows.first(where: { $0.screen == mouseScreen }) ?? overlayWindows.first {
            target.makeKeyAndOrderFront(nil)
            target.makeFirstResponder(target.contentView)
        }
    }

    private func dismissOverlays() {
        if let mon = escMonitor {
            NSEvent.removeMonitor(mon)
            escMonitor = nil
        }
        if !overlayWindows.isEmpty {
            NSCursor.pop()
        }
        for w in overlayWindows {
            w.orderOut(nil)
        }
        overlayWindows.removeAll()
    }

    private func cocoaRectToQuartz(_ cocoaRect: NSRect) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(
            x: cocoaRect.origin.x,
            y: primaryHeight - cocoaRect.origin.y - cocoaRect.size.height,
            width: cocoaRect.size.width,
            height: cocoaRect.size.height
        )
    }

    private func captureQuartzRect(_ quartzRect: CGRect, completion: @escaping (ScreenCaptureResult) -> Void) {
        if #available(macOS 26.0, *) {
            let cfg = SCScreenshotConfiguration()
            cfg.showsCursor = false
            cfg.dynamicRange = .sdr
            SCScreenshotManager.captureScreenshot(rect: quartzRect, configuration: cfg) { output, error in
                if let error = error {
                    completion(ScreenCaptureResult(ok: false, dataURL: "", error: error.localizedDescription, cancelled: false))
                    return
                }
                guard let cgImage = output?.sdrImage, let dataURL = Self.encodeResizedPNGDataURL(cgImage) else {
                    completion(ScreenCaptureResult(ok: false, dataURL: "", error: "Failed to capture screen region.", cancelled: false))
                    return
                }
                completion(ScreenCaptureResult(ok: true, dataURL: dataURL, error: "", cancelled: false))
            }
            return
        }

        if #available(macOS 15.2, *) {
            SCScreenshotManager.captureImage(in: quartzRect) { cgImage, error in
                if let error = error {
                    completion(ScreenCaptureResult(ok: false, dataURL: "", error: error.localizedDescription, cancelled: false))
                    return
                }
                guard let cgImage = cgImage, let dataURL = Self.encodeResizedPNGDataURL(cgImage) else {
                    completion(ScreenCaptureResult(ok: false, dataURL: "", error: "Failed to capture screen region.", cancelled: false))
                    return
                }
                completion(ScreenCaptureResult(ok: true, dataURL: dataURL, error: "", cancelled: false))
            }
            return
        }

        // macOS 14.0–15.1 fallback via SCShareableContent + SCContentFilter
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
            if let error = error {
                completion(ScreenCaptureResult(ok: false, dataURL: "", error: error.localizedDescription, cancelled: false))
                return
            }
            guard let content = content else {
                completion(ScreenCaptureResult(ok: false, dataURL: "", error: "No shareable displays found.", cancelled: false))
                return
            }
            let centerPt = CGPoint(x: quartzRect.midX, y: quartzRect.midY)
            guard let display = content.displays.first(where: { $0.frame.contains(centerPt) }) ?? content.displays.first else {
                completion(ScreenCaptureResult(ok: false, dataURL: "", error: "Could not match display for selection.", cancelled: false))
                return
            }
            let clipped = quartzRect.intersection(display.frame)
            guard !clipped.isNull && clipped.width >= 2 && clipped.height >= 2 else {
                completion(ScreenCaptureResult(ok: false, dataURL: "", error: "Selection outside display bounds.", cancelled: false))
                return
            }

            let myBundleID = Bundle.main.bundleIdentifier
            let excludedApps = content.applications.filter { $0.bundleIdentifier == myBundleID }
            let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])

            let scale = CGFloat(max(1.0, filter.pointPixelScale))
            let cfg = SCStreamConfiguration()
            cfg.sourceRect = CGRect(
                x: clipped.origin.x - display.frame.origin.x,
                y: clipped.origin.y - display.frame.origin.y,
                width: clipped.width,
                height: clipped.height
            )
            cfg.width = max(1, Int((clipped.width * scale).rounded()))
            cfg.height = max(1, Int((clipped.height * scale).rounded()))
            cfg.showsCursor = false

            SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) { cgImage, err in
                if let err = err {
                    completion(ScreenCaptureResult(ok: false, dataURL: "", error: err.localizedDescription, cancelled: false))
                    return
                }
                guard let cgImage = cgImage, let dataURL = Self.encodeResizedPNGDataURL(cgImage) else {
                    completion(ScreenCaptureResult(ok: false, dataURL: "", error: "Failed to encode captured region.", cancelled: false))
                    return
                }
                completion(ScreenCaptureResult(ok: true, dataURL: dataURL, error: "", cancelled: false))
            }
        }
    }

    static func encodeResizedPNGDataURL(_ cgImage: CGImage, maxDim: CGFloat = 1600.0) -> String? {
        let srcW = CGFloat(cgImage.width)
        let srcH = CGFloat(cgImage.height)
        guard srcW > 0 && srcH > 0 else { return nil }

        let targetCG: CGImage
        if max(srcW, srcH) > maxDim {
            let ratio = maxDim / max(srcW, srcH)
            let dstW = max(1, Int((srcW * ratio).rounded()))
            let dstH = max(1, Int((srcH * ratio).rounded()))
            let cs = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(
                data: nil,
                width: dstW,
                height: dstH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
            guard let scaled = ctx.makeImage() else { return nil }
            targetCG = scaled
        } else {
            targetCG = cgImage
        }

        let rep = NSBitmapImageRep(cgImage: targetCG)
        guard let pngData = rep.representation(using: .png, properties: [:]) else { return nil }
        return "data:image/png;base64,\(pngData.base64EncodedString())"
    }
}
