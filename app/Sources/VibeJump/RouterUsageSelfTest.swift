import Foundation

@MainActor
private final class RouterCalls {
    var keyReads: [String] = []
    var requests: [URLRequest] = []
    var now = Date(timeIntervalSince1970: 1795400000)
    var respond: () throws -> (Int, Data) = { (200, Data()) }
}

/// OmniRoute replies built as the draft's example data: This key, two Claude Max, a Claude Pro, Codex, an Anthropic API key and OpenRouter.
enum RouterFixture {
    static let work = "4b1e9a77-c1a0", personal = "d2f0c311-77be", pro = "a93c0d55-9d21"
    static let codex = "51aa2b0c-e403", anthropic = "0f6d9e21-a1f0", openrouter = "7c3b8a19-0r55", team = "e8d4f2a6-t3am"

    static let labels = AccountLabels([work: "Work Max", personal: "Personal Max", openrouter: "OpenRouter (Free Tier)", team: "Claude Team"])

    static func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    static func quota(used: Double = 0, total: Double = 100, left: Double? = nil, reset: Date? = nil,
                      _ extra: [String: Any] = [:]) -> [String: Any] {
        var q: [String: Any] = ["used": used, "total": total, "unlimited": false, "resetAt": reset.map(iso) ?? NSNull()]
        if let left { q["remainingPercentage"] = left }
        return q.merging(extra) { $1 }
    }

    static func snapshot(_ id: String, _ kind: String, plan: String?, _ quotas: [String: [String: Any]],
                         thresholds: [String: Double]? = nil) -> [String: Any] {
        ["connectionId": id, "provider": kind, "plan": plan ?? NSNull(), "quotas": quotas,
         "quotaWindowThresholds": thresholds ?? NSNull()]
    }

    static func body(personal: [String: Any]? = nil, providers: [[String: Any]], provider: [String: Any]? = nil) -> Data {
        let top: [String: Any] = ["allowed": true, "personal": personal ?? NSNull(), "provider": provider ?? NSNull(), "providers": providers]
        return try! JSONSerialization.data(withJSONObject: top)
    }

    static func budget(now: Date, _ extra: [String: Any] = [:]) -> [String: Any] {
        ["enabled": true, "dailyLimitUsd": 10, "weeklyLimitUsd": 50, "dailySpentUsd": 3.2, "weeklySpentUsd": 41,
         "dailyResetAtIso": iso(now.addingTimeInterval(4 * 3600)), "weeklyResetAtIso": iso(now.addingTimeInterval(74 * 3600)),
         "dailyExceeded": false, "weeklyExceeded": false].merging(extra) { $1 }
    }

    static func providers(now: Date, include: Set<String>? = nil) -> [[String: Any]] {
        let session = now.addingTimeInterval(2 * 3600 + 13 * 60), week = now.addingTimeInterval(76 * 3600)
        let all: [[String: Any]] = [
            snapshot(work, "claude", plan: "max_20x", [
                "session (5h)": quota(used: 40, left: 60, reset: session), "weekly (7d)": quota(used: 7, left: 93, reset: week)]),
            snapshot(personal, "claude", plan: "default_claude_max_20x", [
                "session (5h)": quota(used: 96, left: 4, reset: session, ["claudeQuota": ["kind": "session", "active": true, "severity": "critical"]]),
                "weekly (7d)": quota(used: 50, left: 50, reset: week)], thresholds: ["session (5h)": 10]),
            snapshot(pro, "claude", plan: "pro", [
                "session (5h)": quota(reset: session, ["fractionReported": false]),
                "weekly (7d)": quota(used: 30, left: 70, reset: now.addingTimeInterval(5 * 86400))]),
            snapshot(codex, "codex", plan: "plus", [
                "session": quota(used: 90, reset: now.addingTimeInterval(41 * 60)), "weekly": quota(used: 10, reset: week),
                "code_review_weekly": quota(used: 1, total: 4), "reserve_credits": quota(used: 1, total: 2)]),
            snapshot(anthropic, "anthropic", plan: "API key", [
                "requests": quota(used: 30), "input_tokens": quota(used: 40000, total: 100000),
                "output_tokens": quota(["unlimited": true]), "tokens": quota(total: 0)]),
            snapshot(openrouter, "openrouter", plan: "OpenRouter (Free Tier)", [
                "credits": quota(total: 0, ["remaining": 8.4, "currency": "USD", "unlimited": true, "displayName": "Credits"]),
                "free_daily": quota(used: 5, total: 50, reset: now.addingTimeInterval(9 * 3600))]),
        ]
        return all.filter { include?.contains($0["connectionId"] as! String) ?? true }
    }

    static func multi(now: Date) -> Data { body(personal: budget(now: now), providers: providers(now: now)) }

    /// The team account was listed three hours ago and is missing now.
    static func roster(now: Date) -> AccountRoster {
        AccountRoster(seen: [SeenAccount(id: team, kind: "claude", plan: "team", lastSeen: now.addingTimeInterval(-3 * 3600))])
    }

    static func report(_ body: Data, at now: Date) -> RouterReport? {
        if case .ok(let report) = OmniRouteUsage.status(httpStatus: 200, body: body, at: now) { report } else { nil }
    }

    /// The draft's board: the multi reply with the team account missing, and the local labels.
    static func board(now: Date, labels: AccountLabels = labels) -> UsageBoard? {
        var roster = roster(now: now)
        guard var report = report(multi(now: now), at: now) else { return nil }
        report.server = "localhost:20128"
        return UsageBoard(report: roster.record(report), labels: labels, now: now)
    }
}

extension SelfTest {
    private static let routerKey = "KEY-\(UUID().uuidString)"
    nonisolated private static let routerNow = Date(timeIntervalSince1970: 1795400000)

    private static func routerStatus(_ code: Int, _ body: Data = Data(), at now: Date = routerNow) -> RouterUsageStatus {
        OmniRouteUsage.status(httpStatus: code, body: body, at: now)
    }

    private static func report(_ body: Data, at now: Date = routerNow) -> RouterReport? {
        RouterFixture.report(body, at: now)
    }

    private static func account(_ report: RouterReport?, _ id: String) -> RouterAccount? {
        report?.accounts.first { $0.id == id }
    }

    private static func window(_ report: RouterReport?, _ id: String, _ key: String) -> AccountWindow? {
        account(report, id)?.windows.first { $0.key == key }
    }

    private static func row(_ board: UsageBoard?, _ id: String) -> UsageRow? {
        board?.accounts.first { $0.id == id }
    }

    private static func shown(_ board: UsageBoard?, _ id: String, _ title: String) -> ShownWindow? {
        (id == UsageBoard.keyID ? board?.key : row(board, id))?.windows.first { $0.title == title }
    }

    static func checkRouterUsage(_ engine: Engine) async {
        checkRouterParser()
        checkRouterBoard()
        checkRouterNames()
        checkRouterBase()
        checkRouterGroup()
        checkRouterKeychain()
        await checkRouterPoller()
        await checkRouterRender(engine)
    }

    private static func checkRouterParser() {
        typealias F = RouterFixture
        let multi = F.multi(now: routerNow)
        let parsed = report(multi)
        check("every provider becomes an account in OmniRoute's order",
              parsed?.accounts.map(\.id) == [F.work, F.personal, F.pro, F.codex, F.anthropic, F.openrouter], "\(parsed?.accounts.map(\.id) ?? [])")
        check("window titles use OmniRoute's words, session first",
              account(parsed, F.work)?.windows.map(\.title) == ["Session", "Weekly"]
              && account(parsed, F.anthropic)?.windows.map(\.title) == ["Requests", "Input tokens", "Output tokens"]
              && account(parsed, F.openrouter)?.windows.map(\.title) == ["Credits", "Free daily"],
              "\([F.work, F.anthropic, F.openrouter].map { account(parsed, $0)?.windows.map(\.title) ?? [] })")
        check("Codex hides its code review window and drops reserve credits",
              account(parsed, F.codex)?.windows.map(\.key) == ["session", "weekly"], "\(account(parsed, F.codex)?.windows.map(\.key) ?? [])")
        check("remainingPercentage wins over used and total", window(parsed, F.work, "session (5h)")?.percentLeft == 60)
        check("a count quota reads as what is left of total",
              window(parsed, F.anthropic, "input_tokens")?.percentLeft == 60 && window(parsed, F.codex, "session")?.percentLeft == 10)
        check("an unlimited quota stays, as unlimited", window(parsed, F.anthropic, "output_tokens")?.value == .unlimited)
        check("a quota with total 0 and no currency is dropped", window(parsed, F.anthropic, "tokens") == nil)
        check("a currency quota is a balance, even when OmniRoute marks it unlimited",
              window(parsed, F.openrouter, "credits")?.value == .balance(8.4, currency: "USD"))
        check("fractionReported false is unknown, never a percent",
              window(parsed, F.pro, "session (5h)")?.value == .unknown && window(parsed, F.pro, "session (5h)")?.percentLeft == nil)
        let named = report(F.body(providers: [F.snapshot("x", "claude", plan: nil, ["weekly (7d)": F.quota(used: 1, ["displayName": "Weekly all models"])])]))
        check("displayName wins over the label", account(named, "x")?.windows.first?.title == "Weekly all models")
        check("labels without a displayName read as words",
              ["session (5h)", "weekly", "input_tokens", "free_daily", "requests"].map(OmniRouteUsage.windowTitle)
                == ["Session", "Weekly", "Input tokens", "Free daily", "Requests"])
        check("Anthropic API windows refill per minute", window(parsed, F.anthropic, "requests")?.refill == .perMinute)
        check("a threshold becomes a cutoff on that window only",
              window(parsed, F.personal, "session (5h)")?.cutoff == 10 && window(parsed, F.personal, "weekly (7d)")?.cutoff == nil
              && account(parsed, F.work)?.windows.allSatisfy { $0.cutoff == nil } == true)
        check("an active Claude quota marks the account Limited",
              account(parsed, F.personal)?.limited == true && account(parsed, F.work)?.limited == false)
        check("personal becomes the key's daily and weekly money windows",
              parsed?.budget.map(\.title) == ["Daily", "Weekly"]
              && parsed?.budget.first?.value == .money(spent: 3.2, limit: 10, exceeded: false), "\(parsed?.budget ?? [])")
        let fiveHour = report(F.body(personal: F.budget(now: routerNow, ["fiveHourLimitUsd": 2, "fiveHourSpentUsd": 0.5,
                                                                          "fiveHourResetAtIso": F.iso(routerNow.addingTimeInterval(3600))]), providers: []))
        check("five-hour spend fields are read when present", fiveHour?.budget.map(\.title) == ["5-hour", "Daily", "Weekly"])
        check("a null personal or a disabled limit shows no key row",
              report(F.body(providers: F.providers(now: routerNow)))?.budget.isEmpty == true
              && report(F.body(personal: F.budget(now: routerNow, ["enabled": false]), providers: []))?.budget.isEmpty == true
              && report(F.body(personal: F.budget(now: routerNow, ["dailyLimitUsd": NSNull(), "weeklyLimitUsd": NSNull()]), providers: []))?.budget.isEmpty == true)

        let empty = routerStatus(200, F.body(personal: F.budget(now: routerNow), providers: []))
        check("an empty providers list is a connected reply with no accounts",
              { if case .ok(let r) = empty { r.accounts.isEmpty && r.budget.count == 2 } else { false } }() && empty.logLabel == "no-accounts"
              && empty.message == "Connected. No accounts reporting.", empty.message)
        let single = F.snapshot("s", "claude", plan: "max", ["session (5h)": F.quota(used: 40, left: 60)])
        check("an empty providers list falls back to the singular provider", report(F.body(providers: [], provider: single))?.accounts.map(\.id) == ["s"])
        check("providers win over a different singular provider",
              report(F.body(providers: [single], provider: F.snapshot("o", "codex", plan: nil, [:])))?.accounts.map(\.id) == ["s"])
        check("401 is keyRejected whatever the body says", routerStatus(401, Data("{\"allowed\":false,\"error\":{\"message\":\"m\"}}".utf8)) == .keyRejected)
        check("403 is usageNotAllowed", routerStatus(403) == .usageNotAllowed)
        check("a redirect and other statuses are badResponse", routerStatus(307) == .badResponse(307) && routerStatus(404) == .badResponse(404) && routerStatus(500, multi) == .badResponse(500))
        check("200 with garbage, a non-object or allowed false is badResponse(200)",
              routerStatus(200, Data([0xff, 0x7b])) == .badResponse(200) && routerStatus(200, Data("[1]".utf8)) == .badResponse(200)
              && routerStatus(200, Data("{\"allowed\":false,\"providers\":[]}".utf8)) == .badResponse(200)
              && routerStatus(200, Data("{\"providers\":[]}".utf8)) == .badResponse(200))
        check("a body over the 1 MB cap is badResponse even when it is valid JSON", routerStatus(200, multi + Data(repeating: 0x20, count: OmniRouteUsage.maxBody)) == .badResponse(200))
        check("percentages clamp to 0...100",
              window(report(F.body(providers: [F.snapshot("c", "claude", plan: nil, ["session (5h)": F.quota(left: -20)])])), "c", "session (5h)")?.percentLeft == 0
              && window(report(F.body(providers: [F.snapshot("c", "claude", plan: nil, ["session (5h)": F.quota(used: -5)])])), "c", "session (5h)")?.percentLeft == 100)
        check("resetAt with or without fractional seconds",
              window(report(F.body(providers: [F.snapshot("c", "claude", plan: nil, ["session (5h)": F.quota(used: 1, ["resetAt": "2026-11-23T08:00:00.500Z"])])])), "c", "session (5h)")?.refill == .at(Date(timeIntervalSince1970: 1795420800.5))
              && window(report(F.body(providers: [F.snapshot("c", "claude", plan: nil, ["session (5h)": F.quota(used: 1, ["resetAt": "2026-11-23T08:00:00Z"])])])), "c", "session (5h)")?.refill == .at(Date(timeIntervalSince1970: 1795420800)))

        let shape = OmniRouteUsage.shape(of: multi)
        check("the shape line names kinds, labels and counts and nothing else",
              shape == "kinds=anthropic:1,claude:3,codex:1,openrouter:1 labels=credits,free_daily,input_tokens,output_tokens,requests,session,session (5h),weekly,weekly (7d) providers=6 personal=1 cutoffs=1 limited=1",
              "\(String(describing: shape))")
        check("the shape line holds no value, money or connection id",
              shape.map { s in !s.contains("c1a0") && !s.contains("77be") && !s.contains("40000") && !s.contains("8.4") && !s.contains("3.2") && !s.contains("Max") } == true)

        var gate = RouterLogGate()
        let rule = [gate.shouldLog("ok"), gate.shouldLog("ok"), gate.shouldLog("key-rejected"), gate.shouldLog("key-rejected"), gate.shouldLog("ok")]
        check("a label is logged only when it changes", rule == [true, false, true, false, true], "\(rule)")
    }

    private static func checkRouterBoard() {
        typealias F = RouterFixture
        let board = F.board(now: routerNow)
        check("This key comes first, then OmniRoute's order, then accounts without data",
              board?.key?.name == "This key" && board?.accounts.map(\.id) == [F.work, F.personal, F.pro, F.codex, F.anthropic, F.openrouter, F.team],
              "\(board?.accounts.map(\.id) ?? [])")
        check("bars and text show what is left",
              shown(board, F.work, "Session")?.value == "60% left" && shown(board, F.codex, "Session")?.value == "10% left")
        check("levels use VibeJump's thresholds: orange at 20% left, red at 5%",
              shown(board, F.work, "Session")?.level == .normal && shown(board, F.codex, "Session")?.level == .high
              && shown(board, F.personal, "Session")?.level == .critical)
        let limited = UsageBoard(report: report(F.body(providers: [F.snapshot("l", "claude", plan: "max", [
            "session (5h)": F.quota(used: 40, left: 60, ["claudeQuota": ["active": true]]), "weekly (7d)": F.quota(used: 7, left: 93)])]))!,
                                 labels: AccountLabels(), now: routerNow)
        check("a Limited account turns only its lowest window red",
              row(limited, "l")?.limited == true && shown(limited, "l", "Session")?.level == .critical && shown(limited, "l", "Weekly")?.level == .normal)
        check("This key shows money left, with spent and limit in the tooltip",
              shown(board, UsageBoard.keyID, "Daily")?.value == "$6.80 left" && shown(board, UsageBoard.keyID, "Weekly")?.value == "$9 left"
              && shown(board, UsageBoard.keyID, "Daily")?.help(now: routerNow) == "Daily: $3.20 spent of $10, resets in 4h"
              && shown(board, UsageBoard.keyID, "Weekly")?.level == .high,
              "\(shown(board, UsageBoard.keyID, "Daily")?.help(now: routerNow) ?? "")")
        let exceeded = UsageBoard(report: report(F.body(personal: F.budget(now: routerNow, ["dailyExceeded": true]), providers: []))!, labels: AccountLabels(), now: routerNow)
        check("an exceeded key window is red whatever is left", shown(exceeded, UsageBoard.keyID, "Daily")?.level == .critical)
        check("unknown, unlimited and a balance show words, not a percent",
              shown(board, F.pro, "Session")?.value == "unknown" && shown(board, F.pro, "Session")?.level == nil
              && shown(board, F.anthropic, "Output tokens")?.value == "∞" && shown(board, F.openrouter, "Credits")?.value == "$8.40"
              && shown(board, F.openrouter, "Credits")?.when(now: routerNow) == nil)
        check("resets read as a countdown and Anthropic windows as per min",
              shown(board, F.work, "Session")?.when(now: routerNow) == "in 2h 13m" && shown(board, F.codex, "Session")?.when(now: routerNow) == "in 41m"
              && shown(board, F.work, "Weekly")?.when(now: routerNow) == "in 3d 4h" && shown(board, F.pro, "Weekly")?.when(now: routerNow) == "in 5d"
              && shown(board, F.anthropic, "Requests")?.when(now: routerNow) == "per min",
              "\([shown(board, F.work, "Session"), shown(board, F.codex, "Session"), shown(board, F.work, "Weekly"), shown(board, F.pro, "Weekly")].map { $0?.when(now: routerNow) ?? "-" })")
        check("the cutoff tooltip says where OmniRoute stops using the account",
              shown(board, F.personal, "Session")?.help(now: routerNow).hasSuffix("OmniRoute stops using this account at 10% left") == true
              && shown(board, F.personal, "Weekly")?.help(now: routerNow).contains("stops using") == false)
        check("exactly one account is closest, the one with the least left", board?.accounts.filter(\.closest).map(\.id) == [F.personal])
        check("the This Mac header names the closest account in OmniRoute's words",
              board?.headlineText == "Personal Max · Session 4% left · Weekly 50% left",
              "\(board?.headlineText ?? "nil")")
        let later = routerNow.addingTimeInterval(3 * 3600)
        let after: UsageBoard? = UsageBoard(report: report(F.multi(now: routerNow))!, labels: F.labels, now: later)
        check("a window past its reset reads unknown and drops out of the header",
              shown(after, F.personal, "Session")?.value == "unknown" && shown(after, F.personal, "Session")?.help(now: later).contains("has not reported since") == true
              && after?.headlineText == "Personal Max · Weekly 50% left", "\(after?.headlineText ?? "nil")")
        check("an account missing from the reply stays as a greyed row with when it was last seen",
              row(board, F.team)?.content == .stale(lastSeen: routerNow.addingTimeInterval(-3 * 3600)) && row(board, F.team)?.name == "Claude Team"
              && UsageBoard.ago(routerNow.addingTimeInterval(-3 * 3600), now: routerNow) == "3h ago")
        check("the footer says when VibeJump last asked and how many accounts",
              board?.footer(now: routerNow.addingTimeInterval(61)) == "Updated 1 min ago · 7 accounts" && board?.footer(now: routerNow) == "Updated just now · 7 accounts")
        check("the connected message counts reporting accounts and those without data",
              RouterUsageStatus.ok(F.report(F.multi(now: routerNow), at: routerNow).map { var r = $0; r.missing = F.roster(now: routerNow).seen; return r }!).message
                == "Connected. 6 accounts reporting, 1 without data.")

        var roster = AccountRoster()
        let first = roster.record(report(F.multi(now: routerNow))!)
        let second = roster.record(report(F.body(providers: F.providers(now: routerNow, include: [F.work])), at: routerNow.addingTimeInterval(60))!)
        check("an account in one reply and not the next is missing, in its old order",
              first.missing.isEmpty && second.missing.map(\.id) == [F.personal, F.pro, F.codex, F.anthropic, F.openrouter])
        let dayLater = roster.record(report(F.body(providers: F.providers(now: routerNow, include: [F.work])), at: routerNow.addingTimeInterval(Self.day + 61))!)
        check("an account without data for 24 hours is forgotten", dayLater.missing.isEmpty && roster.seen.map(\.id) == [F.work])
    }

    nonisolated private static let day: TimeInterval = 24 * 3600

    private static func checkRouterNames() {
        typealias F = RouterFixture
        let board = F.board(now: routerNow, labels: AccountLabels())
        check("without a label an account reads as provider and plan",
              [F.pro, F.codex, F.anthropic, F.openrouter].map { row(board, $0)?.name ?? "" }
                == ["Claude Pro", "Codex Plus", "Anthropic API", "OpenRouter (Free Tier)"], "\(board?.accounts.map(\.name) ?? [])")
        check("two accounts that would share a name get the last four characters of their id",
              row(board, F.work)?.name == "Claude Max 20x · c1a0" && row(board, F.personal)?.name == "Claude Max 20x · 77be")
        check("the kind and plan line reads as words",
              [F.work, F.codex, F.anthropic, F.openrouter].map { row(board, $0)?.meta ?? "" }
                == ["Claude · Max 20x", "Codex · Plus", "Anthropic · API key", "OpenRouter · Free Tier"], "\(board?.accounts.map(\.meta) ?? [])")
        check("plans read as words, and an unknown or missing plan shows the kind alone",
              UsageBoard.fallbackName(kind: "codex", plan: "unknown") == "Codex" && UsageBoard.fallbackName(kind: "anthropic", plan: nil) == "Anthropic"
              && UsageBoard.fallbackName(kind: "openrouter", plan: "OpenRouter") == "OpenRouter" && UsageBoard.fallbackName(kind: "glm", plan: "lite") == "Glm Lite")
        let labeled = F.board(now: routerNow)
        check("a local label replaces the name, and a labeled account frees the other from its suffix",
              row(labeled, F.work)?.name == "Work Max" && row(labeled, F.work)?.labeled == true && row(labeled, F.pro)?.labeled == false
              && UsageBoard(report: report(F.multi(now: routerNow))!, labels: AccountLabels([F.work: "Work Max"]), now: routerNow).accounts[1].name == "Claude Max 20x")

        let suite = "local.vibejump.selftest.labels.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SessionStore(engine: .resolve(), defaults: defaults)
        store.applyRouterReport(report(F.multi(now: routerNow)))
        store.renameAccount(F.codex, to: "  Team Codex ")
        check("a rename applies at once and persists", store.usageBoard.flatMap { row($0, F.codex)?.name } == "Team Codex"
              && AccountLabels(defaults: defaults).label(F.codex) == "Team Codex")
        check("a new store reads the labels back", SessionStore(engine: .resolve(), defaults: defaults).accountLabels.label(F.codex) == "Team Codex")
        store.renameAccount(F.codex, to: "   ")
        check("a blank rename restores the default name", store.usageBoard.flatMap { row($0, F.codex)?.name } == "Codex Plus"
              && AccountLabels(defaults: defaults).label(F.codex) == nil)
        store.renameAccount(F.codex, to: "Kept")
        store.resetNames()
        check("resetting session and host names keeps account labels", store.accountLabels.label(F.codex) == "Kept")
    }

    private static func checkRouterBase() {
        check("base URL is trimmed and loses trailing slashes", OmniRouteUsage.normalizedBase("  http://localhost:20128///\n") == "http://localhost:20128")
        check("base URL keeps a path and https", OmniRouteUsage.normalizedBase("https://r.example.com/omni/") == "https://r.example.com/omni")
        check("base URL needs http or https and a host", ["", "   ", "localhost:20128", "ftp://x", "http://", "file:///etc", "/api"].allSatisfy { OmniRouteUsage.normalizedBase($0) == nil })
        check("the request URL is the usage path with format=json", OmniRouteUsage.requestURL(base: "http://127.0.0.1:20128/")?.absoluteString == "http://127.0.0.1:20128/api/usage/om-usage?format=json")
        check("an invalid base gives no request URL", OmniRouteUsage.requestURL(base: "nope") == nil)
        check("the popover names the server as host and port",
              OmniRouteUsage.hostLabel(base: "http://localhost:20128") == "localhost:20128" && OmniRouteUsage.hostLabel(base: "https://r.example.com/omni") == "r.example.com")
    }

    private static func checkRouterGroup() {
        let board = RouterFixture.board(now: routerNow)
        let only = HostGroup.build(hosts: [], cards: [], includeEmpty: true, accounts: board)
        check("This Mac shows with accounts only and no cards", only.map(\.key) == [SessionKey.local] && only.first?.accounts?.accounts.count == 7 && only.first?.usage == nil)
        check("This Mac with accounts only is hidden while filtering", HostGroup.build(hosts: [], cards: [], includeEmpty: false, accounts: board).isEmpty)
        check("no accounts and no cards means no This Mac group", HostGroup.build(hosts: [], cards: [], includeEmpty: true).isEmpty)
        let vm = try! JSONDecoder().decode(HostInfo.self, from: Data("{\"key\":\"vm\",\"label\":\"vm\"}".utf8))
        let withVM = HostGroup.build(hosts: [vm], cards: [], includeEmpty: true, usage: ["vm": usageFixture()], accounts: board)
        check("the This Mac group follows the VM hosts", withVM.map(\.key) == ["vm", SessionKey.local])
        check("a VM host keeps its own meter and carries no accounts", withVM.first?.accounts == nil && withVM.first?.usage != nil
              && UsageMeter.text(usageFixture(), now: Date()) != nil)
        let both = HostGroup.build(hosts: [], cards: [], includeEmpty: true, usage: [SessionKey.local: usageFixture()], accounts: board)
        check("This Mac keeps its statusline usage alongside the accounts", both.first?.usage != nil && both.first?.accounts != nil)
    }

    private static func checkRouterKeychain() {
        let service = "VibeJump selftest \(UUID().uuidString)", account = "http://localhost:1"
        defer { RouterKeychain.delete(account, service: service) }
        check("keychain starts empty", RouterKeychain.read(account, service: service) == nil)
        check("keychain save then read", RouterKeychain.save("first", account: account, service: service) && RouterKeychain.read(account, service: service) == "first")
        check("keychain save overwrites", RouterKeychain.save("second", account: account, service: service) && RouterKeychain.read(account, service: service) == "second")
        check("keychain items are per account", RouterKeychain.read("http://localhost:2", service: service) == nil)
        check("keychain delete removes the item and tolerates a missing one", RouterKeychain.delete(account, service: service) && RouterKeychain.read(account, service: service) == nil && RouterKeychain.delete(account, service: service))

        let accounts = (1...3).map { "http://localhost:\($0)" }
        defer { for account in accounts { RouterKeychain.delete(account, service: service) } }
        check("keychain saves three accounts", accounts.allSatisfy { RouterKeychain.save("key", account: $0, service: service) })
        check("keychain deleteAll deletes and counts every account", (try? RouterKeychain.deleteAll(service: service)) == 3)
        check("keychain deleteAll leaves none behind", accounts.allSatisfy { RouterKeychain.read($0, service: service) == nil }
              && (try? RouterKeychain.deleteAll(service: service)) == 0)
    }

    private static func checkRouterPoller() async {
        typealias F = RouterFixture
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
        var applied: [RouterReport?] = []
        let good = F.multi(now: calls.now)
        calls.respond = { (200, good) }
        var storedKey: String? = routerKey
        let poller = RouterUsagePoller(defaults: defaults, readKey: { calls.keyReads.append($0); return storedKey },
                                       fetch: { request in calls.requests.append(request); return try calls.respond() },
                                       now: { calls.now }, onReport: { applied.append($0) })
        func settle() async { await poller.inFlight?.value }

        poller.start()
        poller.setVisible(.panel, true)
        poller.refresh()
        poller.configurationChanged()
        await settle()
        poller.setVisible(.panel, false)
        check("with the flag off there is no keychain read and no request", calls.keyReads.isEmpty && calls.requests.isEmpty && poller.status == .notConfigured && applied.allSatisfy { $0 == nil })

        defaults.set(true, forKey: RouterUsagePoller.savedKey)
        poller.start()
        await settle()
        check("with the flag on it reads the key once and fetches once", calls.keyReads == ["http://localhost:20128"] && calls.requests.count == 1, "\(calls.keyReads) \(calls.requests.count)")
        let request = calls.requests.first
        check("the request goes to the usage path with the bearer key and no cache", request?.url?.absoluteString == "http://localhost:20128/api/usage/om-usage?format=json"
              && request?.value(forHTTPHeaderField: "Authorization") == "Bearer \(routerKey)" && request?.timeoutInterval == 5 && request?.httpMethod == "GET")
        check("an ok reply publishes every account, the key's budget and the server",
              { if case .ok(let r) = poller.status { r.accounts.count == 6 && r.budget.count == 2 && r.server == "localhost:20128" && applied.last??.accounts.count == 6 } else { false } }(), "\(poller.status)")

        calls.now.addTimeInterval(59)
        poller.setVisible(.panel, true)
        await settle()
        check("the panel opening under 60 s after the last fetch does not fetch", calls.requests.count == 1)
        poller.setVisible(.settings, true)
        poller.setVisible(.panel, false)
        check("while the Usage pane stays visible the poller keeps watching", poller.viewers == [.settings])
        poller.setVisible(.settings, false)
        calls.now.addTimeInterval(1)
        poller.setVisible(.settings, true)
        await settle()
        check("a viewer appearing 60 s after the last fetch fetches, with the key cached", calls.requests.count == 2 && calls.keyReads.count == 1)
        poller.setVisible(.settings, false)
        check("with no viewer left nothing is watching", poller.viewers.isEmpty)
        poller.refresh()
        poller.refresh()
        await settle()
        check("two refreshes at once make one request", calls.requests.count == 3)

        calls.now.addTimeInterval(60)
        calls.respond = { (200, F.body(personal: F.budget(now: calls.now), providers: F.providers(now: calls.now, include: [F.work]))) }
        poller.refresh()
        await settle()
        check("an account missing from the next reply is reported without data",
              applied.last??.missing.map(\.id) == [F.personal, F.pro, F.codex, F.anthropic, F.openrouter]
              && poller.status.message == "Connected. 1 account reporting, 5 without data.", poller.status.message)
        check("the accounts seen are saved for the next launch", AccountRoster(defaults: defaults).seen.count == 6)

        calls.now.addTimeInterval(Self.day)
        poller.refresh()
        await settle()
        check("a day without data forgets the account", applied.last??.missing.isEmpty == true)
        calls.respond = { (200, good) }

        poller.configurationChanged()
        await settle()
        check("a URL change reads the key again, forgets the accounts seen and fetches at once",
              calls.keyReads.count == 2 && calls.requests.count == 6 && applied.last??.missing.isEmpty == true, "\(calls.keyReads.count) \(calls.requests.count)")

        calls.respond = { (401, Data()) }
        poller.refresh()
        await settle()
        poller.refresh()
        await settle()
        check("a 401 reply shows keyRejected and keeps the last report", poller.status == .keyRejected && applied.last??.accounts.count == 6)
        calls.respond = { throw URLError(.timedOut) }
        poller.refresh()
        await settle()
        check("a transport error shows unreachable", poller.status == .unreachable)
        calls.respond = { (200, F.body(providers: [])) }
        poller.refresh()
        await settle()
        check("an empty reply is connected with no accounts", poller.status.logLabel == "no-accounts" && applied.last??.accounts.isEmpty == true)
        calls.respond = { (200, good) }
        poller.refresh()
        await settle()

        // removeKey deletes the Keychain item for the URL, so point it at a URL no real key is saved for.
        defaults.set("http://vibejump-selftest.invalid:1", forKey: RouterUsagePoller.urlKey)
        storedKey = nil
        poller.removeKey()
        await settle()
        check("removing the key gives notConfigured, clears the report and forgets the accounts seen",
              poller.status == .notConfigured && applied.last == .some(nil) && AccountRoster(defaults: defaults).seen.isEmpty
              && defaults.data(forKey: AccountRoster.defaultsKey) == nil, "\(poller.status)")

        let before = (calls.keyReads.count, calls.requests.count)
        poller.setVisible(.panel, true)
        poller.configurationChanged()
        await settle()
        poller.setVisible(.panel, false)
        check("with the flag off again there are no calls", (calls.keyReads.count, calls.requests.count) == before && poller.status == .notConfigured)

        let lines = ((try? String(contentsOfFile: logPath, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        func count(_ suffix: String) -> Int { lines.filter { $0.hasSuffix(suffix) }.count }
        check("each status label is logged once per change",
              count("router usage ok") == 2 && count("router usage key-rejected") == 1 && count("router usage unreachable") == 1
              && count("router usage no-accounts") == 1 && count("router usage not-configured") == 2, "\(lines)")
        check("the shape line is logged once per launch", lines.filter { $0.contains("router usage kinds=") }.count == 1, "\(lines)")
        let text = lines.joined(separator: "\n")
        check("the log holds no key, header, connection id, label, value or money",
              !text.contains(routerKey) && !text.contains("Bearer") && !text.contains("resetAt") && !text.contains("connectionId")
              && !text.contains("c1a0") && !text.contains("77be") && !text.contains("40000") && !text.contains("$") && !text.contains("Max"))
    }
}
