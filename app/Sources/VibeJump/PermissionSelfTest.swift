import AppKit
import Foundation

final class HookCall: @unchecked Sendable {
    private let lock = NSLock()
    private let process = Process()
    private var out = Data()
    private var done = false

    init(command: String, home: URL, body: Data) {
        let (stdin, stdout) = (Pipe(), Pipe())
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = ["HOME": home.path, "ITERM_SESSION_ID": "w0t0p0:TEST"]
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [self] _ in
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            lock.withLock { out = data; done = true }
        }
        try? process.run()
        try? stdin.fileHandleForWriting.write(contentsOf: body)
        try? stdin.fileHandleForWriting.close()
    }

    var finished: Bool { lock.withLock { done } }
    var output: Data { lock.withLock { out } }

    func killCurl() {
        let lister = Process(), pipe = Pipe()
        lister.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        lister.arguments = ["-P", "\(process.processIdentifier)"]
        lister.standardOutput = pipe
        try? lister.run()
        let children = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").compactMap { Int32($0) }
        (children.isEmpty ? [process.processIdentifier] : children).forEach { kill($0, SIGKILL) }
    }
}

extension SelfTest {
    private static let secret = "SECRET-\(UUID().uuidString)"
    private static let allowJSON: NSDictionary = ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": ["behavior": "allow"]]]
    private static let denyJSON: NSDictionary = ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": ["behavior": "deny", "message": "Denied in VibeJump."]]]

    static func checkPermissions(_ engine: Engine) async {
        checkToolPreview()
        checkPidHeader()
        await checkHeldAsks()
        await checkAllowClick(engine)
        await checkAllowClick(engine, double: true)
        await checkLiveness(engine)
        checkPermissionInstaller()
        checkUpgradeOnLaunch()
        let log = String(decoding: (try? Data(contentsOf: URL(fileURLWithPath: AppLog.path))) ?? Data(), as: UTF8.self)
        check("the app log has hold, answer and release lines", ["ask hold local", "answered allow", "answered deny", "peer closed", "phase changed", "replaced", "session gone"].allSatisfy(log.contains))
        check("no app log line holds the tool input", !log.contains(secret))
    }

    private static func tool(_ name: String, _ input: [String: JSONValue]) -> ToolCall { ToolCall(name: name, input: .object(input), useId: nil) }

    private static func checkToolPreview() {
        func line(_ name: String, _ input: [String: JSONValue]) -> String { ToolPreview.line(for: tool(name, input)) }
        check("Bash preview is the command with whitespace collapsed", line("Bash", ["command": .string("  git  status\n\t-s "), "description": .string("zzz")]) == "git status -s")
        check("Edit, Write, Read and NotebookEdit preview the file path",
              ["Edit", "Write", "Read", "NotebookEdit"].allSatisfy { line($0, ["content": .string("body"), "file_path": .string("/a/b.txt")]) == "/a/b.txt" })
        check("WebFetch previews the url, Grep and Glob the pattern",
              line("WebFetch", ["prompt": .string("p"), "url": .string("https://x.test")]) == "https://x.test"
                  && line("Grep", ["path": .string("/p"), "pattern": .string("foo.*")]) == "foo.*" && line("Glob", ["pattern": .string("**/*.swift")]) == "**/*.swift")
        check("an unknown tool previews its first string value by sorted key", line("Mcp", ["b": .string("second"), "a": .string("first"), "n": .number(1)]) == "first")
        check("a known tool missing its key falls back to the first string", line("Bash", ["timeout": .number(5), "z": .string("fallback")]) == "fallback")
        check("an input with no string value previews as empty", line("Mcp", ["n": .number(1), "o": .object([:])]) == "" && ToolPreview.line(for: ToolCall(name: "X", input: .null, useId: nil)) == "")
        check("a long preview is capped", line("Bash", ["command": .string(String(repeating: "x", count: 5_000))]).count == 400)
    }

    private static func checkPidHeader() {
        let body = Data("{\"session_id\":\"s\",\"cwd\":\"/\",\"transcript_path\":\"/t\",\"hook_event_name\":\"Stop\"}".utf8)
        func pid(_ headers: [String: String], origin: HookOrigin = .local) -> Int32? {
            if case .success(let request) = HookGate.decode(headers: headers, body: body, origin: origin) { return request.source.pid }
            return nil
        }
        check("X-VJ-Pid is read as a positive integer on a local request", pid(["x-vj-pid": "4242"]) == 4242)
        check("a zero, negative, non-numeric, empty or overflowing X-VJ-Pid is ignored", ["0", "-3", "abc", "", "99999999999"].allSatisfy { pid(["x-vj-pid": $0]) == nil })
        check("X-VJ-Pid is ignored on a remote request", pid(["x-vj-pid": "4242", "x-vj-host": "u@192.0.2.10"]) == nil && pid(["x-vj-pid": "4242"], origin: .tunnel(host: "u@192.0.2.10")) == nil)
    }

    static func body(_ event: String, session: String, tool: String = "Bash", input: [String: Any] = [:], reason: String = "other") -> Data {
        var object: [String: Any] = ["session_id": session, "cwd": "/work", "transcript_path": "/t", "hook_event_name": event]
        if event == "PermissionRequest" || event == "PostToolUse" { object["tool_name"] = tool; object["tool_input"] = input }
        if event == "PostToolUse" { object["tool_response"] = [String: Any]() }
        if event == "UserPromptSubmit" { object["prompt"] = "go" }
        if event == "Stop" { object["last_assistant_message"] = "Done." }
        if event == "SessionEnd" { object["reason"] = reason }
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    private static func checkHeldAsks() async {
        let dir = tempDir(), home = tempDir()
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: home) }
        let store = SessionStore(engine: Engine(path: "/nonexistent/engine"))
        let log = HookEventLog()
        guard let (server, config) = await startServer(dir: dir, log: log, handler: { request in
            await MainActor.run { store.apply(request) }
            return await store.reply(to: request)
        }) else { check("permission hold server starts", false); return }
        defer { server.stop() }
        try? HookInstaller.writeCurlConfig(config, in: home.appendingPathComponent("Library/Application Support/VibeJump"))

        func key(_ session: String) -> SessionKey { SessionKey(host: SessionKey.local, sessionId: session) }
        func ask(_ session: String, tool: String = "Bash", input: [String: Any]? = nil) async -> HookCall? {
            let call = HookCall(command: HookInstaller.permissionCommand, home: home,
                                body: body("PermissionRequest", session: session, tool: tool, input: input ?? ["command": "echo \(secret)"]))
            return await waitFor { store.held[key(session)]?.tool.name == tool } ? call : nil
        }
        func send(_ event: String, session: String, tool: String = "Bash") async {
            _ = await Self.send("POST", "/hook", port: config.port, token: config.token, body: body(event, session: session, tool: tool))
        }
        func finished(_ call: HookCall?, seconds: Double = 2) async -> Bool { await waitFor(seconds: seconds) { call?.finished == true } }
        func decoded(_ call: HookCall?) -> NSDictionary? { call.flatMap { try? JSONSerialization.jsonObject(with: $0.output) as? NSDictionary } }

        let first = await ask("p1")
        check("a PermissionRequest is held and its card shows the tool input", first != nil && { if case .permission(let prompt)? = store.cards.first(where: { $0.sessionKey == key("p1") })?.heldPrompt { prompt.code == "echo \(secret)" } else { false } }())
        try? await Task.sleep(for: .milliseconds(700))
        check("the held request stays open with no output until answered", first?.finished == false && first?.output.isEmpty == true)
        store.answer(key("p1"), .allowOnce)
        check("Allow makes the hook print the allow decision", await finished(first) && decoded(first) == allowJSON, String(decoding: first?.output ?? Data(), as: UTF8.self))

        let denied = await ask("p2")
        store.answer(key("p2"), .deny)
        check("Deny makes the hook print the deny decision with its message", await finished(denied) && decoded(denied) == denyJSON, String(decoding: denied?.output ?? Data(), as: UTF8.self))
        check("an answered ask leaves no held request and no buttons", store.held.isEmpty && store.cards.allSatisfy { $0.heldPrompt == nil })

        let killed = await ask("p3")
        let start = Date()
        killed?.killCurl()
        let released = await waitFor(seconds: 2) { store.held[key("p3")] == nil }
        check("killing the hook's curl releases the ask within about 1 s", released && Date().timeIntervalSince(start) < 1.5, "\(Date().timeIntervalSince(start))")
        check("the card loses its buttons when the ask is released", store.cards.first { $0.sessionKey == key("p3") }?.heldPrompt == nil)

        for (label, event) in [("a PostToolUse for the same tool", "PostToolUse"), ("a Stop", "Stop"), ("a SessionEnd", "SessionEnd")] {
            let call = await ask("r-\(event)")
            await send(event, session: "r-\(event)")
            check("\(label) releases the held ask and the hook prints nothing", await finished(call) && call?.output.isEmpty == true && store.held[key("r-\(event)")] == nil)
        }
        let other = await ask("r-other")
        await send("PostToolUse", session: "r-other", tool: "Read")
        try? await Task.sleep(for: .milliseconds(300))
        check("a PostToolUse for another tool keeps the ask held", other?.finished == false && store.held[key("r-other")] != nil)
        store.answer(key("r-other"), .deny)
        _ = await finished(other)

        let older = await ask("n1", tool: "Bash")
        let newer = await ask("n1", tool: "Write", input: ["file_path": "/f"])
        check("a newer PermissionRequest for another tool releases the older with no output and holds itself",
              await finished(older) && older?.output.isEmpty == true && newer?.finished == false && store.held[key("n1")]?.tool.name == "Write")
        store.answer(key("n1"), .allowOnce)
        check("the newer request is answered on its own", await finished(newer) && decoded(newer) == allowJSON)

        let same1 = await ask("n2")
        let same2 = HookCall(command: HookInstaller.permissionCommand, home: home, body: body("PermissionRequest", session: "n2", input: ["command": "echo \(secret)"]))
        check("an identical repeated PermissionRequest releases the older too", await finished(same1) && same1?.output.isEmpty == true && same2.finished == false)
        let heldTwice = await waitFor { store.held[key("n2")] != nil }
        store.answer(key("n2"), .deny)
        let repeatDone = await finished(same2)
        check("and the repeat is the held one", heldTwice && repeatDone && decoded(same2) == denyJSON)

        func phase(_ session: String) -> SessionPhase? { store.live.records[key(session)]?.phase }
        func status(_ session: String) -> CardStatus? { store.cards.first { $0.sessionKey == key(session) }?.status }

        let dismissed = await ask("o1")
        dismissed?.killCurl()
        _ = await waitFor { store.held[key("o1")] == nil }
        check("a closed hook client moves the card to waiting with no buttons", phase("o1") == .waitingInput && status("o1") == CardStatus(phase: .waitingInput) && store.cards.first { $0.sessionKey == key("o1") }?.heldPrompt == nil)

        let moved = await ask("o2")
        await send("PostToolUse", session: "o2")
        _ = await finished(moved)
        moved?.killCurl()
        try? await Task.sleep(for: .milliseconds(300))
        check("a closed hook client after PostToolUse leaves the phase PostToolUse set", phase("o2") == .thinking)

        let allowed = await ask("o3")
        store.answer(key("o3"), .allowOnce)
        _ = await finished(allowed)
        check("a panel Allow moves the card to working at once", phase("o3") == .working && status("o3") == CardStatus(phase: .working))
        await send("PostToolUse", session: "o3")
        check("a later PostToolUse moves it to thinking", phase("o3") == .thinking)

        let refused = await ask("o4")
        store.answer(key("o4"), .deny)
        _ = await finished(refused)
        check("a panel Deny moves the card to thinking at once", phase("o4") == .thinking && status("o4") == CardStatus(phase: .thinking))

        let stopped = await ask("s1")
        server.stop()
        check("stopping the server releases held asks", await finished(stopped) && stopped?.output.isEmpty == true && store.held.isEmpty)
    }

    private static func checkAllowClick(_ engine: Engine, double: Bool = false) async {
        let log = NSTemporaryDirectory() + "vj-selftest-allow-\(getpid()).log"
        try? FileManager.default.removeItem(atPath: log)
        setenv("FAKE_ENGINE_LOG", log, 1)
        defer { unsetenv("FAKE_ENGINE_LOG"); try? FileManager.default.removeItem(atPath: log) }
        func opens() -> Int { ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").components(separatedBy: "--focus-iterm").count - 1 }

        let store = await loadedStore(engine)
        let request = hook(.permissionRequest(tool("Bash", input: .object(["command": .string("rm -rf build")])), suggestions: []),
                           host: nil, pane: nil, iterm: "w0t0p0:0F0F0F0F-1111-2222-3333-444444444444")
        store.apply(request)
        let answer = Task { await store.reply(to: request) }
        _ = await waitFor { store.held[SessionKey(request)] != nil }
        store.resetForOpen()
        let frames = FrameLog()
        let (window, size) = await hostPanel(store, frames: frames)
        defer { window.orderOut(nil) }

        var presses = 0
        var landed = NSPoint.zero
        let allow = frames.frames["answer:allowOnce"] ?? .zero
        for (dx, dy) in [(0, 0), (0, -6), (0, 6), (-8, 0), (8, 0)] as [(CGFloat, CGFloat)] {
            landed = NSPoint(x: allow.midX + dx, y: size.height - allow.midY - dy)
            press(window, at: landed)
            presses += 1
            if await waitFor(seconds: 0.3, { store.held.isEmpty }) {
                if double { press(window, at: landed, clicks: 2) }
                break
            }
            try? await Task.sleep(for: .milliseconds(700))
        }
        if !store.held.isEmpty { store.answer(SessionKey(request), .deny) }
        var data = Data()
        if case .json(let sent) = await answer.value { data = sent }
        let label = double ? "a double click" : "a click"
        check("\(label) on Allow in the hosted card answers allow", store.held.isEmpty && (try? JSONSerialization.jsonObject(with: data) as? NSDictionary) == allowJSON,
              "after \(presses) presses, held \(store.held.count), size \(size)")
        try? await Task.sleep(for: .milliseconds(700))
        check("answering from the card does not open it", opens() == 0 && store.pendingAction == nil, "\(opens()) opens")
        if double, let card = store.cards.first(where: { $0.sessionKey == SessionKey(request) }) {
            try? await Task.sleep(for: .seconds(SessionStore.openGrace))
            store.open(card)
            check("the card opens again once the answer is older than the grace", await waitFor { opens() == 1 }, "\(opens()) opens")
        }
    }

    static func hostPanel(_ store: SessionStore, seed: QuestionDraft? = nil, frames: FrameLog? = nil) async -> (window: NSWindow, size: CGSize) {
        let (window, view) = PanelRender.host(store, seed: seed, frames: frames)
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderFront(nil)
        for _ in 0..<3 {
            view.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(100))
        }
        let size = view.fittingSize
        window.setContentSize(size)
        view.frame = NSRect(origin: .zero, size: size)
        view.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))
        return (window, size)
    }

    static func press(_ window: NSWindow, at point: NSPoint, clicks: Int = 1) {
        func event(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: type == .leftMouseDown ? 1 : 0)
        }
        guard let down = event(.leftMouseDown), let up = event(.leftMouseUp) else { return }
        NSApp.postEvent(up, atStart: true)
        window.sendEvent(down)
    }

    private static func checkLiveness(_ engine: Engine) async {
        let reaped = Process()
        reaped.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try? reaped.run()
        reaped.waitUntilExit()
        let dead = reaped.processIdentifier
        check("processAlive tells a running process from a reaped one", SessionStore.processAlive(getpid()) && !SessionStore.processAlive(dead))

        let store = await loadedStore(engine)
        store.apply(hook(.userPromptSubmit(prompt: "p"), session: "gone", host: nil, pane: nil, iterm: "w0t0p0:A", pid: dead))
        store.apply(hook(.userPromptSubmit(prompt: "p"), session: "alive", host: nil, pane: nil, iterm: "w0t0p1:B", pid: getpid()))
        store.apply(hook(.userPromptSubmit(prompt: "p"), session: "nopid", host: nil, pane: nil, iterm: "w0t0p2:C"))
        store.apply(hook(.userPromptSubmit(prompt: "p"), session: "remote", host: remoteHost, pane: "%3", pid: dead))
        let heldRequest = hook(.permissionRequest(tool("Bash"), suggestions: []), session: "gone", host: nil, pane: nil, iterm: "w0t0p0:A", pid: dead)
        store.apply(heldRequest)
        let answer = Task { await store.reply(to: heldRequest) }
        _ = await waitFor { store.held[SessionKey(heldRequest)] != nil }

        store.refresh()
        while let task = store.refreshTask { await task.value }
        let ids = Set(store.live.records.keys.map(\.sessionId))
        check("a refresh drops a local record whose process is gone and keeps live, pid-less and remote ones", ids == ["alive", "nopid", "remote"], "\(ids)")
        var data = Data()
        if case .json(let sent) = await answer.value { data = sent }
        check("dropping a record releases its held ask", data.isEmpty && store.held.isEmpty)

        setenv("FAKE_MODE", "fail", 1)
        defer { unsetenv("FAKE_MODE") }
        store.apply(hook(.userPromptSubmit(prompt: "p"), session: "gone2", host: nil, pane: nil, iterm: "w0t0p3:D", pid: dead))
        store.refresh()
        while let task = store.refreshTask { await task.value }
        check("a failed engine list still drops the dead local record", !store.live.records.keys.contains { $0.sessionId == "gone2" } && store.live.records.keys.contains { $0.sessionId == "alive" })
    }

    private static func groupHook(_ settings: OrderedJSON, _ event: String) -> OrderedJSON? {
        settings["hooks"]?[event]?.elements?.last?["hooks"]?.elements?.first
    }

    private static let legacyCommand = #"f="$HOME/Library/Application Support/VibeJump/hook.curlrc"; [ -r "$f" ] && /usr/bin/curl -sf --connect-timeout 1 -m 3 -K "$f" -H "X-VJ-Iterm: $ITERM_SESSION_ID" --data-binary @- -o /dev/null; exit 0"#
    private static let events = ["SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse", "Notification", "Stop", "SessionEnd", "PreCompact", "PostCompact", "StopFailure"]

    private static func legacySettings() -> OrderedJSON? {
        var hooks: [String: Any] = [:]
        for name in events {
            var group: [String: Any] = ["hooks": [["type": "command", "command": legacyCommand, "timeout": 5]]]
            if name == "SessionStart" { group["matcher"] = "startup|resume|clear|fork" }
            hooks[name] = [group]
        }
        return (try? JSONSerialization.data(withJSONObject: ["hooks": hooks], options: .sortedKeys)).flatMap { try? OrderedJSON.parse($0) }
    }

    private static func checkPermissionInstaller() {
        guard let installed = try? HookInstaller.installing(into: .object([])) else { check("install succeeds", false); return }
        let permission = HookInstaller.permissionCommand, plain = HookInstaller.command
        check("the PermissionRequest hook passes curl's reply through, waits up to a day and sends the pid",
              groupHook(installed, "PermissionRequest")?["command"]?.stringValue == permission && groupHook(installed, "PermissionRequest")?["timeout"] == .number("86400")
                  && !permission.contains("/dev/null") && permission.contains("-m 86400") && permission.contains("-K \"$f\"") && permission.contains("--data-binary @-; exit 0")
                  && permission.contains("--connect-timeout 1") && permission.contains("[ -r \"$f\" ] &&") && permission.contains("-H \"X-VJ-Pid: $PPID\""))
        let others = events.filter { $0 != "PermissionRequest" }
        check("the other fourteen hooks discard output, time out in 3 s and carry the pid",
              others.allSatisfy { groupHook(installed, $0)?["command"]?.stringValue == plain && groupHook(installed, $0)?["timeout"] == .number("5") }
                  && plain.contains("-o /dev/null") && plain.contains("-m 3") && plain.contains("-H \"X-VJ-Pid: $PPID\"") && plain.contains("-H \"X-VJ-Iterm: $ITERM_SESSION_ID\""))
        check("the pid header is the only difference between the legacy command and the current one", plain.replacingOccurrences(of: " -H \"X-VJ-Pid: $PPID\"", with: "") == legacyCommand)

        guard let legacy = legacySettings() else { check("legacy install builds", false); return }
        check("an old 11-hook install reads stale", HookInstaller.status(of: legacy) == .stale)
        let upgraded = try? HookInstaller.installing(into: legacy)
        check("install makes an old 11-hook install current with 15 hooks", upgraded.map { HookInstaller.status(of: $0) == .current && $0.rendered().components(separatedBy: HookInstaller.marker).count == 16 } == true)
        let removed = upgraded.flatMap { try? HookInstaller.uninstalling(from: $0) }
        check("uninstall removes every hook, new or old", removed?.rendered() == OrderedJSON.object([]).rendered()
              && (try? HookInstaller.uninstalling(from: legacy))?.rendered() == OrderedJSON.object([]).rendered())
    }

    private static func checkUpgradeOnLaunch() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        func baks() -> [URL] { ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "bak" } }
        func write(_ name: String, _ text: String) -> URL {
            let file = dir.appendingPathComponent(name)
            try? Data(text.utf8).write(to: file)
            return file
        }
        var lines: [String] = []
        func upgrade(_ file: URL, test: Bool = false) -> Bool { HookInstaller.upgradeIfStale(file: file, supportDir: dir.appendingPathComponent("VibeJump"), isTestInstance: test) { lines.append($0) } }

        let legacy = legacySettings()?.rendered() ?? ""
        let stale = write("stale.json", legacy)
        check("upgrade on launch is skipped for a test instance", !upgrade(stale, test: true) && (try? String(contentsOf: stale, encoding: .utf8)) == legacy && lines.isEmpty && baks().isEmpty)
        check("upgrade on launch rewrites a stale install, logs the backup path and keeps the old bytes",
              upgrade(stale) && (try? HookInstaller.status(ofFile: stale)) == .current && lines.count == 1 && baks().count == 1
                  && lines[0].hasSuffix(baks()[0].lastPathComponent) && (try? String(contentsOf: baks()[0], encoding: .utf8)) == legacy, "\(lines)")
        check("upgrade on launch leaves a current install alone", !upgrade(stale) && baks().count == 1 && lines.count == 1)

        let absent = write("absent.json", "{\"model\": \"x\"}\n")
        let missing = dir.appendingPathComponent("missing.json")
        check("upgrade on launch leaves an absent install and a missing file alone",
              !upgrade(absent) && !upgrade(missing) && (try? String(contentsOf: absent, encoding: .utf8)) == "{\"model\": \"x\"}\n" && !fm.fileExists(atPath: missing.path) && baks().count == 1)

        let broken = write("broken.json", "{nope")
        check("upgrade on launch logs a failure and does not crash", !upgrade(broken) && lines.count == 2 && lines[1].hasPrefix("hooks upgrade failed") && (try? String(contentsOf: broken, encoding: .utf8)) == "{nope")
    }
}
