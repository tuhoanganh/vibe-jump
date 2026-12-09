import Foundation

/// How Claude's plan dialog ends an approval. Each mode is a `setMode` entry in the hook's `updatedPermissions`.
enum PlanMode: CaseIterable, Sendable {
    case auto, manual, bypass

    var label: String {
        switch self {
        case .auto: "Auto Mode"
        case .manual: "Manually Approve"
        case .bypass: "Bypass Permissions"
        }
    }

    var permissionMode: String {
        switch self {
        case .auto: "auto"
        case .manual: "default"
        case .bypass: "bypassPermissions"
        }
    }

    var help: String {
        switch self {
        case .auto: "Approve the plan and switch this session to auto mode. Claude ignores the switch when auto mode is unavailable to the session."
        case .manual: "Approve the plan and review each edit yourself."
        case .bypass: "Approve the plan and switch this session to bypass permissions. Claude ignores the switch unless it was started with bypass available."
        }
    }
}

enum PlanAnswer: Equatable, Sendable {
    case approve(PlanMode)
    case reject(feedback: String)

    var logLabel: String {
        switch self {
        case .approve(let mode): "approve \(mode.permissionMode)"
        case .reject: "feedback"
        }
    }

    var outcome: AskOutcome {
        if case .reject = self { .denied } else { .allowed }
    }
}

/// An `ExitPlanMode` ask. Claude Code injects `plan` and `planFilePath` into the hook's tool input, and an allow must echo that input back.
struct PlanPrompt: Equatable {
    static let toolName = "ExitPlanMode"

    let plan: String
    let filePath: String?
    private let input: JSONValue

    init(_ tool: ToolCall) {
        input = tool.input
        let fields: [String: JSONValue] = if case .object(let object) = tool.input { object } else { [:] }
        func text(_ key: String) -> String? {
            guard case .string(let value)? = fields[key] else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        plan = text("plan") ?? ""
        filePath = text("planFilePath")
    }

    /// What the card renders: the plan, or where to find it when Claude Code attached none.
    var markdown: String {
        if !plan.isEmpty { return plan }
        return filePath.map { "The plan is in `\($0)`." } ?? "Claude attached no plan text. Open the terminal to read it."
    }

    func hookReply(_ answer: PlanAnswer) -> HookReply? {
        let decision: [String: JSONValue]
        switch answer {
        case .approve(let mode):
            let setMode: JSONValue = .object(["type": .string("setMode"), "mode": .string(mode.permissionMode), "destination": .string("session")])
            decision = ["behavior": .string("allow"), "updatedInput": input, "updatedPermissions": .array([setMode])]
        case .reject(let feedback):
            guard let message = DisplayNames.trimmed(feedback) else { return nil }
            decision = ["behavior": .string("deny"), "message": .string(message)]
        }
        let output: JSONValue = .object(["hookSpecificOutput": .object(["hookEventName": .string("PermissionRequest"), "decision": .object(decision)])])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(output)).map(HookReply.json)
    }
}
