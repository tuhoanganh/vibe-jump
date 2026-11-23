import Foundation

@MainActor
private final class RouterCalls {
    var keyReads: [String] = []
    var requests: [URLRequest] = []
    var now = Date(timeIntervalSince1970: 1795400000)
    var respond: () throws -> (Int, Data) = { (200, Data()) }
}

extension SelfTest {
    private static let routerKey = "KEY-\(UUID().uuidString)"

    private static func quota(used: Double? = nil, left: Double? = nil, reset: String? = "\"2026-11-23T08:00:00.000Z\"", extra: String = "") -> String {
        var fields = ["\"total\":100", "\"unlimited\":false"]
        if let used { fields.append("\"used\":\(used)") }
        if let left { fields.append("\"remainingPercentage\":\(left)") }
        fields.append("\"resetAt\":\(reset ?? "null")")
        return "{\(fields.joined(separator: ","))\(extra)}"
    }

    private static func snapshot(_ provider: String, _ quotas: [String: String]) -> String {
        let body = quotas.sorted { $0.key < $1.key }.map { "\"\($0.key)\":\($0.value)" }.joined(separator: ",")
        return "{\"connectionId\":\"\(provider)-1\",\"provider\":\"\(provider)\",\"plan\":null,\"quotas\":{\(body)},\"quotaWindowThresholds\":null}"
    }

    private static func routerBody(provider: String = "null", providers: [String]) -> Data {
        Data("{\"allowed\":true,\"personal\":null,\"provider\":\(provider),\"providers\":[\(providers.joined(separator: ","))]}".utf8)
    }

    private static let claudeQuotas = ["session (5h)": quota(used: 40, left: 60), "weekly (7d)": quota(used: 7, left: 93), "weekly opus (7d)": quota(used: 55, left: 45)]

    private static func routerStatus(_ code: Int, _ body: Data = Data()) -> RouterUsageStatus {
        OmniRouteUsage.status(httpStatus: code, body: body, at: Date(timeIntervalSince1970: 1795400000))
    }

    private static func routerUsage(_ body: Data) -> HostUsage? {
        if case .ok(let usage) = routerStatus(200, body) { usage } else { nil }
    }

    static func checkRouterUsage() async {
        checkRouterParser()
        checkRouterBase()
        checkRouterMeter()
        checkRouterGroup()
        checkRouterKeychain()
        await checkRouterPoller()
    }

    private static func checkRouterParser() {
        let codex = snapshot("codex", ["session (5h)": quota(used: 90, left: 10)])
        let claude = snapshot("claude", claudeQuotas)
        let good = routerBody(provider: codex, providers: [codex, claude])
        let reset = Date(timeIntervalSince1970: 1795420800)

        check("200 with a claude snapshot is ok with both windows", routerStatus(200, good) == .ok(HostUsage(
            fiveHour: UsageWindow(usedPercent: 40, resetsAt: reset), sevenDay: UsageWindow(usedPercent: 7, resetsAt: reset),
            receivedAt: Date(timeIntervalSince1970: 1795400000))), "\(routerStatus(200, good))")
        check("401 is keyRejected whatever the body says", routerStatus(401, Data("{\"allowed\":false,\"error\":{\"message\":\"m\"}}".utf8)) == .keyRejected)
        check("403 is usageNotAllowed", routerStatus(403) == .usageNotAllowed)
        check("a redirect and other statuses are badResponse", routerStatus(307) == .badResponse(307) && routerStatus(404) == .badResponse(404) && routerStatus(500, good) == .badResponse(500))
        check("200 with garbage, a non-object or allowed false is badResponse(200)",
              routerStatus(200, Data([0xff, 0x7b])) == .badResponse(200) && routerStatus(200, Data("[1]".utf8)) == .badResponse(200)
              && routerStatus(200, Data("{\"allowed\":false,\"providers\":[]}".utf8)) == .badResponse(200)
              && routerStatus(200, Data("{\"providers\":[]}".utf8)) == .badResponse(200))
        check("a body over the 1 MB cap is badResponse even when it is valid JSON", routerStatus(200, good + Data(repeating: 0x20, count: OmniRouteUsage.maxBody)) == .badResponse(200))
        check("allowed with only another provider is noClaudeData", routerStatus(200, routerBody(provider: codex, providers: [codex])) == .noClaudeData)
        check("allowed with no snapshots at all is noClaudeData", routerStatus(200, routerBody(providers: [])) == .noClaudeData)

        let opusOnly = snapshot("claude", ["weekly opus (7d)": quota(used: 55, left: 45)])
        check("a model-scoped label alone gives noClaudeData", routerStatus(200, routerBody(providers: [opusOnly])) == .noClaudeData)
        let usage = routerUsage(good)
        check("the opus label does not feed either window", usage?.fiveHour?.percent == 40 && usage?.sevenDay?.percent == 7)
        check("the provider filter skips codex's session (5h)", routerUsage(routerBody(provider: codex, providers: [codex, claude]))?.fiveHour?.percent == 40)
        check("provider is used when it is claude and providers is empty", routerUsage(routerBody(provider: claude, providers: []))?.fiveHour?.percent == 40)
        check("a claude entry in providers wins over a non-claude provider", routerUsage(routerBody(provider: codex, providers: [claude]))?.sevenDay?.percent == 7)
        check("provider claude wins over a later claude entry", routerUsage(routerBody(provider: snapshot("claude", ["session (5h)": quota(used: 11, left: 89)]), providers: [claude]))?.fiveHour?.percent == 11)
        let fiveOnly = routerUsage(routerBody(providers: [snapshot("claude", ["session (5h)": quota(left: 30)])]))
        check("one window alone is ok and the other stays nil", fiveOnly?.fiveHour?.percent == 70 && fiveOnly?.sevenDay == nil)

        func five(_ q: String) -> UsageWindow? { routerUsage(routerBody(providers: [snapshot("claude", ["session (5h)": q])]))?.fiveHour }
        check("remainingPercentage wins over used", five(quota(used: 99, left: 60))?.usedPercent == 40)
        check("used is read when remainingPercentage is absent", five(quota(used: 12.5))?.usedPercent == 12.5)
        check("a negative remainingPercentage clamps to 100 used, above 100 to 0", five(quota(left: -20))?.usedPercent == 100 && five(quota(left: 150))?.usedPercent == 0)
        check("used above 100 or below 0 clamps", five(quota(used: 250))?.usedPercent == 100 && five(quota(used: -5))?.usedPercent == 0)
        check("a quota with neither number is dropped", five(quota()) == nil)
        check("a non-number remainingPercentage falls back to used", five(quota(used: 25, extra: ",\"remainingPercentage\":\"x\""))?.usedPercent == 25)
        check("resetAt with fractional seconds", five(quota(used: 1, reset: "\"2026-11-23T08:00:00.500Z\""))?.resetsAt == Date(timeIntervalSince1970: 1795420800.5))
        check("resetAt without fractional seconds", five(quota(used: 1, reset: "\"2026-11-23T08:00:00Z\""))?.resetsAt == reset)
        check("resetAt null keeps the window with no reset", five(quota(used: 1, reset: nil)).map { $0.resetsAt == nil } == true)
        check("resetAt missing or unparsable keeps the window with no reset",
              five("{\"used\":1}").map { $0.resetsAt == nil } == true && five(quota(used: 1, reset: "\"soon\"")).map { $0.resetsAt == nil } == true)
        check("the shape line has labels and counts and no value", OmniRouteUsage.shape(of: good) == "keys=session (5h),weekly (7d),weekly opus (7d) claude=1 providers=2", "\(String(describing: OmniRouteUsage.shape(of: good)))")

        check("each status has a distinct log label and a message", Set([RouterUsageStatus.notConfigured, .checking, .noClaudeData, .keyRejected, .usageNotAllowed, .unreachable, .badResponse(500), .badResponse(307), .ok(usage!)].map(\.logLabel)).count == 9
              && [RouterUsageStatus.notConfigured, .checking, .noClaudeData, .keyRejected, .usageNotAllowed, .unreachable, .badResponse(500)].allSatisfy { !$0.message.isEmpty })

        var gate = RouterLogGate()
        let rule = [gate.shouldLog("ok"), gate.shouldLog("ok"), gate.shouldLog("key-rejected"), gate.shouldLog("key-rejected"), gate.shouldLog("ok")]
        check("a label is logged only when it changes", rule == [true, false, true, false, true], "\(rule)")
    }

    private static func checkRouterBase() {
        check("base URL is trimmed and loses trailing slashes", OmniRouteUsage.normalizedBase("  http://localhost:20128///\n") == "http://localhost:20128")
        check("base URL keeps a path and https", OmniRouteUsage.normalizedBase("https://r.example.com/omni/") == "https://r.example.com/omni")
        check("base URL needs http or https and a host", ["", "   ", "localhost:20128", "ftp://x", "http://", "file:///etc", "/api"].allSatisfy { OmniRouteUsage.normalizedBase($0) == nil })
        check("the request URL is the usage path with format=json", OmniRouteUsage.requestURL(base: "http://127.0.0.1:20128/")?.absoluteString == "http://127.0.0.1:20128/api/usage/om-usage?format=json")
        check("an invalid base gives no request URL", OmniRouteUsage.requestURL(base: "nope") == nil)
    }

    private static func checkRouterMeter() {
        let now = Date(timeIntervalSince1970: 1795400000)
        let unstarted = HostUsage(fiveHour: UsageWindow(usedPercent: 40, resetsAt: nil), sevenDay: UsageWindow(usedPercent: 7, resetsAt: now.addingTimeInterval(-5)), receivedAt: now)
        check("a window with no reset is shown while an expired one is not", UsageMeter.text(unstarted, now: now) == "5h 60% left")
        let tip = UsageMeter.tooltip(unstarted, now: now)
        check("the tooltip omits resets for a window with no reset time", tip == "5-hour limit 60% left.", tip)
    }

    private static func checkRouterGroup() {
        let usage = [SessionKey.local: usageFixture()]
        let only = HostGroup.build(hosts: [], cards: [], includeEmpty: true, usage: usage)
        check("This Mac shows with usage only and no cards", only.map(\.key) == [SessionKey.local] && only.first?.label == "This Mac" && only.first?.cards.isEmpty == true && only.first?.usage != nil, "\(only.map(\.key))")
        check("This Mac with usage only is hidden while filtering", HostGroup.build(hosts: [], cards: [], includeEmpty: false, usage: usage).isEmpty)
        check("no usage and no cards means no This Mac group", HostGroup.build(hosts: [], cards: [], includeEmpty: true).isEmpty)
        let vm = try! JSONDecoder().decode(HostInfo.self, from: Data("{\"key\":\"vm\",\"label\":\"vm\"}".utf8))
        let withVM = HostGroup.build(hosts: [vm], cards: [], includeEmpty: true, usage: usage)
        check("the This Mac group follows the VM hosts", withVM.map(\.key) == ["vm", SessionKey.local])
    }

    private static func checkRouterKeychain() {
        let service = "VibeJump selftest \(UUID().uuidString)", account = "http://localhost:1"
        defer { RouterKeychain.delete(account, service: service) }
        check("keychain starts empty", RouterKeychain.read(account, service: service) == nil)
        check("keychain save then read", RouterKeychain.save("first", account: account, service: service) && RouterKeychain.read(account, service: service) == "first")
        check("keychain save overwrites", RouterKeychain.save("second", account: account, service: service) && RouterKeychain.read(account, service: service) == "second")
        check("keychain items are per account", RouterKeychain.read("http://localhost:2", service: service) == nil)
        check("keychain delete removes the item and tolerates a missing one", RouterKeychain.delete(account, service: service) && RouterKeychain.read(account, service: service) == nil && RouterKeychain.delete(account, service: service))
    }

    private static func checkRouterPoller() async {
        let suite = "local.vibejump.selftest-router-\(getpid())"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        let logPath = NSTemporaryDirectory() + "vj-selftest-router-\(getpid()).log"
        let previous = getenv("VIBE_JUMP_LOG").map { String(cString: $0) }
        try? FileManager.default.removeItem(atPath: logPath)
        setenv("VIBE_JUMP_LOG", logPath, 1)
        defer {
            defaults.removePersistentDomain(forName: suite)
            if let previous { setenv("VIBE_JUMP_LOG", previous, 1) } else { unsetenv("VIBE_JUMP_LOG") }
            try? FileManager.default.removeItem(atPath: logPath)
        }

        let calls = RouterCalls()
        var applied: [HostUsage] = []
        let claude = snapshot("claude", claudeQuotas)
        let good = routerBody(provider: snapshot("codex", ["session (5h)": quota(used: 90, left: 10)]), providers: [claude])
        calls.respond = { (200, good) }
        var storedKey: String? = routerKey
        let poller = RouterUsagePoller(defaults: defaults, readKey: { calls.keyReads.append($0); return storedKey },
                                       fetch: { request in calls.requests.append(request); return try calls.respond() },
                                       now: { calls.now }, onUsage: { applied.append($0) })
        func settle() async { await poller.inFlight?.value }

        poller.start()
        poller.panelOpened()
        poller.refresh()
        poller.configurationChanged()
        await settle()
        poller.stop()
        check("with the flag off there is no keychain read and no request", calls.keyReads.isEmpty && calls.requests.isEmpty && poller.status == .notConfigured && applied.isEmpty)

        defaults.set(true, forKey: RouterUsagePoller.savedKey)
        poller.start()
        await settle()
        poller.stop()
        check("with the flag on it reads the key once and fetches once", calls.keyReads == ["http://localhost:20128"] && calls.requests.count == 1, "\(calls.keyReads) \(calls.requests.count)")
        let request = calls.requests.first
        check("the request goes to the usage path with the bearer key and no cache", request?.url?.absoluteString == "http://localhost:20128/api/usage/om-usage?format=json"
              && request?.value(forHTTPHeaderField: "Authorization") == "Bearer \(routerKey)" && request?.timeoutInterval == 5 && request?.httpMethod == "GET")
        check("an ok reply publishes ok and feeds onUsage", { if case .ok(let usage) = poller.status { usage.fiveHour?.percent == 40 && applied.count == 1 } else { false } }(), "\(poller.status)")

        calls.now.addTimeInterval(59)
        poller.panelOpened()
        await settle()
        check("a panel open under 60 s after the last attempt does not fetch", calls.requests.count == 1)
        calls.now.addTimeInterval(1)
        poller.panelOpened()
        await settle()
        check("a panel open 60 s after the last attempt fetches, with the key cached", calls.requests.count == 2 && calls.keyReads.count == 1)
        poller.refresh()
        poller.refresh()
        await settle()
        check("two refreshes at once make one request", calls.requests.count == 3)

        poller.configurationChanged()
        await settle()
        check("a URL change reads the key again and fetches at once", calls.keyReads.count == 2 && calls.requests.count == 4)

        calls.respond = { (401, Data()) }
        poller.refresh()
        await settle()
        poller.refresh()
        await settle()
        check("a 401 reply shows keyRejected", poller.status == .keyRejected)
        calls.respond = { throw URLError(.timedOut) }
        poller.refresh()
        await settle()
        check("a transport error shows unreachable", poller.status == .unreachable)
        calls.respond = { (200, good) }
        poller.refresh()
        await settle()

        storedKey = nil
        poller.configurationChanged()
        await settle()
        check("a missing keychain item gives notConfigured and no request", poller.status == .notConfigured && calls.requests.count == 8, "\(poller.status) \(calls.requests.count)")

        defaults.set(false, forKey: RouterUsagePoller.savedKey)
        let before = (calls.keyReads.count, calls.requests.count)
        poller.panelOpened()
        poller.configurationChanged()
        await settle()
        check("turning the flag off stops all calls again", (calls.keyReads.count, calls.requests.count) == before && poller.status == .notConfigured)

        let lines = ((try? String(contentsOfFile: logPath, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        func count(_ suffix: String) -> Int { lines.filter { $0.hasSuffix(suffix) }.count }
        check("each status label is logged once per change", count("router usage ok") == 2 && count("router usage key-rejected") == 1 && count("router usage unreachable") == 1 && count("router usage not-configured") == 2,
              "\(lines)")
        check("the shape line is logged once per launch", count("router usage keys=session (5h),weekly (7d),weekly opus (7d) claude=1 providers=1") == 1, "\(lines)")
        let text = lines.joined(separator: "\n")
        check("the log holds no key, header or body text", !text.contains(routerKey) && !text.contains("Bearer") && !text.contains("resetAt") && !text.contains("codex"))
    }
}
