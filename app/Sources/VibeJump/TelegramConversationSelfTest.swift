import Combine
import Foundation

private final class ConversationTransport: TopicTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [TopicOp] = []

    func send(_ op: TopicOp, completion: @escaping @Sendable (TelegramResult) -> Void) {
        lock.withLock { recorded.append(op) }
    }

    func take() -> [TopicOp] { lock.withLock { defer { recorded = [] }; return recorded } }
}

private final class ConversationLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

private final class ConversationClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ start: Date) { current = start }
    func now() -> Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

extension SelfTest {
    static func checkTelegramConversation(samplesDir: URL) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vj-selftest-conversation-log-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let logPath = dir.appendingPathComponent("vibe-jump.log").path
        let previous = getenv("VIBE_JUMP_LOG").map { String(cString: $0) }
        setenv("VIBE_JUMP_LOG", logPath, 1)
        defer {
            if let previous { setenv("VIBE_JUMP_LOG", previous, 1) } else { unsetenv("VIBE_JUMP_LOG") }
            try? FileManager.default.removeItem(at: dir)
        }

        checkPromptEchoes()
        checkTelegramHookPlumbing()
        checkTelegramBridgeMessages()
        checkTelegramMessageRequeue()
        checkTelegramQuickSession()
        checkCloseWaits()
        checkSubagentList(samplesDir: samplesDir)
        checkSubagentListsAcrossTurns()
        checkSubagentFormatting()
        checkTelegramAvatar()
        checkTranscriptTails()
        checkProgressLane()
        checkProgressReply()
        checkTopicOrder()
        checkTranscriptsDisabled()
        checkLinkPreviewsOff()

        let appLog = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
        check("conversation: phase changes reach the app log", !appLog.isEmpty)
        check("conversation: no prompt or reply text reaches the app log",
              !appLog.contains("PONG-A") && !appLog.contains("hello") && !appLog.contains("Paragraph"),
              "\(appLog.suffix(200))")
    }

    private static func checkPromptEchoes() {
        let key = SessionKey(host: SessionKey.local, sessionId: "echo-a")
        let other = SessionKey(host: SessionKey.local, sessionId: "echo-b")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var echoes = PromptEchoes()

        check("echo: an empty set matches nothing", echoes.take("hello world", for: key, at: now) == nil)
        func taken(_ raw: String, remembered: String = "hello world", for session: SessionKey? = nil,
                   after seconds: TimeInterval = 0) -> Int? {
            var echoes = PromptEchoes()
            echoes.remember(remembered, message: 7, for: key, at: now)
            return echoes.take(raw, for: session ?? key, at: now.addingTimeInterval(seconds))
        }
        check("echo: the exact prompt names the owner's message", taken("hello world") == 7)
        check("echo: surrounding whitespace still matches", taken("  hello world\n") == 7)
        check("echo: a prompt containing the pasted text is skipped", taken("please run: hello world") == 7)
        check("echo: the paste wrapper and leading newlines are stripped",
              taken("\n\n<pasted_content id=\"7b2c\">\nhello world\n</pasted_content>") == 7)
        check("echo: a wrapper keeps a multi-line paste match",
              PromptEchoes.unwrapped("\n\n<pasted_content id=\"1\">\none\ntwo\n</pasted_content>")
                .contains("one\ntwo"))
        check("echo: another session is not skipped", taken("hello world", for: other) == nil)
        check("echo: a different prompt is not skipped", taken("hello there") == nil)
        check("echo: a match just under the expiry holds", taken("hello world", after: 119) == 7)
        check("echo: the match expires after 120 s", taken("hello world", after: 121) == nil)

        echoes.remember("hello world", message: 7, for: key, at: now)
        echoes.remember("fresh", message: 8, for: key, at: now.addingTimeInterval(200))
        check("echo: remembering prunes the expired entry",
              echoes.take("hello world", for: key, at: now.addingTimeInterval(200)) == nil)
        check("echo: the pruned set keeps the new entry", echoes.take("fresh", for: key, at: now.addingTimeInterval(200)) == 8)
        check("echo: a taken entry matches once", echoes.take("fresh", for: key, at: now.addingTimeInterval(200)) == nil)

        var twins = PromptEchoes()
        twins.remember("again", message: 21, for: key, at: now)
        twins.remember("again", message: 22, for: key, at: now)
        check("echo: two prompts with the same text each name their own message, oldest first",
              [twins.take("again", for: key, at: now), twins.take("again", for: key, at: now)] == [21, 22])
        var retried = PromptEchoes()
        retried.remember("held", message: 31, for: key, at: now)
        retried.remember("held", message: 31, for: key, at: now.addingTimeInterval(10))
        check("echo: a retried prompt keeps one entry",
              retried.take("held", for: key, at: now.addingTimeInterval(10)) == 31
                  && retried.take("held", for: key, at: now.addingTimeInterval(10)) == nil)
        var nested = PromptEchoes()
        nested.remember("hi", message: 41, for: key, at: now)
        nested.remember("say hi twice", message: 42, for: key, at: now)
        check("echo: an exact match beats an older entry the prompt only contains",
              nested.take("say hi twice", for: key, at: now) == 42)

        let short = PromptEchoes.htmlParts("hello")
        check("echo html: a short prompt is a header and one quote",
              short == ["<b>Your prompt</b>\n<blockquote expandable>hello</blockquote>"], "\(short)")
        let escaped = PromptEchoes.htmlParts("a < b & c\nd")
        check("echo html: <, &, and a newline are escaped inside the quote",
              escaped == ["<b>Your prompt</b>\n<blockquote expandable>a &lt; b &amp; c\nd</blockquote>"],
              "\(escaped)")
        let long = PromptEchoes.htmlParts(String(repeating: "x", count: 5000))
        check("echo html: a long prompt splits with the header on the first part only",
              long.count == 2
                && long[0].hasPrefix("<b>Your prompt</b>\n<blockquote expandable>")
                && long[0].hasSuffix("</blockquote>")
                && long[1].hasPrefix("<blockquote expandable>") && long[1].hasSuffix("</blockquote>")
                && !long[1].contains("<b>")
                && long.allSatisfy { balanced($0) && visible($0) <= TelegramHTML.limit },
              "\(long.map(\.count))")
    }

    private static func checkTelegramHookPlumbing() {
        let store = SessionStore(engine: Engine(path: "/nonexistent"))
        let sid = "66f2544e-fb61-4cc9-811d-6f6f217ab16b"
        let key = SessionKey(host: SessionKey.local, sessionId: sid)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var hooks: [TelegramHook] = []
        let sink = store.changeFeed.sink { change in
            if case .telegram(let hook) = change { hooks.append(hook) }
        }
        defer { sink.cancel() }

        func feed(_ kind: HookEventKind, agent: AgentOrigin? = nil,
                  background: BackgroundTasks? = nil, session: String = sid,
                  host: String? = nil, pane: String? = nil) {
            let event = HookEvent(sessionId: session, cwd: "/tmp/conversation", transcriptPath: "/tmp/x.jsonl",
                                  permissionMode: nil, agent: agent, backgroundTasks: background, kind: kind)
            let source = host.map { HookSource(pane: pane, host: $0) } ?? HookSource(iterm: "test")
            store.apply(HookRequest(source: source, event: event, receivedAt: now))
        }

        feed(.sessionStart(source: "startup"))
        check("plumbing: a SessionStart posts no conversation message", hooks.isEmpty)

        feed(.userPromptSubmit(prompt: "<system-reminder>injected</system-reminder>"))
        check("plumbing: a system-injected prompt carries no text, only that a system turn began",
              hooks == [.systemTurn(key)], "\(hooks)")
        hooks = []

        feed(.userPromptSubmit(prompt: "hello"))
        check("plumbing: a user prompt carries the card text and the raw payload",
              hooks == [.prompt(key, text: "hello", raw: "hello")], "\(hooks)")
        hooks = []

        feed(.userPromptSubmit(prompt: "<command-name>/clear</command-name>"))
        check("plumbing: a slash command echoes what the card shows",
              hooks == [.prompt(key, text: "/clear", raw: "<command-name>/clear</command-name>")], "\(hooks)")
        hooks = []

        feed(.stop(lastAssistantMessage: "Done."))
        check("plumbing: a Stop carries its reply", hooks == [.reply(key, text: "Done.")], "\(hooks)")
        hooks = []

        feed(.stop(lastAssistantMessage: "Done."))
        check("plumbing: a repeated Stop at done posts nothing", hooks.isEmpty)

        feed(.notification(message: "Claude is waiting", type: "idle_prompt"))
        check("plumbing: an idle notification is carried",
              hooks == [.notification(key, type: "idle_prompt")], "\(hooks)")
        hooks = []

        feed(.stopFailure(error: "rate_limit"))
        check("plumbing: a StopFailure carries the kind, not the text",
              hooks == [.failure(key, kind: "rate_limit")], "\(hooks)")
        hooks = []

        let compactSession = "77f2544e-fb61-4cc9-811d-6f6f217ab16b"
        feed(.preCompact(trigger: "manual"), session: compactSession)
        check("plumbing: compaction start is carried",
              hooks == [.compacting(SessionKey(host: SessionKey.local, sessionId: compactSession), started: true)],
              "\(hooks)")
        hooks = []
        feed(.preCompact(trigger: "manual"), session: compactSession)
        check("plumbing: a doubled compaction start posts nothing", hooks.isEmpty)
        feed(.postCompact(trigger: "manual"), session: compactSession)
        check("plumbing: compaction end is carried",
              hooks == [.compacting(SessionKey(host: SessionKey.local, sessionId: compactSession), started: false)],
              "\(hooks)")
        hooks = []
        feed(.postCompact(trigger: "manual"), session: compactSession)
        check("plumbing: a doubled compaction end posts nothing", hooks.isEmpty)

        feed(.userPromptSubmit(prompt: "remote"), session: "remote-session", host: "10.98.99.100", pane: "%3")
        check("plumbing: a Remote Machine session is the Remote Machine bridge's to post", hooks.isEmpty)

        feed(.userPromptSubmit(prompt: "sub"), agent: AgentOrigin(id: "a1", type: "Explore"))
        check("plumbing: a subagent event posts nothing", hooks.isEmpty)

        let bgSession = "88f2544e-fb61-4cc9-811d-6f6f217ab16b"
        let bgKey = SessionKey(host: SessionKey.local, sessionId: bgSession)
        feed(.userPromptSubmit(prompt: "start work"), session: bgSession)
        hooks = []
        feed(.stop(lastAssistantMessage: "partial"),
             background: BackgroundTasks(agents: ["a-bg"], jobs: ["job1"]), session: bgSession)
        check("plumbing: a Stop while background work runs carries its reply",
              hooks == [.reply(bgKey, text: "partial")], "\(hooks)")
        hooks = []
        feed(.userPromptSubmit(prompt: "<task-notification>\n<task-id>job1</task-id>\n</task-notification>"),
             session: bgSession)
        feed(.stop(lastAssistantMessage: "The job finished."), background: BackgroundTasks(), session: bgSession)
        check("plumbing: a task-notification turn carries its own reply and not the earlier one",
              hooks == [.systemTurn(bgKey), .reply(bgKey, text: "The job finished.")], "\(hooks)")
        hooks = []

        let restartSession = "99e2544e-fb61-4cc9-811d-6f6f217ab16b"
        let restartKey = SessionKey(host: SessionKey.local, sessionId: restartSession)
        feed(.stop(lastAssistantMessage: "After the restart."), session: restartSession)
        check("plumbing: a Stop on a record that never saw its prompt carries its reply",
              hooks == [.reply(restartKey, text: "After the restart.")], "\(hooks)")
        hooks = []
        feed(.userPromptSubmit(prompt: "delegate"), session: restartSession)
        hooks = []
        feed(.stop(lastAssistantMessage: "from inside"), agent: AgentOrigin(id: "a1", type: "Explore"),
             session: restartSession)
        check("plumbing: a subagent's Stop posts nothing", hooks.isEmpty, "\(hooks)")
    }

    private static func transcriptLine(_ object: [String: Any]) -> Data {
        ((try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()) + Data("\n".utf8)
    }

    private static func saidLine(_ text: String, sidechain: Bool = false, stamp: String? = nil) -> Data {
        var object: [String: Any] = ["type": "assistant", "isSidechain": sidechain,
                                     "message": ["content": [["type": "text", "text": text]]]]
        if let stamp { object["timestamp"] = stamp }
        return transcriptLine(object)
    }

    private static func toolLine(sidechain: Bool = false, stamp: String? = nil) -> Data {
        var object: [String: Any] = ["type": "assistant", "isSidechain": sidechain,
                                     "message": ["content": [["type": "tool_use", "id": "c", "name": "Read",
                                                              "input": [String: Any]()]]]]
        if let stamp { object["timestamp"] = stamp }
        return transcriptLine(object)
    }

    private static func append(_ data: Data, to path: String) {
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: Data()) }
        guard let handle = FileHandle(forWritingAtPath: path) else { return }
        handle.seekToEndOfFile()
        handle.write(data)
        try? handle.close()
    }

    /// Mirrors the Remote Machine's _check_transcript_tails, so both readers agree on restarts, partial lines, and rotation.
    private static func checkTranscriptTails() {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vj-selftest-tails-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("tail.jsonl").path
        let key = SessionKey(host: SessionKey.local, sessionId: "s")
        func texts(_ seen: [(SessionKey, [String])]) -> [String] { seen.flatMap { $0.1 } }
        append(saidLine("history") + toolLine(), to: path)
        var tails = TranscriptTails()
        let paths = [key: path]
        check("tails: history is not posted", texts(tails.read(paths)).isEmpty && texts(tails.read(paths)).isEmpty)
        append(saidLine("one") + toolLine(), to: path)
        check("tails: a block a tool call follows is confirmed", texts(tails.read(paths)) == ["one"])
        let line = toolLine()
        append(saidLine("two") + line.prefix(10), to: path)
        let partial = texts(tails.read(paths))
        append(line.dropFirst(10), to: path)
        check("tails: a partial line waits for its end", partial.isEmpty && texts(tails.read(paths)) == ["two"])
        append(saidLine("final") + transcriptLine(["type": "user", "message": ["content": "next prompt"]]) + toolLine()
               + saidLine("inside", sidechain: true) + toolLine(sidechain: true), to: path)
        check("tails: a final answer and a subagent's text are never confirmed", texts(tails.read(paths)).isEmpty)

        var restarted = TranscriptTails()
        _ = restarted.read(paths)
        append(toolLine(), to: path)
        let afterRestart = texts(restarted.read(paths))
        append(saidLine("after restart") + toolLine(), to: path)
        check("tails: a restart starts at the end, so nothing is posted twice",
              afterRestart.isEmpty && texts(restarted.read(paths)) == ["after restart"])

        append(saidLine("pending"), to: path)
        _ = restarted.read(paths)
        let replaced = dir.appendingPathComponent("replaced.jsonl").path
        append(saidLine("rewritten") + toolLine(), to: replaced)
        _ = try? FileManager.default.replaceItemAt(URL(fileURLWithPath: path), withItemAt: URL(fileURLWithPath: replaced))
        append(toolLine(), to: path)
        let rotated = texts(restarted.read(paths))
        append(saidLine("new file") + toolLine(), to: path)
        check("tails: a replaced file starts at its end", rotated.isEmpty && texts(restarted.read(paths)) == ["new file"])
        FileManager.default.createFile(atPath: path, contents: Data())
        let truncated = texts(restarted.read(paths))
        append(saidLine("after truncate") + toolLine(), to: path)
        check("tails: a truncated file starts again", truncated.isEmpty && texts(restarted.read(paths)) == ["after truncate"])

        let later = dir.appendingPathComponent("later.jsonl").path
        let moved = [key: later]
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        var fresh = TranscriptTails(now: { clock })
        let before = texts(fresh.read(moved))
        let old = "2027-01-15T07:55:00.000Z"
        let now = "2027-01-15T08:05:00.000Z"
        append(saidLine("old", stamp: old) + toolLine(stamp: old) + saidLine("no stamp") + toolLine()
               + saidLine("from the first byte", stamp: now) + toolLine(stamp: now), to: later)
        check("tails: a file that did not exist yet is new from its first byte, skipping older and unstamped entries",
              before.isEmpty && texts(fresh.read(moved)) == ["from the first byte"])
        _ = fresh.read([:])
        append(saidLine("unwatched") + toolLine(), to: later)
        check("tails: a session that leaves the list starts over at the end", texts(fresh.read(moved)).isEmpty)

        let history = dir.appendingPathComponent("history.jsonl").path
        append(saidLine("before", stamp: old) + toolLine(stamp: old) + saidLine("no stamp") + toolLine(),
               to: history)
        var oldTail = TranscriptTails(now: { clock })
        check("tails: a new file holding only older and unstamped entries posts nothing",
              texts(oldTail.read([key: history])).isEmpty)

        let capPath = dir.appendingPathComponent("cap.jsonl").path
        FileManager.default.createFile(atPath: capPath, contents: Data())
        var capped = TranscriptTails()
        let capPaths = [key: capPath]
        _ = capped.read(capPaths)
        let savedCap = TranscriptTails.readCap
        TranscriptTails.readCap = 32
        append(saidLine("capped") + toolLine(), to: capPath)
        var cappedTexts = texts(capped.read(capPaths))
        let firstCapped = cappedTexts
        cappedTexts += texts(capped.read(capPaths))
        for _ in 0..<60 where cappedTexts.isEmpty {
            cappedTexts += texts(capped.read(capPaths))
        }
        TranscriptTails.readCap = savedCap
        check("tails: one read is capped and the next resumes where it stopped",
              firstCapped.isEmpty && cappedTexts == ["capped"], "\(firstCapped) \(cappedTexts)")
    }

    /// One progress post is out at a time; blocks that queue behind an unanswered one merge, and a reply
    /// flushes them ahead of itself.
    private static func checkProgressLane() {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vj-selftest-progress-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("t.jsonl").path
        FileManager.default.createFile(atPath: path, contents: Data())
        let store = SessionStore(engine: Engine(path: "/nonexistent"))
        let recorder = ConversationTransport()
        let log = ConversationLog()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let bridge = TelegramBridge(store: store, supportDir: dir.appendingPathComponent("support"), isEnabled: { true },
                                    transport: recorder, clock: { now }, log: { log.append($0) })
        bridge.start()
        let sid = "5e0c1a2b-0000-4000-8000-000000000027"
        let key = SessionKey(host: SessionKey.local, sessionId: sid)
        func hook(_ kind: HookEventKind) {
            let event = HookEvent(sessionId: sid, cwd: "/tmp/progress", transcriptPath: path, permissionMode: nil, kind: kind)
            store.apply(HookRequest(source: HookSource(iterm: "test"), event: event, receivedAt: now))
        }
        hook(.sessionStart(source: "startup"))
        bridge.handle(.live)
        for reply in [TelegramReply(threadId: 55), TelegramReply(messageId: 98), TelegramReply(messageId: 99), TelegramReply()] {
            for op in recorder.take() { bridge.finish(op, .ok(reply)) }
        }
        _ = recorder.take()
        func posts(_ ops: [TopicOp]) -> [MessagePost] {
            ops.compactMap { if case .postMessage(_, _, let post) = $0 { return post } else { return nil } }
        }
        append(saidLine("**A**") + toolLine(), to: path)
        bridge.tickTranscripts()
        let first = recorder.take()
        check("progress: a confirmed block posts silently, rendered, replying to nothing",
              posts(first).map { [$0.parts, [String($0.silent)], [String(describing: $0.replyTo)]] }
                == [[["<b>A</b>"], ["true"], ["nil"]]], "\(posts(first))")
        append(saidLine("B") + toolLine(), to: path)
        bridge.tickTranscripts()
        append(saidLine("C") + toolLine(), to: path)
        bridge.tickTranscripts()
        check("progress: blocks wait while the last post is unanswered", posts(recorder.take()).isEmpty)
        for op in first { bridge.finish(op, .ok(TelegramReply(messageId: 120))) }
        let merged = recorder.take()
        check("progress: blocks that queued go as one merged post",
              posts(merged).map(\.parts) == [TelegramHTML.parts("B\n\nC")], "\(posts(merged))")
        append(saidLine("D") + toolLine() + saidLine("Done."), to: path)
        bridge.tickTranscripts()
        hook(.stop(lastAssistantMessage: "Done."))
        bridge.handle(.telegram(.reply(key, text: "Done.")))
        let ending = posts(recorder.take())
        check("progress: unsent progress is queued ahead of the reply that ends its turn",
              ending.map { [$0.parts.joined(), String($0.silent)] } == [["D", "true"], ["Done.", "false"]], "\(ending)")
        check("progress: the log counts blocks and never carries their text",
              log.all.contains("tg progress 5e0c1a2b blocks=1") && log.all.contains("tg progress 5e0c1a2b blocks=2")
                && !log.all.joined().contains("Done.") && !log.all.joined().contains("<b>A</b>"), "\(log.all)")
    }

    private static func checkProgressReply() {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vj-selftest-progress-reply-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("t.jsonl").path
        FileManager.default.createFile(atPath: path, contents: Data())
        let store = SessionStore(engine: Engine(path: "/nonexistent"))
        let recorder = ConversationTransport()
        let log = ConversationLog()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let bridge = TelegramBridge(store: store, supportDir: dir.appendingPathComponent("support"), isEnabled: { true },
                                    transport: recorder, clock: { now }, log: { log.append($0) })
        bridge.start()
        let sid = "5e0c1a2b-0000-4000-8000-000000000028"
        let key = SessionKey(host: SessionKey.local, sessionId: sid)
        func hook(_ kind: HookEventKind) {
            let event = HookEvent(sessionId: sid, cwd: "/tmp/progress", transcriptPath: path, permissionMode: nil, kind: kind)
            store.apply(HookRequest(source: HookSource(iterm: "test"), event: event, receivedAt: now))
        }
        func posts(_ ops: [TopicOp]) -> [MessagePost] {
            ops.compactMap { if case .postMessage(_, _, let post) = $0 { return post } else { return nil } }
        }
        func deletes(_ ops: [TopicOp]) -> [Int] {
            ops.compactMap { if case .deleteMessage(_, let messageId) = $0 { return messageId } else { return nil } }
        }
        hook(.sessionStart(source: "startup"))
        bridge.handle(.live)
        for reply in [TelegramReply(threadId: 55), TelegramReply(messageId: 98), TelegramReply(messageId: 99), TelegramReply()] {
            for op in recorder.take() { bridge.finish(op, .ok(reply)) }
        }
        _ = recorder.take()

        append(saidLine("**Final**") + toolLine(), to: path)
        bridge.tickTranscripts()
        let progress = recorder.take()
        for op in progress { bridge.finish(op, .ok(TelegramReply(messageId: 700))) }
        _ = recorder.take()
        hook(.stop(lastAssistantMessage: " **Final** "))
        bridge.handle(.telegram(.reply(key, text: " **Final** ")))
        let duplicate = recorder.take()
        check("progress reply: a posted block with the reply's text is deleted and the reply sounds once",
              deletes(duplicate) == [700] && posts(duplicate).map { [$0.parts.joined(), String($0.silent)] }
                == [["<b>Final</b>", "false"]], "\(duplicate)")

        append(saidLine("Unsent") + toolLine(), to: path)
        bridge.handle(.telegram(.reply(key, text: "Unsent")))
        let pendingMatch = recorder.take()
        check("progress reply: an unsent progress post with the reply's text is dropped",
              deletes(pendingMatch).isEmpty
                && posts(pendingMatch).map { [$0.parts.joined(), String($0.silent)] } == [["Unsent", "false"]],
              "\(pendingMatch)")

        append(saidLine("Kept") + toolLine() + saidLine("Dropped") + toolLine(), to: path)
        bridge.handle(.telegram(.reply(key, text: "Dropped")))
        let merged = recorder.take()
        check("progress reply: the turn's unsent progress is queued merged ahead of the reply",
              posts(merged).map { [$0.parts.joined(), String($0.silent)] }
                == [[TelegramHTML.parts("Kept").joined(), "true"], ["Dropped", "false"]]
                && posts(merged).map(\.priority) == [.progress, .reply], "\(merged)")

        hook(.sessionEnd(reason: "other"))
        bridge.handle(.live)
        hook(.sessionStart(source: "resume"))
        bridge.handle(.live)
        _ = recorder.take()
        append(saidLine("Dropped") + toolLine(), to: path)
        bridge.tickTranscripts()
        let afterEnd = posts(recorder.take())
        check("progress reply: ending the session clears the reply text and progress state",
              afterEnd.map { $0.parts.joined() } == ["Dropped"], "\(afterEnd)")
    }

    /// The queue's own order for one topic's messages, as the Remote Machine bridge's outbox keeps it.
    private static func checkTopicOrder() {
        let key = SessionKey(host: SessionKey.local, sessionId: "7ff3a8bb-0000-4000-8000-000000000029")
        let otherKey = SessionKey(host: SessionKey.local, sessionId: "32acf1f0-0000-4000-8000-000000000030")
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func post(_ key: SessionKey, _ thread: Int, _ text: String, _ priority: TelegramPriority, _ sequence: Int) -> TelegramOp {
            TopicOp.postMessage(key, threadId: thread, post: MessagePost(parts: [text], silent: priority == .progress,
                                                                         html: true, priority: priority, sequence: sequence))
                .telegramOp(chatId: -100) { _ in }
        }
        func drain(_ box: inout TelegramOutbox, from: Date) -> [String] {
            var order: [String] = []
            var at = from
            while order.count < 8 {
                switch box.next(now: at) {
                case .send(let entry):
                    order.append(entry.op.key)
                    for _ in entry.from..<entry.op.calls.count {
                        box.recordCall(now: at, statusTopic: entry.op.statusTopic, paced: entry.op.paced)
                    }
                    box.succeeded(entry.op)
                    at = at.addingTimeInterval(1.1)
                case .wait(let until):
                    at = max(until, at.addingTimeInterval(0.1))
                case .idle:
                    return order
                }
            }
            return order
        }

        let progress = post(key, 1592, "Checking the log.", .progress, 1)
        let otherReply = post(otherKey, 1329, "Other answer.", .reply, 2)
        let reply = post(key, 1592, "Done.", .reply, 3)
        var calm = TelegramOutbox()
        for op in [progress, otherReply, reply] { calm.put(op, now: start) }
        let calmOrder = drain(&calm, from: start)
        check("topic order: a block queued before its topic's answer posts first when the window has room for both",
              calmOrder == [otherReply.key, progress.key, reply.key], "\(calmOrder)")

        var full = TelegramOutbox()
        let cap = TelegramOutbox.budget - TelegramOutbox.askReserve
        for _ in 0..<(cap - 1) { full.recordCall(now: start, statusTopic: nil, paced: true) }
        full.put(progress, now: start)
        full.put(reply, now: start)
        let fullOrder = drain(&full, from: start.addingTimeInterval(1.1))
        check("topic order: with room for one more call, the answer takes it ahead of its topic's queued block",
              fullOrder == [reply.key, progress.key], "\(fullOrder)")

        let reaction = TopicOp.notice(key, threadId: 1592, replyTo: 1640, reply: .delivered, id: 1)
            .telegramOp(chatId: -100) { _ in }
        let laterOther = post(otherKey, 1329, "Other answer.", .reply, 5)
        let answer = post(key, 1592, "Answer.", .reply, 6)
        var acks = TelegramOutbox()
        for op in [reaction, laterOther, answer] { acks.put(op, now: start) }
        let ackOrder = drain(&acks, from: start)
        check("topic order: a delivered prompt's reaction goes ahead of its answer and of answers queued after it",
              ackOrder == [reaction.key, laterOther.key, answer.key], "\(ackOrder)")

        let block = post(key, 1592, "Reading the log.", .progress, 4)
        var roomy = TelegramOutbox()
        for op in [block, reaction, answer] { roomy.put(op, now: start) }
        let roomyOrder = drain(&roomy, from: start)
        check("topic order: a reaction waits behind its topic's queued block when the window has room for both",
              roomyOrder == [block.key, reaction.key, answer.key], "\(roomyOrder)")
        var tight = TelegramOutbox()
        for _ in 0..<(cap - 1) { tight.recordCall(now: start, statusTopic: nil, paced: true) }
        for op in [block, reaction, answer] { tight.put(op, now: start) }
        let tightOrder = drain(&tight, from: start.addingTimeInterval(1.1))
        check("topic order: with room for one more call, a reaction takes it ahead of its topic's queued block",
              tightOrder == [reaction.key, block.key, answer.key], "\(tightOrder)")

        let ask = TopicOp.ask(.post(key, threadId: 1592, part: AskPart(ask: UUID(), index: 0), text: "Allow?",
                                    keyboard: [])).telegramOp(chatId: -100) { _ in }
        let echo = post(key, 1592, "check the config", .reply, 7)
        var asks = TelegramOutbox()
        for op in [block, ask] { asks.put(op, now: start) }
        let askOrder = drain(&asks, from: start)
        check("topic order: an ask goes ahead of its topic's queued block even when the window has room for both",
              askOrder == [ask.key, block.key], "\(askOrder)")
        var echoed = TelegramOutbox()
        for op in [echo, block, ask] { echoed.put(op, now: start) }
        let echoOrder = drain(&echoed, from: start)
        check("topic order: an ask waits behind its topic's prompt echo, then passes the queued block",
              echoOrder == [echo.key, ask.key, block.key], "\(echoOrder)")

        let opening = TopicOp.postOpening(key, threadId: 1592, text: "opening", complete: true)
            .telegramOp(chatId: -100) { _ in }
        let status = TopicOp.postStatus(key, threadId: 1592, text: "status").telegramOp(chatId: -100) { _ in }
        var fresh = TelegramOutbox()
        for op in [opening, status, answer] { fresh.put(op, now: start) }
        let freshOrder = drain(&fresh, from: start)
        check("topic order: a topic's opening and status post ahead of a message queued after them",
              freshOrder == [opening.key, status.key, answer.key], "\(freshOrder)")

        var backoff = TelegramOutbox()
        backoff.put(progress, now: start)
        if case .send(let sentBlock) = backoff.next(now: start) {
            backoff.put(reply, now: start)
            if case .send(let sentReply) = backoff.next(now: start) {
                backoff.requeue(sentBlock, from: 0, at: start, attempts: 1)
                backoff.requeue(sentReply, from: 0, at: start.addingTimeInterval(30), attempts: 1)
            }
        }
        backoff.put(otherReply, now: start)
        let backoffOrder = drain(&backoff, from: start)
        check("topic order: a post backing off out of its topic's turn holds no other topic's post",
              backoffOrder == [otherReply.key, progress.key, reply.key], "\(backoffOrder)")

        let split = TopicOp.postMessage(key, threadId: 1592, post: MessagePost(
            parts: ["p1", "p2", "p3"], silent: true, html: true, priority: .progress, sequence: 8))
            .telegramOp(chatId: -100) { _ in }
        let after = post(key, 1592, "After.", .reply, 9)
        var parts = TelegramOutbox()
        for _ in 0..<(cap - 4) { parts.recordCall(now: start, statusTopic: nil, paced: true) }
        parts.put(split, now: start)
        let resume = start.addingTimeInterval(1.1)
        if case .send(let first) = parts.next(now: resume) {
            parts.recordCall(now: resume, statusTopic: nil, paced: true)
            parts.requeue(first, from: 1, at: resume, attempts: 0)
        }
        parts.put(after, now: resume)
        let partsOrder = drain(&parts, from: resume.addingTimeInterval(1.1))
        check("topic order: a post passes a split block only when the window lacks room for the block's rest",
              partsOrder == [split.key, after.key], "\(partsOrder)")
    }

    private static func checkTranscriptsDisabled() {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vj-selftest-disabled-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("t.jsonl").path
        FileManager.default.createFile(atPath: path, contents: Data())
        let store = SessionStore(engine: Engine(path: "/nonexistent"))
        let recorder = ConversationTransport()
        let log = ConversationLog()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var enabled = true
        let bridge = TelegramBridge(store: store, supportDir: dir.appendingPathComponent("support"),
                                    isEnabled: { enabled }, transport: recorder, clock: { now }, log: { log.append($0) })
        bridge.start()
        let sid = "5e0c1a2b-0000-4000-8000-000000000029"
        let event = HookEvent(sessionId: sid, cwd: "/tmp/disabled", transcriptPath: path, permissionMode: nil,
                              kind: .sessionStart(source: "startup"))
        store.apply(HookRequest(source: HookSource(iterm: "test"), event: event, receivedAt: now))
        bridge.handle(.live)
        for reply in [TelegramReply(threadId: 55), TelegramReply(messageId: 98), TelegramReply(messageId: 99), TelegramReply()] {
            for op in recorder.take() { bridge.finish(op, .ok(reply)) }
        }
        _ = recorder.take()
        func posts(_ ops: [TopicOp]) -> [MessagePost] {
            ops.compactMap { if case .postMessage(_, let thread, let post) = $0, thread == 55 { return post } else { return nil } }
        }
        enabled = false
        append(saidLine("stale") + toolLine(), to: path)
        bridge.tickTranscripts()
        enabled = true
        bridge.tickTranscripts()
        check("transcripts: re-enabling starts at the end of the file, not with blocks from while disabled",
              posts(recorder.take()).isEmpty)
        append(saidLine("fresh") + toolLine(), to: path)
        bridge.tickTranscripts()
        check("transcripts: a block appended after re-enabling posts", posts(recorder.take()).map(\.parts) == [["fresh"]])
    }

    private static func checkLinkPreviewsOff() {
        let key = SessionKey(host: SessionKey.local, sessionId: "s")
        let post = MessagePost(parts: ["a"], silent: true, html: true, priority: .reply, sequence: 1)
        let ops: [TopicOp] = [.postMessage(key, threadId: 5, post: post), .editStatus(key, threadId: 5, messageId: 9, text: "s"),
                              .postStatus(key, threadId: 5, text: "s"), .pinStatus(key, messageId: 9),
                              .notice(key, threadId: 5, replyTo: 3, reply: .queued, id: 1)]
        let seen = ops.flatMap { $0.calls(chatId: -100) }.map { call -> String in
            let fields = (try? JSONSerialization.jsonObject(with: call.body)) as? [String: Any]
            let off = (fields?["link_preview_options"] as? [String: Any])?["is_disabled"] as? Bool
            return "\(call.method) \(off.map(String.init) ?? "-")"
        }
        check("every sendMessage and editMessageText turns link previews off",
              seen == ["sendMessage true", "editMessageText true", "sendMessage true", "pinChatMessage -", "sendMessage true"],
              "\(seen)")
    }

    private static func checkTelegramBridgeMessages() {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vj-selftest-conversation-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SessionStore(engine: Engine(path: "/nonexistent"))
        let recorder = ConversationTransport()
        let log = ConversationLog()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let bridge = TelegramBridge(store: store, supportDir: dir, isEnabled: { true },
                                    transport: recorder, clock: { now }, log: { log.append($0) })
        bridge.start()

        let sid = "99f2544e-fb61-4cc9-811d-6f6f217ab16b"
        let key = SessionKey(host: SessionKey.local, sessionId: sid)
        func hook(_ kind: HookEventKind) {
            let event = HookEvent(sessionId: sid, cwd: "/tmp/conversation", transcriptPath: "/tmp/x.jsonl",
                                  permissionMode: nil, kind: kind)
            store.apply(HookRequest(source: HookSource(iterm: "test"), event: event, receivedAt: now))
        }
        hook(.sessionStart(source: "startup"))
        bridge.handle(.live)
        let create = recorder.take().first
        guard let create else { check("messages: the topic is created", false); return }
        bridge.finish(create, .ok(TelegramReply(threadId: 55)))
        let opening = recorder.take().first
        guard let opening else { check("messages: the opening is posted", false); return }
        bridge.finish(opening, .ok(TelegramReply(messageId: 98)))
        let status = recorder.take().first
        guard let status else { check("messages: the status is posted", false); return }
        bridge.finish(status, .ok(TelegramReply(messageId: 99)))
        let pin = recorder.take().first
        guard let pin else { check("messages: the status is pinned", false); return }
        bridge.finish(pin, .ok(TelegramReply()))
        check("messages: the topic rests with nothing queued", recorder.take().isEmpty)

        // Echo before reply, both at reply priority so a status edit cannot overtake them.
        bridge.handle(.telegram(.prompt(key, text: "hello", raw: "hello")))
        let echoOp = recorder.take().first
        let helloEcho = PromptEchoes.htmlParts("hello")
        check("messages: a prompt posts one silent echo",
              echoOp == .postMessage(key, threadId: 55,
                                     post: MessagePost(parts: helloEcho, silent: true, html: true,
                                                       priority: .reply, sequence: 1)),
              "\(String(describing: echoOp))")
        let echoCalls = echoOp?.calls(chatId: -100) ?? []
        let echoFields = echoCalls.first.flatMap { (try? JSONSerialization.jsonObject(with: $0.body)) as? [String: Any] } ?? [:]
        check("messages: the echo quotes the prompt behind a header, silent, HTML",
              echoFields["text"] as? String == "<b>Your prompt</b>\n<blockquote expandable>hello</blockquote>"
                && echoFields["disable_notification"] as? Bool == true
                && echoFields["parse_mode"] as? String == "HTML"
                && (echoFields["message_thread_id"] as? NSNumber)?.intValue == 55,
              "\(echoFields)")
        if let echoOp { bridge.finish(echoOp, .ok(TelegramReply(messageId: 101))) }
        check("messages: the echo is logged without its text",
              log.all.contains("tg message post 99f2544e thread=55 parts=1 silent")
                && !log.all.joined().contains("hello"), "\(log.all)")

        bridge.handle(.telegram(.reply(key, text: "**PONG-A**")))
        let replyOp = recorder.take().first
        check("messages: a reply posts one sounding HTML message",
              replyOp == .postMessage(key, threadId: 55,
                                      post: MessagePost(parts: ["<b>PONG-A</b>"], silent: false, html: true,
                                                        priority: .reply, sequence: 2)),
              "\(String(describing: replyOp))")
        let replyCalls = replyOp?.calls(chatId: -100) ?? []
        let replyFields = replyCalls.first.flatMap { (try? JSONSerialization.jsonObject(with: $0.body)) as? [String: Any] } ?? [:]
        check("messages: the reply is HTML with no silent flag",
              replyFields["parse_mode"] as? String == "HTML"
                && replyFields["disable_notification"] == nil
                && replyFields["text"] as? String == "<b>PONG-A</b>", "\(replyFields)")
        if let replyOp { bridge.finish(replyOp, .ok(TelegramReply(messageId: 102))) }
        check("messages: the reply is logged without its text",
              log.all.contains("tg message post 99f2544e thread=55 parts=1") && !log.all.joined().contains("PONG-A"),
              "\(log.all)")

        // A long reply is one op whose calls keep the parts in order.
        let long = (1...3).map { "Paragraph \($0): " + String(repeating: "word ", count: 900) }.joined(separator: "\n\n")
        let parts = TelegramHTML.parts(long)
        check("messages: a long reply splits into several parts", parts.count >= 2, "\(parts.count)")
        bridge.handle(.telegram(.reply(key, text: long)))
        let longOp = recorder.take().first
        let longCalls = longOp?.calls(chatId: -100) ?? []
        let longTexts = longCalls.compactMap {
            ((try? JSONSerialization.jsonObject(with: $0.body)) as? [String: Any])?["text"] as? String
        }
        check("messages: the parts are sent in order in one op",
              longTexts == parts && longOp?.queuePriority == .reply, "\(longTexts.count) calls")
        if let longOp { bridge.finish(longOp, .ok(TelegramReply())) }

        // The queue itself keeps the echo ahead of the reply and both ahead of a status edit.
        var box = TelegramOutbox()
        let echoPost = MessagePost(parts: helloEcho, silent: true, html: true, priority: .reply, sequence: 1)
        let replyPost = MessagePost(parts: ["<b>PONG-A</b>"], silent: false, html: true, priority: .reply, sequence: 2)
        let queueEcho = TopicOp.postMessage(key, threadId: 55, post: echoPost).telegramOp(chatId: -100) { _ in }
        let queueReply = TopicOp.postMessage(key, threadId: 55, post: replyPost).telegramOp(chatId: -100) { _ in }
        let queueStatus = TopicOp.postStatus(key, threadId: 55, text: "done").telegramOp(chatId: -100) { _ in }
        box.put(queueEcho, now: now)
        box.put(queueReply, now: now)
        box.put(queueStatus, now: now)
        var order: [String] = []
        var at = now
        for _ in 0..<3 {
            guard case .send(let entry) = box.next(now: at) else { break }
            order.append(entry.op.key)
            for _ in entry.from..<entry.op.calls.count { box.recordCall(now: at, statusTopic: entry.op.statusTopic, paced: entry.op.paced) }
            box.succeeded(entry.op)
            at = at.addingTimeInterval(1.1)
        }
        check("messages: the queue sends the echo, then the reply, then the status",
              order == [queueEcho.key, queueReply.key, queueStatus.key], "\(order)")

        // One-liners. A reply already said the session waits, so the idle line is only for a turn
        // that ended without one, and only once per turn.
        bridge.handle(.telegram(.notification(key, type: "idle_prompt")))
        check("messages: an idle notification after a reply posts nothing", recorder.take().isEmpty,
              "\(recorder.take())")
        bridge.handle(.telegram(.notification(key, type: "idle_prompt")))
        check("messages: a second idle notification in the same turn posts nothing", recorder.take().isEmpty,
              "\(recorder.take())")

        bridge.handle(.telegram(.prompt(key, text: "interrupted", raw: "interrupted")))
        if let echo = recorder.take().first { bridge.finish(echo, .ok(TelegramReply())) }
        bridge.handle(.telegram(.notification(key, type: "idle_prompt")))
        let idle = recorder.take().first
        check("messages: an idle notification in a turn with no reply is one sounding line",
              idle == .postMessage(key, threadId: 55,
                                   post: MessagePost(parts: ["⏳ Waiting for your input"], silent: false, html: false,
                                                     priority: .notice, sequence: 5)),
              "\(String(describing: idle))")
        if let idle { bridge.finish(idle, .ok(TelegramReply())) }
        bridge.handle(.telegram(.notification(key, type: "idle_prompt")))
        check("messages: the idle line posts at most once per turn", recorder.take().isEmpty,
              "\(recorder.take())")

        bridge.handle(.telegram(.failure(key, kind: "rate_limit")))
        let failure = recorder.take().first
        check("messages: a failure is one sounding line with the kind only",
              failure == .postMessage(key, threadId: 55,
                                      post: MessagePost(parts: ["⚠️ Error: rate_limit"], silent: false, html: false,
                                                        priority: .notice, sequence: 6)),
              "\(String(describing: failure))")
        if let failure { bridge.finish(failure, .ok(TelegramReply())) }

        bridge.handle(.telegram(.compacting(key, started: true)))
        let started = recorder.take().first
        check("messages: compaction start is silent",
              started == .postMessage(key, threadId: 55,
                                      post: MessagePost(parts: ["🗜 Compacting the conversation"], silent: true,
                                                        html: false, priority: .notice, sequence: 7)),
              "\(String(describing: started))")
        if let started { bridge.finish(started, .ok(TelegramReply())) }

        bridge.handle(.telegram(.compacting(key, started: false)))
        let ended = recorder.take().first
        check("messages: compaction end is silent",
              ended == .postMessage(key, threadId: 55,
                                    post: MessagePost(parts: ["✅ Compaction finished"], silent: true,
                                                      html: false, priority: .notice, sequence: 8)),
              "\(String(describing: ended))")
        if let ended { bridge.finish(ended, .ok(TelegramReply())) }

        check("messages: no reply or prompt text reaches the log",
              !log.all.joined().contains("PONG-A") && !log.all.joined().contains("hello")
                && !log.all.joined().contains("Paragraph"), "\(log.all)")

        // The echo-skip set drops the prompt the bridge itself delivered.
        bridge.rememberPrompt("hello", message: 7, for: key, at: now)
        bridge.handle(.telegram(.prompt(key, text: "hello", raw: "hello")))
        check("messages: a delivered prompt is not echoed", recorder.take().isEmpty)
        check("messages: the skipped echo is logged", log.all.last == "tg echo skipped 99f2544e", "\(log.all)")

        // A message that arrives before the topic exists waits for the opening and the status.
        let earlyDir = dir.appendingPathComponent("early")
        let earlyRecorder = ConversationTransport()
        let earlyLog = ConversationLog()
        let earlyStore = SessionStore(engine: Engine(path: "/nonexistent"))
        let early = TelegramBridge(store: earlyStore, supportDir: earlyDir, isEnabled: { true },
                                   transport: earlyRecorder, clock: { now }, log: { earlyLog.append($0) })
        early.start()
        let earlySid = "aaf2544e-fb61-4cc9-811d-6f6f217ab16b"
        let earlyKey = SessionKey(host: SessionKey.local, sessionId: earlySid)
        early.handle(.telegram(.prompt(earlyKey, text: "early", raw: "early")))
        check("messages: a prompt with no topic yet waits", earlyRecorder.take().isEmpty)
        let earlyEvent = HookEvent(sessionId: earlySid, cwd: "/tmp/early", transcriptPath: "/tmp/e.jsonl",
                                   permissionMode: nil, kind: .sessionStart(source: "startup"))
        earlyStore.apply(HookRequest(source: HookSource(iterm: "test"), event: earlyEvent, receivedAt: now))
        early.handle(.live)
        let earlyCreate = earlyRecorder.take().first
        guard let earlyCreate else { check("messages: the early topic is created", false); return }
        early.finish(earlyCreate, .ok(TelegramReply(threadId: 77)))
        let earlyOpening = earlyRecorder.take().first
        check("messages: the held prompt waits for the opening",
              earlyOpening?.kind == .opening, "\(String(describing: earlyOpening))")
        guard let earlyOpening else { return }
        early.finish(earlyOpening, .ok(TelegramReply(messageId: 201)))
        let earlyStatus = earlyRecorder.take().first
        check("messages: the opening is followed by the status",
              earlyStatus?.kind == .status, "\(String(describing: earlyStatus))")
        guard let earlyStatus else { return }
        early.finish(earlyStatus, .ok(TelegramReply(messageId: 202)))
        let afterStatus = earlyRecorder.take()
        check("messages: the pin comes before the held prompt",
              afterStatus.map(\.kind) == [.pin, .message], "\(afterStatus.map(\.kind))")
        check("messages: the held prompt flushes after the status is pinned",
              afterStatus.last == .postMessage(earlyKey, threadId: 77,
                                               post: MessagePost(parts: PromptEchoes.htmlParts("early"),
                                                                 silent: true, html: true,
                                                                 priority: .reply, sequence: 1)),
              "\(String(describing: afterStatus.last))")
    }

    /// A message that finds its topic deleted is not lost: it waits for the recreated topic and goes
    /// out there after the opening and the status, ahead of anything that arrived after it.
    private static func checkTelegramMessageRequeue() {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vj-selftest-requeue-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SessionStore(engine: Engine(path: "/nonexistent"))
        let recorder = ConversationTransport()
        let log = ConversationLog()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let bridge = TelegramBridge(store: store, supportDir: dir, isEnabled: { true },
                                    transport: recorder, clock: { now }, log: { log.append($0) })
        bridge.start()
        let sid = "bbf2544e-fb61-4cc9-811d-6f6f217ab16b"
        let key = SessionKey(host: SessionKey.local, sessionId: sid)
        let event = HookEvent(sessionId: sid, cwd: "/tmp/requeue", transcriptPath: "/tmp/r.jsonl",
                              permissionMode: nil, kind: .sessionStart(source: "startup"))
        store.apply(HookRequest(source: HookSource(iterm: "test"), event: event, receivedAt: now))
        bridge.handle(.live)

        /// Answers the create, opening, status, and pin, and returns what the bridge sends after the pin.
        func openTopic(thread: Int, firstMessage: Int, planned: [TopicOp]? = nil) -> [TopicOp] {
            guard let create = (planned ?? recorder.take()).first(where: { $0.kind == .create }) else { return [] }
            bridge.finish(create, .ok(TelegramReply(threadId: thread)))
            guard let opening = recorder.take().first else { return [] }
            bridge.finish(opening, .ok(TelegramReply(messageId: firstMessage)))
            guard let status = recorder.take().first else { return [] }
            bridge.finish(status, .ok(TelegramReply(messageId: firstMessage + 1)))
            let afterStatus = recorder.take()
            guard let pin = afterStatus.first(where: { $0.kind == .pin }) else { return afterStatus }
            bridge.finish(pin, .ok(TelegramReply()))
            return afterStatus.filter { $0.kind != .pin } + recorder.take()
        }
        _ = openTopic(thread: 55, firstMessage: 98)

        bridge.handle(.telegram(.prompt(key, text: "first", raw: "first")))
        bridge.handle(.telegram(.reply(key, text: "second")))
        let sent = recorder.take().filter { $0.kind == .message }
        guard sent.count == 2 else { check("requeue: the echo and the reply go out", false, "\(sent)"); return }
        let echoPost = MessagePost(parts: PromptEchoes.htmlParts("first"), silent: true, html: true,
                                   priority: .reply, sequence: 1)
        let replyPost = MessagePost(parts: ["second"], silent: false, html: true, priority: .reply, sequence: 2)

        bridge.finish(sent[0], .threadGone)
        check("requeue: a message that finds its topic gone drops the record", bridge.map[key] == nil)
        check("requeue: the requeue is logged without text",
              log.all.contains("tg message requeued bbf2544e") && !log.all.joined().contains("first"), "\(log.all)")
        let resent = openTopic(thread: 56, firstMessage: 200)
        check("requeue: the gone message waits for the recreated topic's opening and status",
              resent == [.postMessage(key, threadId: 56, post: echoPost)], "\(resent)")

        bridge.finish(sent[1], .threadGone)
        check("requeue: a gone answer about the old thread keeps the recreated topic",
              bridge.map[key]?.threadId == 56, "\(String(describing: bridge.map[key]))")
        check("requeue: the later message goes to the recreated topic",
              recorder.take() == [.postMessage(key, threadId: 56, post: replyPost)])

        bridge.handle(.telegram(.prompt(key, text: "third", raw: "third")))
        let third = recorder.take().filter { $0.kind == .message }
        guard third.count == 1 else { check("requeue: two queued messages keep their order", false, "\(third)"); return }
        bridge.finish(third[0], .threadGone)
        bridge.handle(.telegram(.reply(key, text: "fourth")))
        let recreating = recorder.take()
        check("requeue: nothing is sent while the topic is being recreated",
              recreating.allSatisfy { $0.kind != .message }, "\(recreating)")
        let ordered = openTopic(thread: 57, firstMessage: 300, planned: recreating).compactMap { op -> Int? in
            if case .postMessage(_, let thread, let post) = op, thread == 57 { return post.sequence }
            return nil
        }
        check("requeue: the gone message goes out before the one that arrived after it", ordered == [3, 4], "\(ordered)")
    }

    /// `claude -p` ends right after its reply: the echo, the reply, and SessionEnd all arrive before the topic
    /// exists. The ops are answered in TelegramOutbox order, leading priority first, so a close planned at
    /// its lifecycle priority would overtake the status and the messages.
    private static func checkTelegramQuickSession() {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vj-selftest-quick-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SessionStore(engine: Engine(path: "/nonexistent"))
        let recorder = ConversationTransport()
        let log = ConversationLog()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let bridge = TelegramBridge(store: store, supportDir: dir, isEnabled: { true },
                                    transport: recorder, clock: { now }, log: { log.append($0) })
        bridge.start()
        let sid = "ccf2544e-fb61-4cc9-811d-6f6f217ab16b"
        let key = SessionKey(host: SessionKey.local, sessionId: sid)
        func apply(_ kind: HookEventKind) {
            let event = HookEvent(sessionId: sid, cwd: "/tmp/quick", transcriptPath: "/tmp/q.jsonl",
                                  permissionMode: nil, kind: kind)
            store.apply(HookRequest(source: HookSource(iterm: "test"), event: event, receivedAt: now))
        }
        apply(.sessionStart(source: "startup"))
        bridge.handle(.live)
        bridge.handle(.telegram(.prompt(key, text: "Reply PONG", raw: "Reply PONG")))
        bridge.handle(.telegram(.reply(key, text: "PONG")))
        apply(.sessionEnd(reason: "other"))
        bridge.handle(.live)

        var queue = recorder.take()
        var sent: [String] = []
        while sent.count < 20, let next = queue.enumerated().min(by: {
            ($0.element.queuePriority, $0.offset) < ($1.element.queuePriority, $1.offset)
        }) {
            queue.remove(at: next.offset)
            let op = next.element
            switch op {
            case .create: bridge.finish(op, .ok(TelegramReply(threadId: 88)))
            case .postOpening: bridge.finish(op, .ok(TelegramReply(messageId: 400)))
            case .postStatus: bridge.finish(op, .ok(TelegramReply(messageId: 401)))
            default: bridge.finish(op, .ok(TelegramReply()))
            }
            if case .postMessage(_, _, let post) = op {
                sent.append(post.silent ? "echo" : "reply")
            } else {
                sent.append(op.kind.rawValue)
            }
            queue += recorder.take()
        }
        check("quick session: the topic gets the opening, status, echo, reply, and pin before the close",
              sent == ["create", "opening", "status", "echo", "reply", "pin", "close"], "\(sent)")
        check("quick session: the topic ends closed", bridge.map[key]?.state == .ended,
              "\(String(describing: bridge.map[key]))")
        check("quick session: no held message is skipped", !log.all.contains { $0.contains("skipped") }, "\(log.all)")
    }

    private static func checkCloseWaits() {
        let key = SessionKey(host: SessionKey.local, sessionId: "ddf2544e-fb61-4cc9-811d-6f6f217ab16b")
        let opening = TopicOpening(version: nil, model: nil, effort: nil, path: "/tmp")
        let ended = TopicView(title: "t", state: .ended, statusText: "ended", opening: opening)
        func record(opening: OpeningWork?, status: Int?) -> TopicMap {
            TopicMap(records: [key: TopicRecord(threadId: 9, title: "t", state: .open, updatedAt: Date(),
                                                statusMessageId: status, statusText: status.map { _ in "done" },
                                                opening: opening)])
        }
        let close = TopicOp.close(key, threadId: 9, state: .ended)
        let owedOpening = TopicPlan.diff(views: [key: ended], map: record(opening: .owed, status: nil), inflight: [])
        check("close waits: an owed opening is posted, not the close",
              owedOpening == [.postOpening(key, threadId: 9, text: opening.text, complete: false)], "\(owedOpening)")
        let owedStatus = TopicPlan.diff(views: [key: ended], map: record(opening: nil, status: nil), inflight: [])
        check("close waits: a missing status is posted, not the close",
              owedStatus == [.postStatus(key, threadId: 9, text: "ended")], "\(owedStatus)")
        let settled = record(opening: .awaitingFill(messageId: 3), status: 4)
        check("close waits: an owed message holds the close",
              TopicPlan.diff(views: [key: ended], map: settled, inflight: [], owed: [key]).isEmpty)
        check("close waits: a pin in flight holds the close",
              TopicPlan.diff(views: [key: ended], map: settled, inflight: [TopicOpKey(kind: .pin, topic: key)]).isEmpty)
        check("close waits: a settled topic closes without editing its status",
              TopicPlan.diff(views: [key: ended], map: settled, inflight: []) == [close])
    }

    /// One silent list message per turn, then one edit per stop. A row shows the call's description,
    /// and a stop adds the real transcript's elapsed time and tokens.
    private static func checkSubagentList(samplesDir: URL) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vj-selftest-subagents-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SessionStore(engine: Engine(path: "/nonexistent"))
        let recorder = ConversationTransport()
        let log = ConversationLog()
        let clock = ConversationClock(Date(timeIntervalSince1970: 1_796_860_992))
        let bridge = TelegramBridge(store: store, supportDir: dir, isEnabled: { true },
                                    transport: recorder, clock: { clock.now() }, log: { log.append($0) })
        bridge.start()
        let sid = "eef2544e-fb61-4cc9-811d-6f6f217ab16b"
        let key = SessionKey(host: SessionKey.local, sessionId: sid)
        let fixture = samplesDir.deletingLastPathComponent()
            .appendingPathComponent("fixtures/agent-aefa466a22bcab1ca.jsonl").path
        // A synthetic running transcript: first stamp 3m 12s before the clock, 41.2k tokens.
        let runningDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vj-selftest-running-\(UUID().uuidString.prefix(6))")
        let runningSession = runningDir.appendingPathComponent("\(sid).jsonl").path
        let runningTranscript = runningDir.appendingPathComponent("\(sid)/subagents/agent-a1.jsonl")
        try? FileManager.default.createDirectory(at: runningTranscript.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        let runningLines = [
            #"{"type":"user","timestamp":"2026-12-10T00:00:00.000Z"}"#,
            #"{"type":"assistant","timestamp":"2026-12-10T00:00:30.000Z","message":{"usage":{"input_tokens":41000,"output_tokens":200}}}"#,
        ]
        try? Data((runningLines.joined(separator: "\n") + "\n").utf8).write(to: runningTranscript)
        defer { try? FileManager.default.removeItem(at: runningDir) }

        func apply(_ kind: HookEventKind) {
            let event = HookEvent(sessionId: sid, cwd: "/tmp/subagents", transcriptPath: "/tmp/s.jsonl",
                                  permissionMode: nil, kind: kind)
            store.apply(HookRequest(source: HookSource(iterm: "test"), event: event, receivedAt: clock.now()))
        }
        apply(.sessionStart(source: "startup"))
        bridge.handle(.live)
        guard let create = recorder.take().first else { check("subagents: the topic is created", false); return }
        bridge.finish(create, .ok(TelegramReply(threadId: 55)))
        guard let opening = recorder.take().first else { check("subagents: the opening is posted", false); return }
        bridge.finish(opening, .ok(TelegramReply(messageId: 98)))
        guard let status = recorder.take().first else { check("subagents: the status is posted", false); return }
        bridge.finish(status, .ok(TelegramReply(messageId: 99)))
        guard let pin = recorder.take().first else { check("subagents: the status is pinned", false); return }
        bridge.finish(pin, .ok(TelegramReply()))
        check("subagents: the topic rests with nothing queued", recorder.take().isEmpty)

        bridge.handle(.telegram(.agentCall(key, type: "pstack:poteto-agent",
                                           description: "Telegram S2.3 VM replies")))
        check("subagents: an Agent call alone posts nothing", recorder.take().isEmpty)

        bridge.handle(.telegram(.agentStart(key, agentId: "a1", type: "pstack:poteto-agent",
                                            sessionTranscript: runningSession)))
        let posted = recorder.take()
        check("subagents: the first start posts one silent HTML list",
              posted == [.postList(key, threadId: 55, listId: 1,
                                   text: "○ pstack:poteto-agent · Telegram S2.3 VM replies · running")],
              "\(posted)")
        let fields = posted.first?.calls(chatId: -100).first
            .flatMap { (try? JSONSerialization.jsonObject(with: $0.body)) as? [String: Any] } ?? [:]
        check("subagents: the list is silent, HTML, and in the topic",
              fields["disable_notification"] as? Bool == true && fields["parse_mode"] as? String == "HTML"
                && (fields["message_thread_id"] as? NSNumber)?.intValue == 55, "\(fields)")
        check("subagents: the list rides the reply tier", posted.first?.queuePriority == .reply)
        if let op = posted.first { bridge.finish(op, .ok(TelegramReply(messageId: 300))) }
        check("subagents: a confirmed post plans no repeat", recorder.take().isEmpty)

        // A refresh tick reads the running transcript: elapsed runs from its first stamp to now.
        bridge.tick()
        let ticked = recorder.take()
        check("subagents: a tick adds the running row's elapsed time and tokens",
              ticked == [.editList(key, threadId: 55, messageId: 300, listId: 1,
                                   text: "○ pstack:poteto-agent · Telegram S2.3 VM replies · running · 3m 12s · 41.2k tokens")],
              "\(ticked)")
        if let op = ticked.first { bridge.finish(op, .ok(TelegramReply())) }
        check("subagents: a tick with no text change plans nothing", {
            bridge.tick()
            return recorder.take().isEmpty
        }())
        clock.advance(60)
        bridge.tick()
        let grown = recorder.take()
        check("subagents: the next tick grows the elapsed time in one edit",
              grown == [.editList(key, threadId: 55, messageId: 300, listId: 1,
                                  text: "○ pstack:poteto-agent · Telegram S2.3 VM replies · running · 4m 12s · 41.2k tokens")],
              "\(grown)")
        if let op = grown.first { bridge.finish(op, .ok(TelegramReply())) }

        bridge.handle(.telegram(.agentStop(key, agentId: "a1", type: "pstack:poteto-agent",
                                           transcript: fixture, sessionTranscript: "/tmp/s.jsonl")))
        let edited = recorder.take()
        check("subagents: a stop edits the row to done with the real elapsed time and tokens",
              edited == [.editList(key, threadId: 55, messageId: 300, listId: 1,
                                   text: "● pstack:poteto-agent · Telegram S2.3 VM replies · done · 22m 27s · 180.7k tokens")],
              "\(edited)")
        if let op = edited.first { bridge.finish(op, .ok(TelegramReply())) }
        check("subagents: the edit is logged without its text",
              log.all.contains("tg list edit eef2544e rows=1") && !log.all.contains("Telegram S2.3"), "\(log.all)")

        // A subagent that stopped with live background work is resumed: the repeat start flips its
        // row back to running with no numbers, and the second stop replaces them without a new row.
        bridge.handle(.telegram(.agentStart(key, agentId: "a1", type: "pstack:poteto-agent",
                                            sessionTranscript: "/tmp/s.jsonl")))
        let resumed = recorder.take().last
        check("subagents: a repeat start flips the row back to running with no numbers",
              resumed == .editList(key, threadId: 55, messageId: 300, listId: 1,
                                   text: "○ pstack:poteto-agent · Telegram S2.3 VM replies · running"),
              "\(String(describing: resumed))")
        if let resumed { bridge.finish(resumed, .ok(TelegramReply())) }
        bridge.handle(.telegram(.agentStop(key, agentId: "a1", type: "pstack:poteto-agent",
                                           transcript: fixture, sessionTranscript: "/tmp/s.jsonl")))
        let rested = recorder.take().last
        check("subagents: the resumed run's stop marks the same row done again",
              rested == .editList(key, threadId: 55, messageId: 300, listId: 1,
                                  text: "● pstack:poteto-agent · Telegram S2.3 VM replies · done · 22m 27s · 180.7k tokens"),
              "\(String(describing: rested))")
        if let rested { bridge.finish(rested, .ok(TelegramReply())) }

        // An event that names no row and carries no type adds nothing, and a nested agent's start
        // with no pending main-thread call stays out too.
        bridge.handle(.telegram(.agentStop(key, agentId: "ghost", type: "",
                                           transcript: "/tmp/absent.jsonl", sessionTranscript: "/tmp/s.jsonl")))
        check("subagents: a stop that matches no row and has no type adds nothing", recorder.take().isEmpty,
              "\(recorder.take())")
        bridge.handle(.telegram(.agentStart(key, agentId: "nested", type: "Explore",
                                            sessionTranscript: "/tmp/s.jsonl")))
        check("subagents: a start with no main-thread call and no meta stays out", recorder.take().isEmpty,
              "\(recorder.take())")

        // Two runs finish out of order: each stop edits only its own row.
        bridge.handle(.telegram(.agentCall(key, type: "general-purpose", description: "Sweep the logs")))
        bridge.handle(.telegram(.agentCall(key, type: "general-purpose", description: "Write the notes")))
        bridge.handle(.telegram(.agentStart(key, agentId: "b1", type: "general-purpose",
                                            sessionTranscript: "/tmp/s.jsonl")))
        if let first = recorder.take().last { bridge.finish(first, .ok(TelegramReply())) }
        bridge.handle(.telegram(.agentStart(key, agentId: "b2", type: "general-purpose",
                                            sessionTranscript: "/tmp/s.jsonl")))
        let both = recorder.take().last
        check("subagents: a second start edits the same message with both rows",
              both == .editList(key, threadId: 55, messageId: 300, listId: 1, text:
                "● pstack:poteto-agent · Telegram S2.3 VM replies · done · 22m 27s · 180.7k tokens\n"
                + "○ general-purpose · Sweep the logs · running\n"
                + "○ general-purpose · Write the notes · running"), "\(String(describing: both))")
        if let both { bridge.finish(both, .ok(TelegramReply())) }

        bridge.handle(.telegram(.agentStop(key, agentId: "b2", type: "general-purpose",
                                           transcript: "/tmp/absent.jsonl", sessionTranscript: "/tmp/s.jsonl")))
        let lateSecond = recorder.take().last
        check("subagents: the second run finishing first marks its own row, with no numbers for a missing file",
              lateSecond == .editList(key, threadId: 55, messageId: 300, listId: 1, text:
                "● pstack:poteto-agent · Telegram S2.3 VM replies · done · 22m 27s · 180.7k tokens\n"
                + "○ general-purpose · Sweep the logs · running\n"
                + "● general-purpose · Write the notes · done"), "\(String(describing: lateSecond))")
        if let lateSecond { bridge.finish(lateSecond, .ok(TelegramReply())) }

        // The close is a session's last op, so it waits for a list edit in flight.
        bridge.handle(.telegram(.agentStop(key, agentId: "b1", type: "general-purpose",
                                           transcript: fixture, sessionTranscript: "/tmp/s.jsonl")))
        guard let finishing = recorder.take().first else { check("subagents: the first run stops", false); return }
        check("subagents: the first run's stop edits after the second's", finishing.kind == .listEdit)
        apply(.sessionEnd(reason: "other"))
        bridge.handle(.live)
        check("subagents: the close waits for the list edit",
              recorder.take().allSatisfy { $0.kind != .close })
        bridge.finish(finishing, .ok(TelegramReply()))
        check("subagents: the close follows the last list edit",
              recorder.take().first?.kind == .close)
    }

    /// A turn's list stays live while a row runs: a stop from an earlier turn edits that turn's message
    /// after a later turn posted its own, and one session keeps only its last few lists.
    private static func checkSubagentListsAcrossTurns() {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vj-selftest-turns-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SessionStore(engine: Engine(path: "/nonexistent"))
        let recorder = ConversationTransport()
        let clock = ConversationClock(Date(timeIntervalSince1970: 1_796_860_992))
        let bridge = TelegramBridge(store: store, supportDir: dir, isEnabled: { true },
                                    transport: recorder, clock: { clock.now() }, log: { _ in })
        bridge.start()
        let sid = "aa11bb22-cc33-4d44-8e55-ff6677889900"
        let key = SessionKey(host: SessionKey.local, sessionId: sid)
        store.apply(HookRequest(source: HookSource(iterm: "test"),
                                event: HookEvent(sessionId: sid, cwd: "/tmp/turns", transcriptPath: "/tmp/t.jsonl",
                                                 permissionMode: nil, kind: .sessionStart(source: "startup")),
                                receivedAt: clock.now()))
        bridge.handle(.live)
        for (step, reply) in [(TopicOpKind.create, TelegramReply(threadId: 77)),
                              (.opening, TelegramReply(messageId: 201)),
                              (.status, TelegramReply(messageId: 202)),
                              (.pin, TelegramReply())] {
            guard let op = recorder.take().first else { check("subagents: turn topic step \(step)", false); return }
            check("subagents: turn topic step \(step)", op.kind == step)
            bridge.finish(op, .ok(reply))
        }

        /// Drains the recorder, settling the prompt echo, and returns the list work.
        func takeLists(_ step: String) -> [TopicOp] {
            let ops = recorder.take()
            for op in ops where op.kind == .message { bridge.finish(op, .ok(TelegramReply())) }
            let lists = ops.filter { $0.kind != .message }
            check("subagents: \(step) posts one list", lists.count == 1 && lists.first?.kind == .list,
                  "\(lists)")
            return lists
        }

        // Turn 1 posts list 1 with a running row.
        bridge.handle(.telegram(.prompt(key, text: "turn one", raw: "turn one")))
        bridge.handle(.telegram(.agentCall(key, type: "Explore", description: "first")))
        bridge.handle(.telegram(.agentStart(key, agentId: "t1", type: "Explore",
                                            sessionTranscript: "/tmp/t.jsonl")))
        guard let first = takeLists("turn 1").first else { return }
        bridge.finish(first, .ok(TelegramReply(messageId: 300)))

        // Turn 2 starts a fresh list; a stop for turn 1's agent still edits turn 1's message.
        bridge.handle(.telegram(.prompt(key, text: "turn two", raw: "turn two")))
        for op in recorder.take() where op.kind == .message { bridge.finish(op, .ok(TelegramReply())) }
        check("subagents: a new turn posts no list until its first agent", recorder.take().isEmpty)
        bridge.handle(.telegram(.agentCall(key, type: "Explore", description: "second")))
        bridge.handle(.telegram(.agentStart(key, agentId: "t2", type: "Explore",
                                            sessionTranscript: "/tmp/t.jsonl")))
        guard let second = takeLists("turn 2").first else { return }
        check("subagents: turn 2's list starts with only its own agent",
              second == .postList(key, threadId: 77, listId: 2, text: "○ Explore · second · running"),
              "\(second)")
        bridge.finish(second, .ok(TelegramReply(messageId: 301)))

        bridge.handle(.telegram(.agentStop(key, agentId: "t1", type: "Explore",
                                           transcript: "/tmp/absent.jsonl", sessionTranscript: "/tmp/t.jsonl")))
        let late = recorder.take()
        check("subagents: turn 1's agent stopping edits turn 1's message",
              late == [.editList(key, threadId: 77, messageId: 300, listId: 1,
                                 text: "● Explore · first · done")], "\(late)")
        if let op = late.first { bridge.finish(op, .ok(TelegramReply())) }

        // Turn 2's agent keeps running while five more turns post lists. Six live lists exceed the cap,
        // so the oldest running list is dropped and its agent's late stop lands in the newest list.
        var lastMessage = 301
        for turn in 3...7 {
            bridge.handle(.telegram(.prompt(key, text: "turn \(turn)", raw: "turn \(turn)")))
            bridge.handle(.telegram(.agentCall(key, type: "Explore", description: "run \(turn)")))
            bridge.handle(.telegram(.agentStart(key, agentId: "t\(turn)", type: "Explore",
                                                sessionTranscript: "/tmp/t.jsonl")))
            lastMessage = 300 + turn - 1
            guard let op = takeLists("turn \(turn)").first else { return }
            bridge.finish(op, .ok(TelegramReply(messageId: lastMessage)))
        }
        bridge.handle(.telegram(.agentStop(key, agentId: "t2", type: "Explore",
                                           transcript: "/tmp/absent.jsonl", sessionTranscript: "/tmp/t.jsonl")))
        let dropped = recorder.take()
        check("subagents: the capped-out list's stop edits the newest list instead",
              dropped.count == 1 && dropped.first.map { op in
                if case .editList(_, _, let messageId, _, _) = op { return messageId == lastMessage }
                return false
              } == true, "\(dropped)")
    }

    private static func checkSubagentFormatting() {
        check("subagents: 45 s", AgentListFormat.time(45_000) == "45s", AgentListFormat.time(45_000) ?? "nil")
        check("subagents: 22m 27s", AgentListFormat.time(1_347_582) == "22m 27s",
              AgentListFormat.time(1_347_582) ?? "nil")
        check("subagents: 1h 2m", AgentListFormat.time(3_720_000) == "1h 2m",
              AgentListFormat.time(3_720_000) ?? "nil")
        check("subagents: 950 tokens", AgentListFormat.tokens(950) == "950 tokens",
              AgentListFormat.tokens(950) ?? "nil")
        check("subagents: 180.7k tokens", AgentListFormat.tokens(180_666) == "180.7k tokens",
              AgentListFormat.tokens(180_666) ?? "nil")
        check("subagents: 1.2M tokens", AgentListFormat.tokens(1_200_000) == "1.2M tokens",
              AgentListFormat.tokens(1_200_000) ?? "nil")
        check("subagents: no numbers show nothing", AgentListFormat.time(nil) == nil
                && AgentListFormat.tokens(nil) == nil)
        let escaped = AgentListFormat.row(AgentRow(agentId: "x", type: "Explore", description: "a <b> & c"))
        check("subagents: the type and description are escaped", escaped == "○ Explore · a &lt;b&gt; &amp; c · running",
              escaped)

        var list = SubagentList()
        list.call(type: "Explore", description: "find it")
        list.start(id: "x", type: "Explore")
        check("subagents: a start takes the oldest call of its type",
              list.rows.first?.description == "find it")
        list.stop(id: "unknown", type: "general-purpose", stats: nil)
        check("subagents: a stop with no start still shows a done row",
              list.rows.count == 2 && list.rows[1].done && list.rows[1].type == "general-purpose")
        list.startTurn()
        check("subagents: a new turn clears the rows", list.isEmpty && list.text == nil)

        var resumed = SubagentList()
        resumed.call(type: "Explore", description: "find it")
        resumed.start(id: "x", type: "Explore")
        resumed.stop(id: "x", type: "Explore", stats: AgentRunStats(tokens: 10, elapsedMS: 1000))
        resumed.start(id: "x", type: "Explore")
        check("subagents: a repeat start clears the stop's numbers and keeps its description",
              resumed.rows.first?.done == false && resumed.rows.first?.stats == nil
                && resumed.rows.first?.description == "find it", "\(resumed.rows)")

        var running = SubagentList()
        running.call(type: "Explore", description: "tick me")
        running.start(id: "r", type: "Explore", transcript: "/transcripts/r.jsonl")
        running.observe(id: "r", stats: AgentRunStats(tokens: 41_200, elapsedMS: 192_000))
        check("subagents: a running row shows elapsed time and tokens in the done row's formats",
              running.text == "○ Explore · tick me · running · 3m 12s · 41.2k tokens", running.text ?? "nil")
        check("subagents: a tick reads each running row's transcript",
              running.refreshRunning(stats: { path in
                  path == "/transcripts/r.jsonl" ? AgentRunStats(tokens: 50_000, elapsedMS: 252_000)
                                                 : AgentRunStats()
              }) && running.text == "○ Explore · tick me · running · 4m 12s · 50.0k tokens",
              running.text ?? "nil")
        check("subagents: a tick that reads the same numbers changes nothing",
              !running.refreshRunning(stats: { _ in AgentRunStats(tokens: 50_000, elapsedMS: 252_000) }))
        running.stop(id: "r", type: "Explore", stats: AgentRunStats(tokens: 60_000, elapsedMS: 300_000))
        check("subagents: a tick leaves a done row's own numbers alone",
              !running.refreshRunning(stats: { _ in AgentRunStats() })
                && running.text == "● Explore · tick me · done · 5m 0s · 60.0k tokens", running.text ?? "nil")

        var fromMeta = SubagentList()
        fromMeta.start(id: "m", type: "", meta: AgentMeta(type: "Explore", description: "From meta"))
        check("subagents: a blank start takes its type and description from the meta file",
              fromMeta.rows.first?.type == "Explore" && fromMeta.rows.first?.description == "From meta",
              "\(fromMeta.rows)")
        fromMeta.stop(id: "ghost", type: "", stats: nil)
        check("subagents: an unmatched stop with no type adds no row", fromMeta.rows.count == 1,
              "\(fromMeta.rows)")

        var nested = SubagentList()
        nested.call(type: "general-purpose", description: "parent")
        nested.start(id: "p", type: "general-purpose")
        nested.start(id: "c", type: "Explore",
                     meta: AgentMeta(type: "Explore", description: "child", parentAgentId: "p"))
        nested.stop(id: "c", type: "Explore", stats: nil,
                    meta: AgentMeta(type: "Explore", description: "child", parentAgentId: "p"))
        check("subagents: a nested agent stays out of the main thread's list", nested.rows.count == 1,
              "\(nested.rows)")
    }

    private static func checkTelegramAvatar() {
        let record = AvatarRecord(botId: 42, hash: "abc")
        check("avatar: no record needs a set", TelegramAvatar.needsSet(nil, botId: 42, hash: "abc"))
        check("avatar: the same bot and file needs no set",
              !TelegramAvatar.needsSet(record, botId: 42, hash: "abc"))
        check("avatar: a new file needs a set", TelegramAvatar.needsSet(record, botId: 42, hash: "def"))
        check("avatar: a new bot needs a set", TelegramAvatar.needsSet(record, botId: 43, hash: "abc"))
        let fields = TelegramAvatar.fields()
        check("avatar: sends one photo field", fields.keys.sorted() == ["photo"])
        if let raw = fields["photo"],
           let photo = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] {
            check("avatar: the photo is an animated attach ref",
                  photo["type"] as? String == "animated"
                    && photo["animation"] as? String == "attach://anim"
                    && (photo["main_frame_timestamp"] as? NSNumber)?.doubleValue == 3.5)
        } else {
            check("avatar: the photo is an animated attach ref", false, "unparseable photo")
        }
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vj-selftest-avatar-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(TelegramAvatar.fileName)
        TelegramAvatar.save(record, to: url)
        check("avatar: the record round-trips at 0600",
              TelegramAvatar.load(url) == record
                && (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600,
              "\(String(describing: TelegramAvatar.load(url)))")
        let missing = dir.appendingPathComponent("absent.json")
        check("avatar: a missing record loads as none", TelegramAvatar.load(missing) == nil)
    }

    /// Hook sequences replayed through SessionStore and TelegramBridge, so the Remote Machine bridge's core posts the
    /// same messages. Every main-thread turn posts its reply once, whatever background work still runs
    /// and whoever started the turn; a subagent's Stop and a repeated Stop post nothing.
    static func writeConversationTurnsGolden(to outDir: URL) {
        let sid = "60fe5f43-0000-4000-8000-000000000001"
        func body(_ name: String, _ extra: [String: Any] = [:]) -> [String: Any] {
            var object: [String: Any] = ["hook_event_name": name, "session_id": sid,
                                         "cwd": "/home/jun/proj", "transcript_path": "/t"]
            object.merge(extra) { _, new in new }
            return object
        }
        let start = body("SessionStart", ["source": "startup"])
        let bgAgentInput: [String: Any] = ["description": "Long review", "subagent_type": "general-purpose",
                                           "run_in_background": true]
        let fgAgentInput: [String: Any] = ["description": "Quick look", "subagent_type": "Explore"]
        let bashInput: [String: Any] = ["command": "sleep 15", "description": "Sleep", "run_in_background": true]
        let readInput: [String: Any] = ["file_path": "/home/jun/proj/notes.md"]
        let bgAgent: [String: Any] = ["id": "a-bg", "type": "subagent", "status": "running", "description": "Long review"]
        let bgJob: [String: Any] = ["id": "bt1", "type": "shell", "status": "running", "description": "Sleep",
                                    "command": "sleep 15"]
        let notification = "<task-notification>\n<task-id>bt1</task-id>\n<status>completed</status>\n</task-notification>"
        let idle = body("Notification", ["notification_type": "idle_prompt", "message": "Claude is waiting for your input"])
        func telegram(_ messageId: Int, _ text: String) -> [String: Any] {
            ["telegram_prompt": ["message_id": messageId, "text": text]]
        }
        let longAnswer = "16. " + String(repeating: "Eight and eight make sixteen. ", count: 150)
        func entry(_ object: [String: Any]) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
            return String(decoding: data, as: UTF8.self) + "\n"
        }
        func said(_ text: String, sidechain: Bool = false) -> String {
            entry(["type": "assistant", "isSidechain": sidechain,
                   "message": ["role": "assistant", "content": [["type": "text", "text": text]]]])
        }
        func tool(_ name: String, sidechain: Bool = false) -> String {
            entry(["type": "assistant", "isSidechain": sidechain,
                   "message": ["role": "assistant", "content": [["type": "tool_use", "id": "call-\(name)", "name": name,
                                                                 "input": [String: Any]()]]]])
        }
        let toolResult = entry(["type": "user", "message": ["role": "user", "content": [
            ["type": "tool_result", "tool_use_id": "call", "content": "ok"]]]])
        func typed(_ text: String) -> String {
            entry(["type": "user", "message": ["role": "user", "content": text]])
        }
        func transcript(_ raw: String, then hook: [String: Any]? = nil) -> [String: Any] {
            var step: [String: Any] = ["transcript": raw]
            if let hook { step["body"] = hook }
            return step
        }
        let edit = tool("Edit")
        let editCut = edit.index(edit.startIndex, offsetBy: edit.count / 2)
        let cases: [(name: String, replies: [String], steps: [[String: Any]])] = [
            ("turn-background-agent", ["Started the <b>review</b>.", "Still reviewing."], [
                start,
                body("UserPromptSubmit", ["prompt": "start a background review"]),
                body("PreToolUse", ["tool_name": "Agent", "tool_input": bgAgentInput, "tool_use_id": "call-bg"]),
                body("SubagentStart", ["agent_id": "a-bg", "agent_type": "general-purpose"]),
                body("PostToolUse", ["tool_name": "Agent", "tool_input": bgAgentInput, "tool_use_id": "call-bg",
                                     "tool_response": ["agentId": "a-bg", "status": "async_launched"]]),
                body("Stop", ["last_assistant_message": "Started the **review**.", "background_tasks": [bgAgent]]),
                idle,
                body("UserPromptSubmit", ["prompt": "anything else?"]),
                body("Stop", ["last_assistant_message": "Still reviewing.", "background_tasks": [bgAgent]]),
            ]),
            ("turn-deferred-finish", ["Started it.", "It printed BG-DONE."], [
                start,
                body("UserPromptSubmit", ["prompt": "run the sleep in the background"]),
                body("PreToolUse", ["tool_name": "Bash", "tool_input": bashInput, "tool_use_id": "call-bash"]),
                body("PostToolUse", ["tool_name": "Bash", "tool_input": bashInput, "tool_use_id": "call-bash",
                                     "tool_response": ["stdout": "", "backgroundTaskId": "bt1"]]),
                body("Stop", ["last_assistant_message": "Started it.", "background_tasks": [bgJob]]),
                body("UserPromptSubmit", ["prompt": notification]),
                body("Stop", ["last_assistant_message": "It printed BG-DONE.", "background_tasks": []]),
                body("Stop", ["last_assistant_message": "It printed BG-DONE.", "background_tasks": []]),
                idle,
            ]),
            ("turn-task-notification", ["Hello.", "The job finished."], [
                start,
                body("UserPromptSubmit", ["prompt": "hello"]),
                body("Stop", ["last_assistant_message": "Hello.", "background_tasks": []]),
                body("UserPromptSubmit", ["prompt": notification]),
                body("Stop", ["last_assistant_message": "The job finished.", "background_tasks": []]),
            ]),
            ("turn-fresh-record", ["After the restart."], [
                start,
                body("PreToolUse", ["tool_name": "Read", "tool_input": readInput, "tool_use_id": "call-read"]),
                body("PostToolUse", ["tool_name": "Read", "tool_input": readInput, "tool_use_id": "call-read",
                                     "tool_response": ["content": "notes"]]),
                body("Stop", ["last_assistant_message": "After the restart."]),
            ]),
            ("turn-telegram-prompts", ["14"] + TelegramHTML.parts(longAnswer)
                + ["Typed here.", "The log is clean.", "The job finished.", "⚠️ Error: rate_limit"], [
                start,
                telegram(7101, "what is 7+7"),
                body("UserPromptSubmit", ["prompt": "what is 7+7"]),
                telegram(7102, "what is 8+8"),
                body("Stop", ["last_assistant_message": "14", "background_tasks": []]),
                body("UserPromptSubmit", ["prompt": "what is 8+8"]),
                body("Stop", ["last_assistant_message": longAnswer, "background_tasks": []]),
                body("UserPromptSubmit", ["prompt": "typed at the terminal"]),
                body("Stop", ["last_assistant_message": "Typed here.", "background_tasks": []]),
                telegram(7103, "summarize the log"),
                body("UserPromptSubmit", ["prompt": "summarize the log"]),
                body("PreCompact", ["trigger": "auto"]),
                body("SessionStart", ["source": "compact"]),
                body("Stop", ["last_assistant_message": "The log is clean.", "background_tasks": []]),
                telegram(7104, "count to a million"),
                body("UserPromptSubmit", ["prompt": "count to a million"]),
                body("UserPromptSubmit", ["prompt": notification]),
                body("Stop", ["last_assistant_message": "The job finished.", "background_tasks": []]),
                telegram(7105, "what is 9+9"),
                body("UserPromptSubmit", ["prompt": "what is 9+9"]),
                body("StopFailure", ["error": "rate_limit"]),
            ]),
            ("turn-progress", ["Fixed it.", "Docs updated."], [
                start,
                telegram(7201, "fix the bug"),
                body("UserPromptSubmit", ["prompt": "fix the bug"]),
                transcript(typed("fix the bug") + said("Looking at the **log** first.")),
                transcript(tool("Read")),
                body("PreToolUse", ["tool_name": "Read", "tool_input": readInput, "tool_use_id": "call-read"]),
                transcript(toolResult + said("Found it in `parse`.") + String(edit[..<editCut])),
                transcript(String(edit[editCut...])),
                transcript(toolResult + said("From a subagent.", sidechain: true) + tool("Grep", sidechain: true)
                           + said("One.") + tool("Read") + said("Two.") + tool("Read") + said("Three.") + tool("Read")),
                transcript(toolResult + said("Running the tests.") + tool("Bash") + said("All green.") + tool("Bash")
                           + said("Fixed it."),
                           then: body("Stop", ["last_assistant_message": "Fixed it.", "background_tasks": []])),
                idle,
                body("UserPromptSubmit", ["prompt": "and the docs?"]),
                transcript(typed("and the docs?") + tool("Read")),
                transcript(said("Docs updated."), then: body("Stop", ["last_assistant_message": "Docs updated.",
                                                                       "background_tasks": []])),
                transcript(tool("Bash")),
            ]),
            ("turn-progress-answer", ["All set."], [
                start,
                telegram(7301, "deploy"),
                body("UserPromptSubmit", ["prompt": "deploy"]),
                transcript(typed("deploy") + said("Deploying now.") + tool("Bash")),
                transcript(toolResult + said("All set.") + tool("TodoWrite")),
                body("Stop", ["last_assistant_message": "All set.", "background_tasks": []]),
            ]),
            ("turn-progress-before-answer", ["Done."], [
                start,
                telegram(7401, "check the config"),
                body("UserPromptSubmit", ["prompt": "check the config"]),
                transcript(typed("check the config") + said("Checking the config.") + tool("Read") + said("Done."),
                           then: body("Stop", ["last_assistant_message": "Done.", "background_tasks": []])),
            ]),
            ("turn-subagent-stop", ["The agent finished."], [
                start,
                body("UserPromptSubmit", ["prompt": "run one agent"]),
                body("PreToolUse", ["tool_name": "Agent", "tool_input": fgAgentInput, "tool_use_id": "call-fg"]),
                body("SubagentStart", ["agent_id": "a-fg", "agent_type": "Explore"]),
                body("Stop", ["agent_id": "a-fg", "agent_type": "Explore", "last_assistant_message": "From inside."]),
                body("SubagentStop", ["agent_id": "a-fg", "agent_type": "Explore", "last_assistant_message": "Report."]),
                body("PostToolUse", ["tool_name": "Agent", "tool_input": fgAgentInput, "tool_use_id": "call-fg",
                                     "tool_response": ["agentId": "a-fg", "status": "completed"]]),
                body("Stop", ["last_assistant_message": "The agent finished.", "background_tasks": []]),
            ]),
        ]
        for (name, replies, steps) in cases {
            guard let recorded = conversationTurnPosts(steps) else {
                check("bridge conversation golden \(name)", false, "a step did not decode")
                continue
            }
            let posts = recorded.map(\.posts)
            let sounding = posts.flatMap { $0 }.filter { $0["silent"] as? Bool == false }
                .flatMap { $0["parts"] as? [String] ?? [] }
            check("conversation turns \(name): each main-thread turn posts its reply once, and nothing else sounds",
                  sounding == replies, "\(sounding)")
            if name == "turn-progress" {
                let progress = posts.flatMap { $0 }.filter { $0["silent"] as? Bool == true && $0["reply_to"] == nil }
                    .flatMap { $0["parts"] as? [String] ?? [] }
                let expected = ["Looking at the <b>log</b> first.", "Found it in <code>parse</code>.", "One."]
                    + TelegramHTML.parts("Two.\n\nThree.") + [TelegramHTML.parts("Running the tests.\n\nAll green.").joined(),
                                                               "<b>Your prompt</b>\n<blockquote expandable>and the docs?</blockquote>"]
                check("conversation turns: each in-between block posts once and silently, blocks that queue merge, "
                      + "and neither a final answer nor a subagent's text is posted as one", progress == expected, "\(progress)")
                let threaded = posts.flatMap { $0 }.compactMap { $0["reply_to"] as? Int }
                check("conversation turns: only the final answer replies to the Telegram prompt", threaded == [7201],
                      "\(threaded)")
            }
            if name == "turn-progress" || name == "turn-progress-before-answer" {
                let ending = zip(steps, posts).first { step, _ in
                    (step["body"] as? [String: Any])?["hook_event_name"] as? String == "Stop"
                }?.1.map { $0["silent"] as? Bool ?? false } ?? []
                check("conversation turns \(name): a block read with the Stop posts before the answer",
                      ending == [true, false], "\(ending)")
            }
            if name == "turn-progress-answer" {
                let deleted = recorded.flatMap(\.deleted)
                check("conversation turns: a progress post carrying the final answer is deleted when the answer posts",
                      deleted == [["All set."]], "\(deleted)")
            }
            if name == "turn-telegram-prompts" {
                let threaded = posts.flatMap { $0 }.filter { $0["silent"] as? Bool == false }.map { $0["reply_to"] as? Int }
                check("conversation turns: each Telegram prompt's answer or error replies to it, through an auto-compact, "
                      + "and a terminal turn's or a system turn's after an interrupt does not",
                      threaded == [7101, 7102, nil, 7103, nil, 7105], "\(threaded)")
            }
            let document: [String: Any] = [
                "case": name,
                "steps": zip(steps, recorded).map { step, out -> [String: Any] in
                    let posts = out.posts
                    var fields: [String: Any]
                    if let prompt = step["telegram_prompt"] {
                        fields = ["telegram_prompt": prompt, "posts": posts]
                    } else if let raw = step["transcript"] {
                        fields = ["transcript": raw, "posts": posts]
                        if let hook = step["body"] { fields["body"] = hook }
                    } else {
                        fields = ["body": step, "posts": posts]
                    }
                    if !out.deleted.isEmpty { fields["deleted"] = out.deleted }
                    return fields
                },
            ]
            do {
                let data = try JSONSerialization.data(withJSONObject: document,
                                                      options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
                try (data + Data("\n".utf8)).write(to: outDir.appendingPathComponent("\(name).json"), options: .atomic)
                check("bridge conversation golden \(name) (\(steps.count) steps)", true)
            } catch {
                check("bridge conversation golden \(name)", false, "\(error)")
            }
        }
    }

    /// Each step's messages, after every op the bridge sends is answered. Nil when a step does not decode.
    /// A transcript step appends its raw text to the file every `/t` transcript path stands for, then runs its
    /// hook, or the transcript tick when it has none.
    private struct TurnStep {
        let posts: [[String: Any]]
        let deleted: [[String]]
    }

    private static func conversationTurnPosts(_ steps: [[String: Any]]) -> [TurnStep]? {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vj-selftest-turns-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: dir) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let transcriptPath = dir.appendingPathComponent("t.jsonl").path
        FileManager.default.createFile(atPath: transcriptPath, contents: Data())
        let store = SessionStore(engine: Engine(path: "/nonexistent"))
        let recorder = ConversationTransport()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let bridge = TelegramBridge(store: store, supportDir: dir, isEnabled: { true },
                                    transport: recorder, clock: { now }, delivery: { _, _, _ in .delivered },
                                    log: { _ in })
        bridge.start()
        var changes: [SessionChange] = []
        let sink = store.changeFeed.sink { changes.append($0) }
        defer { sink.cancel() }
        var nextMessage = 100
        var sentParts: [Int: [String]] = [:]
        var result: [TurnStep] = []
        for step in steps {
            if let raw = step["transcript"] as? String {
                guard let handle = FileHandle(forWritingAtPath: transcriptPath) else { return nil }
                handle.seekToEndOfFile()
                handle.write(Data(raw.utf8))
                try? handle.close()
            }
            let hook = step["transcript"] == nil ? step : step["body"] as? [String: Any]
            if let prompt = step["telegram_prompt"] as? [String: Any] {
                guard let messageId = prompt["message_id"] as? Int, let text = prompt["text"] as? String else { return nil }
                bridge.prompt(thread: 55, messageId: messageId, text: text)
            } else if var hook {
                if hook["transcript_path"] as? String == "/t" { hook["transcript_path"] = transcriptPath }
                guard let data = try? JSONSerialization.data(withJSONObject: hook),
                      let event = try? HookEvent.decode(from: data) else { return nil }
                store.apply(HookRequest(source: HookSource(iterm: "test"), event: event, receivedAt: now))
                let pending = changes
                changes = []
                pending.forEach(bridge.handle)
            } else {
                bridge.tickTranscripts()
            }
            var posts: [[String: Any]] = []
            var deleted: [[String]] = []
            for _ in 0..<10 {
                let ops = recorder.take()
                if ops.isEmpty { break }
                for op in ops {
                    if case .postMessage(_, _, let post) = op {
                        var fields: [String: Any] = ["parts": post.parts, "silent": post.silent, "html": post.html]
                        if let replyTo = post.replyTo { fields["reply_to"] = replyTo }
                        posts.append(fields)
                    }
                    if case .deleteMessage(_, let messageId) = op {
                        deleted.append(sentParts[messageId] ?? [])
                    }
                    nextMessage += 1
                    if case .postMessage(_, _, let post) = op {
                        sentParts[nextMessage] = post.parts
                    }
                    bridge.finish(op, .ok(op.kind == .create ? TelegramReply(threadId: 55)
                                                             : TelegramReply(messageId: nextMessage)))
                }
            }
            result.append(TurnStep(posts: posts, deleted: deleted))
        }
        return result
    }
}
