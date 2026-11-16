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

enum HookGate {
    static let maxBody = 64 * 1024 * 1024

    /// `headers` keys are lowercased. Runs before the body is read, in this order: token, path, method.
    static func authorize(method: String, path: String, headers: [String: String], token: String) -> HookRejection? {
        let header = headers["authorization"] ?? ""
        let presented = header.lowercased().hasPrefix("bearer ") ? String(header.dropFirst(7)) : ""
        if !constantTimeEquals(presented, token) { return .unauthorized }
        if path != "/hook" { return .notFound }
        if method != "POST" { return .methodNotAllowed }
        return nil
    }

    static func contentLength(headers: [String: String]) -> Result<Int, HookRejection> {
        if headers["transfer-encoding"] != nil { return .failure(.lengthRequired("chunked bodies are not supported")) }
        guard let raw = headers["content-length"], let length = Int(raw.trimmingCharacters(in: .whitespaces)), length >= 0 else {
            return .failure(.lengthRequired("Content-Length required"))
        }
        return length > maxBody ? .failure(.payloadTooLarge) : .success(length)
    }

    static func decode(headers: [String: String], body: Data, receivedAt: Date = Date()) -> Result<HookRequest, HookRejection> {
        do {
            let event = try HookEvent.decode(from: body)
            return .success(HookRequest(source: HookSource(headers: headers), event: event, receivedAt: receivedAt))
        } catch let error as HookDecodeError {
            return .failure(.badRequest(error.reason))
        } catch {
            return .failure(.badRequest("undecodable body"))
        }
    }

    static func parse(method: String, path: String, headers: [String: String], body: Data, token: String,
                      receivedAt: Date = Date()) -> Result<HookRequest, HookRejection> {
        if let rejection = authorize(method: method, path: path, headers: headers, token: token) { return .failure(rejection) }
        return decode(headers: headers, body: body, receivedAt: receivedAt)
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
