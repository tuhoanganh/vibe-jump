import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @ObservedObject var hotkey: HotkeyManager
    let enginePath: String
    @ObservedObject var eventLog: HookEventLog
    let defaults: UserDefaults
    let useNewPort: () -> Void
    let settingsFile: URL
    @State private var hookStatus: HookInstallStatus = .absent
    @State private var hookBackup: String?
    @State private var hookError: String?
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?
    @State private var policy = AttentionPolicy()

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
            refreshHookStatus()
        }
    }

    private func policyBinding(_ path: WritableKeyPath<AttentionPolicy, Bool>, _ key: String) -> Binding<Bool> {
        Binding(get: { policy[keyPath: path] }, set: {
            policy[keyPath: path] = $0
            defaults.set($0, forKey: key)
        })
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
