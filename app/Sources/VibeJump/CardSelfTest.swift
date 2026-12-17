import AppKit
import Foundation

extension SelfTest {
    private static let iterm = "w0t0p0:X"
    private static let itermUUID = "0F0F0F0F-1111-2222-3333-444444444444"

    static func checkCards(_ engine: Engine) async {
        checkCardStatusMapping()
        await checkCardsOnStore(engine)
        await checkBackgroundCards(engine)
        await checkPanelSnapshot(engine)
        await checkCardClicks(engine)
        await checkRichCards(engine)
        await checkReplySelection(engine)
    }

    static func loadedStore(_ engine: Engine) async -> SessionStore {
        let store = SessionStore(engine: engine)
        store.refresh()
        while let task = store.refreshTask { await task.value }
        return store
    }

    private static func card(_ status: SessionStatus) -> SessionCard? {
        let json = "{\"id\":\"h|%1\",\"host\":\"h\",\"session\":\"s\",\"pane\":\"%1\",\"status\":\"\(status.rawValue)\"}"
        guard let session = try? JSONDecoder().decode(Session.self, from: Data(json.utf8)) else { return nil }
        return SessionCard(row: .polled(session, live: nil), hostLabels: [:])
    }

    private static func checkCardStatusMapping() {
        let bash = tool("Bash")
        let question = QuestionAsk(tool: tool("AskUserQuestion", input: ask("Q?")))!
        let phases: [(SessionPhase, CardStatus, String)] = [
            (.starting, .starting, "starting"),
            (.working, .working, "working"),
            (.waitingInput, .waiting, "waiting for you"),
            (.needsPermission(PermissionAsk(tool: bash, suggestions: [])), .permission(tool: "Bash"), "needs approval · Bash"),
            (.answeringQuestion(question), .question, "asking a question"),
            (.done(lastMessage: "x"), .done, "done"),
            (.ended(reason: "other"), .ended, "ended"),
            (.thinking, .thinking, "thinking"),
            (.compacting(resume: .working), .compacting, "compacting"),
            (.failed(error: "rate_limit"), .rateLimited, "rate-limited"),
            (.failed(error: "server_error"), .error("server_error"), "error · server error"),
            (.failed(error: "unknown"), .error("unknown"), "error · unknown"),
        ]
        for (phase, status, label) in phases {
            let got = CardStatus(phase: phase)
            check("card status for \(phase.label) reads \"\(label)\"", got == status && got.label == label, "\(got) \(got.label)")
        }
        let polled: [(SessionStatus, CardStatus, String)] = [(.working, .working, "working"), (.idle, .idle, "idle"), (.unknown, .unknown, "")]
        for (raw, status, label) in polled {
            let got = card(raw)
            check("pane without a hook record shows tmux \(raw.rawValue) as \"\(label)\"", got?.status == status && got?.status.label == label, "\(String(describing: got?.status))")
        }
    }

    private static func checkCardsOnStore(_ engine: Engine) async {
        let store = await loadedStore(engine)
        let polled = remoteHost + "|%3"
        func card(_ id: String) -> SessionCard? { store.groups.flatMap(\.cards).first { $0.id == id } }

        let hookAt = Date().addingTimeInterval(-50)
        store.apply(hook(.stop(lastAssistantMessage: nil), pane: "%3", at: hookAt))
        check("polled pane card takes its status from the hook record", card(polled)?.status == .done, "\(String(describing: card(polled)?.status))")
        check("card age is the hook time when the hook is newer than tmux activity", card(polled)?.since == hookAt)
        store.apply(hook(.userPromptSubmit(prompt: "p"), session: "old", pane: "%0", at: Date().addingTimeInterval(-600)))
        let busy = card(remoteHost + "|%0")
        check("card age is the tmux activity when it is newer than the hook", busy?.since == busy?.session?.activity && busy?.status == .thinking)

        store.apply(hook(.permissionRequest(tool("Bash"), suggestions: []), pane: "%3"))
        check("a PermissionRequest hook changes the card in groups with no refresh", card(polled)?.status == .permission(tool: "Bash"), "\(String(describing: card(polled)?.status))")

        store.apply(hook(.userPromptSubmit(prompt: "p"), session: "local-session", host: nil, pane: nil, iterm: iterm, cwd: "/Users/user/code/site"))
        store.apply(hook(.userPromptSubmit(prompt: "p"), session: "abcdef123456", host: nil, pane: nil, iterm: "w0t1p0:Y", cwd: ""))
        let labels = store.groups.map(\.label)
        let localGroup = store.groups.last
        check("local hook-only sessions get a This Machine group after the Remote Machine groups", labels == ["192.0.2.10", "192.0.2.11", "192.0.2.12", "This Machine"], "\(labels)")
        check("local card is named by its project and has no session", localGroup?.cards.contains { $0.name == "site" && $0.session == nil && $0.status == .thinking } == true)
        check("local card without a folder is named by the session id prefix", localGroup?.cards.contains { $0.name == "abcdef12" } == true)

        store.apply(hook(.userPromptSubmit(prompt: "p"), session: "r1", pane: "%9", cwd: "/home/user/api"))
        let remote = store.groups.first { $0.key == remoteHost }?.cards.first { $0.session == nil }
        check("remote hook-only session joins its Remote Machine group", remote?.name == "api" && remote?.hostLabel == "192.0.2.10", "\(String(describing: remote))")

        store.apply(hook(.userPromptSubmit(prompt: "p"), session: "valid", host: nil, pane: nil, iterm: "w0t1p0:\(itermUUID)", cwd: "/Users/user/code/valid"))
        store.apply(hook(.userPromptSubmit(prompt: "p"), session: "bare", host: nil, pane: nil, iterm: nil, cwd: "/Users/user/code/bare"))
        store.apply(hook(.userPromptSubmit(prompt: "p"), session: "far", host: remoteHost, pane: nil, iterm: "w0t1p0:\(itermUUID)", cwd: "/home/user/far"))
        func target(_ name: String) -> CardTarget? { store.groups.flatMap(\.cards).first { $0.name == name }?.target }
        check("local hook-only card with an iTerm UUID targets that UUID", target("valid") == .iterm(itermUUID), "\(String(describing: target("valid")))")
        check("local card with a malformed iTerm value has no target", target("site") == CardTarget.none && target("abcdef12") == CardTarget.none, "\(String(describing: target("site")))")
        check("local card with no place has no target", target("bare") == CardTarget.none, "\(String(describing: target("bare")))")
        check("remote hook-only card has no target even with an iTerm value", target("far") == CardTarget.none && target("api") == CardTarget.none)
        check("polled card targets its pane", { if case .pane(let session)? = target("infra-2") { session.pane == "%3" } else { false } }())

        store.query = "api"
        check("filter finds a hook-only card by its folder", store.filtered.map(\.name) == ["api"] && store.selection == remote?.id, "\(store.filtered.map(\.name))")

        let log = NSTemporaryDirectory() + "vj-selftest-attach-\(getpid()).log"
        try? FileManager.default.removeItem(atPath: log)
        setenv("FAKE_ENGINE_LOG", log, 1)
        defer { unsetenv("FAKE_ENGINE_LOG"); try? FileManager.default.removeItem(atPath: log) }
        func logged() -> String { (try? String(contentsOfFile: log, encoding: .utf8)) ?? "" }
        store.attachSelected()
        store.requestKillSelected()
        try? await Task.sleep(for: .milliseconds(400))
        check("attach and end on a hook-only card run no engine command", logged().isEmpty && store.pendingKill == nil, logged())

        store.query = "site"
        store.attachSelected()
        store.requestKillSelected()
        try? await Task.sleep(for: .milliseconds(400))
        check("attach and end on a local card with a malformed iTerm id run no engine command", logged().isEmpty && store.pendingKill == nil, logged())

        store.query = "valid"
        store.requestKillSelected()
        store.attachSelected()
        try? await Task.sleep(for: .milliseconds(400))
        check("Enter on a local card focuses its iTerm2 tab and End runs nothing", logged().hasSuffix(" --focus-iterm \(itermUUID)\n") && logged().split(separator: "\n").count == 1 && store.pendingKill == nil && store.banner == nil, logged())

        setenv("FAKE_MODE", "focusfail", 1)
        defer { unsetenv("FAKE_MODE") }
        store.attachSelected()
        try? await Task.sleep(for: .milliseconds(400))
        check("a failed iTerm2 focus shows a banner naming the card", store.banner?.hasPrefix("Couldn't open valid.") == true && store.banner?.contains("iTerm2 tab not found") == true, "\(String(describing: store.banner))")
        unsetenv("FAKE_MODE")

        store.query = "infra"
        store.attachSelected()
        try? await Task.sleep(for: .milliseconds(400))
        check("attach on a polled card runs the engine", logged().contains("--attach \(remoteHost) claude-infra-2 %3"), logged())
    }

    private static func checkBackgroundCards(_ engine: Engine) async {
        let bg = "0badf00d-aaaa-bbbb-cccc-000000000001", viaIterm = "w0t1p0:\(itermUUID)"
        func hooked(_ store: SessionStore) {
            store.apply(hook(.userPromptSubmit(prompt: "p"), session: bg, host: nil, pane: nil, iterm: nil, cwd: "/work/bg-one"))
            store.apply(hook(.userPromptSubmit(prompt: "p"), session: "bgbadid-0000", host: nil, pane: nil, iterm: viaIterm, cwd: "/work/bg-two"))
            store.apply(hook(.userPromptSubmit(prompt: "p"), session: "bgbadid-0002", host: nil, pane: nil, iterm: nil, cwd: "/work/bg-three"))
            store.apply(hook(.userPromptSubmit(prompt: "p"), session: "interactive-0001", host: nil, pane: nil, iterm: viaIterm, cwd: "/work/inter"))
            store.apply(hook(.userPromptSubmit(prompt: "p"), session: "unlisted", host: nil, pane: nil, iterm: nil, cwd: "/work/unlisted"))
        }
        func failed(_ store: SessionStore) -> Bool { if case .failed = store.state { true } else { false } }
        func local(_ store: SessionStore, _ cwd: String) -> SessionCard? { store.cards.first { $0.cwd == cwd } }

        let store = await loadedStore(engine)
        hooked(store)
        check("a local card listed as background targets its short id and listed name, and is not titled by the listed name",
              local(store, "/work/bg-one")?.target == .background(id: "0badf00d", name: "nightly-sweep") && local(store, "/work/bg-one")?.title(.host) == "bg-one · 0badf00d", "\(store.cards.map(\.name))")
        check("a background entry with a malformed id falls back to the iTerm rule",
              local(store, "/work/bg-two")?.target == .iterm(itermUUID), "\(String(describing: local(store, "/work/bg-two")?.target))")
        check("a background entry with an upper-case id and no iTerm place has no target",
              local(store, "/work/bg-three")?.target == CardTarget.none, "\(String(describing: local(store, "/work/bg-three")?.target))")
        check("a local interactive session with an iTerm id still focuses its tab",
              local(store, "/work/inter")?.target == .iterm(itermUUID), "\(String(describing: local(store, "/work/inter")?.target))")
        check("a local session missing from the agents list keeps its card",
              local(store, "/work/unlisted")?.target == CardTarget.none && store.cards.contains { $0.cwd == "/work/unlisted" })

        let log = NSTemporaryDirectory() + "vj-selftest-bg-\(getpid()).log"
        try? FileManager.default.removeItem(atPath: log)
        setenv("FAKE_ENGINE_LOG", log, 1)
        defer { unsetenv("FAKE_ENGINE_LOG"); unsetenv("FAKE_MODE"); try? FileManager.default.removeItem(atPath: log) }
        func logged() -> String { (try? String(contentsOfFile: log, encoding: .utf8)) ?? "" }
        store.query = "bg-one"
        store.attachSelected()
        try? await Task.sleep(for: .milliseconds(400))
        check("Enter on a background card runs --attach-bg with its short id and listed name", logged().hasSuffix(" --attach-bg 0badf00d nightly-sweep\n") && store.banner == nil && store.pendingAction == nil, logged())

        setenv("FAKE_MODE", "fail", 1)
        store.attachSelected()
        try? await Task.sleep(for: .milliseconds(400))
        check("a failed --attach-bg shows a banner naming the card by its title", store.banner?.hasPrefix("Couldn't open bg-one · 0badf00d.") == true, "\(String(describing: store.banner))")

        setenv("FAKE_MODE", "agentsfail", 1)
        store.refresh()
        while let task = store.refreshTask { await task.value }
        check("a failed agents lookup keeps the previous agents, loads the tmux snapshot and sets no banner",
              local(store, "/work/bg-one")?.target == .background(id: "0badf00d", name: "nightly-sweep") && store.snapshot?.sessions.count == 3 && !failed(store),
              "\(store.state) \(store.cards.map(\.name))")
        let cold = await loadedStore(engine)
        check("with agents unavailable from the start the tmux cards still load and no banner shows",
              cold.snapshot?.sessions.count == 3 && cold.banner == nil && !failed(cold))
    }

    private static func click(_ window: NSWindow, at point: NSPoint, count: Int) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count,
                                           pressure: type == .leftMouseDown ? 1 : 0)
            if let event { window.sendEvent(event) }
        }
    }

    private static func waitFor(_ limit: Duration, _ condition: () -> Bool) async -> Bool {
        let start = ContinuousClock.now
        while !condition() {
            if ContinuousClock.now - start > limit { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    private static func checkCardClicks(_ engine: Engine) async {
        let log = NSTemporaryDirectory() + "vj-selftest-click-\(getpid()).log"
        try? FileManager.default.removeItem(atPath: log)
        setenv("FAKE_ENGINE_LOG", log, 1)
        defer { unsetenv("FAKE_ENGINE_LOG"); try? FileManager.default.removeItem(atPath: log) }
        func attaches() -> Int { ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").components(separatedBy: "--attach").count - 1 }

        let store = await loadedStore(engine)
        store.resetForOpen()
        let (window, view) = PanelRender.host(store)
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        for _ in 0..<3 {
            view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(100))
        }
        let size = view.fittingSize
        window.setContentSize(size)
        view.frame = NSRect(origin: .zero, size: size)
        view.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))

        let first = store.filtered[0].id, target = store.filtered[1].id
        var top: CGFloat?
        for candidate in stride(from: CGFloat(40), to: size.height, by: 8) {
            store.selection = first
            click(window, at: NSPoint(x: 60, y: size.height - candidate), count: 1)
            if await waitFor(.milliseconds(700), { store.selection == target }) { top = candidate; break }
            try? await Task.sleep(for: .milliseconds(600))
        }
        guard let top else {
            check("synthetic mouse events reach the panel's second card", false, "no click landed on it, size \(size)")
            return
        }
        let point = NSPoint(x: 60, y: size.height - top)
        try? await Task.sleep(for: .milliseconds(700))

        store.selection = first
        let start = ContinuousClock.now
        click(window, at: point, count: 1)
        let selected = await waitFor(.milliseconds(150)) { store.selection == target }
        let elapsed = ContinuousClock.now - start
        check("a single click selects the card within 150 ms", selected, "selection \(String(describing: store.selection)) after \(elapsed)")
        try? await Task.sleep(for: .milliseconds(700))
        check("a single click does not open the card", attaches() == 0, "\(attaches()) attaches")

        click(window, at: point, count: 1)
        try? await Task.sleep(for: .milliseconds(50))
        click(window, at: point, count: 2)
        let opened = await waitFor(.milliseconds(1_500)) { attaches() >= 1 }
        try? await Task.sleep(for: .milliseconds(700))
        check("a double click opens the card once", opened && attaches() == 1, "\(attaches()) attaches")
    }

    private final class Lines { var all: [String] = [] }

    private static func checkPanelSnapshot(_ engine: Engine) async {
        let store = await loadedStore(engine)
        let path = NSTemporaryDirectory() + "vj-selftest-panel-\(getpid()).png"
        try? FileManager.default.removeItem(atPath: path)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let lines = Lines()
        let snapshotter = PanelSnapshotter(store: store, path: path) { lines.all.append($0) }
        try? await Task.sleep(for: .milliseconds(100))
        let start = Date()
        store.apply(hook(.permissionRequest(tool("Bash"), suggestions: []), pane: "%3"))
        var seen: String?
        while seen == nil, Date().timeIntervalSince(start) < 3 {
            seen = lines.all.first { $0.contains("infra-2 needs approval · Bash") }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let elapsed = Date().timeIntervalSince(start)
        let png = NSBitmapImageRep(data: (try? Data(contentsOf: URL(fileURLWithPath: path))) ?? Data())
        check("panel snapshot writes the PNG and a summary line with the new status within 1 s", seen != nil && elapsed < 1 && (png?.pixelsWide ?? 0) >= Int(PanelView.width),
              "elapsed \(elapsed) lines \(lines.all) width \(png?.pixelsWide ?? 0)")
        check("panel snapshot summary lists one entry per card", seen?.hasPrefix("panel snapshot: 192.0.2.10 my-project working; 192.0.2.10 infra-2 needs approval · Bash; 192.0.2.11 a-very-long") == true, seen ?? "")
        try? await Task.sleep(for: .milliseconds(500))
        let settled = lines.all.count
        try? await Task.sleep(for: .milliseconds(1_500))
        check("panel snapshot stays quiet when nothing changes", lines.all.count - settled <= 1, "extra lines \(lines.all.count - settled)")
        _ = snapshotter
    }

    private typealias QuestionSpec = (text: String, header: String, multi: Bool, options: [(label: String, description: String)])

    private static func renderQuestion(_ specs: [QuestionSpec], hooked: (@MainActor (SessionStore) -> Void) async -> SessionStore) async -> SessionStore {
        let items: [JSONValue] = specs.map { spec in
            .object(["question": .string(spec.text), "header": .string(spec.header), "multiSelect": .bool(spec.multi),
                     "options": .array(spec.options.map { .object(["label": .string($0.label), "description": .string($0.description)]) })])
        }
        let request = hook(.permissionRequest(tool("AskUserQuestion", input: .object(["questions": .array(items)])), suggestions: []), pane: "%0", at: Date().addingTimeInterval(-15))
        let store = await hooked { store in
            store.apply(request)
            store.apply(hook(.userPromptSubmit(prompt: "p"), session: "r1", pane: "%9", cwd: "/home/user/api-gateway", at: Date().addingTimeInterval(-90)))
        }
        Task { _ = await store.reply(to: request) }
        _ = await SelfTest.waitFor { !store.held.isEmpty }
        return store
    }

    static func renderCards(prefix: String, engine: Engine) async {
        func hooked(_ apply: (SessionStore) -> Void) async -> SessionStore {
            let store = await loadedStore(engine)
            apply(store)
            store.resetForOpen()
            return store
        }
        func ago(_ seconds: Double) -> Date { Date().addingTimeInterval(-seconds) }
        let first = await hooked { store in
            store.apply(hook(.permissionRequest(tool("Bash"), suggestions: []), pane: "%0", at: ago(20)))
            store.apply(hook(.userPromptSubmit(prompt: "p"), session: "r1", pane: "%9", cwd: "/home/user/api-gateway", at: ago(90)))
        }
        let second = await hooked { store in
            store.apply(hook(.userPromptSubmit(prompt: "p"), session: "s0", pane: "%0", at: ago(400)))
            store.apply(hook(.notification(message: "m", type: "idle_prompt"), session: "s0", pane: "%0", at: ago(300)))
            store.apply(hook(.stop(lastAssistantMessage: "**Done.** Added the retry to `fetchAll` and updated the tests.\n\n- all 14 tests pass\n- no lint warnings\n\nNext I can wire it into the sync job if you want."), session: "s1", pane: "%3", at: ago(3_700)))
            store.apply(hook(.sessionStart(source: "startup"), session: "s3", host: "dev@192.0.2.11", pane: "%1", at: ago(5)))
            store.apply(hook(.permissionRequest(tool("AskUserQuestion", input: ask("Which?")), suggestions: []), session: "q", host: nil, pane: nil, iterm: iterm, cwd: "/Users/user/code/site", at: ago(40)))
            store.apply(hook(.sessionEnd(reason: "other"), session: "abcdef123456", host: nil, pane: nil, iterm: "w0t1p0:Y", cwd: "", at: ago(2_000)))
        }
        let third = await hooked { store in
            store.apply(hook(.userPromptSubmit(prompt: "p"), session: "s0", pane: "%0", at: ago(30)))
            store.apply(hook(.preCompact(trigger: "auto"), session: "s0", pane: "%0", at: ago(25)))
            store.apply(hook(.userPromptSubmit(prompt: "p"), session: "s1", pane: "%3", at: ago(12)))
            store.apply(hook(.stopFailure(error: "rate_limit"), session: "s1", pane: "%3", at: ago(8)))
            store.apply(hook(.userPromptSubmit(prompt: "p"), session: "r1", pane: "%9", cwd: "/home/user/api-gateway", at: ago(70)))
            store.apply(hook(.stopFailure(error: "server_error"), session: "r1", pane: "%9", cwd: "/home/user/api-gateway", at: ago(60)))
            store.apply(hook(.userPromptSubmit(prompt: "p"), session: "t1", host: "dev@192.0.2.11", pane: "%1", at: ago(5)))
        }
        let asking = await hooked { store in
            let bash = hook(.permissionRequest(tool("Bash", input: .object(["command": .string("rm -rf build &&\n  swift build -c release")])), suggestions: []), pane: "%0", at: ago(20))
            store.apply(bash)
            Task { _ = await store.reply(to: bash) }
            store.apply(hook(.userPromptSubmit(prompt: "p"), session: "r1", pane: "%9", cwd: "/home/user/api-gateway", at: ago(90)))
        }
        _ = await SelfTest.waitFor { !asking.held.isEmpty }
        let color = await renderQuestion([("Which color should the button be?", "Color", false, [
            ("Red", "Choose red."), ("Blue", "Choose blue."), ("Green", "Green"),
            ("Something else entirely", "Pick this when none of the colors fit, and say which palette to use instead of these three.")])], hooked: hooked)
        let checks = await renderQuestion([("Which checks should run before the release?", "Checks", true, [("Lint", "Run the linter."), ("Unit tests", "Run unit tests."), ("Type check", "Run the type checker."), ("Integration", "Run integration tests.")])], hooked: hooked)
        let both = await renderQuestion([
            ("Which environment should this go to?", "Environment", false, [("Staging", "Safe to test."), ("Production", "Live users."), ("Preview", "A throwaway copy per branch.")]),
            ("When should the deploy start?", "Timing", false, [("Now", "Start at once."), ("Tonight", "After hours.")]),
        ], hooked: hooked)
        let questions: [(String, SessionStore, QuestionDraft?)] = [
            ("question-single", color, nil),
            ("question-multi", checks, QuestionDraft(multi: [true], picks: [["Lint", "Type check"]])),
            ("question-two-1", both, QuestionDraft(multi: [false, false], picks: [["Staging"], []], page: 0)),
            ("question-two-2", both, QuestionDraft(multi: [false, false], picks: [["Staging"], []], page: 1)),
            ("question-typed", both, QuestionDraft(multi: [false, false], picks: [["Staging"], []], text: ["", "  After the freeze lifts"], page: 1)),
        ]
        defer {
            asking.held.keys.forEach { finishTool(asking, $0) }
            for (_, store, _) in questions {
                for (key, held) in store.held { if case .question(let ask) = held.prompt { store.answer(key, choices: ask.questions.map { .options([$0.options[0].label]) }) } }
            }
        }
        for (name, store, seed) in questions {
            for dark in [false, true] {
                guard let (data, size) = await PanelRender.png(of: store, dark: dark, seed: seed) else { continue }
                let file = "\(prefix)-\(name)\(dark ? "-dark" : "").png"
                try? data.write(to: URL(fileURLWithPath: file))
                print("wrote \(file) \(Int(size.width))x\(Int(size.height)) statuses: \(store.filtered.map { $0.status.label }.joined(separator: ", "))")
            }
        }
        let rich = await richStore(engine)
        defer { finishTool(rich.store, rich.heldKey) }
        let collapsed = await richStore(engine, expanded: false)
        defer { finishTool(collapsed.store, collapsed.heldKey) }
        for (name, store, dark) in [("cards-rich", rich.store, false), ("cards-rich-dark", rich.store, true), ("cards-rich-collapsed", collapsed.store, false), ("cards-rich-collapsed-dark", collapsed.store, true), ("cards-held", asking, false), ("cards-held-dark", asking, true), ("cards-1", first, false), ("cards-1-dark", first, true), ("cards-2", second, false), ("cards-2-dark", second, true), ("cards-3", third, false), ("cards-3-dark", third, true)] {
            guard let (data, size) = await PanelRender.png(of: store, dark: dark) else { continue }
            let file = "\(prefix)-\(name).png"
            try? data.write(to: URL(fileURLWithPath: file))
            let statuses = store.filtered.map { $0.status.label.isEmpty ? "unknown" : $0.status.label }
            print("wrote \(file) \(Int(size.width))x\(Int(size.height)) statuses: \(statuses.joined(separator: ", "))")
        }
    }
}
