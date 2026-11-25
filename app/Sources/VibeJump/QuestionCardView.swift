import AppKit
import SwiftUI

private struct DraftSeedKey: EnvironmentKey {
    static let defaultValue: QuestionDraft? = nil
}

extension EnvironmentValues {
    var questionDraftSeed: QuestionDraft? {
        get { self[DraftSeedKey.self] }
        set { self[DraftSeedKey.self] = newValue }
    }
}

final class FrameLog {
    var frames: [String: CGRect] = [:]
}

private struct FrameLogKey: EnvironmentKey {
    static let defaultValue: FrameLog? = nil
}

extension EnvironmentValues {
    var frameLog: FrameLog? {
        get { self[FrameLogKey.self] }
        set { self[FrameLogKey.self] = newValue }
    }
}

private struct ReportFrame: ViewModifier {
    let name: String
    @Environment(\.frameLog) private var log

    func body(content: Content) -> some View {
        content.background {
            if let log {
                GeometryReader { geometry in
                    Color.clear
                        .onAppear { log.frames[name] = geometry.frame(in: .global) }
                        .onChange(of: geometry.frame(in: .global)) { _, frame in log.frames[name] = frame }
                        .onDisappear { log.frames[name] = nil }
                }
                .id(name)
            }
        }
    }
}

extension View {
    func reportFrame(_ name: String) -> some View { modifier(ReportFrame(name: name)) }
}

private final class WindowBox {
    weak var window: NSWindow?
}

private struct WindowReader: NSViewRepresentable {
    let box: WindowBox

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in box.window = view?.window }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { [weak view] in box.window = view?.window }
    }
}

private struct OptionRow: View {
    let number: Int
    let option: AskedQuestion.Option
    let multi: Bool
    let picked: Bool
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.panelTheme) private var theme

    private var detail: String? {
        guard let text = option.description?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text != option.label else { return nil }
        return text
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text("\(number)")
                    .themeFont(.caption, weight: .semibold, monospacedDigit: true)
                    .foregroundStyle(picked ? Color.white : Color.secondary)
                    .frame(width: 22, height: 22)
                    .background(RoundedRectangle(cornerRadius: 6).fill(picked ? theme.accent.color : Color.primary.opacity(0.08)))
                VStack(alignment: .leading, spacing: 1) {
                    Text(option.label)
                        .themeFont(.body, weight: picked ? .semibold : .regular)
                        .lineLimit(2)
                    if let detail {
                        Text(detail)
                            .themeFont(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if multi {
                    Image(systemName: picked ? "checkmark.square.fill" : "square")
                        .foregroundStyle(picked ? theme.accent.color : Color.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(picked ? theme.accent.color.opacity(0.16) : Color.primary.opacity(hovering ? 0.10 : 0.04)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(picked ? theme.accent.color : Color.primary.opacity(hovering ? 0.25 : 0.10), lineWidth: picked ? 1.5 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.primary)
        .onHover { hovering = $0 }
    }
}

struct QuestionPrompt: View {
    let ask: QuestionAsk
    let onTyping: (Bool) -> Void
    let onSubmit: ([QuestionChoice]) -> Void

    @State private var draft: QuestionDraft
    @State private var box = WindowBox()
    @FocusState private var focused: Bool
    @Environment(\.questionDraftSeed) private var seed

    init(ask: QuestionAsk, onTyping: @escaping (Bool) -> Void, onSubmit: @escaping ([QuestionChoice]) -> Void) {
        self.ask = ask
        self.onTyping = onTyping
        self.onSubmit = onSubmit
        _draft = State(initialValue: QuestionDraft(ask: ask))
    }

    private var instant: Bool { ask.questions.count == 1 && !ask.questions[0].multiSelect }

    var body: some View {
        let question = ask.questions[draft.page]
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if let header = question.header, !header.isEmpty {
                    Text(header)
                        .themeFont(.caption2, weight: .medium)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(.quaternary))
                        .foregroundStyle(.secondary)
                }
                if draft.count > 1 {
                    Text("\(draft.page + 1) of \(draft.count)")
                        .themeFont(.caption2, monospacedDigit: true)
                        .foregroundStyle(.secondary)
                }
            }
            Text(question.question)
                .themeFont(.callout, weight: .semibold)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 4) {
                ForEach(question.options.indices, id: \.self) { option(question, $0) }
            }
            field
            if !instant { buttons }
        }
        .controlSize(.small)
        .background(WindowReader(box: box))
        .onAppear {
            if let seed, seed.count == ask.questions.count { draft = seed }
        }
        .onChange(of: focused) { _, field in onTyping(field) }
        .onDisappear { onTyping(false) }
    }

    private func option(_ question: AskedQuestion, _ index: Int) -> some View {
        let option = question.options[index]
        return OptionRow(number: index + 1, option: option, multi: question.multiSelect, picked: draft.isPicked(option.label)) {
            if instant { onSubmit([.options([option.label])]); return }
            focused = false
            draft.pick(option.label)
        }
        .reportFrame("q\(draft.page).\(option.label)")
    }

    private var field: some View {
        TextField("Or type your own answer", text: Binding(get: { draft.text[draft.page] }, set: { draft.setText($0) }))
            .textFieldStyle(.roundedBorder)
            .controlSize(.regular)
            .focused($focused)
            .onSubmit {
                if draft.confirm() { submit() } else { focused = false }
            }
            .simultaneousGesture(TapGesture().onEnded {
                NSApp.activate()
                box.window?.makeKey()
                DispatchQueue.main.async { focused = true }
            })
            .reportFrame("field")
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            Spacer()
            if draft.count > 1 {
                Button("Back") { focused = false; draft.back() }
                    .disabled(draft.isFirst)
                    .reportFrame("back")
            }
            if draft.isLast {
                Button("Submit", action: submit)
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.isComplete)
                    .reportFrame("submit")
            } else {
                Button("Next") { focused = false; draft.next() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.canNext)
                    .reportFrame("next")
            }
        }
        .controlSize(.regular)
    }

    private func submit() {
        let choices = draft.choices()
        if ask.reply(choices: choices) != nil { onSubmit(choices) }
    }
}
