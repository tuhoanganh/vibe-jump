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
                let got = SessionFilter.apply(snapshot.sessions, query: query).map(\.name)
                check("filter \"\(query)\"", got == expected, "got \(got)")
            }

            let groups = HostGroup.build(hosts: snapshot.hosts, sessions: snapshot.sessions, includeEmpty: true)
            check("groups keep unreachable host header", groups.map(\.label) == ["192.0.2.10", "192.0.2.11", "192.0.2.12"] && !groups[2].reachable)
            let filteredGroups = HostGroup.build(hosts: snapshot.hosts, sessions: SessionFilter.apply(snapshot.sessions, query: "infra"), includeEmpty: false)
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
        let samplesDir = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("hook-samples")
        await checkSessions(engine, samplesDir: samplesDir)
        await checkHooks(samplesDir: samplesDir)
        await checkHookInstaller()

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
}

import AppKit
import SwiftUI

extension SelfTest {
    static func renderPanels(prefix: String) async -> Int32 {
        let store = SessionStore(engine: .resolve())
        store.refresh()
        while let task = store.refreshTask { await task.value }
        store.resetForOpen()

        func snap(_ name: String, dark: Bool = false) async {
            let scheme: ColorScheme = dark ? .dark : .light
            let hosting = NSHostingView(rootView: PanelView(store: store)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, scheme))
            hosting.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 100),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = hosting
            for _ in 0..<3 {
                hosting.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(150))
            }
            let size = hosting.fittingSize
            window.setContentSize(size)
            hosting.frame = NSRect(origin: .zero, size: size)
            hosting.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(150))
            guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(prefix)-\(name).png"))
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
        store.requestKill(store.filtered[0])
        await snap("kill")
        return 0
    }
}
