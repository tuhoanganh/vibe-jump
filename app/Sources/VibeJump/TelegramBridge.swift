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
    case create, close, reopen, rename, status, pin, opening, probe, message, delete, list, listEdit, ask, notice
}

struct TopicOpKey: Hashable, Sendable {
    let kind: TopicOpKind
    let topic: SessionKey
    /// A session keeps several live lists, so one list's edit does not hold another's.
    var listId: Int = 0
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
    /// One turn's whole subagent list. `listId` separates a later turn's message from an earlier one.
    case postList(SessionKey, threadId: Int, listId: Int, text: String)
    case editList(SessionKey, threadId: Int, messageId: Int, listId: Int, text: String)
    case ask(AskOp)
    /// A progress message taken back out of its topic when the Stop reply carries the same text.
    case deleteMessage(SessionKey, messageId: Int)
    /// A prompt gate reply to the owner's prompt message. `id` keeps two replies to one message apart.
    case notice(SessionKey, threadId: Int, replyTo: Int, reply: PromptReply, id: Int)
    /// A topic command's reply to the owner's command message. `id` shares `noticeSequence` with `.notice`.
    case commandReply(SessionKey, threadId: Int, replyTo: Int, text: String, html: Bool, id: Int,
                      silent: Bool = true)

    var key: SessionKey {
        switch self {
        case .ask(let op): op.key
        case .create(let key, _, _, _), .rename(let key, _, _, _), .close(let key, _, _), .reopen(let key, _),
             .postOpening(let key, _, _, _), .editOpening(let key, _, _),
             .postStatus(let key, _, _), .editStatus(let key, _, _, _), .pinStatus(let key, _),
             .probeTopic(let key, _, _), .postMessage(let key, _, _), .deleteMessage(let key, _),
             .postList(let key, _, _, _), .editList(let key, _, _, _, _), .notice(let key, _, _, _, _),
             .commandReply(let key, _, _, _, _, _, _):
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
        case .deleteMessage: .delete
        case .postList: .list
        case .editList: .listEdit
        case .ask: .ask
        case .notice, .commandReply: .notice
        }
    }

    /// The thread the op addresses, so a gone answer about an older thread is not applied to its replacement.
    var threadId: Int? {
        switch self {
        case .rename(_, let threadId, _, _), .close(_, let threadId, _), .reopen(_, let threadId),
             .postOpening(_, let threadId, _, _), .postStatus(_, let threadId, _), .editStatus(_, let threadId, _, _),
             .probeTopic(_, let threadId, _), .postMessage(_, let threadId, _),
             .postList(_, let threadId, _, _), .editList(_, let threadId, _, _, _), .notice(_, let threadId, _, _, _),
             .commandReply(_, let threadId, _, _, _, _, _):
            threadId
        case .ask(let op):
            op.threadId
        case .create, .editOpening, .pinStatus, .deleteMessage:
            nil
        }
    }

    /// A probe holds the status slot, so the diff cannot plan a status edit or post while it is in flight.
    var opKey: TopicOpKey {
        switch self {
        case .probeTopic: TopicOpKey(kind: .status, topic: key)
        case .postList(_, _, let listId, _), .editList(_, _, _, let listId, _), .notice(_, _, _, _, let listId):
            TopicOpKey(kind: kind, topic: key, listId: listId)
        case .commandReply(_, _, _, _, _, let id, _):
            TopicOpKey(kind: kind, topic: key, listId: id)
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
        case .deleteMessage(let key, let messageId):
            "delete:\(key.host):\(key.sessionId):\(messageId)"
        case .postList(_, _, let listId, _):
            "list:\(key.host):\(key.sessionId):\(listId)"
        case .editList(_, _, let messageId, let listId, _):
            "listedit:\(key.host):\(key.sessionId):\(listId):\(messageId)"
        case .create, .rename, .close, .reopen, .postOpening, .editOpening:
            "topic:\(kind.rawValue):\(key.host):\(key.sessionId)"
        case .ask(let op):
            op.queueKey
        case .notice(_, _, _, _, let id), .commandReply(_, _, _, _, _, let id, _):
            "notice:\(key.host):\(key.sessionId):\(id)"
        }
    }

    var queuePriority: TelegramPriority {
        switch self {
        case .postStatus, .editStatus, .pinStatus, .probeTopic: .status
        // A reaction marks the owner's own message, so it waits behind no answer queued after it.
        case .notice(_, _, _, let reply, _) where reply.reaction != nil: .reply
        case .postOpening, .editOpening, .notice, .commandReply: .notice
        case .postMessage(_, _, let post): post.priority
        case .deleteMessage: .reply
        case .postList, .editList: .reply
        case .create, .rename, .close, .reopen: .lifecycle
        case .ask: .ask
        }
    }

    var statusFloorThread: Int? {
        switch self {
        case .postStatus(_, let threadId, _), .editStatus(_, let threadId, _, _): threadId
        case .pinStatus, .create, .rename, .close, .reopen, .postOpening, .editOpening, .probeTopic,
             .postMessage, .deleteMessage, .postList, .editList, .ask, .notice, .commandReply: nil
        }
    }

    var postThread: Int? {
        switch self {
        case .postOpening(_, let threadId, _, _), .postStatus(_, let threadId, _), .postMessage(_, let threadId, _),
             .postList(_, let threadId, _, _), .notice(_, let threadId, _, _, _),
             .commandReply(_, let threadId, _, _, _, _, _):
            threadId
        case .ask(let op): op.threadId
        case .create, .rename, .close, .reopen, .editOpening, .editStatus, .pinStatus, .probeTopic, .deleteMessage,
             .editList: nil
        }
    }

    /// A lifecycle op may repeat the same call after an intervening state change, as a reopen does after a close.
    var dedupe: Bool {
        switch self {
        case .postStatus, .editStatus, .pinStatus, .probeTopic: true
        case .create, .rename, .close, .reopen, .postOpening, .editOpening, .postMessage, .deleteMessage,
             .postList, .editList, .ask, .notice, .commandReply: false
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
            return post.parts.enumerated().map { index, text in
                var fields: [String: Any] = ["chat_id": chatId, "message_thread_id": threadId, "text": text]
                if post.silent { fields["disable_notification"] = true }
                if post.html { fields["parse_mode"] = "HTML" }
                if index == 0, let replyTo = post.replyTo {
                    fields["reply_parameters"] = ["message_id": replyTo, "allow_sending_without_reply": true]
                }
                return .json("sendMessage", fields)
            }
        case .deleteMessage(_, let messageId):
            return [.json("deleteMessage", ["chat_id": chatId, "message_id": messageId])]
        case .postList(_, let threadId, _, let text):
            return [.json("sendMessage", ["chat_id": chatId, "message_thread_id": threadId, "text": text,
                                          "disable_notification": true, "parse_mode": "HTML"])]
        case .editList(_, _, let messageId, _, let text):
            return [.json("editMessageText", ["chat_id": chatId, "message_id": messageId, "text": text,
                                              "parse_mode": "HTML"])]
        case .ask(let op):
            return op.calls(chatId: chatId)
        case .commandReply(_, let threadId, let replyTo, let text, let html, _, let silent):
            var fields: [String: Any] = ["chat_id": chatId, "message_thread_id": threadId, "text": text,
                                         "reply_parameters": ["message_id": replyTo,
                                                              "allow_sending_without_reply": true]]
            if silent { fields["disable_notification"] = true }
            if html { fields["parse_mode"] = "HTML" }
            return [.json("sendMessage", fields)]
        case .notice(_, _, let replyTo, let reply, _) where reply.reaction != nil:
            return [.json("setMessageReaction", ["chat_id": chatId, "message_id": replyTo,
                                                 "reaction": [["type": "emoji", "emoji": reply.reaction ?? ""]]])]
        case .notice(_, let threadId, let replyTo, let reply, _):
            var fields: [String: Any] = ["chat_id": chatId, "message_thread_id": threadId, "text": reply.text ?? "",
                                         "reply_parameters": ["message_id": replyTo, "allow_sending_without_reply": true]]
            if reply.silent { fields["disable_notification"] = true }
            return [.json("sendMessage", fields)]
        }
    }

    func telegramOp(chatId: Int64, onResult: @escaping @Sendable (TelegramResult) -> Void) -> TelegramOp {
        TelegramOp(key: queueKey, priority: queuePriority, calls: calls(chatId: chatId),
                   statusTopic: statusFloorThread, sid8: String(key.sessionId.prefix(8)),
                   dedupe: dedupe, thread: postThread, onResult: onResult)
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
    /// The owner's Telegram prompt this message answers. Only the first part replies to it.
    var replyTo: Int? = nil
    /// An error reply: the prompt it answers gets a flame, not a party popper.
    var error = false
}

/// The pinned status message text. Must match the Remote Machine bridge's topics.py status_text line for line, so do not add the card's activity line.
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

    /// A Local Machine session VibeJump cannot type into: no iTerm2 tab.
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
    static let localIconColor = 0x6FB9F0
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
                     owed: Set<SessionKey> = [], iconColor: Int = TelegramTopicStyle.localIconColor) -> [TopicOp] {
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
    private enum Job: Sendable {
        case send(TopicOp, completion: @Sendable (TelegramResult) -> Void)
        case settled(CheckedContinuation<Void, Never>)
    }

    private let jobs: AsyncStream<Job>.Continuation

    init(bot: @escaping @Sendable () async -> TelegramBot?) {
        let (stream, jobs) = AsyncStream<Job>.makeStream()
        self.jobs = jobs
        Task {
            for await job in stream {
                switch job {
                case .settled(let waiter):
                    waiter.resume()
                case .send(let op, let completion):
                    guard let bot = await bot() else {
                        completion(.failed(code: nil, description: "telegram disabled"))
                        continue
                    }
                    await bot.queue.send(op.telegramOp(chatId: bot.settings.chatId, onResult: completion))
                }
            }
        }
    }

    deinit { jobs.finish() }

    func send(_ op: TopicOp, completion: @escaping @Sendable (TelegramResult) -> Void) {
        jobs.yield(.send(op, completion: completion))
    }

    /// Returns once every op sent before this call is in the bot queue. A press's callback answer
    /// waits here, so the ask close it caused is queued first and goes first.
    func settle() async {
        await withCheckedContinuation { waiter in
            if case .enqueued = jobs.yield(.settled(waiter)) { return }
            waiter.resume()
        }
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
    private let forceReplies: ForceReplyIds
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
    /// Each session's live subagent lists, oldest first. A new turn appends its own list and leaves the
    /// older ones live while they have running rows, so a late stop still edits the message that holds it.
    /// An edit is planned only while a list's text differs from what Telegram last confirmed.
    private var lists: [SessionKey: [ListState]] = [:]
    private var listSequence = 0
    /// One turn's one-liner bookkeeping. A reply already says the session waits, so an idle
    /// notification adds its line only in a turn that ended without one, and only once.
    private var turnNotices: [SessionKey: TurnNotice] = [:]
    private var echoes = PromptEchoes()
    private var turnPrompts: [SessionKey: Int] = [:]
    private var transcripts = TranscriptTails()
    private var progress: [SessionKey: ProgressLane] = [:]
    /// The turn's posted answer, so a block a later tool call confirms is not posted a second time.
    private var lastReplies: [SessionKey: String] = [:]
    private var asks: TelegramAsks
    /// The phase each session was in when /interrupt sent Ctrl-C, so a repeat sends Escape until it changes.
    private var ctrlCSent: [SessionKey: PromptPhase] = [:]
    /// Telegram prompts waiting per session. A queue stays after its last delivery until the session moves or the
    /// move wait passes, so a prompt that arrives before the delivered one's hook still waits its turn.
    private var prompts: [SessionKey: PromptQueue] = [:]
    /// Queued prompts an earlier launch persisted. Their text is gone, so each gets the dropped reply once.
    private var promptLeftovers: [PendingRef]
    private let delivery: @MainActor (SessionKey, Int, [String]) -> PromptOutcome
    private let terminal: LocalCommandTerminalProtocol
    private var noticeSequence = 0
    private var savedPromptRefs: Set<PendingRef>

    private struct TurnNotice {
        var replied = false
        var idlePosted = false
    }

    /// A session's in-between text on its way out. One post is out at a time: `held` is its last sequence
    /// until the queue answers it, and blocks that arrive meanwhile wait in `backlog` to go as one merged post,
    /// so a slow window costs one message per session, not one per block.
    private struct ProgressPost {
        var sequence: Int
        var texts: [String]
        var messageId: Int? = nil
        var drop = false
    }

    private struct ProgressLane {
        var backlog: [String] = []
        var held: Int? = nil
        var posts: [ProgressPost] = []
    }

    private struct ListState {
        var model = SubagentList()
        var listId: Int
        var messageId: Int? = nil
        var text: String? = nil
    }
    private static let pendingCap = 8
    /// The most lists one session keeps live. Each list costs at most one edit per refresh tick, so a
    /// small cap keeps the refresh inside the Bot API's shared per-chat budget.
    private static let liveListCap = 5
    /// An op cannot exceed the per-window budget, so a reply longer than this many parts goes in several ops.
    private static let partsPerOp = TelegramOutbox.budget - TelegramOutbox.askReserve

    init(store: SessionStore, supportDir: URL, iconColor: Int = TelegramTopicStyle.localIconColor,
         threads: TopicThreads = TopicThreads(), forceReplies: ForceReplyIds = ForceReplyIds(),
         isEnabled: @escaping @MainActor () -> Bool,
         transport: TopicTransport, clock: @escaping @Sendable () -> Date = { Date() },
         home: String = NSHomeDirectory(),
         delivery: @escaping @MainActor (SessionKey, Int, [String]) -> PromptOutcome = { _, _, _ in .failed },
         terminal: LocalCommandTerminalProtocol? = nil,
         log: @escaping @Sendable (String) -> Void = { AppLog.write($0) }) {
        self.store = store
        self.supportDir = supportDir
        self.iconColor = iconColor
        self.threads = threads
        self.forceReplies = forceReplies
        self.isEnabled = isEnabled
        self.transport = transport
        self.clock = clock
        self.home = home
        self.delivery = delivery
        self.terminal = terminal ?? UnavailableCommandTerminal()
        self.log = log
        map = TopicPersistence.load(from: supportDir)
        let pending = PendingPersistence.load(from: supportDir)
        asks = TelegramAsks(leftovers: pending.filter { $0.kind == .ask })
        promptLeftovers = pending.filter { $0.kind == .queuedPrompt }
        savedPromptRefs = Set(promptLeftovers)
    }

    func start() {
        guard !running else { return }
        running = true
        threads.replace(map.ownedThreads)
        reconcile()
    }

    func handle(_ change: SessionChange) {
        followTranscripts()
        switch change {
        case .dropped(let keys):
            ended.formUnion(keys)
            for key in keys {
                turnPrompts[key] = nil
                lastReplies[key] = nil
                progress[key] = nil
                ctrlCSent[key] = nil
            }
        case .live:
            for (key, live) in store.live.records where key.host == SessionKey.local && !live.phase.isEnded {
                ended.remove(key)
            }
            for (key, live) in store.live.records where key.host == SessionKey.local && live.phase.isEnded {
                lastReplies[key] = nil
                progress[key] = nil
            }
        case .telegram(let hook):
            receive(hook)
        case .askHeld(let key):
            if key.host == SessionKey.local, isEnabled(), let ask = store.held[key] { asks.hold(key, ask) }
        case .askEnded(_, let id, let end):
            for op in asks.end(id, end) { dispatch(.ask(op)) }
        case .archived, .names, .renamed, .archiveChanged:
            break
        }
        dropEndedTurns()
        for key in ctrlCSent.filter({ $0.value != gateState($0.key).phase }).map(\.key) { ctrlCSent[key] = nil }
        refreshPrompts()
        followTranscripts()
        reconcile()
    }

    /// Reads every live session's transcript for the blocks a tool call confirmed since the last read.
    func tickTranscripts() {
        if followTranscripts() { reconcile() }
    }

    @discardableResult
    private func followTranscripts() -> Bool {
        guard running else { return false }
        guard isEnabled() else {
            transcripts.reset()
            return false
        }
        var paths: [SessionKey: String] = [:]
        for (key, live) in store.live.records
        where key.host == SessionKey.local && !live.phase.isEnded && !live.transcriptPath.isEmpty {
            paths[key] = live.transcriptPath
        }
        let seen = transcripts.read(paths)
        for (key, texts) in seen {
            for text in texts where text.trimmingCharacters(in: .whitespacesAndNewlines) != lastReplies[key] {
                progress[key, default: ProgressLane()].backlog.append(text)
                releaseProgress(key)
            }
        }
        return !seen.isEmpty
    }

    private func releaseProgress(_ key: SessionKey) {
        guard let lane = progress[key], lane.held == nil else { return }
        if !lane.backlog.isEmpty {
            flushProgress(key)
        } else if lane.posts.isEmpty {
            progress[key] = nil
        }
    }

    /// Holds the waiting blocks as one post now. A reply calls it whatever is out, so the answer follows the
    /// turn's text; under a full window the queue lets the answer go first.
    private func flushProgress(_ key: SessionKey, track: Bool = true) {
        guard var lane = progress[key], !lane.backlog.isEmpty else { return }
        let texts = lane.backlog
        log("tg progress \(sid8(key)) blocks=\(texts.count)")
        let parts = TelegramHTML.parts(texts.joined(separator: "\n\n"))
        var posts: [MessagePost] = []
        for start in stride(from: 0, to: parts.count, by: Self.partsPerOp) {
            let sequence = nextSequence()
            posts.append(MessagePost(parts: Array(parts[start..<min(start + Self.partsPerOp, parts.count)]),
                                     silent: true, html: true, priority: .progress, sequence: sequence))
            if track { lane.posts.append(ProgressPost(sequence: sequence, texts: texts)) }
        }
        lane.backlog = []
        lane.held = posts.last?.sequence
        progress[key] = lane
        hold(posts, for: key)
    }

    private func replyProgress(_ key: SessionKey, _ reply: String) {
        guard var lane = progress[key], !reply.isEmpty else { return }
        let backlog = lane.backlog.filter { $0.trimmingCharacters(in: .whitespacesAndNewlines) != reply }
        var earlier: [String] = []
        var kept: [ProgressPost] = []
        for post in lane.posts {
            let matched = post.texts.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == reply }
            if var held = pending[key], let index = held.firstIndex(where: { $0.sequence == post.sequence }) {
                held.remove(at: index)
                pending[key] = held
                if lane.held == post.sequence { lane.held = nil }
                earlier += post.texts.filter { $0.trimmingCharacters(in: .whitespacesAndNewlines) != reply }
            } else if let messageId = post.messageId {
                if matched {
                    dispatch(.deleteMessage(key, messageId: messageId))
                    log("tg progress delete \(sid8(key)) message=\(messageId)")
                }
            } else if matched {
                var record = post
                record.drop = true
                kept.append(record)
            }
        }
        lane.backlog = earlier + backlog
        lane.posts = kept
        if lane.held == nil && lane.backlog.isEmpty && lane.posts.isEmpty {
            progress[key] = nil
        } else {
            progress[key] = lane
        }
    }

    private func progressSent(_ key: SessionKey, _ sequence: Int, _ reply: TelegramReply) {
        guard var lane = progress[key], let index = lane.posts.firstIndex(where: { $0.sequence == sequence })
        else { return }
        guard let messageId = reply.messageId else { return }
        lane.posts[index].messageId = messageId
        if lane.posts[index].drop {
            dispatch(.deleteMessage(key, messageId: messageId))
            log("tg progress delete \(sid8(key)) message=\(messageId)")
            lane.posts.remove(at: index)
        }
        progress[key] = lane
    }

    /// Not starting: an auto-compact mid-turn sends SessionStart(source=compact), and the turn's answer still follows.
    private static let turnOver: Set<PromptPhase> = [.done, .waiting, .failed, .ended]

    private func dropEndedTurns() {
        for key in turnPrompts.keys where Self.turnOver.contains(gateState(key).phase) { turnPrompts[key] = nil }
    }

    func reconcile() {
        guard running, isEnabled() else { return }
        dropLeftoverPrompts()
        let views = views()
        let listWork = pendingListOps(views)
        let owed = Set(pending.keys).union(sending.keys).union(listWork.map(\.key)).union(asks.keys)
        for op in TopicPlan.diff(views: views, map: map, inflight: inflight, owed: owed, iconColor: iconColor) {
            dispatch(op)
        }
        for op in asks.expiries() + asks.posts(thread: { takingThread($0, views) }) { dispatch(.ask(op)) }
        flush(views)
        for op in listWork where !inflight.contains(op.opKey) {
            sending[op.key, default: 0] += 1
            dispatch(op)
        }
    }

    /// A topic prompt from an allowlisted sender. The poller drops other chats, senders, and topics before this.
    func prompt(thread: Int, messageId: Int, text: String) {
        guard running, isEnabled() else { return }
        guard let key = map.records.first(where: { $0.value.threadId == thread })?.key else {
            log("tg prompt unowned thread=\(thread)")
            return
        }
        log("tg prompt \(sid8(key)) message=\(messageId) \(PromptVerdict.of(text).word)")
        let now = clock().timeIntervalSince1970
        let state = gateState(key)
        step(key) { $0.setState(state, now: now) + $0.receive(id: messageId, text: text, now: now) }
    }

    /// A topic command from an allowlisted sender. The poller drops other chats, senders, and topics before this.
    func command(thread: Int, messageId: Int, name: String, args: String, sentAt: Int?) async {
        guard running, isEnabled() else { return }
        guard let key = map.records.first(where: { $0.value.threadId == thread })?.key else {
            log("tg command unowned thread=\(thread)")
            return
        }
        let command = TopicCommand.parse(name: name, args: args)
        let now = clock()
        let age = sentAt.map { Int(now.timeIntervalSince1970) - $0 }
        let gate = gateState(key)
        let action = CommandPlan.decide(command, CommandState(gate: gate, host: .local, age: age,
                                                             interrupted: ctrlCSent[key] == gate.phase))
        log("tg command \(sid8(key)) message=\(messageId) \(name) \(action.word)")
        let threadId = map[key]?.threadId ?? thread
        let place = store.live.records[key]?.place
        switch action {
        case .notYet:
            commandReply(key, threadId: threadId, replyTo: messageId, reply: .notYet)
        case .reply(let reply):
            commandReply(key, threadId: threadId, replyTo: messageId, reply: reply)
        case .react:
            notice(key, replyTo: messageId, .delivered)
        case .screen:
            if let html = terminal.screen(place: place) {
                commandReply(key, threadId: threadId, replyTo: messageId, text: html, html: true, silent: true)
            } else {
                commandReply(key, threadId: threadId, replyTo: messageId, reply: .terminalFailed)
            }
        case .key(let commandKey):
            guard terminal.key(place: place, key: commandKey) else {
                commandReply(key, threadId: threadId, replyTo: messageId, reply: .terminalFailed)
                return
            }
            if commandKey == .ctrlC { ctrlCSent[key] = gate.phase }
            notice(key, replyTo: messageId, .delivered)
            if commandKey == .ctrlC || commandKey == .esc, prompts[key] != nil {
                let stamp = now.timeIntervalSince1970
                step(key) { $0.interrupted(now: stamp) }
            }
        case .rename(let newName):
            store.renameSession(key, to: newName)
            notice(key, replyTo: messageId, .delivered)
        case .confirmKill:
            commandReply(key, threadId: threadId, replyTo: messageId, reply: .killLocal)
        case .status:
            let text: String
            if let live = store.live.records[key] {
                text = TopicStatus.text(for: live, usage: store.usage[SessionKey.local],
                                        readOnly: TopicStatus.readOnly(live), now: now)
            } else {
                text = CommandReply.ended.text ?? ""
            }
            commandReply(key, threadId: threadId, replyTo: messageId, text: text, html: false, silent: true)
        case .now(let lines):
            echoes.remember(lines.joined(separator: "\n"), message: messageId, for: key, at: clock())
            let outcome = await terminal.now(place: place, lines: lines, sid8: sid8(key))
            log("tg command done \(sid8(key)) message=\(messageId) now \(outcome.rawValue)")
            switch outcome {
            case .deliveredBusy:
                turnPrompts[key] = messageId
                notice(key, replyTo: messageId, .delivered)
            case .deliveredIdle:
                notice(key, replyTo: messageId, .delivered)
                let stamp = clock().timeIntervalSince1970
                step(key) { $0.typedNow(now: stamp) }
            case .dialog:
                echoes.forget(message: messageId, for: key)
                commandReply(key, threadId: threadId, replyTo: messageId, reply: .nowDialog)
            case .draft:
                echoes.forget(message: messageId, for: key)
                commandReply(key, threadId: threadId, replyTo: messageId, reply: .nowDraft)
            case .unknown:
                echoes.forget(message: messageId, for: key)
                commandReply(key, threadId: threadId, replyTo: messageId, reply: .nowUnknown)
            case .normal:
                echoes.forget(message: messageId, for: key)
                commandReply(key, threadId: threadId, replyTo: messageId, reply: .nowNormal)
            case .answerBusy:
                echoes.forget(message: messageId, for: key)
                commandReply(key, threadId: threadId, replyTo: messageId, reply: .answerBusy)
            case .failed:
                echoes.forget(message: messageId, for: key)
                commandReply(key, threadId: threadId, replyTo: messageId, reply: .terminalFailed)
            case .partial:
                echoes.forget(message: messageId, for: key)
                commandReply(key, threadId: threadId, replyTo: messageId, reply: .nowPartial)
            }
        }
    }

    private func commandReply(_ key: SessionKey, threadId: Int, replyTo: Int, reply: CommandReply, id: Int? = nil) {
        if let reaction = reply.promptReaction {
            notice(key, replyTo: replyTo, reaction)
            return
        }
        commandReply(key, threadId: threadId, replyTo: replyTo, text: reply.text ?? "", html: false,
                     silent: reply.silent)
    }

    private func commandReply(_ key: SessionKey, threadId: Int, replyTo: Int, text: String, html: Bool, silent: Bool) {
        noticeSequence += 1
        dispatch(.commandReply(key, threadId: threadId, replyTo: replyTo, text: text, html: html,
                               id: noticeSequence, silent: silent))
    }

    /// Sends a held prompt again once its retry time has passed.
    func tickPrompts() {
        guard running, isEnabled() else { return }
        let now = clock().timeIntervalSince1970
        for key in promptKeys { step(key) { $0.tick(now: now) } }
    }

    /// A queue hears every change, so a turn that goes working then done between two prompts still counts as a move.
    private func refreshPrompts() {
        guard running, isEnabled() else { return }
        let now = clock().timeIntervalSince1970
        for key in promptKeys {
            let state = gateState(key)
            step(key) { $0.setState(state, now: now) }
        }
    }

    private var promptKeys: [SessionKey] {
        prompts.keys.sorted { ($0.host, $0.sessionId) < ($1.host, $1.sessionId) }
    }

    private func step(_ key: SessionKey, _ body: (inout PromptQueue) -> [PromptAction]) {
        var queue = prompts[key] ?? PromptQueue()
        let actions = body(&queue)
        prompts[key] = queue
        perform(actions, for: key)
    }

    /// The topic counts as open by the rule its view follows, not by its record: a deleted topic has no record
    /// while it is recreated, and a resumed session's record stays closed until the reopen lands.
    private func gateState(_ key: SessionKey) -> GateState {
        let live = store.live.records[key]
        let phase: PromptPhase = ended.contains(key) ? .ended : live.map { PromptPhase($0.phase) } ?? .ended
        return GateState(phase: phase, ask: store.held[key] != nil,
                         topicOpen: phase != .ended && !store.archived.contains(key),
                         terminal: live.map { !TopicStatus.readOnly($0) } ?? false)
    }

    /// Runs a queue's actions in order. A dispatch records the echo before delivery, since the prompt's hook can
    /// arrive before delivery returns, and its outcome's actions run after the ones already listed. The prompt's ref
    /// is on disk before it is typed, so a crash mid-delivery reports it dropped and never types it again.
    private func perform(_ actions: [PromptAction], for key: SessionKey) {
        var work = actions
        var index = 0
        while index < work.count {
            switch work[index] {
            case .reply(let id, let reply):
                notice(key, replyTo: id, reply)
            case .dispatch(let id, let lines):
                echoes.remember(lines.joined(separator: "\n"), message: id, for: key, at: clock())
                if promptRefs() != savedPromptRefs { savePending() }
                let gate = gateState(key)
                let free = (prompts[key]?.decision(for: gate) ?? GateDecision.decide(gate)) == .deliver
                let outcome: PromptOutcome = free ? delivery(key, id, lines) : (gate.ask ? .heldDialog : .heldBusy)
                log("tg prompt deliver \(sid8(key)) message=\(id) lines=\(lines.count) \(outcome.rawValue)")
                if outcome != .delivered { echoes.forget(message: id, for: key) }
                if var queue = prompts[key] {
                    let now = clock().timeIntervalSince1970
                    if !free { work += queue.setState(gate, now: now) }
                    work += queue.settle(id: id, outcome: outcome, now: now)
                    prompts[key] = queue
                }
            }
            index += 1
        }
        if let queue = prompts[key], queue.refs.isEmpty, queue.moveDeadline == nil || gateState(key).phase == .ended {
            prompts[key] = nil
        }
        if promptRefs() != savedPromptRefs { savePending() }
    }

    private func notice(_ key: SessionKey, replyTo: Int, _ reply: PromptReply) {
        guard let threadId = map[key]?.threadId else {
            log("tg prompt reply \(sid8(key)) message=\(replyTo) \(reply.rawValue) no topic")
            return
        }
        noticeSequence += 1
        dispatch(.notice(key, threadId: threadId, replyTo: replyTo, reply: reply, id: noticeSequence))
    }

    private func dropLeftoverPrompts() {
        guard !promptLeftovers.isEmpty else { return }
        let leftovers = promptLeftovers
        promptLeftovers = []
        for ref in leftovers { notice(ref.key, replyTo: ref.messageId, .dropped) }
        savePending()
    }

    private func promptRefs() -> Set<PendingRef> {
        var refs = Set(promptLeftovers)
        for (key, queue) in prompts {
            for id in queue.refs { refs.insert(PendingRef(key: key, messageId: id, kind: .queuedPrompt)) }
        }
        return refs
    }

    private func savePending() {
        savedPromptRefs = promptRefs()
        try? PendingPersistence.save(asks.refs.union(savedPromptRefs), to: supportDir)
    }

    /// Records text the bridge delivered for the owner's message, so the prompt echo it causes is not posted back.
    func rememberPrompt(_ text: String, message: Int, for key: SessionKey, at now: Date? = nil) {
        echoes.remember(text, message: message, for: key, at: now ?? clock())
    }

    /// The callback answer for a press. The poller drops presses from anyone off the allowlist before this.
    func press(token: String, index: Int) -> String {
        let press = asks.press(token: token, index: index, current: isCurrent)
        perform(press, via: "press")
        return press.reply
    }

    /// The notice under an Other… reply, empty when the question's own edit says enough. The poller admits only
    /// allowlisted senders replying to a stored prompt id.
    func reply(to messageId: Int, text: String) -> String {
        let press = asks.reply(to: messageId, text: text, current: isCurrent)
        perform(press, via: "reply")
        return press.reply
    }

    private func isCurrent(_ key: SessionKey, _ id: UUID) -> Bool {
        store.held[key].map { $0.id == id && $0.sending == nil } ?? false
    }

    private func perform(_ press: AskPress, via: String) {
        switch press {
        case .expired:
            log("tg ask \(via) expired")
        case .repeated:
            log("tg ask \(via) repeat")
        case .update(let op, _):
            log("tg ask \(via) keyboard")
            if let op { dispatch(.ask(op)) }
        case .answer(let key, let answer, _):
            log("tg ask \(via) \(sid8(key)) \(answer.rawValue)")
            store.answer(key, answer, by: .telegram)
        case .choose(let key, let choices, _):
            log("tg ask \(via) \(sid8(key)) questions=\(choices.count)")
            store.answer(key, choices: choices, by: .telegram)
        }
    }

    func finish(_ op: TopicOp, _ result: TelegramResult) {
        inflight.remove(op.opKey)
        if case .ask(let ask) = op { return finishAsk(ask, result) }
        if case .deleteMessage(let key, let messageId) = op {
            switch result {
            case .ok, .notModified: log("tg progress deleted \(sid8(key)) message=\(messageId)")
            case .failed, .threadGone: log("tg progress delete failed \(sid8(key))")
            default: break
            }
            reconcile()
            return
        }
        if case .postList = op { return finishList(op, result) }
        if case .editList = op { return finishList(op, result) }
        if case .postMessage(let key, _, let post) = op {
            let left = (sending[key] ?? 1) - 1
            sending[key] = left > 0 ? left : nil
            switch result {
            case .ok(let reply):
                progressSent(key, post.sequence, reply)
                if let replyTo = post.replyTo { notice(key, replyTo: replyTo, post.error ? .errored : .answered) }
            case .failed:
                progress[key]?.posts.removeAll { $0.sequence == post.sequence && $0.messageId == nil }
            default:
                break
            }
            if result != .threadGone, progress[key]?.held == post.sequence {
                progress[key]?.held = nil
                releaseProgress(key)
            }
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

    /// The list's message id and confirmed text. A failed post or edit keeps its text so the same
    /// attempt does not repeat on every reconcile; the next row change tries again. A gone answer
    /// clears both, so a recreated topic gets a fresh list message.
    private func finishList(_ op: TopicOp, _ result: TelegramResult) {
        let key = op.key
        let left = (sending[key] ?? 1) - 1
        sending[key] = left > 0 ? left : nil
        switch op {
        case .postList(_, _, let listId, let text):
            let rows = listState(key, listId)?.model.rows.count ?? 0
            switch result {
            case .ok(let reply):
                if var state = listState(key, listId) {
                    state.messageId = reply.messageId
                    state.text = text
                    setListState(key, state)
                }
                log("tg list post \(sid8(key)) rows=\(rows)")
            case .threadGone:
                clearList(key, listId)
                log("tg list requeued \(sid8(key))")
                // The record goes too, so the list is not posted into the same dead topic again.
                forget(op)
                return
            case .failed:
                if var state = listState(key, listId) { state.text = text; setListState(key, state) }
                log("tg list post failed \(sid8(key))")
            default:
                break
            }
        case .editList(_, _, _, let listId, let text):
            let rows = listState(key, listId)?.model.rows.count ?? 0
            switch result {
            case .ok, .notModified:
                if var state = listState(key, listId) { state.text = text; setListState(key, state) }
                log("tg list edit \(sid8(key)) rows=\(rows)")
            case .threadGone:
                clearList(key, listId)
            default:
                if var state = listState(key, listId) { state.text = text; setListState(key, state) }
                log("tg list edit failed \(sid8(key))")
            }
        default:
            break
        }
        pruneLists(key)
        reconcile()
    }

    private func finishAsk(_ op: AskOp, _ result: TelegramResult) {
        let follow = asks.finish(op, result)
        let id = sid8(op.key)
        switch (op, result) {
        case (.post(_, let threadId, _, _, let keyboard), .ok(let reply)):
            log("tg ask post \(id) thread=\(threadId) message=\(reply.messageId ?? 0) buttons=\(keyboard.joined().count)")
        case (.post, .threadGone):
            log("tg ask requeued \(id)")
            forget(.ask(op))
        case (.post, _):
            log("tg ask post failed \(id)")
        case (.prompt(_, let threadId, _, _, _), .ok(let reply)):
            log("tg ask prompt \(id) thread=\(threadId) message=\(reply.messageId ?? 0)")
            forceReplies.replace(Set(asks.prompts.keys))
            return
        case (.prompt, _):
            log("tg ask prompt failed \(id)")
            return
        case (.keyboard(_, let messageId, _), _):
            log("tg ask keyboard \(id) message=\(messageId) \(result.logName)")
            return
        case (.edit(_, let messageId, _), _):
            log("tg ask edit \(id) message=\(messageId) \(result.logName)")
            return
        case (.close(_, let messageId, let part, _), _):
            log("tg ask \(part == nil ? "expire" : "close") \(id) message=\(messageId)")
        }
        if let follow { dispatch(.ask(follow)) }
        savePending()
        reconcile()
    }

    private func listState(_ key: SessionKey, _ listId: Int) -> ListState? {
        lists[key]?.first { $0.listId == listId }
    }

    private func setListState(_ key: SessionKey, _ state: ListState) {
        guard var states = lists[key],
              let index = states.firstIndex(where: { $0.listId == state.listId }) else { return }
        states[index] = state
        lists[key] = states
    }

    private func clearList(_ key: SessionKey, _ listId: Int) {
        guard var state = listState(key, listId) else { return }
        state.messageId = nil
        state.text = nil
        setListState(key, state)
    }

    /// Turns a hook event into the message to post. Text is never written to the log, only counted.
    private func receive(_ hook: TelegramHook) {
        guard isEnabled() else { return }
        let key = hook.key
        var posts: [MessagePost] = []
        switch hook {
        case .reply(_, let text):
            let stripped = text.trimmingCharacters(in: .whitespacesAndNewlines)
            replyProgress(key, stripped)
            flushProgress(key, track: false)
            lastReplies[key] = stripped
            let parts = TelegramHTML.parts(text)
            turnNotices[key, default: TurnNotice()].replied = true
            let replyTo = turnPrompts.removeValue(forKey: key)
            for start in stride(from: 0, to: parts.count, by: Self.partsPerOp) {
                let chunk = Array(parts[start..<min(start + Self.partsPerOp, parts.count)])
                posts.append(MessagePost(parts: chunk, silent: false, html: true, priority: .reply,
                                         sequence: nextSequence(), replyTo: start == 0 ? replyTo : nil))
            }
        case .prompt(_, let text, let raw):
            lastReplies[key] = nil
            progress[key]?.posts.removeAll { !$0.drop }
            resetList(key)
            turnNotices[key] = TurnNotice()
            turnPrompts[key] = echoes.take(raw, for: key, at: clock())
            guard turnPrompts[key] == nil else {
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
        case .systemTurn:
            lastReplies[key] = nil
            progress[key]?.posts.removeAll { !$0.drop }
            turnPrompts[key] = nil
        case .notification(_, let type):
            let line: String?
            switch type {
            case "idle_prompt":
                // A reply already told the owner the session waits; the line is for a turn that
                // ended without one, such as an interrupt, and never posts twice.
                var notice = turnNotices[key] ?? TurnNotice()
                guard !notice.replied, !notice.idlePosted else { return }
                notice.idlePosted = true
                turnNotices[key] = notice
                line = "⏳ Waiting for your input"
            case "permission_prompt":
                // A held permission or question already posted its own messages with buttons, and this
                // notification comes seconds later, often after the answer. Only a held plan, which has
                // no Telegram message, still needs the line.
                guard case .plan? = store.held[key]?.prompt else { return }
                line = "🔐 Waiting for permission"
            default: line = nil
            }
            if let line {
                posts = [MessagePost(parts: [line], silent: false, html: false,
                                     priority: .notice, sequence: nextSequence())]
            }
        case .failure(_, let kind):
            flushProgress(key, track: false)
            let replyTo = turnPrompts.removeValue(forKey: key)
            posts = [MessagePost(parts: ["⚠️ Error: \(kind)"], silent: false, html: false, priority: .notice,
                                 sequence: nextSequence(), replyTo: replyTo, error: replyTo != nil)]
        case .compacting(_, let started):
            let line = started ? "🗜 Compacting the conversation" : "✅ Compaction finished"
            posts = [MessagePost(parts: [line], silent: true, html: false,
                                 priority: .notice, sequence: nextSequence())]
        case .agentCall(let key, let type, let description):
            let index = currentListIndex(key)
            var states = lists[key] ?? []
            states[index].model.call(type: type, description: description)
            lists[key] = states
            pruneLists(key)
        case .agentStart(let key, let id, let type, let sessionTranscript):
            let index = listIndex(holding: key, id: id) ?? currentListIndex(key)
            let metaPath = SubagentTranscript.metaPath(agentId: id, sessionId: key.sessionId,
                                                       sessionTranscript: sessionTranscript, explicit: nil)
            let meta = metaPath.flatMap { SubagentTranscript.meta(atPath: $0) }
            let transcript = SubagentTranscript.path(agentId: id, sessionId: key.sessionId,
                                                      sessionTranscript: sessionTranscript, explicit: nil)
            var states = lists[key] ?? []
            states[index].model.start(id: id, type: type, meta: meta, transcript: transcript)
            lists[key] = states
            pruneLists(key)
        case .agentStop(let key, let id, let type, let transcript, let sessionTranscript):
            let index = listIndex(holding: key, id: id) ?? currentListIndex(key)
            let path = SubagentTranscript.path(agentId: id, sessionId: key.sessionId,
                                               sessionTranscript: sessionTranscript, explicit: transcript)
            let stats = path.map { SubagentTranscript.stats(atPath: $0) } ?? AgentRunStats()
            let metaPath = SubagentTranscript.metaPath(agentId: id, sessionId: key.sessionId,
                                                       sessionTranscript: sessionTranscript, explicit: transcript)
            let meta = metaPath.flatMap { SubagentTranscript.meta(atPath: $0) }
            var states = lists[key] ?? []
            states[index].model.stop(id: id, type: type, stats: stats, meta: meta, transcript: path)
            lists[key] = states
            pruneLists(key)
        }
        hold(posts, for: key)
    }

    /// Re-reads every running row and plans the edits their new numbers need. A list with no running
    /// rows is skipped, and a tick whose text is unchanged plans nothing.
    func tick() {
        guard running, isEnabled() else { return }
        let now = clock()
        var changed = false
        for key in lists.keys {
            guard var states = lists[key], !states.isEmpty else { continue }
            for index in states.indices where states[index].model.hasRunning {
                if states[index].model.refreshRunning(stats: { path in
                    SubagentTranscript.runningStats(atPath: path, now: now)
                }) {
                    changed = true
                }
            }
            lists[key] = states
        }
        if changed { reconcile() }
    }

    /// The index of the list that holds an agent's row, newest first, so a late stop finds the message
    /// a busy earlier turn posted. Nil means the agent is new to this session.
    private func listIndex(holding key: SessionKey, id: String) -> Int? {
        guard let states = lists[key] else { return nil }
        for index in states.indices.reversed()
        where states[index].model.rows.contains(where: { $0.agentId == id }) {
            return index
        }
        return nil
    }

    /// The newest list, which a prompt, an Agent call, or a new agent belongs to, made on demand.
    private func currentListIndex(_ key: SessionKey) -> Int {
        if lists[key]?.isEmpty ?? true { appendList(key) }
        return (lists[key]?.count ?? 1) - 1
    }

    private func appendList(_ key: SessionKey) {
        listSequence += 1
        lists[key, default: []].append(ListState(listId: listSequence))
    }

    private func resetList(_ key: SessionKey) {
        guard lists[key] != nil else { return }
        appendList(key)
        pruneLists(key)
    }

    /// Keeps the newest list plus any older one that still has a running row or owes an edit, then caps
    /// the rest so a long session's list state cannot grow without limit.
    private func pruneLists(_ key: SessionKey) {
        guard var states = lists[key], states.count > 1 else { return }
        let newest = states.count - 1
        states = states.enumerated().filter { index, state in
            index == newest || state.model.hasRunning || state.text != state.model.text
        }.map(\.element)
        while states.count > Self.liveListCap { states.removeFirst() }
        lists[key] = states
    }

    /// Holds messages until their topic can take them. A message re-queued after its topic vanished
    /// sorts back ahead of anything that arrived after it.
    private func hold(_ posts: [MessagePost], for key: SessionKey) {
        guard !posts.isEmpty else { return }
        var held = (pending[key] ?? []) + posts
        held.sort { $0.sequence < $1.sequence }
        if let lane = progress[key]?.held, held.dropLast(Self.pendingCap).contains(where: { $0.sequence == lane }) {
            progress[key]?.held = nil
            progress[key]?.posts.removeAll { $0.sequence == lane && $0.messageId == nil }
        }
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
            guard let threadId = takingThread(key, views) else { continue }
            let posts = pending.removeValue(forKey: key) ?? []
            sending[key, default: 0] += posts.count
            for post in posts {
                dispatch(.postMessage(key, threadId: threadId, post: post))
            }
        }
    }

    private func takingThread(_ key: SessionKey, _ views: [SessionKey: TopicView]) -> Int? {
        guard let record = map[key] else { return nil }
        if record.state.isOpen { return TopicPlan.settled(record, view: views[key]) ? record.threadId : nil }
        return views[key]?.state.isOpen == true ? nil : record.threadId
    }

    /// The subagent list work this reconcile owes, per live list: one post for the turn, or one edit when
    /// its text moved. It waits for the topic and its opening and pinned status, like a conversation
    /// message, so a list is the topic's third message at the earliest, and its session stays owed until
    /// the op is answered.
    private func pendingListOps(_ views: [SessionKey: TopicView]) -> [TopicOp] {
        var ops: [TopicOp] = []
        for key in lists.keys.sorted(by: { ($0.host, $0.sessionId) < ($1.host, $1.sessionId) }) {
            guard let states = lists[key], let threadId = takingThread(key, views) else { continue }
            for state in states {
                guard let text = state.model.text else { continue }
                if let messageId = state.messageId {
                    guard state.text != text,
                          !inflight.contains(TopicOpKey(kind: .listEdit, topic: key, listId: state.listId))
                    else { continue }
                    ops.append(.editList(key, threadId: threadId, messageId: messageId,
                                         listId: state.listId, text: text))
                } else if state.text != text,
                          !inflight.contains(TopicOpKey(kind: .list, topic: key, listId: state.listId)) {
                    ops.append(.postList(key, threadId: threadId, listId: state.listId, text: text))
                }
            }
        }
        return ops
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
        case .editStatus, .postOpening, .editOpening, .postMessage, .notice, .commandReply:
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
        case .pinStatus, .probeTopic, .postMessage, .deleteMessage, .postList, .editList, .ask, .notice,
             .commandReply:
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
        case .editStatus, .pinStatus, .probeTopic, .deleteMessage:
            return nil
        case .postMessage(_, let threadId, let post):
            return "tg message post \(id) thread=\(threadId) parts=\(post.parts.count)\(post.silent ? " silent" : "")"
                + (post.replyTo.map { " reply=\($0)" } ?? "")
        case .postList, .editList, .ask:
            return nil
        case .notice(_, let threadId, let replyTo, let reply, _) where reply.reaction != nil:
            return "tg prompt react \(id) thread=\(threadId) message=\(replyTo) \(reply.rawValue)"
        case .notice(_, let threadId, let replyTo, let reply, _):
            return "tg prompt reply \(id) thread=\(threadId) message=\(replyTo) \(reply.rawValue)"
        case .commandReply(_, let threadId, let replyTo, _, _, _, _):
            return "tg command reply \(id) thread=\(threadId) message=\(replyTo)"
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
    private let iterm: ITermScripting
    private let log: @Sendable (String) -> Void

    let threads = TopicThreads()
    let forceReplies = ForceReplyIds()
    private var bridge: TelegramBridge?
    private var poller: TelegramPoller?
    private var tickTimer: Timer?
    private var promptTimer: Timer?
    private var changeSink: AnyCancellable?
    private var usageSink: AnyCancellable?
    private var settingsSink: AnyCancellable?
    private var lastReadiness: TelegramReadiness?
    private var connection: (key: String, client: TelegramClient, queue: TelegramBotQueue, username: String, botId: Int64?)?

    init(settings: TelegramSettings, store: SessionStore, supportDir: URL, tokenOverride: String? = nil,
         notifier: BridgeNotifying = EngineBridgeNotifier(engine: .resolve()),
         iterm: ITermScripting? = nil,
         log: @escaping @Sendable (String) -> Void = { AppLog.write($0) }) {
        self.settings = settings
        self.store = store
        self.supportDir = supportDir
        self.tokenOverride = tokenOverride
        self.notifier = notifier
        self.iterm = iterm ?? ITermUnavailable()
        self.log = log
        settings.storePins(in: supportDir)
    }

    var readiness: TelegramReadiness { settings.readiness(token: token()) }

    func start(polling: Bool = true) {
        guard bridge == nil else { return }
        let transport = QueueTopicTransport(bot: { [weak self] in await self?.bot() })
        let typing = LocalPromptDelivery(script: iterm, log: log)
        let commands = LocalCommandTerminal(script: iterm)
        let bridge = TelegramBridge(
            store: store, supportDir: supportDir, threads: threads, forceReplies: forceReplies,
            isEnabled: { [weak self] in self?.readiness == .ready },
            transport: transport,
            delivery: { [store] key, id, lines in
                typing.deliver(prompt: id, place: store.live.records[key]?.place, lines: lines,
                               sid8: String(key.sessionId.prefix(8)))
            },
            terminal: commands,
            log: log)
        self.bridge = bridge
        bridge.start()
        readinessChanged()
        // A live list's running rows refresh on this tick; an idle list costs one clock read.
        tickTimer = Timer.scheduledTimer(withTimeInterval: AgentListTick.interval, repeats: true) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.bridge?.tick() }
        }
        // A held prompt retries PromptQueue.retry after its hold; with no prompt waiting this is a dictionary read.
        // The same tick reads each live transcript's new lines, one stat per session when nothing was written.
        promptTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.bridge?.tickPrompts()
                self?.bridge?.tickTranscripts()
            }
        }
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
            onPress: { [bridge, transport] token, index in
                let reply = await MainActor.run { bridge.press(token: token, index: index) }
                await transport.settle()
                return reply
            },
            onReply: { [bridge, transport] messageId, text in
                let reply = await MainActor.run { bridge.reply(to: messageId, text: text) }
                await transport.settle()
                return reply
            },
            onPrompt: { [bridge, transport] thread, messageId, text in
                await MainActor.run { bridge.prompt(thread: thread, messageId: messageId, text: text) }
                await transport.settle()
            },
            onCommand: { [bridge, transport] thread, messageId, name, args, sentAt in
                await bridge.command(thread: thread, messageId: messageId, name: name, args: args, sentAt: sentAt)
                await transport.settle()
            },
            isForceReply: { [forceReplies] messageId in forceReplies.contains(messageId) },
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
        tickTimer?.invalidate()
        tickTimer = nil
        promptTimer?.invalidate()
        promptTimer = nil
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

    /// Gated on the Telegram switch, not the Local Machine bot token, because the Remote Machine bot does the work.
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
            if connection?.key != key {
                connection = (key, client, TelegramBotQueue(client: client), me.username, me.id)
                // One attempt per connection: a failure is retried on the next connect, never in a loop.
                if let botId = me.id {
                    let supportDir = self.supportDir
                    let log = self.log
                    Task { await TelegramAvatar.ensure(client: client, botId: botId,
                                                       supportDir: supportDir, log: log) }
                }
            }
        }
        guard let connection else { return nil }
        return TelegramBot(client: connection.client, queue: connection.queue, username: connection.username,
                           botId: connection.botId,
                           settings: TelegramPollSettings(token: token, chatId: chatId, allowlist: settings.allowlist,
                                                          pins: settings.pins, usernames: !settings.usernamesOff, base: base))
    }

    private func token() -> String? {
        tokenOverride ?? settings.token(TelegramSettings.localAccount)
    }
}
