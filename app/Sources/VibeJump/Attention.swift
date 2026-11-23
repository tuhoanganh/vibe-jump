import AppKit
import SwiftUI

enum AttentionEvent: Equatable {
    case held(SessionKey)
    case finished(SessionKey)
    case emptied
}

enum AttentionSound: String {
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
    static let doneLinger: TimeInterval = 6

    var openOnAsk = true
    var openOnDone = true
    var soundOnAsk = true
    var soundOnDone = true

    init() {}

    init(defaults: UserDefaults) {
        func flag(_ key: String) -> Bool { defaults.object(forKey: key) as? Bool ?? true }
        openOnAsk = flag(Self.openOnAskKey)
        openOnDone = flag(Self.openOnDoneKey)
        soundOnAsk = flag(Self.soundOnAskKey)
        soundOnDone = flag(Self.soundOnDoneKey)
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
