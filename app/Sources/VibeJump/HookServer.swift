import CFNetwork
import Foundation
import Network

enum HookReply: Sendable {
    case empty
    case json(Data)
}

typealias HookHandler = @Sendable (HookRequest) async -> HookReply
typealias StatuslineHandler = @Sendable (_ usage: HostUsage, _ host: String) async -> Void
typealias HookRejectHandler = @Sendable (HookRejection, _ method: String, _ path: String) -> Void

enum HookServerState: Equatable, Sendable {
    case starting
    case listening(UInt16)
    case failed(String)
}

private let maxHead = 64 * 1024
private let statusText = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 404: "Not Found", 405: "Method Not Allowed",
                          408: "Request Timeout", 411: "Length Required", 413: "Payload Too Large"]

final class HookServer: @unchecked Sendable {
    private let config: HookServerConfig
    private let tunnels: TunnelTokens
    private let handler: HookHandler
    private let statusline: StatuslineHandler
    private let onReject: HookRejectHandler
    private let onState: @Sendable (HookServerState) -> Void
    private let readDeadline: TimeInterval
    private let queue = DispatchQueue(label: "vibejump.hook-server")
    private let lock = NSLock()
    private var listener: NWListener?
    private var tasks: [UUID: Task<Void, Never>] = [:]

    init(config: HookServerConfig, tunnels: TunnelTokens, handler: @escaping HookHandler,
         statusline: @escaping StatuslineHandler = { _, _ in }, onReject: @escaping HookRejectHandler,
         onState: @escaping @Sendable (HookServerState) -> Void, readDeadline: TimeInterval = 10) {
        self.readDeadline = readDeadline
        self.config = config
        self.tunnels = tunnels
        self.handler = handler
        self.statusline = statusline
        self.onReject = onReject
        self.onState = onState
    }

    func start() {
        onState(.starting)
        let port = config.port
        do {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
            let listener = try NWListener(using: params)
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    AppLog.write("hook server listening on 127.0.0.1:\(port)")
                    self?.onState(.listening(port))
                case .failed(let error):
                    AppLog.write("hook server failed on port \(port): \(error)")
                    self?.onState(.failed("\(error)"))
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            lock.withLock { self.listener = listener }
            listener.start(queue: queue)
        } catch {
            AppLog.write("hook server failed on port \(port): \(error)")
            onState(.failed("\(error)"))
        }
    }

    func stop() {
        let (listener, running) = lock.withLock { () -> (NWListener?, [Task<Void, Never>]) in
            defer { self.listener = nil; tasks.removeAll() }
            return (self.listener, Array(tasks.values))
        }
        listener?.cancel()
        running.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        let id = UUID()
        lock.withLock {
            tasks[id] = Task { [self] in
                await serve(connection, id: id)
                lock.withLock { _ = tasks.removeValue(forKey: id) }
            }
        }
    }

    private func serve(_ connection: NWConnection, id: UUID) async {
        connection.start(queue: queue)
        let deadline = RequestDeadline(seconds: readDeadline) { connection.cancel() }
        var method = "?", path = "?"
        do {
            let head = try await readHead(connection)
            (method, path) = (head.method, head.path)
            let origin = try HookGate.authorize(method: method, path: path, headers: head.headers,
                                                token: config.token, tunnels: tunnels).get()
            let isStatusline = HookGate.isStatusline(head.headers)
            let length = try HookGate.contentLength(headers: head.headers, limit: isStatusline ? HookGate.maxStatuslineBody : HookGate.maxBody).get()
            let body = try await readBody(connection, already: head.body, length: length)
            deadline.cancel()
            if isStatusline {
                if let (host, usage) = HookGate.decodeStatusline(body: body, origin: origin) { await statusline(usage, host) }
                await respond(connection, status: 200, body: Data())
                return
            }
            let request = try HookGate.decode(headers: head.headers, body: body, origin: origin).get()
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
                guard let self else { return }
                lock.withLock { self.tasks[id] }?.cancel()
            }
            let reply = await handler(request)
            if Task.isCancelled { connection.cancel(); return }
            switch reply {
            case .empty: await respond(connection, status: 200, body: Data())
            case .json(let data): await respond(connection, status: 200, body: data, contentType: "application/json")
            }
        } catch {
            if deadline.fired {
                // The deadline cancelled the connection, so any thrown error (e.g. "closed mid-head") is a symptom of the timeout.
                onReject(.requestTimeout, method, path)
                connection.cancel()
            } else if let rejection = error as? HookRejection {
                deadline.cancel()
                onReject(rejection, method, path)
                await respond(connection, status: rejection.status, body: Data(rejection.reason.utf8), contentType: "text/plain")
            } else {
                connection.cancel()
            }
        }
    }

    private struct Head {
        let method: String, path: String, headers: [String: String], body: Data
    }

    private func readHead(_ connection: NWConnection) async throws -> Head {
        let message = CFHTTPMessageCreateEmpty(nil, true).takeRetainedValue()
        var received = 0
        while !CFHTTPMessageIsHeaderComplete(message) {
            guard let chunk = try await connection.receiveChunk(max: 16 * 1024) else { throw HookRejection.badRequest("connection closed mid-head") }
            received += chunk.count
            let appended = chunk.withUnsafeBytes { raw in
                CFHTTPMessageAppendBytes(message, raw.bindMemory(to: UInt8.self).baseAddress!, chunk.count)
            }
            if !appended { throw HookRejection.badRequest("malformed request") }
            if received > maxHead && !CFHTTPMessageIsHeaderComplete(message) { throw HookRejection.badRequest("request head too large") }
        }
        guard let method = CFHTTPMessageCopyRequestMethod(message)?.takeRetainedValue() as String?,
              let url = CFHTTPMessageCopyRequestURL(message)?.takeRetainedValue() as URL?,
              let fields = CFHTTPMessageCopyAllHeaderFields(message)?.takeRetainedValue() as? [String: String]
        else { throw HookRejection.badRequest("malformed request") }
        let headers = Dictionary(fields.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        let body = CFHTTPMessageCopyBody(message)?.takeRetainedValue() as Data? ?? Data()
        return Head(method: method, path: url.path, headers: headers, body: body)
    }

    private func readBody(_ connection: NWConnection, already: Data, length: Int) async throws -> Data {
        var body = Data(already.prefix(length))
        while body.count < length {
            guard let chunk = try await connection.receiveChunk(max: min(length - body.count, 1 << 20)) else {
                throw HookRejection.badRequest("body shorter than Content-Length")
            }
            body.append(chunk)
        }
        return body
    }

    private func respond(_ connection: NWConnection, status: Int, body: Data, contentType: String? = nil) async {
        var head = "HTTP/1.1 \(status) \(statusText[status] ?? "Status")\r\n"
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n"
        if let contentType, !body.isEmpty { head += "Content-Type: \(contentType)\r\n" }
        head += "\r\n"
        await connection.sendAndClose(Data(head.utf8) + body)
    }
}

private final class RequestDeadline: @unchecked Sendable {
    private let lock = NSLock()
    private var didFire = false
    private var item: DispatchWorkItem?

    init(seconds: TimeInterval, onFire: @escaping @Sendable () -> Void) {
        let item = DispatchWorkItem { [self] in
            lock.withLock { didFire = true }
            onFire()
        }
        self.item = item
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: item)
    }

    var fired: Bool { lock.withLock { didFire } }
    func cancel() { item?.cancel() }
}

private extension NWConnection {
    /// nil means the peer closed the connection.
    func receiveChunk(max: Int) async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, !data.isEmpty { continuation.resume(returning: data) }
                else { continuation.resume(returning: nil) }
            }
        }
    }

    func sendAndClose(_ data: Data) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [self] _ in
                cancel()
                continuation.resume()
            })
        }
    }
}
