import Foundation

extension SelfTest {
    nonisolated static let remoteHost = "user@192.0.2.10"

    static func checkSessions(_ engine: Engine, samplesDir: URL) async {
        checkReducer()
        checkFixtureReplay(samplesDir)
        checkPlaceBinding()
        checkPrune()
        checkRows()
        if let snapshot = try? await engine.list() { checkTwoHourIdle(snapshot) }
        else { check("idle over two hours stays listed while its pane exists", false, "engine list failed") }
    }

    static func hook(_ kind: HookEventKind, session: String = "s1", host: String? = remoteHost, pane: String? = "%3",
                     iterm: String? = nil, cwd: String = "/work", at: Date = Date(), pid: Int32? = nil) -> HookRequest {
        HookRequest(source: HookSource(pane: pane, iterm: iterm, host: host, pid: pid),
                    event: HookEvent(sessionId: session, cwd: cwd, transcriptPath: "/t", permissionMode: nil, kind: kind),
                    receivedAt: at)
    }

    static func tool(_ name: String, input: JSONValue = .object([:])) -> ToolCall { ToolCall(name: name, input: input, useId: nil) }

    static func ask(_ question: String) -> JSONValue {
        .object(["questions": .array([.object(["question": .string(question), "options": .array([.object(["label": .string("Yes")])])])])])
    }

    private static func phases(_ kinds: [HookEventKind]) -> [SessionPhase] {
        var table = SessionTable()
        return kinds.map { kind in
            table.apply(hook(kind))
            return table.records.values.first?.phase ?? .starting
        }
    }

    private static func snapshot(hosts: [(String, Bool)], panes: [(String, String)]) -> Snapshot {
        let hostJSON = hosts.map { "{\"key\":\"\($0.0)\",\"reachable\":\($0.1)}" }.joined(separator: ",")
        let paneJSON = panes.map { "{\"id\":\"\($0.0)|\($0.1)\",\"host\":\"\($0.0)\",\"session\":\"s\",\"pane\":\"\($0.1)\"}" }.joined(separator: ",")
        let data = Data("{\"hosts\":[\(hostJSON)],\"sessions\":[\(paneJSON)]}".utf8)
        return (try? JSONDecoder().decode(Snapshot.self, from: data)) ?? (try! JSONDecoder().decode(Snapshot.self, from: Data("{}".utf8)))
    }

    private static func checkReducer() {
        let bash = tool("Bash"), write = tool("Write")
        let permBash = HookEventKind.permissionRequest(bash, suggestions: [])
        let idle = HookEventKind.notification(message: "m", type: "idle_prompt")
        let post: (ToolCall) -> HookEventKind = { .postToolUse($0, response: .null) }

        check("SessionStart gives starting", phases([.sessionStart(source: "startup")]) == [.starting])
        check("SessionStart reopens an ended session", phases([.userPromptSubmit(prompt: "p"), .sessionEnd(reason: "r"), .sessionStart(source: nil)]).last == .starting)

        var table = SessionTable()
        table.apply(hook(.unrecognized(name: "Future")))
        check("unrecognized event creates no record", table.records.isEmpty)
        table.apply(hook(.userPromptSubmit(prompt: "p")))
        let before = table.records
        let change = table.apply(hook(.unrecognized(name: "Future"), at: Date().addingTimeInterval(60)))
        check("unrecognized event changes no record", table.records == before && change == nil)

        let afterEnd = phases([.userPromptSubmit(prompt: "p"), .sessionEnd(reason: "prompt_input_exit"),
                               .stop(lastAssistantMessage: "late"), .userPromptSubmit(prompt: "late"), .preToolUse(bash), permBash, idle, post(bash)])
        check("late Stop and UserPromptSubmit after SessionEnd stay ended", afterEnd.dropFirst().allSatisfy { $0 == .ended(reason: "prompt_input_exit") }, "\(afterEnd)")

        check("first event applies to starting", phases([idle]) == [.waitingInput])
        check("UserPromptSubmit clears a pending ask", phases([permBash, .userPromptSubmit(prompt: "p")]).last == .thinking)
        check("PreToolUse gives working", phases([.preToolUse(bash)]) == [.working])
        let pending = phases([permBash, .preToolUse(write)]).last
        check("PreToolUse keeps a pending permission", pending == .needsPermission(PermissionAsk(tool: bash, suggestions: [])), "\(String(describing: pending))")
        let question = tool("AskUserQuestion", input: ask("Q?"))
        let questionPhase = phases([.permissionRequest(question, suggestions: [])]).last
        check("PreToolUse keeps a pending question", phases([.permissionRequest(question, suggestions: []), .preToolUse(bash)]).last == questionPhase)
        check("PermissionRequest for a bad AskUserQuestion is a permission", phases([.permissionRequest(tool("AskUserQuestion", input: .object(["questions": .string("x")])), suggestions: [])]).last?.label == "needsPermission(AskUserQuestion)")
        check("newer PermissionRequest replaces the older one", phases([permBash, .permissionRequest(write, suggestions: [])]).last?.label == "needsPermission(Write)")
        check("PostToolUse for another tool keeps the ask", phases([permBash, post(write)]).last?.label == "needsPermission(Bash)")
        check("PostToolUse for the same tool clears the ask", phases([permBash, post(bash)]).last == .thinking)
        check("PostToolUse keeps a question for another tool", phases([.permissionRequest(question, suggestions: []), post(bash)]).last == questionPhase)
        check("PostToolUse clears a question for the same tool", phases([.permissionRequest(question, suggestions: []), post(question)]).last == .thinking)
        check("idle_prompt from working gives waitingInput", phases([.userPromptSubmit(prompt: "p"), idle]).last == .waitingInput)
        check("idle_prompt leaves done unchanged", phases([.stop(lastAssistantMessage: "x"), idle]).last == .done(lastMessage: "x"))
        check("idle_prompt leaves a pending ask unchanged", phases([permBash, idle]).last?.label == "needsPermission(Bash)")
        check("other notification types change nothing", phases([.userPromptSubmit(prompt: "p"), .notification(message: "m", type: "permission_prompt")]).last == .thinking)
        check("Stop clears a pending ask", phases([permBash, .stop(lastAssistantMessage: nil)]).last == .done(lastMessage: nil))
        check("SessionEnd gives ended", phases([.sessionEnd(reason: "clear")]) == [.ended(reason: "clear")])
        checkThinkingAndCompacting(bash: bash, idle: idle, post: post)

        var bound = SessionTable()
        bound.apply(hook(.userPromptSubmit(prompt: "p"), pane: "%3"))
        bound.apply(hook(.stop(lastAssistantMessage: nil), pane: nil))
        check("an event without a place keeps the known place", bound.records.count == 1 && bound.records.values.first?.place == .pane(host: remoteHost, pane: "%3"))
        var split = SessionTable()
        split.apply(hook(.userPromptSubmit(prompt: "p"), host: remoteHost))
        split.apply(hook(.userPromptSubmit(prompt: "p"), host: "other@192.0.2.20"))
        split.apply(hook(.userPromptSubmit(prompt: "p"), host: nil, pane: nil))
        check("same session id on two hosts is two records", split.records.count == 3)
        let stamp = Date(timeIntervalSince1970: 1_000)
        var stamped = SessionTable()
        stamped.apply(hook(.userPromptSubmit(prompt: "p"), at: stamp))
        check("applied event stamps lastEventAt", stamped.records.values.first?.lastEventAt == stamp)
    }

    private static func checkThinkingAndCompacting(bash: ToolCall, idle: HookEventKind, post: (ToolCall) -> HookEventKind) {
        let prompt = HookEventKind.userPromptSubmit(prompt: "p")
        let done = SessionPhase.done(lastMessage: "x")
        check("a prompt gives thinking, PreToolUse working, PostToolUse thinking",
              phases([prompt, .preToolUse(bash), post(bash)]) == [.thinking, .working, .thinking])
        check("idle_prompt from thinking gives waitingInput", phases([prompt, idle]).last == .waitingInput)
        check("a manual compact from done goes compacting and back to done",
              phases([.stop(lastAssistantMessage: "x"), .preCompact(trigger: "manual"), .postCompact(trigger: "manual")]) == [done, .compacting(resume: done), done])
        check("an auto compact mid-turn goes from working to compacting and back to working",
              phases([.preToolUse(bash), .preCompact(trigger: "auto"), .postCompact(trigger: "auto")]) == [.working, .compacting(resume: .working), .working])
        check("a nested PreCompact keeps the first resume",
              phases([.preToolUse(bash), .preCompact(trigger: "auto"), .preCompact(trigger: "auto"), .postCompact(trigger: "auto")]).suffix(2) == [.compacting(resume: .working), .working])
        check("PostCompact outside compacting changes nothing", phases([prompt, .postCompact(trigger: "auto")]) == [.thinking, .thinking])
        check("SessionEnd during compacting gives ended",
              phases([prompt, .preCompact(trigger: "auto"), .sessionEnd(reason: "other")]).last == .ended(reason: "other"))
        check("PreCompact after SessionEnd stays ended",
              phases([.sessionEnd(reason: "other"), .preCompact(trigger: "auto")]).last == .ended(reason: "other"))
        check("StopFailure gives failed with its error and unknown when missing",
              phases([prompt, .stopFailure(error: "server_error"), .stopFailure(error: nil)]).suffix(2) == [.failed(error: "server_error"), .failed(error: "unknown")])
        check("a prompt after a failure gives thinking", phases([.stopFailure(error: "rate_limit"), prompt]).last == .thinking)
    }

    static func loadReplay(_ dir: URL, prefix: String, count: Int) -> [HookRequest] {
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasPrefix(prefix) && $0.hasSuffix(".json") }.sorted().prefix(count)
        return files.compactMap { file in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(file)),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let headers = root["headers"] as? [String: String], let body = root["body"],
                  let bodyData = try? JSONSerialization.data(withJSONObject: body),
                  case .success(let request) = HookGate.decode(headers: headers, body: bodyData) else { return nil }
            return request
        }
    }

    private static func replay(_ requests: [HookRequest]) -> (SessionTable, [SessionPhase]) {
        var table = SessionTable()
        var sequence: [SessionPhase] = []
        for request in requests {
            table.apply(request)
            if let phase = table.records.values.first?.phase { sequence.append(phase) }
        }
        return (table, sequence)
    }

    private static func checkFixtureReplay(_ dir: URL) {
        let local = loadReplay(dir, prefix: "local-0", count: 11)
        let (table, sequence) = replay(local)
        print("local replay phases: \(sequence.map(\.label).joined(separator: ", ")) done=\(sequence.compactMap { if case .done(let m) = $0 { m } else { nil } })")
        let expected: [SessionPhase] = [
            .thinking, .working, .needsPermission(PermissionAsk(tool: tool("Bash"), suggestions: [])), .thinking,
            .done(lastMessage: "PONG-A"), .thinking, .working, .needsPermission(PermissionAsk(tool: tool("Write"), suggestions: [])), .thinking,
            .done(lastMessage: "PONG-B"), .ended(reason: "prompt_input_exit"),
        ]
        check("local-001..011 replay one record", local.count == 11 && table.records.count == 1)
        check("local-001..011 phase sequence", sequence.map(\.label) == expected.map(\.label) && sequence.suffix(2) == Array(expected.suffix(2))
              && sequence[4] == expected[4] && sequence[9] == expected[9], "\(sequence.map(\.label))")
        check("local fixtures bind to .iterm", { if case .iterm? = table.records.values.first?.place { true } else { false } }())

        let remote = loadReplay(dir, prefix: "remote-0", count: 10)
        let (remoteTable, remoteSequence) = replay(remote)
        check("remote fixtures bind to .pane(user@192.0.2.10, %2)", remoteTable.records.values.first?.place == .pane(host: remoteHost, pane: "%2"), "\(String(describing: remoteTable.records.values.first?.place))")
        check("remote replay ends on SessionEnd", remoteSequence.last == .ended(reason: "prompt_input_exit"), "\(remoteSequence.map(\.label))")

        let ask = replay(loadReplay(dir, prefix: "s04-ask-perm", count: 3)).0.records.values.first?.phase
        if case .answeringQuestion(let q)? = ask {
            let question = q.questions.first
            check("s04-ask-perm-003 gives answeringQuestion with Pick a color. and Red, Blue",
                  question?.question == "Pick a color." && question?.options.map(\.label) == ["Red", "Blue"] && question?.header == "Color" && question?.multiSelect == false)
        } else { check("s04-ask-perm-003 gives answeringQuestion with Pick a color. and Red, Blue", false, "\(String(describing: ask))") }

        let deny = replay(loadReplay(dir, prefix: "s03-deny", count: 4)).1
        check("s03-deny replays to needsPermission then done without PostToolUse",
              deny.map(\.label).suffix(2) == ["needsPermission(Bash)", "done"] && deny.count == 4,
              "\(deny.map(\.label))")
    }

    private static func checkPlaceBinding() {
        check("host and pane bind to .pane", SessionPlace(source: HookSource(pane: "%1", iterm: "i", host: "h")) == .pane(host: "h", pane: "%1"))
        check("iterm binds to .iterm", SessionPlace(source: HookSource(pane: nil, iterm: "i", host: nil)) == .iterm("i"))
        check("pane without host falls back to iterm or nil", SessionPlace(source: HookSource(pane: "%1", iterm: nil, host: nil)) == nil)
    }

    private static let standard = snapshot(hosts: [(remoteHost, true), ("old@192.0.2.12", false)], panes: [(remoteHost, "%0"), (remoteHost, "%3")])

    private static func table(_ requests: HookRequest...) -> SessionTable {
        var t = SessionTable()
        requests.forEach { t.apply($0) }
        return t
    }

    private static func checkPrune() {
        let now = Date()
        let old = now.addingTimeInterval(-60)
        let working = HookEventKind.userPromptSubmit(prompt: "p")
        let ended = HookEventKind.sessionEnd(reason: "r")

        var gone = table(hook(working, session: "gone", pane: "%9", at: old))
        gone.prune(snapshot: standard, polledAt: now)
        check("prune a: old record whose pane vanished is removed", gone.records.isEmpty)

        var fresh = table(hook(working, session: "fresh", pane: "%9", at: now.addingTimeInterval(1)))
        fresh.prune(snapshot: standard, polledAt: now)
        check("prune a: record newer than polledAt is kept", fresh.records.count == 1)

        var down = table(hook(working, session: "down", host: "old@192.0.2.12", pane: "%9", at: old),
                         hook(working, session: "unknown", host: "gone@192.0.2.99", pane: "%9", at: old))
        down.prune(snapshot: standard, polledAt: now)
        check("unreachable and missing hosts are kept", down.records.count == 2)

        var local = table(hook(ended, session: "l", host: nil, pane: nil, iterm: "w0t0p0:X", at: old),
                          hook(ended, session: "u", host: nil, pane: nil, at: old),
                          hook(working, session: "alive", host: nil, pane: nil, iterm: "w0t1p0:Y", at: old))
        local.prune(snapshot: standard, polledAt: now)
        check("ended local and unbound records are pruned, live local kept", local.records.keys.map(\.sessionId) == ["alive"])

        var remoteEnded = table(hook(ended, session: "re", pane: "%3", at: old))
        remoteEnded.prune(snapshot: standard, polledAt: now)
        check("ended remote record is kept while its pane exists", remoteEnded.records.count == 1)

        var clear = table(hook(ended, session: "parent-old", pane: "%3", at: old), hook(working, session: "parent-new", pane: "%3", at: old))
        clear.prune(snapshot: standard, polledAt: now)
        check("prune c: ended record is removed when another live record shares its pane", clear.records.keys.map(\.sessionId) == ["parent-new"])

        var idle = table(hook(.stop(lastAssistantMessage: nil), session: "idle", pane: "%3", at: now.addingTimeInterval(-86_400 * 3)))
        idle.prune(snapshot: standard, polledAt: now)
        check("no idle timeout, a days-old record stays while its pane exists", idle.records.count == 1)
    }

    private static func rowLabels(_ rows: [SessionRow]) -> [String] {
        rows.map { row in
            switch row {
            case .polled(let s, let live): "polled \(s.pane) \(live?.key.sessionId ?? "-")"
            case .hookOnly(let live): "hook \(live.key.sessionId)"
            }
        }
    }

    private static func checkRows() {
        let now = Date()
        let working = HookEventKind.userPromptSubmit(prompt: "p")
        let t = table(
            hook(.sessionEnd(reason: "r"), session: "ended-new", pane: "%0", at: now),
            hook(working, session: "older-live", pane: "%0", at: now.addingTimeInterval(-50)),
            hook(working, session: "newer-live", pane: "%0", at: now.addingTimeInterval(-10)),
            hook(working, session: "local-old", host: nil, pane: nil, iterm: "a", at: now.addingTimeInterval(-100)),
            hook(working, session: "local-new", host: nil, pane: nil, iterm: "b", at: now.addingTimeInterval(-5)),
            hook(working, session: "unseen", pane: "%7", at: now.addingTimeInterval(-20)))
        let labels = rowLabels(t.rows(snapshot: standard))
        check("rows: polled in snapshot order preferring newest non-ended, then hook-only newest first",
              labels == ["polled %0 newer-live", "polled %3 -", "hook local-new", "hook unseen", "hook local-old"], "\(labels)")
        check("rows without a snapshot are all hook-only", rowLabels(t.rows(snapshot: nil)).allSatisfy { $0.hasPrefix("hook") })
    }

    private static func checkTwoHourIdle(_ listed: Snapshot) {
        let name = "idle over two hours stays listed while its pane exists"
        var t = table(hook(.userPromptSubmit(prompt: "p"), session: "idle", pane: "%3", at: Date().addingTimeInterval(-3 * 3600)))
        t.prune(snapshot: listed, polledAt: Date())
        let carried = t.rows(snapshot: listed).contains { row in
            if case .polled(let s, let live) = row { return s.id == "\(remoteHost)|%3" && live?.key.sessionId == "idle" }
            return false
        }
        check(name, t.records.count == 1 && carried)
    }
}
