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
    let replies = ForceReplyIds()
    let dir: URL
    let bridge: TelegramBridge
    let sid = "a5f2544e-fb61-4cc9-811d-6f6f217ab16b"
    var key: SessionKey { SessionKey(host: SessionKey.local, sessionId: sid) }
    private var sink: AnyCancellable?

    init(dir: URL, wired: Bool = true) {
        self.dir = dir
        let log = self.log
        bridge = TelegramBridge(store: store, supportDir: dir, forceReplies: replies, isEnabled: { true }, transport: recorder,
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
        checkAskQuestionText()
        checkAskReplySender()
        await checkAskQuestions()
        await checkAskQuestionRaces()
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
        check("line: a held question posts its own message", rig.recorder.asks().count == 1)
        rig.apply(notify)
        check("line: a permission_prompt while a question is held posts no line",
              permissionLines(rig.recorder.take()) == 0)
        rig.apply(.postToolUse(question, response: .object([:])))
        _ = await asked.value
        _ = rig.recorder.take()

        let plan = tool("ExitPlanMode", input: .object(["plan": .string("Ship it.")]))
        let planned = await rig.ask(plan)
        check("line: a held plan has no ask message of its own", rig.recorder.asks().isEmpty)
        rig.apply(notify)
        check("line: a permission_prompt while a plan is held still posts the line",
              permissionLines(rig.recorder.take()) == 1)
        rig.apply(.postToolUse(plan, response: .object([:])))
        _ = await planned.value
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
                               host: pane ? remoteHost : nil, pane: pane ? "%3" : nil, iterm: pane ? nil : "w0t0p0:X")
            store.apply(request)
            if pane { _ = await store.reply(to: request) } else { Task { _ = await store.reply(to: request) } }
            _ = await waitFor { store.held[SessionKey(request)] != nil }
            guard let held = store.held[SessionKey(request)] else { return [] }
            var asks = TelegramAsks(leftovers: [])
            asks.hold(SessionKey(request), held)
            guard case .post(_, _, _, _, let keyboard)? = asks.posts(thread: { _ in 7 }).first else { return [] }
            store.apply(hook(.stop(lastAssistantMessage: "Done."), session: session, host: pane ? remoteHost : nil,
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
        check("ask text: each way an ask ends names who answered, the terminal by its machine",
              [AskEnd.answered(by: .vibejump, label: "Deny"), .answered(by: .telegram, label: "Allow Once"), .terminal, .replaced, .gone]
                  .map { AskText.outcome($0, on: .local) } == ["Answered in VibeJump: Deny", "Answered in Telegram: Allow Once",
                                                              "Answered in Terminal (Local Machine)", "No longer pending",
                                                              "No longer pending"])
        let places: [(AnswerSource, Machine)] = [(.vibejump, .local), (.telegram, .remote), (.terminal, .local), (.terminal, .remote)]
        check("ask text: each source names its place on the machine the session runs on",
              places.map { $0.0.label(on: $0.1) } == ["VibeJump", "Telegram", "Terminal (Local Machine)", "Terminal (Remote Machine)"])
        check("ask text: a question closed with no label names VibeJump",
              AskText.outcome(.answered(by: .vibejump, label: nil)) == "Answered in VibeJump")
    }

    private static func checkAskPressSender() {
        let allowlist = TelegramAllowlist(parsing: "263847120")
        func press(from id: Int64) -> TelegramInbound {
            let update = TelegramUpdate(updateId: 1, message: nil, callbackQuery: TelegramCallbackQuery(
                id: "cbq", data: "ask:0123456789abcdef:1", from: TelegramUser(id: id),
                message: TelegramMessage(messageId: 9, messageThreadId: 55, text: nil, date: nil, chat: TelegramChat(id: -100),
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
        check("ask: panel first, the message reads Answered in VibeJump with the label, and loses its buttons",
              (panelClose["text"] as? String)?.hasSuffix("Answered in VibeJump: Deny") == true && buttons(panelClose) == [],
              "\(panelClose)")
        let kept = behavior(await second.value)
        check("ask: panel first, a later Telegram press is expired and the hook keeps the panel's deny",
              late == "expired" && kept == "deny", "\(String(describing: late)) \(String(describing: kept))")
        check("ask: the log holds ids and counts, never the request text",
              rig.log.all.contains { $0.hasPrefix("tg ask post a5f2544e thread=55 message=200 buttons=4") }
                  && !rig.log.all.joined().contains("4201"), "\(rig.log.all)")

        _ = rig.recorder.take()
        let remoteAsk = hook(.permissionRequest(askBash, suggestions: []), session: "remote-ask-\(UUID().uuidString.prefix(6))")
        rig.store.apply(remoteAsk)
        _ = await rig.store.reply(to: remoteAsk)
        check("ask: a Remote Machine pane permission is held by the panel and posted only by that Remote Machine's bridge, never the Local Machine bot",
              rig.store.held[SessionKey(remoteAsk)]?.route == .pane && rig.recorder.asks().isEmpty)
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
        check("stale: an ask that clears with no answer from VibeJump reads Answered in Terminal (Local Machine)",
              (askFields(terminal)["text"] as? String)?.hasSuffix("Answered in Terminal (Local Machine)") == true,
              "\(String(describing: terminal))")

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

    private static func asked(_ text: String, _ labels: [String], multi: Bool = false) -> JSONValue {
        .object(["question": .string(text), "header": .string("Q\(labels.count)"), "multiSelect": .bool(multi),
                 "options": .array(labels.map { .object(["label": .string($0), "description": .string("About \($0).")]) })])
    }

    private static func questionTool(_ items: [JSONValue]) -> ToolCall {
        tool("AskUserQuestion", input: .object(["questions": .array(items)]))
    }

    private static func payload(_ reply: HookReply?) -> Data? {
        if case .json(let data)? = reply { data } else { nil }
    }

    /// What the panel's card prints for the same choices: its draft's choices through the panel's reply builder.
    private static func panelPayload(_ tool: ToolCall, _ build: (inout QuestionDraft) -> Void) -> Data? {
        guard let ask = QuestionAsk(tool: tool) else { return nil }
        var draft = QuestionDraft(ask: ask)
        build(&draft)
        return payload(ask.reply(choices: draft.choices()))
    }

    private static func finishPosts(_ rig: AskRig, _ posts: [AskOp], _ ids: [Int]) -> [[[TelegramButton]]] {
        zip(posts, ids).map { op, id in
            rig.bridge.finish(.ask(op), .ok(TelegramReply(messageId: id)))
            if case .post(_, _, _, _, let keyboard) = op { return keyboard }
            return []
        }
    }

    private static func press(_ rig: AskRig, _ keyboard: [[TelegramButton]], _ label: String) -> String? {
        token(keyboard, label).map { rig.bridge.press(token: $0.0, index: $0.1) }
    }

    private static func closes(_ ops: [AskOp]) -> [Int: String] {
        var texts: [Int: String] = [:]
        for op in ops {
            if case .close(_, let messageId, _, let text) = op, buttons(askFields(op)) == [] { texts[messageId] = text }
        }
        return texts
    }

    private static func checkAskQuestionText() {
        let long = "Rebuild the whole cache layer from scratch before the next release"
        let question = AskedQuestion(question: "How?", header: nil, options: [.init(label: long, description: nil),
                                                                              .init(label: "Patch <it>", description: "Small & safe.")],
                                     multiSelect: false)
        let html = AskText.question(question, number: 1, of: 1)
        check("question text: a header-less question reads Question, numbers each option as its button, and escapes",
              html == "<b>❓ Question</b>\nHow?\n\n1. <b>\(long)</b>\n2. <b>Patch &lt;it&gt;</b>\nSmall &amp; safe.", html)
        let label = AskText.button(0, long)
        check("question text: a long option label is cut on its button to \(AskText.buttonLimit) characters with an ellipsis",
              label == "1. " + long.prefix(AskText.buttonLimit - 1) + "…" && label.count == AskText.buttonLimit + 3, label)
        check("question text: a short label is kept whole", AskText.button(1, "Patch <it>") == "2. Patch <it>")
    }

    private static func checkAskReplySender() {
        let allowlist = TelegramAllowlist(parsing: "263847120")
        func reply(from id: Int64, to replyTo: Int) -> TelegramInbound {
            let update = TelegramUpdate(updateId: 2, message: TelegramMessage(
                messageId: 30, messageThreadId: 55, text: "my own words", date: nil, chat: TelegramChat(id: -100), from: TelegramUser(id: id),
                replyToMessage: TelegramMessageRef(messageId: replyTo)), callbackQuery: nil)
            return TelegramInboundParser.parse(update, chatId: -100, allowlist: allowlist, pins: [:], botUsername: "vj",
                                               isForceReply: { $0 == 800 }).inbound
        }
        check("other reply: the owner's reply to a stored prompt id is a ForceReply answer",
              reply(from: 263847120, to: 800) == .forceReply(threadId: 55, replyTo: 800, text: "my own words"))
        check("other reply: a reply from someone off the allowlist never reaches the bridge", reply(from: 42, to: 800) == .drop(.sender))
        check("other reply: a reply to another message id is a plain prompt, not an answer",
              reply(from: 263847120, to: 801) == .prompt(threadId: 55, messageId: 30, text: "my own words"))
    }

    private static func checkAskQuestions() async {
        let dir = askDir("questions")
        defer { try? FileManager.default.removeItem(at: dir) }
        let rig = AskRig(dir: dir)
        let three = questionTool([asked("Pick a color.", ["Red", "Blue"]), asked("Which sizes?", ["A", "B", "C"], multi: true),
                                  asked("Name it.", ["Keep the default name"])])
        let held = await rig.ask(three)
        let posts = rig.recorder.asks()
        let fields = posts.map(askFields)
        let texts = fields.compactMap { $0["text"] as? String }
        check("questions: a held three-question ask posts one message per question, in order, into its topic",
              posts.count == 3 && posts.allSatisfy { $0.threadId == 55 } && texts.count == 3
                  && texts[0].contains("Pick a color.") && texts[0].contains("(1 of 3)") && texts[1].contains("Which sizes?")
                  && texts[1].contains("Pick any, then Submit.") && texts[2].contains("(3 of 3)"), "\(texts)")
        check("questions: a single-select question offers each option and Other…",
              buttons(fields.first ?? [:]) == ["1. Red", "2. Blue", "Other…"], "\(fields)")
        check("questions: a multiSelect question offers each option on its own row, then Other… and Submit",
              buttons(fields.count > 1 ? fields[1] : [:]) == ["1. A", "2. B", "3. C", "Other…", "Submit"]
                  && ((fields.count > 1 ? fields[1]["reply_markup"] as? [String: Any] : nil)?["inline_keyboard"] as? [Any])?.count == 4)
        let keyboards = finishPosts(rig, posts, [700, 701, 702])
        check("questions: every callback_data is ask:<token>:<index> under 64 bytes",
              keyboards.joined().joined().allSatisfy { $0.data.utf8.count <= 64 && $0.data.hasPrefix("ask:") })
        guard keyboards.count == 3 else { check("questions: three keyboards", false); return }
        check("questions: every question's message ref is persisted",
              [700, 701, 702].allSatisfy { rig.pendingFile.contains("\"messageId\":\($0)") }, rig.pendingFile)

        let red = press(rig, keyboards[0], "1. Red")
        let pickedRed = rig.recorder.asks()
        check("questions: a single-select tap records the choice and edits the message to show it, buttons gone",
              red == "Red" && pickedRed.count == 1 && (askFields(pickedRed.first)["text"] as? String)?.hasSuffix("Picked: Red") == true
                  && askFields(pickedRed.first)["message_id"] as? Int == 700 && buttons(askFields(pickedRed.first)) == []
                  && rig.store.held[rig.key] != nil, "\(String(describing: red)) \(pickedRed)")

        let empty = press(rig, keyboards[1], "Submit")
        check("questions: Submit with nothing toggled asks for a pick and records nothing",
              empty == "Pick at least one first" && rig.recorder.asks().isEmpty)
        let toggleA = press(rig, keyboards[1], "1. A")
        guard case .keyboard(_, 701, let afterA)? = rig.recorder.asks().first else {
            check("questions: a multiSelect tap edits the keyboard", false); return
        }
        check("questions: a multiSelect tap marks the option with a ✓ through a keyboard edit, under the same token",
              toggleA == "" && afterA.joined().map(\.text) == ["✓ 1. A", "2. B", "3. C", "Other…", "Submit"]
                  && token(afterA, "✓ 1. A")?.0 == token(keyboards[1], "1. A")?.0, "\(afterA)")
        _ = press(rig, keyboards[1], "3. C")
        guard case .keyboard(_, 701, let afterC)? = rig.recorder.asks().first else {
            check("questions: a second toggle edits the keyboard", false); return
        }
        check("questions: a toggle tapped on the keyboard the edit replaced still counts",
              afterC.joined().map(\.text) == ["✓ 1. A", "2. B", "✓ 3. C", "Other…", "Submit"], "\(afterC)")
        let submitted = press(rig, afterC, "Submit")
        let pickedAC = askFields(rig.recorder.asks().first)
        check("questions: Submit records the set and shows it",
              submitted == "Submitted" && (pickedAC["text"] as? String)?.hasSuffix("Picked: A, C") == true
                  && rig.store.held[rig.key] != nil, "\(pickedAC)")

        let other = press(rig, keyboards[2], "Other…")
        let prompt = rig.recorder.asks().first
        let promptFields = askFields(prompt)
        check("questions: Other… sends a ForceReply prompt into the topic",
              other == "Reply to the prompt with your answer" && promptFields["message_thread_id"] as? Int == 55
                  && (promptFields["reply_markup"] as? [String: Any])?["force_reply"] as? Bool == true
                  && (promptFields["text"] as? String)?.contains("question 3") == true, "\(promptFields)")
        if let prompt { rig.bridge.finish(.ask(prompt), .ok(TelegramReply(messageId: 800))) }
        check("questions: the prompt's message id is what the poller matches replies against",
              rig.replies.contains(800) && !rig.replies.contains(801))
        check("questions: a reply to any other message id answers nothing",
              rig.bridge.reply(to: 801, text: "wrong") == "expired" && rig.recorder.asks().isEmpty && rig.store.held[rig.key] != nil)
        check("questions: a blank reply asks for text and answers nothing",
              rig.bridge.reply(to: 800, text: "  \n") == "Send your answer as text" && rig.store.held[rig.key] != nil)

        let replied = rig.bridge.reply(to: 800, text: "  my own words ")
        let printed = payload(await held.value)
        let panel = panelPayload(three) { draft in
            draft.pick("Red")
            draft.pick("A")
            draft.pick("C")
            draft.next()
            draft.setText("  my own words ")
        }
        check("questions: the last answer releases the hook with exactly the panel's payload for the same choices",
              replied == "" && printed != nil && printed == panel,
              "\(String(decoding: printed ?? Data(), as: UTF8.self)) vs \(String(decoding: panel ?? Data(), as: UTF8.self))")
        let closed = closes(rig.recorder.asks())
        check("questions: every message then reads Answered in Telegram with its own question's answer, buttons gone",
              closed[700]?.hasSuffix("Answered in Telegram: Red") == true && closed[701]?.hasSuffix("Answered in Telegram: A, C") == true
                  && closed[702]?.hasSuffix("Answered in Telegram: my own words") == true && closed[702]?.contains("Picked") == false,
              "\(closed)")
        check("questions: a double press on an answered question is already answered",
              press(rig, keyboards[0], "1. Red") == "already answered" && press(rig, afterC, "Submit") == "already answered"
                  && rig.recorder.asks().isEmpty)
        check("questions: a second reply to the spent prompt is expired", rig.bridge.reply(to: 800, text: "again") == "expired")
        check("questions: the log holds ids and counts, never question or answer text",
              rig.log.all.contains("tg ask reply a5f2544e questions=3") && rig.log.all.contains("tg ask prompt a5f2544e thread=55 message=800")
                  && !rig.log.all.joined().contains("own words") && !rig.log.all.joined().contains("color")
                  && !rig.log.all.joined().contains("sizes"), "\(rig.log.all)")
    }

    private static func checkAskQuestionRaces() async {
        let dir = askDir("question-race")
        defer { try? FileManager.default.removeItem(at: dir) }
        let rig = AskRig(dir: dir)
        let two = questionTool([asked("Pick a color.", ["Red", "Blue"]), asked("Which sizes?", ["A", "B", "C"], multi: true)])

        let partial = await rig.ask(two)
        let partialKeyboards = finishPosts(rig, rig.recorder.asks(), [710, 711])
        guard partialKeyboards.count == 2 else { check("question race: two keyboards", false); return }
        _ = press(rig, partialKeyboards[0], "1. Red")
        _ = rig.recorder.take()
        rig.store.answer(rig.key, choices: [.options(["Blue"]), .options(["B"])])
        let panelClosed = closes(rig.recorder.asks())
        let panelPrinted = payload(await partial.value)
        check("question race: a panel answer closes every message of a partly answered ask with Answered in VibeJump",
              panelClosed[710]?.hasSuffix("\n\nAnswered in VibeJump") == true && panelClosed[711]?.hasSuffix("\n\nAnswered in VibeJump") == true,
              "\(panelClosed)")
        check("question race: panel first, the hook prints the panel's choices, not the Telegram pick",
              panelPrinted != nil && panelPrinted == panelPayload(two) { draft in
                  draft.pick("Blue")
                  draft.pick("B")
              })
        check("question race: panel first, a later toggle is expired and a spent pick is already answered",
              press(rig, partialKeyboards[1], "1. A") == "expired" && press(rig, partialKeyboards[0], "2. Blue") == "already answered"
                  && rig.recorder.asks().isEmpty)

        let one = questionTool([asked("Pick a color.", ["Red", "Blue"])])
        let single = await rig.ask(one)
        let singleKeyboards = finishPosts(rig, rig.recorder.asks(), [720])
        guard let singleKeyboard = singleKeyboards.first else { check("question race: one keyboard", false); return }
        let blue = press(rig, singleKeyboard, "2. Blue")
        let singlePrinted = payload(await single.value)
        let singleOps = rig.recorder.asks()
        let singleClosed = closes(singleOps)
        check("question race: Telegram first, one tap answers a one-question ask with the panel's payload",
              blue == "Blue" && singlePrinted != nil && singlePrinted == panelPayload(one) { $0.pick("Blue") })
        check("question race: Telegram first, the message reads Answered in Telegram: Blue with no interim pick edit",
              singleOps.count == 1 && singleClosed[720]?.hasSuffix("\n\nAnswered in Telegram: Blue") == true, "\(singleOps)")
        rig.store.answer(rig.key, choices: [.options(["Red"])])
        check("question race: Telegram first, a later panel answer changes nothing", rig.recorder.asks().isEmpty)

        let terminal = await rig.ask(two)
        let terminalKeyboards = finishPosts(rig, rig.recorder.asks(), [730, 731])
        if let first = terminalKeyboards.first { _ = press(rig, first, "1. Red") }
        _ = rig.recorder.take()
        rig.apply(.postToolUse(two, response: .object([:])))
        _ = await terminal.value
        let terminalClosed = closes(rig.recorder.asks())
        check("question race: an ask the terminal answers closes every message with Answered in Terminal (Local Machine)",
              terminalClosed[730]?.hasSuffix("Answered in Terminal (Local Machine)") == true
                  && terminalClosed[731]?.hasSuffix("Answered in Terminal (Local Machine)") == true, "\(terminalClosed)")
        check("question race: a stale press on the terminal-answered ask is expired",
              terminalKeyboards.count == 2 && press(rig, terminalKeyboards[1], "2. B") == "expired")
    }
}
