import AppKit
import Foundation

/// Renders the real `IndicatorFrame` dots as square PNG frame sequences for the Telegram avatar prototype.
/// Pure drawing: no window, no `NSApplication`, no user state. The hidden `--render-creature` mode calls it.
enum CreatureRender {
    enum Failure: Error {
        case context, image
    }

    /// The dots are drawn at integer pixel offsets on an integer cell pitch, so every dot is a crisp block.
    /// The origin centers the box that every frame of every state fits in, and the pitch is the largest that keeps all dots inside the avatar circle.
    struct Layout {
        let canvas: Int
        let pitch: Int
        let dot: Int
        let pad: Int
        let originX: Int
        let originY: Int

        init(canvas: Int = 640, pitch: Int? = nil) {
            let box = CreatureRender.bounds
            let chosen = pitch ?? Self.largestPitch(canvas: canvas, box: box)
            self.canvas = canvas
            self.pitch = chosen
            self.pad = max(1, chosen / 8)
            self.dot = chosen - 2 * pad
            self.originX = (canvas - (box.maxCol - box.minCol + 1) * chosen) / 2 - box.minCol * chosen
            self.originY = (canvas - (box.maxRow - box.minRow + 1) * chosen) / 2 - box.minRow * chosen
        }

        private static let circleMargin = 0.94

        private static func largestPitch(canvas: Int, box: Bounds) -> Int {
            for pitch in stride(from: canvas / 8, through: 2, by: -1) {
                if CreatureRender.fits(Layout(canvas: canvas, pitch: pitch), margin: circleMargin) { return pitch }
            }
            return 2
        }
    }

    struct Bounds {
        let minCol: Int, maxCol: Int, minRow: Int, maxRow: Int
    }

    static let bounds: Bounds = {
        let all = IndicatorState.allCases.flatMap { state in (0..<frameCount(state)).flatMap { dots(state, at: $0) } }
        return Bounds(minCol: all.map(\.col).min() ?? 0, maxCol: all.map(\.col).max() ?? 0,
                      minRow: all.map(\.row).min() ?? 0, maxRow: all.map(\.row).max() ?? 0)
    }()

    static let defaultBackground = color(hex: "#111318")!

    /// One full play of a state: its entry (done's hop, error's shake) once, then its loop.
    static func frameCount(_ state: IndicatorState) -> Int {
        IndicatorFrame.entryFrames(state) + IndicatorFrame.loopFrames(state)
    }

    static func dots(_ state: IndicatorState, at index: Int) -> [IndicatorDot] {
        let entry = IndicatorFrame.entryFrames(state)
        if index < entry {
            return IndicatorFrame.dots(state, elapsed: Double(index) / IndicatorFrame.fps, reduceMotion: false)
        }
        // After the entry the loop is the settled pose, so the creature no longer hops or shakes, as in GlyphTimeline.
        return IndicatorFrame.dots(state, elapsed: Double(index - entry) / IndicatorFrame.fps,
                                   reduceMotion: IndicatorFrame.entryDuration(state) > 0)
    }

    @discardableResult
    static func render(into dir: URL, background: NSColor, ink: (IndicatorState) -> NSColor = { _ in .white }, layout: Layout = Layout()) throws -> [IndicatorState: Int] {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var written: [IndicatorState: Int] = [:]
        for state in IndicatorState.allCases {
            let stateDir = dir.appendingPathComponent("\(state)", isDirectory: true)
            try fm.createDirectory(at: stateDir, withIntermediateDirectories: true)
            let count = frameCount(state)
            for index in 0..<count {
                let data = try png(dots: dots(state, at: index), background: background, ink: ink(state), layout: layout)
                try data.write(to: stateDir.appendingPathComponent(String(format: "frame-%04d.png", index)))
            }
            written[state] = count
        }
        return written
    }

    static func png(dots: [IndicatorDot], background: NSColor, ink: NSColor, layout: Layout) throws -> Data {
        guard let context = CGContext(data: nil, width: layout.canvas, height: layout.canvas, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw Failure.context
        }
        context.setFillColor(background.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: layout.canvas, height: layout.canvas))
        let base = ink.cgColor
        for dot in dots {
            context.setFillColor(base.copy(alpha: base.alpha * dot.alpha) ?? base)
            let x = layout.originX + dot.col * layout.pitch + layout.pad
            let top = layout.originY + dot.row * layout.pitch + layout.pad
            context.fill(CGRect(x: x, y: layout.canvas - top - layout.dot, width: layout.dot, height: layout.dot))
        }
        guard let image = context.makeImage() else { throw Failure.image }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) ?? Data()
    }

    /// True when every dot of every state, corners included, stays inside the avatar circle scaled by `margin`.
    static func fits(_ layout: Layout, margin: Double = 1) -> Bool {
        let radius = Double(layout.canvas) / 2
        let half = Double(layout.dot) / 2
        for state in IndicatorState.allCases {
            for index in 0..<frameCount(state) {
                for dot in dots(state, at: index) {
                    let x = Double(layout.originX + dot.col * layout.pitch + layout.pad) + half - radius
                    let y = Double(layout.originY + dot.row * layout.pitch + layout.pad) + half - radius
                    if (abs(x) + half) * (abs(x) + half) + (abs(y) + half) * (abs(y) + half) > radius * radius * margin * margin { return false }
                }
            }
        }
        return true
    }

    static func color(hex: String) -> NSColor? {
        var text = hex
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
                       green: CGFloat((value >> 8) & 0xFF) / 255,
                       blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }

    /// The state's own menu bar color as it reads on a dark bar.
    static func stateInk(_ state: IndicatorState) -> NSColor {
        var out = NSColor.white
        NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance { out = state.color.usingColorSpace(.sRGB) ?? .white }
        return state == .idle ? NSColor(white: 0.78, alpha: 1) : out
    }

    /// `--render-creature <outdir> [--bg RRGGBB] [--ink RRGGBB|state]`
    static func runCommandLine(_ args: [String]) -> Int32 {
        guard let dir = args.first, !dir.hasPrefix("--") else {
            FileHandle.standardError.write(Data("error: --render-creature needs an output directory\n".utf8))
            return 2
        }
        var background = defaultBackground
        if let flag = args.firstIndex(of: "--bg"), args.indices.contains(flag + 1) {
            guard let color = color(hex: args[flag + 1]) else {
                FileHandle.standardError.write(Data("error: --bg wants RRGGBB, got \(args[flag + 1])\n".utf8))
                return 2
            }
            background = color
        }
        var ink: (IndicatorState) -> NSColor = { _ in .white }
        if let flag = args.firstIndex(of: "--ink"), args.indices.contains(flag + 1) {
            if args[flag + 1] == "state" {
                ink = stateInk
            } else if let color = color(hex: args[flag + 1]) {
                ink = { _ in color }
            } else {
                FileHandle.standardError.write(Data("error: --ink wants RRGGBB or state, got \(args[flag + 1])\n".utf8))
                return 2
            }
        }
        do {
            let written = try render(into: URL(fileURLWithPath: dir, isDirectory: true), background: background, ink: ink)
            for state in IndicatorState.allCases { print("wrote \(state) \(written[state] ?? 0) frames") }
            return 0
        } catch {
            FileHandle.standardError.write(Data("error: render-creature failed: \(error)\n".utf8))
            return 1
        }
    }
}

extension SelfTest {
    static func checkCreatureRender() {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vj-creature-\(getpid())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let layout = CreatureRender.Layout(canvas: 72)
        // Pinned to IndicatorFrame's loop and entry lengths; a change there must update the avatar timing too.
        let expected: [(IndicatorState, Int)] = [(.idle, 96), (.thinking, 480), (.working, 96), (.waiting, 96), (.done, 102), (.error, 102), (.compacting, 480)]
        do {
            let written = try CreatureRender.render(into: dir, background: CreatureRender.defaultBackground, layout: layout)
            for (state, frames) in expected {
                let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("\(state)").path)) ?? []
                let pngs = files.filter { $0.hasSuffix(".png") }.count
                check("render-creature writes \(state) \(frames) frames", pngs == frames && written[state] == frames, "\(pngs) files, reported \(written[state] ?? -1)")
            }
            check("render-creature has a sequence for every state", expected.count == IndicatorState.allCases.count)
            check("render-creature keeps every dot inside the avatar circle", CreatureRender.fits(CreatureRender.Layout()) && CreatureRender.fits(layout))
            check("render-creature plays a moving state, not one repeated frame", Set((0..<96).map { CreatureRender.dots(.working, at: $0) }).count > 1)

            let frame = dir.appendingPathComponent("working/frame-0002.png")
            // Raw bytes, because colorAt converts an untagged PNG through the device space and shifts the values.
            if let rep = NSBitmapImageRep(data: try Data(contentsOf: frame)), let bytes = rep.bitmapData {
                let step = rep.samplesPerPixel
                let pixel = { (x: Int, y: Int) -> [Int] in (0..<3).map { Int(bytes[y * rep.bytesPerRow + x * step + $0]) } }
                check("render-creature paints the chosen background", pixel(1, 1) == [0x11, 0x13, 0x18], "\(pixel(1, 1))")
                let lit = (0..<rep.pixelsHigh).contains { y in (0..<rep.pixelsWide).contains { pixel($0, y).allSatisfy { $0 > 0xF0 } } }
                check("render-creature draws light dots", lit)
            } else {
                check("render-creature writes a readable PNG", false, frame.path)
            }
        } catch {
            check("render-creature runs", false, "\(error)")
        }
    }
}
