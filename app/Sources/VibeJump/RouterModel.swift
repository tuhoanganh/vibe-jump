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
