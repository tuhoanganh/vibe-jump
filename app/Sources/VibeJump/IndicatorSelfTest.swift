import AppKit
import SwiftUI

extension SelfTest {
    private static func frame(_ state: IndicatorState, _ elapsed: TimeInterval, reduceMotion: Bool = false) -> [IndicatorDot] {
        IndicatorFrame.dots(state, elapsed: elapsed, reduceMotion: reduceMotion)
    }

    private static func creature(_ dots: [IndicatorDot]) -> [IndicatorDot] { dots.filter { $0.col <= 8 } }
    private static func cells(_ dots: [IndicatorDot]) -> Set<[Int]> { Set(accessory(dots).map { [$0.col - 9, $0.row - 3] }) }
    private static let smallZCells: Set<[Int]> = [[0, 2], [1, 2], [2, 2], [1, 3], [0, 4], [1, 4], [2, 4]]
    private static let bigZCells: Set<[Int]> = [[0, 0], [1, 0], [2, 0], [3, 0], [4, 0], [3, 1], [2, 2], [1, 3], [0, 4], [1, 4], [2, 4], [3, 4], [4, 4]]
    private static func accessory(_ dots: [IndicatorDot]) -> [IndicatorDot] { dots.filter { $0.col >= 9 } }
    private static func body(_ dots: [IndicatorDot]) -> [IndicatorDot] { creature(dots).filter { $0.row != top(dots)! + 3 } }
    private static func holes(_ dots: [IndicatorDot]) -> [Int] {
        let eyeRow = top(dots)! + 3
        let filled = Set(creature(dots).filter { $0.row == eyeRow }.map(\.col))
        return (filled.min()!...filled.max()!).filter { !filled.contains($0) }.map { $0 - 1 }
    }
    private static func top(_ dots: [IndicatorDot]) -> Int? { creature(dots).map(\.row).min() }
    private static func left(_ dots: [IndicatorDot]) -> Int? { creature(dots).map(\.col).min() }
    private static func head(_ dots: [IndicatorDot]) -> IndicatorDot? { accessory(dots).first { $0.alpha == 1 } }
    private static func brightest(_ dots: [IndicatorDot]) -> Int? { accessory(dots).max { $0.alpha < $1.alpha }.map { $0.col - 9 } }
    private static func lit(_ dots: [IndicatorDot]) -> Int { accessory(dots).filter { $0.alpha == 1 }.count / 2 }

    private static func srgb(_ color: NSColor, dark: Bool) -> [Double] {
        var out: [Double] = []
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            let c = color.usingColorSpace(.sRGB)!
            out = [c.redComponent, c.greenComponent, c.blueComponent].map { Double(($0 * 1000).rounded()) / 1000 }
        }
        return out
    }

    static func checkIndicator() {
        let table: [(IndicatorState, NSColor)] = [
            (.idle, .systemGray), (.thinking, .systemPurple), (.working, .systemBlue), (.done, .systemGreen),
            (.error, .systemRed), (.compacting, .systemCyan),
        ]
        for (state, color) in table {
            check("indicator \(state) is the table color", srgb(state.color, dark: false) == srgb(color, dark: false) && srgb(state.color, dark: true) == srgb(color, dark: true))
        }
        check("indicator waiting is amber in light and dark", srgb(IndicatorState.waiting.color, dark: false) == [0.93, 0.6, 0] && srgb(IndicatorState.waiting.color, dark: true) == [1, 0.75, 0.16])
        let light = IndicatorState.allCases.map { srgb($0.color, dark: false) }
        check("indicator colors are all distinct", Set(light).count == IndicatorState.allCases.count && Set(IndicatorState.allCases.map { srgb($0.color, dark: true) }).count == 7)
        check("card tint is the indicator color", CardStatus.permission(tool: "x").tint == IndicatorState.waiting.color && CardStatus.done.tint == IndicatorState.done.color)

        let mapping: [(CardStatus, IndicatorState)] = [
            (.starting, .idle), (.idle, .idle), (.ended, .idle), (.unknown, .idle), (.working, .working),
            (.waiting, .waiting), (.permission(tool: "Bash"), .waiting), (.question, .waiting), (.done, .done),
            (.thinking, .thinking), (.compacting, .compacting), (.rateLimited, .compacting), (.error("server_error"), .error),
        ]
        check("card status maps to indicator state", mapping.allSatisfy { $0.0.indicator == $0.1 }, "\(mapping.map { "\($0.0.indicator)" })")

        check("working head moves between frame 0 and frame 1", head(frame(.working, 0)) != head(frame(.working, 1.0 / 12)) && head(frame(.working, 0)) != nil)
        check("working head returns after 1.0 s", head(frame(.working, 0)) == head(frame(.working, 1.0)))
        let tail = accessory(frame(.working, 0)).map(\.alpha).sorted(by: >)
        check("working ring has a fading tail over a dim ring", tail == [1.0, 0.75, 0.55, 0.4, 0.28, 0.2] + Array(repeating: 0.12, count: 6), "\(tail)")

        let thinking = [0.0, 5.0 / 12, 10.0 / 12].map { brightest(frame(.thinking, $0)) }
        check("brightest thinking dot cycles 0, 1, 2", thinking == [0, 2, 4], "\(thinking)")

        check("done hops above rest at 0.2 s", (top(frame(.done, 0.2)) ?? 9) < (top(frame(.done, 10)) ?? 0))
        check("done settles by 0.6 s", body(frame(.done, 0.6)) == body(frame(.done, 10)))
        check("done just before the hop ends is at rest or the last hop offset", [frame(.done, 10), frame(.done, 0.45)].map(top).contains(top(frame(.done, 0.5 - 1e-9))))
        check("error shakes at 0.1 s", left(frame(.error, 0.1)) != left(frame(.error, 1)))
        check("error is at rest at 1 s", left(frame(.error, 1)) == 1 && body(frame(.error, 1)) == body(frame(.error, 5)))
        check("error accessory is a 9 cell X", accessory(frame(.error, 1)).count == 9)

        let period = (0...10).map { lit(frame(.compacting, Double($0) / 6 + 0.01)) }
        check("compacting drains 5 to 0 then refills to 5 in one period", period == [5, 4, 3, 2, 1, 0, 1, 2, 3, 4, 5], "\(period)")
        check("compacting is full again after one period", lit(frame(.compacting, 20.0 / 12)) == 5)

        check("idle creature is dimmed at alpha 0.5", creature(frame(.idle, 0.5)).allSatisfy { $0.alpha == 0.5 } && accessory(frame(.idle, 0.5)).isEmpty)
        let expectedEyes: [[Int]] = [[], [], [2, 4], [1, 3], [3, 5], [2, 4]]
        for state in IndicatorState.allCases where state != .idle {
            let still = state != .waiting
            let eyes = [0, 1, 20, 40, 64, 80].map { holes(frame(state, Double($0) / 12, reduceMotion: still)) }
            check("\(state) eyes are closed, closed, center, left, right, center at frames 0, 1, 20, 40, 64, 80", eyes == expectedEyes, "\(eyes)")
            let cycle = (0..<96).map { holes(frame(state, Double($0) / 12, reduceMotion: still)) }
            let expected = (0..<96).map { $0 < 2 ? [] : (36..<48).contains($0) ? [1, 3] : (60..<72).contains($0) ? [3, 5] : [2, 4] }
            check("\(state) eyes follow the 96 frame cycle", cycle == expected)
        }
        let asleepRow = (0..<96).map { holes(frame(.idle, Double($0) / 12)) }
        check("idle eye row is the asleep slit in every frame of its loop", asleepRow.allSatisfy { $0 == [1, 2, 4, 5] }, "\(Set(asleepRow))")
        check("done keeps open eyes on its rest frame and still glances", holes(frame(.done, 2.0 / 12, reduceMotion: true)) == [2, 4]
              && Set((0..<96).map { holes(frame(.done, Double($0) / 12, reduceMotion: true)) }) == [[], [2, 4], [1, 3], [3, 5]])
        let idleZ = [5, 20, 60, 90].map { cells(frame(.idle, Double($0) / 12)) }
        check("idle has no accessory at frame 5, the small z at 20, the big Z at 60 and nothing at 90", idleZ == [[], smallZCells, bigZCells, []], "\(idleZ)")
        let zFrames = (0..<96).map { cells(frame(.idle, Double($0) / 12)) }
        check("idle z shows in frames 12 to 47, Z in 48 to 83", zFrames.enumerated().allSatisfy { k, c in
            c == ((12..<48).contains(k) ? smallZCells : (48..<84).contains(k) ? bigZCells : []) })
        check("idle z is alpha 0.7 and Z is alpha 1", accessory(frame(.idle, 20.0 / 12)).allSatisfy { $0.alpha == 0.7 } && accessory(frame(.idle, 60.0 / 12)).allSatisfy { $0.alpha == 1 })
        check("done bar is a 2 by 5 vertical bar and has no horizontal cells", Set(accessory(frame(.done, 1, reduceMotion: true)).map { [$0.col, $0.row] }) == Set((3...7).flatMap { r in [[10, r], [11, r]] })
              && accessory(frame(.done, 1, reduceMotion: true)).count == 10)

        let sampled = stride(from: 0.0, to: 2.0, by: 1.0 / 12).map { $0 }
        for state in [IndicatorState.waiting, .done, .error] {
            let tops = Set(sampled.map { top(frame(state, $0, reduceMotion: true)) ?? -1 })
            let lefts = Set(sampled.map { left(frame(state, $0, reduceMotion: true)) ?? -1 })
            check("under reduce motion the creature never moves for \(state)", tops.count == 1 && lefts.count == 1, "\(tops) \(lefts)")
        }
        check("under reduce motion the working ring still changes between frames", head(frame(.working, 0, reduceMotion: true)) != head(frame(.working, 1.0 / 12, reduceMotion: true)))
        check("under reduce motion the ? still flashes", Set(sampled.map { accessory(frame(.waiting, $0, reduceMotion: true)).map(\.alpha) }).count > 1)
        check("under reduce motion the thinking dots and compacting bar still animate",
              brightest(frame(.thinking, 0, reduceMotion: true)) != brightest(frame(.thinking, 5.0 / 12, reduceMotion: true))
              && lit(frame(.compacting, 0.01, reduceMotion: true)) != lit(frame(.compacting, 1.01, reduceMotion: true)))
        check("under reduce motion idle stays asleep in every frame", (0..<96).allSatisfy { holes(frame(.idle, Double($0) / 12, reduceMotion: true)) == [1, 2, 4, 5] })
        for state in [IndicatorState.waiting, .done] {
            let eyes = Set((0..<96).map { holes(frame(state, Double($0) / 12, reduceMotion: true)) })
            let rest = Set((0..<96).map { top(frame(state, Double($0) / 12, reduceMotion: true)) ?? -1 })
            check("under reduce motion \(state) still glances while the creature stays at rest", eyes.count == 4 && rest.count == 1, "\(eyes) \(rest)")
        }
        let calmZ = Set((0..<96).map { cells(frame(.idle, Double($0) / 12, reduceMotion: true)) })
        check("under reduce motion idle still shows none, z and Z", calmZ == [[], smallZCells, bigZCells], "\(calmZ.count)")

        checkIndicatorLoops()
        checkIndicatorLayer()
    }

    private static func checkIndicatorLoops() {
        for (state, frames) in [(IndicatorState.idle, 96), (.working, 96), (.thinking, 480), (.waiting, 96), (.compacting, 480), (.done, 96), (.error, 96)] {
            let period = Double(frames) / IndicatorFrame.fps
            let still = state != .waiting
            let distinctEnd = state == .idle ? frame(state, 20.0 / 12) != frame(state, 0) : frame(state, 0, reduceMotion: still) != frame(state, period - 1.0 / 12, reduceMotion: still)
            check("\(state) loop tiles at 12 fps", IndicatorFrame.loopFrames(state) == frames && frame(state, 0, reduceMotion: still) == frame(state, period, reduceMotion: still) && distinctEnd)
        }
        let waiting = (0..<12).map { accessory(frame(.waiting, Double($0) / 12)).first!.alpha == 1 }
        let bounce = (0..<12).map { top(frame(.waiting, Double($0) / 12))! }
        check("waiting ? is lit 7 frames and dim 5", waiting == Array(repeating: true, count: 7) + Array(repeating: false, count: 5), "\(waiting)")
        check("waiting bounce is 3 frames up and 3 down", bounce == [1, 1, 1, 2, 2, 2, 1, 1, 1, 2, 2, 2], "\(bounce)")
        let peaks = (0..<15).map { k in accessory(frame(.thinking, Double(k) / 12)).map(\.alpha) }
        check("thinking dot peaks are 5 frames apart", (0..<3).allSatisfy { i in peaks[i * 5][i] == 1 }, "\(peaks)")
        let doneCells = (0..<96).map { cells(frame(.done, Double($0) / 12, reduceMotion: true)) }
        check("done has no sparkle cells and only the bar in every loop frame", doneCells.allSatisfy { $0 == Set((0..<5).flatMap { r in [[1, r], [2, r]] }) } && (0..<96).allSatisfy { frame(.done, Double($0) / 12, reduceMotion: true).allSatisfy { $0.col >= 9 || $0.row >= 2 } })
        check("done body is at rest in every loop frame", (0..<96).allSatisfy { body(frame(.done, Double($0) / 12, reduceMotion: true)) == body(frame(.done, 0, reduceMotion: true)) })
        check("done bar is solid in every loop frame", (0..<96).allSatisfy { accessory(frame(.done, Double($0) / 12, reduceMotion: true)).allSatisfy { $0.alpha == 1 } && accessory(frame(.done, Double($0) / 12, reduceMotion: true)).count == 10 })
        let xAlpha = (0..<12).map { Array(Set(accessory(frame(.error, Double($0) / 12, reduceMotion: true)).map(\.alpha))) }
        check("error X alpha is 1 for frames 0 to 5 and 0.35 for frames 6 to 11", xAlpha == Array(repeating: [1.0], count: 6) + Array(repeating: [0.35], count: 6), "\(xAlpha)")
        check("error creature is at rest in every loop frame", (0..<96).allSatisfy { body(frame(.error, Double($0) / 12, reduceMotion: true)) == body(frame(.error, 0, reduceMotion: true)) && left(frame(.error, Double($0) / 12, reduceMotion: true)) == 1 })
        check("compacting changes level every 2 frames", (0..<20).map { lit(frame(.compacting, Double($0) / 12)) } == [5, 5, 4, 4, 3, 3, 2, 2, 1, 1, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4])
    }

    private static func pixels(_ image: CGImage) -> Data { image.dataProvider!.data! as Data }

    private static func opaquePixel(_ image: CGImage) -> [UInt8]? {
        let bytes = [UInt8](pixels(image))
        return stride(from: 0, to: bytes.count - 3, by: 4).first { bytes[$0 + 3] == 255 }.map { Array(bytes[$0..<$0 + 3]) }
    }

    private static func layerView(_ state: IndicatorState, age: TimeInterval = 100, seed: Int = 7, reduceMotion: Bool = false, dark: Bool = false) -> IndicatorLayerView {
        let now = Date()
        let view = IndicatorLayerView(state: state, since: now.addingTimeInterval(-age), seed: seed, reduceMotion: reduceMotion, pitch: 2, now: now)
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        return view
    }

    private static func reference(_ state: IndicatorState, _ dots: [IndicatorDot]) -> CGImage {
        var color: CGColor!
        NSAppearance(named: .aqua)!.performAsCurrentDrawingAppearance { color = state.color.usingColorSpace(.sRGB)!.cgColor }
        return IndicatorLayerView.image(dots, color: color, pitch: 2, scale: 2)
    }

    private static func animation(_ view: IndicatorLayerView, _ key: String) -> CAKeyframeAnimation? { view.layer?.animation(forKey: key) as? CAKeyframeAnimation }

    private static func checkIndicatorLayer() {
        for state in IndicatorState.allCases {
            let contents = layerView(state).layer?.contents
            check("indicator \(state) layer has model contents", contents != nil && CFGetTypeID(contents as CFTypeRef) == CGImage.typeID)
        }
        for (state, frames) in [(IndicatorState.idle, 96), (.working, 96), (.thinking, 480), (.waiting, 96), (.compacting, 480), (.done, 96), (.error, 96)] {
            let still = state != .waiting
            let view = layerView(state)
            let loop = animation(view, IndicatorLayerView.loopKey)
            let values = (loop?.values as? [CGImage]) ?? []
            let keyTimes = (loop?.keyTimes ?? []).map(\.doubleValue)
            check("\(state) layer loops a discrete keyframe animation forever", loop?.repeatCount == .infinity && loop?.calculationMode == .discrete && loop?.keyPath == "contents")
            check("\(state) layer has \(frames) frames lasting \(frames)/12 s", values.count == frames && abs((loop?.duration ?? 0) - Double(frames) / 12) < 1e-9)
            check("\(state) layer keyTimes run 0 to 1 with one more entry than values", keyTimes.count == frames + 1 && keyTimes.first == 0 && keyTimes.last == 1 && keyTimes == keyTimes.sorted())
            check("\(state) layer frames are the dots function at k/12 s", values.enumerated().allSatisfy { k, image in pixels(image) == pixels(reference(state, frame(state, Double(k) / 12, reduceMotion: still))) })
            check("\(state) layer has the seeded time offset", loop?.timeOffset == IndicatorFrame.timeOffset(seed: 7))
            check("\(state) layer last frame \(state == .idle ? "matches" : "differs from") the first and flows into it", values.count == frames && (pixels(values[frames - 1]) != pixels(values[0])) == (state != .idle) && frame(state, Double(frames) / 12, reduceMotion: still) == frame(state, 0, reduceMotion: still))
            check("\(state) layer model contents is the \(state == .idle ? "asleep" : "eyes-open") rest frame", values.count > IndicatorFrame.restFrame && values.first.map { _ in (view.layer?.contents).map { pixels($0 as! CGImage) == pixels(values[IndicatorFrame.restFrame]) } ?? false } ?? false)
        }

        let idle = layerView(.idle, seed: 7)
        let idleValues = ((animation(idle, IndicatorLayerView.loopKey)?.values as? [CGImage]) ?? [])
        let idleImages = Set(idleValues.map(pixels)).count
        check("idle layer has at most 3 z states with asleep eyes and reuses identical images", idleImages <= 3 && Set(idleValues.map { ObjectIdentifier($0) }).count == idleImages
              && idleValues[0] === idleValues[1] && idleValues[2] === idleValues[11] && idleValues[40] === idleValues[47], "\(idleImages)")
        let thinkingValues = ((animation(layerView(.thinking), IndicatorLayerView.loopKey)?.values as? [CGImage]) ?? [])
        check("thinking layer has at most 15 dot states times 4 eye states", Set(thinkingValues.map(pixels)).count <= 60, "\(Set(thinkingValues.map(pixels)).count)")
        check("seeded time offset differs between seeds", IndicatorFrame.timeOffset(seed: 7) != IndicatorFrame.timeOffset(seed: 8)
              && animation(layerView(.idle, seed: 8), IndicatorLayerView.loopKey)?.timeOffset != animation(idle, IndicatorLayerView.loopKey)?.timeOffset)
        check("idle model contents is the asleep frame without z", pixels(idle.layer?.contents as! CGImage) == pixels(reference(.idle, frame(.idle, 2.0 / 12))))

        for state in [IndicatorState.done, .error] {
            let frames = IndicatorFrame.entryFrames(state)
            let fresh = layerView(state, age: 0.1)
            let entry = animation(fresh, IndicatorLayerView.entryKey)
            let loop = animation(fresh, IndicatorLayerView.loopKey)
            check("\(state) 0.1 s after since runs a one-shot entry animation", entry?.repeatCount == 1 && entry?.calculationMode == .discrete && entry?.values?.count == frames
                  && entry?.keyTimes?.count == frames + 1 && abs((entry?.timeOffset ?? 0) - 0.1) < 0.01)
            let entryEnd = (entry?.beginTime ?? 0) + Double(frames) / 12 - 0.1
            check("\(state) fresh loop begins when the entry ends", loop != nil && abs((loop?.beginTime ?? 0) - entryEnd) < 0.01, "\(String(describing: loop?.beginTime)) \(entryEnd)")
            check("\(state) 10 s after since has only the loop", layerView(state, age: 10).layer?.animationKeys() == [IndicatorLayerView.loopKey])
            check("\(state) loop has no delayed start when there is no entry", animation(layerView(state, age: 10), IndicatorLayerView.loopKey)?.beginTime == 0)
            let calm = layerView(state, age: 0.1, reduceMotion: true)
            check("\(state) under reduce motion has the loop and no entry", calm.layer?.animationKeys() == [IndicatorLayerView.loopKey] && animation(calm, IndicatorLayerView.loopKey)?.repeatCount == .infinity)
            check("\(state) model contents is the eyes-open rest frame", pixels(fresh.layer?.contents as! CGImage) == pixels(reference(state, frame(state, 2.0 / 12, reduceMotion: true))))
        }
        let doneImages = ((animation(layerView(.done), IndicatorLayerView.loopKey)?.values as? [CGImage]) ?? []).map(pixels)
        check("done loop has 4 distinct images over the eye states", Set(doneImages).count == 4, "\(Set(doneImages).count)")
        let errorImages = ((animation(layerView(.error), IndicatorLayerView.loopKey)?.values as? [CGImage]) ?? []).map(pixels)
        check("error loop has bright and dim X frames over the eye states", Set(errorImages).count == 7, "\(Set(errorImages).count)")

        let aqua = layerView(.waiting).layer?.contents.flatMap { opaquePixel($0 as! CGImage) }
        let darkAqua = layerView(.waiting, dark: true).layer?.contents.flatMap { opaquePixel($0 as! CGImage) }
        check("amber frame pixel color differs between aqua and darkAqua", aqua != nil && darkAqua != nil && aqua != darkAqua, "\(String(describing: aqua)) \(String(describing: darkAqua))")
    }

    static func renderIndicators(prefix: String) {
        let frames: [TimeInterval] = [1, 6, 20, 40, 55, 64, 80, 90].map { Double($0) / 12 }
        let pitch: CGFloat = 2, scale: CGFloat = 4
        let labelWidth: CGFloat = 78, cell = CGSize(width: 28 + 10, height: 18 + 12), pad: CGFloat = 8
        let half = labelWidth + cell.width * CGFloat(frames.count) + pad * 2
        let width = half * 2, height = cell.height * CGFloat(IndicatorState.allCases.count) + pad * 2
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        rep.size = NSSize(width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: scale, y: scale)
        for (column, dark) in [false, true].enumerated() {
            let originX = CGFloat(column) * half
            NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
                (dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.95, alpha: 1)).setFill()
                NSRect(x: originX, y: 0, width: half, height: height).fill()
                let ink = dark ? NSColor.white : NSColor.black
                for (row, state) in IndicatorState.allCases.enumerated() {
                    let y = height - pad - CGFloat(row + 1) * cell.height
                    let label = NSAttributedString(string: "\(state)", attributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: ink.withAlphaComponent(0.7)])
                    label.draw(at: NSPoint(x: originX + pad, y: y + (cell.height - label.size().height) / 2))
                    for (index, elapsed) in frames.enumerated() {
                        let x = originX + pad + labelWidth + CGFloat(index) * cell.width + 5
                        for dot in IndicatorFrame.dots(state, elapsed: elapsed, reduceMotion: false) {
                            state.color.withAlphaComponent(dot.alpha).setFill()
                            NSRect(x: x + CGFloat(dot.col) * pitch, y: y + 6 + CGFloat(IndicatorFrame.rows - 1 - dot.row) * pitch, width: pitch * 0.75, height: pitch * 0.75).fill()
                        }
                    }
                }
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        let file = "\(prefix)-indicators.png"
        try? data.write(to: URL(fileURLWithPath: file))
        print("wrote \(file) \(Int(width * scale))x\(Int(height * scale))")
    }
}
