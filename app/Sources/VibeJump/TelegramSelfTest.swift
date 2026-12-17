import Foundation

private enum TelegramFixture {
    static let token = "424242:VJ-FAKE-TG-TOKEN"
    static let start = Date(timeIntervalSince1970: 1_800_000_000)
    static let base = URL(string: "http://127.0.0.1:8765")!
    static let okMessage = Data(#"{"ok":true,"result":{"message_id":5}}"#.utf8)
}

private final class TelegramResults: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: [TelegramResult]] = [:]

    func record(_ key: String, _ result: TelegramResult) {
        lock.withLock { values[key, default: []].append(result) }
    }

    func take(_ key: String) -> [TelegramResult] {
        lock.withLock { values.removeValue(forKey: key) ?? [] }
    }

    func count(_ key: String) -> Int { lock.withLock { values[key]?.count ?? 0 } }
}

private final class TelegramClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) { current = start }

    func now() -> Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(max(0, seconds)) } }
}

private final class TelegramWire: @unchecked Sendable {
    private let lock = NSLock()
    private var methods: [String] = []
    private var requests: [URLRequest] = []
    var reply: @Sendable (String, Int) throws -> (Int, Data) = { _, _ in (200, Data(#"{"ok":true,"result":{}}"#.utf8)) }

    func send(_ request: URLRequest) throws -> (Int, Data) {
        let method = request.url?.lastPathComponent ?? "?"
        let index = lock.withLock { () -> Int in
            methods.append(method)
            requests.append(request)
            return methods.count - 1
        }
        return try reply(method, index)
    }

    var seen: [String] { lock.withLock { methods } }
    var lastRequest: URLRequest? { lock.withLock { requests.last } }
    var texts: [String] { field("text") }
    var bodies: [String] { field("body") }

    private func field(_ name: String) -> [String] {
        lock.withLock { requests }.compactMap { request in
            request.httpBody.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }?[name] as? String
        }
    }
}

/// A queue's sleeper that returns only when the test rings it or the queue cancels it, so the test decides
/// when time passes and sees every wait the queue asked for.
private final class TelegramAlarm: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [Int: CheckedContinuation<Void, Never>] = [:]
    private var cancelled: Set<Int> = []
    private var asked: [TimeInterval] = []

    var waits: [TimeInterval] { lock.withLock { asked } }
    var armed: Int { lock.withLock { waiting.count } }

    func sleep(_ seconds: TimeInterval) async {
        let id = lock.withLock { () -> Int in
            asked.append(seconds)
            return asked.count
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let early = lock.withLock { () -> Bool in
                    if cancelled.contains(id) { return true }
                    waiting[id] = continuation
                    return false
                }
                if early { continuation.resume() }
            }
        } onCancel: {
            let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                cancelled.insert(id)
                return waiting.removeValue(forKey: id)
            }
            continuation?.resume()
        }
    }

    func ring() {
        let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { waiting = [:] }
            return Array(waiting.values)
        }
        for continuation in all { continuation.resume() }
    }
}

/// Holds the first call to one method until the test opens it, as a slow send or a long poll would.
private final class TelegramGate: @unchecked Sendable {
    private let lock = NSLock()
    private let method: String
    private var used = false
    private var opened = false
    private var waiter: CheckedContinuation<Void, Never>?

    init(_ method: String) { self.method = method }

    var holding: Bool { lock.withLock { waiter != nil } }

    func pass(_ request: URLRequest) async {
        let hold = lock.withLock { () -> Bool in
            guard request.url?.lastPathComponent == method, !used else { return false }
            used = true
            return true
        }
        guard hold else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let go = lock.withLock { () -> Bool in
                if opened { return true }
                waiter = continuation
                return false
            }
            if go { continuation.resume() }
        }
    }

    func open() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            opened = true
            defer { waiter = nil }
            return waiter
        }
        continuation?.resume()
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
}

final class EphemeralSecrets: SecretStore {
    private var values: [String: String]
    var listable = true

    init(_ values: [String: String] = [:]) { self.values = values }

    func read(_ account: String) -> String? { values[account] }

    func accounts() -> [String]? { listable ? Array(values.keys) : nil }

    @discardableResult
    func save(_ value: String, account: String) -> Bool {
        values[account] = value
        return true
    }

    @discardableResult
    func delete(_ account: String) -> Bool { values.removeValue(forKey: account) != nil }
}

extension SelfTest {
    static func checkTelegram(samplesDir: URL) async {
        checkTelegramParsing()
        checkTelegramBaseURL()
        checkTelegramInbound()
        checkTelegramSettings()
        checkTelegramReadiness()
        await checkRemoteMachines()
        await checkTelegramConnection()
        await checkTelegramClient()
        checkTelegramPriority()
        checkTelegramStatusMerge()
        checkTelegramStatusFloor()
        checkTelegramAskReserve()
        checkTelegramCostsTwoSlots()
        checkTelegramRateLimit()
        checkTelegramSettles()
        checkTelegramTierOrder()
        await checkTelegramDriver()
        await checkTelegramWakes()
        await checkTelegramYields()
        await checkTelegramBesidePoll()
        await checkTopicTransportOrder()
        await checkPressOrder()
        checkTelegramTopics()
        checkTelegramConversation(samplesDir: samplesDir)
        await checkTelegramAsks()
        await checkTelegramPrompts(samplesDir: samplesDir)
        await checkTelegramCommands(samplesDir: samplesDir)
        await checkBridgeNotify()
        await checkRuntimeReadiness()
        await checkTopicListedNames()
        await checkTelegramPins()
        checkTelegramHTML()
    }

    private static func op(_ key: String, _ priority: TelegramPriority, _ methods: [String],
                           topic: Int? = nil, text: String? = nil, paced: Bool = true,
                           results: TelegramResults? = nil) -> TelegramOp {
        return TelegramOp(key: key, priority: priority, calls: methods.map { TelegramCall.json($0, ["body": text ?? key]) },
                          statusTopic: topic, paced: paced) { result in results?.record(key, result) }
    }

    private static func recordCalls(_ entry: TelegramOutbox.Pending, in box: inout TelegramOutbox, at now: Date) {
        for _ in entry.from..<entry.op.calls.count { box.recordCall(now: now, statusTopic: entry.op.statusTopic, paced: entry.op.paced) }
        box.succeeded(entry.op)
    }

    private static func deliver(_ entry: TelegramOutbox.Pending, in box: inout TelegramOutbox, at now: inout Date) {
        recordCalls(entry, in: &box, at: now)
        now = now.addingTimeInterval(1.1)
    }

    private static func isIdle(_ step: TelegramOutbox.Step) -> Bool {
        if case .idle = step { return true }
        return false
    }

    private static func checkTelegramParsing() {
        func body(_ text: String) -> Data { Data(text.utf8) }
        check("429 carries retry_after", TelegramClient.parse(status: 429, body: body(
            #"{"ok":false,"error_code":429,"description":"Too Many Requests: retry after 17","parameters":{"retry_after":17}}"#)) == .retryAfter(seconds: 17))
        check("a 429 without retry_after waits 30 s", TelegramClient.parse(status: 429, body: body(
            #"{"ok":false,"error_code":429,"description":"Too Many Requests"}"#)) == .retryAfter(seconds: 30))
        check("message thread not found is threadGone", TelegramClient.parse(status: 400, body: body(
            #"{"ok":false,"error_code":400,"description":"Bad Request: message thread not found"}"#)) == .threadGone)
        check("message is not modified is its own case", TelegramClient.parse(status: 400, body: body(
            #"{"ok":false,"error_code":400,"description":"Bad Request: message is not modified: specified new message content and reply markup are exactly the same as a current content and reply markup of the message"}"#)) == .notModified)
        check("TOPIC_ID_INVALID is threadGone", TelegramClient.parse(status: 400, body: body(
            #"{"ok":false,"error_code":400,"description":"Bad Request: TOPIC_ID_INVALID"}"#)) == .threadGone)
        check("TOPIC_NOT_MODIFIED is notModified", TelegramClient.parse(status: 400, body: body(
            #"{"ok":false,"error_code":400,"description":"Bad Request: TOPIC_NOT_MODIFIED"}"#)) == .notModified)
        check("a sent message reports its ids", TelegramClient.parse(status: 200, body: body(
            #"{"ok":true,"result":{"message_id":41,"message_thread_id":12,"is_topic_message":true,"text":"x"}}"#)) == .ok(TelegramReply(messageId: 41, threadId: 12)))
        check("a send that lands in General is threadGone", TelegramClient.parse(status: 200, body: body(
            #"{"ok":true,"result":{"message_id":302,"chat":{"id":-100},"text":"x"}}"#), sentTo: 92) == .threadGone)
        check("a send that lands in another topic is threadGone", TelegramClient.parse(status: 200, body: body(
            #"{"ok":true,"result":{"message_id":302,"message_thread_id":91,"is_topic_message":true,"text":"x"}}"#), sentTo: 92) == .threadGone)
        check("a send with no is_topic_message is threadGone", TelegramClient.parse(status: 200, body: body(
            #"{"ok":true,"result":{"message_id":302,"message_thread_id":92,"text":"x"}}"#), sentTo: 92) == .threadGone)
        check("a send that lands in its topic is ok", TelegramClient.parse(status: 200, body: body(
            #"{"ok":true,"result":{"message_id":302,"message_thread_id":92,"is_topic_message":true,"text":"x"}}"#), sentTo: 92) == .ok(TelegramReply(messageId: 302, threadId: 92)))
        check("a created topic reports its thread", TelegramClient.parse(status: 200, body: body(
            #"{"ok":true,"result":{"message_thread_id":77,"name":"t"}}"#)) == .ok(TelegramReply(messageId: nil, threadId: 77)))
        check("a boolean result is a success", TelegramClient.parse(status: 200, body: body(
            #"{"ok":true,"result":true}"#)) == .ok(TelegramReply()))
        check("a refusal keeps Telegram's description", TelegramClient.parse(status: 400, body: body(
            #"{"ok":false,"error_code":400,"description":"Bad Request: BUTTON_DATA_INVALID"}"#)) == .failed(code: 400, description: "Bad Request: BUTTON_DATA_INVALID"))
        check("an unreadable body is a refusal", TelegramClient.parse(status: 500, body: body("<html>")) == .failed(code: nil, description: "unreadable response"))
    }

    private static func checkTelegramBaseURL() {
        check("the base URL defaults to the Bot API",
              TelegramAPI.baseURL(setting: nil, environment: [:])?.absoluteString == TelegramAPI.defaultBase)
        check("a setting moves the base URL",
              TelegramAPI.baseURL(setting: "http://127.0.0.1:8765/", environment: [:])?.absoluteString == "http://127.0.0.1:8765")
        check("a test instance follows VIBE_JUMP_TG_API", TelegramAPI.baseURL(
            setting: "http://127.0.0.1:1",
            environment: ["VIBE_JUMP_SUPPORT_DIR": "/tmp/vj", "VIBE_JUMP_TG_API": "http://127.0.0.1:8765"])?.absoluteString == "http://127.0.0.1:8765")
        check("VIBE_JUMP_TG_API is ignored outside a test instance", TelegramAPI.baseURL(
            setting: nil, environment: ["VIBE_JUMP_TG_API": "http://127.0.0.1:8765"])?.absoluteString == TelegramAPI.defaultBase)
        check("a base URL without http is refused", TelegramAPI.baseURL(setting: "ftp://example.com", environment: [:]) == nil)
    }

    private static func updates(_ json: String) -> [TelegramUpdate] {
        let body = Data(#"{"ok":true,"result":\#(json)}"#.utf8)
        guard case .updates(let updates) = TelegramInboundWire.decodePoll(status: 200, body: body) else { return [] }
        return updates
    }

    private static func inbound(_ update: String, forceReply: Int? = nil,
                               ownsTopic: ((Int?) -> Bool)? = nil) -> TelegramInbound? {
        guard let first = updates("[\(update)]").first else { return nil }
        return TelegramInboundParser.parse(first, chatId: -1005617049053, allowlist: TelegramAllowlist([.id(263847120)]),
                                           pins: [:], botUsername: "jarvis_circle_bot",
                                           isForceReply: { $0 == forceReply }, ownsTopic: ownsTopic).inbound
    }

    private static func checkTelegramInbound() {
        let promptUpdate = #"{"update_id":1001,"message":{"message_id":11,"is_topic_message":true,"message_thread_id":60,"chat":{"id":-1005617049053,"type":"supergroup"},"from":{"id":263847120},"text":"line one\nline two","reply_to_message":{"message_id":60}}}"#
        check("a recorded topic message parses as a prompt",
              inbound(promptUpdate) == .prompt(threadId: 60, messageId: 11, text: "line one\nline two"))

        let commandUpdate = #"{"update_id":1002,"message":{"message_id":12,"chat":{"id":-1005617049053},"from":{"id":263847120},"text":"/list"}}"#
        check("a recorded General /list parses as a command",
              inbound(commandUpdate) == .command(threadId: nil, messageId: 12, name: "list", args: "", sentAt: nil))
        let keyUpdate = #"{"update_id":1003,"message":{"message_id":13,"chat":{"id":-1005617049053},"from":{"id":263847120},"text":"/key Enter"}}"#
        check("a command keeps its arguments",
              inbound(keyUpdate) == .command(threadId: nil, messageId: 13, name: "key", args: "Enter", sentAt: nil))

        let forceUpdate = #"{"update_id":1004,"message":{"message_id":14,"is_topic_message":true,"message_thread_id":60,"chat":{"id":-1005617049053},"from":{"id":263847120},"text":"force answer","reply_to_message":{"message_id":62}}}"#
        check("a ForceReply answer matches the stored message id",
              inbound(forceUpdate, forceReply: 62) == .forceReply(threadId: 60, replyTo: 62, text: "force answer"))
        check("a reply_to_message alone is not a ForceReply answer",
              inbound(forceUpdate) == .prompt(threadId: 60, messageId: 14, text: "force answer"))

        let pressUpdate = #"{"update_id":1005,"callback_query":{"id":"cbq-1","from":{"id":263847120},"data":"ask:tok123:1","message":{"message_id":16,"chat":{"id":-1005617049053}}}}"#
        check("a recorded callback press parses",
              inbound(pressUpdate) == .press(token: "tok123", index: 1, callbackId: "cbq-1"))

        let foreignChat = #"{"update_id":1006,"message":{"message_id":17,"chat":{"id":-1002003004005},"from":{"id":263847120},"text":"foreign chat"}}"#
        check("a foreign chat drops as chat", inbound(foreignChat) == .drop(.chat))
        let foreignSender = #"{"update_id":1007,"message":{"message_id":18,"chat":{"id":-1005617049053},"from":{"id":42},"text":"foreign sender"}}"#
        check("a foreign sender drops as sender", inbound(foreignSender) == .drop(.sender))
        let service = #"{"update_id":1008,"message":{"message_id":19,"is_topic_message":true,"message_thread_id":60,"chat":{"id":-1005617049053},"from":{"id":263847120},"text":""}}"#
        check("a textless service message drops as service", inbound(service) == .drop(.service))
        let edited = #"{"update_id":1009,"edited_message":{"message_id":20}}"#
        check("an update that is neither a message nor a callback drops as kind",
              inbound(edited) == .drop(.kind))
        let otherBot = #"{"update_id":1010,"message":{"message_id":21,"chat":{"id":-1005617049053},"from":{"id":263847120},"text":"/list@other_bot"}}"#
        check("a command addressed to another bot drops as other-bot", inbound(otherBot) == .drop(.otherBot))
        let addressed = #"{"update_id":1011,"message":{"message_id":22,"chat":{"id":-1005617049053},"from":{"id":263847120},"text":"/list@jarvis_circle_bot"}}"#
        check("a command addressed to this bot parses",
              inbound(addressed) == .command(threadId: nil, messageId: 22, name: "list", args: "", sentAt: nil))
        let unknown = #"{"update_id":1012,"message":{"message_id":23,"chat":{"id":-1005617049053},"from":{"id":263847120},"text":"/zzzznope"}}"#
        check("an unknown slash command parses as a prompt, not a bridge command",
              inbound(unknown) == .prompt(threadId: nil, messageId: 23, text: "/zzzznope"))
        check("a topic the bot does not own drops as topic",
              inbound(promptUpdate, ownsTopic: { $0 == nil }) == .drop(.topic))
        check("the owned topic parses while the topic map is present",
              inbound(promptUpdate, ownsTopic: { $0 == 60 }) == .prompt(threadId: 60, messageId: 11, text: "line one\nline two"))

        let conflict = #"{"ok":false,"error_code":409,"description":"Conflict: terminated by other getUpdates request; make sure that only one bot instance is running"}"#
        check("a 409 is a conflict",
              TelegramInboundWire.decodePoll(status: 409, body: Data(conflict.utf8)) == .conflict)
        check("a conflict description without a 409 is still a conflict",
              TelegramInboundWire.decodePoll(status: 400,
                                             body: Data(#"{"ok":false,"description":"Conflict: terminated by other getUpdates request"}"#.utf8)) == .conflict)
        check("an empty batch is no conflict",
              TelegramInboundWire.decodePoll(status: 200, body: Data(#"{"ok":true,"result":[]}"#.utf8)) == .updates([]))
        check("a 429 keeps retry_after",
              TelegramInboundWire.decodePoll(status: 429,
                                             body: Data(#"{"ok":false,"error_code":429,"parameters":{"retry_after":7}}"#.utf8)) == .retryAfter(7))

        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vj-selftest-tg-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let offsetURL = dir.appendingPathComponent("telegram-offset")
        check("a missing offset file reads as zero",
              TelegramOffset.read(offsetURL) == TelegramOffsetState(botId: nil, offset: 0))
        try? TelegramOffset.write(TelegramOffsetState(botId: 424242, offset: 900_006), to: offsetURL)
        check("the offset and its bot survive a restart",
              TelegramOffset.read(offsetURL) == TelegramOffsetState(botId: 424242, offset: 900_006))
        check("the next poll asks for one more than the committed id",
              TelegramOffset.read(offsetURL).offset + 1 == 900_007)
        try? Data("928235529\n".utf8).write(to: offsetURL)
        check("a plain-number file reads as an unknown bot",
              TelegramOffset.read(offsetURL) == TelegramOffsetState(botId: nil, offset: 928_235_529))
        let resumed = TelegramOffset.resume(offsetURL, botId: 424242, log: { _ in })
        check("a watermark from another bot resets to zero and is rebound",
              resumed == TelegramOffsetState(botId: 424242, offset: 0)
                && TelegramOffset.read(offsetURL) == TelegramOffsetState(botId: 424242, offset: 0))
        check("the same bot keeps its watermark",
              TelegramOffset.resume(offsetURL, botId: 424242, log: { _ in })
                == TelegramOffsetState(botId: 424242, offset: 0))
        try? Data("not a number\n".utf8).write(to: offsetURL)
        check("an unreadable offset reads as zero",
              TelegramOffset.read(offsetURL) == TelegramOffsetState(botId: nil, offset: 0))
    }

    private static func checkTelegramSettings() {
        let defaults = SelfTestDefaults.make("telegram").defaults
        let token = "424242:VJ-FAKE-TG-TOKEN"
        let secrets = EphemeralSecrets()
        let settings = TelegramSettings(defaults: defaults, secrets: secrets)
        settings.enabled = true
        settings.chatId = "-1005617049053"
        settings.allowedUserIds = "263847120, 42"

        let reloaded = TelegramSettings(defaults: defaults, secrets: secrets)
        check("Telegram settings round-trip through UserDefaults",
              reloaded.enabled && reloaded.chatId == "-1005617049053"
                && reloaded.allowlist == TelegramAllowlist([.id(263847120), .id(42)]),
              "\(reloaded.enabled) \(reloaded.chatId) \(reloaded.allowlist)")
        check("the group chat id parses as a negative id", reloaded.chatID == -1005617049053)

        check("a bot token saves to the secret store", settings.saveToken(" \(token)\n", account: TelegramSettings.localAccount))
        check("a saved token reads back trimmed", settings.token(TelegramSettings.localAccount) == token)
        check("another settings object reads the same token", reloaded.token(TelegramSettings.localAccount) == token)
        check("the token never reaches UserDefaults", !defaultsDescribes(defaults, token))
        check("removing a token deletes it",
              settings.removeToken(TelegramSettings.localAccount) && !settings.hasToken(TelegramSettings.localAccount))
        check("an empty token is not saved", !settings.saveToken("  ", account: TelegramSettings.localAccount))

        let host = "juniper@10.98.99.100"
        check("a Remote Machine token is keyed by host",
              settings.saveToken("Remote-\(token)", account: TelegramSettings.remoteAccount(host))
                && reloaded.token(TelegramSettings.remoteAccount(host)) == "Remote-\(token)"
                && reloaded.token(TelegramSettings.localAccount) == nil)
        check("RouterKeychain keeps its service name",
              RouterKeychain.service == KeychainService.scoped("VibeJump OmniRoute API key"))

        let service = "VibeJump Telegram bot token (selftest \(UUID().uuidString))"
        let keychain = KeychainService(name: service)
        defer { _ = try? keychain.deleteAll() }
        let onKeychain = TelegramSettings(defaults: defaults, secrets: keychain)
        check("a bot token round-trips through the real Keychain",
              onKeychain.saveToken(token, account: TelegramSettings.localAccount)
                && onKeychain.token(TelegramSettings.localAccount) == token)
        check("the Keychain lists the saved account", keychain.accounts() == [TelegramSettings.localAccount], "\(keychain.accounts() ?? [])")
        check("a Keychain-backed token stays out of UserDefaults", !defaultsDescribes(defaults, token))
        check("removing a Keychain token leaves nothing behind",
              onKeychain.removeToken(TelegramSettings.localAccount) && !onKeychain.hasToken(TelegramSettings.localAccount))

        let bridgeLines = BridgeConfig.lines(token: token, chatId: -1005617049053,
                                             allowlist: TelegramAllowlist(parsing: "263847120, 42, @TuHoang0"))
        check("bridge-config emits the lines vibe-jump --bridge-setup reads",
              bridgeLines == "TG_TOKEN=\(token)\nTG_CHAT_ID=-1005617049053\nTG_ALLOW=263847120,42,@tuhoang0\n", bridgeLines)
        check("bridge-config leaves the token out of UserDefaults", !defaultsDescribes(defaults, token))
    }

    private static func checkTelegramReadiness() {
        let defaults = SelfTestDefaults.make("telegram-readiness").defaults
        let token = TelegramFixture.token
        let settings = TelegramSettings(defaults: defaults, secrets: EphemeralSecrets())
        check("the switch off is off whatever is missing", settings.readiness(token: nil) == .off)
        settings.enabled = true
        check("a missing token is named first", settings.readiness(token: nil) == .idle(.noToken))
        check("a missing chat id is named next", settings.readiness(token: token) == .idle(.noChat))
        settings.chatId = "-1005617049053"
        check("an empty allowlist keeps the bridge idle", settings.readiness(token: token) == .idle(.noAllowedUsers))
        settings.allowedUserIds = "own, ;"
        check("an allowlist with no valid entry is still empty", settings.readiness(token: token) == .idle(.noAllowedUsers))
        for typed in ["263847120", " 263847120 ", "263847120,", "263847120, 42", "263847120 42", "263847120,42"] {
            settings.allowedUserIds = typed
            check("the allowed ids '\(typed)' make the bridge ready",
                  settings.allowlist.entries.first == .id(263847120) && settings.readiness(token: token) == .ready,
                  "\(settings.allowlist)")
        }
        settings.enabled = false
        check("Test connection's gap ignores the switch",
              settings.gap(token: token) == nil && settings.gap(token: nil) == .noToken)
        check("each gap names the missing piece",
              [TelegramGap.noToken, .noChat, .noAllowedUsers].map(\.warning)
                == ["Save a bot token", "Add the group chat id", "Add at least one allowed user id"])
    }

    private static func checkRemoteMachines() async {
        let defaults = SelfTestDefaults.make("telegram-remote").defaults
        let secrets = EphemeralSecrets([
            TelegramSettings.localAccount: "local-token",
            TelegramSettings.remoteAccount("zebra@10.0.0.2"): "t",
            TelegramSettings.remoteAccount("alpha@10.0.0.1"): "t",
        ])
        let migrated = TelegramSettings(defaults: defaults, secrets: secrets)
        check("a first launch lists every host that already has a Remote Machine bot token, sorted",
              migrated.remoteHosts == ["alpha@10.0.0.1", "zebra@10.0.0.2"], "\(migrated.remoteHosts)")
        secrets.save("t", account: TelegramSettings.remoteAccount("new@10.0.0.3"))
        let relaunched = TelegramSettings(defaults: defaults, secrets: secrets)
        check("a later launch keeps the stored list and adopts no new token",
              relaunched.remoteHosts == ["alpha@10.0.0.1", "zebra@10.0.0.2"], "\(relaunched.remoteHosts)")

        let lockedDefaults = SelfTestDefaults.make("telegram-remote-locked").defaults
        let locked = EphemeralSecrets([TelegramSettings.remoteAccount("alpha@10.0.0.1"): "t"])
        locked.listable = false
        check("a first launch that cannot list the Keychain shows no hosts and saves no list",
              TelegramSettings(defaults: lockedDefaults, secrets: locked).remoteHosts.isEmpty
                && lockedDefaults.object(forKey: TelegramSettings.remoteHostsKey) == nil)
        locked.listable = true
        check("the next launch that can list the Keychain adopts the token hosts",
              TelegramSettings(defaults: lockedDefaults, secrets: locked).remoteHosts == ["alpha@10.0.0.1"])

        check("the + menu offers connected remote machines not yet added, in panel order, never this machine",
              TelegramSettings.addable(known: [SessionKey.local, "b@h", "a@h", "c@h"], added: ["c@h", "z@h"]) == ["b@h", "a@h"])
        check("the + menu is empty once every connected remote machine is added",
              TelegramSettings.addable(known: [SessionKey.local, "a@h"], added: ["a@h"]).isEmpty)

        let token = "424242:VJ-FAKE-REMOTE-TOKEN"
        let host = "user@192.0.2.10"
        let remoteDefaults = SelfTestDefaults.make("telegram-remote-rows").defaults
        let remoteSecrets = EphemeralSecrets()
        let remote = TelegramSettings(defaults: remoteDefaults, secrets: remoteSecrets)
        check("no saved Remote Machine token starts an empty remote list", remote.remoteHosts.isEmpty)
        remote.addRemoteHost("zebra@h")
        remote.addRemoteHost(host)
        remote.addRemoteHost(host)
        check("adding sorts, ignores a repeat, and survives a relaunch",
              TelegramSettings(defaults: remoteDefaults, secrets: remoteSecrets).remoteHosts == [host, "zebra@h"],
              "\(remote.remoteHosts)")

        let log = NSTemporaryDirectory() + "vj-selftest-remote-\(getpid()).log"
        try? FileManager.default.removeItem(atPath: log)
        setenv("FAKE_ENGINE_LOG", log, 1)
        defer { unsetenv("FAKE_ENGINE_LOG"); unsetenv("FAKE_MODE"); try? FileManager.default.removeItem(atPath: log) }
        func engineCalls() -> [String] {
            ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n")
                .map { $0.split(separator: " ", maxSplits: 1).dropFirst().joined() }
        }
        func clearCalls() { try? FileManager.default.removeItem(atPath: log) }
        let engine = Engine.resolve()
        remote.chatId = "-1005617049053"
        remote.allowedUserIds = "263847120"

        let untokened = await remote.deployBridge(to: host, engine: engine)
        check("deploy without a saved token runs no engine", untokened == BridgeResult(ok: false, word: "no-token") && engineCalls().isEmpty,
              "\(untokened) \(engineCalls())")
        remote.saveToken(token, account: TelegramSettings.remoteAccount(host))
        let deployed = await remote.deployBridge(to: host, engine: engine)
        check("deploy hands the token, chat id and allowlist to --bridge-setup on stdin",
              deployed == BridgeResult(ok: true, word: "systemd")
                && engineCalls() == ["--bridge-setup \(host)", "stdin TG_TOKEN TG_CHAT_ID TG_ALLOW"],
              "\(deployed) \(engineCalls())")
        check("the deploy token never reaches the engine's argv or UserDefaults",
              !((try? String(contentsOfFile: log, encoding: .utf8)) ?? token).contains(token) && !defaultsDescribes(remoteDefaults, token))
        setenv("FAKE_MODE", "setupfail", 1)
        let skipped = await remote.deployBridge(to: host, engine: engine)
        check("a bridge the machine skipped is a failed deploy that names why",
              skipped == BridgeResult(ok: false, word: "skipped-no-python3"), "\(skipped)")
        unsetenv("FAKE_MODE")

        clearCalls()
        let removed = await remote.removeRemoteHost(host, engine: engine)
        check("remove deletes the token, runs --bridge-uninstall once, and drops the row",
              removed.ok && !remote.hasToken(TelegramSettings.remoteAccount(host)) && engineCalls() == ["--bridge-uninstall \(host)"]
                && TelegramSettings(defaults: remoteDefaults, secrets: remoteSecrets).remoteHosts == ["zebra@h"],
              "\(removed) \(engineCalls()) \(remote.remoteHosts)")

        remote.addRemoteHost(host)
        remote.saveToken(token, account: TelegramSettings.remoteAccount(host))
        clearCalls()
        setenv("FAKE_MODE", "uninstallfail", 1)
        let refused = await remote.removeRemoteHost(host, engine: engine)
        check("a failed remove keeps the row and reports the engine's word",
              refused == BridgeResult(ok: false, word: "unreachable") && remote.remoteHosts == [host, "zebra@h"]
                && engineCalls() == ["--bridge-uninstall \(host)"],
              "\(refused) \(engineCalls()) \(remote.remoteHosts)")
        setenv("FAKE_MODE", "fail", 1)
        let silent = await remote.removeRemoteHost(host, engine: engine)
        check("an engine with no result line keeps the row and reports its exit status",
              silent == BridgeResult(ok: false, word: "exit-3") && remote.remoteHosts.contains(host), "\(silent)")

        setenv("FAKE_MODE", "uninstallfail", 1)
        remote.saveToken(token, account: TelegramSettings.remoteAccount(host))
        clearCalls()
        _ = await remote.removeRemoteHost(host, engine: engine)
        remote.saveToken(token, account: TelegramSettings.remoteAccount(host))
        remote.forgetRemoteHost(host)
        check("forgetting after a failed remove deletes the token and the row and runs --bridge-uninstall no second time",
              !remote.hasToken(TelegramSettings.remoteAccount(host)) && remote.remoteHosts == ["zebra@h"]
                && TelegramSettings(defaults: remoteDefaults, secrets: remoteSecrets).remoteHosts == ["zebra@h"]
                && engineCalls() == ["--bridge-uninstall \(host)"],
              "\(remote.remoteHosts) \(engineCalls())")
        remote.forgetRemoteHost(host)
        check("forgetting a host twice changes nothing", remote.remoteHosts == ["zebra@h"])
    }

    private static func checkTelegramConnection() async {
        let bot = object(#"{"id":9247257825,"is_bot":true,"first_name":"VibeJump Local Machine","username":"jarvis_circle_bot"}"#)
        let chat = object(#"{"id":-1005617049053,"type":"supergroup","is_forum":true,"title":"VibeJump"}"#)
        let admin = object(#"{"status":"administrator","can_manage_topics":true,"can_pin_messages":true,"can_delete_messages":true}"#)

        check("an admin bot in a forum connects",
              TelegramCheck.verdict(bot: bot, chat: chat, member: admin) == .connected(username: "jarvis_circle_bot", title: "VibeJump"))
        check("the connected line names the bot and the group",
              TelegramCheck.verdict(bot: bot, chat: chat, member: admin).message == "Connected as @jarvis_circle_bot in VibeJump")
        check("a chat that is not a forum is reported",
              TelegramCheck.verdict(bot: bot, chat: object(#"{"id":-1005617049053,"type":"supergroup","is_forum":false,"title":"VibeJump"}"#),
                                    member: admin) == .notAForum)
        check("a chat with no forum flag is reported",
              TelegramCheck.verdict(bot: bot, chat: object(#"{"id":-1005617049053,"type":"group","title":"VibeJump"}"#),
                                    member: admin) == .notAForum)
        check("a member bot is not an admin",
              TelegramCheck.verdict(bot: bot, chat: chat, member: object(#"{"status":"member"}"#)) == .notAdmin)
        check("an admin without Manage Topics is reported",
              TelegramCheck.verdict(bot: bot, chat: chat,
                                    member: object(#"{"status":"administrator","can_manage_topics":false,"can_pin_messages":true}"#)) == .missingManageTopics)
        check("an admin without Pin Messages is reported",
              TelegramCheck.verdict(bot: bot, chat: chat,
                                    member: object(#"{"status":"administrator","can_manage_topics":true,"can_pin_messages":false}"#)) == .missingPinMessages)
        check("Missing Manage Topics comes before Missing Pin Messages",
              TelegramCheck.verdict(bot: bot, chat: chat,
                                    member: object(#"{"status":"administrator","can_manage_topics":false,"can_pin_messages":false}"#)) == .missingManageTopics)
        check("the creator counts as an admin",
              TelegramCheck.verdict(bot: bot, chat: chat,
                                    member: object(#"{"status":"creator","can_manage_topics":true,"can_pin_messages":true}"#)).isConnected)

        let wire = TelegramWire()
        wire.reply = { method, _ in
            switch method {
            case "getMe": return (200, Data(#"{"ok":true,"result":{"id":9247257825,"username":"jarvis_circle_bot"}}"#.utf8))
            case "getChat": return (200, Data(#"{"ok":true,"result":{"id":-1005617049053,"type":"supergroup","is_forum":true,"title":"VibeJump"}}"#.utf8))
            default: return (200, Data(#"{"ok":true,"result":{"status":"administrator","can_manage_topics":true,"can_pin_messages":true}}"#.utf8))
            }
        }
        check("Test connection calls getMe, getChat, then getChatMember",
              await runConnection(wire) == .connected(username: "jarvis_circle_bot", title: "VibeJump") && wire.seen == ["getMe", "getChat", "getChatMember"],
              "\(wire.seen)")
        let memberBody = wire.lastRequest?.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        check("getChatMember asks about this bot in the configured group",
              memberBody["chat_id"] as? Int == -1005617049053 && memberBody["user_id"] as? Int == 9247257825,
              "\(memberBody)")

        let denied = TelegramWire()
        denied.reply = { _, _ in (401, Data(#"{"ok":false,"error_code":401,"description":"Unauthorized"}"#.utf8)) }
        check("a 401 is a bad token", await runConnection(denied) == .badToken)
        check("a bad token stops after getMe", denied.seen == ["getMe"], "\(denied.seen)")

        let missing = TelegramWire()
        missing.reply = { method, _ in
            if method == "getMe" { return (200, Data(#"{"ok":true,"result":{"id":9247257825,"username":"jarvis_circle_bot"}}"#.utf8)) }
            return (400, Data(#"{"ok":false,"error_code":400,"description":"Bad Request: chat not found"}"#.utf8))
        }
        check("an unknown group chat id is reported", await runConnection(missing) == .failed("Chat not found"))

        let down = TelegramWire()
        down.reply = { _, _ in throw URLError(.timedOut) }
        check("a transport failure is unreachable", await runConnection(down) == .unreachable)
    }

    private static func runConnection(_ wire: TelegramWire) async -> TelegramConnection {
        await TelegramCheck.run(token: TelegramFixture.token, chatId: -1005617049053, base: TelegramFixture.base,
                                transport: { request in try wire.send(request) })
    }

    private static func object(_ json: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
    }

    private static func defaultsDescribes(_ defaults: UserDefaults, _ needle: String) -> Bool {
        defaults.dictionaryRepresentation().values.contains { String(describing: $0).contains(needle) }
    }

    private static func checkTelegramClient() async {
        let wire = TelegramWire()
        let client = TelegramClient(base: TelegramFixture.base, token: TelegramFixture.token,
                                    transport: { request in try wire.send(request) })
        let sent = await client.call("sendMessage", body: Data(#"{"chat_id":-1001,"text":"hi"}"#.utf8))
        check("a call returns the parsed success", sent == .ok(TelegramReply()))
        check("a call posts to /bot<token>/<method> as JSON",
              wire.lastRequest?.url?.path.hasSuffix("/bot\(TelegramFixture.token)/sendMessage") == true
                && wire.lastRequest?.httpMethod == "POST"
                && wire.lastRequest?.value(forHTTPHeaderField: "Content-Type") == "application/json")

        wire.reply = { _, _ in (400, Data("{\"ok\":false,\"description\":\"Bad Request: \(TelegramFixture.token)\"}".utf8)) }
        let echoed = await client.call("sendMessage")
        check("a description that echoes the token is refused", echoed == .failed(code: 400, description: "refused"))
        check("the token never appears in a result", !String(describing: echoed).contains(TelegramFixture.token))

        let failing = TelegramClient(base: TelegramFixture.base, token: TelegramFixture.token,
                                     transport: { _ in throw URLError(.timedOut) })
        check("a transport failure is unreachable", await failing.call("getMe") == .unreachable)
    }

    private static func checkTelegramPriority() {
        var box = TelegramOutbox()
        var now = TelegramFixture.start
        let tiers: [(String, TelegramPriority)] = [("status", .status), ("progress", .progress), ("notice", .notice),
                                                   ("reply", .reply), ("close", .lifecycle), ("ask", .ask)]
        for (key, priority) in tiers {
            box.put(op(key, priority, ["sendMessage"]), now: now)
        }
        var order: [String] = []
        while order.count < 6, case .send(let entry) = box.next(now: now) {
            order.append(entry.op.key)
            deliver(entry, in: &box, at: &now)
        }
        check("asks, lifecycle, replies, notices, progress, then status",
              order == ["ask", "close", "reply", "notice", "progress", "status"], "\(order)")
    }

    private static func checkTelegramStatusMerge() {
        var box = TelegramOutbox()
        var now = TelegramFixture.start
        box.put(op("status:1", .status, ["editMessageText"], topic: 7, text: "first"), now: now)
        box.put(op("status:1", .status, ["editMessageText"], topic: 7, text: "second"), now: now)
        guard case .send(let entry) = box.next(now: now) else { return check("a newer status replaces the queued one", false) }
        check("a newer status replaces the queued one",
              entry.op.calls == op("status:1", .status, ["editMessageText"], topic: 7, text: "second").calls)
        recordCalls(entry, in: &box, at: now)
        now = now.addingTimeInterval(21)
        box.put(op("status:1", .status, ["editMessageText"], topic: 7, text: "second"), now: now)
        check("an unchanged status edit is not queued", isIdle(box.next(now: now)))
        box.put(op("status:1", .status, ["editMessageText"], topic: 7, text: "third"), now: now)
        if case .send(let next) = box.next(now: now) {
            check("a changed status is queued", next.op.calls == op("status:1", .status, ["editMessageText"], topic: 7, text: "third").calls)
        } else {
            check("a changed status is queued", false)
        }
    }

    private static func checkTelegramStatusFloor() {
        var box = TelegramOutbox()
        var now = TelegramFixture.start
        box.put(op("status:1", .status, ["editMessageText"], topic: 7, text: "first"), now: now)
        guard case .send(let first) = box.next(now: now) else { return check("a status edit keeps a 20 s floor", false) }
        recordCalls(first, in: &box, at: now)
        now = now.addingTimeInterval(2)
        box.put(op("status:1", .status, ["editMessageText"], topic: 7, text: "second"), now: now)
        if case .wait(let until) = box.next(now: now) {
            check("a status edit keeps a 20 s floor per topic", until == TelegramFixture.start.addingTimeInterval(20))
        } else {
            check("a status edit keeps a 20 s floor per topic", false)
        }
        box.put(op("status:2", .status, ["editMessageText"], topic: 8, text: "first"), now: now)
        if case .send(let second) = box.next(now: now) {
            check("one topic's floor does not hold another topic", second.op.key == "status:2")
        } else {
            check("one topic's floor does not hold another topic", false)
        }
    }

    private static func checkTelegramAskReserve() {
        var box = TelegramOutbox()
        var now = TelegramFixture.start
        for i in 0..<19 { box.put(op("notice-\(i)", .notice, ["sendMessage"]), now: now) }
        var sent = 0
        while sent < 19, case .send(let entry) = box.next(now: now) {
            deliver(entry, in: &box, at: &now)
            sent += 1
        }
        check("nineteen non-ask calls fill the window", sent == 19)
        box.put(op("notice-x", .notice, ["sendMessage"]), now: now)
        if case .wait = box.next(now: now) {
            check("a non-ask op waits at nineteen", true)
        } else {
            check("a non-ask op waits at nineteen", false)
        }
        box.put(op("ask-1", .ask, ["sendMessage"]), now: now)
        if case .send(let entry) = box.next(now: now) {
            check("the reserved slot lets an ask through", entry.op.key == "ask-1")
        } else {
            check("the reserved slot lets an ask through", false)
        }
    }

    private static func checkTelegramCostsTwoSlots() {
        var box = TelegramOutbox()
        var now = TelegramFixture.start
        for i in 0..<9 { box.put(op("pair-\(i)", .reply, ["sendMessage", "pinChatMessage"]), now: now) }
        var sent = 0
        while sent < 9, case .send(let entry) = box.next(now: now) {
            deliver(entry, in: &box, at: &now)
            sent += 1
        }
        check("nine pairs spend eighteen slots", sent == 9)
        box.put(op("pair-9", .reply, ["sendMessage", "pinChatMessage"]), now: now)
        if case .wait = box.next(now: now) {
            check("a two-call op needs two slots", true)
        } else {
            check("a two-call op needs two slots", false)
        }
        box.put(op("ask-1", .ask, ["sendMessage"]), now: now)
        if case .send(let entry) = box.next(now: now) {
            check("an ask still fits beside the pairs", entry.op.key == "ask-1")
        } else {
            check("an ask still fits beside the pairs", false)
        }
    }

    private static func checkTelegramRateLimit() {
        var box = TelegramOutbox()
        let now = TelegramFixture.start
        box.put(op("reply-1", .reply, ["sendMessage"]), now: now)
        box.put(op("reply-2", .reply, ["sendMessage"]), now: now)
        guard case .send(let first) = box.next(now: now) else { return check("a 429 pauses the whole queue", false) }
        box.pause(until: now.addingTimeInterval(18))
        box.requeue(first, from: 0, at: now, attempts: 0)
        if case .wait(let until) = box.next(now: now.addingTimeInterval(1)) {
            check("a 429 pauses the whole queue", until == now.addingTimeInterval(18))
        } else {
            check("a 429 pauses the whole queue", false)
        }
        if case .send(let retried) = box.next(now: now.addingTimeInterval(18)) {
            check("the queue resumes at retry_after", retried.op.key == "reply-1")
        } else {
            check("the queue resumes at retry_after", false)
        }

        var gap = TelegramOutbox()
        gap.put(op("a", .reply, ["sendMessage"]), now: now)
        gap.put(op("b", .reply, ["sendMessage"]), now: now)
        guard case .send(let entry) = gap.next(now: now) else { return check("sends keep a 1 s gap", false) }
        recordCalls(entry, in: &gap, at: now)
        if case .wait(let until) = gap.next(now: now.addingTimeInterval(0.5)) {
            check("sends keep a 1 s gap", until == now.addingTimeInterval(1))
        } else {
            check("sends keep a 1 s gap", false)
        }

        // Two toggles half a second apart: each press queues its keyboard edit, then its callback answer.
        var toggles = TelegramOutbox()
        toggles.put(op("askedit:9", .ask, ["editMessageReplyMarkup"], text: "first"), now: now)
        toggles.put(op("answer:1", .ask, ["answerCallbackQuery"], paced: false), now: now)
        var sentKeys: [String] = []
        var at = now
        while case .send(let entry) = toggles.next(now: at) {
            sentKeys.append(entry.op.key)
            recordCalls(entry, in: &toggles, at: at)
            at = at.addingTimeInterval(0.2)
        }
        check("a press's answer follows its edit inside the 1 s gap", sentKeys == ["askedit:9", "answer:1"], "\(sentKeys)")
        let second = now.addingTimeInterval(0.5)
        toggles.put(op("askedit:9", .ask, ["editMessageReplyMarkup"], text: "second"), now: second)
        toggles.put(op("answer:2", .ask, ["answerCallbackQuery"], paced: false), now: second)
        if case .send(let entry) = toggles.next(now: second) {
            check("the next press's answer passes its edit while the gap holds the edit", entry.op.key == "answer:2", entry.op.key)
            recordCalls(entry, in: &toggles, at: second)
        } else {
            check("the next press's answer passes its edit while the gap holds the edit", false)
        }
        if case .wait(let until) = toggles.next(now: second) {
            check("an answer does not restart the gap", until == now.addingTimeInterval(1))
        } else {
            check("an answer does not restart the gap", false)
        }

        var full = TelegramOutbox()
        for i in 0..<TelegramOutbox.budget {
            full.recordCall(now: now.addingTimeInterval(Double(i) - 30), statusTopic: nil, paced: true)
        }
        full.put(op("askedit:9", .ask, ["editMessageText"], text: "Answered"), now: now)
        full.put(op("answer:3", .ask, ["answerCallbackQuery"], paced: false), now: now)
        if case .send(let entry) = full.next(now: now) {
            check("a callback answer passes an edit the full window holds", entry.op.key == "answer:3", entry.op.key)
            recordCalls(entry, in: &full, at: now)
        } else {
            check("a callback answer passes an edit the full window holds", false)
        }
        if case .wait(let until) = full.next(now: now) {
            check("the edit still waits for the window", until == now.addingTimeInterval(31))
        } else {
            check("the edit still waits for the window", false)
        }

        var answers = TelegramOutbox()
        for i in 0..<(2 * TelegramOutbox.budget) {
            answers.recordCall(now: now.addingTimeInterval(Double(i) * 0.1 - 5), statusTopic: nil, paced: false)
        }
        answers.put(op("notice-1", .notice, ["sendMessage"]), now: now)
        if case .send(let entry) = answers.next(now: now) {
            check("callback answers spend no budget", entry.op.key == "notice-1", entry.op.key)
        } else {
            check("callback answers spend no budget", false)
        }
    }

    private static func checkTelegramSettles() {
        var box = TelegramOutbox()
        let results = TelegramResults()
        var now = TelegramFixture.start
        let same = op("status:1", .status, ["editMessageText"], topic: 7, text: "same", results: results)
        box.put(same, now: now)
        guard case .send(let entry) = box.next(now: now) else { return check("notModified is a success", false) }
        recordCalls(entry, in: &box, at: now)
        entry.op.onResult(.notModified)
        check("notModified reaches the caller as success", results.take("status:1") == [.notModified])
        now = now.addingTimeInterval(21)
        check("a notModified op is not retried", isIdle(box.next(now: now)))
        box.put(same, now: now)
        check("an unchanged edit is not queued again", isIdle(box.next(now: now)))

        let goneResults = TelegramResults()
        box.put(op("reply-1", .reply, ["sendMessage"], results: goneResults), now: now)
        guard case .send(let gone) = box.next(now: now) else { return check("threadGone reaches the caller", false) }
        gone.op.onResult(.threadGone)
        check("threadGone reaches the caller", goneResults.take("reply-1") == [.threadGone])
        check("a threadGone op is not retried", isIdle(box.next(now: now)))

        var repeatBox = TelegramOutbox()
        let reopen = TelegramOp(key: "topic:reopen", priority: .lifecycle,
                                calls: [.json("reopenForumTopic", ["chat_id": 1])], dedupe: false)
        repeatBox.put(reopen, now: now)
        guard case .send(let first) = repeatBox.next(now: now) else { return check("a lifecycle op repeats after it succeeded", false) }
        recordCalls(first, in: &repeatBox, at: now)
        let later = now.addingTimeInterval(1.1)
        repeatBox.put(reopen, now: later)
        if case .send = repeatBox.next(now: later) {
            check("a lifecycle op repeats after it succeeded", true)
        } else {
            check("a lifecycle op repeats after it succeeded", false)
        }
    }

    private static func checkTelegramTierOrder() {
        var box = TelegramOutbox()
        var now = TelegramFixture.start
        for i in 0..<15 { box.recordCall(now: now.addingTimeInterval(Double(i) - 15), statusTopic: nil, paced: true) }
        box.put(op("reply-long", .reply, Array(repeating: "sendMessage", count: 5)), now: now)
        box.put(op("reply-short", .reply, ["sendMessage"]), now: now)
        box.put(op("stray-delete", .lifecycle, ["deleteMessage"]), now: now)
        if case .send(let first) = box.next(now: now) {
            check("a lifecycle op still goes ahead of a held reply", first.op.key == "stray-delete", first.op.key)
            deliver(first, in: &box, at: &now)
        } else {
            check("a lifecycle op still goes ahead of a held reply", false)
        }
        if case .send(let jumped) = box.next(now: now) {
            check("a reply waiting for budget is not overtaken by a later reply", false, jumped.op.key)
        } else {
            check("a reply waiting for budget is not overtaken by a later reply", true)
        }

        var retry = TelegramOutbox()
        retry.put(op("reply-1", .reply, ["sendMessage", "sendMessage"]), now: now)
        retry.put(op("reply-2", .reply, ["sendMessage"]), now: now)
        guard case .send(let failed) = retry.next(now: now) else { return check("a reply in backoff is not overtaken", false) }
        retry.requeue(failed, from: 1, at: now.addingTimeInterval(2), attempts: 1)
        if case .send(let jumped) = retry.next(now: now.addingTimeInterval(1)) {
            check("a reply in backoff is not overtaken by a later reply", false, jumped.op.key)
        } else {
            check("a reply in backoff is not overtaken by a later reply", true)
        }
        if case .send(let resumed) = retry.next(now: now.addingTimeInterval(2)) {
            check("the reply in backoff resumes first", resumed.op.key == "reply-1" && resumed.from == 1, resumed.op.key)
        } else {
            check("the reply in backoff resumes first", false)
        }
    }

    private static func makeQueue(_ wire: TelegramWire, _ clock: TelegramClock) -> TelegramBotQueue {
        TelegramBotQueue(client: TelegramClient(base: TelegramFixture.base, token: TelegramFixture.token,
                                             transport: { request in try wire.send(request) }),
                      clock: { clock.now() }, sleep: { seconds in clock.advance(seconds) })
    }

    private static func near(_ value: TimeInterval?, _ want: TimeInterval) -> Bool {
        value.map { abs($0 - want) < 0.001 } ?? false
    }

    /// The live driver, not `step()`: an ask enqueued while the queue waits out a status floor or the gap.
    private static func checkTelegramWakes() async {
        let clock = TelegramClock(TelegramFixture.start)
        let wire = TelegramWire()
        wire.reply = { _, _ in (200, TelegramFixture.okMessage) }
        let alarm = TelegramAlarm()
        let queue = TelegramBotQueue(client: TelegramClient(base: TelegramFixture.base, token: TelegramFixture.token,
                                                            transport: { request in try wire.send(request) }),
                                     clock: { clock.now() }, sleep: { await alarm.sleep($0) })
        let results = TelegramResults()
        await queue.send(op("status:7", .status, ["editMessageText"], topic: 7, text: "working", results: results))
        await queue.settleForTest()
        clock.advance(5)
        await queue.send(op("status:7", .status, ["editMessageText"], topic: 7, text: "waiting", results: results))
        await queue.settleForTest()
        _ = await waitFor { alarm.armed == 1 }
        check("wakes: a status edit inside its floor arms a wake for the floor's end",
              wire.bodies == ["working"] && alarm.armed == 1 && near(alarm.waits.last, 15), "\(wire.bodies) \(alarm.waits)")

        clock.advance(1)
        await queue.send(op("ask:1", .ask, ["sendMessage"], results: results))
        await queue.settleForTest()
        check("wakes: an ask enqueued during that wait is sent at once, not when the floor ends",
              wire.bodies == ["working", "ask:1"] && results.count("ask:1") == 1, "\(wire.bodies)")
        check("wakes: the status edit still waits, behind the gap after the ask",
              results.count("status:7") == 1 && alarm.armed == 1 && near(alarm.waits.last, 1), "\(alarm.waits)")

        clock.advance(0.25)
        await queue.send(op("ask:2", .ask, ["sendMessage"], results: results))
        await queue.settleForTest()
        check("wakes: a second ask still keeps the one-second gap",
              wire.bodies.count == 2 && near(alarm.waits.last, 0.75), "\(wire.bodies) \(alarm.waits)")
        clock.advance(0.75)
        alarm.ring()
        _ = await waitFor { wire.bodies.count == 3 }
        check("wakes: the gap's wake sends the second ask", wire.bodies.last == "ask:2", "\(wire.bodies)")

        _ = await waitFor { alarm.armed == 1 }
        clock.advance(1)
        alarm.ring()
        _ = await waitFor { alarm.armed == 1 && alarm.waits.count == 5 }
        check("wakes: after the gap, the status edit's wake is armed for what is left of its floor",
              near(alarm.waits.last, 12) && wire.bodies.count == 3, "\(alarm.waits)")
        clock.advance(12)
        alarm.ring()
        _ = await waitFor { wire.bodies.count == 4 }
        check("wakes: the status edit goes when its floor ends",
              wire.bodies.last == "waiting" && results.count("status:7") == 2, "\(wire.bodies)")
    }

    /// A reply's parts go back to back, but an ask that arrives while one part is on the wire goes next.
    private static func checkTelegramYields() async {
        let clock = TelegramClock(TelegramFixture.start)
        let wire = TelegramWire()
        wire.reply = { _, _ in (200, TelegramFixture.okMessage) }
        let gate = TelegramGate("sendMessage")
        let alarm = TelegramAlarm()
        let queue = TelegramBotQueue(client: TelegramClient(base: TelegramFixture.base, token: TelegramFixture.token,
                                                            transport: { request in
                                                                await gate.pass(request)
                                                                return try wire.send(request)
                                                            }),
                                     clock: { clock.now() }, sleep: { await alarm.sleep($0) })
        let results = TelegramResults()
        await queue.send(op("reply-1", .reply, ["sendMessage", "sendMessage", "sendMessage"], results: results))
        _ = await waitFor { gate.holding }
        await queue.send(op("ask:1", .ask, ["sendMessage"], results: results))
        gate.open()
        await queue.settleForTest()
        check("yields: the reply stops after the part on the wire and the ask waits only for the gap",
              wire.bodies == ["reply-1"] && near(alarm.waits.last, 1), "\(wire.bodies) \(alarm.waits)")
        clock.advance(1)
        alarm.ring()
        _ = await waitFor { wire.bodies.count == 2 }
        _ = await waitFor { alarm.armed == 1 }
        clock.advance(1)
        alarm.ring()
        _ = await waitFor { wire.bodies.count == 4 }
        check("yields: the ask goes between the reply's parts, which keep their order",
              wire.bodies == ["reply-1", "ask:1", "reply-1", "reply-1"], "\(wire.bodies)")
        check("yields: the reply reports once, after its last part",
              results.take("reply-1").count == 1 && results.take("ask:1").count == 1)
    }

    /// getUpdates holds its connection for up to 50 s. Sends never queue behind it.
    private static func checkTelegramBesidePoll() async {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vj-selftest-beside-poll-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = TelegramClock(TelegramFixture.start)
        let wire = TelegramWire()
        wire.reply = { method, _ in
            (200, method == "getUpdates" ? Data(#"{"ok":true,"result":[]}"#.utf8) : TelegramFixture.okMessage)
        }
        let gate = TelegramGate("getUpdates")
        let client = TelegramClient(base: TelegramFixture.base, token: TelegramFixture.token,
                                    transport: { request in
                                        await gate.pass(request)
                                        return try wire.send(request)
                                    })
        let alarm = TelegramAlarm()
        let queue = TelegramBotQueue(client: client, clock: { clock.now() }, sleep: { await alarm.sleep($0) })
        let config = TelegramPollSettings(token: TelegramFixture.token, chatId: -100,
                                          allowlist: TelegramAllowlist(parsing: "263847120"), pins: [:],
                                          base: TelegramFixture.base)
        let poll = Task {
            await TelegramPoller.pollOnce(client: client, config: config, queue: queue,
                                          offsetURL: dir.appendingPathComponent("telegram-offset"),
                                          botUsername: "vj_test_bot", log: { _ in }, onPin: { _ in }, drain: false)
        }
        _ = await waitFor { gate.holding }
        await queue.send(op("ask:1", .ask, ["sendMessage"]))
        await queue.settleForTest()
        check("beside poll: an ask is sent while getUpdates is still open", wire.seen == ["sendMessage"] && gate.holding,
              "\(wire.seen)")
        gate.open()
        _ = await poll.value
    }

    private static func checkTelegramDriver() async {
        let clock = TelegramClock(TelegramFixture.start)
        let wire = TelegramWire()
        wire.reply = { _, _ in (200, Data(#"{"ok":true,"result":{"message_id":5}}"#.utf8)) }
        let queue = makeQueue(wire, clock)
        let results = TelegramResults()
        await queue.stageForTest(op("notice-1", .notice, ["answerCallbackQuery"], results: results))
        await queue.stageForTest(op("reply-1", .reply, ["sendMessage"], results: results))
        var steps = 0
        while steps < 20, await queue.step() == .more { steps += 1 }
        check("the driver sends replies before notices", wire.seen == ["sendMessage", "answerCallbackQuery"], "\(wire.seen)")
        check("every op reports its result",
              results.take("reply-1") == [.ok(TelegramReply(messageId: 5))] && results.take("notice-1") == [.ok(TelegramReply(messageId: 5))])

        let goneWire = TelegramWire()
        goneWire.reply = { _, _ in (400, Data(#"{"ok":false,"error_code":400,"description":"Bad Request: message thread not found"}"#.utf8)) }
        let goneQueue = makeQueue(goneWire, clock)
        let goneResults = TelegramResults()
        await goneQueue.stageForTest(op("reply-1", .reply, ["sendMessage"], results: goneResults))
        var goneSteps = 0
        while goneSteps < 5, await goneQueue.step() == .more { goneSteps += 1 }
        check("the driver surfaces threadGone", goneResults.take("reply-1") == [.threadGone])
        check("the driver does not retry threadGone", goneWire.seen == ["sendMessage"])

        let general = #"{"ok":true,"result":{"message_id":302,"chat":{"id":-100},"text":"x"}}"#
        let strayWire = TelegramWire()
        strayWire.reply = { method, _ in
            method == "deleteMessage" ? (200, Data(#"{"ok":true,"result":true}"#.utf8)) : (200, Data(general.utf8))
        }
        let strayLog = TopicLogRecorder()
        let strayQueue = TelegramBotQueue(client: TelegramClient(base: TelegramFixture.base, token: TelegramFixture.token,
                                                                 transport: { request in try strayWire.send(request) }),
                                          clock: { clock.now() }, sleep: { seconds in clock.advance(seconds) },
                                          log: { strayLog.append($0) })
        let strayResults = TelegramResults()
        await strayQueue.stageForTest(TelegramOp(
            key: "message:1", priority: .reply,
            calls: [.json("sendMessage", ["chat_id": -100, "message_thread_id": 92, "text": "STRAY-TEXT"])],
            sid8: "f80bd79a", dedupe: false) { strayResults.record("message:1", $0) })
        var straySteps = 0
        while straySteps < 10, await strayQueue.step() == .more { straySteps += 1 }
        check("a misrouted send still reports threadGone", strayResults.take("message:1") == [.threadGone])
        check("a misrouted send is followed by one delete", strayWire.seen == ["sendMessage", "deleteMessage"], "\(strayWire.seen)")
        let deleteFields = strayWire.lastRequest?.httpBody.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
        check("the delete names the chat and the stray message",
              (deleteFields["chat_id"] as? NSNumber)?.intValue == -100 && (deleteFields["message_id"] as? NSNumber)?.intValue == 302,
              "\(deleteFields)")
        check("the delete is logged with the message id and no text",
              strayLog.all.contains("tg stray deleted f80bd79a message=302") && !strayLog.all.joined().contains("STRAY-TEXT"),
              "\(strayLog.all)")

        let refusedWire = TelegramWire()
        refusedWire.reply = { method, _ in
            method == "deleteMessage"
                ? (400, Data(#"{"ok":false,"error_code":400,"description":"Bad Request: message can't be deleted"}"#.utf8))
                : (200, Data(general.utf8))
        }
        let refusedLog = TopicLogRecorder()
        let refusedQueue = TelegramBotQueue(client: TelegramClient(base: TelegramFixture.base, token: TelegramFixture.token,
                                                                   transport: { request in try refusedWire.send(request) }),
                                            clock: { clock.now() }, sleep: { seconds in clock.advance(seconds) },
                                            log: { refusedLog.append($0) })
        await refusedQueue.stageForTest(TelegramOp(
            key: "message:2", priority: .reply,
            calls: [.json("sendMessage", ["chat_id": -100, "message_thread_id": 92, "text": "x"])],
            sid8: "f80bd79a", dedupe: false))
        var refusedSteps = 0
        while refusedSteps < 10, await refusedQueue.step() == .more { refusedSteps += 1 }
        check("a refused delete is not retried", refusedWire.seen == ["sendMessage", "deleteMessage"], "\(refusedWire.seen)")
        check("a refused delete is logged with its reason",
              refusedLog.all.contains("tg stray delete failed f80bd79a reason=Bad Request: message can't be deleted"),
              "\(refusedLog.all)")

        let sameWire = TelegramWire()
        sameWire.reply = { _, _ in (400, Data(#"{"ok":false,"error_code":400,"description":"Bad Request: message is not modified"}"#.utf8)) }
        let sameQueue = makeQueue(sameWire, clock)
        let sameResults = TelegramResults()
        await sameQueue.stageForTest(op("status:1", .status, ["editMessageText"], topic: 7, text: "same", results: sameResults))
        var sameSteps = 0
        while sameSteps < 5, await sameQueue.step() == .more { sameSteps += 1 }
        check("the driver treats notModified as success", sameResults.take("status:1") == [.notModified])
        check("the driver does not retry notModified", sameWire.seen == ["editMessageText"])

        let limitClock = TelegramClock(TelegramFixture.start)
        let limitWire = TelegramWire()
        limitWire.reply = { _, index in
            if index == 0 { return (429, Data(#"{"ok":false,"error_code":429,"parameters":{"retry_after":5}}"#.utf8)) }
            return (200, Data(#"{"ok":true,"result":{"message_id":6}}"#.utf8))
        }
        let limitQueue = makeQueue(limitWire, limitClock)
        let limitResults = TelegramResults()
        await limitQueue.stageForTest(op("reply-1", .reply, ["sendMessage"], results: limitResults))
        await limitQueue.stageForTest(op("reply-2", .reply, ["sendMessage"], results: limitResults))
        var limitSteps = 0
        while limitSteps < 20, await limitQueue.step() == .more { limitSteps += 1 }
        check("a 429 pauses the driver for retry_after",
              limitWire.seen.count == 3 && limitClock.now().timeIntervalSince(TelegramFixture.start) == 6)
        check("both ops report success after the pause",
              limitResults.take("reply-1") == [.ok(TelegramReply(messageId: 6))]
                && limitResults.take("reply-2") == [.ok(TelegramReply(messageId: 6))])

        let answerLimitClock = TelegramClock(TelegramFixture.start)
        let answerLimitWire = TelegramWire()
        answerLimitWire.reply = { _, index in
            if index == 0 { return (429, Data(#"{"ok":false,"error_code":429,"parameters":{"retry_after":3}}"#.utf8)) }
            return (200, Data(#"{"ok":true,"result":true}"#.utf8))
        }
        let answerLimitQueue = makeQueue(answerLimitWire, answerLimitClock)
        await answerLimitQueue.stageForTest(op("answer:1", .ask, ["answerCallbackQuery"], paced: false))
        await answerLimitQueue.stageForTest(op("reply-1", .reply, ["sendMessage"]))
        var answerLimitSteps = 0
        while answerLimitSteps < 20, await answerLimitQueue.step() == .more { answerLimitSteps += 1 }
        check("a 429 on a callback answer holds the queue for retry_after and no longer",
              answerLimitWire.seen == ["answerCallbackQuery", "answerCallbackQuery", "sendMessage"]
                && answerLimitClock.now().timeIntervalSince(TelegramFixture.start) == 3,
              "\(answerLimitWire.seen) \(answerLimitClock.now().timeIntervalSince(TelegramFixture.start))")

        let fullClock = TelegramClock(TelegramFixture.start)
        let fullWire = TelegramWire()
        fullWire.reply = { _, _ in (200, TelegramFixture.okMessage) }
        let fullQueue = makeQueue(fullWire, fullClock)
        for i in 0..<TelegramOutbox.budget { await fullQueue.stageForTest(op("ask:\(i)", .ask, ["sendMessage"])) }
        var fullSteps = 0
        while fullSteps < 60, await fullQueue.step() == .more { fullSteps += 1 }
        let filled = fullClock.now()
        await fullQueue.stageForTest(op("askedit:1", .ask, ["editMessageText"], text: "Answered"))
        await fullQueue.stageForTest(op("answer:2", .ask, ["answerCallbackQuery"], paced: false))
        _ = await fullQueue.step()
        check("a callback answer is not delayed by a full budget",
              fullWire.seen.last == "answerCallbackQuery" && fullClock.now() == filled,
              "\(fullWire.seen.suffix(2)) \(fullClock.now().timeIntervalSince(filled))")
        while fullSteps < 120, await fullQueue.step() == .more { fullSteps += 1 }
        check("the edit behind it still waits for the 61 s window",
              fullWire.seen.last == "editMessageText"
                && fullClock.now() == TelegramFixture.start.addingTimeInterval(TelegramOutbox.window),
              "\(fullClock.now().timeIntervalSince(TelegramFixture.start))")

        let downClock = TelegramClock(TelegramFixture.start)
        let downWire = TelegramWire()
        downWire.reply = { _, index in
            if index < 2 { throw URLError(.timedOut) }
            return (200, Data(#"{"ok":true,"result":{}}"#.utf8))
        }
        let downQueue = makeQueue(downWire, downClock)
        let downResults = TelegramResults()
        await downQueue.stageForTest(op("reply-1", .reply, ["sendMessage"], results: downResults))
        var downSteps = 0
        while downSteps < 30, await downQueue.step() == .more { downSteps += 1 }
        check("an unreachable call retries with backoff", downWire.seen.count == 3)
        check("the retries wait 1 s then 2 s", downClock.now().timeIntervalSince(TelegramFixture.start) == 3)
        check("the retried op reports its success", downResults.take("reply-1") == [.ok(TelegramReply())])
    }

    /// Held messages are released together when their topic is created or recreated. The first bot
    /// lookup is the slowest, as the getMe of a fresh connection is, so separate tasks would land reversed.
    private static func checkTopicTransportOrder() async {
        let clock = TelegramClock(TelegramFixture.start)
        let wire = TelegramWire()
        wire.reply = { _, index in (200, Data(#"{"ok":true,"result":{"message_id":\#(index + 1)}}"#.utf8)) }
        let queue = makeQueue(wire, clock)
        let client = TelegramClient(base: TelegramFixture.base, token: TelegramFixture.token,
                                    transport: { request in try wire.send(request) })
        let settings = TelegramPollSettings(token: TelegramFixture.token, chatId: -100, allowlist: TelegramAllowlist([]),
                                            pins: [:], base: TelegramFixture.base)
        let count = 6
        let lookups = CallCounter()
        let transport = QueueTopicTransport(bot: {
            let call = lookups.next()
            try? await Task.sleep(nanoseconds: UInt64(max(0, count - call)) * 15_000_000)
            return TelegramBot(client: client, queue: queue, username: "vj_bot", botId: 1, settings: settings)
        })
        let key = SessionKey(host: SessionKey.local, sessionId: "0rd3r000-0000-0000-0000-000000000000")
        let results = TelegramResults()
        let texts = (1...count).map { "held-\($0)" }
        for (index, text) in texts.enumerated() {
            let post = MessagePost(parts: [text], silent: true, html: false, priority: .reply, sequence: index + 1)
            transport.send(.postMessage(key, threadId: 92, post: post)) { results.record("order", $0) }
        }
        var waited = 0
        while waited < 300, results.count("order") < count {
            try? await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        check("messages released together reach Telegram in send order", wire.texts == texts, "\(wire.texts)")
    }

    /// A press: the bridge sends the ask's close through the transport, and the poller enqueues the
    /// callback answer once the transport has settled. Both go before a rename, a reply, and a status
    /// edit that were already due, and the close goes first, because the owner sees it.
    private static func checkPressOrder() async {
        let clock = TelegramClock(TelegramFixture.start)
        let wire = TelegramWire()
        wire.reply = { _, _ in (200, TelegramFixture.okMessage) }
        let gate = TelegramGate("editMessageText")
        let client = TelegramClient(base: TelegramFixture.base, token: TelegramFixture.token,
                                    transport: { request in
                                        await gate.pass(request)
                                        return try wire.send(request)
                                    })
        let queue = TelegramBotQueue(client: client, clock: { clock.now() }, sleep: { seconds in clock.advance(seconds) })
        let settings = TelegramPollSettings(token: TelegramFixture.token, chatId: -100, allowlist: TelegramAllowlist([]),
                                            pins: [:], base: TelegramFixture.base)
        let transport = QueueTopicTransport(bot: {
            try? await Task.sleep(nanoseconds: 30_000_000)
            return TelegramBot(client: client, queue: queue, username: "vj_bot", botId: 1, settings: settings)
        })
        await queue.stageForTest(op("status:7", .status, ["editMessageText"], topic: 7, text: "status"))
        await queue.stageForTest(op("rename", .lifecycle, ["editForumTopic"]))
        await queue.stageForTest(op("reply", .reply, ["sendMessage"]))
        let key = SessionKey(host: SessionKey.local, sessionId: "9re55000-0000-0000-0000-000000000000")
        let results = TelegramResults()
        transport.send(.ask(.close(key, messageId: 619, part: AskPart(ask: UUID(), index: 0), text: "close"))) { results.record("close", $0) }
        await transport.settle()
        await queue.send(op("answer", .ask, ["answerCallbackQuery"], results: results))
        _ = await waitFor { gate.holding }
        gate.open()
        _ = await waitFor { wire.seen.count == 5 }
        await queue.settleForTest()
        check("press: the close, then its answer, then the rename, reply, and status edit that were due",
              wire.seen == ["editMessageText", "answerCallbackQuery", "editForumTopic", "sendMessage", "editMessageText"]
                && wire.texts.first == "close" && wire.bodies.last == "status",
              "\(wire.seen)")
        check("press: the close and the answer each report once", results.count("close") == 1 && results.count("answer") == 1)
    }
}
