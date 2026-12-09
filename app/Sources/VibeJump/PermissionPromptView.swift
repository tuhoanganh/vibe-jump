import AppKit
import SwiftUI

struct PermissionPromptView: View {
    let prompt: PermissionPrompt
    let route: AnswerRoute
    let sending: PermissionAnswer?
    let onAnswer: (PermissionAnswer) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(prompt.title).lineLimit(1).truncationMode(.tail)
            }
            .textRole(.title)
            .reportFrame("permission-title")
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if prompt.isCommand { Text("$").foregroundStyle(Ink.secondary) }
                Text(prompt.code).foregroundStyle(Ink.label).lineLimit(3).truncationMode(.tail)
            }
            .textRole(.code)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Space.two)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: Radius.control).fill(Ink.field))
            .overlay(RoundedRectangle(cornerRadius: Radius.control).strokeBorder(Ink.separator, lineWidth: 0.5))
            .reportFrame("permission-code")
            HStack(spacing: 6) {
                ForEach(PermissionAnswer.allCases, id: \.self) { answer in
                    Button { onAnswer(answer) } label: {
                        HStack(spacing: 4) {
                            if sending == answer { ProgressView().controlSize(.mini) }
                            Text(answer.label(on: route))
                        }
                    }
                    .buttonStyle(AnswerButtonStyle(answer: answer))
                    .disabled(sending != nil || !prompt.offers(answer, on: route))
                    .help(help(answer))
                    .reportFrame("answer:\(answer.rawValue)")
                }
            }
        }
    }

    private func help(_ answer: PermissionAnswer) -> String {
        switch (answer, route) {
        case (.deny, .hook): "Refuse this request. Claude carries on without it."
        case (.deny, .pane): "Pick No in Claude's prompt. Claude stops and waits for you."
        case (.allowOnce, _): "Allow this request once."
        case (.alwaysAllow, .hook): prompt.offers(.alwaysAllow, on: .hook)
            ? "Allow, and keep the rule Claude suggested so it stops asking." : "Claude suggested no rule to keep for this request."
        case (.alwaysAllow, .pane): "Pick the option in Claude's prompt that stops it asking again."
        case (.bypass, .hook): "Allow, and switch this session to bypass permissions. Claude ignores the switch unless it was started with bypass available."
        case (.bypass, .pane): "Pick \"switch to auto mode\" in Claude's prompt. The prompt on this host has no bypass option."
        }
    }
}

extension PermissionAnswer {
    var fill: NSColor {
        switch self {
        case .deny: NSColor(hex: 0x3A3A3C)
        case .allowOnce: .appearance(light: .white, dark: NSColor(hex: 0xE5E5EA))
        case .alwaysAllow: NSColor(hex: 0x2F6FDB)
        case .bypass: NSColor(hex: 0xB3362D)
        }
    }

    var ink: NSColor { self == .allowOnce ? NSColor(hex: 0x1D1D1F) : .white }
}

extension PlanMode {
    var answerStyle: AnswerButtonStyle {
        switch self {
        case .auto: AnswerButtonStyle(answer: .alwaysAllow)
        case .manual: AnswerButtonStyle(answer: .allowOnce)
        case .bypass: AnswerButtonStyle(answer: .bypass)
        }
    }
}

struct AnswerButtonStyle: ButtonStyle {
    let fill: NSColor
    let ink: NSColor
    let outlined: Bool

    @Environment(\.isEnabled) private var isEnabled

    init(answer: PermissionAnswer) {
        self.init(fill: answer.fill, ink: answer.ink, outlined: answer == .allowOnce)
    }

    init(fill: NSColor, ink: NSColor, outlined: Bool) {
        self.fill = fill
        self.ink = ink
        self.outlined = outlined
    }

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: Radius.control)
        configuration.label
            .textRole(.body)
            .fontWeight(.medium)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .foregroundStyle(Color(nsColor: ink))
            .frame(maxWidth: .infinity, minHeight: 26)
            .background(shape.fill(Color(nsColor: fill)))
            .overlay(shape.strokeBorder(Ink.separator, lineWidth: outlined ? 0.5 : 0))
            .contentShape(shape)
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.4)
    }
}
