import AppKit
import Foundation

extension SelfTest {
    private enum Case: CaseIterable {
        case none, permission, question, waiting, working, thinking, compacting, starting

        var label: String {
            switch self {
            case .none: "no attention"
            case .permission: "permission"
            case .question: "question"
            case .waiting: "waiting"
            case .working: "working, pulses"
            case .thinking: "thinking, pulses"
            case .compacting: "compacting, pulses"
            case .starting: "starting, pulses"
            }
        }

        @MainActor var events: [[HookEventKind]] {
            let prompt = HookEventKind.userPromptSubmit(prompt: "p")
            let ended = [HookEventKind.sessionEnd(reason: "other")]
            switch self {
            case .none: return [ended, [.stop(lastAssistantMessage: nil)]]
            case .permission: return [[.permissionRequest(tool("Bash"), suggestions: [])], [prompt]]
            case .question: return [[.permissionRequest(tool("AskUserQuestion", input: ask("Q?")), suggestions: [])], ended]
            case .waiting: return [[prompt, .notification(message: "m", type: "idle_prompt")], [prompt]]
            case .working: return [[.preToolUse(tool("Bash"))], ended]
            case .thinking: return [[prompt], ended]
            case .compacting: return [[prompt, .preCompact(trigger: "auto")], ended]
            case .starting: return [[.sessionStart(source: "startup")], ended]
            }
        }
    }

    private static func localStore(_ sessions: [[HookEventKind]]) -> SessionStore {
        let store = SessionStore(engine: Engine(path: "/nonexistent/engine"))
        for (index, kinds) in sessions.enumerated() {
            for kind in kinds { store.apply(hook(kind, session: "g\(index)", host: nil, pane: nil, cwd: "/work")) }
        }
        return store
    }

    static func checkGlyph(_ engine: Engine) async {
        checkAttentionPriority()
        checkMenuBarLook()
        await checkMenuBarCount(engine)
        checkGlyphLoader()
    }

    private static func checkAttentionPriority() {
        let prompt = HookEventKind.userPromptSubmit(prompt: "p")
        let permission = HookEventKind.permissionRequest(tool("Bash"), suggestions: [])
        let questionAsk = HookEventKind.permissionRequest(tool("AskUserQuestion", input: ask("Q?")), suggestions: [])
        let waiting: [HookEventKind] = [prompt, .notification(message: "m", type: "idle_prompt")]
        let starting = [HookEventKind.sessionStart(source: "startup")]
        let ended = [HookEventKind.sessionEnd(reason: "other")]
        let done = [HookEventKind.stop(lastAssistantMessage: nil)]
        let working = HookEventKind.preToolUse(tool("Bash"))
        let compacting: [HookEventKind] = [prompt, .preCompact(trigger: "auto")]
        func failed(_ error: String) -> [HookEventKind] { [prompt, .stopFailure(error: error)] }
        let cases: [(String, [[HookEventKind]], CardStatus?)] = [
            ("permission beats question, waiting, working and starting", [[prompt], starting, waiting, [questionAsk], [permission]], .permission(tool: "Bash")),
            ("question beats waiting, working and starting", [[prompt], starting, waiting, [questionAsk]], .question),
            ("waiting beats working and starting", [starting, [prompt], waiting], .waiting),
            ("error beats waiting and everything below", [waiting, failed("server_error"), compacting, [working]], .error("server_error")),
            ("question beats error", [failed("server_error"), [questionAsk]], .question),
            ("waiting beats rate-limited", [failed("rate_limit"), waiting], .waiting),
            ("rate-limited beats compacting and working", [compacting, [working], failed("rate_limit")], .rateLimited),
            ("compacting beats working and thinking", [[prompt], [working], compacting], .compacting),
            ("working beats thinking and starting", [starting, [prompt], [working]], .working),
            ("thinking beats starting", [starting, [prompt]], .thinking),
            ("starting beats ended and done", [ended, done, starting], .starting),
            ("nothing is urgent when every card is ended or done", [ended, done], nil),
            ("nothing is urgent without cards", [], nil),
        ]
        for (name, sessions, expected) in cases {
            let got = CardStatus.mostUrgent(localStore(sessions).cards)
            check("attention: \(name)", got == expected, "\(String(describing: got))")
        }
    }

    private static func checkMenuBarLook() {
        func look(_ test: Case) -> MenuBarLook { MenuBarLook.make(cards: localStore(test.events).cards, state: .idle) }
        check("menu bar look with no attention is a template", look(.none).tint == nil && !look(.none).pulses, "\(look(.none))")
        check("menu bar look for working tints green and pulses", look(.working).tint == CardStatus.working.tint && look(.working).pulses)
        check("menu bar look for thinking tints purple and pulses", look(.thinking).tint == CardStatus.thinking.tint && look(.thinking).pulses)
        check("menu bar look for compacting tints cyan and pulses", look(.compacting).tint == CardStatus.compacting.tint && look(.compacting).pulses)
        check("menu bar look for rate-limited and error does not pulse", !CardStatus.rateLimited.pulses && !CardStatus.error("x").pulses)
        check("menu bar look for starting tints gray and pulses", look(.starting).tint == CardStatus.starting.tint && look(.starting).pulses)
        check("menu bar look for question tints purple and does not pulse", look(.question).tint == CardStatus.question.tint && !look(.question).pulses)
        check("menu bar look for permission tints orange and does not pulse", look(.permission).tint == CardStatus.permission(tool: "x").tint && !look(.permission).pulses)
        check("menu bar look for waiting tints blue and does not pulse", look(.waiting).tint == CardStatus.waiting.tint && !look(.waiting).pulses)
        let failed = MenuBarLook.make(cards: [], state: .failed(message: "boom", previous: nil))
        check("menu bar look shows ! when refresh failed with no snapshot", failed.title == " !" && failed.tint == nil, "\(failed)")
        check("menu bar title is empty before anything is known", MenuBarLook.make(cards: [], state: .idle).title == "")
    }

    private static func checkMenuBarCount(_ engine: Engine) async {
        let local = localStore([[.userPromptSubmit(prompt: "p")], [.sessionStart(source: "startup")], [.sessionEnd(reason: "other")]])
        check("menu bar count includes local cards", MenuBarLook.make(cards: local.cards, state: .idle).title == " 3", MenuBarLook.make(cards: local.cards, state: .idle).title)
        let store = await loadedStore(engine)
        let polled = store.cards.count
        store.apply(hook(.userPromptSubmit(prompt: "p"), session: "local1", host: nil, pane: nil, cwd: "/work"))
        let look = MenuBarLook.make(cards: store.cards, state: store.state)
        check("menu bar count is polled plus local cards", look.title == " \(polled + 1)" && store.cards.count == polled + 1, "\(look.title) polled \(polled)")
    }

    private static func pngData(width: Int, height: Int, alpha: UInt8 = 255) -> Data? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let data = rep.bitmapData else { return nil }
        for i in 0..<(rep.bytesPerRow * height) { data[i] = i % 4 == 3 ? alpha : 0 }
        return rep.representation(using: .png, properties: [:])
    }

    private static func checkGlyphLoader() {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vj-selftest-glyph-\(getpid())", isDirectory: true)
        let icon = dir.appendingPathComponent("menubar-icon", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        check("glyph loader returns nil when the folder is missing", Glyph.load(from: dir) == nil)
        try? FileManager.default.createDirectory(at: icon, withIntermediateDirectories: true)
        try? pngData(width: 10, height: 6)?.write(to: icon.appendingPathComponent("glyph@1x.png"))
        check("glyph loader returns nil when @2x is missing", Glyph.load(from: dir) == nil)
        try? Data("not a png".utf8).write(to: icon.appendingPathComponent("glyph@2x.png"))
        check("glyph loader returns nil when @2x is unreadable", Glyph.load(from: dir) == nil)
        try? pngData(width: 19, height: 12)?.write(to: icon.appendingPathComponent("glyph@2x.png"))
        let image = Glyph.load(from: dir)
        check("glyph loader sizes the image in points from the @1x pixels", image?.size == NSSize(width: 10, height: 6), "\(String(describing: image?.size))")
        check("glyph loader keeps both representations and marks it a template", image?.representations.count == 2 && image?.isTemplate == true)

        guard let image else { return }
        try? pngData(width: 60, height: 40)?.write(to: icon.appendingPathComponent("glyph@1x.png"))
        try? pngData(width: 120, height: 80)?.write(to: icon.appendingPathComponent("glyph@2x.png"))
        let tall = Glyph.load(from: dir)
        check("glyph loader clamps a 60x40 glyph to 16 pt tall and keeps the aspect ratio", tall?.size == NSSize(width: 24, height: 16), "\(String(describing: tall?.size))")
        try? pngData(width: 20, height: 11)?.write(to: icon.appendingPathComponent("glyph@1x.png"))
        try? pngData(width: 40, height: 22)?.write(to: icon.appendingPathComponent("glyph@2x.png"))
        let small = Glyph.load(from: dir)
        check("glyph loader leaves a 20x11 glyph unchanged", small?.size == NSSize(width: 20, height: 11), "\(String(describing: small?.size))")
        let red = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 10, pixelsHigh: 6, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        guard let rep, let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.tinted(red, opacity: 0.5).draw(in: NSRect(x: 0, y: 0, width: 10, height: 6))
        NSGraphicsContext.restoreGraphicsState()
        let pixel = rep.colorAt(x: 5, y: 3)?.usingColorSpace(.sRGB)
        check("tinted glyph takes the color and scales the alpha mask", (pixel?.alphaComponent ?? 0) > 0.4 && (pixel?.alphaComponent ?? 1) < 0.6
              && (pixel?.redComponent ?? 0) > 0.9 && (pixel?.greenComponent ?? 1) < 0.1,
              "\(String(describing: pixel))")
    }

    static func renderMenuBar(prefix: String) {
        Glyph.shared = Glyph.load(from: AppDelegate.supportDir)
        let usingGlyph = Glyph.shared != nil
        let glyph = Glyph.shared ?? NSImage(systemSymbolName: "terminal", accessibilityDescription: nil) ?? NSImage()
        let cell = NSSize(width: 290, height: 30), scale: CGFloat = 2, gap: CGFloat = 8
        let width = cell.width * 2 + gap * 3, height = (cell.height + gap) * CGFloat(Case.allCases.count) + gap
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        rep.size = NSSize(width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: scale, y: scale)
        NSColor(white: 0.5, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        for (row, test) in Case.allCases.enumerated() {
            let look = MenuBarLook.make(cards: localStore(test.events).cards, state: .idle)
            for (column, dark) in [false, true].enumerated() {
                let origin = NSPoint(x: gap + CGFloat(column) * (cell.width + gap), y: height - CGFloat(row + 1) * (cell.height + gap))
                let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
                appearance.performAsCurrentDrawingAppearance {
                    (dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
                    NSRect(origin: origin, size: cell).fill()
                    let ink = dark ? NSColor.white : NSColor.black.withAlphaComponent(0.85)
                    let icon = look.tint == nil ? glyph.tinted(ink) : look.icon(glyph)
                    let size = icon.size
                    icon.draw(in: NSRect(x: origin.x + 10, y: origin.y + (cell.height - size.height) / 2, width: size.width, height: size.height))
                    let title = look.attributedTitle(color: ink)
                    title.draw(at: NSPoint(x: origin.x + 10 + size.width, y: origin.y + (cell.height - title.size().height) / 2))
                    if let reference = NSImage(systemSymbolName: "terminal", accessibilityDescription: nil) {
                        reference.tinted(ink).draw(in: NSRect(x: origin.x + 130, y: origin.y + (cell.height - 14) / 2, width: 18, height: 14))
                    }
                    let note = NSAttributedString(string: test.label, attributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: ink.withAlphaComponent(0.6)])
                    note.draw(at: NSPoint(x: origin.x + cell.width - note.size().width - 10, y: origin.y + (cell.height - note.size().height) / 2))
                }
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        let file = "\(prefix)-menubar.png"
        try? data.write(to: URL(fileURLWithPath: file))
        print("wrote \(file) \(Int(width))x\(Int(height)) \(usingGlyph ? "glyph" : "fallback symbol")")
    }
}
