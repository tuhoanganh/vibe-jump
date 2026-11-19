import AppKit
import SwiftUI

enum AttentionEvent: Equatable {
    case held(SessionKey)
    case emptied
}

enum AttentionAction: Equatable {
    case open(select: SessionKey)
    case select(SessionKey)
    case close
    case none
}

struct AttentionPolicy {
    static let defaultsKey = "openPanelOnPermission"

    var enabled: Bool

    init(enabled: Bool) { self.enabled = enabled }

    init(defaults: UserDefaults) {
        self.init(enabled: defaults.object(forKey: Self.defaultsKey) as? Bool ?? true)
    }

    func decide(_ event: AttentionEvent, shown: Bool, auto: Bool) -> AttentionAction {
        switch event {
        case .held(let key):
            guard enabled else { return .none }
            if !shown { return .open(select: key) }
            return auto ? .select(key) : .none
        case .emptied:
            return shown && auto ? .close : .none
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
