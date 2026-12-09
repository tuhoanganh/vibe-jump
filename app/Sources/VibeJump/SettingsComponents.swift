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
    static let rowDetailGap: CGFloat = Space.half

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
                Text(pane.title).font(TypeRole.body.font(scale: 1).weight(.regular))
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
    private let control: Control

    init(title: String, detail: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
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
                        .font(TypeRole.secondary.font(scale: 1))
                        .foregroundStyle(Ink.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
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
            Image(systemName: status.symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(status.color)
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
            Section("Rows") {
                SettingsRow(title: "One-line row", control: { Toggle("", isOn: .constant(true)).labelsHidden() })
                SettingsRow(title: "Row with a detail", detail: "A second line in secondary text.",
                            control: { SettingsAction("Change") {} })
            }
            Section("Status") {
                ForEach(SettingsStatus.allCases, id: \.self) { status in
                    StatusLine(status, status.word)
                }
            }
            Section("Actions") {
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
        }
    }
}
