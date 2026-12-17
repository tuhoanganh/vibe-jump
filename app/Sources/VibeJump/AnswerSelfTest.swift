import AppKit
import Foundation
import SwiftUI

extension SelfTest {
    static func checkAnswers(_ engine: Engine) async {
        checkHookDecisions()
        checkAnswerPrompt()
        await checkPaneReplyIsImmediate(engine)
        await checkPaneAskClears()
        await checkPaneAnswers()
        await checkPaneQuestionAnswers()
        await checkAnswerStdinWithNoReader()
        await checkHeldAlwaysAllow()
        await checkAnswerRow(engine)
    }

    /// Ends an ask the way Claude does once the tool ran. A Remote Machine pane ask has no hook to answer, so a test that only needs it gone uses this.
    static func finishTool(_ store: SessionStore, _ key: SessionKey) {
        guard let ask = store.held[key] else { return }
        store.apply(hook(.postToolUse(ask.tool, response: .object([:])), session: key.sessionId, host: key.host == SessionKey.local ? nil : key.host, pane: nil))
    }

    private static let bashInput: JSONValue = .object(["command": .string(#"python3 -c "print(4201)""#), "description": .string("Print the number 4201 with Python")])
    private static let suggestionsJSON = #"[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"python3 *"}],"behavior":"allow","destination":"localSettings"}]"#

    private static func suggestions() -> [JSONValue] {
        if case .array(let items)? = try? JSONDecoder().decode(JSONValue.self, from: Data(suggestionsJSON.utf8)) { return items }
        return []
    }

    private static func decision(_ reply: HookReply?) -> NSDictionary? {
        guard case .json(let data)? = reply, let root = try? JSONSerialization.jsonObject(with: data) as? NSDictionary,
              let output = root["hookSpecificOutput"] as? NSDictionary, output["hookEventName"] as? String == "PermissionRequest" else { return nil }
        return output["decision"] as? NSDictionary
    }

    private static func checkHookDecisions() {
        let rules = try? JSONSerialization.jsonObject(with: Data(suggestionsJSON.utf8)) as? NSArray
        let mode: NSArray = [["type": "setMode", "mode": "bypassPermissions", "destination": "session"]]
        let expected: [PermissionAnswer: NSDictionary] = [
            .deny: ["behavior": "deny", "message": "Denied in VibeJump."],
            .allowOnce: ["behavior": "allow"],
            .alwaysAllow: ["behavior": "allow", "updatedPermissions": rules ?? []],
            .bypass: ["behavior": "allow", "updatedPermissions": mode],
        ]
        for answer in PermissionAnswer.allCases {
            let got = decision(answer.hookReply(suggestions: suggestions()))
            check("\(answer.label(on: .hook)) prints its hook decision", got == expected[answer], "\(String(describing: got))")
        }
        check("Always Allow echoes Claude's suggested rule unchanged", (decision(PermissionAnswer.alwaysAllow.hookReply(suggestions: suggestions()))?["updatedPermissions"] as? NSArray) == rules && rules?.count == 1)
        check("Always Allow has no hook decision when Claude suggested no rule", PermissionAnswer.alwaysAllow.hookReply(suggestions: []) == nil)
        check("the answers read Deny, Allow Once, Always Allow, Bypass in that order on a held hook",
              PermissionAnswer.allCases.map { $0.label(on: .hook) } == ["Deny", "Allow Once", "Always Allow", "Bypass"])
        check("on a Remote Machine pane the fourth answer reads Auto Mode, because the dialog there has no bypass option",
              PermissionAnswer.allCases.map { $0.label(on: .pane) } == ["Deny", "Allow Once", "Always Allow", "Auto Mode"])
        check("Deny moves a held hook's card to thinking and a pane's card to waiting, where Claude stops after No",
              PermissionAnswer.deny.outcome(on: .hook) == .denied && PermissionAnswer.deny.outcome(on: .pane) == .dismissed
                  && [PermissionAnswer.allowOnce, .alwaysAllow, .bypass].allSatisfy { $0.outcome(on: .pane) == .allowed && $0.outcome(on: .hook) == .allowed })
    }

    private static func checkAnswerPrompt() {
        let body = #"{"session_id":"s","cwd":"/w","transcript_path":"/t","hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"python3 -c \"print(4201)\"","description":"Print the number 4201 with Python"},"permission_suggestions":\#(suggestionsJSON)}"#
        guard case .permissionRequest(let bash, let parsed)? = try? HookEvent.decode(from: Data(body.utf8)).kind else { check("a PermissionRequest with suggestions decodes", false); return }
        let prompt = PermissionPrompt(PermissionAsk(tool: bash, suggestions: parsed))
        check("a Bash prompt shows the description as its title and the command as code",
              prompt.title == "Print the number 4201 with Python" && prompt.code == #"python3 -c "print(4201)""# && prompt.isCommand && prompt.expect == prompt.code)
        check("the decoded suggestions reach the Always Allow decision", decision(PermissionAnswer.alwaysAllow.hookReply(suggestions: prompt.suggestions))?["updatedPermissions"] as? NSArray
              == (try? JSONSerialization.jsonObject(with: Data(suggestionsJSON.utf8)) as? NSArray))
        let write = PermissionPrompt(PermissionAsk(tool: tool("Write", input: .object(["file_path": .string("/tmp/scratch/probe-note.txt"), "content": .string("hello")])), suggestions: []))
        check("a file prompt is titled with the tool and expects the file's name, which the Remote Machine dialog shows relative",
              write.title == "Write" && write.code == "/tmp/scratch/probe-note.txt" && !write.isCommand && write.expect == "probe-note.txt")
        check("Always Allow is offered on a held hook only with a suggested rule, and always on a pane",
              !write.offers(.alwaysAllow, on: .hook) && write.offers(.alwaysAllow, on: .pane) && prompt.offers(.alwaysAllow, on: .hook)
                  && [PermissionAnswer.deny, .allowOnce, .bypass].allSatisfy { write.offers($0, on: .hook) && write.offers($0, on: .pane) })
    }

    @MainActor private final class ReplyBox {
        var reply: HookReply?
    }

    private static func checkPaneReplyIsImmediate(_ engine: Engine) async {
        let store = await loadedStore(engine)
        var events: [AttentionEvent] = []
        store.onAttention = { events.append($0) }
        let request = hook(.permissionRequest(tool("Bash", input: bashInput), suggestions: []), session: "remote-ask", pane: "%3")
        store.apply(request)
        let box = ReplyBox()
        let reply = Task { @MainActor in box.reply = await store.reply(to: request) }
        let kept = await waitFor(seconds: 1) { store.held[SessionKey(request)] != nil }
        let returned = await waitFor(seconds: 0.5) { box.reply != nil }
        let empty = if case .empty? = box.reply { true } else { false }
        check("a Remote Machine pane PermissionRequest stays on the card and its hook gets no decision at once", kept && returned && empty, "kept \(kept) returned \(returned)")
        let card = store.cards.first { $0.sessionKey == SessionKey(request) }
        check("the pane ask is raised like a held one and its card answers through the pane",
              events == [.raised(.permission, SessionKey(request))] && card?.ask?.route == .pane && card?.heldPrompt?.isPermission == true, "\(events)")
        store.apply(hook(.postToolUse(tool("Bash", input: bashInput), response: .object([:])), session: "remote-ask", pane: "%3"))
        await reply.value
    }

    private static func checkPaneAskClears() async {
        let store = SessionStore(engine: Engine(path: "/nonexistent/engine"))
        var events: [AttentionEvent] = []
        store.onAttention = { events.append($0) }
        func ask(_ session: String, _ name: String = "Bash") async -> SessionKey {
            let request = hook(.permissionRequest(tool(name, input: bashInput), suggestions: []), session: session, pane: "%3")
            store.apply(request)
            _ = await store.reply(to: request)
            return SessionKey(request)
        }
        for (label, kind) in [("the tool's PostToolUse", HookEventKind.postToolUse(tool("Bash", input: bashInput), response: .object([:]))),
                              ("a Stop", .stop(lastAssistantMessage: "Done.")), ("a new prompt", .userPromptSubmit(prompt: "next"))] {
            let key = await ask("c-\(label)")
            let pending = store.held[key]?.route == .pane
            let before = events.count
            store.apply(hook(kind, session: key.sessionId, pane: "%3"))
            check("\(label) clears a pending pane ask", pending && store.held[key] == nil && events[before...].contains(.emptied), "\(events)")
        }
        let key = await ask("c-other")
        store.apply(hook(.postToolUse(tool("Read"), response: .object([:])), session: "c-other", pane: "%3"))
        check("a PostToolUse for another tool keeps the pane ask", store.held[key] != nil)
        let first = store.held[key]?.id
        _ = await ask("c-other", "Write")
        check("a newer PermissionRequest replaces the pane ask", store.held[key]?.tool.name == "Write" && store.held[key]?.id != first)
    }

    private static func answerEngine() -> (engine: Engine, log: String) {
        let dir = tempDir()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("engine.sh").path
        let log = dir.appendingPathComponent("argv.log").path
        try? Data("""
        req="$(cat)"
        print -r -- "ARGV: $*" >> \(log)
        print -r -- "STDIN: $req" >> \(log)
        sleep ${VJ_ANSWER_DELAY:-0}
        print -r -- "$VJ_ANSWER_REPLY"
        """.utf8).write(to: URL(fileURLWithPath: script))
        return (Engine(path: script), log)
    }

    private static func checkPaneAnswers() async {
        let (engine, log) = answerEngine()
        defer { try? FileManager.default.removeItem(atPath: (log as NSString).deletingLastPathComponent); unsetenv("VJ_ANSWER_REPLY"); unsetenv("VJ_ANSWER_DELAY") }
        let store = SessionStore(engine: engine)
        let command = #"python3 -c "print(4201)""#
        func recorded() -> [String] {
            ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        }
        func argvs() -> [[String]] { recorded().filter { $0.hasPrefix("ARGV: ") }.map { $0.dropFirst(6).split(separator: " ").map(String.init) } }
        func stdins() -> [String] { recorded().filter { $0.hasPrefix("STDIN: ") }.map { String($0.dropFirst(7)) } }
        func ask(_ session: String) async -> SessionKey {
            let request = hook(.permissionRequest(tool("Bash", input: bashInput), suggestions: suggestions()), session: session, pane: "%3")
            store.apply(request)
            _ = await store.reply(to: request)
            return SessionKey(request)
        }
        func phase(_ key: SessionKey) -> SessionPhase? { store.live.records[key]?.phase }

        setenv("VJ_ANSWER_REPLY", #"{"ok": true, "option": 1, "cleared": true}"#, 1)
        let tokens: [(PermissionAnswer, String, SessionPhase)] = [(.allowOnce, "yes", .working), (.alwaysAllow, "always", .working), (.bypass, "auto", .working), (.deny, "no", .waitingInput)]
        for (answer, token, after) in tokens {
            try? FileManager.default.removeItem(atPath: log)
            let key = await ask("a-\(answer.rawValue)")
            store.answer(key, answer)
            let done = await waitFor(seconds: 3) { store.held[key] == nil }
            check("\(answer.label(on: .pane)) on a pane sends the \(token) choice with the command and clears the card",
                  done && argvs() == [["--answer", remoteHost, "%3", token]] && stdins() == [command] && phase(key) == after, "\(argvs()) \(stdins()) \(String(describing: phase(key)))")
        }

        try? FileManager.default.removeItem(atPath: log)
        setenv("VJ_ANSWER_DELAY", "0.6", 1)
        let twice = await ask("a-twice")
        store.answer(twice, .allowOnce)
        let inFlight = store.cards.first { $0.sessionKey == twice }?.ask?.sending
        store.answer(twice, .deny)
        _ = await waitFor(seconds: 3) { store.held[twice] == nil }
        check("a second click while the first answer is on its way sends nothing", inFlight == .answer(.allowOnce) && argvs().count == 1 && argvs().first?[3] == "yes" && stdins() == [command], "\(argvs()) \(stdins())")
        unsetenv("VJ_ANSWER_DELAY")

        store.banner = nil
        setenv("VJ_ANSWER_REPLY", #"{"ok": false, "dialog": true, "error": "Claude's prompt is for another request, so nothing was sent."}"#, 1)
        let mismatch = await ask("a-mismatch")
        store.answer(mismatch, .allowOnce)
        let shown = await waitFor(seconds: 3) { store.banner != nil }
        check("a refusal with the dialog still up keeps the ask, frees its buttons and says why",
              shown && store.held[mismatch] != nil && store.held[mismatch]?.sending == nil && store.banner?.contains("another request") == true, store.banner ?? "")

        store.banner = nil
        setenv("VJ_ANSWER_REPLY", #"{"ok": false, "dialog": false, "error": "Claude shows no permission prompt in that pane."}"#, 1)
        let gone = await ask("a-gone")
        store.answer(gone, .allowOnce)
        _ = await waitFor(seconds: 3) { store.banner != nil }
        check("a pane with no dialog drops the ask, as if it was answered elsewhere", store.held[gone] == nil && phase(gone) == .waitingInput && store.banner?.contains("no permission prompt") == true, store.banner ?? "")

        store.banner = nil
        setenv("VJ_ANSWER_REPLY", #"{"ok": true, "option": 1, "cleared": false}"#, 1)
        let stuck = await ask("a-stuck")
        store.answer(stuck, .allowOnce)
        _ = await waitFor(seconds: 3) { store.banner != nil }
        check("a key that leaves the dialog on screen keeps the ask and says so", store.held[stuck] != nil && store.held[stuck]?.sending == nil && store.banner?.contains("still shows") == true, store.banner ?? "")
    }

    /// A Remote Machine question returns its hook at once, as a permission does, and the panel answers it with answer.py's key script:
    /// the questions and the answers, typed text cleaned to one line, go to `--answer-question` on stdin.
    private static func checkPaneQuestionAnswers() async {
        let (engine, log) = answerEngine()
        defer { try? FileManager.default.removeItem(atPath: (log as NSString).deletingLastPathComponent); unsetenv("VJ_ANSWER_REPLY"); unsetenv("VJ_ANSWER_DELAY") }
        let store = SessionStore(engine: engine)
        func recorded(_ prefix: String) -> [String] {
            ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n").filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        }
        let questions: JSONValue = .object(["questions": .array([
            .object(["question": .string("Pick a color?"), "header": .string("Color"), "multiSelect": .bool(false),
                     "options": .array([.object(["label": .string("Red")]), .object(["label": .string("Blue")])])]),
            .object(["question": .string("Type a word?"), "multiSelect": .bool(true),
                     "options": .array([.object(["label": .string("Foo")]), .object(["label": .string("Bar")])])]),
        ])])
        func ask(_ session: String) async -> (SessionKey, HookReply) {
            let request = hook(.permissionRequest(tool("AskUserQuestion", input: questions), suggestions: []), session: session, pane: "%3")
            store.apply(request)
            return (SessionKey(request), await store.reply(to: request))
        }
        let sent = #"{"answers":[{"options":[1]},{"text":"Da Nang"}],"questions":[{"header":"Color","multiSelect":false,"options":["Red","Blue"],"question":"Pick a color?"},{"header":"","multiSelect":true,"options":["Foo","Bar"],"question":"Type a word?"}]}"#

        setenv("VJ_ANSWER_REPLY", #"{"ok": true, "cleared": true}"#, 1)
        setenv("VJ_ANSWER_DELAY", "0.6", 1)
        let (key, reply) = await ask("q-pane")
        var empty = false
        if case .empty = reply { empty = true }
        check("a Remote Machine question returns its hook at once and waits on the pane", empty && store.held[key]?.route == .pane)
        store.answer(key, choices: [.options(["Blue"]), .text(" Da\nNang ")])
        let inFlight = store.cards.first { $0.sessionKey == key }?.ask?.sending
        store.answer(key, choices: [.options(["Red"]), .options(["Foo"])])
        let done = await waitFor(seconds: 3) { store.held[key] == nil }
        check("the panel's question answer runs the key script once with the questions and answers on stdin",
              done && inFlight == .choices && recorded("ARGV: ") == ["--answer-question \(remoteHost) %3"] && recorded("STDIN: ") == [sent],
              "\(recorded("ARGV: ")) \(recorded("STDIN: "))")
        unsetenv("VJ_ANSWER_DELAY")

        store.banner = nil
        try? FileManager.default.removeItem(atPath: log)
        let (command, _) = await ask("q-command")
        store.answer(command, choices: [.options(["Red"]), .text("/compact")])
        check("a typed answer that would run as a command sends nothing and says why",
              recorded("ARGV: ").isEmpty && store.held[command]?.sending == nil && store.banner?.contains("can't start with /") == true, store.banner ?? "")

        store.banner = nil
        setenv("VJ_ANSWER_REPLY", #"{"ok": false, "dialog": false, "error": "Claude's question didn't take the whole answer. Finish it in the terminal."}"#, 1)
        let (partial, _) = await ask("q-partial")
        store.answer(partial, choices: [.options(["Red"]), .options(["Foo", "Bar"])])
        _ = await waitFor(seconds: 3) { store.banner != nil }
        check("a key script that stopped partway drops the card and sends the owner to the terminal",
              store.held[partial] == nil && store.banner?.contains("Finish it in the terminal") == true, store.banner ?? "")
    }

    @MainActor private final class SettleBox {
        var settled = false
    }

    /// The engine rejects the host, pane or choice by exiting without reading stdin. A request larger than the pipe buffer must settle without killing the app with SIGPIPE or stalling the timeout on a read that never comes.
    private static func checkAnswerStdinWithNoReader() async {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("engine.sh").path
        try? Data("exit 0\n".utf8).write(to: URL(fileURLWithPath: script))
        let request = String(repeating: "x", count: 128 * 1024)
        let box = SettleBox()
        let task = Task { @MainActor in
            _ = try? await Engine(path: script, timeout: 3).answer(host: "h", pane: "%3", .allowOnce, expect: request)
            box.settled = true
        }
        let settled = await waitFor(seconds: 6) { box.settled }
        if !settled { task.cancel() }
        check("an answer larger than the pipe buffer settles when the engine exits without reading it", settled)
    }

    private static func checkHeldAlwaysAllow() async {
        let dir = tempDir(), home = tempDir()
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: home) }
        let store = SessionStore(engine: Engine(path: "/nonexistent/engine"))
        guard let (server, config) = await startServer(dir: dir, log: HookEventLog(), handler: { request in
            await MainActor.run { store.apply(request) }
            return await store.reply(to: request)
        }) else { check("the Always Allow server starts", false); return }
        defer { server.stop() }
        try? HookInstaller.writeCurlConfig(config, in: home.appendingPathComponent("Library/Application Support/VibeJump"))
        let body = #"{"session_id":"aa","cwd":"/w","transcript_path":"/t","hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"python3 x.py"},"permission_suggestions":\#(suggestionsJSON)}"#
        let call = HookCall(command: HookInstaller.permissionCommand, home: home, body: Data(body.utf8))
        let key = SessionKey(host: SessionKey.local, sessionId: "aa")
        let held = await waitFor { store.held[key]?.route == .hook }
        store.answer(key, .alwaysAllow)
        _ = await waitFor { call.finished }
        let printed = try? JSONSerialization.jsonObject(with: call.output) as? NSDictionary
        let rules = ((printed?["hookSpecificOutput"] as? NSDictionary)?["decision"] as? NSDictionary)?["updatedPermissions"] as? NSArray
        check("a Local Machine session's hook prints Always Allow with the rule Claude suggested", held && rules == (try? JSONSerialization.jsonObject(with: Data(suggestionsJSON.utf8)) as? NSArray),
              String(decoding: call.output, as: UTF8.self))
    }

    private static func checkAnswerRow(_ engine: Engine) async {
        let store = await loadedStore(engine)
        let request = hook(.permissionRequest(tool("Bash", input: bashInput), suggestions: suggestions()), session: "local-ask", host: nil, pane: nil, iterm: "w0t0p0:X")
        store.apply(request)
        let reply = Task { await store.reply(to: request) }
        _ = await waitFor { store.held[SessionKey(request)] != nil }
        store.resetForOpen()
        let frames = FrameLog()
        let (window, _) = await hostPanel(store, frames: frames)
        defer { window.orderOut(nil) }
        let rects = PermissionAnswer.allCases.compactMap { frames.frames["answer:\($0.rawValue)"] }
        let row = rects.count == 4 && zip(rects, rects.dropFirst()).allSatisfy { $0.maxX < $1.minX && abs($0.midY - $1.midY) < 1 && abs($0.width - $1.width) < 1 }
        check("the permission card shows Deny, Allow Once, Always Allow and Bypass as four equal buttons in one row", row, "\(rects)")
        let title = frames.frames["permission-title"], code = frames.frames["permission-code"]
        if let title, let code, let first = rects.first, let last = rects.last {
            check("the title sits above the code box, and the buttons below it span its width",
                  title.maxY <= code.minY && code.maxY <= first.minY && abs(first.minX - code.minX) < 1 && abs(last.maxX - code.maxX) < 1, "title \(title) code \(code) row \(rects)")
        } else {
            check("the title and code box are drawn", false)
        }

        if let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            let scale = CGFloat(rep.pixelsWide) / view.bounds.width
            func sample(_ index: Int) -> NSColor? {
                guard rects.indices.contains(index) else { return nil }
                return rep.colorAt(x: Int((rects[index].minX + 4) * scale), y: Int(rects[index].midY * scale))?.usingColorSpace(.sRGB)
            }
            let looks: [(PermissionAnswer, (CGFloat, CGFloat, CGFloat) -> Bool)] = [
                (.deny, { r, g, b in max(r, g, b) < 0.4 && max(r, g, b) - min(r, g, b) < 0.05 }),
                (.allowOnce, { r, g, b in min(r, g, b) > 0.85 }),
                (.alwaysAllow, { r, g, b in b > r + 0.3 && b > g + 0.2 }),
                (.bypass, { r, g, b in r > g + 0.25 && r > b + 0.25 }),
            ]
            let colors = looks.enumerated().map { index, look -> (PermissionAnswer, Bool, String) in
                guard let color = sample(index) else { return (look.0, false, "no pixel") }
                return (look.0, look.1(color.redComponent, color.greenComponent, color.blueComponent), "\(color)")
            }
            check("the buttons are filled dark gray, light, blue and red", colors.allSatisfy(\.1), colors.filter { !$0.1 }.map { "\($0.0.rawValue): \($0.2)" }.joined(separator: "; "))
        } else {
            check("the hosted panel draws into a bitmap", false)
        }

        let pane = hook(.permissionRequest(tool("Bash", input: bashInput), suggestions: []), session: "remote-ask", pane: "%3")
        store.apply(pane)
        _ = await store.reply(to: pane)
        await writeAnswerRenders(store)
        store.apply(hook(.stop(lastAssistantMessage: "Done."), session: "local-ask", host: nil, pane: nil, iterm: "w0t0p0:X"))
        store.apply(hook(.stop(lastAssistantMessage: "Done."), session: "remote-ask", pane: "%3"))
        _ = await reply.value
    }

    private static func writeAnswerRenders(_ store: SessionStore) async {
        let dir = (AppLog.path as NSString).deletingLastPathComponent
        for dark in [false, true] {
            guard let (data, size) = await PanelRender.png(of: store, dark: dark) else { continue }
            let file = "\(dir)/permission-card\(dark ? "-dark" : "").png"
            try? data.write(to: URL(fileURLWithPath: file))
            print("wrote \(file) \(Int(size.width))x\(Int(size.height))")
        }
    }
}
