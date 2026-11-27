import AppKit

/// Who gets the keyboard when the panel shows. A click or hotkey takes it, and a panel that opened by itself leaves it with the app the user is typing in.
enum PanelFocus {
    case take
    case leave

    @MainActor func show(_ popover: NSPopover, relativeTo rect: NSRect, of view: NSView) {
        popover.show(relativeTo: rect, of: view, preferredEdge: .minY)
        if self == .take {
            NSApp.activate()
            popover.contentViewController?.view.window?.makeKey()
        }
    }
}
