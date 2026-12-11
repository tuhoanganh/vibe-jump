import Combine
import Foundation

private final class AskTransport: TopicTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [TopicOp] = []

    func send(_ op: TopicOp, completion: @escaping @Sendable (TelegramResult) -> Void) {
        lock.withLock { recorded.append(op) }
    }

    func take() -> [TopicOp] { lock.withLock { defer { recorded = [] }; return recorded } }

    func asks() -> [AskOp] { take().compactMap { if case .ask(let op) = $0 { op } else { nil } } }
}

@MainActor private final class Switch {
    var on = true
}

/// One store and bridge wired the way TelegramRuntime wires them, with a topic already settled in thread 55.
@MainActor private final class AskRig {
    let store = SessionStore(engine: Engine(path: "/nonexistent"))
    let recorder = AskTransport()
    let log = TopicLogRecorder()
    let dir: URL
    let bridge: TelegramBridge
    let sid = "a5f2544e-fb61-4cc9-811d-6f6f217ab16b"
    var key: SessionKey { SessionKey(host: SessionKey.local, sessionId: sid) }
    private var sink: AnyCancellable?

    init(dir: URL, wired: Bool = true) {
        self.dir = dir
        let log = self.log
        bridge = TelegramBridge(store: store, supportDir: dir, isEnabled: { true }, transport: recorder,
                                log: { log.append($0) })
        bridge.start()
        if wired {
            sink = store.changeFeed.sink { [bridge] change in MainActor.assumeIsolated { bridge.handle(change) } }
        }
        apply(.sessionStart(source: "startup"))
        if !wired { bridge.handle(.live) }
        for reply in [TelegramReply(threadId: 55), TelegramReply(messageId: 98), TelegramReply(messageId: 99), TelegramReply()] {
            for op in recorder.take() { bridge.finish(op, .ok(reply)) }
        }
    }

    func apply(_ kind: HookEventKind) {
        store.apply(SelfTest.hook(kind, session: sid, host: nil, pane: nil, iterm: "w0t0p0:X"))
    }

    /// Holds a permission the way the hook server does, and returns the held hook's printed reply.
    func ask(_ tool: ToolCall, suggestions: [JSONValue] = []) async -> Task<HookReply, Never> {
        let request = SelfTest.hook(.permissionRequest(tool, suggestions: suggestions), session: sid, host: nil, pane: nil,
                                    iterm: "w0t0p0:X")
        let before = store.held[key]?.id
        store.apply(request)
        let reply = Task { await store.reply(to: request) }
        _ = await SelfTest.waitFor { self.store.held[self.key].map { $0.id != before } ?? false }
        return reply
    }

    /// Finishes the ask's sendMessage with `messageId` and returns its keyboard.
    func post(_ messageId: Int) -> [[TelegramButton]] {
        guard let op = recorder.asks().first(where: { if case .post = $0 { true } else { false } }),
              case .post(_, _, _, _, let keyboard) = op else { return [] }
        bridge.finish(.ask(op), .ok(TelegramReply(messageId: messageId)))
        return keyboard
    }

    var pendingFile: String {
        (try? String(contentsOf: dir.appendingPathComponent(PendingPersistence.fileName), encoding: .utf8)) ?? ""
    }
}

extension SelfTest {
    static func checkTelegramAsks() async {
        await checkAskGrantTable()
        checkAskText()
        checkAskPressSender()
        await checkAskRaces()
        await checkAskConfirm()
        await checkAskStaleAndTerminal()
        await checkAskRestart()
        await checkAskPermissionLine()
    }

    private static func permissionLines(_ ops: [TopicOp]) -> Int {
        ops.filter { if case .postMessage(_, _, let post) = $0 { post.parts == ["🔐 Waiting for permission"] } else { false } }.count
    }

    private static func checkAskPermissionLine() async {
        let dir = askDir("line")
        defer { try? FileManager.default.removeItem(at: dir) }
        let rig = AskRig(dir: dir)
        let notify = HookEventKind.notification(message: "Claude needs your permission", type: "permission_prompt")
        let held = await rig.ask(askBash)
        _ = rig.post(600)
        rig.apply(notify)
        check("line: a permission_prompt while the permission's own message waits posts no line",
              permissionLines(rig.recorder.take()) == 0)
        rig.store.answer(rig.key, .allowOnce, by: .telegram)
        _ = await held.value
        _ = rig.recorder.take()
        rig.apply(notify)
        check("line: a permission_prompt that arrives after the answer posts no line",
              permissionLines(rig.recorder.take()) == 0)

        let question = tool("AskUserQuestion", input: ask("Pick?"))
        let asked = await rig.ask(question)
        check("line: a held question has no ask message of its own", rig.recorder.asks().isEmpty)
        rig.apply(notify)
        check("line: a permission_prompt while a question is held still posts the line",
              permissionLines(rig.recorder.take()) == 1)
        rig.apply(.postToolUse(question, response: .object([:])))
        _ = await asked.value
    }

    private static let suggestionsJSON = #"[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"python3 *"}],"behavior":"allow","destination":"localSettings"}]"#

    private static func askSuggestions() -> [JSONValue] {
        if case .array(let items)? = try? JSONDecoder().decode(JSONValue.self, from: Data(suggestionsJSON.utf8)) { return items }
        return []
    }

    private static var askBash: ToolCall {
        tool("Bash", input: .object(["command": .string("python3 -c 'print(4201)'"), "description": .string("Print the number 4201")]))
    }

    private static func behavior(_ reply: HookReply) -> String? {
        guard case .json(let data) = reply, let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let output = root["hookSpecificOutput"] as? [String: Any], let decision = output["decision"] as? [String: Any]
        else { return nil }
        let mode = ((decision["updatedPermissions"] as? [[String: Any]])?.first?["mode"] as? String).map { " \($0)" } ?? ""
        return (decision["behavior"] as? String ?? "") + mode
    }

    private static func askFields(_ op: AskOp?) -> [String: Any] {
        guard let call = op?.calls(chatId: -100).first else { return [:] }
        return (try? JSONSerialization.jsonObject(with: call.body)) as? [String: Any] ?? [:]
    }

    private static func buttons(_ fields: [String: Any]) -> [String]? {
        ((fields["reply_markup"] as? [String: Any])?["inline_keyboard"] as? [[[String: Any]]])?.joined().compactMap { $0["text"] as? String }
    }

    private static func token(_ keyboard: [[TelegramButton]], _ label: String) -> (String, Int)? {
        for (index, button) in keyboard.joined().enumerated() where button.text == label {
            let parts = button.data.split(separator: ":")
            if parts.count == 3 { return (String(parts[1]), index) }
        }
        return nil
    }

    private static func askDir(_ name: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vj-selftest-ask-\(name)-\(UUID().uuidString.prefix(6))")
    }

    private static func checkAskGrantTable() async {
        let store = SessionStore(engine: Engine(path: "/nonexistent"))
        func labels(_ tool: ToolCall, suggestions: [JSONValue], pane: Bool) async -> [String] {
            let session = "grant-\(UUID().uuidString.prefix(6))"
            let request = hook(.permissionRequest(tool, suggestions: suggestions), session: session,
                               host: pane ? vm : nil, pane: pane ? "%3" : nil, iterm: pane ? nil : "w0t0p0:X")
            store.apply(request)
            if pane { _ = await store.reply(to: request) } else { Task { _ = await store.reply(to: request) } }
            _ = await waitFor { store.held[SessionKey(request)] != nil }
            guard let held = store.held[SessionKey(request)] else { return [] }
            var asks = TelegramAsks(leftovers: [])
            asks.hold(SessionKey(request), held)
            guard case .post(_, _, _, _, let keyboard)? = asks.posts(thread: { _ in 7 }).first else { return [] }
            store.apply(hook(.stop(lastAssistantMessage: "Done."), session: session, host: pane ? vm : nil,
                             pane: pane ? "%3" : nil, iterm: pane ? nil : "w0t0p0:X"))
            check("ask grants: every callback_data is ask:<token>:<index> under 64 bytes",
                  keyboard.joined().enumerated().allSatisfy { index, button in
                      button.data.utf8.count <= 64 && button.data.hasPrefix("ask:") && button.data.hasSuffix(":\(index)")
                  }, "\(keyboard)")
            return keyboard.joined().map(\.text)
        }
        let hookRule = await labels(askBash, suggestions: askSuggestions(), pane: false)
        let hookBare = await labels(askBash, suggestions: [], pane: false)
        let pane = await labels(askBash, suggestions: [], pane: true)
        check("ask grants: a held hook with a suggested rule offers the card's four answers",
              hookRule == ["Deny", "Allow Once", "Always Allow", "Bypass"], "\(hookRule)")
        check("ask grants: a held hook with no suggested rule leaves out Always Allow, as the card does",
              hookBare == ["Deny", "Allow Once", "Bypass"], "\(hookBare)")
        check("ask grants: a pane route offers Always Allow and labels the fourth answer Auto Mode",
              pane == ["Deny", "Allow Once", "Always Allow", "Auto Mode"], "\(pane)")
    }

    private static func visible(_ html: String) -> String {
        html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func checkAskText() {
        func text(_ tool: ToolCall) -> String { AskText.html(PermissionPrompt(PermissionAsk(tool: tool, suggestions: [])), tool: tool) }
        let bash = text(askBash)
        check("ask text: a Bash ask shows its title in bold and its command as code, escaped",
              bash == "<b>🔐 Print the number 4201</b>\n<pre>python3 -c 'print(4201)'</pre>", bash)
        let edit = text(tool("Edit", input: .object(["file_path": .string("/tmp/a.swift"), "old_string": .string("let a = 1"),
                                                      "new_string": .string("let a = 2 < 3")])))
        check("ask text: an Edit shows the file and a diff excerpt of the old and new text",
              edit == "<b>🔐 Edit</b>\n<pre>/tmp/a.swift</pre>\n<pre>- let a = 1\n+ let a = 2 &lt; 3</pre>", edit)
        let write = text(tool("Write", input: .object(["file_path": .string("/tmp/big.txt"),
                                                       "content": .string(String(repeating: "line of text\n", count: 400))])))
        check("ask text: a long Write is cut to 1000 visible characters and says so with an ellipsis",
              visible(write).count <= AskText.limit && visible(write).count > AskText.limit - 20 && write.hasSuffix("…</pre>")
                  && write.contains("+ line of text"), "\(visible(write).count)")
        check("ask text: a Read has no diff excerpt", AskText.excerpt(tool("Read", input: .object(["file_path": .string("/x")]))) == nil)
        check("ask text: each way an ask ends reads as the plan says",
              [AskEnd.answered(by: .mac, label: "Deny"), .answered(by: .telegram, label: "Allow Once"), .terminal, .replaced, .gone]
                  .map(AskText.outcome) == ["Answered on Mac: Deny", "Answered in Telegram: Allow Once", "Answered in the terminal",
                                            "No longer pending", "No longer pending"])
    }

    private static func checkAskPressSender() {
        let allowlist = TelegramAllowlist(parsing: "263847120")
        func press(from id: Int64) -> TelegramInbound {
            let update = TelegramUpdate(updateId: 1, message: nil, callbackQuery: TelegramCallbackQuery(
                id: "cbq", data: "ask:0123456789abcdef:1", from: TelegramUser(id: id),
                message: TelegramMessage(messageId: 9, messageThreadId: 55, text: nil, chat: TelegramChat(id: -100),
                                         from: nil, replyToMessage: nil)))
            return TelegramInboundParser.parse(update, chatId: -100, allowlist: allowlist, pins: [:], botUsername: "vj").inbound
        }
        check("ask press: a press from someone off the allowlist never reaches the bridge", press(from: 42) == .drop(.sender))
        check("ask press: the owner's press carries its token and button index",
              press(from: 263847120) == .press(token: "0123456789abcdef", index: 1, callbackId: "cbq"))
    }

    private static func checkAskRaces() async {
        let dir = askDir("race")
        defer { try? FileManager.default.removeItem(at: dir) }
        let rig = AskRig(dir: dir)

        let first = await rig.ask(askBash, suggestions: askSuggestions())
        let posts = rig.recorder.asks()
        let post = posts.first
        let fields = askFields(post)
        check("ask: a held permission posts one message into its topic at ask priority",
              posts.count == 1 && post?.threadId == 55 && post.map({ TopicOp.ask($0).queuePriority }) == .ask
                  && (fields["message_thread_id"] as? Int) == 55 && fields["parse_mode"] as? String == "HTML"
                  && (fields["text"] as? String)?.contains("Print the number 4201") == true,
              "\(posts) \(fields)")
        check("ask: the message carries the card's buttons, two to a row",
              buttons(fields) == ["Deny", "Allow Once", "Always Allow", "Bypass"]
                  && ((fields["reply_markup"] as? [String: Any])?["inline_keyboard"] as? [Any])?.count == 2, "\(fields)")
        guard case .post(_, _, _, _, let keyboard)? = post, let post else { check("ask: the post is an ask op", false); return }
        rig.bridge.finish(.ask(post), .ok(TelegramReply(messageId: 200)))
        check("ask: the posted message's ref is persisted without its text",
              rig.pendingFile.contains("\"messageId\":200") && !rig.pendingFile.contains("4201"), rig.pendingFile)

        guard let (allow, index) = token(keyboard, "Allow Once") else { check("ask: Allow Once has a token", false); return }
        let answered = rig.bridge.press(token: allow, index: index)
        let decision = behavior(await first.value)
        let close = rig.recorder.asks().first
        let closeFields = askFields(close)
        check("ask: Telegram first, the press answers through the panel's path and says which answer",
              answered == "Allow Once" && decision == "allow" && rig.store.held[rig.key] == nil,
              "\(answered) \(String(describing: decision))")
        check("ask: Telegram first, the message is edited to say so and its buttons are removed",
              (closeFields["text"] as? String)?.hasSuffix("Answered in Telegram: Allow Once") == true
                  && buttons(closeFields) == [] && (closeFields["message_id"] as? Int) == 200, "\(closeFields)")
        check("ask: a double press is answered already answered and answers nothing",
              rig.bridge.press(token: allow, index: index) == "already answered" && rig.recorder.asks().isEmpty)
        rig.store.answer(rig.key, .deny)
        check("ask: Telegram first, a later panel click changes nothing", rig.store.held[rig.key] == nil && rig.recorder.asks().isEmpty)
        if let close { rig.bridge.finish(.ask(close), .ok(TelegramReply(messageId: 200))) }
        check("ask: an edited message's ref is dropped", !rig.pendingFile.contains("\"messageId\":200"), rig.pendingFile)

        let second = await rig.ask(askBash, suggestions: askSuggestions())
        let secondKeyboard = rig.post(201)
        rig.store.answer(rig.key, .deny)
        let panelClose = askFields(rig.recorder.asks().first)
        let late = token(secondKeyboard, "Allow Once").map { rig.bridge.press(token: $0.0, index: $0.1) }
        check("ask: panel first, the message reads Answered on Mac with the label, and loses its buttons",
              (panelClose["text"] as? String)?.hasSuffix("Answered on Mac: Deny") == true && buttons(panelClose) == [],
              "\(panelClose)")
        let kept = behavior(await second.value)
        check("ask: panel first, a later Telegram press is expired and the hook keeps the panel's deny",
              late == "expired" && kept == "deny", "\(String(describing: late)) \(String(describing: kept))")
        check("ask: the log holds ids and counts, never the request text",
              rig.log.all.contains { $0.hasPrefix("tg ask post a5f2544e thread=55 message=200 buttons=4") }
                  && !rig.log.all.joined().contains("4201"), "\(rig.log.all)")
    }

    private static func checkAskConfirm() async {
        let dir = askDir("confirm")
        defer { try? FileManager.default.removeItem(at: dir) }
        let rig = AskRig(dir: dir)
        let reply = await rig.ask(askBash, suggestions: askSuggestions())
        let keyboard = rig.post(300)

        guard let (bypass, index) = token(keyboard, "Bypass") else { check("confirm: Bypass has a token", false); return }
        let first = rig.bridge.press(token: bypass, index: index)
        let confirm = rig.recorder.asks().first
        guard case .keyboard(_, 300, let confirmKeyboard)? = confirm else {
            check("confirm: Bypass swaps the keyboard for Confirm and Back", false, "\(String(describing: confirm))")
            return
        }
        check("confirm: Bypass without Confirm answers nothing and asks for a second tap",
              first == "Tap Confirm to Bypass" && rig.store.held[rig.key] != nil
                  && confirmKeyboard.joined().map(\.text) == ["Confirm Bypass", "Back"], "\(first) \(confirmKeyboard)")
        check("confirm: the keyboard edit leaves the text alone",
              confirm?.calls(chatId: -100).first?.method == "editMessageReplyMarkup")
        check("confirm: the spent Bypass button is already answered", rig.bridge.press(token: bypass, index: index) == "already answered")

        guard let (back, backIndex) = token(confirmKeyboard, "Back") else { check("confirm: Back has a token", false); return }
        _ = rig.bridge.press(token: back, index: backIndex)
        guard case .keyboard(_, 300, let again)? = rig.recorder.asks().first else { check("confirm: Back restores the answers", false); return }
        check("confirm: Back restores the four answers under a fresh token, and the hook still waits",
              again.joined().map(\.text) == ["Deny", "Allow Once", "Always Allow", "Bypass"] && rig.store.held[rig.key] != nil
                  && token(again, "Bypass")?.0 != bypass)
        check("confirm: Confirm from the replaced keyboard is already answered",
              token(confirmKeyboard, "Confirm Bypass").map { rig.bridge.press(token: $0.0, index: $0.1) } == "already answered"
                  && rig.store.held[rig.key] != nil)

        guard let (bypass2, index2) = token(again, "Bypass") else { check("confirm: the fresh keyboard has Bypass", false); return }
        _ = rig.bridge.press(token: bypass2, index: index2)
        guard case .keyboard(_, _, let confirm2)? = rig.recorder.asks().first,
              let (yes, yesIndex) = token(confirm2, "Confirm Bypass") else { check("confirm: a second Bypass asks again", false); return }
        let confirmed = rig.bridge.press(token: yes, index: yesIndex)
        let close = askFields(rig.recorder.asks().first)
        let printed = behavior(await reply.value)
        check("confirm: Bypass then Confirm answers Bypass through the held hook",
              confirmed == "Bypass" && printed == "allow bypassPermissions", "\(confirmed) \(String(describing: printed))")
        check("confirm: the message then reads Answered in Telegram: Bypass",
              (close["text"] as? String)?.hasSuffix("Answered in Telegram: Bypass") == true, "\(close)")
    }

    private static func checkAskStaleAndTerminal() async {
        let dir = askDir("stale")
        defer { try? FileManager.default.removeItem(at: dir) }
        let rig = AskRig(dir: dir)
        _ = await rig.ask(askBash, suggestions: askSuggestions())
        let old = rig.post(400)
        let write = tool("Write", input: .object(["file_path": .string("/tmp/n.txt"), "content": .string("hi")]))
        let newer = await rig.ask(write)
        let ops = rig.recorder.asks()
        let replacedClose = ops.first { if case .close(_, 400, _, _) = $0 { true } else { false } }
        check("stale: a replaced ask's message reads No longer pending",
              (askFields(replacedClose)["text"] as? String)?.hasSuffix("No longer pending") == true, "\(ops)")
        let newPost = ops.first { if case .post = $0 { true } else { false } }
        if let newPost { rig.bridge.finish(.ask(newPost), .ok(TelegramReply(messageId: 401))) }
        let heldNow = rig.store.held[rig.key]?.id
        let stale = token(old, "Allow Once").map { rig.bridge.press(token: $0.0, index: $0.1) }
        check("stale: a press on the replaced ask is expired and leaves the newer ask waiting",
              stale == "expired" && heldNow != nil && rig.store.held[rig.key]?.id == heldNow && rig.store.held[rig.key]?.tool.name == "Write",
              "\(String(describing: stale))")

        rig.apply(.postToolUse(write, response: .object([:])))
        _ = await newer.value
        let terminal = rig.recorder.asks().first { if case .close(_, 401, _, _) = $0 { true } else { false } }
        check("stale: an ask that clears with no answer from VibeJump reads Answered in the terminal",
              (askFields(terminal)["text"] as? String)?.hasSuffix("Answered in the terminal") == true, "\(String(describing: terminal))")

        let quiet = AskRig(dir: askDir("unwired"), wired: false)
        defer { try? FileManager.default.removeItem(at: quiet.dir) }
        _ = await quiet.ask(askBash, suggestions: askSuggestions())
        quiet.bridge.handle(.askHeld(quiet.key))
        let quietKeyboard = quiet.post(500)
        let replacement = await quiet.ask(write)
        let replacementId = quiet.store.held[quiet.key]?.id
        let early = token(quietKeyboard, "Allow Once").map { quiet.bridge.press(token: $0.0, index: $0.1) }
        check("stale: a press that beats the replacement's report is expired, because the held ask's id moved on",
              early == "expired" && quiet.store.held[quiet.key]?.id == replacementId, "\(String(describing: early))")
        quiet.apply(.postToolUse(write, response: .object([:])))
        _ = await replacement.value
    }

    private static func checkAskRestart() async {
        let dir = askDir("restart")
        defer { try? FileManager.default.removeItem(at: dir) }
        let rig = AskRig(dir: dir)
        let reply = await rig.ask(askBash, suggestions: askSuggestions())
        _ = rig.post(600)
        check("restart: a pending ask leaves its ref on disk", rig.pendingFile.contains("\"messageId\":600"), rig.pendingFile)

        let enabled = Switch()
        enabled.on = false
        let recorder = AskTransport()
        let log = TopicLogRecorder()
        let relaunch = TelegramBridge(store: SessionStore(engine: Engine(path: "/nonexistent")), supportDir: dir,
                                      isEnabled: { enabled.on }, transport: recorder, log: { log.append($0) })
        relaunch.start()
        check("restart: a disabled bridge sends nothing for the leftover", recorder.take().isEmpty)
        enabled.on = true
        relaunch.reconcile()
        let expire = recorder.asks()
        let fields = askFields(expire.first)
        check("restart: the next launch edits the leftover to the restart text and removes its buttons",
              expire.count == 1 && fields["text"] as? String == "Expired: VibeJump restarted. Answer in the terminal." && buttons(fields) == []
                  && (fields["message_id"] as? Int) == 600, "\(expire) \(fields)")
        relaunch.reconcile()
        check("restart: the expiry is sent once", recorder.asks().isEmpty)
        if let op = expire.first { relaunch.finish(.ask(op), .ok(TelegramReply(messageId: 600))) }
        check("restart: the expired ref leaves the file, and the log names the message without text",
              !rig.pendingFile.contains("\"messageId\":600") && log.all.contains("tg ask expire a5f2544e message=600"),
              "\(rig.pendingFile) \(log.all)")
        check("restart: an expired press finds no grant", relaunch.press(token: "0123456789abcdef", index: 1) == "expired")

        rig.apply(.stop(lastAssistantMessage: "Done."))
        _ = await reply.value
    }
}
