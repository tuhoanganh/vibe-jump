import AppKit

if let flag = CommandLine.arguments.firstIndex(of: "--hooks") {
    exit(HookInstaller.runCommandLine(Array(CommandLine.arguments[(flag + 1)...]), supportDir: MainActor.assumeIsolated { AppDelegate.supportDir }))
}

MainActor.assumeIsolated { NSApplication.shared.mainMenu = MainMenu.make() }

if CommandLine.arguments.contains("--selftest") {
    // Overlay scrollers, as with Automatic scroll bars on a trackpad, whether or not a mouse is attached; the scroller checks need that worst case.
    let given = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
    UserDefaults.standard.setVolatileDomain(given.merging(["AppleShowScrollBars": "WhenScrolling"]) { given, _ in given }, forName: UserDefaults.argumentDomain)
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in exit(await SelfTest.run()) }
        app.run()
    }
}

if let flag = CommandLine.arguments.firstIndex(of: "--render-panel"), CommandLine.arguments.count > flag + 1 {
    let prefix = CommandLine.arguments[flag + 1]
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in exit(await SelfTest.renderPanels(prefix: prefix)) }
        app.run()
    }
}

if let flag = CommandLine.arguments.firstIndex(of: "--render-settings"), CommandLine.arguments.count > flag + 1 {
    let dir = CommandLine.arguments[flag + 1]
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in exit(await SelfTest.renderSettings(into: dir)) }
        app.run()
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
