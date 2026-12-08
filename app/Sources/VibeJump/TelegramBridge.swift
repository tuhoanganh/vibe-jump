import Combine
import Foundation

enum TopicState: String, Codable, Equatable, Sendable {
    case open, ended, archived, killed

    var isOpen: Bool { self == .open }
}

struct TopicRecord: Equatable, Sendable {
    var threadId: Int
    var title: String
    var state: TopicState
    var updatedAt: Date
}

struct TopicMap: Equatable, Sendable {
    var records: [SessionKey: TopicRecord] = [:]

    subscript(_ key: SessionKey) -> TopicRecord? {
        get { records[key] }
        set { records[key] = newValue }
    }

    var ownedThreads: Set<Int> { Set(records.values.map(\.threadId)) }
}

struct TopicView: Equatable, Sendable {
    var title: String
    var state: TopicState
}

enum TopicOpKind: String, Sendable {
    case create, close, reopen, rename
}

struct TopicOpKey: Hashable, Sendable {
    let kind: TopicOpKind
    let topic: SessionKey
}

enum TopicOp: Equatable, Sendable {
    case create(SessionKey, title: String, iconColor: Int)
    case rename(SessionKey, threadId: Int, title: String)
    case close(SessionKey, threadId: Int, state: TopicState)
    case reopen(SessionKey, threadId: Int)

    var key: SessionKey {
        switch self {
        case .create(let key, _, _), .rename(let key, _, _), .close(let key, _, _), .reopen(let key, _):
            key
        }
    }

    var kind: TopicOpKind {
        switch self {
        case .create: .create
        case .rename: .rename
        case .close: .close
        case .reopen: .reopen
        }
    }

    var opKey: TopicOpKey { TopicOpKey(kind: kind, topic: key) }

    var queueKey: String {
        "topic:\(kind.rawValue):\(key.host):\(key.sessionId)"
    }

    var queuePriority: TelegramPriority { .lifecycle }

    /// A lifecycle op may repeat the same call after an intervening state change, as a reopen does after a close.
    var dedupe: Bool { false }

    func calls(chatId: Int64) -> [TelegramCall] {
        switch self {
        case .create(_, let title, let iconColor):
            return [.json("createForumTopic", ["chat_id": chatId, "name": title, "icon_color": iconColor])]
        case .rename(_, let threadId, let title):
            return [.json("editForumTopic", ["chat_id": chatId, "message_thread_id": threadId, "name": title])]
        case .close(_, let threadId, let state):
            var calls: [TelegramCall] = []
            if state == .ended {
                calls.append(.json("sendMessage", ["chat_id": chatId, "message_thread_id": threadId,
                                                   "text": "Session ended", "disable_notification": true]))
            }
            calls.append(.json("closeForumTopic", ["chat_id": chatId, "message_thread_id": threadId]))
            return calls
        case .reopen(_, let threadId):
            return [.json("reopenForumTopic", ["chat_id": chatId, "message_thread_id": threadId])]
        }
    }

    func telegramOp(chatId: Int64, onResult: @escaping @Sendable (TelegramResult) -> Void) -> TelegramOp {
        TelegramOp(key: queueKey, priority: queuePriority, calls: calls(chatId: chatId),
                   dedupe: dedupe, onResult: onResult)
    }
}

enum TelegramTopicStyle {
    static let macIconColor = 0x6FB9F0
}

enum TopicNaming {
    static let limit = 128

    static func title(cwd: String, sessionId: String, custom: String?, listed: String?) -> String {
        let short = String(sessionId.prefix(8))
        let folder = folder(cwd) ?? short
        var name = trimmed(custom) ?? trimmed(listed)
        if name == nil || name == folder { name = short }
        let full = folder == name ? folder : "\(folder) · \(name!)"
        return cut(full, to: limit)
    }

    static func folder(_ cwd: String) -> String? {
        guard let last = cwd.split(separator: "/", omittingEmptySubsequences: true).last else { return nil }
        let name = String(last)
        return name.isEmpty ? nil : name
    }

    static func cut(_ text: String, to limit: Int) -> String {
        let scalars = text.unicodeScalars
        guard scalars.count > limit else { return text }
        var result = ""
        result.unicodeScalars.append(contentsOf: scalars.prefix(limit))
        return result
    }

    private static func trimmed(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}

enum TopicPlan {
    static func diff(views: [SessionKey: TopicView], map: TopicMap, inflight: Set<TopicOpKey>,
                     iconColor: Int = TelegramTopicStyle.macIconColor) -> [TopicOp] {
        var ops: [TopicOp] = []
        let ordered = views.sorted { ($0.key.host, $0.key.sessionId) < ($1.key.host, $1.key.sessionId) }
        for (key, view) in ordered {
            guard let record = map[key] else {
                if !inflight.contains(TopicOpKey(kind: .create, topic: key)) {
                    ops.append(.create(key, title: view.title, iconColor: iconColor))
                }
                continue
            }
            if record.state.isOpen && !view.state.isOpen {
                if !inflight.contains(TopicOpKey(kind: .close, topic: key)) {
                    ops.append(.close(key, threadId: record.threadId, state: view.state))
                }
            } else if !record.state.isOpen && view.state.isOpen {
                if !inflight.contains(TopicOpKey(kind: .reopen, topic: key)) {
                    ops.append(.reopen(key, threadId: record.threadId))
                }
            }
            if record.title != view.title, !inflight.contains(TopicOpKey(kind: .rename, topic: key)) {
                ops.append(.rename(key, threadId: record.threadId, title: view.title))
            }
        }
        return ops
    }
}

enum TopicPersistence {
    static let fileName = "telegram-topics.json"

    private struct Wire: Codable {
        var version: Int
        var topics: [WireTopic]
    }

    private struct WireTopic: Codable {
        var host: String
        var sessionId: String
        var threadId: Int
        var title: String
        var state: TopicState
        var updatedAt: Double
    }

    static func load(from dir: URL) -> TopicMap {
        let url = dir.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url),
              let wire = try? JSONDecoder().decode(Wire.self, from: data) else { return TopicMap() }
        var map = TopicMap()
        for topic in wire.topics {
            map.records[SessionKey(host: topic.host, sessionId: topic.sessionId)] =
                TopicRecord(threadId: topic.threadId, title: topic.title, state: topic.state,
                            updatedAt: Date(timeIntervalSince1970: topic.updatedAt))
        }
        return map
    }

    static func save(_ map: TopicMap, to dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let topics = map.records
            .sorted { ($0.key.host, $0.key.sessionId) < ($1.key.host, $1.key.sessionId) }
            .map {
                WireTopic(host: $0.key.host, sessionId: $0.key.sessionId, threadId: $0.value.threadId,
                          title: $0.value.title, state: $0.value.state,
                          updatedAt: $0.value.updatedAt.timeIntervalSince1970)
            }
        let data = try JSONEncoder().encode(Wire(version: 1, topics: topics))
        try HookInstaller.writeAtomically(data, to: dir.appendingPathComponent(fileName), mode: 0o600)
    }
}

/// The poller parses on a background thread, so ownership is read without touching the main actor.
final class TopicThreads: @unchecked Sendable {
    private let lock = NSLock()
    private var threads: Set<Int> = []

    func replace(_ new: Set<Int>) { lock.withLock { threads = new } }

    func contains(_ thread: Int?) -> Bool {
        guard let thread else { return true }
        return lock.withLock { threads.contains(thread) }
    }
}

protocol TopicTransport: Sendable {
    func send(_ op: TopicOp, completion: @escaping @Sendable (TelegramResult) -> Void)
}

struct QueueTopicTransport: TopicTransport {
    let bot: @Sendable () async -> TelegramBot?

    func send(_ op: TopicOp, completion: @escaping @Sendable (TelegramResult) -> Void) {
        Task {
            guard let bot = await bot() else {
                completion(.failed(description: "telegram disabled"))
                return
            }
            bot.queue.enqueue(op.telegramOp(chatId: bot.settings.chatId) { completion($0) })
        }
    }
}

struct TelegramBot: Sendable {
    let client: TelegramClient
    let queue: TelegramBotQueue
    let username: String
    let settings: TelegramPollSettings
}

@MainActor
final class TelegramBridge {
    private let store: SessionStore
    private let supportDir: URL
    private let iconColor: Int
    private let threads: TopicThreads
    private let isEnabled: @MainActor () -> Bool
    private let transport: TopicTransport
    private let log: @Sendable (String) -> Void
    private let clock: @Sendable () -> Date

    private(set) var map: TopicMap
    private var inflight: Set<TopicOpKey> = []
    private var ended: Set<SessionKey> = []
    private var running = false

    init(store: SessionStore, supportDir: URL, iconColor: Int = TelegramTopicStyle.macIconColor,
         threads: TopicThreads = TopicThreads(), isEnabled: @escaping @MainActor () -> Bool,
         transport: TopicTransport, clock: @escaping @Sendable () -> Date = { Date() },
         log: @escaping @Sendable (String) -> Void = { AppLog.write($0) }) {
        self.store = store
        self.supportDir = supportDir
        self.iconColor = iconColor
        self.threads = threads
        self.isEnabled = isEnabled
        self.transport = transport
        self.clock = clock
        self.log = log
        map = TopicPersistence.load(from: supportDir)
    }

    func start() {
        guard !running else { return }
        running = true
        threads.replace(map.ownedThreads)
        reconcile()
    }

    func handle(_ change: SessionChange) {
        switch change {
        case .dropped(let keys):
            ended.formUnion(keys)
        case .live:
            for (key, live) in store.live.records where key.host == SessionKey.local && !live.phase.isEnded {
                ended.remove(key)
            }
        case .archived, .names:
            break
        }
        reconcile()
    }

    func reconcile() {
        guard running, isEnabled() else { return }
        for op in TopicPlan.diff(views: views(), map: map, inflight: inflight, iconColor: iconColor) {
            dispatch(op)
        }
    }

    func finish(_ op: TopicOp, _ result: TelegramResult) {
        inflight.remove(op.opKey)
        switch result {
        case .ok(let reply):
            complete(op, reply)
        case .notModified where op.kind != .create:
            complete(op, TelegramReply())
        case .threadGone:
            forget(op)
        default:
            break
        }
    }

    func views() -> [SessionKey: TopicView] {
        var views: [SessionKey: TopicView] = [:]
        for (key, live) in store.live.records where key.host == SessionKey.local {
            let state: TopicState = live.phase.isEnded ? .ended : (store.archived.contains(key) ? .archived : .open)
            let custom = store.names.session(NameKey.hook(host: key.host, sessionId: key.sessionId))
            let listed = store.agents[key.sessionId]?.name
            views[key] = TopicView(title: TopicNaming.title(cwd: live.cwd, sessionId: key.sessionId,
                                                            custom: custom, listed: listed),
                                   state: state)
        }
        for key in ended where views[key] == nil {
            guard let record = map[key] else { continue }
            views[key] = TopicView(title: record.title, state: .ended)
        }
        return views
    }

    private func dispatch(_ op: TopicOp) {
        inflight.insert(op.opKey)
        transport.send(op) { [weak self] result in
            Task { @MainActor in self?.finish(op, result) }
        }
    }

    private func complete(_ op: TopicOp, _ reply: TelegramReply) {
        guard apply(op, reply) else { return }
        if let line = line(for: op) { log(line) }
        save()
        threads.replace(map.ownedThreads)
        reconcile()
    }

    private func forget(_ op: TopicOp) {
        guard let record = map[op.key] else { return }
        map[op.key] = nil
        log("tg topic gone \(sid8(op.key)) thread=\(record.threadId)")
        save()
        threads.replace(map.ownedThreads)
        reconcile()
    }

    private func apply(_ op: TopicOp, _ reply: TelegramReply) -> Bool {
        switch op {
        case .create(let key, let title, _):
            guard let threadId = reply.threadId else { return false }
            map[key] = TopicRecord(threadId: threadId, title: title, state: .open,
                                   updatedAt: Date())
        case .rename(let key, _, let title):
            guard var record = map[key] else { return false }
            record.title = title
            record.updatedAt = Date()
            map[key] = record
        case .close(let key, _, let state):
            guard var record = map[key] else { return false }
            record.state = state
            record.updatedAt = Date()
            map[key] = record
        case .reopen(let key, _):
            guard var record = map[key] else { return false }
            record.state = .open
            record.updatedAt = Date()
            map[key] = record
        }
        return true
    }

    private func line(for op: TopicOp) -> String? {
        let id = sid8(op.key)
        switch op {
        case .create(let key, _, _):
            return "tg topic create \(id) thread=\(map[key]?.threadId ?? 0)"
        case .rename(_, let threadId, _):
            return "tg topic rename \(id) thread=\(threadId)"
        case .close(_, let threadId, _):
            return "tg topic close \(id) thread=\(threadId)"
        case .reopen(_, let threadId):
            return "tg topic reopen \(id) thread=\(threadId)"
        }
    }

    private func sid8(_ key: SessionKey) -> String { String(key.sessionId.prefix(8)) }

    private func save() {
        try? TopicPersistence.save(map, to: supportDir)
    }
}

@MainActor
final class TelegramRuntime {
    private let settings: TelegramSettings
    private let store: SessionStore
    private let supportDir: URL
    private let tokenOverride: String?
    let threads = TopicThreads()
    private var bridge: TelegramBridge?
    private var poller: TelegramPoller?
    private var changeSink: AnyCancellable?
    private var cached: (key: String, bot: TelegramBot)?

    init(settings: TelegramSettings, store: SessionStore, supportDir: URL, tokenOverride: String? = nil) {
        self.settings = settings
        self.store = store
        self.supportDir = supportDir
        self.tokenOverride = tokenOverride
    }

    var enabled: Bool { settings.enabled && token() != nil }

    func start(polling: Bool = true) {
        guard bridge == nil else { return }
        let bridge = TelegramBridge(
            store: store, supportDir: supportDir, threads: threads,
            isEnabled: { [weak self] in self?.enabled ?? false },
            transport: QueueTopicTransport(bot: { [weak self] in await self?.bot() }))
        self.bridge = bridge
        bridge.start()
        changeSink = store.changeFeed.sink { [weak self] change in
            MainActor.assumeIsolated {
                self?.bridge?.handle(change)
            }
        }
        guard polling else { return }
        let poller = TelegramPoller(
            provider: { [weak self] in
                guard let self, let bot = await self.bot() else { return nil }
                return (bot.settings, bot)
            },
            offsetURL: supportDir.appendingPathComponent("telegram-offset"),
            log: { AppLog.write($0) },
            onConflict: { [weak self] in
                guard let self else { return }
                await MainActor.run { self.settings.pollConflict = true }
            },
            ownsTopic: { [threads] thread in threads.contains(thread) })
        self.poller = poller
        poller.start()
    }

    func stop() {
        changeSink?.cancel()
        changeSink = nil
        poller?.stop()
        poller = nil
    }

    func bot() async -> TelegramBot? {
        guard settings.enabled, let token = token(), let chatId = settings.chatID, !settings.allowed.isEmpty,
              let base = TelegramAPI.baseURL(setting: nil) else { return nil }
        let key = "\(token)\n\(base.absoluteString)\n\(chatId)"
        if let cached, cached.key == key { return cached.bot }
        let client = TelegramClient(base: base, token: token, timeout: TelegramPoller.httpTimeout)
        let username = await TelegramPoller.username(client)
        let settings = TelegramPollSettings(token: token, chatId: chatId, allowed: self.settings.allowed, base: base)
        let bot = TelegramBot(client: client, queue: TelegramBotQueue(client: client),
                              username: username, settings: settings)
        cached = (key, bot)
        return bot
    }

    private func token() -> String? {
        tokenOverride ?? settings.token(TelegramSettings.macAccount)
    }
}
