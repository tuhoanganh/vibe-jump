import AppKit

extension SelfTest {
    private final class MenuProbe: NSObject {
        var sent: Selector?
        @objc func record(_ item: NSMenuItem) { sent = (item.representedObject as? String).map(NSSelectorFromString) }
    }

    /// The action the main menu sends to the first responder for a key, as AppKit matches it.
    /// A copy of the menu records the action instead of sending it, so no pasteboard is touched and no key window is needed.
    static func menuAction(_ key: String, _ modifiers: NSEvent.ModifierFlags = .command) -> Selector? {
        guard let menu = NSApp.mainMenu?.copy() as? NSMenu,
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
                                           characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0) else { return nil }
        let probe = MenuProbe()
        func reroute(_ menu: NSMenu) {
            for item in menu.items {
                if let action = item.action, item.target == nil {
                    item.representedObject = NSStringFromSelector(action)
                    item.target = probe
                    item.action = #selector(MenuProbe.record)
                }
                item.submenu.map(reroute)
            }
        }
        reroute(menu)
        _ = menu.performKeyEquivalent(with: event)
        return probe.sent
    }

    static func checkEditMenu() async {
        let shortcuts: [(key: String, modifiers: NSEvent.ModifierFlags, action: String)] = [
            ("z", .command, "undo:"), ("Z", [.command, .shift], "redo:"), ("x", .command, "cut:"),
            ("c", .command, "copy:"), ("v", .command, "paste:"), ("a", .command, "selectAll:"),
        ]
        let sent = shortcuts.map { menuAction($0.key, $0.modifiers).map(NSStringFromSelector) ?? "nothing" }
        check("the main menu sends Command-Z, Shift-Command-Z, X, C, V and A to the first responder as undo, redo, cut, copy, paste and select all",
              sent == shortcuts.map(\.action), "sent \(sent)")

        let suite = "local.vibejump.selftest.editmenu.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        SettingsPane.usage.store(in: defaults)
        let settingsFile = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vj-selftest-editmenu-\(getpid()).json")
        guard let window = await SettingsRender.shot(defaults: defaults, settingsFile: settingsFile, step: .milliseconds(60))?.window else {
            check("the Usage pane renders for the API key field", false, "no window")
            return
        }
        func secureField(in view: NSView) -> NSSecureTextField? {
            view as? NSSecureTextField ?? view.subviews.lazy.compactMap(secureField).first
        }
        let focused = window.contentView.flatMap(secureField).map(window.makeFirstResponder) ?? false
        let editor = window.firstResponder as? NSTextView
        func handler(_ key: String) -> NSResponder? {
            guard let action = menuAction(key), let first = window.firstResponder else { return nil }
            return sequence(first: first, next: \.nextResponder).first { $0.responds(to: action) }
        }
        let paste = handler("v")
        check("Command-V and Command-A in the Settings API key field reach its field editor through the main menu",
              focused && editor?.isFieldEditor == true && paste === editor && handler("a") === editor,
              "focused \(focused), first responder \(String(describing: window.firstResponder.map { type(of: $0) })), paste handler \(String(describing: paste.map { type(of: $0) }))")
    }
}
