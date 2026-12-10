import AppKit

if let flag = CommandLine.arguments.firstIndex(of: "--hooks") {
    exit(HookInstaller.runCommandLine(Array(CommandLine.arguments[(flag + 1)...]), supportDir: MainActor.assumeIsolated { AppDelegate.supportDir }))
}

if CommandLine.arguments.contains("--uninstall") {
    exit(MainActor.assumeIsolated {
        AppUninstall.run(CommandLine.arguments, supportDir: AppDelegate.supportDir, isTestInstance: AppDelegate.supportDirOverride != nil)
    })
}

if let flag = CommandLine.arguments.firstIndex(of: "--bridge-config") {
    guard CommandLine.arguments.count > flag + 1 else {
        FileHandle.standardError.write(Data("error: --bridge-config needs a host\n".utf8))
        exit(2)
    }
    exit(MainActor.assumeIsolated {
        BridgeConfig.run(host: CommandLine.arguments[flag + 1], defaults: AppDelegate.userDefaults)
    })
}

if let flag = CommandLine.arguments.firstIndex(of: "--telegram-check") {
    let next = CommandLine.arguments.count > flag + 1 ? CommandLine.arguments[flag + 1] : nil
    let host = next?.hasPrefix("-") == true ? nil : next
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in exit(await TelegramCheckCommand.run(host: host, defaults: AppDelegate.userDefaults)) }
        app.run()
    }
}

if CommandLine.arguments.contains("--telegram-poll-once") {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in exit(await TelegramPollOnceCommand.run(defaults: AppDelegate.userDefaults)) }
        app.run()
    }
}

@MainActor
func telegramTestCommand(_ line: String, store: SessionStore, settings: TelegramSettings) {
    let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
    guard let command = parts.first, parts.count > 1 else { return }
    let key = SessionKey(host: SessionKey.local, sessionId: parts[1])
    switch command {
    case "allow":
        settings.allowedUserIds = parts[1]
    case "rename" where parts.count > 2:
        store.beginRename(.session(NameKey.hook(host: key.host, sessionId: key.sessionId)))
        store.renameDraft = parts[2]
        store.commitRename()
    case "archive":
        store.archive(key)
    case "unarchive":
        store.unarchiveAll()
    default:
        break
    }
}

// A headless test instance: the hook server, the session store, and the Telegram bridge with no UI.
if CommandLine.arguments.contains("--telegram-serve") {
    MainActor.assumeIsolated {
        guard let override = AppDelegate.supportDirOverride else {
            FileHandle.standardError.write(Data("error: --telegram-serve needs VIBE_JUMP_SUPPORT_DIR\n".utf8))
            exit(2)
        }
        let token = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !token.isEmpty else {
            FileHandle.standardError.write(Data("error: --telegram-serve needs a bot token on stdin\n".utf8))
            exit(2)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let dir = URL(fileURLWithPath: override, isDirectory: true)
        let store = SessionStore(engine: .resolve())
        let settings = TelegramSettings(defaults: AppDelegate.userDefaults,
                                        secrets: KeychainService(name: TelegramSettings.service))
        let runtime = TelegramRuntime(settings: settings, store: store, supportDir: dir, tokenOverride: token)
        runtime.start(polling: !CommandLine.arguments.contains("--no-poll"))
        guard let config = try? HookServerConfig.loadOrCreate(in: dir) else {
            FileHandle.standardError.write(Data("error: hook server config failed\n".utf8))
            exit(2)
        }
        let server = HookServer(
            config: config, tunnels: TunnelTokens(),
            handler: { request in
                await MainActor.run { store.apply(request) }
                return await store.reply(to: request)
            },
            statusline: { post in
                await MainActor.run { store.applyStatusline(post) }
            },
            onReject: { _, _, _ in },
            onState: { state in
                guard case .listening = state else { return }
                try? HookInstaller.writeCurlConfig(config, in: dir)
                print("ready")
            })
        server.start()
        Task.detached {
            while let line = readLine() {
                await MainActor.run { telegramTestCommand(line, store: store, settings: settings) }
            }
            await MainActor.run { NSApp.terminate(nil) }
        }
        withExtendedLifetime((runtime, server)) { app.run() }
    }
}

func foreignHome(env: [String: String], realHome: String) -> String? {
    guard let home = env["HOME"], !home.isEmpty else { return nil }
    let resolve = { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
    return resolve(home) == resolve(realHome) ? nil : home
}

// Under a sandbox HOME, runningboardd faults on the UI's mismatched identity.
if let pw = getpwuid(getuid()), let home = foreignHome(env: ProcessInfo.processInfo.environment, realHome: String(cString: pw.pointee.pw_dir)) {
    FileHandle.standardError.write(Data("VibeJump: refusing to start the UI with HOME=\(home), which is not this user's home directory\n".utf8))
    exit(2)
}

// Headless frame render for the Telegram avatar prototype. No NSApplication, so no window and no user state.
if let flag = CommandLine.arguments.firstIndex(of: "--render-creature") {
    exit(CreatureRender.runCommandLine(Array(CommandLine.arguments[(flag + 1)...])))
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
    // SIGTERM (uninstall.sh, kill) quits through applicationWillTerminate, which stops the tunnels.
    signal(SIGTERM, SIG_IGN)
    let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    terminate.setEventHandler { MainActor.assumeIsolated { NSApp.terminate(nil) } }
    terminate.resume()
    app.run()
}
