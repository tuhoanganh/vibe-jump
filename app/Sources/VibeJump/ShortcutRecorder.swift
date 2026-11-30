import SwiftUI

/// A shortcut field in the style of System Settings: the combo or "Not set", a click to record, and a clear button.
struct ShortcutRecorder: View {
    let title: String
    let combo: KeyCombo?
    let recording: Bool
    let toggle: () -> Void
    let clear: () -> Void

    private var text: String { recording ? "Type shortcut…" : combo?.label ?? "Not set" }

    var body: some View {
        HStack(spacing: Space.one) {
            Text(text)
                .textRole(.body)
                .foregroundStyle(recording || combo == nil ? Ink.secondary : Ink.label)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
            // Hidden rather than removed, so the text sits in the same place in every row.
            Button(action: clear) {
                Image(systemName: "xmark.circle.fill").foregroundStyle(Ink.tertiary)
            }
            .buttonStyle(.plain)
            .help("Clear the shortcut")
            .accessibilityLabel("Clear \(title)")
            .opacity(combo != nil && !recording ? 1 : 0)
            .disabled(combo == nil || recording)
        }
        .padding(.horizontal, Space.two)
        .frame(width: 140, height: 22)
        .background(RoundedRectangle(cornerRadius: Radius.control).fill(Ink.field))
        .overlay(RoundedRectangle(cornerRadius: Radius.control)
            .strokeBorder(recording ? Color.accentColor : Ink.separator, lineWidth: recording ? 2 : 1))
        .contentShape(RoundedRectangle(cornerRadius: Radius.control))
        .onTapGesture(perform: toggle)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .accessibilityValue(text)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, toggle)
    }
}
