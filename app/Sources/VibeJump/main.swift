import AppKit

if let flag = CommandLine.arguments.firstIndex(of: "--hooks") {
    exit(HookInstaller.runCommandLine(Array(CommandLine.arguments[(flag + 1)...]), supportDir: MainActor.assumeIsolated { AppDelegate.supportDir }))
}

if CommandLine.arguments.contains("--selftest") {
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

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
