import Foundation

/// The numbers a finished subagent reports, read from its transcript on the host that ran it.
/// Either may be nil when the transcript is missing or partial, and the row then shows no number.
struct AgentRunStats: Equatable, Sendable {
    var tokens: Int? = nil
    var elapsedMS: Int? = nil
}

struct AgentRow: Equatable, Sendable {
    let agentId: String
    let type: String
    var description: String? = nil
    var done = false
    var stats: AgentRunStats? = nil
}

/// One turn's subagent list, from the Agent tool's PreToolUse calls, SubagentStart, and SubagentStop.
/// A row shows the agent type and the call's short description, never the subagent's prompt. The turn
/// ends at the next user prompt, which starts a fresh list and a fresh message.
struct SubagentList: Sendable {
    static let maxRows = 20

    private(set) var rows: [AgentRow] = []
    private var calls: [(type: String, description: String?)] = []

    var isEmpty: Bool { rows.isEmpty }

    mutating func startTurn() {
        rows = []
        calls = []
    }

    mutating func call(type: String, description: String?) {
        calls.append((Self.clean(type), description.map(Self.clean).flatMap { $0.isEmpty ? nil : $0 }))
        if calls.count > Self.maxRows { calls.removeFirst() }
    }

    /// SubagentStart shares no id with the Agent call, so it takes the oldest pending call of its type.
    mutating func start(id: String, type: String) {
        guard !rows.contains(where: { $0.agentId == id }) else { return }
        append(AgentRow(agentId: id, type: Self.clean(type), description: takeCall(type: type)))
    }

    /// A SubagentStop with no start (a missed hook) still shows its row, done.
    mutating func stop(id: String, type: String, stats: AgentRunStats?) {
        if let index = rows.firstIndex(where: { $0.agentId == id }) {
            rows[index].done = true
            rows[index].stats = stats
            return
        }
        append(AgentRow(agentId: id, type: Self.clean(type), description: takeCall(type: type),
                        done: true, stats: stats))
    }

    /// The message Telegram shows, or nil while the turn has no subagent.
    var text: String? {
        guard !rows.isEmpty else { return nil }
        return rows.map(AgentListFormat.row).joined(separator: "\n")
    }

    private mutating func append(_ row: AgentRow) {
        rows.append(row)
        if rows.count > Self.maxRows { rows.removeFirst() }
    }

    private mutating func takeCall(type: String) -> String? {
        let cleaned = Self.clean(type)
        guard let index = calls.firstIndex(where: { $0.type == cleaned }) else { return nil }
        return calls.remove(at: index).description
    }

    static func clean(_ text: String) -> String { SessionWork.capped(text) }
}

enum AgentListFormat {
    static func row(_ row: AgentRow) -> String {
        var parts = [escape(row.type)]
        if let description = row.description, !description.isEmpty { parts.append(escape(description)) }
        var state = row.done ? "done" : "running"
        if let stats = row.stats {
            if let time = time(stats.elapsedMS) { state += " · " + time }
            if let tokens = tokens(stats.tokens) { state += " · " + tokens }
        }
        parts.append(state)
        return (row.done ? "● " : "○ ") + parts.joined(separator: " · ")
    }

    /// "45s", "22m 27s", "1h 2m".
    static func time(_ ms: Int?) -> String? {
        guard let ms, ms >= 0 else { return nil }
        let seconds = ms / 1000
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds / 3600)h \((seconds % 3600) / 60)m"
    }

    /// "950 tokens", "180.7k tokens", "1.2M tokens". Integer tenths, so the two hosts round alike.
    static func tokens(_ count: Int?) -> String? {
        guard let count, count >= 0 else { return nil }
        if count >= 1_000_000 {
            let tenths = (count + 50_000) / 100_000
            return "\(tenths / 10).\(tenths % 10)M tokens"
        }
        if count >= 1000 {
            let tenths = (count + 50) / 100
            guard tenths < 10_000 else { return tokens(1_000_000) }
            return "\(tenths / 10).\(tenths % 10)k tokens"
        }
        return "\(count) tokens"
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
