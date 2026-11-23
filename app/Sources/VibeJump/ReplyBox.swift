import AppKit
import SwiftUI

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

/// The reply scroller is an NSScrollView with the legacy style, so its track and thumb stay visible even when the system hides overlay scrollers. It reports its height in one layout pass, which a SwiftUI ScrollView sized from a measured preference cannot, and a lagging pass leaves the popover's preferred size stale.
final class ReplyScrollView: NSScrollView {
    static let maxHeight: CGFloat = 300

    private let host = NSHostingController(rootView: AnyView(EmptyView()))
    private var document: NSView { host.view }

    private func contentHeight(at width: CGFloat) -> CGFloat {
        host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        borderType = .noBorder
        scrollerStyle = .legacy
        autohidesScrollers = false
        hasVerticalScroller = false
        hasHorizontalScroller = false
        verticalScrollElasticity = .none
        documentView = document
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    var overflows: Bool { hasVerticalScroller }

    private var shown: String?

    func show(_ text: String) {
        guard text != shown else { return }
        shown = text
        host.rootView = AnyView(ReplyMarkdownView(text: text).padding(12))
        needsLayout = true
    }

    func height(forWidth width: CGFloat) -> CGFloat {
        min(contentHeight(at: width), Self.maxHeight)
    }

    override func layout() {
        let full = contentHeight(at: bounds.width)
        let overflow = full > bounds.height + 0.5
        if overflow != hasVerticalScroller { hasVerticalScroller = overflow }
        super.layout()
        let width = contentSize.width
        document.setFrameSize(NSSize(width: width, height: max(contentHeight(at: width), contentSize.height)))
    }

    override func scrollWheel(with event: NSEvent) {
        if hasVerticalScroller { super.scrollWheel(with: event) } else { nextResponder?.scrollWheel(with: event) }
    }
}

private struct ReplyScroll: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> ReplyScrollView { ReplyScrollView() }

    func updateNSView(_ view: ReplyScrollView, context: Context) { view.show(text) }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: ReplyScrollView, context: Context) -> CGSize? {
        view.show(text)
        let width = proposal.width ?? PanelView.width
        return CGSize(width: width, height: view.height(forWidth: width))
    }
}

struct ReplyBox: View {
    static let maxHeight = ReplyScrollView.maxHeight
    private static let corner: CGFloat = 8

    let prompt: String?
    let status: String
    let text: String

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
            ReplyScroll(text: text)
        }
        .background(RoundedRectangle(cornerRadius: Self.corner).fill(Self.fill))
        .clipShape(RoundedRectangle(cornerRadius: Self.corner))
        .overlay(RoundedRectangle(cornerRadius: Self.corner).strokeBorder(Color.primary.opacity(0.18), lineWidth: 1))
        .reportFrame("reply-box")
    }

    /// Opaque, so the card's selection fill can never show through.
    static let fill = Color(nsColor: .textBackgroundColor)
}
