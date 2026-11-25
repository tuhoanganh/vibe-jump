import AppKit
import Foundation
import SwiftUI

extension SelfTest {
    static func checkTheme(_ engine: Engine) async {
        checkThemePersistence()
        await checkThemeFontWeight()
        await checkThemeRender(engine)
    }

    private static func checkThemePersistence() {
        let suite = "local.vibejump.selftest.theme.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        var theme = PanelTheme()
        theme.accent = .purple
        theme.background = .solid
        theme.textSize = .larger
        theme.density = .roomy
        theme.save(to: defaults)

        check("a theme round-trips through UserDefaults", PanelTheme(defaults: defaults) == theme)
        check("a theme stores one raw string per field",
              defaults.string(forKey: "theme.accent") == "purple"
              && defaults.string(forKey: "theme.background") == "solid"
              && defaults.string(forKey: "theme.textSize") == "larger"
              && defaults.string(forKey: "theme.density") == "roomy")

        defaults.set("chartreuse", forKey: "theme.accent")
        defaults.set("noise", forKey: "theme.background")
        defaults.set("huge", forKey: "theme.textSize")
        defaults.set("airy", forKey: "theme.density")
        check("an unknown stored value falls back to the default", PanelTheme(defaults: defaults) == PanelTheme())

        let empty = UserDefaults(suiteName: "local.vibejump.selftest.theme.empty.\(UUID().uuidString)")!
        check("a missing value falls back to the default", PanelTheme(defaults: empty) == PanelTheme())
    }

    /// A done card with a reply, a working card with tasks, and a held permission card, filtered to just those three.
    static func themeStore(_ engine: Engine) async -> SessionStore {
        let store = await loadedStore(engine)
        func ago(_ seconds: Double) -> Date { Date().addingTimeInterval(-seconds) }

        store.apply(hook(.userPromptSubmit(prompt: "Add a retry to the sync job."), session: "theme-done", host: vm, pane: nil,
                         cwd: "/home/user/theme-done", at: ago(200)))
        store.apply(hook(.stop(lastAssistantMessage: "**Done.** Added the retry to `fetchAll`.\n\n- all 14 tests pass\n- no lint warnings"),
                         session: "theme-done", host: vm, pane: nil, cwd: "/home/user/theme-done", at: ago(90)))

        let todos: [String: Any] = ["todos": [
            ["content": "Add the retry to fetchAll", "activeForm": "adding the retry", "status": "in_progress"],
            ["content": "Cover the timeout path", "activeForm": "covering the timeout", "status": "pending"],
            ["content": "Update the sync docs", "activeForm": "updating the docs", "status": "completed"],
        ]]
        store.apply(workRequest(post("TodoWrite", todos, ["newTodos": todos["todos"]!, "oldTodos": []]), pane: "%7", at: ago(40)))
        store.apply(hook(.userPromptSubmit(prompt: "Migrate the build."), session: "wk1", host: vm, pane: "%7",
                         cwd: "/home/user/theme-work", at: ago(30)))

        let ask = hook(.permissionRequest(tool("Bash", input: .object(["command": .string("swift build -c release")])), suggestions: []),
                       session: "theme-ask", host: vm, pane: nil, cwd: "/home/user/theme-ask", at: ago(20))
        store.apply(ask)
        Task { _ = await store.reply(to: ask) }
        _ = await waitFor { !store.held.isEmpty }

        store.resetForOpen()
        if let done = store.filtered.first(where: { $0.sessionKey?.sessionId == "theme-done" }) {
            store.toggleExpanded(done.id)
        }
        store.query = "theme"
        return store
    }

    private static func release(_ store: SessionStore) {
        for key in Array(store.held.keys) { store.answer(key, .deny) }
    }

    private static func identical(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> Bool {
        guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh, a.bytesPerRow == b.bytesPerRow,
              let da = a.bitmapData, let db = b.bitmapData else { return false }
        return memcmp(da, db, a.bytesPerRow * a.pixelsHigh) == 0
    }

    private static func pixels(_ view: some View) async -> NSBitmapImageRep? {
        let hosting = NSHostingView(rootView: view.fixedSize().padding(2).background(Color.white))
        hosting.appearance = NSAppearance(named: .aqua)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 60), styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = hosting
        window.setContentSize(hosting.fittingSize)
        hosting.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(50))
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return nil }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        return rep
    }

    /// The weight of the plain system font that draws exactly the same pixels as `text` at `size`.
    private static func drawnWeight(of text: some View, sample: String, size: CGFloat) async -> Font.Weight? {
        guard let drawn = await pixels(text) else { return nil }
        for weight in [Font.Weight.regular, .medium, .semibold, .bold, .heavy] {
            if let reference = await pixels(Text(sample).font(.system(size: size, weight: weight))), identical(drawn, reference) {
                return weight
            }
        }
        return nil
    }

    private static func checkThemeFontWeight() async {
        let sample = "Session cwd 0123 attached Wg"
        for (style, nsStyle) in [(Font.TextStyle.caption2, NSFont.TextStyle.caption2), (.headline, .headline)] {
            let base = NSFont.preferredFont(forTextStyle: nsStyle).pointSize
            var weights: [Font.Weight?] = []
            for textSize in [ThemeTextSize.standard, .large] {
                let theme = PanelTheme(textSize: textSize)
                weights.append(await drawnWeight(of: Text(sample).themeFont(style).environment(\.panelTheme, theme),
                                                 sample: sample, size: base * textSize.scale))
            }
            check("\(style) text keeps its standard weight at the large text size", weights[0] != nil && weights[0] == weights[1],
                  "standard \(String(describing: weights[0])), large \(String(describing: weights[1]))")
        }
    }

    private static func cornerColor(_ rep: NSBitmapImageRep) -> NSColor? {
        rep.colorAt(x: min(4, rep.pixelsWide - 1), y: min(4, rep.pixelsHigh - 1))?.usingColorSpace(.sRGB)
    }

    private static func isRed(_ color: NSColor?) -> Bool {
        guard let color else { return false }
        return color.redComponent > 0.7 && color.greenComponent < 0.45 && color.blueComponent < 0.35
    }

    private static func checkThemeRender(_ engine: Engine) async {
        let step = Duration.milliseconds(100)
        let store = await themeStore(engine)
        defer { release(store) }

        guard let themed = await PanelRender.rep(of: store, step: step) else { check("the theme fixture renders", false); return }

        let defaultHeight = themed.size.height
        store.theme.textSize = .large
        guard let large = await PanelRender.rep(of: store, step: step) else { check("the large-text panel renders", false); return }
        check("a larger text size makes the rendered panel taller", large.size.height > defaultHeight,
              "default \(defaultHeight), large \(large.size.height)")

        let normal = ReplyText.attributed(ReplyMarkdown.blocks("A reply line."), scale: 1)
        let enlarged = ReplyText.attributed(ReplyMarkdown.blocks("A reply line."), scale: ThemeTextSize.large.scale)
        let normalFont = normal.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let enlargedFont = enlarged.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        check("a larger text size enlarges a reply line's font",
              (enlargedFont?.pointSize ?? 0) > (normalFont?.pointSize ?? 0),
              "\(String(describing: normalFont?.pointSize)) -> \(String(describing: enlargedFont?.pointSize))")

        store.theme.textSize = .standard
        store.theme.density = .compact
        guard let compact = await PanelRender.rep(of: store, step: step) else { check("the compact panel renders", false); return }
        store.theme.density = .roomy
        guard let roomy = await PanelRender.rep(of: store, step: step) else { check("the roomy panel renders", false); return }
        check("compact density renders shorter than roomy", compact.size.height < roomy.size.height,
              "compact \(compact.size.height), roomy \(roomy.size.height)")

        store.theme.density = .standard
        store.theme.background = .translucent
        guard let clear = await PanelRender.rep(of: store, backdrop: .red, step: step) else { check("the translucent panel renders", false); return }
        store.theme.background = .solid
        guard let solid = await PanelRender.rep(of: store, backdrop: .red, step: step) else { check("the solid panel renders", false); return }
        check("a translucent background shows the red backdrop in an empty corner", isRed(cornerColor(clear.rep)),
              "\(String(describing: cornerColor(clear.rep)))")
        check("a solid background covers the red backdrop in an empty corner", !isRed(cornerColor(solid.rep)),
              "\(String(describing: cornerColor(solid.rep)))")
    }

    static func renderTheme(prefix: String, engine: Engine) async {
        var largeRoomy = PanelTheme()
        largeRoomy.accent = .purple
        largeRoomy.textSize = .large
        largeRoomy.density = .roomy
        var smallCompact = PanelTheme()
        smallCompact.accent = .orange
        smallCompact.textSize = .small
        smallCompact.density = .compact

        for (name, theme) in [("theme-default", PanelTheme()), ("theme-large-roomy-purple", largeRoomy), ("theme-small-compact-orange", smallCompact)] {
            let store = await themeStore(engine)
            defer { release(store) }
            store.theme = theme
            for dark in [false, true] {
                guard let (data, size) = await PanelRender.png(of: store, dark: dark) else { continue }
                let file = "\(prefix)-\(name)\(dark ? "-dark" : "").png"
                try? data.write(to: URL(fileURLWithPath: file))
                print("wrote \(file) \(Int(size.width))x\(Int(size.height)) theme \(theme.accent.rawValue)/\(theme.textSize.rawValue)/\(theme.density.rawValue)")
            }
        }
    }
}
