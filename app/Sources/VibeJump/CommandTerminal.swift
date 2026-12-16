import Foundation

@MainActor protocol MacCommandTerminalProtocol {
    func screen(place: SessionPlace?) -> String?
    func key(place: SessionPlace?, key: CommandKey) -> Bool
}

/// The default bridge drives no terminal, so every command fails as unreachable.
@MainActor struct UnavailableCommandTerminal: MacCommandTerminalProtocol {
    func screen(place: SessionPlace?) -> String? { nil }
    func key(place: SessionPlace?, key: CommandKey) -> Bool { false }
}
