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
        let on = AttentionPolicy(enabled: true), off = AttentionPolicy(enabled: false)
        check("a held ask with the panel closed opens it on that session", on.decide(.held(key), shown: false, auto: false) == .open(select: key))
        check("a held ask with the setting off does nothing", off.decide(.held(key), shown: false, auto: false) == .none)
        check("a held ask with a manually opened panel does nothing", on.decide(.held(key), shown: true, auto: false) == .none)
        check("a held ask with an auto-opened panel only selects its card", on.decide(.held(key), shown: true, auto: true) == .select(key))
        check("the last ask going away closes an auto-opened panel", on.decide(.emptied, shown: true, auto: true) == .close)
        check("the last ask going away leaves a manually opened panel", on.decide(.emptied, shown: true, auto: false) == .none)
        check("the last ask going away with the panel closed does nothing", on.decide(.emptied, shown: false, auto: false) == .none && on.decide(.emptied, shown: false, auto: true) == .none)

        let suite = "local.vibejump.selftest-\(getpid())"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }
        check("the setting defaults to on and follows the stored value", AttentionPolicy(defaults: defaults).enabled
              && { defaults.set(false, forKey: AttentionPolicy.defaultsKey); return !AttentionPolicy(defaults: defaults).enabled }())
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
        store.onAttention = { event in
            let action = AttentionPolicy(enabled: true).decide(event, shown: shown, auto: auto)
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
        check("a real PermissionRequest fires one open request selecting its session", actions == [.open(select: key("a1"))], "\(actions)")
        let second = await ask("a2")
        check("a second ask while the panel is shown fires no second open and selects its card", opens() == 1 && actions.last == .select(key("a2")), "\(actions)")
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
        check("a held AskUserQuestion fires one open request selecting its session", opens() == opensBefore + 1 && actions.last == .open(select: key("a4")) && shown, "\(actions)")
        store.answer(key("a4"), choices: [.options(["No"])])
        _ = await waitFor { question.finished }
        check("answering a held question closes the panel it opened", await waitFor { closes() == closesBefore + 1 } && !shown, "\(actions)")

        let loaded = await loadedStore(Engine(path: ProcessInfo.processInfo.environment["VIBE_JUMP_ENGINE"] ?? ""))
        let request = hook(.permissionRequest(tool("Bash", input: .object(["command": .string("ls")])), suggestions: []), pane: "%3")
        loaded.apply(request)
        loaded.resetForOpen()
        loaded.select(SessionKey(request))
        check("select puts the held session's card in the selection", loaded.selection != nil && loaded.selection == loaded.cards.first { $0.sessionKey == SessionKey(request) }?.id)
    }
}
