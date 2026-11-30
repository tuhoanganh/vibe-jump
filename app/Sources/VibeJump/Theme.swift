import AppKit
import SwiftUI

/// Red, orange, yellow and green are left out: the panel uses them for error, waiting and done.
enum ThemeAccent: String, CaseIterable {
    case system, blue, purple, graphite

    var label: String {
        switch self {
        case .system: "System"
        case .blue: "Blue"
        case .purple: "Purple"
        case .graphite: "Graphite"
        }
    }

    /// System colors adapt to the light and dark appearance on their own.
    var color: Color {
        self == .system ? .accentColor : Color(nsColor: nsColor)
    }

    var nsColor: NSColor {
        switch self {
        case .system: .controlAccentColor
        case .blue: .systemBlue
        case .purple: .systemPurple
        case .graphite: .systemGray
        }
    }
}

enum ThemeBackground: String, CaseIterable {
    case translucent, frosted, solid

    var label: String {
        switch self {
        case .translucent: "Translucent"
        case .frosted: "Frosted"
        case .solid: "Solid"
        }
    }

    /// Zero draws nothing, so the popover's own material shows.
    var opacity: Double {
        switch self {
        case .translucent: 0
        case .frosted: 0.6
        case .solid: 1
        }
    }
}

enum ThemeTextSize: String, CaseIterable {
    case small, standard, large, larger

    var label: String {
        switch self {
        case .small: "Small"
        case .standard: "Standard"
        case .large: "Large"
        case .larger: "Larger"
        }
    }

    var scale: CGFloat {
        switch self {
        case .small: 0.9
        case .standard: 1
        case .large: 1.15
        case .larger: 1.3
        }
    }
}

enum ThemeDensity: String, CaseIterable {
    case compact, standard, roomy

    var label: String {
        switch self {
        case .compact: "Compact"
        case .standard: "Standard"
        case .roomy: "Roomy"
        }
    }

    var spacing: CGFloat {
        switch self {
        case .compact: 0.6
        case .standard: 1
        case .roomy: 1.4
        }
    }
}

struct PanelTheme: Equatable {
    var accent: ThemeAccent
    var background: ThemeBackground
    var textSize: ThemeTextSize
    var density: ThemeDensity

    enum Key {
        static let accent = "theme.accent"
        static let background = "theme.background"
        static let textSize = "theme.textSize"
        static let density = "theme.density"
    }

    init(accent: ThemeAccent = .system, background: ThemeBackground = .translucent,
         textSize: ThemeTextSize = .standard, density: ThemeDensity = .standard) {
        self.accent = accent
        self.background = background
        self.textSize = textSize
        self.density = density
    }

    init(defaults: UserDefaults) {
        self.init(
            accent: ThemeAccent(rawValue: defaults.string(forKey: Key.accent) ?? "") ?? .system,
            background: ThemeBackground(rawValue: defaults.string(forKey: Key.background) ?? "") ?? .translucent,
            textSize: ThemeTextSize(rawValue: defaults.string(forKey: Key.textSize) ?? "") ?? .standard,
            density: ThemeDensity(rawValue: defaults.string(forKey: Key.density) ?? "") ?? .standard)
    }

    func save(to defaults: UserDefaults) {
        defaults.set(accent.rawValue, forKey: Key.accent)
        defaults.set(background.rawValue, forKey: Key.background)
        defaults.set(textSize.rawValue, forKey: Key.textSize)
        defaults.set(density.rawValue, forKey: Key.density)
    }
}

private struct PanelThemeKey: EnvironmentKey {
    static let defaultValue = PanelTheme()
}

extension EnvironmentValues {
    var panelTheme: PanelTheme {
        get { self[PanelThemeKey.self] }
        set { self[PanelThemeKey.self] = newValue }
    }
}

enum ThemeFont {
    /// A text style's own font at a scaled size. dynamicTypeSize does not scale text styles on macOS, and the style's font keeps its own weight: caption2 is medium and headline bold.
    static func scaled(_ style: Font.TextStyle, by scale: CGFloat, design: Font.Design) -> Font {
        let font = NSFont.preferredFont(forTextStyle: nsStyle(style))
        let descriptor = font.fontDescriptor.withDesign(systemDesign(design)) ?? font.fontDescriptor
        return Font(NSFont(descriptor: descriptor, size: font.pointSize * scale) ?? font)
    }

    private static func systemDesign(_ design: Font.Design) -> NSFontDescriptor.SystemDesign {
        switch design {
        case .serif: .serif
        case .rounded: .rounded
        case .monospaced: .monospaced
        default: .default
        }
    }

    private static func nsStyle(_ style: Font.TextStyle) -> NSFont.TextStyle {
        switch style {
        case .largeTitle: .largeTitle
        case .title: .title1
        case .title2: .title2
        case .title3: .title3
        case .headline: .headline
        case .subheadline: .subheadline
        case .body: .body
        case .callout: .callout
        case .footnote: .footnote
        case .caption: .caption1
        case .caption2: .caption2
        @unknown default: .body
        }
    }
}

private struct ThemeFontModifier: ViewModifier {
    let style: Font.TextStyle?
    let size: CGFloat
    let weight: Font.Weight?
    let design: Font.Design
    let monospacedDigit: Bool

    @Environment(\.panelTheme) private var theme

    func body(content: Content) -> some View { content.font(font) }

    /// The standard size reproduces the original font expression, so the default theme draws exactly as it did before.
    private var font: Font {
        theme.textSize == .standard ? unscaled : scaled
    }

    private var unscaled: Font {
        var font: Font
        if let style {
            font = design == .default ? .system(style) : .system(style, design: design)
        } else {
            font = weight.map { .system(size: size, weight: $0, design: design) } ?? .system(size: size, design: design)
        }
        if style != nil, let weight { font = font.weight(weight) }
        if monospacedDigit { font = font.monospacedDigit() }
        return font
    }

    private var scaled: Font {
        let scale = theme.textSize.scale
        var font = style.map { ThemeFont.scaled($0, by: scale, design: design) } ?? .system(size: size * scale, design: design)
        if let weight { font = font.weight(weight) }
        if monospacedDigit { font = font.monospacedDigit() }
        return font
    }
}

extension View {
    func themeFont(_ style: Font.TextStyle, weight: Font.Weight? = nil, design: Font.Design = .default,
                   monospacedDigit: Bool = false) -> some View {
        modifier(ThemeFontModifier(style: style, size: 0, weight: weight, design: design, monospacedDigit: monospacedDigit))
    }

    func themeFont(size: CGFloat, weight: Font.Weight? = nil, design: Font.Design = .default, monospacedDigit: Bool = false) -> some View {
        modifier(ThemeFontModifier(style: nil, size: size, weight: weight, design: design, monospacedDigit: monospacedDigit))
    }
}

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    /// One color per appearance, resolved each time it draws.
    static func appearance(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light }
    }
}

/// Native Quiet neutrals. Each is an AppKit semantic color, so Light, Dark and Increase Contrast come from the system.
enum Ink {
    static let label = Color(nsColor: .labelColor)
    static let secondary = Color(nsColor: .secondaryLabelColor)
    static let tertiary = Color(nsColor: .tertiaryLabelColor)
    static let quaternary = Color(nsColor: .quaternaryLabelColor)
    static let separator = Color(nsColor: .separatorColor)
    /// Question options and the expanded reply sit a step above the popover material.
    static let raised = Color(nsColor: .appearance(light: NSColor.white.withAlphaComponent(0.62), dark: NSColor.white.withAlphaComponent(0.05)))
    /// The selected card. Fainter than the quaternary fill, so the accent rail carries the selection.
    static let selection = Color.primary.opacity(0.06)
    /// A text field: white in Light, near black in Dark.
    static let field = Color(nsColor: .textBackgroundColor)
}

enum Radius {
    static let chip: CGFloat = 4
    static let control: CGFloat = 6
    static let card: CGFloat = 8
}

/// The 4 pt grid. Density multiplies vertical spacing only.
enum Space {
    static let half: CGFloat = 2
    static let one: CGFloat = 4
    static let two: CGFloat = 8
    static let three: CGFloat = 12
}

/// Native Quiet type roles at the standard text size. The Text size option scales every role.
enum TypeRole {
    /// Project and host headers.
    case section
    /// Host headers that are an address, so the digits line up.
    case sectionMono
    case title
    case body
    case secondary
    /// Ages, the footer and pills. Secondary gray, never tertiary.
    case meta
    /// Hosts, IPs, paths and code.
    case code

    var size: CGFloat {
        switch self {
        case .title, .body: 13
        case .section, .sectionMono, .secondary, .code: 11
        case .meta: 10
        }
    }

    var weight: Font.Weight {
        switch self {
        case .section, .title: .semibold
        case .sectionMono, .meta: .medium
        case .body, .secondary, .code: .regular
        }
    }

    var design: Font.Design {
        switch self {
        case .sectionMono, .code: .monospaced
        default: .default
        }
    }

    func font(scale: CGFloat) -> Font {
        let font = Font.system(size: size * scale, weight: weight, design: design)
        return self == .meta ? font.monospacedDigit() : font
    }
}

private struct TextRoleModifier: ViewModifier {
    let role: TypeRole

    @Environment(\.panelTheme) private var theme

    func body(content: Content) -> some View { content.font(role.font(scale: theme.textSize.scale)) }
}

extension View {
    func textRole(_ role: TypeRole) -> some View { modifier(TextRoleModifier(role: role)) }
}

/// The one chip: tmux, attached, the model and a question's header.
struct Pill: View {
    let text: String

    var body: some View {
        Text(text)
            .textRole(.meta)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 5)
            .padding(.vertical, Space.half)
            .background(RoundedRectangle(cornerRadius: Radius.chip).fill(Ink.quaternary))
            .foregroundStyle(Ink.secondary)
    }
}

enum HostAddress {
    /// An IPv4 or IPv6 literal, which the panel draws in SF Mono.
    static func isLiteral(_ text: String) -> Bool {
        var v4 = in_addr(), v6 = in6_addr()
        return inet_pton(AF_INET, text, &v4) == 1 || inet_pton(AF_INET6, text, &v6) == 1
    }
}
