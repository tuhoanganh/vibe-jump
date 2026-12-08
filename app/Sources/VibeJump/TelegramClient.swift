import Foundation

struct TelegramReply: Equatable, Sendable {
    var messageId: Int?
    var threadId: Int?
}

enum TelegramResult: Equatable, Sendable {
    case ok(TelegramReply)
    case retryAfter(seconds: Int)
    case threadGone
    case notModified
    case unreachable
    case failed(description: String)
}

enum TelegramProbe {
    case reply([String: Any])
    case failure(TelegramResult)
}

struct TelegramCall: Equatable, Sendable {
    let method: String
    let body: Data

    static func json(_ method: String, _ fields: [String: Any]) -> TelegramCall {
        let body = (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])) ?? Data("{}".utf8)
        return TelegramCall(method: method, body: body)
    }

    private init(method: String, body: Data) {
        self.method = method
        self.body = body
    }
}

enum TelegramAPI {
    static let defaultBase = "https://api.telegram.org"

    /// A test instance moves its base URL with VIBE_JUMP_TG_API, so a stray variable can never send the real token elsewhere.
    static func baseURL(setting: String?, environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let isTest = environment["VIBE_JUMP_SUPPORT_DIR"].map { !$0.isEmpty } ?? false
        let text = (isTest ? environment["VIBE_JUMP_TG_API"] : nil) ?? setting ?? defaultBase
        var base = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: base), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host?.isEmpty == false else { return nil }
        return url
    }
}

struct TelegramClient: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Int, Data)

    static let defaultTimeout: TimeInterval = 10
    private static let maxBody = 2_000_000

    let base: URL
    let timeout: TimeInterval
    private let token: String
    private let transport: Transport

    init(base: URL, token: String, timeout: TimeInterval = TelegramClient.defaultTimeout,
         transport: @escaping Transport = { request in try await TelegramClient.liveTransport(request) }) {
        self.base = base
        self.token = token
        self.timeout = timeout
        self.transport = transport
    }

    func call(_ method: String, body: Data = Data("{}".utf8), timeout: TimeInterval? = nil) async -> TelegramResult {
        let request = Self.request(base: base, token: token, method: method, body: body, timeout: timeout ?? self.timeout)
        do {
            let (status, data) = try await transport(request)
            return Self.guardEcho(Self.parse(status: status, body: data), token: token)
        } catch {
            return .unreachable
        }
    }

    func raw(_ method: String, body: Data = Data("{}".utf8),
             timeout: TimeInterval? = nil) async -> (status: Int, data: Data)? {
        let request = Self.request(base: base, token: token, method: method, body: body,
                                   timeout: timeout ?? self.timeout)
        do {
            return try await transport(request)
        } catch {
            return nil
        }
    }

    /// A call whose result object the caller reads, for getMe, getChat, and getChatMember.
    func reply(_ method: String, body: Data = Data("{}".utf8), timeout: TimeInterval? = nil) async -> TelegramProbe {
        let request = Self.request(base: base, token: token, method: method, body: body, timeout: timeout ?? self.timeout)
        do {
            let (status, data) = try await transport(request)
            if status == 200, let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               root["ok"] as? Bool == true, let result = root["result"] as? [String: Any] {
                return .reply(result)
            }
            return .failure(Self.guardEcho(Self.parse(status: status, body: data), token: token))
        } catch {
            return .failure(.unreachable)
        }
    }

    private static func guardEcho(_ result: TelegramResult, token: String) -> TelegramResult {
        if case .failed(let description) = result, description.contains(token) {
            return .failed(description: "refused")
        }
        return result
    }

    static func request(base: URL, token: String, method: String, body: Data, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent("bot\(token)").appendingPathComponent(method),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    static func parse(status: Int, body: Data) -> TelegramResult {
        guard let root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return .failed(description: "unreadable response")
        }
        let description = root["description"] as? String
        if status == 429 {
            let retry = (root["parameters"] as? [String: Any])?["retry_after"] as? NSNumber
            return .retryAfter(seconds: max(1, retry?.intValue ?? 30))
        }
        if root["ok"] as? Bool == true {
            let result = root["result"] as? [String: Any]
            return .ok(TelegramReply(
                messageId: result?["message_id"] as? Int,
                threadId: result?["message_thread_id"] as? Int))
        }
        if description?.contains("message thread not found") == true { return .threadGone }
        if description?.contains("message is not modified") == true { return .notModified }
        return .failed(description: description ?? "HTTP \(status)")
    }

    static func liveTransport(_ request: URLRequest) async throws -> (Int, Data) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = request.timeoutInterval
        config.timeoutIntervalForResource = request.timeoutInterval
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, data.count <= maxBody else { throw URLError(.badServerResponse) }
        return (http.statusCode, data)
    }
}
