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

extension IndicatorState {
    /// A status written as a word or a value. Light takes a darker shade, because amber and green fall below 4.5 to 1 on the light material.
    var textColor: NSColor {
        switch self {
        case .idle: .secondaryLabelColor
        case .thinking: .appearance(light: NSColor(hex: 0x8944AB), dark: NSColor(hex: 0xDA8FFF))
        case .working: .appearance(light: NSColor(hex: 0x0040DD), dark: NSColor(hex: 0x409CFF))
        case .waiting: .appearance(light: NSColor(hex: 0x8A5700), dark: NSColor(hex: 0xFFBF29))
        case .done: .appearance(light: NSColor(hex: 0x1E7A35), dark: NSColor(hex: 0x30D158))
        case .error: .appearance(light: NSColor(hex: 0xD70015), dark: NSColor(hex: 0xFF6961))
        case .compacting: .appearance(light: NSColor(hex: 0x0071A4), dark: NSColor(hex: 0x70D7FF))
        }
    }
}
