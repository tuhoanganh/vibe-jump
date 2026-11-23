import AppKit
import Foundation

extension SelfTest {
    static let usageHost = "user@192.0.2.10"
    private static let usageSecret = "SECRET-\(UUID().uuidString)"

    static func usageFixture(now: Date = Date()) -> HostUsage {
        HostUsage(fiveHour: UsageWindow(usedPercent: 8, resetsAt: now.addingTimeInterval(3600)),
                  sevenDay: UsageWindow(usedPercent: 4, resetsAt: now.addingTimeInterval(3 * 86400)), receivedAt: now)
    }

    private static func statusline(_ rateLimits: String?) -> Data {
        let limits = rateLimits.map { ",\"rate_limits\":\($0)" } ?? ""
        return Data("{\"session_id\":\"\(usageSecret)\",\"cwd\":\"/\(usageSecret)\",\"model\":{\"id\":\"m\"},\"cost\":{\"total_cost_usd\":1.5}\(limits)}".utf8)
    }

    private static let sampleLimits = "{\"five_hour\":{\"used_percentage\":8,\"resets_at\":1794219000},\"seven_day\":{\"used_percentage\":4,\"resets_at\":1794754800}}"

    static func checkUsage(_ engine: Engine) async {
        checkUsageDecode()
        checkUsageMeter()
        checkUsageStore()
        await checkUsageServer()
        await checkUsageRender(engine)
    }

    private static func checkUsageDecode() {
        let now = Date(timeIntervalSince1970: 1794200000)
        let full = UsageSnapshot.decode(statusline(sampleLimits), at: now)
        check("statusline sample decodes both windows", full == HostUsage(
            fiveHour: UsageWindow(usedPercent: 8, resetsAt: Date(timeIntervalSince1970: 1794219000)),
            sevenDay: UsageWindow(usedPercent: 4, resetsAt: Date(timeIntervalSince1970: 1794754800)), receivedAt: now), "\(String(describing: full))")
        check("a body without rate_limits decodes to nil", UsageSnapshot.decode(statusline(nil), at: now) == nil)
        let oneWindow = UsageSnapshot.decode(statusline("{\"five_hour\":{\"used_percentage\":12.5,\"resets_at\":1794219000}}"), at: now)
        check("one window decodes and the other stays nil", oneWindow?.fiveHour?.usedPercent == 12.5 && oneWindow?.sevenDay == nil)
        let badPercent = UsageSnapshot.decode(statusline("{\"five_hour\":{\"used_percentage\":\"high\",\"resets_at\":1794219000},\"seven_day\":{\"used_percentage\":4,\"resets_at\":1794754800}}"), at: now)
        check("a non-numeric used_percentage drops only that window", badPercent?.fiveHour == nil && badPercent?.sevenDay?.usedPercent == 4)
        check("a window without resets_at is dropped, none left gives nil", UsageSnapshot.decode(statusline("{\"five_hour\":{\"used_percentage\":8}}"), at: now) == nil)
        check("garbage bytes decode to nil", UsageSnapshot.decode(Data([0xff, 0x00, 0x7b, 0x22]), at: now) == nil && UsageSnapshot.decode(Data("[1,2]".utf8), at: now) == nil)
        let spend = UsageSnapshot.decode(statusline("{\"five_hour\":{\"used_percentage\":8,\"resets_at\":1794219000},\"spend_limit\":{\"used_percentage\":50,\"resets_at\":1}}"), at: now)
        check("spend_limit is ignored", spend?.fiveHour?.usedPercent == 8 && spend?.sevenDay == nil)
        let clamped = UsageSnapshot.decode(statusline("{\"five_hour\":{\"used_percentage\":250,\"resets_at\":1794219000},\"seven_day\":{\"used_percentage\":-3,\"resets_at\":1794754800}}"), at: now)
        check("percentages clamp to 0...100", clamped?.fiveHour?.usedPercent == 100 && clamped?.sevenDay?.usedPercent == 0)
    }

    private static func checkUsageMeter() {
        let now = Date(timeIntervalSince1970: 1794200000)
        func usage(_ five: Double?, _ seven: Double?, fiveResets: Double = 1794219000, sevenResets: Double = 1794754800) -> HostUsage {
            HostUsage(fiveHour: five.map { UsageWindow(usedPercent: $0, resetsAt: Date(timeIntervalSince1970: fiveResets)) },
                      sevenDay: seven.map { UsageWindow(usedPercent: $0, resetsAt: Date(timeIntervalSince1970: sevenResets)) }, receivedAt: now)
        }
        check("meter text for the sample", UsageMeter.text(usage(8, 4), now: now) == "5h 92% left · 7d 96% left", "\(String(describing: UsageMeter.text(usage(8, 4), now: now)))")
        check("an expired window is dropped from the text", UsageMeter.text(usage(8, 4, fiveResets: 1794100000), now: now) == "7d 96% left")
        check("every window expired gives nil", UsageMeter.text(usage(8, 4, fiveResets: 1794100000, sevenResets: 1794100000), now: now) == nil
              && UsageMeter.level(usage(8, 4, fiveResets: 1794100000, sevenResets: 1794100000), now: now) == nil)
        check("a window resetting exactly now counts as reset", UsageMeter.text(usage(8, nil, fiveResets: 1794200000), now: now) == nil)
        check("percentages round to whole numbers", UsageMeter.text(usage(7.6, 4.4), now: now) == "5h 92% left · 7d 96% left")
        check("remaining plus used is 100 for a fractional input", UsageWindow(usedPercent: 7.6, resetsAt: now).remaining + UsageWindow(usedPercent: 7.6, resetsAt: now).percent == 100
              && UsageWindow(usedPercent: 7.6, resetsAt: now).remaining == 92)
        func level(_ five: Double, _ seven: Double? = nil) -> UsageLevel? { UsageMeter.level(usage(five, seven), now: now) }
        check("level follows the rounded remaining percentage", level(79.4) == .normal && level(79.5) == .high && level(94.4) == .high && level(94.5) == .critical)
        check("level is the max of the shown windows", level(10, 96) == .critical && level(85, 10) == .high)
        check("an expired hot window does not tint the meter", UsageMeter.level(usage(99, 10, fiveResets: 1794100000), now: now) == .normal)
        let tip = UsageMeter.tooltip(usage(8, 4), now: now)
        func clock(_ format: String, _ seconds: Double) -> String {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = format
            return f.string(from: Date(timeIntervalSince1970: seconds))
        }
        check("tooltip names both windows and their local reset times",
              tip == "5-hour limit 92% left, resets \(clock("HH:mm", 1794219000)). 7-day limit 96% left, resets \(clock("EEE HH:mm", 1794754800)).", tip)
    }

    private static func checkUsageStore() {
        let logPath = NSTemporaryDirectory() + "vj-selftest-usage-\(getpid()).log"
        let previous = getenv("VIBE_JUMP_LOG").map { String(cString: $0) }
        try? FileManager.default.removeItem(atPath: logPath)
        setenv("VIBE_JUMP_LOG", logPath, 1)
        defer {
            if let previous { setenv("VIBE_JUMP_LOG", previous, 1) } else { unsetenv("VIBE_JUMP_LOG") }
            try? FileManager.default.removeItem(atPath: logPath)
        }
        let store = SessionStore(engine: Engine(path: "/nonexistent/engine"))
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        func make(_ five: Double, at time: Date, seven: Double = 4) -> HostUsage {
            HostUsage(fiveHour: UsageWindow(usedPercent: five, resetsAt: t0.addingTimeInterval(9999)),
                      sevenDay: UsageWindow(usedPercent: seven, resetsAt: t0.addingTimeInterval(99999)), receivedAt: time)
        }
        store.applyUsage(make(8, at: t0), host: "h")
        store.applyUsage(make(9, at: t0.addingTimeInterval(10)), host: "h")
        store.applyUsage(make(1, at: t0.addingTimeInterval(5)), host: "h")
        check("a newer receivedAt wins and an older post is ignored", store.usage["h"]?.fiveHour?.usedPercent == 9)
        check("usage is kept per host", store.usage["other"] == nil)
        store.applyUsage(make(9.2, at: t0.addingTimeInterval(20)), host: "h")
        store.applyUsage(make(9, at: t0.addingTimeInterval(30)), host: "h")
        let lines = ((try? String(contentsOfFile: logPath, encoding: .utf8)) ?? "").split(separator: "\n").filter { $0.contains("usage h ") }
        check("the usage log line is written only when the rounded numbers change", lines.count == 2
              && lines[0].hasSuffix("usage h 5h=8 7d=4") && lines[1].hasSuffix("usage h 5h=9 7d=4"), "\(lines)")
    }

    private static func checkUsageServer() async {
        let dir = tempDir(), home = tempDir()
        let logPath = NSTemporaryDirectory() + "vj-selftest-usage-server-\(getpid()).log"
        let previous = getenv("VIBE_JUMP_LOG").map { String(cString: $0) }
        try? FileManager.default.removeItem(atPath: logPath)
        setenv("VIBE_JUMP_LOG", logPath, 1)
        defer {
            if let previous { setenv("VIBE_JUMP_LOG", previous, 1) } else { unsetenv("VIBE_JUMP_LOG") }
            for url in [dir, home, URL(fileURLWithPath: logPath)] { try? FileManager.default.removeItem(at: url) }
        }
        let store = SessionStore(engine: Engine(path: "/nonexistent/engine"))
        let log = HookEventLog()
        let tokens = TunnelTokens()
        guard let (server, config) = await startServer(dir: dir, log: log, handler: { request in
            await MainActor.run { log.record(request); store.apply(request) }
            return .empty
        }, statusline: { usage, host in
            await MainActor.run { store.applyUsage(usage, host: host) }
        }, tunnels: tokens) else { check("usage server starts", false); return }
        defer { server.stop() }
        try? HookInstaller.writeCurlConfig(config, in: home.appendingPathComponent("Library/Application Support/VibeJump"))

        func post(_ body: Data) async -> String? {
            let call = HookCall(command: #"/usr/bin/curl -s -K "$HOME/Library/Application Support/VibeJump/hook.curlrc" -H "X-VJ-Kind: statusline" --data-binary @- -o /dev/null -w "%{http_code}""#,
                                home: home, body: body)
            guard await waitFor(seconds: 5, { call.finished }) else { return nil }
            return String(decoding: call.output, as: UTF8.self)
        }
        let reply = await post(statusline(sampleLimits))
        let local = store.usage[SessionKey.local]
        check("a curl statusline post answers 200 and lands on the local host", reply == "200" && local?.fiveHour?.usedPercent == 8 && local?.sevenDay?.usedPercent == 4, "\(String(describing: reply))")
        check("a statusline post creates no session record and no event-log entry", store.live.records.isEmpty && log.entries.isEmpty, "\(log.entries.count) entries")

        _ = HookCall(command: HookInstaller.command, home: home, body: body("UserPromptSubmit", session: "after-usage"))
        let hooked = await waitFor { store.live.records[SessionKey(host: SessionKey.local, sessionId: "after-usage")] != nil && log.entries.count == 1 }
        check("a normal hook post right after still works", hooked)

        let before = store.usage
        let noLimits = await post(statusline(nil))
        check("a statusline post without rate_limits answers 200 and changes nothing", noLimits == "200" && store.usage == before, "\(String(describing: noLimits))")
        let anonymous = await send("POST", "/hook", port: config.port, token: nil, body: statusline(sampleLimits), headers: ["X-VJ-Kind": "statusline"])
        let wrong = await send("POST", "/hook", port: config.port, token: "wrong", body: statusline(sampleLimits), headers: ["X-VJ-Kind": "statusline"])
        check("a statusline post without a valid token gets 401", anonymous?.status == 401 && wrong?.status == 401 && store.usage == before)
        let tunnelToken = tokens.issue(for: "up@192.0.2.21")
        let viaTunnel = await send("POST", "/hook", port: config.port, token: tunnelToken, body: statusline(sampleLimits), headers: ["X-VJ-Kind": "statusline", "X-VJ-Host": "someone-else"])
        check("a tunnel statusline post lands on the tunnel's host", viaTunnel?.status == 200 && store.usage["up@192.0.2.21"]?.fiveHour?.usedPercent == 8 && store.usage["someone-else"] == nil)
        let oversized = await send("POST", "/hook", port: config.port, token: config.token, body: Data(count: HookGate.maxStatuslineBody + 1), headers: ["X-VJ-Kind": "statusline"])
        check("a statusline body over the cap gets 413", oversized?.status == 413, "\(String(describing: oversized?.status))")

        let appLog = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
        check("the app log has the usage line and nothing else from the body", appLog.contains("usage local 5h=8 7d=4") && !appLog.contains(usageSecret))
    }

    private static func checkUsageRender(_ engine: Engine) async {
        func usageFrame(_ store: SessionStore) async -> CGRect? {
            store.resetForOpen()
            let frames = FrameLog()
            let (window, _) = await hostPanel(store, frames: frames)
            defer { window.orderOut(nil) }
            _ = await waitFor(seconds: 1) { frames.frames["usage"] != nil }
            return frames.frames["usage"]
        }
        let withUsage = await loadedStore(engine)
        withUsage.applyUsage(usageFixture(), host: usageHost)
        check("only the host with usage carries it in its group", withUsage.groups.filter { $0.usage != nil }.map(\.key) == [usageHost])
        let shown = await usageFrame(withUsage)
        check("the usage meter renders in the VM host header", (shown?.height ?? 0) > 0, "\(String(describing: shown))")

        let without = await loadedStore(engine)
        check("a panel with no usage renders no meter", await usageFrame(without) == nil)

        let expired = await loadedStore(engine)
        let past = Date().addingTimeInterval(-60)
        expired.applyUsage(HostUsage(fiveHour: UsageWindow(usedPercent: 50, resetsAt: past), sevenDay: UsageWindow(usedPercent: 50, resetsAt: past), receivedAt: Date()), host: usageHost)
        check("a host whose windows have all reset renders no meter", await usageFrame(expired) == nil)
    }
}
