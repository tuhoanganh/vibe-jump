import AppKit
import SwiftUI

enum IndicatorState: CaseIterable, Equatable {
    case idle, thinking, working, waiting, done, error, compacting

    var color: NSColor {
        switch self {
        case .idle: .systemGray
        case .thinking: .systemPurple
        case .working: .systemBlue
        case .waiting: Self.amber
        case .done: .systemGreen
        case .error: .systemRed
        case .compacting: .systemCyan
        }
    }

    private static let amber = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 1.00, green: 0.75, blue: 0.16, alpha: 1)
            : NSColor(srgbRed: 0.93, green: 0.60, blue: 0.00, alpha: 1)
    }
}

extension CardStatus {
    var indicator: IndicatorState {
        switch self {
        case .starting, .idle, .ended, .unknown: .idle
        case .working: .working
        case .thinking: .thinking
        case .compacting, .rateLimited: .compacting
        case .error: .error
        case .waiting, .permission, .question: .waiting
        case .done: .done
        }
    }
}

struct IndicatorDot: Hashable {
    let col: Int
    let row: Int
    let alpha: Double
}

enum Eyes {
    case center, left, right, closed, asleep

    var holes: [Int] {
        switch self {
        case .center: [2, 4]
        case .left: [1, 3]
        case .right: [3, 5]
        case .closed: []
        case .asleep: [1, 2, 4, 5]
        }
    }

    static func cycle(_ frame: Int) -> Eyes {
        switch frame % IndicatorFrame.eyeCycle {
        case 0..<2: .closed
        case 36..<48: .left
        case 60..<72: .right
        default: .center
        }
    }
}

enum IndicatorFrame {
    static let cols = 14, rows = 9
    static let fps = 12.0
    static let hop = [0, -1, -2, -2, -1, 0]
    static let shake = [1, -1, 1, -1, 0]
    static let hopDuration = 0.5
    static let shakeDuration = 0.42
    static let eyeCycle = 96
    static let restFrame = 2

    private static let sprite = [
        "...#...",
        "..###..",
        ".#####.",
        "#######",
        "#######",
        "#######",
        ".#####.",
    ].map { $0.map { $0 == "#" } }
    private static let question = [
        ".###.",
        "....#",
        "..##.",
        ".....",
        "..#..",
    ].map { $0.map { $0 == "#" } }
    private static let cross = [
        "#...#",
        ".#.#.",
        "..#..",
        ".#.#.",
        "#...#",
    ].map { $0.map { $0 == "#" } }
    private static let ring = [(1, 0), (2, 0), (3, 0), (4, 1), (4, 2), (4, 3), (3, 4), (2, 4), (1, 4), (0, 3), (0, 2), (0, 1)]
    private static let tail = [1.0, 0.75, 0.55, 0.4, 0.28, 0.2]
    private static let boxCol = 9, boxRow = 3
    private static let eyeRow = 3
    private static let smallZ = [
        "###",
        ".#.",
        "###",
    ].map { $0.map { $0 == "#" } }
    private static let bigZ = [
        "#####",
        "...#.",
        "..#..",
        ".#...",
        "#####",
    ].map { $0.map { $0 == "#" } }

    static let thinkingGap = 5
    private static let thinkingFrames = 3 * thinkingGap

    static func loopFrames(_ state: IndicatorState) -> Int {
        switch state {
        case .working, .waiting, .error: lcm(eyeCycle, 12)
        case .thinking: lcm(eyeCycle, thinkingFrames)
        case .compacting: lcm(eyeCycle, 20)
        case .done, .idle: eyeCycle
        }
    }

    private static func lcm(_ a: Int, _ b: Int) -> Int {
        var (x, y) = (a, b)
        while y != 0 { (x, y) = (y, x % y) }
        return a / x * b
    }

    static func entryFrames(_ state: IndicatorState) -> Int { Int((entryDuration(state) * fps - 1e-6).rounded(.up)) }

    static func entryDuration(_ state: IndicatorState) -> TimeInterval {
        switch state {
        case .done: hopDuration
        case .error: shakeDuration
        default: 0
        }
    }

    static func timeOffset(seed: Int) -> TimeInterval { Double(seed % eyeCycle) / fps }

    private static func sleep(_ frame: Int) -> [IndicatorDot] {
        switch frame % eyeCycle {
        case 12..<48: mask(smallZ, row: 2, alpha: 0.7)
        case 48..<84: mask(bigZ, alpha: 1)
        default: []
        }
    }

    static func dots(_ state: IndicatorState, elapsed: TimeInterval, reduceMotion: Bool) -> [IndicatorDot] {
        let t = max(0, elapsed)
        let step = Int((t * fps + 1e-6).rounded(.down))
        let moves = !reduceMotion
        switch state {
        case .idle:
            return creature(alpha: 0.5, eyes: .asleep) + sleep(step)
        case .thinking:
            let accessory = [0, 2, 4].enumerated().map { i, c in
                let alpha = 0.25 + 0.75 * bump(step - i * thinkingGap)
                return IndicatorDot(col: boxCol + c, row: boxRow + 2, alpha: alpha)
            }
            return creature(eyes: Eyes.cycle(step)) + accessory
        case .working:
            let head = step % ring.count
            let accessory = ring.enumerated().map { i, cell in
                let behind = (head - i + ring.count) % ring.count
                return IndicatorDot(col: boxCol + cell.0, row: boxRow + cell.1, alpha: behind < tail.count ? tail[behind] : 0.12)
            }
            return creature(eyes: Eyes.cycle(step)) + accessory
        case .waiting:
            let lit = step % 12 < 7
            let up = moves && step % 6 < 3
            return creature(dy: up ? -1 : 0, eyes: Eyes.cycle(step)) + mask(question, alpha: lit ? 1 : 0.2)
        case .done:
            let hopping = moves && t < hopDuration
            return creature(dy: hopping && step < hop.count ? hop[step] : 0, eyes: Eyes.cycle(step)) + doneBar
        case .error:
            let shaking = moves && t < shakeDuration
            return creature(dx: shaking && step < shake.count ? shake[step] : 0, eyes: Eyes.cycle(step)) + mask(cross, alpha: step % 12 < 6 ? 1 : 0.35)
        case .compacting:
            let level = abs(5 - step % 20 / 2)
            return creature(eyes: Eyes.cycle(step)) + bar(lit: level)
        }
    }

    private static func bump(_ frame: Int) -> Double {
        let p = Double((frame % thinkingFrames + thinkingFrames) % thinkingFrames) / Double(thinkingFrames)
        return 0.5 + 0.5 * cos(2 * .pi * p)
    }

    private static func creature(dx: Int = 0, dy: Int = 0, alpha: Double = 1, eyes: Eyes = .center) -> [IndicatorDot] {
        sprite.enumerated().flatMap { r, line in
            line.enumerated().compactMap { c, filled in
                return filled && !(r == eyeRow && eyes.holes.contains(c)) ? IndicatorDot(col: 1 + c + dx, row: 2 + r + dy, alpha: alpha) : nil
            }
        }
    }

    private static func mask(_ rows: [[Bool]], row: Int = 0, alpha: Double) -> [IndicatorDot] {
        rows.enumerated().flatMap { r, line in
            line.enumerated().compactMap { c, filled in
                filled ? IndicatorDot(col: boxCol + c, row: boxRow + row + r, alpha: alpha) : nil
            }
        }
    }

    private static let doneBar = (0..<5).flatMap { r in (1...2).map { IndicatorDot(col: boxCol + $0, row: boxRow + r, alpha: 1) } }

    private static func bar(lit: Int) -> [IndicatorDot] {
        (3...4).flatMap { r in (0..<5).map { IndicatorDot(col: boxCol + $0, row: boxRow + r, alpha: $0 < lit ? 1 : 0.18) } }
    }
}

struct StatusIndicator: View {
    let status: CardStatus
    let since: Date
    let seed: Int
    var pitch: CGFloat = StatusIndicator.defaultPitch
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let defaultPitch: CGFloat = 2
    static var defaultWidth: CGFloat { CGFloat(IndicatorFrame.cols) * defaultPitch }

    private static let epoch = Date(timeIntervalSinceReferenceDate: 0)

    var body: some View {
        let state = status.indicator
        let since = max(since, Self.epoch)
        IndicatorRepresentable(state: state, since: since, seed: seed, reduceMotion: reduceMotion, pitch: pitch)
            .frame(width: CGFloat(IndicatorFrame.cols) * pitch, height: CGFloat(IndicatorFrame.rows) * pitch)
            .opacity(status.restingOpacity)
            .id("\(state)|\(since.timeIntervalSinceReferenceDate)|\(reduceMotion)|\(pitch)")
            .accessibilityLabel(status.label.isEmpty ? "no status" : status.label)
    }
}

private struct IndicatorRepresentable: NSViewRepresentable {
    let state: IndicatorState
    let since: Date
    let seed: Int
    let reduceMotion: Bool
    let pitch: CGFloat

    func makeNSView(context: Context) -> IndicatorLayerView {
        IndicatorLayerView(state: state, since: since, seed: seed, reduceMotion: reduceMotion, pitch: pitch)
    }

    func updateNSView(_ view: IndicatorLayerView, context: Context) {}
}

/// Plays the indicator frames as Core Animation keyframes so the render server advances them and the main thread stays idle.
final class IndicatorLayerView: NSView {
    static let loopKey = "loop"
    static let entryKey = "entry"

    private let state: IndicatorState
    private let since: Date
    private let seed: Int
    private let reduceMotion: Bool
    private let pitch: CGFloat
    private let now: Date
    private var model: CGImage?

    init(state: IndicatorState, since: Date, seed: Int, reduceMotion: Bool, pitch: CGFloat, now: Date = Date()) {
        self.state = state
        self.since = since
        self.seed = seed
        self.reduceMotion = reduceMotion
        self.pitch = pitch
        self.now = now
        super.init(frame: NSRect(x: 0, y: 0, width: CGFloat(IndicatorFrame.cols) * pitch, height: CGFloat(IndicatorFrame.rows) * pitch))
        wantsLayer = true
        layer?.magnificationFilter = .nearest
        rebuild()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.contents = model }

    override func viewDidChangeEffectiveAppearance() { rebuild() }
    override func viewDidChangeBackingProperties() { rebuild() }

    static func image(_ dots: [IndicatorDot], color: CGColor, pitch: CGFloat, scale: CGFloat) -> CGImage {
        let size = CGSize(width: CGFloat(IndicatorFrame.cols) * pitch, height: CGFloat(IndicatorFrame.rows) * pitch)
        let context = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.scaleBy(x: scale, y: scale)
        for dot in dots {
            context.setFillColor(color.copy(alpha: color.alpha * dot.alpha)!)
            context.fill(CGRect(x: CGFloat(dot.col) * pitch, y: size.height - CGFloat(dot.row + 1) * pitch + pitch * 0.25, width: pitch * 0.75, height: pitch * 0.75))
        }
        return context.makeImage()!
    }

    private func rebuild() {
        guard let layer else { return }
        layer.removeAllAnimations()
        var color: CGColor!
        effectiveAppearance.performAsCurrentDrawingAppearance { color = state.color.usingColorSpace(.sRGB)!.cgColor }
        let scale = window?.backingScaleFactor ?? 2
        var cache: [[IndicatorDot]: CGImage] = [:]
        func image(_ dots: [IndicatorDot]) -> CGImage {
            if let cached = cache[dots] { return cached }
            let rendered = Self.image(dots, color: color, pitch: pitch, scale: scale)
            cache[dots] = rendered
            return rendered
        }
        func frames(_ count: Int, reduceMotion: Bool) -> [CGImage] {
            (0..<count).map { image(IndicatorFrame.dots(state, elapsed: Double($0) / IndicatorFrame.fps, reduceMotion: reduceMotion)) }
        }

        let elapsed = now.timeIntervalSince(since)
        let loop = IndicatorFrame.loopFrames(state)
        let hasEntry = IndicatorFrame.entryDuration(state) > 0
        let images = frames(loop, reduceMotion: reduceMotion || hasEntry)
        model = images[IndicatorFrame.restFrame]
        let looping = keyframes(images, duration: Double(loop) / IndicatorFrame.fps)
        looping.timeOffset = IndicatorFrame.timeOffset(seed: seed)
        if !reduceMotion, elapsed < IndicatorFrame.entryDuration(state) {
            let count = IndicatorFrame.entryFrames(state)
            let entry = keyframes(frames(count, reduceMotion: false), duration: Double(count) / IndicatorFrame.fps)
            let start = layer.convertTime(CACurrentMediaTime(), from: nil)
            entry.repeatCount = 1
            entry.timeOffset = max(0, elapsed)
            entry.beginTime = start
            looping.beginTime = start + max(0, entry.duration - elapsed)
            layer.add(entry, forKey: Self.entryKey)
        }
        layer.add(looping, forKey: Self.loopKey)

        layer.contents = model
        needsDisplay = true
    }

    private func keyframes(_ images: [CGImage], duration: TimeInterval) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: "contents")
        animation.values = images
        animation.keyTimes = (0...images.count).map { Double($0) / Double(images.count) }.map { NSNumber(value: $0) }
        animation.calculationMode = .discrete
        animation.duration = duration
        animation.repeatCount = .infinity
        return animation
    }
}
