import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @ObservedObject var hotkey: HotkeyManager
    @ObservedObject var store: SessionStore
    let enginePath: String
    @ObservedObject var eventLog: HookEventLog
    let defaults: UserDefaults
    @ObservedObject var router: RouterUsagePoller
    let useNewPort: () -> Void
    let settingsFile: URL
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

    var body: some View {
        Form {
            Picker("Global shortcut", selection: Binding(get: { hotkey.preset }, set: { hotkey.select($0) })) {
                ForEach(HotkeyPreset.allCases) { Text($0.label).tag($0) }
            }
            if let error = hotkey.error {
                Text(error).font(.caption).foregroundStyle(.red)
            }

            Section("Panel appearance") {
                Picker("Accent color", selection: themeBinding(\.accent)) {
                    ForEach(ThemeAccent.allCases, id: \.self) { Text($0.label).tag($0) }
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

            Section("Sessions") {
                Picker("Group sessions by", selection: Binding(get: { store.grouping }, set: { store.setGrouping($0) })) {
                    ForEach(Grouping.allCases) { Text($0.label).tag($0) }
                }
                Button("Reset custom names") { store.resetNames() }
                    .disabled(store.names.isEmpty)
                Text("Rename a session or a host from its context menu in the panel. An empty name restores the default.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Toggle("Launch at login", isOn: Binding(get: { launchAtLogin }, set: setLaunchAtLogin))
            if let loginError {
                Text(loginError).font(.caption).foregroundStyle(.red)
            }

            Toggle("Open the panel when a session asks for permission or asks a question", isOn: policyBinding(\.openOnAsk, AttentionPolicy.openOnAskKey))
            Toggle("Play a sound when a session asks for permission or asks a question", isOn: policyBinding(\.soundOnAsk, AttentionPolicy.soundOnAskKey))
            Toggle("Open the panel when a session finishes", isOn: policyBinding(\.openOnDone, AttentionPolicy.openOnDoneKey))
            Picker("Close the panel after the pointer leaves it", selection: Binding(get: { policy.closeDelay }, set: {
                policy.closeDelay = $0
                defaults.set($0, forKey: AttentionPolicy.closeDelayKey)
            })) {
                ForEach(AttentionPolicy.closeDelays, id: \.self) { Text("\(Int($0)) seconds").tag($0) }
            }
            Text("A panel opened by a finished session stays while the pointer is over it, and closes this long after the pointer leaves, or after it opens if the pointer never comes in. A click or key press keeps it open.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Play a sound when a session finishes", isOn: policyBinding(\.soundOnDone, AttentionPolicy.soundOnDoneKey))

            Toggle("Report local Claude sessions to VibeJump", isOn: Binding(get: { hookStatus != .absent }, set: setHooks))
            Text(hookCaption).font(.caption).foregroundStyle(.secondary)
            if let hookBackup {
                Text("Backup saved as \(hookBackup)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let hookError {
                Text(hookError).font(.caption).foregroundStyle(.red)
            }
            hookServerRow

            Section("OmniRoute quota for This Mac") {
                TextField("URL", text: $routerURL)
                    .focused($routerURLFocused)
                    .onSubmit(commitRouterURL)
                    .onChange(of: routerURLFocused) { _, focused in if !focused { commitRouterURL() } }
                SecureField("API key", text: $routerKey)
                HStack {
                    Button("Save key", action: saveRouterKey)
                        .disabled(routerKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Remove key") {
                        router.removeKey()
                        routerError = nil
                    }
                }
                Text(routerError ?? router.status.message)
                    .font(.caption).foregroundStyle(routerError == nil ? Color.secondary : Color.red)
                Text("Create a separate API key in OmniRoute's API key manager and turn on 'allow usage command' for it. VibeJump keeps the key in your login Keychain.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            LabeledContent("Log") {
                Button("Open log") { NSWorkspace.shared.open(URL(fileURLWithPath: AppLog.path)) }
            }
            LabeledContent("Version", value: version)
            LabeledContent("Engine") {
                Text(enginePath)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .multilineTextAlignment(.trailing)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            policy = AttentionPolicy(defaults: defaults)
            routerURL = defaults.string(forKey: RouterUsagePoller.urlKey) ?? RouterUsagePoller.defaultURL
            refreshHookStatus()
        }
    }

    private func policyBinding(_ path: WritableKeyPath<AttentionPolicy, Bool>, _ key: String) -> Binding<Bool> {
        Binding(get: { policy[keyPath: path] }, set: {
            policy[keyPath: path] = $0
            defaults.set($0, forKey: key)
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
            LabeledContent("Hook server", value: "Starting…")
        case .listening(let port):
            LabeledContent("Hook server", value: "127.0.0.1:\(port)")
        case .failed(let message):
            LabeledContent("Hook server") {
                HStack {
                    Text(message).font(.caption).foregroundStyle(.red).multilineTextAlignment(.trailing)
                    Button("Use a new port", action: useNewPort)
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
