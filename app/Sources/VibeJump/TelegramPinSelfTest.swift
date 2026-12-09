import Foundation

private final class PinWire: @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [(method: String, body: [String: Any])] = []
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    let updates: String

    init(updates: String) { self.updates = updates }

    func send(_ request: URLRequest) -> (Int, Data) {
        let method = request.url?.lastPathComponent ?? "?"
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        lock.withLock { sent.append((method, body)) }
        if method == "getUpdates" { return (200, Data(#"{"ok":true,"result":\#(updates)}"#.utf8)) }
        return (200, Data(#"{"ok":true,"result":{"message_id":1}}"#.utf8))
    }

    var replies: [String] {
        lock.withLock { sent.filter { $0.method == "sendMessage" }.compactMap { $0.body["text"] as? String } }
    }

    func clock() -> Date { lock.withLock { now } }
    func advance(_ seconds: TimeInterval) { lock.withLock { now = now.addingTimeInterval(max(0, seconds)) } }
}

private final class PinLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

extension SelfTest {
    private static let pinChat: Int64 = -1005617049053

    static func checkTelegramPins() async {
        checkAllowlistParsing()
        checkAllowlistReadiness()
        checkPinAdmission()
        checkPinParsing()
        checkRepinAndPersistence()
        checkPinFailClosed()
        await checkPinBatch()
    }

    private static func pinUpdate(_ id: Int, from user: String, text: String = "hi", thread: Int? = nil) -> TelegramUpdate? {
        let threadField = thread.map { #","message_thread_id":\#($0)"# } ?? ""
        let json = #"{"update_id":\#(id),"message":{"message_id":\#(id)\#(threadField),"chat":{"id":\#(pinChat)},"from":\#(user),"text":"\#(text)"}}"#
        guard case .updates(let updates) = TelegramInboundWire.decodePoll(
            status: 200, body: Data(#"{"ok":true,"result":[\#(json)]}"#.utf8)) else { return nil }
        return updates.first
    }

    private static func checkAllowlistParsing() {
        let mixed = TelegramAllowlist(parsing: "263847120, @TuHoang0 tuhoang0,@abcd  -5 +7 @bad-name 0 x")
        check("a mixed allowlist keeps ids and usernames in order, lowercase, without repeats",
              mixed.entries == [.id(263847120), .username("tuhoang0")], "\(mixed.entries)")
        check("an allowlist goes to a VM as ids and @usernames", mixed.wire == "263847120,@tuhoang0", mixed.wire)
        check("a username is 5 to 32 letters, digits or underscores",
              TelegramAllowlist(parsing: "@abcde @\(String(repeating: "a", count: 32)) @\(String(repeating: "b", count: 33)) @tu_hoang_0").usernames
                == ["abcde", String(repeating: "a", count: 32), "tu_hoang_0"])
        check("a username entry built in code is matched case-insensitively",
              TelegramAllowlist([.username("TuHoang0")]).admit(TelegramUser(id: 1, username: "tuHOANG0"), pins: [:])
                == .pinning(TelegramPin(username: "tuhoang0", userId: 1)))
    }

    private static func checkAllowlistReadiness() {
        let suite = "local.vibejump.selftest.telegram-pins.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TelegramSettings(defaults: defaults, secrets: EphemeralSecrets())
        settings.enabled = true
        settings.chatId = String(pinChat)
        let token = "424242:VJ-FAKE-TG-TOKEN"
        for typed in ["", " , ", "@abc, -5, +7, @bad-name, ;"] {
            settings.allowedUserIds = typed
            check("the allowlist '\(typed)' has no valid entry and keeps the bridge idle",
                  settings.readiness(token: token) == .idle(.noAllowedUsers))
        }
        settings.allowedUserIds = "@tuhoang0"
        check("a username with no pin yet makes the bridge ready, so it can pin",
              settings.readiness(token: token) == .ready && settings.pins.isEmpty)
    }

    private static func checkPinAdmission() {
        let names = TelegramAllowlist(parsing: "@tuhoang0")
        let owner = TelegramUser(id: 263847120, username: "TuHoang0")
        let pin = TelegramPin(username: "tuhoang0", userId: 263847120)
        check("a username with no pin is pinned by its first sender, who is not yet acted on",
              names.admit(owner, pins: [:]) == .pinning(pin))
        let pinned = ["tuhoang0": Int64(263847120)]
        check("the pinned sender is allowed", names.admit(owner, pins: pinned) == .allowed(alsoPin: nil))
        check("another id holding the pinned username is refused as a pin mismatch",
              names.admit(TelegramUser(id: 777, username: "tuhoang0"), pins: pinned) == .denied(.pinMismatch))
        check("the pinned owner is still allowed after changing username",
              names.admit(TelegramUser(id: 263847120, username: "someone_new"), pins: pinned) == .allowed(alsoPin: nil)
                && names.admit(TelegramUser(id: 263847120), pins: pinned) == .allowed(alsoPin: nil))
        check("a stranger is refused as sender", names.admit(TelegramUser(id: 42, username: "stranger1"), pins: pinned) == .denied(.sender))
        check("a pin stops counting once its username leaves the list",
              TelegramAllowlist(parsing: "@other_name").admit(owner, pins: pinned) == .denied(.sender))
        check("an id entry admits its sender and pins a listed username the sender holds",
              TelegramAllowlist(parsing: "263847120, @tuhoang0").admit(owner, pins: [:]) == .allowed(alsoPin: pin))
    }

    private static func checkPinParsing() {
        let names = TelegramAllowlist(parsing: "@tuhoang0")
        let owner = #"{"id":263847120,"username":"tuhoang0"}"#
        func parse(_ update: TelegramUpdate?, pins: [String: Int64]) -> TelegramParse? {
            update.map { TelegramInboundParser.parse($0, chatId: pinChat, allowlist: names, pins: pins, botUsername: "vj_test_bot") }
        }
        let pin = TelegramPin(username: "tuhoang0", userId: 263847120)
        check("a first message pins and parses as pinned, not as a prompt",
              parse(pinUpdate(1, from: owner, thread: 60), pins: [:]) == TelegramParse(inbound: .pinned(threadId: 60), pin: pin))
        check("a first command also only pins",
              parse(pinUpdate(2, from: owner, text: "/list"), pins: [:]) == TelegramParse(inbound: .pinned(threadId: nil), pin: pin))
        check("a first textless message pins and still drops as service",
              parse(pinUpdate(3, from: owner, text: ""), pins: [:]) == TelegramParse(inbound: .drop(.service), pin: pin))
        let pinned = ["tuhoang0": Int64(263847120)]
        check("after the pin the owner's message is a prompt",
              parse(pinUpdate(4, from: owner), pins: pinned) == TelegramParse(inbound: .prompt(threadId: nil, text: "hi")))
        check("after the pin an impostor holding the username drops as pin-mismatch",
              parse(pinUpdate(5, from: #"{"id":777,"username":"TUHOANG0"}"#), pins: pinned)
                == TelegramParse(inbound: .drop(.pinMismatch)))
        let press = #"{"update_id":6,"callback_query":{"id":"cbq-6","from":\#(owner),"data":"ask:tok:1","message":{"message_id":6,"chat":{"id":\#(pinChat)}}}}"#
        if case .updates(let updates) = TelegramInboundWire.decodePoll(status: 200, body: Data(#"{"ok":true,"result":[\#(press)]}"#.utf8)),
           let update = updates.first {
            check("a button press never pins", parse(update, pins: [:]) == TelegramParse(inbound: .drop(.sender)))
            check("a press from the pinned owner parses",
                  parse(update, pins: pinned) == TelegramParse(inbound: .press(token: "tok", index: 1, callbackId: "cbq-6")))
        } else {
            check("a button press never pins", false, "press did not decode")
        }
    }

    private static func checkRepinAndPersistence() {
        let suite = "local.vibejump.selftest.telegram-repin.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vj-selftest-pins-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(TelegramPinFile.fileName)
        func launch() -> TelegramSettings {
            let settings = TelegramSettings(defaults: defaults, secrets: EphemeralSecrets())
            _ = TelegramRuntime(settings: settings, store: SessionStore(engine: Engine(path: "/nonexistent")),
                                supportDir: dir, log: { _ in })
            return settings
        }
        let settings = launch()
        settings.allowedUserIds = "@tuhoang0"
        check("a fresh support folder starts with no pins and writes no file",
              settings.pins.isEmpty && !FileManager.default.fileExists(atPath: file.path))
        settings.pin(TelegramPin(username: "tuhoang0", userId: 263847120))
        let mode = (try? FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) ?? 0
        check("a pin is saved to the runtime's support folder at 0600", mode == 0o600, String(mode, radix: 8))
        let relaunched = launch()
        check("a pin survives a relaunch", relaunched.pins == ["tuhoang0": 263847120], "\(relaunched.pins)")
        relaunched.allowedUserIds = "263847120"
        relaunched.allowedUserIds = "@tuhoang0"
        check("editing the field away and back keeps the pin", relaunched.pins == ["tuhoang0": 263847120])
        relaunched.repin("tuhoang0")
        check("Re-pin clears the pin", relaunched.pins.isEmpty && launch().pins.isEmpty)
        check("after Re-pin the next sender holding the username pins it again",
              relaunched.allowlist.admit(TelegramUser(id: 555, username: "tuhoang0"), pins: relaunched.pins)
                == .pinning(TelegramPin(username: "tuhoang0", userId: 555)))
        try? Data("{not json".utf8).write(to: file)
        check("an unreadable pin file loads as unreadable and is set aside",
              TelegramPinFile.load(file) == .unreadable
                && FileManager.default.fileExists(atPath: dir.appendingPathComponent(TelegramPinFile.badFileName).path))
    }

    private static func checkPinFailClosed() {
        let suite = "local.vibejump.selftest.telegram-failclosed.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vj-selftest-pin-failclosed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(TelegramPinFile.fileName)
        let bad = dir.appendingPathComponent(TelegramPinFile.badFileName)
        func launch(into folder: URL) -> TelegramSettings {
            let settings = TelegramSettings(defaults: defaults, secrets: EphemeralSecrets())
            _ = TelegramRuntime(settings: settings, store: SessionStore(engine: Engine(path: "/nonexistent")),
                                supportDir: folder, log: { _ in })
            return settings
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? Data("{not json".utf8).write(to: file)
        let settings = launch(into: dir)
        settings.allowedUserIds = "263847120, @tuhoang0"
        check("a corrupt pin file turns usernames off", settings.usernamesOff)
        check("the corrupt pin file is set aside as .bad and the original is gone",
              FileManager.default.fileExists(atPath: bad.path) && !FileManager.default.fileExists(atPath: file.path))
        let names = settings.allowlist
        check("while usernames are off a listed id is admitted without pinning its username",
              names.admit(TelegramUser(id: 263847120, username: "tuhoang0"), pins: settings.pins,
                          usernames: !settings.usernamesOff) == .allowed(alsoPin: nil))
        check("while usernames are off a listed username sender drops as usernames-off",
              names.admit(TelegramUser(id: 42, username: "tuhoang0"), pins: settings.pins, usernames: false) == .denied(.usernamesOff))
        settings.pin(TelegramPin(username: "tuhoang0", userId: 42))
        check("while usernames are off a pin is neither kept nor saved",
              settings.pins.isEmpty && !FileManager.default.fileExists(atPath: file.path))
        check("while usernames are off an @username row says it is paused, not waiting",
              settings.pinState("tuhoang0") == .paused
                && settings.pinState("tuhoang0").caption == "paused until username links are forgotten")
        settings.forgetUsernameLinks()
        check("after Forget an @username row waits for its first message again",
              settings.pinState("tuhoang0") == .waiting && settings.pinState("tuhoang0").caption == "waiting for a message")
        check("Forget deletes the .bad copy and re-enables usernames",
              !FileManager.default.fileExists(atPath: bad.path) && !settings.usernamesOff)
        check("after Forget the next username sender pins again",
              names.admit(TelegramUser(id: 42, username: "tuhoang0"), pins: settings.pins, usernames: !settings.usernamesOff)
                == .pinning(TelegramPin(username: "tuhoang0", userId: 42)))

        let freshDir = dir.appendingPathComponent("fresh")
        let fresh = launch(into: freshDir)
        check("a missing pin file is a normal first run that pins",
              !fresh.usernamesOff && fresh.pins.isEmpty
                && TelegramAllowlist(parsing: "@tuhoang0").admit(TelegramUser(id: 7, username: "tuhoang0"),
                                                                 pins: fresh.pins, usernames: !fresh.usernamesOff)
                    == .pinning(TelegramPin(username: "tuhoang0", userId: 7)))
    }

    private static func checkPinBatch() async {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vj-selftest-pin-batch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let owner = #"{"id":263847120,"username":"tuhoang0"}"#
        let wire = PinWire(updates: """
            [{"update_id":71,"message":{"message_id":71,"chat":{"id":\(pinChat)},"from":\(owner),"text":"PIN-SENTINEL"}},
             {"update_id":72,"message":{"message_id":72,"chat":{"id":\(pinChat)},"from":{"id":777,"username":"tuhoang0"},"text":"IMPOSTOR-SENTINEL"}},
             {"update_id":73,"message":{"message_id":73,"chat":{"id":\(pinChat)},"from":\(owner),"text":"/list"}}]
            """)
        let client = TelegramClient(base: URL(string: "http://127.0.0.1:8765")!, token: "424242:VJ-FAKE-TG-TOKEN",
                                    transport: { request in wire.send(request) })
        let queue = TelegramBotQueue(client: client, clock: { wire.clock() }, sleep: { wire.advance($0) })
        let log = PinLog()
        let pins = PinLog()
        let config = TelegramPollSettings(token: "424242:VJ-FAKE-TG-TOKEN", chatId: pinChat,
                                          allowlist: TelegramAllowlist(parsing: "@tuhoang0"), pins: [:],
                                          base: URL(string: "http://127.0.0.1:8765")!)
        let outcome = await TelegramPoller.pollOnce(
            client: client, config: config, queue: queue, offsetURL: dir.appendingPathComponent("telegram-offset"),
            botUsername: "vj_test_bot", log: { log.append($0) },
            onPin: { pins.append("\($0.username)=\($0.userId)") }, drain: true)
        check("a batch pins, refuses the impostor after the pin, and accepts the owner's next message",
              outcome == .ok(accepted: 2, dropped: 1), "\(outcome)")
        check("the pin is handed over once", pins.all == ["tuhoang0=263847120"], "\(pins.all)")
        check("the pinning message is answered, then the accepted one",
              wire.replies == ["Pinned, send it again", "Not yet"], "\(wire.replies)")
        check("the log names the pin and the drop reason",
              log.all.contains("tg pin user=@tuhoang0 id=263847120") && log.all.contains("tg drop reason=pin-mismatch"), "\(log.all)")
        check("the log holds no message text", !log.all.contains { $0.contains("SENTINEL") })
    }
}
