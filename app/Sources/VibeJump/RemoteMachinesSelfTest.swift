import AppKit
import Foundation

/// What a render hands the Remote Machines pane. The default is an empty list in a temp directory,
/// so no render ever reads the real `remotes.json` or the Vibe Island preference.
struct RemoteRender {
    var store = RemoteHostStore(url: FileManager.default.temporaryDirectory
        .appendingPathComponent("vj-render-remotes-\(UUID().uuidString)").appendingPathComponent("remotes.json"))
    var source: VibeIslandSource?
    var fixture: RemoteMachinesFixture?

    /// Five machines, one per state the pane has: connected, connecting and out of date, failing,
    /// disconnected, and not set up.
    @MainActor
    static func fixture(now: Date = Date(), withFile: Bool = false) -> RemoteRender {
        let hosts = ["juniper@192.0.2.10", "dev@192.0.2.11", "build@builder.example.test", "ops@192.0.2.13", "new@192.0.2.14"]
            .compactMap { key -> RemoteHost? in
                let parts = key.split(separator: "@").map(String.init)
                guard case .success(let host) = RemoteHost.validated(user: parts[0], host: parts[1], connect: key != "ops@192.0.2.13") else { return nil }
                return host
            }
        let store = RenderStore.make(hosts)
        func info(_ key: String, source: String = "remotes", reachable: Bool = true, connect: Bool = true, setup: Int? = nil) -> HostInfo {
            var object: [String: Any] = ["key": key, "source": source, "reachable": reachable, "connect": connect]
            if let setup { object["setupVersion"] = setup }
            return try! JSONDecoder().decode(HostInfo.self, from: JSONSerialization.data(withJSONObject: object))
        }
        var polled = [info(hosts[0].key, setup: 28), info(hosts[1].key, setup: 27), info(hosts[2].key, reachable: false),
                      info(hosts[3].key, connect: false), info(hosts[4].key)]
        if withFile { polled.append(info("legacy@192.0.2.20", source: "file", setup: 28)) }
        let live = UsageWindow(usedPercent: 42, resetsAt: now.addingTimeInterval(3600))
        let fixture = RemoteMachinesFixture(
            snapshotHosts: polled, remoteSetupVersion: 28,
            tunnels: [hosts[0].key: .up(remotePort: 40001, since: now.addingTimeInterval(-120)),
                      hosts[1].key: .connecting,
                      hosts[2].key: .down(reason: "ssh: connect to host builder.example.test port 22: Operation timed out",
                                          retryAt: now.addingTimeInterval(8), failures: 3),
                      hosts[4].key: .up(remotePort: 40002, since: now.addingTimeInterval(-20)),
                      "legacy@192.0.2.20": .up(remotePort: 40003, since: now.addingTimeInterval(-600))],
            usage: [hosts[0].key: HostUsage(fiveHour: live, sevenDay: nil, receivedAt: now.addingTimeInterval(-90)),
                    hosts[2].key: HostUsage(fiveHour: live, sevenDay: nil, receivedAt: now.addingTimeInterval(-7200)),
                    hosts[3].key: HostUsage(fiveHour: UsageWindow(usedPercent: 17, resetsAt: now.addingTimeInterval(3600)), sevenDay: nil,
                                            receivedAt: now.addingTimeInterval(-1200))],
            known: [hosts[3].key: 28], now: now)
        return RemoteRender(store: store, source: VibeIslandFixtureSource(), fixture: fixture)
    }
}

private enum RenderStore {
    @MainActor
    static func make(_ hosts: [RemoteHost]) -> RemoteHostStore {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vj-render-remotes-\(UUID().uuidString)").appendingPathComponent("remotes.json")
        let store = RemoteHostStore(url: url)
        try? store.save(hosts)
        return store
    }
}

/// A Vibe Island source that answers with one machine, so the card shows in a render.
struct VibeIslandFixtureSource: VibeIslandSource {
    func snapshot() -> VibeIslandSnapshot { VibeIslandSnapshot(preference: "[]", tunnelTargets: []) }
}

private final class ImportSource: VibeIslandSource {
    private(set) var calls = 0
    let value: VibeIslandSnapshot

    init(_ value: VibeIslandSnapshot) { self.value = value }

    func snapshot() -> VibeIslandSnapshot {
        calls += 1
        return value
    }
}

extension SelfTest {
    static let remoteNow = Date(timeIntervalSince1970: 1_800_000_000)

    static func checkRemotePane() async {
        checkRemoteStatusTable()
        checkRemoteRows()
        checkRemoteUsage()
        await checkRemoteModel()
    }

    private static func line(_ status: SettingsStatus, _ text: String) -> RemoteMachineStatus.Line { .init(status: status, text: text) }

    private static func checkRemoteStatusTable() {
        let now = remoteNow
        let timeout = "ssh: connect to host h port 22: Operation timed out\n"
        func tunnel(_ connect: Bool, _ phase: TunnelPhase?) -> RemoteMachineStatus.Line {
            RemoteMachineStatus.tunnel(connect: connect, phase: phase, now: now)
        }
        let up = { (seconds: TimeInterval) in TunnelPhase.up(remotePort: 40001, since: now.addingTimeInterval(-seconds)) }
        let down = { (failures: Int, retry: TimeInterval) in TunnelPhase.down(reason: timeout, retryAt: now.addingTimeInterval(retry), failures: failures) }
        let table: [(String, Bool, TunnelPhase?, RemoteMachineStatus.Line)] = [
            ("disconnected, whatever the tunnel was", false, up(60), line(.off, "Disconnected")),
            ("disconnected with a failing tunnel", false, down(5, 8), line(.off, "Disconnected")),
            ("connected with no phase yet", true, nil, line(.busy, "Connecting…")),
            ("connecting", true, .connecting, line(.busy, "Connecting…")),
            ("up under a minute", true, up(20), line(.ok, "Connected for under 1 min")),
            ("up 2 minutes", true, up(120), line(.ok, "Connected for 2 min")),
            ("up 3 hours", true, up(3 * 3600), line(.ok, "Connected for 3 h")),
            ("up 2 days", true, up(2 * 86400), line(.ok, "Connected for 2 d")),
            ("down after 1 failure", true, down(1, 8), line(.warning, "Not connected. ssh: connect to host h port 22: Operation timed out. Retrying in 8 s")),
            ("down after 3 failures", true, down(3, 8), line(.error, "Not connected. ssh: connect to host h port 22: Operation timed out. Retrying in 8 s")),
            ("a retry 7.2 s away rounds up", true, down(2, 7.2), line(.warning, "Not connected. ssh: connect to host h port 22: Operation timed out. Retrying in 8 s")),
            ("a retry already due", true, down(2, -1), line(.warning, "Not connected. ssh: connect to host h port 22: Operation timed out. Retrying now")),
        ]
        for (name, connect, phase, expected) in table {
            let got = tunnel(connect, phase)
            check("tunnel status, \(name)", got == expected, "\(got)")
        }

        let setupTable: [(String, Int?, Int?, Bool, RemoteMachineStatus.Line)] = [
            ("no version from a machine that answered", nil, 28, true, line(.warning, "Not set up")),
            ("no version and no answer", nil, 28, false, line(.off, "Setup status unknown")),
            ("a version behind the bundled one", 27, 28, true, line(.warning, "Needs update, 27 to 28")),
            ("the current version", 28, 28, true, line(.ok, "Set up, version 28")),
            ("a version ahead of the bundled one", 29, 28, true, line(.ok, "Set up, version 29")),
            ("a version with no bundled one to compare", 28, nil, true, line(.ok, "Set up, version 28")),
            ("a remembered version while unreachable", 27, 28, false, line(.warning, "Needs update, 27 to 28")),
            ("neither version known, answered", nil, nil, true, line(.warning, "Not set up")),
        ]
        for (name, version, current, answered, expected) in setupTable {
            let got = RemoteMachineStatus.setup(version: version, current: current, answered: answered)
            check("setup status, \(name)", got == expected, "\(got)")
        }

        let overall: [(String, Bool, SettingsStatus, SettingsStatus, SettingsStatus)] = [
            ("disconnected is off whatever the lines say", false, .ok, .ok, .off),
            ("two ok lines are ok", true, .ok, .ok, .ok),
            ("a warning beats ok", true, .ok, .warning, .warning),
            ("an error beats a warning", true, .error, .warning, .error),
            ("busy beats ok", true, .busy, .ok, .busy),
            ("a warning beats busy", true, .busy, .warning, .warning),
        ]
        for (name, connect, tunnelStatus, setupStatus, expected) in overall {
            let got = RemoteMachineStatus.overall(connect: connect, tunnel: line(tunnelStatus, "t"), setup: line(setupStatus, "s"))
            check("the status dot, \(name)", got == expected, "\(got)")
        }

        var combos = 0, allWords = true, disconnectedAlways = true
        let phases: [TunnelPhase?] = [nil, .connecting, up(30), down(1, 5), down(3, 5)]
        for connect in [true, false] {
            for phase in phases {
                for version in [nil, 10, 28, 40] as [Int?] {
                    for current in [nil, 28] as [Int?] {
                        let t = tunnel(connect, phase), s = RemoteMachineStatus.setup(version: version, current: current, answered: connect)
                        combos += 1
                        if t.text.isEmpty || s.text.isEmpty { allWords = false }
                        if !connect && t.text != "Disconnected" { disconnectedAlways = false }
                    }
                }
            }
        }
        check("every tunnel, connect, version, and bundled-version combination yields two words (\(combos) combinations)",
              combos == 80 && allWords && disconnectedAlways)
    }

    private static func checkRemoteRows() {
        let now = remoteNow
        func host(_ key: String, connect: Bool = true) -> RemoteHost {
            let parts = key.split(separator: "@").map(String.init)
            guard case .success(let value) = RemoteHost.validated(user: parts[0], host: parts[1], connect: connect) else { fatalError("bad fixture host \(key)") }
            return value
        }
        func info(_ key: String, source: String = "remotes", reachable: Bool = true, setup: Int?) -> HostInfo {
            var object: [String: Any] = ["key": key, "source": source, "reachable": reachable]
            if let setup { object["setupVersion"] = setup }
            return try! JSONDecoder().decode(HostInfo.self, from: JSONSerialization.data(withJSONObject: object))
        }
        var inputs = RemoteMachineEntry.Inputs(remoteSetupVersion: 28, now: now)

        inputs.snapshotHosts = [info("a@192.0.2.1", setup: nil)]
        var rows = RemoteMachineEntry.build(list: [host("a@192.0.2.1")], inputs)
        check("a machine that answered with no version reads Not set up and offers Set up",
              rows.first?.setup == line(.warning, "Not set up") && rows.first?.setupTitle == "Set up", "\(rows)")

        inputs.snapshotHosts = [info("a@192.0.2.1", reachable: false, setup: nil)]
        rows = RemoteMachineEntry.build(list: [host("a@192.0.2.1")], inputs)
        check("an unreachable machine with no history reads Setup status unknown, not Not set up",
              rows.first?.setup == line(.off, "Setup status unknown"), "\(rows)")

        inputs.known = ["a@192.0.2.1": 28]
        rows = RemoteMachineEntry.build(list: [host("a@192.0.2.1")], inputs)
        check("an unreachable machine keeps the last version it answered with and offers Re-setup",
              rows.first?.setup == line(.ok, "Set up, version 28") && rows.first?.setupTitle == "Re-setup", "\(rows)")

        inputs.snapshotHosts = [info("a@192.0.2.1", setup: nil)]
        rows = RemoteMachineEntry.build(list: [host("a@192.0.2.1")], inputs)
        check("a machine that answers with no version overrides a remembered one",
              rows.first?.setup == line(.warning, "Not set up"), "\(rows)")

        inputs.snapshotHosts = []
        rows = RemoteMachineEntry.build(list: [host("a@192.0.2.1", connect: false)], inputs)
        check("a disconnected machine shows its remembered version, with the Disconnected tunnel word",
              rows.first?.tunnel == line(.off, "Disconnected") && rows.first?.setup == line(.ok, "Set up, version 28")
                  && rows.first?.overall == .off && rows.first?.connect == false, "\(rows)")

        inputs = RemoteMachineEntry.Inputs(remoteSetupVersion: 28, now: now)
        inputs.snapshotHosts = [info("a@192.0.2.1", setup: 27), info("f@192.0.2.9", source: "file", setup: 28), info("a@192.0.2.1", source: "file", setup: 27)]
        rows = RemoteMachineEntry.build(list: [host("a@192.0.2.1")], inputs)
        check("a hosts-file machine follows the list, and one the list already holds is not listed twice",
              rows.map(\.key) == ["a@192.0.2.1", "f@192.0.2.9"] && rows.map(\.fromFile) == [false, true], "\(rows.map { "\($0.key) \($0.fromFile)" })")

        inputs.outcomes = ["a@192.0.2.1": SetupResult(ok: false, line: "VJ_SETUP_FAIL unreachable", version: nil)]
        rows = RemoteMachineEntry.build(list: [host("a@192.0.2.1")], inputs)
        check("a failed setup puts its reason in the setup status",
              rows.first?.setup == line(.error, "Setup failed: unreachable"), "\(rows)")

        inputs.outcomes = ["a@192.0.2.1": SetupResult(ok: true, line: "VJ_SETUP_OK version=28", version: 28)]
        rows = RemoteMachineEntry.build(list: [host("a@192.0.2.1")], inputs)
        check("a successful setup shows its version before the next poll says so",
              rows.first?.setup == line(.ok, "Set up, version 28"), "\(rows)")

        inputs.busy = ["a@192.0.2.1"]
        rows = RemoteMachineEntry.build(list: [host("a@192.0.2.1")], inputs)
        check("a machine being set up shows a busy status and disables Set up",
              rows.first?.setup == line(.busy, "Setting up…") && rows.first?.busy == true, "\(rows)")

        check("an IP literal host draws in SF Mono and a name does not",
              RemoteMachineEntry.build(list: [host("a@192.0.2.1")], .init()).first?.mono == true
                  && RemoteMachineEntry.build(list: [host("a@builder.example.test")], .init()).first?.mono == false)
    }

    private static func checkRemoteUsage() {
        let now = remoteNow
        func usage(_ five: Double?, _ seven: Double? = nil, age: TimeInterval = 60, resetIn: TimeInterval = 3600) -> HostUsage {
            HostUsage(fiveHour: five.map { UsageWindow(usedPercent: $0, resetsAt: now.addingTimeInterval(resetIn)) },
                      sevenDay: seven.map { UsageWindow(usedPercent: $0, resetsAt: now.addingTimeInterval(resetIn)) },
                      receivedAt: now.addingTimeInterval(-age))
        }
        func text(_ usage: HostUsage?) -> String { RemoteMachineStatus.usage(usage, now: now) }
        check("a fresh usage value reads Usage 42% used", text(usage(42)) == "Usage 42% used", text(usage(42)))
        check("the busier of the two windows is the one shown", text(usage(10, 63)) == "Usage 63% used", text(usage(10, 63)))
        check("a usage value older than the limit reads Usage unknown", text(usage(42, age: 3601)) == "Usage unknown")
        check("a usage value exactly at the limit is still shown", text(usage(42, age: 3600)) == "Usage 42% used")
        check("a machine with no usage reads Usage unknown", text(nil) == "Usage unknown")
        check("a window that has reset reads Usage unknown", text(usage(42, resetIn: -5)) == "Usage unknown")
        check("a usage report with no window reads Usage unknown", text(usage(nil)) == "Usage unknown")
    }

    private static func checkRemoteModel() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vj-selftest-machines-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appendingPathComponent("app.log")
        let previousLog = getenv("VIBE_JUMP_LOG").map { String(cString: $0) }
        setenv("VIBE_JUMP_LOG", log.path, 1)
        defer { if let previousLog { setenv("VIBE_JUMP_LOG", previousLog, 1) } else { unsetenv("VIBE_JUMP_LOG") } }

        func host(_ user: String, _ address: String, _ options: String = "", connect: Bool = true) -> RemoteHost {
            guard case .success(let value) = RemoteHost.validated(user: user, host: address, sshOptions: options, connect: connect) else { fatalError("bad fixture host") }
            return value
        }
        func engine(_ name: String, _ body: String) -> (Engine, URL) {
            let script = directory.appendingPathComponent("\(name).sh"), calls = directory.appendingPathComponent("\(name).calls")
            try? "#!/bin/zsh\nprint -r -- \"$*\" >> \(calls.path)\n\(body)\n".write(to: script, atomically: true, encoding: .utf8)
            return (Engine(path: script.path), calls)
        }
        let listed = host("juniper", "192.0.2.10", "-p 2222 -i ~/.ssh/id", connect: false)
        let fresh = host("tunnel", "203.0.113.5")

        let importStore = RemoteHostStore(url: directory.appendingPathComponent("import/remotes.json"))
        try? importStore.save([listed])
        let record = { (user: String, address: String) in "{\"user\":\"\(user)\",\"host\":\"\(address)\",\"sshOptions\":\"-p 22\",\"deployed\":true,\"autoConnect\":true}" }
        let source = ImportSource(VibeIslandSnapshot(preference: "[\(record("juniper", "192.0.2.10")),\(record("tunnel", "203.0.113.5"))]", tunnelTargets: []))
        let (importEngine, importCalls) = engine("import", "")
        var refreshes = 0
        let model = RemoteMachinesModel(store: importStore, engine: importEngine, source: source, refresh: { refreshes += 1 })
        check("the model reads nothing from Vibe Island until the pane opens", source.calls == 0)
        model.reload()
        check("the pane offers the Vibe Island card while the preference is readable, and reads it only to check",
              model.vibeIslandReadable && source.calls == 1 && model.hosts == [listed], "\(source.calls) \(model.hosts.map(\.key))")
        check("reloading does not add a machine", (try? importStore.load()) == [listed])
        let added = model.importAgain()
        let after = (try? importStore.load()) ?? []
        check("Import again on one listed and one new machine adds only the new one",
              added == 1 && after.map(\.key) == [listed.key, fresh.key], "\(String(describing: added)) \(after.map(\.key))")
        check("Import again leaves a listed machine's options and connect flag as they were",
              after.first == listed && after.first?.connect == false && after.first?.sshOptions == "-p 2222 -i ~/.ssh/id", "\(String(describing: after.first))")
        check("Import again refreshes the poll once, and reports what it added", refreshes == 1 && model.importNote == "Added 1 machine.", "\(refreshes) \(model.importNote ?? "")")
        let again = model.importAgain()
        check("a second Import again adds nothing and leaves the list alone",
              again == 0 && (try? importStore.load()) == after && model.importNote == "No new machines to add." && refreshes == 1,
              "\(String(describing: again)) \(refreshes)")
        let logged = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        check("Import again logs the count and no host name",
              logged.contains("remotes import-again vibe-island added=1") && !logged.contains("192.0.2.10") && !logged.contains("203.0.113.5"), logged)
        check("Import again never runs the engine", !FileManager.default.fileExists(atPath: importCalls.path))

        let hidden = RemoteMachinesModel(store: importStore, engine: importEngine, source: ImportSource(VibeIslandSnapshot(preference: nil, tunnelTargets: [])), refresh: {})
        hidden.reload()
        check("the Vibe Island card is hidden when the preference is not readable", !hidden.vibeIslandReadable)
        let none = RemoteMachinesModel(store: importStore, engine: importEngine, source: nil, refresh: {})
        none.reload()
        check("a test instance has no Vibe Island source, so no card and no import",
              !none.vibeIslandReadable && none.importAgain() == nil && (try? importStore.load()) == after)

        let connectStore = RemoteHostStore(url: directory.appendingPathComponent("connect/remotes.json"))
        try? connectStore.save([host("juniper", "192.0.2.10", "-p 2222"), host("dev", "192.0.2.11")])
        let (quiet, quietCalls) = engine("quiet", "")
        var connectRefreshes = 0
        let connecting = RemoteMachinesModel(store: connectStore, engine: quiet, source: nil, refresh: { connectRefreshes += 1 })
        connecting.reload()
        connecting.setConnect("juniper@192.0.2.10", false)
        let saved = (try? connectStore.load()) ?? []
        check("Disconnect saves connect=false for that machine only and keeps its options",
              saved.map(\.connect) == [false, true] && saved.first?.sshOptions == "-p 2222" && connecting.hosts == saved, "\(saved)")
        let mode = (try? FileManager.default.attributesOfItem(atPath: connectStore.url.path))?[.posixPermissions] as? NSNumber
        check("saving a connect change keeps remotes.json at 0600", mode?.intValue == 0o600, "\(String(describing: mode))")
        check("Disconnect refreshes the poll once", connectRefreshes == 1, "\(connectRefreshes)")
        connecting.setConnect("juniper@192.0.2.10", true)
        check("Connect saves connect=true", (try? connectStore.load())?.map(\.connect) == [true, true] && connectRefreshes == 2)
        connecting.setConnect("juniper@192.0.2.10", true)
        connecting.setConnect("nobody@192.0.2.99", false)
        check("Connect on a connected machine, or on an unknown key, changes and refreshes nothing",
              connectRefreshes == 2 && (try? connectStore.load())?.map(\.connect) == [true, true])
        check("Connect and Disconnect never call the engine, so a machine's Telegram bridge keeps running",
              !FileManager.default.fileExists(atPath: quietCalls.path))

        let brokenURL = directory.appendingPathComponent("broken/remotes.json")
        try? FileManager.default.createDirectory(at: brokenURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data("{not json".utf8).write(to: brokenURL)
        let broken = RemoteMachinesModel(store: RemoteHostStore(url: brokenURL), engine: quiet, source: source, refresh: {})
        broken.reload()
        broken.setConnect("juniper@192.0.2.10", true)
        broken.importAgain()
        check("an unreadable list shows an error and is never overwritten by Connect or Import again",
              broken.loadError != nil && (try? Data(contentsOf: brokenURL)) == Data("{not json".utf8))

        let (ok, okCalls) = engine("setup-ok", "print 'VJ_SETUP_OK version=28 tmux=unchanged'")
        var setupRefreshes = 0
        let setting = RemoteMachinesModel(store: connectStore, engine: ok, source: nil, refresh: { setupRefreshes += 1 })
        setting.reload()
        await setting.setUp("juniper@192.0.2.10")
        let calls = (try? String(contentsOf: okCalls, encoding: .utf8)) ?? ""
        check("Set up runs --setup for that machine, and records the version it reports",
              calls == "--setup juniper@192.0.2.10\n" && setting.outcomes["juniper@192.0.2.10"]?.version == 28 && setting.known["juniper@192.0.2.10"] == 28
                  && setting.busy.isEmpty && setupRefreshes == 1, "\(calls) \(setting.outcomes) \(setupRefreshes)")
        let (bad, _) = engine("setup-bad", "print 'VJ_SETUP_FAIL unreachable'; exit 1")
        let failing = RemoteMachinesModel(store: connectStore, engine: bad, source: nil, refresh: {})
        failing.reload()
        await failing.setUp("dev@192.0.2.11")
        var inputs = RemoteMachineEntry.Inputs(remoteSetupVersion: 28, now: remoteNow)
        inputs.outcomes = failing.outcomes
        let failedRows = RemoteMachineEntry.build(list: failing.hosts, inputs)
        check("a failed Set up keeps the engine's reason in the row and leaves the list alone",
              failedRows.last?.setup == line(.error, "Setup failed: unreachable") && failing.known["dev@192.0.2.11"] == nil
                  && (try? connectStore.load())?.count == 2, "\(failedRows.last?.setup as Any)")
        check("Set up never writes the list", (try? connectStore.load())?.map(\.connect) == [true, true])

        let unknown = RemoteMachinesModel(store: connectStore, engine: ok, source: nil, refresh: {})
        unknown.note([try! JSONDecoder().decode(HostInfo.self, from: Data(#"{"key":"a@b","source":"remotes","reachable":true,"connect":true,"setupVersion":27}"#.utf8)),
                      try! JSONDecoder().decode(HostInfo.self, from: Data(#"{"key":"c@d","source":"remotes","reachable":false,"connect":true,"setupVersion":9}"#.utf8))])
        check("the model remembers the setup version of a machine that answered, and not of one that did not",
              unknown.known == ["a@b": 27], "\(unknown.known)")
    }
}

extension SelfTest {
    /// The empty list, a hosts-file machine, and the pane scrolled to its end.
    static func renderRemoteMachineVariants(into dir: URL, defaults: UserDefaults, settingsFile: URL) async {
        SettingsPane.remoteMachines.store(in: defaults)
        let variants: [(String, RemoteRender, Bool, Bool)] = [
            ("empty", RemoteRender(source: VibeIslandFixtureSource()), false, false),
            ("file", .fixture(withFile: true), true, false),
            ("end", .fixture(), true, false),
            ("end-dark", .fixture(), true, true),
        ]
        for (name, remote, end, dark) in variants {
            guard let shot = await SettingsRender.shot(defaults: defaults, settingsFile: settingsFile, dark: dark, scrollToEnd: end, remote: remote),
                  let data = shot.frame.representation(using: .png, properties: [:]) else { continue }
            let file = "render-settings-remote-machines-\(name).png"
            try? data.write(to: dir.appendingPathComponent(file))
            print("wrote \(file)")
        }
    }
}
