import AppKit
import Foundation

extension SelfTest {
    struct RichFixture {
        let store: SessionStore
        let done: SessionCard.ID
        let working: SessionCard.ID
        let held: SessionCard.ID
        let heldKey: SessionKey
    }

    private static let richDev = "dev@192.0.2.11"

    private static let richReply = """
    The pipeline now passes every stage, so the release is waiting only on approvals: the target branch `main` requires 2 reviews, including one owner.

    This was attempt 3 of run 98765: https://example.com/ci/runs/98765. The `publish_package` job was skipped because it only runs after a merge.

    | Stage | Last attempt | This run |
    |---|---|---|
    | `unit_tests` | failed on a timeout | ✅ 4 minutes |
    | `build_image` | failed on a missing secret | ✅ **6 minutes** (fix from change 41) |
    | `lint` | skipped | ✅ |
    | docs, api, worker | ✅ | ✅ |

    Next steps:

    - ask the owner for a review
    - rerun `publish_package` after the merge
    - confirm the release notes list change 41
    - close the follow-up ticket once the tag exists

    Nothing else is blocking, and no stage needs another retry before the merge.
    """

    static func richStore(_ engine: Engine, reply: String? = nil) async -> RichFixture {
        let store = await loadedStore(engine)
        func ago(_ seconds: Double) -> Date { Date().addingTimeInterval(-seconds) }
        store.apply(hook(.userPromptSubmit(prompt: "Please check why the nightly pipeline for the demo service keeps failing\nand tell me what is blocking the release, including which approvals are still missing."), session: "d1", pane: "%3", at: ago(900)))
        store.apply(hook(.stop(lastAssistantMessage: reply ?? richReply), session: "d1", pane: "%3", at: ago(200)))
        store.applyStatusline(StatuslinePost(host: vm, usage: nil, meta: SessionMeta(sessionId: "d1", model: "Opus 5.5", effort: "xhigh")))
        store.apply(hook(.userPromptSubmit(prompt: "Add a retry to the sync job and update its tests."), session: "w1", host: nil, pane: nil, iterm: "w0t1p0:0F0F0F0F-1111-2222-3333-444444444444", cwd: "/Users/user/code/site", at: ago(40)))
        store.applyStatusline(StatuslinePost(host: SessionKey.local, usage: nil, meta: SessionMeta(sessionId: "w1", model: "Opus 5.5", effort: nil)))
        let request = hook(.permissionRequest(tool("Bash", input: .object(["command": .string("rm -rf build && swift build -c release")])), suggestions: []), session: "h1", host: richDev, pane: "%1", at: ago(20))
        store.apply(request)
        Task { _ = await store.reply(to: request) }
        _ = await waitFor { !store.held.isEmpty }
        store.resetForOpen()
        let done = vm + "|%3"
        store.selection = done
        return RichFixture(store: store, done: done, working: "hook|\(SessionKey.local)|w1", held: richDev + "|%1", heldKey: SessionKey(request))
    }

    private static let richLog = NSTemporaryDirectory() + "vj-selftest-rich-\(getpid()).log"
    private static func richAttaches() -> Int { ((try? String(contentsOfFile: richLog, encoding: .utf8)) ?? "").components(separatedBy: "--attach").count - 1 }

    static func checkRichCards(_ engine: Engine) async {
        try? FileManager.default.removeItem(atPath: richLog)
        setenv("FAKE_ENGINE_LOG", richLog, 1)
        defer { unsetenv("FAKE_ENGINE_LOG"); try? FileManager.default.removeItem(atPath: richLog) }

        let fixture = await richStore(engine)
        let store = fixture.store
        defer { store.answer(fixture.heldKey, .deny) }
        func card(_ id: SessionCard.ID) -> SessionCard? { store.filtered.first { $0.id == id } }

        check("a card titles itself by project and name when they differ", card(fixture.done)?.title == "infra · infra-2", "\(String(describing: card(fixture.done)?.title))")
        check("a card titles itself by its name alone when the project is the name", card(fixture.working)?.title == "site", "\(String(describing: card(fixture.working)?.title))")
        check("the model badge joins model and effort", card(fixture.done)?.modelBadge == "Opus 5.5 · XHigh", "\(String(describing: card(fixture.done)?.modelBadge))")
        check("the model badge shows the model alone when there is no effort", card(fixture.working)?.modelBadge == "Opus 5.5")
        check("a card with neither model nor effort has no model badge", store.filtered.first { $0.model == nil && $0.effortLabel == nil }?.modelBadge == nil)
        check("target badges name where a jump goes", card(fixture.done)?.targetBadge == "tmux" && card(fixture.working)?.targetBadge == "iTerm2", "\(String(describing: card(fixture.done)?.targetBadge))")
        let agent = try? JSONDecoder().decode(LocalAgent.self, from: Data(#"{"sessionId":"bg","kind":"background","id":"0badf00d","name":"n"}"#.utf8))
        func bare(_ id: String, agent: LocalAgent?) -> SessionCard {
            let live = LiveSession(key: SessionKey(host: SessionKey.local, sessionId: id), place: nil, pid: nil, cwd: "/w", transcriptPath: "/t", phase: .working, lastEventAt: Date())
            return SessionCard(row: .hookOnly(live), hostLabels: [:], agents: agent.map { [id: $0] } ?? [:])
        }
        check("a background target reads Background and no target has no badge", bare("bg", agent: agent).targetBadge == "Background" && bare("x", agent: nil).targetBadge == nil)
        check("the prompt line is one line of the last prompt", card(fixture.done)?.promptLine?.hasPrefix("Please check why the nightly pipeline for the demo service keeps failing and tell me") == true)

        let frames = FrameLog()
        let (window, size) = await hostPanel(store, frames: frames)
        defer { window.orderOut(nil) }
        try? await Task.sleep(for: .milliseconds(400))
        let box = frames.frames["reply-box"]
        check("the selected done card shows a reply box taller than its header", (box?.height ?? 0) > 100, "\(String(describing: box))")
        check("the reply box is capped near 300 points plus its header", (box?.height ?? .infinity) <= ReplyBox.maxHeight + 60, "\(String(describing: box))")
        check("the reply box spans most of the 560-point panel", (box?.width ?? 0) > 440, "\(String(describing: box))")
        check("the done card shows its model badge, target badge and archive button",
              ["badge-model", "badge-target", "archive"].allSatisfy { (frames.frames["\($0):\(fixture.done)"]?.height ?? 0) > 0 }, "\(frames.frames.keys.sorted())")
        check("a working card shows its model badge and an archive button", frames.frames["badge-model:\(fixture.working)"] != nil && frames.frames["archive:\(fixture.working)"] != nil)
        check("a card holding a prompt has no archive button", frames.frames["archive:\(fixture.held)"] == nil && frames.frames["badge-target:\(fixture.held)"] != nil, "\(frames.frames.keys.sorted())")
        check("the footer shows no archived button while nothing is archived", frames.frames["archived"] == nil)

        if let box {
            press(window, at: NSPoint(x: box.midX, y: size.height - box.midY), clicks: 1)
            try? await Task.sleep(for: .milliseconds(50))
            press(window, at: NSPoint(x: box.midX, y: size.height - box.midY), clicks: 2)
            try? await Task.sleep(for: .milliseconds(900))
            check("a double click inside the reply box does not open the card", richAttaches() == 0 && store.pendingAction == nil, "\(richAttaches()) attaches")
        }
        if let title = frames.frames["title:\(fixture.done)"] {
            let point = NSPoint(x: title.minX + 12, y: size.height - title.midY)
            press(window, at: point, clicks: 1)
            try? await Task.sleep(for: .milliseconds(50))
            press(window, at: point, clicks: 2)
            check("a double click on the card header opens the card", await waitFor { richAttaches() == 1 }, "\(richAttaches()) attaches")
        } else {
            check("the card title reports a frame", false)
        }

        store.selection = fixture.working
        try? await Task.sleep(for: .milliseconds(400))
        check("a selected working card shows no reply box", frames.frames["reply-box"] == nil)
        store.selection = fixture.held
        try? await Task.sleep(for: .milliseconds(400))
        check("a selected card holding a prompt shows no reply box", frames.frames["reply-box"] == nil)
        store.selection = fixture.done
        try? await Task.sleep(for: .milliseconds(400))
        check("selecting the done card again brings the reply box back", frames.frames["reply-box"] != nil)

        if let archive = frames.frames["archive:\(fixture.done)"] {
            press(window, at: NSPoint(x: archive.midX, y: size.height - archive.midY))
            let gone = await waitFor { card(fixture.done) == nil && store.archivedCount == 1 }
            check("the archive button hides the card and counts it", gone, "count \(store.archivedCount), cards \(store.filtered.map(\.id))")
        } else {
            check("the archive button reports a frame", false)
        }
        try? await Task.sleep(for: .milliseconds(400))
        if let shown = frames.frames["archived"] {
            press(window, at: NSPoint(x: shown.midX, y: (window.contentView?.frame.height ?? size.height) - shown.midY))
            let back = await waitFor { card(fixture.done) != nil && store.archivedCount == 0 }
            check("the footer archived button brings the card back", back, "count \(store.archivedCount)")
        } else {
            check("the footer shows an archived button once a card is archived", false, "\(frames.frames.keys.sorted())")
        }

        let short = await richStore(engine, reply: "All set.")
        defer { short.store.answer(short.heldKey, .deny) }
        let shortFrames = FrameLog()
        let (shortWindow, _) = await hostPanel(short.store, frames: shortFrames)
        try? await Task.sleep(for: .milliseconds(400))
        check("a short reply leaves a small box without empty space", (0..<120).contains(shortFrames.frames["reply-box"]?.height ?? .infinity), "\(String(describing: shortFrames.frames["reply-box"]))")
        shortWindow.orderOut(nil)
    }
}
