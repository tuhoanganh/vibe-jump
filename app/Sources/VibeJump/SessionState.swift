import Foundation

struct SessionKey: Hashable, Sendable {
    static let local = "local"
    static let localLabel = "This Machine"

    let host: String
    let sessionId: String

    init(host: String, sessionId: String) {
        self.host = host; self.sessionId = sessionId
    }

    init(_ request: HookRequest) {
        self.init(host: request.source.host ?? Self.local, sessionId: request.event.sessionId)
    }
}

enum SessionPlace: Hashable {
    case pane(host: String, pane: String)
    case iterm(String)

    init?(source: HookSource) {
        if let host = source.host, let pane = source.pane { self = .pane(host: host, pane: pane) }
        else if let iterm = source.iterm { self = .iterm(iterm) }
        else { return nil }
    }
}

struct PermissionAsk: Equatable {
    let tool: ToolCall
    let suggestions: [JSONValue]
}

struct AskedQuestion: Equatable {
    struct Option: Equatable {
        let label: String
        let description: String?
    }

    let question: String
    let header: String?
    let options: [Option]
    let multiSelect: Bool
}

struct QuestionAsk: Equatable {
    let tool: ToolCall
    let questions: [AskedQuestion]

    init?(tool: ToolCall) {
        guard tool.name == "AskUserQuestion", case .object(let input) = tool.input,
              case .array(let items)? = input["questions"] else { return nil }
        let parsed = items.compactMap(Self.parse)
        guard !parsed.isEmpty else { return nil }
        self.tool = tool
        self.questions = parsed
    }

    private static func parse(_ value: JSONValue) -> AskedQuestion? {
        guard case .object(let fields) = value, case .string(let question)? = fields["question"] else { return nil }
        func text(_ object: [String: JSONValue], _ key: String) -> String? {
            if case .string(let s)? = object[key] { return s }
            return nil
        }
        var options: [AskedQuestion.Option] = []
        if case .array(let raw)? = fields["options"] {
            options = raw.compactMap { item in
                guard case .object(let o) = item, let label = text(o, "label") else { return nil }
                return AskedQuestion.Option(label: label, description: text(o, "description"))
            }
        }
        var multiSelect = false
        if case .bool(let b)? = fields["multiSelect"] { multiSelect = b }
        return AskedQuestion(question: question, header: text(fields, "header"), options: options, multiSelect: multiSelect)
    }
}

enum AskOutcome {
    case allowed, denied, dismissed
}

enum SessionPhase: Equatable {
    case starting
    case working
    case thinking
    indirect case compacting(resume: SessionPhase)
    case failed(error: String)
    case waitingInput
    case needsPermission(PermissionAsk)
    case answeringQuestion(QuestionAsk)
    case done(lastMessage: String?)
    case ended(reason: String)

    var label: String {
        switch self {
        case .starting: "starting"
        case .working: "working"
        case .thinking: "thinking"
        case .compacting(let resume): "compacting(\(resume.label))"
        case .failed(let error): "failed(\(error))"
        case .waitingInput: "waitingInput"
        case .needsPermission(let ask): "needsPermission(\(ask.tool.name))"
        case .answeringQuestion(let ask): "answeringQuestion(\(ask.questions.count))"
        case .done: "done"
        case .ended(let reason): "ended(\(reason))"
        }
    }

    private var pendingCall: ToolCall? {
        switch self {
        case .needsPermission(let ask): ask.tool
        case .answeringQuestion(let ask): ask.tool
        default: nil
        }
    }

    private var pendingTool: String? { pendingCall?.name }

    var isEnded: Bool { if case .ended = self { true } else { false } }

    var isDone: Bool { if case .done = self { true } else { false } }

    var isFailed: Bool { if case .failed = self { true } else { false } }

    func prompt(for tool: ToolCall) -> HeldPrompt? {
        switch self {
        case .needsPermission(let ask) where ask.tool == tool && tool.name == PlanPrompt.toolName:
            .plan(PlanPrompt(tool))
        case .needsPermission(let ask) where ask.tool == tool && tool.name != "AskUserQuestion":
            .permission(PermissionPrompt(ask))
        case .answeringQuestion(let ask) where ask.tool == tool:
            .question(ask)
        default:
            nil
        }
    }

    func after(_ outcome: AskOutcome, of tool: ToolCall) -> SessionPhase {
        guard pendingCall == tool else { return self }
        switch outcome {
        case .allowed: return .working
        case .denied: return .thinking
        case .dismissed: return .waitingInput
        }
    }

    func after(_ kind: HookEventKind) -> SessionPhase {
        if case .sessionStart = kind { return .starting }
        if isEnded { return self }
        switch kind {
        case .userPromptSubmit:
            return .thinking
        case .preToolUse:
            return pendingTool == nil ? .working : self
        case .permissionRequest(let tool, let suggestions):
            if let question = QuestionAsk(tool: tool) { return .answeringQuestion(question) }
            return .needsPermission(PermissionAsk(tool: tool, suggestions: suggestions))
        case .postToolUse(let tool, _):
            return pendingTool.map { $0 != tool.name } == true ? self : .thinking
        case .notification(_, let type):
            guard type == "idle_prompt", [.starting, .working, .thinking].contains(self) else { return self }
            return .waitingInput
        case .stop(let message):
            return .done(lastMessage: message)
        case .sessionEnd(let reason):
            return .ended(reason: reason)
        case .preCompact:
            if case .compacting = self { return self }
            return .compacting(resume: self)
        case .postCompact:
            if case .compacting(let resume) = self { return resume }
            return self
        case .stopFailure(let error):
            return .failed(error: error ?? "unknown")
        case .sessionStart, .subagentStart, .subagentStop, .taskCreated, .taskCompleted, .unrecognized:
            return self
        }
    }
}

struct LiveSession: Equatable, Identifiable {
    let key: SessionKey
    var place: SessionPlace?
    var pid: Int32?
    var cwd: String
    var transcriptPath: String
    var phase: SessionPhase
    var lastEventAt: Date
    var lastPrompt: String? = nil
    var turnOrigin = TurnOrigin.system
    /// A user turn reached done while background work still ran, so its Finished waits for the system turn that reports the work done.
    var deferredFinish = false
    var model: String? = nil
    var effort: String? = nil
    var version: String? = nil
    var projectDir: String? = nil
    var sessionName: String? = nil
    var work = SessionWork()

    var id: SessionKey { key }

    /// A Stop while background work runs only hands the turn to it, so the session reads as working until the work ends.
    var status: CardStatus {
        phase.isDone && work.runningBackground > 0 ? .working : CardStatus(phase: phase)
    }

    /// A turn the user or a subagent started finishes normally. A system turn finishes only a chain whose earlier finish was deferred.
    var claimsFinish: Bool { turnOrigin.raisesFinished || deferredFinish }
}

enum SessionRow {
    case polled(Session, live: LiveSession?)
    case hookOnly(LiveSession)
}

struct PhaseChange {
    let key: SessionKey
    let old: SessionPhase
    let new: SessionPhase
    /// This Stop is the session's Finished: the phase reached done and no background work is left.
    var finishes: Bool = false
}

struct SessionTable {
    static let promptCap = 2000
    private(set) var records: [SessionKey: LiveSession] = [:]

    @discardableResult
    mutating func apply(_ request: HookRequest) -> PhaseChange? {
        if case .unrecognized = request.event.kind { return nil }
        let key = SessionKey(request)
        var record = records[key] ?? LiveSession(key: key, place: nil, pid: nil, cwd: request.event.cwd,
                                                 transcriptPath: request.event.transcriptPath,
                                                 phase: .starting, lastEventAt: request.receivedAt)
        let old = record.phase
        // An event from inside a subagent describes that subagent, not what the main thread is doing.
        if request.event.agent == nil { record.phase = old.after(request.event.kind) }
        record.work.apply(request.event, at: request.receivedAt)
        record.cwd = request.event.cwd
        record.transcriptPath = request.event.transcriptPath
        record.lastEventAt = request.receivedAt
        switch request.event.kind {
        case .userPromptSubmit(let prompt):
            if request.event.agent == nil { record.turnOrigin = TurnOrigin(prompt) }
            if let shown = PromptText.display(prompt) { record.lastPrompt = String(shown.prefix(Self.promptCap)) }
        case .sessionStart: record.lastPrompt = nil
        default: break
        }
        if let effort = request.event.effort { record.effort = effort }
        if let place = SessionPlace(source: request.source) { record.place = place }
        if let pid = request.source.pid { record.pid = pid }
        var finishes = false
        if old != record.phase, record.phase.isDone {
            let running = record.work.runningBackground
            finishes = running == 0 && record.claimsFinish
            if running > 0, record.turnOrigin.raisesFinished { record.deferredFinish = true }
            if finishes { record.deferredFinish = false }
        }
        records[key] = record
        return old == record.phase ? nil : PhaseChange(key: key, old: old, new: record.phase, finishes: finishes)
    }

    /// A post for a session with no record yet is dropped. The next statusLine refresh brings the same facts again.
    @discardableResult
    mutating func applyMeta(_ meta: SessionMeta, host: String) -> Bool {
        let key = SessionKey(host: host, sessionId: meta.sessionId)
        guard let record = records[key] else { return false }
        var updated = record
        if let model = meta.model { updated.model = model }
        if let effort = meta.effort { updated.effort = effort }
        if let version = meta.version { updated.version = version }
        if let projectDir = meta.projectDir { updated.projectDir = projectDir }
        if let sessionName = meta.sessionName { updated.sessionName = sessionName }
        guard updated != record else { return false }
        records[key] = updated
        return true
    }

    @discardableResult
    mutating func resolve(_ key: SessionKey, tool: ToolCall, _ outcome: AskOutcome) -> PhaseChange? {
        guard var record = records[key] else { return nil }
        let old = record.phase
        record.phase = old.after(outcome, of: tool)
        records[key] = record
        return old == record.phase ? nil : PhaseChange(key: key, old: old, new: record.phase)
    }

    mutating func prune(snapshot: Snapshot, polledAt: Date) {
        let reachable = Set(snapshot.hosts.filter(\.reachable).map(\.key))
        let listed = Set(snapshot.sessions.map { SessionPlace.pane(host: $0.host, pane: $0.pane) })
        records = records.filter { _, record in
            guard case .pane(let host, _)? = record.place else { return true }
            return !reachable.contains(host) || listed.contains(record.place!) || record.lastEventAt >= polledAt
        }
        let live = records.values.filter { !$0.phase.isEnded }
        records = records.filter { _, record in
            guard record.phase.isEnded else { return true }
            guard case .pane? = record.place else { return false }
            return !live.contains { $0.place == record.place }
        }
    }

    @discardableResult
    mutating func dropDead(isAlive: (Int32) -> Bool) -> [SessionKey] {
        let dead = records.values.filter { $0.key.host == SessionKey.local && $0.pid.map { !isAlive($0) } == true }.map(\.key)
        dead.forEach { records[$0] = nil }
        return dead
    }

    func rows(snapshot: Snapshot?) -> [SessionRow] {
        var bound = Set<SessionKey>()
        var rows: [SessionRow] = []
        for session in snapshot?.sessions ?? [] {
            let place = SessionPlace.pane(host: session.host, pane: session.pane)
            let candidates = records.values.filter { $0.place == place }
            bound.formUnion(candidates.map(\.key))
            let best = candidates.min { a, b in
                if a.phase.isEnded != b.phase.isEnded { return !a.phase.isEnded }
                return a.lastEventAt > b.lastEventAt
            }
            rows.append(.polled(session, live: best))
        }
        let unbound = records.values.filter { !bound.contains($0.key) }.sorted { $0.lastEventAt > $1.lastEventAt }
        return rows + unbound.map(SessionRow.hookOnly)
    }
}
