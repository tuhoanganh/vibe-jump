import Foundation

enum EngineError: Error, LocalizedError, Equatable {
    case engineMissing(path: String)
    case nonZeroExit(code: Int32, stderr: String)
    case badOutput(String)
    case timedOut(seconds: Int)
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .engineMissing(let path): return "Engine not found at \(path)."
        case .nonZeroExit(let code, let stderr):
            return stderr.isEmpty ? "Engine exited with status \(code)." : "Engine exited with status \(code): \(stderr)"
        case .badOutput(let detail): return "Engine returned unreadable output (\(detail))."
        case .timedOut(let seconds): return "Engine did not answer within \(seconds)s."
        case .rejected(let reason): return reason
        }
    }
}

enum PaneAnswer: Equatable {
    /// `cleared` is whether the dialog left the screen within about 2 s of the key.
    case sent(cleared: Bool)
    /// No key was sent. `dialogShown` is false when the pane shows no permission dialog at all.
    case refused(String, dialogShown: Bool)
}

struct BridgeResult: Equatable {
    let ok: Bool
    let word: String
}

struct SetupResult: Equatable {
    let ok: Bool
    /// The engine's last `VJ_SETUP_OK`/`VJ_SETUP_FAIL` line, or one the parser names for a bare exit.
    let line: String
    let version: Int?

    /// Pure. Setup streams the whole remote-setup.sh output, so the last result line wins.
    static func parse(_ text: String, status: Int32) -> SetupResult {
        let lines = text.split(whereSeparator: \.isNewline)
        if status == 0, let ok = lines.last(where: { $0.hasPrefix("VJ_SETUP_OK ") }) {
            let version = ok.split(separator: " ").first { $0.hasPrefix("version=") }
                .flatMap { Int($0.dropFirst("version=".count)) }
            return SetupResult(ok: true, line: String(ok), version: version)
        }
        if let fail = lines.last(where: { $0.hasPrefix("VJ_SETUP_FAIL ") }) {
            return SetupResult(ok: false, line: String(fail), version: nil)
        }
        // A bad or unknown host exits 2 with its message on stderr and no result line.
        let reason: String
        switch status {
        case 0: reason = "setup"
        case 2: reason = "bad-host"
        default: reason = "exit-\(status)"
        }
        return SetupResult(ok: false, line: "VJ_SETUP_FAIL \(reason)", version: nil)
    }
}

struct TestHostResult: Equatable {
    let ok: Bool
    let setup: Int?
    let tmux: Bool
    let python3: Bool
    let dropped: Int
    /// `bad-host`, `auth`, `hostkey`, `unreachable`, `timeout`, or `exit-<status>`.
    let reason: String?

    static func failure(_ reason: String) -> TestHostResult {
        TestHostResult(ok: false, setup: nil, tmux: false, python3: false, dropped: 0, reason: reason)
    }

    /// Pure. The engine prints exactly one result line.
    static func parse(_ text: String, status: Int32) -> TestHostResult {
        let lines = text.split(whereSeparator: \.isNewline)
        if let fail = lines.last(where: { $0.hasPrefix("VJ_TEST_FAIL ") }) {
            return .failure(String(fail.dropFirst("VJ_TEST_FAIL ".count)))
        }
        guard let ok = lines.last(where: { $0.hasPrefix("VJ_TEST_OK ") }) else {
            return .failure(status == 2 ? "bad-host" : "exit-\(status)")
        }
        var setup: Int?
        var tmux = false, python3 = false, dropped = 0
        for field in ok.split(separator: " ") {
            let pair = field.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            switch pair[0] {
            case "setup": setup = Int(pair[1])
            case "tmux": tmux = pair[1] == "yes"
            case "python3": python3 = pair[1] == "yes"
            case "dropped": dropped = Int(pair[1]) ?? 0
            default: break
            }
        }
        return TestHostResult(ok: true, setup: setup, tmux: tmux, python3: python3, dropped: dropped, reason: nil)
    }
}

struct UninstallResult: Equatable {
    let ok: Bool
    /// The engine's reason when `ok` is false, as it printed it. `nil` only on success.
    let reason: String?

    /// Pure. `--uninstall-remote <key>` prints one `<key> ok <fields>` or `<key> failed <reason>`
    /// line per host. Exit 2 means the engine never tried, and its stderr says why.
    static func parse(_ text: String, key: String, status: Int32, stderr: String = "") -> UninstallResult {
        let head = "\(key) "
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        if lines.contains(where: { $0 == head + "ok" || $0.hasPrefix(head + "ok ") }) {
            return UninstallResult(ok: true, reason: nil)
        }
        if let line = lines.last(where: { $0.hasPrefix(head + "failed ") }) {
            let reason = String(line.dropFirst((head + "failed ").count))
            return UninstallResult(ok: false, reason: reason.isEmpty ? nil : reason)
        }
        let note = stderr.split(whereSeparator: \.isNewline).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let reason = note.hasPrefix("VibeJump: ") ? String(note.dropFirst("VibeJump: ".count)) : note
        return UninstallResult(ok: false, reason: reason.isEmpty ? "exit-\(status)" : reason)
    }
}

struct LocalAgent: Decodable, Equatable {
    let sessionId: String
    let kind: String
    let id: String?
    let name: String?

    private enum Keys: String, CodingKey { case sessionId, kind, id, name }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        id = try c.decodeIfPresent(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name)
    }

    init(sessionId: String, kind: String, id: String? = nil, name: String? = nil) {
        self.sessionId = sessionId
        self.kind = kind
        self.id = id
        self.name = name
    }
}

enum AppLog {
    static var path: String {
        ProcessInfo.processInfo.environment["VIBE_JUMP_LOG"]
            ?? NSString(string: "~/Library/Logs/vibe-jump.log").expandingTildeInPath
    }

    static func write(_ message: String) {
        let line = Array("[app \(ISO8601DateFormatter().string(from: Date()))] \(message)\n".utf8)
        // Writers on other threads and the engine's `>>` share this file, so each line is one write(2) on an O_APPEND descriptor.
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard fd >= 0 else { return }
        _ = Darwin.write(fd, line, line.count)
        close(fd)
    }
}

private final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ chunk: Data) { lock.lock(); data.append(chunk); lock.unlock() }
    func snapshot() -> Data { lock.lock(); defer { lock.unlock() }; return data }
}

private final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
}

struct Engine {
    let path: String
    var timeout: TimeInterval = 15

    static func resolve() -> Engine {
        let env = ProcessInfo.processInfo.environment
        if let override = env["VIBE_JUMP_ENGINE"], !override.isEmpty { return Engine(path: override) }
        if let bundled = Bundle.main.resourcePath.map({ $0 + "/vibe-jump" }),
           FileManager.default.isReadableFile(atPath: bundled) {
            return Engine(path: bundled)
        }
        return Engine(path: NSString(string: "~/.local/bin/vibe-jump").expandingTildeInPath)
    }

    func list() async throws -> Snapshot {
        let out = try await run(["--list", "--json"], requireSuccess: true)
        do {
            return try JSONDecoder().decode(Snapshot.self, from: out.stdout)
        } catch {
            if let start = out.stdout.firstIndex(of: UInt8(ascii: "{")),
               let snapshot = try? JSONDecoder().decode(Snapshot.self, from: out.stdout[start...]) {
                return snapshot
            }
            throw EngineError.badOutput(String(describing: error))
        }
    }

    func attach(host: String, session: String, pane: String) async throws {
        _ = try await run(["--attach", host, session, pane], requireSuccess: true)
    }

    func focusITerm(id: String) async throws {
        _ = try await run(["--focus-iterm", id], requireSuccess: true)
    }

    func localAgents() async throws -> [LocalAgent] {
        let out = try await run(["--local-agents"], requireSuccess: true)
        do {
            return try JSONDecoder().decode([LocalAgent].self, from: out.stdout)
        } catch {
            throw EngineError.badOutput(String(describing: error))
        }
    }

    func attachBackground(id: String, name: String?) async throws {
        _ = try await run(["--attach-bg", id] + (name.map { [$0] } ?? []), requireSuccess: true)
    }

    func newSession(host: String, dir: String, kind: NewSessionKind) async throws {
        _ = try await run([kind.engineCommand, host, kind.directory(chosen: dir)], requireSuccess: true)
    }

    func kill(host: String, pane: String) async throws {
        struct Reply: Decodable { let ok: Bool; let error: String? }
        let out = try await run(["--kill", host, pane], requireSuccess: false)
        if let reply = try? JSONDecoder().decode(Reply.self, from: out.stdout) {
            if reply.ok { return }
            throw EngineError.rejected(reply.error ?? "Could not end the session.")
        }
        if out.status != 0 { throw EngineError.nonZeroExit(code: out.status, stderr: out.stderr) }
        throw EngineError.badOutput("kill reply was not JSON")
    }

    /// Answers Claude's permission dialog in a Remote Machine pane. The host sends a key only when the dialog shows `expect` and offers the answer. The request text goes on stdin so it never reaches a `ps` argument vector.
    func answer(host: String, pane: String, _ answer: PermissionAnswer, expect: String) async throws -> PaneAnswer {
        try await paneAnswer(run(["--answer", host, pane, answer.paneChoice], stdin: Data(expect.utf8), requireSuccess: false))
    }

    /// Answers Claude's question dialog in a Remote Machine pane with answer.py's key script. The questions and the answers, typed text
    /// included, go on stdin. The host keys only a dialog that shows these questions untouched.
    func answerQuestion(host: String, pane: String, request: Data) async throws -> PaneAnswer {
        var engine = self
        engine.timeout = 120
        return try await paneAnswer(engine.run(["--answer-question", host, pane], stdin: request, requireSuccess: false))
    }

    private func paneAnswer(_ out: Output) throws -> PaneAnswer {
        struct Reply: Decodable { let ok: Bool; let error: String?; let dialog: Bool?; let cleared: Bool? }
        if let reply = try? JSONDecoder().decode(Reply.self, from: out.stdout) {
            return reply.ok ? .sent(cleared: reply.cleared ?? false) : .refused(reply.error ?? "The host refused the answer.", dialogShown: reply.dialog ?? true)
        }
        if out.status != 0 { throw EngineError.nonZeroExit(code: out.status, stderr: out.stderr) }
        throw EngineError.badOutput("answer reply was not JSON")
    }

    func open(url: URL) async throws {
        _ = try await run([url.absoluteString], requireSuccess: true)
    }

    /// A failure resolves to a short `VJ_NOTIFY_FAIL <word>`, never the payload text.
    func bridgeNotify(host: String, payload: Data) async -> String {
        do {
            let out = try await run(["--bridge-notify", host], stdin: payload, requireSuccess: false)
            let line = String(decoding: out.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if line == "VJ_NOTIFY_OK" || line.hasPrefix("VJ_NOTIFY_FAIL ") { return line }
            return "VJ_NOTIFY_FAIL exit-\(out.status)"
        } catch EngineError.engineMissing {
            return "VJ_NOTIFY_FAIL no-engine"
        } catch EngineError.timedOut {
            return "VJ_NOTIFY_FAIL timeout"
        } catch {
            return "VJ_NOTIFY_FAIL engine"
        }
    }

    func bridgeSetup(host: String, payload: Data) async -> BridgeResult {
        await bridge(["--bridge-setup", host], stdin: payload, parse: Self.setupResult)
    }

    func bridgeUninstall(host: String) async -> BridgeResult {
        await bridge(["--bridge-uninstall", host], stdin: nil, parse: Self.uninstallResult)
    }

    private static func setupResult(_ text: String, status: Int32) -> BridgeResult {
        let lines = text.split(whereSeparator: \.isNewline)
        let mode = lines.last { $0.hasPrefix("VJ_SETUP_OK ") }?
            .split(separator: " ").first { $0.hasPrefix("bridge=") }?.dropFirst("bridge=".count)
        if status == 0, let mode { return BridgeResult(ok: true, word: String(mode)) }
        let reason = lines.last { $0.hasPrefix("VJ_BRIDGE_FAIL ") }?.dropFirst("VJ_BRIDGE_FAIL ".count)
        return BridgeResult(ok: false, word: String(mode ?? reason ?? "exit-\(status)"))
    }

    private static func uninstallResult(_ text: String, status: Int32) -> BridgeResult {
        let line = text.split(whereSeparator: \.isNewline).last { $0.hasPrefix("VJ_BRIDGE_UNINSTALL_") }
        if status == 0, line?.hasPrefix("VJ_BRIDGE_UNINSTALL_OK") == true { return BridgeResult(ok: true, word: "removed") }
        let reason = line.flatMap { $0.hasPrefix("VJ_BRIDGE_UNINSTALL_FAIL ") ? $0.dropFirst("VJ_BRIDGE_UNINSTALL_FAIL ".count) : nil }
        return BridgeResult(ok: false, word: String(reason ?? "exit-\(status)"))
    }

    private func bridge(_ args: [String], stdin: Data?, parse: (String, Int32) -> BridgeResult) async -> BridgeResult {
        var engine = self
        engine.timeout = 120
        do {
            let out = try await engine.run(args, stdin: stdin, requireSuccess: false)
            return parse(String(decoding: out.stdout, as: UTF8.self), out.status)
        } catch EngineError.timedOut {
            return BridgeResult(ok: false, word: "timeout")
        } catch EngineError.engineMissing {
            return BridgeResult(ok: false, word: "no-engine")
        } catch {
            return BridgeResult(ok: false, word: "engine")
        }
    }

    /// Runs setup on one known host. Setup waits for the sync lock and runs the whole
    /// remote-setup.sh, so it gets a longer deadline than a quick engine read.
    func setup(host: String) async -> SetupResult {
        var engine = self
        engine.timeout = 180
        do {
            let out = try await engine.run(["--setup", host], requireSuccess: false)
            return SetupResult.parse(String(decoding: out.stdout, as: UTF8.self), status: out.status)
        } catch EngineError.engineMissing {
            return SetupResult(ok: false, line: "VJ_SETUP_FAIL no-engine", version: nil)
        } catch EngineError.timedOut {
            return SetupResult(ok: false, line: "VJ_SETUP_FAIL timeout", version: nil)
        } catch {
            return SetupResult(ok: false, line: "VJ_SETUP_FAIL engine", version: nil)
        }
    }

    /// Uninstalls VibeJump from one listed host. The engine refuses a host absent from
    /// `remotes.json`, so the caller runs this before forgetting the key.
    func uninstallRemote(host key: String) async -> UninstallResult {
        var engine = self
        engine.timeout = 180
        do {
            let out = try await engine.run(["--uninstall-remote", key], requireSuccess: false)
            return UninstallResult.parse(String(decoding: out.stdout, as: UTF8.self), key: key, status: out.status, stderr: out.stderr)
        } catch EngineError.engineMissing {
            return UninstallResult(ok: false, reason: "no-engine")
        } catch EngineError.timedOut {
            return UninstallResult(ok: false, reason: "timeout")
        } catch {
            return UninstallResult(ok: false, reason: "engine")
        }
    }

    /// Tests a host before it is saved. The raw options go on stdin so the engine can report
    /// how many it dropped; the engine validates them before they reach ssh.
    func testHost(_ remote: RemoteHost) async -> TestHostResult {
        await testHost(user: remote.user, host: remote.host, sshOptions: remote.sshOptions)
    }

    func testHost(user: String, host: String, sshOptions: String) async -> TestHostResult {
        guard case .success(let remote) = RemoteHost.validated(user: user, host: host) else {
            return .failure("bad-host")
        }
        // A line break would turn an option into a second HOST= line.
        let safeOptions = sshOptions.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        let stdin = Data("HOST=\(remote.key)\nSSH_OPTIONS=\(safeOptions)\n".utf8)
        var engine = self
        engine.timeout = 30
        do {
            let out = try await engine.run(["--test-host"], stdin: stdin, requireSuccess: false)
            return TestHostResult.parse(String(decoding: out.stdout, as: UTF8.self), status: out.status)
        } catch EngineError.engineMissing {
            return .failure("no-engine")
        } catch EngineError.timedOut {
            return .failure("timeout")
        } catch {
            return .failure("engine")
        }
    }

    func tunnelProcess(host: String, localPort: UInt16) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = [path, "--tunnel", host, String(localPort)]
        process.environment = Self.childEnvironment()
        return process
    }

    static func childEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let extra = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = env["PATH"].map { "\($0):\(extra)" } ?? extra
        env["VIBE_JUMP_REMOTES"] = RemoteHosts.location.path
        return env
    }

    struct Output {
        let status: Int32
        let stdout: Data
        let stderr: String
    }

    private func run(_ args: [String], stdin: Data? = nil, requireSuccess: Bool) async throws -> Output {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try execute(args, stdin: stdin, requireSuccess: requireSuccess) })
            }
        }
    }

    private func execute(_ args: [String], stdin: Data?, requireSuccess: Bool) throws -> Output {
        guard FileManager.default.isReadableFile(atPath: path) else {
            throw EngineError.engineMissing(path: path)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = [path] + args
        process.environment = Self.childEnvironment()
        let stdinPipe: Pipe?
        if stdin != nil {
            let pipe = Pipe()
            stdinPipe = pipe
            process.standardInput = pipe
        } else {
            stdinPipe = nil
            process.standardInput = FileHandle.nullDevice
        }

        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        // Chunked reads (not readDataToEndOfFile) so a backgrounded child holding the pipe open cannot swallow output we already got.
        let outBox = OutputBox(), errBox = OutputBox()
        let drained = DispatchGroup()
        for (pipe, box) in [(outPipe, outBox), (errPipe, errBox)] {
            drained.enter()
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    drained.leave()
                } else {
                    box.append(chunk)
                }
            }
        }

        try process.run()
        let didTimeOut = FlagBox()
        let watchdog = DispatchWorkItem { didTimeOut.set(); process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        if let stdin, let stdinPipe {
            // The engine exits without reading stdin when it rejects the host, pane or
            // choice, so the write can hit EPIPE. F_SETNOSIGPIPE keeps that from killing
            // the app, and the watchdog armed above unblocks a write the engine never drains.
            let fd = stdinPipe.fileHandleForWriting.fileDescriptor
            _ = fcntl(fd, F_SETNOSIGPIPE, 1)
            try? stdinPipe.fileHandleForWriting.write(contentsOf: stdin)
            try? stdinPipe.fileHandleForWriting.close()
        }
        process.waitUntilExit()
        watchdog.cancel()
        _ = drained.wait(timeout: .now() + 1)
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil

        if didTimeOut.get() { throw EngineError.timedOut(seconds: Int(timeout)) }
        let stderr = String(decoding: errBox.snapshot(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let output = Output(status: process.terminationStatus, stdout: outBox.snapshot(), stderr: String(stderr.suffix(400)))
        if requireSuccess && output.status != 0 {
            throw EngineError.nonZeroExit(code: output.status, stderr: output.stderr)
        }
        return output
    }
}
