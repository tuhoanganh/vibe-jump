import AppKit
import Foundation

extension SelfTest {
    static func checkAttention() async {
        checkAttentionPolicy()
        checkFirstMouse()
        await checkAttentionStore()
        await checkNotificationsPane()
    }

    private static func checkNotificationsPane() async {
        let suite = "local.vibejump.selftest.notifications.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        SettingsPane.notifications.store(in: defaults)
        let settingsFile = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vj-selftest-notifications-\(getpid()).json")
        guard let shot = await SettingsRender.shot(defaults: defaults, settingsFile: settingsFile, step: .milliseconds(60)) else {
            check("the Notifications pane renders", false, "no bitmap")
            return
        }
        let lines = recognizedText(shot.content)
        func count(_ text: String) -> Int { lines.filter { $0.contains(text) }.count }
        check("the Notifications pane has a row for each event", AttentionTrigger.allCases.allSatisfy { count($0.title) == 1 }, "\(lines)")
        check("each event row has an Open panel checkbox", count("Open panel") == AttentionTrigger.allCases.count, "\(lines)")
        check("the rows show the default sounds", count("Glass") == 2 && count("Hero") == 1 && count("None") == 1, "\(lines)")
        check("the close delay picker stays on the pane", count("Close the panel after the pointer leaves it") == 1, "\(lines)")
    }

    private static func checkAttentionPolicy() {
        let key = SessionKey(host: SessionKey.local, sessionId: "s")
        let situations: [(name: String, shown: Bool, auto: Bool, asking: Bool)] = [
            ("closed", false, false, false), ("closed, ask held", false, false, true), ("auto-opened", true, true, false),
            ("auto-opened, ask held", true, true, true), ("opened by hand", true, false, false), ("opened by hand, ask held", true, false, true),
        ]
        let askPanels: [AttentionAction] = [.open(select: key, timed: false), .open(select: key, timed: false), .select(key, timed: false),
                                            .select(key, timed: false), .none, .none]
        let turnEndPanels: [AttentionAction] = [.open(select: key, timed: true), .open(select: key, timed: true), .select(key, timed: true),
                                                .none, .none, .none]
        let pick = SystemSound.all.first { $0 != .glass && $0 != .hero }
        for trigger in AttentionTrigger.allCases {
            var wrong: [String] = []
            for opens in [true, false] {
                for sound in [pick, nil] {
                    var policy = AttentionPolicy()
                    policy[trigger] = AttentionReaction(opensPanel: opens, sound: sound)
                    for (index, situation) in situations.enumerated() {
                        let panel = opens ? ([.permission, .question].contains(trigger) ? askPanels : turnEndPanels)[index] : .none
                        let got = policy.decide(.raised(trigger, key), shown: situation.shown, auto: situation.auto, asking: situation.asking)
                        if got != AttentionDecision(panel: panel, sound: sound) { wrong.append("open=\(opens) sound=\(sound?.name ?? "none") \(situation.name): \(got)") }
                    }
                }
            }
            check("\(trigger.title) opens the panel and plays its sound as its row says, in every panel state", wrong.isEmpty, "\(wrong)")
        }

        var permissionOff = AttentionPolicy()
        permissionOff[.permission] = AttentionReaction(opensPanel: false, sound: nil)
        check("one row's settings leave the other rows alone",
              permissionOff.decide(.raised(.question, key), shown: false, auto: false, asking: false) == AttentionDecision(panel: .open(select: key, timed: false), sound: .glass)
              && permissionOff.decide(.raised(.finished, key), shown: false, auto: false, asking: false) == AttentionDecision(panel: .open(select: key, timed: true), sound: .hero))

        let on = AttentionPolicy()
        func panel(_ event: AttentionEvent, shown: Bool, auto: Bool) -> AttentionAction { on.decide(event, shown: shown, auto: auto, asking: false).panel }
        check("the last ask going away closes an auto-opened panel", panel(.emptied, shown: true, auto: true) == .close)
        check("the last ask going away leaves a manually opened panel", panel(.emptied, shown: true, auto: false) == .none)
        check("the last ask going away with the panel closed does nothing", panel(.emptied, shown: false, auto: false) == .none && panel(.emptied, shown: false, auto: true) == .none)
        check("the last ask going away plays nothing", on.decide(.emptied, shown: true, auto: true, asking: false).sound == nil)

        check("the sound list is the system sounds by name, sorted, with Glass and Hero",
              SystemSound.all.contains(.glass) && SystemSound.all.contains(.hero) && SystemSound.all.map(\.name) == SystemSound.all.map(\.name).sorted()
              && SystemSound.all.allSatisfy { !$0.name.contains(".") }, "\(SystemSound.all.map(\.name))")
        check("every listed sound loads", SystemSound.all.allSatisfy { NSSound(named: $0.name) != nil })

        let suite = "local.vibejump.selftest-\(getpid())"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }
        let quiet = AttentionReaction(opensPanel: false, sound: nil)
        let expectedDefaults: [AttentionTrigger: AttentionReaction] = [
            .permission: AttentionReaction(opensPanel: true, sound: .glass), .question: AttentionReaction(opensPanel: true, sound: .glass),
            .finished: AttentionReaction(opensPanel: true, sound: .hero), .failed: quiet,
        ]
        func rows(_ policy: AttentionPolicy) -> [AttentionTrigger: AttentionReaction] {
            Dictionary(uniqueKeysWithValues: AttentionTrigger.allCases.map { ($0, policy[$0]) })
        }
        check("with nothing stored, asks open with Glass, Finished opens with Hero and Failed stays quiet",
              rows(AttentionPolicy()) == expectedDefaults && rows(AttentionPolicy(defaults: defaults)) == expectedDefaults, "\(rows(AttentionPolicy(defaults: defaults)))")

        var edited = AttentionPolicy()
        edited[.failed] = AttentionReaction(opensPanel: true, sound: pick)
        edited[.permission] = quiet
        AttentionTrigger.allCases.forEach { edited.save($0, to: defaults) }
        check("a saved row reads back, None included", rows(AttentionPolicy(defaults: defaults)) == rows(edited), "\(rows(AttentionPolicy(defaults: defaults)))")
        for trigger in AttentionTrigger.allCases { defaults.set("NoSuchSound", forKey: trigger.soundKey) }
        check("an unknown stored sound falls back to the row's default sound",
              AttentionTrigger.allCases.allSatisfy { AttentionPolicy(defaults: defaults)[$0].sound == expectedDefaults[$0]?.sound })
        defaults.removePersistentDomain(forName: suite)

        let legacy = ["openPanelOnPermission", "soundOnAsk", "openPanelOnDone", "soundOnDone"]
        var migrationWrong: [String] = []
        for combination in 0..<81 {
            let stored: [Bool?] = legacy.indices.map { [nil, true, false][(combination / Int(pow(3.0, Double($0)))) % 3] }
            for (name, value) in zip(legacy, stored) { if let value { defaults.set(value, forKey: name) } }
            let (openAsk, soundAsk, openDone, soundDone) = (stored[0] ?? true, stored[1] ?? true, stored[2] ?? true, stored[3] ?? true)
            let expected: [AttentionTrigger: AttentionReaction] = [
                .permission: AttentionReaction(opensPanel: openAsk, sound: soundAsk ? .glass : nil),
                .question: AttentionReaction(opensPanel: openAsk, sound: soundAsk ? .glass : nil),
                .finished: AttentionReaction(opensPanel: openDone, sound: soundDone ? .hero : nil), .failed: quiet,
            ]
            AttentionPolicy.migrateLegacy(in: defaults)
            let once = rows(AttentionPolicy(defaults: defaults))
            let again = AttentionPolicy.migrateLegacy(in: defaults)
            if once != expected || legacy.contains(where: { defaults.object(forKey: $0) != nil }) || !again.isEmpty || rows(AttentionPolicy(defaults: defaults)) != once {
                migrationWrong.append("\(stored): \(once)")
            }
            defaults.removePersistentDomain(forName: suite)
        }
        check("every combination of the four old switches migrates once into the table and the old keys are gone", migrationWrong.isEmpty, "\(migrationWrong.prefix(3))")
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
        check("a held permission request is raised as a permission request", events == [.raised(.permission, key("a1"))], "\(events)")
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
        store.answer(key("a3"), .allowOnce)
        _ = await waitFor { third.finished }
        check("answering the last ask closes the panel it opened", opens() == 2 && closes() == 2 && !shown, "\(actions)")

        let opensBefore = opens(), closesBefore = closes()
        let question = HookCall(command: HookInstaller.permissionCommand, home: home,
                                body: body("PermissionRequest", session: "a4", tool: "AskUserQuestion",
                                           input: ["questions": [["question": "Pick?", "options": [["label": "Yes"], ["label": "No"]]]]]))
        _ = await waitFor { store.held[key("a4")] != nil }
        check("a held AskUserQuestion is raised as a question", events.last == .raised(.question, key("a4")), "\(events)")
        check("a held AskUserQuestion fires one open request selecting its session", opens() == opensBefore + 1 && actions.last == .open(select: key("a4"), timed: false) && shown, "\(actions)")
        store.answer(key("a4"), choices: [.options(["No"])])
        _ = await waitFor { question.finished }
        check("answering a held question closes the panel it opened", await waitFor { closes() == closesBefore + 1 } && !shown, "\(actions)")

        func finishes(_ session: String) -> Int { events.filter { $0 == .raised(.finished, key(session)) }.count }
        func failures(_ session: String) -> Int { events.filter { $0 == .raised(.failed, key(session)) }.count }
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
        check("the Stop path fires no held or emptied", !events[eventsBefore...].contains { $0 != .raised(.finished, key("d1")) }, "\(events)")

        let actionsBefore = actions.count
        await prompt("f1")
        await post("StopFailure", "f1")
        check("a real StopFailure fires exactly one failed event for its session", await waitFor { failures("f1") == 1 } && finishes("f1") == 0, "\(events)")
        check("a failed turn with the default row leaves the panel alone", actions.count == actionsBefore + 1 && actions.last == AttentionAction.none, "\(actions)")
        await post("StopFailure", "f1")
        try? await Task.sleep(for: .milliseconds(200))
        check("a second StopFailure while failed fires no more", failures("f1") == 1, "\(events)")
        await prompt("f1")
        await post("StopFailure", "f1")
        check("a prompt then a StopFailure again fires a second failed event", await waitFor { failures("f1") == 2 }, "\(events)")

        let loaded = await loadedStore(Engine(path: ProcessInfo.processInfo.environment["VIBE_JUMP_ENGINE"] ?? ""))
        let request = hook(.permissionRequest(tool("Bash", input: .object(["command": .string("ls")])), suggestions: []), pane: "%3")
        loaded.apply(request)
        loaded.resetForOpen()
        loaded.select(SessionKey(request))
        check("select puts the held session's card in the selection", loaded.selection != nil && loaded.selection == loaded.cards.first { $0.sessionKey == SessionKey(request) }?.id)
    }
}
