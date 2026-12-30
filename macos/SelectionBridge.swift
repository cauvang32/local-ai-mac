import Cocoa
import ApplicationServices

final class SelectionBridge {
    static func hasAccessibilityPermission() -> Bool {
        return AXIsProcessTrusted()
    }

    @discardableResult
    static func requestAccessibilityPermission() -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Reads the selected text from the frontmost macOS app.
    /// 1) Direct AXUIElement kAXSelectedTextAttribute (zero clipboard disruption).
    /// 2) If unavailable and Accessibility is trusted, temporary Cmd+C + clipboard restore.
    /// 3) Graceful fallback to current clipboard string if Accessibility is not enabled.
    static func captureSelectedText(completion: @escaping (_ text: String, _ canReplace: Bool, _ fromSelection: Bool) -> Void) {
        let trusted = hasAccessibilityPermission()
        if trusted, let axText = readSelectedTextViaAX(), !axText.isEmpty {
            completion(axText, true, true)
            return
        }

        if trusted {
            readSelectedTextViaCopy { copied, ok in
                if ok && !copied.isEmpty {
                    completion(copied, true, true)
                } else {
                    let clip = NSPasteboard.general.string(forType: .string) ?? ""
                    completion(clip, true, false)
                }
            }
            return
        }

        let clip = NSPasteboard.general.string(forType: .string) ?? ""
        completion(clip, false, false)
    }

    /// Replaces the active selection in targetApp with `newText` (restoring the user's previous clipboard afterwards).
    static func replaceSelection(
        with newText: String,
        targetApp: NSRunningApplication?,
        completion: @escaping (Bool, String) -> Void
    ) {
        guard !newText.isEmpty else {
            completion(false, "Nothing to insert.")
            return
        }
        guard hasAccessibilityPermission() else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(newText, forType: .string)
            completion(false, "Copied to clipboard. Grant Accessibility permission in Settings to enable 1-click Replace.")
            return
        }

        let pb = NSPasteboard.general
        let savedItems = snapshotPasteboard(pb)

        pb.clearContents()
        pb.setString(newText, forType: .string)

        if let app = targetApp, !app.isTerminated {
            app.activate(options: [])
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            postCommandKey(keyCode: 9) // Cmd+V (kVK_ANSI_V = 9)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                restorePasteboard(pb, items: savedItems)
                completion(true, "Replaced selection")
            }
        }
    }

    private static func readSelectedTextViaAX() -> String? {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedObj) == .success,
              let focusedObj = focusedObj else {
            return nil
        }
        let focusedElem = focusedObj as! AXUIElement
        var selectedObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focusedElem, kAXSelectedTextAttribute as CFString, &selectedObj) == .success,
              let str = selectedObj as? String else {
            return nil
        }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : str
    }

    private static func readSelectedTextViaCopy(completion: @escaping (String, Bool) -> Void) {
        let pb = NSPasteboard.general
        let priorChangeCount = pb.changeCount
        let savedItems = snapshotPasteboard(pb)

        postCommandKey(keyCode: 8) // Cmd+C (kVK_ANSI_C = 8)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
            if pb.changeCount != priorChangeCount, let copied = pb.string(forType: .string) {
                restorePasteboard(pb, items: savedItems)
                completion(copied, true)
            } else {
                completion("", false)
            }
        }
    }

    private static func postCommandKey(keyCode: CGKeyCode) {
        guard let src = CGEventSource(stateID: .combinedSessionState) else { return }
        let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true)
        down?.flags = .maskCommand
        let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false)
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    private static func snapshotPasteboard(_ pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        var snapshot: [[NSPasteboard.PasteboardType: Data]] = []
        for item in pb.pasteboardItems ?? [] {
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for t in item.types {
                if let d = item.data(forType: t) {
                    dict[t] = d
                }
            }
            if !dict.isEmpty {
                snapshot.append(dict)
            }
        }
        return snapshot
    }

    private static func restorePasteboard(_ pb: NSPasteboard, items: [[NSPasteboard.PasteboardType: Data]]) {
        guard !items.isEmpty else { return }
        pb.clearContents()
        var pbItems: [NSPasteboardItem] = []
        for dict in items {
            let item = NSPasteboardItem()
            for (t, d) in dict {
                item.setData(d, forType: t)
            }
            pbItems.append(item)
        }
        pb.writeObjects(pbItems)
    }
}
