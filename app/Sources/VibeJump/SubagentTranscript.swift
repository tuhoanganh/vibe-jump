import Foundation

/// What Claude Code writes beside a subagent transcript, read for a row the hook left blank.
struct AgentMeta: Equatable, Sendable {
    var type: String? = nil
    var description: String? = nil
    var parentAgentId: String? = nil
}

/// Reads a running or finished subagent's transcript for the two numbers a row shows: tokens and
/// elapsed time. Only `type`, `message.usage`, and `timestamp` are read; nothing is logged or posted.
enum SubagentTranscript {
    /// The transcript the SubagentStop payload names, or the file Claude Code keeps beside the session
    /// transcript: `<project>/<session>/subagents/agent-<id>.jsonl`.
    static func path(agentId: String, sessionId: String, sessionTranscript: String, explicit: String?) -> String? {
        if let explicit, !explicit.isEmpty { return explicit }
        guard !sessionTranscript.isEmpty, !sessionId.isEmpty, !agentId.isEmpty else { return nil }
        let dir = (sessionTranscript as NSString).deletingLastPathComponent
        guard !dir.isEmpty else { return nil }
        return dir + "/" + sessionId + "/subagents/agent-" + agentId + ".jsonl"
    }

    /// Tokens are the last assistant message's usage sum; elapsed is the last timestamp minus the first.
    /// A missing or unreadable file, or one with neither field, yields nil for it.
    static func stats(atPath path: String) -> AgentRunStats {
        guard let data = FileManager.default.contents(atPath: path) else { return AgentRunStats() }
        return stats(in: data)
    }

    /// A running agent's numbers: the same token sum, but elapsed runs from the first transcript
    /// timestamp to `now`, since the run has no last timestamp yet.
    static func runningStats(atPath path: String, now: Date) -> AgentRunStats {
        guard let data = FileManager.default.contents(atPath: path) else { return AgentRunStats() }
        return runningStats(in: data, now: now)
    }

    /// The meta file Claude Code writes beside the transcript, `agent-<id>.meta.json`.
    static func metaPath(agentId: String, sessionId: String, sessionTranscript: String, explicit: String?) -> String? {
        guard let path = path(agentId: agentId, sessionId: sessionId,
                              sessionTranscript: sessionTranscript, explicit: explicit) else { return nil }
        return path.hasSuffix(".jsonl") ? String(path.dropLast(".jsonl".count)) + ".meta.json"
                                        : path + ".meta.json"
    }

    /// The agent's type, description, and parent. nil when the file is missing or unreadable.
    static func meta(atPath path: String) -> AgentMeta? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return meta(in: data)
    }

    static func meta(in data: Data) -> AgentMeta? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return AgentMeta(type: object["agentType"] as? String,
                         description: object["description"] as? String,
                         parentAgentId: object["parentAgentId"] as? String)
    }

    static func stats(in data: Data) -> AgentRunStats {
        let scan = scan(in: data)
        var stats = AgentRunStats()
        stats.tokens = scan.tokens
        if let first = scan.first, let last = scan.last, last >= first {
            stats.elapsedMS = Int((last.timeIntervalSince(first) * 1000).rounded())
        }
        return stats
    }

    static func runningStats(in data: Data, now: Date) -> AgentRunStats {
        let scan = scan(in: data)
        var stats = AgentRunStats()
        stats.tokens = scan.tokens
        if let first = scan.first, now >= first {
            stats.elapsedMS = Int((now.timeIntervalSince(first) * 1000).rounded())
        }
        return stats
    }

    /// The token sum from every assistant usage line, and the transcript's first and last timestamps.
    private static func scan(in data: Data) -> (tokens: Int?, first: Date?, last: Date?) {
        var tokens: Int?
        var first: Date?
        var last: Date?
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard !line.isEmpty, let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
            else { continue }
            if let stamp = object["timestamp"] as? String, let date = date(stamp) {
                if first == nil { first = date }
                last = date
            }
            guard object["type"] as? String == "assistant",
                  let message = object["message"] as? [String: Any],
                  let usage = message["usage"] as? [String: Any] else { continue }
            tokens = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"]
                .reduce(0) { $0 + (usage[$1] as? Int ?? 0) }
        }
        return (tokens, first, last)
    }

    private static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let plain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static func date(_ text: String) -> Date? {
        fractional.date(from: text) ?? plain.date(from: text)
    }
}
