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
    var through: ((Int, [String]) -> PromptOutcome)?
    var lines: [[String]] = []
    /// telegram-pending.json as it stood at each delivery.
    var pendingAtDelivery: [String] = []
    var now = Date(timeIntervalSince1970: 1_800_000_000)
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
        let pending = dir.appendingPathComponent(PendingPersistence.fileName)
        let clock: @Sendable () -> Date = { MainActor.assumeIsolated { deliveries.now } }
        bridge = delivering
            ? TelegramBridge(store: store, supportDir: dir, isEnabled: { true }, transport: recorder, clock: clock,
                             delivery: { _, id, lines in
                                 deliveries.lines.append(lines)
                                 deliveries.pendingAtDelivery.append((try? String(contentsOf: pending, encoding: .utf8)) ?? "")
                                 return deliveries.through?(id, lines) ?? deliveries.next
                             },
                             log: { log.append($0) })
            : TelegramBridge(store: store, supportDir: dir, isEnabled: { true }, transport: recorder, clock: clock,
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

    /// Where each sounding message since the last call replies, one entry per Bot API call: the owner's message id,
    /// or `-` for none.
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
            if case .postMessage(_, _, let post) = $0 { post.parts.first?.hasPrefix(PromptEchoes.echoHeader) == true } else { false }
        }.count
    }

    var pendingFile: String {
        (try? String(contentsOf: dir.appendingPathComponent(PendingPersistence.fileName), encoding: .utf8)) ?? ""
    }
}

/// Stands in for iTerm2: answers one screen, plain and styled, and records every read and write in order, so no
/// test addresses a real tab.
@MainActor private final class FakeITerm: ITermScripting {
    struct Typed: Equatable {
        let session: String
        let expected: String
        let text: String
    }

    var answer: ITermScreen
    private let styled: Result<StyledScreen, ITermAPIFailure>
    private let typing: ITermTyping
    private(set) var reads: [String] = []
    private(set) var typed: [Typed] = []
    private(set) var calls: [String] = []
    private(set) var keys: [String] = []

    init(screen: ITermScreen, styled: Result<StyledScreen, ITermAPIFailure> = .failure(.cookie(-1743)),
         typing: ITermTyping) {
        answer = screen
        self.styled = styled
        self.typing = typing
    }

    func screen(session: String) -> ITermScreen {
        reads.append(session)
        calls.append("screen")
        return answer
    }

    func styledScreen(session: String) -> Result<StyledScreen, ITermAPIFailure> {
        calls.append("styled \(session)")
        return styled
    }

    func type(session: String, expected: String, text: String) -> ITermTyping {
        typed.append(Typed(session: session, expected: expected, text: text))
        calls.append("type")
        return typing
    }

    func key(session: String, bytes: String) -> ITermTyping {
        keys.append(bytes)
        calls.append("key")
        return .sent
    }
}

/// A golden queue step. Python replays the same steps against prompts.py and compares the actions and refs.
private enum PromptStep {
    case state(TimeInterval, PromptPhase, ask: Bool = false, open: Bool = true, terminal: Bool = true)
    case prompt(TimeInterval, Int, String)
    case settle(TimeInterval, Int, PromptOutcome)
    case tick(TimeInterval)
    case now(TimeInterval)
    case interrupt(TimeInterval)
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
        ("ends in a backslash\\", .prompt(lines: ["ends in a backslash\\ "])),
        ("mid\\\nlast\\", .prompt(lines: ["mid\\", "last\\ "])),
        ("quote \"x\" and $(date)", .prompt(lines: ["quote \"x\" and $(date)"])),
        ("émoji 👨‍👩‍👧", .prompt(lines: ["émoji 👨‍👩‍👧"])),
        ("\u{a0}/x", .command),
        ("\u{200b}/x", .command),
        ("\u{3000}!x", .command),
        ("\u{200b}hi", .prompt(lines: ["\u{200b}hi"])),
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
            .prompt(1, 610, "\u{200b}hello"),
            .settle(1, 610, .delivered),
        ]),
        PromptScenario(name: "hook-before-settle", steps: [
            .state(0, .done),
            .prompt(1, 1101, "typed"),
            .state(2, .working),
            .settle(2, 1101, .delivered),
            .prompt(3, 1102, "next"),
            .state(4, .done),
        ]),
        PromptScenario(name: "turn-before-settle", steps: [
            .state(0, .done),
            .prompt(1, 1301, "a fast turn"),
            .state(2, .working),
            .state(3, .done),
            .settle(3, 1301, .delivered),
            .prompt(4, 1302, "next"),
        ]),
        PromptScenario(name: "delivered-marks", steps: [
            .state(0, .working),
            .prompt(1, 701, "first"),
            .prompt(1, 702, "second"),
            .state(2, .done),
            .settle(2, 701, .delivered),
            .state(3, .working),
            .state(4, .done),
            .settle(4, 702, .failed),
            .state(5, .starting),
            .prompt(6, 703, "a fresh session"),
            .settle(6, 703, .delivered),
        ]),
        PromptScenario(name: "held-quiet", steps: [
            .state(0, .done),
            .prompt(0, 1001, "right after an answer"),
            .settle(0, 1001, .heldQuiet),
            .tick(10),
            .settle(10, 1001, .heldNormal),
            .tick(20),
            .settle(20, 1001, .delivered),
            .state(21, .working),
            .state(22, .done),
            .prompt(22, 1002, "vim normal mode"),
            .settle(22, 1002, .heldNormal),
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
        PromptScenario(name: "reaction-changes", steps: [
            .state(0, .working),
            .prompt(1, 1901, "behind a turn"),
            .state(2, .done),
            .settle(2, 1901, .heldBusy),
            .tick(3),
            .settle(3, 1901, .heldQuiet),
            .tick(5),
            .settle(5, 1901, .heldDialog),
            .tick(15),
            .settle(15, 1901, .heldDialog),
            .tick(25),
            .settle(25, 1901, .heldDraft),
            .tick(35),
            .settle(35, 1901, .heldCleared),
            .tick(45),
            .settle(45, 1901, .heldNormal),
            .tick(55),
            .settle(55, 1901, .heldNormal),
            .tick(65),
            .settle(65, 1901, .heldUnknown),
            .tick(75),
            .settle(75, 1901, .heldBusy),
            .tick(76),
            .settle(76, 1901, .delivered),
        ]),
        PromptScenario(name: "wait-move", steps: [
            .state(0, .waiting),
            .prompt(1, 901, "first"),
            .settle(1, 901, .delivered),
            .prompt(2, 902, "second"),
            .state(3, .waiting),
            .tick(15),
            .state(31, .permission, ask: true),
            .state(32, .waiting),
            .settle(32, 902, .failed),
            .state(33, .done, ask: true),
            .prompt(34, 903, "behind an ask"),
            .state(35, .done),
            .settle(35, 903, .delivered),
        ]),
        PromptScenario(name: "move-timeout", steps: [
            .state(0, .done),
            .prompt(1, 1201, "typed, and no hook follows"),
            .settle(1, 1201, .delivered),
            .prompt(2, 1202, "next"),
            .tick(15),
            .tick(16),
            .settle(16, 1202, .heldQuiet),
            .tick(26),
            .settle(26, 1202, .delivered),
        ]),
        PromptScenario(name: "lag-after-turn", steps: [
            .state(0, .working),
            .prompt(1, 1401, "4+4"),
            .prompt(1, 1402, "8+8"),
            .state(2, .done),
            .settle(2, 1401, .heldBusy),
            .tick(2.9),
            .tick(3),
            .settle(3, 1401, .delivered),
            .state(4, .working),
            .state(5, .done),
            .settle(5, 1402, .heldQuiet),
            .tick(6),
            .settle(6, 1402, .delivered),
        ]),
        PromptScenario(name: "lag-backs-off", steps: [
            .state(0, .done),
            .prompt(0, 1501, "behind a slow redraw"),
            .settle(0, 1501, .heldBusy),
            .tick(1),
            .settle(1, 1501, .heldBusy),
            .tick(2.9),
            .tick(3),
            .settle(3, 1501, .heldQuiet),
            .tick(7),
            .settle(7, 1501, .heldBusy),
            .tick(15),
            .settle(15, 1501, .heldBusy),
            .tick(24.9),
            .tick(25),
            .settle(25, 1501, .heldDraft),
            .tick(34.9),
            .tick(35),
            .settle(35, 1501, .heldBusy),
            .tick(36),
            .settle(36, 1501, .delivered),
        ]),
        PromptScenario(name: "lag-resets-on-move", steps: [
            .state(0, .done),
            .prompt(0, 1601, "held through a turn"),
            .settle(0, 1601, .heldBusy),
            .tick(1),
            .settle(1, 1601, .heldBusy),
            .tick(3),
            .settle(3, 1601, .heldBusy),
            .state(4, .working),
            .state(20, .done),
            .settle(20, 1601, .heldBusy),
            .tick(20.9),
            .tick(21),
            .settle(21, 1601, .delivered),
        ]),
        PromptScenario(name: "lag-resets-on-end", steps: [
            .state(0, .done),
            .prompt(0, 1701, "held at the end"),
            .settle(0, 1701, .heldBusy),
            .tick(1),
            .settle(1, 1701, .heldBusy),
            .tick(3),
            .settle(3, 1701, .heldBusy),
            .state(4, .ended),
            .state(5, .done),
            .prompt(5, 1702, "first after a resume"),
            .settle(5, 1702, .heldBusy),
            .tick(5.9),
            .tick(6),
            .settle(6, 1702, .delivered),
        ]),
        PromptScenario(name: "ended-resets-wait-move", steps: [
            .state(0, .waiting),
            .prompt(1, 911, "last before the end"),
            .settle(1, 911, .delivered),
            .state(2, .ended),
            .state(3, .starting),
            .prompt(4, 912, "first after a resume"),
        ]),
        PromptScenario(name: "now-idle", steps: [
            .state(0, .done),
            .now(1),
            .prompt(2, 1801, "after the now"),
            .state(3, .working),
            .state(4, .done),
            .settle(4, 1801, .delivered),
        ]),
        PromptScenario(name: "now-busy", steps: [
            .state(0, .working),
            .prompt(1, 1802, "waiting behind the turn"),
            .now(2),
            .state(3, .done),
            .settle(3, 1802, .delivered),
        ]),
        PromptScenario(name: "now-inflight", steps: [
            .state(0, .done),
            .prompt(1, 1803, "already typing"),
            .now(2),
            .settle(2, 1803, .delivered),
            .prompt(3, 1804, "after a delivery"),
            .state(4, .working),
            .state(5, .done),
            .settle(5, 1804, .delivered),
        ]),
        PromptScenario(name: "interrupt-frees", steps: [
            .state(0, .thinking),
            .prompt(1, 1901, "behind an interrupted turn"),
            .interrupt(2),
            .settle(2, 1901, .heldBusy),
            .state(2.5, .thinking),
            .tick(3),
            .settle(3, 1901, .delivered),
            .prompt(4, 1902, "next waits for the turn"),
            .state(5, .done),
            .settle(5, 1902, .delivered),
        ]),
        PromptScenario(name: "ask-ends-without-a-hook", steps: [
            .state(0, .working),
            .prompt(1, 2001, "behind the turn"),
            .state(2, .permission, ask: true),
            .prompt(3, 2002, "while the ask waits"),
            .state(4, .permission),
            .settle(4, 2001, .delivered),
            .state(5, .working),
            .state(6, .done),
            .settle(6, 2002, .delivered),
        ]),
        PromptScenario(name: "interrupt-then-move", steps: [
            .state(0, .working),
            .prompt(1, 1911, "after a phase change"),
            .interrupt(2),
            .settle(2, 1911, .heldDialog),
            .state(3, .thinking),
            .tick(13),
            .state(14, .done),
            .settle(14, 1911, .delivered),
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
            case .now(let now):
                actions = queue.typedNow(now: now)
                object = ["do": "now", "now": now]
            case .interrupt(let now):
                actions = queue.interrupted(now: now)
                object = ["do": "interrupt", "now": now]
            }
            object["expect"] = actions.map(actionJSON)
            object["refs"] = queue.refs
            steps.append(object)
            all.append(actions)
        }
        return (steps, all)
    }

    /// Writes bridge-golden/prompts/gate.json, the gate the Remote Machine bridge's prompts.py must reproduce.
    static func writePromptsGolden(to outDir: URL) {
        let replies = Dictionary(uniqueKeysWithValues: PromptReply.allCases.map {
            ($0.rawValue, ["text": $0.text as Any? ?? NSNull(), "reaction": $0.reaction as Any? ?? NSNull(),
                           "silent": $0.silent] as [String: Any])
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
        let document: [String: Any] = ["case": "gate", "retry_s": PromptQueue.retry, "lag_retry_s": PromptQueue.lagRetry,
                                       "move_wait_s": PromptQueue.moveWait,
                                       "replies": replies, "texts": texts, "decisions": decisions, "queues": queues]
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
        checkLocalBoxFixtures(samplesDir: samplesDir)
        checkLocalDelivery(samplesDir: samplesDir)
        checkStyledDelivery(samplesDir: samplesDir)
        checkITermAPI(samplesDir: samplesDir)
        checkPendingKinds()
        await checkPromptBridge()
        await checkPromptBridgeRestart()
        checkPromptThreading()
        checkAnsweredReaction()
        checkReactionOrder()
        checkUntypedPromptEcho()
        checkPromptRetryTick()
        checkPromptUnreachable(samplesDir: samplesDir)
        checkPromptAttempts(samplesDir: samplesDir)
        checkPromptArchive()
    }

    private static func localFixture(_ samplesDir: URL, _ name: String) -> String {
        let dir = samplesDir.deletingLastPathComponent().appendingPathComponent("fixtures/claude-2.1.346-local")
        return (try? String(contentsOf: dir.appendingPathComponent("\(name).txt"), encoding: .utf8)) ?? ""
    }

    private static func checkLocalBoxFixtures(samplesDir: URL) {
        let dir = samplesDir.deletingLastPathComponent().appendingPathComponent("fixtures/claude-2.1.346-local")
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
              let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let screens = manifest["screens"] as? [String: [String: String]] else {
            check("local box: the fixture manifest reads", false, dir.path)
            return
        }
        for name in screens.keys.sorted() {
            let screen = localFixture(samplesDir, name)
            for (mode, vim) in [("vim", true), ("plain", false)] {
                let got = PromptBox.classifyPlain(screen, vim: vim).kind.rawValue
                check("local box: \(name) reads as \(screens[name]?[mode] ?? "?") with \(mode) settings",
                      !screen.isEmpty && got == screens[name]?[mode], got)
            }
        }
        check("local box: every measured screen was read", screens.count == 5, "\(screens.count)")
    }

    private static func checkLocalDelivery(samplesDir: URL) {
        let empty = localFixture(samplesDir, "after-turn")
        let start = localFixture(samplesDir, "start-placeholder")
        let place = SessionPlace.iterm("w0t1p0:637FAEA7-70E8-4C79-B9BD-68BFD7719091")
        func run(_ screen: ITermScreen, typing: ITermTyping = .sent, place: SessionPlace? = place, vim: Bool = true,
                 lines: [String] = ["PROMPT-SENTINEL line one", "line two"]) -> (PromptOutcome, FakeITerm, [String]) {
            let fake = FakeITerm(screen: screen, typing: typing)
            var logged: [String] = []
            let outcome = LocalPromptDelivery(script: fake, vim: { vim }, log: { logged.append($0) })
                .deliver(prompt: 90, place: place, lines: lines, sid8: "b6f2544e")
            return (outcome, fake, logged)
        }

        let (typed, fake, typedLog) = run(.text(empty))
        check("local delivery: an empty box gets the prompt once, as one write with its lines joined",
              typed == .delivered && fake.typed.count == 1 && fake.typed.first?.text == "PROMPT-SENTINEL line one\nline two",
              "\(typed) \(fake.typed)")
        check("local delivery: it addresses the session's iTerm2 unique ID and the screen it checked",
              fake.reads == ["637FAEA7-70E8-4C79-B9BD-68BFD7719091"] && fake.typed.first?.session == fake.reads.first
                  && fake.typed.first?.expected == empty)
        check("local delivery: no prompt text reaches the log", !typedLog.contains { $0.contains("SENTINEL") })
        check("local delivery: Claude's startup placeholder counts as an empty box", run(.text(start)).0 == .delivered)

        let held: [(String, String, PromptOutcome, Bool)] = [
            ("a draft", localFixture(samplesDir, "draft-multi"), .heldDraft, true),
            ("vim normal mode", localFixture(samplesDir, "normal-mode"), .heldNormal, true),
            ("a permission dialog", boxFixture(samplesDir, "dialog-permission"), .heldDialog, false),
            ("a busy footer", boxFixture(samplesDir, "busy-mid"), .heldBusy, false),
            ("an armed exit", boxFixture(samplesDir, "armed-after-clear"), .heldUnknown, false),
        ]
        for (what, screen, want, vim) in held {
            let (outcome, fake, _) = run(.text(screen), vim: vim)
            check("local delivery: \(what) holds the prompt and types nothing",
                  !screen.isEmpty && outcome == want && fake.typed.isEmpty, "\(outcome)")
        }
        var clock = Date(timeIntervalSince1970: 0)
        let draftFake = FakeITerm(screen: .text(localFixture(samplesDir, "draft-multi")), typing: .sent)
        var draftLog: [String] = []
        let clearing = LocalPromptDelivery(script: draftFake, vim: { true }, clock: { clock }, log: { draftLog.append($0) })
        func tryDraft(at seconds: TimeInterval) -> PromptOutcome {
            clock = Date(timeIntervalSince1970: seconds)
            return clearing.deliver(prompt: 90, place: place, lines: ["PROMPT-SENTINEL"], sid8: "b6f2544e")
        }
        let seen = tryDraft(at: 0)
        let keysBefore = draftFake.keys
        let stable = tryDraft(at: 10)
        check("local delivery: a draft unchanged since the last try is cleared with Ctrl-C, as on the Remote Machine",
              seen == .heldDraft && keysBefore.isEmpty && stable == .heldCleared && draftFake.keys == ["\u{3}"]
                  && draftFake.typed.isEmpty && draftLog.filter { !$0.contains("api=") } == ["tg prompt iterm b6f2544e cleared"],
              "\(seen) \(stable) \(draftFake.keys) \(draftLog)")
        let soon = [tryDraft(at: 11), tryDraft(at: 19.9)]
        let later = tryDraft(at: 20)
        check("local delivery: a draft is cleared at most once per 10 s",
              soon == [.heldDraft, .heldDraft] && later == .heldCleared && draftFake.keys.count == 2,
              "\(soon) \(later) \(draftFake.keys)")
        draftFake.answer = .text(localFixture(samplesDir, "draft-multi").replacingOccurrences(of: "alpha", with: "alphabet"))
        let edited = tryDraft(at: 40)
        draftFake.answer = .text(localFixture(samplesDir, "draft-multi"))
        let editedAgain = tryDraft(at: 50)
        check("local delivery: a draft still being edited is never cleared",
              edited == .heldDraft && editedAgain == .heldDraft && draftFake.keys.count == 2, "\(edited) \(editedAgain)")

        for (what, name, want) in [("an Escape that leaves the box in vim normal mode is followed by i", "normal-mode",
                                    ["\u{1b}", "i"]),
                                   ("an Escape that leaves the box in insert mode is sent alone", "after-turn", ["\u{1b}"])] {
            let fake = FakeITerm(screen: .text(localFixture(samplesDir, name)), typing: .sent)
            var paused: [TimeInterval] = []
            let sent = LocalCommandTerminal(script: fake, vim: { true }, pause: { paused.append($0) }).key(place: place, key: .esc)
            check("local terminal: \(what)", sent && fake.keys == want && paused == [0.3], "\(fake.keys) \(paused)")
        }
        let plainFake = FakeITerm(screen: .text(localFixture(samplesDir, "normal-mode")), typing: .sent)
        let plainSent = LocalCommandTerminal(script: plainFake, vim: { false }, pause: { _ in }).key(place: place, key: .esc)
        let downFake = FakeITerm(screen: .text(localFixture(samplesDir, "normal-mode")), typing: .sent)
        let downSent = LocalCommandTerminal(script: downFake, vim: { true }, pause: { _ in }).key(place: place, key: .down)
        check("local terminal: without vim mode, or for any other key, nothing follows and the screen is not read",
              plainSent && plainFake.keys == ["\u{1b}"] && plainFake.reads.isEmpty
                  && downSent && downFake.keys.count == 1 && downFake.reads.isEmpty, "\(plainFake.keys) \(downFake.keys)")

        check("local delivery: with vim off, a box with no INSERT word is not normal mode",
              run(.text(localFixture(samplesDir, "normal-mode")), vim: false).0 == .delivered)

        let changed = run(.text(empty), typing: .changed)
        check("local delivery: a screen that changed before the write holds the prompt", changed.0 == .heldBusy)
        func attempts(_ fake: FakeITerm, _ count: Int) -> ([PromptOutcome], [String]) {
            var logged: [String] = []
            let delivery = LocalPromptDelivery(script: fake, vim: { true }, log: { logged.append($0) })
            let outcomes = (0..<count).map { _ in delivery.deliver(prompt: 90, place: place, lines: ["PROMPT-SENTINEL"], sid8: "b6f2544e") }
            return (outcomes, logged)
        }
        let deniedFake = FakeITerm(screen: .failed(-1743), typing: .sent)
        let denied = attempts(deniedFake, 3)
        check("local delivery: a failed read holds twice, fails on the third in a row, and logs only its number",
              denied.0 == [.heldUnknown, .heldUnknown, .failed] && deniedFake.typed.isEmpty
                  && denied.1 == (1...3).map { "tg prompt iterm b6f2544e read-failed code=-1743 attempt=\($0)/3" },
              "\(denied)")
        let writeFake = FakeITerm(screen: .text(empty), typing: .failed(-1719))
        check("local delivery: a write that fails before typing holds twice, then fails",
              attempts(writeFake, 3).0 == [.heldUnknown, .heldUnknown, .failed] && writeFake.typed.count == 3)
        let onceFake = FakeITerm(screen: .failed(-1719), typing: .sent)
        var onceLog: [String] = []
        let once = LocalPromptDelivery(script: onceFake, vim: { true }, log: { onceLog.append($0) })
        let first = once.deliver(prompt: 90, place: place, lines: ["PROMPT-SENTINEL"], sid8: "b6f2544e")
        onceFake.answer = .text(empty)
        let second = once.deliver(prompt: 90, place: place, lines: ["PROMPT-SENTINEL"], sid8: "b6f2544e")
        onceFake.answer = .failed(-1719)
        let after = (0..<2).map { _ in once.deliver(prompt: 90, place: place, lines: ["PROMPT-SENTINEL"], sid8: "b6f2544e") }
        check("local delivery: one failed read then a good one delivers, and a delivery starts the count over",
              first == .heldUnknown && second == .delivered && onceFake.typed.count == 1
                  && after == [.heldUnknown, .heldUnknown], "\(first) \(second) \(after) \(onceLog)")
        let partial = run(.text(empty), typing: .partial(-1712))
        check("local delivery: a write that may have typed fails at once",
              partial.0 == .failed && partial.2.last == "tg prompt iterm b6f2544e type-partial code=-1712", "\(partial.2)")
        check("local delivery: a closed tab fails", run(.gone).0 == .failed)
        for (what, other) in [("no place", nil), ("a tmux pane", SessionPlace.pane(host: "remote", pane: "%1")),
                              ("an iTerm2 value that is not a UUID", SessionPlace.iterm("w0t0p0:S41-TAB"))] as [(String, SessionPlace?)] {
            let (outcome, fake, _) = run(.text(empty), place: other)
            check("local delivery: \(what) fails without any Apple event",
                  outcome == .failed && fake.reads.isEmpty && fake.typed.isEmpty, "\(outcome)")
        }

        let home = promptDir("vim")
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = home.appendingPathComponent(".claude/settings.json")
        try? FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        let missing = ClaudeSettings.vimMode(home: home.path)
        try? Data(#"{"editorMode": "vim"}"#.utf8).write(to: settings)
        let vim = ClaudeSettings.vimMode(home: home.path)
        try? Data(#"{"editorMode": "normal"}"#.utf8).write(to: settings)
        let plain = ClaudeSettings.vimMode(home: home.path)
        try? Data("{not json".utf8).write(to: settings)
        let broken = ClaudeSettings.vimMode(home: home.path)
        check("local delivery: vim mode comes from editorMode, and an unreadable settings file counts as vim",
              !missing && vim && !plain && broken, "\(missing) \(vim) \(plain) \(broken)")
    }

    private static func checkStyledDelivery(samplesDir: URL) {
        let place = SessionPlace.iterm("w0t1p0:637FAEA7-70E8-4C79-B9BD-68BFD7719091")
        func styled(_ name: String) -> StyledScreen? { try? ITermBuffer.screen(apiFixture(samplesDir, name)).get() }
        guard let suggestion = styled("suggestion"), let accepted = styled("tab-accepted") else {
            check("styled delivery: the suggestion and tab-accepted captures decode", false)
            return
        }
        func run(_ screen: StyledScreen, api: Bool = true) -> (PromptOutcome, FakeITerm, [String]) {
            let plain = screen.lines.joined(separator: "\n")
            let fake = FakeITerm(screen: .text(plain), styled: api ? .success(screen) : .failure(.connect(ENOENT)),
                                 typing: .sent)
            var logged: [String] = []
            let outcome = LocalPromptDelivery(script: fake, vim: { true }, log: { logged.append($0) })
                .deliver(prompt: 90, place: place, lines: ["PROMPT-SENTINEL"], sid8: "b6f2544e")
            return (outcome, fake, logged)
        }

        let (typed, fake, typedLog) = run(suggestion)
        check("styled delivery: a box showing only Claude's suggestion gets the prompt",
              typed == .delivered && fake.typed.map(\.text) == ["PROMPT-SENTINEL"], "\(typed)")
        check("styled delivery: it reads plain, then styled, then types against the plain screen",
              fake.calls == ["screen", "styled 637FAEA7-70E8-4C79-B9BD-68BFD7719091", "type"]
                  && fake.typed.first?.expected == suggestion.lines.joined(separator: "\n") && typedLog.isEmpty,
              "\(fake.calls) \(typedLog)")
        let (held, heldFake, _) = run(accepted)
        check("styled delivery: a Tab-accepted suggestion is the owner's draft and holds the prompt",
              held == .heldDraft && heldFake.typed.isEmpty, "\(held)")
        let (fallback, fallbackFake, fallbackLog) = run(suggestion, api: false)
        check("styled delivery: with the API unreachable the suggestion reads as plain text and holds",
              fallback == .heldDraft && fallbackFake.typed.isEmpty
                  && fallbackLog == ["tg prompt iterm b6f2544e api=connect=\(ENOENT)"], "\(fallback) \(fallbackLog)")
    }

    private static func boxFixture(_ samplesDir: URL, _ name: String) -> String {
        let dir = samplesDir.deletingLastPathComponent().appendingPathComponent("fixtures/claude-2.1.345/box")
        return (try? String(contentsOf: dir.appendingPathComponent("\(name).txt"), encoding: .utf8)) ?? ""
    }

    /// The topic's close is still in flight here, so this proves the gate follows the view, not the record.
    private static func checkPromptArchive() {
        let dir = promptDir("archive")
        defer { try? FileManager.default.removeItem(at: dir) }
        let rig = PromptRig(dir: dir)
        rig.apply(.userPromptSubmit(prompt: "typed at the Local Machine"))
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
            let opens: [PromptPhase] = [.done, .waiting, .starting, .permission, .question]
            let want: GateDecision = phase == .ended ? .ended : (opens.contains(phase) ? .deliver : .queue)
            check("gate: \(phase.rawValue) with no ask is \(want.rawValue)", free == want, free.rawValue)
            check("gate: \(phase.rawValue) with an ask pending never delivers",
                  asked == (phase == .ended ? .ended : .queue), asked.rawValue)
        }
        check("gate: a closed topic is ended even when idle", GateDecision.decide(GateState(phase: .done, topicOpen: false)) == .ended)
        check("gate: no terminal is read-only", GateDecision.decide(GateState(phase: .done, terminal: false)) == .readOnly)
        check("gate: a closed topic wins over no terminal",
              GateDecision.decide(GateState(phase: .working, topicOpen: false, terminal: false)) == .ended)
        check("reply: only a lost prompt sounds", PromptReply.allCases.filter { !$0.silent } == [.failed, .dropped])
        check("reply: no reply has a long dash", !PromptReply.allCases.contains { $0.text?.contains("\u{2014}") == true })
        let reactions = Dictionary(uniqueKeysWithValues: PromptReply.allCases.compactMap { reply in
            reply.reaction.map { (reply.rawValue, $0.unicodeScalars.map { String($0.value, radix: 16) }) }
        })
        check("reply: a reaction is one of the five allowed emoji, with no variation selector",
              reactions == ["queued": ["1f971"], "held_busy": ["1f971"], "held_quiet": ["1f971"],
                            "held_dialog": ["1f914"], "held_draft": ["1f54a"], "held_cleared": ["1f54a"],
                            "delivered": ["1f440"], "answered": ["1f389"], "errored": ["1f525"]], "\(reactions)")
        check("reply: a reaction reply has no text and the rest keep theirs",
              PromptReply.allCases.allSatisfy { ($0.reaction == nil) == ($0.text != nil) },
              "\(PromptReply.allCases.filter { ($0.reaction == nil) != ($0.text != nil) })")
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
              dispatched(fifo) == [101, 102, 103]
                  && replies(fifo) == ["101 delivered", "102 queued", "103 queued", "102 delivered", "103 delivered"],
              "\(fifo)")
        check("queue: done to done is not a move", fifo[8].isEmpty && fifo[6] == [.dispatch(102, lines: ["second"])])
        check("queue: a multi-line prompt keeps its lines", fifo[11] == [.dispatch(103, lines: ["third", "with two lines"])])

        let dialog = scenario("dialog-between")
        check("queue: a prompt waits while a permission is pending", dialog[2].isEmpty && dialog[3].isEmpty)
        check("queue: a queued prompt that a dialog then holds changes its reaction once",
              dialog[5] == [.reply(201, .heldDialog)]
                  && replies(dialog) == ["201 queued", "201 held_dialog", "201 delivered"], "\(dialog)")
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
                                   "604 refused_control", "605 refused_control", "606 refused_control",
                                   "609 refused_command", "610 delivered"]
                  && dispatched(refused) == [610], "\(refused)")

        let early = scenario("hook-before-settle")
        check("queue: a turn whose hook lands before the delivery result still frees the next prompt when it ends",
              early[5] == [.dispatch(1102, lines: ["next"])], "\(early)")
        let fast = scenario("turn-before-settle")
        check("queue: a whole turn seen before the delivery result is the move, so the next prompt goes at once",
              fast[4] == [.reply(1301, .delivered)] && fast[5] == [.dispatch(1302, lines: ["next"])], "\(fast)")

        let marks = scenario("delivered-marks")
        check("queue: a typed prompt is marked delivered and the next waits for a move",
              marks[4] == [.reply(701, .delivered)] && marks[5].isEmpty && marks[6] == [.dispatch(702, lines: ["second"])],
              "\(marks)")
        check("queue: a failed delivery is told and a fresh session takes the next prompt at once",
              marks[7] == [.reply(702, .failed)] && marks[9] == [.dispatch(703, lines: ["a fresh session"])]
                  && marks[10] == [.reply(703, .delivered)], "\(marks)")

        let quiet = scenario("held-quiet")
        check("queue: the quiet window after a key is a reaction, and vim normal mode after it still posts its text",
              replies(quiet) == ["1001 held_quiet", "1001 held_normal", "1001 delivered", "1002 held_normal"]
                  && dispatched(quiet) == [1001, 1001, 1001, 1002], "\(quiet)")

        let told = scenario("held-told-once")
        check("queue: a held prompt is told once",
              replies(told) == ["801 held_draft", "801 delivered", "802 queued", "802 ended"]
                  && dispatched(told) == [801, 801, 801, 802], "\(told)")

        let timeout = scenario("move-timeout")
        check("queue: with no move after a delivery the next prompt goes 15 s later",
              timeout[3] == [.reply(1202, .queued)] && timeout[4].isEmpty
                  && timeout[5] == [.dispatch(1202, lines: ["next"])], "\(timeout)")
        check("queue: a queued prompt that is then held keeps its one reply",
              timeout[6].isEmpty && replies(timeout) == ["1201 delivered", "1202 queued", "1202 delivered"], "\(timeout)")

        let move = scenario("wait-move")
        check("queue: after a delivery the next prompt waits for a move",
              move[3] == [.reply(902, .queued)] && move[4].isEmpty && move[5].isEmpty
                  && move[7] == [.dispatch(902, lines: ["second"])], "\(move)")
        check("queue: a failed delivery tells the owner", move[8] == [.reply(902, .failed)])
        check("queue: an end clears the wait for a move, so a resumed session takes its first prompt",
              scenario("ended-resets-wait-move")[5] == [.dispatch(912, lines: ["first after a resume"])])
        check("queue: a pending ask holds even a done session, with the dialog reaction",
              move[10] == [.reply(903, .heldDialog)] && move[11] == [.dispatch(903, lines: ["behind an ask"])], "\(move)")
        let cancelled = scenario("ask-ends-without-a-hook")
        check("queue: a prompt sent while an ask waits gets the dialog reaction, and one queued before keeps its own",
              cancelled[1] == [.reply(2001, .queued)] && cancelled[3] == [.reply(2002, .heldDialog)], "\(cancelled)")
        check("queue: an ask that ends with the phase still reading permission frees the queue, one prompt per move",
              cancelled[4] == [.dispatch(2001, lines: ["behind the turn"])] && cancelled[6].isEmpty
                  && cancelled[7] == [.dispatch(2002, lines: ["while the ask waits"])]
                  && replies(cancelled) == ["2001 queued", "2002 held_dialog", "2001 delivered", "2002 delivered"],
              "\(cancelled)")

        let lag = scenario("lag-after-turn")
        check("queue: a box still drawn busy right after Stop holds the prompt 1 s, not 10",
              lag[4].isEmpty && lag[5].isEmpty && lag[6] == [.dispatch(1401, lines: ["4+4"])], "\(lag)")
        check("queue: the quiet window after a fast turn holds the next prompt 1 s, not 10",
              lag[9] == [.dispatch(1402, lines: ["8+8"])] && lag[10].isEmpty
                  && lag[11] == [.dispatch(1402, lines: ["8+8"])], "\(lag)")
        let backoff = scenario("lag-backs-off")
        let again: [PromptAction] = [.dispatch(1501, lines: ["behind a slow redraw"])]
        check("queue: lag holds back off 1, 2, 4, 8, then 10 s, and a draft hold waits 10 s and starts the backoff over",
              [3, 6, 8, 10, 13, 16, 18].allSatisfy { backoff[$0] == again } && [5, 12, 15].allSatisfy { backoff[$0].isEmpty }
                  && replies(backoff) == ["1501 held_busy", "1501 held_draft", "1501 held_busy", "1501 delivered"],
              "\(backoff)")
        let changes = scenario("reaction-changes")
        check("queue: a reaction is sent only when it changes, and a text hold is told once",
              replies(changes) == ["1901 queued", "1901 held_dialog", "1901 held_draft",
                                   "1901 held_normal", "1901 held_busy", "1901 delivered"]
                  && dispatched(changes).count == 11, "\(replies(changes)) \(dispatched(changes))")
        let moved = scenario("lag-resets-on-move")
        check("queue: a turn between lag holds starts the backoff over at 1 s",
              moved[8] == [.dispatch(1601, lines: ["held through a turn"])] && moved[10].isEmpty
                  && moved[11] == [.dispatch(1601, lines: ["held through a turn"])], "\(moved)")
        let resumed = scenario("lag-resets-on-end")
        check("queue: a resumed session's first lag hold waits 1 s, whatever the ended session's holds were",
              resumed[7] == [.reply(1701, .ended)] && resumed[11].isEmpty
                  && resumed[12] == [.dispatch(1702, lines: ["first after a resume"])], "\(resumed)")

        let interrupt = scenario("interrupt-frees")
        let freed: [PromptAction] = [.dispatch(1901, lines: ["behind an interrupted turn"])]
        check("queue: an interrupt frees the queued prompt while the phase still reads thinking, and a busy box holds it",
              interrupt[2] == freed && interrupt[3].isEmpty && interrupt[4].isEmpty && interrupt[5] == freed
                  && replies(interrupt) == ["1901 queued", "1901 delivered", "1902 queued", "1902 delivered"]
                  && interrupt[7] == [.reply(1902, .queued)]
                  && interrupt[8] == [.dispatch(1902, lines: ["next waits for the turn"])], "\(interrupt)")
        let interruptMove = scenario("interrupt-then-move")
        check("queue: a phase change after an interrupt ends its hold on the queue",
              interruptMove[2] == [.dispatch(1911, lines: ["after a phase change"])] && interruptMove[5].isEmpty
                  && interruptMove[6] == [.dispatch(1911, lines: ["after a phase change"])], "\(interruptMove)")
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
            guard let want = screens[name]?["local"],
                  let screen = try? String(contentsOf: dir.appendingPathComponent("\(name).txt"), encoding: .utf8) else {
                check("box: \(name) has a capture and a local expectation", false)
                continue
            }
            let got = PromptBox.classifyPlain(screen).kind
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
        let marked = rig.recorder.take()
        check("bridge: an idle session's prompt goes straight to delivery and is marked delivered",
              rig.deliveries.lines == [["PROMPT-SENTINEL one"]]
                  && marked.compactMap { if case .notice(_, _, let to, let reply, _) = $0 { "\(to) \(reply.rawValue)" } else { nil } }
                  == ["40 delivered"], "\(rig.deliveries.lines) \(marked)")
        if let op = marked.first {
            let call = op.calls(chatId: -100).first
            let fields = (try? JSONSerialization.jsonObject(with: call?.body ?? Data())) as? [String: Any] ?? [:]
            let reaction = (fields["reaction"] as? [[String: Any]])?.first ?? [:]
            check("bridge: delivery is a reaction on the owner's message, not a message",
                  call?.method == "setMessageReaction" && fields["message_id"] as? Int == 40
                      && reaction["type"] as? String == "emoji" && reaction["emoji"] as? String == "\u{1F440}"
                      && fields["text"] == nil, "\(fields)")
        }
        check("bridge: the prompt's ref is on disk before it is typed",
              rig.deliveries.pendingAtDelivery.first?.contains("\"messageId\":40") == true
                  && rig.deliveries.pendingAtDelivery.first?.contains("queuedPrompt") == true,
              rig.deliveries.pendingAtDelivery.first ?? "")
        check("bridge: the typed prompt's ref leaves the file", !rig.pendingFile.contains("\"messageId\":40"), rig.pendingFile)
        rig.apply(.userPromptSubmit(prompt: "PROMPT-SENTINEL one"))
        check("bridge: the delivered prompt's echo is skipped", rig.echoes() == 0)

        rig.bridge.prompt(thread: 55, messageId: 41, text: "PROMPT-SENTINEL two")
        let queued = rig.recorder.take()
        let queuedReply = queued.compactMap { if case .notice(_, let thread, let to, let reply, _) = $0 { (thread, to, reply) } else { nil } }
        check("bridge: a prompt while Claude works is queued and marked in its topic",
              queuedReply.count == 1 && queuedReply.first?.0 == 55 && queuedReply.first?.1 == 41
                  && queuedReply.first?.2 == .queued && rig.deliveries.lines.count == 1, "\(queued)")
        if let op = queued.first {
            let call = op.calls(chatId: -100).first
            let fields = (try? JSONSerialization.jsonObject(with: call?.body ?? Data())) as? [String: Any] ?? [:]
            let reaction = (fields["reaction"] as? [[String: Any]])?.first ?? [:]
            check("bridge: the queued mark is a yawning reaction on the owner's message, not a message",
                  call?.method == "setMessageReaction" && fields["message_id"] as? Int == 41
                      && reaction["emoji"] as? String == "\u{1F971}" && fields["text"] == nil, "\(fields)")
        }
        check("bridge: the queued prompt's ref is on disk without its text",
              rig.pendingFile.contains("\"messageId\":41") && rig.pendingFile.contains("queuedPrompt")
                  && !rig.pendingFile.contains("SENTINEL"), rig.pendingFile)

        rig.apply(.stop(lastAssistantMessage: "Done."))
        check("bridge: the next move into done sends the queued prompt",
              rig.deliveries.lines.last == ["PROMPT-SENTINEL two"] && rig.deliveries.lines.count == 2)
        check("bridge: a delivered prompt leaves the file", !rig.pendingFile.contains("\"messageId\":41"), rig.pendingFile)
        _ = rig.recorder.take()
        rig.apply(.userPromptSubmit(prompt: "typed at the Local Machine"))
        check("bridge: a prompt typed at the Local Machine still echoes", rig.echoes() == 1)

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
        check("bridge: a bridge with no terminal writer tells the owner the prompt failed",
              fresh.notices().map(\.1) == [.failed] && !fresh.pendingFile.contains("\"messageId\":50"), fresh.pendingFile)
        try? FileManager.default.removeItem(at: fresh.dir)
    }

    /// The Local Machine retries a held prompt on its 1 s prompt tick, 10 s after the hold, as the Remote Machine does.
    private static func checkPromptRetryTick() {
        let dir = promptDir("tick")
        defer { try? FileManager.default.removeItem(at: dir) }
        let rig = PromptRig(dir: dir)
        rig.deliveries.next = .heldDraft
        rig.bridge.prompt(thread: 55, messageId: 80, text: "PROMPT-SENTINEL held")
        check("tick: a draft at delivery holds the prompt with one reply", rig.notices().map(\.1) == [.heldDraft])
        rig.deliveries.next = .delivered
        rig.deliveries.now += 9.5
        rig.bridge.tickPrompts()
        check("tick: nothing is typed before the 10 s retry", rig.deliveries.lines.count == 1)
        rig.deliveries.now += 0.5
        rig.bridge.tickPrompts()
        check("tick: the prompt tick types it at 10 s and marks it",
              rig.deliveries.lines.count == 2 && rig.notices().map(\.1) == [.delivered])
        rig.deliveries.now += 30
        rig.bridge.tick()
        check("tick: the 60 s list tick no longer drives prompts", rig.deliveries.lines.count == 2)
    }

    /// The answer to a Telegram prompt replies to the owner's message, so two prompts sent while Claude was busy
    /// each get their own answer; a turn started anywhere else posts plainly.
    private static func checkPromptThreading() {
        let dir = promptDir("thread")
        defer { try? FileManager.default.removeItem(at: dir) }
        let rig = PromptRig(dir: dir)
        rig.apply(.stop(lastAssistantMessage: "Ready."))
        _ = rig.recorder.take()

        rig.bridge.prompt(thread: 55, messageId: 40, text: "PROMPT-SENTINEL what is 7+7")
        rig.bridge.prompt(thread: 55, messageId: 41, text: "PROMPT-SENTINEL what is 8+8")
        check("thread: the first prompt is typed and the second waits", rig.deliveries.lines.count == 1
                  && rig.notices().map { "\($0.0) \($0.1.rawValue)" } == ["40 delivered", "41 queued"])
        rig.apply(.userPromptSubmit(prompt: "PROMPT-SENTINEL what is 7+7"))
        rig.apply(.stop(lastAssistantMessage: "14"))
        check("thread: the first answer replies to the first prompt", rig.answers() == ["40"])
        check("thread: the queued prompt goes next", rig.deliveries.lines.last == ["PROMPT-SENTINEL what is 8+8"])

        rig.apply(.userPromptSubmit(prompt: "PROMPT-SENTINEL what is 8+8"))
        let long = "16. " + String(repeating: "Eight and eight make sixteen. ", count: 150)
        rig.apply(.stop(lastAssistantMessage: long))
        check("thread: a multi-part answer replies with its first part only, to the second prompt",
              rig.answers() == ["41,-"], "\(TelegramHTML.parts(long).count) parts")

        rig.apply(.userPromptSubmit(prompt: "typed at the Local Machine"))
        rig.apply(.stop(lastAssistantMessage: "From the Local Machine."))
        check("thread: a turn typed at the Local Machine posts plainly", rig.answers() == ["-"])

        rig.bridge.prompt(thread: 55, messageId: 42, text: "PROMPT-SENTINEL what is 9+9")
        _ = rig.notices()
        rig.apply(.userPromptSubmit(prompt: "typed at the Local Machine first"))
        rig.apply(.stop(lastAssistantMessage: "Local Machine first."))
        check("thread: a prompt typed at the Local Machine before the delivered one arrives is not threaded",
              rig.answers() == ["-"])

        rig.bridge.prompt(thread: 55, messageId: 43, text: "PROMPT-SENTINEL fails")
        _ = rig.notices()
        rig.apply(.userPromptSubmit(prompt: "PROMPT-SENTINEL fails"))
        rig.apply(.stopFailure(error: "rate_limit"))
        check("thread: a turn that ends in an error replies with the error", rig.answers() == ["43"])

        rig.apply(.stop(lastAssistantMessage: "Recovered."))
        _ = rig.recorder.take()
        rig.bridge.prompt(thread: 55, messageId: 44, text: "PROMPT-SENTINEL interrupted")
        _ = rig.notices()
        rig.apply(.userPromptSubmit(prompt: "PROMPT-SENTINEL interrupted"))
        rig.apply(.notification(message: "Claude is waiting for your input", type: "idle_prompt"))
        _ = rig.recorder.take()
        rig.apply(.userPromptSubmit(prompt: "<task-notification>\n<task-id>bt1</task-id>\n</task-notification>"))
        rig.apply(.stop(lastAssistantMessage: "The job finished."))
        check("thread: an interrupted turn's prompt does not thread the next system turn", rig.answers() == ["-"])

        rig.bridge.prompt(thread: 55, messageId: 45, text: "PROMPT-SENTINEL across a restart")
        _ = rig.notices()
        rig.apply(.userPromptSubmit(prompt: "PROMPT-SENTINEL across a restart"))
        let recorder = PromptTransport()
        let relaunch = TelegramBridge(store: SessionStore(engine: Engine(path: "/nonexistent")), supportDir: dir,
                                      isEnabled: { true }, transport: recorder, log: { _ in })
        relaunch.start()
        relaunch.handle(.telegram(.reply(rig.key, text: "After the restart.")))
        let posted = recorder.take().compactMap { op -> MessagePost? in
            if case .postMessage(_, _, let post) = op { post } else { nil }
        }
        check("thread: after a restart the turn's answer posts plainly, never to another prompt",
              posted.count == 1 && posted.first?.replyTo == nil, "\(posted)")
        check("thread: no prompt text reaches the log", !rig.log.all.contains { $0.contains("SENTINEL") })
    }

    /// The answer to a Telegram prompt, once Telegram has taken it, puts a party popper on the prompt message.
    private static func checkAnsweredReaction() {
        let dir = promptDir("answered")
        defer { try? FileManager.default.removeItem(at: dir) }
        let rig = PromptRig(dir: dir)
        rig.apply(.stop(lastAssistantMessage: "Ready."))
        _ = rig.recorder.take()

        rig.bridge.prompt(thread: 55, messageId: 40, text: "PROMPT-SENTINEL one")
        _ = rig.notices()
        rig.apply(.userPromptSubmit(prompt: "PROMPT-SENTINEL one"))
        rig.apply(.stop(lastAssistantMessage: "First answer."))
        let posts = rig.recorder.take().filter { if case .postMessage = $0 { true } else { false } }
        rig.bridge.finish(posts[0], .failed(code: 400, description: "refused"))
        check("answered: an answer Telegram refused marks nothing", rig.notices().isEmpty)
        rig.bridge.finish(posts[0], .ok(TelegramReply(messageId: 500)))
        let marks = rig.recorder.take()
        let notices = marks.compactMap { if case .notice(_, _, let to, let reply, _) = $0 { (to, reply) } else { nil } }
        check("answered: a posted answer puts a party popper on the prompt it answers",
              notices.count == 1 && notices.first?.0 == 40 && notices.first?.1 == .answered, "\(notices)")
        if let op = marks.first(where: { if case .notice = $0 { true } else { false } }),
           let call = op.calls(chatId: -100).first {
            let fields = (try? JSONSerialization.jsonObject(with: call.body)) as? [String: Any] ?? [:]
            let reaction = (fields["reaction"] as? [[String: Any]])?.first ?? [:]
            check("answered: the mark is a setMessageReaction of the party popper, with no text",
                  call.method == "setMessageReaction" && fields["message_id"] as? Int == 40
                      && reaction["emoji"] as? String == "\u{1F389}" && fields["text"] == nil, "\(fields)")
        }

        rig.apply(.userPromptSubmit(prompt: "typed at the Mac"))
        rig.apply(.stop(lastAssistantMessage: "Plain answer."))
        let plain = rig.recorder.take().filter { if case .postMessage = $0 { true } else { false } }
        plain.forEach { rig.bridge.finish($0, .ok(TelegramReply(messageId: 501))) }
        check("answered: an answer that replies to no prompt marks nothing", rig.notices().isEmpty)

        rig.apply(.stop(lastAssistantMessage: "Ready again."))
        _ = rig.recorder.take()
        rig.bridge.prompt(thread: 55, messageId: 41, text: "PROMPT-SENTINEL two")
        _ = rig.notices()
        rig.apply(.userPromptSubmit(prompt: "PROMPT-SENTINEL two"))
        rig.apply(.stopFailure(error: "rate_limit"))
        let failures = rig.recorder.take().filter { if case .postMessage = $0 { true } else { false } }
        failures.forEach { rig.bridge.finish($0, .ok(TelegramReply(messageId: 502))) }
        let flames = rig.recorder.take().compactMap { op -> (Int, PromptReply, String)? in
            guard case .notice(_, _, let to, let reply, _) = op else { return nil }
            let body = op.calls(chatId: -100).first.flatMap { String(data: $0.body, encoding: .utf8) } ?? ""
            return (to, reply, body)
        }
        check("answered: an error reply puts a flame on the prompt, not a party popper",
              flames.count == 1 && flames.first?.0 == 41 && flames.first?.1 == .errored
                  && flames.first?.2.contains("\u{1F525}") == true, "\(flames)")
    }

    /// A reaction is one call per message, so the party popper must reach Telegram after the eyes it replaces.
    private static func checkReactionOrder() {
        let key = SessionKey(host: SessionKey.local, sessionId: "b6f2544e-fb61-4cc9-811d-6f6f217ab16b")
        func mark(_ reply: PromptReply, _ id: Int) -> TelegramOp {
            TopicOp.notice(key, threadId: 55, replyTo: 40, reply: reply, id: id).telegramOp(chatId: -100) { _ in }
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var box = TelegramOutbox()
        box.put(mark(.delivered, 1), now: now)
        box.put(mark(.answered, 2), now: now)
        var order: [String] = []
        for _ in 0..<2 {
            if case .send(let entry) = box.next(now: now) {
                order.append(entry.op.calls.first.map { String(data: $0.body, encoding: .utf8) ?? "" } ?? "")
            }
        }
        check("order: the eyes go before the party popper that replaces them",
              order.count == 2 && order[0].contains("\u{1F440}") && order[1].contains("\u{1F389}"), "\(order)")

        var held = TelegramOutbox()
        held.put(mark(.delivered, 3), now: now)
        guard case .send(let eyes) = held.next(now: now) else {
            check("order: the eyes are due first", false)
            return
        }
        held.requeue(eyes, from: 0, at: now.addingTimeInterval(5), attempts: 1)
        held.put(mark(.answered, 4), now: now)
        var waited = false
        if case .wait = held.next(now: now) { waited = true }
        check("order: a party popper never passes eyes that are backing off", waited)
        guard case .send(let late) = held.next(now: now.addingTimeInterval(5)),
              late.op.calls.first.map({ String(data: $0.body, encoding: .utf8) ?? "" })?.contains("\u{1F440}") == true else {
            check("order: the eyes go once their backoff ends", false)
            return
        }
        check("order: the eyes go once their backoff ends, then the party popper", {
            if case .send(let next) = held.next(now: now.addingTimeInterval(6)) {
                return next.op.calls.first.map { String(data: $0.body, encoding: .utf8) ?? "" }?.contains("\u{1F389}") == true
            }
            return false
        }())
    }

    private static func checkUntypedPromptEcho() {
        let cases: [(PromptOutcome, String)] = [(.heldBusy, "PROMPT-SENTINEL run the tests"),
                                                (.failed, "please PROMPT-SENTINEL run the tests now")]
        for (outcome, typed) in cases {
            let dir = promptDir("untyped")
            defer { try? FileManager.default.removeItem(at: dir) }
            let rig = PromptRig(dir: dir)
            rig.apply(.stop(lastAssistantMessage: "Ready."))
            _ = rig.recorder.take()
            rig.deliveries.next = outcome
            rig.bridge.prompt(thread: 55, messageId: 50, text: "PROMPT-SENTINEL run the tests")
            check("untyped \(outcome.rawValue): the prompt was not typed",
                  rig.notices().map(\.1) == [outcome == .failed ? .failed : .heldBusy])
            rig.apply(.userPromptSubmit(prompt: typed))
            check("untyped \(outcome.rawValue): the same text typed at the Local Machine is echoed", rig.echoes() == 1)
            rig.apply(.stop(lastAssistantMessage: "Tests pass."))
            check("untyped \(outcome.rawValue): its answer replies to no prompt", rig.answers() == ["-"])
        }
    }

    private static func checkPromptUnreachable(samplesDir: URL) {
        let empty = localFixture(samplesDir, "after-turn")
        let place = SessionPlace.iterm("w0t1p0:637FAEA7-70E8-4C79-B9BD-68BFD7719091")
        func rig(_ name: String, _ fake: FakeITerm) -> (PromptRig, URL) {
            let dir = promptDir(name)
            let rig = PromptRig(dir: dir)
            let delivery = LocalPromptDelivery(script: fake, vim: { false }, log: { rig.log.append($0) })
            rig.deliveries.through = { delivery.deliver(prompt: $0, place: place, lines: $1, sid8: "b6f2544e") }
            rig.apply(.userPromptSubmit(prompt: "typed at the Local Machine"))
            return (rig, dir)
        }

        let flaky = FakeITerm(screen: .failed(-1719), typing: .sent)
        let (once, onceDir) = rig("unreachable-once", flaky)
        defer { try? FileManager.default.removeItem(at: onceDir) }
        once.bridge.prompt(thread: 55, messageId: 90, text: "PROMPT-SENTINEL queued")
        let queued = once.notices().map(\.1)
        once.apply(.stop(lastAssistantMessage: "Done."))
        let afterFailure = once.notices().map(\.1)
        flaky.answer = .text(empty)
        once.deliveries.now += PromptQueue.retry
        once.bridge.tickPrompts()
        check("unreachable: a queued prompt whose read fails once with -1719 says so once, is retried and delivered, with no failed reply",
              queued == [.queued] && afterFailure == [.heldUnknown] && once.notices().map(\.1) == [.delivered]
                  && flaky.typed.map(\.text) == ["PROMPT-SENTINEL queued"], "\(queued) \(afterFailure) \(flaky.typed.count)")

        let broken = FakeITerm(screen: .text(empty), typing: .failed(-1719))
        let (kept, keptDir) = rig("unreachable-kept", broken)
        defer { try? FileManager.default.removeItem(at: keptDir) }
        kept.bridge.prompt(thread: 55, messageId: 91, text: "PROMPT-SENTINEL never typed")
        _ = kept.notices()
        kept.apply(.stop(lastAssistantMessage: "Done."))
        var replies = [kept.notices().map(\.1)]
        for _ in 0..<2 {
            kept.deliveries.now += PromptQueue.retry
            kept.bridge.tickPrompts()
            replies.append(kept.notices().map(\.1))
        }
        kept.deliveries.now += PromptQueue.retry
        kept.bridge.tickPrompts()
        check("unreachable: a prompt whose write keeps failing gets one failed reply on the third attempt",
              replies == [[.heldUnknown], [], [.failed]] && broken.typed.count == 3 && kept.notices().isEmpty
                  && !kept.pendingFile.contains("\"messageId\":91"), "\(replies) \(broken.typed.count)")
        check("unreachable: each attempt logs its number and no prompt text",
              kept.log.all.filter { $0.contains("type-failed code=-1719") }.count == 3
                  && !kept.log.all.contains { $0.contains("SENTINEL") }, kept.log.all.joined(separator: "|"))
    }

    private static func checkPromptAttempts(samplesDir: URL) {
        let refused = [-1728, -1719, -1743, -600, -1708, -1700]
        let ambiguous = [-1712, -609, -10000, 0]
        check("local delivery: a text write iTerm2 refused before typing retries, and any other error may have typed",
              refused.allSatisfy { ITermTyping(textWriteError: $0) == .failed($0) }
                  && ambiguous.allSatisfy { ITermTyping(textWriteError: $0) == .partial($0) })

        let empty = localFixture(samplesDir, "after-turn")
        let place = SessionPlace.iterm("w0t1p0:637FAEA7-70E8-4C79-B9BD-68BFD7719091")
        let fake = FakeITerm(screen: .text(empty), typing: .failed(-1728))
        var logged: [String] = []
        let delivery = LocalPromptDelivery(script: fake, vim: { false }, log: { logged.append($0) })
        func send(_ prompt: Int, _ times: Int) -> [PromptOutcome] {
            (0..<times).map { _ in delivery.deliver(prompt: prompt, place: place, lines: ["PROMPT-SENTINEL"], sid8: "b6f2544e") }
        }
        let dropped = send(90, 2)
        let next = send(91, 3)
        check("local delivery: a prompt after one dropped with two failures still gets three attempts",
              dropped == [.heldUnknown, .heldUnknown] && next == [.heldUnknown, .heldUnknown, .failed]
                  && logged.filter { $0.contains("type-failed") }.suffix(3) == (1...3).map { "tg prompt iterm b6f2544e type-failed code=-1728 attempt=\($0)/3" },
              "\(dropped) \(next) \(logged)")
        let fourth = send(91, 1)
        check("local delivery: a fourth attempt after a final failure starts over",
              fourth == [.heldUnknown] && logged.last == "tg prompt iterm b6f2544e type-failed code=-1728 attempt=1/3",
              "\(fourth) \(logged.last ?? "")")

        func rig(_ name: String, _ shared: LocalPromptDelivery) -> (PromptRig, URL) {
            let dir = promptDir(name)
            let rig = PromptRig(dir: dir)
            rig.deliveries.through = { shared.deliver(prompt: $0, place: place, lines: $1, sid8: "b6f2544e") }
            return (rig, dir)
        }
        func retry(_ rig: PromptRig) -> [PromptReply] {
            rig.deliveries.now += PromptQueue.retry
            rig.bridge.tickPrompts()
            return rig.notices().map(\.1)
        }

        let direct = FakeITerm(screen: .text(empty), typing: .failed(-1719))
        let (idle, idleDir) = rig("attempts-direct", LocalPromptDelivery(script: direct, vim: { false }, log: { _ in }))
        defer { try? FileManager.default.removeItem(at: idleDir) }
        idle.bridge.prompt(thread: 55, messageId: 92, text: "PROMPT-SENTINEL typed at once")
        let replies = [idle.notices().map(\.1), retry(idle), retry(idle)]
        check("unreachable: a prompt typed on arrival gets one held_unknown reply, then failed on the third attempt",
              replies == [[.heldUnknown], [], [.failed]] && direct.typed.count == 3 && retry(idle).isEmpty,
              "\(replies) \(direct.typed.count)")

        let shared = FakeITerm(screen: .text(empty), typing: .failed(-1719))
        let sharedDelivery = LocalPromptDelivery(script: shared, vim: { false }, log: { _ in })
        let (ending, endingDir) = rig("attempts-ended", sharedDelivery)
        defer { try? FileManager.default.removeItem(at: endingDir) }
        ending.apply(.userPromptSubmit(prompt: "typed at the Local Machine"))
        ending.bridge.prompt(thread: 55, messageId: 93, text: "PROMPT-SENTINEL first")
        ending.apply(.stop(lastAssistantMessage: "Done."))
        _ = ending.notices()
        _ = retry(ending)
        ending.apply(.sessionEnd(reason: "exit"))
        let endReplies = ending.notices().map(\.1)
        let (later, laterDir) = rig("attempts-later", sharedDelivery)
        defer { try? FileManager.default.removeItem(at: laterDir) }
        later.bridge.prompt(thread: 55, messageId: 94, text: "PROMPT-SENTINEL later")
        let laterReplies = [later.notices().map(\.1), retry(later), retry(later)]
        check("unreachable: a prompt the session's end took after two failures leaves the next prompt all three attempts",
              shared.typed.count == 5 && endReplies == [.ended] && laterReplies == [[.heldUnknown], [], [.failed]],
              "\(shared.typed.count) \(endReplies) \(laterReplies)")
    }

    private static func checkPromptBridgeRestart() async {
        let dir = promptDir("restart")
        defer { try? FileManager.default.removeItem(at: dir) }
        let rig = PromptRig(dir: dir)
        rig.apply(.userPromptSubmit(prompt: "typed at the Local Machine"))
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
