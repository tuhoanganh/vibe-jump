import Foundation

enum HookRejection: Error, Equatable, Sendable {
    case unauthorized
    case notFound
    case methodNotAllowed
    case lengthRequired(String)
    case payloadTooLarge
    case badRequest(String)
    case requestTimeout

    var status: Int {
        switch self {
        case .unauthorized: 401
        case .notFound: 404
        case .methodNotAllowed: 405
        case .lengthRequired: 411
        case .payloadTooLarge: 413
        case .badRequest: 400
        case .requestTimeout: 408
        }
    }

    var reason: String {
        switch self {
        case .unauthorized: "unauthorized"
        case .notFound: "not found"
        case .methodNotAllowed: "method not allowed"
        case .lengthRequired(let why): why
        case .payloadTooLarge: "payload too large"
        case .badRequest(let why): why
        case .requestTimeout: "request timeout"
        }
    }
}

/// Who vouched for a request: the app's own token, or the token of a live tunnel to `host`.
enum HookOrigin: Equatable, Sendable {
    case local
    case tunnel(host: String)
}

enum HookGate {
    static let maxBody = 64 * 1024 * 1024
    static let maxStatuslineBody = 256 * 1024

    static func isStatusline(_ headers: [String: String]) -> Bool {
        headers["x-vj-kind"]?.trimmingCharacters(in: .whitespaces).lowercased() == "statusline"
    }

    /// `headers` keys are lowercased. Runs before the body is read, in this order: token, path, method.
    static func authorize(method: String, path: String, headers: [String: String], token: String,
                          tunnels: TunnelTokens) -> Result<HookOrigin, HookRejection> {
        let header = headers["authorization"] ?? ""
        let presented = header.lowercased().hasPrefix("bearer ") ? String(header.dropFirst(7)) : ""
        let origin: HookOrigin
        if constantTimeEquals(presented, token) {
            origin = .local
        } else if let host = tunnels.host(for: presented) {
            origin = .tunnel(host: host)
        } else {
            return .failure(.unauthorized)
        }
        if path != "/hook" { return .failure(.notFound) }
        if method != "POST" { return .failure(.methodNotAllowed) }
        return .success(origin)
    }

    static func contentLength(headers: [String: String], limit: Int = maxBody) -> Result<Int, HookRejection> {
        if headers["transfer-encoding"] != nil { return .failure(.lengthRequired("chunked bodies are not supported")) }
        guard let raw = headers["content-length"], let length = Int(raw.trimmingCharacters(in: .whitespaces)), length >= 0 else {
            return .failure(.lengthRequired("Content-Length required"))
        }
        return length > limit ? .failure(.payloadTooLarge) : .success(length)
    }

    /// A tunnel origin overrides any X-VJ-Host header: the host is the one whose tunnel carried the request.
    static func decode(headers: [String: String], body: Data, origin: HookOrigin = .local,
                       receivedAt: Date = Date()) -> Result<HookRequest, HookRejection> {
        do {
            let event = try HookEvent.decode(from: body)
            var source = HookSource(headers: headers)
            if case .tunnel(let host) = origin { source = HookSource(pane: source.pane, iterm: source.iterm, host: host) }
            return .success(HookRequest(source: source, event: event, receivedAt: receivedAt))
        } catch let error as HookDecodeError {
            return .failure(.badRequest(error.reason))
        } catch {
            return .failure(.badRequest("undecodable body"))
        }
    }

    /// The host is the one whose tunnel carried the request, else this Local Machine. nil when the body has neither valid rate limits nor session metadata.
    static func decodeStatusline(body: Data, origin: HookOrigin, receivedAt: Date = Date()) -> StatuslinePost? {
        let usage = UsageSnapshot.decode(body, at: receivedAt), meta = SessionMeta.decode(body)
        guard usage != nil || meta != nil else { return nil }
        if case .tunnel(let host) = origin { return StatuslinePost(host: host, usage: usage, meta: meta) }
        return StatuslinePost(host: SessionKey.local, usage: usage, meta: meta)
    }

    static func parse(method: String, path: String, headers: [String: String], body: Data, token: String,
                      tunnels: TunnelTokens = TunnelTokens(), receivedAt: Date = Date()) -> Result<HookRequest, HookRejection> {
        switch authorize(method: method, path: path, headers: headers, token: token, tunnels: tunnels) {
        case .failure(let rejection): return .failure(rejection)
        case .success(let origin): return decode(headers: headers, body: body, origin: origin, receivedAt: receivedAt)
        }
    }

    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        var diff = x.count ^ y.count
        for i in 0..<max(x.count, y.count) {
            diff |= Int(i < x.count ? x[i] : 0) ^ Int(i < y.count ? y[i] : 0)
        }
        return diff == 0
    }
}
