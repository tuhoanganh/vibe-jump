import SwiftUI

enum SettingsPaneGroup: CaseIterable, Identifiable {
    case main
    case advanced
    case app

    var id: Self { self }

    var title: String? {
        switch self {
        case .main: nil
        case .advanced: "Advanced"
        case .app: "VibeJump"
        }
    }
}

enum SettingsPane: String, CaseIterable, Identifiable {
    static let defaultsKey = "settings.pane"

    case general
    case appearance
    case sessions
    case notifications
    case shortcuts
    case claudeCode = "claude-code"
    case remoteMachines = "remote-machines"
    case telegram
    case usage
    case about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "General"
        case .appearance: "Appearance"
        case .sessions: "Sessions"
        case .notifications: "Notifications"
        case .shortcuts: "Shortcuts"
        case .claudeCode: "Claude Code"
        case .remoteMachines: "Remote Machines"
        case .telegram: "Telegram"
        case .usage: "Usage"
        case .about: "About"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .appearance: "paintbrush.fill"
        case .sessions: "rectangle.stack.fill"
        case .notifications: "bell.badge.fill"
        case .shortcuts: "keyboard.fill"
        case .claudeCode: "terminal.fill"
        case .remoteMachines: "server.rack"
        case .telegram: "paperplane.fill"
        case .usage: "gauge.with.dots.needle.67percent"
        case .about: "info.circle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .general: .gray
        case .appearance: .blue
        case .sessions: .teal
        case .notifications: .red
        case .shortcuts: .purple
        case .claudeCode: .indigo
        case .remoteMachines: .mint
        case .telegram: .cyan
        case .usage: .orange
        case .about: .blue
        }
    }

    var group: SettingsPaneGroup {
        switch self {
        case .general, .appearance, .sessions, .notifications: .main
        case .shortcuts, .claudeCode, .remoteMachines, .telegram, .usage: .advanced
        case .about: .app
        }
    }

    static func panes(in group: SettingsPaneGroup) -> [SettingsPane] {
        allCases.filter { $0.group == group }
    }

    static func stored(in defaults: UserDefaults) -> SettingsPane {
        defaults.string(forKey: defaultsKey).flatMap(SettingsPane.init(rawValue:)) ?? .general
    }

    func store(in defaults: UserDefaults) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }
}

struct SettingsIcon: View {
    let symbol: String
    let tint: Color
    var size: CGFloat = 20

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
            .fill(tint.gradient)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.56, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .accessibilityHidden(true)
    }
}
