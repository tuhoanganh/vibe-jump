import AppKit
import SwiftUI

enum ThemeAccent: String, CaseIterable {
    case system, blue, purple, pink, red, orange, yellow, green, graphite

    var label: String {
        switch self {
        case .system: "System"
        case .blue: "Blue"
        case .purple: "Purple"
        case .pink: "Pink"
        case .red: "Red"
        case .orange: "Orange"
        case .yellow: "Yellow"
        case .green: "Green"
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
        case .pink: .systemPink
        case .red: .systemRed
        case .orange: .systemOrange
        case .yellow: .systemYellow
        case .green: .systemGreen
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
