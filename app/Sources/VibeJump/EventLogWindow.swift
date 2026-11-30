import AppKit
import Combine
import SwiftUI

@MainActor
final class EventLogWindow {
    private let log: HookEventLog
    private let snapshotPath: String?
    private var window: NSWindow?
    private var observer: AnyCancellable?

    init(log: HookEventLog, snapshotPath: String?) {
        self.log = log
        self.snapshotPath = snapshotPath
    }

    func show() {
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: EventLogView(log: log)))
            window.title = "VibeJump Event Log"
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            window.setContentSize(NSSize(width: 860, height: 480))
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
            if snapshotPath != nil { watchForSnapshots() }
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    // objectWillChange fires before the value lands, so the debounce is also what lets the view update first.
    private func watchForSnapshots() {
        observer = log.objectWillChange
            .debounce(for: .milliseconds(200), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.writeSnapshot() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            MainActor.assumeIsolated { self?.writeSnapshot() }
        }
    }

    private func writeSnapshot() {
        guard let path = snapshotPath, let view = window?.contentView else { return }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
