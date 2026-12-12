import SwiftUI

/// Settings-only geometry, in points. Measured from the reference window at 720x680.
enum SettingsMetrics {
    static let window = CGSize(width: 720, height: 680)
    static let sidebarInset: CGFloat = Space.two
    static let sidebarWidth: CGFloat = 180
    static let sidebarRadius: CGFloat = 13
    static let sidebarRow: CGFloat = 32
    static let sidebarRowGap: CGFloat = Space.half
    static let sidebarRowPadding: CGFloat = 8
    static let sidebarListInset: CGFloat = 10
    static let sidebarListTop: CGFloat = 48
    static let sidebarHeaderInset: CGFloat = 12
    static let sidebarTile: CGFloat = 22
    static let sidebarTileGap: CGFloat = 11
    static let headerTile: CGFloat = 20
    static let headerTitle: CGFloat = 16
    static let contentInset: CGFloat = 20
    static let actionGap: CGFloat = 10
    static let secretField: CGFloat = 220
    static let portField: CGFloat = 70
    static let sheetWidth: CGFloat = 520
    static let sheetFormHeight: CGFloat = 330
    static let openPanelColumn: CGFloat = 80
    static let soundColumn: CGFloat = 120
    static let rowDetailGap: CGFloat = Space.half
    static let statusSymbol: CGFloat = 10
    /// A grouped-form row adds this much above and below its content, in total (measured: a 16 pt line is a 36 pt row).
    static let formRowPadding: CGFloat = 20
    /// Row heights as the cards draw them. A view's own frame is the row minus `formRowPadding`.
    static let addRow: CGFloat = 36
    static let addRowSymbol: CGFloat = 13
    static let disclosureHeader: CGFloat = 44
    static let disclosureSymbol: CGFloat = 13
    static let disclosureChevron: CGFloat = 8
    static let disclosureTitle: CGFloat = 12
    static let noticeSymbol: CGFloat = 20
    static let noticeTitle: CGFloat = 12
    static let noticeBorder: CGFloat = 1
    static let noticeFill: Double = 0.10
    static let introLead: CGFloat = 12
    /// A grouped-form card pads its rows this far from its edge. A footer takes the same inset to line up with the row text.
    static let footerInset: CGFloat = 10

    /// Left edge to the sidebar panel's right edge. The content starts `contentInset` after it.
    static let sidebarColumn = sidebarInset + sidebarWidth
}

/// The panel on the left: a rounded, stroked panel of pane rows under group headers.
struct SettingsSidebar: View {
    @Binding var selection: SettingsPane
    @Environment(\.controlActiveState) private var activeState
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.sidebarRowGap) {
            ForEach(SettingsPaneGroup.allCases) { group in
                if let title = group.title {
                    Text(title)
                        .font(TypeRole.section.font(scale: 1))
                        .foregroundStyle(Ink.secondary)
                        .padding(.leading, SettingsMetrics.sidebarHeaderInset)
                        .padding(.top, Space.three)
                        .padding(.bottom, Space.half)
                        .accessibilityAddTraits(.isHeader)
                }
                ForEach(SettingsPane.panes(in: group)) { row($0) }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, SettingsMetrics.sidebarListInset)
        .padding(.top, SettingsMetrics.sidebarListTop)
        .frame(width: SettingsMetrics.sidebarWidth)
        .frame(maxHeight: .infinity)
        .background(Color.black.opacity(0.05))
        .clipShape(shape)
        .overlay { shape.strokeBorder(Ink.separator, lineWidth: 1) }
        .padding([.leading, .top, .bottom], SettingsMetrics.sidebarInset)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(.downArrow) { move(1); return .handled }
        .onKeyPress(.upArrow) { move(-1); return .handled }
        .onAppear { focused = true }
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: SettingsMetrics.sidebarRadius, style: .continuous)
    }

    private func move(_ step: Int) {
        let all = SettingsPane.allCases
        let index = all.firstIndex(of: selection) ?? 0
        selection = all[max(0, min(all.count - 1, index + step))]
    }

    private func row(_ pane: SettingsPane) -> some View {
        let on = selection == pane
        let key = activeState != .inactive
        return Button { selection = pane } label: {
            HStack(spacing: SettingsMetrics.sidebarTileGap) {
                SettingsIcon(symbol: pane.symbol, tint: pane.tint, size: SettingsMetrics.sidebarTile)
                Text(pane.title).font(TypeRole.body.font(scale: 1).weight(.regular)).lineLimit(1).minimumScaleFactor(0.9)
                Spacer(minLength: 0)
            }
            .foregroundStyle(on && key ? Color.white : Ink.label)
            .padding(.horizontal, SettingsMetrics.sidebarRowPadding)
            .frame(height: SettingsMetrics.sidebarRow)
            .background(on ? Color(nsColor: key ? .selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor) : .clear,
                        in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(pane.title)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }
}

/// The five words a Settings row can report. Each carries a symbol and a color, so a status never
/// depends on color alone.
enum SettingsStatus: CaseIterable {
    case ok, busy, warning, error, off

    var symbol: String {
        switch self {
        case .ok: "checkmark.circle.fill"
        case .busy: "arrow.triangle.2.circlepath"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        case .off: "minus.circle"
        }
    }

    var word: String {
        switch self {
        case .ok: "OK"
        case .busy: "Busy"
        case .warning: "Warning"
        case .error: "Error"
        case .off: "Off"
        }
    }

    /// The symbol color, from the panel's status palette.
    var color: Color { Color(nsColor: indicator.color) }

    /// The word color. Warning and error take the panel's darker text shades; the rest stay secondary.
    var textColor: Color {
        switch self {
        case .warning: Color(nsColor: IndicatorState.waiting.textColor)
        case .error: Color(nsColor: IndicatorState.error.textColor)
        case .ok, .busy, .off: Ink.secondary
        }
    }

    private var indicator: IndicatorState {
        switch self {
        case .ok: .done
        case .busy: .working
        case .warning: .waiting
        case .error: .error
        case .off: .idle
        }
    }
}

/// A settings row: a title with an optional detail line under it, and its control on the title line.
struct SettingsRow<Control: View>: View {
    private let title: String
    private let detail: String?
    private let detailRole: TypeRole
    private let detailColor: Color
    private let control: Control

    init(title: String, detail: String? = nil, detailRole: TypeRole = .secondary, detailColor: Color = Ink.secondary,
         @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
        self.detailRole = detailRole
        self.detailColor = detailColor
        self.control = control()
    }

    var body: some View {
        LabeledContent {
            control
        } label: {
            VStack(alignment: .leading, spacing: SettingsMetrics.rowDetailGap) {
                Text(title).font(TypeRole.body.font(scale: 1))
                if let detail {
                    Text(detail)
                        .font(detailRole.font(scale: 1))
                        .foregroundStyle(detailColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// The text under a card: secondary, left-aligned, and inset to line up with the card's row text.
struct SettingsFooter: View {
    private let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(Ink.secondary)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, SettingsMetrics.footerInset)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A status symbol and its word, so the state is readable without color.
struct StatusLine: View {
    private let status: SettingsStatus
    private let text: String

    init(_ status: SettingsStatus, _ text: String) {
        self.status = status
        self.text = text
    }

    var body: some View {
        HStack(spacing: Space.one) {
            if status == .busy {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: status.symbol)
                    .font(.system(size: SettingsMetrics.statusSymbol, weight: .semibold))
                    .foregroundStyle(status.color)
            }
            Text(text)
                .font(TypeRole.secondary.font(scale: 1))
                .foregroundStyle(status.textColor)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

/// A small bordered button. A destructive action cannot exist without a confirmation.
struct SettingsAction: View {
    struct Confirmation {
        let title: String
        let message: String
        let button: String
    }

    private let title: String
    private let confirmation: Confirmation?
    private let action: () -> Void
    @State private var asking = false

    init(_ title: String, confirmation: Confirmation? = nil, action: @escaping () -> Void) {
        self.title = title
        self.confirmation = confirmation
        self.action = action
    }

    var body: some View {
        Button(title, role: confirmation == nil ? nil : .destructive) {
            if confirmation == nil { action() } else { asking = true }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .confirmationDialog(confirmation?.title ?? "", isPresented: $asking, titleVisibility: .visible) {
            Button(confirmation?.button ?? "OK", role: .destructive, action: action)
            Button("Cancel", role: .cancel) {}
        } message: {
            if let confirmation { Text(confirmation.message) }
        }
    }
}

/// A row of small actions: `leading` on the left, `trailing` on the right, 10 pt apart.
struct SettingsActions<Leading: View, Trailing: View>: View {
    private let leading: Leading
    private let trailing: Trailing

    init(@ViewBuilder leading: () -> Leading, @ViewBuilder trailing: () -> Trailing) {
        self.leading = leading()
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: SettingsMetrics.actionGap) {
            leading
            Spacer(minLength: SettingsMetrics.actionGap)
            trailing
        }
    }
}

/// The only icon-only button. The label is required, so it always feeds both VoiceOver and the tooltip.
struct SettingsIconButton: View {
    private let symbol: String
    private let label: String
    private let action: () -> Void

    init(symbol: String, label: String, action: @escaping () -> Void) {
        self.symbol = symbol
        self.label = label
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .accessibilityLabel(label)
        .help(label)
    }
}

/// A 36 pt row of `plus.circle` and a title in the accent color. The whole row is the button.
struct AddRow: View {
    private let title: String
    private let action: () -> Void

    init(title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.two) {
                Image(systemName: "plus.circle")
                    .font(.system(size: SettingsMetrics.addRowSymbol))
                Text(title).font(TypeRole.body.font(scale: 1).weight(.medium))
                Spacer(minLength: 0)
            }
            .foregroundStyle(Color.accentColor)
            .frame(height: SettingsMetrics.addRow - SettingsMetrics.formRowPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

/// A status-colored card inside a section: a symbol, a title, a body, and an optional monospaced line.
/// The kind supplies the symbol's color and the word the card is announced with.
struct NoticeCard: View {
    private let kind: SettingsStatus
    private let symbol: String
    private let title: String
    private let message: String
    private let mono: String?

    init(kind: SettingsStatus, symbol: String, title: String, body: String, mono: String? = nil) {
        self.kind = kind
        self.symbol = symbol
        self.title = title
        self.message = body
        self.mono = mono
    }

    var body: some View {
        HStack(alignment: .top, spacing: Space.three) {
            Image(systemName: symbol)
                .font(.system(size: SettingsMetrics.noticeSymbol))
                .foregroundStyle(kind.color)
            VStack(alignment: .leading, spacing: Space.half) {
                Text(title)
                    .font(.system(size: SettingsMetrics.noticeTitle, weight: .semibold))
                    .foregroundStyle(Ink.label)
                Text(message)
                    .font(TypeRole.secondary.font(scale: 1))
                    .foregroundStyle(Ink.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let mono {
                    Text(mono)
                        .font(TypeRole.code.font(scale: 1))
                        .foregroundStyle(Ink.label)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(Space.three)
        .background(kind.color.opacity(SettingsMetrics.noticeFill),
                    in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .strokeBorder(kind.color, lineWidth: SettingsMetrics.noticeBorder)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(kind.word). \(title). \(message)")
    }
}

/// A section of its own with a 44 pt header row. It starts closed and reports `expanded` or `collapsed`.
struct DisclosureCard<Content: View>: View {
    private let title: String
    private let symbol: String
    private let content: Content
    @State private var open = false

    init(title: String, symbol: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.content = content()
    }

    var body: some View {
        Section {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { open.toggle() }
            } label: {
                HStack(spacing: Space.two) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: SettingsMetrics.disclosureChevron, weight: .semibold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .frame(width: Space.three)
                    Image(systemName: symbol)
                        .font(.system(size: SettingsMetrics.disclosureSymbol))
                        .foregroundStyle(Ink.secondary)
                    Text(title).font(.system(size: SettingsMetrics.disclosureTitle, weight: .medium))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Ink.label)
                .frame(height: SettingsMetrics.disclosureHeader - SettingsMetrics.formRowPadding)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(open ? "expanded" : "collapsed")
            if open { content }
        }
    }
}

/// A section with no header: a lead line and a secondary line under it.
struct IntroCard: View {
    private let lead: String
    private let detail: String

    init(lead: String, detail: String) {
        self.lead = lead
        self.detail = detail
    }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: Space.one) {
                Text(lead).font(.system(size: SettingsMetrics.introLead)).foregroundStyle(Ink.label)
                Text(detail)
                    .font(TypeRole.secondary.font(scale: 1))
                    .foregroundStyle(Ink.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
    }
}

/// The components render's fixture pane. It is deliberately not a `SettingsPane`, so the pane list
/// and its tests stay as they are. It shows each component in each state the design has.
struct SettingsComponentsFixture: View {
    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                SettingsSidebar(selection: .constant(.general))
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: Space.two) {
                        SettingsIcon(symbol: SettingsPane.general.symbol, tint: SettingsPane.general.tint,
                                     size: SettingsMetrics.headerTile)
                        Text("Components").font(.system(size: SettingsMetrics.headerTitle, weight: .semibold))
                    }
                    .padding(.horizontal, SettingsMetrics.contentInset)
                    .frame(height: proxy.safeAreaInsets.top)

                    form
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .clipped()
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
            }
            .ignoresSafeArea()
            .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
        }
    }

    private var form: some View {
        Form {
            IntroCard(lead: "A lead line in the label color.", detail: "A second line in secondary text.")
            Section {
                NoticeCard(kind: .warning, symbol: "exclamationmark.triangle.fill", title: "A notice title",
                           body: "A body in secondary text that says what happened and what to do next.",
                           mono: "user@192.0.2.10")
            }
            Section("Rows") {
                SettingsRow(title: "One-line row", control: { Toggle("", isOn: .constant(true)).labelsHidden() })
                SettingsRow(title: "Row with a detail", detail: "A second line in secondary text.",
                            control: { SettingsAction("Change") {} })
                AddRow(title: "Add Machine…") {}
            }
            Section("Status and actions") {
                HStack(spacing: Space.three) {
                    ForEach(SettingsStatus.allCases, id: \.self) { status in
                        StatusLine(status, status.word)
                    }
                    Spacer(minLength: 0)
                }
                SettingsActions(leading: {
                    SettingsAction("Set up") {}
                }, trailing: {
                    SettingsAction("Edit") {}
                    SettingsAction("Remove", confirmation: .init(title: "Remove?",
                                                                 message: "This removes the machine.",
                                                                 button: "Remove")) {}
                })
                LabeledContent("Icon button") {
                    SettingsIconButton(symbol: "plus", label: "Add a machine") {}
                }
            }
            DisclosureCard(title: "A closed disclosure", symbol: "shippingbox") {
                Text("Hidden until opened.")
            }
        }
    }
}
