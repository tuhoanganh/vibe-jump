import AppKit

extension RouterFixture {
    /// Work Max pinned, Personal Max used 12 minutes ago and Codex 3 hours ago, the rest in All accounts.
    static let pins = AccountPins([work])

    static func lastUsed(now: Date) -> [String: Date] {
        [personal: now.addingTimeInterval(-12 * 60), codex: now.addingTimeInterval(-3 * 3600)]
    }

    static func sectionsBoard(now: Date, pins: AccountPins = pins, lastUsed: [String: Date]? = nil) -> UsageBoard? {
        var roster = roster(now: now)
        guard var report = report(multi(now: now), at: now) else { return nil }
        report.server = "localhost:20128"
        report = roster.record(report)
        report.lastUsed = lastUsed ?? self.lastUsed(now: now)
        return UsageBoard(report: report, labels: labels, pins: pins, now: now)
    }
}

extension SelfTest {
    nonisolated private static let useStart = Date(timeIntervalSince1970: 1795400000)

    static func checkUsageSections() async {
        checkSectionAssignment()
        checkUseDetection()
        await checkUseMemory()
        checkPinsReload()
        await checkSectionsRender()
    }

    private static func ids(_ board: UsageBoard?, _ kind: UsageSection.Kind) -> [String] {
        board?.sections.first { $0.kind == kind }?.rows.map(\.id) ?? []
    }

    private static func checkSectionAssignment() {
        typealias F = RouterFixture
        let now = useStart
        let board = F.sectionsBoard(now: now, pins: AccountPins([F.work, "gone-0000"]), lastUsed: [
            F.personal: now.addingTimeInterval(-12 * 60), F.codex: now.addingTimeInterval(-3 * 3600),
            F.work: now.addingTimeInterval(-60), F.team: now.addingTimeInterval(-5 * 60),
        ])
        check("sections run Pinned, Recently used, All accounts", board?.sections.map(\.kind) == [.pinned, .recent, .all], "\(board?.sections.map(\.kind) ?? [])")
        check("a pinned account used a minute ago stays in Pinned, and a pin OmniRoute and the roster never listed is skipped",
              ids(board, .pinned) == [F.work], "\(ids(board, .pinned))")
        check("Recently used is newest first", ids(board, .recent) == [F.personal, F.codex], "\(ids(board, .recent))")
        check("All accounts keeps OmniRoute's order with the account without data last, even when it was used recently",
              ids(board, .all) == [F.pro, F.anthropic, F.openrouter, F.team] && board?.accounts.last?.isStale == true, "\(ids(board, .all))")
        check("each account sits in exactly one section", board.map { Set($0.accounts.map(\.id)).count == $0.accounts.count && $0.accounts.count == 7 } == true)
        check("only Recently used rows carry a use time",
              board?.accounts.filter { $0.lastUsed != nil }.map(\.id) == [F.personal, F.codex]
              && board?.accounts.first { $0.id == F.personal }?.lastUsed == now.addingTimeInterval(-12 * 60))

        let plain = F.sectionsBoard(now: now, pins: AccountPins(), lastUsed: [:])
        check("with no pins and no recent use there is one All accounts section in today's order",
              plain?.sections.map(\.kind) == [.all] && plain?.accounts.map(\.id) == [F.work, F.personal, F.pro, F.codex, F.anthropic, F.openrouter, F.team])
        let recentOnly = F.sectionsBoard(now: now, pins: AccountPins())
        check("an empty Pinned section is left out", recentOnly?.sections.map(\.kind) == [.recent, .all])
        let allPinned = F.sectionsBoard(now: now, pins: AccountPins([F.team, F.work]), lastUsed: [:])
        check("Pinned keeps pin order, and a pinned account without data shows there greyed",
              ids(allPinned, .pinned) == [F.team, F.work] && allPinned?.sections.first?.rows.first?.isStale == true
              && allPinned?.sections.map(\.kind) == [.pinned, .all])

        var aging = F.report(F.multi(now: now), at: now)
        aging?.lastUsed = [F.personal: now.addingTimeInterval(-AccountUse.recent + 60)]
        check("an account used 23 h 59 m ago is recent", ids(aging.map { UsageBoard(report: $0, labels: F.labels, now: now) }, .recent) == [F.personal])
        let later = aging.map { UsageBoard(report: $0, labels: F.labels, now: now.addingTimeInterval(120)) }
        check("two minutes later, with no new fetch, it is back in All accounts", later?.sections.map(\.kind) == [.all] && ids(later, .all).contains(F.personal))

        let baseline = F.board(now: now)
        let expected = "Personal Max · Session 4% left · Weekly 50% left"
        for (name, pins) in [("recent", AccountPins([F.work])), ("pinned", AccountPins([F.personal]))] {
            let sectioned = F.sectionsBoard(now: now, pins: pins)
            check("with the closest account \(name), the headline and the one closest dot stay on Personal Max",
                  baseline?.headlineText == expected && sectioned?.headlineText == expected && sectioned?.closest?.id == F.personal
                  && sectioned?.accounts.filter(\.closest).map(\.id) == [F.personal], "\(sectioned?.headlineText ?? "nil")")
        }
    }

    private static func window(_ value: AccountWindow.Value, _ refill: AccountWindow.Refill = .none, key: String = "session") -> AccountWindow {
        AccountWindow(key: key, title: key, value: value, refill: refill, cutoff: nil)
    }

    /// Whether a fetch `gap` seconds after the first one dates a use to itself.
    private static func usedAtSecond(_ first: [AccountWindow], _ second: [AccountWindow], gap: TimeInterval = 60) -> Bool {
        func report(_ at: Date, _ windows: [AccountWindow]) -> RouterReport {
            RouterReport(accounts: [RouterAccount(id: "acct-0001", kind: "claude", plan: nil, limited: false, windows: windows)], fetchedAt: at)
        }
        var use = AccountUse()
        _ = use.record(report(useStart, first), kept: ["acct-0001"])
        _ = use.record(report(useStart.addingTimeInterval(gap), second), kept: ["acct-0001"])
        return use.lastUsed["acct-0001"] == useStart.addingTimeInterval(gap)
    }

    private static func checkUseDetection() {
        let later = AccountWindow.Refill.at(useStart.addingTimeInterval(2 * 3600))
        check("a lower percent left counts as use", usedAtSecond([window(.left(60), later)], [window(.left(55), later)]))
        check("a higher percent left is a refill, not use", !usedAtSecond([window(.left(55), later)], [window(.left(80), later)]))
        check("the same percent is not use", !usedAtSecond([window(.left(55), later)], [window(.left(55), later)]))
        check("a window whose refill time passed between fetches does not count, even lower",
              !usedAtSecond([window(.left(60), .at(useStart.addingTimeInterval(30)))], [window(.left(40), .at(useStart.addingTimeInterval(5 * 3600)))]))
        check("a reading past its own reset time does not count",
              !usedAtSecond([window(.left(60))], [window(.left(40), .at(useStart.addingTimeInterval(30)))]))
        check("unknown never counts, before or after",
              !usedAtSecond([window(.left(60), later)], [window(.unknown, later)]) && !usedAtSecond([window(.unknown, later)], [window(.left(40), later)]))
        check("unlimited never counts", !usedAtSecond([window(.unlimited)], [window(.unlimited)]))
        check("a per-minute window going down counts", usedAtSecond([window(.left(90), .perMinute)], [window(.left(70), .perMinute)]))
        check("a balance going down counts, and one going up does not",
              usedAtSecond([window(.balance(8.4, currency: "USD"))], [window(.balance(8.1, currency: "USD"))])
              && !usedAtSecond([window(.balance(8.1, currency: "USD"))], [window(.balance(20, currency: "USD"))]))
        check("a balance in another currency is not comparable",
              !usedAtSecond([window(.balance(8.4, currency: "USD"))], [window(.balance(8.1, currency: "EUR"))]))
        check("money spend going up counts", usedAtSecond([window(.money(spent: 3.2, limit: 10, exceeded: false), later)],
                                                         [window(.money(spent: 4, limit: 10, exceeded: false), later)]))
        check("one window going down is enough",
              usedAtSecond([window(.left(60), later), window(.left(90), later, key: "weekly")], [window(.left(60), later), window(.left(89), later, key: "weekly")]))
        check("an account seen for the first time is not used", !usedAtSecond([], [window(.left(10), later)]))
    }

    /// Through the poller: the log line, the report's use times, a relaunch, and forgetting an account the roster forgot.
    private static func checkUseMemory() async {
        typealias F = RouterFixture
        let suite = "local.vibejump.selftest-use-\(getpid())"
        guard let defaults = UserDefaults(suiteName: suite) else { return check("a defaults suite for use memory", false) }
        let logPath = NSTemporaryDirectory() + "vj-selftest-use-\(getpid()).log"
        let previous = getenv("VIBE_JUMP_LOG").map { String(cString: $0) }
        try? FileManager.default.removeItem(atPath: logPath)
        setenv("VIBE_JUMP_LOG", logPath, 1)
        defer {
            defaults.removePersistentDomain(forName: suite)
            if let previous { setenv("VIBE_JUMP_LOG", previous, 1) } else { unsetenv("VIBE_JUMP_LOG") }
            try? FileManager.default.removeItem(atPath: logPath)
        }
        defaults.set(true, forKey: RouterUsagePoller.savedKey)

        let key = "KEY-\(UUID().uuidString)"
        var now = useStart
        var body = Data()
        var applied: RouterReport?
        func reply(personal: Double?, codex: Double) -> Data {
            let reset = now.addingTimeInterval(5 * 3600)
            var providers = [F.snapshot(F.codex, "codex", plan: "plus", ["session": F.quota(used: 100 - codex, reset: reset)])]
            if let personal {
                providers.insert(F.snapshot(F.personal, "claude", plan: "max_20x", [
                    "session (5h)": F.quota(used: 100 - personal, left: personal, reset: reset),
                    "weekly (7d)": F.quota(used: 50, left: 50, reset: reset.addingTimeInterval(3 * 86400))]), at: 0)
            }
            return F.body(providers: providers)
        }
        func poller() -> RouterUsagePoller {
            RouterUsagePoller(defaults: defaults, readKey: { _ in key }, fetch: { _ in (200, body) }, now: { now }, onReport: { applied = $0 })
        }
        func fetch(_ poller: RouterUsagePoller, after seconds: TimeInterval, personal: Double?, codex: Double) async {
            now.addTimeInterval(seconds)
            body = reply(personal: personal, codex: codex)
            poller.refresh()
            await poller.inFlight?.value
        }
        func usedLines() -> [String] {
            ((try? String(contentsOfFile: logPath, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init).filter { $0.contains("usage used") }
        }

        let first = poller()
        await fetch(first, after: 0, personal: 40, codex: 90)
        check("the first fetch has nothing to compare and dates no use", applied?.lastUsed.isEmpty == true && usedLines().isEmpty)
        await fetch(first, after: 60, personal: 30, codex: 90)
        let usedAt = now
        check("Personal Max's session going down dates its use to that fetch, and Codex holding steady does not",
              applied?.lastUsed == [F.personal: usedAt], "\(applied?.lastUsed ?? [:])")
        check("a real drop writes a use line", usedLines().count == 1, "\(usedLines())")
        await fetch(first, after: 60, personal: 30, codex: 90)
        check("a use is logged once, naming the provider kind and the window key",
              usedLines().count == 1 && usedLines().first?.hasSuffix("usage used claude session (5h)") == true, "\(usedLines())")
        let idParts = F.personal.indices.dropLast(3).map { String(F.personal[$0...].prefix(4)) }
        let messages = usedLines().map { $0.components(separatedBy: "usage used ").last ?? $0 }
        check("the use line holds no part of the connection id and no key material",
              !messages.isEmpty && messages.allSatisfy { message in idParts.allSatisfy { !message.contains($0) } }
              && usedLines().allSatisfy { !$0.contains(key) && !$0.contains("Bearer") }, "\(usedLines())")
        check("a fetch without a drop keeps the last use time", applied?.lastUsed == [F.personal: usedAt])

        let relaunched = poller()
        await fetch(relaunched, after: 60, personal: 30, codex: 90)
        check("the use time survives a relaunch", applied?.lastUsed == [F.personal: usedAt], "\(applied?.lastUsed ?? [:])")
        await fetch(relaunched, after: 3 * 3600, personal: nil, codex: 90)
        check("an account missing from a reply keeps its use time while the roster still shows it",
              applied?.lastUsed == [F.personal: usedAt] && applied?.missing.map(\.id) == [F.personal])
        await fetch(relaunched, after: AccountRoster.keep, personal: nil, codex: 90)
        check("an account unseen longer than the roster keeps it is forgotten, on disk too",
              applied?.lastUsed.isEmpty == true && AccountUse(defaults: defaults).accounts[F.personal] == nil && applied?.missing.isEmpty == true)
        await fetch(relaunched, after: 60, personal: nil, codex: 80)
        let codexUsed = applied?.lastUsed == [F.codex: now]
        relaunched.configurationChanged()
        await relaunched.inFlight?.value
        check("a URL change forgets the use memory", codexUsed && applied?.lastUsed.isEmpty == true, "\(codexUsed) \(applied?.lastUsed ?? [:])")
    }

    private static func checkPinsReload() {
        typealias F = RouterFixture
        let suite = "local.vibejump.selftest-pins-\(getpid())"
        guard let defaults = UserDefaults(suiteName: suite) else { return check("a defaults suite for pins", false) }
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SessionStore(engine: .resolve(), defaults: defaults)
        for (id, pinned) in [(F.codex, true), (F.work, true), (F.team, true), ("gone-0000", true), (F.work, false), (F.personal, true), (F.codex, true)] {
            store.pinAccount(id, pinned)
        }
        let reloaded = SessionStore(engine: .resolve(), defaults: defaults)
        check("pins keep their order across a reload, unpinning removes and pinning twice keeps the first place",
              reloaded.accountPins.ids == [F.codex, F.team, "gone-0000", F.personal], "\(reloaded.accountPins.ids)")
        var roster = F.roster(now: useStart)
        if let report = F.report(F.multi(now: useStart), at: useStart) { reloaded.applyRouterReport(roster.record(report)) }
        check("the reloaded store's board shows Pinned in pin order, skipping the gone account while keeping it stored",
              ids(reloaded.usageBoard, .pinned) == [F.codex, F.team, F.personal] && reloaded.accountPins.contains("gone-0000"),
              "\(ids(reloaded.usageBoard, .pinned))")
    }

    private static func checkSectionsRender() async {
        typealias F = RouterFixture
        let now = Date()
        guard let board = F.sectionsBoard(now: now) else { return check("the sectioned board builds", false) }
        let frames = FrameLog()
        guard let (_, size) = await UsageRender.popover(board, now: now, frames: frames) else { return check("the sectioned popover renders", false) }
        func top(_ name: String) -> CGFloat { frames.frames[name]?.minY ?? -1 }
        let headers = ["pinned", "recent", "all"].map { top("usage-section-\($0)") }
        check("the popover shows the three headers in order, 440 wide", headers.allSatisfy { $0 > 0 } && headers == headers.sorted() && size.width == UsagePopover.width,
              "\(headers) \(size)")
        let rows = { (ids: [String]) in ids.map { top("usage-row-\($0)") } }
        check("each row renders under its own header",
              rows([F.work]).allSatisfy { $0 > headers[0] && $0 < headers[1] }
              && rows([F.personal, F.codex]).allSatisfy { $0 > headers[1] && $0 < headers[2] }
              && rows([F.pro, F.anthropic, F.openrouter, F.team]).allSatisfy { $0 > headers[2] }
              && top("usage-row-\(UsageBoard.keyID)") < headers[0], "\(frames.frames.filter { $0.key.hasPrefix("usage-") })")
        check("only Recently used rows show a used line",
              frames.frames.keys.filter { $0.hasPrefix("usage-used-") }.sorted() == ["usage-used-\(F.codex)", "usage-used-\(F.personal)"])

        let plain = FrameLog()
        if let board = F.board(now: now) { _ = await UsageRender.popover(board, now: now, frames: plain) }
        check("with no pins and no recent use only the one header shows",
              plain.frames.keys.filter { $0.hasPrefix("usage-section-") } == ["usage-section-all"])
    }
}
