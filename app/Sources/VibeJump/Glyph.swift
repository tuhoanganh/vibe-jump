import AppKit

struct MenuBarLook: Equatable {
    let glyph: IndicatorState
    let title: String

    static func make(cards: [SessionCard], state: LoadState) -> MenuBarLook {
        let glyph = CardStatus.mostUrgent(cards)?.indicator ?? .idle
        if case .failed(_, previous: nil) = state { return MenuBarLook(glyph: glyph, title: "!") }
        let counted = state.snapshot != nil || !cards.isEmpty
        return MenuBarLook(glyph: glyph, title: counted ? "\(cards.count)" : "")
    }

    func attributedTitle(color: NSColor? = nil) -> NSAttributedString {
        var attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)]
        if let color { attributes[.foregroundColor] = color }
        return NSAttributedString(string: title, attributes: attributes)
    }
}

/// The indicator frames as runs of identical pictures, so the menu bar wakes only when the picture changes.
struct GlyphTimeline {
    struct Run {
        let dots: [IndicatorDot]
        let frames: Int
    }

    let entry: [Run]
    let loop: [Run]
    /// The grid columns through the last one any frame lights, so the image ends at the creature's last dot and the count holds still within a state.
    let columns: Int

    init(_ state: IndicatorState, reduceMotion: Bool) {
        if reduceMotion {
            entry = []
            loop = [Run(dots: IndicatorFrame.dots(state, elapsed: Double(IndicatorFrame.restFrame) / IndicatorFrame.fps, reduceMotion: true), frames: 1)]
        } else {
            let hasEntry = IndicatorFrame.entryDuration(state) > 0
            entry = Self.runs(IndicatorFrame.entryFrames(state)) { IndicatorFrame.dots(state, elapsed: $0, reduceMotion: false) }
            loop = Self.runs(IndicatorFrame.loopFrames(state)) { IndicatorFrame.dots(state, elapsed: $0, reduceMotion: hasEntry) }
        }
        columns = ((entry + loop).flatMap(\.dots).map(\.col).max() ?? 0) + 1
    }

    private static func runs(_ count: Int, _ dots: (TimeInterval) -> [IndicatorDot]) -> [Run] {
        var runs: [Run] = []
        for step in 0..<count {
            let frame = dots(Double(step) / IndicatorFrame.fps)
            if let last = runs.last, last.dots == frame {
                runs[runs.count - 1] = Run(dots: frame, frames: last.frames + 1)
            } else {
                runs.append(Run(dots: frame, frames: 1))
            }
        }
        return runs
    }

    /// The dots at a step, and the first later step whose dots differ, or nil when the picture never changes again.
    func frame(at step: Int) -> (dots: [IndicatorDot], next: Int?) {
        let step = max(0, step)
        let entryLength = entry.reduce(0) { $0 + $1.frames }
        let loopLength = loop.reduce(0) { $0 + $1.frames }
        let inEntry = step < entryLength
        var at = inEntry ? 0 : entryLength + (step - entryLength) / loopLength * loopLength
        var shown: [IndicatorDot]?
        // Two loops from the current one always reach the next change when there is one.
        for run in (inEntry ? entry : []) + loop + loop {
            if let shown, run.dots != shown { return (shown, at) }
            if shown == nil, step < at + run.frames { shown = run.dots }
            at += run.frames
        }
        return (shown ?? loop[0].dots, nil)
    }
}

/// Plays the creature in the status item. Idle is a template image, so AppKit draws it in the bar's label color and highlight.
@MainActor
final class MenuBarGlyph {
    private static let height: CGFloat = 16
    private static let pitch: CGFloat = 2
    /// The menu bar crops the grid's top row, which no frame it shows uses, to stay 16 pt tall.
    static let topRow = 1

    private let button: NSButton
    private var reduceMotion: Bool
    private var state: IndicatorState?
    private var timeline: GlyphTimeline?
    private var start: TimeInterval = 0
    private var timer: Timer?
    private var shown: [IndicatorDot]?
    private var images: [[IndicatorDot]: NSImage] = [:]
    private var motionObserver: NSObjectProtocol?

    var nextWake: Date? { timer?.fireDate }

    init(button: NSButton, reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) {
        self.button = button
        self.reduceMotion = reduceMotion
        motionObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setReduceMotion(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) }
        }
    }

    func show(_ state: IndicatorState) {
        guard state != self.state else { return }
        self.state = state
        start = ProcessInfo.processInfo.systemUptime
        timeline = GlyphTimeline(state, reduceMotion: reduceMotion)
        images = [:]
        tick()
    }

    func setReduceMotion(_ on: Bool) {
        guard on != reduceMotion else { return }
        reduceMotion = on
        guard let state else { return }
        timeline = GlyphTimeline(state, reduceMotion: on)
        // The still frame can match a moving one but be narrower, so redraw.
        images = [:]
        shown = nil
        tick()
    }

    private func tick() {
        timer?.invalidate()
        timer = nil
        guard let state, let timeline else { return }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let frame = timeline.frame(at: Int((elapsed * IndicatorFrame.fps + 1e-6).rounded(.down)))
        if frame.dots != shown {
            if images[frame.dots] == nil { images[frame.dots] = Self.image(frame.dots, state: state, columns: timeline.columns) }
            button.image = images[frame.dots]
            shown = frame.dots
        }
        guard let next = frame.next else { return }
        let timer = Timer(timeInterval: max(0.001, Double(next) / IndicatorFrame.fps - elapsed), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = 0.2 / IndicatorFrame.fps
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Draws at the scale and appearance of each context, so the main bar and its copies on other displays each get their own color.
    static func image(_ dots: [IndicatorDot], state: IndicatorState, columns: Int) -> NSImage {
        let size = NSSize(width: CGFloat(columns) * pitch, height: height)
        let image = NSImage(size: size, flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let scale = max(1, context.userSpaceToDeviceSpaceTransform.a.rounded())
            let color = state == .idle ? NSColor.black.cgColor : state.color.usingColorSpace(.sRGB)!.cgColor
            let grid = IndicatorLayerView.image(dots, color: color, pitch: pitch, scale: scale)
            let crop = CGRect(x: 0, y: CGFloat(topRow) * pitch * scale, width: size.width * scale, height: size.height * scale)
            context.draw(grid.cropping(to: crop)!, in: rect)
            return true
        }
        image.isTemplate = state == .idle
        image.accessibilityDescription = "VibeJump"
        return image
    }
}
