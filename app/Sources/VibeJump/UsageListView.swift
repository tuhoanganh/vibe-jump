import SwiftUI

/// The OmniRoute account list: name on the left, a bar per window on the right. The panel popover and Settings both show it.
struct UsageListView: View {
    let board: UsageBoard
    let now: Date
    let nameWidth: CGFloat
    /// Settings passes this to make names editable; the popover does not.
    let onRename: ((String, String) -> Void)?
    let onPin: ((String, Bool) -> Void)?
    let checkAgain: () -> Void

    @State private var hovered: String?
    @State private var editing: String?
    @State private var draft = ""

    init(board: UsageBoard, now: Date, nameWidth: CGFloat = 148, hovered: String? = nil,
         onRename: ((String, String) -> Void)? = nil, onPin: ((String, Bool) -> Void)? = nil, checkAgain: @escaping () -> Void) {
        self.board = board
        self.now = now
        self.nameWidth = nameWidth
        self.onRename = onRename
        self.onPin = onPin
        self.checkAgain = checkAgain
        _hovered = State(initialValue: hovered)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let key = board.key {
                row(key, pinned: false, first: true)
            }
            if board.reporting == 0 {
                UsageEmptyState(checkAgain: checkAgain)
                    .overlay(alignment: .top) { if board.key != nil { Divider() } }
            }
            ForEach(board.sections) { section in
                if headed {
                    UsageSectionHeader(title: board.sections.count == 1 && section.kind == .all ? "Accounts" : section.title)
                        .reportFrame("usage-section-\(section.kind.rawValue)")
                }
                ForEach(Array(section.rows.enumerated()), id: \.element.id) { index, account in
                    row(account, pinned: section.kind == .pinned, first: index == 0)
                }
            }
            HStack(spacing: 12) {
                Text(board.footer(now: now)).lineLimit(1)
                Spacer(minLength: 0)
                if !board.accounts.isEmpty { Text("every 60 s").fixedSize() }
            }
            .themeFont(size: 11)
            .foregroundStyle(.tertiary)
            .padding(.top, 7)
            .padding(.bottom, 1)
            .overlay(alignment: .top) { Divider() }
        }
    }

    /// A lone All accounts section with nothing above it needs no header.
    private var headed: Bool { board.sections.count > 1 || board.key != nil || board.reporting == 0 }

    private func row(_ row: UsageRow, pinned: Bool, first: Bool) -> some View {
        UsageRowView(row: row, now: now, nameWidth: nameWidth,
                     showsPencil: onRename != nil && hovered == row.id && editing == nil && row.id != UsageBoard.keyID,
                     rename: editing == row.id ? $draft : nil,
                     beginRename: { begin(row) }, commit: { commit(row.id) }, cancel: { editing = nil })
            .padding(.vertical, 8)
            .reportFrame("usage-row-\(row.id)")
            .overlay(alignment: .top) { if !first { Divider() } }
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { hovered = row.id } else if hovered == row.id { hovered = nil }
            }
            .contextMenu {
                if row.id != UsageBoard.keyID {
                    if onRename != nil {
                        Button("Rename…") { begin(row) }
                        if row.labeled {
                            Button("Use the default name") { onRename?(row.id, "") }
                        }
                    }
                    if let onPin {
                        if onRename != nil { Divider() }
                        Button(pinned ? "Unpin" : "Pin to top") { onPin(row.id, !pinned) }
                    }
                }
            }
    }

    private func begin(_ row: UsageRow) {
        draft = row.labeled ? row.name : ""
        editing = row.id
    }

    private func commit(_ id: String) {
        guard editing == id else { return }
        onRename?(id, draft)
        editing = nil
    }
}

private struct UsageRowView: View {
    let row: UsageRow
    let now: Date
    let nameWidth: CGFloat
    let showsPencil: Bool
    let rename: Binding<String>?
    let beginRename: () -> Void
    let commit: () -> Void
    let cancel: () -> Void

    @Environment(\.panelTheme) private var theme
    @FocusState private var focused: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            who
                .frame(width: nameWidth, alignment: .leading)
                .overlay(alignment: .topLeading) {
                    if row.closest {
                        Circle().fill(theme.accent.color).frame(width: 5, height: 5).offset(x: -8, y: 6)
                            .help("Closest to a limit. This Machine's meter shows this account.")
                    }
                }
            windows.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var who: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                if let rename {
                    TextField("Name", text: rename, prompt: Text(row.labeled ? "" : row.name))
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .focused($focused)
                        .onSubmit(commit)
                        .onExitCommand(perform: cancel)
                        .onChange(of: focused) { _, now in if !now { commit() } }
                        .onAppear { DispatchQueue.main.async { focused = true } }
                } else {
                    Text(row.name)
                        .themeFont(size: 13, weight: .medium)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(row.labeled ? row.name : "\(row.name) (no label set)")
                }
                if showsPencil {
                    Button(action: beginRename) {
                        Image(systemName: "pencil").font(.system(size: 10, weight: .medium)).frame(width: 16, height: 16)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Rename")
                }
            }
            .frame(minHeight: 17)
            HStack(spacing: 5) {
                Text(row.meta)
                    .themeFont(size: 11)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if row.limited {
                    Text("Limited")
                        .themeFont(size: 10, weight: .semibold)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 4)
                        .padding(.bottom, 1)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color.red.opacity(0.13)))
                        .fixedSize()
                        .help("OmniRoute is holding this account back right now")
                }
            }
            if let used = row.lastUsed {
                Text("used \(UsageBoard.ago(used, now: now))")
                    .themeFont(size: 11)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .help("A limit on this account went down at \(UsageBoard.clock(used, now: now))")
                    .reportFrame("usage-used-\(row.id)")
            }
        }
        .opacity(row.isStale ? 0.55 : 1)
    }

    @ViewBuilder private var windows: some View {
        switch row.content {
        case .windows(let windows):
            VStack(alignment: .leading, spacing: 7) {
                ForEach(windows, id: \.window.key) { WindowView(shown: $0, now: now) }
            }
            .padding(.top, 1)
        case .stale(let lastSeen):
            VStack(alignment: .leading, spacing: 4) {
                Text("No data from OmniRoute").foregroundStyle(.secondary)
                Text("Last seen \(UsageBoard.ago(lastSeen, now: now))").foregroundStyle(.tertiary)
            }
            .themeFont(size: 11)
            .lineLimit(1)
            .padding(.top, 1)
            .opacity(0.55)
            .help("OmniRoute left this account out of its last reply. Its sign-in may have expired, or it is turned off in OmniRoute.")
        }
    }
}

private struct WindowView: View {
    let shown: ShownWindow
    let now: Date

    @Environment(\.panelTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(shown.title)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                value.fixedSize()
            }
            .themeFont(size: 11, monospacedDigit: true)
            switch shown.window.value {
            case .left, .money, .unknown: bar
            case .unlimited, .balance: EmptyView()
            }
        }
        .help(shown.help(now: now))
    }

    private var value: Text {
        let emphasis: Color = switch shown.level {
        case .critical?: .red
        case .high?: .orange
        default: .primary
        }
        if case .unknown = shown.window.value { return Text(shown.value).foregroundStyle(.tertiary) }
        let main = Text(shown.value).fontWeight(.semibold).foregroundStyle(emphasis)
        guard let when = shown.when(now: now) else { return main }
        return main + Text(" · \(when)").foregroundStyle(.tertiary)
    }

    private var fill: Color {
        switch shown.level {
        case .critical?: .red
        case .high?: .orange
        default: theme.accent.color
        }
    }

    /// The cutoff tick is an overlay, so it sticks out above and below the bar without making the row taller.
    private var bar: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.10))
                if let left = shown.window.percentLeft {
                    Capsule().fill(fill).frame(width: geo.size.width * left / 100)
                } else {
                    Hatch().clipShape(Capsule())
                }
            }
            .overlay(alignment: .leading) {
                if let cutoff = shown.window.cutoff {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.primary)
                        .frame(width: 2, height: 11)
                        .offset(x: geo.size.width * cutoff / 100 - 1)
                }
            }
        }
        .frame(height: 5)
    }
}

private struct UsageSectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .textRole(.section)
            .foregroundStyle(Ink.tertiary)
            .padding(.top, 9)
            .padding(.bottom, 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .top) { Divider() }
    }
}

/// Diagonal stripes for a window OmniRoute did not report: neither full nor empty.
private struct Hatch: View {
    var body: some View {
        Canvas { context, size in
            var path = Path()
            var x: CGFloat = -size.height
            while x < size.width {
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                x += 5
            }
            context.stroke(path, with: .color(.primary.opacity(0.16)), lineWidth: 1.5)
        }
    }
}

private struct UsageEmptyState: View {
    let checkAgain: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 7)
                .fill(Color.primary.opacity(0.10))
                .frame(width: 28, height: 28)
                .overlay { Image(systemName: "lock").font(.system(size: 13)).foregroundStyle(.secondary) }
            VStack(alignment: .leading, spacing: 4) {
                Text("OmniRoute sent no account quotas to this key.")
                    .themeFont(size: 12)
                (Text("In OmniRoute, give the key the ") + Text("self:account-quota").font(.system(size: 10.5, design: .monospaced))
                    + Text(" permission. If it already has it, quotas show once OmniRoute has checked its accounts."))
                    .themeFont(size: 11)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Check again", action: checkAgain)
                    .controlSize(.small)
                    .padding(.top, 5)
            }
        }
        .padding(.top, 12)
        .padding(.bottom, 10)
    }
}

/// The panel popover from the (i) on the This Machine header.
struct UsagePopover: View {
    let board: UsageBoard
    let now: Date
    var onPin: ((String, Bool) -> Void)?
    let checkAgain: () -> Void

    static let width: CGFloat = 440

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("OmniRoute").themeFont(size: 13, weight: .semibold)
                Spacer(minLength: 0)
                Text(board.server).themeFont(size: 11).foregroundStyle(.tertiary).lineLimit(1)
            }
            .padding(.bottom, 8)
            Divider()
            UsageListView(board: board, now: now, onPin: onPin, checkAgain: checkAgain)
                .padding(.top, 1)
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .frame(width: Self.width)
    }
}
