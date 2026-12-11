import Foundation

/// One window as a row shows it, with its level already decided.
struct ShownWindow: Equatable {
    let window: AccountWindow
    /// Nil for a window without a bar to color: unknown, unlimited or a balance.
    let level: UsageLevel?

    var title: String { window.title }

    /// "60% left", "$6.80 left", "unknown", "∞" or "$8.40".
    var value: String {
        switch window.value {
        case .left: "\(window.remaining ?? 0)% left"
        case .money(let spent, let limit, _): "\(UsageBoard.money(max(0, limit - spent), currency: "USD")) left"
        case .unknown: "unknown"
        case .unlimited: "∞"
        case .balance(let amount, let currency): UsageBoard.money(amount, currency: currency)
        }
    }

    /// "in 2h 13m" or "per min", after the value.
    func when(now: Date) -> String? {
        guard window.percentLeft != nil else { return nil }
        switch window.refill {
        case .at(let date): return UsageBoard.countdown(to: date, now: now)
        case .perMinute: return "per min"
        case .none: return nil
        }
    }

    func help(now: Date) -> String {
        var text: String
        switch window.value {
        case .unknown:
            if case .at(let date) = window.refill, date <= now {
                text = "\(title): this window reset at \(UsageBoard.clock(date, now: now)), and OmniRoute has not reported since"
            } else {
                text = "\(title): OmniRoute did not report how much is left"
            }
        case .unlimited: text = "\(title): no limit"
        case .balance: text = "\(title): \(value) balance"
        case .money(let spent, let limit, _):
            text = "\(title): \(UsageBoard.money(spent, currency: "USD")) spent of \(UsageBoard.money(limit, currency: "USD"))"
        case .left: text = "\(title): \(value)"
        }
        switch window.refill {
        case .at(let date) where date > now && window.percentLeft != nil: text += ", resets \(UsageBoard.countdown(to: date, now: now))"
        case .perMinute: text += ", refills every minute"
        default: break
        }
        if let cutoff = window.cutoff { text += ". OmniRoute stops using this account at \(Int(cutoff.rounded()))% left" }
        return text
    }
}

struct UsageRow: Equatable, Identifiable {
    enum Content: Equatable {
        case windows([ShownWindow])
        case stale(lastSeen: Date)
    }

    let id: String
    let name: String
    /// A local label, as opposed to the provider and plan VibeJump made up.
    let labeled: Bool
    let meta: String
    let limited: Bool
    var closest = false
    let content: Content
    /// Set on rows in Recently used only.
    var lastUsed: Date?

    var windows: [ShownWindow] {
        if case .windows(let windows) = content { windows } else { [] }
    }

    var isStale: Bool {
        if case .stale = content { true } else { false }
    }
}

struct UsageSection: Equatable, Identifiable {
    enum Kind: String {
        case pinned, recent, all
    }

    let kind: Kind
    let rows: [UsageRow]

    var id: Kind { kind }

    var title: String {
        switch kind {
        case .pinned: "Pinned"
        case .recent: "Recently used"
        case .all: "All accounts"
        }
    }
}

/// The account list both the panel popover and Settings show: This key, then the pinned accounts in pin order,
/// the ones used in the last day newest first, and the rest in OmniRoute's order with accounts without data last.
/// Each account sits in one section, and an empty section is left out.
struct UsageBoard: Equatable {
    let key: UsageRow?
    let sections: [UsageSection]
    let fetchedAt: Date
    /// The server, as in "localhost:20128".
    let server: String

    static let keyID = "this-key"

    var accounts: [UsageRow] { sections.flatMap(\.rows) }
    var reporting: Int { accounts.filter { !$0.isStale }.count }
    var closest: UsageRow? { accounts.first(where: \.closest) }

    init(report: RouterReport, labels: AccountLabels, pins: AccountPins = AccountPins(), now: Date) {
        fetchedAt = report.fetchedAt
        server = report.server
        key = report.budget.isEmpty ? nil : UsageRow(
            id: Self.keyID, name: "This key", labeled: false, meta: "Spend limit", limited: false,
            content: .windows(report.budget.map { window in
                let exceeded: Bool = if case .money(_, _, let e) = window.value { e } else { false }
                return ShownWindow(window: window, level: exceeded ? .critical : window.remaining.map(UsageLevel.init(remaining:)))
            }))

        let fallback = report.accounts.map { Self.fallbackName(kind: $0.kind, plan: $0.plan) }
            + report.missing.map { Self.fallbackName(kind: $0.kind, plan: $0.plan) }
        let ids = report.accounts.map(\.id) + report.missing.map(\.id)
        let unlabeled = zip(ids, fallback).filter { labels.label($0.0) == nil }.map(\.1)
        func name(_ index: Int) -> (String, Bool) {
            if let label = labels.label(ids[index]) { return (label, true) }
            let base = fallback[index]
            return (unlabeled.filter { $0 == base }.count > 1 ? "\(base) · \(ids[index].suffix(4))" : base, false)
        }

        var rows: [UsageRow] = report.accounts.enumerated().map { index, account in
            let (shownName, labeled) = name(index)
            return UsageRow(id: account.id, name: shownName, labeled: labeled, meta: Self.meta(kind: account.kind, plan: account.plan),
                            limited: account.limited, content: .windows(Self.shown(account, now: now)))
        }
        if let tightest = Self.tightest(rows) { rows[tightest].closest = true }
        rows += report.missing.enumerated().map { offset, seen in
            let (shownName, labeled) = name(report.accounts.count + offset)
            return UsageRow(id: seen.id, name: shownName, labeled: labeled, meta: Self.meta(kind: seen.kind, plan: seen.plan),
                            limited: false, content: .stale(lastSeen: seen.lastSeen))
        }
        sections = Self.sections(rows, pins: pins, lastUsed: report.lastUsed, now: now)
    }

    /// Pinned wins over Recently used. An account OmniRoute left out stays in All accounts however recently it was used.
    private static func sections(_ rows: [UsageRow], pins: AccountPins, lastUsed: [String: Date], now: Date) -> [UsageSection] {
        let pinned = pins.ids.compactMap { id in rows.first { $0.id == id } }
        let recent = rows.enumerated().compactMap { index, row -> (index: Int, used: Date, row: UsageRow)? in
            guard !pins.contains(row.id), !row.isStale, let used = lastUsed[row.id],
                  now.timeIntervalSince(used) < AccountUse.recent else { return nil }
            var row = row
            row.lastUsed = used
            return (index, used, row)
        }
        .sorted { $0.used != $1.used ? $0.used > $1.used : $0.index < $1.index }
        .map(\.row)
        let placed = Set((pinned + recent).map(\.id))
        return [UsageSection(kind: .pinned, rows: pinned), UsageSection(kind: .recent, rows: recent),
                UsageSection(kind: .all, rows: rows.filter { !placed.contains($0.id) })]
            .filter { !$0.rows.isEmpty }
    }

    /// Levels from VibeJump's thresholds. A Limited account's lowest window is critical whatever its percent.
    private static func shown(_ account: RouterAccount, now: Date) -> [ShownWindow] {
        let windows = account.windows.map { $0.current(now: now) }
        let lowest = account.limited ? windows.indices.filter { windows[$0].percentLeft != nil }
            .min { windows[$0].percentLeft! < windows[$1].percentLeft! } : nil
        return windows.indices.map { index in
            let window = windows[index]
            let level = index == lowest ? .critical : window.remaining.map(UsageLevel.init(remaining:))
            return ShownWindow(window: window, level: level)
        }
    }

    /// The account with the least left in any window. A tie keeps OmniRoute's order.
    private static func tightest(_ rows: [UsageRow]) -> Int? {
        var best: (index: Int, left: Double)?
        for (index, row) in rows.enumerated() {
            guard let left = row.windows.compactMap(\.window.percentLeft).min() else { continue }
            if best == nil || left < best!.left { best = (index, left) }
        }
        return best?.index
    }

    /// "Personal Max · Session 4% left · Weekly 50% left": the closest account's windows with a percent, for the This Machine header.
    var headline: (name: String, windows: [ShownWindow])? {
        guard let row = closest else { return nil }
        let windows = row.windows.filter { $0.window.percentLeft != nil }
        return windows.isEmpty ? nil : (row.name, windows)
    }

    var headlineText: String? {
        headline.map { ([$0.name] + $0.windows.map { "\($0.title) \($0.value)" }).joined(separator: " · ") }
    }

    /// "Updated 1 min ago · 7 accounts".
    func footer(now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(fetchedAt) / 60)
        let age = minutes < 1 ? "Updated just now" : minutes < 60 ? "Updated \(minutes) min ago" : "Updated \(Self.ago(fetchedAt, now: now))"
        return "\(age) · \(accounts.count == 1 ? "1 account" : "\(accounts.count) accounts")"
    }

    static func kindName(_ kind: String) -> String {
        switch kind {
        case "claude": "Claude"
        case "anthropic": "Anthropic"
        case "codex": "Codex"
        case "openrouter": "OpenRouter"
        default: kind.prefix(1).uppercased() + String(kind.dropFirst())
        }
    }

    /// OmniRoute passes the upstream plan through, as in "max_5x", "default_claude_max_20x", "plus",
    /// "API key", "unknown" or "OpenRouter (Free Tier)", so the kind's own name and "default" are dropped.
    static func planWords(kind: String, plan: String?) -> String? {
        let words = (plan ?? "").replacingOccurrences(of: "_", with: " ").split(separator: " ")
            .filter { !["default", kind.lowercased(), kindName(kind).lowercased()].contains($0.lowercased()) }
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
        let shown = words.joined(separator: " ")
        return ["", "unknown"].contains(shown.lowercased()) ? nil : shown
    }

    /// "Claude Pro", "Codex Plus", "Anthropic API", "OpenRouter (Free Tier)".
    static func fallbackName(kind: String, plan: String?) -> String {
        let name = kindName(kind)
        guard let plan = planWords(kind: kind, plan: plan) else { return name }
        return plan.lowercased() == "api key" ? "\(name) API" : "\(name) \(plan)"
    }

    /// "Claude · Max 20x", "Anthropic · API key".
    static func meta(kind: String, plan: String?) -> String {
        guard var plan = planWords(kind: kind, plan: plan) else { return kindName(kind) }
        if plan.hasPrefix("("), plan.hasSuffix(")") { plan = String(plan.dropFirst().dropLast()) }
        if plan.lowercased() == "api key" { plan = "API key" }
        return "\(kindName(kind)) · \(plan)"
    }

    static func money(_ amount: Double, currency: String) -> String {
        let rounded = (amount * 100).rounded() / 100
        let digits = rounded == rounded.rounded() ? String(Int(rounded)) : String(format: "%.2f", rounded)
        return currency == "USD" ? "$\(digits)" : "\(digits) \(currency)"
    }

    /// "in 41m", "in 2h 13m", "in 3d 4h".
    static func countdown(to date: Date, now: Date) -> String {
        "in \(duration(date.timeIntervalSince(now)))"
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int((seconds / 60).rounded(.up)))
        let (days, hours, mins) = (minutes / 1440, minutes % 1440 / 60, minutes % 60)
        if days > 0 { return hours > 0 ? "\(days)d \(hours)h" : "\(days)d" }
        if hours > 0 { return mins > 0 ? "\(hours)h \(mins)m" : "\(hours)h" }
        return "\(mins)m"
    }

    /// "3h ago", rounded down.
    static func ago(_ date: Date, now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(date) / 60)
        guard minutes >= 1 else { return "just now" }
        let (days, hours) = (minutes / 1440, minutes % 1440 / 60)
        return days > 0 ? "\(days)d ago" : hours > 0 ? "\(hours)h ago" : "\(minutes)m ago"
    }

    static func clock(_ date: Date, now: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = Calendar.current.isDate(date, inSameDayAs: now) ? "HH:mm" : "EEE HH:mm"
        return formatter.string(from: date)
    }
}
