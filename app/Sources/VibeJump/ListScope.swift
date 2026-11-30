import Foundation

/// What the panel list shows. An auto-open focuses on the session that raised it, and the user leaves focus with the "Show all hidden sessions" row or by typing a filter.
enum ListScope: Equatable {
    case all
    case focused(Set<SessionKey>)

    static func isBlank(_ query: String) -> Bool { query.trimmingCharacters(in: .whitespaces).isEmpty }

    /// Focus holds only while some card is in it. Once every focused session is gone, the list shows everything.
    func isFocusing(cards: [SessionCard], query: String) -> Bool {
        guard case .focused(let keys) = self, Self.isBlank(query) else { return false }
        return cards.contains { Self.isShown($0, in: keys) }
    }

    private static func isShown(_ card: SessionCard, in keys: Set<SessionKey>) -> Bool {
        card.heldPrompt != nil || card.sessionKey.map(keys.contains) == true
    }

    func joining(_ key: SessionKey) -> ListScope {
        if case .focused(let keys) = self { .focused(keys.union([key])) } else { self }
    }

    /// A card holding an ask or question stays in focus, because Claude is blocked on it.
    func apply(to cards: [SessionCard], query: String) -> [SessionCard] {
        guard case .focused(let keys) = self, isFocusing(cards: cards, query: query) else { return SessionFilter.apply(cards, query: query) }
        return cards.filter { Self.isShown($0, in: keys) }
    }

    /// Cards the unfocused list would show that focus hides. Archived cards are not in `cards`, so they never count.
    func hiddenCount(cards: [SessionCard], query: String) -> Int {
        isFocusing(cards: cards, query: query) ? cards.count - apply(to: cards, query: query).count : 0
    }
}
