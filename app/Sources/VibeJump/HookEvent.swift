import Foundation

enum JSONValue: Codable, Equatable, Sendable {
    case null, bool(Bool), number(Double), string(String), array([JSONValue]), object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
}

struct HookSource: Equatable, Sendable {
    let pane: String?
    let iterm: String?
    let host: String?
    let pid: Int32?

    init(pane: String? = nil, iterm: String? = nil, host: String? = nil, pid: Int32? = nil) {
        self.pane = pane; self.iterm = iterm; self.host = host; self.pid = pid
    }

    /// `headers` keys are lowercased. An empty header value means "not set". A pid is only meaningful on this Local Machine.
    init(headers: [String: String]) {
        func value(_ key: String) -> String? { headers[key].flatMap { $0.isEmpty ? nil : $0 } }
        let host = value("x-vj-host")
        let pid = host == nil ? value("x-vj-pid").flatMap(Int32.init).flatMap { $0 > 0 ? $0 : nil } : nil
        self.init(pane: value("x-vj-pane"), iterm: value("x-vj-iterm"), host: host, pid: pid)
    }

    var label: String { pane ?? iterm ?? host ?? "" }
}

struct ToolCall: Equatable, Sendable {
    let name: String
    let input: JSONValue
    let useId: String?
}

/// The subagent a tool event came from. Main-thread events carry neither field.
struct AgentOrigin: Equatable, Sendable {
    let id: String
    let type: String
}

/// The background work a Stop still lists, from `background_tasks`. A subagent and a background Bash job share the list and differ by `type`.
struct BackgroundTasks: Equatable, Sendable {
    /// Subagent agent ids still running. A Stop keeps their runs alive.
    var agents: Set<String> = []
    /// Running jobs that are not subagents, such as a command started with `run_in_background`.
    var jobs: Set<String> = []
    var running: Int { agents.count + jobs.count }
}

/// What TaskCreated and TaskCompleted carry. They repeat what the task tools already said, so they only accelerate.
struct TaskNote: Equatable, Sendable {
    let id: String
    let subject: String
}

enum HookEventKind: Equatable, Sendable {
    case sessionStart(source: String?)
    case userPromptSubmit(prompt: String)
    case preToolUse(ToolCall)
    case permissionRequest(ToolCall, suggestions: [JSONValue])
    case postToolUse(ToolCall, response: JSONValue)
    case notification(message: String, type: String)
    case stop(lastAssistantMessage: String?)
    case sessionEnd(reason: String)
    case preCompact(trigger: String?)
    case postCompact(trigger: String?)
    case stopFailure(error: String?)
    case subagentStart(AgentOrigin)
    case subagentStop(AgentOrigin)
    case taskCreated(TaskNote)
    case taskCompleted(TaskNote)
    case unrecognized(name: String)

    var name: String {
        switch self {
        case .sessionStart: "SessionStart"
        case .userPromptSubmit: "UserPromptSubmit"
        case .preToolUse: "PreToolUse"
        case .permissionRequest: "PermissionRequest"
        case .postToolUse: "PostToolUse"
        case .notification: "Notification"
        case .stop: "Stop"
        case .sessionEnd: "SessionEnd"
        case .preCompact: "PreCompact"
        case .postCompact: "PostCompact"
        case .stopFailure: "StopFailure"
        case .subagentStart: "SubagentStart"
        case .subagentStop: "SubagentStop"
        case .taskCreated: "TaskCreated"
        case .taskCompleted: "TaskCompleted"
        case .unrecognized(let name): name
        }
    }

    var summary: String {
        switch self {
        case .sessionStart(let source): source ?? ""
        case .userPromptSubmit(let prompt): prompt
        case .preToolUse(let call), .permissionRequest(let call, _), .postToolUse(let call, _): call.name
        case .notification(let message, _): message
        case .stop(let message): message ?? ""
        case .sessionEnd(let reason): reason
        case .preCompact(let trigger), .postCompact(let trigger): trigger ?? ""
        case .stopFailure(let error): error ?? ""
        case .subagentStart(let agent), .subagentStop(let agent): agent.type
        case .taskCreated(let note), .taskCompleted(let note): note.subject
        case .unrecognized: ""
        }
    }
}

struct HookEvent: Equatable, Sendable {
    let sessionId: String
    let cwd: String
    let transcriptPath: String
    let permissionMode: String?
    var effort: String? = nil
    var agent: AgentOrigin? = nil
    /// The finished subagent's own transcript, which SubagentStop carries. Older payloads omit it, so the
    /// bridge falls back to the file Claude Code keeps beside the session transcript.
    var agentTranscript: String? = nil
    /// Background work a Stop still lists as running. nil when the payload omits `background_tasks`, as older Claude Code does.
    var backgroundTasks: BackgroundTasks? = nil
    let kind: HookEventKind
}

struct HookRequest: Sendable {
    let source: HookSource
    let event: HookEvent
    let receivedAt: Date
}

enum HookDecodeError: Error, Equatable {
    case notJSON
    case notObject
    case missing(String)
    case wrongType(String)

    var reason: String {
        switch self {
        case .notJSON: "body is not valid JSON"
        case .notObject: "body is not a JSON object"
        case .missing(let field): "missing field \(field)"
        case .wrongType(let field): "field \(field) has the wrong type"
        }
    }
}

extension Dictionary where Key == String, Value == JSONValue {
    func string(_ key: String) -> String? {
        if case .string(let s)? = self[key] { return s }
        return nil
    }

    func nestedString(_ key: String, _ field: String) -> String? {
        if case .object(let inner)? = self[key], case .string(let s)? = inner[field] { return s }
        return nil
    }
}

private struct HookBody {
    let fields: [String: JSONValue]

    func value(_ key: String) throws -> JSONValue {
        guard let v = fields[key] else { throw HookDecodeError.missing(key) }
        return v
    }

    func string(_ key: String) throws -> String {
        guard case .string(let s) = try value(key) else { throw HookDecodeError.wrongType(key) }
        return s
    }

    func optString(_ key: String) -> String? {
        if case .string(let s)? = fields[key] { return s }
        return nil
    }

    func toolCall() throws -> ToolCall {
        ToolCall(name: try string("tool_name"), input: try value("tool_input"), useId: optString("tool_use_id"))
    }

    func agent() throws -> AgentOrigin {
        AgentOrigin(id: try string("agent_id"), type: try string("agent_type"))
    }

    func taskNote() throws -> TaskNote {
        TaskNote(id: try string("task_id"), subject: try string("task_subject"))
    }

    func runningBackgroundTasks() -> BackgroundTasks? {
        guard case .array(let items)? = fields["background_tasks"] else { return nil }
        var tasks = BackgroundTasks()
        for case .object(let task) in items {
            guard case .string("running")? = task["status"], case .string(let id)? = task["id"] else { continue }
            if case .string("subagent")? = task["type"] { tasks.agents.insert(id) } else { tasks.jobs.insert(id) }
        }
        return tasks
    }
}

extension HookEvent {
    private static let kinds: [String: (HookBody) throws -> HookEventKind] = [
        "SessionStart": { .sessionStart(source: $0.optString("source")) },
        "UserPromptSubmit": { try .userPromptSubmit(prompt: $0.string("prompt")) },
        "PreToolUse": { try .preToolUse($0.toolCall()) },
        "PermissionRequest": { body in
            var suggestions: [JSONValue] = []
            if case .array(let items)? = body.fields["permission_suggestions"] { suggestions = items }
            return try .permissionRequest(body.toolCall(), suggestions: suggestions)
        },
        "PostToolUse": { try .postToolUse($0.toolCall(), response: $0.value("tool_response")) },
        "Notification": { try .notification(message: $0.string("message"), type: $0.string("notification_type")) },
        "Stop": { .stop(lastAssistantMessage: $0.optString("last_assistant_message")) },
        "SessionEnd": { try .sessionEnd(reason: $0.string("reason")) },
        "PreCompact": { .preCompact(trigger: $0.optString("trigger")) },
        "PostCompact": { .postCompact(trigger: $0.optString("trigger")) },
        "StopFailure": { .stopFailure(error: $0.optString("error")) },
        "SubagentStart": { try .subagentStart($0.agent()) },
        "SubagentStop": { try .subagentStop($0.agent()) },
        "TaskCreated": { try .taskCreated($0.taskNote()) },
        "TaskCompleted": { try .taskCompleted($0.taskNote()) },
    ]

    static func decode(from data: Data) throws -> HookEvent {
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: data) else { throw HookDecodeError.notJSON }
        guard case .object(let fields) = root else { throw HookDecodeError.notObject }
        let body = HookBody(fields: fields)
        let name = try body.string("hook_event_name")
        let common = (try body.string("session_id"), try body.string("cwd"), try body.string("transcript_path"))
        let kind = try kinds[name]?(body) ?? .unrecognized(name: name)
        var agent: AgentOrigin?
        if let id = body.optString("agent_id"), let type = body.optString("agent_type") { agent = AgentOrigin(id: id, type: type) }
        // An agent-scoped event reports the subagent's own effort, not the session's, so only the main thread sets the badge.
        let effort = agent == nil ? body.fields.nestedString("effort", "level").flatMap(SessionEffort.normalized) : nil
        let background = (name == "Stop" || name == "StopFailure") ? body.runningBackgroundTasks() : nil
        let agentTranscript = name == "SubagentStop" ? body.optString("agent_transcript_path") : nil
        return HookEvent(sessionId: common.0, cwd: common.1, transcriptPath: common.2,
                         permissionMode: body.optString("permission_mode"),
                         effort: effort, agent: agent, agentTranscript: agentTranscript,
                         backgroundTasks: background, kind: kind)
    }
}
