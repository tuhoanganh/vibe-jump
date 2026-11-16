import Foundation

struct SessionKey: Hashable {
    let host: String
    let sessionId: String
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

enum SessionPhase: Equatable {
    case starting
    case working
    case waitingInput
    case needsPermission(PermissionAsk)
    case answeringQuestion(QuestionAsk)
    case done(lastMessage: String?)
    case ended(reason: String)

    var label: String {
        switch self {
        case .starting: "starting"
        case .working: "working"
        case .waitingInput: "waitingInput"
        case .needsPermission(let ask): "needsPermission(\(ask.tool.name))"
        case .answeringQuestion(let ask): "answeringQuestion(\(ask.questions.count))"
        case .done: "done"
        case .ended(let reason): "ended(\(reason))"
        }
    }

    private var pendingTool: String? {
        switch self {
        case .needsPermission(let ask): ask.tool.name
        case .answeringQuestion(let ask): ask.tool.name
        default: nil
        }
    }

    var isEnded: Bool { if case .ended = self { true } else { false } }

    func after(_ kind: HookEventKind) -> SessionPhase {
        if case .sessionStart = kind { return .starting }
        if isEnded { return self }
        switch kind {
        case .userPromptSubmit:
            return .working
        case .preToolUse:
            return pendingTool == nil ? .working : self
        case .permissionRequest(let tool, let suggestions):
            if let question = QuestionAsk(tool: tool) { return .answeringQuestion(question) }
            return .needsPermission(PermissionAsk(tool: tool, suggestions: suggestions))
        case .postToolUse(let tool, _):
            return pendingTool.map { $0 != tool.name } == true ? self : .working
        case .notification(_, let type):
            guard type == "idle_prompt", self == .starting || self == .working else { return self }
            return .waitingInput
        case .stop(let message):
            return .done(lastMessage: message)
        case .sessionEnd(let reason):
            return .ended(reason: reason)
        case .sessionStart, .unrecognized:
            return self
        }
    }
}

struct LiveSession: Equatable, Identifiable {
    let key: SessionKey
    var place: SessionPlace?
    var cwd: String
    var transcriptPath: String
    var phase: SessionPhase
    var lastEventAt: Date

    var id: SessionKey { key }
}

enum SessionRow {
    case polled(Session, live: LiveSession?)
    case hookOnly(LiveSession)
}

struct PhaseChange {
    let key: SessionKey
    let old: SessionPhase
    let new: SessionPhase
}

struct SessionTable {
    private(set) var records: [SessionKey: LiveSession] = [:]

    @discardableResult
    mutating func apply(_ request: HookRequest) -> PhaseChange? {
        if case .unrecognized = request.event.kind { return nil }
        let key = SessionKey(host: request.source.host ?? "local", sessionId: request.event.sessionId)
        var record = records[key] ?? LiveSession(key: key, place: nil, cwd: request.event.cwd,
                                                 transcriptPath: request.event.transcriptPath,
                                                 phase: .starting, lastEventAt: request.receivedAt)
        let old = record.phase
        record.phase = old.after(request.event.kind)
        record.cwd = request.event.cwd
        record.transcriptPath = request.event.transcriptPath
        record.lastEventAt = request.receivedAt
        if let place = SessionPlace(source: request.source) { record.place = place }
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
