import AppKit

extension CardStatus {
    var tint: NSColor { indicator.color }

    var restingOpacity: Double {
        switch self {
        case .ended, .unknown: 0.35
        default: 1
        }
    }

    private var urgency: Int? {
        switch self {
        case .permission: 0
        case .question: 1
        case .error: 2
        case .waiting: 3
        case .rateLimited: 4
        case .compacting: 5
        case .working: 6
        case .thinking: 7
        case .starting: 8
        case .done, .ended, .idle, .unknown: nil
        }
    }

    static func mostUrgent(_ cards: [SessionCard]) -> CardStatus? {
        cards.compactMap { card in card.status.urgency.map { (card.status, $0) } }
            .min { $0.1 < $1.1 }?.0
    }
}

enum Pulse {
    static let period = 1.3
    static let low = 0.4
}
