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

@MainActor private final class FakeCommandTerminal: MacCommandTerminalProtocol {
    var screenHTML: String? = "80x24\n<pre>screen</pre>"
    var keyResult = true
    private(set) var screens: [SessionPlace?] = []
    private(set) var keys: [(SessionPlace?, CommandKey)] = []

    func screen(place: SessionPlace?) -> String? {
        screens.append(place)
        return screenHTML
    }

    func key(place: SessionPlace?, key: CommandKey) -> Bool {
        keys.append((place, key))
        return keyResult
    }
}

/// A store and bridge with a fake iTerm2 terminal and one session's topic settled in thread 55.
@MainActor private final class CommandRig {
    let store = SessionStore(engine: Engine(path: "/nonexistent"))
    let recorder = CommandTransport()
    let log = CommandLog()
    let terminal = FakeCommandTerminal()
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
        bridge = TelegramBridge(store: store, supportDir: dir, isEnabled: { true }, transport: recorder,
                                clock: { now }, terminal: terminal, log: { log.append($0) })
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
        "/compact", "/list", "/new host ~/x",
    ]

    private static let parseCases: [(String, String)] = {
        var cases: [(String, String)] = [
            ("screen", "ignored"), ("esc", "x"), ("interrupt", "x"), ("kill", "x"), ("status", "x"),
            ("rename", ""), ("rename", "   "), ("rename", "a\n  b"),
            ("rename", String(repeating: "a", count: 64)),
            ("rename", String(repeating: "a", count: 65)),
            ("rename", "émoji 👨‍👩‍👧"),
            ("list", ""), ("new", ""),
        ]
        for key in CommandKey.allCases { cases.append(("key", key.rawValue)) }
        for word in ["return", "escape", "btab", "s-tab", "c-u", "ctrl-c", "c-c", "Enter", "ENTER", "0", "10",
                     "up down", ""] {
            cases.append(("key", word))
        }
        return cases
    }()

    private static let topicCommandCases: [(String, TopicCommand)] = [
        ("screen", .screen), ("esc", .esc), ("interrupt", .interrupt), ("key", .key(.up)),
        ("rename", .rename("name")), ("kill", .kill), ("status", .status),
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
        let action = actionJSON(CommandPlan.decide(command, state))
        for (key, value) in action { row[key] = value }
        return row
    }

    private static func decisionGrid() -> [[String: Any]] {
        var rows: [[String: Any]] = []
        for (_, command) in topicCommandCases {
            for phase in PromptPhase.allCases {
                for ask in [false, true] {
                    for host in [CommandHost.mac, .vm] {
                        rows.append(decisionRow(command, CommandState(gate: GateState(phase: phase, ask: ask),
                                                                      host: host)))
                    }
                }
            }
        }
        for (_, command) in [topicCommandCases[1], topicCommandCases[6]] {
            for host in [CommandHost.mac, .vm] {
                rows.append(decisionRow(command, CommandState(gate: GateState(phase: .done, topicOpen: false),
                                                              host: host)))
                rows.append(decisionRow(command, CommandState(gate: GateState(phase: .done, terminal: false),
                                                              host: host)))
                for age in [120, 121] {
                    rows.append(decisionRow(command, CommandState(gate: GateState(phase: .done), host: host,
                                                                   age: age)))
                }
            }
        }
        return rows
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
        let replies = Dictionary(uniqueKeysWithValues: CommandReply.allCases.map { ($0.rawValue, $0.text) })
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
            ("rename", String(repeating: "a", count: 64), .rename(String(repeating: "a", count: 64))),
            ("rename", String(repeating: "a", count: 65), .usage(.renameLong)),
            ("rename", "émoji 👨‍👩‍👧", .rename("émoji 👨‍👩‍👧")),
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
            (.esc, CommandState(host: .mac, age: 121), .reply(.stale)),
            (.esc, CommandState(host: .mac, age: 120), .key(.esc)),
            (.esc, CommandState(host: .mac, age: nil), .key(.esc)),
            (.kill, CommandState(host: .mac), .reply(.killMac)),
            (.kill, CommandState(host: .vm, age: 121), .reply(.stale)),
            (.kill, CommandState(host: .vm), .confirmKill),
            (.screen, CommandState(gate: GateState(phase: .done, terminal: false)), .reply(.readOnly)),
            (.rename("n"), CommandState(gate: GateState(phase: .done, terminal: false)), .rename("n")),
            (.status, CommandState(gate: GateState(phase: .done, terminal: false)), .status),
            (.screen, CommandState(gate: GateState(phase: .working)), .screen),
            (.screen, CommandState(gate: GateState(phase: .working, ask: true)), .screen),
            (.esc, CommandState(gate: GateState(phase: .working)), .key(.esc)),
            (.interrupt, CommandState(gate: GateState(phase: .working)), .key(.ctrlC)),
            (.interrupt, CommandState(gate: GateState(phase: .thinking)), .key(.ctrlC)),
            (.interrupt, CommandState(gate: GateState(phase: .compacting)), .key(.ctrlC)),
            (.interrupt, CommandState(gate: GateState(phase: .done)), .key(.esc)),
            (.interrupt, CommandState(gate: GateState(phase: .waiting)), .key(.esc)),
            (.key(.down), CommandState(gate: GateState(phase: .permission, ask: true)), .key(.down)),
            (.rename("n"), CommandState(gate: GateState(phase: .working)), .rename("n")),
            (.status, CommandState(gate: GateState(phase: .ended)), .reply(.ended)),
            (.status, CommandState(gate: GateState(phase: .done)), .status),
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
        check("no reply text has a long dash", !CommandReply.allCases.contains { $0.text.contains("\u{2014}") })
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
        rig.apply(.stop(lastAssistantMessage: "Done."))
        await rig.command("interrupt", messageId: 43)
        check("bridge: /interrupt while done types Escape and reacts",
              rig.terminal.keys.last?.1 == .esc && rig.reactions() == [43])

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
        check("bridge: /kill on the Mac replies kill_mac and reacts nothing",
              rig.replies().map(\.text) == [CommandReply.killMac.text] && rig.reactions().isEmpty)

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
        check("bridge: a queued prompt stays queued after /esc",
              before.contains("\"messageId\":70") && before == after && rig2.terminal.keys.last?.1 == .esc,
              "\(before) | \(after)")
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
