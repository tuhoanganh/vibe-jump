import AppKit
import SwiftUI

@MainActor
enum UsageRender {
    /// The popover's content alone, on the window background, sized to fit.
    static func popover(_ board: UsageBoard, now: Date, theme: PanelTheme = PanelTheme(), dark: Bool = false,
                        frames: FrameLog? = nil) async -> (rep: NSBitmapImageRep, size: CGSize)? {
        let hosting = NSHostingView(rootView: UsagePopover(board: board, now: now, checkAgain: {})
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.panelTheme, theme)
            .environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.frameLog, frames))
        hosting.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: UsagePopover.width, height: 100),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        for _ in 0..<3 {
            hosting.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(80))
        }
        let size = hosting.fittingSize
        window.setContentSize(size)
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(80))
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return nil }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        return (rep, size)
    }

    static func write(_ rep: NSBitmapImageRep?, _ path: String) {
        guard let rep, let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
        print("wrote \(path) \(Int(rep.size.width))x\(Int(rep.size.height))")
    }
}

extension SelfTest {
    static func checkRouterRender(_ engine: Engine) async {
        let now = Date()
        let store = await loadedStore(engine)
        var report = RouterFixture.report(RouterFixture.multi(now: now), at: now)!
        report.server = "localhost:20128"
        store.applyRouterReport(report)
        store.resetForOpen()
        let frames = FrameLog()
        let (window, size) = await hostPanel(store, frames: frames)
        defer { window.orderOut(nil) }
        _ = await waitFor(seconds: 1) { frames.frames["usage"] != nil && frames.frames["usage-info"] != nil }
        let meter = frames.frames["usage"], info = frames.frames["usage-info"]
        check("the account meter renders in the This Machine header", (meter?.height ?? 0) > 0, "\(String(describing: meter))")
        check("the (i) sits at the far right of the This Machine header, after the meter",
              info.map { $0.maxX > size.width - 24 && $0.minX >= (meter?.maxX ?? .infinity) } == true,
              "info \(String(describing: info)) meter \(String(describing: meter)) width \(size.width)")

        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        store.showingAccounts = true
        let shown = await waitFor(seconds: 1) { NSApp.windows.contains { !before.contains(ObjectIdentifier($0)) && $0.isVisible } }
        let popover = NSApp.windows.first { !before.contains(ObjectIdentifier($0)) && $0.isVisible }
        // Offscreen, AppKit places every popover above its anchor whatever the arrow edge, so only the size is checked here.
        check("the (i) opens the account popover, 440 wide plus its border",
              shown && popover.map { $0.frame.width >= UsagePopover.width && $0.frame.width < UsagePopover.width + 40 } == true,
              "popover \(String(describing: popover?.frame))")
        store.showingAccounts = false
        _ = await waitFor(seconds: 1) { popover?.isVisible != true }
        check("the popover closes when the store says so", popover?.isVisible != true)

        await checkUsageListLayout(now: now)
    }

    /// Wrapping makes a row taller, so rows with the same windows must be the same height at every text size.
    private static func checkUsageListLayout(now: Date) async {
        typealias F = RouterFixture
        var labels = F.labels
        labels.rename(F.work, to: "A label far too long to fit the name column of the account list")
        guard let board = F.board(now: now, labels: labels) else { return check("the account list builds", false) }
        for size in [ThemeTextSize.standard, .large, .larger] {
            var theme = PanelTheme()
            theme.textSize = size
            let frames = FrameLog()
            guard let (_, fitted) = await UsageRender.popover(board, now: now, theme: theme, frames: frames) else {
                check("the account list renders at \(size.label) text", false)
                continue
            }
            let heights = board.accounts.map { frames.frames["usage-row-\($0.id)"]?.height ?? 0 }
            let twoBars = [F.work, F.personal, F.pro, F.codex].compactMap { frames.frames["usage-row-\($0)"]?.height }
            check("at \(size.label) text the popover keeps its width and every row renders", fitted.width == UsagePopover.width && heights.allSatisfy { $0 > 0 },
                  "\(fitted) \(heights)")
            check("at \(size.label) text a long name truncates instead of wrapping: every two-bar row is the same height",
                  twoBars.count == 4 && Set(twoBars.map { Int($0.rounded()) }).count == 1, "\(twoBars)")
            let stale = frames.frames["usage-row-\(F.team)"]?.height ?? 0, key = frames.frames["usage-row-\(UsageBoard.keyID)"]?.height ?? 0
            check("at \(size.label) text This key and the greyed row are no taller than a two-bar row",
                  key > 0 && stale > 0 && key <= (twoBars.first ?? 0) + 0.5 && stale <= (twoBars.first ?? 0) + 0.5, "key \(key) stale \(stale) two \(twoBars)")
        }
    }

    static func renderUsageAccounts(prefix: String) async {
        let now = Date()
        guard let board = RouterFixture.board(now: now) else { return }
        for dark in [false, true] {
            UsageRender.write(await UsageRender.popover(board, now: now.addingTimeInterval(61), dark: dark)?.rep,
                              "\(prefix)-usage-popover\(dark ? "-dark" : "").png")
        }
        var large = PanelTheme()
        large.textSize = .large
        UsageRender.write(await UsageRender.popover(board, now: now.addingTimeInterval(61), theme: large)?.rep, "\(prefix)-usage-popover-large.png")
        var empty = RouterFixture.report(RouterFixture.body(personal: RouterFixture.budget(now: now), providers: []), at: now)!
        empty.server = "localhost:20128"
        let emptyBoard = UsageBoard(report: empty, labels: AccountLabels(), now: now)
        for dark in [false, true] {
            UsageRender.write(await UsageRender.popover(emptyBoard, now: now.addingTimeInterval(61), dark: dark)?.rep,
                              "\(prefix)-usage-empty\(dark ? "-dark" : "").png")
        }

        var report = RouterFixture.report(RouterFixture.multi(now: now), at: now)!
        var roster = RouterFixture.roster(now: now)
        report = roster.record(report)
        let store = SessionStore(engine: .resolve())
        store.applyRouterReport(report)
        store.renameAccount(RouterFixture.personal, to: "Personal Max")
        store.refresh()
        while let task = store.refreshTask { await task.value }
        store.resetForOpen()
        for dark in [false, true] {
            guard let (data, size) = await PanelRender.png(of: store, dark: dark) else { continue }
            let name = dark ? "usage-accounts-dark" : "usage-accounts"
            try? data.write(to: URL(fileURLWithPath: "\(prefix)-\(name).png"))
            print("wrote \(prefix)-\(name).png \(Int(size.width))x\(Int(size.height))")
        }
        if let sections = RouterFixture.sectionsBoard(now: now) {
            for dark in [false, true] {
                UsageRender.write(await UsageRender.popover(sections, now: now.addingTimeInterval(61), dark: dark)?.rep,
                                  "\(prefix)-usage-sections\(dark ? "-dark" : "").png")
            }
        }
    }
}
