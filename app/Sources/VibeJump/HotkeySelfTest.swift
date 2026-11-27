import AppKit
import Carbon.HIToolbox
import Vision

/// Stands in for the system's hotkey table, so the checks never register a real hotkey.
@MainActor
final class FakeHotKeys {
    var registered: [HotkeyAction: KeyCombo] = [:]
    var calls = 0
    let taken: Set<KeyCombo>

    init(taken: Set<KeyCombo> = []) { self.taken = taken }

    func install(_ action: HotkeyAction, _ combo: KeyCombo?) -> OSStatus {
        calls += 1
        registered[action] = nil
        guard let combo else { return noErr }
        if taken.contains(combo) { return OSStatus(eventHotKeyExistsErr) }
        registered[action] = combo
        return noErr
    }
}

extension SelfTest {
    private static let optCmdJ = KeyCombo(keyCode: kVK_ANSI_J, modifiers: optionKey | cmdKey)
    private static let ctrlOptK = KeyCombo(keyCode: kVK_ANSI_K, modifiers: controlKey | optionKey)

    /// ⌥⌘J bound, Jump on ⌃⌥K which another app holds, Allow and Deny not set.
    static func shortcutsFixture(_ defaults: UserDefaults) -> HotkeyManager {
        HotkeyAction.allCases.forEach { defaults.removeObject(forKey: $0.defaultsKey) }
        defaults.set(ctrlOptK.stored, forKey: HotkeyAction.jumpToAttention.defaultsKey)
        let system = FakeHotKeys(taken: [ctrlOptK])
        let manager = HotkeyManager(defaults: defaults, install: system.install)
        manager.start()
        return manager
    }

    private static func scratchDefaults(_ name: String) -> (UserDefaults, String) {
        let suite = "local.vibejump.selftest.hotkey.\(name).\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    static func checkHotkeys(_ engine: Engine) async {
        checkKeyCombos()
        checkHotkeyBindings()
        checkHotkeyRules()
        checkHotkeyManager()
        checkHotkeyRoutes()
        await checkHotkeyContext(engine)
        await checkShortcutsPane()
    }

    private static func checkKeyCombos() {
        check("⌥⌘J reads as ⌥⌘J", optCmdJ.label == "⌥⌘J", optCmdJ.label)
        let all = KeyCombo(keyCode: kVK_Space, modifiers: cmdKey | shiftKey | optionKey | controlKey)
        check("modifiers read in menu order ⌃⌥⇧⌘ and Space has a name", all.label == "⌃⌥⇧⌘Space", all.label)
        let named = [KeyCombo(keyCode: kVK_F5, modifiers: 0), KeyCombo(keyCode: kVK_UpArrow, modifiers: controlKey),
                     KeyCombo(keyCode: kVK_Return, modifiers: cmdKey), KeyCombo(keyCode: kVK_F20, modifiers: shiftKey)].map(\.label)
        check("F-keys, arrows and Return have names", named == ["F5", "⌃↑", "⌘Return", "⇧F20"], "\(named)")

        let combos = [optCmdJ, ctrlOptK, all, KeyCombo(keyCode: kVK_F13, modifiers: 0), KeyCombo(keyCode: kVK_ANSI_Grave, modifiers: cmdKey)]
        check("a combo round-trips through its stored string", combos.allSatisfy { KeyCombo(stored: $0.stored) == $0 }, "\(combos.map(\.stored))")
        check("a malformed stored combo reads as nothing", ["", "none", "38", "a:b", "200:0", "38:256:1"].allSatisfy { KeyCombo(stored: $0) == nil })

        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .option, .function, .capsLock], timestamp: 0,
                                     windowNumber: 0, context: nil, characters: "j", charactersIgnoringModifiers: "j", isARepeat: false,
                                     keyCode: UInt16(kVK_ANSI_J))
        let typed = event.map(KeyCombo.init(event:))
        check("a key down with ⌥⌘ becomes ⌥⌘J, with Fn and Caps Lock dropped", typed == optCmdJ && typed?.label == "⌥⌘J", typed?.label ?? "no event")

        func key(_ code: Int, _ mods: Int = 0) -> RecorderKey { RecorderKey(KeyCombo(keyCode: code, modifiers: mods)) }
        check("while recording, Esc cancels and Delete or ⌦ clears",
              key(kVK_Escape) == .cancel && key(kVK_Delete) == .clear && key(kVK_ForwardDelete) == .clear)
        check("while recording, Esc or Delete with a modifier is a combo",
              key(kVK_Escape, optionKey | cmdKey) == .record(KeyCombo(keyCode: kVK_Escape, modifiers: optionKey | cmdKey))
                  && key(kVK_Delete, shiftKey) == .record(KeyCombo(keyCode: kVK_Delete, modifiers: shiftKey)))
    }

    private static func checkHotkeyBindings() {
        let (defaults, suite) = scratchDefaults("bindings")
        defer { defaults.removePersistentDomain(forName: suite) }
        let fresh = HotkeyBindings(defaults: defaults)
        check("by default only Open or close the panel is bound, to ⌥⌘J",
              fresh[.togglePanel] == optCmdJ && fresh[.jumpToAttention] == nil && fresh[.allow] == nil && fresh[.deny] == nil)

        var bindings = fresh
        let optCmdY = KeyCombo(keyCode: kVK_ANSI_Y, modifiers: optionKey | cmdKey)
        bindings.set(optCmdY, for: .allow, in: defaults)
        bindings.set(nil, for: .togglePanel, in: defaults)
        let reloaded = HotkeyBindings(defaults: defaults)
        check("a binding survives a reload", reloaded[.allow] == optCmdY, "\(String(describing: reloaded[.allow]))")
        check("a cleared default stays cleared after a reload", reloaded[.togglePanel] == nil && defaults.string(forKey: "hotkey.togglePanel") == "none")
        defaults.removeObject(forKey: "hotkey.togglePanel")
        check("removing the stored value restores the default", HotkeyBindings(defaults: defaults)[.togglePanel] == optCmdJ)

        let presets: [(String, String)] = [("optCmdJ", "⌥⌘J"), ("ctrlOptJ", "⌃⌥J"), ("shiftCmdJ", "⇧⌘J"), ("optSpace", "⌥Space")]
        for (preset, label) in presets {
            let (old, oldSuite) = scratchDefaults("preset")
            defer { old.removePersistentDomain(forName: oldSuite) }
            old.set(preset, forKey: "hotkeyPreset")
            let migrated = HotkeyBindings(defaults: old)
            check("the old \(preset) preset becomes Open or close the panel's \(label) and the old key is gone",
                  migrated[.togglePanel]?.label == label && old.object(forKey: "hotkeyPreset") == nil && old.string(forKey: "hotkey.togglePanel") != nil,
                  migrated[.togglePanel]?.label ?? "nil")
        }

        let (later, laterSuite) = scratchDefaults("migrated")
        defer { later.removePersistentDomain(forName: laterSuite) }
        later.set("ctrlOptJ", forKey: "hotkeyPreset")
        var rebound = HotkeyBindings(defaults: later)
        rebound.set(ctrlOptK, for: .togglePanel, in: later)
        check("after the migration a rebinding wins over the old preset", HotkeyBindings(defaults: later)[.togglePanel] == ctrlOptK)
        later.set("optSpace", forKey: "hotkeyPreset")
        check("an explicit binding wins over a leftover preset", HotkeyBindings(defaults: later)[.togglePanel] == ctrlOptK && later.object(forKey: "hotkeyPreset") == nil)
        later.removeObject(forKey: "hotkey.togglePanel")
        later.set("mystery", forKey: "hotkeyPreset")
        check("an unknown preset falls back to ⌥⌘J", HotkeyBindings(defaults: later)[.togglePanel] == optCmdJ && later.object(forKey: "hotkeyPreset") == nil)
    }

    private static func checkHotkeyRules() {
        let (defaults, suite) = scratchDefaults("rules")
        defer { defaults.removePersistentDomain(forName: suite) }
        let bindings = HotkeyBindings(defaults: defaults)
        func problem(_ code: Int, _ mods: Int, for action: HotkeyAction = .allow) -> String? {
            HotkeyRules.problem(with: KeyCombo(keyCode: code, modifiers: mods), for: action, bindings: bindings)
        }
        check("a key with no modifier is refused", problem(kVK_ANSI_J, 0) != nil)
        check("⇧ alone is not enough", problem(kVK_ANSI_J, shiftKey)?.contains("⇧") == true, problem(kVK_ANSI_J, shiftKey) ?? "nil")
        check("each of ⌘, ⌃ and ⌥ is enough", [cmdKey | shiftKey, controlKey, optionKey].allSatisfy { problem(kVK_ANSI_K, $0) == nil })
        check("F1 to F20 work with no modifier",
              [kVK_F1, kVK_F5, kVK_F12, kVK_F13, kVK_F20].allSatisfy { problem($0, 0) == nil && problem($0, shiftKey) == nil })
        let duplicate = problem(kVK_ANSI_J, optionKey | cmdKey)
        check("a combo bound to another action is refused and names it", duplicate?.contains("Open or close the panel") == true, duplicate ?? "nil")
        check("an action may keep its own combo", problem(kVK_ANSI_J, optionKey | cmdKey, for: .togglePanel) == nil)

        let system: [(String, Int, Int)] = [
            ("⌘Space", kVK_Space, cmdKey), ("⌃Space", kVK_Space, controlKey), ("⌘Tab", kVK_Tab, cmdKey), ("⌘`", kVK_ANSI_Grave, cmdKey),
            ("⌘Q", kVK_ANSI_Q, cmdKey), ("⌘W", kVK_ANSI_W, cmdKey), ("⌘H", kVK_ANSI_H, cmdKey), ("⌘M", kVK_ANSI_M, cmdKey),
            ("⌥⌘Esc", kVK_Escape, optionKey | cmdKey), ("⇧⌘3", kVK_ANSI_3, shiftKey | cmdKey), ("⇧⌘4", kVK_ANSI_4, shiftKey | cmdKey),
            ("⇧⌘5", kVK_ANSI_5, shiftKey | cmdKey), ("⌃↑", kVK_UpArrow, controlKey), ("⌃↓", kVK_DownArrow, controlKey),
            ("⌃←", kVK_LeftArrow, controlKey), ("⌃→", kVK_RightArrow, controlKey), ("⌘C", kVK_ANSI_C, cmdKey), ("⌘V", kVK_ANSI_V, cmdKey),
            ("⌘X", kVK_ANSI_X, cmdKey), ("⌘Z", kVK_ANSI_Z, cmdKey), ("⌘A", kVK_ANSI_A, cmdKey),
        ]
        let allowed = system.filter { problem($0.1, $0.2)?.contains("macOS") != true }.map(\.0)
        check("every common system shortcut is refused", allowed.isEmpty, "allowed \(allowed)")
        check("a near miss of a system shortcut is allowed", problem(kVK_ANSI_6, shiftKey | cmdKey) == nil && problem(kVK_Space, optionKey) == nil)
    }

    private static func checkHotkeyManager() {
        let (defaults, suite) = scratchDefaults("manager")
        defer { defaults.removePersistentDomain(forName: suite) }
        let system = FakeHotKeys(taken: [ctrlOptK])
        let manager = HotkeyManager(defaults: defaults, install: system.install)
        let optCmdY = KeyCombo(keyCode: kVK_ANSI_Y, modifiers: optionKey | cmdKey)
        manager.bind(optCmdY, to: .allow)
        check("a manager that never starts registers nothing, as in a test build", system.calls == 0 && system.registered.isEmpty)
        manager.start()
        check("starting registers every bound action", system.registered == [.togglePanel: optCmdJ, .allow: optCmdY], "\(system.registered)")

        check("a refused combo returns its reason and keeps the old binding",
              manager.bind(KeyCombo(keyCode: kVK_ANSI_Q, modifiers: cmdKey), to: .deny) != nil && manager.combo(for: .deny) == nil && system.registered[.deny] == nil)
        manager.bind(ctrlOptK, to: .jumpToAttention)
        check("a combo another app holds shows that under its row", manager.message(for: .jumpToAttention) == "Another app already uses ⌃⌥K.",
              manager.message(for: .jumpToAttention) ?? "nil")
        manager.bind(nil, to: .jumpToAttention)
        check("clearing it unregisters it and drops the error", system.registered[.jumpToAttention] == nil && manager.message(for: .jumpToAttention) == nil)

        manager.startRecording(.togglePanel, in: nil)
        check("recording turns every hotkey off, so the press cannot fire one", system.registered.isEmpty, "\(system.registered)")
        manager.recorded(.record(KeyCombo(keyCode: kVK_ANSI_W, modifiers: cmdKey)))
        check("an invalid press shows its reason and keeps recording",
              manager.recording == .togglePanel && manager.message(for: .togglePanel)?.contains("⌘W") == true && manager.combo(for: .togglePanel) == optCmdJ)
        let optCmdU = KeyCombo(keyCode: kVK_ANSI_U, modifiers: optionKey | cmdKey)
        manager.recorded(.record(optCmdU))
        check("a valid press binds it, ends recording and turns the hotkeys back on",
              manager.recording == nil && system.registered == [.togglePanel: optCmdU, .allow: optCmdY] && manager.message(for: .togglePanel) == nil,
              "\(system.registered)")
        check("the new binding is saved", HotkeyBindings(defaults: defaults)[.togglePanel] == optCmdU)

        manager.startRecording(.allow, in: nil)
        manager.recorded(.cancel)
        check("Esc cancels and keeps the binding", manager.recording == nil && system.registered[.allow] == optCmdY)
        manager.startRecording(.allow, in: nil)
        manager.recorded(.clear)
        check("Delete unbinds and the unbound value is saved",
              manager.recording == nil && system.registered[.allow] == nil && HotkeyBindings(defaults: defaults)[.allow] == nil
                  && defaults.string(forKey: "hotkey.allow") == "none")
    }

    private static func checkHotkeyRoutes() {
        let base = Date()
        func key(_ id: String) -> SessionKey { SessionKey(host: SessionKey.local, sessionId: id) }
        func ask(_ id: String, permission: Bool = true, _ seconds: Double) -> HotkeyContext.Ask {
            HotkeyContext.Ask(key: key(id), card: "card-\(id)", isPermission: permission, at: base.addingTimeInterval(seconds))
        }
        func done(_ id: String, _ seconds: Double) -> HotkeyContext.Done { HotkeyContext.Done(card: "card-\(id)", at: base.addingTimeInterval(seconds)) }
        func context(shown: Bool = false, selected: HotkeyContext.Selected = .nothing, asks: [HotkeyContext.Ask] = [], done: [HotkeyContext.Done] = []) -> HotkeyContext {
            HotkeyContext(shown: shown, selected: selected, asks: asks, done: done)
        }

        check("the open-panel hotkey toggles whether or not the panel shows",
              HotkeyRoute.decide(.togglePanel, context()) == .toggle && HotkeyRoute.decide(.togglePanel, context(shown: true)) == .toggle)
        let mixed = context(asks: [ask("old", 1), ask("q", permission: false, 3)], done: [done("d", 5)])
        check("jump goes to the newest held ask, even when a card finished later", HotkeyRoute.decide(.jumpToAttention, mixed) == .jump("card-q"))
        check("with no ask, jump goes to the newest finished card",
              HotkeyRoute.decide(.jumpToAttention, context(done: [done("a", 1), done("b", 9), done("c", 4)])) == .jump("card-b"))
        check("with nothing waiting, jump opens the panel", HotkeyRoute.decide(.jumpToAttention, context()) == .openPanel)

        let pending = [ask("p1", 1), ask("p2", 2), ask("q", permission: false, 3)]
        check("Allow on a shown permission answers it", HotkeyRoute.decide(.allow, context(shown: true, selected: .permission(key("p1")), asks: pending)) == .answer(key("p1"), .allow))
        check("Deny on a shown permission answers it", HotkeyRoute.decide(.deny, context(shown: true, selected: .permission(key("p1")), asks: pending)) == .answer(key("p1"), .deny))
        let closed = [HotkeyAction.allow, .deny].map { HotkeyRoute.decide($0, context(selected: .permission(key("p1")), asks: pending)) }
        check("with the panel closed, Allow and Deny open the newest permission and answer nothing", closed == [.reveal(key("p2")), .reveal(key("p2"))], "\(closed)")
        check("a question card ignores Allow and Deny",
              [HotkeyAction.allow, .deny].allSatisfy { if case .ignore = HotkeyRoute.decide($0, context(shown: true, selected: .question, asks: pending)) { true } else { false } })
        check("a card with no pending permission ignores Allow",
              { if case .ignore = HotkeyRoute.decide(.allow, context(shown: true, asks: pending)) { true } else { false } }())
        check("with the panel closed and only a question waiting, Allow does nothing",
              { if case .ignore = HotkeyRoute.decide(.allow, context(asks: [ask("q", permission: false, 1)])) { true } else { false } }())
    }

    /// The store's view of a hotkey press: arrival order of asks, and the selected card's pending state.
    private static func checkHotkeyContext(_ engine: Engine) async {
        let fixture = await focusStore(engine)
        let store = fixture.store
        func cardId(_ key: SessionKey) -> SessionCard.ID? { store.cards.first { $0.sessionKey == key }?.id }
        let finished = HotkeyRoute.decide(.jumpToAttention, store.hotkeyContext(shown: false))
        check("with no ask, jump picks the session that finished last", finished == cardId(fixture.done).map(HotkeyOutcome.jump), "\(finished)")

        let ago = { (seconds: Double) in Date().addingTimeInterval(-seconds) }
        let permission = hook(.permissionRequest(tool("Bash", input: .object(["command": .string("ls")])), suggestions: []),
                              session: "g3", host: "dev@192.0.2.11", pane: "%1", at: ago(10))
        store.apply(permission)
        Task { _ = await store.reply(to: permission) }
        _ = await waitFor { store.held[fixture.working] != nil }
        let question = hook(.permissionRequest(tool("AskUserQuestion", input: ask("Ship it?")), suggestions: []),
                            session: "g4", host: nil, pane: nil, iterm: "w0t1p0:0F0F0F0F-1111-2222-3333-444444444444", at: ago(40))
        store.apply(question)
        Task { _ = await store.reply(to: question) }
        _ = await waitFor { store.held[fixture.local] != nil }
        defer {
            store.answer(fixture.working, .deny)
            store.apply(hook(.stop(lastAssistantMessage: "Done."), session: "g4", host: nil, pane: nil, iterm: "w0t1p0:0F0F0F0F-1111-2222-3333-444444444444"))
        }

        let jump = HotkeyRoute.decide(.jumpToAttention, store.hotkeyContext(shown: false))
        check("jump picks the ask that arrived last, not the one held last", jump == cardId(fixture.working).map(HotkeyOutcome.jump), "\(jump)")
        check("Allow with the panel closed reveals the permission", HotkeyRoute.decide(.allow, store.hotkeyContext(shown: false)) == .reveal(fixture.working))
        store.select(fixture.local)
        check("the selected question card reads as a question", store.hotkeyContext(shown: true).selected == .question)
        store.select(fixture.working)
        check("Allow with the permission card selected in the shown panel answers it",
              HotkeyRoute.decide(.allow, store.hotkeyContext(shown: true)) == .answer(fixture.working, .allow))
    }

    private static func checkShortcutsPane() async {
        let (defaults, suite) = scratchDefaults("pane")
        defer { defaults.removePersistentDomain(forName: suite) }
        SettingsPane.shortcuts.store(in: defaults)
        let settingsFile = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vj-selftest-shortcuts-\(getpid()).json")
        guard let shot = await SettingsRender.shot(defaults: defaults, settingsFile: settingsFile, hotkey: shortcutsFixture(defaults), step: .milliseconds(60)) else {
            check("the Shortcuts pane renders", false, "no bitmap")
            return
        }
        let lines = recognizedText(shot.content)
        check("the Shortcuts pane names every action", HotkeyAction.allCases.allSatisfy { action in lines.contains { $0.contains(action.title) } }, "\(lines)")
        check("the Shortcuts pane shows Not set for the two unbound actions", lines.filter { $0.contains("Not set") }.count == 2, "\(lines)")
        check("the Shortcuts pane shows the registration error under its row", lines.contains { $0.contains("Another app already uses") }, "\(lines)")
    }

    /// The text a reader sees in the bitmap.
    private static func recognizedText(_ rep: NSBitmapImageRep) -> [String] {
        guard let image = rep.cgImage else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }
}
