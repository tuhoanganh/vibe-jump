import Carbon.HIToolbox
import Foundation

enum HotkeyPreset: String, CaseIterable, Identifiable {
    case optCmdJ, ctrlOptJ, shiftCmdJ, optSpace

    var id: String { rawValue }

    var label: String {
        switch self {
        case .optCmdJ: return "⌥⌘J"
        case .ctrlOptJ: return "⌃⌥J"
        case .shiftCmdJ: return "⇧⌘J"
        case .optSpace: return "⌥Space"
        }
    }

    var keyCode: UInt32 {
        switch self {
        case .optSpace: return UInt32(kVK_Space)
        default: return UInt32(kVK_ANSI_J)
        }
    }

    var modifiers: UInt32 {
        switch self {
        case .optCmdJ: return UInt32(optionKey | cmdKey)
        case .ctrlOptJ: return UInt32(controlKey | optionKey)
        case .shiftCmdJ: return UInt32(shiftKey | cmdKey)
        case .optSpace: return UInt32(optionKey)
        }
    }
}

final class HotkeyManager: ObservableObject {
    private static let defaultsKey = "hotkeyPreset"

    @Published private(set) var preset: HotkeyPreset
    @Published private(set) var error: String?

    var onTrigger: (() -> Void)?

    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?

    init() {
        let stored = UserDefaults.standard.string(forKey: Self.defaultsKey)
        preset = stored.flatMap(HotkeyPreset.init(rawValue:)) ?? .optCmdJ
    }

    func select(_ newPreset: HotkeyPreset) {
        preset = newPreset
        UserDefaults.standard.set(newPreset.rawValue, forKey: Self.defaultsKey)
        register()
    }

    func register() {
        installHandlerIfNeeded()
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        let id = EventHotKeyID(signature: OSType(0x564A_4D50), id: 1)
        let status = RegisterEventHotKey(preset.keyCode, preset.modifiers, id, GetApplicationEventTarget(), 0, &hotKeyRef)
        if status == noErr {
            error = nil
        } else {
            let message = "\(preset.label) could not be registered (error \(status)). Another app may already use it."
            error = message
            AppLog.write(message)
        }
    }

    private func installHandlerIfNeeded() {
        guard handlerRef == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData in
                guard let userData else { return noErr }
                let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                manager.onTrigger?()
                return noErr
            },
            1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handlerRef
        )
    }
}
