import Foundation
import Carbon

enum GlobalHotKeyAction: UInt32 {
    case quickHUD = 1
    case headlessOCR = 2
    case writingTools = 3
    case visualIntelligence = 4
    case hudScreenCapture = 5
}

final class GlobalHotKeyManager {
    private static let signature: OSType = 0x4C414932 // 'LAI2'
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var eventHandler: EventHandlerRef?
    private let onTrigger: (GlobalHotKeyAction) -> Void

    init(onTrigger: @escaping (GlobalHotKeyAction) -> Void) {
        self.onTrigger = onTrigger
    }

    func registerAll(includeCmdShiftS: Bool = true) {
        unregisterAll()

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
                guard status == noErr, hkID.signature == GlobalHotKeyManager.signature else { return noErr }
                let mgr = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                if let action = GlobalHotKeyAction(rawValue: hkID.id) {
                    DispatchQueue.main.async {
                        mgr.onTrigger(action)
                    }
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &eventHandler
        )

        var specs: [(GlobalHotKeyAction, UInt32, UInt32)] = [
            (.quickHUD, UInt32(kVK_Space), UInt32(cmdKey | optionKey)),
            (.headlessOCR, UInt32(kVK_ANSI_O), UInt32(cmdKey | shiftKey | optionKey)),
            (.writingTools, UInt32(kVK_ANSI_W), UInt32(cmdKey | shiftKey | optionKey)),
            (.visualIntelligence, UInt32(kVK_ANSI_E), UInt32(cmdKey | shiftKey | optionKey)),
        ]
        if includeCmdShiftS {
            // Global ⌘⇧S (Win+Shift+S on Windows keyboards) -> Capture Screen to Floating HUD
            specs.append((.hudScreenCapture, UInt32(kVK_ANSI_S), UInt32(cmdKey | shiftKey)))
        }
        for (action, keyCode, mods) in specs {
            let hkID = EventHotKeyID(signature: GlobalHotKeyManager.signature, id: action.rawValue)
            var ref: EventHotKeyRef?
            let st = RegisterEventHotKey(keyCode, mods, hkID, GetApplicationEventTarget(), 0, &ref)
            if st == noErr, let r = ref {
                hotKeyRefs.append(r)
            }
        }
    }

    func unregisterAll() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        if let h = eventHandler {
            RemoveEventHandler(h)
            eventHandler = nil
        }
    }

    deinit {
        unregisterAll()
    }
}
