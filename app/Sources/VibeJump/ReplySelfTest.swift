import AppKit
import Foundation

extension SelfTest {
    static func checkReplies(_ engine: Engine) async {
        checkReplyFormatter()
        await checkReplyCards(engine)
        await checkReplyServer()
        await checkReplyRender(engine)
        await checkReplyMarkdown()
        check("a done phase labels itself \"done\" and never carries the reply", SessionPhase.done(lastMessage: "x").label == "done")
    }

    private static func checkReplyFormatter() {
        func text(_ raw: String?) -> String? { ReplySummary.text(raw) }
        check("a plain reply is unchanged", text("All set, nothing else to do.") == "All set, nothing else to do.")
        check("bold and code marks are removed", text("**Done.** Fixed `foo`.") == "Done. Fixed foo.")
        check("underscore bold is removed", text("__Done__ now") == "Done now")
        check("heading, list items and paragraphs join into one line with middle dots",
              text("## Result\n\n- first\n* second\n+ third\n> quoted\n1. numbered\n\nSecond paragraph.") == "Result · first · second · third · quoted · numbered · Second paragraph.")
        check("a hash without a space and a dash inside text stay", text("#tag well-known - fine") == "#tag well-known - fine")
        check("a line ending in punctuation joins the next with a space", text("One.\nTwo") == "One. Two")
        check("blank lines never double the separator", text("a\n\n\nb") == "a · b")
        check("nil, empty and whitespace-only replies give nil", text(nil) == nil && text("") == nil && text(" \n\t ") == nil)
        check("fence lines are dropped and the prose around them stays", text("Run this:\n```sh\nswift build\n```\nThen test.") == "Run this: Then test.")
        check("a code-only reply is still shown", text("```swift\nlet x = 1\nprint(x)\n```") == "let x = 1 · print(x)")
        check("a table among prose is dropped", text("Result:\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\nAll good.") == "Result: All good.")
        check("a table-only reply shows its rows without separators", text("| a | b |\n|:--|--:|\n| 1 | 2 |") == "a, b · 1, 2")
        check("a pipe inside prose stays", text("Use a | b here.") == "Use a | b here.")
        let long = text(String(repeating: "word ", count: 400))
        check("a 2,000-character reply is capped at 601 characters and ends with an ellipsis", (long?.count ?? 0) <= 601 && long?.hasSuffix("…") == true && long?.hasSuffix(" …") == false, "\(long?.count ?? -1)")
        check("a long reply with no space is cut at the cap", text(String(repeating: "x", count: 2_000))?.count == 601)
    }

    private static func checkReplyCards(_ engine: Engine) async {
        let store = await loadedStore(engine)
        func reply(_ id: String) -> String? { store.cards.first { $0.id == id }?.reply }
        let local = "hook|\(SessionKey.local)|loc"
        store.apply(hook(.stop(lastAssistantMessage: "**Done.** Fixed `foo`."), session: "loc", host: nil, pane: nil, iterm: "w0t0p0:R", cwd: "/work/site"))
        check("a local Stop with a message gives the card its reply", reply(local) == "Done. Fixed foo.", "\(String(describing: reply(local)))")
        store.apply(hook(.userPromptSubmit(prompt: "next"), session: "loc", host: nil, pane: nil, iterm: "w0t0p0:R", cwd: "/work/site"))
        check("a following prompt clears the reply", reply(local) == nil)
        store.apply(hook(.stop(lastAssistantMessage: nil), session: "loc", host: nil, pane: nil, iterm: "w0t0p0:R", cwd: "/work/site"))
        check("a Stop without a message gives no reply", reply(local) == nil)
        store.apply(hook(.stop(lastAssistantMessage: "Remote work finished."), pane: "%3"))
        check("a remote polled pane card gets the reply", reply(remoteHost + "|%3") == "Remote work finished.", "\(String(describing: reply(remoteHost + "|%3")))")
        check("a polled card with no hook record has no reply", reply(remoteHost + "|%0") == nil)
    }

    private static func checkReplyServer() async {
        let dir = tempDir(), home = tempDir()
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: home) }
        let store = SessionStore(engine: Engine(path: "/nonexistent/engine"))
        guard let (server, config) = await startServer(dir: dir, log: HookEventLog(), handler: { request in
            await MainActor.run { store.apply(request) }
            return .empty
        }) else { check("reply hook server starts", false); return }
        defer { server.stop() }
        try? HookInstaller.writeCurlConfig(config, in: home.appendingPathComponent("Library/Application Support/VibeJump"))
        let object: [String: Any] = ["session_id": "srv", "cwd": "/work", "transcript_path": "/t", "hook_event_name": "Stop",
                                     "last_assistant_message": "## Shipped\n\n- the **fix**"]
        let call = HookCall(command: HookInstaller.command, home: home, body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
        let arrived = await waitFor(seconds: 5) { store.cards.first?.reply != nil }
        check("a Stop posted through the real hook server gives the card its reply", arrived && store.cards.first?.reply == "Shipped · the fix", "\(String(describing: store.cards.first?.reply))")
        _ = await waitFor { call.finished }
    }

    private static func checkReplyRender(_ engine: Engine) async {
        let store = await loadedStore(engine)
        store.apply(hook(.stop(lastAssistantMessage: "Finished the migration."), pane: "%3"))
        store.apply(hook(.userPromptSubmit(prompt: "p"), session: "busy", pane: "%0"))
        store.resetForOpen()
        let frames = FrameLog()
        let (window, _) = await hostPanel(store, frames: frames)
        try? await Task.sleep(for: .milliseconds(300))
        check("a done card with a reply shows a reply line", (frames.frames["reply"]?.height ?? 0) > 0, "\(String(describing: frames.frames["reply"]))")
        window.orderOut(nil)

        let busy = await loadedStore(engine)
        busy.apply(hook(.userPromptSubmit(prompt: "p"), session: "busy", pane: "%0"))
        busy.resetForOpen()
        let none = FrameLog()
        let (second, _) = await hostPanel(busy, frames: none)
        try? await Task.sleep(for: .milliseconds(300))
        check("a working card shows no reply line", none.frames["reply"] == nil)
        second.orderOut(nil)
    }
}
