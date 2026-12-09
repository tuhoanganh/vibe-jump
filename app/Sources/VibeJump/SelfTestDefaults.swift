import Foundation

/// Scratch `UserDefaults` suites for `--selftest`. `removePersistentDomain` empties a suite's domain
/// but leaves its plist, and cfprefsd rewrites the emptied plists in a delayed, coalesced batch, so a
/// file deleted too early comes back. The suites are recorded here and removed once, in a batch, when
/// the run ends: remove every domain, wait for cfprefsd to finish rewriting them to the empty plist,
/// then delete the files.
@MainActor
enum SelfTestDefaults {
    /// The size of the plist cfprefsd leaves after a domain is emptied.
    private static let emptyPlistBytes = 42

    private static var live: [String: UserDefaults] = [:]

    static func make(_ area: String) -> (defaults: UserDefaults, suite: String) {
        let suite = "local.vibejump.selftest.\(area).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        live[suite] = defaults
        return (defaults, suite)
    }

    static func withTestDefaults<T>(_ area: String, _ body: (UserDefaults) throws -> T) rethrows -> T {
        try body(make(area).defaults)
    }

    static func cleanup() async {
        await remove(Array(live.keys))
    }

    /// Removes these suites now, for the cleanup check and the render command, and leaves the rest for the end-of-run batch.
    static func remove(_ suites: [String]) async {
        var targets = suites.compactMap { suite in live.removeValue(forKey: suite).map { (suite, $0) } }
        for (suite, defaults) in targets {
            defaults.removePersistentDomain(forName: suite)
            defaults.synchronize()
        }
        // Release the suites before waiting, so their own teardown writes land during the wait, not after the files are gone.
        let files = targets.map { plist($0.0) }
        targets.removeAll()
        await waitForEmptyRewrites(files)
        for _ in 0..<10 {
            for file in files { try? FileManager.default.removeItem(at: file) }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private static func waitForEmptyRewrites(_ files: [URL]) async {
        var quietPolls = 0
        for _ in 0..<300 {
            let stillWritten = files.contains { file in
                let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? Int
                return (size ?? 0) > emptyPlistBytes
            }
            quietPolls = stillWritten ? 0 : quietPolls + 1
            if quietPolls >= 5 { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    static func plist(_ suite: String) -> URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Preferences/\(suite).plist")
    }
}
