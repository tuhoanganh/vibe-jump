import ServiceManagement
import SwiftUI

struct SettingsView: View {
    static let size = SettingsMetrics.window

    @ObservedObject var hotkey: HotkeyManager
    @ObservedObject var store: SessionStore
    let enginePath: String
    @ObservedObject var eventLog: HookEventLog
    let defaults: UserDefaults
    @ObservedObject var router: RouterUsagePoller
    @ObservedObject var telegram: TelegramSettings
    @ObservedObject var remoteMachines: RemoteMachinesModel
    let useNewPort: () -> Void
    let settingsFile: URL
    /// Shows the rename pencil on this account, as the pointer would. For renders.
    var accountHover: String?
    var connectedHostsFixture: [String]?
    var remoteFixture: RemoteMachinesFixture?
    /// A render opens the Add or Edit sheet over the Remote Machines pane.
    var remoteSheet: RemoteHostEditor?
    var previewSound: (SystemSound) -> Void = { _ in }
    @State private var pane: SettingsPane?
    @State private var hookStatus: HookInstallStatus = .absent
    @State private var hookBackup: String?
    @State private var hookError: String?
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?
    @State private var policy = AttentionPolicy()
    @State private var routerURL = ""
    @State private var routerKey = ""
    @State private var routerError: String?
    @FocusState private var routerURLFocused: Bool

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    /// The window, not the view, sets the size. A hosting controller would fit the area below the
    /// titlebar to the view, which leaves the full-size content view taller than the view.
    static func makeWindow<Root: View>(_ root: Root) -> NSWindow {
        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = []
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.toolbar = NSToolbar()
        window.toolbarStyle = .unified
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.setContentSize(size)
        return window
    }

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                SettingsSidebar(selection: selection)
                detail(titlebar: proxy.safeAreaInsets.top)
            }
            .ignoresSafeArea()
            .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
        }
        .onAppear {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            policy = AttentionPolicy(defaults: defaults)
            routerURL = defaults.string(forKey: RouterUsagePoller.urlKey) ?? RouterUsagePoller.defaultURL
            refreshHookStatus()
        }
    }

    private var selected: SettingsPane { pane ?? SettingsPane.stored(in: defaults) }

    private var selection: Binding<SettingsPane> {
        Binding(get: { selected }, set: { new in
            guard new != selected else { return }
            pane = new
            new.store(in: defaults)
        })
    }

    private func detail(titlebar: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                SettingsIcon(symbol: selected.symbol, tint: selected.tint, size: SettingsMetrics.headerTile)
                Text(selected.title).font(.system(size: SettingsMetrics.headerTitle, weight: .semibold))
            }
            .padding(.horizontal, SettingsMetrics.contentInset)
            .frame(height: titlebar)

            // A form's scroll view reaches up under the pane title; clipping keeps scrolled rows from drawing over it.
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .clipped()
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder private var content: some View {
        switch selected {
        case .general: generalPane
        case .appearance: appearancePane
        case .sessions: sessionsPane
        case .notifications: notificationsPane
        case .shortcuts: shortcutsPane
        case .claudeCode: claudeCodePane
        case .remoteMachines: RemoteMachinesPane(model: remoteMachines, store: store, fixture: remoteFixture, previewSheet: remoteSheet)
        case .telegram: telegramPane
        case .usage: usagePane
        case .about: aboutPane
        }
    }

    private var generalPane: some View {
        Form {
            Section("Startup") {
                Toggle("Launch at login", isOn: Binding(get: { launchAtLogin }, set: setLaunchAtLogin))
                if let loginError {
                    StatusLine(.error, loginError)
                }
            }
        }
    }

    private var appearancePane: some View {
        Form {
            Section("Panel appearance") {
                SettingsRow(title: "Accent color",
                            detail: "Red, orange, yellow and green are left out of the accent colors because the panel uses them for error, waiting and done.") {
                    Picker("Accent color", selection: themeBinding(\.accent)) {
                        ForEach(ThemeAccent.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .labelsHidden()
                }
                Picker("Background", selection: themeBinding(\.background)) {
                    ForEach(ThemeBackground.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Picker("Text size", selection: themeBinding(\.textSize)) {
                    ForEach(ThemeTextSize.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Picker("Density", selection: themeBinding(\.density)) {
                    ForEach(ThemeDensity.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            }
        }
    }

    private var sessionsPane: some View {
        Form {
            Section("Session list") {
                Picker("Group sessions by", selection: Binding(get: { store.grouping }, set: { store.setGrouping($0) })) {
                    ForEach(Grouping.allCases) { Text($0.label).tag($0) }
                }
                SettingsRow(title: "Custom names",
                            detail: "Rename a session or a host from its context menu in the panel. An empty name restores the default.") {
                    SettingsAction("Reset", confirmation: .init(title: "Reset all custom names?",
                                                                message: "Every renamed session and host goes back to its default name.",
                                                                button: "Reset")) { store.resetNames() }
                        .disabled(store.names.isEmpty)
                        .accessibilityLabel("Reset custom names")
                }
            }
        }
    }

    private var notificationsPane: some View {
        Form {
            Section {
                HStack(spacing: Space.three) {
                    Spacer(minLength: 0)
                    Text("Open panel").frame(width: SettingsMetrics.openPanelColumn, alignment: .center)
                    Text("Sound").frame(width: SettingsMetrics.soundColumn, alignment: .leading)
                }
                .font(TypeRole.secondary.font(scale: 1))
                .foregroundStyle(Ink.secondary)
                .accessibilityHidden(true)
                ForEach(AttentionTrigger.allCases) { trigger in
                    LabeledContent(trigger.title) {
                        HStack(alignment: .firstTextBaseline, spacing: Space.three) {
                            Toggle("Open panel", isOn: reactionBinding(trigger, \.opensPanel)).toggleStyle(.checkbox).labelsHidden()
                                .frame(width: SettingsMetrics.openPanelColumn, alignment: .center)
                            Picker("Sound", selection: soundBinding(trigger)) {
                                Text("None").tag(SystemSound?.none)
                                Divider()
                                ForEach(SystemSound.all, id: \.self) { Text($0.name).tag(SystemSound?.some($0)) }
                            }
                            .labelsHidden()
                            .frame(width: SettingsMetrics.soundColumn, alignment: .leading)
                            .fixedSize()
                            .frame(width: SettingsMetrics.soundColumn, alignment: .leading)
                        }
                    }
                }
            } header: {
                Text("Events")
            } footer: {
                SettingsFooter("A sound plays even when the panel stays closed.")
            }
            Section("Closing") {
                SettingsRow(title: "Close an auto-opened panel you never hover after",
                            detail: "An auto-opened panel closes this long after it opens if the pointer never comes in. A click or key press keeps it open.") {
                    Picker("Close an auto-opened panel you never hover after", selection: Binding(get: { policy.untouchedDelay }, set: {
                        policy.untouchedDelay = $0
                        defaults.set($0, forKey: AttentionPolicy.untouchedDelayKey)
                    })) {
                        ForEach(AttentionPolicy.untouchedDelays, id: \.self) { Text("\(Int($0)) seconds").tag($0) }
                    }
                    .labelsHidden()
                }
                SettingsRow(title: "Close the panel after the pointer leaves it",
                            detail: "A panel opened by a finished session stays while the pointer is over it, and closes this long after the pointer leaves. A click or key press keeps it open.") {
                    Picker("Close the panel after the pointer leaves it", selection: Binding(get: { policy.closeDelay }, set: {
                        policy.closeDelay = $0
                        defaults.set($0, forKey: AttentionPolicy.closeDelayKey)
                    })) {
                        ForEach(AttentionPolicy.closeDelays, id: \.self) { Text("\(Int($0)) seconds").tag($0) }
                    }
                    .labelsHidden()
                }
            }
        }
    }

    private var shortcutsPane: some View {
        Form {
            Section {
                ForEach(HotkeyAction.allCases) { action in
                    SettingsRow(title: action.title, detail: hotkey.message(for: action), detailColor: SettingsStatus.error.textColor) {
                        ShortcutRecorder(title: action.title, combo: hotkey.combo(for: action), recording: hotkey.recording == action,
                                         toggle: {
                                             if hotkey.recording == action { hotkey.stopRecording() } else { hotkey.startRecording(action, in: NSApp.keyWindow) }
                                         },
                                         clear: { hotkey.bind(nil, to: action) })
                    }
                }
            } header: {
                Text("Global shortcuts")
            } footer: {
                SettingsFooter("Allow and Deny answer the permission request selected in the open panel. When the panel is closed, either one opens it on the newest request and answers nothing, so you see the command first.")
            }
        }
        .onDisappear { hotkey.stopRecording() }
    }

    private var claudeCodePane: some View {
        Form {
            Section("Session reporting") {
                SettingsRow(title: "Report local Claude sessions to VibeJump", detail: hookCaption) {
                    Toggle("Report local Claude sessions to VibeJump", isOn: Binding(get: { hookStatus != .absent }, set: setHooks))
                        .labelsHidden()
                }
                if let hookBackup {
                    StatusLine(.ok, "Backup saved as \(hookBackup)").textSelection(.enabled)
                }
                if let hookError {
                    StatusLine(.error, hookError)
                }
            }
            Section("Connection") {
                hookServerRow
            }
        }
    }

    private var telegramPane: some View {
        Form {
            Section {
                Toggle("Turn on the Telegram bridge", isOn: $telegram.enabled)
                TextField("Group chat id", text: $telegram.chatId)
                TextField("Allowed users", text: $telegram.allowedUserIds, prompt: Text("123456789, @username"))
                let usernames = telegram.allowlist.usernames
                ForEach(usernames, id: \.self) { name in
                    PinRow(name: name, state: telegram.pinState(name)) { telegram.repin(name) }
                }
                if !usernames.isEmpty {
                    Text("Telegram cannot look up a username's id, so each bot pins an @username to its first sender.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if telegram.usernamesOff {
                    VStack(alignment: .leading, spacing: Space.one) {
                        Label("Saved @username links could not be read, so @usernames are off. Numeric ids still work.",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.red)
                        Button("Forget username links") { telegram.forgetUsernameLinks() }
                            .help("Delete the saved copy so the next message pins each @username again.")
                    }
                }
                if case .idle(let gap) = telegram.readiness(token: telegram.token(TelegramSettings.localAccount)) {
                    Label(gap.warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.red)
                }
            } footer: {
                SettingsFooter("Every bot obeys only these users: user ids or @usernames, separated by commas. Telegram is not end-to-end encrypted, so prompts, replies and diffs pass through Telegram's servers.")
            }
            Section {
                if telegram.pollConflict {
                    Label("Another copy is polling this bot", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.red)
                }
                ThisMachineBotRows(settings: telegram)
            } header: {
                Text("This Machine")
            } footer: {
                SettingsFooter("This machine's sessions fall back to terminal prompts while the app is not running.")
            }
            Section {
                ForEach(telegram.remoteHosts, id: \.self) { host in
                    RemoteMachineRow(host: host, engine: Engine(path: enginePath), settings: telegram)
                }
                if addableRemoteHosts.isEmpty {
                    Text(telegram.remoteHosts.isEmpty ? "Connect a remote machine in the panel to add it here."
                                                      : "Every connected remote machine is added.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                HStack {
                    Text("Remote Machine")
                    Spacer()
                    Menu {
                        ForEach(addableRemoteHosts, id: \.self) { host in
                            Button(host) { telegram.addRemoteHost(host) }
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(addableRemoteHosts.isEmpty)
                    .help("Add a remote machine")
                    .accessibilityLabel("Add a remote machine")
                }
            }
        }
    }

    private var usagePane: some View {
        Form {
            Section {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    if let report = store.routerReport {
                        UsageListView(board: UsageBoard(report: report, labels: store.accountLabels, pins: store.accountPins, now: context.date),
                                      now: context.date, nameWidth: 156, hovered: accountHover, onRename: { store.renameAccount($0, to: $1) },
                                      onPin: { store.pinAccount($0, $1) },
                                      checkAgain: { router.refresh() })
                    } else {
                        Text("Save an OmniRoute API key below to list the accounts and their limits here.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: {
                HStack(alignment: .firstTextBaseline) {
                    Text("Limits")
                    Spacer()
                    if store.routerReport != nil {
                        Text("Hover a name to rename it").font(.caption).fontWeight(.regular).foregroundStyle(Ink.secondary)
                    }
                }
            } footer: {
                SettingsFooter("OmniRoute refreshes Claude limits about every 70 minutes unless its dashboard is open, so a number can lag behind your real usage.")
            }
            Section("OmniRoute quota") {
                TextField("URL", text: $routerURL)
                    .focused($routerURLFocused)
                    .onSubmit(commitRouterURL)
                    .onChange(of: routerURLFocused) { _, focused in if !focused { commitRouterURL() } }
                    .onDisappear(perform: commitRouterURL)
                LabeledContent("API key") {
                    SecureField("API key", text: $routerKey, prompt: Text("Paste key"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.leading)
                        .frame(width: SettingsMetrics.secretField)
                }
                HStack(spacing: SettingsMetrics.actionGap) {
                    SettingsAction("Save key", action: saveRouterKey)
                        .disabled(routerKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    SettingsAction("Remove key", confirmation: .init(title: "Remove the OmniRoute key from your Keychain?",
                                                                     message: "VibeJump stops listing OmniRoute limits until you save a key again.",
                                                                     button: "Remove")) {
                        router.removeKey()
                        routerError = nil
                    }
                }
                if let routerError {
                    StatusLine(.error, routerError)
                } else {
                    StatusLine(router.status.settingsStatus, router.status.message)
                }
                Text("Create a separate API key in OmniRoute's API key manager and turn on 'allow usage command' for it. VibeJump keeps the key in your login Keychain.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear { router.setVisible(.settings, true) }
        .onDisappear { router.setVisible(.settings, false) }
    }

    private var aboutPane: some View {
        Form {
            Section("Build") {
                LabeledContent("Version", value: version)
                SettingsRow(title: "Engine", detail: enginePath, detailRole: .code) { EmptyView() }
                    .textSelection(.enabled)
            }
            Section("Logs") {
                LabeledContent("Log") {
                    SettingsAction("Open log") { NSWorkspace.shared.open(URL(fileURLWithPath: AppLog.path)) }
                }
            }
        }
    }

    private func reactionBinding<T>(_ trigger: AttentionTrigger, _ path: WritableKeyPath<AttentionReaction, T>) -> Binding<T> {
        Binding(get: { policy[trigger][keyPath: path] }, set: {
            policy[trigger][keyPath: path] = $0
            policy.save(trigger, to: defaults)
        })
    }

    /// Picking a sound plays it once.
    private func soundBinding(_ trigger: AttentionTrigger) -> Binding<SystemSound?> {
        let stored = reactionBinding(trigger, \.sound)
        return Binding(get: { stored.wrappedValue }, set: { sound in
            stored.wrappedValue = sound
            if let sound { previewSound(sound) }
        })
    }

    /// Writes the open panel's theme and the saved copy together.
    private func themeBinding<T: Equatable>(_ path: WritableKeyPath<PanelTheme, T>) -> Binding<T> {
        Binding(get: { store.theme[keyPath: path] }, set: { value in
            var theme = store.theme
            theme[keyPath: path] = value
            guard theme != store.theme else { return }
            store.theme = theme
            theme.save(to: defaults)
        })
    }

    private func commitRouterURL() {
        let typed = routerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard typed != (defaults.string(forKey: RouterUsagePoller.urlKey) ?? RouterUsagePoller.defaultURL) else { return }
        defaults.set(typed, forKey: RouterUsagePoller.urlKey)
        routerError = nil
        router.configurationChanged()
    }

    private func saveRouterKey() {
        commitRouterURL()
        if router.saveKey(routerKey) {
            routerKey = ""
            routerError = nil
        } else {
            routerError = router.baseURL == nil ? "Enter a valid http or https URL first." : "Could not save the key to the Keychain."
        }
    }

    private var addableRemoteHosts: [String] {
        TelegramSettings.addable(known: connectedHostsFixture ?? (store.snapshot?.hosts ?? []).map(\.key), added: telegram.remoteHosts)
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = "Launch at login failed: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    private var hookCaption: String {
        switch hookStatus {
        case .current: "Installed in ~/.claude/settings.json."
        case .stale: "Installed but out of date. Turn it off and on to update."
        case .absent: "Not installed."
        }
    }

    @ViewBuilder private var hookServerRow: some View {
        switch eventLog.serverState {
        case .starting:
            LabeledContent("Hook server") {
                StatusLine(.busy, "Starting…")
            }
        case .listening(let port):
            LabeledContent("Hook server") { StatusLine(.ok, "127.0.0.1:\(port)") }
        case .failed(let message):
            LabeledContent("Hook server") {
                HStack(spacing: SettingsMetrics.actionGap) {
                    StatusLine(.error, message).multilineTextAlignment(.trailing)
                    SettingsAction("Use a new port", action: useNewPort)
                }
            }
        }
    }

    private func refreshHookStatus() {
        do {
            hookStatus = try HookInstaller.status(ofFile: settingsFile)
        } catch {
            hookError = "Could not read settings: \(error)"
        }
    }

    private func setHooks(_ enabled: Bool) {
        do {
            let supportDir = AppDelegate.supportDir
            let result = enabled ? try HookInstaller.installAll(into: settingsFile, supportDir: supportDir)
                                 : try HookInstaller.uninstallAll(from: settingsFile, supportDir: supportDir)
            hookBackup = result.backup?.lastPathComponent
            hookError = nil
        } catch {
            hookError = "Hook change failed: \(error)"
        }
        refreshHookStatus()
    }
}

private struct PinRow: View {
    let name: String
    let state: TelegramPinState
    let repin: () -> Void

    var body: some View {
        HStack(spacing: Space.two) {
            if case .pinned(let userId) = state {
                Text("@\(name) → \(String(userId))").textSelection(.enabled)
                Spacer()
                Button("Re-pin", action: repin)
                    .help("Forget this id. The next message from @\(name) pins it again.")
            } else {
                Text("@\(name)")
                if let caption = state.caption { Text(caption).foregroundStyle(.secondary) }
                Spacer()
            }
        }
        .font(.caption)
    }
}

private struct ThisMachineBotRows: View {
    @ObservedObject var settings: TelegramSettings
    @State private var draft = ""
    @State private var saved = false
    @State private var error: String?
    @State private var testing = false
    @State private var testStatus: TelegramConnection?

    private let account = TelegramSettings.localAccount
    private var typed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        HStack(spacing: Space.two) {
            SecureField("Bot token from BotFather", text: $draft)
            Button("Save", action: save)
                .disabled(typed.isEmpty)
            Button("Remove", action: remove)
                .disabled(!saved)
        }
        .onAppear { saved = settings.hasToken(account) }
        HStack(spacing: Space.two) {
            Text(error ?? testStatus?.message ?? (saved ? "Saved in your login Keychain." : "No token saved."))
                .font(.caption)
                .foregroundStyle(error != nil || testStatus?.isConnected == false ? Color.red : Color.secondary)
                .textSelection(.enabled)
            Spacer()
            if testing { ProgressView().controlSize(.small) }
            Button("Test connection", action: test)
                .disabled(testing)
        }
        .onChange(of: settings.chatId) { testStatus = nil }
        .onChange(of: settings.allowedUserIds) { testStatus = nil }
    }

    private func save() {
        guard settings.saveToken(draft, account: account) else {
            error = "Could not save the token to the Keychain."
            return
        }
        draft = ""
        saved = true
        error = nil
        testStatus = nil
    }

    private func remove() {
        settings.removeToken(account)
        saved = settings.hasToken(account)
        error = nil
        testStatus = nil
    }

    private func test() {
        let candidate = typed.isEmpty ? settings.token(account) : typed
        error = nil
        if let gap = settings.gap(token: candidate) {
            testStatus = .failed(gap.warning)
            return
        }
        guard let token = candidate, let chatId = settings.chatID,
              let base = TelegramAPI.baseURL(setting: nil) else { return }
        testing = true
        testStatus = nil
        Task { @MainActor in
            testStatus = await TelegramCheck.run(token: token, chatId: chatId, base: base)
            testing = false
        }
    }
}

private struct RemoteMachineRow: View {
    let host: String
    let engine: Engine
    @ObservedObject var settings: TelegramSettings

    @State private var draft = ""
    @State private var saved = false
    @State private var phase = RemotePhase.idle
    @State private var confirmingRemove = false
    @State private var confirmingForget = false

    private var account: String { TelegramSettings.remoteAccount(host) }
    private var typed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.one) {
            HStack(spacing: Space.two) {
                SecureField(host, text: $draft, prompt: Text("Bot token"))
                Button("Deploy", action: deploy)
                    .disabled(phase.busy || (typed.isEmpty && !saved))
                Button("Remove…") { confirmingRemove = true }
                    .disabled(phase.busy)
            }
            HStack(spacing: Space.two) {
                if phase.busy { ProgressView().controlSize(.mini) }
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(phase.failed ? Color.red : Color.secondary)
                    .textSelection(.enabled)
                if phase.removeFailed {
                    Spacer()
                    Button("Forget anyway…") { confirmingForget = true }
                }
            }
        }
        .onAppear { saved = settings.hasToken(account) }
        .confirmationDialog("Remove \(host)?", isPresented: $confirmingRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive, action: remove)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes its bot token from your Keychain, then stops and uninstalls its bot on that machine. Its sessions stay in the panel and its topics stay in the group.")
        }
        .confirmationDialog("Forget \(host) without removing its bot?", isPresented: $confirmingForget, titleVisibility: .visible) {
            Button("Forget anyway", role: .destructive) { settings.forgetRemoteHost(host) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes its bot token and this row without contacting the machine. Its bridge may still be running there. Remove it on that machine by hand.")
        }
    }

    private var caption: String {
        switch phase {
        case .idle: saved ? "Saved in your login Keychain." : "No token saved."
        case .deploying: "Deploying…"
        case .removing: "Removing…"
        case .deployed(let mode): "Deployed: \(mode)"
        case .failed(let message), .removeFailed(let message): message
        }
    }

    private func deploy() {
        if !typed.isEmpty {
            guard settings.saveToken(draft, account: account) else {
                phase = .failed("Could not save the token to the Keychain.")
                return
            }
            draft = ""
            saved = true
        }
        phase = .deploying
        Task { @MainActor in
            let result = await settings.deployBridge(to: host, engine: engine)
            phase = result.ok ? .deployed(result.word) : .failed("Deploy failed: \(result.word)")
        }
    }

    private func remove() {
        phase = .removing
        Task { @MainActor in
            let result = await settings.removeRemoteHost(host, engine: engine)
            saved = settings.hasToken(account)
            if !result.ok { phase = .removeFailed("Remove failed: \(result.word)") }
        }
    }
}

private enum RemotePhase: Equatable {
    case idle, deploying, removing
    case deployed(String)
    case failed(String)
    case removeFailed(String)

    var busy: Bool { self == .deploying || self == .removing }
    var failed: Bool {
        switch self {
        case .failed, .removeFailed: true
        default: false
        }
    }
    var removeFailed: Bool {
        if case .removeFailed = self { return true }
        return false
    }
}

private extension RouterUsageStatus {
    var settingsStatus: SettingsStatus {
        switch self {
        case .notConfigured: .off
        case .checking: .busy
        case .ok: .ok
        case .keyRejected, .usageNotAllowed, .unreachable, .badResponse: .error
        }
    }
}
