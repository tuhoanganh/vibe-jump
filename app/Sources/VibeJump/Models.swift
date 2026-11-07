import Foundation

enum SessionStatus: String, Decodable {
    case working, idle, unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = SessionStatus(rawValue: raw) ?? .unknown
    }
}

struct Session: Decodable, Identifiable, Hashable {
    let id: String
    let host: String
    let hostLabel: String
    let session: String
    let name: String
    let pane: String
    let attached: Bool
    let activity: Date
    let cwd: String
    let title: String
    let status: SessionStatus

    private enum CodingKeys: String, CodingKey {
        case id, host, hostLabel, session, name, pane, attached, activity, cwd, title, status
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        host = try c.decode(String.self, forKey: .host)
        hostLabel = try c.decodeIfPresent(String.self, forKey: .hostLabel) ?? host
        session = try c.decode(String.self, forKey: .session)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? session
        pane = try c.decode(String.self, forKey: .pane)
        attached = try c.decodeIfPresent(Bool.self, forKey: .attached) ?? false
        activity = Date(timeIntervalSince1970: try c.decodeIfPresent(Double.self, forKey: .activity) ?? 0)
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        status = try c.decodeIfPresent(SessionStatus.self, forKey: .status) ?? .unknown
    }
}

struct HostInfo: Decodable, Identifiable, Hashable {
    let key: String
    let label: String
    let source: String
    let reachable: Bool

    var id: String { key }

    private enum CodingKeys: String, CodingKey { case key, label, source, reachable }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? key
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
        reachable = try c.decodeIfPresent(Bool.self, forKey: .reachable) ?? true
    }
}

struct Snapshot: Decodable {
    let version: Int
    let generatedAt: Date
    let hosts: [HostInfo]
    let sessions: [Session]

    private enum CodingKeys: String, CodingKey { case version, generatedAt, hosts, sessions }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        generatedAt = Date(timeIntervalSince1970: try c.decodeIfPresent(Double.self, forKey: .generatedAt) ?? Date().timeIntervalSince1970)
        hosts = try c.decodeIfPresent([HostInfo].self, forKey: .hosts) ?? []
        sessions = try c.decodeIfPresent([Session].self, forKey: .sessions) ?? []
    }
}

enum LoadState {
    case idle
    case loading(previous: Snapshot?)
    case loaded(Snapshot)
    case failed(message: String, previous: Snapshot?)

    var snapshot: Snapshot? {
        switch self {
        case .idle: return nil
        case .loading(let previous): return previous
        case .loaded(let snapshot): return snapshot
        case .failed(_, let previous): return previous
        }
    }
}

enum SessionFilter {
    static func apply(_ sessions: [Session], query: String) -> [Session] {
        let tokens = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return sessions }
        return sessions.filter { s in
            let haystack = [s.name, s.hostLabel, s.session, s.cwd, s.title].joined(separator: "\u{1}")
            return tokens.allSatisfy { haystack.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }
}

struct HostGroup: Identifiable {
    let key: String
    let label: String
    let reachable: Bool
    let sessions: [Session]

    var id: String { key }

    static func build(hosts: [HostInfo], sessions: [Session], includeEmpty: Bool) -> [HostGroup] {
        var order = hosts.map(\.key)
        for s in sessions where !order.contains(s.host) { order.append(s.host) }
        return order.compactMap { key in
            let info = hosts.first { $0.key == key }
            let mine = sessions.filter { $0.host == key }
            guard includeEmpty || !mine.isEmpty else { return nil }
            return HostGroup(
                key: key,
                label: info?.label ?? mine.first?.hostLabel ?? key,
                reachable: info?.reachable ?? true,
                sessions: mine
            )
        }
    }
}

func shortAge(since date: Date, now: Date = Date()) -> String {
    let s = max(0, Int(now.timeIntervalSince(date)))
    switch s {
    case ..<60: return "now"
    case ..<3600: return "\(s / 60)m"
    case ..<86400: return "\(s / 3600)h"
    default: return "\(s / 86400)d"
    }
}

enum NewSessionKind: String, CaseIterable, Identifiable {
    case claude, ssh

    var id: String { rawValue }

    var title: String {
        switch self {
        case .claude: return "Claude"
        case .ssh: return "SSH"
        }
    }

    var symbol: String {
        switch self {
        case .claude: return "sparkle"
        case .ssh: return "terminal"
        }
    }

    var actionTitle: String {
        switch self {
        case .claude: return "Start Claude"
        case .ssh: return "Open Shell"
        }
    }

    var engineCommand: String {
        switch self {
        case .claude: return "--new"
        case .ssh: return "--shell"
        }
    }

    var usesFolder: Bool { self == .claude }

    func directory(chosen: String) -> String { usesFolder ? chosen : "~" }
}
