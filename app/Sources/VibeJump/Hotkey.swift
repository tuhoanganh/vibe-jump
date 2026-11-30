import AppKit
import Carbon.HIToolbox

enum HotkeyAction: String, CaseIterable, Identifiable {
    case togglePanel, jumpToAttention, allow, deny

    var id: String { rawValue }

    var title: String {
        switch self {
        case .togglePanel: "Open or close the panel"
        case .jumpToAttention: "Jump to the newest waiting session"
        case .allow: "Allow the shown request"
        case .deny: "Deny the shown request"
        }
    }

    var defaultsKey: String { "hotkey.\(rawValue)" }

    /// A global shortcut takes its key from every other app, so only the shortcut VibeJump always had is on by default.
    var defaultCombo: KeyCombo? {
        self == .togglePanel ? KeyCombo(keyCode: kVK_ANSI_J, modifiers: optionKey | cmdKey) : nil
    }

    /// The EventHotKeyID the system hands back on a press.
    var hotKeyId: UInt32 { UInt32(Self.allCases.firstIndex(of: self)!) }

    init?(hotKeyId: UInt32) {
        guard Self.allCases.indices.contains(Int(hotKeyId)) else { return nil }
        self = Self.allCases[Int(hotKeyId)]
    }
}

/// A Carbon virtual key code and the Carbon modifier mask, limited to ⌃⌥⇧⌘.
struct KeyCombo: Hashable {
    static let modifierMask = UInt32(cmdKey | optionKey | controlKey | shiftKey)

    let keyCode: UInt32
    let modifiers: UInt32

    init(keyCode: Int, modifiers: Int) {
        self.keyCode = UInt32(keyCode)
        self.modifiers = UInt32(modifiers) & Self.modifierMask
    }

    init(event: NSEvent) {
        var carbon = 0
        let flags = event.modifierFlags
        if flags.contains(.command) { carbon |= cmdKey }
        if flags.contains(.option) { carbon |= optionKey }
        if flags.contains(.control) { carbon |= controlKey }
        if flags.contains(.shift) { carbon |= shiftKey }
        self.init(keyCode: Int(event.keyCode), modifiers: carbon)
    }

    /// Stored as "keyCode:modifiers".
    init?(stored: String) {
        let parts = stored.split(separator: ":")
        guard parts.count == 2, let code = Int(parts[0]), let mods = Int(parts[1]), (0..<128).contains(code) else { return nil }
        self.init(keyCode: code, modifiers: mods)
    }

    var stored: String { "\(keyCode):\(modifiers)" }

    func has(_ modifier: Int) -> Bool { modifiers & UInt32(modifier) != 0 }

    var isFunctionKey: Bool { Self.functionKeys[Int(keyCode)] != nil }

    /// Modifiers in the menu order ⌃⌥⇧⌘, then the key as the current keyboard layout types it.
    var label: String {
        let glyphs = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
        return glyphs.filter { has($0.0) }.map(\.1).joined() + Self.keyName(Int(keyCode))
    }

    private static let functionKeys: [Int: String] = [
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8",
        kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15",
        kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]

    private static let namedKeys: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "Return", kVK_ANSI_KeypadEnter: "Enter", kVK_Tab: "Tab", kVK_Delete: "Delete",
        kVK_ForwardDelete: "⌦", kVK_Escape: "Esc", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟", kVK_Help: "Help",
    ]

    static func keyName(_ keyCode: Int) -> String {
        if let name = namedKeys[keyCode] ?? functionKeys[keyCode] { return name }
        return typed(keyCode)?.uppercased() ?? "Key \(keyCode)"
    }

    /// The layout's character for the key with no modifiers. An input method such as Kotoeri has no layout data, so fall back to its ASCII layout.
    private static func typed(_ keyCode: Int) -> String? {
        let sources = [TISCopyCurrentKeyboardLayoutInputSource(), TISCopyCurrentASCIICapableKeyboardLayoutInputSource()]
        for source in sources.compactMap({ $0?.takeRetainedValue() }) {
            guard let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { continue }
            let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
            guard let bytes = CFDataGetBytePtr(data) else { continue }
            let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
            var dead: UInt32 = 0
            var length = 0
            var chars = [UniChar](repeating: 0, count: 4)
            let status = UCKeyTranslate(layout, UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                        OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, chars.count, &length, &chars)
            let text = String(utf16CodeUnits: chars, count: length)
            if status == noErr, !text.isEmpty, text.unicodeScalars.allSatisfy({ !CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }) {
                return text
            }
        }
        return nil
    }
}

/// Each action's combo. A missing stored value means the default, and "none" means the user cleared it.
struct HotkeyBindings: Equatable {
    static let unbound = "none"
    static let legacyPresetKey = "hotkeyPreset"
    static let legacyPresets: [String: KeyCombo] = [
        "optCmdJ": KeyCombo(keyCode: kVK_ANSI_J, modifiers: optionKey | cmdKey),
        "ctrlOptJ": KeyCombo(keyCode: kVK_ANSI_J, modifiers: controlKey | optionKey),
        "shiftCmdJ": KeyCombo(keyCode: kVK_ANSI_J, modifiers: shiftKey | cmdKey),
        "optSpace": KeyCombo(keyCode: kVK_Space, modifiers: optionKey),
    ]

    private(set) var combos: [HotkeyAction: KeyCombo] = [:]

    init(defaults: UserDefaults) {
        Self.migrateLegacyPreset(in: defaults)
        for action in HotkeyAction.allCases {
            switch defaults.string(forKey: action.defaultsKey) {
            case nil: combos[action] = action.defaultCombo
            case let stored?: combos[action] = KeyCombo(stored: stored)
            }
        }
    }

    subscript(action: HotkeyAction) -> KeyCombo? { combos[action] }

    mutating func set(_ combo: KeyCombo?, for action: HotkeyAction, in defaults: UserDefaults) {
        combos[action] = combo
        defaults.set(combo?.stored ?? Self.unbound, forKey: action.defaultsKey)
    }

    /// The one-preset picker stored `hotkeyPreset`. Its choice moves to the open-panel binding once, and the old key goes away.
    private static func migrateLegacyPreset(in defaults: UserDefaults) {
        guard let preset = defaults.string(forKey: legacyPresetKey) else { return }
        let key = HotkeyAction.togglePanel.defaultsKey
        if defaults.string(forKey: key) == nil, let combo = legacyPresets[preset] { defaults.set(combo.stored, forKey: key) }
        defaults.removeObject(forKey: legacyPresetKey)
    }
}

enum HotkeyRules {
    /// macOS and app-wide shortcuts that a global hotkey would take away from the user.
    static let systemShortcuts: [(combo: KeyCombo, use: String)] = [
        (KeyCombo(keyCode: kVK_Space, modifiers: cmdKey), "Spotlight"),
        (KeyCombo(keyCode: kVK_Space, modifiers: controlKey), "switching input sources"),
        (KeyCombo(keyCode: kVK_Tab, modifiers: cmdKey), "switching apps"),
        (KeyCombo(keyCode: kVK_ANSI_Grave, modifiers: cmdKey), "switching windows"),
        (KeyCombo(keyCode: kVK_ANSI_Q, modifiers: cmdKey), "Quit"),
        (KeyCombo(keyCode: kVK_ANSI_W, modifiers: cmdKey), "Close"),
        (KeyCombo(keyCode: kVK_ANSI_H, modifiers: cmdKey), "Hide"),
        (KeyCombo(keyCode: kVK_ANSI_M, modifiers: cmdKey), "Minimize"),
        (KeyCombo(keyCode: kVK_Escape, modifiers: optionKey | cmdKey), "Force Quit"),
        (KeyCombo(keyCode: kVK_ANSI_3, modifiers: shiftKey | cmdKey), "screenshots"),
        (KeyCombo(keyCode: kVK_ANSI_4, modifiers: shiftKey | cmdKey), "screenshots"),
        (KeyCombo(keyCode: kVK_ANSI_5, modifiers: shiftKey | cmdKey), "screenshots"),
        (KeyCombo(keyCode: kVK_UpArrow, modifiers: controlKey), "Mission Control"),
        (KeyCombo(keyCode: kVK_DownArrow, modifiers: controlKey), "App Exposé"),
        (KeyCombo(keyCode: kVK_LeftArrow, modifiers: controlKey), "switching Spaces"),
        (KeyCombo(keyCode: kVK_RightArrow, modifiers: controlKey), "switching Spaces"),
        (KeyCombo(keyCode: kVK_ANSI_C, modifiers: cmdKey), "Copy"),
        (KeyCombo(keyCode: kVK_ANSI_V, modifiers: cmdKey), "Paste"),
        (KeyCombo(keyCode: kVK_ANSI_X, modifiers: cmdKey), "Cut"),
        (KeyCombo(keyCode: kVK_ANSI_Z, modifiers: cmdKey), "Undo"),
        (KeyCombo(keyCode: kVK_ANSI_A, modifiers: cmdKey), "Select All"),
    ]

    /// Why `combo` cannot be `action`'s shortcut, or nil when it can.
    static func problem(with combo: KeyCombo, for action: HotkeyAction, bindings: HotkeyBindings) -> String? {
        if !combo.isFunctionKey, !combo.has(cmdKey), !combo.has(optionKey), !combo.has(controlKey) {
            return "Add ⌘, ⌃ or ⌥. Only F1 to F20 work alone, and ⇧ is not enough."
        }
        if let other = HotkeyAction.allCases.first(where: { $0 != action && bindings[$0] == combo }) {
            return "\(combo.label) is already set for \(other.title)."
        }
        if let system = systemShortcuts.first(where: { $0.combo == combo }) {
            return "\(combo.label) is the macOS shortcut for \(system.use)."
        }
        return nil
    }
}

/// What a key press does while a shortcut field records.
enum RecorderKey: Equatable {
    case cancel
    case clear
    case record(KeyCombo)

    init(_ combo: KeyCombo) {
        switch Int(combo.keyCode) {
        case kVK_Escape where combo.modifiers == 0: self = .cancel
        case kVK_Delete where combo.modifiers == 0, kVK_ForwardDelete where combo.modifiers == 0: self = .clear
        default: self = .record(combo)
        }
    }
}

@MainActor
final class HotkeyManager: ObservableObject {
    /// Sets the system registration for one action: nil unregisters it. Returns the system's status.
    typealias Install = (HotkeyAction, KeyCombo?) -> OSStatus

    @Published private(set) var bindings: HotkeyBindings
    @Published private(set) var errors: [HotkeyAction: String] = [:]
    @Published private(set) var recording: HotkeyAction?
    /// Why the last key typed while recording was refused.
    @Published private(set) var rejection: String?

    var onTrigger: ((HotkeyAction) -> Void)?

    private let defaults: UserDefaults
    private let injected: Install?
    private var carbon: CarbonHotKeys?
    private var started = false
    private var monitor: Any?
    private var resignObserver: NSObjectProtocol?

    init(defaults: UserDefaults, install: Install? = nil) {
        self.defaults = defaults
        injected = install
        bindings = HotkeyBindings(defaults: defaults)
    }

    /// Registers every bound action and keeps registrations in step with later changes. A manager that never starts never registers.
    func start() {
        started = true
        HotkeyAction.allCases.forEach(apply)
    }

    func combo(for action: HotkeyAction) -> KeyCombo? { bindings[action] }

    /// The caption under the action's row.
    func message(for action: HotkeyAction) -> String? {
        recording == action ? rejection : errors[action]
    }

    /// Returns the reason when the combo is refused; the old binding stays.
    @discardableResult
    func bind(_ combo: KeyCombo?, to action: HotkeyAction) -> String? {
        if let combo, let problem = HotkeyRules.problem(with: combo, for: action, bindings: bindings) { return problem }
        bindings.set(combo, for: action, in: defaults)
        AppLog.write("hotkey bind \(action.rawValue) \(combo?.label ?? "none")")
        if recording == nil { apply(action) }
        return nil
    }

    /// Records the next key down in `window`. Every hotkey is off meanwhile, so the press never also fires one.
    func startRecording(_ action: HotkeyAction, in window: NSWindow?) {
        if recording != nil { stopRecording() }
        recording = action
        rejection = nil
        if started { HotkeyAction.allCases.forEach { install($0, nil) } }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.window === window else { return event }
            MainActor.assumeIsolated { self?.recorded(RecorderKey(KeyCombo(event: event))) }
            return nil
        }
        if let window {
            resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stopRecording() }
            }
        }
    }

    func stopRecording() {
        guard recording != nil else { return }
        recording = nil
        rejection = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        if started { HotkeyAction.allCases.forEach(apply) }
    }

    func recorded(_ key: RecorderKey) {
        guard let action = recording else { return }
        switch key {
        case .cancel:
            stopRecording()
        case .clear:
            bind(nil, to: action)
            stopRecording()
        case .record(let combo):
            if let problem = bind(combo, to: action) {
                rejection = problem
            } else {
                stopRecording()
            }
        }
    }

    private func apply(_ action: HotkeyAction) {
        guard started else { return }
        let combo = bindings[action]
        let status = install(action, combo)
        switch status {
        case noErr: errors[action] = nil
        case OSStatus(eventHotKeyExistsErr): errors[action] = "Another app already uses \(combo?.label ?? "this shortcut")."
        default: errors[action] = "\(combo?.label ?? "This shortcut") could not be registered (error \(status))."
        }
        if let error = errors[action] { AppLog.write("hotkey \(action.rawValue) \(error)") }
    }

    @discardableResult
    private func install(_ action: HotkeyAction, _ combo: KeyCombo?) -> OSStatus {
        if let injected { return injected(action, combo) }
        let carbon = carbon ?? CarbonHotKeys { [weak self] in self?.onTrigger?($0) }
        self.carbon = carbon
        return carbon.set(action, combo)
    }
}

private let hotKeySignature = OSType(0x564A_4D50)

/// One Carbon EventHotKey per bound action and one handler that reads which one fired.
@MainActor
private final class CarbonHotKeys {
    private let onPress: (HotkeyAction) -> Void
    private var refs: [HotkeyAction: EventHotKeyRef] = [:]
    private var handlerRef: EventHandlerRef?

    init(onPress: @escaping (HotkeyAction) -> Void) {
        self.onPress = onPress
    }

    func set(_ action: HotkeyAction, _ combo: KeyCombo?) -> OSStatus {
        installHandlerIfNeeded()
        if let ref = refs.removeValue(forKey: action) { UnregisterEventHotKey(ref) }
        guard let combo else { return noErr }
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: hotKeySignature, id: action.hotKeyId)
        let status = RegisterEventHotKey(combo.keyCode, combo.modifiers, id, GetApplicationEventTarget(), 0, &ref)
        if status == noErr, let ref { refs[action] = ref }
        return status
    }

    private func installHandlerIfNeeded() {
        guard handlerRef == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let event, let userData else { return noErr }
                var id = EventHotKeyID()
                let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                               nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
                guard status == noErr, id.signature == hotKeySignature, let action = HotkeyAction(hotKeyId: id.id) else { return noErr }
                let hotkeys = Unmanaged<CarbonHotKeys>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated { hotkeys.onPress(action) }
                return noErr
            },
            1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handlerRef
        )
    }
}
