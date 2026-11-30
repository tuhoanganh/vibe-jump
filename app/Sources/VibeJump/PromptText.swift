import Foundation

/// A UserPromptSubmit also carries text the user never typed. Background-task notifications and reminders arrive as prompts, and slash and bash commands arrive wrapped in tags.
enum PromptText {
    /// What the card shows for a prompt, or nil when the prompt is injected by the system and the previous one should stay.
    static func display(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("<task-notification>") || text.hasPrefix("<system-reminder>") || text.hasPrefix("<agent-message from=") { return nil }
        if let name = tagBody("command-name", in: text) {
            guard !name.isEmpty else { return nil }
            let args = tagBody("command-args", in: text) ?? ""
            return args.isEmpty ? name : "\(name) \(args)"
        }
        if let command = tagBody("bash-input", in: text) {
            return command.isEmpty ? nil : "! \(command)"
        }
        return text
    }

    /// False for a prompt the system injected, such as a subagent hand-back. Those neither unarchive a card nor reset what it keeps.
    static func isUserPrompt(_ raw: String) -> Bool { display(raw) != nil }

    private static func tagBody(_ tag: String, in text: String) -> String? {
        guard let open = text.range(of: "<\(tag)>"), let close = text.range(of: "</\(tag)>", range: open.upperBound..<text.endIndex) else { return nil }
        return text[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum TurnOrigin: Equatable, Sendable {
    case user, handBack, system

    init(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("<agent-message from=") { self = .handBack }
        else if PromptText.isUserPrompt(raw) { self = .user }
        else { self = .system }
    }

    var raisesFinished: Bool { self != .system }
}
