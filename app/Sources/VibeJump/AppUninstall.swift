import Foundation
import ServiceManagement

/// `VibeJump --uninstall [--settings <path>]`, run by uninstall.sh: the parts only the app can undo.
/// Prints one `<step>: <result>` line per step and exits 1 when a step failed.
@MainActor
enum AppUninstall {
    static func run(_ args: [String], supportDir: URL, isTestInstance: Bool) -> Int32 {
        var file = HookInstaller.userSettingsFile
        if let flag = args.firstIndex(of: "--settings") {
            guard args.indices.contains(flag + 1) else { print("error: --settings needs a path"); return 1 }
            file = URL(fileURLWithPath: args[flag + 1])
        }
        var failed = false
        func report(_ step: String, _ result: String) {
            print("\(step): \(result)")
            if result.hasPrefix("failed") { failed = true }
        }

        do {
            let result = try HookInstaller.uninstallAll(from: file, supportDir: supportDir)
            report("Claude Code hooks", result.changed ? "removed(backup \(result.backup?.path ?? "none"))" : "absent")
        } catch {
            report("Claude Code hooks", "failed(\(error))")
        }

        // A test instance runs beside the installed app, whose login item belongs to the user.
        if isTestInstance {
            report("login item", "skipped(test)")
        } else {
            switch SMAppService.mainApp.status {
            case .enabled, .requiresApproval:
                do {
                    try SMAppService.mainApp.unregister()
                    report("login item", "removed")
                } catch {
                    report("login item", "failed(\(error.localizedDescription))")
                }
            default:
                report("login item", "absent")
            }
        }

        do {
            let count = try RouterKeychain.deleteAll()
            report("OmniRoute API key", count == 0 ? "absent" : "removed(\(count))")
        } catch {
            report("OmniRoute API key", "failed(\(error))")
        }

        do {
            let count = try KeychainService(name: TelegramSettings.service).deleteAll()
            report("Telegram bot tokens", count == 0 ? "absent" : "removed(\(count))")
        } catch {
            report("Telegram bot tokens", "failed(\(error))")
        }

        let domain = isTestInstance ? AppDelegate.testDefaultsSuite : Bundle.main.bundleIdentifier ?? "local.vibejump"
        if UserDefaults.standard.persistentDomain(forName: domain) == nil {
            report("app preferences", "absent")
        } else {
            UserDefaults.standard.removePersistentDomain(forName: domain)
            report("app preferences", UserDefaults.standard.persistentDomain(forName: domain) == nil ? "removed" : "failed(still there)")
        }
        return failed ? 1 : 0
    }
}
