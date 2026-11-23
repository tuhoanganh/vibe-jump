import AppKit
import Foundation

extension SelfTest {
    static func checkAttention() async {
        checkAttentionPolicy()
        checkFirstMouse()
        await checkAttentionStore()
    }

    private static func checkAttentionPolicy() {
        let key = SessionKey(host: SessionKey.local, sessionId: "s")
        let on = AttentionPolicy()
        var askOff = on, doneOff = on, soundsOff = on, allOff = on
        askOff.openOnAsk = false
        doneOff.openOnDone = false
        soundsOff.soundOnAsk = false
        soundsOff.soundOnDone = false
        allOff.openOnAsk = false
        allOff.openOnDone = false
        func panel(_ policy: AttentionPolicy, _ event: AttentionEvent, shown: Bool, auto: Bool, asking: Bool = false) -> AttentionAction {
            policy.decide(event, shown: shown, auto: auto, asking: asking).panel
        }
        check("a held ask with the panel closed opens it on that session", panel(on, .held(key), shown: false, auto: false) == .open(select: key, timed: false))
        check("a held ask with the setting off does nothing", panel(askOff, .held(key), shown: false, auto: false) == .none)
        check("a held ask with a manually opened panel does nothing", panel(on, .held(key), shown: true, auto: false) == .none)
        check("a held ask with an auto-opened panel only selects its card", panel(on, .held(key), shown: true, auto: true) == .select(key, timed: false))
        check("the last ask going away closes an auto-opened panel", panel(on, .emptied, shown: true, auto: true) == .close)
        check("the last ask going away leaves a manually opened panel", panel(on, .emptied, shown: true, auto: false) == .none)
        check("the last ask going away with the panel closed does nothing", panel(on, .emptied, shown: false, auto: false) == .none && panel(on, .emptied, shown: false, auto: true) == .none)

        check("a finished turn with the panel closed opens it on that session, timed", panel(on, .finished(key), shown: false, auto: false) == .open(select: key, timed: true))
        check("a finished turn with the open setting off does nothing", panel(doneOff, .finished(key), shown: false, auto: false) == .none)
        check("a finished turn with an auto-opened panel selects its card, timed", panel(on, .finished(key), shown: true, auto: true) == .select(key, timed: true))
        check("a finished turn with an auto-opened panel and an ask held does nothing", panel(on, .finished(key), shown: true, auto: true, asking: true) == .none)
        check("a finished turn with a manually opened panel does nothing", panel(on, .finished(key), shown: true, auto: false) == .none)
        check("a finished turn with the panel closed opens it even while an ask is held", panel(on, .finished(key), shown: false, auto: false, asking: true) == .open(select: key, timed: true))
        check("the open settings are independent", panel(askOff, .finished(key), shown: false, auto: false) == .open(select: key, timed: true)
              && panel(doneOff, .held(key), shown: false, auto: false) == .open(select: key, timed: false))

        func sound(_ policy: AttentionPolicy, _ event: AttentionEvent) -> AttentionSound? {
            policy.decide(event, shown: false, auto: false, asking: false).sound
        }
        check("a held ask plays the ask sound", sound(on, .held(key)) == .ask)
        check("a finished turn plays the done sound", sound(on, .finished(key)) == .done)
        check("the last ask going away plays nothing", sound(on, .emptied) == nil)
        check("each sound setting off silences only its own event", sound(soundsOff, .held(key)) == nil && sound(soundsOff, .finished(key)) == nil)
        var askSoundOff = on, doneSoundOff = on
        askSoundOff.soundOnAsk = false
        doneSoundOff.soundOnDone = false
        check("turning one sound off keeps the other", sound(askSoundOff, .held(key)) == nil && sound(askSoundOff, .finished(key)) == .done
              && sound(doneSoundOff, .finished(key)) == nil && sound(doneSoundOff, .held(key)) == .ask)
        check("a sound plays with the panel setting off and does not open it",
              allOff.decide(.held(key), shown: false, auto: false, asking: false) == AttentionDecision(panel: .none, sound: .ask)
              && allOff.decide(.finished(key), shown: false, auto: false, asking: false) == AttentionDecision(panel: .none, sound: .done))

        let suite = "local.vibejump.selftest-\(getpid())"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }
        let unset = AttentionPolicy(defaults: defaults)
        check("all four settings default to on", unset.openOnAsk && unset.openOnDone && unset.soundOnAsk && unset.soundOnDone)
        let keys = [AttentionPolicy.openOnAskKey, AttentionPolicy.openOnDoneKey, AttentionPolicy.soundOnAskKey, AttentionPolicy.soundOnDoneKey]
        let fields: [KeyPath<AttentionPolicy, Bool>] = [\.openOnAsk, \.openOnDone, \.soundOnAsk, \.soundOnDone]
        var independent = true
        for (index, key) in keys.enumerated() {
            defaults.set(false, forKey: key)
            let policy = AttentionPolicy(defaults: defaults)
            independent = independent && fields.indices.allSatisfy { policy[keyPath: fields[$0]] == ($0 != index) }
            defaults.removeObject(forKey: key)
        }
        check("each setting follows its own stored value", independent)
        check("the old stored key still drives the ask open setting", AttentionPolicy.openOnAskKey == "openPanelOnPermission"
              && { defaults.set(false, forKey: "openPanelOnPermission"); return !AttentionPolicy(defaults: defaults).openOnAsk }())
    }

    private static func checkFirstMouse() {
        let controller = FirstMouseHostingController(rootView: PanelView(store: SessionStore(engine: Engine(path: "/nonexistent/engine"))))
        controller.sizingOptions = .preferredContentSize
        let window = NSWindow(contentViewController: controller)
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        controller.view.layoutSubtreeIfNeeded()
        check("the hosted panel accepts the first mouse click", controller.view.acceptsFirstMouse(for: nil))
        check("the hosting controller still reports a content size", controller.preferredContentSize.width > 0 && controller.preferredContentSize.height > 0, "\(controller.preferredContentSize)")
    }

    private static func checkAttentionStore() async {
        let dir = tempDir(), home = tempDir()
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: home) }
        let store = SessionStore(engine: Engine(path: "/nonexistent/engine"))
        var shown = false, auto = false
        var actions: [AttentionAction] = []
        var events: [AttentionEvent] = []
        store.onAttention = { event in
            events.append(event)
            let action = AttentionPolicy().decide(event, shown: shown, auto: auto, asking: !store.held.isEmpty).panel
            actions.append(action)
            switch action {
            case .open: shown = true; auto = true
            case .close: shown = false; auto = false
            case .select, .none: break
            }
        }
        guard let (server, config) = await startServer(dir: dir, log: HookEventLog(), handler: { request in
            await MainActor.run { store.apply(request) }
            return await store.reply(to: request)
        }) else { check("attention server starts", false); return }
        defer { server.stop() }
        try? HookInstaller.writeCurlConfig(config, in: home.appendingPathComponent("Library/Application Support/VibeJump"))

        func key(_ session: String) -> SessionKey { SessionKey(host: SessionKey.local, sessionId: session) }
        func ask(_ session: String) async -> HookCall {
            let call = HookCall(command: HookInstaller.permissionCommand, home: home, body: body("PermissionRequest", session: session, input: ["command": "ls"]))
            _ = await waitFor { store.held[key(session)] != nil }
            return call
        }
        func opens() -> Int { actions.filter { if case .open = $0 { true } else { false } }.count }
        func closes() -> Int { actions.filter { $0 == .close }.count }

        let first = await ask("a1")
        check("a real PermissionRequest fires one open request selecting its session", actions == [.open(select: key("a1"), timed: false)], "\(actions)")
        let second = await ask("a2")
        check("a second ask while the panel is shown fires no second open and selects its card", opens() == 1 && actions.last == .select(key("a2"), timed: false), "\(actions)")
        first.killCurl()
        _ = await waitFor { store.held[key("a1")] == nil }
        try? await Task.sleep(for: .milliseconds(200))
        check("releasing one of two asks fires no close", closes() == 0, "\(actions)")
        second.killCurl()
        _ = await waitFor { store.held.isEmpty }
        check("killing the last curl fires exactly one close", await waitFor { closes() == 1 } && opens() == 1 && !shown, "\(actions)")

        let third = await ask("a3")
        store.answer(key("a3"), .allow)
        _ = await waitFor { third.finished }
        check("answering the last ask closes the panel it opened", opens() == 2 && closes() == 2 && !shown, "\(actions)")

        let opensBefore = opens(), closesBefore = closes()
        let question = HookCall(command: HookInstaller.permissionCommand, home: home,
                                body: body("PermissionRequest", session: "a4", tool: "AskUserQuestion",
                                           input: ["questions": [["question": "Pick?", "options": [["label": "Yes"], ["label": "No"]]]]]))
        _ = await waitFor { store.held[key("a4")] != nil }
        check("a held AskUserQuestion fires one open request selecting its session", opens() == opensBefore + 1 && actions.last == .open(select: key("a4"), timed: false) && shown, "\(actions)")
        store.answer(key("a4"), choices: [.options(["No"])])
        _ = await waitFor { question.finished }
        check("answering a held question closes the panel it opened", await waitFor { closes() == closesBefore + 1 } && !shown, "\(actions)")

        func finishes(_ session: String) -> Int { events.filter { $0 == .finished(key(session)) }.count }
        func post(_ event: String, _ session: String) async {
            let call = HookCall(command: HookInstaller.command, home: home, body: body(event, session: session))
            _ = await waitFor(seconds: 5) { call.finished }
        }
        func prompt(_ session: String) async { await post("UserPromptSubmit", session) }
        func stop(_ session: String) async { await post("Stop", session) }
        let eventsBefore = events.count
        await prompt("d1")
        check("a UserPromptSubmit fires no attention event", events.count == eventsBefore, "\(events)")
        await stop("d1")
        check("a real Stop fires exactly one finished event for its session", await waitFor { finishes("d1") == 1 } && events.count == eventsBefore + 1, "\(events)")
        check("a finished event opens the panel on its card, timed", actions.last == .open(select: key("d1"), timed: true) && shown && auto, "\(actions)")
        await stop("d1")
        try? await Task.sleep(for: .milliseconds(200))
        check("a second Stop while done fires no more", finishes("d1") == 1 && events.count == eventsBefore + 1, "\(events)")
        await prompt("d1")
        await stop("d1")
        check("a prompt then a Stop again fires a second finished event", await waitFor { finishes("d1") == 2 }, "\(events)")
        check("the Stop path fires no held or emptied", !events[eventsBefore...].contains { if case .finished = $0 { false } else { true } }, "\(events)")

        let loaded = await loadedStore(Engine(path: ProcessInfo.processInfo.environment["VIBE_JUMP_ENGINE"] ?? ""))
        let request = hook(.permissionRequest(tool("Bash", input: .object(["command": .string("ls")])), suggestions: []), pane: "%3")
        loaded.apply(request)
        loaded.resetForOpen()
        loaded.select(SessionKey(request))
        check("select puts the held session's card in the selection", loaded.selection != nil && loaded.selection == loaded.cards.first { $0.sessionKey == SessionKey(request) }?.id)
    }
}
