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
    nonisolated private static let routerNow = Date(timeIntervalSince1970: 1795400000)

    private static func num(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(value)
    }

    private static func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return "\"\(formatter.string(from: date))\""
    }

    private static func quota(used: Double? = nil, total: Double = 100, left: Double? = nil,
                              reset: String? = nil, unlimited: Bool = false) -> String {
        var fields = ["\"total\":\(num(total))", "\"unlimited\":\(unlimited)"]
        if let used { fields.append("\"used\":\(num(used))") }
        if let left { fields.append("\"remainingPercentage\":\(num(left))") }
        fields.append("\"resetAt\":\(reset ?? "null")")
        return "{\(fields.joined(separator: ","))}"
    }

    private static func snapshot(_ id: String, _ kind: String, plan: String = "null",
                                 _ quotas: [String: String]) -> String {
        let body = quotas.sorted { $0.key < $1.key }.map { "\"\($0.key)\":\($0.value)" }.joined(separator: ",")
        return "{\"connectionId\":\"\(id)\",\"provider\":\"\(kind)\",\"plan\":\(plan),\"quotas\":{\(body)},\"quotaWindowThresholds\":null}"
    }

    private static func routerBody(provider: String = "null", providers: [String]) -> Data {
        Data("{\"allowed\":true,\"personal\":null,\"provider\":\(provider),\"providers\":[\(providers.joined(separator: ","))]}".utf8)
    }

    private static func routerStatus(_ code: Int, _ body: Data = Data(), at now: Date = routerNow) -> RouterUsageStatus {
        OmniRouteUsage.status(httpStatus: code, body: body, at: now)
    }

    private static func accounts(_ body: Data, at now: Date = routerNow) -> RouterAccounts? {
        if case .ok(let accounts) = routerStatus(200, body, at: now) { accounts } else { nil }
    }

    private static func account(_ body: Data, _ label: String, at now: Date = routerNow) -> RouterAccount? {
        accounts(body, at: now)?.accounts.first { $0.label == label }
    }

    private static func window(_ body: Data, _ accountLabel: String, _ label: String, at now: Date = routerNow) -> AccountWindow? {
        account(body, accountLabel, at: now).flatMap { ($0.headline + $0.extras).first { $0.label == label } }
    }

    /// "HH:mm" for a reset later today, "EEE HH:mm" for a later day, as the tooltip shows it.
    private static func clock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = Calendar.current.isDate(date, inSameDayAs: routerNow) ? "HH:mm" : "EEE HH:mm"
        return formatter.string(from: date)
    }

    /// Five accounts, one per shape the router reports: two Claude Max, an Anthropic API key with
    /// count quotas, a Codex plan without remainingPercentage, and an OpenRouter connection.
    private static func multiBody(now: Date = routerNow) -> Data {
        let soon = iso(now.addingTimeInterval(2 * 3600)), week = iso(now.addingTimeInterval(3 * 86400))
        let claudeOne = [
            "session (5h)": quota(used: 40, left: 60, reset: soon),
            "weekly (7d)": quota(used: 7, left: 93, reset: week),
            "weekly opus (7d)": quota(used: 55, left: 45, reset: week),
        ]
        let claudeTwo = [
            "session (5h)": quota(used: 96, left: 4, reset: soon),
            "weekly (7d)": quota(used: 50, left: 50, reset: week),
        ]
        let anthropic = [
            "requests": quota(used: 30),
            "input_tokens": quota(used: 40000, total: 100000),
            "output_tokens": quota(used: 0, left: 100, unlimited: true),
            "tokens": quota(used: 0, total: 0),
        ]
        let codex = [
            "session": quota(used: 90),
            "weekly": quota(used: 10, reset: week),
            "code_review_weekly": quota(used: 1, total: 4),
            "reserve_credits": quota(used: 1, total: 2),
        ]
        let openrouter = ["free_daily": quota(used: 5, total: 50), "credits": quota(used: 1, total: 10)]
        return routerBody(providers: [
            snapshot("c1", "claude", plan: "\"max_20x\"", claudeOne),
            snapshot("c2", "claude", plan: "\"default_claude_max_20x\"", claudeTwo),
            snapshot("c3", "anthropic", plan: "\"API key\"", anthropic),
            snapshot("c4", "codex", plan: "\"plus\"", codex),
            snapshot("c5", "openrouter", plan: "\"OpenRouter (Free Tier)\"", openrouter),
        ])
    }

    private static func multiAccounts(now: Date = routerNow) -> RouterAccounts? {
        accounts(multiBody(now: now), at: now)
    }

    static func checkRouterUsage(_ engine: Engine) async {
        checkRouterParser()
        checkRouterBase()
        checkRouterMeter()
        checkRouterGroup()
        checkRouterKeychain()
        await checkRouterPoller()
        await checkRouterRender(engine)
    }

    private static func checkRouterParser() {
        let multi = multiBody()
        let parsed = multiAccounts()
        check("every provider becomes an account", parsed?.count == 5, "\(parsed?.count ?? -1)")
        check("accounts keep OmniRoute's order and number duplicate labels",
              parsed?.accounts.map(\.label) == ["Claude Max 20x", "Claude Max 20x (2)", "Anthropic API", "Codex Plus", "OpenRouter (Free Tier)"],
              "\(parsed?.accounts.map(\.label) ?? [])")
        func label(_ kind: String, _ plan: String) -> String? {
            accounts(routerBody(providers: [snapshot("p", kind, plan: plan, ["session": quota(used: 1)])]))?.accounts.first?.label
        }
        check("plan strings read as words, and an unknown or missing plan shows the kind alone",
              label("claude", "\"pro\"") == "Claude Pro" && label("codex", "\"unknown\"") == "Codex"
              && label("anthropic", "null") == "Anthropic" && label("openrouter", "\"OpenRouter\"") == "OpenRouter",
              "\([label("claude", "\"pro\""), label("codex", "\"unknown\""), label("anthropic", "null"), label("openrouter", "\"OpenRouter\"")])")
        check("Claude headlines are the 5h and 7d windows, with the model window as an extra",
              account(multi, "Claude Max 20x")?.headline.map(\.label) == ["session (5h)", "weekly (7d)"]
              && account(multi, "Claude Max 20x")?.extras.map(\.label) == ["weekly opus (7d)"])
        check("Codex headlines are session and weekly, and reserve quotas are dropped",
              account(multi, "Codex Plus")?.headline.map(\.label) == ["session", "weekly"]
              && account(multi, "Codex Plus")?.extras.map(\.label) == ["code_review_weekly"],
              "\(account(multi, "Codex Plus").map { $0.headline.map(\.label) + $0.extras.map(\.label) } ?? [])")
        check("another kind headlines its most-used window", account(multi, "OpenRouter (Free Tier)")?.headline.map(\.label) == ["credits"]
              && account(multi, "Anthropic API")?.headline.map(\.label) == ["input_tokens"])
        check("remainingPercentage wins over used and total", window(multi, "Claude Max 20x", "session (5h)")?.usedPercent == 40)
        check("a count quota reads used over total", window(multi, "Anthropic API", "input_tokens")?.usedPercent == 40
              && window(multi, "Codex Plus", "session")?.usedPercent == 90)
        check("an unlimited quota is skipped", window(multi, "Anthropic API", "output_tokens") == nil)
        check("a count quota with total 0 is dropped", window(multi, "Anthropic API", "tokens") == nil)

        let codexOnly = snapshot("c9", "codex", ["session": quota(used: 90)])
        check("a non-Claude provider alone is an account, not a refusal", routerStatus(200, routerBody(providers: [codexOnly])).logLabel == "ok")
        check("no snapshots at all is noAccounts", routerStatus(200, routerBody(providers: [])) == .noAccounts
              && routerStatus(200, routerBody(providers: [snapshot("c", "openrouter", ["credits": quota(unlimited: true)])])) == .noAccounts)
        check("401 is keyRejected whatever the body says", routerStatus(401, Data("{\"allowed\":false,\"error\":{\"message\":\"m\"}}".utf8)) == .keyRejected)
        check("403 is usageNotAllowed", routerStatus(403) == .usageNotAllowed)
        check("a redirect and other statuses are badResponse", routerStatus(307) == .badResponse(307) && routerStatus(404) == .badResponse(404) && routerStatus(500, multi) == .badResponse(500))
        check("200 with garbage, a non-object or allowed false is badResponse(200)",
              routerStatus(200, Data([0xff, 0x7b])) == .badResponse(200) && routerStatus(200, Data("[1]".utf8)) == .badResponse(200)
              && routerStatus(200, Data("{\"allowed\":false,\"providers\":[]}".utf8)) == .badResponse(200)
              && routerStatus(200, Data("{\"providers\":[]}".utf8)) == .badResponse(200))
        check("a body over the 1 MB cap is badResponse even when it is valid JSON", routerStatus(200, multi + Data(repeating: 0x20, count: OmniRouteUsage.maxBody)) == .badResponse(200))

        let claude = snapshot("c1", "claude", plan: "\"Max\"", [
            "session (5h)": quota(used: 40, left: 60), "weekly (7d)": quota(used: 7, left: 93),
        ])
        check("an empty providers list falls back to the singular provider", accounts(routerBody(provider: claude, providers: []))?.accounts.map(\.label) == ["Claude Max"])
        check("providers win over a different singular provider",
              accounts(routerBody(provider: snapshot("c0", "codex", ["session": quota(used: 90)]), providers: [claude]))?.accounts.map(\.label) == ["Claude Max"])
        check("a claude entry in providers is no longer filtered by provider",
              accounts(routerBody(provider: snapshot("c0", "codex", ["session": quota(used: 90)]), providers: [claude, snapshot("c9", "codex", ["session": quota(used: 90)])]))?.count == 2)

        check("a quota with neither number is dropped",
              window(routerBody(providers: [snapshot("c", "claude", ["session (5h)": quota()])]), "Claude", "session (5h)") == nil)
        check("a non-number remainingPercentage falls back to used over total",
              window(routerBody(providers: [snapshot("c", "claude", ["session (5h)": quota(used: 25, left: nil, reset: nil).replacingOccurrences(of: "}", with: ",\"remainingPercentage\":\"x\"}")])]), "Claude", "session (5h)")?.usedPercent == 25)
        check("percentages clamp to 0...100",
              window(routerBody(providers: [snapshot("c", "claude", ["session (5h)": quota(left: -20, reset: nil)])]), "Claude", "session (5h)")?.usedPercent == 100
              && window(routerBody(providers: [snapshot("c", "claude", ["session (5h)": quota(used: -5, reset: nil)])]), "Claude", "session (5h)")?.usedPercent == 0)
        check("resetAt with fractional seconds, without them, or null",
              window(routerBody(providers: [snapshot("c", "claude", [
                  "session (5h)": quota(used: 1, reset: "\"2026-11-23T08:00:00.500Z\""),
                  "weekly (7d)": quota(used: 1, reset: "\"2026-11-23T08:00:00Z\""),
              ])]), "Claude", "session (5h)")?.resetsAt == Date(timeIntervalSince1970: 1795420800.5)
              && window(routerBody(providers: [snapshot("c", "claude", ["session (5h)": quota(used: 1, reset: "\"2026-11-23T08:00:00Z\"")])]), "Claude", "session (5h)")?.resetsAt == Date(timeIntervalSince1970: 1795420800)
              && window(routerBody(providers: [snapshot("c", "claude", ["session (5h)": quota(used: 1)])]), "Claude", "session (5h)")?.resetsAt == nil)

        let opusOnly = routerBody(providers: [snapshot("c", "claude", ["weekly opus (7d)": quota(used: 55, left: 45)])])
        check("a Claude account with only a model window headlines that window", account(opusOnly, "Claude")?.headline.map(\.label) == ["weekly opus (7d)"])

        check("the tightest account is the one closest to a limit", parsed?.tightest(now: routerNow)?.label == "Claude Max 20x (2)")
        let tie = routerBody(providers: [
            snapshot("t1", "claude", ["session (5h)": quota(used: 50, reset: nil)]),
            snapshot("t2", "claude", ["session (5h)": quota(used: 50, reset: nil)]),
        ])
        check("a tie keeps OmniRoute's order", accounts(tie)?.tightest(now: routerNow)?.label == "Claude")
        let expired = routerBody(providers: [
            snapshot("e1", "claude", ["session (5h)": quota(used: 99, reset: iso(routerNow.addingTimeInterval(-60)))]),
            snapshot("e2", "claude", ["session (5h)": quota(used: 50, reset: iso(routerNow.addingTimeInterval(3600)))]),
        ])
        check("an expired window does not make an account tightest", accounts(expired)?.tightest(now: routerNow)?.id == "e2")

        check("the shape line names kinds, labels and counts and nothing else",
              OmniRouteUsage.shape(of: multi) == "kinds=anthropic:1,claude:2,codex:1,openrouter:1 labels=code_review_weekly,credits,free_daily,input_tokens,requests,session,session (5h),weekly,weekly (7d),weekly opus (7d) providers=5",
              "\(String(describing: OmniRouteUsage.shape(of: multi)))")
        check("the shape line holds no value or connection id",
              OmniRouteUsage.shape(of: multi).map { !$0.contains("c1") && !$0.contains("40000") && !$0.contains("Max") } == true)

        check("each status has a distinct log label and a message",
              Set([RouterUsageStatus.notConfigured, .checking, .noAccounts, .keyRejected, .usageNotAllowed, .unreachable, .badResponse(500), .badResponse(307), .ok(parsed!)].map(\.logLabel)).count == 9
              && [RouterUsageStatus.notConfigured, .checking, .noAccounts, .keyRejected, .usageNotAllowed, .unreachable, .badResponse(500)].allSatisfy { !$0.message.isEmpty })
        let soon = clock(routerNow.addingTimeInterval(2 * 3600))
        let message = RouterUsageStatus.ok(parsed!).message(now: routerNow)
        check("the connected message names the account count and the account closest to a limit",
              message == "Connected, 5 accounts. Closest to a limit is Claude Max 20x (2): 5h 4% left · 7d 50% left, resets \(soon).", message)
        let one = accounts(routerBody(providers: [snapshot("c1", "claude", plan: "\"max_5x\"", [
            "session (5h)": quota(used: 40, left: 60, reset: iso(routerNow.addingTimeInterval(2 * 3600))),
        ])]))!
        let oneMessage = RouterUsageStatus.ok(one).message(now: routerNow)
        check("a single account's message names it without ranking it",
              oneMessage == "Connected, 1 account. Claude Max 5x: 5h 60% left, resets \(soon).", oneMessage)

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
        let multi = multiAccounts()!
        let text = AccountMeter.text(multi, now: routerNow)
        check("the meter shows the tightest account's headline and its place among the accounts",
              text == "5h 4% left · 7d 50% left (1 of 5)", "\(String(describing: text))")
        check("the meter level comes from the tightest account", AccountMeter.level(multi, now: routerNow) == .critical)

        let single = routerBody(providers: [snapshot("c1", "claude", plan: "\"Max\"", [
            "session (5h)": quota(used: 40, left: 60, reset: iso(routerNow.addingTimeInterval(2 * 3600))),
            "weekly (7d)": quota(used: 7, left: 93, reset: iso(routerNow.addingTimeInterval(3 * 86400))),
        ])])
        let shared = HostUsage(fiveHour: UsageWindow(usedPercent: 40, resetsAt: routerNow.addingTimeInterval(2 * 3600)),
                               sevenDay: UsageWindow(usedPercent: 7, resetsAt: routerNow.addingTimeInterval(3 * 86400)), receivedAt: routerNow)
        check("a single account reads exactly as the shared meter did",
              AccountMeter.text(accounts(single)!, now: routerNow) == UsageMeter.text(shared, now: routerNow),
              "\(String(describing: AccountMeter.text(accounts(single)!, now: routerNow)))")

        let three = routerBody(providers: [
            snapshot("a", "claude", ["session (5h)": quota(used: 10, reset: nil)]),
            snapshot("b", "claude", ["session (5h)": quota(used: 90, reset: nil)]),
            snapshot("c", "claude", ["session (5h)": quota(used: 20, reset: nil)]),
        ])
        check("three accounts read as 1 of 3", AccountMeter.text(accounts(three)!, now: routerNow)?.hasSuffix("(1 of 3)") == true)

        let past = routerNow.addingTimeInterval(-60)
        let allExpired = routerBody(providers: [snapshot("a", "claude", ["session (5h)": quota(used: 99, reset: iso(past))])])
        check("when every window has reset there is no meter text or level",
              AccountMeter.text(accounts(allExpired)!, now: routerNow) == nil && AccountMeter.level(accounts(allExpired)!, now: routerNow) == nil)

        let soon = clock(routerNow.addingTimeInterval(2 * 3600))
        let week = clock(routerNow.addingTimeInterval(3 * 86400))
        let tip = AccountMeter.tooltip(multi, now: routerNow)
        let expected = [
            "Claude Max 20x: 5h 60% left · 7d 93% left, resets \(soon)",
            "  also weekly opus (7d) 45% left",
            "Claude Max 20x (2): 5h 4% left · 7d 50% left, resets \(soon)",
            "Anthropic API: input_tokens 60% left",
            "  also requests 70% left",
            "Codex Plus: session 10% left · weekly 90% left, resets \(week)",
            "  also code_review_weekly 75% left",
            "OpenRouter (Free Tier): credits 90% left",
            "  also free_daily 90% left",
        ].joined(separator: "\n")
        check("the tooltip lists every account, its headline, the nearest reset and the extras", tip == expected, tip)
    }

    private static func checkRouterGroup() {
        let parsed = multiAccounts()
        let only = HostGroup.build(hosts: [], cards: [], includeEmpty: true, accounts: parsed)
        check("This Mac shows with accounts only and no cards", only.map(\.key) == [SessionKey.local] && only.first?.accounts?.count == 5 && only.first?.usage == nil)
        check("This Mac with accounts only is hidden while filtering", HostGroup.build(hosts: [], cards: [], includeEmpty: false, accounts: parsed).isEmpty)
        check("no accounts and no cards means no This Mac group", HostGroup.build(hosts: [], cards: [], includeEmpty: true).isEmpty)
        let vm = try! JSONDecoder().decode(HostInfo.self, from: Data("{\"key\":\"vm\",\"label\":\"vm\"}".utf8))
        let withVM = HostGroup.build(hosts: [vm], cards: [], includeEmpty: true, usage: ["vm": usageFixture()], accounts: parsed)
        check("the This Mac group follows the VM hosts", withVM.map(\.key) == ["vm", SessionKey.local])
        check("a VM host keeps its own meter and carries no accounts", withVM.first?.accounts == nil && withVM.first?.usage != nil)
        let both = HostGroup.build(hosts: [], cards: [], includeEmpty: true, usage: [SessionKey.local: usageFixture()], accounts: parsed)
        check("This Mac keeps its statusline usage alongside the accounts", both.first?.usage != nil && both.first?.accounts?.count == 5)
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
        var applied: [RouterAccounts?] = []
        let good = multiBody()
        calls.respond = { (200, good) }
        var storedKey: String? = routerKey
        let poller = RouterUsagePoller(defaults: defaults, readKey: { calls.keyReads.append($0); return storedKey },
                                       fetch: { request in calls.requests.append(request); return try calls.respond() },
                                       now: { calls.now }, onAccounts: { applied.append($0) })
        func settle() async { await poller.inFlight?.value }

        poller.start()
        poller.panelOpened()
        poller.refresh()
        poller.configurationChanged()
        await settle()
        poller.stop()
        check("with the flag off there is no keychain read and no request", calls.keyReads.isEmpty && calls.requests.isEmpty && poller.status == .notConfigured && applied.allSatisfy { $0 == nil })

        defaults.set(true, forKey: RouterUsagePoller.savedKey)
        poller.start()
        await settle()
        poller.stop()
        check("with the flag on it reads the key once and fetches once", calls.keyReads == ["http://localhost:20128"] && calls.requests.count == 1, "\(calls.keyReads) \(calls.requests.count)")
        let request = calls.requests.first
        check("the request goes to the usage path with the bearer key and no cache", request?.url?.absoluteString == "http://localhost:20128/api/usage/om-usage?format=json"
              && request?.value(forHTTPHeaderField: "Authorization") == "Bearer \(routerKey)" && request?.timeoutInterval == 5 && request?.httpMethod == "GET")
        check("an ok reply publishes every account and feeds them on", { if case .ok(let accounts) = poller.status { accounts.count == 5 && applied.last??.count == 5 } else { false } }(), "\(poller.status)")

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
        check("a 401 reply shows keyRejected and keeps the last accounts", poller.status == .keyRejected && applied.last??.count == 5)
        calls.respond = { throw URLError(.timedOut) }
        poller.refresh()
        await settle()
        check("a transport error shows unreachable", poller.status == .unreachable)
        calls.respond = { (200, routerBody(providers: [])) }
        poller.refresh()
        await settle()
        check("an empty reply shows noAccounts", poller.status == .noAccounts)
        calls.respond = { (200, good) }
        poller.refresh()
        await settle()

        storedKey = nil
        poller.configurationChanged()
        await settle()
        check("a missing keychain item gives notConfigured and no request", poller.status == .notConfigured && calls.requests.count == 9, "\(poller.status) \(calls.requests.count)")
        check("a removed key clears the accounts", applied.last == .some(nil))

        defaults.set(false, forKey: RouterUsagePoller.savedKey)
        let before = (calls.keyReads.count, calls.requests.count)
        poller.panelOpened()
        poller.configurationChanged()
        await settle()
        check("turning the flag off stops all calls again", (calls.keyReads.count, calls.requests.count) == before && poller.status == .notConfigured)

        let lines = ((try? String(contentsOfFile: logPath, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        func count(_ suffix: String) -> Int { lines.filter { $0.hasSuffix(suffix) }.count }
        check("each status label is logged once per change",
              count("router usage ok") == 2 && count("router usage key-rejected") == 1 && count("router usage unreachable") == 1
              && count("router usage no-accounts") == 1 && count("router usage not-configured") == 2, "\(lines)")
        check("the shape line is logged once per launch",
              count("router usage kinds=anthropic:1,claude:2,codex:1,openrouter:1 labels=code_review_weekly,credits,free_daily,input_tokens,requests,session,session (5h),weekly,weekly (7d),weekly opus (7d) providers=5") == 1, "\(lines)")
        let text = lines.joined(separator: "\n")
        check("the log holds no key, header, connection id or quota value",
              !text.contains(routerKey) && !text.contains("Bearer") && !text.contains("resetAt") && !text.contains("connectionId")
              && !text.contains("c1") && !text.contains("40000"))
    }

    private static func checkRouterRender(_ engine: Engine) async {
        let store = await loadedStore(engine)
        store.applyRouterAccounts(multiAccounts(now: Date())!)
        store.resetForOpen()
        let frames = FrameLog()
        let (window, _) = await hostPanel(store, frames: frames)
        defer { window.orderOut(nil) }
        _ = await waitFor(seconds: 1) { frames.frames["usage"] != nil }
        check("the account meter renders in the This Mac header", (frames.frames["usage"]?.height ?? 0) > 0, "\(String(describing: frames.frames["usage"]))")
    }

    static func renderUsageAccounts(prefix: String) async {
        let now = Date()
        guard case .ok(let accounts) = routerStatus(200, multiBody(now: now), at: now) else { return }
        let store = SessionStore(engine: .resolve())
        store.applyRouterAccounts(accounts)
        store.refresh()
        while let task = store.refreshTask { await task.value }
        store.resetForOpen()
        for dark in [false, true] {
            guard let (data, size) = await PanelRender.png(of: store, dark: dark) else { continue }
            let name = dark ? "usage-accounts-dark" : "usage-accounts"
            try? data.write(to: URL(fileURLWithPath: "\(prefix)-\(name).png"))
            print("wrote \(prefix)-\(name).png \(Int(size.width))x\(Int(size.height))")
        }
        print("This Mac account tooltip:\n\(AccountMeter.tooltip(accounts, now: now))")
    }
}
