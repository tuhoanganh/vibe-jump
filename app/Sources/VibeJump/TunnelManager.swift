import Foundation

enum TunnelPhase: Equatable {
    case connecting
    case up(remotePort: UInt16, since: Date)
    /// `failures` counts consecutive failed attempts, and resets after a connection that stayed up.
    case down(reason: String, retryAt: Date, failures: Int)
}

@MainActor
final class TunnelManager: ObservableObject {
    @Published private(set) var phases: [String: TunnelPhase] = [:]

    private final class Tunnel {
        var generation = 0
        var failures = 0
        var process: Process?
        var stdin: Pipe?
        var token: String?
        var stderrTail = Data()
        var lastError: String?
        var upSince: Date?
        var deadlineExpired = false
        var retry: Task<Void, Never>?
        var deadline: Task<Void, Never>?
    }

    private let engine: Engine
    private let tokens: TunnelTokens
    private let backoff: [TimeInterval]
    private let connectDeadline: TimeInterval
    private let stableAfter: TimeInterval
    private var hosts: Set<String> = []
    private var localPort: UInt16?
    private var tunnels: [String: Tunnel] = [:]
    // Shared across Tunnel objects so a stopped process's callbacks never match a replacement's launch.
    private var launchCount = 0

    init(engine: Engine, tokens: TunnelTokens, backoff: [TimeInterval] = [1, 2, 4, 8, 16, 30], connectDeadline: TimeInterval = 20, stableAfter: TimeInterval = 30) {
        self.engine = engine
        self.tokens = tokens
        self.backoff = backoff.isEmpty ? [1] : backoff
        self.connectDeadline = connectDeadline
        self.stableAfter = stableAfter
    }

    static func allocatedPort(in line: String) -> UInt16? {
        let prefix = "Allocated port "
        let marker = " for remote forward to "
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix) else { return nil }
        let rest = trimmed.dropFirst(prefix.count)
        let digits = rest.prefix(while: \.isASCII).prefix(while: \.isNumber)
        let tail = rest.dropFirst(digits.count)
        guard !digits.isEmpty, tail.hasPrefix(marker), tail.count > marker.count else { return nil }
        return UInt16(digits).flatMap { $0 >= 1 ? $0 : nil }
    }

    static func backoffDelay(failures: Int, steps: [TimeInterval]) -> TimeInterval {
        steps[min(max(failures, 1), steps.count) - 1]
    }

    func setHosts(_ hosts: [String]) {
        self.hosts = Set(hosts)
        reconcile()
    }

    func setLocalPort(_ port: UInt16) {
        guard port != localPort else { return }
        localPort = port
        for host in Array(tunnels.keys) {
            stop(host, announce: false)
            start(host)
        }
        reconcile()
    }

    func stopAll() {
        hosts = []
        reconcile()
    }

    private func reconcile() {
        for host in Array(tunnels.keys) where !hosts.contains(host) || localPort == nil {
            stop(host, announce: true)
            phases[host] = nil
        }
        guard localPort != nil else { return }
        for host in hosts.sorted() where tunnels[host] == nil { start(host) }
    }

    private func start(_ host: String) {
        let tunnel = Tunnel()
        tunnels[host] = tunnel
        launch(host, tunnel)
    }

    private func launch(_ host: String, _ tunnel: Tunnel) {
        guard let localPort else { return }
        launchCount += 1
        tunnel.generation = launchCount
        let generation = tunnel.generation
        tunnel.stderrTail = Data()
        tunnel.lastError = nil
        tunnel.upSince = nil
        tunnel.deadlineExpired = false
        tunnel.token = tokens.issue(for: host)
        setPhase(host, .connecting)

        let process = engine.tunnelProcess(host: host, localPort: localPort)
        let stdin = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderr
        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.consume(chunk, host, generation) } }
        }
        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            let signaled = finished.terminationReason == .uncaughtSignal
            // Output the child wrote just before exiting may not have reached the readability handler yet.
            stderr.fileHandleForReading.readabilityHandler = nil
            let rest = Self.drainNonBlocking(stderr.fileHandleForReading.fileDescriptor)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.consume(rest, host, generation)
                    self?.exited(host, generation, status: status, signaled: signaled)
                }
            }
        }

        do { try process.run() } catch {
            stderr.fileHandleForReading.readabilityHandler = nil
            fail(host, tunnel, reason: "could not start ssh: \(error.localizedDescription)")
            return
        }
        tunnel.process = process
        tunnel.stdin = stdin
        tunnel.deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(self?.connectDeadline ?? 0))
            guard !Task.isCancelled else { return }
            self?.deadlineHit(host, generation)
        }
    }

    private nonisolated static func drainNonBlocking(_ fd: Int32) -> Data {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            data.append(contentsOf: buffer[0..<n])
        }
        return data
    }

    private func current(_ host: String, _ generation: Int) -> Tunnel? {
        guard let tunnel = tunnels[host], tunnel.generation == generation else { return nil }
        return tunnel
    }

    private func consume(_ chunk: Data, _ host: String, _ generation: Int) {
        guard let tunnel = current(host, generation), !chunk.isEmpty else { return }
        tunnel.stderrTail.append(chunk)
        while let newline = tunnel.stderrTail.firstIndex(of: UInt8(ascii: "\n")) {
            let line = String(decoding: tunnel.stderrTail[tunnel.stderrTail.startIndex..<newline], as: UTF8.self)
            tunnel.stderrTail.removeSubrange(tunnel.stderrTail.startIndex...newline)
            handle(line: line, host, tunnel)
        }
    }

    private func handle(line: String, _ host: String, _ tunnel: Tunnel) {
        if let remotePort = Self.allocatedPort(in: line) {
            guard tunnel.upSince == nil else { return }
            let since = Date()
            tunnel.upSince = since
            tunnel.deadline?.cancel()
            setPhase(host, .up(remotePort: remotePort, since: since))
            announce(remotePort: remotePort, token: tunnel.token, to: tunnel)
            return
        }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { tunnel.lastError = trimmed }
    }

    /// Tells the Remote Machine its current port and token. A dead ssh is reported by the termination handler, so a failed write is ignored.
    private func announce(remotePort: UInt16, token: String?, to tunnel: Tunnel) {
        guard let token, let fd = tunnel.stdin?.fileHandleForWriting.fileDescriptor else { return }
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        let line = Array("\(remotePort) \(token)\n".utf8)
        _ = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }

    private func deadlineHit(_ host: String, _ generation: Int) {
        guard let tunnel = current(host, generation), tunnel.upSince == nil else { return }
        tunnel.deadlineExpired = true
        if tunnel.process?.isRunning == true { tunnel.process?.terminate() }
    }

    private func exited(_ host: String, _ generation: Int, status: Int32, signaled: Bool) {
        guard let tunnel = current(host, generation) else { return }
        if !tunnel.stderrTail.isEmpty {
            handle(line: String(decoding: tunnel.stderrTail, as: UTF8.self), host, tunnel)
            tunnel.stderrTail = Data()
        }
        let reason: String
        if tunnel.deadlineExpired {
            reason = "did not come up within \(Self.seconds(connectDeadline)) seconds"
        } else if let last = tunnel.lastError {
            reason = String(last.prefix(200))
        } else {
            reason = signaled ? "ssh ended by signal \(status)" : "ssh exited with status \(status)"
        }
        if let since = tunnel.upSince, Date().timeIntervalSince(since) >= stableAfter { tunnel.failures = 0 }
        fail(host, tunnel, reason: reason)
    }

    private func fail(_ host: String, _ tunnel: Tunnel, reason: String) {
        tokens.revoke(host)
        tunnel.token = nil
        tunnel.deadline?.cancel()
        closeStdin(tunnel)
        tunnel.process = nil
        tunnel.failures += 1
        let delay = Self.backoffDelay(failures: tunnel.failures, steps: backoff)
        setPhase(host, .down(reason: reason, retryAt: Date().addingTimeInterval(delay), failures: tunnel.failures))
        let generation = tunnel.generation
        tunnel.retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, let tunnel = self.current(host, generation) else { return }
            self.launch(host, tunnel)
        }
    }

    private func stop(_ host: String, announce: Bool) {
        guard let tunnel = tunnels.removeValue(forKey: host) else { return }
        tunnel.generation = 0
        tokens.revoke(host)
        tunnel.token = nil
        tunnel.retry?.cancel()
        tunnel.deadline?.cancel()
        closeStdin(tunnel)
        if let process = tunnel.process, process.isRunning { process.terminate() }
        tunnel.process = nil
        if announce { AppLog.write("tunnel \(host) stopped") }
    }

    private func closeStdin(_ tunnel: Tunnel) {
        try? tunnel.stdin?.fileHandleForWriting.close()
        tunnel.stdin = nil
    }

    private func setPhase(_ host: String, _ phase: TunnelPhase) {
        guard phases[host] != phase else { return }
        phases[host] = phase
        switch phase {
        case .connecting: AppLog.write("tunnel \(host) connecting")
        case .up(let port, _): AppLog.write("tunnel \(host) up, Remote Machine port \(port)")
        case .down(let reason, let retryAt, _):
            AppLog.write("tunnel \(host) down: \(reason), retry in \(Self.seconds(retryAt.timeIntervalSinceNow))s")
        }
    }

    private static func seconds(_ value: TimeInterval) -> String {
        String(format: "%g", (max(value, 0) * 10).rounded() / 10)
    }
}
