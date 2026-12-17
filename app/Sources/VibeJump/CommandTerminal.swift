import Foundation

@MainActor protocol LocalCommandTerminalProtocol {
    func screen(place: SessionPlace?) -> String?
    func key(place: SessionPlace?, key: CommandKey) -> Bool
    func now(place: SessionPlace?, lines: [String], sid8: String) async -> NowOutcome
}

extension LocalCommandTerminalProtocol {
    func now(place: SessionPlace?, lines: [String], sid8: String) async -> NowOutcome { .failed }
}

/// The default bridge drives no terminal, so every command fails as unreachable.
@MainActor struct UnavailableCommandTerminal: LocalCommandTerminalProtocol {
    func screen(place: SessionPlace?) -> String? { nil }
    func key(place: SessionPlace?, key: CommandKey) -> Bool { false }
}

/// Drives one Local Machine session's iTerm2 tab for topic commands: /screen reads the visible terminal and /esc,
/// /interrupt, and /key type one key.
@MainActor final class LocalCommandTerminal: LocalCommandTerminalProtocol {
    /// Claude redraws its footer this soon after a key.
    static let escSettle: TimeInterval = 0.3

    private let script: ITermScripting
    private let nowDelivery: LocalNowDelivery
    private let vim: () -> Bool
    private let pause: (TimeInterval) -> Void

    init(script: ITermScripting, vim: @escaping () -> Bool = { ClaudeSettings.vimMode() },
         pause: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        self.script = script
        self.vim = vim
        self.pause = pause
        nowDelivery = LocalNowDelivery(script: script)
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
        guard let session = session(place), case .sent = script.key(session: session, bytes: key.bytes) else { return false }
        if key == .esc, vim() { insertAfterEscape(session) }
        return true
    }

    /// In vim mode an Escape that leaves an idle box in normal mode is followed by `i`, as on the Remote Machine:
    /// Telegram has no key to leave normal mode, and every prompt waits while the box is in it.
    private func insertAfterEscape(_ session: String) {
        pause(Self.escSettle)
        guard case .text(let screen) = script.screen(session: session) else { return }
        let read: BoxRead
        switch script.styledScreen(session: session) {
        case .success(let styled): read = PromptBox.classify(styled, vim: true)
        case .failure: read = PromptBox.classifyPlain(screen, vim: true)
        }
        if read.kind == .normal { _ = script.key(session: session, bytes: "i") }
    }

    func now(place: SessionPlace?, lines: [String], sid8: String) async -> NowOutcome {
        await nowDelivery.now(place: place, lines: lines, sid8: sid8)
    }
}

/// One /now attempt in a Local Machine session's iTerm2 tab: read the box, refuse a dialog, draft, vim normal mode, or
/// unreadable box, then type the lines and submit with Enter or Ctrl+X Ctrl+S. One attempt only; nothing is retried
/// and no cleanup key is sent, since C-c would end a running turn.
@MainActor final class LocalNowDelivery {
    let script: ITermScripting
    let vim: () -> Bool
    let log: (String) -> Void

    init(script: ITermScripting, vim: @escaping () -> Bool = { ClaudeSettings.vimMode() },
         log: @escaping (String) -> Void = { AppLog.write($0) }) {
        self.script = script
        self.vim = vim
        self.log = log
    }

    func now(place: SessionPlace?, lines: [String], sid8: String) async -> NowOutcome {
        guard case .iterm(let value)? = place, case .iterm(let session) = CardTarget.iterm(hookValue: value) else {
            log("tg now \(sid8) no-session")
            return .failed
        }
        for attempt in 0..<2 {
            let screen: String
            switch script.screen(session: session) {
            case .text(let text): screen = text
            case .gone:
                log("tg now \(sid8) gone")
                return .failed
            case .failed(let code):
                log("tg now \(sid8) read-failed code=\(code)")
                return .failed
            }
            let read: BoxRead
            switch script.styledScreen(session: session) {
            case .success(let styled):
                read = PromptBox.classify(styled, vim: vim(), busyOK: true)
            case .failure(let failure):
                log("tg now \(sid8) api=\(failure.word)")
                read = PromptBox.classifyPlain(screen, vim: vim(), busyOK: true)
            }
            switch read.kind {
            case .draft: return .draft
            case .dialog: return .dialog
            case .unknown, .busy: return .unknown
            case .normal: return .normal
            case .empty: break
            }
            let expected = PromptBox.boxText(in: screen.components(separatedBy: "\n")) ?? screen
            let submit = NowKey.submit(busy: read.busy).bytes
            let typing = script.typeNow(session: session, expectedBox: expected,
                                        text: lines.joined(separator: "\n"), submit: submit)
            switch typing {
            case .sent:
                return read.busy ? .deliveredBusy : .deliveredIdle
            case .changed:
                if attempt == 1 {
                    log("tg now \(sid8) changed twice")
                    return .unknown
                }
            case .gone:
                log("tg now \(sid8) gone")
                return .failed
            case .failed(let code):
                log("tg now \(sid8) type-failed code=\(code)")
                return .failed
            case .partial(let code):
                log("tg now \(sid8) partial code=\(code)")
                return .partial
            }
        }
        return .unknown
    }
}
