import AppKit
import SwiftUI

/// A row of the Notifications table: something a session does that can open the panel or play a sound.
enum AttentionTrigger: String, CaseIterable, Identifiable {
    case permission, question, finished, failed

    var id: Self { self }

    var title: String {
        switch self {
        case .permission: "Permission request"
        case .question: "Question"
        case .finished: "Finished"
        case .failed: "Failed"
        }
    }

    /// An ask waits for an answer, so its panel is never closed on a timer, and a turn that ends never takes the panel from it.
    var isAsk: Bool { self == .permission || self == .question }

    var defaultReaction: AttentionReaction {
        switch self {
        case .permission, .question: AttentionReaction(opensPanel: true, sound: .glass)
        case .finished: AttentionReaction(opensPanel: true, sound: .hero)
        case .failed: AttentionReaction(opensPanel: false, sound: nil)
        }
    }

    var openKey: String { "attention.\(rawValue).open" }
    /// The sound's name, or an empty string for no sound.
    var soundKey: String { "attention.\(rawValue).sound" }
}

struct AttentionReaction: Equatable {
    var opensPanel: Bool
    var sound: SystemSound?
}

enum AttentionEvent: Equatable {
    case raised(AttentionTrigger, SessionKey)
    case emptied
}

enum AttentionAction: Equatable {
    case open(select: SessionKey, timed: Bool)
    case select(SessionKey, timed: Bool)
    case close
    case none
}

struct AttentionDecision: Equatable {
    var panel: AttentionAction
    var sound: SystemSound?
}

struct AttentionPolicy {
    static let closeDelayKey = "panelCloseDelay"
    static let closeDelays: [TimeInterval] = [3, 6, 10, 20, 30]
    static let defaultCloseDelay: TimeInterval = 6
    static let untouchedDelayKey = "panelUntouchedCloseDelay"
    static let untouchedDelays: [TimeInterval] = [3, 6, 10, 20, 30, 60]
    static let defaultUntouchedDelay: TimeInterval = 6

    private var reactions = Dictionary(uniqueKeysWithValues: AttentionTrigger.allCases.map { ($0, $0.defaultReaction) })
    var closeDelay = defaultCloseDelay
    var untouchedDelay = defaultUntouchedDelay

    init() {}

    /// A stored sound that is not on this Local Machine falls back to the trigger's default.
    init(defaults: UserDefaults) {
        for trigger in AttentionTrigger.allCases {
            if let open = defaults.object(forKey: trigger.openKey) as? Bool { self[trigger].opensPanel = open }
            if let name = defaults.string(forKey: trigger.soundKey) {
                self[trigger].sound = name.isEmpty ? nil : SystemSound(named: name) ?? trigger.defaultReaction.sound
            }
        }
        let stored = defaults.double(forKey: Self.closeDelayKey)
        closeDelay = Self.closeDelays.contains(stored) ? stored : Self.defaultCloseDelay
        let storedUntouched = defaults.double(forKey: Self.untouchedDelayKey)
        untouchedDelay = Self.untouchedDelays.contains(storedUntouched) ? storedUntouched : Self.defaultUntouchedDelay
    }

    subscript(trigger: AttentionTrigger) -> AttentionReaction {
        get { reactions[trigger] ?? trigger.defaultReaction }
        set { reactions[trigger] = newValue }
    }

    func save(_ trigger: AttentionTrigger, to defaults: UserDefaults) {
        defaults.set(self[trigger].opensPanel, forKey: trigger.openKey)
        defaults.set(self[trigger].sound?.name ?? "", forKey: trigger.soundKey)
    }

    /// Moves the four S2.5 switches into the table once and removes them. Returns the keys it moved.
    @discardableResult
    static func migrateLegacy(in defaults: UserDefaults) -> [String] {
        let moves: [(key: String, triggers: [AttentionTrigger], isSound: Bool)] = [
            ("openPanelOnPermission", [.permission, .question], false),
            ("soundOnAsk", [.permission, .question], true),
            ("openPanelOnDone", [.finished], false),
            ("soundOnDone", [.finished], true),
        ]
        var moved: [String] = []
        for move in moves {
            guard let on = defaults.object(forKey: move.key) as? Bool else { continue }
            for trigger in move.triggers {
                if !move.isSound {
                    defaults.set(on, forKey: trigger.openKey)
                } else if !on {
                    defaults.set("", forKey: trigger.soundKey)
                }
            }
            defaults.removeObject(forKey: move.key)
            moved.append(move.key)
        }
        return moved
    }

    func decide(_ event: AttentionEvent, shown: Bool, auto: Bool, asking: Bool) -> AttentionDecision {
        guard case .raised(let trigger, let key) = event else {
            return AttentionDecision(panel: shown && auto ? .close : .none, sound: nil)
        }
        let reaction = self[trigger]
        let timed = !trigger.isAsk
        let panel: AttentionAction
        if !reaction.opensPanel {
            panel = .none
        } else if !shown {
            panel = .open(select: key, timed: timed)
        } else {
            panel = auto && (trigger.isAsk || !asking) ? .select(key, timed: timed) : .none
        }
        return AttentionDecision(panel: panel, sound: reaction.sound)
    }
}

/// A timed panel closes `delay` after the pointer last left it, or `untouchedDelay` after it opened if the pointer never came in. Nil while the pointer is inside.
struct HoverClose {
    struct Crossing: Equatable {
        let at: Date
        let inside: Bool
    }

    var openedAt: Date
    var delay: TimeInterval
    var crossings: [Crossing] = []
    var untouchedDelay: TimeInterval = 6

    var isInside: Bool { crossings.last?.inside ?? false }

    /// Records a pointer sample. Only a change of side adds a crossing. Returns true when the pointer just came in.
    mutating func sample(inside: Bool, at time: Date) -> Bool {
        guard inside != isInside else { return false }
        crossings.append(Crossing(at: time, inside: inside))
        return inside
    }

    var closeTime: Date? {
        guard !isInside else { return nil }
        guard let last = crossings.last else { return openedAt.addingTimeInterval(untouchedDelay) }
        return last.at.addingTimeInterval(delay)
    }
}

/// What a mouse-down outside the panel does. The status item toggles the panel on its own, and an ask that opened the panel by itself waits for its answer until the user touches the panel.
enum OutsideClick: String {
    case close
    case keepForStatusItem = "keep(status item)"
    case keepForHeldAsk = "keep(held ask)"

    static func decide(onStatusItem: Bool, autoOpened: Bool, touched: Bool, asking: Bool) -> OutsideClick {
        if onStatusItem { return .keepForStatusItem }
        if autoOpened, !touched, asking { return .keepForHeldAsk }
        return .close
    }

    /// A popover shown from inside the panel is a child window of the panel's window.
    static func isPanel(_ window: NSWindow, panel: NSWindow?) -> Bool {
        sequence(first: window, next: \.parent).contains { $0 === panel }
    }
}

final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class FirstMouseHostingController<Content: View>: NSHostingController<Content> {
    override init(rootView: Content) {
        super.init(rootView: rootView)
        view = FirstMouseHostingView(rootView: rootView)
    }

    @MainActor required dynamic init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}
