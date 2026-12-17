import Foundation

extension SelfTest {
    private static let promptSecret = "PROMPT-\(UUID().uuidString)"
    private static let replySecret = "REPLY-\(UUID().uuidString)"
    private static let privateSecret = "PRIVATE-\(UUID().uuidString)"
    private static let dataLimits = "{\"five_hour\":{\"used_percentage\":8,\"resets_at\":1794219000},\"seven_day\":{\"used_percentage\":4,\"resets_at\":1794754800}}"

    static func checkSessionData(_ engine: Engine) async {
        checkSessionDataDecode()
        checkSessionDataStore()
        await checkSessionDataArchive(engine)
        await checkSessionDataServer()
    }

    private static func json(_ object: [String: Any]) -> Data { (try? JSONSerialization.data(withJSONObject: object)) ?? Data() }

    private static func statuslineBody(session: String? = "d1", model: String? = "Opus 5.5", effort: String? = "xhigh", limits: Bool = false) -> Data {
        var object: [String: Any] = ["cwd": "/\(privateSecret)", "transcript_path": "/\(privateSecret).jsonl", "cost": ["total_cost_usd": 1.5],
                                     "workspace": ["current_dir": "/\(privateSecret)"]]
        if let session { object["session_id"] = session }
        if let model { object["model"] = ["id": "cc/claude-opus-5-5", "display_name": model] }
        if let effort { object["effort"] = ["level": effort] }
        if limits { object["rate_limits"] = (try? JSONSerialization.jsonObject(with: Data(dataLimits.utf8))) ?? [:] }
        return json(object)
    }

    private static func hookBody(_ event: String, session: String, extra: [String: Any] = [:]) -> Data {
        var object: [String: Any] = ["session_id": session, "cwd": "/work", "transcript_path": "/t", "hook_event_name": event]
        object.merge(extra) { _, new in new }
        return json(object)
    }

    private static func checkSessionDataDecode() {
        func event(_ name: String, _ extra: [String: Any] = [:]) -> HookEvent? {
            try? HookEvent.decode(from: hookBody(name, session: "e1", extra: extra))
        }
        let stop = event("Stop", ["effort": ["level": "xhigh"], "last_assistant_message": "done"])
        check("a Stop body carries its effort level and message", stop?.effort == "xhigh" && stop?.kind == .stop(lastAssistantMessage: "done"))
        check("a Stop body without effort decodes with no effort", event("Stop", ["last_assistant_message": "x"])?.effort == nil)
        check("an effort that is not an object or has no string level is ignored",
              event("Stop", ["effort": "high"])?.effort == nil && event("Stop", ["effort": ["level": 3]])?.effort == nil && event("Stop", ["effort": ["level": "  "]])?.effort == nil)
        check("effort is lowercased and capped", event("Stop", ["effort": ["level": " XHigh "]])?.effort == "xhigh"
              && (event("Stop", ["effort": ["level": String(repeating: "a", count: 100)]])?.effort?.count ?? 0) == 16)
        check("a UserPromptSubmit body carries its prompt", event("UserPromptSubmit", ["prompt": "hello"])?.kind == .userPromptSubmit(prompt: "hello"))

        let full = SessionMeta.decode(statuslineBody())
        check("a statusline body decodes session id, model name and effort", full == SessionMeta(sessionId: "d1", model: "Opus 5.5", effort: "xhigh"), "\(String(describing: full))")
        check("a statusline body without a model keeps the effort", SessionMeta.decode(statuslineBody(model: nil)) == SessionMeta(sessionId: "d1", model: nil, effort: "xhigh"))
        check("a statusline body without effort keeps the model", SessionMeta.decode(statuslineBody(effort: nil)) == SessionMeta(sessionId: "d1", model: "Opus 5.5", effort: nil))
        check("a statusline body with neither model nor effort has no meta", SessionMeta.decode(statuslineBody(model: nil, effort: nil)) == nil)
        check("a statusline body without a session id has no meta", SessionMeta.decode(statuslineBody(session: nil)) == nil)
        check("a blank model name counts as missing", SessionMeta.decode(statuslineBody(model: "  ", effort: nil)) == nil)
        check("a long model name is capped", SessionMeta.decode(statuslineBody(model: String(repeating: "m", count: 200)))?.model?.count == 64)
        check("garbage decodes to no meta", SessionMeta.decode(Data("[1]".utf8)) == nil && SessionMeta.decode(Data([0xff, 0x7b])) == nil)
        func started(_ extra: [String: Any]) -> SessionMeta? {
            var object: [String: Any] = ["session_id": "d1", "cwd": "/\(privateSecret)/sub",
                                         "workspace": ["current_dir": "/\(privateSecret)/sub", "project_dir": "/work/start"]]
            object.merge(extra) { _, new in new }
            return SessionMeta.decode(json(object))
        }
        let opened = started(["version": " 2.1.339 ", "session_name": " Casual greeting "])
        check("a statusline body decodes the version, the start folder and Claude's session name",
              opened == SessionMeta(sessionId: "d1", model: nil, effort: nil, version: "2.1.339",
                                    projectDir: "/work/start", sessionName: "Casual greeting"), "\(String(describing: opened))")
        check("the start folder is the project dir, not the current dir", started([:])?.projectDir == "/work/start")
        check("a relative or control-laden project dir is dropped",
              started(["workspace": ["project_dir": "work/start"]]) == nil
                && started(["workspace": ["project_dir": "/work/a\nb"]]) == nil)
        check("an over-long project dir is dropped, not cut",
              started(["workspace": ["project_dir": "/" + String(repeating: "p", count: 1024)]]) == nil)
        check("a session name with a control character is dropped",
              started(["session_name": "two\nlines"])?.sessionName == nil)
        check("the version and session name are capped",
              started(["version": String(repeating: "9", count: 40)])?.version?.count == 32
                && started(["session_name": String(repeating: "s", count: 200)])?.sessionName?.unicodeScalars.count == 128)

        let both = HookGate.decodeStatusline(body: statuslineBody(limits: true), origin: .local)
        check("one statusline body yields usage and meta together", both?.host == SessionKey.local && both?.usage?.fiveHour?.usedPercent == 8 && both?.meta?.model == "Opus 5.5")
        let metaOnly = HookGate.decodeStatusline(body: statuslineBody(), origin: .tunnel(host: "t@h"))
        check("a body without rate limits still yields meta, on the tunnel's host", metaOnly?.host == "t@h" && metaOnly?.usage == nil && metaOnly?.meta != nil)
        check("a body with neither decodes to no post", HookGate.decodeStatusline(body: statuslineBody(session: nil, model: nil, effort: nil), origin: .local) == nil)

        let labels = ["low": "Low", "medium": "Medium", "high": "High", "xhigh": "XHigh", "max": "Max", "ultra": "Ultra", "XHIGH": "XHigh"]
        check("effort labels", labels.allSatisfy { SessionEffort.label($0.key) == $0.value }, "\(labels.map { SessionEffort.label($0.key) })")
    }

    private static func localHook(_ kind: HookEventKind, session: String) -> HookRequest {
        hook(kind, session: session, host: nil, pane: nil, iterm: "w0t0p0:D")
    }

    private static func localCard(_ store: SessionStore, _ session: String) -> SessionCard? {
        store.cards.first { $0.sessionKey == SessionKey(host: SessionKey.local, sessionId: session) }
    }

    private static func checkSessionDataStore() {
        let store = SessionStore(engine: Engine(path: "/nonexistent/engine"))
        let key = SessionKey(host: SessionKey.local, sessionId: "m1")
        store.applyStatusline(StatuslinePost(host: SessionKey.local, usage: nil, meta: SessionMeta(sessionId: "m1", model: "Opus 5.5", effort: "high")))
        check("a statusline post for a session with no record is dropped", store.live.records.isEmpty)

        store.apply(localHook(.userPromptSubmit(prompt: "first"), session: "m1"))
        store.applyStatusline(StatuslinePost(host: SessionKey.local, usage: nil, meta: SessionMeta(sessionId: "m1", model: "Opus 5.5", effort: "high")))
        check("a statusline post sets model and effort on the record", store.live.records[key]?.model == "Opus 5.5" && store.live.records[key]?.effort == "high")
        store.applyStatusline(StatuslinePost(host: SessionKey.local, usage: nil, meta: SessionMeta(sessionId: "m1", model: nil, effort: "max")))
        check("a post without a model keeps the model and the latest effort wins", store.live.records[key]?.model == "Opus 5.5" && localCard(store, "m1")?.effortLabel == "Max")
        store.applyStatusline(StatuslinePost(host: "other@host", usage: nil, meta: SessionMeta(sessionId: "m1", model: "Sonnet", effort: nil)))
        check("meta is keyed by host and session", store.live.records[key]?.model == "Opus 5.5")
        store.applyStatusline(StatuslinePost(host: SessionKey.local, usage: nil, meta: SessionMeta(
            sessionId: "m1", model: nil, effort: nil, version: "2.1.339", projectDir: "/work/start", sessionName: "Casual greeting")))
        store.applyStatusline(StatuslinePost(host: SessionKey.local, usage: nil, meta: SessionMeta(sessionId: "m1", model: nil, effort: "max")))
        let started = store.live.records[key]
        check("a statusline post sets the version, start folder and session name, and a later post without them keeps them",
              started?.version == "2.1.339" && started?.projectDir == "/work/start" && started?.sessionName == "Casual greeting")

        let stop = HookRequest(source: HookSource(iterm: "w0t0p0:D"), event: HookEvent(sessionId: "m1", cwd: "/work", transcriptPath: "/t", permissionMode: nil,
                                                                                    effort: "xhigh", kind: .stop(lastAssistantMessage: "All done.\n\n- one")), receivedAt: Date())
        store.apply(stop)
        let card = localCard(store, "m1")
        check("a done card carries prompt, model, effort label and the raw reply",
              card?.lastPrompt == "first" && card?.model == "Opus 5.5" && card?.effortLabel == "XHigh" && card?.fullReply == "All done.\n\n- one" && card?.sessionKey == key,
              "\(String(describing: card?.effortLabel))")
        store.apply(localHook(.userPromptSubmit(prompt: "second"), session: "m1"))
        let busy = localCard(store, "m1")
        check("a working card keeps the new prompt and has no full reply", busy?.lastPrompt == "second" && busy?.fullReply == nil && busy?.effortLabel == "XHigh")
        store.apply(localHook(.userPromptSubmit(prompt: String(repeating: "p", count: SessionTable.promptCap + 50)), session: "m1"))
        check("a long prompt is capped", store.live.records[key]?.lastPrompt?.count == SessionTable.promptCap)
        store.apply(localHook(.sessionStart(source: "clear"), session: "m1"))
        check("a SessionStart clears the prompt", store.live.records[key]?.lastPrompt == nil && store.live.records[key]?.model == "Opus 5.5")

        let plain = SessionCard(row: .hookOnly(LiveSession(key: SessionKey(host: SessionKey.local, sessionId: "p"), place: nil, pid: nil, cwd: "/w", transcriptPath: "/t",
                                                          phase: .working, lastEventAt: Date())), hostLabels: [:])
        check("a card with no data has none of the new fields", plain.lastPrompt == nil && plain.model == nil && plain.effortLabel == nil && plain.fullReply == nil)
    }

    private static func withLog<T>(_ name: String, _ body: @MainActor (String) async -> T) async -> T {
        let path = NSTemporaryDirectory() + "vj-selftest-\(name)-\(getpid()).log"
        let previous = getenv("VIBE_JUMP_LOG").map { String(cString: $0) }
        try? FileManager.default.removeItem(atPath: path)
        setenv("VIBE_JUMP_LOG", path, 1)
        defer {
            if let previous { setenv("VIBE_JUMP_LOG", previous, 1) } else { unsetenv("VIBE_JUMP_LOG") }
            try? FileManager.default.removeItem(atPath: path)
        }
        return await body(path)
    }

    private static func logLines(_ path: String) -> [String] {
        ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private static func checkSessionDataArchive(_ engine: Engine) async {
        await withLog("archive") { path in
            let store = await loadedStore(engine)
            store.apply(hook(.userPromptSubmit(prompt: "q"), session: "a1", pane: "%3"))
            store.apply(hook(.stop(lastAssistantMessage: "ok"), session: "a1", pane: "%3"))
            store.apply(localHook(.stop(lastAssistantMessage: "local ok"), session: "a2"))
            let polledId = remoteHost + "|%3"
            let polled = store.cards.first { $0.id == polledId }
            check("a polled card with a hook record is archivable", polled?.sessionKey == SessionKey(host: remoteHost, sessionId: "a1") && polled?.fullReply == "ok")
            check("a polled card with no hook record has no archive key", store.cards.first { $0.id == remoteHost + "|%0" }?.sessionKey == nil)

            let total = store.filtered.count
            store.select(SessionKey(host: remoteHost, sessionId: "a1"))
            check("selecting a card selects its id", store.selection == polledId)
            store.archive(polled!.sessionKey!)
            check("archive hides the card from cards, filtered and groups and counts it",
                  !store.cards.contains { $0.id == polledId } && !store.filtered.contains { $0.id == polledId } && !store.groups.flatMap(\.cards).contains { $0.id == polledId }
                      && store.filtered.count == total - 1 && store.archivedCount == 1)
            check("archiving the selected card moves the selection off it", store.selection != polledId && store.selection == store.filtered.first?.id, "\(String(describing: store.selection))")

            store.apply(hook(.stop(lastAssistantMessage: "again"), session: "a1", pane: "%3"))
            check("a Stop does not unarchive", store.archivedCount == 1 && !store.cards.contains { $0.id == polledId })
            store.applyStatusline(StatuslinePost(host: remoteHost, usage: nil, meta: SessionMeta(sessionId: "a1", model: "M", effort: nil)))
            check("a statusline post does not unarchive", store.archivedCount == 1)
            store.apply(hook(.userPromptSubmit(prompt: "back"), session: "a1", pane: "%3"))
            check("a new prompt unarchives the card", store.archivedCount == 0 && store.cards.contains { $0.id == polledId })

            let localKey = SessionKey(host: SessionKey.local, sessionId: "a2")
            store.archive(localKey)
            store.apply(localHook(.permissionRequest(tool("Bash"), suggestions: []), session: "a2"))
            check("a permission request unarchives the card", store.archivedCount == 0 && localCard(store, "a2") != nil)
            store.apply(localHook(.stop(lastAssistantMessage: "x"), session: "a2"))
            store.archive(localKey)
            store.apply(localHook(.permissionRequest(tool("AskUserQuestion", input: ask("Which?")), suggestions: []), session: "a2"))
            check("an AskUserQuestion unarchives the card", store.archivedCount == 0 && localCard(store, "a2")?.status == .question)

            store.archive(SessionKey(host: SessionKey.local, sessionId: "nobody"))
            check("archiving a key with no record does nothing", store.archivedCount == 0)

            let askRequest = localHook(.permissionRequest(tool("Bash"), suggestions: []), session: "a3")
            store.apply(localHook(.userPromptSubmit(prompt: "x"), session: "a3"))
            store.apply(askRequest)
            let holding = Task { await store.reply(to: askRequest) }
            let held = await waitFor { store.held[SessionKey(host: SessionKey.local, sessionId: "a3")] != nil }
            store.archive(SessionKey(host: SessionKey.local, sessionId: "a3"))
            check("a card holding a permission cannot be archived", held && store.archivedCount == 0)
            store.answer(SessionKey(host: SessionKey.local, sessionId: "a3"), .allowOnce)
            _ = await holding.value

            store.apply(localHook(.sessionEnd(reason: "other"), session: "a2"))
            store.archive(localKey)
            check("an ended session stays archived until its record is gone", store.archivedCount == 1)
            store.refresh()
            while let task = store.refreshTask { await task.value }
            check("a record pruned by a refresh leaves the archive", store.live.records[localKey] == nil && store.archivedCount == 0)

            store.archive(SessionKey(host: remoteHost, sessionId: "a1"))
            store.unarchiveAll()
            check("unarchiveAll brings every card back", store.archivedCount == 0 && store.cards.contains { $0.id == polledId })

            let lines = logLines(path)
            check("archive and unarchive are logged with host and short session id",
                  lines.contains { $0.hasSuffix("archive \(remoteHost) a1") } && lines.contains { $0.hasSuffix("unarchive \(remoteHost) a1 prompt") }
                      && lines.contains { $0.hasSuffix("unarchive local a2 permission") } && lines.contains { $0.hasSuffix("unarchive local a2 gone") }
                      && lines.contains { $0.hasSuffix("unarchive \(remoteHost) a1 all") }, lines.filter { $0.contains("archive") }.joined(separator: " | "))
        }
    }

    private static func checkSessionDataServer() async {
        let dir = tempDir(), home = tempDir()
        await withLog("data-server") { path in
            defer { for url in [dir, home] { try? FileManager.default.removeItem(at: url) } }
            let store = SessionStore(engine: Engine(path: "/nonexistent/engine"))
            guard let (server, config) = await startServer(dir: dir, log: HookEventLog(), handler: { request in
                await MainActor.run { store.apply(request) }
                return .empty
            }, statusline: { post in
                await MainActor.run { store.applyStatusline(post) }
            }) else { check("session data server starts", false); return }
            defer { server.stop() }
            try? HookInstaller.writeCurlConfig(config, in: home.appendingPathComponent("Library/Application Support/VibeJump"))
            let key = SessionKey(host: SessionKey.local, sessionId: "d1")

            @MainActor func hookPost(_ event: String, _ extra: [String: Any] = [:]) async {
                let call = HookCall(command: HookInstaller.command, home: home, body: hookBody(event, session: "d1", extra: extra))
                _ = await waitFor(seconds: 5) { call.finished }
            }
            @MainActor func statuslinePost(_ body: Data) async -> String? {
                let call = HookCall(command: #"/usr/bin/curl -s -K "$HOME/Library/Application Support/VibeJump/hook.curlrc" -H "X-VJ-Kind: statusline" --data-binary @- -o /dev/null -w "%{http_code}""#,
                                    home: home, body: body)
                guard await waitFor(seconds: 5, { call.finished }) else { return nil }
                return String(decoding: call.output, as: UTF8.self)
            }

            await hookPost("UserPromptSubmit", ["prompt": promptSecret])
            await hookPost("Stop", ["effort": ["level": "xhigh"], "last_assistant_message": replySecret])
            let card = localCard(store, "d1")
            check("a prompt then a Stop through the real server give the card prompt, effort label and full reply",
                  card?.lastPrompt == promptSecret && card?.effortLabel == "XHigh" && card?.fullReply == replySecret && card?.model == nil, "\(String(describing: card))")

            let early = await statuslinePost(statuslineBody(session: "not-yet"))
            check("a statusline post for an unknown session answers 200 and creates no record", early == "200" && store.live.records.count == 1, "\(String(describing: early))")
            let posted = await statuslinePost(statuslineBody())
            check("a statusline post for the session gives its card the model", posted == "200" && localCard(store, "d1")?.model == "Opus 5.5", "\(String(describing: posted))")

            let withLimits = await statuslinePost(statuslineBody(model: "Sonnet 4.6", effort: "medium", limits: true))
            let after = localCard(store, "d1")
            check("a post with rate_limits updates usage and meta together",
                  withLimits == "200" && store.usage[SessionKey.local]?.fiveHour?.usedPercent == 8 && after?.model == "Sonnet 4.6" && after?.effortLabel == "Medium", "\(String(describing: after?.model))")

            store.archive(key)
            await hookPost("Stop", ["last_assistant_message": "again"])
            _ = await statuslinePost(statuslineBody())
            check("a Stop and a statusline post leave the card archived", store.archivedCount == 1 && localCard(store, "d1") == nil)
            await hookPost("UserPromptSubmit", ["prompt": "next"])
            check("a prompt through the server brings the card back", store.archivedCount == 0 && localCard(store, "d1")?.lastPrompt == "next")

            let log = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            check("the app log holds no prompt, reply or private statusline field",
                  ![promptSecret, replySecret, privateSecret, "again", "Opus", "Sonnet", "cost", "total_cost"].contains { log.contains($0) } && log.contains("unarchive local d1 prompt"), log)
        }
    }
}
