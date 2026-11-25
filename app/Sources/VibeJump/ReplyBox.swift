import SwiftUI

struct PromptLine: View {
    let prompt: String

    var body: some View {
        HStack(spacing: 4) {
            Text("You:").foregroundStyle(.secondary).fixedSize()
            Text(prompt).lineLimit(1).truncationMode(.tail)
        }
        .themeFont(.callout)
    }
}

struct ReplyBox: View {
    private static let corner: CGFloat = 8

    let prompt: String?
    let status: String
    let text: String

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if let prompt { PromptLine(prompt: prompt) }
                Spacer(minLength: 8)
                Text(status).themeFont(.callout).foregroundStyle(.secondary).fixedSize()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.05))
            Divider()
            ReplyMarkdownView(text: text).padding(12)
        }
        .background(RoundedRectangle(cornerRadius: Self.corner).fill(Self.fill))
        .clipShape(RoundedRectangle(cornerRadius: Self.corner))
        .overlay(RoundedRectangle(cornerRadius: Self.corner).strokeBorder(Color.primary.opacity(0.18), lineWidth: 1))
        .reportFrame("reply-box")
    }

    /// Opaque, so the card's selection fill can never show through.
    static let fill = Color(nsColor: .textBackgroundColor)
}
