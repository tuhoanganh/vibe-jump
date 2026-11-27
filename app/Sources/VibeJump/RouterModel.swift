import Foundation

/// One limit window on one OmniRoute account, or on the key's own spend limit.
struct AccountWindow: Equatable, Sendable {
    enum Value: Equatable, Sendable {
        /// Percent left, 0...100.
        case left(Double)
        /// OmniRoute did not report how much is left.
        case unknown
        case unlimited
        /// A prepaid balance, which has no limit to fill a bar against.
        case balance(Double, currency: String)
        /// The key's spend limit, in USD.
        case money(spent: Double, limit: Double, exceeded: Bool)
    }

    enum Refill: Equatable, Sendable {
        case at(Date)
        case perMinute
        case none
    }

    /// OmniRoute's own label, as in "session (5h)". The log may name it; the user sees `title`.
    let key: String
    let title: String
    let value: Value
    let refill: Refill
    /// OmniRoute stops routing to the account below this percent left.
    let cutoff: Double?

    /// Percent left, for the bar and the level. Nil for a window with nothing to fill a bar against.
    var percentLeft: Double? {
        switch value {
        case .left(let left): left
        case .money(let spent, let limit, _): limit > 0 ? min(100, max(0, (limit - spent) / limit * 100)) : 0
        case .unknown, .unlimited, .balance: nil
        }
    }

    /// The rounded percent the text shows, which also sets the level.
    var remaining: Int? { percentLeft.map { Int($0.rounded()) } }

    /// A window whose reset time has passed holds a number from before the reset, so it reads as unknown.
    func current(now: Date) -> AccountWindow {
        guard case .at(let date) = refill, date <= now, case .left = value else { return self }
        return AccountWindow(key: key, title: title, value: .unknown, refill: refill, cutoff: cutoff)
    }
}

/// One OmniRoute connection. OmniRoute sends no name or email, only an opaque id, the kind and the plan.
struct RouterAccount: Equatable, Sendable {
    let id: String
    let kind: String
    let plan: String?
    /// OmniRoute holds this account back right now (a Claude quota with `active`).
    let limited: Bool
    let windows: [AccountWindow]
}

/// An account seen in an earlier reply but missing from the latest one.
struct SeenAccount: Equatable, Sendable, Codable {
    let id: String
    let kind: String
    let plan: String?
    let lastSeen: Date
}

/// What one fetch learned, plus the accounts that dropped out of it.
struct RouterReport: Equatable, Sendable {
    /// The key's own spend limit. Empty when the key has none.
    var budget: [AccountWindow] = []
    /// OmniRoute's order.
    var accounts: [RouterAccount] = []
    var missing: [SeenAccount] = []
    /// When VibeJump last saw each account's limits go down, from `AccountUse`.
    var lastUsed: [String: Date] = [:]
    var fetchedAt: Date
    /// The server asked, as in "localhost:20128".
    var server = ""
}

/// Accounts seen recently, in the order they were last listed, so one missing from a reply stays as a greyed row for a day.
struct AccountRoster {
    static let keep: TimeInterval = 24 * 3600
    static let defaultsKey = "omnirouteSeen"

    private(set) var seen: [SeenAccount] = []

    init(seen: [SeenAccount] = []) { self.seen = seen }

    init(defaults: UserDefaults) {
        let stored = defaults.data(forKey: Self.defaultsKey).flatMap { try? JSONDecoder().decode([SeenAccount].self, from: $0) }
        self.init(seen: stored ?? [])
    }

    func save(to defaults: UserDefaults) {
        if seen.isEmpty { defaults.removeObject(forKey: Self.defaultsKey) }
        else if let data = try? JSONEncoder().encode(seen) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    /// Records the reply's accounts as seen now and returns the report with the recent accounts it left out.
    mutating func record(_ report: RouterReport) -> RouterReport {
        let now = report.fetchedAt
        let listed = Set(report.accounts.map(\.id))
        let missing = seen.filter { !listed.contains($0.id) && now.timeIntervalSince($0.lastSeen) < Self.keep }
        seen = report.accounts.map { SeenAccount(id: $0.id, kind: $0.kind, plan: $0.plan, lastSeen: now) } + missing
        var report = report
        report.missing = missing
        return report
    }
}

/// When each account was last used. OmniRoute sends no last-used time, so an account counts as used at a fetch
/// where any of its windows has less left than at the fetch before. The poller asks OmniRoute only while the panel's
/// usage view or Settings is open, so the first fetch after a gap compares against the last look and dates the use to that fetch.
struct AccountUse {
    static let recent: TimeInterval = 24 * 3600
    static let defaultsKey = "usage.recent"

    /// What is left in one window. A percent never compares with a balance, nor one currency with another.
    enum Left: Codable, Equatable {
        case percent(Double)
        case balance(Double, currency: String)
    }

    struct Reading: Codable, Equatable {
        let left: Left
        let resetAt: Date?

        /// Nil for a window with no number to compare: unknown, unlimited, or past its reset time.
        init?(_ window: AccountWindow, at now: Date) {
            let window = window.current(now: now)
            if case .balance(let amount, let currency) = window.value {
                left = .balance(amount, currency: currency)
            } else if let percent = window.percentLeft {
                left = .percent(percent)
            } else {
                return nil
            }
            resetAt = if case .at(let date) = window.refill { date } else { nil }
        }

        /// A rise is a refill. A window whose reset time passed since `old` may have refilled and been used again, so it never counts.
        func wentDown(from old: Reading, at now: Date) -> Bool {
            if let reset = old.resetAt, reset <= now { return false }
            switch (old.left, left) {
            case (.percent(let before), .percent(let after)): return after < before
            case (.balance(let before, let a), .balance(let after, let b)): return a == b && after < before
            default: return false
            }
        }
    }

    struct Memory: Codable, Equatable {
        /// The last fetch's readings, by window key.
        var readings: [String: Reading]
        var lastUsedAt: Date?
    }

    private(set) var accounts: [String: Memory] = [:]

    init(accounts: [String: Memory] = [:]) { self.accounts = accounts }

    init(defaults: UserDefaults) {
        let stored = defaults.data(forKey: Self.defaultsKey).flatMap { try? JSONDecoder().decode([String: Memory].self, from: $0) }
        self.init(accounts: stored ?? [:])
    }

    func save(to defaults: UserDefaults) {
        if accounts.isEmpty { defaults.removeObject(forKey: Self.defaultsKey) }
        else if let data = try? JSONEncoder().encode(accounts) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    var lastUsed: [String: Date] { accounts.compactMapValues(\.lastUsedAt) }

    /// Compares the report with the last readings and returns, per account used at this fetch, the keys of the windows that went down.
    /// Memory for an account outside `kept` is forgotten.
    mutating func record(_ report: RouterReport, kept: Set<String>) -> [(id: String, windows: [String])] {
        let now = report.fetchedAt
        var used: [(id: String, windows: [String])] = []
        for account in report.accounts {
            let old = accounts[account.id]
            var readings: [String: Reading] = [:]
            var dropped: [String] = []
            for window in account.windows {
                guard let reading = Reading(window, at: now) else { continue }
                readings[window.key] = reading
                if let before = old?.readings[window.key], reading.wentDown(from: before, at: now) { dropped.append(window.key) }
            }
            accounts[account.id] = Memory(readings: readings, lastUsedAt: dropped.isEmpty ? old?.lastUsedAt : now)
            if !dropped.isEmpty { used.append((account.id, dropped)) }
        }
        accounts = accounts.filter { kept.contains($0.key) }
        return used
    }
}
