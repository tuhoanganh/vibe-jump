import AppKit
import SwiftUI

enum AttentionEvent: Equatable {
    case held(SessionKey)
    case finished(SessionKey)
    case emptied
}

enum AttentionSound: String, CaseIterable {
    case ask = "Glass"
    case done = "Hero"
}

enum AttentionAction: Equatable {
    case open(select: SessionKey, timed: Bool)
    case select(SessionKey, timed: Bool)
    case close
    case none
}

struct AttentionDecision: Equatable {
    var panel: AttentionAction
    var sound: AttentionSound?
}

struct AttentionPolicy {
    static let openOnAskKey = "openPanelOnPermission"
    static let openOnDoneKey = "openPanelOnDone"
    static let soundOnAskKey = "soundOnAsk"
    static let soundOnDoneKey = "soundOnDone"
    static let closeDelayKey = "panelCloseDelay"
    static let closeDelays: [TimeInterval] = [3, 6, 10, 20, 30]
    static let defaultCloseDelay: TimeInterval = 6

    var openOnAsk = true
    var openOnDone = true
    var soundOnAsk = true
    var soundOnDone = true
    var closeDelay = defaultCloseDelay

    init() {}

    init(defaults: UserDefaults) {
        func flag(_ key: String) -> Bool { defaults.object(forKey: key) as? Bool ?? true }
        openOnAsk = flag(Self.openOnAskKey)
        openOnDone = flag(Self.openOnDoneKey)
        soundOnAsk = flag(Self.soundOnAskKey)
        soundOnDone = flag(Self.soundOnDoneKey)
        let stored = defaults.double(forKey: Self.closeDelayKey)
        closeDelay = Self.closeDelays.contains(stored) ? stored : Self.defaultCloseDelay
    }

    func decide(_ event: AttentionEvent, shown: Bool, auto: Bool, asking: Bool) -> AttentionDecision {
        switch event {
        case .held(let key):
            let sound = soundOnAsk ? AttentionSound.ask : nil
            guard openOnAsk else { return AttentionDecision(panel: .none, sound: sound) }
            if !shown { return AttentionDecision(panel: .open(select: key, timed: false), sound: sound) }
            return AttentionDecision(panel: auto ? .select(key, timed: false) : .none, sound: sound)
        case .finished(let key):
            let sound = soundOnDone ? AttentionSound.done : nil
            guard openOnDone else { return AttentionDecision(panel: .none, sound: sound) }
            if !shown { return AttentionDecision(panel: .open(select: key, timed: true), sound: sound) }
            return AttentionDecision(panel: auto && !asking ? .select(key, timed: true) : .none, sound: sound)
        case .emptied:
            return AttentionDecision(panel: shown && auto ? .close : .none, sound: nil)
        }
    }
}

/// A timed panel closes `delay` after the pointer last left it, or after it opened if the pointer never came in. Nil while the pointer is inside.
struct HoverClose {
    struct Crossing: Equatable {
        let at: Date
        let inside: Bool
    }

    var openedAt: Date
    var delay: TimeInterval
    var crossings: [Crossing] = []

    var isInside: Bool { crossings.last?.inside ?? false }

    /// Records a pointer sample. Only a change of side adds a crossing. Returns true when the pointer just came in.
    mutating func sample(inside: Bool, at time: Date) -> Bool {
        guard inside != isInside else { return false }
        crossings.append(Crossing(at: time, inside: inside))
        return inside
    }

    var closeTime: Date? {
        guard !isInside else { return nil }
        return (crossings.last?.at ?? openedAt).addingTimeInterval(delay)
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
