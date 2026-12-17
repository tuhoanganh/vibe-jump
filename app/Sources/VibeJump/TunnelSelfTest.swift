import Combine
import Foundation

extension SelfTest {
    private struct TunnelLaunch {
        let pid: Int32
        let host: String
        let port: String
    }

    private static let tunnelBackoff: [TimeInterval] = [0.2, 0.4, 0.8]

    static func checkTunnels() async {
        let fakeLog = NSTemporaryDirectory() + "vj-selftest-tunnel-\(getpid()).log"
        let appLog = NSTemporaryDirectory() + "vj-selftest-tunnel-app-\(getpid()).log"
        let previousAppLog = getenv("VIBE_JUMP_LOG").map { String(cString: $0) }
        for path in [fakeLog, appLog] { try? FileManager.default.removeItem(atPath: path) }
        setenv("FAKE_ENGINE_LOG", fakeLog, 1)
        setenv("VIBE_JUMP_LOG", appLog, 1)
        defer {
            unsetenv("FAKE_ENGINE_LOG")
            if let previousAppLog { setenv("VIBE_JUMP_LOG", previousAppLog, 1) } else { unsetenv("VIBE_JUMP_LOG") }
            for path in [fakeLog, appLog] { try? FileManager.default.removeItem(atPath: path) }
        }

        func launches(_ host: String? = nil) -> [TunnelLaunch] {
            ((try? String(contentsOfFile: fakeLog, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { line in
                let parts = line.split(separator: " ")
                guard parts.count == 5, parts[0] == "pid", parts[2] == "--tunnel", let pid = Int32(parts[1]) else { return nil }
                return TunnelLaunch(pid: pid, host: String(parts[3]), port: String(parts[4]))
            }.filter { host == nil || $0.host == host }
        }
        func alive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }
        func makeManager(tokens: TunnelTokens = TunnelTokens(), deadline: TimeInterval = 5, stableAfter: TimeInterval = 5) -> TunnelManager {
            TunnelManager(engine: .resolve(), tokens: tokens, backoff: tunnelBackoff, connectDeadline: deadline, stableAfter: stableAfter)
        }
        // The lines a Remote Machine would receive on stdin, "<remotePort> <token>", one entry per launch.
        func stdinLines(_ host: String) -> [String] {
            let prefix = "stdin \(host) "
            return ((try? String(contentsOfFile: fakeLog, encoding: .utf8)) ?? "").split(separator: "\n")
                .filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        }
        func isTokenLine(_ line: String) -> Bool {
            let parts = line.split(separator: " ", omittingEmptySubsequences: false)
            return parts.count == 2 && parts[0] == "40001" && parts[1].count == 64 && parts[1].allSatisfy { "0123456789abcdef".contains($0) }
        }
        func token(of line: String?) -> String { line?.split(separator: " ").last.map(String.init) ?? "" }
        func isUp(_ manager: TunnelManager, _ host: String, _ port: UInt16 = 40001) -> Bool {
            if case .up(let remotePort, _)? = manager.phases[host] { return remotePort == port }
            return false
        }
        func downReason(_ manager: TunnelManager, _ host: String) -> String? {
            if case .down(let reason, _, _)? = manager.phases[host] { return reason }
            return nil
        }
        // retryAt minus the moment the down phase was published, one entry per distinct down.
        func collectRetryDelays(_ manager: TunnelManager, host: String, into delays: Box<[TimeInterval]>) -> AnyCancellable {
            manager.$phases.sink { phases in
                guard case .down(_, let retryAt, _)? = phases[host] else { return }
                let delay = retryAt.timeIntervalSinceNow
                if delays.value.isEmpty || abs(delays.lastRetryAt.timeIntervalSince(retryAt)) > 0.001 {
                    delays.lastRetryAt = retryAt
                    delays.value.append(delay)
                }
            }
        }

        let upHost = "up@192.0.2.21", upHost2 = "up@192.0.2.22"

        do {
            let manager = makeManager()
            manager.setHosts([upHost])
            manager.setLocalPort(5001)
            let up = await waitFor(seconds: 6) { isUp(manager, upHost) }
            check("tunnel reports up with the Remote Machine port from ssh's allocation line", up, "\(String(describing: manager.phases[upHost]))")
            check("tunnel launch targets the host and the local port", launches(upHost).first?.port == "5001", "\(launches())")
            let logged = (try? String(contentsOfFile: appLog, encoding: .utf8)) ?? ""
            check("phase changes are written to the app log", logged.contains("tunnel \(upHost) connecting") && logged.contains("tunnel \(upHost) up, Remote Machine port 40001"), logged)
            manager.stopAll()
        }

        do {
            let manager = makeManager()
            let host = "busy@192.0.2.23"
            manager.setHosts([host])
            manager.setLocalPort(5001)
            let down = await waitFor(seconds: 6) { downReason(manager, host) != nil }
            check("refused forward goes down with ssh's error as the reason",
                  down && downReason(manager, host) == "Error: remote port forwarding failed for listen port 0", "\(String(describing: manager.phases[host]))")
            let relaunched = await waitFor(seconds: 6) { launches(host).count >= 2 }
            check("refused forward is relaunched", relaunched, "\(launches(host).count) launches")
            manager.stopAll()
        }

        do {
            let manager = makeManager()
            let host = "busy@192.0.2.24"
            let delays = Box<[TimeInterval]>([])
            let observer = collectRetryDelays(manager, host: host, into: delays)
            manager.setHosts([host])
            manager.setLocalPort(5001)
            let enough = await waitFor(seconds: 10) { delays.value.count >= 3 }
            let shape = delays.value.map { String(format: "%.2f", $0) }
            check("backoff grows while a tunnel keeps failing",
                  enough && delays.value[0] < delays.value[1] && delays.value[1] < delays.value[2], "\(shape)")
            observer.cancel()
            manager.stopAll()
        }

        do {
            let manager = makeManager(stableAfter: 0.3)
            let host = "flaky@192.0.2.25"
            let delays = Box<[TimeInterval]>([])
            let observer = collectRetryDelays(manager, host: host, into: delays)
            manager.setHosts([host])
            manager.setLocalPort(5001)
            let enough = await waitFor(seconds: 10) { delays.value.count >= 3 }
            let shape = delays.value.map { String(format: "%.2f", $0) }
            check("a drop after a stable period retries at the first backoff step",
                  enough && delays.value.allSatisfy { $0 > 0 && $0 <= 0.25 }, "\(shape)")
            let reasoned = await waitFor(seconds: 6) { downReason(manager, host) == "Timeout, server flaky not responding." }
            check("a dropped tunnel's reason is ssh's last line, not the allocation line", reasoned, "\(String(describing: manager.phases[host]))")
            observer.cancel()
            manager.stopAll()
        }

        do {
            let manager = makeManager(deadline: 0.6)
            let host = "silent@192.0.2.26"
            manager.setHosts([host])
            manager.setLocalPort(5001)
            let down = await waitFor(seconds: 6) { downReason(manager, host) != nil }
            check("a tunnel that never comes up is cut off at the deadline",
                  down && downReason(manager, host) == "did not come up within 0.6 seconds", "\(String(describing: manager.phases[host]))")
            if let first = launches(host).first {
                let gone = await waitFor(seconds: 4) { !alive(first.pid) }
                check("the timed-out ssh process is gone", gone)
            }
            manager.stopAll()
        }

        do {
            let manager = makeManager()
            manager.setHosts([upHost])
            manager.setLocalPort(5001)
            _ = await waitFor(seconds: 6) { isUp(manager, upHost) }
            let oldPid = launches(upHost).first?.pid
            manager.setLocalPort(5002)
            let moved = await waitFor(seconds: 6) { isUp(manager, upHost) && launches(upHost).last?.port == "5002" }
            check("changing the local port relaunches on the new port and comes back up", moved, "\(launches(upHost))")
            if let oldPid {
                let gone = await waitFor(seconds: 4) { !alive(oldPid) }
                check("the tunnel on the old port is gone", gone)
            }
            manager.stopAll()
        }

        do {
            let manager = makeManager()
            manager.setHosts([upHost])
            manager.setLocalPort(5001)
            _ = await waitFor(seconds: 6) { isUp(manager, upHost) }
            let base = launches(upHost).count
            let seen = Box<[TunnelPhase]>([])
            let observer = manager.$phases.sink { if let phase = $0[upHost] { seen.value.append(phase) } }
            manager.setLocalPort(5003)
            _ = await waitFor(seconds: 6) { isUp(manager, upHost) && launches(upHost).last?.port == "5003" }
            try? await Task.sleep(for: .milliseconds(800))
            let downs = seen.value.filter { if case .down = $0 { return true } else { return false } }
            check("a port change relaunches once with no down phase",
                  downs.isEmpty && launches(upHost).dropFirst(base - 1).map(\.port) == ["5001", "5003"] && isUp(manager, upHost),
                  "\(seen.value) \(launches(upHost))")
            observer.cancel()
            manager.stopAll()
        }

        do {
            let manager = makeManager()
            manager.setHosts([upHost])
            manager.setLocalPort(5001)
            _ = await waitFor(seconds: 6) { isUp(manager, upHost) }
            let base = launches(upHost).count
            let seen = Box<[TunnelPhase]>([])
            let observer = manager.$phases.sink { if let phase = $0[upHost] { seen.value.append(phase) } }
            manager.setHosts([])
            manager.setHosts([upHost])
            _ = await waitFor(seconds: 6) { isUp(manager, upHost) && launches(upHost).count > base }
            try? await Task.sleep(for: .milliseconds(800))
            let downs = seen.value.filter { if case .down = $0 { return true } else { return false } }
            check("removing a host and listing it again relaunches once with no down phase",
                  downs.isEmpty && launches(upHost).count == base + 1 && isUp(manager, upHost),
                  "\(seen.value) \(launches(upHost))")
            observer.cancel()
            manager.stopAll()
        }

        do {
            let manager = makeManager()
            manager.setHosts([upHost])
            manager.setLocalPort(5001)
            _ = await waitFor(seconds: 6) { isUp(manager, upHost) }
            let before = launches().count
            manager.setHosts([upHost])
            manager.setLocalPort(5001)
            manager.setHosts([upHost])
            try? await Task.sleep(for: .milliseconds(600))
            check("setting the same hosts and port again launches nothing new", launches().count == before && isUp(manager, upHost), "\(before) -> \(launches().count)")
            manager.stopAll()
        }

        do {
            let manager = makeManager()
            manager.setHosts([upHost, upHost2])
            manager.setLocalPort(5001)
            _ = await waitFor(seconds: 6) { isUp(manager, upHost) && isUp(manager, upHost2) }
            let removedPid = launches(upHost2).last?.pid
            manager.setHosts([upHost])
            check("removing a host drops its phase", manager.phases[upHost2] == nil && isUp(manager, upHost))
            if let removedPid {
                let gone = await waitFor(seconds: 4) { !alive(removedPid) }
                check("removing a host ends its tunnel process", gone)
            } else {
                check("removing a host ends its tunnel process", false, "no pid in fake log")
            }
            let keptPid = launches(upHost).last?.pid
            manager.setHosts([upHost, upHost2])
            _ = await waitFor(seconds: 6) { isUp(manager, upHost2) }
            let pids = [keptPid, launches(upHost2).last?.pid].compactMap { $0 }
            manager.stopAll()
            let allGone = await waitFor(seconds: 4) { pids.allSatisfy { !alive($0) } }
            check("stopAll leaves no tunnel process alive and no phases", pids.count == 2 && allGone && manager.phases.isEmpty, "\(pids) \(manager.phases)")
        }

        await checkTunnelTokenFlow(
            makeManager: { makeManager(tokens: $0) }, stdinLines: stdinLines, isTokenLine: isTokenLine, token: token(of:),
            isUp: { isUp($0, $1) }, downReason: downReason)

        let real = "Allocated port 42421 for remote forward to 127.0.0.1:37011"
        check("allocation parser accepts ssh's line", TunnelManager.allocatedPort(in: real) == 42421)
        check("allocation parser rejects the debug1 line",
              TunnelManager.allocatedPort(in: "debug1: remote forward success for: listen 127.0.0.1:38517, connect 127.0.0.1:37011") == nil)
        check("allocation parser rejects garbage and out-of-range ports",
              TunnelManager.allocatedPort(in: "hello") == nil
                  && TunnelManager.allocatedPort(in: "Allocated port 70000 for remote forward to 127.0.0.1:1") == nil
                  && TunnelManager.allocatedPort(in: "Allocated port 0 for remote forward to 127.0.0.1:1") == nil
                  && TunnelManager.allocatedPort(in: "Allocated port 42421") == nil)
    }

    private static func checkTunnelTokenFlow(
        makeManager: (TunnelTokens) -> TunnelManager,
        stdinLines: (String) -> [String], isTokenLine: (String) -> Bool, token: (String?) -> String,
        isUp: (TunnelManager, String) -> Bool, downReason: (TunnelManager, String) -> String?
    ) async {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = HookEventLog()
        let tokens = TunnelTokens()
        guard let (server, config) = await startServer(dir: dir, log: log, handler: { request in
            await MainActor.run { log.record(request) }
            return .empty
        }, tunnels: tokens) else { check("tunnel token tests: hook server starts", false); return }
        defer { server.stop() }

        let body = Data("{\"session_id\":\"tunnel-s\",\"cwd\":\"/\",\"transcript_path\":\"/t\",\"hook_event_name\":\"Stop\"}".utf8)
        func post(_ bearer: String, host: String = "someone-else") async -> Int? {
            await send("POST", "/hook", port: config.port, token: bearer, body: body, headers: ["X-VJ-Host": host, "X-VJ-Pane": "%7"])?.status
        }
        func lastSource() -> HookSource? {
            for entry in log.entries { if case .accepted(let request) = entry.outcome { return request.source } }
            return nil
        }

        let host = "up@192.0.2.28"
        let manager = makeManager(tokens)
        manager.setHosts([host])
        manager.setLocalPort(5001)
        _ = await waitFor(seconds: 6) { isUp(manager, host) && stdinLines(host).count == 1 }
        try? await Task.sleep(for: .milliseconds(300))
        let first = stdinLines(host)
        check("after up the Remote Machine receives exactly one line, the port and a 64 hex token", first.count == 1 && first.allSatisfy(isTokenLine),
              "\(first.count) lines, token-shaped: \(first.map(isTokenLine))")

        let firstToken = token(first.first)
        let status = await post(firstToken)
        check("a POST with the tunnel token is accepted", status == 200, "\(String(describing: status))")
        _ = await waitFor { lastSource() != nil }
        check("a tunnel request's source host is the tunnel's host, not X-VJ-Host, and keeps the pane",
              lastSource() == HookSource(pane: "%7", iterm: nil, host: host), "\(String(describing: lastSource()))")

        let localStatus = await post(config.token)
        _ = await waitFor { lastSource()?.host == "someone-else" }
        check("the app's own token is accepted and keeps the X-VJ-Host header's host",
              localStatus == 200 && lastSource() == HookSource(pane: "%7", iterm: nil, host: "someone-else"), "\(String(describing: localStatus)) \(String(describing: lastSource()))")

        manager.setLocalPort(5002)
        _ = await waitFor(seconds: 6) { isUp(manager, host) && stdinLines(host).count == 2 }
        let second = stdinLines(host)
        let secondToken = token(second.last)
        check("a relaunch sends a different token", second.count == 2 && second.allSatisfy(isTokenLine) && secondToken != firstToken, "\(second.count) lines")
        let oldStatus = await post(firstToken), newStatus = await post(secondToken)
        check("after a relaunch the old token gets 401 and the new one 200", oldStatus == 401 && newStatus == 200, "\(String(describing: oldStatus)) \(String(describing: newStatus))")

        manager.stopAll()
        let stoppedStatus = await post(secondToken)
        check("after stopAll the last token gets 401", stoppedStatus == 401, "\(String(describing: stoppedStatus))")
        check("stopAll leaves no token in the table", tokens.isEmpty)

        let busyManager = makeManager(tokens)
        let busy = "busy@192.0.2.27"
        busyManager.setHosts([busy])
        busyManager.setLocalPort(5001)
        let clean = await waitFor(seconds: 6) { downReason(busyManager, busy) != nil && tokens.isEmpty }
        check("a tunnel that goes down leaves no token that is accepted", clean, "\(String(describing: busyManager.phases[busy]))")
        busyManager.stopAll()
    }

    private final class Box<Value> {
        var value: Value
        var lastRetryAt = Date.distantPast
        init(_ value: Value) { self.value = value }
    }
}
