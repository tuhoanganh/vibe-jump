import SwiftUI

struct PromptLine: View {
    let prompt: String

    var body: some View {
        HStack(spacing: 5) {
            Text("You").fontWeight(.medium).foregroundStyle(Ink.label).fixedSize()
            Text(prompt).foregroundStyle(Ink.secondary).lineLimit(1).truncationMode(.tail)
        }
        .textRole(.secondary)
    }
}

struct ReplyBox: View {
    let prompt: String?
    let status: String
    let text: String

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if let prompt { PromptLine(prompt: prompt) }
                Spacer(minLength: 8)
                Text(status).fontWeight(.medium).foregroundStyle(Ink.secondary).textRole(.secondary).fixedSize()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, Space.two)
            Divider()
            ReplyMarkdownView(text: text)
                .padding(.horizontal, Space.three)
                .padding(.top, Space.two)
                .padding(.bottom, 10)
        }
        .background(RoundedRectangle(cornerRadius: Radius.card).fill(Ink.raised))
        .clipShape(RoundedRectangle(cornerRadius: Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Radius.card).strokeBorder(Ink.separator, lineWidth: 1))
        .reportFrame("reply-box")
    }
}
