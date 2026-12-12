import Foundation

@MainActor
enum SelfTest {
    private static var failures = 0

    static func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        print("\(ok ? "PASS" : "FAIL")  \(name)\(ok ? "" : "  " + detail())")
        if !ok { failures += 1 }
    }

    static func run() async -> Int32 {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["VIBE_JUMP_ENGINE"] else {
            print("usage: VIBE_JUMP_ENGINE=<fake-engine.sh> VibeJump --selftest")
            return 2
        }
        let engine = Engine(path: path)

        do {
            let snapshot = try await engine.list()
            print("decoded: version=\(snapshot.version) hosts=\(snapshot.hosts.count) sessions=\(snapshot.sessions.count)")
            for h in snapshot.hosts { print("  host \(h.key) label=\(h.label) source=\(h.source) reachable=\(h.reachable)") }
            for s in snapshot.sessions {
                print("  session \(s.id) name=\(s.name) status=\(s.status) attached=\(s.attached) age=\(shortAge(since: s.activity)) cwd=\(s.cwd)")
            }
            check("three hosts decoded", snapshot.hosts.count == 3)
            check("unreachable host decoded", snapshot.hosts.contains { !$0.reachable })
            check("unknown status string maps to .unknown", snapshot.sessions.last?.status == .unknown)
            check("working status decoded", snapshot.sessions.first?.status == .working)
            check("activity is a Date from seconds", abs(snapshot.sessions[0].activity.timeIntervalSinceNow) < 5)
            check("shortAge formats", shortAge(since: snapshot.sessions[1].activity) == "2h" && shortAge(since: snapshot.sessions[2].activity) == "2d")
            check("host setupVersion and remoteSetupVersion decoded",
                  snapshot.hosts.first?.setupVersion == 11 && snapshot.hosts[1].setupVersion == 10 && snapshot.remoteSetupVersion == 11)
            let sparse = Data(#"{"version":1,"generatedAt":1,"hosts":[{"key":"a@b","label":"b","source":"remotes","reachable":true}],"sessions":[]}"#.utf8)
            let old = try? JSONDecoder().decode(Snapshot.self, from: sparse)
            check("a snapshot without the new fields defaults connect and leaves the versions nil",
                  old?.hosts.first?.connect == true && old?.hosts.first?.setupVersion == nil && old?.remoteSetupVersion == nil)
            let off = Data(#"{"version":1,"generatedAt":1,"hosts":[{"key":"a@b","label":"b","source":"remotes","reachable":true,"connect":false,"setupVersion":9}],"sessions":[]}"#.utf8)
            let disconnected = try? JSONDecoder().decode(Snapshot.self, from: off)
            check("a host decodes connect false and its setupVersion",
                  disconnected?.hosts.first?.connect == false && disconnected?.hosts.first?.setupVersion == 9)

            let cards = snapshot.sessions.map { SessionCard(row: .polled($0, live: nil), hostLabels: [:]) }
            let cases: [(String, [String])] = [
                ("", ["my-project", "infra-2", "a-very-long-session-name-that-should-truncate-in-the-middle-of-the-row"]),
                ("my-pro", ["my-project"]),
                ("INFRA", ["infra-2"]),
                ("192.0.2.11", ["a-very-long-session-name-that-should-truncate-in-the-middle-of-the-row"]),
                ("/srv/dev", ["a-very-long-session-name-that-should-truncate-in-the-middle-of-the-row"]),
                ("claude code", ["my-project", "infra-2"]),
                ("infra 192.0.2.10", ["infra-2"]),
                ("nomatch", []),
            ]
            for (query, expected) in cases {
                let got = SessionFilter.apply(cards, query: query).map(\.name)
                check("filter \"\(query)\"", got == expected, "got \(got)")
            }

            let groups = HostGroup.build(hosts: snapshot.hosts, cards: cards, includeEmpty: true)
            check("groups keep unreachable host header", groups.map(\.label) == ["192.0.2.10", "192.0.2.11", "192.0.2.12"] && !groups[2].reachable)
            let filteredGroups = HostGroup.build(hosts: snapshot.hosts, cards: SessionFilter.apply(cards, query: "infra"), includeEmpty: false)
            check("groups hide empty hosts while filtering", filteredGroups.map(\.label) == ["192.0.2.10"])

            let store = SessionStore(engine: engine)
            store.refresh()
            store.refresh()
            while let task = store.refreshTask { await task.value }
            if case .loaded = store.state { check("store reaches .loaded", true) } else { check("store reaches .loaded", false) }
            check("store.filtered follows display order", store.filtered.map(\.name).first == "my-project")
            store.query = "infra"
            check("typing a query selects first match", store.selection == "user@192.0.2.10|%3")
            store.query = ""
            store.moveSelection(1); store.moveSelection(1); store.moveSelection(1)
            check("moveSelection clamps at the end", store.selection == store.filtered.last?.id)
            check("cwd suggestions are per host and distinct", store.cwdSuggestions(for: "user@192.0.2.10").count == 2)
        } catch {
            check("list against fake engine", false, "\(error)")
        }

        do { try await Engine(path: path).kill(host: "h", pane: "%0"); check("kill ok", true) }
        catch { check("kill ok", false, "\(error)") }

        setenv("FAKE_MODE", "killfail", 1)
        do { try await engine.kill(host: "h", pane: "%0"); check("kill rejected", false) }
        catch { check("kill rejected surfaces engine message", (error as? EngineError) == .rejected("pane not found"), "\(error)") }

        setenv("FAKE_MODE", "fail", 1)
        do { _ = try await engine.list(); check("nonZeroExit", false) }
        catch { check("nonZeroExit carries code and stderr", (error as? EngineError) == .nonZeroExit(code: 3, stderr: "fake engine failure"), "\(error)") }

        setenv("FAKE_MODE", "garbage", 1)
        do { _ = try await engine.list(); check("badOutput", false) }
        catch { check("badOutput on non-JSON", { if case .badOutput = error as? EngineError { return true } else { return false } }(), "\(error)") }

        setenv("FAKE_MODE", "slow", 1)
        do { _ = try await Engine(path: path, timeout: 1).list(); check("timedOut", false) }
        catch { check("timedOut after the limit", (error as? EngineError) == .timedOut(seconds: 1), "\(error)") }
        unsetenv("FAKE_MODE")

        do { _ = try await Engine(path: "/nonexistent/engine").list(); check("engineMissing", false) }
        catch { check("engineMissing for absent path", (error as? EngineError) == .engineMissing(path: "/nonexistent/engine"), "\(error)") }

        checkEngineResults()
        await checkNewSessionKinds(engine)
        checkForeignHome()
        let samplesDir = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("hook-samples")
        await checkSessions(engine, samplesDir: samplesDir)
        await checkHooks(samplesDir: samplesDir)
        await checkBridgeGolden(samplesDir: samplesDir)
        await checkHookInstaller()
        await checkTunnels()
        await checkCards(engine)
        await checkPermissions(engine)
        await checkAnswers(engine)
        await checkPlans(engine)
        await checkQuestions(engine, samplesDir: samplesDir)
        await checkAttention()
        await checkGlyph(engine)
        checkIndicator()
        checkCreatureRender()
        await checkReplies(engine)
        await checkUsage(engine)
        await checkRouterUsage(engine)
        await checkUsageSections()
        await checkSessionData(engine)
        checkWork()
        await checkWorkArchive(engine)
        checkWorkBackgroundStop()
        checkWorkBackgroundStopRace()
        checkWorkBackgroundShell()
        checkFinishedTurnOrigin()
        await checkWorkCard(engine)
        await checkPanelLayout(engine)
        await checkPanelBehavior(engine)
        await checkFocus(engine)
        await checkAskAutoOpenFocus(engine)
        await checkCompaction(engine)
        await checkTheme(engine)
        await checkSettings()
        checkRemoteHosts()
await checkRemotePane()
        await checkEditMenu()
        await checkNaming(engine)
        await checkHotkeys(engine)
        await checkTelegram(samplesDir: samplesDir)

        await SelfTestDefaults.cleanup()
        print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
        return failures == 0 ? 0 : 1
    }
}

extension SelfTest {
    static func checkNewSessionKinds(_ engine: Engine) async {
        let log = NSTemporaryDirectory() + "vj-selftest-argv-\(getpid()).log"
        try? FileManager.default.removeItem(atPath: log)
        setenv("FAKE_ENGINE_LOG", log, 1)
        defer { unsetenv("FAKE_ENGINE_LOG"); try? FileManager.default.removeItem(atPath: log) }
        do {
            try await engine.newSession(host: "h@1.2.3.4", dir: "~/proj", kind: .claude)
            try await engine.newSession(host: "h@1.2.3.4", dir: "~/proj", kind: .ssh)
            let lines = ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "")
                .split(separator: "\n").map { $0.split(separator: " ", maxSplits: 1).dropFirst().joined() }
            check("kind claude runs --new with the chosen folder", lines.first == "--new h@1.2.3.4 ~/proj", "\(lines)")
            check("kind ssh runs --shell in ~ whatever the folder field holds", lines.last == "--shell h@1.2.3.4 ~", "\(lines)")
        } catch {
            check("newSession against fake engine", false, "\(error)")
        }
        check("form starts on Claude", SessionStore(engine: engine).draft.kind == .claude)
    }

    static func checkForeignHome() {
        let real = NSTemporaryDirectory() + "vj-selftest-home-\(getpid())"
        let link = real + "-link"
        try? FileManager.default.createDirectory(atPath: real, withIntermediateDirectories: true)
        try? FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real)
        defer { try? FileManager.default.removeItem(atPath: link); try? FileManager.default.removeItem(atPath: real) }
        check("no HOME is not a foreign home", foreignHome(env: [:], realHome: real) == nil)
        check("the user's own HOME is not foreign, with a trailing slash or through a symlink",
              foreignHome(env: ["HOME": real], realHome: real) == nil && foreignHome(env: ["HOME": real + "/"], realHome: real) == nil
                && foreignHome(env: ["HOME": link], realHome: real) == nil)
        check("a sandbox HOME is foreign, so the UI refuses to start", foreignHome(env: ["HOME": real + "/sandbox"], realHome: real) == real + "/sandbox")
    }

    static func checkEngineResults() {
        let setupOK = SetupResult.parse("""
        installing...
        VJ_SETUP_OK version=28 tmux=changed curl=changed hooks=changed statusline=changed bridge=systemd
        """, status: 0)
        check("setup ok parses the version and the line",
              setupOK.ok && setupOK.version == 28 && setupOK.line.hasPrefix("VJ_SETUP_OK version=28 "), "\(setupOK)")
        let setupFail = SetupResult.parse("VJ_SETUP_FAIL hooks: failed", status: 1)
        check("setup failure parses its line", !setupFail.ok && setupFail.line == "VJ_SETUP_FAIL hooks: failed" && setupFail.version == nil, "\(setupFail)")
        let unreachable = SetupResult.parse("VJ_SETUP_FAIL unreachable", status: 1)
        check("setup unreachable parses", !unreachable.ok && unreachable.line == "VJ_SETUP_FAIL unreachable", "\(unreachable)")
        let bare = SetupResult.parse("", status: 1)
        check("setup with no result line names a failure", !bare.ok && bare.line == "VJ_SETUP_FAIL exit-1", "\(bare)")
        let setupBad = SetupResult.parse("", status: 2)
        check("setup exit 2 names a bad host", setupBad.line == "VJ_SETUP_FAIL bad-host", "\(setupBad)")

        let ok = TestHostResult.parse("VJ_TEST_OK setup=11 tmux=yes python3=yes dropped=0", status: 0)
        check("test ok parses every field", ok.ok && ok.setup == 11 && ok.tmux && ok.python3 && ok.dropped == 0 && ok.reason == nil, "\(ok)")
        let none = TestHostResult.parse("VJ_TEST_OK setup=none tmux=no python3=no dropped=2", status: 0)
        check("test ok parses no setup and dropped options", none.ok && none.setup == nil && !none.tmux && !none.python3 && none.dropped == 2, "\(none)")
        for reason in ["auth", "hostkey", "unreachable", "timeout"] {
            let result = TestHostResult.parse("VJ_TEST_FAIL \(reason)", status: 1)
            check("test failure parses \(reason)", !result.ok && result.reason == reason, "\(result)")
        }
        let testBad = TestHostResult.parse("", status: 2)
        check("test exit 2 names a bad host", !testBad.ok && testBad.reason == "bad-host", "\(testBad)")
    }

    static func checkRemoteHosts() {
        let record = { (user: String, host: String, deployed: Bool) -> [String: Any] in
            ["id": "3F2504E0-4F89-11D3-9A0C-0305E82C3301", "host": host, "user": user,
             "sshOptions": "-p 2222 -i ~/.ssh/id_ed25519", "deployed": deployed, "autoConnect": true,
             "remoteForwardPort": 40000, "remoteClaudeUsageRelayEnabled": true, "lastDeployedAt": 1733700000,
             "deployedHookVersion": "1.12.0", "deployedRemoteAgentVersion": "1.0.0", "deployedAppBuild": "42"]
        }
        let json = { (records: [[String: Any]]) -> String in
            (try? JSONSerialization.data(withJSONObject: records)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        }
        guard case .success(let expected) = RemoteHost.validated(user: "juniper", host: "192.0.2.10",
                                                                  sshOptions: "-p 2222 -i ~/.ssh/id_ed25519", connect: true) else {
            check("the 12-field fixture host validates", false)
            return
        }
        let fixture = json([record("juniper", "192.0.2.10", true)])
        let encoded = Data(fixture.utf8).base64EncodedString()
        for (label, pref) in [("base64", encoded), ("raw JSON", fixture)] {
            let result = VibeIslandImport.hosts(pref: pref, tunnelTargets: [])
            check("the import decodes \(label) into one host with its options and connect",
                  result.hosts == [expected] && result.skipped == 0, "\(result.hosts) skipped \(result.skipped)")
        }
        check("a String preference passes through the snapshot reader",
              SystemVibeIslandSource.preferenceText(fixture) == fixture)
        for (label, bytes) in [("raw JSON bytes", Data(fixture.utf8)), ("base64 text bytes", Data(encoded.utf8))] {
            let result = VibeIslandImport.hosts(pref: SystemVibeIslandSource.preferenceText(bytes), tunnelTargets: [])
            check("a CFData preference of \(label) imports one host",
                  result.hosts == [expected] && result.skipped == 0, "\(result.hosts) skipped \(result.skipped)")
        }
        check("a CFData preference that is not UTF-8 is ignored",
              SystemVibeIslandSource.preferenceText(Data([0xFF, 0xFE])) == nil
                  && SystemVibeIslandSource.preferenceText(nil) == nil)

        let skipped = VibeIslandImport.hosts(pref: json([record("juniper", "192.0.2.10", false),
                                                          record("bad user", "192.0.2.10", true),
                                                          record("juniper", "2001:db8::1", true)]), tunnelTargets: [])
        check("the import skips a not-deployed entry, a bad user, and an IPv6 host",
              skipped.hosts.isEmpty && skipped.skipped == 3, "\(skipped.hosts.map(\.key)) skipped \(skipped.skipped)")

        let tunnel = VibeIslandImport.hosts(pref: fixture, tunnelTargets: ["juniper@192.0.2.10", "tunnel@203.0.113.5"])
        check("the import adds a tunnel target once, with empty options and connect",
              tunnel.hosts.map(\.key) == ["juniper@192.0.2.10", "tunnel@203.0.113.5"]
                  && tunnel.hosts.last?.sshOptions == "" && tunnel.hosts.last?.connect == true,
              "\(tunnel.hosts.map(\.key))")

        check("the ssh option allowlist drops an injection and keeps the engine's tokens",
              SSHOptions.sanitized("-p 2222 -o ProxyCommand=curl -i ~/.ssh/id -4 --evil -o LocalCommand=sh") == "-p 2222 -i ~/.ssh/id -4",
              SSHOptions.sanitized("-p 2222 -o ProxyCommand=curl -i ~/.ssh/id -4 --evil -o LocalCommand=sh"))

        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vj-selftest-remotes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = RemoteHostStore(url: directory.appendingPathComponent("remotes.json"))
        guard case .success(let second) = RemoteHost.validated(user: "tunnel", host: "203.0.113.5") else { return }
        check("a fresh store has no file", !store.exists)
        do {
            try store.save([expected, second])
            check("the store round-trips validated hosts", try store.load() == [expected, second])
            let mode = (try? FileManager.default.attributesOfItem(atPath: store.url.path))?[.posixPermissions] as? NSNumber
            check("remotes.json saves at 0600", mode?.intValue == 0o600, "mode \(String(mode?.intValue ?? 0, radix: 8))")
        } catch {
            check("the store saves and loads", false, "\(error)")
        }
        var refused: String?
        do { try store.save([expected, expected]) } catch RemoteHostStoreError.duplicateKey(let key) { refused = key } catch {}
        check("the store refuses a duplicate key", refused == expected.key)

        let absent = RemoteHostStore(url: directory.appendingPathComponent("absent/remotes.json"))
        let source = CountingVibeIslandSource(preference: encoded, tunnelTargets: ["tunnel@203.0.113.5"])
        let log = directory.appendingPathComponent("import.log")
        let previousLog = getenv("VIBE_JUMP_LOG").map { String(cString: $0) }
        setenv("VIBE_JUMP_LOG", log.path, 1)
        defer {
            if let previousLog { setenv("VIBE_JUMP_LOG", previousLog, 1) } else { unsetenv("VIBE_JUMP_LOG") }
        }
        let imported = RemoteHosts.importIfNeeded(store: absent, source: source)
        let logged = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        check("the launch import runs when remotes.json is absent",
              imported?.hosts.count == 2 && source.calls == 1 && absent.exists)
        check("the launch logs the counts and no host name",
              logged.contains("remotes import vibe-island hosts=2 skipped=0") && !logged.contains("192.0.2.10"), logged)

        let presentSource = CountingVibeIslandSource(preference: encoded, tunnelTargets: [])
        let again = RemoteHosts.importIfNeeded(store: absent, source: presentSource)
        check("the launch never reads Vibe Island when remotes.json exists",
              again == nil && presentSource.calls == 0)

        let emptyURL = directory.appendingPathComponent("empty/remotes.json")
        try? FileManager.default.createDirectory(at: emptyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: emptyURL.path, contents: Data())
        let emptySource = CountingVibeIslandSource(preference: encoded, tunnelTargets: [])
        let emptyResult = RemoteHosts.importIfNeeded(store: RemoteHostStore(url: emptyURL), source: emptySource)
        check("an empty remotes.json stops the import and is left alone",
              emptyResult == nil && emptySource.calls == 0 && (try? Data(contentsOf: emptyURL)) == Data())

        let emptyStore = RemoteHostStore(url: directory.appendingPathComponent("empty-list/remotes.json"))
        let wrote = RemoteHosts.importIfNeeded(store: emptyStore, source: CountingVibeIslandSource())
        check("the launch writes even an empty list, so the import runs once",
              wrote?.hosts.isEmpty == true && emptyStore.exists && (try? emptyStore.load())?.isEmpty == true)

        let real = RemoteHosts.location(supportDirOverride: nil)
        let realExists = FileManager.default.fileExists(atPath: real.path)
        let realBefore = FileManager.default.contents(atPath: real.path)
        _ = RemoteHosts.importIfNeeded(store: RemoteHostStore(url: directory.appendingPathComponent("untouched/remotes.json")),
                                       source: CountingVibeIslandSource(preference: encoded))
        check("a test instance leaves the real remotes.json untouched",
              FileManager.default.fileExists(atPath: real.path) == realExists
                  && FileManager.default.contents(atPath: real.path) == realBefore)

        check("a test instance stores remotes.json in its support dir",
              RemoteHosts.location(supportDirOverride: "/tmp/support").path == "/tmp/support/remotes.json")
        check("the real instance stores remotes.json under ~/.config/vibe-jump",
              RemoteHosts.location(supportDirOverride: nil).path == NSString(string: "~/.config/vibe-jump/remotes.json").expandingTildeInPath)
        check("the engine child environment points VIBE_JUMP_REMOTES at the list",
              Engine.childEnvironment()["VIBE_JUMP_REMOTES"] == RemoteHosts.location.path)
    }
}

private final class CountingVibeIslandSource: VibeIslandSource {
    private(set) var calls = 0
    private let value: VibeIslandSnapshot

    init(preference: String? = nil, tunnelTargets: [String] = []) {
        value = VibeIslandSnapshot(preference: preference, tunnelTargets: tunnelTargets)
    }

    func snapshot() -> VibeIslandSnapshot {
        calls += 1
        return value
    }
}

import AppKit
import SwiftUI

extension SelfTest {
    static func renderPanels(prefix: String) async -> Int32 {
        renderMenuBar(prefix: prefix)
        renderIndicators(prefix: prefix)
        let store = SessionStore(engine: .resolve())
        store.tunnels = [
            "user@192.0.2.10": .up(remotePort: 42421, since: Date().addingTimeInterval(-120)),
            "dev@192.0.2.11": .connecting,
            "old@192.0.2.12": .down(reason: "ssh: connect to host 192.0.2.12 port 22: Operation timed out", retryAt: Date().addingTimeInterval(8), failures: 3),
        ]
        store.applyUsage(usageFixture(), host: usageHost)
        store.refresh()
        while let task = store.refreshTask { await task.value }
        store.resetForOpen()

        func snap(_ name: String, dark: Bool = false) async {
            guard let (data, size) = await PanelRender.png(of: store, dark: dark) else { return }
            try? data.write(to: URL(fileURLWithPath: "\(prefix)-\(name).png"))
            print("wrote \(prefix)-\(name).png \(Int(size.width))x\(Int(size.height))")
        }

        await snap("list")
        await snap("list-dark", dark: true)
        store.query = "infra"
        await snap("filtered")
        store.query = ""
        store.openNewSession()
        for kind in NewSessionKind.allCases {
            store.draft.kind = kind
            await snap("new-\(kind.rawValue)")
        }
        store.closeNewSession()
        store.requestKill(store.filtered[0].session!)
        await snap("kill")
        await renderCards(prefix: prefix, engine: .resolve())
        await renderWork(prefix: prefix, engine: .resolve())
        await renderFocus(prefix: prefix, engine: .resolve())
        await renderCompaction(prefix: prefix, engine: .resolve())
        await renderTheme(prefix: prefix, engine: .resolve())
        await renderNaming(prefix: prefix, engine: .resolve())
        await renderPlans(prefix: prefix, engine: .resolve())
        await renderUsageAccounts(prefix: prefix)
        return 0
    }
}
