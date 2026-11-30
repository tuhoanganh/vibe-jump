import AppKit

/// Who gets the keyboard when the panel shows. A manual open takes it, and an auto-open leaves it with the app the user is typing in.
enum PanelFocus {
    case take
    case leave

    @MainActor func show(_ popover: NSPopover, relativeTo rect: NSRect, of view: NSView) {
        let wasActive = NSApp.isActive
        popover.show(relativeTo: rect, of: view, preferredEdge: .minY)
        switch self {
        case .take:
            NSApp.activate()
            popover.contentViewController?.view.window?.makeKey()
        case .leave:
            // AppKit makes a popover shown from a status item the key window without bringing the app to the front, so the filter field would take the keystrokes meant for the app in front.
            if !wasActive { NSApp.deactivate() }
        }
    }
}
