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
    var statusMessageId: Int?
    /// The last status text sent or attempted this run. Not persisted, so a launch re-edits every live topic once.
    var statusText: String? = nil
    var facts = TitleFacts()
    var opening: OpeningWork? = nil
}

struct TitleFacts: Equatable, Sendable {
    var path: String? = nil
    var sessionName: String? = nil
}

enum OpeningWork: Equatable, Sendable {
    case owed
    case awaitingFill(messageId: Int)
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
    var statusText: String? = nil
    var facts = TitleFacts()
    var opening: TopicOpening? = nil
}

enum TopicOpKind: String, Sendable {
    case create, close, reopen, rename, status, pin, opening, probe, message
}

struct TopicOpKey: Hashable, Sendable {
    let kind: TopicOpKind
    let topic: SessionKey
}

enum TopicOp: Equatable, Sendable {
    case create(SessionKey, title: String, facts: TitleFacts, iconColor: Int)
    case rename(SessionKey, threadId: Int, title: String, facts: TitleFacts)
    case close(SessionKey, threadId: Int, state: TopicState)
    case reopen(SessionKey, threadId: Int)
    case postOpening(SessionKey, threadId: Int, text: String, complete: Bool)
    case editOpening(SessionKey, messageId: Int, text: String)
    case postStatus(SessionKey, threadId: Int, text: String)
    case editStatus(SessionKey, threadId: Int, messageId: Int, text: String)
    case pinStatus(SessionKey, messageId: Int)
    case probeTopic(SessionKey, threadId: Int, title: String)
    case postMessage(SessionKey, threadId: Int, post: MessagePost)

    var key: SessionKey {
        switch self {
        case .create(let key, _, _, _), .rename(let key, _, _, _), .close(let key, _, _), .reopen(let key, _),
             .postOpening(let key, _, _, _), .editOpening(let key, _, _),
             .postStatus(let key, _, _), .editStatus(let key, _, _, _), .pinStatus(let key, _),
             .probeTopic(let key, _, _), .postMessage(let key, _, _):
            key
        }
    }

    var kind: TopicOpKind {
        switch self {
        case .create: .create
        case .rename: .rename
        case .close: .close
        case .reopen: .reopen
        case .postOpening, .editOpening: .opening
        case .postStatus, .editStatus: .status
        case .pinStatus: .pin
        case .probeTopic: .probe
        case .postMessage: .message
        }
    }

    /// The thread the op addresses, so a gone answer about an older thread is not applied to its replacement.
    var threadId: Int? {
        switch self {
        case .rename(_, let threadId, _, _), .close(_, let threadId, _), .reopen(_, let threadId),
             .postOpening(_, let threadId, _, _), .postStatus(_, let threadId, _), .editStatus(_, let threadId, _, _),
             .probeTopic(_, let threadId, _), .postMessage(_, let threadId, _):
            threadId
        case .create, .editOpening, .pinStatus:
            nil
        }
    }

    /// A probe holds the status slot, so the diff cannot plan a status edit or post while it is in flight.
    var opKey: TopicOpKey {
        switch self {
        case .probeTopic: TopicOpKey(kind: .status, topic: key)
        default: TopicOpKey(kind: kind, topic: key)
        }
    }

    var queueKey: String {
        switch self {
        case .postStatus, .editStatus, .probeTopic:
            "status:\(key.host):\(key.sessionId)"
        case .pinStatus(_, let messageId):
            "statuspin:\(messageId)"
        case .postMessage(_, _, let post):
            "message:\(key.host):\(key.sessionId):\(post.sequence)"
        case .create, .rename, .close, .reopen, .postOpening, .editOpening:
            "topic:\(kind.rawValue):\(key.host):\(key.sessionId)"
        }
    }

    var queuePriority: TelegramPriority {
        switch self {
        case .postStatus, .editStatus, .pinStatus, .probeTopic: .status
        case .postOpening, .editOpening: .notice
        case .postMessage(_, _, let post): post.priority
        case .create, .rename, .close, .reopen: .lifecycle
        }
    }

    var statusFloorThread: Int? {
        switch self {
        case .postStatus(_, let threadId, _), .editStatus(_, let threadId, _, _): threadId
        case .pinStatus, .create, .rename, .close, .reopen, .postOpening, .editOpening, .probeTopic,
             .postMessage: nil
        }
    }

    /// A lifecycle op may repeat the same call after an intervening state change, as a reopen does after a close.
    var dedupe: Bool {
        switch self {
        case .postStatus, .editStatus, .pinStatus, .probeTopic: true
        case .create, .rename, .close, .reopen, .postOpening, .editOpening, .postMessage: false
        }
    }

    func calls(chatId: Int64) -> [TelegramCall] {
        switch self {
        case .create(_, let title, _, let iconColor):
            return [.json("createForumTopic", ["chat_id": chatId, "name": title, "icon_color": iconColor])]
        case .rename(_, let threadId, let title, _):
            return [.json("editForumTopic", ["chat_id": chatId, "message_thread_id": threadId, "name": title])]
        case .postOpening(_, let threadId, let text, _):
            return [.json("sendMessage", ["chat_id": chatId, "message_thread_id": threadId,
                                          "text": text, "disable_notification": true])]
        case .editOpening(_, let messageId, let text):
            return [.json("editMessageText", ["chat_id": chatId, "message_id": messageId, "text": text])]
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
        case .postStatus(_, let threadId, let text):
            return [.json("sendMessage", ["chat_id": chatId, "message_thread_id": threadId,
                                          "text": text, "disable_notification": true])]
        case .editStatus(_, _, let messageId, let text):
            return [.json("editMessageText", ["chat_id": chatId, "message_id": messageId, "text": text])]
        case .pinStatus(_, let messageId):
            return [.json("pinChatMessage", ["chat_id": chatId, "message_id": messageId,
                                             "disable_notification": true])]
        case .probeTopic(_, let threadId, let title):
            return [.json("editForumTopic", ["chat_id": chatId, "message_thread_id": threadId, "name": title])]
        case .postMessage(_, let threadId, let post):
            return post.parts.map { text in
                var fields: [String: Any] = ["chat_id": chatId, "message_thread_id": threadId, "text": text]
                if post.silent { fields["disable_notification"] = true }
                if post.html { fields["parse_mode"] = "HTML" }
                return .json("sendMessage", fields)
            }
        }
    }

    func telegramOp(chatId: Int64, onResult: @escaping @Sendable (TelegramResult) -> Void) -> TelegramOp {
        TelegramOp(key: queueKey, priority: queuePriority, calls: calls(chatId: chatId),
                   statusTopic: statusFloorThread, sid8: String(key.sessionId.prefix(8)),
                   dedupe: dedupe, onResult: onResult)
    }
}

/// A conversation message into a topic. Reply parts are HTML and go in one op so their order holds;
/// an echo or one-liner is a single plain part.
struct MessagePost: Equatable, Sendable {
    let parts: [String]
    let silent: Bool
    let html: Bool
    let priority: TelegramPriority
    /// Orders messages within a session: the echo enqueued before a reply sorts ahead of it.
    let sequence: Int
}

/// The pinned status message text. Must match the VM bridge's topics.py status_text line for line, so do not add the card's activity line.
enum TopicStatus {
    static func text(for live: LiveSession, usage: HostUsage?, readOnly: Bool, now: Date) -> String {
        var lines = [live.status.label]
        let who = [live.model, live.effort.map(SessionEffort.label)].compactMap { $0 }.joined(separator: " · ")
        if !who.isEmpty { lines.append(who) }
        if let usage, let meter = UsageMeter.text(usage, now: now) { lines.append(meter) }
        let tally = counts(live.work)
        if !tally.isEmpty { lines.append(tally) }
        if readOnly { lines.append("read-only from Telegram") }
        return lines.joined(separator: "\n")
    }

    /// A Mac session VibeJump cannot type into: no iTerm2 tab.
    static func readOnly(_ live: LiveSession) -> Bool {
        guard let place = live.place else { return true }
        if case .iterm = place { return false }
        return true
    }

    static func counts(_ work: SessionWork) -> String {
        var parts: [String] = []
        let running = work.runningSubagents
        if running > 0 { parts.append("\(running) subagent" + (running == 1 ? "" : "s")) }
        let jobs = work.backgroundJobs.count
        if jobs > 0 { parts.append("\(jobs) background job" + (jobs == 1 ? "" : "s")) }
        if let summary = work.taskSummary { parts.append(summary) }
        return parts.joined(separator: " · ")
    }
}

enum TelegramTopicStyle {
    static let macIconColor = 0x6FB9F0
}

enum TopicNaming {
    static let limit = 128
    static let separator = " · "
    static let localHost = "Local"

    static func title(host: String, path: String, name: String) -> String {
        let dir = shorten(path)
        guard !dir.isEmpty else { return cut(host + separator + name, to: limit) }
        let budget = limit - count(host) - 2 * count(separator) - count(name)
        guard budget >= 2 else { return cut(host + separator + name, to: limit) }
        return host + separator + cut(dir, to: budget) + separator + name
    }

    static func name(sessionId: String, custom: String?, sessionName: String?) -> String {
        trimmed(custom) ?? trimmed(sessionName) ?? String(sessionId.prefix(8))
    }

    static func facts(projectDir: String?, sessionName: String?, shown: TitleFacts, cwd: String) -> TitleFacts {
        TitleFacts(path: [projectDir, shown.path, cwd].compactMap { $0 }.first { !$0.isEmpty },
                   sessionName: sessionName ?? shown.sessionName)
    }

    static func abbreviate(_ path: String, home: String) -> String {
        let root = home.count > 1 && home.hasSuffix("/") ? String(home.dropLast()) : home
        guard !root.isEmpty, root != "/" else { return path }
        if path == root { return "~" }
        if path.hasPrefix(root + "/") { return "~" + path.dropFirst(root.count) }
        return path
    }

    /// The short folder a title shows: home and root stay whole, a one-level folder stays exact
    /// because it is already short, and a deeper path keeps only its last component.
    static func shorten(_ path: String) -> String {
        guard !path.isEmpty, path != "~", path != "/" else { return path }
        let rest: String
        if path.hasPrefix("~/") { rest = String(path.dropFirst(2)) }
        else if path.hasPrefix("/") { rest = String(path.dropFirst(1)) }
        else { rest = path }
        let parts = rest.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count > 1, let last = parts.last else { return path }
        return "…/" + String(last)
    }

    static func cut(_ text: String, to limit: Int) -> String {
        let scalars = text.unicodeScalars
        guard scalars.count > limit else { return text }
        var result = ""
        result.unicodeScalars.append(contentsOf: scalars.prefix(limit))
        return result
    }

    private static func count(_ text: String) -> Int { text.unicodeScalars.count }

    private static func trimmed(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}

struct TopicOpening: Equatable, Sendable {
    let text: String
    let complete: Bool

    init(version: String?, model: String?, effort: String?, path: String) {
        var lines = [version.map { "Claude Code v\($0)" } ?? "Claude Code"]
        switch (model, effort) {
        case let (model?, effort?): lines.append("\(model) with \(effort) effort")
        case let (model?, nil): lines.append(model)
        case let (nil, effort?): lines.append("\(effort) effort")
        case (nil, nil): break
        }
        if !path.isEmpty { lines.append(path) }
        text = lines.joined(separator: "\n")
        complete = version != nil && model != nil
    }
}

enum TopicPlan {
    /// The opening and the pinned status are posted, failed, or not owed, so messages may follow them.
    static func settled(_ record: TopicRecord, view: TopicView?) -> Bool {
        let openingOwed = record.opening == .owed && view?.opening != nil
        let statusOwed = record.statusMessageId == nil && record.statusText == nil && view?.statusText != nil
        return !openingOwed && !statusOwed
    }

    /// `owed` holds the sessions with conversation messages not yet answered. A close is a session's last
    /// op: it waits for the opening, the pinned status and its pin, and every owed message. A closing
    /// topic still posts its opening and status but edits neither.
    static func diff(views: [SessionKey: TopicView], map: TopicMap, inflight: Set<TopicOpKey>,
                     owed: Set<SessionKey> = [], iconColor: Int = TelegramTopicStyle.macIconColor) -> [TopicOp] {
        var ops: [TopicOp] = []
        let ordered = views.sorted { ($0.key.host, $0.key.sessionId) < ($1.key.host, $1.key.sessionId) }
        for (key, view) in ordered {
            guard let record = map[key] else {
                if !inflight.contains(TopicOpKey(kind: .create, topic: key)) {
                    ops.append(.create(key, title: view.title, facts: view.facts, iconColor: iconColor))
                }
                continue
            }
            let closing = record.state.isOpen && !view.state.isOpen
            if closing {
                if !owed.contains(key), settled(record, view: view),
                   !inflight.contains(TopicOpKey(kind: .pin, topic: key)),
                   !inflight.contains(TopicOpKey(kind: .close, topic: key)) {
                    ops.append(.close(key, threadId: record.threadId, state: view.state))
                }
            } else if !record.state.isOpen && view.state.isOpen {
                if !inflight.contains(TopicOpKey(kind: .reopen, topic: key)) {
                    ops.append(.reopen(key, threadId: record.threadId))
                }
            }
            if record.title != view.title, !inflight.contains(TopicOpKey(kind: .rename, topic: key)) {
                ops.append(.rename(key, threadId: record.threadId, title: view.title, facts: view.facts))
            }
            guard record.state.isOpen else { continue }
            if let opening = view.opening, !inflight.contains(TopicOpKey(kind: .opening, topic: key)) {
                switch record.opening {
                case .owed?:
                    ops.append(.postOpening(key, threadId: record.threadId, text: opening.text, complete: opening.complete))
                case .awaitingFill(let messageId)? where opening.complete && !closing:
                    ops.append(.editOpening(key, messageId: messageId, text: opening.text))
                default:
                    break
                }
            }
            if record.opening != .owed, let statusText = view.statusText,
               record.statusText != statusText, !inflight.contains(TopicOpKey(kind: .status, topic: key)) {
                if let messageId = record.statusMessageId {
                    if !closing {
                        ops.append(.editStatus(key, threadId: record.threadId, messageId: messageId, text: statusText))
                    }
                } else {
                    ops.append(.postStatus(key, threadId: record.threadId, text: statusText))
                }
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
        var statusMessageId: Int?
        var path: String?
        var sessionName: String?
    }

    static func load(from dir: URL) -> TopicMap {
        let url = dir.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url),
              let wire = try? JSONDecoder().decode(Wire.self, from: data) else { return TopicMap() }
        var map = TopicMap()
        for topic in wire.topics {
            map.records[SessionKey(host: topic.host, sessionId: topic.sessionId)] =
                TopicRecord(threadId: topic.threadId, title: topic.title, state: topic.state,
                            updatedAt: Date(timeIntervalSince1970: topic.updatedAt),
                            statusMessageId: topic.statusMessageId,
                            facts: TitleFacts(path: topic.path, sessionName: topic.sessionName))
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
                          updatedAt: $0.value.updatedAt.timeIntervalSince1970,
                          statusMessageId: $0.value.statusMessageId,
                          path: $0.value.facts.path, sessionName: $0.value.facts.sessionName)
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

/// One task carries every op to the queue in the order `send` was called. A task per op would race on
/// the bot lookup, and held messages released together could reach the topic out of order.
final class QueueTopicTransport: TopicTransport {
    private struct Job: Sendable {
        let op: TopicOp
        let completion: @Sendable (TelegramResult) -> Void
    }

    private let jobs: AsyncStream<Job>.Continuation

    init(bot: @escaping @Sendable () async -> TelegramBot?) {
        let (stream, jobs) = AsyncStream<Job>.makeStream()
        self.jobs = jobs
        Task {
            for await job in stream {
                guard let bot = await bot() else {
                    job.completion(.failed(description: "telegram disabled"))
                    continue
                }
                await bot.queue.send(job.op.telegramOp(chatId: bot.settings.chatId, onResult: job.completion))
            }
        }
    }

    deinit { jobs.finish() }

    func send(_ op: TopicOp, completion: @escaping @Sendable (TelegramResult) -> Void) {
        jobs.yield(Job(op: op, completion: completion))
    }
}

struct TelegramBot: Sendable {
    let client: TelegramClient
    let queue: TelegramBotQueue
    let username: String
    let botId: Int64?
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
    private let home: String

    private(set) var map: TopicMap
    private var inflight: Set<TopicOpKey> = []
    private var ended: Set<SessionKey> = []
    private var statusReposted: Set<SessionKey> = []
    private var running = false
    /// Conversation messages that arrived before their topic could take them.
    private var pending: [SessionKey: [MessagePost]] = [:]
    /// Messages handed to the queue and not yet answered, per session. The topic's close waits for them.
    private var sending: [SessionKey: Int] = [:]
    private var messageSequence = 0
    private var echoes = PromptEchoes()
    private static let pendingCap = 8
    /// An op cannot exceed the per-window budget, so a reply longer than this many parts goes in several ops.
    private static let partsPerOp = TelegramOutbox.budget - TelegramOutbox.askReserve

    init(store: SessionStore, supportDir: URL, iconColor: Int = TelegramTopicStyle.macIconColor,
         threads: TopicThreads = TopicThreads(), isEnabled: @escaping @MainActor () -> Bool,
         transport: TopicTransport, clock: @escaping @Sendable () -> Date = { Date() },
         home: String = NSHomeDirectory(),
         log: @escaping @Sendable (String) -> Void = { AppLog.write($0) }) {
        self.store = store
        self.supportDir = supportDir
        self.iconColor = iconColor
        self.threads = threads
        self.isEnabled = isEnabled
        self.transport = transport
        self.clock = clock
        self.home = home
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
        case .telegram(let hook):
            receive(hook)
        case .archived, .names, .renamed, .archiveChanged:
            break
        }
        reconcile()
    }

    func reconcile() {
        guard running, isEnabled() else { return }
        let views = views()
        let owed = Set(pending.keys).union(sending.keys)
        for op in TopicPlan.diff(views: views, map: map, inflight: inflight, owed: owed, iconColor: iconColor) {
            dispatch(op)
        }
        flush(views)
    }

    /// Phase 4 records the text it delivers, so the prompt echo it causes is not posted back.
    func rememberPrompt(_ text: String, for key: SessionKey, at now: Date? = nil) {
        echoes.remember(text, for: key, at: now ?? clock())
    }

    func finish(_ op: TopicOp, _ result: TelegramResult) {
        inflight.remove(op.opKey)
        if case .postMessage(let key, _, _) = op {
            let left = (sending[key] ?? 1) - 1
            sending[key] = left > 0 ? left : nil
        }
        if case .probeTopic = op {
            probeFinished(op, result)
            return
        }
        if case .pinStatus = op {
            switch result {
            case .threadGone: return forget(op)
            case .failed: log("tg status pin failed \(sid8(op.key))")
            default: break
            }
            // A close waits for the pin.
            reconcile()
            return
        }
        switch result {
        case .ok(let reply):
            complete(op, reply)
        case .notModified where op.kind != .create:
            complete(op, TelegramReply())
        case .threadGone:
            if case .postMessage(let key, _, let post) = op {
                hold([post], for: key)
                log("tg message requeued \(sid8(key))")
            }
            forget(op)
        case .failed where op.kind == .status:
            statusFailed(op)
        case .failed where op.kind == .opening:
            openingFailed(op)
        case .failed where op.kind == .message:
            log("tg message failed \(sid8(op.key))")
            reconcile()
        default:
            // A close waits for every message to be answered, whatever the answer.
            if op.kind == .message { reconcile() }
        }
    }

    /// Turns a hook event into the message to post. Text is never written to the log, only counted.
    private func receive(_ hook: TelegramHook) {
        guard isEnabled() else { return }
        let key = hook.key
        var posts: [MessagePost] = []
        switch hook {
        case .finished(_, let text):
            let parts = TelegramHTML.parts(text)
            for start in stride(from: 0, to: parts.count, by: Self.partsPerOp) {
                let chunk = Array(parts[start..<min(start + Self.partsPerOp, parts.count)])
                posts.append(MessagePost(parts: chunk, silent: false, html: true,
                                         priority: .reply, sequence: nextSequence()))
            }
        case .prompt(_, let text, let raw):
            guard !echoes.matches(raw, for: key, at: clock()) else {
                log("tg echo skipped \(sid8(key))")
                return
            }
            // The echo shares the reply priority so a reply enqueued later cannot overtake it.
            let echo = PromptEchoes.htmlParts(text)
            for start in stride(from: 0, to: echo.count, by: Self.partsPerOp) {
                posts.append(MessagePost(parts: Array(echo[start..<min(start + Self.partsPerOp, echo.count)]),
                                         silent: true, html: true, priority: .reply,
                                         sequence: nextSequence()))
            }
        case .notification(_, let type):
            let line: String?
            switch type {
            case "idle_prompt": line = "⏳ Waiting for your input"
            case "permission_prompt": line = "🔐 Waiting for permission"
            default: line = nil
            }
            if let line {
                posts = [MessagePost(parts: [line], silent: false, html: false,
                                     priority: .notice, sequence: nextSequence())]
            }
        case .failure(_, let kind):
            posts = [MessagePost(parts: ["⚠️ Error: \(kind)"], silent: false, html: false,
                                 priority: .notice, sequence: nextSequence())]
        case .compacting(_, let started):
            let line = started ? "🗜 Compacting the conversation" : "✅ Compaction finished"
            posts = [MessagePost(parts: [line], silent: true, html: false,
                                 priority: .notice, sequence: nextSequence())]
        }
        hold(posts, for: key)
    }

    /// Holds messages until their topic can take them. A message re-queued after its topic vanished
    /// sorts back ahead of anything that arrived after it.
    private func hold(_ posts: [MessagePost], for key: SessionKey) {
        guard !posts.isEmpty else { return }
        var held = (pending[key] ?? []) + posts
        held.sort { $0.sequence < $1.sequence }
        pending[key] = Array(held.suffix(Self.pendingCap))
    }

    private func nextSequence() -> Int {
        messageSequence += 1
        return messageSequence
    }

    /// Sends queued conversation messages once their topic can take them: created, and past the opening
    /// and pinned status, so the topic's first two messages stay the opening and the status. A message
    /// held while the topic is closed follows the reopen it waits for, or, when the topic stays closed, is
    /// posted there, since a bot admin can post into a closed topic.
    private func flush(_ views: [SessionKey: TopicView]) {
        for key in pending.keys.sorted(by: { ($0.host, $0.sessionId) < ($1.host, $1.sessionId) }) {
            guard let record = map[key] else { continue }
            if record.state.isOpen {
                guard TopicPlan.settled(record, view: views[key]) else { continue }
            } else if views[key]?.state.isOpen == true {
                continue
            }
            let posts = pending.removeValue(forKey: key) ?? []
            sending[key, default: 0] += posts.count
            for post in posts {
                dispatch(.postMessage(key, threadId: record.threadId, post: post))
            }
        }
    }

    func views() -> [SessionKey: TopicView] {
        var views: [SessionKey: TopicView] = [:]
        for (key, live) in store.live.records where key.host == SessionKey.local {
            let state: TopicState = live.phase.isEnded ? .ended : (store.archived.contains(key) ? .archived : .open)
            let custom = store.names.session(NameKey.hook(host: key.host, sessionId: key.sessionId))
            let facts = TopicNaming.facts(projectDir: live.projectDir, sessionName: live.sessionName,
                                          shown: map[key]?.facts ?? TitleFacts(), cwd: live.cwd)
            let name = TopicNaming.name(sessionId: key.sessionId, custom: custom, sessionName: facts.sessionName)
            let shown = facts.path.map { TopicNaming.abbreviate($0, home: home) } ?? ""
            var view = TopicView(title: TopicNaming.title(host: TopicNaming.localHost, path: shown, name: name), state: state, facts: facts)
            view.statusText = TopicStatus.text(for: live, usage: store.usage[SessionKey.local],
                                               readOnly: TopicStatus.readOnly(live), now: clock())
            view.opening = TopicOpening(version: live.version, model: live.model, effort: live.effort, path: shown)
            views[key] = view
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
        switch op {
        case .editStatus, .postOpening, .editOpening, .postMessage:
            reconcile()
            return
        default:
            break
        }
        save()
        threads.replace(map.ownedThreads)
        if case .postStatus(let key, _, _) = op, let messageId = map[key]?.statusMessageId {
            pin(key, messageId: messageId)
        }
        reconcile()
    }

    private func pin(_ key: SessionKey, messageId: Int) {
        dispatch(.pinStatus(key, messageId: messageId))
    }

    /// A failed status edit probes the topic before anything is sent into it, because a deleted
    /// topic can still answer 200 and put the message in General.
    private func statusFailed(_ op: TopicOp) {
        let key = op.key
        if case .editStatus(_, let threadId, _, _) = op {
            guard let record = map[key] else { return }
            // An edit of a replaced topic's status says nothing about the topic that replaced it, but
            // it held the status slot, so the new topic's status is planned now.
            guard record.threadId == threadId else { return reconcile() }
            dispatch(.probeTopic(key, threadId: record.threadId, title: record.title))
        } else if case .postStatus(_, _, let text) = op {
            if var record = map[key] {
                record.statusText = text
                map[key] = record
            }
            log("tg status failed \(sid8(key))")
            reconcile()
        }
    }

    /// An editForumTopic on the topic's own title is the only probe that does not change anything a
    /// live topic shows. Telegram answers TOPIC_NOT_MODIFIED on a live topic and TOPIC_ID_INVALID on
    /// a deleted one.
    private func probeFinished(_ op: TopicOp, _ result: TelegramResult) {
        guard case .probeTopic(let key, let threadId, _) = op else { return }
        switch result {
        case .threadGone:
            log("tg topic probe \(sid8(key)) thread=\(threadId) gone")
            forget(op)
        case .ok, .notModified:
            log("tg topic probe \(sid8(key)) thread=\(threadId) alive")
            repostStatus(op)
        default:
            repostStatus(op)
        }
    }

    /// At most one re-post per session per launch. A status message that vanishes a second time keeps
    /// its dead id until the next launch, so the attempt does not repeat on every event.
    private func repostStatus(_ op: TopicOp) {
        let key = op.key
        if statusReposted.contains(key) {
            log("tg status failed \(sid8(key))")
            return
        }
        statusReposted.insert(key)
        if var record = map[key] {
            record.statusMessageId = nil
            record.statusText = nil
            map[key] = record
            save()
        }
        log("tg status repost \(sid8(key))")
        reconcile()
    }

    private func openingFailed(_ op: TopicOp) {
        guard var record = map[op.key] else { return }
        record.opening = nil
        map[op.key] = record
        log("tg opening failed \(sid8(op.key))")
        reconcile()
    }

    /// A gone answer about an older thread says nothing about the topic that replaced it. With no
    /// record there is nothing to drop, and reconciling would plan another create into the same failure.
    private func forget(_ op: TopicOp) {
        guard let record = map[op.key] else { return }
        if (op.threadId ?? record.threadId) == record.threadId {
            map[op.key] = nil
            log("tg topic gone \(sid8(op.key)) thread=\(record.threadId)")
            save()
            threads.replace(map.ownedThreads)
        }
        reconcile()
    }

    private func apply(_ op: TopicOp, _ reply: TelegramReply) -> Bool {
        switch op {
        case .create(let key, let title, let facts, _):
            guard let threadId = reply.threadId else { return false }
            map[key] = TopicRecord(threadId: threadId, title: title, state: .open,
                                   updatedAt: Date(), statusMessageId: nil, facts: facts, opening: .owed)
        case .rename(let key, _, let title, let facts):
            guard var record = map[key] else { return false }
            record.title = title
            record.facts = facts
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
        case .postOpening(let key, _, _, let complete):
            guard var record = map[key] else { return false }
            record.opening = complete ? nil : reply.messageId.map { .awaitingFill(messageId: $0) }
            map[key] = record
        case .editOpening(let key, _, _):
            guard var record = map[key] else { return false }
            record.opening = nil
            map[key] = record
        case .postStatus(let key, _, let text):
            guard let messageId = reply.messageId, var record = map[key] else { return false }
            record.statusMessageId = messageId
            record.statusText = text
            map[key] = record
        case .editStatus(let key, _, _, let text):
            guard var record = map[key] else { return false }
            record.statusText = text
            map[key] = record
        case .pinStatus, .probeTopic, .postMessage:
            return true
        }
        return true
    }

    private func line(for op: TopicOp) -> String? {
        let id = sid8(op.key)
        switch op {
        case .create(let key, _, _, _):
            return "tg topic create \(id) thread=\(map[key]?.threadId ?? 0)"
        case .rename(_, let threadId, _, _):
            return "tg topic rename \(id) thread=\(threadId)"
        case .close(_, let threadId, _):
            return "tg topic close \(id) thread=\(threadId)"
        case .reopen(_, let threadId):
            return "tg topic reopen \(id) thread=\(threadId)"
        case .postOpening(_, let threadId, _, _):
            return "tg opening post \(id) thread=\(threadId)"
        case .editOpening:
            return "tg opening fill \(id)"
        case .postStatus(_, let threadId, _):
            return "tg status post \(id) thread=\(threadId) message=\(map[op.key]?.statusMessageId ?? 0)"
        case .editStatus, .pinStatus, .probeTopic:
            return nil
        case .postMessage(_, let threadId, let post):
            return "tg message post \(id) thread=\(threadId) parts=\(post.parts.count)\(post.silent ? " silent" : "")"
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
    private let notifier: BridgeNotifying
    private let log: @Sendable (String) -> Void

    let threads = TopicThreads()
    private var bridge: TelegramBridge?
    private var poller: TelegramPoller?
    private var changeSink: AnyCancellable?
    private var usageSink: AnyCancellable?
    private var settingsSink: AnyCancellable?
    private var lastReadiness: TelegramReadiness?
    private var connection: (key: String, client: TelegramClient, queue: TelegramBotQueue, username: String, botId: Int64?)?

    init(settings: TelegramSettings, store: SessionStore, supportDir: URL, tokenOverride: String? = nil,
         notifier: BridgeNotifying = EngineBridgeNotifier(engine: .resolve()),
         log: @escaping @Sendable (String) -> Void = { AppLog.write($0) }) {
        self.settings = settings
        self.store = store
        self.supportDir = supportDir
        self.tokenOverride = tokenOverride
        self.notifier = notifier
        self.log = log
        settings.storePins(in: supportDir)
    }

    var readiness: TelegramReadiness { settings.readiness(token: token()) }

    func start(polling: Bool = true) {
        guard bridge == nil else { return }
        let bridge = TelegramBridge(
            store: store, supportDir: supportDir, threads: threads,
            isEnabled: { [weak self] in self?.readiness == .ready },
            transport: QueueTopicTransport(bot: { [weak self] in await self?.bot() }), log: log)
        self.bridge = bridge
        bridge.start()
        readinessChanged()
        // objectWillChange fires before the new value is stored, so read readiness on the next turn.
        settingsSink = settings.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.readinessChanged() }
        }
        changeSink = store.changeFeed.sink { [weak self] change in
            MainActor.assumeIsolated {
                self?.bridge?.handle(change)
                self?.notifyChange(change)
            }
        }
        usageSink = store.$usage.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.bridge?.handle(.live) }
        }
        guard polling else { return }
        let poller = TelegramPoller(
            provider: { [weak self] in
                guard let self, let bot = await self.bot() else { return nil }
                return (bot.settings, bot)
            },
            offsetURL: supportDir.appendingPathComponent("telegram-offset"),
            log: log,
            onConflict: { [weak self] in
                guard let self else { return }
                await MainActor.run { self.settings.pollConflict = true }
            },
            onPin: { [settings] pin in await MainActor.run { settings.pin(pin) } },
            ownsTopic: { [threads] thread in threads.contains(thread) })
        self.poller = poller
        poller.start()
    }

    func stop() {
        changeSink?.cancel()
        changeSink = nil
        usageSink?.cancel()
        usageSink = nil
        settingsSink?.cancel()
        settingsSink = nil
        poller?.stop()
        poller = nil
    }

    private func readinessChanged() {
        let now = readiness
        guard now != lastReadiness else { return }
        lastReadiness = now
        switch now {
        case .ready:
            log("tg ready")
            bridge?.reconcile()
        case .idle(let gap):
            log("tg idle reason=\(gap.rawValue)")
        case .off:
            break
        }
    }

    /// Gated on the Telegram switch, not the Mac bot token, because the VM bot does the work.
    private func notifyChange(_ change: SessionChange) {
        guard settings.enabled else { return }
        switch change {
        case .renamed(let key, let name) where key.host != SessionKey.local:
            notifier.notify(host: key.host, sessionId: key.sessionId, action: .rename(name))
        case .archiveChanged(let key, let archived) where key.host != SessionKey.local:
            notifier.notify(host: key.host, sessionId: key.sessionId, action: archived ? .archive : .unarchive)
        default:
            break
        }
    }

    func bot() async -> TelegramBot? {
        let token = token()
        guard settings.readiness(token: token) == .ready, let token, let chatId = settings.chatID,
              let base = TelegramAPI.baseURL(setting: nil) else { return nil }
        let key = "\(token)\n\(base.absoluteString)\n\(chatId)"
        if connection?.key != key {
            let client = TelegramClient(base: base, token: token, timeout: TelegramPoller.httpTimeout)
            let me = await TelegramPoller.me(client)
            if connection?.key != key { connection = (key, client, TelegramBotQueue(client: client), me.username, me.id) }
        }
        guard let connection else { return nil }
        return TelegramBot(client: connection.client, queue: connection.queue, username: connection.username,
                           botId: connection.botId,
                           settings: TelegramPollSettings(token: token, chatId: chatId, allowlist: settings.allowlist,
                                                          pins: settings.pins, usernames: !settings.usernamesOff, base: base))
    }

    private func token() -> String? {
        tokenOverride ?? settings.token(TelegramSettings.macAccount)
    }
}
