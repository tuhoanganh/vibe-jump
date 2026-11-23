import Foundation
import Security

enum RouterUsageStatus: Equatable {
    case notConfigured
    case checking
    case ok(HostUsage)
    case noClaudeData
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
        case .noClaudeData: "no-claude-data"
        case .keyRejected: "key-rejected"
        case .usageNotAllowed: "usage-not-allowed"
        case .unreachable: "unreachable"
        case .badResponse(let code): "bad-response-\(code)"
        }
    }

    var message: String {
        switch self {
        case .notConfigured: "Not set up. Save an API key to show the Claude plan limits for This Mac."
        case .checking: "Checking…"
        case .ok(let usage): "Connected. \(UsageMeter.text(usage, now: Date()) ?? "No Claude limit window is active.")"
        case .noClaudeData: "Connected, but OmniRoute has no Claude quota yet. It appears after a Claude request goes through it."
        case .keyRejected: "OmniRoute rejected this key. Save a valid key."
        case .usageNotAllowed: "This key is missing \"allow usage command\". Turn it on in OmniRoute's API key manager."
        case .unreachable: "Can't reach OmniRoute at this URL."
        case .badResponse(let code): "OmniRoute sent an unexpected response (HTTP \(code))."
        }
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
    private static let fiveHourLabel = "session (5h)"
    private static let sevenDayLabel = "weekly (7d)"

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
            let five = window(reply.quotas[fiveHourLabel]), seven = window(reply.quotas[sevenDayLabel])
            guard five != nil || seven != nil else { return .noClaudeData }
            return .ok(HostUsage(fiveHour: five, sevenDay: seven, receivedAt: now))
        default: return .badResponse(httpStatus)
        }
    }

    /// Label names and counts only, so the first live fetch can confirm the shape without logging a value.
    static func shape(of body: Data) -> String? {
        Reply(body).map { "keys=\($0.quotas.keys.sorted().joined(separator: ",")) claude=\($0.claude) providers=\($0.providers)" }
    }

    private struct Reply {
        let providers: Int
        let claude: Int
        let quotas: [String: JSONValue]

        init?(_ body: Data) {
            guard case .object(let top)? = try? JSONDecoder().decode(JSONValue.self, from: body), case .bool(true)? = top["allowed"] else { return nil }
            func claude(_ value: JSONValue?) -> [String: JSONValue]? {
                guard case .object(let fields)? = value, case .string("claude")? = fields["provider"] else { return nil }
                return fields
            }
            var listed: [JSONValue] = []
            if case .array(let all)? = top["providers"] { listed = all }
            let claudeListed = listed.compactMap(claude)
            let single = claude(top["provider"])
            let chosen = single ?? claudeListed.first
            providers = listed.count
            self.claude = claudeListed.isEmpty && single != nil ? 1 : claudeListed.count
            if case .object(let found)? = chosen?["quotas"] { quotas = found } else { quotas = [:] }
        }
    }

    private static func window(_ value: JSONValue?) -> UsageWindow? {
        guard case .object(let fields)? = value else { return nil }
        let used: Double
        if case .number(let left)? = fields["remainingPercentage"], left.isFinite { used = 100 - left }
        else if case .number(let spent)? = fields["used"], spent.isFinite { used = spent }
        else { return nil }
        var resets: Date?
        if case .string(let text)? = fields["resetAt"] { resets = date(text) }
        return UsageWindow(usedPercent: min(100, max(0, used)), resetsAt: resets)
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
    private let onUsage: (HostUsage) -> Void
    private var key: String?
    private var lastAttempt: Date?
    private var generation = 0
    private var logGate = RouterLogGate()
    private var loggedShape = false
    private var timer: Timer?

    init(defaults: UserDefaults, readKey: @escaping (String) -> String? = { RouterKeychain.read($0) },
         fetch: @escaping Fetch = OmniRouteUsage.liveFetch, now: @escaping () -> Date = Date.init,
         onUsage: @escaping (HostUsage) -> Void) {
        self.defaults = defaults
        self.readKey = readKey
        self.fetch = fetch
        self.now = now
        self.onUsage = onUsage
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
        guard case .ok(let usage) = next else { return }
        if !loggedShape, let shape {
            loggedShape = true
            AppLog.write("router usage \(shape)")
        }
        onUsage(usage)
    }
}
