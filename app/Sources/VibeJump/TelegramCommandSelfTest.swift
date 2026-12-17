import Combine
import Foundation

private final class CommandTransport: TopicTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [TopicOp] = []

    func send(_ op: TopicOp, completion: @escaping @Sendable (TelegramResult) -> Void) {
        lock.withLock { recorded.append(op) }
    }

    func take() -> [TopicOp] { lock.withLock { defer { recorded = [] }; return recorded } }
}

private final class CommandLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

@MainActor private final class FakeCommandTerminal: LocalCommandTerminalProtocol {
    var screenHTML: String? = "80x24\n<pre>screen</pre>"
    var keyResult = true
    var nowOutcomes: [NowOutcome] = [.deliveredBusy]
    private(set) var screens: [SessionPlace?] = []
    private(set) var keys: [(SessionPlace?, CommandKey)] = []
    private(set) var nowCalls: [(SessionPlace?, [String], String)] = []

    func screen(place: SessionPlace?) -> String? {
        screens.append(place)
        return screenHTML
    }

    func key(place: SessionPlace?, key: CommandKey) -> Bool {
        keys.append((place, key))
        return keyResult
    }

    func now(place: SessionPlace?, lines: [String], sid8: String) async -> NowOutcome {
        nowCalls.append((place, lines, sid8))
        return nowOutcomes.isEmpty ? .failed : nowOutcomes.removeFirst()
    }
}

@MainActor private final class PromptDeliveries {
    var ids: [Int] = []
}

/// A store and bridge with a fake iTerm2 terminal and one session's topic settled in thread 55.
@MainActor private final class CommandRig {
    let store = SessionStore(engine: Engine(path: "/nonexistent"))
    let recorder = CommandTransport()
    let log = CommandLog()
    let terminal = FakeCommandTerminal()
    let deliveries = PromptDeliveries()
    let dir: URL
    let bridge: TelegramBridge
    let hookIterm: String?
    let sid = "b6f2544e-fb61-4cc9-811d-6f6f217ab16b"
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var key: SessionKey { SessionKey(host: SessionKey.local, sessionId: sid) }
    private var sink: AnyCancellable?

    init(dir: URL, iterm: String? = "w0t1p0:637FAEA7-70E8-4C79-B9BD-68BFD7719091") {
        self.dir = dir
        self.hookIterm = iterm
        let log = self.log
        let terminal = self.terminal
        let now = self.now
        let deliveries = self.deliveries
        bridge = TelegramBridge(store: store, supportDir: dir, isEnabled: { true }, transport: recorder,
                                clock: { now }, delivery: { _, id, _ in
                                    deliveries.ids.append(id)
                                    return .delivered
                                }, terminal: terminal, log: { log.append($0) })
        bridge.start()
        sink = store.changeFeed.sink { [bridge] change in MainActor.assumeIsolated { bridge.handle(change) } }
        apply(.sessionStart(source: "startup"))
        for reply in [TelegramReply(threadId: 55), TelegramReply(messageId: 98), TelegramReply(messageId: 99),
                      TelegramReply()] {
            for op in recorder.take() { bridge.finish(op, .ok(reply)) }
        }
        _ = recorder.take()
        _ = log.all.count
    }

    func apply(_ kind: HookEventKind) {
        store.apply(SelfTest.hook(kind, session: sid, host: nil, pane: nil, iterm: hookIterm))
    }

    func command(_ name: String, _ args: String = "", messageId: Int = 40, sentAt: Int? = nil) async {
        await bridge.command(thread: 55, messageId: messageId, name: name, args: args, sentAt: sentAt)
    }

    func replies() -> [(to: Int, text: String, html: Bool, silent: Bool, op: TopicOp)] {
        recorder.take().compactMap { op in
            guard case .commandReply(_, _, let to, let text, let html, _, let silent) = op else { return nil }
            return (to, text, html, silent, op)
        }
    }

    func reactions() -> [Int] {
        recorder.take().compactMap { op in
            guard case .notice(_, _, let to, .delivered, _) = op else { return nil }
            return to
        }
    }

    func notices() -> [(Int, PromptReply)] {
        recorder.take().compactMap { op in
            guard case .notice(_, _, let to, let reply, _) = op else { return nil }
            return (to, reply)
        }
    }

    func answers() -> [String] {
        recorder.take().compactMap { op -> String? in
            guard case .postMessage(_, _, let post) = op, !post.silent else { return nil }
            return op.calls(chatId: -100).map { call -> String in
                let fields = (try? JSONSerialization.jsonObject(with: call.body)) as? [String: Any] ?? [:]
                guard let reply = fields["reply_parameters"] as? [String: Any] else { return "-" }
                let lenient = reply["allow_sending_without_reply"] as? Bool == true
                return "\(reply["message_id"] as? Int ?? 0)" + (lenient ? "" : " strict")
            }.joined(separator: ",")
        }
    }

    func echoes() -> Int {
        recorder.take().filter {
            if case .postMessage(_, _, let post) = $0 {
                post.parts.first?.hasPrefix(PromptEchoes.echoHeader) == true
            } else {
                false
            }
        }.count
    }

    var pendingFile: String {
        (try? String(contentsOf: dir.appendingPathComponent(PendingPersistence.fileName), encoding: .utf8)) ?? ""
    }
}

@MainActor private final class NowScript: ITermScripting {
    struct Typed: Equatable {
        let expectedBox: String
        let text: String
        let submit: String
    }

    var styled: Result<StyledScreen, ITermAPIFailure>
    var typing: [ITermTyping]
    private(set) var typed: [Typed] = []
    private(set) var reads = 0

    init(rows: [String], cursor: (Int, Int) = (2, 1), typing: [ITermTyping] = [.sent]) {
        styled = .success(StyledScreen(
            rows: rows.map { Array($0).map { StyledScreen.Cell(text: String($0), faint: false) } },
            cursor: StyledScreen.Cursor(x: cursor.0, row: cursor.1)))
        self.typing = typing
    }

    func screen(session: String) -> ITermScreen {
        reads += 1
        return .text(styledLines)
    }

    var styledLines: String {
        if case .success(let screen) = styled { return screen.lines.joined(separator: "\n") }
        return ""
    }

    func styledScreen(session: String) -> Result<StyledScreen, ITermAPIFailure> { styled }

    func type(session: String, expected: String, text: String) -> ITermTyping { .failed(0) }

    func typeNow(session: String, expectedBox: String, text: String, submit: String) -> ITermTyping {
        typed.append(Typed(expectedBox: expectedBox, text: text, submit: submit))
        return typing.isEmpty ? .failed(0) : typing.removeFirst()
    }
}

private final class CommandBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(Int, Int, String, String, Int?)] = []

    func add(_ item: (Int, Int, String, String, Int?)) { lock.withLock { items.append(item) } }
    var all: [(Int, Int, String, String, Int?)] { lock.withLock { items } }
}

private final class CommandSent: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func add(_ text: String) { lock.withLock { values.append(text) } }
    var all: [String] { lock.withLock { values } }
}

private final class CommandPollWire: @unchecked Sendable {
    private let sent = CommandSent()
    let client: TelegramClient

    init(updates: String) {
        let sent = self.sent
        client = TelegramClient(base: URL(string: "http://127.0.0.1:8765")!, token: "424242:VJ-FAKE-TG-TOKEN",
                                transport: { request in
            let method = request.url?.lastPathComponent ?? ""
            if method == "getUpdates" {
                return (200, Data(#"{"ok":true,"result":\#(updates)}"#.utf8))
            }
            if method == "sendMessage", let data = request.httpBody,
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                sent.add(object["text"] as? String ?? "")
            }
            return (200, Data(#"{"ok":true,"result":{"message_id":5}}"#.utf8))
        })
    }

    var texts: [String] { sent.all }
}

extension SelfTest {
    // MARK: golden

    private static let commandTexts: [String] = [
        "/screen", "/key enter", "/key\tup", "/rename two\nlines", "/key@vjbot esc", "/key@other esc",
        "/compact", "/list", "/new host ~/x", "/now hi", "/now\ttwo\nlines", "/now@vjbot hi", "/now",
    ]

    private static let parseCases: [(String, String)] = {
        var cases: [(String, String)] = [
            ("screen", "ignored"), ("esc", "x"), ("interrupt", "x"), ("kill", "x"), ("status", "x"),
            ("rename", ""), ("rename", "   "), ("rename", "a\n  b"),
            ("rename", "a\u{0007}b"), ("rename", "a\u{001C}b"),
            ("rename", "\u{00A0}a\u{3000}b\u{00A0}"), ("rename", "a\u{0301}  b"),
            ("rename", String(repeating: "a", count: 64)),
            ("rename", String(repeating: "a", count: 65)),
            ("rename", "émoji 👨‍👩‍👧"),
            ("list", ""), ("new", ""),
            ("now", ""), ("now", "   "), ("now", "\n\nhi"), ("now", "a\nb"), ("now", "/compact"),
            ("now", "  !ls"), ("now", "a\u{0007}"), ("now", "ends\\"), ("now", "émoji 👨‍👩‍👧"),
        ]
        for key in CommandKey.allCases { cases.append(("key", key.rawValue)) }
        for word in ["return", "escape", "btab", "s-tab", "c-u", "ctrl-c", "c-c", "Enter", "ENTER", "0", "10",
                     "up down", "", "\u{00A0}up\u{3000}", "\u{001C}up\u{001C}"] {
            cases.append(("key", word))
        }
        return cases
    }()

    private static let topicCommandCases: [(String, TopicCommand)] = [
        ("screen", .screen), ("esc", .esc), ("interrupt", .interrupt), ("key", .key(.up)),
        ("rename", .rename("name")), ("kill", .kill), ("status", .status), ("now", .now(["hi"])),
    ]

    private static func commandJSON(_ command: TopicCommand) -> [String: Any] {
        switch command {
        case .screen: ["kind": "screen"]
        case .esc: ["kind": "esc"]
        case .interrupt: ["kind": "interrupt"]
        case .key(let key): ["kind": "key", "value": key.rawValue]
        case .rename(let name): ["kind": "rename", "value": name]
        case .kill: ["kind": "kill"]
        case .status: ["kind": "status"]
        case .now(let lines): ["kind": "now", "value": lines]
        case .general(let name): ["kind": "general", "value": name]
        case .usage(let reply): ["kind": "usage", "value": reply.rawValue]
        }
    }

    private static func actionJSON(_ action: CommandAction) -> [String: Any] {
        var object: [String: Any] = ["action": action.word]
        switch action {
        case .reply(let reply): object["value"] = reply.rawValue
        case .key(let key): object["value"] = key.rawValue
        case .rename(let name): object["value"] = name
        case .now(let lines): object["value"] = lines
        default: break
        }
        return object
    }

    private static func decisionRow(_ command: TopicCommand, _ state: CommandState) -> [String: Any] {
        var row: [String: Any] = ["command": commandJSON(command)]
        row["phase"] = state.gate.phase.rawValue
        row["ask"] = state.gate.ask
        row["topic_open"] = state.gate.topicOpen
        row["terminal"] = state.gate.terminal
        row["host"] = state.host.rawValue
        row["age"] = state.age.map { $0 as Any } ?? NSNull()
        row["interrupted"] = state.interrupted
        let action = actionJSON(CommandPlan.decide(command, state))
        for (key, value) in action { row[key] = value }
        return row
    }

    private static func decisionGrid() -> [[String: Any]] {
        var rows: [[String: Any]] = []
        for (_, command) in topicCommandCases {
            for phase in PromptPhase.allCases {
                for ask in [false, true] {
                    for host in [CommandHost.local, .remote] {
                        rows.append(decisionRow(command, CommandState(gate: GateState(phase: phase, ask: ask),
                                                                      host: host)))
                        if command == .interrupt {
                            rows.append(decisionRow(command, CommandState(gate: GateState(phase: phase, ask: ask),
                                                                          host: host, interrupted: true)))
                        }
                    }
                }
            }
        }
        for (_, command) in [topicCommandCases[1], topicCommandCases[6], topicCommandCases[7]] {
            for host in [CommandHost.local, .remote] {
                rows.append(decisionRow(command, CommandState(gate: GateState(phase: .done, topicOpen: false),
                                                              host: host)))
                rows.append(decisionRow(command, CommandState(gate: GateState(phase: .done, terminal: false),
                                                              host: host)))
            }
        }
        for (_, command) in topicCommandCases {
            for host in [CommandHost.local, .remote] {
                for age in [120, 121] {
                    rows.append(decisionRow(command, CommandState(gate: GateState(phase: .done), host: host,
                                                                   age: age)))
                }
            }
        }
        return rows
    }

    private struct NowBoxCase {
        let name: String
        let rows: [(String, [Int])]
        let cursor: (x: Int, row: Int)
        let vim: Bool

        var styled: StyledScreen {
            StyledScreen(rows: rows.map { text, faint in
                let mark = Set(faint)
                return Array(text).enumerated().map { index, char in
                    StyledScreen.Cell(text: String(char), faint: mark.contains(index))
                }
            }, cursor: StyledScreen.Cursor(x: cursor.x, row: cursor.row))
        }
    }

    private static let nowBoxCases: [NowBoxCase] = {
        let rule = String(repeating: "─", count: 10)
        let busy = "  esc to interrupt"
        let suggestion = "Try \"fix\""
        return [
            NowBoxCase(name: "busy-empty", rows: [(rule, []), ("❯ ", []), (rule, []), (busy, [])],
                       cursor: (2, 1), vim: false),
            NowBoxCase(name: "busy-draft", rows: [(rule, []), ("❯ hello", []), (rule, []), (busy, [])],
                       cursor: (7, 1), vim: false),
            NowBoxCase(name: "busy-suggestion", rows: [
                (rule, []), ("❯ " + suggestion, Array(2..<(2 + suggestion.count))), (rule, []), (busy, []),
            ], cursor: (2, 1), vim: false),
            NowBoxCase(name: "idle-empty", rows: [(rule, []), ("❯ ", []), (rule, []), (" ? for shortcuts", [])],
                       cursor: (2, 1), vim: false),
            NowBoxCase(name: "placeholder", rows: [(rule, []), ("❯ Try \"npm test\"", []), (rule, [])],
                       cursor: (2, 1), vim: false),
            NowBoxCase(name: "dialog", rows: [("❯ 1. Yes", []), ("  2. No", [])], cursor: (0, 0), vim: false),
            NowBoxCase(name: "again-to-exit", rows: [
                (rule, []), ("❯ ", []), (rule, []), ("  Press again to exit", []),
            ], cursor: (2, 1), vim: false),
            NowBoxCase(name: "vim-normal", rows: [(rule, []), ("❯ ", []), (rule, []), ("  -- NORMAL --", [])],
                       cursor: (2, 1), vim: true),
            NowBoxCase(name: "local-spinner-busy", rows: [
                ("✢ Prestidigitating… ", []), ("  ⎿  Tip: Use /config to change your default permission mode", []),
                (rule, []), ("❯ ", []), (rule, []), ("  -- INSERT -- ⏸ manual mode on · ← 3 agents", []),
            ], cursor: (2, 3), vim: true),
            NowBoxCase(name: "local-spinner-stop-hooks", rows: [
                ("✻ Deliberating… (running Stop hooks… 2/3 · 15s · ↓ 932 tokens)", []),
                (rule, []), ("❯ ", []), (rule, []), ("  ⏸ manual mode on · ← 3 agents", []),
            ], cursor: (2, 2), vim: false),
            NowBoxCase(name: "local-finished-idle", rows: [
                ("✻ Brewed for 22s · done 1:19 PM", []),
                (rule, []), ("❯ ", []), (rule, []), ("  -- INSERT -- ⏸ manual mode on · ← 3 agents", []),
            ], cursor: (2, 2), vim: true),
            NowBoxCase(name: "finished-idle", rows: [
                ("✻ Cogitated for 1s · done 1:25 PM", []),
                (rule, []), ("❯ ", []), (rule, []), ("  ⏸ manual mode on", []),
            ], cursor: (2, 2), vim: false),
        ]
    }()

    /// Claude Code 2.1.351 in iTerm2 shows no `esc to interrupt` while it works: the spinner above the box is the
    /// busy sign, and a finished `for <n>s` line in its place is idle.
    private static func checkNowBoxes() {
        for (name, busy) in [("local-spinner-busy", true), ("local-spinner-stop-hooks", true),
                             ("local-finished-idle", false), ("finished-idle", false)] {
            guard let item = nowBoxCases.first(where: { $0.name == name }) else {
                check("now box: \(name) exists", false)
                continue
            }
            let read = PromptBox.classify(item.styled, vim: item.vim, busyOK: true)
            let held = PromptBox.classify(item.styled, vim: item.vim, busyOK: false)
            check("now box: \(name) reads \(busy ? "busy" : "idle") with an empty box",
                  read == BoxRead(kind: .empty, busy: busy) && held.kind == (busy ? .busy : .empty), "\(read) \(held)")
        }
    }

    private static func nowBoxes() -> [[String: Any]] {
        nowBoxCases.map { item in
            let read = PromptBox.classify(item.styled, vim: item.vim, busyOK: true)
            let plain = PromptBox.classify(item.styled, vim: item.vim, busyOK: false)
            return ["name": item.name,
                    "rows": item.rows.map { ["text": $0.0, "faint": $0.1] },
                    "cursor": ["x": item.cursor.x, "row": item.cursor.row],
                    "vim": item.vim,
                    "kind": read.kind.rawValue, "busy": read.busy, "kind_without_busy": plain.kind.rawValue]
        }
    }

    private static func nowKeys() -> [String: [String: Any]] {
        let busy = NowKey.submit(busy: true)
        let idle = NowKey.submit(busy: false)
        return ["submit_busy": ["bytes": busy.bytes, "tmux": busy.tmux],
                "submit_idle": ["bytes": idle.bytes, "tmux": idle.tmux]]
    }

    private struct ScreenCase {
        let name: String
        let rows: [(String, [Int])]
        let columns: Int
        let height: Int

        var cells: [[ScreenText.Cell]] {
            rows.map { text, faint in
                let mark = Set(faint)
                return Array(text).enumerated().map { index, char in
                    ScreenText.Cell(text: String(char), faint: mark.contains(index))
                }
            }
        }
    }

    private static let screenCases: [ScreenCase] = {
        let rule = String(repeating: "─", count: 10)
        let suggestion = "Try \"fix\""
        return [
            ScreenCase(name: "empty-box-suggestion", rows: [
                ("header", []), (rule, []), ("❯ " + suggestion, Array(2..<(2 + suggestion.count))),
                (rule, []), (" ? for shortcuts", []),
            ], columns: 80, height: 24),
            ScreenCase(name: "draft-kept", rows: [
                (rule, []), ("❯ hello world", []), (rule, []),
            ], columns: 120, height: 30),
            ScreenCase(name: "faint-outside-box", rows: [
                ("dim", [0, 1, 2]), (rule, []), ("❯ ", []), (rule, []),
            ], columns: 80, height: 24),
            ScreenCase(name: "eighty-lines", rows: (1...80).map { ("line \($0)", []) }, columns: 80, height: 80),
            ScreenCase(name: "trailing-blanks", rows: [("one", []), ("two", []), ("", []), ("  ", [])],
                       columns: 80, height: 24),
            ScreenCase(name: "html-escape", rows: [("a <b> & c", [])], columns: 40, height: 10),
            ScreenCase(name: "emoji-cjk", rows: [("émoji 👨‍👩‍👧 漢字", [])], columns: 60, height: 20),
            ScreenCase(name: "over-3900", rows: [
                ("top", []), (String(repeating: "😀", count: 100), []),
                (String(repeating: "c", count: 1000), []), (String(repeating: "d", count: 1000), []),
                (String(repeating: "e", count: 1000), []), (String(repeating: "f", count: 1000), []),
            ], columns: 200, height: 50),
            ScreenCase(name: "all-blank", rows: [("", []), ("   ", []), ("", [])], columns: 80, height: 24),
        ]
    }()

    static func writeCommandsGolden(to outDir: URL) {
        var texts: [[String: Any]] = []
        for text in commandTexts {
            let update: [String: Any] = [
                "update_id": 1000,
                "message": ["message_id": 11, "is_topic_message": true, "message_thread_id": 60,
                            "chat": ["id": -1005617049053, "type": "supergroup"],
                            "from": ["id": 263847120], "text": text] as [String: Any],
            ]
            let parsed = parseUpdate(update)
            texts.append(["text": text, "result": parsed])
        }
        let parses: [[String: Any]] = parseCases.map { name, args in
            var row = commandJSON(TopicCommand.parse(name: name, args: args))
            row["name"] = name
            row["args"] = args
            return row
        }
        let replies = Dictionary(uniqueKeysWithValues: CommandReply.allCases.map {
            ($0.rawValue, ["text": $0.text as Any? ?? NSNull(), "reaction": $0.reaction as Any? ?? NSNull()] as [String: Any])
        })
        let keys: [String: [String: Any]] = Dictionary(uniqueKeysWithValues: CommandKey.allCases.map { key in
            (key.rawValue, ["label": key.label, "tmux": key.tmux, "bytes": key.bytes] as [String: Any])
        })
        let screens: [[String: Any]] = screenCases.map { screen in
            ["name": screen.name, "columns": screen.columns, "height": screen.height,
             "rows": screen.rows.map { ["text": $0.0, "faint": $0.1] },
             "html": ScreenText.render(rows: screen.cells, columns: screen.columns, height: screen.height)]
        }
        let document: [String: Any] = [
            "case": "commands", "texts": texts, "parses": parses, "decisions": decisionGrid(),
            "replies": replies, "keys": keys, "screens": screens,
            "now_boxes": nowBoxes(), "now_keys": nowKeys(),
        ]
        do {
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: document,
                                                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try (data + Data("\n".utf8)).write(to: outDir.appendingPathComponent("commands.json"), options: .atomic)
            check("bridge golden commands (\(texts.count) texts, \(parses.count) parses, \(decisionGrid().count) decisions)",
                  true)
        } catch {
            check("bridge golden commands", false, "\(error)")
        }
    }

    private static func parseUpdate(_ update: [String: Any]) -> [String: Any] {
        let data = (try? JSONSerialization.data(withJSONObject: [update])) ?? Data("[]".utf8)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let updates = try? decoder.decode([TelegramUpdate].self, from: data), let first = updates.first else {
            return ["kind": "unreadable"]
        }
        let parsed = TelegramInboundParser.parse(first, chatId: -1005617049053,
                                                 allowlist: TelegramAllowlist([.id(263847120)]), pins: [:],
                                                 botUsername: "vjbot")
        switch parsed.inbound {
        case .command(_, _, let name, let args, _): return ["kind": "command", "name": name, "args": args]
        case .prompt: return ["kind": "prompt"]
        case .drop(let reason): return ["kind": "drop", "reason": reason.rawValue]
        default: return ["kind": "other"]
        }
    }

    // MARK: checks

    static func checkTelegramCommands(samplesDir: URL) async {
        await checkCommandParser()
        checkCommandPure()
        await checkCommandBridge()
        await checkCommandPoller()
        await checkNowDelivery()
        checkNowBoxes()
        await checkInterruptFreesPrompt()
    }

    /// No Stop hook follows an interrupt, so the phase stays working; the queued prompt goes once the key is sent.
    private static func checkInterruptFreesPrompt() async {
        let dir = commandDir("interrupt-prompt")
        defer { try? FileManager.default.removeItem(at: dir) }
        let rig = CommandRig(dir: dir)
        rig.apply(.preToolUse(SelfTest.tool("Bash")))
        rig.bridge.prompt(thread: 55, messageId: 60, text: "after the interrupt")
        let queued = rig.deliveries.ids
        await rig.command("interrupt", messageId: 61)
        check("bridge: /interrupt sends the prompt queued behind the turn",
              queued.isEmpty && rig.terminal.keys.last?.1 == .ctrlC && rig.deliveries.ids == [60],
              "\(queued) \(rig.deliveries.ids)")
    }

    private static func checkNowDelivery() async {
        let rule = String(repeating: "─", count: 10)
        let place = SessionPlace.iterm("w0t1p0:637FAEA7-70E8-4C79-B9BD-68BFD7719091")
        let busy = [rule, "❯ ", rule, "  esc to interrupt"]
        let busyScript = NowScript(rows: busy)
        let busyDelivery = LocalNowDelivery(script: busyScript, vim: { false }, log: { _ in })
        let busyOutcome = await busyDelivery.now(place: place, lines: ["steer"], sid8: "b6f2544e")
        check("now delivery: a busy box types then sends Ctrl+X Ctrl+S",
              busyOutcome == .deliveredBusy && busyScript.typed.count == 1
                  && busyScript.typed.first?.text == "steer"
                  && busyScript.typed.first?.submit == "\u{18}\u{13}"
                  && busyScript.typed.first?.expectedBox == ["❯ ", rule].joined(separator: "\n"),
              "\(busyOutcome) \(busyScript.typed)")

        let idle = [rule, "❯ ", rule, " ? for shortcuts"]
        let idleScript = NowScript(rows: idle)
        let idleOutcome = await LocalNowDelivery(script: idleScript, vim: { false }, log: { _ in })
            .now(place: place, lines: ["hi"], sid8: "b6f2544e")
        check("now delivery: an idle box sends Enter",
              idleOutcome == .deliveredIdle && idleScript.typed.first?.submit == "\r",
              "\(idleOutcome) \(idleScript.typed)")

        for (name, rows, cursor, want) in [
            ("draft", [rule, "❯ hello", rule], (7, 1), NowOutcome.draft),
            ("dialog", ["❯ 1. Yes", "  2. No"], (0, 0), NowOutcome.dialog),
            ("unknown", ["no box"], (0, 0), NowOutcome.unknown),
        ] as [(String, [String], (Int, Int), NowOutcome)] {
            let script = NowScript(rows: rows, cursor: cursor)
            let outcome = await LocalNowDelivery(script: script, vim: { false }, log: { _ in })
                .now(place: place, lines: ["x"], sid8: "b6f2544e")
            check("now delivery: \(name) refuses with nothing typed",
                  outcome == want && script.typed.isEmpty, "\(outcome)")
        }
        let normal = NowScript(rows: [rule, "❯ ", rule, "  -- NORMAL --"])
        let normalOutcome = await LocalNowDelivery(script: normal, vim: { true }, log: { _ in })
            .now(place: place, lines: ["x"], sid8: "b6f2544e")
        check("now delivery: vim normal mode refuses with nothing typed",
              normalOutcome == .normal && normal.typed.isEmpty, "\(normalOutcome)")

        let changed = NowScript(rows: busy, typing: [.changed, .sent])
        let changedOutcome = await LocalNowDelivery(script: changed, vim: { false }, log: { _ in })
            .now(place: place, lines: ["steer"], sid8: "b6f2544e")
        check("now delivery: one changed read retries once",
              changedOutcome == .deliveredBusy && changed.typed.count == 2, "\(changedOutcome)")
        let twice = NowScript(rows: busy, typing: [.changed, .changed])
        let twiceOutcome = await LocalNowDelivery(script: twice, vim: { false }, log: { _ in })
            .now(place: place, lines: ["steer"], sid8: "b6f2544e")
        check("now delivery: changed twice is unknown",
              twiceOutcome == .unknown && twice.typed.count == 2, "\(twiceOutcome)")

        let partial = NowScript(rows: busy, typing: [.partial(1)])
        let partialOutcome = await LocalNowDelivery(script: partial, vim: { false }, log: { _ in })
            .now(place: place, lines: ["steer"], sid8: "b6f2544e")
        check("now delivery: a partial write reports partial",
              partialOutcome == .partial, "\(partialOutcome)")
        let none = NowScript(rows: busy)
        let noneOutcome = await LocalNowDelivery(script: none, vim: { false }, log: { _ in })
            .now(place: nil, lines: ["x"], sid8: "b6f2544e")
        check("now delivery: no iTerm2 place fails before reading",
              noneOutcome == .failed && none.reads == 0 && none.typed.isEmpty, "\(noneOutcome)")
    }

    private static func checkCommandParser() async {
        for text in commandTexts {
            let update: [String: Any] = [
                "update_id": 1000,
                "message": ["message_id": 11, "is_topic_message": true, "message_thread_id": 60,
                            "chat": ["id": -1005617049053, "type": "supergroup"],
                            "from": ["id": 263847120], "text": text, "date": 1_800_000_000] as [String: Any],
            ]
            let data = (try? JSONSerialization.data(withJSONObject: [update])) ?? Data()
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            guard let updateObject = try? decoder.decode([TelegramUpdate].self, from: data).first else {
                check("parser decodes \(text.debugDescription)", false)
                continue
            }
            let parsed = TelegramInboundParser.parse(updateObject, chatId: -1005617049053,
                                                     allowlist: TelegramAllowlist([.id(263847120)]), pins: [:],
                                                     botUsername: "vjbot")
            let want: TelegramInbound = switch text {
            case "/screen": .command(threadId: 60, messageId: 11, name: "screen", args: "", sentAt: 1_800_000_000)
            case "/key enter": .command(threadId: 60, messageId: 11, name: "key", args: "enter",
                                        sentAt: 1_800_000_000)
            case "/key\tup": .command(threadId: 60, messageId: 11, name: "key", args: "up", sentAt: 1_800_000_000)
            case "/rename two\nlines": .command(threadId: 60, messageId: 11, name: "rename", args: "two\nlines",
                                                sentAt: 1_800_000_000)
            case "/key@vjbot esc": .command(threadId: 60, messageId: 11, name: "key", args: "esc",
                                            sentAt: 1_800_000_000)
            case "/key@other esc": .drop(.otherBot)
            case "/compact": .prompt(threadId: 60, messageId: 11, text: "/compact")
            case "/list": .command(threadId: 60, messageId: 11, name: "list", args: "", sentAt: 1_800_000_000)
            case "/new host ~/x": .command(threadId: 60, messageId: 11, name: "new", args: "host ~/x",
                                           sentAt: 1_800_000_000)
            case "/now hi": .command(threadId: 60, messageId: 11, name: "now", args: "hi",
                                     sentAt: 1_800_000_000)
            case "/now\ttwo\nlines": .command(threadId: 60, messageId: 11, name: "now", args: "two\nlines",
                                               sentAt: 1_800_000_000)
            case "/now@vjbot hi": .command(threadId: 60, messageId: 11, name: "now", args: "hi",
                                           sentAt: 1_800_000_000)
            case "/now": .command(threadId: 60, messageId: 11, name: "now", args: "", sentAt: 1_800_000_000)
            default: .drop(.kind)
            }
            check("parser: \(text.debugDescription)", parsed.inbound == want, "\(parsed.inbound)")
        }
    }

    private static func checkCommandPure() {
        let expects: [(String, String, TopicCommand)] = [
            ("screen", "ignored", .screen), ("esc", "x", .esc), ("interrupt", "x", .interrupt),
            ("kill", "x", .kill), ("status", "x", .status),
            ("key", "enter", .key(.enter)), ("key", "return", .key(.enter)), ("key", "escape", .key(.esc)),
            ("key", "shift-tab", .key(.shiftTab)), ("key", "s-tab", .key(.shiftTab)),
            ("key", "btab", .key(.shiftTab)), ("key", "ctrl-u", .key(.ctrlU)), ("key", "c-u", .key(.ctrlU)),
            ("key", "5", .key(.five)), ("key", "ctrl-c", .usage(.keyUsage)), ("key", "c-c", .usage(.keyUsage)),
            ("key", "up down", .usage(.keyUsage)), ("key", "", .usage(.keyUsage)), ("key", "0", .usage(.keyUsage)),
            ("rename", "a\n  b", .rename("a b")), ("rename", "  ", .usage(.renameUsage)),
            ("rename", "a\u{0007}b", .usage(.renameControl)), ("rename", "a\u{001C}b", .usage(.renameControl)),
            ("rename", "\u{00A0}a\u{3000}b\u{00A0}", .rename("a b")),
            ("rename", "a\u{0301}  b", .rename("a\u{0301} b")),
            ("key", "\u{00A0}up\u{3000}", .key(.up)),
            ("key", "\u{001C}up\u{001C}", .usage(.keyUsage)),
            ("rename", String(repeating: "a", count: 64), .rename(String(repeating: "a", count: 64))),
            ("rename", String(repeating: "a", count: 65), .usage(.renameLong)),
            ("rename", "émoji 👨‍👩‍👧", .rename("émoji 👨‍👩‍👧")),
            ("now", "", .usage(.nowUsage)), ("now", "   ", .usage(.nowUsage)),
            ("now", "\n\nhi", .now(["hi"])), ("now", "a\nb", .now(["a", "b"])),
            ("now", "/compact", .usage(.nowCommand)), ("now", "  !ls", .usage(.nowCommand)),
            ("now", "a\u{0007}", .usage(.nowControl)), ("now", "ends\\", .now(["ends\\ "])),
            ("now", "émoji 👨‍👩‍👧", .now(["émoji 👨‍👩‍👧"])),
        ]
        check("commands parse table has 15 or more rows", expects.count >= 15, "\(expects.count)")
        for (name, args, want) in expects {
            let got = TopicCommand.parse(name: name, args: args)
            check("parse \(name) \(args.debugDescription)", got == want, "\(got)")
        }

        let keyTable: [CommandKey: (String, String, String)] = [
            .enter: ("Enter", "Enter", "\r"), .esc: ("Esc", "Escape", "\u{1b}"),
            .tab: ("Tab", "Tab", "\t"), .shiftTab: ("Shift-Tab", "BTab", "\u{1b}[Z"),
            .up: ("Up", "Up", "\u{1b}[A"), .down: ("Down", "Down", "\u{1b}[B"),
            .left: ("Left", "Left", "\u{1b}[D"), .right: ("Right", "Right", "\u{1b}[C"),
            .space: ("Space", "Space", " "), .ctrlU: ("Ctrl-U", "C-u", "\u{15}"),
            .ctrlC: ("Ctrl-C", "C-c", "\u{03}"),
            .one: ("1", "1", "1"), .two: ("2", "2", "2"), .three: ("3", "3", "3"),
            .four: ("4", "4", "4"), .five: ("5", "5", "5"), .six: ("6", "6", "6"),
            .seven: ("7", "7", "7"), .eight: ("8", "8", "8"), .nine: ("9", "9", "9"),
        ]
        check("every CommandKey has a table row", keyTable.count == CommandKey.allCases.count,
              "\(keyTable.count) of \(CommandKey.allCases.count)")
        for key in CommandKey.allCases {
            guard let want = keyTable[key] else { check("key \(key.rawValue) in table", false); continue }
            check("key \(key.rawValue) label, tmux, bytes",
                  key.label == want.0 && key.tmux == want.1 && key.bytes == want.2,
                  "\(key.label) \(key.tmux) \(key.bytes.debugDescription)")
        }

        typealias DecisionCase = (TopicCommand, CommandState, CommandAction)
        let decisions: [DecisionCase] = [
            (.general("list"), CommandState(gate: GateState(phase: .done)), .notYet),
            (.usage(.keyUsage), CommandState(gate: GateState(phase: .ended)), .reply(.keyUsage)),
            (.screen, CommandState(gate: GateState(phase: .ended)), .reply(.ended)),
            (.screen, CommandState(gate: GateState(phase: .done, topicOpen: false)), .reply(.ended)),
            (.esc, CommandState(host: .local, age: 121), .reply(.stale)),
            (.esc, CommandState(host: .local, age: 120), .key(.esc)),
            (.esc, CommandState(host: .local, age: nil), .key(.esc)),
            (.kill, CommandState(host: .local), .reply(.killLocal)),
            (.kill, CommandState(host: .remote, age: 121), .reply(.stale)),
            (.kill, CommandState(host: .remote), .confirmKill),
            (.screen, CommandState(gate: GateState(phase: .done, terminal: false)), .reply(.readOnly)),
            (.rename("n"), CommandState(gate: GateState(phase: .done, terminal: false)), .rename("n")),
            (.status, CommandState(gate: GateState(phase: .done, terminal: false)), .status),
            (.screen, CommandState(gate: GateState(phase: .working)), .screen),
            (.screen, CommandState(gate: GateState(phase: .working, ask: true)), .screen),
            (.esc, CommandState(gate: GateState(phase: .working)), .key(.esc)),
            (.interrupt, CommandState(gate: GateState(phase: .working)), .key(.ctrlC)),
            (.interrupt, CommandState(gate: GateState(phase: .working), interrupted: true), .key(.esc)),
            (.interrupt, CommandState(gate: GateState(phase: .thinking)), .key(.ctrlC)),
            (.interrupt, CommandState(gate: GateState(phase: .compacting)), .key(.ctrlC)),
            (.interrupt, CommandState(gate: GateState(phase: .done)), .key(.esc)),
            (.interrupt, CommandState(gate: GateState(phase: .waiting)), .key(.esc)),
            (.key(.down), CommandState(gate: GateState(phase: .permission, ask: true)), .key(.down)),
            (.rename("n"), CommandState(gate: GateState(phase: .working)), .rename("n")),
            (.status, CommandState(gate: GateState(phase: .ended)), .reply(.ended)),
            (.status, CommandState(gate: GateState(phase: .done)), .status),
            (.now(["hi"]), CommandState(gate: GateState(phase: .working)), .now(["hi"])),
            (.now(["hi"]), CommandState(gate: GateState(phase: .done)), .now(["hi"])),
            (.now(["hi"]), CommandState(gate: GateState(phase: .permission)), .reply(.nowDialog)),
            (.now(["hi"]), CommandState(gate: GateState(phase: .done, ask: true)), .reply(.nowDialog)),
            (.now(["hi"]), CommandState(gate: GateState(phase: .working, terminal: false)), .reply(.readOnly)),
            (.now(["hi"]), CommandState(host: .local, age: 121), .reply(.stale)),
            (.now(["hi"]), CommandState(host: .remote, age: 120), .now(["hi"])),
        ]
        check("decision table has 20 or more rows", decisions.count >= 20, "\(decisions.count)")
        for (command, state, want) in decisions {
            let got = CommandPlan.decide(command, state)
            check("decision \(command) \(state.gate.phase.rawValue) \(state.host.rawValue)", got == want, "\(got)")
        }

        let byName = Dictionary(uniqueKeysWithValues: screenCases.map { ($0.name, $0) })
        let literals: [(String, String)] = [
            ("empty-box-suggestion",
             "80x24\n<pre>header\n──────────\n❯\n──────────\n ? for shortcuts</pre>"),
            ("draft-kept", "120x30\n<pre>──────────\n❯ hello world\n──────────</pre>"),
            ("faint-outside-box", "80x24\n<pre>dim\n──────────\n❯\n──────────</pre>"),
            ("trailing-blanks", "80x24\n<pre>one\ntwo</pre>"),
            ("html-escape", "40x10\n<pre>a &lt;b&gt; &amp; c</pre>"),
        ]
        for (name, want) in literals {
            guard let screen = byName[name] else { check("screen case \(name) exists", false); continue }
            let got = ScreenText.render(rows: screen.cells, columns: screen.columns, height: screen.height)
            check("screen literal \(name)", got == want, "\(got)")
        }
        if let blank = byName["all-blank"] {
            let got = ScreenText.render(rows: blank.cells, columns: 80, height: 24)
            check("screen empty body is (blank)", got == "80x24\n<pre>(blank)</pre>", got)
        }
        for screen in screenCases {
            let got = ScreenText.render(rows: screen.cells, columns: screen.columns, height: screen.height)
            check("screen \(screen.name) has the pre header",
                  got.hasPrefix("\(screen.columns)x\(screen.height)\n<pre>") && got.hasSuffix("</pre>"), got)
        }
        check("no reply text has a long dash", !CommandReply.allCases.contains { $0.text?.contains("\u{2014}") == true })
    }

    private static func commandDir(_ name: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vj-selftest-command-\(name)-\(UUID().uuidString.prefix(6))")
    }

    private static func checkCommandBridge() async {
        let dir = commandDir("bridge")
        defer { try? FileManager.default.removeItem(at: dir) }
        let rig = CommandRig(dir: dir)
        rig.apply(.stop(lastAssistantMessage: "Ready."))

        await rig.command("screen", "ignored", messageId: 40)
        let screens = rig.replies()
        check("bridge: /screen posts HTML replying to the command, silent",
              rig.terminal.screens.count == 1 && screens.count == 1 && screens.first?.to == 40
                  && screens.first?.html == true && screens.first?.silent == true
                  && screens.first?.text == "80x24\n<pre>screen</pre>", "\(screens)")
        if let call = screens.first?.op.calls(chatId: -100).first {
            let fields = (try? JSONSerialization.jsonObject(with: call.body)) as? [String: Any] ?? [:]
            let reply = fields["reply_parameters"] as? [String: Any] ?? [:]
            check("bridge: /screen call carries reply_parameters and HTML",
                  call.method == "sendMessage" && reply["message_id"] as? Int == 40
                      && reply["allow_sending_without_reply"] as? Bool == true
                      && fields["parse_mode"] as? String == "HTML"
                      && fields["disable_notification"] as? Bool == true,
                  "\(fields)")
        }
        _ = rig.replies()

        await rig.command("esc", messageId: 41)
        check("bridge: /esc types Escape and reacts with eyes",
              rig.terminal.keys.last?.1 == .esc && rig.terminal.keys.last?.0 != nil
                  && rig.reactions() == [41], "\(rig.terminal.keys)")

        rig.apply(.preToolUse(SelfTest.tool("Bash")))
        await rig.command("interrupt", messageId: 42)
        check("bridge: /interrupt while working types Ctrl-C and reacts",
              rig.terminal.keys.last?.1 == .ctrlC && rig.reactions() == [42])
        await rig.command("interrupt", messageId: 54)
        check("bridge: a second /interrupt in the same phase types Escape",
              rig.terminal.keys.last?.1 == .esc && rig.reactions() == [54])
        rig.apply(.stop(lastAssistantMessage: "Done."))
        await rig.command("interrupt", messageId: 43)
        check("bridge: /interrupt while done types Escape and reacts",
              rig.terminal.keys.last?.1 == .esc && rig.reactions() == [43])
        rig.apply(.preToolUse(SelfTest.tool("Bash")))
        await rig.command("interrupt", messageId: 55)
        check("bridge: /interrupt types Ctrl-C again after the phase changes",
              rig.terminal.keys.last?.1 == .ctrlC && rig.reactions() == [55])

        let beforeBogus = rig.terminal.keys.count
        await rig.command("key", "bogus", messageId: 44)
        let bogus = rig.replies()
        check("bridge: /key bogus replies the usage and types nothing",
              bogus.map(\.text) == [CommandReply.keyUsage.text] && bogus.first?.to == 44
                  && rig.terminal.keys.count == beforeBogus, "\(bogus)")

        await rig.command("key", "up", messageId: 45)
        check("bridge: /key up types Up and reacts",
              rig.terminal.keys.last?.1 == .up && rig.reactions() == [45])

        await rig.command("kill", messageId: 46)
        check("bridge: /kill on the Local Machine replies kill_local and reacts nothing",
              rig.replies().map(\.text) == [CommandReply.killLocal.text] && rig.reactions().isEmpty)

        await rig.command("rename", "S43 name", messageId: 47)
        let custom = rig.store.names.session(NameKey.hook(host: SessionKey.local, sessionId: rig.sid))
        let afterRename = rig.recorder.take()
        let renameOps = afterRename.compactMap { op -> String? in
            if case .rename(_, _, let title, _) = op { return title } else { return nil }
        }
        check("bridge: /rename sets the hook key name and reconciles one rename with it",
              custom == "S43 name" && renameOps.count == 1 && renameOps.first?.hasSuffix("S43 name") == true
                  && afterRename.contains { if case .notice(_, _, 47, .delivered, _) = $0 { true } else { false } },
              "\(custom ?? "nil") \(renameOps)")

        let live = rig.store.live.records[rig.key]
        let statusWant = live.map {
            TopicStatus.text(for: $0, usage: nil, readOnly: TopicStatus.readOnly($0), now: rig.now)
        } ?? ""
        await rig.command("status", messageId: 48)
        let status = rig.replies()
        check("bridge: /status replies the status text plain and silent",
              status.map(\.text) == [statusWant] && !statusWant.isEmpty && status.first?.html == false
                  && status.first?.silent == true && status.first?.to == 48, "\(status) vs \(statusWant)")

        let ended = CommandRig(dir: commandDir("ended"))
        defer { try? FileManager.default.removeItem(at: ended.dir) }
        ended.apply(.sessionEnd(reason: "other"))
        let endedKeys = ended.terminal.keys.count
        await ended.command("esc", messageId: 49)
        check("bridge: a command in an ended session replies ended and types nothing",
              ended.replies().map(\.text) == [CommandReply.ended.text]
                  && ended.terminal.keys.count == endedKeys, "\(ended.replies())")

        let fresh = CommandRig(dir: commandDir("noiterm"), iterm: nil)
        defer { try? FileManager.default.removeItem(at: fresh.dir) }
        fresh.apply(.stop(lastAssistantMessage: "Done."))
        await fresh.command("screen", messageId: 50)
        check("bridge: a session with no iTerm2 place replies read_only",
              fresh.replies().map(\.text) == [CommandReply.readOnly.text], "\(fresh.replies())")
        check("bridge: read_only never reads the terminal", fresh.terminal.screens.isEmpty)

        rig.terminal.keyResult = false
        await rig.command("esc", messageId: 51)
        check("bridge: a failed key replies terminal_failed",
              rig.replies().map(\.text) == [CommandReply.terminalFailed.text])
        rig.terminal.keyResult = true
        rig.terminal.screenHTML = nil
        await rig.command("screen", messageId: 52)
        check("bridge: a failed screen replies terminal_failed",
              rig.replies().map(\.text) == [CommandReply.terminalFailed.text])

        let keysBefore = rig.terminal.keys.count
        await rig.command("esc", messageId: 53, sentAt: Int(rig.now.timeIntervalSince1970) - 121)
        check("bridge: an esc 121 s old replies stale and types nothing",
              rig.replies().map(\.text) == [CommandReply.stale.text] && rig.terminal.keys.count == keysBefore)

        let rig2 = CommandRig(dir: commandDir("queued"))
        defer { try? FileManager.default.removeItem(at: rig2.dir) }
        rig2.apply(.preToolUse(SelfTest.tool("Bash")))
        rig2.bridge.prompt(thread: 55, messageId: 70, text: "queued prompt")
        let pendingFile = rig2.dir.appendingPathComponent(PendingPersistence.fileName)
        let before = (try? String(contentsOf: pendingFile, encoding: .utf8)) ?? ""
        await rig2.command("esc", messageId: 71)
        let after = (try? String(contentsOf: pendingFile, encoding: .utf8)) ?? ""
        check("bridge: /esc interrupting a turn sends the queued prompt and drops its saved ref",
              before.contains("\"messageId\":70") && !after.contains("\"messageId\":70")
                  && rig2.terminal.keys.last?.1 == .esc && rig2.deliveries.ids == [70],
              "\(before) | \(after)")

        let nowRig = CommandRig(dir: commandDir("now-busy"))
        defer { try? FileManager.default.removeItem(at: nowRig.dir) }
        nowRig.apply(.preToolUse(SelfTest.tool("Bash")))
        nowRig.bridge.prompt(thread: 55, messageId: 80, text: "PROMPT-SENTINEL waiting")
        _ = nowRig.notices()
        let refsBefore = nowRig.pendingFile
        nowRig.terminal.nowOutcomes = [.deliveredBusy]
        await nowRig.command("now", "steer", messageId: 81)
        check("bridge: a busy /now types through and reacts",
              nowRig.terminal.nowCalls.count == 1 && nowRig.terminal.nowCalls.first?.1 == ["steer"]
                  && nowRig.reactions() == [81], "\(nowRig.terminal.nowCalls)")
        check("bridge: a busy /now leaves the queued prompt refs alone", nowRig.pendingFile == refsBefore)
        nowRig.apply(.userPromptSubmit(prompt: "steer"))
        check("bridge: the steered prompt's echo posts nothing", nowRig.echoes() == 0)
        nowRig.apply(.stop(lastAssistantMessage: "Done."))
        check("bridge: the steered turn's reply answers the /now message", nowRig.answers() == ["81"],
              "\(nowRig.answers())")

        let nowIdle = CommandRig(dir: commandDir("now-idle"))
        defer { try? FileManager.default.removeItem(at: nowIdle.dir) }
        nowIdle.apply(.stop(lastAssistantMessage: "Ready."))
        nowIdle.terminal.nowOutcomes = [.deliveredIdle]
        await nowIdle.command("now", "hello", messageId: 82)
        check("bridge: an idle /now types and reacts",
              nowIdle.terminal.nowCalls.first?.1 == ["hello"] && nowIdle.reactions() == [82])
        nowIdle.bridge.prompt(thread: 55, messageId: 83, text: "PROMPT-SENTINEL right after")
        check("bridge: a prompt right after an idle /now is queued",
              nowIdle.notices().map { "\($0.0) \($0.1.rawValue)" } == ["83 queued"],
              "\(nowIdle.notices())")

        let nowDraft = CommandRig(dir: commandDir("now-draft"))
        defer { try? FileManager.default.removeItem(at: nowDraft.dir) }
        nowDraft.apply(.stop(lastAssistantMessage: "Ready."))
        nowDraft.terminal.nowOutcomes = [.draft]
        await nowDraft.command("now", "x", messageId: 84)
        let draftNotices = nowDraft.notices()
        check("bridge: /now on a draft marks the command with a dove and sends no text",
              draftNotices.map { "\($0.0) \($0.1.rawValue)" } == ["84 held_draft"]
                  && draftNotices.allSatisfy { $0.1.reaction == "\u{1F54A}" }
                  && nowDraft.terminal.nowCalls.count == 1, "\(draftNotices)")
        nowDraft.terminal.nowOutcomes = [.partial]
        await nowDraft.command("now", "x", messageId: 85)
        let partial = nowDraft.replies()
        check("bridge: /now partial is not silent",
              partial.map(\.text) == [CommandReply.nowPartial.text] && partial.first?.silent == false)

        let nowAsk = CommandRig(dir: commandDir("now-ask"))
        defer { try? FileManager.default.removeItem(at: nowAsk.dir) }
        nowAsk.apply(.stop(lastAssistantMessage: "Ready."))
        nowAsk.store.apply(SelfTest.hook(.permissionRequest(SelfTest.tool("Bash"), suggestions: []),
                                         session: nowAsk.sid, host: nil, pane: nil, iterm: nowAsk.hookIterm))
        _ = nowAsk.replies()
        await nowAsk.command("now", "x", messageId: 86)
        let askNotices = nowAsk.notices()
        check("bridge: /now with an ask pending marks the command with a thinking face and reads no box",
              askNotices.map { "\($0.0) \($0.1.rawValue)" } == ["86 held_dialog"]
                  && askNotices.allSatisfy { $0.1.reaction == "\u{1F914}" }
                  && nowAsk.terminal.nowCalls.isEmpty, "\(askNotices)")

        let nowEnded = CommandRig(dir: commandDir("now-ended"))
        defer { try? FileManager.default.removeItem(at: nowEnded.dir) }
        nowEnded.apply(.sessionEnd(reason: "other"))
        await nowEnded.command("now", "x", messageId: 87)
        check("bridge: /now in an ended session replies ended and types nothing",
              nowEnded.replies().map(\.text) == [CommandReply.ended.text]
                  && nowEnded.terminal.nowCalls.isEmpty)
        let nowReadOnly = CommandRig(dir: commandDir("now-ro"), iterm: nil)
        defer { try? FileManager.default.removeItem(at: nowReadOnly.dir) }
        nowReadOnly.apply(.stop(lastAssistantMessage: "Ready."))
        await nowReadOnly.command("now", "x", messageId: 88)
        check("bridge: /now with no iTerm2 place replies read_only",
              nowReadOnly.replies().map(\.text) == [CommandReply.readOnly.text]
                  && nowReadOnly.terminal.nowCalls.isEmpty)
        nowIdle.terminal.nowOutcomes = [.failed]
        let idleCalls = nowIdle.terminal.nowCalls.count
        await nowIdle.command("now", "x", messageId: 89, sentAt: Int(nowIdle.now.timeIntervalSince1970) - 121)
        check("bridge: a stale /now replies stale and types nothing",
              nowIdle.replies().map(\.text) == [CommandReply.stale.text]
                  && nowIdle.terminal.nowCalls.count == idleCalls)
        await nowIdle.command("now", "/compact", messageId: 90)
        check("bridge: /now /compact replies now_command and types nothing",
              nowIdle.replies().map(\.text) == [CommandReply.nowCommand.text]
                  && nowIdle.terminal.nowCalls.count == idleCalls)
        await nowIdle.command("now", "", messageId: 91)
        check("bridge: /now alone replies now_usage and types nothing",
              nowIdle.replies().map(\.text) == [CommandReply.nowUsage.text]
                  && nowIdle.terminal.nowCalls.count == idleCalls)
        nowIdle.terminal.nowOutcomes = [.failed]
        await nowIdle.command("now", "x", messageId: 92)
        check("bridge: a failed /now read replies terminal_failed once",
              nowIdle.replies().map(\.text) == [CommandReply.terminalFailed.text]
                  && nowIdle.terminal.nowCalls.count == idleCalls + 1)
        check("bridge: no /now text reaches the log",
              !nowRig.log.all.contains { $0.contains("steer") }
                  && !nowIdle.log.all.contains { $0.contains("PROMPT-SENTINEL") }
                  && !nowIdle.log.all.contains { $0.contains("compact") })
        check("bridge: no command args reach the log", !rig.log.all.contains { $0.contains("S43 name") }
                  && !rig.log.all.contains { $0.contains("bogus") } && !rig.log.all.contains { $0.contains("queued prompt") },
              rig.log.all.joined(separator: "|"))
    }

    private static func checkCommandPoller() async {
        let update = #"{"update_id":1001,"message":{"message_id":11,"is_topic_message":true,"message_thread_id":55,"chat":{"id":-100,"type":"supergroup"},"from":{"id":263847120},"text":"/screen","date":1800000000}}"#
        let box = CommandBox()
        let wire = CommandPollWire(updates: "[\(update)]")
        let queue = TelegramBotQueue(client: wire.client)
        let dir = commandDir("poll")
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = await TelegramPoller.pollOnce(client: wire.client,
                                          config: TelegramPollSettings(token: "424242:VJ-FAKE-TG-TOKEN", chatId: -100,
                                                                       allowlist: TelegramAllowlist([.id(263847120)]),
                                                                       pins: [:], base: URL(string: "http://127.0.0.1:8765")!),
                                          queue: queue, offsetURL: dir.appendingPathComponent("offset"),
                                          botUsername: "vjbot", log: { _ in }, onPin: { _ in },
                                          onCommand: { thread, messageId, name, args, sentAt in
                                              box.add((thread, messageId, name, args, sentAt))
                                          }, drain: true)
        let got = box.all
        check("poller: a topic command calls onCommand with its thread, message, name, args, and date",
              got.count == 1 && got.first?.0 == 55 && got.first?.1 == 11 && got.first?.2 == "screen"
                  && got.first?.3 == "" && got.first?.4 == 1_800_000_000 && wire.texts.isEmpty, "\(got) \(wire.texts)")

        let nilWire = CommandPollWire(updates: "[\(update)]")
        let nilQueue = TelegramBotQueue(client: nilWire.client)
        _ = await TelegramPoller.pollOnce(client: nilWire.client,
                                          config: TelegramPollSettings(token: "424242:VJ-FAKE-TG-TOKEN", chatId: -100,
                                                                       allowlist: TelegramAllowlist([.id(263847120)]),
                                                                       pins: [:], base: URL(string: "http://127.0.0.1:8765")!),
                                          queue: nilQueue, offsetURL: dir.appendingPathComponent("offset2"),
                                          botUsername: "vjbot", log: { _ in }, onPin: { _ in }, drain: true)
        check("poller: with no command handler a topic command still replies Not yet",
              nilWire.texts == [CommandReply.notYet.text], "\(nilWire.texts)")

        let general = #"{"update_id":1002,"message":{"message_id":12,"chat":{"id":-100,"type":"supergroup"},"from":{"id":263847120},"text":"/screen","date":1800000000}}"#
        let generalBox = CommandBox()
        let generalWire = CommandPollWire(updates: "[\(general)]")
        let generalQueue = TelegramBotQueue(client: generalWire.client)
        _ = await TelegramPoller.pollOnce(client: generalWire.client,
                                          config: TelegramPollSettings(token: "424242:VJ-FAKE-TG-TOKEN", chatId: -100,
                                                                       allowlist: TelegramAllowlist([.id(263847120)]),
                                                                       pins: [:], base: URL(string: "http://127.0.0.1:8765")!),
                                          queue: generalQueue, offsetURL: dir.appendingPathComponent("offset3"),
                                          botUsername: "vjbot", log: { _ in }, onPin: { _ in },
                                          onCommand: { thread, messageId, name, args, sentAt in
                                              generalBox.add((thread, messageId, name, args, sentAt))
                                          }, drain: true)
        check("poller: a General command keeps Not yet and skips onCommand",
              generalBox.all.isEmpty && generalWire.texts == [CommandReply.notYet.text],
              "\(generalBox.all) \(generalWire.texts)")
    }
}
