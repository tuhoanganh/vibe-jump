import CoreFoundation
import Foundation

/// One remote machine the owner keeps. `user@host` is the key the tunnel, the Telegram token
/// `vm:<key>`, custom names, and topics all share, so `user` and `host` never change.
struct RemoteHost: Equatable, Hashable {
    let user: String
    let host: String
    /// Validated ssh option tokens, space separated, as `ssh` takes them. Edit changes this and
    /// `connect`; `user` and `host` stay put because they are the key.
    var sshOptions: String
    var connect: Bool

    var key: String { "\(user)@\(host)" }
    var id: String { key }

    /// Parses an external pair with the engine's rules. A value that fails is reported, never
    /// stored, so no bad user or host reaches the tunnel or a shell.
    static func validated(user: String, host: String, sshOptions: String = "", connect: Bool = true) -> Result<RemoteHost, RemoteHostError> {
        guard user.range(of: userPattern, options: .regularExpression) != nil else { return .failure(.user(user)) }
        guard host.range(of: hostPattern, options: .regularExpression) != nil else { return .failure(.host(host)) }
        return .success(RemoteHost(user: user, host: host, sshOptions: SSHOptions.sanitized(sshOptions), connect: connect))
    }

    // The engine's `add_pref_host` user rule.
    private static let userPattern = "^[A-Za-z0-9_][A-Za-z0-9_.-]*$"
    // The engine's `vj_host_ok` character rule, minus `@`: a bare host name or IPv4 literal. A
    // colon means IPv6, which every engine verb refuses, so the store rejects it at the boundary.
    private static let hostPattern = "^[A-Za-z0-9][A-Za-z0-9_.-]*$"
}

enum RemoteHostError: Error, Equatable {
    case user(String)
    case host(String)
}

/// The engine's `vj_parse_opts` allowlist, token for token. Anything `ssh` could read as a flag,
/// including `ProxyCommand` and `LocalCommand`, is dropped instead of passed on.
enum SSHOptions {
    /// The three fields the Add and Edit sheet edits. `other` holds every token that is not `-p`
    /// or `-i`, so a split and a compose round-trip.
    struct Fields: Equatable {
        var port = ""
        var identity = ""
        var other = ""
    }

    /// The fields as the owner typed them, before the allowlist. The Test connection sends this, so
    /// the engine can report how many tokens it drops.
    static func raw(port: String, identity: String, other: String) -> String {
        var parts: [String] = []
        let port = port.trimmingCharacters(in: .whitespacesAndNewlines)
        let identity = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        let other = other.trimmingCharacters(in: .whitespacesAndNewlines)
        if !port.isEmpty { parts += ["-p", port] }
        if !identity.isEmpty { parts += ["-i", identity] }
        if !other.isEmpty { parts.append(other) }
        return parts.joined(separator: " ")
    }

    /// The saved form: always sanitized, so no flag `ssh` could read as a command reaches the file.
    static func compose(port: String, identity: String, other: String) -> String {
        sanitized(raw(port: port, identity: identity, other: other))
    }

    static func split(_ options: String) -> Fields {
        let tokens = options.split(whereSeparator: \.isWhitespace).map(String.init)
        var fields = Fields()
        var rest: [String] = []
        var index = 0
        while index < tokens.count {
            switch tokens[index] {
            case "-p" where index + 1 < tokens.count:
                fields.port = tokens[index + 1]
                index += 2
            case "-i" where index + 1 < tokens.count:
                fields.identity = tokens[index + 1]
                index += 2
            default:
                rest.append(tokens[index])
                index += 1
            }
        }
        fields.other = rest.joined(separator: " ")
        return fields
    }

    /// How many tokens `sanitized` removes, so the sheet can say what it will not pass on.
    static func droppedTokens(_ raw: String) -> Int {
        raw.split(whereSeparator: \.isWhitespace).count - sanitized(raw).split(whereSeparator: \.isWhitespace).count
    }

    private static let allowedKeys: Set<String> = [
        "port", "identityfile", "identitiesonly", "user", "proxyjump",
        "stricthostkeychecking", "userknownhostsfile", "serveraliveinterval",
        "serveralivecountmax", "hostkeyalgorithms", "pubkeyacceptedalgorithms",
        "preferredauthentications",
    ]

    static func sanitized(_ raw: String) -> String {
        let tokens = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        var kept: [String] = []
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            switch token {
            case "-4", "-6":
                kept.append(token)
            case "-p":
                if let value = value(after: index, in: tokens) {
                    if isPort(value) { kept += ["-p", value] }
                    index += 1
                }
            case "-i":
                if let value = value(after: index, in: tokens) {
                    if matches(value, "^[~A-Za-z0-9_./-]+$") { kept += ["-i", value] }
                    index += 1
                }
            case "-J":
                if let value = value(after: index, in: tokens) {
                    if matches(value, "^[A-Za-z0-9_.@:,-]+$"), !value.hasPrefix("-") { kept += ["-J", value] }
                    index += 1
                }
            case "-o":
                if let value = value(after: index, in: tokens) {
                    if let option = option(value) { kept += ["-o", option] }
                    index += 1
                }
            default:
                break
            }
            index += 1
        }
        return kept.joined(separator: " ")
    }

    private static func value(after index: Int, in tokens: [String]) -> String? {
        index + 1 < tokens.count ? tokens[index + 1] : nil
    }

    private static func option(_ token: String) -> String? {
        guard let equal = token.firstIndex(of: "=") else { return nil }
        let key = String(token[..<equal]), value = String(token[token.index(after: equal)...])
        guard matches(key, "^[A-Za-z]+$"), allowedKeys.contains(key.lowercased()),
              matches(value, "^[A-Za-z0-9_.@:,/+-]+$") else { return nil }
        if key.lowercased() == "port", !isPort(value) { return nil }
        if key.lowercased() == "proxyjump", value.hasPrefix("-") { return nil }
        return "\(key)=\(value)"
    }

    private static func isPort(_ value: String) -> Bool {
        guard matches(value, "^[0-9]{1,5}$"), let port = Int(value) else { return false }
        return port >= 1 && port <= 65535
    }

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: pattern, options: .regularExpression) != nil
    }
}

enum RemoteHostStoreError: Error, Equatable {
    case duplicateKey(String)
    case malformedFile(String)
}

/// Owns `remotes.json`. The file is written atomically at 0600, and every entry is validated on
/// the way in and out, so the store never hands back a host the engine would refuse.
final class RemoteHostStore {
    let url: URL

    init(url: URL = RemoteHosts.location) {
        self.url = url
    }

    var exists: Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    func load() throws -> [RemoteHost] {
        let data = try Data(contentsOf: url)
        if data.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) }) { return [] }
        let file: StoredFile
        do {
            file = try JSONDecoder().decode(StoredFile.self, from: data)
        } catch {
            throw RemoteHostStoreError.malformedFile(String(describing: error))
        }
        var seen = Set<String>()
        var hosts: [RemoteHost] = []
        for entry in file.hosts {
            guard let user = entry.user, let host = entry.host,
                  case .success(let remote) = RemoteHost.validated(user: user, host: host, sshOptions: entry.sshOptions ?? "", connect: entry.connect ?? true),
                  seen.insert(remote.key).inserted else { continue }
            hosts.append(remote)
        }
        return hosts
    }

    func save(_ hosts: [RemoteHost]) throws {
        var seen = Set<String>()
        for host in hosts {
            guard seen.insert(host.key).inserted else { throw RemoteHostStoreError.duplicateKey(host.key) }
        }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(StoredFile(hosts: hosts.map(StoredEntry.init)))
        data.append(0x0A)
        // chmod the temp file before rename(2) swaps it in, so the saved file is never briefly readable by others.
        let temporary = directory.appendingPathComponent(".remotes.json.\(UUID().uuidString).tmp")
        try data.write(to: temporary)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        let moved = temporary.path.withCString { from in url.path.withCString { to in rename(from, to) } }
        let code = errno
        try? FileManager.default.removeItem(at: temporary)
        guard moved == 0 else { throw RemoteHostStoreError.malformedFile("rename failed: errno \(code)") }
    }

    private struct StoredFile: Codable {
        var hosts: [StoredEntry]
    }

    private struct StoredEntry: Codable {
        var user: String?
        var host: String?
        var sshOptions: String?
        var connect: Bool?

        init(_ remote: RemoteHost) {
            user = remote.user
            host = remote.host
            sshOptions = remote.sshOptions
            connect = remote.connect
        }
    }
}

struct VibeIslandSnapshot: Equatable {
    var preference: String?
    var tunnelTargets: [String]
}

/// Where the launch import reads Vibe Island. A counting reader in the self-test stands in for the
/// real one, so no test ever touches the preference or the tunnel files.
protocol VibeIslandSource {
    func snapshot() -> VibeIslandSnapshot
}

struct SystemVibeIslandSource: VibeIslandSource {
    /// CFPreferences returns `sshRemoteHosts` as `__NSCFData`, not a string: Vibe Island writes raw
    /// UTF-8 JSON bytes, or base64 text bytes. Convert here so `VibeIslandImport` stays a pure
    /// String parser. The engine reads the same value through `plutil` and base64-decodes it.
    static func preferenceText(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        guard let data = value as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func snapshot() -> VibeIslandSnapshot {
        let preference = Self.preferenceText(CFPreferencesCopyAppValue("sshRemoteHosts" as CFString, "app.vibeisland.macos" as CFString))
        let directory = NSString(string: "~/.vibe-island/ssh/tunnels").expandingTildeInPath
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        let targets = names.filter { $0.hasSuffix(".json") }.compactMap { name -> String? in
            let path = (directory as NSString).appendingPathComponent(name)
            guard let data = FileManager.default.contents(atPath: path),
                  let parsed = try? JSONSerialization.jsonObject(with: data),
                  let object = parsed as? [String: Any] else { return nil }
            return object["sshTarget"] as? String
        }
        return VibeIslandSnapshot(preference: preference, tunnelTargets: targets.sorted())
    }
}

struct VibeIslandImportResult: Equatable {
    var hosts: [RemoteHost]
    var skipped: Int
}

enum VibeIslandImport {
    /// Pure. `sshRemoteHosts` is base64(JSON array) or a raw JSON array. Keeps the deployed
    /// entries and adds tunnel targets the list does not already hold.
    static func hosts(pref: String?, tunnelTargets: [String]) -> VibeIslandImportResult {
        var hosts: [RemoteHost] = []
        var seen = Set<String>()
        var imported = 0
        var prefEntries = 0
        if let pref, let records = decode(pref) {
            prefEntries = records.count
            for record in records {
                guard record.deployed == true,
                      let user = record.user, let host = record.host,
                      case .success(let remote) = RemoteHost.validated(user: user, host: host, sshOptions: record.sshOptions ?? "", connect: record.autoConnect ?? true),
                      seen.insert(remote.key).inserted else { continue }
                hosts.append(remote)
                imported += 1
            }
        }
        for target in tunnelTargets {
            guard let at = target.firstIndex(of: "@") else { continue }
            let user = String(target[..<at]), host = String(target[target.index(after: at)...])
            guard case .success(let remote) = RemoteHost.validated(user: user, host: host),
                  seen.insert(remote.key).inserted else { continue }
            hosts.append(remote)
        }
        return VibeIslandImportResult(hosts: hosts, skipped: prefEntries - imported)
    }

    private struct Record: Decodable {
        var user: String?
        var host: String?
        var sshOptions: String?
        var deployed: Bool?
        var autoConnect: Bool?
    }

    private static func decode(_ pref: String) -> [Record]? {
        let trimmed = pref.trimmingCharacters(in: .whitespacesAndNewlines)
        let json: String
        if trimmed.hasPrefix("[") {
            json = trimmed
        } else {
            guard let data = Data(base64Encoded: trimmed), let decoded = String(data: data, encoding: .utf8) else { return nil }
            json = decoded
        }
        return try? JSONDecoder().decode([Record].self, from: Data(json.utf8))
    }
}

enum RemoteHosts {
    /// `~/.config/vibe-jump/remotes.json`, or `<support dir>/remotes.json` in a test instance.
    static func location(supportDirOverride: String?) -> URL {
        if let override = supportDirOverride, !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true).appendingPathComponent("remotes.json")
        }
        return URL(fileURLWithPath: NSString(string: "~/.config/vibe-jump/remotes.json").expandingTildeInPath)
    }

    static var location: URL {
        let override = ProcessInfo.processInfo.environment["VIBE_JUMP_SUPPORT_DIR"]
        return location(supportDirOverride: override?.isEmpty == true ? nil : override)
    }

    /// Imports once, when `remotes.json` is absent, and writes the file even for an empty list so a
    /// later launch never reads Vibe Island again. A nil source is a test instance, which never
    /// touches the real preference or tunnel files.
    @discardableResult
    static func importIfNeeded(store: RemoteHostStore, source: VibeIslandSource?) -> VibeIslandImportResult? {
        guard !store.exists, let source else { return nil }
        let snapshot = source.snapshot()
        let result = VibeIslandImport.hosts(pref: snapshot.preference, tunnelTargets: snapshot.tunnelTargets)
        do {
            try store.save(result.hosts)
            AppLog.write("remotes import vibe-island hosts=\(result.hosts.count) skipped=\(result.skipped)")
            return result
        } catch {
            AppLog.write("remotes import failed: \(error)")
            return nil
        }
    }
}
