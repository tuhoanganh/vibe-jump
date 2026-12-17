import AppKit
import Foundation
import SwiftUI

extension SelfTest {
    struct RichFixture {
        let store: SessionStore
        let done: SessionCard.ID
        let working: SessionCard.ID
        let top: SessionCard.ID
        let held: SessionCard.ID
        let heldKey: SessionKey
    }

    private static let richDev = "dev@192.0.2.11"

    static let richReply = """
    The pipeline now passes every stage, so the release is waiting only on approvals: the target branch `main` requires 2 reviews, including one owner.

    This was attempt 3 of run 98765: https://example.com/ci/runs/98765. The `publish_package` job was skipped because it only runs after a merge.

    | Stage | Result of the last attempt | `max_retries` | Duration of this run |
    |---|---|---|---|
    | `unit_tests` | failed on a timeout | 2 | ✅ 4 minutes |
    | `build_image` | failed on a missing secret | 1 | ✅ **6 minutes** (fix from change 41) |
    | `lint` | skipped | 0 | ✅ |
    | docs, api, worker | ✅ | 0 | ✅ |

    Next steps:

    - ask the owner for a review
    - rerun `publish_package` after the merge
    - confirm the release notes list change 41
    - close the follow-up ticket once the tag exists
    - post the release link in the team channel

    The last attempt failed with this log:

    ```
    error: secret REGISTRY_TOKEN is not set for job build_image
    hint: add it to the project secrets and rerun the job
    ```

    Nothing else is blocking, and no stage needs another retry before the merge.

    The release notes draft sits in the merge request description, ready for the owner to read before approving.
    """

    static func richStore(_ engine: Engine, reply: String? = nil, expanded: Bool = true) async -> RichFixture {
        let store = await loadedStore(engine)
        func ago(_ seconds: Double) -> Date { Date().addingTimeInterval(-seconds) }
        store.apply(hook(.userPromptSubmit(prompt: "Please check why the nightly pipeline for the demo service keeps failing\nand tell me what is blocking the release, including which approvals are still missing."), session: "d1", pane: "%3", at: ago(900)))
        store.apply(hook(.stop(lastAssistantMessage: reply ?? richReply), session: "d1", pane: "%3", at: ago(200)))
        store.applyStatusline(StatuslinePost(host: remoteHost, usage: nil, meta: SessionMeta(sessionId: "d1", model: "Opus 5.5", effort: "xhigh")))
        store.apply(hook(.userPromptSubmit(prompt: "Add a retry to the sync job and update its tests."), session: "w1", host: nil, pane: nil, iterm: "w0t1p0:0F0F0F0F-1111-2222-3333-444444444444", cwd: "/Users/user/code/site", at: ago(40)))
        store.applyStatusline(StatuslinePost(host: SessionKey.local, usage: nil, meta: SessionMeta(sessionId: "w1", model: "Opus 5.5", effort: nil)))
        let request = hook(.permissionRequest(tool("Bash", input: .object(["command": .string("rm -rf build && swift build -c release")])), suggestions: []), session: "h1", host: richDev, pane: "%1", at: ago(20))
        store.apply(request)
        Task { _ = await store.reply(to: request) }
        _ = await waitFor { !store.held.isEmpty }
        store.resetForOpen()
        let done = remoteHost + "|%3"
        let top = remoteHost + "|%0"
        store.selection = top
        if expanded { store.toggleExpanded(done) }
        return RichFixture(store: store, done: done, working: "hook|\(SessionKey.local)|w1", top: top, held: richDev + "|%1", heldKey: SessionKey(request))
    }

    private static let richLog = NSTemporaryDirectory() + "vj-selftest-rich-\(getpid()).log"
    private static func richAttaches() -> Int { ((try? String(contentsOfFile: richLog, encoding: .utf8)) ?? "").components(separatedBy: "--attach").count - 1 }

    static func checkRichCards(_ engine: Engine) async {
        try? FileManager.default.removeItem(atPath: richLog)
        setenv("FAKE_ENGINE_LOG", richLog, 1)
        defer { unsetenv("FAKE_ENGINE_LOG"); try? FileManager.default.removeItem(atPath: richLog) }

        let fixture = await richStore(engine)
        let store = fixture.store
        defer { finishTool(store, fixture.heldKey) }
        func card(_ id: SessionCard.ID) -> SessionCard? { store.filtered.first { $0.id == id } }

        check("a card titles itself by project and session id prefix when Claude gave no title", card(fixture.done)?.title(.host) == "infra · d1", "\(String(describing: card(fixture.done)?.title(.host)))")
        check("a hook-only card titles itself the same way", card(fixture.working)?.title(.host) == "site · w1", "\(String(describing: card(fixture.working)?.title(.host)))")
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
        check("an expanded done card shows a reply box taller than its header while another card is selected", store.selection == fixture.top && (box?.height ?? 0) > 100, "\(String(describing: box)) selection \(String(describing: store.selection))")
        let alone = NSHostingView(rootView: ReplyBox(prompt: card(fixture.done)?.promptLine, status: "Done", text: richReply).frame(width: box?.width ?? 0)).fittingSize
        check("an expanded reply shows in full inside the list, as tall as the box laid out alone", box.map { abs($0.height - alone.height) <= 1 } == true,
              "in the list \(String(describing: box?.height)), alone \(alone.height)")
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

        for (name, id) in [("working", fixture.working), ("held", fixture.held), ("done", fixture.done)] {
            store.selection = id
            try? await Task.sleep(for: .milliseconds(300))
            check("selecting the \(name) card leaves the done card's reply box as it was", frames.frames["reply-box"] != nil && store.expanded == [fixture.done], "\(frames.frames.keys.sorted()) \(store.expanded)")
        }
        store.selection = fixture.top
        try? await Task.sleep(for: .milliseconds(400))
        check("a working card and a card holding a prompt have no expand button", frames.frames["expand:\(fixture.working)"] == nil && frames.frames["expand:\(fixture.held)"] == nil, "\(frames.frames.keys.sorted())")
        if let expand = frames.frames["expand:\(fixture.done)"] {
            let point = NSPoint(x: expand.midX, y: size.height - expand.midY)
            press(window, at: point, clicks: 2)
            try? await Task.sleep(for: .milliseconds(900))
            check("the expand button collapses the reply without selecting or opening the card", store.expanded.isEmpty && store.selection == fixture.top && richAttaches() == 1 && store.pendingAction == nil,
                  "expanded \(store.expanded) selection \(String(describing: store.selection)) attaches \(richAttaches())")
            try? await Task.sleep(for: .milliseconds(300))
            check("a collapsed card shows no reply box and its icon is still there", frames.frames["reply-box"] == nil && frames.frames["expand:\(fixture.done)"] != nil, "\(frames.frames.keys.sorted())")
            if let again = frames.frames["expand:\(fixture.done)"] { press(window, at: NSPoint(x: again.midX, y: (window.contentView?.bounds.height ?? size.height) - again.midY)) }
            try? await Task.sleep(for: .milliseconds(400))
            check("the expand button brings the reply box back", store.expanded == [fixture.done] && frames.frames["reply-box"] != nil && store.selection == fixture.top, "\(store.expanded)")
        } else {
            check("the expand button reports a frame", false, "\(frames.frames.keys.sorted())")
        }
        check("the expand icon is a wide rectangle that turns into a compress symbol", ExpandIcon.symbol(expanded: false) == "rectangle.ratio.16.to.9" && ExpandIcon.symbol(expanded: true) == "rectangle.compress.vertical"
              && [false, true].allSatisfy { NSImage(systemSymbolName: ExpandIcon.symbol(expanded: $0), accessibilityDescription: nil) != nil })
        check("the expand button help names its action", ExpandIcon.help(expanded: false) == "Show reply" && ExpandIcon.help(expanded: true) == "Hide reply")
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

        store.selection = fixture.top
        try? await Task.sleep(for: .milliseconds(500))
        let liveBox = frames.frames["reply-box"]
        let viewport = frames.frames["viewport"]
        let scrolling = findViews(NSScrollView.self, in: window.contentView).filter { ($0.documentView?.frame.height ?? 0) > $0.contentView.bounds.height + 1 }
        let list = scrolling.first, bar = list?.verticalScroller
        check("the overflowing list is the only vertical scroller and shows a legacy bar while the system prefers overlay scrollers",
              NSScroller.preferredScrollerStyle == .overlay && viewport?.height == PanelView.listCap && scrolling.count == 1
              && list?.scrollerStyle == .legacy && bar.map { !$0.isHidden && $0.frame.width > 8 && $0.frame.height > 40 } == true,
              "preferred \(NSScroller.preferredScrollerStyle == .overlay ? "overlay" : "legacy"), viewport \(String(describing: viewport)), \(scrolling.count) overflowing scroll views, "
              + "list \(list.map { $0.scrollerStyle == .legacy ? "legacy" : "overlay" } ?? "none"), bar \(String(describing: bar?.frame)) hidden \(String(describing: bar?.isHidden))")
        if let box = liveBox, let viewport, let list {
            let left = box.minX - viewport.minX, right = viewport.minX + list.contentView.frame.width - box.maxX
            check("an expanded reply box has the same space on its left and right inside the list", abs(left - right) <= 1 && left > 0, "left \(left), right \(right)")
        } else {
            check("the reply box, viewport and list report frames for the side space check", false)
        }
        if let box = liveBox, let title = frames.frames["title:\(fixture.done)"] {
            func sample(_ x: CGFloat, _ y: CGFloat) -> NSColor? {
                guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
                view.cacheDisplay(in: view.bounds, to: rep)
                let scale = CGFloat(rep.pixelsWide) / view.bounds.width
                return rep.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB)
            }
            func differ(_ a: NSColor?, _ b: NSColor?) -> Bool {
                guard let a, let b else { return true }
                return abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent) + abs(a.blueComponent - b.blueComponent) > 0.03
            }
            store.selection = fixture.top
            try? await Task.sleep(for: .milliseconds(300))
            let boxBefore = sample(box.minX + 5, box.midY), headBefore = sample(8, title.midY)
            store.selection = fixture.done
            try? await Task.sleep(for: .milliseconds(300))
            let boxAfter = sample(box.minX + 5, box.midY), headAfter = sample(8, title.midY)
            check("selecting the card tints its header", differ(headBefore, headAfter), "\(String(describing: headBefore)) \(String(describing: headAfter))")
            check("selecting the card does not tint the reply box", !differ(boxBefore, boxAfter), "\(String(describing: boxBefore)) \(String(describing: boxAfter))")
            store.selection = fixture.top
        } else {
            check("the title and reply box report frames for the tint check", false)
        }
        if let list, let viewport, let document = list.documentView {
            func scroll(to y: CGFloat) async {
                list.contentView.scroll(to: NSPoint(x: 0, y: y))
                list.reflectScrolledClipView(list.contentView)
                try? await Task.sleep(for: .milliseconds(300))
            }
            func title() -> CGRect? { frames.frames["title:\(fixture.done)"] }
            if !store.expanded.contains(fixture.done) { store.toggleExpanded(fixture.done) }
            store.selection = fixture.top
            try? await Task.sleep(for: .milliseconds(300))
            await scroll(to: 0)
            let shown = title()
            store.selection = fixture.done
            try? await Task.sleep(for: .milliseconds(400))
            check("selecting a card whose header shows leaves the list still while its reply runs past the bottom",
                  shown.map(viewport.contains) == true && (frames.frames["reply-box"].map { $0.maxY > viewport.maxY } ?? false) && title() == shown && list.contentView.bounds.minY == 0,
                  "title \(String(describing: shown)) then \(String(describing: title())), offset \(list.contentView.bounds.minY), viewport \(viewport)")
            store.selection = fixture.top
            try? await Task.sleep(for: .milliseconds(300))
            await scroll(to: document.frame.height - list.contentView.bounds.height)
            let hidden = title()
            store.selection = fixture.done
            try? await Task.sleep(for: .milliseconds(400))
            let card = frames.frames["reply-box"].flatMap { reply in title().map { reply.maxY - $0.minY } } ?? 0
            check("selecting an expanded card taller than the list from below brings its header into view",
                  card > viewport.height + 40 && hidden.map(viewport.contains) == false && title().map(viewport.contains) == true,
                  "card \(Int(card)) tall, title \(String(describing: hidden)) then \(String(describing: title())), viewport \(viewport)")
            store.selection = fixture.top
            await scroll(to: 0)
        } else {
            check("the list scroll view and viewport are found for the selection checks", false)
        }
        let collapsed = await richStore(engine, expanded: false)
        defer { finishTool(collapsed.store, collapsed.heldKey) }
        let collapsedFrames = FrameLog()
        let (collapsedWindow, collapsedSize) = await hostPanel(collapsed.store, frames: collapsedFrames)
        defer { collapsedWindow.orderOut(nil) }
        try? await Task.sleep(for: .milliseconds(400))
        check("a collapsed done card shows an expand icon and no reply box", collapsedFrames.frames["expand:\(collapsed.done)"] != nil && collapsedFrames.frames["reply-box"] == nil, "\(collapsedFrames.frames.keys.sorted())")
        if let title = collapsedFrames.frames["title:\(collapsed.done)"] {
            press(collapsedWindow, at: NSPoint(x: title.minX + 12, y: collapsedSize.height - title.midY))
            try? await Task.sleep(for: .milliseconds(400))
            check("clicking a card selects it and does not expand it", collapsed.store.selection == collapsed.done && collapsed.store.expanded.isEmpty && collapsedFrames.frames["reply-box"] == nil,
                  "selection \(String(describing: collapsed.store.selection)) expanded \(collapsed.store.expanded)")
        } else {
            check("the collapsed card title reports a frame", false)
        }
        if let expand = collapsedFrames.frames["expand:\(collapsed.done)"] {
            press(collapsedWindow, at: NSPoint(x: expand.midX, y: collapsedSize.height - expand.midY))
            try? await Task.sleep(for: .milliseconds(400))
            check("the expand icon opens the reply box", collapsed.store.expanded == [collapsed.done] && collapsedFrames.frames["reply-box"] != nil)
        }

        let short = await richStore(engine, reply: "All set.")
        defer { finishTool(short.store, short.heldKey) }
        let shortFrames = FrameLog()
        let (shortWindow, _) = await hostPanel(short.store, frames: shortFrames)
        try? await Task.sleep(for: .milliseconds(400))
        check("a short reply leaves a small box without empty space", (0..<120).contains(shortFrames.frames["reply-box"]?.height ?? .infinity), "\(String(describing: shortFrames.frames["reply-box"]))")
        let fits = findViews(NSScrollView.self, in: shortWindow.contentView)
        check("a list that fits shows no scroller", (shortFrames.frames["viewport"]?.height ?? .infinity) < PanelView.listCap && fits.count == 1 && fits[0].verticalScroller?.isHidden != false,
              "viewport \(String(describing: shortFrames.frames["viewport"])), \(fits.count) scroll views, hidden \(String(describing: fits.first?.verticalScroller?.isHidden))")
        shortWindow.orderOut(nil)
    }
}
