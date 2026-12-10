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
}

import AppKit
import SwiftUI

extension SelfTest {
    static func renderPanels(prefix: String) async -> Int32 {
        renderMenuBar(prefix: prefix)
        renderIndicators(prefix: prefix)
        let store = SessionStore(engine: .resolve())
        store.tunnels = [
            "user@192.0.2.10": .up(remotePort: 42421),
            "dev@192.0.2.11": .connecting,
            "old@192.0.2.12": .down(reason: "ssh: connect to host 192.0.2.12 port 22: Operation timed out", retryAt: Date().addingTimeInterval(8)),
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
