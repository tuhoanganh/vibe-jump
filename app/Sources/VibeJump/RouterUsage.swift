import Foundation
import Security

enum RouterUsageStatus: Equatable {
    case notConfigured
    case checking
    case ok(RouterReport)
    case keyRejected
    case usageNotAllowed
    case unreachable
    case badResponse(Int)

    /// What AppLog may say about a status. Never a body, header or error text.
    var logLabel: String {
        switch self {
        case .notConfigured: "not-configured"
        case .checking: "checking"
        case .ok(let report): report.accounts.isEmpty ? "no-accounts" : "ok"
        case .keyRejected: "key-rejected"
        case .usageNotAllowed: "usage-not-allowed"
        case .unreachable: "unreachable"
        case .badResponse(let code): "bad-response-\(code)"
        }
    }

    var message: String {
        switch self {
        case .notConfigured: "Not set up. Save an API key to show the plan limits for This Mac."
        case .checking: "Checking…"
        case .ok(let report): "Connected. \(Self.counts(report))"
        case .keyRejected: "OmniRoute rejected this key. Save a valid key."
        case .usageNotAllowed: "This key is missing \"allow usage command\". Turn it on in OmniRoute's API key manager."
        case .unreachable: "Can't reach OmniRoute at this URL."
        case .badResponse(let code): "OmniRoute sent an unexpected response (HTTP \(code))."
        }
    }

    private static func counts(_ report: RouterReport) -> String {
        let reporting = report.accounts.count
        let head = reporting == 0 ? "No accounts reporting" : reporting == 1 ? "1 account reporting" : "\(reporting) accounts reporting"
        return report.missing.isEmpty ? "\(head)." : "\(head), \(report.missing.count) without data."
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
    /// Known windows first, in this order; the rest follow by key.
    private static let windowOrder = ["session", "five", "requests", "input", "output", "weekly"]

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

    /// "localhost:20128", as the popover's title shows the server.
    static func hostLabel(base: String) -> String {
        guard let parts = URLComponents(string: base), let host = parts.host else { return base }
        return parts.port.map { "\(host):\($0)" } ?? host
    }

    static func status(httpStatus: Int, body: Data, at now: Date) -> RouterUsageStatus {
        switch httpStatus {
        case 401: return .keyRejected
        case 403: return .usageNotAllowed
        case 200:
            guard body.count <= maxBody, let reply = Reply(body, at: now) else { return .badResponse(200) }
            return .ok(reply.report)
        default: return .badResponse(httpStatus)
        }
    }

    /// Kind names, per-kind counts and window labels, so the first live fetch confirms the shape without logging a value, an amount or an id.
    static func shape(of body: Data) -> String? {
        guard let reply = Reply(body, at: Date()) else { return nil }
        let accounts = reply.report.accounts
        let kinds = Dictionary(grouping: accounts, by: \.kind)
            .map { "\($0.key):\($0.value.count)" }.sorted().joined(separator: ",")
        let labels = Set(accounts.flatMap { $0.windows.map(\.key) }).sorted()
        let budget = reply.report.budget.isEmpty ? 0 : 1
        let cutoffs = accounts.flatMap(\.windows).filter { $0.cutoff != nil }.count
        let limited = accounts.filter(\.limited).count
        return "kinds=\(kinds) labels=\(labels.joined(separator: ",")) providers=\(reply.snapshots) personal=\(budget) cutoffs=\(cutoffs) limited=\(limited)"
    }

    private struct Reply {
        let snapshots: Int
        let report: RouterReport

        init?(_ body: Data, at now: Date) {
            guard case .object(let top)? = try? JSONDecoder().decode(JSONValue.self, from: body),
                  case .bool(true)? = top["allowed"] else { return nil }
            var listed: [JSONValue] = []
            if case .array(let all)? = top["providers"] { listed = all }
            if listed.isEmpty, let single = top["provider"], case .object = single { listed = [single] }
            snapshots = listed.count
            report = RouterReport(budget: budget(top["personal"]), accounts: listed.compactMap(account), fetchedAt: now)
        }
    }

    private static func account(_ snapshot: JSONValue) -> RouterAccount? {
        guard case .object(let fields) = snapshot, case .string(let kind)? = fields["provider"], !kind.isEmpty else { return nil }
        var cutoffs: [String: Double] = [:]
        if case .object(let thresholds)? = fields["quotaWindowThresholds"] {
            for (label, value) in thresholds { if case .number(let n) = value, n.isFinite { cutoffs[label] = min(100, max(0, n)) } }
        }
        var windows: [AccountWindow] = []
        var limited = false
        if case .object(let quotas)? = fields["quotas"] {
            for (label, quota) in quotas where shows(label, kind: kind) {
                guard case .object(let q) = quota else { continue }
                if case .object(let claude)? = q["claudeQuota"], case .bool(true)? = claude["active"] { limited = true }
                if let window = window(label: label, quota: q, kind: kind, cutoff: cutoffs[label]) { windows.append(window) }
            }
        }
        let id: String = if case .string(let value)? = fields["connectionId"] { value } else { "" }
        return RouterAccount(id: id, kind: kind, plan: planText(fields["plan"]), limited: limited, windows: windows.sorted(by: windowPrecedes))
    }

    /// Codex reserve credits are internal, and its code review window rarely limits anyone.
    private static func shows(_ label: String, kind: String) -> Bool {
        guard kind == "codex" else { return true }
        let lower = label.lowercased()
        return !lower.hasPrefix("reserve_") && !lower.contains("code_review") && !lower.contains("code review")
    }

    private static func windowPrecedes(_ a: AccountWindow, _ b: AccountWindow) -> Bool {
        func rank(_ key: String) -> Int {
            let lower = key.lowercased()
            return windowOrder.firstIndex { lower.hasPrefix($0) } ?? windowOrder.count
        }
        let (ra, rb) = (rank(a.key), rank(b.key))
        return ra != rb ? ra < rb : a.key < b.key
    }

    private static func window(label: String, quota q: [String: JSONValue], kind: String, cutoff: Double?) -> AccountWindow? {
        func number(_ name: String) -> Double? {
            if case .number(let n)? = q[name], n.isFinite { n } else { nil }
        }
        let total = number("total") ?? 0
        let value: AccountWindow.Value
        if case .string(let currency)? = q["currency"], !currency.isEmpty, total <= 0 {
            value = .balance(max(0, number("remaining") ?? 0), currency: currency.uppercased())
        } else if case .bool(true)? = q["unlimited"] {
            value = .unlimited
        } else if case .bool(false)? = q["fractionReported"] {
            value = .unknown
        } else if let left = number("remainingPercentage") {
            value = .left(min(100, max(0, left)))
        } else if let used = number("used"), total > 0 {
            value = .left(min(100, max(0, 100 - used / total * 100)))
        } else {
            return nil
        }
        var title = windowTitle(label)
        if case .string(let shown)? = q["displayName"], !shown.trimmingCharacters(in: .whitespaces).isEmpty { title = shown }
        let refill: AccountWindow.Refill
        if kind == "anthropic" {
            refill = .perMinute
        } else if case .string(let text)? = q["resetAt"], let date = date(text) {
            refill = .at(date)
        } else {
            refill = .none
        }
        return AccountWindow(key: label, title: title, value: value, refill: refill, cutoff: cutoff)
    }

    /// "session (5h)" reads "Session", "input_tokens" reads "Input tokens".
    static func windowTitle(_ label: String) -> String {
        var text = label
        if let open = text.lastIndex(of: "("), text.hasSuffix(")") { text = String(text[..<open]) }
        text = text.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)
        guard let first = text.first else { return label }
        return first.uppercased() + text.dropFirst()
    }

    /// The key's own spend limit: each window that has a limit, as money.
    private static func budget(_ value: JSONValue?) -> [AccountWindow] {
        guard case .object(let p)? = value else { return [] }
        if case .bool(false)? = p["enabled"] { return [] }
        func number(_ name: String) -> Double? {
            if case .number(let n)? = p[name], n.isFinite { n } else { nil }
        }
        return [("fiveHour", "5-hour"), ("daily", "Daily"), ("weekly", "Weekly")].compactMap { prefix, title in
            guard let limit = number("\(prefix)LimitUsd") else { return nil }
            let spent = max(0, number("\(prefix)SpentUsd") ?? 0)
            let exceeded: Bool = if case .bool(true)? = p["\(prefix)Exceeded"] { true } else { false }
            var refill = AccountWindow.Refill.none
            if case .string(let text)? = p["\(prefix)ResetAtIso"], let date = date(text) { refill = .at(date) }
            return AccountWindow(key: prefix, title: title, value: .money(spent: spent, limit: max(0, limit), exceeded: exceeded),
                                 refill: refill, cutoff: nil)
        }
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

struct KeychainService {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    let name: String

    /// A test instance (VIBE_JUMP_SUPPORT_DIR set) keeps its keys apart from the installed app's.
    static func scoped(_ base: String) -> String {
        base + (ProcessInfo.processInfo.environment["VIBE_JUMP_SUPPORT_DIR", default: ""].isEmpty ? "" : " (test)")
    }

    private func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: name, kSecAttrAccount: account]
    }

    func read(_ account: String) -> String? {
        var find = query(account)
        find[kSecReturnData] = true
        find[kSecMatchLimit] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(find as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func accounts() -> [String]? {
        let find: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: name,
                                     kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitAll]
        var found: CFTypeRef?
        switch SecItemCopyMatching(find as CFDictionary, &found) {
        case errSecSuccess: return (found as? [[String: Any]] ?? []).compactMap { $0[kSecAttrAccount as String] as? String }
        case errSecItemNotFound: return []
        default: return nil
        }
    }

    @discardableResult
    func save(_ key: String, account: String) -> Bool {
        let data = Data(key.utf8)
        let updated = SecItemUpdate(query(account) as CFDictionary, [kSecValueData: data] as CFDictionary)
        guard updated == errSecItemNotFound else { return updated == errSecSuccess }
        var add = query(account)
        add[kSecValueData] = data
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    func delete(_ account: String) -> Bool {
        let status = SecItemDelete(query(account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// Deletes the keys of every account and returns how many it deleted.
    func deleteAll() throws(Failure) -> Int {
        let all: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: name]
        let before = try count(all)
        // A file-based keychain deletes only the first match per call.
        var status = errSecSuccess
        for _ in 0..<before where status == errSecSuccess { status = SecItemDelete(all as CFDictionary) }
        let left = try count(all)
        guard left == 0 else {
            let cause = status == errSecSuccess || status == errSecItemNotFound ? "" : ", OSStatus \(status)"
            throw Failure(description: "\(left) of \(before) left\(cause)")
        }
        return before
    }

    private func count(_ query: [CFString: Any]) throws(Failure) -> Int {
        var find = query
        find[kSecMatchLimit] = kSecMatchLimitAll
        find[kSecReturnAttributes] = true
        var found: CFTypeRef?
        let status = SecItemCopyMatching(find as CFDictionary, &found)
        if status == errSecItemNotFound { return 0 }
        guard status == errSecSuccess else { throw Failure(description: "OSStatus \(status)") }
        return (found as? [Any])?.count ?? 1
    }
}

enum RouterKeychain {
    static let service = KeychainService.scoped("VibeJump OmniRoute API key")
    typealias Failure = KeychainService.Failure

    static func read(_ account: String, service: String = service) -> String? {
        KeychainService(name: service).read(account)
    }

    @discardableResult
    static func save(_ key: String, account: String, service: String = service) -> Bool {
        KeychainService(name: service).save(key, account: account)
    }

    @discardableResult
    static func delete(_ account: String, service: String = service) -> Bool {
        KeychainService(name: service).delete(account)
    }

    static func deleteAll(service: String = service) throws(Failure) -> Int {
        try KeychainService(name: service).deleteAll()
    }
}

/// Who is showing OmniRoute numbers. The poller asks OmniRoute only while one of them is visible.
enum RouterViewer: Hashable {
    case panel, settings
}

@MainActor
final class RouterUsagePoller: ObservableObject {
    typealias Fetch = (URLRequest) async throws -> (Int, Data)

    static let urlKey = "omnirouteURL"
    static let savedKey = "omnirouteKeySaved"
    static let defaultURL = "http://localhost:20128"
    static let interval: TimeInterval = 60

    @Published private(set) var status: RouterUsageStatus = .notConfigured
    private(set) var inFlight: Task<Void, Never>?
    private(set) var viewers: Set<RouterViewer> = []

    private let defaults: UserDefaults
    private let readKey: (String) -> String?
    private let fetch: Fetch
    private let now: () -> Date
    private let onReport: (RouterReport?) -> Void
    private var roster: AccountRoster
    private var use: AccountUse
    private var key: String?
    private var lastAttempt: Date?
    private var generation = 0
    private var logGate = RouterLogGate()
    private var loggedShape = false
    private var timer: Timer?

    init(defaults: UserDefaults, readKey: @escaping (String) -> String? = { RouterKeychain.read($0) },
         fetch: @escaping Fetch = OmniRouteUsage.liveFetch, now: @escaping () -> Date = Date.init,
         onReport: @escaping (RouterReport?) -> Void) {
        self.defaults = defaults
        self.readKey = readKey
        self.fetch = fetch
        self.now = now
        self.onReport = onReport
        roster = AccountRoster(defaults: defaults)
        use = AccountUse(defaults: defaults)
    }

    var baseURL: String? { OmniRouteUsage.normalizedBase(defaults.string(forKey: Self.urlKey) ?? Self.defaultURL) }

    /// One fetch at launch, so the This Mac meter has numbers when the panel first opens.
    func start() { refresh() }

    /// A viewer appearing fetches unless the last attempt is under a minute old, then every minute until no viewer is left.
    func setVisible(_ viewer: RouterViewer, _ visible: Bool) {
        let wasWatched = !viewers.isEmpty
        if visible { viewers.insert(viewer) } else { viewers.remove(viewer) }
        guard viewers.isEmpty == wasWatched else { return }
        timer?.invalidate()
        timer = nil
        guard !viewers.isEmpty else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        if let lastAttempt, now().timeIntervalSince(lastAttempt) < Self.interval { return }
        refresh()
    }

    /// The URL changed. The cached key and the accounts seen belong to the old URL.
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
        forgetAccounts()
        refresh()
    }

    private func forgetAccounts() {
        roster = AccountRoster()
        roster.save(to: defaults)
        use = AccountUse()
        use.save(to: defaults)
    }

    private func finish(_ next: RouterUsageStatus, shape: String? = nil) {
        var next = next
        if case .ok(var report) = next {
            report.server = baseURL.map(OmniRouteUsage.hostLabel) ?? ""
            report = roster.record(report)
            for (id, windows) in use.record(report, kept: Set(roster.seen.map(\.id))) {
                let kind = report.accounts.first { $0.id == id }?.kind ?? "unknown"
                AppLog.write("usage used \(kind) \(windows.joined(separator: ","))")
            }
            report.lastUsed = use.lastUsed
            next = .ok(report)
            roster.save(to: defaults)
            use.save(to: defaults)
        }
        status = next
        if logGate.shouldLog(next.logLabel) { AppLog.write("router usage \(next.logLabel)") }
        switch next {
        case .ok(let report):
            if !loggedShape, let shape {
                loggedShape = true
                AppLog.write("router usage \(shape)")
            }
            onReport(report)
        case .notConfigured:
            onReport(nil)
        default:
            break
        }
    }
}
