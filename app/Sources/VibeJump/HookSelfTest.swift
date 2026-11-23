import Foundation

private struct Fixture {
    let name: String
    let method: String
    let path: String
    let headers: [String: String]
    let body: [String: Any]

    var bodyData: Data { (try? JSONSerialization.data(withJSONObject: body)) ?? Data() }
}

extension SelfTest {
    private static let token = "selftest-token"

    static func checkHooks(samplesDir: URL) async {
        let fixtures = loadFixtures(samplesDir)
        checkFixtureDecoding(fixtures)
        checkKnownFixtures(fixtures)
        checkPureRejections()
        await checkLiveServer(fixtures)
        await checkHeldReply(fixtures)
        await checkReadDeadline()
        checkConfig()
        await checkAppLogAppends()
    }

    private static func loadFixtures(_ dir: URL) -> [Fixture] {
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".json") }.sorted()
        return files.compactMap { file in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(file)),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = root["method"] as? String, let path = root["path"] as? String,
                  let headers = root["headers"] as? [String: String], let body = root["body"] as? [String: Any]
            else { return nil }
            return Fixture(name: String(file.dropLast(".json".count)), method: method, path: path, headers: headers, body: body)
        }
    }

    private static func parse(_ f: Fixture) -> HookRequest? {
        var headers = f.headers
        headers["authorization"] = "Bearer \(token)"
        if case .success(let request) = HookGate.parse(method: f.method, path: f.path, headers: headers, body: f.bodyData, token: token) { return request }
        return nil
    }

    private static func checkFixtureDecoding(_ fixtures: [Fixture]) {
        let decoded = fixtures.filter { f in parse(f)?.event.kind.name == f.body["hook_event_name"] as? String }.count
        print("hook samples decoded \(decoded)/\(fixtures.count)")
        check("every hook sample decodes to its event kind", !fixtures.isEmpty && decoded == fixtures.count)
    }

    private static func checkKnownFixtures(_ fixtures: [Fixture]) {
        func request(_ name: String) -> HookRequest? { fixtures.first { $0.name == name }.flatMap(parse) }

        if case .stop(let message)? = request("local-005-Stop")?.event.kind { check("Stop carries last assistant message", message == "PONG-A", "\(String(describing: message))") }
        else { check("Stop carries last assistant message", false) }

        for (name, expected) in [("local-run1-004-Notification", "permission_prompt"), ("local-run2-005-Notification", "idle_prompt")] {
            if case .notification(_, let type)? = request(name)?.event.kind { check("\(name) type", type == expected, type) }
            else { check("\(name) type", false) }
        }

        if case .permissionRequest(let call, _)? = request("s04-ask-perm-003-PermissionRequest")?.event.kind {
            var hasQuestions = false
            if case .object(let input) = call.input, case .array? = input["questions"] { hasQuestions = true }
            check("AskUserQuestion permission request has questions and no tool_use_id", call.name == "AskUserQuestion" && hasQuestions && call.useId == nil)
        } else { check("AskUserQuestion permission request has questions and no tool_use_id", false) }

        let remote = request("remote-008-PermissionRequest")?.source
        check("remote source comes from X-VJ headers", remote == HookSource(pane: "%2", iterm: nil, host: "user@192.0.2.10"), "\(String(describing: remote))")
        let local = request("local-005-Stop")?.source
        check("local source has an iTerm id and no pane", local?.pane == nil && local?.iterm?.hasPrefix("w0t1p0:") == true, "\(String(describing: local))")

        if case .sessionEnd(let reason)? = request("remote-011-SessionEnd")?.event.kind { check("SessionEnd reason", reason == "prompt_input_exit", reason) }
        else { check("SessionEnd reason", false) }

        let pre = request("doc-s21-001-PreCompact"), post = request("doc-s21-002-PostCompact"), failure = request("doc-s21-003-StopFailure")
        check("PreCompact parses its trigger", pre?.event.kind == .preCompact(trigger: "manual"), "\(String(describing: pre?.event.kind))")
        check("PostCompact parses its trigger", post?.event.kind == .postCompact(trigger: "auto"), "\(String(describing: post?.event.kind))")
        check("StopFailure parses its error", failure?.event.kind == .stopFailure(error: "rate_limit"), "\(String(describing: failure?.event.kind))")
        let kept = [pre, post, failure].compactMap { $0.map { "\($0)" } }.joined()
        check("compaction and failure events keep no summary, instructions or message text",
              kept.count > 0 && !["SECRET-SUMMARY", "SECRET-INSTRUCTIONS", "SECRET-DETAILS", "SECRET-LAST"].contains { kept.contains($0) })
        check("compaction and failure events log only their trigger or error",
              [pre, post, failure].map { $0?.event.kind.summary } == ["manual", "auto", "rate_limit"])
    }

    private static func checkPureRejections() {
        func decode(_ json: String) -> Result<HookRequest, HookRejection> {
            HookGate.decode(headers: [:], body: Data(json.utf8))
        }
        let common = "\"session_id\":\"s\",\"cwd\":\"/\",\"transcript_path\":\"/t\""
        if case .success(let request) = decode("{\(common),\"hook_event_name\":\"FutureThing\",\"extra\":1}") {
            check("unknown event name decodes to .unrecognized", request.event.kind == .unrecognized(name: "FutureThing"))
        } else { check("unknown event name decodes to .unrecognized", false) }
        let missing = decode("{\"cwd\":\"/\",\"transcript_path\":\"/t\",\"hook_event_name\":\"Stop\"}")
        if case .failure(let rejection) = missing { check("missing session_id is a 400", rejection.status == 400, "\(rejection)") }
        else { check("missing session_id is a 400", false) }
        check("chunked body is refused with 411", HookGate.contentLength(headers: ["transfer-encoding": "chunked"]) == .failure(.lengthRequired("chunked bodies are not supported")))
        check("oversized Content-Length is refused with 413", HookGate.contentLength(headers: ["content-length": String(HookGate.maxBody + 1)]) == .failure(.payloadTooLarge))
        checkGateOrigins()
        check("constant-time compare distinguishes lengths", !HookGate.constantTimeEquals("abc", "abcd") && HookGate.constantTimeEquals("abc", "abc"))
    }

    private static func checkGateOrigins() {
        let tunnels = TunnelTokens()
        func authorize(_ token: String, tunnels: TunnelTokens) -> Result<HookOrigin, HookRejection> {
            HookGate.authorize(method: "POST", path: "/hook", headers: ["authorization": "Bearer \(token)"], token: "app-token", tunnels: tunnels)
        }
        check("with no tunnel tokens, an unknown token is unauthorized", authorize("nope", tunnels: tunnels) == .failure(.unauthorized))
        check("the app's own token is a local origin", authorize("app-token", tunnels: tunnels) == .success(.local))
        let issued = tunnels.issue(for: "up@192.0.2.21") ?? ""
        check("a live tunnel token names its host", authorize(issued, tunnels: tunnels) == .success(.tunnel(host: "up@192.0.2.21")))
        check("an unknown token is unauthorized while tunnels are live", authorize("nope", tunnels: tunnels) == .failure(.unauthorized))
        tunnels.revoke("up@192.0.2.21")
        check("a revoked tunnel token is unauthorized", authorize(issued, tunnels: tunnels) == .failure(.unauthorized))
        let first = tunnels.issue(for: "a@192.0.2.1") ?? "", second = tunnels.issue(for: "a@192.0.2.1") ?? ""
        check("reissuing replaces the host's token", first != second && authorize(first, tunnels: tunnels) == .failure(.unauthorized)
              && authorize(second, tunnels: tunnels) == .success(.tunnel(host: "a@192.0.2.1")))
        tunnels.revokeAll()
        check("revokeAll leaves no token accepted", tunnels.isEmpty && authorize(second, tunnels: tunnels) == .failure(.unauthorized))
        let body = Data("{\"session_id\":\"s\",\"cwd\":\"/\",\"transcript_path\":\"/t\",\"hook_event_name\":\"Stop\"}".utf8)
        let headers = ["x-vj-host": "someone-else", "x-vj-pane": "%1"]
        if case .success(let tunneled) = HookGate.decode(headers: headers, body: body, origin: .tunnel(host: "up@192.0.2.21")),
           case .success(let local) = HookGate.decode(headers: headers, body: body) {
            check("a tunnel origin overrides X-VJ-Host and keeps the pane", tunneled.source == HookSource(pane: "%1", iterm: nil, host: "up@192.0.2.21"), "\(tunneled.source)")
            check("a local origin keeps X-VJ-Host", local.source == HookSource(pane: "%1", iterm: nil, host: "someone-else"), "\(local.source)")
        } else { check("origin-aware decode", false) }
    }

    static func tempDir() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vj-selftest-hooks-\(getpid())-\(UUID().uuidString.prefix(6))")
    }

    static func send(_ method: String, _ path: String, port: UInt16, token: String?, body: Data?,
                     headers: [String: String] = [:]) async -> (status: Int, body: Data, elapsed: TimeInterval)? {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let start = Date()
        guard let (data, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse else { return nil }
        return (http.statusCode, data, Date().timeIntervalSince(start))
    }

    static func waitFor(seconds: Double = 2, _ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<Int(seconds * 20) {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    static func startServer(dir: URL, log: HookEventLog, handler: @escaping HookHandler, statusline: @escaping StatuslineHandler = { _ in },
                            readDeadline: TimeInterval = 10, tunnels: TunnelTokens = TunnelTokens()) async -> (HookServer, HookServerConfig)? {
        guard let config = try? HookServerConfig.loadOrCreate(in: dir) else { return nil }
        let server = HookServer(config: config, tunnels: tunnels, handler: handler, statusline: statusline,
                                onReject: { rejection, method, path in Task { @MainActor in log.record(rejection: rejection, method: method, path: path) } },
                                onState: { state in Task { @MainActor in log.serverState = state } }, readDeadline: readDeadline)
        server.start()
        guard await waitFor({ log.serverState == .listening(config.port) }) else { server.stop(); return nil }
        return (server, config)
    }

    private static func checkLiveServer(_ fixtures: [Fixture]) async {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = HookEventLog()
        guard let fixture = fixtures.first,
              let (server, config) = await startServer(dir: dir, log: log, handler: { request in
                  await MainActor.run { log.record(request) }
                  return .empty
              })
        else { check("live hook server starts on a loopback port", false); return }
        defer { server.stop() }
        check("live hook server starts on a loopback port", true)

        let port = config.port, good = config.token
        let ok = await send("POST", "/hook", port: port, token: good, body: fixture.bodyData)
        check("authorized POST /hook answers 200 with an empty body", ok?.status == 200 && ok?.body.isEmpty == true, "\(String(describing: ok?.status))")
        let logged = await waitFor { log.entries.contains { if case .accepted(let r) = $0.outcome { return r.event.sessionId == fixture.body["session_id"] as? String } else { return false } } }
        check("accepted request reaches the event log", logged)

        let rejected: [(String, String, String, String?, Data?, Int)] = [
            ("no Authorization", "POST", "/hook", nil, fixture.bodyData, 401),
            ("wrong token", "POST", "/hook", "wrong", fixture.bodyData, 401),
            ("GET /hook", "GET", "/hook", good, nil, 405),
            ("POST /other", "POST", "/other", good, fixture.bodyData, 404),
            ("malformed JSON", "POST", "/hook", good, Data("{nope".utf8), 400),
        ]
        for (label, method, path, token, body, status) in rejected {
            let before = log.entries.count
            let response = await send(method, path, port: port, token: token, body: body)
            check("\(label) answers \(status)", response?.status == status, "\(String(describing: response?.status))")
            let reached = await waitFor { log.entries.count == before + 1 }
            var statusLogged = false
            if reached, case .rejected(let rejection, _, _, _) = log.entries[0].outcome { statusLogged = rejection.status == status }
            check("\(label) rejection reaches the event log", statusLogged)
        }
    }

    private static func checkHeldReply(_ fixtures: [Fixture]) async {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = HookEventLog()
        let held = Data("{\"held\":true}".utf8)
        guard let fixture = fixtures.first,
              let (server, config) = await startServer(dir: dir, log: log, handler: { request in
                  guard request.event.sessionId == "slow-session" else { return .empty }
                  try? await Task.sleep(for: .milliseconds(300))
                  return .json(held)
              })
        else { check("held-reply server starts", false); return }
        defer { server.stop() }

        func body(session: String) -> Data {
            var object = fixture.body
            object["session_id"] = session
            return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        }
        let (slowBody, fastBody) = (body(session: "slow-session"), body(session: "fast-session"))
        async let slow = send("POST", "/hook", port: config.port, token: config.token, body: slowBody)
        try? await Task.sleep(for: .milliseconds(80))
        let fast = await send("POST", "/hook", port: config.port, token: config.token, body: fastBody)
        let slowResult = await slow
        check("held reply returns the handler's exact body after the hold", slowResult?.body == held && (slowResult?.elapsed ?? 0) >= 0.3, "\(String(describing: slowResult?.elapsed))")
        check("a second request completes while the first is held", fast?.status == 200 && (fast?.elapsed ?? 9) < 0.25, "\(String(describing: fast?.elapsed))")
    }

    private static func checkReadDeadline() async {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = HookEventLog()
        guard let (server, config) = await startServer(dir: dir, log: log, handler: { _ in .empty }, readDeadline: 0.3)
        else { check("read-deadline server starts", false); return }
        defer { server.stop() }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = config.port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        let partialHead = Array("POST /hook HTTP/1.1\r\nHost: x\r\n".utf8)
        guard connected == 0, write(fd, partialHead, partialHead.count) == partialHead.count else {
            check("stalled partial head: client connects", false); return
        }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let start = Date()
        var byte: UInt8 = 0
        let received = read(fd, &byte, 1)
        let elapsed = Date().timeIntervalSince(start)
        check("stalled partial head is closed by the server within the deadline", received == 0 && elapsed < 2, "read=\(received) after \(elapsed)s")

        _ = await waitFor { !log.entries.isEmpty }
        try? await Task.sleep(for: .milliseconds(200))
        let timeouts = log.entries.filter { if case .rejected(.requestTimeout, _, _, _) = $0.outcome { true } else { false } }.count
        check("stalled partial head logs exactly one 408 and no 400", log.entries.count == 1 && timeouts == 1, "\(log.entries.count) entries, \(timeouts) timeouts")
    }

    private static func checkConfig() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let first = try? HookServerConfig.loadOrCreate(in: dir), let second = try? HookServerConfig.loadOrCreate(in: dir) else {
            check("config loads", false); return
        }
        check("second load reuses the stored port and token", first == second && (30000...39999).contains(first.port) && first.token.count == 64)
        let file = dir.appendingPathComponent(HookServerConfig.fileName).path
        func mode(_ path: String) -> Int? { (try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions] as? Int }
        check("config file is 0600 and its directory 0700", mode(file) == 0o600 && mode(dir.path) == 0o700, "\(String(describing: mode(file))) \(String(describing: mode(dir.path)))")
        try? Data("not json".utf8).write(to: URL(fileURLWithPath: file))
        let regenerated = try? HookServerConfig.loadOrCreate(in: dir)
        check("unparseable config is regenerated", regenerated != nil && regenerated != first && mode(file) == 0o600)
    }

    private static func checkAppLogAppends() async {
        let dir = tempDir()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("vibe-jump.log").path
        let previous = getenv("VIBE_JUMP_LOG").map { String(cString: $0) }
        setenv("VIBE_JUMP_LOG", path, 1)
        defer {
            if let previous { setenv("VIBE_JUMP_LOG", previous, 1) } else { unsetenv("VIBE_JUMP_LOG") }
            try? FileManager.default.removeItem(at: dir)
        }

        let threads = 8, perThread = 500
        let stop = dir.appendingPathComponent("stop").path
        let engine = Process(), engineOut = Pipe()
        engine.executableURL = URL(fileURLWithPath: "/bin/zsh")
        engine.arguments = ["-f", "-c", "i=0; while [[ ! -e $2 ]]; do (( i++ )); print -r -- \"engine $i\" >> $1; done; print $i", "zsh", path, stop]
        engine.standardOutput = engineOut
        guard (try? engine.run()) != nil else { check("engine appender starts", false); return }
        while engine.isRunning && !FileManager.default.fileExists(atPath: path) { usleep(500) }
        DispatchQueue.concurrentPerform(iterations: threads) { t in
            for i in 0..<perThread { AppLog.write("concurrent \(t)-\(i)") }
        }
        FileManager.default.createFile(atPath: stop, contents: nil)
        engine.waitUntilExit()
        let engineLines = Int(String(decoding: engineOut.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0

        let lines = ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n")
        let appMessages = lines.compactMap { line in line.firstRange(of: "] concurrent ").map { String(line[$0.upperBound...]) } }
        let expected = Set((0..<threads).flatMap { t in (0..<perThread).map { "\(t)-\($0)" } })
        check("concurrent AppLog writes from \(threads) threads keep every line whole",
              appMessages.count == expected.count && Set(appMessages) == expected,
              "\(Set(appMessages).intersection(expected).count) of \(expected.count) intact, \(appMessages.count) found")
        let engineSeen = lines.filter { $0.hasPrefix("engine ") }
        check("engine >> appends survive concurrent AppLog writes",
              engineLines > 0 && engineSeen.count == engineLines && Set(engineSeen) == Set((1...engineLines).map { "engine \($0)" }),
              "\(engineSeen.count) of \(engineLines) the engine wrote")
    }
}
