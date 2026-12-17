import Foundation

/// The prompts the bridge pasted into a session, so their `UserPromptSubmit` echo is not posted back to
/// the topic the prompt came from, and the turn it starts knows which message it answers. Paths from Telegram reach
/// the hook either as the exact pasted text, or wrapped in `<pasted_content>` behind leading newlines, so a match
/// also accepts the wrapped form.
/// Text stays in memory for the expiry window and is never logged or persisted.
struct PromptEchoes: Sendable {
    /// A Telegram prompt and its close takes seconds; two minutes covers a delivery that waited behind a turn.
    static let expiry: TimeInterval = 120

    private struct Entry: Equatable, Sendable {
        let text: String
        let at: Date
        /// The owner's Telegram message the text came from.
        let message: Int
    }

    private var bySession: [SessionKey: [Entry]] = [:]

    /// Records the text the bridge is about to type, which is what the hook payload carries. A retry of the same
    /// message replaces its earlier entry.
    mutating func remember(_ text: String, message: Int, for key: SessionKey, at now: Date) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        prune(key, now: now)
        bySession[key, default: []].removeAll { $0.message == message }
        bySession[key, default: []].append(Entry(text: trimmed, at: now, message: message))
    }

    /// The owner's message this prompt echoes, or nil when the bridge did not type it. The entry is taken, so two
    /// prompts with the same text each match their own message: an exact match beats a containing one, oldest first.
    mutating func take(_ raw: String, for key: SessionKey, at now: Date) -> Int? {
        prune(key, now: now)
        guard let entries = bySession[key] else { return nil }
        let incoming = Self.unwrapped(raw)
        guard let index = entries.firstIndex(where: { incoming == $0.text })
                ?? entries.firstIndex(where: { incoming.contains($0.text) }) else { return nil }
        let message = entries[index].message
        bySession[key]?.remove(at: index)
        if bySession[key]?.isEmpty == true { bySession[key] = nil }
        return message
    }

    mutating func forget(message: Int, for key: SessionKey) {
        bySession[key]?.removeAll { $0.message == message }
        if bySession[key]?.isEmpty == true { bySession[key] = nil }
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

    /// The echo Telegram shows: a bold header, then the prompt quoted and escaped. Only the first part
    /// carries the header, and every part closes its quote. Must equal the Remote Machine bridge's echo parts.
    static func htmlParts(_ prompt: String) -> [String] {
        let chunks = echoChunks(prompt)
        return chunks.enumerated().map { index, chunk in
            (index == 0 ? echoHeader : "") + echoOpen + escape(chunk) + echoClose
        }
    }

    static let echoHeader = "<b>Your prompt</b>\n"
    static let echoOpen = "<blockquote expandable>"
    static let echoClose = "</blockquote>"

    private static let headerVisible = "Your prompt\n".utf16.count

    /// Splits the unescaped prompt on the 4096 visible limit, reserving the header on the first part so
    /// no part's visible text exceeds the limit.
    private static func echoChunks(_ prompt: String) -> [String] {
        guard !prompt.isEmpty else { return [] }
        var chunks: [String] = []
        var current = ""
        var visible = 0
        var budget = TelegramHTML.limit - headerVisible
        for char in prompt {
            let width = String(char).utf16.count
            if visible + width > budget {
                chunks.append(current)
                current = ""
                visible = 0
                budget = TelegramHTML.limit
            }
            current.append(char)
            visible += width
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
