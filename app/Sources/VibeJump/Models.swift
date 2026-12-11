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
    /// The list's `connect` flag. An older engine omits it, so an absent value means connected.
    let connect: Bool
    /// The remote setup version the host reports, or nil when it did not answer or is not set up.
    let setupVersion: Int?

    var id: String { key }

    private enum CodingKeys: String, CodingKey { case key, label, source, reachable, connect, setupVersion }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? key
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
        reachable = try c.decodeIfPresent(Bool.self, forKey: .reachable) ?? true
        connect = try c.decodeIfPresent(Bool.self, forKey: .connect) ?? true
        setupVersion = try c.decodeIfPresent(Int.self, forKey: .setupVersion)
    }
}

struct Snapshot: Decodable {
    let version: Int
    let generatedAt: Date
    /// The setup version the installed `remote-setup.sh` writes, so a host can be compared to it.
    let remoteSetupVersion: Int?
    let hosts: [HostInfo]
    let sessions: [Session]

    private enum CodingKeys: String, CodingKey { case version, generatedAt, remoteSetupVersion, hosts, sessions }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        generatedAt = Date(timeIntervalSince1970: try c.decodeIfPresent(Double.self, forKey: .generatedAt) ?? Date().timeIntervalSince1970)
        remoteSetupVersion = try c.decodeIfPresent(Int.self, forKey: .remoteSetupVersion)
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

enum CardStatus: Equatable {
    case starting, working, thinking, compacting, rateLimited, error(String), waiting, permission(tool: String), question, done, ended, idle, unknown

    init(phase: SessionPhase) {
        switch phase {
        case .starting: self = .starting
        case .working: self = .working
        case .thinking: self = .thinking
        case .compacting: self = .compacting
        case .failed(let error): self = error == "rate_limit" ? .rateLimited : .error(error)
        case .waitingInput: self = .waiting
        case .needsPermission(let ask): self = .permission(tool: ask.tool.name)
        case .answeringQuestion: self = .question
        case .done: self = .done
        case .ended: self = .ended
        }
    }

    init(polled: SessionStatus) {
        switch polled {
        case .working: self = .working
        case .idle: self = .idle
        case .unknown: self = .unknown
        }
    }

    var label: String {
        switch self {
        case .starting: "starting"
        case .working: "working"
        case .thinking: "thinking"
        case .compacting: "compacting"
        case .rateLimited: "rate-limited"
        case .error(let error): "error · \(error.replacingOccurrences(of: "_", with: " "))"
        case .waiting: "waiting for you"
        case .permission(let tool): tool == PlanPrompt.toolName ? "plan ready for review" : "needs approval · \(tool)"
        case .question: "asking a question"
        case .done: "done"
        case .ended: "ended"
        case .idle: "idle"
        case .unknown: ""
        }
    }

    var pulses: Bool { [.working, .thinking, .compacting, .starting].contains(self) }
}

enum CardTarget: Equatable {
    case pane(Session)
    case iterm(String)
    case background(id: String, name: String?)
    case none

    static func background(agent: LocalAgent?) -> CardTarget? {
        guard let agent, agent.kind == "background", let id = agent.id,
              id.range(of: "^[0-9a-f]{8}$", options: .regularExpression) != nil else { return nil }
        return .background(id: id, name: agent.name.flatMap { $0.isEmpty ? nil : $0 })
    }

    static func iterm(hookValue value: String) -> CardTarget {
        let id = value.split(separator: ":", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        let uuid = "^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$"
        return id.range(of: uuid, options: .regularExpression) != nil ? .iterm(id) : .none
    }
}

struct SessionCard: Identifiable, Equatable {
    let id: String
    let host: String
    let hostLabel: String
    let name: String
    let customTitle: String?
    /// Claude's own title for the session, from the statusLine. Never the `claude agents` placeholder.
    let sessionName: String?
    let cwd: String
    let status: CardStatus
    let since: Date
    let target: CardTarget
    let sessionKey: SessionKey?
    let ask: CardAsk?
    let reply: String?
    let lastPrompt: String?
    let model: String?
    let effortLabel: String?
    let fullReply: String?
    let work: SessionWork

    var heldPrompt: HeldPrompt? { ask?.prompt }
    var heldAskId: UUID? { ask?.id }
    var asksQuestion: Bool { if case .question? = heldPrompt { true } else { false } }
    var asksPlan: Bool { if case .plan? = heldPrompt { true } else { false } }

    var session: Session? {
        if case .pane(let session) = target { session } else { nil }
    }

    init(row: SessionRow, hostLabels: [String: String], agents: [String: LocalAgent] = [:], held: [SessionKey: HeldAsk] = [:],
         names: DisplayNames = DisplayNames()) {
        switch row {
        case .polled(let session, let live):
            id = session.id
            host = session.host
            hostLabel = names.host(session.host) ?? hostLabels[session.host] ?? session.hostLabel
            name = session.name
            customTitle = names.session(NameKey.pane(host: session.host, session: session.session))
            cwd = session.cwd
            status = live?.status ?? CardStatus(polled: session.status)
            since = max(live?.lastEventAt ?? .distantPast, session.activity)
            target = .pane(session)
            sessionKey = live?.key
            reply = live.flatMap { ReplySummary.text(for: $0.phase) }
        case .hookOnly(let live):
            id = "hook|\(live.key.host)|\(live.key.sessionId)"
            host = live.key.host
            let listedLabel = live.key.host == SessionKey.local ? SessionKey.localLabel : hostLabels[live.key.host] ?? live.key.host
            hostLabel = names.host(live.key.host) ?? listedLabel
            customTitle = names.session(NameKey.hook(host: live.key.host, sessionId: live.key.sessionId))
            let agent = live.key.host == SessionKey.local ? agents[live.key.sessionId] : nil
            name = Self.project(of: live.cwd) ?? String(live.key.sessionId.prefix(8))
            cwd = live.cwd
            status = live.status
            since = live.lastEventAt
            sessionKey = live.key
            reply = ReplySummary.text(for: live.phase)
            if let background = CardTarget.background(agent: agent) {
                target = background
            } else if live.key.host == SessionKey.local, case .iterm(let value)? = live.place {
                target = .iterm(hookValue: value)
            } else {
                target = .none
            }
        }
        let record: LiveSession?
        switch row {
        case .polled(_, let live): record = live
        case .hookOnly(let live): record = live
        }
        work = record?.work ?? SessionWork()
        sessionName = record?.sessionName
        lastPrompt = record?.lastPrompt
        model = record?.model.map(ModelName.readable)
        effortLabel = record?.effort.map(SessionEffort.label)
        if case .done(let message)? = record?.phase { fullReply = message } else { fullReply = nil }
        ask = sessionKey.flatMap { held[$0]?.card }
    }

    var project: String { Self.project(of: cwd) ?? "" }

    var shortCwd: String {
        for root in ["/Users/", "/home/"] where cwd.hasPrefix(root) {
            let rest = cwd.dropFirst(root.count)
            return "~" + rest.drop { $0 != "/" }
        }
        return cwd
    }

    private static func project(of cwd: String) -> String? {
        let last = cwd.split(separator: "/").last.map(String.init)
        return last?.isEmpty == false ? last : nil
    }
}

enum ToolPreview {
    private static let primary = ["Bash": "command", "Edit": "file_path", "Write": "file_path", "Read": "file_path", "NotebookEdit": "file_path",
                                  "WebFetch": "url", "Grep": "pattern", "Glob": "pattern"]

    static func line(for tool: ToolCall) -> String {
        guard case .object(let input) = tool.input else { return "" }
        func string(_ key: String) -> String? { if case .string(let s)? = input[key] { s } else { nil } }
        let value = primary[tool.name].flatMap(string) ?? input.keys.sorted().lazy.compactMap(string).first ?? ""
        return String(value.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(400))
    }
}

enum SessionFilter {
    static func apply(_ cards: [SessionCard], query: String) -> [SessionCard] {
        let tokens = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return cards }
        return cards.filter { c in
            let haystack = [c.name, c.customTitle ?? "", c.sessionName ?? "", c.hostLabel, c.session?.session ?? "", c.cwd, c.session?.title ?? ""]
                .joined(separator: "\u{1}")
            return tokens.allSatisfy { haystack.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }
}

struct HostGroup: Identifiable {
    let key: String
    let label: String
    let reachable: Bool
    let cards: [SessionCard]
    let tunnel: TunnelPhase?
    let usage: HostUsage?
    /// OmniRoute's accounts for This Machine, when OmniRoute answered.
    let accounts: UsageBoard?

    var id: String { key }

    static func build(hosts: [HostInfo], cards: [SessionCard], includeEmpty: Bool, tunnels: [String: TunnelPhase] = [:],
                      usage: [String: HostUsage] = [:], accounts: UsageBoard? = nil, names: DisplayNames = DisplayNames()) -> [HostGroup] {
        let snapshotKeys = Set(hosts.map(\.key))
        var order = hosts.map(\.key)
        for c in cards where c.host != SessionKey.local && !order.contains(c.host) { order.append(c.host) }
        let localShown = usage[SessionKey.local] != nil || accounts != nil
        if cards.contains(where: { $0.host == SessionKey.local }) || (includeEmpty && localShown) { order.append(SessionKey.local) }
        return order.compactMap { key in
            let info = hosts.first { $0.key == key }
            let mine = cards.filter { $0.host == key }
            let meterOnly = key == SessionKey.local && localShown
            guard !mine.isEmpty || (includeEmpty && (snapshotKeys.contains(key) || meterOnly)) else { return nil }
            return HostGroup(
                key: key,
                label: names.host(key) ?? info?.label ?? mine.first?.hostLabel ?? (key == SessionKey.local ? SessionKey.localLabel : key),
                reachable: info?.reachable ?? true,
                cards: mine,
                tunnel: tunnels[key],
                usage: usage[key],
                accounts: key == SessionKey.local ? accounts : nil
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
