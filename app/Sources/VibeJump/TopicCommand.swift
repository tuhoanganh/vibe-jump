import Foundation

enum CommandKey: String, CaseIterable, Sendable {
    case enter, esc, tab
    case shiftTab = "shift-tab"
    case up, down, left, right, space
    case ctrlU = "ctrl-u"
    case ctrlC = "ctrl-c"
    case one = "1", two = "2", three = "3", four = "4", five = "5"
    case six = "6", seven = "7", eight = "8", nine = "9"

    var label: String { "" }
    var tmux: String { "" }
    var bytes: String { "" }

    static func parse(_ word: String) -> CommandKey? { nil }
}

enum CommandReply: String, CaseIterable, Sendable {
    case ended
    case readOnly = "read_only"
    case killMac = "kill_mac"
    case killConfirm = "kill_confirm"
    case killRefused = "kill_refused"
    case killFailed = "kill_failed"
    case keyUsage = "key_usage"
    case renameUsage = "rename_usage"
    case renameLong = "rename_long"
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

    var text: String {
        switch self {
        case .ended: "This session has ended."
        case .readOnly: "This session is read-only from Telegram."
        case .killMac: "VibeJump can't end Mac sessions."
        case .killConfirm: "Kill this session?"
        case .killRefused: "Not a Claude pane, so it wasn't killed."
        case .killFailed: "Couldn't kill the pane."
        case .keyUsage: "Usage: /key enter, esc, tab, shift-tab, up, down, left, right, space, ctrl-u, or 1 to 9."
        case .renameUsage: "Usage: /rename <name>"
        case .renameLong: "A name is at most 64 characters."
        case .terminalFailed: "Couldn't reach the terminal."
        case .answerBusy: "An answer is being typed. Try again."
        case .stale: "Sent too long ago, so not run. Send it again."
        case .expired: "Expired. Send /kill again."
        case .killing: "Killing."
        case .notYet: "Not yet"
        case .nowUsage: "Usage: /now <prompt>"
        case .nowCommand: "/now can't send / or ! commands."
        case .nowControl: "/now can't send control characters."
        case .nowDialog: "Claude is showing a dialog, so it wasn't sent."
        case .nowDraft: "Unsent text in the box, so not sent."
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
    case general(String)
    case usage(CommandReply)

    static func parse(name: String, args: String) -> TopicCommand {
        .general(name)
    }
}

enum CommandHost: String, Sendable {
    case mac, vm
}

struct CommandState: Equatable, Sendable {
    var gate = GateState()
    var host: CommandHost = .mac
    var age: Int? = nil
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
        }
    }
}

enum CommandPlan {
    static func decide(_ command: TopicCommand, _ state: CommandState) -> CommandAction {
        .notYet
    }
}

/// The visible terminal screen for a topic: the last 60 lines, HTML-escaped, with Claude's faint input-box
/// suggestion and placeholder blanked.
enum ScreenText {
    struct Cell: Equatable, Sendable {
        var text: String
        var faint: Bool
    }

    static func render(rows: [[Cell]], columns: Int, height: Int) -> String {
        ""
    }
}
