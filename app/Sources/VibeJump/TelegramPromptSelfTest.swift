import Combine
import Foundation

private final class PromptTransport: TopicTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [TopicOp] = []

    func send(_ op: TopicOp, completion: @escaping @Sendable (TelegramResult) -> Void) {
        lock.withLock { recorded.append(op) }
    }

    func take() -> [TopicOp] { lock.withLock { defer { recorded = [] }; return recorded } }
}

@MainActor private final class Deliveries {
    var next: PromptOutcome = .delivered
    var lines: [[String]] = []
}

/// A store and bridge wired as TelegramRuntime wires them, with one session's topic settled in thread 55.
@MainActor private final class PromptRig {
    let store = SessionStore(engine: Engine(path: "/nonexistent"))
    let recorder = PromptTransport()
    let log = TopicLogRecorder()
    let deliveries = Deliveries()
    let dir: URL
    let bridge: TelegramBridge
    let sid = "b6f2544e-fb61-4cc9-811d-6f6f217ab16b"
    var key: SessionKey { SessionKey(host: SessionKey.local, sessionId: sid) }
    private var sink: AnyCancellable?

    init(dir: URL, delivering: Bool = true) {
        self.dir = dir
        let log = self.log
        let deliveries = self.deliveries
        bridge = delivering
            ? TelegramBridge(store: store, supportDir: dir, isEnabled: { true }, transport: recorder,
                             delivery: { _, lines in deliveries.lines.append(lines); return deliveries.next },
                             log: { log.append($0) })
            : TelegramBridge(store: store, supportDir: dir, isEnabled: { true }, transport: recorder,
                             log: { log.append($0) })
        bridge.start()
        sink = store.changeFeed.sink { [bridge] change in MainActor.assumeIsolated { bridge.handle(change) } }
        apply(.sessionStart(source: "startup"))
        for reply in [TelegramReply(threadId: 55), TelegramReply(messageId: 98), TelegramReply(messageId: 99), TelegramReply()] {
            for op in recorder.take() { bridge.finish(op, .ok(reply)) }
        }
    }

    func apply(_ kind: HookEventKind) {
        store.apply(SelfTest.hook(kind, session: sid, host: nil, pane: nil, iterm: "w0t0p0:X"))
    }

    /// The prompt replies sent since the last call, as (reply to, reply).
    func notices() -> [(Int, PromptReply)] {
        recorder.take().compactMap { if case .notice(_, _, let to, let reply, _) = $0 { (to, reply) } else { nil } }
    }

    func echoes() -> Int {
        recorder.take().filter {
            if case .postMessage(_, _, let post) = $0 { post.parts.first?.hasPrefix(PromptEchoes.echoHeader) == true } else { false }
        }.count
    }

    var pendingFile: String {
        (try? String(contentsOf: dir.appendingPathComponent(PendingPersistence.fileName), encoding: .utf8)) ?? ""
    }
}

/// A golden queue step. Python replays the same steps against prompts.py and compares the actions and refs.
private enum PromptStep {
    case state(TimeInterval, PromptPhase, ask: Bool = false, open: Bool = true, terminal: Bool = true)
    case prompt(TimeInterval, Int, String)
    case settle(TimeInterval, Int, PromptOutcome)
    case tick(TimeInterval)
}

private struct PromptScenario {
    let name: String
    let steps: [PromptStep]
}

extension SelfTest {
    private static let promptTexts: [(String, PromptVerdict)] = [
        ("hello", .prompt(lines: ["hello"])),
        ("two\nlines", .prompt(lines: ["two", "lines"])),
        ("line\n/mid\n!mid", .prompt(lines: ["line", "/mid", "!mid"])),
        ("trailing\n", .prompt(lines: ["trailing", ""])),
        ("quote \"x\" and $(date)", .prompt(lines: ["quote \"x\" and $(date)"])),
        ("émoji 👨‍👩‍👧", .prompt(lines: ["émoji 👨‍👩‍👧"])),
        ("\u{a0}/x", .prompt(lines: ["\u{a0}/x"])),
        ("/compact", .command),
        ("  /status", .command),
        ("!ls", .command),
        ("\n!x", .command),
        ("a\tb", .control),
        ("a\u{1b}[2Jb", .control),
        ("a\rb", .control),
        ("/a\u{1b}", .command),
        ("   ", .blank),
        ("\n", .blank),
        (" \n \n", .blank),
    ]

    private static let promptScenarios: [PromptScenario] = [
        PromptScenario(name: "fifo", steps: [
            .state(0, .done),
            .prompt(1, 101, "first"),
            .settle(1, 101, .delivered),
            .prompt(2, 102, "second"),
            .prompt(3, 103, "third\nwith two lines"),
            .state(4, .working),
            .state(5, .done),
            .settle(5, 102, .delivered),
            .state(6, .done),
            .state(7, .working),
            .state(8, .thinking),
            .state(9, .done),
            .settle(9, 103, .delivered),
        ]),
        PromptScenario(name: "dialog-between", steps: [
            .state(0, .working),
            .prompt(1, 201, "after the dialog"),
            .state(2, .permission, ask: true),
            .state(3, .working),
            .state(4, .done),
            .settle(4, 201, .heldDialog),
            .tick(10),
            .state(12, .done),
            .tick(14),
            .settle(14, 201, .delivered),
        ]),
        PromptScenario(name: "ended-drains", steps: [
            .state(0, .working),
            .prompt(1, 301, "one"),
            .prompt(1, 302, "two"),
            .state(2, .ended),
            .prompt(3, 303, "late"),
        ]),
        PromptScenario(name: "closed-topic", steps: [
            .state(0, .done, open: false),
            .prompt(1, 401, "into a closed topic"),
            .state(2, .done),
            .prompt(3, 402, "into the reopened topic"),
            .settle(3, 402, .delivered),
        ]),
        PromptScenario(name: "read-only", steps: [
            .state(0, .done, terminal: false),
            .prompt(1, 501, "no terminal"),
            .state(2, .working),
            .prompt(3, 502, "waits"),
            .state(4, .working, terminal: false),
        ]),
        PromptScenario(name: "refused", steps: [
            .state(0, .done),
            .prompt(1, 601, "/compact"),
            .prompt(1, 602, "  /status"),
            .prompt(1, 603, "!ls"),
            .prompt(1, 604, "a\tb"),
            .prompt(1, 605, "a\u{1b}[2Jb"),
            .prompt(1, 606, "a\rb"),
            .prompt(1, 607, "   "),
            .prompt(1, 608, "\n"),
            .prompt(1, 609, "\u{a0}/x"),
            .settle(1, 609, .ready),
        ]),
        PromptScenario(name: "ready-not-yet", steps: [
            .state(0, .working),
            .prompt(1, 701, "first"),
            .prompt(1, 702, "second"),
            .state(2, .done),
            .settle(2, 701, .ready),
            .settle(2, 702, .ready),
            .state(3, .starting),
            .prompt(4, 703, "a fresh session"),
            .settle(4, 703, .ready),
        ]),
        PromptScenario(name: "held-told-once", steps: [
            .state(0, .done),
            .prompt(0, 801, "draft in the way"),
            .settle(0, 801, .heldDraft),
            .tick(9),
            .tick(10),
            .settle(10, 801, .heldCleared),
            .tick(20),
            .settle(20, 801, .delivered),
            .state(21, .working),
            .prompt(21, 802, "next"),
            .state(22, .done),
            .state(23, .ended),
            .settle(23, 802, .heldBusy),
        ]),
        PromptScenario(name: "wait-move", steps: [
            .state(0, .waiting),
            .prompt(1, 901, "first"),
            .settle(1, 901, .delivered),
            .prompt(2, 902, "second"),
            .state(3, .waiting),
            .tick(30),
            .state(31, .permission, ask: true),
            .state(32, .waiting),
            .settle(32, 902, .failed),
            .state(33, .done, ask: true),
            .prompt(34, 903, "behind an ask"),
            .state(35, .done),
            .settle(35, 903, .delivered),
        ]),
        PromptScenario(name: "ended-resets-wait-move", steps: [
            .state(0, .waiting),
            .prompt(1, 911, "last before the end"),
            .settle(1, 911, .delivered),
            .state(2, .ended),
            .state(3, .starting),
            .prompt(4, 912, "first after a resume"),
        ]),
    ]

    private static func actionJSON(_ action: PromptAction) -> [Any] {
        switch action {
        case .reply(let id, let reply): ["reply", id, reply.rawValue]
        case .dispatch(let id, let lines): ["dispatch", id, lines]
        }
    }

    /// Replays a scenario, returning each step's golden object with the actions and refs it produced.
    private static func replay(_ scenario: PromptScenario) -> (steps: [[String: Any]], actions: [[PromptAction]]) {
        var queue = PromptQueue()
        var steps: [[String: Any]] = []
        var all: [[PromptAction]] = []
        for step in scenario.steps {
            var object: [String: Any]
            let actions: [PromptAction]
            switch step {
            case .state(let now, let phase, let ask, let open, let terminal):
                actions = queue.setState(GateState(phase: phase, ask: ask, topicOpen: open, terminal: terminal), now: now)
                object = ["do": "state", "now": now, "phase": phase.rawValue, "ask": ask, "topic_open": open,
                          "terminal": terminal]
            case .prompt(let now, let id, let text):
                actions = queue.receive(id: id, text: text, now: now)
                object = ["do": "prompt", "now": now, "id": id, "text": text]
            case .settle(let now, let id, let outcome):
                actions = queue.settle(id: id, outcome: outcome, now: now)
                object = ["do": "settle", "now": now, "id": id, "outcome": outcome.rawValue]
            case .tick(let now):
                actions = queue.tick(now: now)
                object = ["do": "tick", "now": now]
            }
            object["expect"] = actions.map(actionJSON)
            object["refs"] = queue.refs
            steps.append(object)
            all.append(actions)
        }
        return (steps, all)
    }

    /// Writes bridge-golden/prompts/gate.json, the gate the VM bridge's prompts.py must reproduce.
    static func writePromptsGolden(to outDir: URL) {
        let replies = Dictionary(uniqueKeysWithValues: PromptReply.allCases.map {
            ($0.rawValue, ["text": $0.text, "silent": $0.silent] as [String: Any])
        })
        let texts: [[String: Any]] = promptTexts.map { text, _ in
            let verdict = PromptVerdict.of(text)
            var object: [String: Any] = ["text": text, "verdict": verdict.word]
            if case .prompt(let lines) = verdict { object["lines"] = lines }
            return object
        }
        var states: [GateState] = []
        for phase in PromptPhase.allCases {
            for ask in [false, true] { states.append(GateState(phase: phase, ask: ask)) }
        }
        for phase in [PromptPhase.done, .working] {
            states.append(GateState(phase: phase, topicOpen: false))
            states.append(GateState(phase: phase, terminal: false))
            states.append(GateState(phase: phase, topicOpen: false, terminal: false))
        }
        let decisions: [[String: Any]] = states.map {
            ["phase": $0.phase.rawValue, "ask": $0.ask, "topic_open": $0.topicOpen, "terminal": $0.terminal,
             "decision": GateDecision.decide($0).rawValue]
        }
        let queues: [[String: Any]] = promptScenarios.map { ["name": $0.name, "steps": replay($0).steps] }
        let document: [String: Any] = ["case": "gate", "retry_s": PromptQueue.retry, "replies": replies, "texts": texts,
                                       "decisions": decisions, "queues": queues]
        do {
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: document,
                                                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try (data + Data("\n".utf8)).write(to: outDir.appendingPathComponent("gate.json"), options: .atomic)
            check("bridge golden prompts gate (\(texts.count) texts, \(decisions.count) decisions, \(queues.count) queues)", true)
        } catch {
            check("bridge golden prompts gate", false, "\(error)")
        }
    }

    static func checkTelegramPrompts(samplesDir: URL) async {
        checkPromptVerdicts()
        checkPromptDecisions()
        checkPromptScenarios()
        checkPromptBoxFixtures(samplesDir: samplesDir)
        checkPendingKinds()
        await checkPromptBridge()
        await checkPromptBridgeRestart()
        checkPromptArchive()
    }

    /// The topic's close is still in flight here, so this proves the gate follows the view, not the record.
    private static func checkPromptArchive() {
        let dir = promptDir("archive")
        defer { try? FileManager.default.removeItem(at: dir) }
        let rig = PromptRig(dir: dir)
        rig.apply(.userPromptSubmit(prompt: "typed at the Mac"))
        rig.bridge.prompt(thread: 55, messageId: 70, text: "PROMPT-SENTINEL archived")
        _ = rig.notices()
        rig.store.archive(rig.key)
        check("archive: archiving the session answers its queued prompt as ended",
              rig.notices().map { "\($0.0) \($0.1.rawValue)" } == ["70 ended"] && rig.deliveries.lines.isEmpty)
    }

    private static func checkPromptVerdicts() {
        for (text, want) in promptTexts {
            let got = PromptVerdict.of(text)
            check("prompt verdict \(want.word) for \(text.debugDescription)", got == want, "\(got)")
        }
    }

    private static func checkPromptDecisions() {
        for phase in PromptPhase.allCases {
            let free = GateDecision.decide(GateState(phase: phase))
            let asked = GateDecision.decide(GateState(phase: phase, ask: true))
            let want: GateDecision = phase == .ended ? .ended : (phase.deliverable ? .deliver : .queue)
            check("gate: \(phase.rawValue) with no ask is \(want.rawValue)", free == want, free.rawValue)
            check("gate: \(phase.rawValue) with an ask pending never delivers",
                  asked == (phase == .ended ? .ended : .queue), asked.rawValue)
        }
        check("gate: a closed topic is ended even when idle", GateDecision.decide(GateState(phase: .done, topicOpen: false)) == .ended)
        check("gate: no terminal is read-only", GateDecision.decide(GateState(phase: .done, terminal: false)) == .readOnly)
        check("gate: a closed topic wins over no terminal",
              GateDecision.decide(GateState(phase: .working, topicOpen: false, terminal: false)) == .ended)
        check("reply: only a lost prompt sounds", PromptReply.allCases.filter { !$0.silent } == [.failed, .dropped])
        check("reply: no reply has a long dash", !PromptReply.allCases.contains { $0.text.contains("\u{2014}") })
    }

    private static func dispatched(_ actions: [[PromptAction]]) -> [Int] {
        actions.joined().compactMap { if case .dispatch(let id, _) = $0 { id } else { nil } }
    }

    private static func replies(_ actions: [[PromptAction]]) -> [String] {
        actions.joined().compactMap { if case .reply(let id, let reply) = $0 { "\(id) \(reply.rawValue)" } else { nil } }
    }

    private static func scenario(_ name: String) -> [[PromptAction]] {
        promptScenarios.first { $0.name == name }.map { replay($0).actions } ?? []
    }

    private static func checkPromptScenarios() {
        let fifo = scenario("fifo")
        check("queue: FIFO sends one prompt per move into a deliverable state, in order",
              dispatched(fifo) == [101, 102, 103] && replies(fifo) == ["102 queued", "103 queued"], "\(fifo)")
        check("queue: done to done is not a move", fifo[8].isEmpty && fifo[6] == [.dispatch(102, lines: ["second"])])
        check("queue: a multi-line prompt keeps its lines", fifo[11] == [.dispatch(103, lines: ["third", "with two lines"])])

        let dialog = scenario("dialog-between")
        check("queue: a prompt waits while a permission is pending", dialog[2].isEmpty && dialog[3].isEmpty)
        check("queue: a dialog seen at delivery holds the prompt and tells the owner",
              dialog[5] == [.reply(201, .heldDialog)], "\(dialog[5])")
        check("queue: the held prompt retries only after 10 s", dialog[6].isEmpty && dialog[7].isEmpty
                  && dialog[8] == [.dispatch(201, lines: ["after the dialog"])], "\(dialog)")

        let ended = scenario("ended-drains")
        check("queue: an ended session drains the queue with the ended reply",
              ended[3] == [.reply(301, .ended), .reply(302, .ended)] && ended[4] == [.reply(303, .ended)], "\(ended)")

        let closed = scenario("closed-topic")
        check("queue: a prompt in a closed topic is never delivered", closed[1] == [.reply(401, .ended)])

        let readOnly = scenario("read-only")
        check("queue: a session with no terminal is read-only",
              readOnly[1] == [.reply(501, .readOnly)] && readOnly[4] == [.reply(502, .readOnly)], "\(readOnly)")

        let refused = scenario("refused")
        check("queue: slash, shell, and control prompts are refused and blank ones ignored",
              replies(refused) == ["601 refused_command", "602 refused_command", "603 refused_command",
                                   "604 refused_control", "605 refused_control", "606 refused_control", "609 not_yet"]
                  && dispatched(refused) == [609], "\(refused)")

        let ready = scenario("ready-not-yet")
        check("queue: S4.1's ready replies Not yet and sends the next at once",
              ready[4] == [.reply(701, .notYet), .dispatch(702, lines: ["second"])]
                  && ready[5] == [.reply(702, .notYet)] && ready[7] == [.dispatch(703, lines: ["a fresh session"])],
              "\(ready)")

        let told = scenario("held-told-once")
        check("queue: a held prompt is told once", replies(told) == ["801 held_draft", "802 queued", "802 ended"]
                  && dispatched(told) == [801, 801, 801, 802], "\(told)")

        let move = scenario("wait-move")
        check("queue: after a delivery the next prompt waits for a move",
              move[3] == [.reply(902, .queued)] && move[4].isEmpty && move[5].isEmpty
                  && move[7] == [.dispatch(902, lines: ["second"])], "\(move)")
        check("queue: a failed delivery tells the owner", move[8] == [.reply(902, .failed)])
        check("queue: an end clears the wait for a move, so a resumed session takes its first prompt",
              scenario("ended-resets-wait-move")[5] == [.dispatch(912, lines: ["first after a resume"])])
        check("queue: a pending ask holds even a done session",
              move[10] == [.reply(903, .queued)] && move[11] == [.dispatch(903, lines: ["behind an ask"])], "\(move)")
    }

    private static func checkPromptBoxFixtures(samplesDir: URL) {
        let dir = samplesDir.deletingLastPathComponent().appendingPathComponent("fixtures/claude-2.1.345/box")
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
              let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let screens = manifest["screens"] as? [String: [String: String]] else {
            check("box: the fixture manifest reads", false, dir.path)
            return
        }
        for name in screens.keys.sorted() {
            guard let want = screens[name]?["mac"],
                  let screen = try? String(contentsOf: dir.appendingPathComponent("\(name).txt"), encoding: .utf8) else {
                check("box: \(name) has a capture and a mac expectation", false)
                continue
            }
            let got = PromptBox.classifyPlain(screen)
            check("box: \(name) reads as \(want) from plain text", got.rawValue == want, got.rawValue)
        }
        check("box: every screen in the manifest was read", screens.count >= 15, "\(screens.count)")
    }

    private static func checkPendingKinds() {
        let dir = promptDir("kinds")
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = SessionKey(host: SessionKey.local, sessionId: "c7f2544e")
        let refs: Set<PendingRef> = [PendingRef(key: key, messageId: 7), PendingRef(key: key, messageId: 8, kind: .queuedPrompt)]
        try? PendingPersistence.save(refs, to: dir)
        let file = (try? String(contentsOf: dir.appendingPathComponent(PendingPersistence.fileName), encoding: .utf8)) ?? ""
        check("pending: both kinds round trip", Set(PendingPersistence.load(from: dir)) == refs, file)
        check("pending: the file names the kind and holds no text",
              file.contains("\"kind\":\"queuedPrompt\"") && file.contains("\"kind\":\"ask\"") && !file.contains("text"), file)
    }

    private static func promptDir(_ name: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vj-selftest-prompt-\(name)-\(UUID().uuidString.prefix(6))")
    }

    private static func checkPromptBridge() async {
        let dir = promptDir("bridge")
        defer { try? FileManager.default.removeItem(at: dir) }
        let rig = PromptRig(dir: dir)
        rig.apply(.stop(lastAssistantMessage: "Ready."))
        _ = rig.recorder.take()

        rig.bridge.prompt(thread: 55, messageId: 40, text: "PROMPT-SENTINEL one")
        check("bridge: an idle session's prompt goes straight to delivery with no reply",
              rig.deliveries.lines == [["PROMPT-SENTINEL one"]] && rig.notices().isEmpty, "\(rig.deliveries.lines)")
        rig.apply(.userPromptSubmit(prompt: "PROMPT-SENTINEL one"))
        check("bridge: the delivered prompt's echo is skipped", rig.echoes() == 0)

        rig.bridge.prompt(thread: 55, messageId: 41, text: "PROMPT-SENTINEL two")
        let queued = rig.recorder.take()
        let queuedReply = queued.compactMap { if case .notice(_, let thread, let to, let reply, _) = $0 { (thread, to, reply) } else { nil } }
        check("bridge: a prompt while Claude works is queued and told so in its topic",
              queuedReply.count == 1 && queuedReply.first?.0 == 55 && queuedReply.first?.1 == 41
                  && queuedReply.first?.2 == .queued && rig.deliveries.lines.count == 1, "\(queued)")
        if let op = queued.first {
            let fields = (try? JSONSerialization.jsonObject(with: op.calls(chatId: -100).first?.body ?? Data())) as? [String: Any] ?? [:]
            let parameters = fields["reply_parameters"] as? [String: Any] ?? [:]
            check("bridge: the reply quotes the owner's message and is silent",
                  parameters["message_id"] as? Int == 41 && parameters["allow_sending_without_reply"] as? Bool == true
                      && fields["text"] as? String == PromptReply.queued.text && fields["disable_notification"] as? Bool == true
                      && fields["message_thread_id"] as? Int == 55, "\(fields)")
        }
        check("bridge: the queued prompt's ref is on disk without its text",
              rig.pendingFile.contains("\"messageId\":41") && rig.pendingFile.contains("queuedPrompt")
                  && !rig.pendingFile.contains("SENTINEL"), rig.pendingFile)

        rig.apply(.stop(lastAssistantMessage: "Done."))
        check("bridge: the next move into done sends the queued prompt",
              rig.deliveries.lines.last == ["PROMPT-SENTINEL two"] && rig.deliveries.lines.count == 2)
        check("bridge: a delivered prompt leaves the file", !rig.pendingFile.contains("\"messageId\":41"), rig.pendingFile)
        _ = rig.recorder.take()
        rig.apply(.userPromptSubmit(prompt: "typed at the Mac"))
        check("bridge: a prompt typed at the Mac still echoes", rig.echoes() == 1)

        rig.apply(.stop(lastAssistantMessage: "Done again."))
        rig.deliveries.next = .heldDialog
        rig.bridge.prompt(thread: 55, messageId: 42, text: "PROMPT-SENTINEL three")
        check("bridge: a dialog at delivery holds the prompt and tells the owner once",
              rig.notices().map(\.1) == [.heldDialog], rig.log.all.joined(separator: "|"))
        rig.bridge.prompt(thread: 55, messageId: 43, text: "PROMPT-SENTINEL four")
        check("bridge: a prompt behind a held one is queued", rig.notices().map(\.1) == [.queued])

        rig.bridge.prompt(thread: 77, messageId: 44, text: "PROMPT-SENTINEL five")
        check("bridge: a prompt in a thread the bridge does not own is ignored",
              rig.recorder.take().isEmpty && rig.log.all.contains("tg prompt unowned thread=77"))

        rig.apply(.sessionEnd(reason: "other"))
        let ended = rig.notices()
        check("bridge: an ended session answers each queued prompt", ended.map(\.0) == [42, 43]
                  && ended.allSatisfy { $0.1 == .ended }, "\(ended)")
        rig.bridge.prompt(thread: 55, messageId: 45, text: "PROMPT-SENTINEL six")
        check("bridge: a prompt after the session ended is never delivered",
              rig.notices().map(\.1) == [.ended] && rig.deliveries.lines.count == 3)
        check("bridge: no prompt text reaches the log", !rig.log.all.contains { $0.contains("SENTINEL") },
              rig.log.all.joined(separator: "|"))
        check("bridge: the log names each prompt by message id",
              rig.log.all.contains("tg prompt b6f2544e message=41 prompt"), rig.log.all.joined(separator: "|"))

        let fresh = PromptRig(dir: promptDir("default"), delivering: false)
        fresh.bridge.prompt(thread: 55, messageId: 50, text: "PROMPT-SENTINEL seven")
        check("bridge: with no typing yet, a deliverable prompt gets Not yet",
              fresh.notices().map(\.1) == [.notYet] && !fresh.pendingFile.contains("\"messageId\":50"), fresh.pendingFile)
        try? FileManager.default.removeItem(at: fresh.dir)
    }

    private static func checkPromptBridgeRestart() async {
        let dir = promptDir("restart")
        defer { try? FileManager.default.removeItem(at: dir) }
        let rig = PromptRig(dir: dir)
        rig.apply(.userPromptSubmit(prompt: "typed at the Mac"))
        rig.bridge.prompt(thread: 55, messageId: 60, text: "PROMPT-SENTINEL queued")
        check("restart: a queued prompt leaves its ref on disk", rig.pendingFile.contains("\"messageId\":60"), rig.pendingFile)

        let recorder = PromptTransport()
        let relaunch = TelegramBridge(store: SessionStore(engine: Engine(path: "/nonexistent")), supportDir: dir,
                                      isEnabled: { true }, transport: recorder, log: { _ in })
        relaunch.start()
        let dropped = recorder.take().compactMap { op -> (Int, Int, PromptReply)? in
            if case .notice(_, let thread, let to, let reply, _) = op { (thread, to, reply) } else { nil }
        }
        check("restart: the next launch tells the owner the queued prompt was dropped",
              dropped.count == 1 && dropped.first?.0 == 55 && dropped.first?.1 == 60 && dropped.first?.2 == .dropped,
              "\(dropped)")
        check("restart: the dropped ref leaves the file", !rig.pendingFile.contains("\"messageId\":60"), rig.pendingFile)
        relaunch.reconcile()
        check("restart: the dropped reply is sent once", !recorder.take().contains { if case .notice = $0 { true } else { false } })
    }
}
