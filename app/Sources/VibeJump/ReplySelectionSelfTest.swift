import AppKit
import Foundation

extension SelfTest {
    private static let selectionReply = """
    Start of the reply, with `inline code` and a [link](https://example.com/a).

    - first item
    - second item

    | Name | Value |
    |---|---|
    | alpha | 1 |
    | beta | 2 |

    ```
    let x = 1
    ```

    End of the reply.
    """

    private static let selectionPlain = "Start of the reply, with inline code and a link.\n•\tfirst item\n•\tsecond item\nName\tValue\nalpha\t1\nbeta\t2\nlet x = 1\nEnd of the reply."

    static func checkReplySelection(_ engine: Engine) async {
        let fixture = await richStore(engine, reply: selectionReply)
        defer { fixture.store.answer(fixture.heldKey, .deny) }
        let frames = FrameLog()
        let (window, size) = await hostPanel(fixture.store, frames: frames)
        defer { window.orderOut(nil) }
        try? await Task.sleep(for: .milliseconds(400))
        guard let box = frames.frames["reply-box"], let viewport = frames.frames["viewport"], viewport.contains(box) else {
            check("the selection reply box shows whole inside the list", false, "box \(String(describing: frames.frames["reply-box"])), viewport \(String(describing: frames.frames["viewport"]))")
            return
        }
        let first = NSPoint(x: box.minX + 14, y: size.height - (box.minY + 50))
        let last = NSPoint(x: box.minX + 60, y: size.height - (box.maxY - 18))

        func selected() -> (responder: String, text: String) {
            guard let view = window.firstResponder as? NSTextView else { return (String(describing: window.firstResponder.map { type(of: $0) }), "") }
            return ("\(type(of: view))", (view.string as NSString).substring(with: view.selectedRange()))
        }

        drag(window, from: first, to: last)
        try? await Task.sleep(for: .milliseconds(200))
        let dragged = selected()
        check("a drag from the first paragraph of a reply to the last selects across every block",
              ["of the reply, with", "second item", "alpha", "beta", "let x = 1", "End of"].allSatisfy(dragged.text.contains),
              "first responder \(dragged.responder), selected \(dragged.text.debugDescription)")
        check("a drag inside the reply neither selects nor opens the card", fixture.store.selection == fixture.top && fixture.store.pendingAction == nil,
              "selection \(String(describing: fixture.store.selection))")

        press(window, at: first)
        try? await Task.sleep(for: .milliseconds(100))
        typeCommand(window, "a", keyCode: 0)
        try? await Task.sleep(for: .milliseconds(100))
        let all = selected()
        let copied = NSPasteboard(name: NSPasteboard.Name("vj-selftest-\(getpid())"))
        defer { copied.releaseGlobally() }
        copied.clearContents()
        let wrote = (window.firstResponder as? NSTextView)?.writeSelection(to: copied, types: [.string]) ?? false
        check("Command-A in the reply selects the whole reply and copies it as plain text",
              wrote && copied.string(forType: .string) == selectionPlain,
              "first responder \(all.responder), selected \(all.text.debugDescription), copied \(String(describing: copied.string(forType: .string)?.debugDescription))")
    }

    private static func drag(_ window: NSWindow, from start: NSPoint, to end: NSPoint) {
        func event(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
        }
        let steps = (1...8).map { k in NSPoint(x: start.x + (end.x - start.x) * CGFloat(k) / 8, y: start.y + (end.y - start.y) * CGFloat(k) / 8) }
        for point in steps { if let moved = event(.leftMouseDragged, point) { NSApp.postEvent(moved, atStart: false) } }
        if let up = event(.leftMouseUp, end) { NSApp.postEvent(up, atStart: false) }
        if let down = event(.leftMouseDown, start) { window.sendEvent(down) }
    }

    /// The way NSApplication delivers a Command key to its key window: key equivalents first, then the first responder.
    private static func typeCommand(_ window: NSWindow, _ key: String, keyCode: UInt16) {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
                                           isARepeat: false, keyCode: keyCode) else { return }
        if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
    }
}
