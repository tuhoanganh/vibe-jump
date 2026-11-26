import Foundation
import Security

enum RouterUsageStatus: Equatable {
    case notConfigured
    case checking
    case ok(RouterAccounts)
    case noAccounts
    case keyRejected
    case usageNotAllowed
    case unreachable
    case badResponse(Int)

    /// What AppLog may say about a status. Never a body, header or error text.
    var logLabel: String {
        switch self {
        case .notConfigured: "not-configured"
        case .checking: "checking"
        case .ok: "ok"
        case .noAccounts: "no-accounts"
        case .keyRejected: "key-rejected"
        case .usageNotAllowed: "usage-not-allowed"
        case .unreachable: "unreachable"
        case .badResponse(let code): "bad-response-\(code)"
        }
    }

    var message: String { message(now: Date()) }

    func message(now: Date) -> String {
        switch self {
        case .notConfigured: "Not set up. Save an API key to show the plan limits for This Mac."
        case .checking: "Checking…"
        case .ok(let accounts): "Connected, \(AccountMeter.summary(accounts, now: now))"
        case .noAccounts: "Connected, but OmniRoute reports no account limits yet. They appear after a request goes through it."
        case .keyRejected: "OmniRoute rejected this key. Save a valid key."
        case .usageNotAllowed: "This key is missing \"allow usage command\". Turn it on in OmniRoute's API key manager."
        case .unreachable: "Can't reach OmniRoute at this URL."
        case .badResponse(let code): "OmniRoute sent an unexpected response (HTTP \(code))."
        }
    }
}

/// One quota window on one OmniRoute connection. `usedPercent` is derived at parse time.
struct AccountWindow: Equatable, Sendable {
    let label: String
    let usedPercent: Double
    let resetsAt: Date?

    var percent: Int { Int(usedPercent.rounded()) }
    var remaining: Int { 100 - percent }

    /// "session (5h)" reads as "5h"; a label with no window hint is shown whole.
    var shortLabel: String {
        guard let open = label.lastIndex(of: "("), label.hasSuffix(")") else { return label }
        return String(label[label.index(after: open)..<label.index(before: label.endIndex)])
    }
}

/// One OmniRoute connection with its headline windows and the rest.
struct RouterAccount: Equatable, Sendable {
    let id: String
    let kind: String
    let plan: String?
    let label: String
    let headline: [AccountWindow]
    let extras: [AccountWindow]
}

struct RouterAccounts: Equatable, Sendable {
    /// OmniRoute's order, which breaks ties.
    let accounts: [RouterAccount]

    var count: Int { accounts.count }

    /// The account whose headline is closest to a limit. Expired windows do not count.
    func tightest(now: Date) -> RouterAccount? {
        var best: RouterAccount?
        var bestUsed = -1.0
        for account in accounts {
            guard let used = liveWindows(account.headline, now: now).map(\.usedPercent).max(), used > bestUsed else { continue }
            best = account
            bestUsed = used
        }
        return best
    }
}

/// A window whose reset time has passed is stale, as in `UsageMeter`. One with no reset is live.
private func liveWindows(_ windows: [AccountWindow], now: Date) -> [AccountWindow] {
    windows.filter { $0.resetsAt.map { $0 > now } ?? true }
}

enum AccountMeter {
    /// The tightest account's headline, plus its place among the accounts.
    static func text(_ accounts: RouterAccounts, now: Date) -> String? {
        guard let tightest = accounts.tightest(now: now) else { return nil }
        let count = accounts.count > 1 ? " (1 of \(accounts.count))" : ""
        return windowText(liveWindows(tightest.headline, now: now), short: true) + count
    }

    static func level(_ accounts: RouterAccounts, now: Date) -> UsageLevel? {
        guard let tightest = accounts.tightest(now: now) else { return nil }
        return liveWindows(tightest.headline, now: now).map(\.remaining).min().map(UsageLevel.init(remaining:))
    }

    /// One line per account with a live headline, each followed by its other windows.
    static func tooltip(_ accounts: RouterAccounts, now: Date) -> String {
        accounts.accounts.compactMap { account in
            guard let line = line(account, now: now) else { return nil }
            let extras = liveWindows(account.extras, now: now)
            return extras.isEmpty ? line : line + "\n  also " + windowText(extras, short: false)
        }.joined(separator: "\n")
    }

    /// The settings status line: how many accounts there are and which one is closest to a limit.
    static func summary(_ accounts: RouterAccounts, now: Date) -> String {
        let total = accounts.count == 1 ? "1 account" : "\(accounts.count) accounts"
        guard let tightest = accounts.tightest(now: now), let line = line(tightest, now: now) else {
            return "\(total). No limit window is active."
        }
        return accounts.count == 1 ? "\(total). \(line)." : "\(total). Closest to a limit is \(line)."
    }

    /// "Claude Max: 5h 60% left · 7d 93% left, resets 14:02", or nil once every headline window has reset.
    private static func line(_ account: RouterAccount, now: Date) -> String? {
        let head = liveWindows(account.headline, now: now)
        guard !head.isEmpty else { return nil }
        let text = "\(account.label): \(windowText(head, short: true))"
        guard let reset = head.compactMap(\.resetsAt).min() else { return text }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = Calendar.current.isDate(reset, inSameDayAs: now) ? "HH:mm" : "EEE HH:mm"
        return "\(text), resets \(formatter.string(from: reset))"
    }

    private static func windowText(_ windows: [AccountWindow], short: Bool) -> String {
        windows.map { "\(short ? $0.shortLabel : $0.label) \($0.remaining)% left" }.joined(separator: " · ")
    }
}

/// Logs a status label only when it differs from the last one logged.
struct RouterLogGate {
    private var last: String?

    mutating func shouldLog(_ label: String) -> Bool {
        defer { last = label }
        return label != last
    }
}

enum OmniRouteUsage {
    static let path = "/api/usage/om-usage?format=json"
    static let maxBody = 1_000_000
    private static let claudeWindows = ["session (5h)", "weekly (7d)"]
    private static let codexWindows = ["session", "weekly"]

    static func normalizedBase(_ text: String) -> String? {
        var base = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard let parts = URLComponents(string: base), ["http", "https"].contains(parts.scheme?.lowercased()),
              parts.host?.isEmpty == false else { return nil }
        return base
    }

    static func requestURL(base: String) -> URL? {
        normalizedBase(base).flatMap { URL(string: $0 + path) }
    }

    static func status(httpStatus: Int, body: Data, at now: Date) -> RouterUsageStatus {
        switch httpStatus {
        case 401: return .keyRejected
        case 403: return .usageNotAllowed
        case 200:
            guard body.count <= maxBody, let reply = Reply(body) else { return .badResponse(200) }
            guard !reply.accounts.accounts.isEmpty else { return .noAccounts }
            return .ok(reply.accounts)
        default: return .badResponse(httpStatus)
        }
    }

    /// Kind names, per-kind counts and label names, so the first live fetch confirms the shape without logging a value or an id.
    static func shape(of body: Data) -> String? {
        guard let reply = Reply(body) else { return nil }
        let accounts = reply.accounts.accounts
        let kinds = Dictionary(grouping: accounts, by: \.kind)
            .map { "\($0.key):\($0.value.count)" }.sorted().joined(separator: ",")
        let labels = Set(accounts.flatMap { $0.headline.map(\.label) + $0.extras.map(\.label) }).sorted()
        return "kinds=\(kinds) labels=\(labels.joined(separator: ",")) providers=\(reply.snapshots)"
    }

    private struct Reply {
        let snapshots: Int
        let accounts: RouterAccounts

        init?(_ body: Data) {
            guard case .object(let top)? = try? JSONDecoder().decode(JSONValue.self, from: body),
                  case .bool(true)? = top["allowed"] else { return nil }
            var listed: [JSONValue] = []
            if case .array(let all)? = top["providers"] { listed = all }
            if listed.isEmpty, let single = top["provider"], case .object = single { listed = [single] }
            snapshots = listed.count
            accounts = parse(listed)
        }
    }

    /// Accounts that share a label are numbered in OmniRoute's order: "Claude Max", "Claude Max (2)".
    private static func parse(_ snapshots: [JSONValue]) -> RouterAccounts {
        var accounts: [RouterAccount] = []
        var seen: [String: Int] = [:]
        for snapshot in snapshots {
            guard case .object(let fields) = snapshot,
                  case .string(let kind)? = fields["provider"], !kind.isEmpty,
                  case .object(let quotas)? = fields["quotas"] else { continue }
            let windows = quotas.compactMap { window(label: $0.key, quota: $0.value, kind: kind) }.sorted { $0.label < $1.label }
            let headline = headline(kind: kind, windows: windows)
            guard !headline.isEmpty else { continue }
            let extras = windows.filter { window in !headline.contains { $0.label == window.label } }
            let id: String = if case .string(let value)? = fields["connectionId"] { value } else { "" }
            let plan = planText(fields["plan"])
            let label = displayLabel(kind: kind, plan: plan)
            let number = (seen[label] ?? 0) + 1
            seen[label] = number
            accounts.append(RouterAccount(id: id, kind: kind, plan: plan, label: number == 1 ? label : "\(label) (\(number))",
                                          headline: headline, extras: extras))
        }
        return RouterAccounts(accounts: accounts)
    }

    /// Claude and Codex name their two headline windows; every other kind shows its most-used one.
    private static func headline(kind: String, windows: [AccountWindow]) -> [AccountWindow] {
        let named: [AccountWindow] = switch kind {
        case "claude": claudeWindows.compactMap { label in windows.first { $0.label == label } }
        case "codex": codexWindows.compactMap { label in windows.first { $0.label == label } }
        default: []
        }
        if !named.isEmpty { return named }
        return windows.max { $0.usedPercent < $1.usedPercent }.map { [$0] } ?? []
    }

    private static func window(label: String, quota: JSONValue, kind: String) -> AccountWindow? {
        guard case .object(let fields) = quota else { return nil }
        if case .bool(true)? = fields["unlimited"] { return nil }
        if kind == "codex" && label.hasPrefix("reserve_") { return nil }
        let used: Double
        if case .number(let left)? = fields["remainingPercentage"], left.isFinite {
            used = 100 - left
        } else if case .number(let spent)? = fields["used"], spent.isFinite,
                  case .number(let total)? = fields["total"], total.isFinite, total > 0 {
            used = spent / total * 100
        } else {
            return nil
        }
        var resets: Date?
        if case .string(let text)? = fields["resetAt"] { resets = date(text) }
        return AccountWindow(label: label, usedPercent: min(100, max(0, used)), resetsAt: resets)
    }

    private static func planText(_ value: JSONValue?) -> String? {
        switch value {
        case .string(let text)?:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .number(let number)? where number.isFinite:
            return number == number.rounded() ? String(Int(number)) : String(number)
        default: return nil
        }
    }

    /// OmniRoute passes the upstream plan through, as in "max_5x", "default_claude_max_20x", "plus",
    /// "API key", "unknown" or "OpenRouter (Free Tier)", so the kind's own name and "default" are dropped.
    private static func displayLabel(kind: String, plan: String?) -> String {
        let name = switch kind {
        case "claude": "Claude"
        case "anthropic": "Anthropic"
        case "codex": "Codex"
        case "openrouter": "OpenRouter"
        default: kind.prefix(1).uppercased() + String(kind.dropFirst())
        }
        let words = (plan ?? "").replacingOccurrences(of: "_", with: " ").split(separator: " ")
            .filter { !["default", kind.lowercased()].contains($0.lowercased()) }
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
        let shown = words.joined(separator: " ")
        switch shown.lowercased() {
        case "", "unknown": return name
        case "api key": return "\(name) API"
        default: return "\(name) \(shown)"
        }
    }

    private static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let fractional = formatter.date(from: text) { return fractional }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    /// Reads at most one byte past the cap, which `status` then rejects.
    static func liveFetch(_ request: URLRequest) async throws -> (Int, Data) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 15
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirect())
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        var body = Data()
        for try await byte in bytes {
            body.append(byte)
            if body.count > maxBody { break }
        }
        return (http.statusCode, body)
    }
}

enum RouterKeychain {
    static let service = "VibeJump OmniRoute API key"

    private static func query(_ account: String, _ service: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    static func read(_ account: String, service: String = RouterKeychain.service) -> String? {
        var find = query(account, service)
        find[kSecReturnData] = true
        find[kSecMatchLimit] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(find as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func save(_ key: String, account: String, service: String = RouterKeychain.service) -> Bool {
        let data = Data(key.utf8)
        let updated = SecItemUpdate(query(account, service) as CFDictionary, [kSecValueData: data] as CFDictionary)
        guard updated == errSecItemNotFound else { return updated == errSecSuccess }
        var add = query(account, service)
        add[kSecValueData] = data
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    static func delete(_ account: String, service: String = RouterKeychain.service) -> Bool {
        let status = SecItemDelete(query(account, service) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

@MainActor
final class RouterUsagePoller: ObservableObject {
    typealias Fetch = (URLRequest) async throws -> (Int, Data)

    static let urlKey = "omnirouteURL"
    static let savedKey = "omnirouteKeySaved"
    static let defaultURL = "http://localhost:20128"
    static let interval: TimeInterval = 120
    static let minGap: TimeInterval = 60

    @Published private(set) var status: RouterUsageStatus = .notConfigured
    private(set) var inFlight: Task<Void, Never>?

    private let defaults: UserDefaults
    private let readKey: (String) -> String?
    private let fetch: Fetch
    private let now: () -> Date
    private let onAccounts: (RouterAccounts?) -> Void
    private var key: String?
    private var lastAttempt: Date?
    private var generation = 0
    private var logGate = RouterLogGate()
    private var loggedShape = false
    private var timer: Timer?

    init(defaults: UserDefaults, readKey: @escaping (String) -> String? = { RouterKeychain.read($0) },
         fetch: @escaping Fetch = OmniRouteUsage.liveFetch, now: @escaping () -> Date = Date.init,
         onAccounts: @escaping (RouterAccounts?) -> Void) {
        self.defaults = defaults
        self.readKey = readKey
        self.fetch = fetch
        self.now = now
        self.onAccounts = onAccounts
    }

    var baseURL: String? { OmniRouteUsage.normalizedBase(defaults.string(forKey: Self.urlKey) ?? Self.defaultURL) }

    func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func panelOpened() {
        if let lastAttempt, now().timeIntervalSince(lastAttempt) < Self.minGap { return }
        refresh()
    }

    /// The URL changed. The cached key belongs to the old URL, so it is read again.
    func configurationChanged() { restart(key: nil) }

    @discardableResult
    func saveKey(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let account = baseURL, RouterKeychain.save(trimmed, account: account) else { return false }
        defaults.set(true, forKey: Self.savedKey)
        restart(key: trimmed)
        return true
    }

    func removeKey() {
        if let account = baseURL { RouterKeychain.delete(account) }
        defaults.set(false, forKey: Self.savedKey)
        restart(key: nil)
    }

    func refresh() {
        guard inFlight == nil else { return }
        guard defaults.bool(forKey: Self.savedKey), let base = baseURL else { return finish(.notConfigured) }
        if key == nil { key = readKey(base) }
        guard let key, let url = OmniRouteUsage.requestURL(base: base) else { return finish(.notConfigured) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if case .ok = status {} else { status = .checking }
        lastAttempt = now()
        let started = generation
        inFlight = Task { [weak self, fetch, now] in
            let next: RouterUsageStatus
            var shape: String?
            do {
                let (code, body) = try await fetch(request)
                next = OmniRouteUsage.status(httpStatus: code, body: body, at: now())
                if case .ok = next { shape = OmniRouteUsage.shape(of: body) }
            } catch {
                next = .unreachable
            }
            guard let self, self.generation == started else { return }
            self.inFlight = nil
            self.finish(next, shape: shape)
        }
    }

    private func restart(key: String?) {
        generation += 1
        inFlight?.cancel()
        inFlight = nil
        self.key = key
        lastAttempt = nil
        refresh()
    }

    private func finish(_ next: RouterUsageStatus, shape: String? = nil) {
        status = next
        if logGate.shouldLog(next.logLabel) { AppLog.write("router usage \(next.logLabel)") }
        switch next {
        case .ok(let accounts):
            if !loggedShape, let shape {
                loggedShape = true
                AppLog.write("router usage \(shape)")
            }
            onAccounts(accounts)
        case .notConfigured:
            onAccounts(nil)
        default:
            break
        }
    }
}
