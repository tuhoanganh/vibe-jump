import Foundation

/// Reads a finished subagent's transcript for the two numbers a row shows: tokens and elapsed time.
/// Only `type`, `message.usage`, and `timestamp` are read; nothing from the transcript is logged or posted.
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

    static func stats(in data: Data) -> AgentRunStats {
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
        var stats = AgentRunStats()
        stats.tokens = tokens
        if let first, let last, last >= first {
            stats.elapsedMS = Int((last.timeIntervalSince(first) * 1000).rounded())
        }
        return stats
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
