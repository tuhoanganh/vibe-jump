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
