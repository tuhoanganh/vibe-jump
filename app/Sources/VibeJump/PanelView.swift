import SwiftUI

struct PanelView: View {
    @ObservedObject var store: SessionStore

    var body: some View {
        Group {
            switch store.route {
            case .list: SessionListPane(store: store)
            case .newSession: NewSessionPane(store: store)
            }
        }
        .frame(width: 420)
        .overlay {
            if let session = store.pendingKill {
                KillConfirmation(store: store, session: session)
            }
        }
    }
}

private struct ContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct SessionListPane: View {
    @ObservedObject var store: SessionStore
    @FocusState private var searchFocused: Bool
    @State private var contentHeight: CGFloat = 120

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
            Divider()
            FooterView(store: store)
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Filter sessions…", text: $store.query)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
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
        if snapshot.hosts.isEmpty && snapshot.sessions.isEmpty {
            CenteredMessage(
                icon: "server.rack",
                title: "No VMs found.",
                detail: "Deploy one in Vibe Island → Settings → SSH Remote."
            )
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if snapshot.sessions.isEmpty {
                            CenteredMessage(icon: "moon.zzz", title: "No Claude sessions running.", detail: nil) {
                                Button("Start one") { store.openNewSession() }
                            }
                        } else if store.filtered.isEmpty {
                            CenteredMessage(icon: "magnifyingglass", title: "No matches for “\(store.query)”.", detail: nil)
                        }
                        ForEach(store.groups) { group in
                            HostHeader(group: group)
                            ForEach(group.sessions) { session in
                                SessionRowView(
                                    session: session,
                                    isSelected: store.selection == session.id,
                                    isPending: isPending(session)
                                )
                                .id(session.id)
                                .contentShape(Rectangle())
                                .onTapGesture(count: 2) { store.attach(session) }
                                .onTapGesture { store.selection = session.id }
                                .contextMenu {
                                    Button("Attach") { store.attach(session) }
                                    Divider()
                                    Button("End session…", role: .destructive) { store.requestKill(session) }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                    .background(GeometryReader { geo in
                        Color.clear.preference(key: ContentHeightKey.self, value: geo.size.height)
                    })
                }
                .frame(height: min(max(contentHeight, 40), 360))
                .onPreferenceChange(ContentHeightKey.self) { contentHeight = $0 }
                .onChange(of: store.selection) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
        }
    }

    private func isPending(_ session: Session) -> Bool {
        store.pendingAction == .attach(session.id) || store.pendingAction == .kill(session.id)
    }
}

private struct HostHeader: View {
    let group: HostGroup

    var body: some View {
        HStack(spacing: 6) {
            Text(group.label)
                .font(.system(.caption, design: .monospaced).weight(.semibold))
                .foregroundStyle(.secondary)
            if !group.reachable {
                Label("unreachable", systemImage: "wifi.slash")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else if group.sessions.isEmpty {
                Text("no sessions").font(.caption2).foregroundStyle(.tertiary)
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 2)
    }
}

private struct SessionRowView: View {
    let session: Session
    let isSelected: Bool
    let isPending: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                StatusDot(status: session.status)
                Text(session.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if session.attached {
                    Text("attached")
                        .font(.caption2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(.quaternary))
                        .foregroundStyle(.secondary)
                }
                if isPending {
                    ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 14, height: 14)
                }
                Text(shortAge(since: session.activity))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 30, alignment: .trailing)
            }
            if isSelected {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .padding(.leading, 18)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.18) : .clear)
        )
        .padding(.horizontal, 4)
        .help("\(session.cwd)\n\(session.title)")
    }

    private var detail: String {
        [session.cwd, session.title].filter { !$0.isEmpty }.joined(separator: "  ·  ")
    }
}

private struct StatusDot: View {
    let status: SessionStatus
    @State private var pulse = false

    var body: some View {
        ZStack {
            switch status {
            case .working:
                Circle().fill(Color.green).frame(width: 8, height: 8)
                Circle().stroke(Color.green, lineWidth: 1.5)
                    .frame(width: 8, height: 8)
                    .scaleEffect(pulse ? 2.1 : 1)
                    .opacity(pulse ? 0 : 0.8)
            case .idle:
                Circle().fill(Color.gray.opacity(0.7)).frame(width: 8, height: 8)
            case .unknown:
                Circle().stroke(Color.gray, lineWidth: 1.2).frame(width: 7, height: 7)
            }
        }
        .frame(width: 12, height: 12)
        .onAppear {
            guard status == .working else { return }
            withAnimation(.easeOut(duration: 1.3).repeatForever(autoreverses: false)) { pulse = true }
        }
        .accessibilityLabel(status.rawValue)
    }
}

private struct FooterView: View {
    @ObservedObject var store: SessionStore

    var body: some View {
        HStack(spacing: 8) {
            Text("↵ attach   ⌘N new   ⌘⌫ end   ⌘R refresh")
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            Spacer(minLength: 4)
            if case .loading = store.state {
                ProgressView().controlSize(.small).scaleEffect(0.6).frame(width: 12, height: 12)
            }
            if let snapshot = store.snapshot {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(updatedText(snapshot.generatedAt, now: context.date))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
        .font(.caption2)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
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
            Text(text).font(.caption).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let retry {
                Button("Retry", action: retry).buttonStyle(.link).font(.caption)
            }
            if let onDismiss {
                Button(action: onDismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.plain).font(.caption)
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
            if let icon { Image(systemName: icon).font(.title2).foregroundStyle(.tertiary) }
            Text(title).font(.callout.weight(.medium))
            if let detail {
                Text(detail).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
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

    var body: some View {
        ZStack {
            Color.black.opacity(0.25)
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").font(.title).foregroundStyle(.orange)
                Text("End '\(session.name)' on \(session.hostLabel)?")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text("This kills its tmux pane and Claude process.")
                    .font(.callout)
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
