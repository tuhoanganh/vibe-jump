import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @ObservedObject var hotkey: HotkeyManager
    let enginePath: String
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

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
        .onAppear { launchAtLogin = SMAppService.mainApp.status == .enabled }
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
}
