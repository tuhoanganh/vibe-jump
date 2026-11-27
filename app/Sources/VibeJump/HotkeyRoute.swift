import Foundation

/// What the store holds when a hotkey fires.
struct HotkeyContext: Equatable {
    struct Ask: Equatable {
        let key: SessionKey
        let card: SessionCard.ID
        let isPermission: Bool
        /// When the hook's PermissionRequest arrived.
        let at: Date
    }

    struct Done: Equatable {
        let card: SessionCard.ID
        /// The card's `since`, the time its age column counts from.
        let at: Date
    }

    enum Selected: Equatable {
        case nothing
        case question
        case permission(SessionKey)
    }

    var shown: Bool
    var selected: Selected
    var asks: [Ask]
    var done: [Done]
}

enum HotkeyOutcome: Equatable {
    case toggle
    /// Does what Return does on the card.
    case jump(SessionCard.ID)
    case openPanel
    case answer(SessionKey, PermissionDecision)
    /// Opens the panel on the request without focus and answers nothing, so the command is seen before it runs.
    case reveal(SessionKey)
    case ignore(String)

    var logLabel: String {
        switch self {
        case .toggle: "toggle"
        case .jump(let card): "jump \(card)"
        case .openPanel: "open panel, nothing waiting"
        case .answer(let key, let decision): "\(decision == .allow ? "allow" : "deny") \(key.host) \(key.sessionId.prefix(8))"
        case .reveal(let key): "reveal \(key.host) \(key.sessionId.prefix(8)), not answered"
        case .ignore(let why): "ignored, \(why)"
        }
    }
}

enum HotkeyRoute {
    static func decide(_ action: HotkeyAction, _ context: HotkeyContext) -> HotkeyOutcome {
        switch action {
        case .togglePanel:
            return .toggle
        case .jumpToAttention:
            if let ask = context.asks.max(by: { $0.at < $1.at }) { return .jump(ask.card) }
            if let done = context.done.max(by: { $0.at < $1.at }) { return .jump(done.card) }
            return .openPanel
        case .allow, .deny:
            guard context.shown else {
                let newest = context.asks.filter(\.isPermission).max { $0.at < $1.at }
                return newest.map { .reveal($0.key) } ?? .ignore("no pending permission")
            }
            switch context.selected {
            case .permission(let key): return .answer(key, action == .allow ? .allow : .deny)
            case .question: return .ignore("the selected card asks a question")
            case .nothing: return .ignore("the selected card has no pending permission")
            }
        }
    }
}
