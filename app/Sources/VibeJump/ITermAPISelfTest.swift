import Darwin
import Foundation

private final class FakeAPIServer: @unchecked Sendable {
    let path: String
    private let lock = NSLock()
    private var headers = ""
    private var frame: (masked: Bool, payload: [UInt8])?
    private let done = DispatchSemaphore(value: 0)

    init(status: Int, frames: [[UInt8]], linger: TimeInterval = 0, dribble: TimeInterval = 0) {
        path = NSTemporaryDirectory() + "vj-api-\(UUID().uuidString.prefix(8)).sock"
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: path.utf8)
            raw[path.utf8.count] = 0
        }
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        listen(listener, 1)
        Thread.detachNewThread { [self] in
            defer { close(listener); unlink(path); done.signal() }
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            defer { close(fd) }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var input: [UInt8] = []
            func fill() -> Bool {
                var chunk = [UInt8](repeating: 0, count: 4096)
                let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if count > 0 { input += chunk[..<count] }
                return count > 0
            }
            let end = Array("\r\n\r\n".utf8)
            while input.firstRange(of: end) == nil { guard fill() else { return } }
            let head = input.firstRange(of: end)!
            lock.withLock { headers = String(decoding: input[..<head.lowerBound], as: UTF8.self) }
            input.removeFirst(head.upperBound)
            send(fd, Array("HTTP/1.1 \(status) Fake\r\nUpgrade: websocket\r\n\r\n".utf8))
            guard status == 101 else { return }
            while input.count < 2 { guard fill() else { return } }
            let masked = input[1] & 0x80 != 0
            var length = Int(input[1] & 0x7f)
            var at = 2
            if length == 126 {
                while input.count < 4 { guard fill() else { return } }
                length = Int(input[2]) << 8 | Int(input[3])
                at = 4
            }
            let total = at + (masked ? 4 : 0) + length
            while input.count < total { guard fill() else { return } }
            let mask = masked ? Array(input[at..<at + 4]) : [0, 0, 0, 0]
            let body = input[(total - length)..<total].enumerated().map { $0.element ^ mask[$0.offset % 4] }
            lock.withLock { frame = (masked, body) }
            if dribble > 0 {
                for byte in frames.joined() {
                    Thread.sleep(forTimeInterval: dribble)
                    guard send(fd, [byte]) else { return }
                }
            } else {
                for out in frames { send(fd, out) }
            }
            Thread.sleep(forTimeInterval: linger)
        }
    }

    @discardableResult private func send(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } == bytes.count
    }

    func waitForClient() -> (headers: String, frame: (masked: Bool, payload: [UInt8])?) {
        _ = done.wait(timeout: .now() + 5)
        return lock.withLock { (headers, frame) }
    }

    static func frame(_ opcode: UInt8, _ payload: [UInt8], last: Bool = true) -> [UInt8] {
        var out: [UInt8] = [(last ? 0x80 : 0) | opcode]
        if payload.count < 126 {
            out.append(UInt8(payload.count))
        } else if payload.count < 65536 {
            out += [126, UInt8(payload.count >> 8), UInt8(payload.count & 0xff)]
        } else {
            out.append(127)
            for shift in stride(from: 56, through: 0, by: -8) { out.append(UInt8((payload.count >> shift) & 0xff)) }
        }
        return out + payload
    }
}

extension SelfTest {
    static func apiFixture(_ samplesDir: URL, _ name: String) -> [UInt8] {
        let url = samplesDir.deletingLastPathComponent().appendingPathComponent("fixtures/iterm2-api/\(name).bin")
        return (try? Data(contentsOf: url)).map { [UInt8]($0) } ?? []
    }

    static func checkITermAPI(samplesDir: URL) {
        checkAPIFixtures(samplesDir)
        checkAPIWire(samplesDir)
        checkAPISocket(samplesDir)
    }

    private static func checkAPIFixtures(_ samplesDir: URL) {
        let dir = samplesDir.deletingLastPathComponent().appendingPathComponent("fixtures/iterm2-api")
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
              let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let screens = manifest["screens"] as? [String: [String: Any]] else {
            check("iterm api: the fixture manifest reads", false, dir.path)
            return
        }
        for name in screens.keys.sorted() {
            let want = screens[name] ?? [:]
            switch ITermBuffer.screen(apiFixture(samplesDir, name)) {
            case .failure(let failure):
                check("iterm api: \(name) decodes", false, failure.word)
            case .success(let screen):
                let cursor = want["cursor"] as? [Int] ?? []
                check("iterm api: \(name) has its cursor at \(cursor) on a 59-row screen",
                      [screen.cursor.x, screen.cursor.row] == cursor && screen.rows.count == 59,
                      "\(screen.cursor) \(screen.rows.count)")
                for vim in [true, false] {
                    let got = PromptBox.classify(screen, vim: vim).kind.rawValue
                    check("iterm api: \(name) reads as \(want["box"] as? String ?? "?") with vim \(vim)",
                          got == want["box"] as? String, got)
                }
            }
        }
        check("iterm api: every recorded screen was read", screens.count == 6, "\(screens.count)")

        guard let suggestion = try? ITermBuffer.screen(apiFixture(samplesDir, "suggestion")).get() else { return }
        check("iterm api: the suggestion's plain text alone reads as a draft",
              PromptBox.classifyPlain(suggestion.lines.joined(separator: "\n"), vim: true).kind == .draft)
        var moved = suggestion
        moved.cursor.x = 5
        check("iterm api: a blank box with the cursor away from the marker is not empty",
              PromptBox.classify(moved).kind == .draft)
        func marked(_ text: String, faint: Bool) -> StyledScreen {
            var screen = suggestion
            screen.rows[56] = Array(suggestion.rows[56].prefix(2))
                + text.map { StyledScreen.Cell(text: String($0), faint: faint) }
            return screen
        }
        check("iterm api: the owner's own Try \"…\" text with the cursor moved home is a draft",
              PromptBox.classify(marked("Try \"npm test\"", faint: false)).kind == .draft)
        check("iterm api: a faint Try \"…\" placeholder is empty",
              PromptBox.classify(marked("Try \"npm test\"", faint: true)).kind == .empty)
        if let wide = try? ITermBuffer.screen(apiFixture(samplesDir, "draft-wide")).get() {
            check("iterm api: wide characters and a 2-unit emoji keep one cell per column",
                  wide.rows[56].map(\.text) == ["❯", "\u{a0}", "日", "", "本", "", " ", "👍", "", " ", "é", " ", "o", "k"]
                      && wide.lines[56] == "❯\u{a0}日本 👍 é ok", "\(wide.rows[56].map(\.text))")
        }
    }

    private static func checkAPIWire(_ samplesDir: URL) {
        let request = ITermBuffer.request(session: "637FAEA7-70E8-4C79-B9BD-68BFD7719091")
        let want = "0801a2062c0a2436333746414541372d373045382d344337392d423942442d363842464437373139303931120208011801"
        check("iterm api: GetBufferRequest bytes match the Python probe's",
              request.map { String(format: "%02x", $0) }.joined() == want)
        check("iterm api: varints", Proto.varint(0) == [0] && Proto.varint(300) == [0xac, 0x02]
                  && Proto.varint(UInt64.max).count == 10)

        func decoded(_ bytes: [UInt8]) -> String {
            switch ITermBuffer.screen(bytes) {
            case .success: "ok"
            case .failure(let failure): failure.word
            }
        }
        check("iterm api: an unknown session is status 1", decoded(apiFixture(samplesDir, "session-not-found")) == "status=1")
        check("iterm api: a server error is reported", decoded(Proto.number(1, 1) + Proto.bytes(2, Array("no".utf8))) == "server-error")
        let suggestion = apiFixture(samplesDir, "suggestion")
        check("iterm api: a cut-off message is malformed", decoded(Array(suggestion.dropLast(9))) == "malformed")
        check("iterm api: a message with no buffer response is malformed", decoded(Proto.number(1, 1)) == "malformed")
        func row(_ cells: [UInt8]) -> [UInt8] {
            Proto.bytes(100, Proto.bytes(3, Proto.bytes(1, Array("abc".utf8)) + Proto.bytes(2, cells)))
        }
        check("iterm api: a row whose cells add up decodes",
              decoded(row(Proto.number(1, 1) + Proto.number(2, 3))) == "ok")
        check("iterm api: text no cell claims makes the row unreadable",
              decoded(row(Proto.number(1, 1) + Proto.number(2, 2))) == "malformed")
        check("iterm api: cells past the text make the row unreadable",
              decoded(row(Proto.number(1, 2) + Proto.number(2, 2))) == "malformed")
        check("iterm api: a group wire type is malformed", decoded([0x0b]) == "malformed")

        for size in [5, 200, 70_000] {
            let payload = (0..<size).map { UInt8($0 & 0xff) }
            let frame = ITermAPISocket.frame(payload)
            let header = size < 126 ? 2 : size < 65536 ? 4 : 10
            let mask = Array(frame[header..<header + 4])
            let body = frame[(header + 4)...].enumerated().map { $0.element ^ mask[$0.offset % 4] }
            let length = header == 2 ? Int(frame[1] & 0x7f)
                : frame[2..<header].reduce(0) { $0 << 8 | Int($1) }
            check("iterm api: a \(size)-byte frame is one masked binary frame",
                  frame[0] == 0x82 && frame[1] & 0x80 != 0 && length == size && body == payload)
        }
    }

    private static func checkAPISocket(_ samplesDir: URL) {
        let response = apiFixture(samplesDir, "suggestion")
        let half = response.count / 2
        let server = FakeAPIServer(status: 101, frames: [
            FakeAPIServer.frame(0x9, []),
            FakeAPIServer.frame(0x2, Array(response[..<half]), last: false),
            FakeAPIServer.frame(0x0, Array(response[half...])),
        ])
        guard let cookie = ITermCookie("COOKIE-SENTINEL KEY-SENTINEL") else {
            check("iterm api: a two-word cookie reply parses", false)
            return
        }
        check("iterm api: a cookie reply that isn't two words is refused",
              ITermCookie("one") == nil && ITermCookie("a b c") == nil)
        check("iterm api: a cookie reply's trailing newline is not part of the key",
              ITermCookie("COOKIE-SENTINEL KEY-SENTINEL\n")?.key == "KEY-SENTINEL")
        let request = ITermBuffer.request(session: "637FAEA7-70E8-4C79-B9BD-68BFD7719091")
        let got = ITermAPISocket(path: server.path).exchange(request, cookie: cookie)
        let seen = server.waitForClient()
        check("iterm api: the socket joins a fragmented reply and skips a ping",
              (try? got.get()) == response, "\(got.map(\.count))")
        let lines = seen.headers.components(separatedBy: "\r\n")
        check("iterm api: the upgrade carries the subprotocol, cookie, key, and name as headers",
              lines.first == "GET / HTTP/1.1" && lines.contains("Sec-WebSocket-Protocol: api.iterm2.com")
                  && lines.contains("x-iterm2-cookie: COOKIE-SENTINEL") && lines.contains("x-iterm2-key: KEY-SENTINEL")
                  && lines.contains("x-iterm2-advisory-name: VibeJump") && lines.contains("x-iterm2-disable-auth-ui: true"),
              seen.headers)
        check("iterm api: the request goes as one masked frame",
              seen.frame?.masked == true && seen.frame?.payload == request)

        func failure(_ server: FakeAPIServer?, path: String? = nil, timeout: TimeInterval = 2) -> String {
            var socket = ITermAPISocket(path: path ?? server?.path ?? "")
            socket.timeout = timeout
            let result = socket.exchange(request, cookie: cookie)
            _ = server?.waitForClient()
            if case .failure(let failure) = result { return failure.word }
            return "ok"
        }
        check("iterm api: a refused cookie is the upgrade's status", failure(FakeAPIServer(status: 401, frames: [])) == "handshake=401")
        check("iterm api: a close frame is closed", failure(FakeAPIServer(status: 101, frames: [FakeAPIServer.frame(0x8, [])])) == "closed")
        check("iterm api: a dropped connection is closed", failure(FakeAPIServer(status: 101, frames: [])) == "closed")
        check("iterm api: no socket is a connect failure",
              failure(nil, path: NSTemporaryDirectory() + "vj-api-missing.sock") == "connect=\(ENOENT)")
        let wide = (0..<70_000).map { UInt8($0 & 0xff) }
        let wideServer = FakeAPIServer(status: 101, frames: [FakeAPIServer.frame(0x2, wide)])
        let wideGot = ITermAPISocket(path: wideServer.path).exchange(request, cookie: cookie)
        _ = wideServer.waitForClient()
        check("iterm api: a reply frame with a 64-bit length decodes", (try? wideGot.get()) == wide, "\(wideGot.map(\.count))")

        func timed(_ server: FakeAPIServer) -> (word: String, seconds: TimeInterval) {
            let start = DispatchTime.now().uptimeNanoseconds
            var socket = ITermAPISocket(path: server.path)
            socket.timeout = 0.5
            let result = socket.exchange(request, cookie: cookie)
            let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            _ = server.waitForClient()
            if case .failure(let failure) = result { return (failure.word, seconds) }
            return ("ok", seconds)
        }
        let silent = timed(FakeAPIServer(status: 101, frames: [], linger: 1))
        check("iterm api: a server that never answers times out",
              silent.word == "io=\(ETIMEDOUT)" && silent.seconds < 0.9, "\(silent)")
        let dribbled = timed(FakeAPIServer(status: 101, frames: [FakeAPIServer.frame(0x2, Array(repeating: 7, count: 58))],
                                           dribble: 0.05))
        check("iterm api: a server that dribbles its reply byte by byte times out at the one deadline",
              dribbled.word == "io=\(ETIMEDOUT)" && dribbled.seconds < 0.9, "\(dribbled)")
    }
}
