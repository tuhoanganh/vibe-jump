import Foundation

/// The prompts the bridge pasted into a session, so their `UserPromptSubmit` echo is not posted back to
/// the topic the prompt came from. Paths from Telegram reach the hook either as the exact pasted text,
/// or wrapped in `<pasted_content>` behind leading newlines, so a match also accepts the wrapped form.
/// Text stays in memory for the expiry window and is never logged or persisted.
struct PromptEchoes: Sendable {
    /// A Telegram prompt and its close takes seconds; two minutes covers a delivery that waited behind a turn.
    static let expiry: TimeInterval = 120

    private struct Entry: Equatable, Sendable {
        let text: String
        let at: Date
    }

    private var bySession: [SessionKey: [Entry]] = [:]

    /// Records the text the bridge delivered, which is what the hook payload carries. Phase 4 calls this.
    mutating func remember(_ text: String, for key: SessionKey, at now: Date) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        prune(key, now: now)
        bySession[key, default: []].append(Entry(text: trimmed, at: now))
    }

    /// True when this prompt is the echo of one the bridge delivered.
    func matches(_ raw: String, for key: SessionKey, at now: Date) -> Bool {
        let entries = bySession[key]?.filter { now.timeIntervalSince($0.at) < Self.expiry } ?? []
        guard !entries.isEmpty else { return false }
        let incoming = Self.unwrapped(raw)
        return entries.contains { incoming == $0.text || incoming.contains($0.text) }
    }

    private mutating func prune(_ key: SessionKey, now: Date) {
        guard let entries = bySession[key] else { return }
        let live = entries.filter { now.timeIntervalSince($0.at) < Self.expiry }
        if live.isEmpty { bySession[key] = nil } else { bySession[key] = live }
    }

    /// Removes the paste wrapper and the leading newlines Claude Code adds to a large multi-line paste,
    /// keeping the pasted text itself.
    static func unwrapped(_ raw: String) -> String {
        var text = raw
        if let open = text.range(of: "<pasted_content") {
            if let close = text[open.lowerBound...].firstIndex(of: ">") {
                text.removeSubrange(open.lowerBound..<text.index(after: close))
            }
        }
        if let close = text.range(of: "</pasted_content>") {
            text.removeSubrange(close.lowerBound..<close.upperBound)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
