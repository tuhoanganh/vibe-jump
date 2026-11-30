import Foundation

struct UsageWindow: Equatable, Sendable {
    let usedPercent: Double
    /// Nil for a window the router has not started, which counts as live.
    let resetsAt: Date?

    var percent: Int { Int(usedPercent.rounded()) }
    var remaining: Int { 100 - percent }
}

struct HostUsage: Equatable, Sendable {
    let fiveHour: UsageWindow?
    let sevenDay: UsageWindow?
    let receivedAt: Date

    /// What AppLog may say about this usage, and nothing else: the rounded percentages.
    var summary: String {
        func part(_ label: String, _ window: UsageWindow?) -> String { "\(label)=\(window.map { String($0.percent) } ?? "-")" }
        return "\(part("5h", fiveHour)) \(part("7d", sevenDay))"
    }
}

enum UsageSnapshot {
    private struct Body: Decodable {
        let rate_limits: JSONValue?
    }

    /// `body` is the whole statusLine stdin JSON. Only the two rate-limit windows are read from it, everything else is dropped unseen.
    static func decode(_ body: Data, at receivedAt: Date) -> HostUsage? {
        guard let limits = (try? JSONDecoder().decode(Body.self, from: body))?.rate_limits, case .object(let fields) = limits else { return nil }
        let five = window(fields["five_hour"]), seven = window(fields["seven_day"])
        guard five != nil || seven != nil else { return nil }
        return HostUsage(fiveHour: five, sevenDay: seven, receivedAt: receivedAt)
    }

    private static func window(_ value: JSONValue?) -> UsageWindow? {
        guard case .object(let fields)? = value,
              case .number(let used)? = fields["used_percentage"], used.isFinite,
              case .number(let resets)? = fields["resets_at"], resets.isFinite else { return nil }
        return UsageWindow(usedPercent: min(100, max(0, used)), resetsAt: Date(timeIntervalSince1970: resets))
    }
}

enum UsageLevel: Int, Comparable {
    case normal, high, critical

    static func < (a: UsageLevel, b: UsageLevel) -> Bool { a.rawValue < b.rawValue }

    init(remaining: Int) {
        self = remaining <= 5 ? .critical : remaining <= 20 ? .high : .normal
    }
}

enum UsageMeter {
    private struct Shown {
        let label: String, name: String, window: UsageWindow, resetFormat: String
    }

    /// A window whose reset time has passed is stale, so it is not shown. One with no reset time is shown.
    private static func shown(_ usage: HostUsage, now: Date) -> [Shown] {
        [usage.fiveHour.map { Shown(label: "5h", name: "5-hour", window: $0, resetFormat: "HH:mm") },
         usage.sevenDay.map { Shown(label: "7d", name: "7-day", window: $0, resetFormat: "EEE HH:mm") }]
            .compactMap { $0 }
            .filter { $0.window.resetsAt.map { $0 > now } ?? true }
    }

    static func text(_ usage: HostUsage, now: Date) -> String? {
        let parts = shown(usage, now: now).map { "\($0.label) \($0.window.remaining)% left" }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The level of the shown window with the least left, from the rounded percentage the text shows.
    static func level(_ usage: HostUsage, now: Date) -> UsageLevel? {
        shown(usage, now: now).map { $0.window.remaining }.min().map(UsageLevel.init(remaining:))
    }

    static func tooltip(_ usage: HostUsage, now: Date) -> String {
        shown(usage, now: now).map { item in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = item.resetFormat
            let reset = item.window.resetsAt.map { ", resets \(formatter.string(from: $0))" } ?? ""
            return "\(item.name) limit \(item.window.remaining)% left\(reset)."
        }.joined(separator: " ")
    }
}
