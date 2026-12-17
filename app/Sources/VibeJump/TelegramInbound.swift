import Foundation

enum TelegramDropReason: String, Equatable, Sendable {
    case chat, sender, topic, kind, service
    case otherBot = "other-bot"
    case pinMismatch = "pin-mismatch"
    case usernamesOff = "usernames-off"
}

enum TelegramInbound: Equatable, Sendable {
    case prompt(threadId: Int?, messageId: Int, text: String)
    case command(threadId: Int?, messageId: Int, name: String, args: String, sentAt: Int?)
    case press(token: String, index: Int, callbackId: String)
    case forceReply(threadId: Int?, replyTo: Int, text: String)
    case pinned(threadId: Int?)
    case drop(TelegramDropReason)
}

struct TelegramParse: Equatable, Sendable {
    let inbound: TelegramInbound
    var pin: TelegramPin?
}

enum TelegramCommandName: String, Sendable {
    case screen, esc, interrupt, key, kill, rename, status, now, list, new
}

struct TelegramChat: Decodable, Equatable, Sendable { let id: Int64? }
struct TelegramUser: Decodable, Equatable, Sendable {
    let id: Int64?
    var username: String?
}
struct TelegramMessageRef: Decodable, Equatable, Sendable { let messageId: Int? }

struct TelegramMessage: Decodable, Equatable, Sendable {
    let messageId: Int?
    let messageThreadId: Int?
    let text: String?
    let date: Int?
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
    /// Every topic message replies to the topic root, so only a stored ForceReply id marks an answer.
    static func parse(_ update: TelegramUpdate, chatId: Int64, allowlist: TelegramAllowlist,
                      pins: [String: Int64], usernames: Bool = true, botUsername: String,
                      isForceReply: (Int) -> Bool = { _ in false },
                      ownsTopic: ((Int?) -> Bool)? = nil) -> TelegramParse {
        if let message = update.message {
            guard message.chat?.id == chatId else { return TelegramParse(inbound: .drop(.chat)) }
            let admission = allowlist.admit(message.from, pins: pins, usernames: usernames)
            if case .denied(let reason) = admission { return TelegramParse(inbound: .drop(reason)) }
            let inbound = parseMessage(message, botUsername: botUsername,
                                       isForceReply: isForceReply, ownsTopic: ownsTopic)
            guard case .pinning(let pin) = admission else { return TelegramParse(inbound: inbound, pin: admission.pin) }
            if case .drop = inbound { return TelegramParse(inbound: inbound, pin: pin) }
            return TelegramParse(inbound: .pinned(threadId: message.messageThreadId), pin: pin)
        }
        if let query = update.callbackQuery {
            return TelegramParse(inbound: parseCallback(query, chatId: chatId, allowlist: allowlist, pins: pins,
                                                        usernames: usernames))
        }
        return TelegramParse(inbound: .drop(.kind))
    }

    private static func parseMessage(_ message: TelegramMessage, botUsername: String, isForceReply: (Int) -> Bool,
                                     ownsTopic: ((Int?) -> Bool)?) -> TelegramInbound {
        guard let messageId = message.messageId else { return .drop(.kind) }
        guard let text = message.text, !text.isEmpty else { return .drop(.service) }
        let thread = message.messageThreadId
        if let ownsTopic, !ownsTopic(thread) { return .drop(.topic) }
        let replyTo = message.replyToMessage?.messageId
        if let replyTo, isForceReply(replyTo) {
            return .forceReply(threadId: thread, replyTo: replyTo, text: text)
        }
        guard text.hasPrefix("/") else { return .prompt(threadId: thread, messageId: messageId, text: text) }

        let head: Substring
        let args: String
        if let breakAt = text.firstIndex(where: { $0 == " " || $0 == "\t" || $0 == "\n" }) {
            head = text[..<breakAt]
            args = String(text[text.index(after: breakAt)...])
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
        // An unknown slash command is not a bridge command; it parses as a prompt, as on the Remote Machine.
        guard TelegramCommandName(rawValue: name) != nil else {
            return .prompt(threadId: thread, messageId: messageId, text: text)
        }
        return .command(threadId: thread, messageId: messageId, name: name, args: args, sentAt: message.date)
    }

    private static func parseCallback(_ query: TelegramCallbackQuery, chatId: Int64,
                                      allowlist: TelegramAllowlist, pins: [String: Int64],
                                      usernames: Bool) -> TelegramInbound {
        guard let message = query.message else { return .drop(.kind) }
        guard message.chat?.id == chatId else { return .drop(.chat) }
        switch allowlist.admit(query.from, pins: pins, usernames: usernames) {
        case .allowed: break
        case .pinning: return .drop(.sender)
        case .denied(let reason): return .drop(reason)
        }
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
        // The Remote Machine bridge also treats a conflict description as the two-poller case.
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

/// The committed watermark, bound to the bot that produced it. Update ids are per bot, so a file
/// left by another bot must not resume at its ids. A pre-bot-id file (a bare number) reads as an
/// unknown bot and resets the watermark once.
struct TelegramOffsetState: Equatable {
    var botId: Int64?
    var offset: Int
}

/// Telegram takes the offset as the highest consumed update id plus one.
enum TelegramOffset {
    static func read(_ url: URL) -> TelegramOffsetState {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return TelegramOffsetState(botId: nil, offset: 0)
        }
        let fields = text.split(whereSeparator: { $0.isWhitespace })
        if fields.count == 1, let value = Int(fields[0]) {
            return TelegramOffsetState(botId: nil, offset: max(0, value))
        }
        if fields.count >= 2, let botId = Int64(fields[0]), let offset = Int(fields[1]) {
            return TelegramOffsetState(botId: botId, offset: max(0, offset))
        }
        return TelegramOffsetState(botId: nil, offset: 0)
    }

    static func write(_ state: TelegramOffsetState, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let text = state.botId.map { "\($0) \(state.offset)\n" } ?? "\(state.offset)\n"
        try HookInstaller.writeAtomically(Data(text.utf8), to: url, mode: 0o600)
    }

    /// The offset to resume from. A stored watermark from another bot (or the old plain-number
    /// file) is discarded once, and the reset is written so it happens only once.
    static func resume(_ url: URL, botId: Int64?, log: @Sendable (String) -> Void) -> TelegramOffsetState {
        let stored = read(url)
        guard let botId, stored.botId != botId else { return stored }
        if stored.botId != nil || stored.offset != 0 {
            log("tg offset bot changed")
        }
        let reset = TelegramOffsetState(botId: botId, offset: 0)
        do { try write(reset, to: url) } catch { log("tg offset write failed") }
        return reset
    }
}

struct TelegramMe: Equatable, Sendable {
    let username: String
    let id: Int64?
}

struct TelegramPollSettings: Equatable, Sendable {
    var token: String
    var chatId: Int64
    var allowlist: TelegramAllowlist
    var pins: [String: Int64]
    /// Off while the pin file is unreadable: numeric ids only, and no new pin is taken or saved.
    var usernames: Bool = true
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
    /// The callback answer for a button press: its token and button index in, the text the owner sees out.
    typealias PressHandler = @Sendable (String, Int) async -> String
    static let noAsks: PressHandler = { _, _ in "expired" }
    /// The notice for a reply to an Other… prompt, by the prompt's message id. Empty posts no notice.
    typealias ReplyHandler = @Sendable (Int, String) async -> String
    static let noReplies: ReplyHandler = { _, _ in "expired" }
    /// A topic prompt by its thread and message id. The bridge sends its own replies; with no handler the poller
    /// answers "Not yet", as a poll with no bridge behind it has nothing to gate the prompt with.
    typealias PromptHandler = @Sendable (Int, Int, String) async -> Void
    /// A topic command by its thread, message id, name, args, and message date in epoch seconds.
    typealias CommandHandler = @Sendable (Int, Int, String, String, Int?) async -> Void

    static let pollTimeout = 50
    static let httpTimeout: TimeInterval = 60
    static let idleWait: TimeInterval = 5
    // Matches TunnelManager's backoff ladder.
    static let backoffSteps: [TimeInterval] = [1, 2, 4, 8, 16, 30]

    private let provider: Provider
    private let offsetURL: URL
    private let log: @Sendable (String) -> Void
    private let onConflict: @Sendable () async -> Void
    private let onPin: @Sendable (TelegramPin) async -> Void
    private let onPress: PressHandler
    private let onReply: ReplyHandler
    private let onPrompt: PromptHandler?
    private let onCommand: CommandHandler?
    private let isForceReply: @Sendable (Int) -> Bool
    private let ownsTopic: (@Sendable (Int?) -> Bool)?
    private let sleep: @Sendable (TimeInterval) async -> Void
    private var task: Task<Void, Never>?
    private var stopped = false

    init(provider: @escaping Provider, offsetURL: URL,
         log: @escaping @Sendable (String) -> Void,
         onConflict: @escaping @Sendable () async -> Void = {},
         onPin: @escaping @Sendable (TelegramPin) async -> Void,
         onPress: @escaping PressHandler = TelegramPoller.noAsks,
         onReply: @escaping ReplyHandler = TelegramPoller.noReplies,
         onPrompt: PromptHandler? = nil,
         onCommand: CommandHandler? = nil,
         isForceReply: @escaping @Sendable (Int) -> Bool = { _ in false },
         ownsTopic: (@Sendable (Int?) -> Bool)? = nil,
         sleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
             guard seconds > 0 else { return }
             try? await Task.sleep(nanoseconds: UInt64(min(seconds, 3_600) * 1_000_000_000))
         }) {
        self.provider = provider
        self.offsetURL = offsetURL
        self.log = log
        self.onConflict = onConflict
        self.onPin = onPin
        self.onPress = onPress
        self.onReply = onReply
        self.onPrompt = onPrompt
        self.onCommand = onCommand
        self.isForceReply = isForceReply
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
                                              botId: bot.botId, log: log, onPin: onPin, onPress: onPress,
                                              onReply: onReply, onPrompt: onPrompt, onCommand: onCommand,
                                              isForceReply: isForceReply,
                                              drain: false, ownsTopic: ownsTopic)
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

    static func me(_ client: TelegramClient) async -> TelegramMe {
        guard case .reply(let bot) = await client.reply("getMe") else { return TelegramMe(username: "", id: nil) }
        return TelegramMe(username: bot["username"] as? String ?? "",
                          id: (bot["id"] as? NSNumber)?.int64Value)
    }

    static func pollOnce(client: TelegramClient, config: TelegramPollSettings, queue: TelegramBotQueue,
                         offsetURL: URL, botUsername: String, botId: Int64? = nil,
                         log: @escaping @Sendable (String) -> Void, onPin: @Sendable (TelegramPin) async -> Void,
                         onPress: PressHandler = TelegramPoller.noAsks,
                         onReply: ReplyHandler = TelegramPoller.noReplies,
                         onPrompt: PromptHandler? = nil,
                         onCommand: CommandHandler? = nil,
                         isForceReply: @Sendable (Int) -> Bool = { _ in false },
                         drain: Bool, ownsTopic: (@Sendable (Int?) -> Bool)? = nil) async -> TelegramPollOutcome {
        let state = TelegramOffset.resume(offsetURL, botId: botId, log: log)
        let payload: [String: Any] = [
            "offset": state.offset + 1,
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
            return await apply(updates, config: config, queue: queue, offset: state.offset,
                               offsetURL: offsetURL, botId: botId, botUsername: botUsername, log: log,
                               onPin: onPin, onPress: onPress, onReply: onReply, onPrompt: onPrompt,
                               onCommand: onCommand, isForceReply: isForceReply, drain: drain,
                               ownsTopic: ownsTopic)
        }
    }

    private static func apply(_ updates: [TelegramUpdate], config: TelegramPollSettings,
                              queue: TelegramBotQueue, offset: Int, offsetURL: URL, botId: Int64?,
                              botUsername: String, log: @escaping @Sendable (String) -> Void,
                              onPin: @Sendable (TelegramPin) async -> Void, onPress: PressHandler,
                              onReply: ReplyHandler, onPrompt: PromptHandler?, onCommand: CommandHandler?,
                              isForceReply: @Sendable (Int) -> Bool,
                              drain: Bool, ownsTopic: (@Sendable (Int?) -> Bool)?) async -> TelegramPollOutcome {
        guard !updates.isEmpty else { return .ok(accepted: 0, dropped: 0) }

        var maxId = offset
        for update in updates { maxId = max(maxId, update.updateId) }
        if maxId > offset {
            do { try TelegramOffset.write(TelegramOffsetState(botId: botId, offset: maxId), to: offsetURL) }
            catch {
                log("tg offset write failed")
                return .failed
            }
        }

        var accepted = 0
        var dropped = 0
        var pins = config.pins
        for update in updates {
            let parsed = TelegramInboundParser.parse(update, chatId: config.chatId, allowlist: config.allowlist,
                                                     pins: pins, usernames: config.usernames,
                                                     botUsername: botUsername, isForceReply: isForceReply,
                                                     ownsTopic: ownsTopic)
            if let pin = parsed.pin {
                pins[pin.username] = pin.userId
                await onPin(pin)
                log("tg pin user=@\(pin.username) id=\(pin.userId)")
            }
            switch parsed.inbound {
            case .drop(let reason):
                dropped += 1
                log("tg drop reason=\(reason.rawValue)")
            case .pinned(let thread):
                accepted += 1
                await deliver(notice("Pinned, send it again", chatId: config.chatId, thread: thread,
                                     updateId: update.updateId, silent: false),
                              queue: queue, drain: drain)
            case .forceReply(let thread, let replyTo, let text):
                accepted += 1
                let reply = await onReply(replyTo, text)
                if !reply.isEmpty {
                    await deliver(notice(reply, chatId: config.chatId, thread: thread, updateId: update.updateId, silent: true),
                                  queue: queue, drain: drain)
                }
            case .prompt(let thread?, let messageId, let text) where onPrompt != nil:
                accepted += 1
                await onPrompt?(thread, messageId, text)
            case .command(let thread?, let messageId, let name, let args, let sentAt) where onCommand != nil:
                accepted += 1
                await onCommand?(thread, messageId, name, args, sentAt)
            case .prompt(let thread, _, _), .command(let thread, _, _, _, _):
                accepted += 1
                await deliver(notice("Not yet", chatId: config.chatId, thread: thread,
                                     updateId: update.updateId, silent: true),
                              queue: queue, drain: drain)
            case .press(let token, let index, let callbackId):
                accepted += 1
                let pressed = Date()
                let reply = await onPress(token, index)
                await deliver(answer(callbackId, text: reply, pressed: pressed, log: log), queue: queue, drain: drain)
            }
        }
        if drain { while await queue.step() == .more {} }
        return .ok(accepted: accepted, dropped: dropped)
    }

    private static func deliver(_ op: TelegramOp, queue: TelegramBotQueue, drain: Bool) async {
        if drain { await queue.stageForTest(op) } else { queue.enqueue(op) }
    }

    private static func notice(_ text: String, chatId: Int64, thread: Int?, updateId: Int, silent: Bool) -> TelegramOp {
        var fields: [String: Any] = ["chat_id": chatId, "text": text, "disable_notification": silent]
        if let thread { fields["message_thread_id"] = thread }
        return TelegramOp(key: "notice:\(updateId)", priority: .notice, calls: [.json("sendMessage", fields)])
    }

    /// The client spins the pressed button until this answer lands, so its log line carries the wait since the press.
    private static func answer(_ callbackId: String, text: String, pressed: Date,
                               log: @escaping @Sendable (String) -> Void) -> TelegramOp {
        var fields: [String: Any] = ["callback_query_id": callbackId]
        if !text.isEmpty { fields["text"] = text }
        return TelegramOp(key: "answer:\(callbackId)", priority: .ask, calls: [.json("answerCallbackQuery", fields)],
                          paced: false) { result in
            log("tg ask answer \(result.logName) after=\(String(format: "%.1f", Date().timeIntervalSince(pressed)))s")
        }
    }
}

@MainActor
enum TelegramPollOnceCommand {
    static func run(defaults: UserDefaults) async -> Int32 {
        let settings = TelegramSettings(defaults: defaults,
                                        secrets: KeychainService(name: TelegramSettings.service))
        settings.storePins(in: AppDelegate.supportDir)
        let piped = isatty(STDIN_FILENO) == 0
            ? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        guard let token = piped.isEmpty ? settings.token(TelegramSettings.localAccount) : piped,
              !token.isEmpty else {
            print("No bot token saved for This Machine.")
            return 2
        }
        guard let chatId = settings.chatID else {
            print("No group chat id saved.")
            return 2
        }
        guard !settings.allowlist.isEmpty else {
            print("No allowed users saved.")
            return 2
        }
        guard let base = TelegramAPI.baseURL(setting: nil) else {
            print("The Bot API base URL is invalid.")
            return 2
        }
        let client = TelegramClient(base: base, token: token, timeout: TelegramPoller.httpTimeout)
        let queue = TelegramBotQueue(client: client)
        let config = TelegramPollSettings(token: token, chatId: chatId, allowlist: settings.allowlist,
                                          pins: settings.pins, usernames: !settings.usernamesOff, base: base)
        let me = await TelegramPoller.me(client)
        if let botId = me.id {
            await TelegramAvatar.ensure(client: client, botId: botId, supportDir: AppDelegate.supportDir,
                                        log: { AppLog.write($0) })
        }
        let outcome = await TelegramPoller.pollOnce(
            client: client, config: config, queue: queue,
            offsetURL: AppDelegate.supportDir.appendingPathComponent("telegram-offset"),
            botUsername: me.username, botId: me.id, log: { AppLog.write($0) },
            onPin: { pin in await MainActor.run { settings.pin(pin) } }, drain: true)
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
