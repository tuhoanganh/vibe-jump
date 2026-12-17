import AppKit
import Foundation

extension SelfTest {
    static func checkPlans(_ engine: Engine) async {
        checkPlanReplies()
        checkModelNames()
        checkPlanNaming()
        checkPlanRendering()
        await checkPlanHeld(engine)
        await checkPlanPane(engine)
        await checkPlanCard(engine)
    }

    @MainActor private final class ReplyCapture {
        var reply: HookReply?
    }

    private static func decision(_ reply: HookReply?) -> NSDictionary? {
        guard case .json(let data)? = reply, let root = try? JSONSerialization.jsonObject(with: data) as? NSDictionary,
              let output = root["hookSpecificOutput"] as? NSDictionary, output["hookEventName"] as? String == "PermissionRequest" else { return nil }
        return output["decision"] as? NSDictionary
    }

    private static func checkPlanReplies() {
        let prompt = PlanPrompt(planTool())
        let echoed: NSDictionary = ["plan": planMarkdown, "planFilePath": "/Users/user/.claude/plans/netflow-overview.md"]
        func approve(_ mode: String) -> NSDictionary {
            ["behavior": "allow", "updatedInput": echoed, "updatedPermissions": [["type": "setMode", "mode": mode, "destination": "session"]]]
        }
        check("Auto Mode allows with the input echoed and the session set to auto", decision(prompt.hookReply(.approve(.auto))) == approve("auto"))
        check("Manually Approve allows with the input echoed and the session set to default", decision(prompt.hookReply(.approve(.manual))) == approve("default"))
        check("Bypass Permissions allows with the input echoed and the session set to bypassPermissions", decision(prompt.hookReply(.approve(.bypass))) == approve("bypassPermissions"))
        check("the plan choices read Auto Mode, Manually Approve and Bypass Permissions", PlanMode.allCases.map(\.label) == ["Auto Mode", "Manually Approve", "Bypass Permissions"])
        check("feedback denies with the owner's words as the message and no interrupt",
              decision(prompt.hookReply(.reject(feedback: "  Split step 3 in two.\n"))) == ["behavior": "deny", "message": "Split step 3 in two."])
        check("blank feedback sends nothing", prompt.hookReply(.reject(feedback: " \n ")) == nil)
        if case .json(let data)? = prompt.hookReply(.approve(.manual)) {
            check("a path in the echoed input is not escaped", String(decoding: data, as: UTF8.self).contains("/Users/user/.claude/plans/netflow-overview.md"))
        } else { check("a path in the echoed input is not escaped", false) }
        check("approving moves the card to working and feedback to thinking", PlanAnswer.approve(.auto).outcome == .allowed && PlanAnswer.reject(feedback: "x").outcome == .denied)
        check("the log label never holds the feedback", !PlanAnswer.reject(feedback: "secret words").logLabel.contains("secret"))
        check("a plan with no text points at the plan file, or at the terminal when there is no file",
              PlanPrompt(tool("ExitPlanMode")).markdown.contains("terminal")
                  && PlanPrompt(tool("ExitPlanMode", input: .object(["planFilePath": .string("/p/x.md")]))).markdown == "The plan is in `/p/x.md`.")
        check("the status line reads plan ready for review, and other tools keep needs approval",
              CardStatus.permission(tool: "ExitPlanMode").label == "plan ready for review" && CardStatus.permission(tool: "Bash").label == "needs approval · Bash")
    }

    private static func checkModelNames() {
        let cases = [("claude-combo-opus-5-5", "Opus 5.5"), ("cc/claude-opus-5-5", "Opus 5.5"), ("claude-sonnet-4-6[1m]", "Sonnet 4.6"),
                     ("claude-haiku-4-5-20251001", "Haiku 4.5"), ("opus", "Opus"), ("Opus 5.5", "Opus 5.5"),
                     ("Opus 4.1 (1M context)", "Opus 4.1 (1M context)"), ("GPT-5", "GPT-5"), ("4-5", "4-5")]
        for (raw, shown) in cases {
            check("model name \(raw) reads \(shown)", ModelName.readable(raw) == shown, ModelName.readable(raw))
        }
        var live = LiveSession(key: SessionKey(host: SessionKey.local, sessionId: "m"), place: nil, pid: nil, cwd: "/w", transcriptPath: "/t", phase: .working, lastEventAt: Date())
        live.model = "claude-combo-opus-5-5"
        live.effort = "high"
        check("the card chip shows a router id as a readable name, and the statusLine decode keeps what Claude sent",
              SessionCard(row: .hookOnly(live), hostLabels: [:]).modelBadge == "Opus 5.5 · High"
                  && SessionMeta.decode(Data(#"{"session_id":"m","model":{"display_name":"claude-combo-opus-5-5"}}"#.utf8))?.model == "claude-combo-opus-5-5")
    }

    private static func hookCard(_ session: String = "abcdef123456", name: String? = nil, custom: String? = nil,
                                 cwd: String = "/Users/user/grafana-entities", agent: String? = nil) -> SessionCard {
        var live = LiveSession(key: SessionKey(host: SessionKey.local, sessionId: session), place: nil, pid: nil, cwd: cwd, transcriptPath: "/t", phase: .working, lastEventAt: Date())
        live.sessionName = name
        var names = DisplayNames()
        if let custom { names.rename(custom, for: .session(NameKey.hook(host: SessionKey.local, sessionId: session))) }
        let listed = agent.flatMap { try? JSONDecoder().decode(LocalAgent.self, from: Data(#"{"sessionId":"\#(session)","kind":"interactive","name":"\#($0)"}"#.utf8)) }
        return SessionCard(row: .hookOnly(live), hostLabels: [:], agents: listed.map { [session: $0] } ?? [:], names: names)
    }

    private static func checkPlanNaming() {
        let placeholder = "grafana-entities-24"
        check("a card with Claude's title reads folder then title and ignores the agents placeholder",
              hookCard(name: planTitle, agent: placeholder).title(.host) == "grafana-entities · \(planTitle)")
        let untitled = hookCard(agent: placeholder).title(.host)
        check("a card with no title reads folder then the first eight characters of the session id, never the placeholder",
              untitled == "grafana-entities · abcdef12" && !untitled.contains("-24"), untitled)
        check("a custom name replaces the whole title and wins over Claude's", hookCard(name: planTitle, custom: "Mine").title(.host) == "Mine")
        check("project grouping puts the host where the folder was", hookCard(name: planTitle).title(.project) == "This Machine · \(planTitle)")
        check("a title equal to the folder is not repeated", hookCard(name: "grafana-entities").title(.host) == "grafana-entities")
        check("search finds a card by Claude's title", !SessionFilter.apply([hookCard(name: planTitle)], query: "netflow").isEmpty)
    }

    private static func checkPlanRendering() {
        let blocks = ReplyMarkdown.blocks(planMarkdown)
        let headings = blocks.compactMap { block -> (Int, String)? in if case .heading(let level, let text) = block { (level, text) } else { nil } }
        check("the plan parses into headings, a numbered list and a quote",
              headings.map(\.0) == [1, 2, 2] && headings.first?.1.hasPrefix("Kế hoạch") == true
                  && blocks.contains { if case .list(true, let items) = $0 { items.count == 5 } else { false } }
                  && blocks.contains { if case .quote = $0 { true } else { false } })
        let shown = ReplyText.attributed(blocks).string
        check("the rendered plan shows no raw heading marks and keeps the text", !shown.contains("# ") && shown.contains("Context") && shown.contains("Keep the existing uid"), shown)
    }

    private static func checkPlanHeld(_ engine: Engine) async {
        guard let (store, request) = await planStore(engine) else { check("a held plan ask exists", false); return }
        let key = SessionKey(request)
        var events: [AttentionEvent] = []
        store.onAttention = { events.append($0) }
        let card = store.cards.first { $0.sessionKey == key }
        check("an ExitPlanMode ask is held as a plan, not a tool permission",
              card?.asksPlan == true && card?.heldPrompt?.isPermission == false && card?.ask?.route == .hook && card?.status == .permission(tool: "ExitPlanMode"))
        check("the held plan card has Claude's title and a readable model",
              card?.title(.host) == "grafana-entities · \(planTitle)" && card?.modelBadge == "Opus 5.5 · High", "\(String(describing: card?.title(.host))) \(String(describing: card?.modelBadge))")
        check("the held plan card status reads plan ready for review", card?.status.label == "plan ready for review")
        store.selection = card?.id
        check("a selected plan card gives the Allow and Deny hotkeys nothing to answer", store.hotkeyContext(shown: true).selected == .nothing)
        store.answer(key, .allowOnce)
        check("a plain Allow Once leaves the plan held", store.held[key] != nil)

        let again = hook(.permissionRequest(planTool(), suggestions: []), session: "plan-b", host: nil, pane: nil, iterm: "w0t0p0:PLAN2", cwd: planCwd)
        let approved = ReplyCapture()
        store.apply(again)
        Task { @MainActor in approved.reply = await store.reply(to: again) }
        let held = await waitFor { store.held[SessionKey(again)] != nil }
        check("a plan ask is raised as a permission attention event", held && events.contains(.raised(.permission, SessionKey(again))), "\(events)")
        store.answer(SessionKey(again), plan: .reject(feedback: "   "))
        check("blank feedback leaves the plan held", store.held[SessionKey(again)] != nil && approved.reply == nil)
        store.answer(SessionKey(again), plan: .approve(.manual))
        _ = await waitFor { approved.reply != nil }
        let modes = decision(approved.reply)?["updatedPermissions"] as? [NSDictionary]
        check("Manually Approve releases the held hook with the default-mode decision",
              decision(approved.reply)?["behavior"] as? String == "allow" && modes?.first?["mode"] as? String == "default", String(describing: approved.reply))
        check("approving moves the card to working", store.live.records[SessionKey(again)]?.phase == .working)

        let third = hook(.permissionRequest(planTool(), suggestions: []), session: "plan-c", host: nil, pane: nil, iterm: "w0t0p0:PLAN3", cwd: planCwd)
        let rejected = ReplyCapture()
        store.apply(third)
        Task { @MainActor in rejected.reply = await store.reply(to: third) }
        _ = await waitFor { store.held[SessionKey(third)] != nil }
        store.answer(SessionKey(third), plan: .reject(feedback: "Do the export first."))
        _ = await waitFor { rejected.reply != nil }
        check("feedback releases the held hook with a deny carrying the message", decision(rejected.reply) == ["behavior": "deny", "message": "Do the export first."])
        check("feedback moves the card to thinking while Claude revises the plan", store.live.records[SessionKey(third)]?.phase == .thinking)
        finishTool(store, key)
    }

    private static func checkPlanPane(_ engine: Engine) async {
        let store = await loadedStore(engine)
        let request = hook(.permissionRequest(planTool(), suggestions: []), session: "remote-plan", pane: "%3")
        let returned = ReplyCapture()
        store.apply(request)
        Task { @MainActor in returned.reply = await store.reply(to: request) }
        _ = await waitFor { returned.reply != nil }
        let key = SessionKey(request)
        let empty = if case .empty? = returned.reply { true } else { false }
        check("a Remote Machine plan returns its hook at once with no decision and stays on the card as a pane ask",
              empty && store.held[key]?.route == .pane && store.cards.first { $0.sessionKey == key }?.asksPlan == true)
        store.answer(key, plan: .approve(.auto))
        store.answer(key, .allowOnce)
        try? await Task.sleep(for: .milliseconds(300))
        check("no choice sends a key to a Remote Machine plan dialog", store.held[key] != nil && store.held[key]?.sending == nil && store.banner == nil)
        finishTool(store, key)
    }

    private static func checkPlanCard(_ engine: Engine) async {
        guard let (store, request) = await planStore(engine) else { check("a plan card exists to lay out", false); return }
        defer { finishTool(store, SessionKey(request)) }
        store.presentAttention(SessionKey(request), done: false)
        let frames = FrameLog()
        let (window, _) = await hostPanel(store, frames: frames)
        defer { window.orderOut(nil) }
        try? await Task.sleep(for: .milliseconds(300))
        let rects = PlanMode.allCases.compactMap { frames.frames["plan:\($0.permissionMode)"] }
        check("the plan card shows its three choices as equal buttons in one row",
              rects.count == 3 && zip(rects, rects.dropFirst()).allSatisfy { $0.maxX < $1.minX && abs($0.midY - $1.midY) < 1 && abs($0.width - $1.width) < 1 }, "\(rects)")
        if let box = frames.frames["plan-box"], let field = frames.frames["plan-field"], let first = rects.first {
            check("the plan box is capped, and the field and buttons sit below it",
                  box.height <= PlanPromptView.planCap + 60 && box.maxY <= field.minY && field.maxY <= first.minY, "box \(box) field \(field) buttons \(rects)")
        } else { check("the plan box, field and buttons are drawn", false, "\(frames.frames.keys.sorted())") }
        check("the send arrow sits inside the feedback field", frames.frames["plan-send"].map { $0.maxX <= (frames.frames["plan-field"]?.maxX ?? 0) } == true)
        check("no Deny, Allow Once or Always Allow button is drawn on a plan", PermissionAnswer.allCases.allSatisfy { frames.frames["answer:\($0.rawValue)"] == nil })
    }
}
