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

/// Drives one Mac session's iTerm2 tab for topic commands: /screen reads the visible terminal and /esc,
/// /interrupt, and /key type one key.
@MainActor final class MacCommandTerminal: MacCommandTerminalProtocol {
    private let script: ITermScripting

    init(script: ITermScripting) {
        self.script = script
    }

    private func session(_ place: SessionPlace?) -> String? {
        guard case .iterm(let value)? = place, case .iterm(let session) = CardTarget.iterm(hookValue: value) else {
            return nil
        }
        return session
    }

    func screen(place: SessionPlace?) -> String? {
        guard let session = session(place), case .screen(let text, let columns, let rows) = script.grab(session: session)
        else { return nil }
        let cells: [[ScreenText.Cell]]
        switch script.styledScreen(session: session) {
        case .success(let styled):
            cells = styled.rows.map { $0.map { ScreenText.Cell(text: $0.text, faint: $0.faint) } }
        case .failure:
            cells = text.components(separatedBy: "\n").map { line in
                Array(line).map { ScreenText.Cell(text: String($0), faint: false) }
            }
        }
        return ScreenText.render(rows: cells, columns: columns, height: rows)
    }

    func key(place: SessionPlace?, key: CommandKey) -> Bool {
        guard let session = session(place) else { return false }
        if case .sent = script.key(session: session, bytes: key.bytes) { return true }
        return false
    }
}
