import Foundation

/// Old idle sessions render as one line, so the panel keeps its room for live work.
enum Compaction {
    static let threshold: TimeInterval = 60 * 60

    /// Dormant cards sink to the bottom of their host group whether or not they render compact, so selecting one never moves it.
    static func isDormant(_ card: SessionCard, now: Date) -> Bool {
        rests(card.status) && card.heldPrompt == nil && card.work.runningSubagents == 0
            && now.timeIntervalSince(card.since) >= threshold
    }

    static func isCompact(_ card: SessionCard, now: Date, selected: Bool, expanded: Bool) -> Bool {
        !selected && !expanded && isDormant(card, now: now)
    }

    static func order(_ cards: [SessionCard], now: Date) -> [SessionCard] {
        let dormant = cards.filter { isDormant($0, now: now) }
        return cards.filter { !isDormant($0, now: now) } + dormant.sorted { $0.since > $1.since }
    }

    private static func rests(_ status: CardStatus) -> Bool {
        switch status {
        case .idle, .done, .ended: true
        case .starting, .working, .thinking, .compacting, .rateLimited, .error, .waiting, .permission, .question, .unknown: false
        }
    }
}
