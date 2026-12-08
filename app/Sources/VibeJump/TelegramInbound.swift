import Foundation

enum TelegramDropReason: String, Equatable, Sendable {
    case chat, sender, topic, kind, service
    case otherBot = "other-bot"
}

enum TelegramInbound: Equatable, Sendable {
    case prompt(threadId: Int?, text: String)
    case command(threadId: Int?, name: String, args: String)
    case press(token: String, index: Int, callbackId: String)
    case forceReply(threadId: Int?, replyTo: Int, text: String)
    case drop(TelegramDropReason)
}

enum TelegramCommandName: String, Sendable {
    case screen, esc, interrupt, key, kill, rename, status, list, new
}

struct TelegramChat: Decodable, Equatable, Sendable { let id: Int64? }
struct TelegramUser: Decodable, Equatable, Sendable { let id: Int64? }
struct TelegramMessageRef: Decodable, Equatable, Sendable { let messageId: Int? }

struct TelegramMessage: Decodable, Equatable, Sendable {
    let messageId: Int?
    let messageThreadId: Int?
    let text: String?
    let chat: TelegramChat?
    let from: TelegramUser?
    let replyToMessage: TelegramMessageRef?
}

struct TelegramCallbackQuery: Decodable, Equatable, Sendable {
    let id: String?
    let data: String?
    let from: TelegramUser?
    let message: TelegramMessage?
}

/// The subset of an Update this bridge reads.
struct TelegramUpdate: Decodable, Equatable, Sendable {
    let updateId: Int
    let message: TelegramMessage?
    let callbackQuery: TelegramCallbackQuery?
}

enum TelegramInboundParser {
    /// Every topic message replies to the topic root, so only the stored ForceReply id marks an answer.
    static func parse(_ update: TelegramUpdate, chatId: Int64, allowed: Set<Int64>,
                      botUsername: String, forceReplyMessageId: Int? = nil,
                      ownsTopic: ((Int?) -> Bool)? = nil) -> TelegramInbound {
        if let message = update.message {
            return parseMessage(message, chatId: chatId, allowed: allowed, botUsername: botUsername,
                                forceReplyMessageId: forceReplyMessageId, ownsTopic: ownsTopic)
        }
        if let query = update.callbackQuery {
            return parseCallback(query, chatId: chatId, allowed: allowed)
        }
        return .drop(.kind)
    }

    private static func parseMessage(_ message: TelegramMessage, chatId: Int64, allowed: Set<Int64>,
                                     botUsername: String, forceReplyMessageId: Int?,
                                     ownsTopic: ((Int?) -> Bool)?) -> TelegramInbound {
        guard message.chat?.id == chatId else { return .drop(.chat) }
        guard let sender = message.from?.id, allowed.contains(sender) else { return .drop(.sender) }
        guard message.messageId != nil else { return .drop(.kind) }
        guard let text = message.text, !text.isEmpty else { return .drop(.service) }
        let thread = message.messageThreadId
        if let ownsTopic, !ownsTopic(thread) { return .drop(.topic) }
        let replyTo = message.replyToMessage?.messageId
        if let replyTo, let forceReplyMessageId, replyTo == forceReplyMessageId {
            return .forceReply(threadId: thread, replyTo: replyTo, text: text)
        }
        guard text.hasPrefix("/") else { return .prompt(threadId: thread, text: text) }

        let head: Substring
        let args: String
        if let space = text.firstIndex(of: " ") {
            head = text[..<space]
            args = String(text[text.index(after: space)...])
        } else {
            head = Substring(text)
            args = ""
        }
        var name = String(head.dropFirst())
        if let at = name.firstIndex(of: "@") {
            let suffix = String(name[name.index(after: at)...])
            name = String(name[..<at])
            guard !botUsername.isEmpty, suffix.lowercased() == botUsername.lowercased() else {
                return .drop(.otherBot)
            }
        }
        // An unknown slash command is not a bridge command; it parses as a prompt, as on the VM.
        guard TelegramCommandName(rawValue: name) != nil else { return .prompt(threadId: thread, text: text) }
        return .command(threadId: thread, name: name, args: args)
    }

    private static func parseCallback(_ query: TelegramCallbackQuery, chatId: Int64,
                                      allowed: Set<Int64>) -> TelegramInbound {
        guard let message = query.message else { return .drop(.kind) }
        guard message.chat?.id == chatId else { return .drop(.chat) }
        guard let sender = query.from?.id, allowed.contains(sender) else { return .drop(.sender) }
        guard message.messageId != nil, let callbackId = query.id, let data = query.data else {
            return .drop(.kind)
        }
        let parts = data.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return .drop(.kind) }
        guard !parts[0].isEmpty, !parts[1].isEmpty, let index = Int(parts[2]) else { return .drop(.kind) }
        return .press(token: String(parts[1]), index: index, callbackId: callbackId)
    }
}

enum TelegramPollBatch: Equatable, Sendable {
    case updates([TelegramUpdate])
    case retryAfter(Int)
    case conflict
    case failed
}

/// Telegram answers HTTP 409 when two pollers share one token.
enum TelegramInboundWire {
    static func decodePoll(status: Int, body: Data) -> TelegramPollBatch {
        if status == 409 { return .conflict }
        guard let root = try? decoder().decode(GetUpdatesResponse.self, from: body) else { return .failed }
        // The VM bridge also treats a conflict description as the two-poller case.
        if let description = root.description, description.lowercased().contains("conflict") {
            return .conflict
        }
        if status == 429 { return .retryAfter(max(1, root.parameters?.retryAfter ?? 30)) }
        guard root.ok, let updates = root.result else { return .failed }
        return .updates(updates)
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }
}

private struct GetUpdatesResponse: Decodable {
    let ok: Bool
    let result: [TelegramUpdate]?
    let description: String?
    let parameters: ResponseParameters?
}

private struct ResponseParameters: Decodable {
    let retryAfter: Int?
}

/// Telegram takes the offset as the highest consumed update id plus one.
enum TelegramOffset {
    static func read(_ url: URL) -> Int {
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return 0 }
        return max(0, value)
    }

    static func write(_ value: Int, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try HookInstaller.writeAtomically(Data("\(value)\n".utf8), to: url, mode: 0o600)
    }
}

struct TelegramPollSettings: Equatable, Sendable {
    var token: String
    var chatId: Int64
    var allowed: [Int64]
    var base: URL
}

enum TelegramPollOutcome: Equatable, Sendable {
    case ok(accepted: Int, dropped: Int)
    case conflict
    case retryAfter(Int)
    case unreachable
    case failed
}

/// The offset is committed before any reply is queued, so a restart never replays an action.
final class TelegramPoller: @unchecked Sendable {
    typealias Provider = @Sendable () async -> (TelegramPollSettings, TelegramBot)?

    static let pollTimeout = 50
    static let httpTimeout: TimeInterval = 60
    static let idleWait: TimeInterval = 5
    // Matches TunnelManager's backoff ladder.
    static let backoffSteps: [TimeInterval] = [1, 2, 4, 8, 16, 30]

    private let provider: Provider
    private let offsetURL: URL
    private let log: @Sendable (String) -> Void
    private let onConflict: @Sendable () async -> Void
    private let ownsTopic: (@Sendable (Int?) -> Bool)?
    private let sleep: @Sendable (TimeInterval) async -> Void
    private var task: Task<Void, Never>?
    private var stopped = false

    init(provider: @escaping Provider, offsetURL: URL,
         log: @escaping @Sendable (String) -> Void,
         onConflict: @escaping @Sendable () async -> Void = {},
         ownsTopic: (@Sendable (Int?) -> Bool)? = nil,
         sleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
             guard seconds > 0 else { return }
             try? await Task.sleep(nanoseconds: UInt64(min(seconds, 3_600) * 1_000_000_000))
         }) {
        self.provider = provider
        self.offsetURL = offsetURL
        self.log = log
        self.onConflict = onConflict
        self.ownsTopic = ownsTopic
        self.sleep = sleep
    }

    func start() {
        guard task == nil else { return }
        stopped = false
        task = Task { [weak self] in await self?.loop() }
    }

    func stop() {
        stopped = true
        task?.cancel()
        task = nil
    }

    static func backoffDelay(failures: Int) -> TimeInterval {
        backoffSteps[min(max(failures, 1), backoffSteps.count) - 1]
    }

    private func loop() async {
        var failures = 0
        var refused = false
        while !stopped && !Task.isCancelled {
            guard let (config, bot) = await provider() else {
                await sleep(Self.idleWait)
                continue
            }
            let outcome = await Self.pollOnce(client: bot.client, config: config, queue: bot.queue,
                                              offsetURL: offsetURL, botUsername: bot.username,
                                              log: log, drain: false, ownsTopic: ownsTopic)
            switch outcome {
            case .ok:
                failures = 0
                refused = false
            case .conflict:
                await onConflict()
                return
            case .retryAfter(let seconds):
                await sleep(TimeInterval(seconds))
            case .unreachable:
                failures += 1
                await sleep(Self.backoffDelay(failures: failures))
            case .failed:
                if !refused {
                    log("tg poll refused")
                    refused = true
                }
                await sleep(1)
            }
        }
    }

    static func username(_ client: TelegramClient) async -> String {
        if case .reply(let bot) = await client.reply("getMe") { return bot["username"] as? String ?? "" }
        return ""
    }

    static func pollOnce(client: TelegramClient, config: TelegramPollSettings, queue: TelegramBotQueue,
                         offsetURL: URL, botUsername: String,
                         log: @Sendable (String) -> Void, drain: Bool,
                         ownsTopic: (@Sendable (Int?) -> Bool)? = nil) async -> TelegramPollOutcome {
        let offset = TelegramOffset.read(offsetURL)
        let payload: [String: Any] = [
            "offset": offset + 1,
            "timeout": pollTimeout,
            "allowed_updates": ["message", "callback_query"],
        ]
        let body = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]))
            ?? Data("{}".utf8)
        guard let (status, data) = await client.raw("getUpdates", body: body, timeout: httpTimeout) else {
            return .unreachable
        }
        switch TelegramInboundWire.decodePoll(status: status, body: data) {
        case .conflict: return .conflict
        case .retryAfter(let seconds): return .retryAfter(seconds)
        case .failed: return .failed
        case .updates(let updates):
            return await apply(updates, config: config, queue: queue, offset: offset,
                               offsetURL: offsetURL, botUsername: botUsername, log: log, drain: drain,
                               ownsTopic: ownsTopic)
        }
    }

    private static func apply(_ updates: [TelegramUpdate], config: TelegramPollSettings,
                              queue: TelegramBotQueue, offset: Int, offsetURL: URL,
                              botUsername: String, log: @Sendable (String) -> Void,
                              drain: Bool, ownsTopic: (@Sendable (Int?) -> Bool)?) async -> TelegramPollOutcome {
        guard !updates.isEmpty else { return .ok(accepted: 0, dropped: 0) }

        var maxId = offset
        for update in updates { maxId = max(maxId, update.updateId) }
        if maxId > offset {
            do { try TelegramOffset.write(maxId, to: offsetURL) }
            catch {
                log("tg offset write failed")
                return .failed
            }
        }

        var accepted = 0
        var dropped = 0
        let allowed = Set(config.allowed)
        for update in updates {
            let inbound = TelegramInboundParser.parse(update, chatId: config.chatId,
                                                      allowed: allowed, botUsername: botUsername,
                                                      ownsTopic: ownsTopic)
            switch inbound {
            case .drop(let reason):
                dropped += 1
                log("tg drop reason=\(reason.rawValue)")
            case .prompt(let thread, _), .command(let thread, _, _), .forceReply(let thread, _, _):
                accepted += 1
                await deliver(notYet(config.chatId, thread: thread, updateId: update.updateId),
                              queue: queue, drain: drain)
            case .press(_, _, let callbackId):
                accepted += 1
                await deliver(answer(callbackId), queue: queue, drain: drain)
            }
        }
        if drain { while await queue.step() == .more {} }
        return .ok(accepted: accepted, dropped: dropped)
    }

    private static func deliver(_ op: TelegramOp, queue: TelegramBotQueue, drain: Bool) async {
        if drain { await queue.stageForTest(op) } else { queue.enqueue(op) }
    }

    private static func notYet(_ chatId: Int64, thread: Int?, updateId: Int) -> TelegramOp {
        var fields: [String: Any] = ["chat_id": chatId, "text": "Not yet", "disable_notification": true]
        if let thread { fields["message_thread_id"] = thread }
        return TelegramOp(key: "notyet:\(updateId)", priority: .notice, calls: [.json("sendMessage", fields)])
    }

    private static func answer(_ callbackId: String) -> TelegramOp {
        TelegramOp(key: "answer:\(callbackId)", priority: .notice,
                   calls: [.json("answerCallbackQuery",
                                 ["callback_query_id": callbackId, "text": "expired"])])
    }
}

@MainActor
enum TelegramPollOnceCommand {
    static func run(defaults: UserDefaults) async -> Int32 {
        let settings = TelegramSettings(defaults: defaults,
                                        secrets: KeychainService(name: TelegramSettings.service))
        let piped = isatty(STDIN_FILENO) == 0
            ? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        guard let token = piped.isEmpty ? settings.token(TelegramSettings.macAccount) : piped,
              !token.isEmpty else {
            print("No bot token saved for This Mac.")
            return 2
        }
        guard let chatId = settings.chatID else {
            print("No group chat id saved.")
            return 2
        }
        guard !settings.allowed.isEmpty else {
            print("No allowed user ids saved.")
            return 2
        }
        guard let base = TelegramAPI.baseURL(setting: nil) else {
            print("The Bot API base URL is invalid.")
            return 2
        }
        let client = TelegramClient(base: base, token: token, timeout: TelegramPoller.httpTimeout)
        let queue = TelegramBotQueue(client: client)
        let config = TelegramPollSettings(token: token, chatId: chatId,
                                          allowed: settings.allowed, base: base)
        let username = await TelegramPoller.username(client)
        let outcome = await TelegramPoller.pollOnce(
            client: client, config: config, queue: queue,
            offsetURL: AppDelegate.supportDir.appendingPathComponent("telegram-offset"),
            botUsername: username, log: { AppLog.write($0) }, drain: true)
        switch outcome {
        case .ok(let accepted, let dropped):
            print("polled accepted=\(accepted) dropped=\(dropped)")
            return 0
        case .conflict:
            print("Another copy is polling this bot")
            return 1
        case .retryAfter(let seconds):
            print("Telegram is rate limited. Try again in \(seconds) s.")
            return 1
        case .unreachable:
            print("Unreachable")
            return 1
        case .failed:
            print("Telegram refused the poll")
            return 1
        }
    }
}
