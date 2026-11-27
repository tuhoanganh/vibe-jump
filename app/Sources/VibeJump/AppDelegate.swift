import AppKit
import Combine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let engine = Engine.resolve()
    private lazy var store = SessionStore(engine: engine, defaults: defaults)
    private let hotkey = HotkeyManager()
    private let popover = NSPopover()
    private var statusItem: NSStatusItem?
    private var settingsWindow: NSWindow?
    private var keyMonitor: Any?
    private var mouseMonitor: Any?
    private var panelTouched = false
    private var panelAutoOpened = false
    private var hoverClose: HoverClose?
    private var hoverTimer: Timer?
    private let defaults = AppDelegate.supportDirOverride == nil ? UserDefaults.standard : UserDefaults(suiteName: "local.vibejump.test") ?? .standard
    private lazy var routerPoller = RouterUsagePoller(defaults: defaults) { [weak self] report in
        self?.store.applyRouterReport(report)
    }
    private var sounds: [AttentionSound: NSSound] = [:]
    private var stateObserver: AnyCancellable?
    private var lastClose = Date.distantPast
    private var anchorWindow: NSWindow?
    private let eventLog = HookEventLog()
    private var hookServer: HookServer?
    private var hookConfig: HookServerConfig?
    private var wroteCurlConfig = false
    private static let supportDirOverride = ProcessInfo.processInfo.environment["VIBE_JUMP_SUPPORT_DIR"].flatMap { $0.isEmpty ? nil : $0 }
    static let supportDir = AppDelegate.supportDirOverride.map { URL(fileURLWithPath: $0, isDirectory: true) }
        ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("VibeJump")
    private let supportDir = AppDelegate.supportDir
    private var panelSnapshotter: PanelSnapshotter?
    private var eventLogWindow: EventLogWindow?
    private let tunnelTokens = TunnelTokens()
    private lazy var tunnelManager = TunnelManager(engine: engine, tokens: tunnelTokens)
    private var tunnelObserver: AnyCancellable?
    private var lookObserver: AnyCancellable?
    private var appliedLook: MenuBarLook?
    private let pulseView = NSImageView()
    private var blankIcon: NSImage?
    private var buttonFrameObserver: NSObjectProtocol?
    private var settingsCloseObserver: NSObjectProtocol?
    private var panelFrameObservers: [NSObjectProtocol] = []
    private weak var panelAnchorView: NSView?
    private var anchorBottomEdge: CGFloat? { panelAnchorView?.window?.frame.minY }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        store.onCommand = { [weak self] command in
            switch command {
            case .closePanel: self?.closePanel()
            case .openSettings: self?.showSettings()
            case .quit: NSApp.terminate(nil)
            case .refreshUsage: self?.routerPoller.refresh()
            }
        }

        store.onAttention = { [weak self] event in self?.attend(event) }

        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked)
        item.button?.imagePosition = .imageLeading
        statusItem = item

        Glyph.shared = Glyph.load(from: supportDir)
        if let glyph = Glyph.shared {
            installPulseView(on: item.button!)
            lookObserver = Publishers.MergeMany(
                store.$state.map { _ in () }.eraseToAnyPublisher(),
                store.$live.map { _ in () }.eraseToAnyPublisher(),
                store.$agents.map { _ in () }.eraseToAnyPublisher())
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.updateGlyphItem(glyph) } }
        }

        stateObserver = store.$state.sink { [weak self] state in
            if Glyph.shared == nil { self?.updateStatusItem(state) }
            if case .loaded(let snapshot) = state { self?.tunnelManager.setHosts(snapshot.hosts.map(\.key)) }
        }
        tunnelObserver = tunnelManager.$phases.sink { [weak self] phases in
            self?.store.tunnels = phases
            self?.eventLog.tunnels = phases
        }

        hotkey.onTrigger = { [weak self] in
            MainActor.assumeIsolated { self?.togglePanel() }
        }
        // A test build with its own support dir runs beside the installed app, so it must not take that app's hotkey.
        if Self.supportDirOverride == nil { hotkey.register() }
        store.theme = PanelTheme(defaults: defaults)
        store.start()
        routerPoller.start()
        preloadSounds()
        startHookServer()
        HookInstaller.upgradeIfStale(supportDir: supportDir, isTestInstance: Self.supportDirOverride != nil)

        let args = CommandLine.arguments
        let snapshotPath = args.firstIndex(of: "--event-log-snapshot").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        eventLogWindow = EventLogWindow(log: eventLog, snapshotPath: snapshotPath)
        if snapshotPath != nil || args.contains("--open-event-log-on-launch") { eventLogWindow?.show() }

        if let flag = args.firstIndex(of: "--panel-snapshot"), args.indices.contains(flag + 1) {
            panelSnapshotter = PanelSnapshotter(store: store, path: args[flag + 1])
        }

        if CommandLine.arguments.contains("--open-panel-on-launch") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.showPanel() }
        }

        AppLog.write("app launched active=\(NSApp.isActive)")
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

    private func showPanel(attention: SessionKey? = nil, timed: Bool = false) {
        guard let button = statusItem?.button, !popover.isShown else { return }
        panelAutoOpened = attention != nil
        panelTouched = false
        store.resetForOpen()
        if let attention { store.presentAttention(attention, done: timed) }
        let controller = FirstMouseHostingController(rootView: PanelView(store: store))
        controller.sizingOptions = .preferredContentSize
        popover.contentViewController = controller
        // AppKit closes a transient popover when the app goes inactive, and the first show in a process briefly activates it.
        popover.behavior = attention == nil ? .transient : .applicationDefined
        let (anchorView, anchorRect) = popoverAnchor(for: button)
        popover.show(relativeTo: anchorRect, of: anchorView, preferredEdge: .minY)
        observePanelFrame(anchorView: anchorView)
        let key = popover.contentViewController?.view.window?.isKeyWindow ?? false
        AppLog.write("panel shown active=\(NSApp.isActive) key=\(key)")
        if let attention {
            AppLog.write("panel auto-open \(attention.host) \(attention.sessionId.prefix(8))\(timed ? " timed" : "")")
        } else {
            NSApp.activate()
            popover.contentViewController?.view.window?.makeKey()
        }
        store.setPanelVisible(true)
        installKeyMonitor()
        routerPoller.setVisible(.panel, true)
    }

    // Cocoa coordinates. top above anchorBottom means the panel overlaps the menu bar.
    private func observePanelFrame(anchorView: NSView) {
        panelFrameObservers.forEach(NotificationCenter.default.removeObserver)
        panelFrameObservers = []
        panelAnchorView = anchorView
        guard let window = popover.contentViewController?.view.window else { return }
        let log = { [weak self] (why: String) in
            MainActor.assumeIsolated { self?.logPanelFrame(why) }
        }
        log("show")
        keepPanelBelowAnchor()
        log("placed")
        for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification] {
            panelFrameObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.keepPanelBelowAnchor() }
                log("change")
            })
        }
    }

    // The popover is placed for its first, short height, and AppKit keeps the bottom edge when the content grows, so the panel can end up above the menu bar, or detached below its anchor. Move it back so its top meets the anchor; setting positioningRect again does not re-place a shown popover.
    private func keepPanelBelowAnchor() {
        guard popover.isShown, let window = popover.contentViewController?.view.window,
              let anchor = anchorBottomEdge, abs(window.frame.maxY - anchor) > 1 else { return }
        window.setFrameOrigin(NSPoint(x: window.frame.minX, y: anchor - window.frame.height))
        logPanelFrame("moved")
    }

    private func logPanelFrame(_ why: String) {
        guard let frame = popover.contentViewController?.view.window?.frame else { return }
        let anchorBottom = anchorBottomEdge.map { String(Int($0)) } ?? "?"
        let screenTop = (panelAnchorView?.window?.screen?.frame.maxY).map { String(Int($0)) } ?? "?"
        AppLog.write("panel frame \(why) top=\(Int(frame.maxY)) bottom=\(Int(frame.minY)) h=\(Int(frame.height)) anchorBottom=\(anchorBottom) screenTop=\(screenTop)")
    }

    private func attend(_ event: AttentionEvent) {
        let decision = AttentionPolicy(defaults: defaults).decide(event, shown: popover.isShown, auto: panelAutoOpened, asking: !store.held.isEmpty)
        switch decision.panel {
        case .open(let key, let timed):
            showPanel(attention: key, timed: timed)
            armHoverClose(timed)
        case .select(let key, let timed):
            store.select(key, expand: timed)
            armHoverClose(timed)
        case .close:
            // A replaced ask empties the store for a moment before the new one is held.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                MainActor.assumeIsolated { self?.autoClose() }
            }
        case .none:
            if event == .emptied { AppLog.write("panel stays shown=\(popover.isShown) auto=\(panelAutoOpened)") }
        }
        // The sound goes last so the panel never waits on audio.
        if let sound = decision.sound { play(sound) }
    }

    // The first play in a process pays the audio device start, so it is paid here and not on the first real alert.
    private func preloadSounds() {
        for sound in AttentionSound.allCases { sounds[sound] = NSSound(named: NSSound.Name(sound.rawValue)) }
        guard let warm = sounds[.done] else { return }
        DispatchQueue.main.async {
            let volume = warm.volume
            warm.volume = 0
            let started = DispatchTime.now()
            warm.play()
            warm.stop()
            warm.volume = volume
            AppLog.write("sound warm-up ms=\(Self.milliseconds(since: started))")
        }
    }

    private func play(_ sound: AttentionSound) {
        let started = DispatchTime.now()
        let cached = sounds[sound]
        if cached?.isPlaying == true { cached?.stop() }
        let played = cached?.play() ?? false
        AppLog.write("sound \(sound) \(sound.rawValue) played=\(played) ms=\(Self.milliseconds(since: started))")
    }

    private static func milliseconds(since start: DispatchTime) -> Int {
        Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
    }

    private func armHoverClose(_ timed: Bool) {
        stopHoverClose()
        guard timed else { return }
        hoverClose = HoverClose(openedAt: Date(), delay: AttentionPolicy(defaults: defaults).closeDelay)
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.hoverTick() }
        }
    }

    private func stopHoverClose() {
        hoverTimer?.invalidate()
        hoverTimer = nil
        hoverClose = nil
    }

    private func hoverTick() {
        guard popover.isShown, panelAutoOpened, var hover = hoverClose else { return stopHoverClose() }
        let now = Date()
        let inside = popover.contentViewController?.view.window?.frame.contains(NSEvent.mouseLocation) ?? false
        if hover.sample(inside: inside, at: now) { AppLog.write("panel linger-close pointer inside") }
        hoverClose = hover
        guard let closeAt = hover.closeTime, now >= closeAt else { return }
        stopHoverClose()
        if !store.held.isEmpty || panelTouched {
            AppLog.write("panel linger-close skipped held=\(store.held.count) touched=\(panelTouched)")
            return
        }
        closePanel()
        AppLog.write("panel auto-close done")
    }

    private func autoClose() {
        guard store.held.isEmpty, popover.isShown, panelAutoOpened else {
            AppLog.write("panel auto-close skipped held=\(store.held.count) shown=\(popover.isShown) auto=\(panelAutoOpened)")
            return
        }
        let hide = NSApp.isActive
        closePanel()
        if hide { NSApp.hide(nil) }
        AppLog.write("panel auto-close hide=\(hide)")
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

    func popoverWillClose(_ notification: Notification) {
        let key = popover.contentViewController?.view.window?.isKeyWindow ?? false
        AppLog.write("panel will close active=\(NSApp.isActive) key=\(key) event=\(NSApp.currentEvent.map { String($0.type.rawValue) } ?? "none") auto=\(panelAutoOpened)")
    }

    func popoverDidClose(_ notification: Notification) {
        lastClose = Date()
        stopHoverClose()
        AppLog.write("panel closed auto=\(panelAutoOpened)")
        panelAutoOpened = false
        store.setPanelVisible(false)
        routerPoller.setVisible(.panel, false)
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        popover.contentViewController = nil
        panelFrameObservers.forEach(NotificationCenter.default.removeObserver)
        panelFrameObservers = []
        anchorWindow?.orderOut(nil)
    }

    private func installKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.popover.contentViewController?.view.window,
                  event.window === window else { return event }
            self.touchPanel()
            let keyCode = event.keyCode
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
            let consumed = MainActor.assumeIsolated { self.handle(keyCode: keyCode, mods: mods, key: key) }
            return consumed ? nil : event
        }
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            if let self, event.window === self.popover.contentViewController?.view.window { self.touchPanel() }
            return event
        }
    }

    private func touchPanel() {
        panelTouched = true
        if popover.behavior != .transient { popover.behavior = .transient }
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

        if store.renaming != nil, plain, keyCode == 53 { store.cancelRename(); return true }
        if store.showingAccounts, plain, keyCode == 53 { store.showingAccounts = false; return true }

        if AnswerKeys.fieldOwns(keyCode: keyCode, typing: store.answerFieldFocused && plain) { return false }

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
        tunnelManager.setLocalPort(config.port)
        let server = HookServer(
            config: config,
            tunnels: tunnelTokens,
            handler: { request in
                await MainActor.run {
                    log.record(request)
                    store.apply(request)
                }
                return await store.reply(to: request)
            },
            statusline: { post in
                await MainActor.run { store.applyStatusline(post) }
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
        tunnelManager.stopAll()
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
            let window = SettingsView.makeWindow(
                SettingsView(hotkey: hotkey, store: store, enginePath: engine.path, eventLog: eventLog, defaults: defaults, router: routerPoller,
                             useNewPort: { [weak self] in self?.useNewHookPort() },
                             settingsFile: HookInstaller.userSettingsFile))
            window.title = "VibeJump Settings"
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
            settingsCloseObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.routerPoller.setVisible(.settings, false) }
            }
        }
        if SettingsPane.stored(in: defaults) == .usage { routerPoller.setVisible(.settings, true) }
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func updateGlyphItem(_ glyph: NSImage) {
        guard let button = statusItem?.button else { return }
        let look = MenuBarLook.make(cards: store.cards, state: store.state)
        guard look != appliedLook else { return }
        appliedLook = look
        button.attributedTitle = look.attributedTitle()
        guard look.pulses else {
            pulseView.layer?.removeAnimation(forKey: "pulse")
            pulseView.isHidden = true
            button.image = look.icon(glyph)
            return
        }
        let blank = blankIcon ?? NSImage(size: glyph.size, flipped: false) { _ in true }
        blankIcon = blank
        button.image = blank
        pulseView.image = look.icon(glyph)
        pulseView.isHidden = false
        placePulseView()
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1.0
        fade.toValue = Pulse.low
        fade.duration = Pulse.period
        fade.autoreverses = true
        fade.repeatCount = .infinity
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        pulseView.layer?.add(fade, forKey: "pulse")
    }

    private func installPulseView(on button: NSStatusBarButton) {
        pulseView.wantsLayer = true
        pulseView.isHidden = true
        button.addSubview(pulseView)
        button.postsFrameChangedNotifications = true
        buttonFrameObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: button, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.placePulseView() }
        }
    }

    private func placePulseView() {
        guard let button = statusItem?.button, let cell = button.cell as? NSButtonCell else { return }
        pulseView.frame = cell.imageRect(forBounds: button.bounds)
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
