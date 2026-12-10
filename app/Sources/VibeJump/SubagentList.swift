import Foundation

/// The numbers a finished subagent reports, read from its transcript on the host that ran it.
/// Either may be nil when the transcript is missing or partial, and the row then shows no number.
struct AgentRunStats: Equatable, Sendable {
    var tokens: Int? = nil
    var elapsedMS: Int? = nil
}

struct AgentRow: Equatable, Sendable {
    let agentId: String
    var type: String
    var description: String? = nil
    var done = false
    var stats: AgentRunStats? = nil
    /// Where this agent's transcript sits, so a refresh tick can read its running numbers.
    var transcriptPath: String? = nil
}

/// How often a live list's running rows refresh.
enum AgentListTick {
    static let interval: TimeInterval = 60
}

/// One turn's subagent list, from the Agent tool's PreToolUse calls, SubagentStart, and SubagentStop.
/// A row shows the agent type and the call's short description, never the subagent's prompt. The next
/// user prompt starts a fresh list; a list with running rows stays live beside it until they stop.
struct SubagentList: Sendable {
    static let maxRows = 20

    private(set) var rows: [AgentRow] = []
    private var calls: [(type: String, description: String?)] = []
    /// Ids a start proved are not the main thread's, so their stop is dropped too.
    private var ignored: Set<String> = []

    var isEmpty: Bool { rows.isEmpty }

    /// True while any row still runs, which is when the list keeps refreshing.
    var hasRunning: Bool { rows.contains { !$0.done } }

    mutating func startTurn() {
        rows = []
        calls = []
        ignored = []
    }

    mutating func call(type: String, description: String?) {
        calls.append((Self.clean(type), description.map(Self.clean).flatMap { $0.isEmpty ? nil : $0 }))
        if calls.count > Self.maxRows { calls.removeFirst() }
    }

    /// SubagentStart shares no id with the Agent call, so it takes the oldest pending call of its type.
    /// A repeat for a known agent flips it back to running, which a subagent that resumes after
    /// background work does. A new id is listed only when it is the main thread's: a meta file naming
    /// a parent, or a start with no readable meta and no pending main-thread call, is a nested agent.
    mutating func start(id: String, type: String, meta: AgentMeta? = nil, transcript: String? = nil) {
        let cleaned = Self.clean(type)
        if let index = rows.firstIndex(where: { $0.agentId == id }) {
            rows[index].done = false
            rows[index].stats = nil
            if rows[index].type.isEmpty { rows[index].type = Self.metaType(meta) }
            if rows[index].description == nil { rows[index].description = Self.metaDescription(meta) }
            if let transcript { rows[index].transcriptPath = transcript }
            return
        }
        if Self.nested(meta) {
            ignored.insert(id)
            return
        }
        let resolved = cleaned.isEmpty ? Self.metaType(meta) : cleaned
        guard !resolved.isEmpty else { return }
        if meta == nil, !hasCall(type: cleaned) { ignored.insert(id); return }
        append(AgentRow(agentId: id, type: resolved,
                        description: takeCall(type: cleaned) ?? Self.metaDescription(meta),
                        transcriptPath: transcript))
    }

    /// A SubagentStop edits the row keyed by agent_id and never makes a new row without a type: an
    /// event with nothing to show is dropped, and a nested agent's stop stays out.
    mutating func stop(id: String, type: String, stats: AgentRunStats?, meta: AgentMeta? = nil,
                       transcript: String? = nil) {
        let cleaned = Self.clean(type)
        if let index = rows.firstIndex(where: { $0.agentId == id }) {
            rows[index].done = true
            rows[index].stats = stats
            if rows[index].type.isEmpty { rows[index].type = Self.metaType(meta) }
            if rows[index].description == nil { rows[index].description = Self.metaDescription(meta) }
            if let transcript { rows[index].transcriptPath = transcript }
            return
        }
        if ignored.contains(id) || Self.nested(meta) {
            ignored.insert(id)
            return
        }
        let resolved = cleaned.isEmpty ? Self.metaType(meta) : cleaned
        guard !resolved.isEmpty else { return }
        append(AgentRow(agentId: id, type: resolved,
                        description: Self.metaDescription(meta) ?? takeCall(type: cleaned),
                        done: true, stats: stats, transcriptPath: transcript))
    }

    /// A refresh tick's numbers for one running row. A done row keeps the stop's own figures.
    mutating func observe(id: String, stats: AgentRunStats) {
        guard let index = rows.firstIndex(where: { $0.agentId == id }), !rows[index].done else { return }
        rows[index].stats = stats
    }

    /// Re-reads each running row's transcript at `stats`, returning whether any row's numbers moved.
    /// A file that yields neither number leaves the row plain `running`.
    mutating func refreshRunning(stats: (String) -> AgentRunStats) -> Bool {
        var changed = false
        for index in rows.indices where !rows[index].done {
            guard let path = rows[index].transcriptPath else { continue }
            let fresh = stats(path)
            if rows[index].stats != fresh {
                rows[index].stats = fresh
                changed = true
            }
        }
        return changed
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

    private func hasCall(type: String) -> Bool {
        calls.contains { $0.type == type }
    }

    private mutating func takeCall(type: String) -> String? {
        guard let index = calls.firstIndex(where: { $0.type == type }) else { return nil }
        return calls.remove(at: index).description
    }

    private static func nested(_ meta: AgentMeta?) -> Bool {
        guard let parent = meta?.parentAgentId else { return false }
        return !parent.isEmpty
    }

    private static func metaType(_ meta: AgentMeta?) -> String {
        guard let type = meta?.type else { return "" }
        return clean(type)
    }

    private static func metaDescription(_ meta: AgentMeta?) -> String? {
        guard let description = meta?.description else { return nil }
        let cleaned = clean(description)
        return cleaned.isEmpty ? nil : cleaned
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
