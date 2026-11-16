import AppKit
import Combine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let engine = Engine.resolve()
    private lazy var store = SessionStore(engine: engine)
    private let hotkey = HotkeyManager()
    private let popover = NSPopover()
    private var statusItem: NSStatusItem?
    private var settingsWindow: NSWindow?
    private var keyMonitor: Any?
    private var stateObserver: AnyCancellable?
    private var lastClose = Date.distantPast
    private var anchorWindow: NSWindow?
    private let eventLog = HookEventLog()
    private var hookServer: HookServer?
    private var hookConfig: HookServerConfig?
    private var wroteCurlConfig = false
    private let supportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("VibeJump")
    private var eventLogWindow: EventLogWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        store.onCommand = { [weak self] command in
            switch command {
            case .closePanel: self?.closePanel()
            case .openSettings: self?.showSettings()
            case .quit: NSApp.terminate(nil)
            }
        }

        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked)
        item.button?.imagePosition = .imageLeading
        statusItem = item

        stateObserver = store.$state.sink { [weak self] state in self?.updateStatusItem(state) }

        hotkey.onTrigger = { [weak self] in
            MainActor.assumeIsolated { self?.togglePanel() }
        }
        hotkey.register()
        store.start()
        startHookServer()

        let args = CommandLine.arguments
        let snapshotPath = args.firstIndex(of: "--event-log-snapshot").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        eventLogWindow = EventLogWindow(log: eventLog, snapshotPath: snapshotPath)
        if snapshotPath != nil || args.contains("--open-event-log-on-launch") { eventLogWindow?.show() }

        if CommandLine.arguments.contains("--open-panel-on-launch") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.showPanel() }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let engine = engine
        for url in urls {
            AppLog.write("url \(url.absoluteString)")
            Task.detached {
                do { try await engine.open(url: url) } catch {
                    AppLog.write("url handling failed: \(error.localizedDescription)")
                }
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !popover.isShown { showPanel() }
        return false
    }

    @objc private func statusItemClicked() {
        // A transient popover is already closing by the time the click lands on the status item.
        if Date().timeIntervalSince(lastClose) < 0.2 { return }
        togglePanel()
    }

    private func togglePanel() {
        if popover.isShown { closePanel() } else { showPanel() }
    }

    private func showPanel() {
        guard let button = statusItem?.button, !popover.isShown else { return }
        store.resetForOpen()
        let host = NSHostingController(rootView: PanelView(store: store))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        let (anchorView, anchorRect) = popoverAnchor(for: button)
        popover.show(relativeTo: anchorRect, of: anchorView, preferredEdge: .minY)
        NSApp.activate()
        popover.contentViewController?.view.window?.makeKey()
        store.setPanelVisible(true)
        installKeyMonitor()
    }

    // Menu bar managers (Bartender) and a full notch bar can push the status item offscreen. The hotkey must still open the panel, so anchor it to a 1pt window at the top right instead.
    private func popoverAnchor(for button: NSStatusBarButton) -> (NSView, NSRect) {
        if let window = button.window, let screen = window.screen, screen.frame.intersects(window.frame) {
            return (button, button.bounds)
        }
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let origin = NSPoint(x: screen.visibleFrame.maxX - 240, y: screen.visibleFrame.maxY)
        let window = anchorWindow ?? NSWindow(contentRect: NSRect(origin: origin, size: NSSize(width: 1, height: 1)),
                                              styleMask: .borderless, backing: .buffered, defer: false)
        window.setFrameOrigin(origin)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.level = .statusBar
        window.orderFrontRegardless()
        anchorWindow = window
        let view = window.contentView ?? NSView()
        return (view, view.bounds)
    }

    private func closePanel() {
        popover.performClose(nil)
    }

    func popoverDidClose(_ notification: Notification) {
        lastClose = Date()
        store.setPanelVisible(false)
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        popover.contentViewController = nil
        anchorWindow?.orderOut(nil)
    }

    private func installKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.popover.contentViewController?.view.window,
                  event.window === window else { return event }
            let keyCode = event.keyCode
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
            let consumed = MainActor.assumeIsolated { self.handle(keyCode: keyCode, mods: mods, key: key) }
            return consumed ? nil : event
        }
    }

    private func handle(keyCode: UInt16, mods: NSEvent.ModifierFlags, key: String) -> Bool {
        let plain = mods.isEmpty
        let cmd = mods == .command

        if store.pendingKill != nil {
            switch keyCode {
            case 53: store.cancelKill()
            case 36, 76: store.confirmKill()
            default: break
            }
            return true
        }

        if store.route == .newSession {
            switch keyCode {
            case 53 where plain: store.closeNewSession(); return true
            case 36 where plain, 76 where plain: store.submitNewSession(); return true
            case 18 where cmd: store.draft.kind = .claude; return true
            case 19 where cmd: store.draft.kind = .ssh; return true
            default: return false
            }
        }

        switch keyCode {
        case 126 where plain: store.moveSelection(-1); return true
        case 125 where plain: store.moveSelection(1); return true
        case 36 where plain, 76 where plain: store.attachSelected(); return true
        case 53 where plain: closePanel(); return true
        case 51 where cmd: store.requestKillSelected(); return true
        default: break
        }
        guard cmd else { return false }
        switch key {
        case "n": store.openNewSession()
        case "r": store.refresh()
        case ",": showSettings()
        case "l": showEventLog()
        default: return false
        }
        return true
    }

    private func startHookServer() {
        do { launchHookServer(try HookServerConfig.loadOrCreate(in: supportDir)) } catch {
            AppLog.write("hook server config failed: \(error)")
            eventLog.serverState = .failed("\(error)")
        }
    }

    private func launchHookServer(_ config: HookServerConfig) {
        let log = eventLog
        let store = store
        hookConfig = config
        let server = HookServer(
            config: config,
            handler: { request in
                await MainActor.run {
                    log.record(request)
                    store.apply(request)
                }
                return .empty
            },
            onReject: { rejection, method, path in
                Task { @MainActor in log.record(rejection: rejection, method: method, path: path) }
            },
            onState: { [weak self] state in
                Task { @MainActor in
                    log.serverState = state
                    if case .listening = state { self?.publishCurlConfig(config) }
                }
            })
        hookServer = server
        server.start()
    }

    private func publishCurlConfig(_ config: HookServerConfig) {
        guard config == hookConfig else { return }
        do {
            try HookInstaller.writeCurlConfig(config, in: supportDir)
            wroteCurlConfig = true
        } catch {
            AppLog.write("hook.curlrc write failed: \(error)")
        }
    }

    private func useNewHookPort() {
        do {
            let current = try hookConfig ?? HookServerConfig.loadOrCreate(in: supportDir)
            let next = try current.replacingPort(in: supportDir)
            hookServer?.stop()
            launchHookServer(next)
        } catch {
            AppLog.write("new hook port failed: \(error)")
            eventLog.serverState = .failed("\(error)")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        hookServer?.stop()
        if wroteCurlConfig { HookInstaller.removeCurlConfig(in: supportDir) }
    }

    private func showEventLog() {
        closePanel()
        eventLogWindow?.show()
    }

    private func showSettings() {
        closePanel()
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(
                rootView: SettingsView(hotkey: hotkey, enginePath: engine.path, eventLog: eventLog,
                                       useNewPort: { [weak self] in self?.useNewHookPort() },
                                       settingsFile: HookInstaller.userSettingsFile)))
            window.title = "VibeJump Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func updateStatusItem(_ state: LoadState) {
        guard let button = statusItem?.button else { return }
        let symbol = NSImage(systemSymbolName: "terminal", accessibilityDescription: "VibeJump")
        symbol?.isTemplate = true
        button.image = symbol

        let title = NSMutableAttributedString()
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        switch (state.snapshot, state) {
        case (nil, .failed):
            title.append(NSAttributedString(string: " !", attributes: [.font: font]))
        case (let snapshot?, _):
            title.append(NSAttributedString(string: " \(snapshot.sessions.count)", attributes: [.font: font]))
            if snapshot.sessions.contains(where: { $0.status == .working }) {
                title.append(NSAttributedString(string: " ●", attributes: [
                    .font: NSFont.systemFont(ofSize: 7),
                    .foregroundColor: NSColor.systemGreen,
                    .baselineOffset: 3,
                ]))
            }
        default: break
        }
        button.attributedTitle = title
    }
}
