import AppKit
import SwiftUI

@MainActor
enum SettingsRender {
    struct Shot {
        let window: NSWindow
        /// The content view alone, so an undrawn strip shows up as transparent pixels.
        let content: NSBitmapImageRep
        /// The whole window, titlebar buttons included.
        let frame: NSBitmapImageRep
    }

    /// `omniRoute` answers the usage fetch, so the Usage pane shows accounts; without it the pane is not set up.
    static func shot(defaults: UserDefaults, settingsFile: URL, dark: Bool = false, omniRoute: Data? = nil,
                     accountHover: String? = nil, scrollToEnd: Bool = false, hotkey: HotkeyManager? = nil,
                     connectedHosts: [String]? = nil, telegramSecrets: SecretStore? = nil, telegramPins: [TelegramPin] = [],
                     telegramSupport: URL? = nil, remote: RemoteRender = RemoteRender(), remoteSheet: RemoteHostEditor? = nil,
                     step: Duration = .milliseconds(150)) async -> Shot? {
        let engine = Engine.resolve()
        let store = SessionStore(engine: engine, defaults: defaults)
        if omniRoute != nil { defaults.set(true, forKey: RouterUsagePoller.savedKey) }
        let router = RouterUsagePoller(defaults: defaults, readKey: { _ in omniRoute == nil ? nil : "render-key" },
                                       fetch: { _ in (200, omniRoute ?? Data()) }, onReport: { store.applyRouterReport($0) })
        let telegram = TelegramSettings(defaults: defaults, secrets: telegramSecrets ?? EphemeralSecrets())
        if let telegramSupport { telegram.storePins(in: telegramSupport) }
        telegramPins.forEach(telegram.pin)
        let remoteMachines = RemoteMachinesModel(store: remote.store, engine: engine, source: remote.source, refresh: {}, telegram: telegram)
        remoteMachines.seedKnown(remote.fixture?.known ?? [:])
        let window = SettingsView.makeWindow(
            SettingsView(hotkey: hotkey ?? HotkeyManager(defaults: defaults), store: store, enginePath: engine.path, eventLog: HookEventLog(),
                         defaults: defaults, router: router, telegram: telegram, remoteMachines: remoteMachines,
                         useNewPort: {}, settingsFile: settingsFile, accountHover: accountHover, connectedHostsFixture: connectedHosts,
                         remoteFixture: remote.fixture, remoteSheet: remoteSheet)
                // An offscreen window never becomes key, so draw what a key window shows.
                .environment(\.controlActiveState, .key))
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        guard let content = window.contentView, let frameView = content.superview else { return nil }
        for _ in 0..<3 {
            frameView.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: step)
        }
        frameView.layoutSubtreeIfNeeded()
        if scrollToEnd, let scroller = detailScrollView(in: content), let document = scroller.documentView {
            let end = max(0, document.frame.height - scroller.contentView.bounds.height)
            scroller.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? end : 0))
            scroller.reflectScrolledClipView(scroller.contentView)
            try? await Task.sleep(for: step)
            frameView.layoutSubtreeIfNeeded()
        }
        guard let contentRep = cache(content), let frameRep = cache(frameView) else { return nil }
        return Shot(window: window, content: contentRep, frame: frameRep)
    }

    /// The components fixture at the same 720x680 window the panes use.
    static func shotComponents(dark: Bool, step: Duration = .milliseconds(150)) async -> Shot? {
        let window = SettingsView.makeWindow(SettingsComponentsFixture())
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        guard let content = window.contentView, let frameView = content.superview else { return nil }
        for _ in 0..<3 {
            frameView.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: step)
        }
        frameView.layoutSubtreeIfNeeded()
        guard let contentRep = cache(content), let frameRep = cache(frameView) else { return nil }
        return Shot(window: window, content: contentRep, frame: frameRep)
    }

    /// The detail form's scroll view: the one right of the sidebar.
    static func detailScrollView(in view: NSView) -> NSScrollView? {
        var found: [NSScrollView] = []
        func walk(_ v: NSView) {
            if let scroll = v as? NSScrollView { found.append(scroll) }
            v.subviews.forEach(walk)
        }
        walk(view)
        return found.filter { $0.convert($0.bounds, to: nil).minX > 150 }.max { $0.bounds.height < $1.bounds.height }
    }

    private static func cache(_ view: NSView) -> NSBitmapImageRep? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2), pixelsHigh: Int(view.bounds.height * 2),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }
}

extension SelfTest {
    static func checkSettings() async {
        let titles = SettingsPane.allCases.map(\.title)
        check("every settings pane has a title and an SF Symbol",
              SettingsPane.allCases.allSatisfy { !$0.title.isEmpty && NSImage(systemSymbolName: $0.symbol, accessibilityDescription: nil) != nil },
              "\(SettingsPane.allCases.map { "\($0.title)/\($0.symbol)" })")
        let expectedSymbols = ["gearshape.fill", "paintbrush.fill", "rectangle.stack.fill", "bell.badge.fill", "keyboard.fill",
                               "terminal.fill", "server.rack", "paperplane.fill", "gauge.with.dots.needle.67percent", "info.circle.fill"]
        check("the ten pane symbols are the filled forms and each resolves",
              SettingsPane.allCases.map(\.symbol) == expectedSymbols
                  && expectedSymbols.allSatisfy { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil },
              "\(SettingsPane.allCases.map(\.symbol))")
        check("the settings window is 720x680", SettingsView.size == CGSize(width: 720, height: 680))
        check("every sidebar group holds at least one pane",
              SettingsPaneGroup.allCases.allSatisfy { !SettingsPane.panes(in: $0).isEmpty })
        check("the sidebar lists every pane once, General first",
              SettingsPaneGroup.allCases.flatMap(SettingsPane.panes(in:)).map(\.title) == titles && titles.first == "General",
              "\(SettingsPaneGroup.allCases.flatMap { SettingsPane.panes(in: $0) }.map(\.rawValue))")

        for status in SettingsStatus.allCases {
            check("the \(status.word) status maps to a resolving symbol and a non-empty word",
                  !status.word.isEmpty && NSImage(systemSymbolName: status.symbol, accessibilityDescription: nil) != nil,
                  status.symbol)
        }

        await checkComponentsAccessibility()

        let defaults = SelfTestDefaults.make("settings").defaults
        check("a missing stored pane falls back to General", SettingsPane.stored(in: defaults) == .general)
        SettingsPane.usage.store(in: defaults)
        check("a stored pane round-trips", SettingsPane.stored(in: defaults) == .usage)
        defaults.set("summary", forKey: SettingsPane.defaultsKey)
        check("an unknown stored pane falls back to General", SettingsPane.stored(in: defaults) == .general)

        let settingsFile = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vj-selftest-settings-\(getpid()).json")
        var rendered: [(SettingsPane, NSBitmapImageRep)] = []
        for pane in SettingsPane.allCases {
            let paneDefaults = SelfTestDefaults.make("settings.\(pane.rawValue)").defaults
            pane.store(in: paneDefaults)
            guard let shot = await SettingsRender.shot(defaults: paneDefaults, settingsFile: settingsFile, step: .milliseconds(60)) else {
                check("the \(pane.title) pane renders", false, "no bitmap")
                continue
            }
            let window = shot.window.frame.size, content = shot.window.contentView?.frame.size ?? .zero
            check("the \(pane.title) pane's window is the fixed size and its content covers it",
                  window == SettingsView.size && content == SettingsView.size,
                  "window \(Int(window.width))x\(Int(window.height)), content \(Int(content.width))x\(Int(content.height))")
            let blank = undrawnBottomRows(shot.content)
            check("the \(pane.title) pane draws down to the window's bottom edge", blank == 0, "\(blank) undrawn rows at the bottom")
            let colors = distinctColors(shot.content)
            check("the \(pane.title) pane draws its form", colors >= 6, "\(colors) sampled colors")
            rendered.append((pane, shot.content))
        }

        var collisions: [String] = []
        for i in rendered.indices {
            for j in rendered.indices where j > i {
                if identical(rendered[i].1, rendered[j].1) { collisions.append("\(rendered[i].0.title)=\(rendered[j].0.title)") }
            }
        }
        check("the stored pane selects a different form in each pane", rendered.count == SettingsPane.allCases.count && collisions.isEmpty,
              "\(collisions)")

        let darkDefaults = SelfTestDefaults.make("settings.dark").defaults
        for pane in [SettingsPane.general, .appearance, .sessions, .notifications, .shortcuts, .claudeCode, .about] {
            pane.store(in: darkDefaults)
            if let shot = await SettingsRender.shot(defaults: darkDefaults, settingsFile: settingsFile, dark: true, step: .milliseconds(60)) {
                check("the \(pane.title) pane renders in dark mode", distinctColors(shot.content) >= 6)
            } else {
                check("the \(pane.title) pane renders in dark mode", false, "no bitmap")
            }
        }

        await checkAllowedIdsField(settingsFile: settingsFile)
        await checkRenderSuiteCleanup()
    }

    /// One node of the hosting view's accessibility tree. SwiftUI's nodes answer the accessibility
    /// selectors without declaring the protocol, so they are read by key.
    private struct AXNode {
        let role: String
        let label: String
        let value: String
        let object: NSObject
    }

    /// Every node under `root`, depth first.
    private static func accessibilityNodes(under root: NSObject) -> [AXNode] {
        func read(_ object: NSObject, _ key: String) -> Any? {
            object.responds(to: NSSelectorFromString(key)) ? object.value(forKey: key) : nil
        }
        let children = (read(root, "accessibilityChildren") as? [Any])?.compactMap { $0 as? NSObject } ?? []
        return children.flatMap { child in
            [AXNode(role: read(child, "accessibilityRole") as? String ?? "",
                    label: read(child, "accessibilityLabel") as? String ?? "",
                    value: read(child, "accessibilityValue") as? String ?? "", object: child)] + accessibilityNodes(under: child)
        }
    }

    /// An offscreen window builds no accessibility tree until an assistive client asks, so ask the way
    /// one does: order the window in at zero alpha and read the app's role through the AX API. The read
    /// goes off the main thread, because AppKit answers it there.
    private static func checkComponentsAccessibility() async {
        guard let shot = await SettingsRender.shotComponents(dark: false, step: .milliseconds(60)),
              let content = shot.window.contentView else {
            check("the components fixture renders for the accessibility walk", false, "no window")
            return
        }
        shot.window.alphaValue = 0
        shot.window.ignoresMouseEvents = true
        shot.window.orderFrontRegardless()
        defer { shot.window.orderOut(nil) }
        let asked = await Task.detached { () -> Int32 in
            var role: CFTypeRef?
            return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &role).rawValue
        }.value
        try? await Task.sleep(for: .milliseconds(300))
        let nodes = accessibilityNodes(under: content)
        let buttons = nodes.filter { $0.role == NSAccessibility.Role.button.rawValue }
        let named = ["Add Machine…", "A closed disclosure", "Add a machine"]
        let found = named.map { name in buttons.filter { $0.label == name } }
        check("the fixture's add row, disclosure header, and icon button each expose one labeled button",
              found.allSatisfy { $0.count == 1 },
              "\(found.map { $0.count }) of \(buttons.count) buttons, \(nodes.count) nodes, AX read \(asked), trusted \(AXIsProcessTrusted())")
        let unnamed = buttons.filter { $0.label.isEmpty }
        check("no button in the fixture's accessibility tree has an empty label", !buttons.isEmpty && unnamed.isEmpty,
              "\(unnamed.count) unnamed of \(buttons.count)")
        check("the closed disclosure header reports collapsed", found[1].first?.value == "collapsed",
              "\(found[1].first?.value ?? "none")")
        if let header = found[1].first, header.object.responds(to: NSSelectorFromString("accessibilityPerformPress")) {
            _ = header.object.perform(NSSelectorFromString("accessibilityPerformPress"))
            try? await Task.sleep(for: .milliseconds(300))
            let after = accessibilityNodes(under: content).first { $0.label == "A closed disclosure" }
            check("pressing the disclosure header opens it and it reports expanded", after?.value == "expanded",
                  "\(after?.value ?? "none")")
        } else {
            check("the disclosure header can be pressed", false, "no accessibilityPerformPress")
        }
    }

    private static func checkRenderSuiteCleanup() async {
        let (defaults, suite) = SelfTestDefaults.make("settings.cleanup")
        defaults.set("x", forKey: "probe")
        defaults.synchronize()
        let plist = SelfTestDefaults.plist(suite)
        check("a test suite writes a plist while it is in use", FileManager.default.fileExists(atPath: plist.path))
        await SelfTestDefaults.remove([suite])
        check("a test suite leaves no plist behind after cleanup", !FileManager.default.fileExists(atPath: plist.path), plist.lastPathComponent)
    }

    private static func checkAllowedIdsField(settingsFile: URL) async {
        let defaults = SelfTestDefaults.make("settings.allowed").defaults
        SettingsPane.telegram.store(in: defaults)
        defaults.set(true, forKey: TelegramSettings.enabledKey)
        defaults.set("-1005617049053", forKey: TelegramSettings.chatIdKey)
        let secrets = EphemeralSecrets([TelegramSettings.localAccount: "render"])
        guard let shot = await SettingsRender.shot(defaults: defaults, settingsFile: settingsFile, connectedHosts: [],
                                                   telegramSecrets: secrets, step: .milliseconds(60)),
              let content = shot.window.contentView else {
            check("the allowed-ids field renders", false, "no window")
            return
        }
        var fields: [NSTextField] = []
        func walk(_ view: NSView) {
            if let field = view as? NSTextField, field.isEditable, !(field is NSSecureTextField) { fields.append(field) }
            view.subviews.forEach(walk)
        }
        walk(content)
        guard let field = fields.first(where: { $0.stringValue.isEmpty }),
              shot.window.makeFirstResponder(field), let editor = field.currentEditor() as? NSTextView else {
            check("the allowed-ids field takes focus", false, "\(fields.map(\.stringValue))")
            return
        }
        var saved: [String] = []
        for character in "263847120, 42" {
            editor.insertText(String(character), replacementRange: editor.selectedRange())
            try? await Task.sleep(for: .milliseconds(10))
            saved.append(defaults.string(forKey: TelegramSettings.allowedKey) ?? "")
        }
        check("the allowed-ids field saves each keystroke while it has focus",
              saved.first == "2" && saved.last == "263847120, 42" && field.currentEditor() != nil, "\(saved)")
        check("a typed id with a comma and a space parses",
              TelegramSettings(defaults: defaults, secrets: secrets).allowlist == TelegramAllowlist([.id(263847120), .id(42)]))
    }

    static func renderSettings(into directory: String) async -> Int32 {
        let defaults = SelfTestDefaults.make("render.settings").defaults
        let result = await renderSettings(into: directory, defaults: defaults)
        await SelfTestDefaults.cleanup()
        return result
    }

    private static func renderSettings(into directory: String, defaults: UserDefaults) async -> Int32 {
        let dir = URL(fileURLWithPath: directory, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let settingsFile = AppDelegate.supportDir.appendingPathComponent("render-settings.json")
        let telegramHosts = ["juniper@10.98.99.100", "build@10.98.99.101"]
        let telegramSecrets = EphemeralSecrets([
            TelegramSettings.localAccount: "render",
            TelegramSettings.remoteAccount(telegramHosts[0]): "render",
        ])
        defaults.set("-1005617049053", forKey: TelegramSettings.chatIdKey)
        defaults.set("263847120", forKey: TelegramSettings.allowedKey)
        defaults.set(true, forKey: TelegramSettings.enabledKey)
        defaults.set([telegramHosts[0]], forKey: TelegramSettings.remoteHostsKey)

        for pane in SettingsPane.allCases {
            pane.store(in: defaults)
            let isTelegram = pane == .telegram
            for dark in [false, true] {
                guard let shot = await SettingsRender.shot(defaults: defaults, settingsFile: settingsFile, dark: dark,
                                                           connectedHosts: isTelegram ? telegramHosts : nil,
                                                           telegramSecrets: isTelegram ? telegramSecrets : nil,
                                                           remote: pane == .remoteMachines ? .fixture() : RemoteRender()),
                      let data = shot.frame.representation(using: .png, properties: [:]) else { continue }
                let name = "render-settings-\(pane.rawValue)\(dark ? "-dark" : "").png"
                try? data.write(to: dir.appendingPathComponent(name))
                let size = shot.window.frame.size
                print("wrote \(name) \(Int(size.width))x\(Int(size.height)), \(undrawnBottomRows(shot.content)) undrawn bottom rows")
            }
        }

        await renderRemoteMachineVariants(into: dir, defaults: defaults, settingsFile: settingsFile)
        await renderRemoteSheets(into: dir, defaults: defaults, settingsFile: settingsFile)

        for dark in [false, true] {
            guard let shot = await SettingsRender.shotComponents(dark: dark, step: .milliseconds(60)),
                  let data = shot.frame.representation(using: .png, properties: [:]) else { continue }
            let name = "render-settings-components\(dark ? "-dark" : "").png"
            try? data.write(to: dir.appendingPathComponent(name))
            let size = shot.window.frame.size
            print("wrote \(name) \(Int(size.width))x\(Int(size.height)), \(undrawnBottomRows(shot.content)) undrawn bottom rows")
        }

        SettingsPane.telegram.store(in: defaults)
        defaults.set([String](), forKey: TelegramSettings.remoteHostsKey)
        if let shot = await SettingsRender.shot(defaults: defaults, settingsFile: settingsFile, connectedHosts: [], telegramSecrets: telegramSecrets),
           let data = shot.frame.representation(using: .png, properties: [:]) {
            try? data.write(to: dir.appendingPathComponent("render-settings-telegram-empty.png"))
            print("wrote render-settings-telegram-empty.png")
        }

        defaults.set("", forKey: TelegramSettings.allowedKey)
        if let shot = await SettingsRender.shot(defaults: defaults, settingsFile: settingsFile, connectedHosts: [], telegramSecrets: telegramSecrets),
           let data = shot.frame.representation(using: .png, properties: [:]) {
            try? data.write(to: dir.appendingPathComponent("render-settings-telegram-no-allowed.png"))
            print("wrote render-settings-telegram-no-allowed.png")
        }

        defaults.set("263847120, @tuhoang0, @teammate_x", forKey: TelegramSettings.allowedKey)
        if let shot = await SettingsRender.shot(defaults: defaults, settingsFile: settingsFile, connectedHosts: [], telegramSecrets: telegramSecrets,
                                                telegramPins: [TelegramPin(username: "tuhoang0", userId: 263847120)]),
           let data = shot.frame.representation(using: .png, properties: [:]) {
            try? data.write(to: dir.appendingPathComponent("render-settings-telegram-pins.png"))
            print("wrote render-settings-telegram-pins.png")
        }

        let badSupport = dir.appendingPathComponent("telegram-support-bad")
        try? FileManager.default.createDirectory(at: badSupport, withIntermediateDirectories: true)
        try? Data("{not json".utf8).write(to: badSupport.appendingPathComponent(TelegramPinFile.fileName))
        defaults.set("263847120, @tuhoang0", forKey: TelegramSettings.allowedKey)
        if let shot = await SettingsRender.shot(defaults: defaults, settingsFile: settingsFile, connectedHosts: [],
                                                telegramSecrets: telegramSecrets, telegramSupport: badSupport),
           let data = shot.frame.representation(using: .png, properties: [:]) {
            try? data.write(to: dir.appendingPathComponent("render-settings-telegram-pins-unreadable.png"))
            print("wrote render-settings-telegram-pins-unreadable.png")
        }

        SettingsPane.shortcuts.store(in: defaults)
        for dark in [false, true] {
            guard let shot = await SettingsRender.shot(defaults: defaults, settingsFile: settingsFile, dark: dark, hotkey: shortcutsFixture(defaults)),
                  let data = shot.frame.representation(using: .png, properties: [:]) else { continue }
            let name = "render-settings-shortcuts-mixed\(dark ? "-dark" : "").png"
            try? data.write(to: dir.appendingPathComponent(name))
            print("wrote \(name)")
        }

        let now = Date()
        SettingsPane.usage.store(in: defaults)
        for (end, dark) in [(false, false), (false, true), (true, false), (true, true)] {
            RouterFixture.labels.save(to: defaults)
            RouterFixture.roster(now: now).save(to: defaults)
            guard let shot = await SettingsRender.shot(defaults: defaults, settingsFile: settingsFile, dark: dark, omniRoute: RouterFixture.multi(now: now),
                                                       accountHover: end ? nil : RouterFixture.pro, scrollToEnd: end),
                  let data = shot.frame.representation(using: .png, properties: [:]) else { continue }
            let name = "render-settings-usage-accounts\(end ? "-end" : "")\(dark ? "-dark" : "").png"
            try? data.write(to: dir.appendingPathComponent(name))
            print("wrote \(name)")
        }

        RouterFixture.pins.save(to: defaults)
        AccountUse(accounts: RouterFixture.lastUsed(now: now).mapValues { AccountUse.Memory(readings: [:], lastUsedAt: $0) }).save(to: defaults)
        for dark in [false, true] {
            RouterFixture.roster(now: now).save(to: defaults)
            guard let shot = await SettingsRender.shot(defaults: defaults, settingsFile: settingsFile, dark: dark, omniRoute: RouterFixture.multi(now: now)),
                  let data = shot.frame.representation(using: .png, properties: [:]) else { continue }
            let name = "render-settings-usage-sections\(dark ? "-dark" : "").png"
            try? data.write(to: dir.appendingPathComponent(name))
            print("wrote \(name)")
        }
        return 0
    }

    private static func identical(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> Bool {
        guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh, a.bytesPerRow == b.bytesPerRow,
              let da = a.bitmapData, let db = b.bitmapData else { return false }
        return memcmp(da, db, a.bytesPerRow * a.pixelsHigh) == 0
    }

    private static func undrawnBottomRows(_ rep: NSBitmapImageRep) -> Int {
        var rows = 0
        for y in stride(from: rep.pixelsHigh - 1, through: 0, by: -1) {
            let undrawn = stride(from: 0, to: rep.pixelsWide, by: max(1, rep.pixelsWide / 40)).allSatisfy {
                (rep.colorAt(x: $0, y: y)?.alphaComponent ?? 0) < 0.5
            }
            guard undrawn else { break }
            rows += 1
        }
        return rows
    }

    private static func distinctColors(_ rep: NSBitmapImageRep) -> Int {
        var seen = Set<String>()
        let stepX = max(1, rep.pixelsWide / 60)
        let stepY = max(1, rep.pixelsHigh / 45)
        for y in stride(from: 0, to: rep.pixelsHigh, by: stepY) {
            for x in stride(from: 0, to: rep.pixelsWide, by: stepX) {
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                seen.insert("\(Int(color.redComponent * 255)),\(Int(color.greenComponent * 255)),\(Int(color.blueComponent * 255))")
            }
        }
        return seen.count
    }
}
