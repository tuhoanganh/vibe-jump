import Foundation

/// How an answer reaches Claude. A held hook prints the decision. A Remote Machine tmux pane gets the dialog option's digit,
/// because there Claude waits for every PermissionRequest hook and a held hook would block Vibe Island.
enum AnswerRoute: Equatable, Sendable {
    case hook, pane
}

enum PermissionAnswer: String, CaseIterable, Sendable {
    case deny, allowOnce, alwaysAllow, bypass

    /// The Remote Machine dialog has no bypass option, so the fourth answer picks its auto mode option there and says so.
    func label(on route: AnswerRoute) -> String {
        switch self {
        case .deny: "Deny"
        case .allowOnce: "Allow Once"
        case .alwaysAllow: "Always Allow"
        case .bypass: route == .pane ? "Auto Mode" : "Bypass"
        }
    }

    /// The word `vibe-jump --answer` and the Remote Machine's answer.py take for this answer on a pane.
    var paneChoice: String {
        switch self {
        case .deny: "no"
        case .allowOnce: "yes"
        case .alwaysAllow: "always"
        case .bypass: "auto"
        }
    }

    /// After No on a Remote Machine dialog, Claude stops the turn and waits for the user, so the card waits too.
    func outcome(on route: AnswerRoute) -> AskOutcome {
        switch (self, route) {
        case (.deny, .hook): .denied
        case (.deny, .pane): .dismissed
        default: .allowed
        }
    }

    /// The decision a held hook prints. Nil for Always Allow when Claude suggested no rule to keep.
    func hookReply(suggestions: [JSONValue]) -> HookReply? {
        let decision: [String: JSONValue]
        switch self {
        case .deny:
            decision = ["behavior": .string("deny"), "message": .string("Denied in VibeJump.")]
        case .allowOnce:
            decision = ["behavior": .string("allow")]
        case .alwaysAllow:
            guard !suggestions.isEmpty else { return nil }
            decision = ["behavior": .string("allow"), "updatedPermissions": .array(suggestions)]
        case .bypass:
            let mode: JSONValue = .object(["type": .string("setMode"), "mode": .string("bypassPermissions"), "destination": .string("session")])
            decision = ["behavior": .string("allow"), "updatedPermissions": .array([mode])]
        }
        let output: JSONValue = .object(["hookSpecificOutput": .object(["hookEventName": .string("PermissionRequest"), "decision": .object(decision)])])
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(output)).map(HookReply.json)
    }
}

struct PermissionPrompt: Equatable {
    let title: String
    let code: String
    let isCommand: Bool
    /// Text the Remote Machine dialog must show before a key is sent: the whole command, or a file's name, which the dialog shows relative.
    let expect: String
    let suggestions: [JSONValue]

    init(_ ask: PermissionAsk) {
        let input: [String: JSONValue] = if case .object(let fields) = ask.tool.input { fields } else { [:] }
        func text(_ key: String) -> String? {
            guard case .string(let value)? = input[key] else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        title = text("description") ?? ask.tool.name
        code = ToolPreview.line(for: ask.tool)
        isCommand = ask.tool.name == "Bash"
        let fileTools: Set = ["Edit", "Write", "NotebookEdit", "Read"]
        if isCommand, let command = text("command") {
            expect = command.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        } else {
            expect = fileTools.contains(ask.tool.name) ? text("file_path").map { ($0 as NSString).lastPathComponent } ?? code : code
        }
        suggestions = ask.suggestions
    }

    /// A hook can only keep a rule Claude suggested. A Remote Machine dialog decides for itself, and the host refuses when it has no such option.
    func offers(_ answer: PermissionAnswer, on route: AnswerRoute) -> Bool {
        answer != .alwaysAllow || route == .pane || !suggestions.isEmpty
    }
}
