import AppKit
import SwiftUI

extension SelfTest {
    static func checkPanelLayout(_ engine: Engine) async {
        let store = await loadedStore(engine)
        let reply = richReply
        store.apply(hook(.stop(lastAssistantMessage: reply), session: "L1", pane: "%3", at: Date().addingTimeInterval(-100)))
        store.apply(hook(.stop(lastAssistantMessage: reply), session: "L2", pane: "%0", at: Date().addingTimeInterval(-90)))
        store.apply(hook(.stop(lastAssistantMessage: reply), session: "L3", host: nil, pane: nil, iterm: "w0t1p0:AAAAAAAA-1111-2222-3333-444444444444", cwd: "/work/last", at: Date().addingTimeInterval(-80)))
        store.resetForOpen()
        let ids = store.filtered.map(\.id)
        let firstKey = store.filtered.first?.sessionKey
        guard let first = ids.first, let last = ids.last, ids.count >= 3 else { check("the layout fixture has three cards", false, "\(ids)"); return }

        let frames = FrameLog()
        let controller = FirstMouseHostingController(rootView: PanelView(store: store).environment(\.frameLog, frames))
        controller.sizingOptions = .preferredContentSize
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let anchor = NSWindow(contentRect: NSRect(x: screen.visibleFrame.maxX - 240, y: screen.visibleFrame.maxY - 1, width: 1, height: 1),
                              styleMask: .borderless, backing: .buffered, defer: false)
        anchor.isReleasedWhenClosed = false
        anchor.orderFrontRegardless()
        let popover = NSPopover()
        popover.animates = false
        popover.behavior = .applicationDefined
        popover.contentViewController = controller
        popover.show(relativeTo: anchor.contentView!.bounds, of: anchor.contentView!, preferredEdge: .minY)
        defer { popover.close(); anchor.orderOut(nil) }
        guard controller.view.window != nil else { check("the popover has a window", false); return }
        try? await Task.sleep(for: .milliseconds(400))

        func measure(_ step: String) async -> (ok: Bool, detail: String) {
            try? await Task.sleep(for: .milliseconds(500))
            let view = controller.view.bounds.height
            let root = frames.frames["panel"]?.height ?? -1
            let top = (frames.frames["search"]?.minY ?? -1) - (frames.frames["panel"]?.minY ?? 0)
            let preferred = controller.preferredContentSize.height
            let ok = abs(view - root) <= 1 && abs(top) <= 1 && abs(preferred - root) <= 1
            return (ok, "\(step): hosted view \(Int(view)) swiftui root \(Int(root)) search top \(Int(top)) preferred \(Int(preferred))")
        }
        for (name, id) in [("first", first), ("last", last)] {
            store.toggleExpanded(id)
            let opened = await measure("\(name) card expanded")
            check("the popover window matches the content after the \(name) card expands", opened.ok, opened.detail)
            store.toggleExpanded(id)
            let closed = await measure("\(name) card collapsed")
            check("the popover window matches the content after the \(name) card collapses", closed.ok, closed.detail)
        }

        guard let firstKey else { check("the first layout card has a session key", false); return }
        store.presentAttention(firstKey, done: true)
        store.toggleExpanded(first)
        let focused = await measure("focused")
        check("the popover window matches the content in focus mode", focused.ok && store.hiddenCount > 0, focused.detail)
        let focusedHeight = controller.view.bounds.height
        store.showAll()
        let widened = await measure("focus left")
        check("the popover window matches the content after leaving focus", widened.ok, widened.detail)
        check("leaving focus grows the panel", controller.view.bounds.height > focusedHeight + 1, "focused \(Int(focusedHeight)) all \(Int(controller.view.bounds.height))")
        store.presentAttention(firstKey, done: true)
        let reopened = await measure("focused again")
        store.showAll()
        let back = await measure("focus left again")
        check("the popover window matches the content when an expanded focus is left", reopened.ok && back.ok, "\(reopened.detail); \(back.detail)")
    }

    static func findViews<T: NSView>(_ type: T.Type, in root: NSView?) -> [T] {
        guard let root else { return [] }
        return ((root as? T).map { [$0] } ?? []) + root.subviews.flatMap { findViews(type, in: $0) }
    }
}
