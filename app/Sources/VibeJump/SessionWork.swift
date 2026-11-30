import Foundation

/// One entry of the session's task list, from the TaskCreate and TaskUpdate tools, the TaskCreated and TaskCompleted events, or a TodoWrite list.
struct TaskItem: Equatable, Identifiable, Sendable {
    enum State: Equatable, Sendable {
        case pending, inProgress, completed

        /// nil for a status this app does not render, including `deleted`, which removes the task instead.
        static func named(_ raw: String) -> State? {
            switch raw {
            case "pending": .pending
            case "in_progress": .inProgress
            case "completed": .completed
            default: nil
            }
        }
    }

    let id: String
    var subject: String
    var activeForm: String?
    var state: State
}

/// One Agent call and the subagent it started. `agentId` stays nil until SubagentStart or the Agent call's own PostToolUse names it.
struct SubagentRun: Equatable, Identifiable, Sendable {
    var agentId: String? = nil
    var callId: String? = nil
    var type: String
    var description: String? = nil
    var model: String? = nil
    var effort: String? = nil
    var background: Bool = false
    var startedAt: Date
    var endedAt: Date? = nil
    var lastCommand: String? = nil

    var id: String { agentId ?? callId ?? type }
    var isRunning: Bool { endedAt == nil }

    var title: String {
        guard let description, !description.isEmpty else { return type }
        return "\(type) (\(description))"
    }

    var badge: String? {
        let text = [model, effort.map(SessionEffort.label)].compactMap { $0 }.joined(separator: " · ")
        return text.isEmpty ? nil : text
    }

    func elapsed(now: Date) -> String { WorkElapsed.text(since: startedAt, until: endedAt ?? now) }

    func stateLine(now: Date) -> String { "\(isRunning ? "Running" : "Done") · \(elapsed(now: now))" }
}

/// What a session is doing right now. A pure reducer over hook events that keeps only what a card renders,
/// never a prompt or a whole tool input.
struct SessionWork: Equatable, Sendable {
    static let maxTasks = 50
    static let maxSubagents = 20
    static let maxText = 120

    /// Tools that manage the work itself. Their own rows say what is happening, so they never become the activity line.
    private static let managementTools: Set<String> = ["Agent", "TaskCreate", "TaskUpdate", "TaskStop", "TodoWrite"]

    private(set) var tasks: [TaskItem] = []
    private(set) var subagents: [SubagentRun] = []
    private(set) var activity: String?
    /// Jobs the last Stop still listed as running. A background Bash command outlives its turn and reports through a later notification turn.
    private(set) var backgroundJobs: Set<String> = []

    var isEmpty: Bool { tasks.isEmpty && subagents.isEmpty && activity == nil }

    /// "1 done, 1 in progress, 3 open", with the empty counts left out. nil when there are no tasks.
    var taskSummary: String? {
        guard !tasks.isEmpty else { return nil }
        let counts = [
            (tasks.filter { $0.state == .completed }.count, "done"),
            (tasks.filter { $0.state == .inProgress }.count, "in progress"),
            (tasks.filter { $0.state == .pending }.count, "open"),
        ]
        let parts = counts.filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        return parts.joined(separator: ", ")
    }

    var runningSubagents: Int { subagents.filter(\.isRunning).count }

    var runningBackground: Int { runningSubagents + backgroundJobs.count }

    mutating func apply(_ event: HookEvent, at now: Date) {
        switch event.kind {
        case .userPromptSubmit(let prompt):
            // An injected hand-back from a subagent is not a new turn, so it keeps the finished runs on the card.
            guard PromptText.isUserPrompt(prompt) else { return }
            subagents.removeAll { !$0.isRunning }
            activity = nil
        case .preToolUse(let call):
            if let agent = event.agent { touch(agent, call, at: now) }
            else if call.name == "Agent" { launch(call, at: now) }
            else { note(call) }
        case .postToolUse(let call, let response):
            if let agent = event.agent { touch(agent, call, at: now) } else { finish(call, response, at: now) }
        case .subagentStart(let agent):
            start(agent, at: now)
        case .subagentStop(let agent):
            end(agent, at: now)
        case .taskCreated(let note):
            upsert(id: note.id, subject: note.subject, state: .pending)
        case .taskCompleted(let note):
            upsert(id: note.id, subject: note.subject, state: .completed, overwriteState: true)
        case .stop, .stopFailure:
            activity = nil
            if let tasks = event.backgroundTasks { backgroundJobs = tasks.jobs }
            endRunning(at: now, keepingBackground: true, reported: event.backgroundTasks)
        case .sessionEnd:
            activity = nil
            backgroundJobs = []
            endRunning(at: now, keepingBackground: false)
        case .sessionStart(let source):
            // "compact" and "resume" continue the same conversation, and its task list survives them.
            if source == nil || source == "startup" || source == "clear" { self = SessionWork() }
        case .permissionRequest, .notification, .preCompact, .postCompact, .unrecognized:
            break
        }
    }

    private mutating func note(_ call: ToolCall) {
        guard !Self.managementTools.contains(call.name) else { return }
        activity = Self.capped(Self.description(of: call) ?? call.name)
    }

    private mutating func finish(_ call: ToolCall, _ response: JSONValue, at now: Date) {
        switch call.name {
        case "Agent": launched(call, response, at: now)
        case "TaskCreate": created(call, response)
        case "TaskUpdate": updated(call)
        case "TodoWrite": replaceTodos(call)
        default: note(call)
        }
    }

    private mutating func launch(_ call: ToolCall, at now: Date) {
        guard case .object(let input) = call.input else { return }
        append(SubagentRun(
            agentId: nil,
            callId: call.useId,
            type: Self.capped(Self.string(input, "subagent_type") ?? "agent"),
            description: Self.string(input, "description").map(Self.capped),
            model: Self.string(input, "model").flatMap(ModelName.short),
            effort: Self.string(input, "effort").flatMap(SessionEffort.normalized),
            background: Self.bool(input, "run_in_background") ?? false,
            startedAt: now))
    }

    /// The Agent call's PostToolUse names the real agent id, which corrects a first-in-first-out guess made by SubagentStart.
    private mutating func launched(_ call: ToolCall, _ response: JSONValue, at now: Date) {
        guard case .object(let fields) = response, let agentId = Self.string(fields, "agentId") else { return }
        guard let index = subagents.firstIndex(where: { $0.callId != nil && $0.callId == call.useId })
                ?? subagents.firstIndex(where: { $0.agentId == agentId }) else { return }
        if subagents[index].agentId != agentId {
            if let other = subagents.firstIndex(where: { $0.agentId == agentId }), other != index {
                subagents[other].agentId = subagents[index].agentId
            }
            subagents[index].agentId = agentId
        }
        if subagents[index].model == nil { subagents[index].model = Self.string(fields, "resolvedModel").flatMap(ModelName.short) }
        switch Self.string(fields, "status") {
        case "async_launched": subagents[index].background = true
        case "completed": if subagents[index].endedAt == nil { subagents[index].endedAt = now }
        default: break
        }
    }

    /// SubagentStart shares no id with the Agent call, so it takes the oldest unresolved run of its type.
    private mutating func start(_ agent: AgentOrigin, at now: Date) {
        if subagents.contains(where: { $0.agentId == agent.id }) { return }
        if let index = subagents.firstIndex(where: { $0.agentId == nil && $0.type == agent.type }) {
            subagents[index].agentId = agent.id
        } else {
            append(SubagentRun(agentId: agent.id, type: Self.capped(agent.type), startedAt: now))
        }
    }

    private mutating func end(_ agent: AgentOrigin, at now: Date) {
        guard let index = subagents.firstIndex(where: { $0.agentId == agent.id }) else { return }
        if subagents[index].endedAt == nil { subagents[index].endedAt = now }
    }

    /// Ends runs whose SubagentStop never came, as after an interrupt. A foreground run cannot outlive its turn, and no run outlives its session.
    /// A background run survives while `reported` names its agent, or while it has no id yet and the list names a subagent because SubagentStart has not arrived.
    /// An empty list recovers a lost SubagentStop at the hand-back Stop.
    private mutating func endRunning(at now: Date, keepingBackground: Bool, reported: BackgroundTasks? = nil) {
        for index in subagents.indices where subagents[index].isRunning {
            let run = subagents[index]
            let stillRunning = reported.map { tasks in run.agentId.map(tasks.agents.contains) ?? !tasks.agents.isEmpty } ?? true
            if keepingBackground && run.background && stillRunning { continue }
            subagents[index].endedAt = now
        }
    }

    /// A tool call made inside a subagent. It also adopts a run this app never saw start, so a late launch still shows one row.
    private mutating func touch(_ agent: AgentOrigin, _ call: ToolCall, at now: Date) {
        if subagents.firstIndex(where: { $0.agentId == agent.id }) == nil {
            append(SubagentRun(agentId: agent.id, type: Self.capped(agent.type), startedAt: now))
        }
        guard let index = subagents.firstIndex(where: { $0.agentId == agent.id }) else { return }
        subagents[index].lastCommand = Self.capped(Self.commandLine(call))
    }

    private mutating func append(_ run: SubagentRun) {
        subagents.append(run)
        guard subagents.count > Self.maxSubagents else { return }
        subagents.remove(at: subagents.firstIndex { !$0.isRunning } ?? 0)
    }

    private mutating func created(_ call: ToolCall, _ response: JSONValue) {
        guard case .object(let fields) = response, case .object(let task)? = fields["task"], let id = Self.id(task["id"]) else { return }
        var activeForm: String?
        if case .object(let input) = call.input { activeForm = Self.string(input, "activeForm").map(Self.capped) }
        upsert(id: id, subject: Self.string(task, "subject") ?? id, activeForm: activeForm, state: .pending)
    }

    private mutating func updated(_ call: ToolCall) {
        guard case .object(let input) = call.input, let id = Self.id(input["taskId"]) else { return }
        if Self.string(input, "status") == "deleted" {
            tasks.removeAll { $0.id == id }
            return
        }
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        if let subject = Self.string(input, "subject") { tasks[index].subject = Self.capped(subject) }
        if let activeForm = Self.string(input, "activeForm") { tasks[index].activeForm = Self.capped(activeForm) }
        if let state = Self.string(input, "status").flatMap(TaskItem.State.named) { tasks[index].state = state }
    }

    /// TodoWrite is the whole-list tool, so its input replaces every task.
    private mutating func replaceTodos(_ call: ToolCall) {
        guard case .object(let input) = call.input, case .array(let todos)? = input["todos"] else { return }
        tasks = todos.prefix(Self.maxTasks).enumerated().compactMap { index, item in
            guard case .object(let todo) = item, let content = Self.string(todo, "content") else { return nil }
            return TaskItem(id: "todo-\(index)", subject: Self.capped(content),
                            activeForm: Self.string(todo, "activeForm").map(Self.capped),
                            state: Self.string(todo, "status").flatMap(TaskItem.State.named) ?? .pending)
        }
    }

    private mutating func upsert(id: String, subject: String, activeForm: String? = nil, state: TaskItem.State, overwriteState: Bool = false) {
        if let index = tasks.firstIndex(where: { $0.id == id }) {
            tasks[index].subject = Self.capped(subject)
            if let activeForm { tasks[index].activeForm = activeForm }
            if overwriteState { tasks[index].state = state }
            return
        }
        tasks.append(TaskItem(id: id, subject: Self.capped(subject), activeForm: activeForm, state: state))
        if tasks.count > Self.maxTasks { tasks.removeFirst() }
    }

    private static func string(_ object: [String: JSONValue], _ key: String) -> String? {
        if case .string(let value)? = object[key], !value.isEmpty { return value }
        return nil
    }

    private static func bool(_ object: [String: JSONValue], _ key: String) -> Bool? {
        if case .bool(let value)? = object[key] { return value }
        return nil
    }

    /// Task ids arrive as strings, but a whole number is accepted so a format change does not drop the task.
    private static func id(_ value: JSONValue?) -> String? {
        switch value {
        case .string(let text): return text.isEmpty ? nil : text
        case .number(let number) where number == number.rounded(): return String(Int(number))
        default: return nil
        }
    }

    private static func description(of call: ToolCall) -> String? {
        guard case .object(let input) = call.input else { return nil }
        return string(input, "description")
    }

    private static func commandLine(_ call: ToolCall) -> String {
        let preview = ToolPreview.line(for: call)
        if preview.isEmpty { return call.name }
        return call.name == "Bash" ? "$ \(preview)" : "\(call.name) \(preview)"
    }

    static func capped(_ text: String) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return flat.count <= maxText ? flat : String(flat.prefix(maxText - 1)) + "…"
    }
}

/// Turns a model id into something a card row can hold, such as `cc/claude-haiku-4-5-20251001` into `Haiku 4.5`.
enum ModelName {
    private static let noise: Set<String> = ["claude", "combo", "latest", "cc"]

    static func short(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespaces)
        if let slash = text.lastIndex(of: "/") { text = String(text[text.index(after: slash)...]) }
        var parts = text.split(separator: "-").map(String.init)
        if let last = parts.last, last.count == 8, last.allSatisfy(\.isNumber) { parts.removeLast() }
        parts.removeAll { noise.contains($0.lowercased()) || $0.isEmpty }
        guard let family = parts.first(where: { !$0.allSatisfy(\.isNumber) }) else { return nil }
        let version = parts.filter { $0.allSatisfy(\.isNumber) }.joined(separator: ".")
        let name = family.capitalized + (version.isEmpty ? "" : " \(version)")
        return String(name.prefix(32))
    }
}

enum WorkElapsed {
    /// "33s", "16m 35s", "2h 05m".
    static func text(since start: Date, until end: Date) -> String {
        let seconds = max(0, Int(end.timeIntervalSince(start)))
        switch seconds {
        case ..<60: return "\(seconds)s"
        case ..<3600: return "\(seconds / 60)m \(String(format: "%02d", seconds % 60))s"
        default: return "\(seconds / 3600)h \(String(format: "%02d", (seconds % 3600) / 60))m"
        }
    }
}
