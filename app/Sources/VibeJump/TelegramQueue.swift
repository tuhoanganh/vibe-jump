import Foundation

enum TelegramPriority: Int, CaseIterable, Comparable, Sendable {
    case ask = 0
    case lifecycle = 1
    case reply = 2
    case notice = 3
    case progress = 4
    case status = 5

    static func < (lhs: TelegramPriority, rhs: TelegramPriority) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// One queued unit. Its calls run in order and each spends one budget slot, so a send plus pin costs 2.
struct TelegramOp: Sendable {
    let key: String
    let priority: TelegramPriority
    let calls: [TelegramCall]
    let statusTopic: Int?
    /// The session this op serves, for a topic-misroute log line. Nil outside a session.
    let sid8: String?
    /// A lifecycle op may repeat the same call after an intervening state change, as a reopen does after a close.
    let dedupe: Bool
    /// A write to the chat keeps the 1 s gap and spends the 20-per-61 s window. A callback answer writes nothing
    /// there, so it skips the gap, the window, and a held tier: the client stops the pressed button's spinner
    /// without waiting behind the press's edit or a full window. The Remote Machine bridge's `topics.paced` is the same rule.
    let paced: Bool
    /// The topic a message from this op lands in. A topic's messages go out in queue order whatever their tier.
    let thread: Int?
    let onResult: @Sendable (TelegramResult) -> Void

    init(key: String, priority: TelegramPriority, calls: [TelegramCall], statusTopic: Int? = nil,
         sid8: String? = nil, dedupe: Bool = true, paced: Bool = true, thread: Int? = nil,
         onResult: @escaping @Sendable (TelegramResult) -> Void = { _ in }) {
        self.key = key
        self.priority = priority
        self.calls = calls
        self.statusTopic = statusTopic
        self.sid8 = sid8
        self.dedupe = dedupe
        self.paced = paced
        self.thread = thread
        self.onResult = onResult
    }
}

struct TelegramOutbox {
    /// A test instance can widen the window budget, because its stub does not rate-limit and a long
    /// script of hook samples would otherwise spend a minute waiting for the real 20-per-minute cap.
    static let budget: Int = {
        let env = ProcessInfo.processInfo.environment
        guard env["VIBE_JUMP_SUPPORT_DIR"]?.isEmpty == false,
              let raw = env["VIBE_JUMP_TG_BUDGET"], let limit = Int(raw), limit > 0
        else { return 20 }
        return limit
    }()
    static let askReserve = 1
    static let window: TimeInterval = 61
    static let minimumGap: TimeInterval = 1
    static let statusFloor: TimeInterval = {
        let env = ProcessInfo.processInfo.environment
        guard env["VIBE_JUMP_SUPPORT_DIR"]?.isEmpty == false,
              let raw = env["VIBE_JUMP_TG_STATUS_FLOOR"], let seconds = TimeInterval(raw), seconds >= 0
        else { return 20 }
        return seconds
    }()
    private static let retryDelays: [TimeInterval] = [1, 2, 4, 8, 16, 30]

    struct Pending: Sendable {
        let op: TelegramOp
        let seq: Int
        var from: Int
        var attempts: Int
        var notBefore: Date
    }

    enum Step {
        case send(Pending)
        case wait(until: Date)
        case idle
    }

    private(set) var pausedUntil: Date?
    private var pending: [String: Pending] = [:]
    private var sent: [Date] = []
    private var statusSent: [Int: Date] = [:]
    private var lastSent: [String: [TelegramCall]] = [:]
    private var lastCall: Date?
    private var seq = 0

    static func retryDelay(after attempts: Int) -> TimeInterval {
        retryDelays[min(max(attempts, 1), retryDelays.count) - 1]
    }

    mutating func put(_ op: TelegramOp, now: Date) {
        guard !op.calls.isEmpty, !op.dedupe || lastSent[op.key] != op.calls else { return }
        seq += 1
        pending[op.key] = Pending(op: op, seq: seq, from: 0, attempts: 0, notBefore: now)
    }

    mutating func next(now: Date) -> Step {
        let horizon = now.addingTimeInterval(-Self.window)
        while let first = sent.first, first <= horizon { sent.removeFirst() }
        if pending.isEmpty { return .idle }
        if let pausedUntil, pausedUntil > now { return .wait(until: pausedUntil) }
        let gapEnds = lastCall.map { $0.addingTimeInterval(Self.minimumGap) }
        var blockedUntil: Date?
        // An op waiting on backoff or budget holds the later ops of its tier, so a tier stays FIFO.
        // The gap holds every paced op alike, so it holds no tier.
        var heldTiers: Set<TelegramPriority> = []
        for entry in pending.values.sorted(by: { ($0.op.priority, $0.seq) < ($1.op.priority, $1.seq) }) {
            if entry.op.paced, heldTiers.contains(entry.op.priority) { continue }
            // A post that is not its topic's turn yet holds nothing, so its backoff never delays another topic.
            if let thread = entry.op.thread {
                let ahead = pending.values.filter { $0.op.thread == thread && $0.seq < entry.seq }
                if !ahead.isEmpty && !overtakesProgress(entry, ahead) { continue }
            }
            if entry.notBefore > now {
                blockedUntil = earlier(blockedUntil, entry.notBefore)
                // A callback answer orders nothing, so its backoff holds nothing.
                if entry.op.paced { heldTiers.insert(entry.op.priority) }
                continue
            }
            if entry.op.paced, let gapEnds, gapEnds > now {
                blockedUntil = earlier(blockedUntil, gapEnds)
                continue
            }
            if let topic = entry.op.statusTopic, let last = statusSent[topic],
               last.addingTimeInterval(Self.statusFloor) > now {
                blockedUntil = earlier(blockedUntil, last.addingTimeInterval(Self.statusFloor))
                continue
            }
            let cap = entry.op.priority == .ask ? Self.budget : Self.budget - Self.askReserve
            if entry.op.paced, sent.count + entry.op.calls.count > cap {
                let needed = sent.count + entry.op.calls.count - cap
                if sent.count >= needed, needed > 0 {
                    blockedUntil = earlier(blockedUntil, sent[needed - 1].addingTimeInterval(Self.window))
                }
                heldTiers.insert(entry.op.priority)
                continue
            }
            pending[entry.op.key] = nil
            return .send(entry)
        }
        if let blockedUntil { return .wait(until: blockedUntil) }
        return .idle
    }

    /// In-between text yields its place in the topic to an ask, which blocks the owner, and to any other message
    /// only when the window lacks room for the text's unsent calls and the message's, so an answer never waits on
    /// the budget behind it. The Remote Machine bridge's `Outbox._overtakes_progress` is the same rule.
    private func overtakesProgress(_ entry: Pending, _ ahead: [Pending]) -> Bool {
        guard entry.op.priority != .progress, ahead.allSatisfy({ $0.op.priority == .progress }) else { return false }
        if entry.op.priority == .ask { return true }
        let unsent = ahead.reduce(0) { $0 + $1.op.calls.count - $1.from } + entry.op.calls.count - entry.from
        return sent.count + unsent > Self.budget - Self.askReserve
    }

    /// An op of a higher tier is due, so a multi-call op in flight yields to it between two calls.
    func outranks(_ priority: TelegramPriority, now: Date) -> Bool {
        pending.values.contains { $0.op.priority < priority && $0.notBefore <= now }
    }

    mutating func recordCall(now: Date, statusTopic: Int?, paced: Bool) {
        if paced {
            sent.append(now)
            lastCall = now
        }
        if let statusTopic { statusSent[statusTopic] = now }
    }

    mutating func succeeded(_ op: TelegramOp) {
        if op.dedupe { lastSent[op.key] = op.calls }
        if pending[op.key]?.op.calls == op.calls { pending[op.key] = nil }
    }

    mutating func pause(until: Date) {
        pausedUntil = pausedUntil.map { max($0, until) } ?? until
    }

    mutating func requeue(_ entry: Pending, from: Int, at: Date, attempts: Int) {
        guard pending[entry.op.key] == nil else { return }
        var next = entry
        next.from = from
        next.attempts = attempts
        next.notBefore = at
        pending[entry.op.key] = next
    }

    private func earlier(_ lhs: Date?, _ rhs: Date) -> Date {
        lhs.map { min($0, rhs) } ?? rhs
    }
}

actor TelegramBotQueue {
    enum Progress { case more, idle }

    private let client: TelegramClient
    private let clock: @Sendable () -> Date
    private let sleeper: @Sendable (TimeInterval) async -> Void
    private let log: @Sendable (String) -> Void
    private var outbox = TelegramOutbox()
    private var driver: Task<Void, Never>?
    /// The timed wake for the op the outbox holds back. A new op cancels it and is weighed at once.
    private var alarm: Task<Void, Never>?

    init(client: TelegramClient, clock: @escaping @Sendable () -> Date = { Date() },
         sleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in await TelegramBotQueue.realSleep(seconds) },
         log: @escaping @Sendable (String) -> Void = { AppLog.write($0) }) {
        self.client = client
        self.clock = clock
        self.sleeper = sleep
        self.log = log
    }

    nonisolated func enqueue(_ op: TelegramOp) {
        Task { await self.send(op) }
    }

    func send(_ op: TelegramOp) {
        outbox.put(op, now: clock())
        drive()
    }

    func stageForTest(_ op: TelegramOp) {
        outbox.put(op, now: clock())
    }

    /// Returns once nothing is being sent. An armed wake may still be waiting.
    func settleForTest() async {
        while let driver { await driver.value }
    }

    /// One send or one wait, for a caller that drains the queue itself.
    func step() async -> Progress {
        switch outbox.next(now: clock()) {
        case .idle:
            return .idle
        case .wait(let until):
            await sleeper(max(0, until.timeIntervalSince(clock())))
            return .more
        case .send(let entry):
            await deliver(entry)
            return .more
        }
    }

    /// The driver never sleeps. A status floor, the budget, or a backoff arms a timed wake instead, so an
    /// ask enqueued during that wait goes as soon as the gap and the budget allow, not when the wait ends.
    private func drive() {
        guard driver == nil else { return }
        alarm?.cancel()
        alarm = nil
        driver = Task { await self.pump() }
    }

    private func pump() async {
        while true {
            switch outbox.next(now: clock()) {
            case .send(let entry):
                await deliver(entry)
            case .wait(let until):
                let delay = max(0, until.timeIntervalSince(clock()))
                let sleeper = self.sleeper
                alarm = Task { [weak self] in
                    await sleeper(delay)
                    guard !Task.isCancelled else { return }
                    await self?.drive()
                }
                driver = nil
                return
            case .idle:
                driver = nil
                return
            }
        }
    }

    private func deliver(_ entry: TelegramOutbox.Pending) async {
        let op = entry.op
        var reply: TelegramReply?
        for index in entry.from..<op.calls.count {
            if index > entry.from, outbox.outranks(op.priority, now: clock()) {
                outbox.requeue(entry, from: index, at: clock(), attempts: entry.attempts)
                return
            }
            let call = op.calls[index]
            let sent = await client.callDetailed(call.method, body: call.body, sid: op.sid8)
            switch sent.result {
            case .ok(let value):
                if reply == nil { reply = value }
                outbox.recordCall(now: clock(), statusTopic: op.statusTopic, paced: op.paced)
            case .retryAfter(let seconds):
                let now = clock()
                outbox.pause(until: now.addingTimeInterval(TimeInterval(seconds)))
                outbox.requeue(entry, from: index, at: now, attempts: entry.attempts)
                log("tg \(call.method) retry-after \(seconds)")
                return
            case .unreachable:
                let now = clock()
                let attempts = entry.attempts + 1
                outbox.requeue(entry, from: index,
                               at: now.addingTimeInterval(TelegramOutbox.retryDelay(after: attempts)), attempts: attempts)
                log("tg \(call.method) unreachable")
                return
            case .notModified:
                outbox.succeeded(op)
                op.onResult(.notModified)
                log("tg \(call.method) not-modified")
                return
            case .threadGone:
                if let misroute = sent.misroute {
                    outbox.recordCall(now: clock(), statusTopic: op.statusTopic, paced: op.paced)
                    deleteStray(misroute, chat: TelegramClient.requestedChat(call.body), sid8: op.sid8)
                }
                op.onResult(.threadGone)
                log("tg \(call.method) thread-gone")
                return
            case .failed(let code, let description):
                op.onResult(.failed(code: code, description: description))
                log("tg \(call.method) failed \(description)")
                return
            }
        }
        outbox.succeeded(op)
        op.onResult(.ok(reply ?? TelegramReply()))
    }

    /// A send into a deleted topic can land in General. The bot may delete its own messages in a
    /// supergroup without an admin right, so the stray is queued for deletion ahead of the topic's
    /// recreate; a refusal is logged and the stray stays. The queue retries a 429 or a network failure.
    private func deleteStray(_ misroute: TelegramClient.Misroute, chat: Int64?, sid8: String?) {
        let id = sid8 ?? "-"
        let message = misroute.messageId
        guard let chat else {
            log("tg stray delete failed \(id) reason=no-chat")
            return
        }
        let log = self.log
        let op = TelegramOp(key: "stray:\(chat):\(message)", priority: .lifecycle,
                            calls: [.json("deleteMessage", ["chat_id": chat, "message_id": message])],
                            dedupe: false) { result in
            switch result {
            case .ok, .notModified:
                log("tg stray deleted \(id) message=\(message)")
            case .failed(_, let description):
                log("tg stray delete failed \(id) reason=\(description)")
            case .threadGone:
                log("tg stray delete failed \(id) reason=gone")
            case .retryAfter, .unreachable:
                break
            }
        }
        outbox.put(op, now: clock())
    }

    private static func realSleep(_ seconds: TimeInterval) async {
        guard seconds > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(min(seconds, 3_600) * 1_000_000_000))
    }
}
