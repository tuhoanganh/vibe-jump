import AppKit
import Foundation

extension SelfTest {
    static func checkCompaction(_ engine: Engine) async {
        checkCompactionRule()
        await checkCompactionOnStore(engine)
        await checkCompactionFocus(engine)
        await checkCompactRows(engine)
    }

    private static func ruleCard(_ phase: SessionPhase, age: TimeInterval, now: Date, work: SessionWork = SessionWork()) -> SessionCard {
        let key = SessionKey(host: SessionKey.local, sessionId: "rule")
        let live = LiveSession(key: key, place: nil, pid: nil, cwd: "/work/rule", transcriptPath: "/t", phase: phase,
                               lastEventAt: now.addingTimeInterval(-age), work: work)
        return SessionCard(row: .hookOnly(live), hostLabels: [:])
    }

    private static func polledCard(_ status: String, age: TimeInterval, now: Date) -> SessionCard? {
        let activity = now.addingTimeInterval(-age).timeIntervalSince1970
        let json = "{\"id\":\"h|%1\",\"host\":\"h\",\"session\":\"s\",\"pane\":\"%1\",\"activity\":\(activity),\"status\":\"\(status)\"}"
        guard let session = try? JSONDecoder().decode(Session.self, from: Data(json.utf8)) else { return nil }
        return SessionCard(row: .polled(session, live: nil), hostLabels: [:])
    }

    private static func checkCompactionRule() {
        let now = Date()
        let hour = Compaction.threshold
        check("the compaction threshold is one hour", hour == 3600)
        var running = SessionWork()
        let agent: [String: Any] = ["description": "Sweep the logs", "prompt": "brief", "subagent_type": "general-purpose", "run_in_background": true]
        running.apply(pre("Agent", agent, useId: "c-run"), at: now)
        running.apply(post("Agent", agent, ["agentId": "a-run", "status": "async_launched"], useId: "c-run"), at: now)
        check("the running-subagent fixture has one running run", running.runningSubagents == 1, "\(running.runningSubagents)")
        let bash = tool("Bash")
        let rows: [(String, SessionCard?, Bool, Bool, Bool)] = [
            ("a done session idle for two hours", ruleCard(.done(lastMessage: "ok"), age: 2 * hour, now: now), false, false, true),
            ("an idle tmux pane idle for two hours", polledCard("idle", age: 2 * hour, now: now), false, false, true),
            ("an ended session idle for two hours", ruleCard(.ended(reason: "other"), age: 2 * hour, now: now), false, false, true),
            ("a done session exactly at the threshold", ruleCard(.done(lastMessage: nil), age: hour, now: now), false, false, true),
            ("a done session one minute short of the threshold", ruleCard(.done(lastMessage: nil), age: hour - 60, now: now), false, false, false),
            ("a working session idle for two hours", ruleCard(.working, age: 2 * hour, now: now), false, false, false),
            ("a thinking session idle for two hours", ruleCard(.thinking, age: 2 * hour, now: now), false, false, false),
            ("a session waiting for input for two hours", ruleCard(.waitingInput, age: 2 * hour, now: now), false, false, false),
            ("a failed session idle for two hours", ruleCard(.failed(error: "server_error"), age: 2 * hour, now: now), false, false, false),
            ("a session asking for approval for two hours", ruleCard(.needsPermission(PermissionAsk(tool: bash, suggestions: [])), age: 2 * hour, now: now), false, false, false),
            ("a tmux pane of unknown state idle for two hours", polledCard("mystery", age: 2 * hour, now: now), false, false, false),
            ("a done session with a running subagent", ruleCard(.done(lastMessage: "ok"), age: 2 * hour, now: now, work: running), false, false, false),
            ("a selected done session", ruleCard(.done(lastMessage: "ok"), age: 2 * hour, now: now), true, false, false),
            ("an expanded done session", ruleCard(.done(lastMessage: "ok"), age: 2 * hour, now: now), false, true, false),
        ]
        for (name, card, selected, expanded, compact) in rows {
            guard let card else { check("the rule fixture for \(name) decodes", false); continue }
            let got = Compaction.isCompact(card, now: now, selected: selected, expanded: expanded)
            check("\(name) renders \(compact ? "compact" : "full")", got == compact, "status \(card.status) since \(card.since)")
        }
        if let old = rows[0].1 {
            check("a selected or expanded dormant card is still dormant, so its place in the list stays",
                  Compaction.isDormant(old, now: now) && !Compaction.isCompact(old, now: now, selected: true, expanded: false))
        }
    }

    private static func dormantStore(_ engine: Engine) async -> SessionStore {
        let store = await loadedStore(engine)
        func ago(_ seconds: Double) -> Date { Date().addingTimeInterval(-seconds) }
        func done(_ session: String, _ project: String, _ seconds: Double, reply: String? = "Finished.") {
            store.apply(hook(.stop(lastAssistantMessage: reply), session: session, host: remoteHost, pane: nil, cwd: "/home/user/\(project)", at: ago(seconds)))
        }
        done("old-a", "billing", 3 * 3600)
        done("old-b", "notes", 1.5 * 3600)
        done("fresh", "gateway", 600)
        store.resetForOpen()
        return store
    }

    private static func names(_ store: SessionStore, _ host: String = remoteHost) -> [String] {
        store.groups.first { $0.key == host }?.cards.map(\.name) ?? []
    }

    private static func compactNames(_ store: SessionStore) -> [String] {
        store.filtered.filter(store.isCompact).map(\.name)
    }

    private static func checkCompactionOnStore(_ engine: Engine) async {
        let store = await dormantStore(engine)
        func card(_ name: String) -> SessionCard? { store.filtered.first { $0.name == name } }
        check("dormant cards sit at the bottom of their host group, newest first, and the live ones keep their order",
              names(store) == ["my-project", "gateway", "notes", "infra-2", "billing"], "\(names(store))")
        check("only the dormant cards render compact", compactNames(store) == ["notes", "infra-2", "billing"], "\(compactNames(store))")
        check("a tmux pane of unknown state on another host keeps its full card", store.filtered.contains { $0.host == "dev@192.0.2.11" && !store.isCompact($0) })

        let order = store.filtered.map(\.id)
        guard let gateway = card("gateway"), let notes = card("notes"), let billing = card("billing") else { check("the compaction fixture has its cards", false); return }
        store.selection = gateway.id
        store.moveSelection(1)
        check("moving the selection down onto a compact row opens it as a full card", store.selection == notes.id && !store.isCompact(notes) && compactNames(store) == ["infra-2", "billing"], "\(compactNames(store))")
        check("selecting a compact row does not move it", store.filtered.map(\.id) == order)
        store.moveSelection(1)
        check("moving on closes the row again and opens the next", compactNames(store) == ["notes", "billing"], "\(compactNames(store))")
        store.selection = gateway.id
        store.toggleExpanded(billing.id)
        check("expanding a compact row opens it as a full card", !store.isCompact(billing) && store.filtered.map(\.id) == order)
        store.toggleExpanded(billing.id)
        check("collapsing it again makes it compact", store.isCompact(billing))

        let log = NSTemporaryDirectory() + "vj-selftest-compact-\(getpid()).log"
        try? FileManager.default.removeItem(atPath: log)
        setenv("FAKE_ENGINE_LOG", log, 1)
        if let infra = card("infra-2"), store.isCompact(infra) {
            store.open(infra)
            let jumped = await waitFor { ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").contains("--attach user@192.0.2.10 claude-infra-2 %3") }
            check("opening a compact row jumps to its pane", jumped, (try? String(contentsOfFile: log, encoding: .utf8)) ?? "no log")
            _ = await waitFor { store.pendingAction == nil }
        } else {
            check("the tmux idle card renders compact for the jump check", false)
        }
        unsetenv("FAKE_ENGINE_LOG")
        try? FileManager.default.removeItem(atPath: log)

        store.apply(hook(.userPromptSubmit(prompt: "Look again"), session: "old-a", host: remoteHost, pane: nil, cwd: "/home/user/billing"))
        check("a new prompt restores the full card and lifts it above the dormant ones",
              names(store) == ["my-project", "billing", "gateway", "notes", "infra-2"] && compactNames(store) == ["notes", "infra-2"], "\(names(store)) \(compactNames(store))")
        store.apply(hook(.stop(lastAssistantMessage: "Done again."), session: "old-a", host: remoteHost, pane: nil, cwd: "/home/user/billing"))
        check("finishing again keeps the full card until the threshold passes", card("billing").map(store.isCompact) == false)

        store.selection = card("my-project")?.id
        store.now = Date().addingTimeInterval(Compaction.threshold + 1)
        check("cards that cross the threshold as the clock moves compact with no event and sink by recency",
              names(store) == ["my-project", "billing", "gateway", "notes", "infra-2"] && compactNames(store) == ["billing", "gateway", "notes", "infra-2"],
              "\(names(store)) \(compactNames(store))")
        store.resetForOpen()
        check("opening the panel resets the compaction clock", abs(store.now.timeIntervalSinceNow) < 5 && card("gateway").map(store.isCompact) == false)

        guard let notesKey = card("notes")?.sessionKey else { check("the notes card has a session key", false); return }
        store.archive(notesKey)
        check("an archived dormant card is gone, not compact", card("notes") == nil && !compactNames(store).contains("notes") && store.archivedCount == 1)
        store.unarchiveAll()
        check("unarchiving brings it back compact", card("notes").map(store.isCompact) == true)

        let ask = hook(.permissionRequest(tool("Bash", input: .object(["command": .string("ls")])), suggestions: []), session: "old-b", host: remoteHost, pane: nil,
                       cwd: "/home/user/notes", at: Date().addingTimeInterval(-2 * 3600))
        store.apply(ask)
        Task { _ = await store.reply(to: ask) }
        _ = await waitFor { !store.held.isEmpty }
        check("a card holding an ask keeps its full card however old it is", card("notes").map(store.isCompact) == false && card("notes")?.heldPrompt != nil)
        store.answer(notesKey, .deny)
    }

    private static func checkCompactionFocus(_ engine: Engine) async {
        let store = await dormantStore(engine)
        let all = store.cards.count
        guard let fresh = store.cards.first(where: { $0.name == "gateway" })?.sessionKey,
              let notes = store.cards.first(where: { $0.name == "notes" })?.sessionKey else { check("the focus fixture has its cards", false); return }
        store.presentAttention(fresh, done: true)
        check("focus counts dormant cards among the hidden ones", store.hiddenCount == all - 1 && store.filtered.count == 1, "\(store.hiddenCount) of \(all)")
        check("the focused card renders full", store.filtered.first.map(store.isCompact) == false)
        store.select(notes, expand: true)
        check("a dormant session joining the focus opens as a full card", store.filtered.contains { $0.sessionKey == notes } && store.filtered.allSatisfy { !store.isCompact($0) })
        store.showAll()
        check("showing all brings the other dormant cards back as compact rows at the bottom",
              compactNames(store) == ["infra-2", "billing"] && names(store).suffix(3) == ["notes", "infra-2", "billing"], "\(names(store)) \(compactNames(store))")
    }

    private static func checkCompactRows(_ engine: Engine) async {
        let store = await dormantStore(engine)
        for i in 0..<20 {
            store.apply(hook(.stop(lastAssistantMessage: "Old reply \(i)."), session: "pile-\(i)", host: remoteHost, pane: nil,
                             cwd: "/home/user/pile-\(i)", at: Date().addingTimeInterval(-Double(4 + i) * 3600)))
        }
        store.resetForOpen()
        let frames = FrameLog()
        let (window, size) = await hostPanel(store, frames: frames)
        defer { window.orderOut(nil) }
        try? await Task.sleep(for: .milliseconds(400))
        func id(_ name: String) -> SessionCard.ID? { store.filtered.first { $0.name == name }?.id }
        guard let gateway = id("gateway"), let notes = id("notes"), let billing = id("billing"), let infra = id("infra-2"),
              let last = store.filtered.last(where: store.isCompact)?.id else { check("the compact row fixture has its cards", false); return }

        if let full = frames.frames["title:\(gateway)"], let compact = frames.frames["compact-title:\(notes)"], let row = frames.frames["compact:\(notes)"] {
            check("a compact row's title starts where a full card's title starts", abs(full.minX - compact.minX) <= 0.5, "full \(full.minX) compact \(compact.minX)")
            check("a compact row is one line", row.height < 32, "\(row.height)")
        } else {
            check("the full and compact titles report frames", false, "\(frames.frames.keys.sorted())")
        }
        check("a compact row has no full header, archive button or model badge",
              frames.frames["title:\(notes)"] == nil && frames.frames["archive:\(notes)"] == nil && frames.frames["archive:\(gateway)"] != nil)
        check("a compact row shows the expand icon when its session has a reply, and not otherwise",
              frames.frames["compact-expand:\(billing)"] != nil && frames.frames["compact-expand:\(infra)"] == nil && frames.frames["compact:\(infra)"] != nil)

        if let row = frames.frames["compact:\(notes)"] {
            press(window, at: NSPoint(x: row.minX + 60, y: size.height - row.midY))
            let opened = await waitFor { store.selection == notes && frames.frames["title:\(notes)"] != nil && frames.frames["compact:\(notes)"] == nil }
            check("a click on a compact row selects it and opens it as a full card", opened && store.expanded.isEmpty, "selection \(String(describing: store.selection))")
        } else {
            check("the compact row reports a frame for the click", false)
        }
        store.selection = gateway
        _ = await waitFor { frames.frames["compact:\(notes)"] != nil }
        if let expand = frames.frames["compact-expand:\(billing)"] {
            press(window, at: NSPoint(x: expand.midX, y: size.height - expand.midY))
            let opened = await waitFor { store.expanded == [billing] && frames.frames["reply-box"] != nil && frames.frames["compact:\(billing)"] == nil }
            check("the expand icon on a compact row opens the full card with its reply", opened && store.selection == gateway,
                  "expanded \(store.expanded) selection \(String(describing: store.selection))")
            store.toggleExpanded(billing)
        }
        try? await Task.sleep(for: .milliseconds(300))
        let viewport = frames.frames["viewport"]
        let lastHidden = frames.frames["compact:\(last)"].flatMap { row in viewport.map { !$0.contains(row) } } ?? false
        store.selection = last
        try? await Task.sleep(for: .milliseconds(500))
        let header = frames.frames["title:\(last)"]
        check("selecting the bottom compact row of an overflowing list scrolls its header into view",
              lastHidden && viewport.map { v in header.map { v.contains($0) } ?? false } == true,
              "viewport \(String(describing: viewport)) header \(String(describing: header)) hidden before \(lastHidden)")
    }

    static func renderCompaction(prefix: String, engine: Engine) async {
        let store = await loadedStore(engine)
        func ago(_ seconds: Double) -> Date { Date().addingTimeInterval(-seconds) }
        store.apply(hook(.userPromptSubmit(prompt: "Add a retry to the sync job and update its tests."), session: "c1", pane: "%0", cwd: "/home/user/my-project", at: ago(300)))
        store.apply(hook(.preToolUse(tool("Bash", input: .object(["command": .string("swift test"), "description": .string("Run the sync tests")]))), session: "c1", pane: "%0", cwd: "/home/user/my-project", at: ago(4)))
        store.apply(hook(.userPromptSubmit(prompt: "Why is the cache cold after deploys?"), session: "c2", host: nil, pane: nil, iterm: "w0t1p0:0F0F0F0F-1111-2222-3333-444444444444", cwd: "/Users/user/code/cache", at: ago(900)))
        store.apply(hook(.stop(lastAssistantMessage: "The warmup job runs before the new pods are ready, so it fills the old ones."), session: "c2", host: nil, pane: nil, iterm: "w0t1p0:0F0F0F0F-1111-2222-3333-444444444444", cwd: "/Users/user/code/cache", at: ago(600)))
        store.apply(hook(.stop(lastAssistantMessage: "Renamed the flag."), session: "c3", host: nil, pane: nil, iterm: "w0t2p0:1A1A1A1A-1111-2222-3333-444444444444", cwd: "/Users/user/code/site", at: ago(5 * 86400)))
        store.apply(hook(.stop(lastAssistantMessage: "Bumped the chart."), session: "c4", host: nil, pane: nil, iterm: "w0t3p0:2B2B2B2B-1111-2222-3333-444444444444", cwd: "/Users/user/code/charts", at: ago(6 * 86400)))
        store.apply(hook(.stop(lastAssistantMessage: "Notes are in the doc."), session: "c5", host: nil, pane: nil, cwd: "/Users/user/code/notes", at: ago(3700)))
        store.applyUsage(usageFixture(), host: usageHost)
        store.resetForOpen()
        for (name, selected) in [("compact", nil as SessionCard.ID?), ("compact-selected", store.filtered.first { $0.name == "site" }?.id)] {
            store.selection = selected ?? store.filtered.first?.id
            for dark in [false, true] {
                guard let (data, size) = await PanelRender.png(of: store, dark: dark) else { continue }
                let file = "\(prefix)-\(name)\(dark ? "-dark" : "").png"
                try? data.write(to: URL(fileURLWithPath: file))
                print("wrote \(file) \(Int(size.width))x\(Int(size.height)) compact \(store.filtered.filter(store.isCompact).count) of \(store.filtered.count)")
            }
        }
    }
}
