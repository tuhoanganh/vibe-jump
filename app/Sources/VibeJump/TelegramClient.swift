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
    case failed(code: Int?, description: String)

    /// The outcome for a log line: a status and an error code, never a description that could quote a message.
    var logName: String {
        switch self {
        case .ok: "ok"
        case .retryAfter(let seconds): "retry-after=\(seconds)"
        case .threadGone: "gone"
        case .notModified: "not-modified"
        case .unreachable: "unreachable"
        case .failed(let code, _): "failed=\(code.map(String.init) ?? "-")"
        }
    }
}

enum TelegramProbe {
    case reply([String: Any])
    case failure(TelegramResult)
}

struct TelegramCall: Equatable, Sendable {
    let method: String
    let body: Data

    /// Every text the bot sends or edits turns its link previews off, as on the Remote Machine.
    static func json(_ method: String, _ fields: [String: Any]) -> TelegramCall {
        var fields = fields
        if method == "sendMessage" || method == "editMessageText" {
            fields["link_preview_options"] = ["is_disabled": true]
        }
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

    func call(_ method: String, body: Data = Data("{}".utf8), sid: String? = nil,
              timeout: TimeInterval? = nil) async -> TelegramResult {
        await callDetailed(method, body: body, sid: sid, timeout: timeout).result
    }

    /// A call's result plus the message Telegram put outside the requested topic, so the caller can delete it.
    func callDetailed(_ method: String, body: Data = Data("{}".utf8), sid: String? = nil,
                      timeout: TimeInterval? = nil) async -> ParsedSend {
        let request = Self.request(base: base, token: token, method: method, body: body, timeout: timeout ?? self.timeout)
        do {
            let (status, data) = try await transport(request)
            var parsed = Self.parseDetailed(status: status, body: data, sentTo: Self.requestedThread(body))
            if let misroute = parsed.misroute, let sid {
                AppLog.write("tg topic misrouted \(sid) thread=\(misroute.thread)")
            }
            parsed.result = Self.guardEcho(parsed.result, token: token)
            return parsed
        } catch {
            return ParsedSend(result: .unreachable)
        }
    }

    /// A multipart upload, for setMyProfilePhoto. Fields are form values; one file part carries the MP4.
    /// The token stays in the request URL, as on every call, and never in the body or a log line.
    func callMultipart(_ method: String, fields: [String: String], fileField: String,
                       fileName: String, fileData: Data, contentType: String,
                       timeout: TimeInterval? = nil) async -> TelegramResult {
        let boundary = "vj-" + UUID().uuidString
        var body = Data()
        func put(_ text: String) { body.append(Data(text.utf8)) }
        for name in fields.keys.sorted() {
            put("--\(boundary)\r\n")
            put("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            put("\(fields[name] ?? "")\r\n")
        }
        put("--\(boundary)\r\n")
        put("Content-Disposition: form-data; name=\"\(fileField)\"; filename=\"\(fileName)\"\r\n")
        put("Content-Type: \(contentType)\r\n\r\n")
        body.append(fileData)
        put("\r\n--\(boundary)--\r\n")
        var request = URLRequest(url: base.appendingPathComponent("bot\(token)").appendingPathComponent(method),
                                 cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: timeout ?? self.timeout)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        do {
            let (status, data) = try await transport(request)
            return Self.guardEcho(Self.parse(status: status, body: data), token: token)
        } catch {
            return .unreachable
        }
    }

    func raw(_ method: String, body: Data = Data("{}".utf8),
             timeout: TimeInterval? = nil) async -> (status: Int, data: Data)? {        let request = Self.request(base: base, token: token, method: method, body: body,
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
        if case .failed(let code, let description) = result, description.contains(token) {
            return .failed(code: code, description: "refused")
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

    static func parse(status: Int, body: Data, sentTo thread: Int? = nil) -> TelegramResult {
        parseDetailed(status: status, body: body, sentTo: thread).result
    }

    /// A message Telegram accepted for a topic but put somewhere else, usually General.
    struct Misroute: Equatable, Sendable {
        let thread: Int
        let messageId: Int
    }

    /// A send's parsed result plus where Telegram put the message when it was not the requested topic.
    struct ParsedSend: Sendable {
        var result: TelegramResult
        var misroute: Misroute? = nil
    }

    /// A send that carried `message_thread_id` must come back as a message in that topic. A message
    /// with no thread id, a different one, or no `is_topic_message` landed somewhere else, so it is
    /// treated as a gone topic even though Telegram answered 200.
    static func parseDetailed(status: Int, body: Data, sentTo thread: Int? = nil) -> ParsedSend {
        guard let root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return ParsedSend(result: .failed(code: nil, description: "unreadable response"))
        }
        let description = root["description"] as? String
        if status == 429 {
            let retry = (root["parameters"] as? [String: Any])?["retry_after"] as? NSNumber
            return ParsedSend(result: .retryAfter(seconds: max(1, retry?.intValue ?? 30)))
        }
        if root["ok"] as? Bool == true {
            let result = root["result"] as? [String: Any]
            let messageId = result?["message_id"] as? Int
            let threadId = result?["message_thread_id"] as? Int
            if let thread, let messageId,
               (threadId != thread || result?["is_topic_message"] as? Bool != true) {
                return ParsedSend(result: .threadGone, misroute: Misroute(thread: thread, messageId: messageId))
            }
            return ParsedSend(result: .ok(TelegramReply(messageId: messageId, threadId: threadId)))
        }
        let lowered = description?.lowercased() ?? ""
        if lowered.contains("message thread not found") || lowered.contains("topic_id_invalid") {
            return ParsedSend(result: .threadGone)
        }
        if lowered.contains("message is not modified") || lowered.contains("topic_not_modified") {
            return ParsedSend(result: .notModified)
        }
        return ParsedSend(result: .failed(code: root["error_code"] as? Int ?? status,
                                          description: description ?? "HTTP \(status)"))
    }

    static func requestedThread(_ body: Data) -> Int? {
        ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["message_thread_id"] as? Int
    }

    static func requestedChat(_ body: Data) -> Int64? {
        (((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["chat_id"] as? NSNumber)?.int64Value
    }

    /// Calls share a keep-alive session, so only the first pays the TCP and TLS handshake to the Bot
    /// API, about 0.4 s. getUpdates has its own, so a 50 s long poll never holds a connection a send needs.
    private static let sendSession = session()
    private static let pollSession = session()

    private static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }

    static func liveTransport(_ request: URLRequest) async throws -> (Int, Data) {
        let session = request.url?.lastPathComponent == "getUpdates" ? pollSession : sendSession
        let (data, response) = try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
            group.addTask { try await session.data(for: request) }
            // The request's timeout bounds the whole call, not only a stall between packets.
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0, request.timeoutInterval) * 1_000_000_000))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw URLError(.unknown) }
            return first
        }
        guard let http = response as? HTTPURLResponse, data.count <= maxBody else { throw URLError(.badServerResponse) }
        return (http.statusCode, data)
    }
}
