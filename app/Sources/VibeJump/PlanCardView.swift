import AppKit
import SwiftUI

/// The plan Claude finished, rendered as markdown, with the choices of Claude's own plan dialog.
struct PlanPromptView: View {
    static let planCap: CGFloat = 240

    let prompt: PlanPrompt
    let route: AnswerRoute
    let onAnswer: (PlanAnswer) -> Void
    let onOpen: () -> Void
    let onTyping: (Bool) -> Void

    @State private var feedback = ""
    @State private var box = WindowBox()
    @FocusState private var focused: Bool
    @Environment(\.panelTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            planBox
            if route == .hook {
                field
                buttons
            } else {
                terminalRow
            }
        }
        .controlSize(.small)
        .background(WindowReader(box: box))
        .onChange(of: focused) { _, field in onTyping(field) }
        .onDisappear { onTyping(false) }
    }

    private var planBox: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Plan").fontWeight(.medium).foregroundStyle(Ink.secondary)
                Spacer(minLength: 8)
                if let path = prompt.filePath {
                    Text((path as NSString).lastPathComponent)
                        .textRole(.code)
                        .foregroundStyle(Ink.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(path)
                }
            }
            .textRole(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Divider()
            ScrollView {
                ReplyMarkdownView(text: prompt.markdown)
                    .padding(.horizontal, Space.three)
                    .padding(.vertical, Space.two)
            }
            .frame(maxHeight: Self.planCap)
        }
        .background(RoundedRectangle(cornerRadius: Radius.card).fill(Ink.raised))
        .clipShape(RoundedRectangle(cornerRadius: Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Radius.card).strokeBorder(Ink.separator, lineWidth: 1))
        .reportFrame("plan-box")
    }

    private var field: some View {
        HStack(spacing: 6) {
            TextField("Tell Claude what to change…", text: $feedback)
                .textFieldStyle(.plain)
                .textRole(.body)
                .focused($focused)
                .onSubmit(send)
                .simultaneousGesture(TapGesture().onEnded {
                    NSApp.activate()
                    box.window?.makeKey()
                    DispatchQueue.main.async { focused = true }
                })
            Button(action: send) { Image(systemName: "arrow.up.circle.fill") }
                .buttonStyle(.plain)
                .foregroundStyle(canSend ? theme.accent.color : Ink.tertiary)
                .disabled(!canSend)
                .help("Reject the plan and send this to Claude")
                .reportFrame("plan-send")
        }
        .padding(.horizontal, Space.two)
        .padding(.vertical, Space.one)
        .background(RoundedRectangle(cornerRadius: Radius.control).fill(Ink.field))
        .overlay(RoundedRectangle(cornerRadius: Radius.control).strokeBorder(focused ? theme.accent.color : Ink.separator, lineWidth: 1))
        .reportFrame("plan-field")
    }

    private var buttons: some View {
        HStack(spacing: 6) {
            ForEach(PlanMode.allCases, id: \.self) { mode in
                Button { onAnswer(.approve(mode)) } label: { Text(mode.label) }
                    .buttonStyle(mode.answerStyle)
                    .help(mode.help)
                    .reportFrame("plan:\(mode.permissionMode)")
            }
        }
    }

    private var terminalRow: some View {
        HStack(spacing: 8) {
            Text("Answer this plan in Claude's terminal.")
                .textRole(.secondary)
                .foregroundStyle(Ink.secondary)
            Spacer(minLength: 4)
            Button("Open terminal", action: onOpen)
                .reportFrame("plan-open")
        }
    }

    private var canSend: Bool { DisplayNames.trimmed(feedback) != nil }

    private func send() {
        guard canSend else { return }
        onAnswer(.reject(feedback: feedback))
    }
}
