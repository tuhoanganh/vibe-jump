import Foundation

/// One live token per tunneled host. A token proves a hook event came through that host's tunnel.
final class TunnelTokens: @unchecked Sendable {
    private let lock = NSLock()
    private var byHost: [String: String] = [:]

    /// Replaces any previous token for `host`. Nil when no randomness is available, and then the host has no token.
    func issue(for host: String) -> String? {
        let token = try? HookServerConfig.makeToken()
        lock.withLock { byHost[host] = token }
        return token
    }

    func revoke(_ host: String) {
        lock.withLock { _ = byHost.removeValue(forKey: host) }
    }

    func revokeAll() {
        lock.withLock { byHost.removeAll() }
    }

    var isEmpty: Bool { lock.withLock { byHost.isEmpty } }

    /// Compares against every entry in constant time per entry, never by dictionary lookup on the token.
    func host(for token: String) -> String? {
        lock.withLock {
            var found: String?
            for (host, candidate) in byHost where HookGate.constantTimeEquals(token, candidate) { found = host }
            return found
        }
    }
}
