import AppKit
import Foundation

extension SelfTest {
    private enum Case: CaseIterable {
        case none, permission, question, waiting, error, compacting, working, thinking, starting

        var glyph: IndicatorState {
            switch self {
            case .none, .starting: .idle
            case .permission, .question, .waiting: .waiting
            case .error: .error
            case .compacting: .compacting
            case .working: .working
            case .thinking: .thinking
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
            case .error: return [[prompt, .stopFailure(error: "server_error")], [prompt]]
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
        checkGlyphTimeline()
        checkGlyphImage()
        await checkMenuBarGlyph()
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
        for test in Case.allCases {
            let look = MenuBarLook.make(cards: localStore(test.events).cards, state: .idle)
            check("menu bar shows the \(test.glyph) creature for \(test)", look.glyph == test.glyph, "\(look)")
        }
        let failed = MenuBarLook.make(cards: [], state: .failed(message: "boom", previous: nil))
        check("menu bar look shows ! and the idle creature when refresh failed with no snapshot", failed.title == " !" && failed.glyph == .idle, "\(failed)")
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

    private static func everyFrame(_ timeline: GlyphTimeline) -> [[IndicatorDot]] {
        (timeline.entry + timeline.loop).map(\.dots)
    }

    private static func checkGlyphTimeline() {
        for state in IndicatorState.allCases where IndicatorFrame.entryDuration(state) == 0 {
            let timeline = GlyphTimeline(state, reduceMotion: false)
            let span = 2 * IndicatorFrame.loopFrames(state)
            check("menu bar \(state) plays the panel frames across the loop wrap", (0..<span).allSatisfy {
                timeline.frame(at: $0).dots == IndicatorFrame.dots(state, elapsed: Double($0) / IndicatorFrame.fps, reduceMotion: false)
            })
        }
        for state in [IndicatorState.done, .error] {
            let timeline = GlyphTimeline(state, reduceMotion: false)
            let entry = IndicatorFrame.entryFrames(state)
            check("menu bar \(state) plays its entry once, then loops at rest", (0..<entry).allSatisfy {
                timeline.frame(at: $0).dots == IndicatorFrame.dots(state, elapsed: Double($0) / IndicatorFrame.fps, reduceMotion: false)
            } && (0..<IndicatorFrame.loopFrames(state) * 2).allSatisfy {
                timeline.frame(at: entry + $0).dots == IndicatorFrame.dots(state, elapsed: Double($0) / IndicatorFrame.fps, reduceMotion: true)
            })
        }

        let idle = GlyphTimeline(.idle, reduceMotion: false)
        var wakes: [Int] = []
        var step = 0
        while wakes.count < 4, let next = idle.frame(at: step).next { wakes.append(next); step = next }
        check("idle wakes only when a z appears or leaves, never at the loop wrap", wakes == [12, 48, 84, 108], "\(wakes)")
        let working = GlyphTimeline(.working, reduceMotion: false)
        check("working wakes every frame", (0..<30).allSatisfy { working.frame(at: $0).next == $0 + 1 })
        check("a wake always changes the picture", IndicatorState.allCases.allSatisfy { state in
            let timeline = GlyphTimeline(state, reduceMotion: false)
            return (0..<200).allSatisfy { step in timeline.frame(at: step).next.map { timeline.frame(at: $0).dots != timeline.frame(at: step).dots } ?? true }
        })

        for state in IndicatorState.allCases {
            let still = GlyphTimeline(state, reduceMotion: true)
            let rest = IndicatorFrame.dots(state, elapsed: Double(IndicatorFrame.restFrame) / IndicatorFrame.fps, reduceMotion: true)
            check("reduce motion holds \(state) on its rest frame with no wake", [0, 1, 7, 500].allSatisfy { still.frame(at: $0).dots == rest && still.frame(at: $0).next == nil })
        }

        let shown = Set(Case.allCases.map(\.glyph))
        let frames = shown.flatMap { [GlyphTimeline($0, reduceMotion: false), GlyphTimeline($0, reduceMotion: true)] }.flatMap(everyFrame)
        check("every frame the menu bar can show fits the 16 pt crop", frames.allSatisfy { $0.allSatisfy { (MenuBarGlyph.topRow..<IndicatorFrame.rows).contains($0.row) && (0..<IndicatorFrame.cols).contains($0.col) } })
    }

    /// Draws the image at 2x into an sRGB bitmap the way a menu bar of that appearance would, and returns its RGBA bytes.
    private static func drawn(_ image: NSImage?, dark: Bool = false) -> [UInt8]? {
        guard let image else { return nil }
        let size = MenuBarGlyph.size
        let context = CGContext(data: nil, width: Int(size.width) * 2, height: Int(size.height) * 2, bitsPerComponent: 8, bytesPerRow: Int(size.width) * 8,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.scaleBy(x: 2, y: 2)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance { image.draw(in: NSRect(origin: .zero, size: size)) }
        NSGraphicsContext.restoreGraphicsState()
        return context.data.map { [UInt8](UnsafeBufferPointer(start: $0.assumingMemoryBound(to: UInt8.self), count: context.bytesPerRow * context.height)) }
    }

    private static func litPixels(_ image: NSImage?) -> Int {
        guard let bytes = drawn(image) else { return -1 }
        return stride(from: 3, to: bytes.count, by: 4).filter { bytes[$0] > 0 }.count
    }

    private static func opaqueColor(_ image: NSImage?, dark: Bool = false) -> [Int]? {
        guard let bytes = drawn(image, dark: dark) else { return nil }
        return stride(from: 0, to: bytes.count - 3, by: 4).first { bytes[$0 + 3] == 255 }.map { bytes[$0..<$0 + 3].map(Int.init) }
    }

    private static func expected(_ state: IndicatorState, dark: Bool) -> [Int] {
        var out: [Int] = []
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            let c = state.color.usingColorSpace(.sRGB)!
            out = [c.redComponent, c.greenComponent, c.blueComponent].map { Int(($0 * 255).rounded()) }
        }
        return out
    }

    private static func checkGlyphImage() {
        let dots = GlyphTimeline(.waiting, reduceMotion: false).frame(at: 0).dots
        let image = MenuBarGlyph.image(dots, state: .waiting)
        check("menu bar creature is 28 by 16 pt", image.size == MenuBarGlyph.size && MenuBarGlyph.size.height <= 16, "\(image.size)")
        let crisp = Set(Case.allCases.map(\.glyph)).allSatisfy { state in
            everyFrame(GlyphTimeline(state, reduceMotion: false)).prefix(40).allSatisfy { litPixels(MenuBarGlyph.image($0, state: state)) == 9 * $0.count }
        }
        check("every dot the menu bar can show is a whole 3 by 3 pixel block", crisp)
    }

    private static func checkMenuBarGlyph() async {
        let button = NSButton()
        button.appearance = NSAppearance(named: .aqua)
        let glyph = MenuBarGlyph(button: button, reduceMotion: false)
        glyph.show(.idle)
        let idleWake = glyph.nextWake?.timeIntervalSinceNow ?? -1
        check("idle creature is a template image", button.image?.isTemplate == true && button.image?.size == MenuBarGlyph.size)
        check("idle sleeps about 1 s until its first z", idleWake > 0.8 && idleWake <= 1.05, "\(idleWake)")

        glyph.show(.working)
        let first = button.image
        check("working creature is drawn in the working color, not as a template", first?.isTemplate == false && opaqueColor(first) == expected(.working, dark: false),
              "\(String(describing: opaqueColor(first))) \(expected(.working, dark: false))")
        check("the same working image draws the dark working color on a dark bar", opaqueColor(first, dark: true) == expected(.working, dark: true),
              "\(String(describing: opaqueColor(first, dark: true))) \(expected(.working, dark: true))")
        check("working wakes within one frame", (glyph.nextWake?.timeIntervalSinceNow ?? 1) <= 1 / IndicatorFrame.fps + 0.01)
        glyph.show(.working)
        check("showing the same state again keeps the image", button.image === first)
        try? await Task.sleep(for: .milliseconds(300))
        check("working creature advances on its own", button.image !== first && button.image?.isTemplate == false)

        glyph.setReduceMotion(true)
        let still = button.image
        let rest = GlyphTimeline(.working, reduceMotion: true).frame(at: 0).dots
        check("reduce motion stops the timer", glyph.nextWake == nil)
        check("reduce motion shows the rest frame", drawn(still) != nil && drawn(still) == drawn(MenuBarGlyph.image(rest, state: .working)))
        try? await Task.sleep(for: .milliseconds(300))
        check("reduce motion holds the same image", button.image === still)
        glyph.show(.error)
        check("reduce motion shows a new state with no timer", glyph.nextWake == nil && button.image !== still && button.image?.isTemplate == false)
        glyph.setReduceMotion(false)
        check("turning reduce motion off resumes the animation", glyph.nextWake != nil)
        glyph.show(.idle)
    }

    static func renderMenuBar(prefix: String) {
        let bar = NSSize(width: 230, height: 22), scale: CGFloat = 2, gap: CGFloat = 8
        let width = bar.width * 2 + gap * 3, height = (bar.height + gap) * CGFloat(Case.allCases.count) + gap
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
            let dots = GlyphTimeline(look.glyph, reduceMotion: true).frame(at: 0).dots
            for (column, dark) in [false, true].enumerated() {
                let origin = NSPoint(x: gap + CGFloat(column) * (bar.width + gap), y: height - CGFloat(row + 1) * (bar.height + gap))
                NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
                    (dark ? NSColor(white: 0.11, alpha: 1) : NSColor(white: 0.965, alpha: 1)).setFill()
                    NSRect(origin: origin, size: bar).fill()
                    let ink = dark ? NSColor.white.withAlphaComponent(0.88) : NSColor.black.withAlphaComponent(0.85)
                    let icon = MenuBarGlyph.image(dots, state: look.glyph)
                    let slot = NSRect(x: origin.x + 8, y: origin.y + (bar.height - icon.size.height) / 2, width: icon.size.width, height: icon.size.height)
                    // The menu bar inks a template image in its label color, so idle gets the same ink here.
                    NSGraphicsContext.current?.cgContext.beginTransparencyLayer(in: slot, auxiliaryInfo: nil)
                    icon.draw(in: slot)
                    if icon.isTemplate { ink.setFill(); slot.fill(using: .sourceIn) }
                    NSGraphicsContext.current?.cgContext.endTransparencyLayer()
                    let title = look.attributedTitle(color: ink)
                    title.draw(at: NSPoint(x: slot.maxX, y: origin.y + (bar.height - title.size().height) / 2))
                    let note = NSAttributedString(string: "\(test) · \(look.glyph)", attributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: ink.withAlphaComponent(0.6)])
                    note.draw(at: NSPoint(x: origin.x + bar.width - note.size().width - 8, y: origin.y + (bar.height - note.size().height) / 2))
                }
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        let file = "\(prefix)-menubar.png"
        try? data.write(to: URL(fileURLWithPath: file))
        print("wrote \(file) \(Int(width))x\(Int(height))")
    }
}
