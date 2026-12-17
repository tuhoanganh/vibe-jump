import Foundation

enum Grouping: String, CaseIterable, Identifiable {
    case host, project

    static let key = "group.by"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .host: "Host"
        case .project: "Project"
        }
    }

    init(defaults: UserDefaults) {
        self = Grouping(rawValue: defaults.string(forKey: Self.key) ?? "") ?? .host
    }

    func save(to defaults: UserDefaults) {
        defaults.set(rawValue, forKey: Self.key)
    }
}

enum RenameTarget: Equatable {
    case session(String)
    case host(String)
}

enum NameKey {
    static func pane(host: String, session: String) -> String { "pane|\(host)|\(session)" }
    static func hook(host: String, sessionId: String) -> String { "hook|\(host)|\(sessionId)" }

    static func parse(_ raw: String) -> NameKeyTarget? {
        let parts = raw.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let host = String(parts[1]), value = String(parts[2])
        switch String(parts[0]) {
        case "pane": return .pane(host: host, session: value)
        case "hook": return .hook(host: host, sessionId: value)
        default: return nil
        }
    }
}

enum NameKeyTarget: Equatable {
    case pane(host: String, session: String)
    case hook(host: String, sessionId: String)
}

/// Custom names keyed by a stable id: a pane-backed session by host and tmux session, a hook-only session by host and Claude session id, a host by its key.
struct DisplayNames: Equatable {
    private(set) var sessions: [String: String]
    private(set) var hosts: [String: String]

    enum Key {
        static let sessions = "names.sessions"
        static let hosts = "names.hosts"
    }

    init(sessions: [String: String] = [:], hosts: [String: String] = [:]) {
        self.sessions = Self.cleaned(sessions)
        self.hosts = Self.cleaned(hosts)
    }

    init(defaults: UserDefaults) {
        self.init(sessions: defaults.dictionary(forKey: Key.sessions) as? [String: String] ?? [:],
                  hosts: defaults.dictionary(forKey: Key.hosts) as? [String: String] ?? [:])
    }

    var isEmpty: Bool { sessions.isEmpty && hosts.isEmpty }

    func session(_ key: String) -> String? { sessions[key] }
    func host(_ key: String) -> String? { hosts[key] }

    /// A blank name removes the override.
    mutating func rename(_ raw: String, for target: RenameTarget) {
        let name = Self.trimmed(raw)
        switch target {
        case .session(let key): sessions[key] = name
        case .host(let key): hosts[key] = name
        }
    }

    func save(to defaults: UserDefaults) {
        defaults.set(sessions, forKey: Key.sessions)
        defaults.set(hosts, forKey: Key.hosts)
    }

    private static func cleaned(_ names: [String: String]) -> [String: String] {
        names.compactMapValues(Self.trimmed)
    }

    static func trimmed(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }
}

/// Names for OmniRoute accounts, kept on this Local Machine and keyed by OmniRoute's connection id, which is all OmniRoute sends to tell accounts apart.
struct AccountLabels: Equatable {
    static let key = "names.accounts"

    private(set) var labels: [String: String]

    init(_ labels: [String: String] = [:]) {
        self.labels = labels.compactMapValues(DisplayNames.trimmed)
    }

    init(defaults: UserDefaults) {
        self.init(defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:])
    }

    func label(_ id: String) -> String? { labels[id] }

    /// A blank name removes the label.
    mutating func rename(_ id: String, to raw: String) {
        labels[id] = DisplayNames.trimmed(raw)
    }

    func save(to defaults: UserDefaults) {
        defaults.set(labels, forKey: Self.key)
    }
}

/// OmniRoute accounts pinned to the top of the account list, in the order they were pinned, by connection id.
/// A pin outlives its account leaving OmniRoute, so the account comes back pinned.
struct AccountPins: Equatable {
    static let key = "usage.pinned"

    private(set) var ids: [String]

    init(_ ids: [String] = []) { self.ids = ids }

    init(defaults: UserDefaults) {
        self.init(defaults.stringArray(forKey: Self.key) ?? [])
    }

    func contains(_ id: String) -> Bool { ids.contains(id) }

    mutating func set(_ id: String, pinned: Bool) {
        if !pinned { ids.removeAll { $0 == id } }
        else if !ids.contains(id) { ids.append(id) }
    }

    func save(to defaults: UserDefaults) {
        defaults.set(ids, forKey: Self.key)
    }
}

struct PanelSection: Identifiable {
    let key: String
    let label: String
    let cards: [SessionCard]
    let host: HostGroup?

    var id: String { "\(host == nil ? "project" : "host")|\(key)" }
}

extension SessionCard {
    var nameKey: String {
        switch target {
        case .pane(let session): NameKey.pane(host: session.host, session: session.session)
        case .iterm, .background, .none:
            sessionKey.map { NameKey.hook(host: $0.host, sessionId: $0.sessionId) } ?? id
        }
    }

    /// A custom name replaces the whole title. Otherwise the title names the project, or the host when the project heads the group.
    func title(_ grouping: Grouping) -> String {
        let parts = titleParts(grouping)
        return parts.prefix.map { "\($0) · \(parts.name)" } ?? parts.name
    }

    func titleParts(_ grouping: Grouping) -> (prefix: String?, name: String) {
        if let customTitle { return (nil, customTitle) }
        let prefix = switch grouping {
        case .host: project
        case .project: hostLabel
        }
        let shown = shownName
        return (prefix.isEmpty || prefix == shown ? nil : prefix, shown)
    }

    /// Custom name, then Claude's session name, then the session id's first eight characters, as `TopicNaming.name` orders them.
    /// A pane with no hook record yet has only its tmux name.
    private var shownName: String {
        guard let sessionKey else { return name }
        return TopicNaming.name(sessionId: sessionKey.sessionId, custom: nil, sessionName: sessionName)
    }
}
