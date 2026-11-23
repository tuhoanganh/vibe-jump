import SwiftUI

private struct BoxHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct PromptLine: View {
    let prompt: String

    var body: some View {
        HStack(spacing: 4) {
            Text("You:").foregroundStyle(.secondary).fixedSize()
            Text(prompt).lineLimit(1).truncationMode(.tail)
        }
        .font(.callout)
    }
}

struct ReplyBox: View {
    static let maxHeight: CGFloat = 300
    private static let corner: CGFloat = 8

    let prompt: String?
    let status: String
    let text: String
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if let prompt { PromptLine(prompt: prompt) }
                Spacer(minLength: 8)
                Text(status).font(.callout).foregroundStyle(.secondary).fixedSize()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.05))
            Divider()
            ScrollView(.vertical) {
                ReplyMarkdownView(text: text)
                    .padding(12)
                    .background(GeometryReader { geo in
                        Color.clear.preference(key: BoxHeightKey.self, value: geo.size.height)
                    })
            }
            .scrollIndicators(.visible)
            .frame(height: contentHeight > 0 ? min(contentHeight, Self.maxHeight) : 40)
            .onPreferenceChange(BoxHeightKey.self) { contentHeight = $0 }
        }
        .background(RoundedRectangle(cornerRadius: Self.corner).fill(Color.primary.opacity(0.06)))
        .clipShape(RoundedRectangle(cornerRadius: Self.corner))
        .overlay(RoundedRectangle(cornerRadius: Self.corner).strokeBorder(Color.primary.opacity(0.18), lineWidth: 1))
        .reportFrame("reply-box")
    }
}
