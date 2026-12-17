import AppKit
import SwiftUI

struct PanelView: View {
    static let width: CGFloat = 560
    static let listCap: CGFloat = 540
    static let questionCap: CGFloat = 540

    @ObservedObject var store: SessionStore

    var body: some View {
        Group {
            switch store.route {
            case .list: SessionListPane(store: store)
            case .newSession: NewSessionPane(store: store)
            }
        }
        .frame(width: Self.width)
        .reportFrame("panel")
        .overlay {
            if let session = store.pendingKill {
                KillConfirmation(store: store, session: session)
            }
        }
        .modifier(PanelThemeChrome(theme: store.theme))
    }
}

private struct PanelThemeChrome: ViewModifier {
    let theme: PanelTheme

    @ViewBuilder func body(content: Content) -> some View {
        let themed = content
            .background {
                if theme.background.opacity > 0 {
                    Color(nsColor: .windowBackgroundColor).opacity(theme.background.opacity)
                }
            }
            .environment(\.panelTheme, theme)
        if theme.accent == .system {
            themed
        } else {
            themed.tint(theme.accent.color)
        }
    }
}

/// Sizes its one child to its ideal height, up to `cap`. Measuring the content back through a preference takes a second layout pass, and a popover's preferred size taken after the first pass stays stale.
private struct CappedHeight: Layout {
    let cap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let ideal = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? ideal.width, height: min(max(ideal.height, 40), cap))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

/// Switches the enclosing ScrollView to the legacy scroller. The system's overlay scroller, the default with Automatic scroll bars and a trackpad, stays hidden until the user scrolls; the legacy one shows whenever the list overflows.
private struct LegacyScroller: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            enclosingScrollView?.scrollerStyle = .legacy
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}
}

/// Scrolling to a whole card would show the bottom of a tall expanded reply rather than the selected header.
private struct CardHeader: Hashable {
    let id: SessionCard.ID
}

private struct SessionListPane: View {
    @ObservedObject var store: SessionStore
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            Divider()
            if let banner = store.banner {
                BannerView(text: banner, onDismiss: { store.banner = nil })
            }
            if case .failed(let message, let previous) = store.state, previous != nil {
                BannerView(text: "Couldn't refresh. \(message)", retry: { store.refresh() })
            }
            content
            if store.hiddenCount > 0 {
                Divider()
                ShowHiddenRow(count: store.hiddenCount) { store.showAll() }
            }
            Divider()
            FooterView(store: store)
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Filter sessions…", text: $store.query)
                .textFieldStyle(.plain)
                .textRole(.body)
                .focused($searchFocused)
            if !store.query.isEmpty {
                Button { store.query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
            Button { store.openNewSession() } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.borderless)
            .help("New session (⌘N)")
            Menu {
                Button("Refresh") { store.refresh() }.keyboardShortcut("r", modifiers: .command)
                Button("Settings…") { store.onCommand(.openSettings) }.keyboardShortcut(",", modifiers: .command)
                Divider()
                Button("Quit VibeJump") { store.onCommand(.quit) }
            } label: {
                Image(systemName: "gearshape")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Menu")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .reportFrame("search")
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { searchFocused = true }
        }
    }

    @ViewBuilder private var content: some View {
        switch store.state {
        case .idle, .loading(previous: nil):
            CenteredMessage(icon: nil, title: "Loading sessions…", detail: nil, spinner: true)
        case .failed(let message, previous: nil):
            CenteredMessage(icon: "exclamationmark.triangle", title: "Couldn't load sessions", detail: message) {
                Button("Retry") { store.refresh() }
            }
        default:
            if let snapshot = store.snapshot { snapshotContent(snapshot) }
        }
    }

    @ViewBuilder private func snapshotContent(_ snapshot: Snapshot) -> some View {
        if snapshot.hosts.isEmpty && store.groups.isEmpty {
            CenteredMessage(
                icon: "server.rack",
                title: "No Remote Machines found.",
                detail: "Deploy one in Vibe Island → Settings → SSH Remote."
            )
        } else {
            CappedHeight(cap: store.cards.contains { $0.asksQuestion || $0.asksPlan } ? PanelView.questionCap : PanelView.listCap) {
              ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if store.cards.isEmpty {
                            CenteredMessage(icon: "moon.zzz", title: "No Claude sessions running.", detail: nil) {
                                Button("Start one") { store.openNewSession() }
                            }
                        } else if store.filtered.isEmpty {
                            CenteredMessage(icon: "magnifyingglass", title: "No matches for “\(store.query)”.", detail: nil)
                        }
                        ForEach(store.sections) { section in
                            sectionHeader(section)
                            ForEach(section.cards) { card in
                                cardView(card)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                    .background(LegacyScroller())
                }
                .reportFrame("viewport")
                .onChange(of: store.selection) { _, id in
                    if let id { proxy.scrollTo(CardHeader(id: id)) }
                }
                .task(id: store.scrollRequest) {
                    guard let request = store.scrollRequest else { return }
                    await Task.yield()
                    proxy.scrollTo(CardHeader(id: request.id), anchor: .top)
                }
              }
            }
        }
    }

    @ViewBuilder private func sectionHeader(_ section: PanelSection) -> some View {
        if let host = section.host {
            HostHeader(
                group: host,
                now: store.now,
                showingAccounts: $store.showingAccounts,
                checkAgain: { store.onCommand(.refreshUsage) },
                pinAccount: { store.pinAccount($0, $1) },
                rename: store.renaming == .host(host.key) ? RenameField(store: store) : nil,
                hasCustomName: store.names.host(host.key) != nil,
                onRename: { store.beginRename(.host(host.key)) },
                onClearName: { store.clearName(.host(host.key)) }
            )
        } else {
            ProjectHeader(label: section.label)
        }
    }

    private func cardView(_ card: SessionCard) -> some View {
        Group {
            if store.isCompact(card) {
                CompactCardRow(
                    card: card,
                    grouping: store.grouping,
                    rename: renameField(for: card),
                    isPending: isPending(card),
                    onSelect: { store.selection = card.id },
                    onToggleExpand: { store.toggleExpanded(card.id) },
                    onOpen: { store.open(card) }
                )
            } else {
                SessionCardView(
                    card: card,
                    grouping: store.grouping,
                    rename: renameField(for: card),
                    isSelected: store.selection == card.id,
                    isPending: isPending(card),
                    isExpanded: store.expanded.contains(card.id),
                    onSelect: { store.selection = card.id },
                    onToggleExpand: { store.toggleExpanded(card.id) },
                    onOpen: { store.open(card) },
                    onArchive: { card.sessionKey.map { store.archive($0) } },
                    onAnswer: { decision in card.sessionKey.map { store.answer($0, decision) } },
                    onChoose: { choices in card.sessionKey.map { store.answer($0, choices: choices) } },
                    onPlan: { answer in card.sessionKey.map { store.answer($0, plan: answer) } },
                    onTyping: { store.answerFieldFocused = $0 }
                )
            }
        }
        .contextMenu { cardMenu(for: card) }
    }

    @ViewBuilder private func cardMenu(for card: SessionCard) -> some View {
        Button("Rename…") { store.beginRename(.session(card.nameKey)) }
        Button("Rename host…") { store.beginRename(.host(card.host)) }
        if card.customTitle != nil || store.names.host(card.host) != nil {
            Divider()
            if card.customTitle != nil {
                Button("Use the session's default name") { store.clearName(.session(card.nameKey)) }
            }
            if store.names.host(card.host) != nil {
                Button("Use the host's default name") { store.clearName(.host(card.host)) }
            }
        }
        if let action = card.targetAction {
            Divider()
            Button(action) { store.open(card) }
        }
        if case .pane(let session) = card.target {
            Divider()
            Button("End session…", role: .destructive) { store.requestKill(session) }
        }
    }

    private func isPending(_ card: SessionCard) -> Bool {
        store.pendingAction == .attach(card.id) || store.pendingAction == .kill(card.id)
    }

    private func renameField(for card: SessionCard) -> RenameField? {
        store.renaming == .session(card.nameKey) ? RenameField(store: store) : nil
    }
}

private struct ShowHiddenRow: View {
    let count: Int
    let action: () -> Void

    @Environment(\.panelTheme) private var theme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "eye")
                Text("Show all hidden sessions (\(count))")
            }
            .themeFont(.callout, weight: .medium)
            .foregroundStyle(theme.accent.color)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .reportFrame("show-hidden")
    }
}

private struct HostHeader: View {
    let group: HostGroup
    let now: Date
    @Binding var showingAccounts: Bool
    let checkAgain: () -> Void
    let pinAccount: (String, Bool) -> Void
    let rename: RenameField?
    let hasCustomName: Bool
    let onRename: () -> Void
    let onClearName: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if let field = rename {
                field.frame(maxWidth: 220)
            } else {
                Text(group.label)
                    .textRole(HostAddress.isLiteral(group.label) ? .sectionMono : .section)
                    .foregroundStyle(Ink.secondary)
            }
            if !group.reachable {
                Label("unreachable", systemImage: "wifi.slash")
                    .textRole(.secondary)
                    .foregroundStyle(Ink.tertiary)
            } else if group.cards.isEmpty && group.key != SessionKey.local {
                Text("no sessions").textRole(.secondary).foregroundStyle(Ink.tertiary)
            }
            if let tunnel = group.tunnel { TunnelBadge(phase: tunnel) }
            Spacer(minLength: 8)
            if let board = group.accounts {
                RouterUsageMeterView(board: board)
                Button { showingAccounts.toggle() } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 13))
                        .frame(width: 20, height: 20)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Show OmniRoute accounts")
                .accessibilityLabel("Show OmniRoute accounts")
                .reportFrame("usage-info")
                .popover(isPresented: $showingAccounts, arrowEdge: .bottom) {
                    UsagePopover(board: board, now: now, onPin: pinAccount, checkAgain: checkAgain)
                }
            } else if let usage = group.usage {
                UsageMeterView(usage: usage)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 2)
        .contextMenu {
            Button("Rename host…", action: onRename)
            if hasCustomName {
                Button("Use the host's default name", action: onClearName)
            }
        }
    }
}

private struct ProjectHeader: View {
    let label: String

    var body: some View {
        HStack {
            Text(label)
                .textRole(.section)
                .foregroundStyle(Ink.secondary)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 2)
    }
}

private struct RenameField: View {
    @ObservedObject var store: SessionStore
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Name", text: $store.renameDraft)
            .textFieldStyle(.roundedBorder)
            .controlSize(.small)
            .focused($focused)
            .onSubmit { store.commitRename() }
            .onExitCommand { store.cancelRename() }
            .onAppear { DispatchQueue.main.async { focused = true } }
            .reportFrame("rename")
    }
}

private struct UsageMeterView: View {
    let usage: HostUsage

    var body: some View {
        let now = Date()
        if let text = UsageMeter.text(usage, now: now), let level = UsageMeter.level(usage, now: now) {
            Text(text)
                .themeFont(.caption, monospacedDigit: true)
                .foregroundStyle(level == .critical ? Color.red : level == .high ? Color.orange : Color.secondary)
                .help(UsageMeter.tooltip(usage, now: now))
                .reportFrame("usage")
        }
    }
}

/// This Machine's meter: the account closest to a limit, in OmniRoute's words. Only a window near its limit is colored.
private struct RouterUsageMeterView: View {
    let board: UsageBoard

    var body: some View {
        if let headline = board.headline {
            headline.windows.reduce(Text(headline.name)) { text, shown in
                text + Text(" · \(shown.title) ") + value(shown)
            }
            .themeFont(.caption, monospacedDigit: true)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .reportFrame("usage")
        }
    }

    private func value(_ shown: ShownWindow) -> Text {
        switch shown.level {
        case .critical?: Text(shown.value).fontWeight(.semibold).foregroundStyle(.red)
        case .high?: Text(shown.value).fontWeight(.semibold).foregroundStyle(.orange)
        default: Text(shown.value)
        }
    }
}

private struct TunnelBadge: View {
    let phase: TunnelPhase

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private var look: (state: IndicatorState, label: String, help: String) {
        switch phase {
        case .up(let port, _): (.done, "tunnel", "Hook tunnel up, Remote Machine port \(port)")
        case .connecting: (.waiting, "connecting", "Hook tunnel connecting")
        case .down(let reason, let retryAt, _):
            (.error, "tunnel down", "\(reason)\nRetrying at \(Self.clock.string(from: retryAt))")
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(Color(nsColor: look.state.color)).frame(width: 6, height: 6)
            Text(look.label).textRole(.secondary).foregroundStyle(Ink.secondary)
        }
        .help(look.help)
    }
}

private extension CardStatus {
    /// Only a status that wants the user is written in its color.
    var asksAttention: Bool {
        switch self {
        case .permission, .question, .error, .waiting: true
        default: false
        }
    }
}

extension SessionCard {
    var modelBadge: String? {
        let text = [model, effortLabel].compactMap { $0 }.joined(separator: " · ")
        return text.isEmpty ? nil : text
    }

    var targetBadge: String? {
        switch target {
        case .iterm: "iTerm2"
        case .pane: "tmux"
        case .background: "Background"
        case .none: nil
        }
    }

    var targetAction: String? {
        switch target {
        case .pane: "Attach"
        case .iterm: "Show in iTerm2"
        case .background: "Open in iTerm2"
        case .none: nil
        }
    }

    var canExpand: Bool { fullReply != nil && heldPrompt == nil }

    var promptLine: String? {
        let flat = lastPrompt?.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return flat?.isEmpty == false ? flat : nil
    }
}

enum ExpandIcon {
    static func symbol(expanded: Bool) -> String { expanded ? "rectangle.compress.vertical" : "rectangle.ratio.16.to.9" }
    static func help(expanded: Bool) -> String { expanded ? "Hide reply" : "Show reply" }
}

private struct ExpandButton: View {
    let isExpanded: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: ExpandIcon.symbol(expanded: isExpanded))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(ExpandIcon.help(expanded: isExpanded))
    }
}

private struct AgeText: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            Text(shortAge(since: since, now: context.date))
                .textRole(.meta)
                .foregroundStyle(Ink.secondary)
                .frame(minWidth: 22, alignment: .trailing)
        }
    }
}

private struct PendingSpinner: View {
    var body: some View {
        ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 14, height: 14)
    }
}

/// A dormant session on one line, with the same insets as a full card's header so the titles line up.
private struct CompactCardRow: View {
    let card: SessionCard
    let grouping: Grouping
    let rename: RenameField?
    let isPending: Bool
    let onSelect: () -> Void
    let onToggleExpand: () -> Void
    let onOpen: () -> Void

    @Environment(\.panelTheme) private var theme

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Color(nsColor: card.status.tint))
                .frame(width: 6, height: 6)
                .opacity(card.status.restingOpacity)
                .frame(width: StatusIndicator.defaultWidth)
                .accessibilityLabel(card.status.label.isEmpty ? "no status" : card.status.label)
            if let field = rename {
                field.frame(maxWidth: 260)
            } else {
                CardTitle(card: card, grouping: grouping)
                    .reportFrame("compact-title:\(card.id)")
            }
            Spacer(minLength: 4)
            Group {
                if let text = card.targetBadge { Pill(text: text) }
                if isPending { PendingSpinner() }
                if card.canExpand {
                    ExpandButton(isExpanded: false, action: onToggleExpand).reportFrame("compact-expand:\(card.id)")
                }
            }
            .layoutPriority(1)
            AgeText(since: card.since)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .simultaneousGesture(TapGesture(count: 2).onEnded(onOpen))
        .padding(.horizontal, 10)
        .padding(.vertical, 5 * theme.density.spacing)
        .id(CardHeader(id: card.id))
        .reportFrame("compact:\(card.id)")
        .padding(.horizontal, 4)
        .help("\(card.cwd)\n\(card.session?.title ?? "")")
    }
}

/// In project grouping an address prefix drops to SF Mono 11, so the session name leads.
private struct CardTitle: View {
    let card: SessionCard
    let grouping: Grouping

    @Environment(\.panelTheme) private var theme

    var body: some View {
        let parts = card.titleParts(grouping)
        let scale = theme.textSize.scale
        let title = if let prefix = parts.prefix, grouping == .project, HostAddress.isLiteral(prefix) {
            Text(prefix + " · ").font(TypeRole.code.font(scale: scale)).foregroundStyle(Ink.secondary)
                + Text(parts.name).font(TypeRole.title.font(scale: scale))
        } else {
            Text(card.title(grouping)).font(TypeRole.title.font(scale: scale))
        }
        title
            .lineLimit(1)
            .truncationMode(.tail)
    }
}

/// A neutral fill and a 3 pt accent rail. Nothing inside the card changes color.
private struct SelectionFill: View {
    let accent: Color

    var body: some View {
        RoundedRectangle(cornerRadius: Radius.card)
            .fill(Ink.selection)
            .overlay(alignment: .leading) { Rectangle().fill(accent).frame(width: 3) }
            .clipShape(RoundedRectangle(cornerRadius: Radius.card))
    }
}

private struct SessionCardView: View {
    let card: SessionCard
    let grouping: Grouping
    let rename: RenameField?
    let isSelected: Bool
    let isPending: Bool
    let isExpanded: Bool
    let onSelect: () -> Void
    let onToggleExpand: () -> Void
    let onOpen: () -> Void
    let onArchive: () -> Void
    let onAnswer: (PermissionAnswer) -> Void
    let onChoose: ([QuestionChoice]) -> Void
    let onPlan: (PlanAnswer) -> Void
    let onTyping: (Bool) -> Void

    @Environment(\.panelTheme) private var theme

    private var inset: CGFloat { StatusIndicator.defaultWidth + 8 }

    /// A working session always shows its tasks and subagents. A finished one shows them with its reply, when the card is expanded.
    private var showsWork: Bool {
        guard !card.work.tasks.isEmpty || !card.work.subagents.isEmpty else { return false }
        return card.status.pulses || isExpanded
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Jump gestures and the selection fill cover this block only, so the reply box below never takes either.
            VStack(alignment: .leading, spacing: 3) {
                header
                if let prompt = card.promptLine {
                    PromptLine(prompt: prompt).padding(.leading, inset)
                }
                preview
                    .textRole(.secondary)
                    .lineLimit(1)
                    .padding(.leading, inset)
                heldPrompt
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onSelect)
            .simultaneousGesture(TapGesture(count: 2).onEnded(onOpen), including: card.asksQuestion || card.asksPlan ? .subviews : .all)
            .padding(.horizontal, 10)
            .padding(.vertical, 6 * theme.density.spacing)
            .background { if isSelected { SelectionFill(accent: theme.accent.color) } }
            .id(CardHeader(id: card.id))
            if showsWork {
                WorkSections(work: card.work, cardId: card.id)
                    .padding(.horizontal, 10)
                    .padding(.top, 2)
                    .padding(.bottom, 6)
            }
            if isExpanded, card.canExpand, let full = card.fullReply {
                ReplyBox(prompt: card.promptLine, status: card.status.label.prefix(1).uppercased() + card.status.label.dropFirst(), text: full)
                    .padding(.horizontal, 10)
                    .padding(.top, 2)
                    .padding(.bottom, 6)
            }
        }
        .padding(.horizontal, 4)
        .help("\(card.cwd)\n\(card.session?.title ?? "")")
    }

    private var header: some View {
        HStack(spacing: 8) {
            StatusIndicator(status: card.status, since: card.since, seed: card.id.utf8.reduce(0) { $0 + Int($1) })
            if let field = rename {
                field.frame(maxWidth: 260)
            } else {
                CardTitle(card: card, grouping: grouping)
                    .reportFrame("title:\(card.id)")
            }
            Spacer(minLength: 4)
            Group {
                if let text = card.modelBadge { Pill(text: text).reportFrame("badge-model:\(card.id)") }
                if let text = card.targetBadge { Pill(text: text).reportFrame("badge-target:\(card.id)") }
                if card.session?.attached == true { Pill(text: "attached") }
                if isPending { PendingSpinner() }
                if card.canExpand {
                    ExpandButton(isExpanded: isExpanded, action: onToggleExpand).reportFrame("expand:\(card.id)")
                }
                if card.sessionKey != nil, card.heldPrompt == nil {
                    Button(action: onArchive) { Image(systemName: "archivebox") }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Archive until this session is active again")
                        .reportFrame("archive:\(card.id)")
                }
            }
            .layoutPriority(1)
            AgeText(since: card.since)
        }
    }

    @ViewBuilder private var preview: some View {
        if card.heldPrompt == nil, let reply = card.reply {
            Text(reply)
                .foregroundStyle(Ink.secondary)
                .help(reply)
                .reportFrame("reply")
        } else if card.heldPrompt == nil, card.status.pulses, let activity = card.work.activity {
            Text(activity)
                .foregroundStyle(Ink.secondary)
                .help(activity)
                .reportFrame("activity:\(card.id)")
        } else {
            detail
        }
    }

    @ViewBuilder private var heldPrompt: some View {
        switch card.heldPrompt {
        case .question(let ask)?:
            QuestionPrompt(ask: ask, sending: card.ask?.sending != nil, onTyping: onTyping, onSubmit: onChoose)
                .id(card.heldAskId)
                .padding(.leading, inset)
                .padding(.top, 2)
        case .plan(let prompt)?:
            PlanPromptView(prompt: prompt, route: card.ask?.route ?? .hook, onAnswer: onPlan, onOpen: onOpen, onTyping: onTyping)
                .id(card.heldAskId)
                .padding(.leading, inset)
                .padding(.top, 2)
        case .permission(let prompt)?:
            PermissionPromptView(prompt: prompt, route: card.ask?.route ?? .hook, sending: card.ask?.sending?.answer, onAnswer: onAnswer)
                .padding(.leading, inset)
                .padding(.top, 4)
        case nil:
            EmptyView()
        }
    }

    private var detail: some View {
        HStack(spacing: 4) {
            if !card.status.label.isEmpty {
                Text(card.status.label)
                    .fontWeight(card.status.asksAttention ? .medium : .regular)
                    .foregroundStyle(card.status.asksAttention ? Color(nsColor: card.status.indicator.textColor) : Ink.secondary)
                    .fixedSize()
            }
            if !card.status.label.isEmpty && !card.shortCwd.isEmpty {
                Text("·").foregroundStyle(Ink.secondary)
            }
            if !card.shortCwd.isEmpty {
                Text(card.shortCwd)
                    .textRole(.code)
                    .foregroundStyle(Ink.secondary)
                    .truncationMode(.head)
            }
            if card.status.label.isEmpty && card.shortCwd.isEmpty { Text(" ") }
        }
    }
}

private struct FooterView: View {
    @ObservedObject var store: SessionStore

    var body: some View {
        HStack(spacing: 8) {
            Self.keys
                .foregroundStyle(Ink.secondary)
                .lineLimit(1)
            if store.archivedCount > 0 {
                Button("\(store.archivedCount) archived · Show") { store.unarchiveAll() }
                    .buttonStyle(.link)
                    .reportFrame("archived")
            }
            Spacer(minLength: 4)
            if case .loading = store.state {
                ProgressView().controlSize(.small).scaleEffect(0.6).frame(width: 12, height: 12)
            }
            if let snapshot = store.snapshot {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(updatedText(snapshot.generatedAt, now: context.date))
                        .foregroundStyle(Ink.secondary)
                }
            }
        }
        .textRole(.meta)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private static let keys = [("↵", "attach"), ("⌘N", "new"), ("⌘⌫", "end"), ("⌘R", "refresh")]
        .enumerated()
        .reduce(Text("")) { text, entry in
            let (index, (key, word)) = entry
            return text + Text(index == 0 ? "" : "   ") + Text(key).fontWeight(.semibold).foregroundStyle(Ink.label) + Text(" \(word)")
        }

    private func updatedText(_ date: Date, now: Date) -> String {
        let s = max(0, Int(now.timeIntervalSince(date)))
        return s < 2 ? "Updated just now" : "Updated \(s < 60 ? "\(s)s" : shortAge(since: date, now: now)) ago"
    }
}

struct BannerView: View {
    let text: String
    var retry: (() -> Void)?
    var onDismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text).themeFont(.caption).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let retry {
                Button("Retry", action: retry).buttonStyle(.link).themeFont(.caption)
            }
            if let onDismiss {
                Button(action: onDismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.plain).themeFont(.caption)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.12))
    }
}

private struct CenteredMessage<Actions: View>: View {
    let icon: String?
    let title: String
    let detail: String?
    var spinner = false
    @ViewBuilder var actions: () -> Actions

    init(icon: String?, title: String, detail: String?, spinner: Bool = false,
         @ViewBuilder actions: @escaping () -> Actions) {
        self.icon = icon
        self.title = title
        self.detail = detail
        self.spinner = spinner
        self.actions = actions
    }

    var body: some View {
        VStack(spacing: 8) {
            if spinner { ProgressView().controlSize(.small) }
            if let icon { Image(systemName: icon).themeFont(.title2).foregroundStyle(.tertiary) }
            Text(title).themeFont(.callout, weight: .medium)
            if let detail {
                Text(detail).themeFont(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            actions()
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .padding(.horizontal, 20)
    }
}

extension CenteredMessage where Actions == EmptyView {
    init(icon: String?, title: String, detail: String?, spinner: Bool = false) {
        self.init(icon: icon, title: title, detail: detail, spinner: spinner) { EmptyView() }
    }
}

private struct KillConfirmation: View {
    @ObservedObject var store: SessionStore
    let session: Session

    private var name: String {
        store.cards.first { $0.id == session.id }?.customTitle ?? session.name
    }

    private var hostLabel: String { store.names.host(session.host) ?? session.hostLabel }

    var body: some View {
        ZStack {
            Color.black.opacity(0.25)
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").themeFont(.title).foregroundStyle(.orange)
                Text("End '\(name)' on \(hostLabel)?")
                    .themeFont(.headline)
                    .multilineTextAlignment(.center)
                Text("This kills its tmux pane and Claude process.")
                    .themeFont(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                HStack {
                    Button("Cancel") { store.cancelKill() }
                    Button("End Session") { store.confirmKill() }
                        .tint(.red)
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(20)
            .frame(width: 330)
            .background(RoundedRectangle(cornerRadius: 12).fill(.regularMaterial))
            .shadow(radius: 12)
        }
    }
}
