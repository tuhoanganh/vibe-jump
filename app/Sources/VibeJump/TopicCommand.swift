import Foundation

enum CommandKey: String, CaseIterable, Sendable {
    case enter, esc, tab
    case shiftTab = "shift-tab"
    case up, down, left, right, space
    case ctrlU = "ctrl-u"
    case ctrlC = "ctrl-c"
    case one = "1", two = "2", three = "3", four = "4", five = "5"
    case six = "6", seven = "7", eight = "8", nine = "9"

    var label: String {
        switch self {
        case .enter: "Enter"
        case .esc: "Esc"
        case .tab: "Tab"
        case .shiftTab: "Shift-Tab"
        case .up: "Up"
        case .down: "Down"
        case .left: "Left"
        case .right: "Right"
        case .space: "Space"
        case .ctrlU: "Ctrl-U"
        case .ctrlC: "Ctrl-C"
        case .one: "1"
        case .two: "2"
        case .three: "3"
        case .four: "4"
        case .five: "5"
        case .six: "6"
        case .seven: "7"
        case .eight: "8"
        case .nine: "9"
        }
    }

    var tmux: String {
        switch self {
        case .enter: "Enter"
        case .esc: "Escape"
        case .tab: "Tab"
        case .shiftTab: "BTab"
        case .up: "Up"
        case .down: "Down"
        case .left: "Left"
        case .right: "Right"
        case .space: "Space"
        case .ctrlU: "C-u"
        case .ctrlC: "C-c"
        case .one: "1"
        case .two: "2"
        case .three: "3"
        case .four: "4"
        case .five: "5"
        case .six: "6"
        case .seven: "7"
        case .eight: "8"
        case .nine: "9"
        }
    }

    var bytes: String {
        switch self {
        case .enter: "\r"
        case .esc: "\u{1b}"
        case .tab: "\t"
        case .shiftTab: "\u{1b}[Z"
        case .up: "\u{1b}[A"
        case .down: "\u{1b}[B"
        case .left: "\u{1b}[D"
        case .right: "\u{1b}[C"
        case .space: " "
        case .ctrlU: "\u{15}"
        case .ctrlC: "\u{03}"
        case .one: "1"
        case .two: "2"
        case .three: "3"
        case .four: "4"
        case .five: "5"
        case .six: "6"
        case .seven: "7"
        case .eight: "8"
        case .nine: "9"
        }
    }

    /// The canonical name or an alias, lowercased. Ctrl-C is never accepted by /key: two idle Ctrl-C exit Claude.
    static func parse(_ word: String) -> CommandKey? {
        let lowered = word.lowercased()
        switch lowered {
        case "return": return .enter
        case "escape": return .esc
        case "btab", "s-tab": return .shiftTab
        case "c-u": return .ctrlU
        case "ctrl-c", "c-c": return nil
        default: return CommandKey(rawValue: lowered)
        }
    }
}

enum CommandReply: String, CaseIterable, Sendable {
    case ended
    case readOnly = "read_only"
    case killLocal = "kill_local"
    case killConfirm = "kill_confirm"
    case killRefused = "kill_refused"
    case killFailed = "kill_failed"
    case keyUsage = "key_usage"
    case renameUsage = "rename_usage"
    case renameLong = "rename_long"
    case renameControl = "rename_control"
    case terminalFailed = "terminal_failed"
    case answerBusy = "answer_busy"
    case stale
    case expired
    case killing
    case notYet = "not_yet"
    case nowUsage = "now_usage"
    case nowCommand = "now_command"
    case nowControl = "now_control"
    case nowDialog = "now_dialog"
    case nowDraft = "now_draft"
    case nowUnknown = "now_unknown"
    case nowNormal = "now_normal"
    case nowPartial = "now_partial"

    /// A refusal that marks the owner's command message with a reaction instead of replying: the one a held prompt
    /// gets for the same box state.
    var promptReaction: PromptReply? {
        switch self {
        case .nowDialog: .heldDialog
        case .nowDraft: .heldDraft
        default: nil
        }
    }

    var reaction: String? { promptReaction?.reaction }

    var text: String? {
        switch self {
        case .nowDialog, .nowDraft: nil
        case .ended: "This session has ended."
        case .readOnly: "This session is read-only from Telegram."
        case .killLocal: "VibeJump can't end Local Machine sessions."
        case .killConfirm: "Kill this session?"
        case .killRefused: "Not a Claude pane, so it wasn't killed."
        case .killFailed: "Couldn't kill the pane."
        case .keyUsage: "Usage: /key enter, esc, tab, shift-tab, up, down, left, right, space, ctrl-u, or 1 to 9."
        case .renameUsage: "Usage: /rename <name>"
        case .renameLong: "A name is at most 64 characters."
        case .renameControl: "A name can't have control characters."
        case .terminalFailed: "Couldn't reach the terminal."
        case .answerBusy: "An answer is being typed. Try again."
        case .stale: "Sent too long ago, so not run. Send it again."
        case .expired: "Expired. Send /kill again."
        case .killing: "Killing."
        case .notYet: "Not yet"
        case .nowUsage: "Usage: /now <prompt>"
        case .nowCommand: "/now can't send / or ! commands."
        case .nowControl: "/now can't send control characters."
        case .nowUnknown: "Couldn't read Claude's input box, so it wasn't sent."
        case .nowNormal: "Claude's input box is in vim normal mode, so it wasn't sent."
        case .nowPartial: "Typing stopped partway. Check the terminal."
        }
    }

    var silent: Bool { self != .nowPartial }
}

enum TopicCommand: Equatable, Sendable {
    case screen, esc, interrupt
    case key(CommandKey)
    case rename(String)
    case kill, status
    case now([String])
    case general(String)
    case usage(CommandReply)

    static func parse(name: String, args: String) -> TopicCommand {
        switch name.lowercased() {
        case "now":
            let rest = String(args.drop { $0 == " " || $0 == "\t" || $0 == "\n" })
            switch PromptVerdict.of(rest) {
            case .blank: return .usage(.nowUsage)
            case .command: return .usage(.nowCommand)
            case .control: return .usage(.nowControl)
            case .prompt(let lines): return .now(lines)
            }
        case "screen": return .screen
        case "esc": return .esc
        case "interrupt": return .interrupt
        case "kill": return .kill
        case "status": return .status
        case "key":
            let words = whitespaceWords(args)
            guard words.count == 1, let key = CommandKey.parse(words[0]) else { return .usage(.keyUsage) }
            return .key(key)
        case "rename":
            let clean = whitespaceWords(args).joined(separator: " ")
            if clean.isEmpty { return .usage(.renameUsage) }
            if clean.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
                return .usage(.renameControl)
            }
            if clean.unicodeScalars.count > 64 { return .usage(.renameLong) }
            return .rename(clean)
        case "list", "new": return .general(name.lowercased())
        default: return .general(name)
        }
    }

    /// Unicode White_Space on scalars, so Swift and Python split whitespace the same way.
    private static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09...0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
            return true
        default:
            return false
        }
    }

    private static func whitespaceWords(_ text: String) -> [String] {
        var words: [String] = []
        var current = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if isSpace(scalar) {
                if !current.isEmpty { words.append(String(current)); current = String.UnicodeScalarView() }
            } else {
                current.append(scalar)
            }
        }
        if !current.isEmpty { words.append(String(current)) }
        return words
    }
}

enum CommandHost: String, Sendable {
    case local, remote
}

struct CommandState: Equatable, Sendable {
    var gate = GateState()
    var host: CommandHost = .local
    var age: Int? = nil
    /// A Ctrl-C was already sent for this phase, so a second /interrupt sends Escape instead.
    var interrupted = false
}

enum CommandAction: Equatable, Sendable {
    case reply(CommandReply)
    case react
    case screen
    case key(CommandKey)
    case rename(String)
    case confirmKill
    case status
    case notYet
    case now([String])

    var word: String {
        switch self {
        case .reply: "reply"
        case .react: "react"
        case .screen: "screen"
        case .key: "key"
        case .rename: "rename"
        case .confirmKill: "confirm_kill"
        case .status: "status"
        case .notYet: "not_yet"
        case .now: "now"
        }
    }
}

enum CommandPlan {
    static func decide(_ command: TopicCommand, _ state: CommandState) -> CommandAction {
        switch command {
        case .general: return .notYet
        case .usage(let reply): return .reply(reply)
        default: break
        }
        if GateDecision.decide(state.gate) == .ended { return .reply(.ended) }
        if isKeystroke(command), let age = state.age, age > 120 { return .reply(.stale) }
        if command == .kill, state.host == .local { return .reply(.killLocal) }
        if !state.gate.terminal {
            switch command {
            case .screen, .esc, .interrupt, .key, .kill, .now: return .reply(.readOnly)
            default: break
            }
        }
        if case .now = command,
           state.gate.ask || [.permission, .question].contains(state.gate.phase) { return .reply(.nowDialog) }
        switch command {
        case .screen: return .screen
        case .esc: return .key(.esc)
        case .key(let key): return .key(key)
        case .interrupt:
            if state.interrupted { return .key(.esc) }
            return [.working, .thinking, .compacting].contains(state.gate.phase) ? .key(.ctrlC) : .key(.esc)
        case .rename(let name): return .rename(name)
        case .kill: return .confirmKill
        case .status: return .status
        case .now(let lines): return .now(lines)
        case .general, .usage: return .notYet
        }
    }

    private static func isKeystroke(_ command: TopicCommand) -> Bool {
        switch command {
        case .esc, .interrupt, .key, .kill, .now: true
        default: false
        }
    }
}

/// The /now submit keys. Ctrl+X Ctrl+S is Claude Code's send-now chord, bound to chat:sendNow; false makes a busy
/// /now submit with plain Enter, read at the next tool boundary.
enum NowKey {
    static let sendNow = true

    static func submit(busy: Bool) -> (bytes: String, tmux: [String]) {
        if busy && sendNow { return ("\u{18}\u{13}", ["C-x", "C-s"]) }
        return ("\r", ["Enter"])
    }
}

enum NowOutcome: String, Equatable, Sendable {
    case deliveredBusy = "delivered_busy"
    case deliveredIdle = "delivered_idle"
    case dialog, draft, unknown, normal
    case answerBusy = "answer_busy"
    case failed, partial
}

/// The visible terminal screen for a topic: the last 60 lines, HTML-escaped, with Claude's faint input-box
/// suggestion and placeholder blanked.
enum ScreenText {
    struct Cell: Equatable, Sendable {
        var text: String
        var faint: Bool
    }

    static func render(rows: [[Cell]], columns: Int, height: Int) -> String {
        let plain = rows.map { $0.map(\.text).joined() }
        var cells = rows
        if let (marker, bottom) = PromptBox.box(in: plain) {
            for row in marker..<bottom {
                cells[row] = rows[row].enumerated().map { column, cell in
                    Cell(text: cell.faint && (row > marker || column >= 2) ? " " : cell.text, faint: cell.faint)
                }
            }
        }
        var lines = cells.map { $0.map(\.text).joined() }.map { line -> String in
            var end = line.endIndex
            while end > line.startIndex {
                let previous = line.index(before: end)
                guard line[previous].isWhitespace else { break }
                end = previous
            }
            return String(line[..<end])
        }
        while lines.last == "" { lines.removeLast() }
        if lines.count > 60 { lines.removeFirst(lines.count - 60) }
        while !lines.isEmpty, lines.joined(separator: "\n").utf16.count > 3900 { lines.removeFirst() }
        let body = lines.isEmpty ? "(blank)" : escape(lines.joined(separator: "\n"))
        return "\(columns)x\(height)\n<pre>\(body)</pre>"
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
