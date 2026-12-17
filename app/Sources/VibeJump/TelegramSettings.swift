import Combine
import Foundation

protocol SecretStore {
    func read(_ account: String) -> String?
    func accounts() -> [String]?
    @discardableResult func save(_ value: String, account: String) -> Bool
    @discardableResult func delete(_ account: String) -> Bool
}

extension KeychainService: SecretStore {}

@MainActor
final class TelegramSettings: ObservableObject {
    static let service = KeychainService.scoped("VibeJump Telegram bot token")
    static let enabledKey = "telegram.enabled"
    static let chatIdKey = "telegram.chatId"
    static let allowedKey = "telegram.allowedUserIds"
    static let remoteHostsKey = "telegram.remoteHosts"
    /// The Keychain accounts keep their old values ("mac", "vm:<key>") so tokens saved by earlier builds still resolve.
    static let localAccount = "mac"
    static let remotePrefix = "vm:"

    static func remoteAccount(_ host: String) -> String { remotePrefix + host }

    let defaults: UserDefaults
    let secrets: SecretStore
    private var pinsFile: URL?

    @Published var enabled: Bool { didSet { defaults.set(enabled, forKey: Self.enabledKey) } }
    @Published var chatId: String { didSet { defaults.set(chatId, forKey: Self.chatIdKey) } }
    @Published var allowedUserIds: String { didSet { defaults.set(allowedUserIds, forKey: Self.allowedKey) } }
    @Published private(set) var remoteHosts: [String] { didSet { defaults.set(remoteHosts, forKey: Self.remoteHostsKey) } }
    /// Set when Telegram answers 409; the poller stays stopped until relaunch.
    @Published var pollConflict = false
    @Published private(set) var pins: [String: Int64] = [:] { didSet { if pins != oldValue { savePins() } } }
    @Published private(set) var usernamesOff = false

    init(defaults: UserDefaults, secrets: SecretStore) {
        self.defaults = defaults
        self.secrets = secrets
        enabled = defaults.bool(forKey: Self.enabledKey)
        chatId = defaults.string(forKey: Self.chatIdKey) ?? ""
        allowedUserIds = defaults.string(forKey: Self.allowedKey) ?? ""
        remoteHosts = defaults.stringArray(forKey: Self.remoteHostsKey) ?? Self.migrateRemoteHosts(from: secrets, into: defaults)
    }

    private static func migrateRemoteHosts(from secrets: SecretStore, into defaults: UserDefaults) -> [String] {
        guard let accounts = secrets.accounts() else { return [] }
        let hosts = accounts.filter { $0.hasPrefix(remotePrefix) }.map { String($0.dropFirst(remotePrefix.count)) }.sorted()
        defaults.set(hosts, forKey: remoteHostsKey)
        return hosts
    }

    static func addable(known: [String], added: [String]) -> [String] {
        known.filter { $0 != SessionKey.local && !added.contains($0) }
    }

    func addRemoteHost(_ host: String) {
        guard !remoteHosts.contains(host) else { return }
        remoteHosts = (remoteHosts + [host]).sorted()
    }

    func deployBridge(to host: String, engine: Engine) async -> BridgeResult {
        guard let token = token(Self.remoteAccount(host)) else { return BridgeResult(ok: false, word: "no-token") }
        guard let chatId = chatID else { return BridgeResult(ok: false, word: "no-chat-id") }
        guard !allowlist.isEmpty else { return BridgeResult(ok: false, word: "no-allowed-ids") }
        return await engine.bridgeSetup(host: host, payload: Data(BridgeConfig.lines(token: token, chatId: chatId, allowlist: allowlist).utf8))
    }

    func removeRemoteHost(_ host: String, engine: Engine) async -> BridgeResult {
        removeToken(Self.remoteAccount(host))
        let result = await engine.bridgeUninstall(host: host)
        if result.ok { remoteHosts.removeAll { $0 == host } }
        return result
    }

    /// For a machine that stays unreachable: nothing contacts the host, so its bridge may still be running.
    func forgetRemoteHost(_ host: String) {
        removeToken(Self.remoteAccount(host))
        remoteHosts.removeAll { $0 == host }
    }

    var chatID: Int64? {
        Int64(chatId.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var allowlist: TelegramAllowlist { TelegramAllowlist(parsing: allowedUserIds) }

    func storePins(in supportDir: URL) {
        pinsFile = supportDir.appendingPathComponent(TelegramPinFile.fileName)
        loadPins()
    }

    private func loadPins() {
        guard let pinsFile else { return }
        switch TelegramPinFile.load(pinsFile) {
        case .loaded(let saved):
            usernamesOff = false
            pins = saved
        case .absent:
            usernamesOff = false
            pins = [:]
        case .unreadable:
            usernamesOff = true
            pins = [:]
            AppLog.write("tg pins unreadable usernames=off")
        }
    }

    func forgetUsernameLinks() {
        guard let pinsFile else { return }
        try? FileManager.default.removeItem(at: TelegramPinFile.badURL(pinsFile))
        loadPins()
    }

    func pin(_ pin: TelegramPin) {
        guard !usernamesOff else { return }
        pins[pin.username] = pin.userId
    }

    func repin(_ username: String) { pins[username] = nil }

    func pinState(_ username: String) -> TelegramPinState {
        if usernamesOff { return .paused }
        return pins[username].map(TelegramPinState.pinned) ?? .waiting
    }

    private func savePins() {
        guard !usernamesOff, let pinsFile else { return }
        do { try TelegramPinFile.save(pins, to: pinsFile) } catch { AppLog.write("tg pins write failed") }
    }

    func gap(token: String?) -> TelegramGap? {
        if token == nil { return .noToken }
        if chatID == nil { return .noChat }
        if allowlist.isEmpty { return .noAllowedUsers }
        return nil
    }

    func readiness(token: String?) -> TelegramReadiness {
        guard enabled else { return .off }
        return gap(token: token).map(TelegramReadiness.idle) ?? .ready
    }

    func token(_ account: String) -> String? {
        guard let saved = secrets.read(account)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !saved.isEmpty else { return nil }
        return saved
    }

    func hasToken(_ account: String) -> Bool { token(account) != nil }

    /// The Keychain is not published, so a token change announces itself to the pane and the runtime.
    @discardableResult
    func saveToken(_ raw: String, account: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        objectWillChange.send()
        return secrets.save(trimmed, account: account)
    }

    @discardableResult
    func removeToken(_ account: String) -> Bool {
        objectWillChange.send()
        return secrets.delete(account)
    }
}

enum TelegramPinState: Equatable {
    case pinned(Int64)
    case waiting
    case paused

    var caption: String? {
        switch self {
        case .pinned: nil
        case .waiting: "waiting for a message"
        case .paused: "paused until username links are forgotten"
        }
    }
}

enum TelegramGap: String, Equatable {
    case noToken, noChat, noAllowedUsers

    var warning: String {
        switch self {
        case .noToken: "Save a bot token"
        case .noChat: "Add the group chat id"
        case .noAllowedUsers: "Add at least one allowed user id"
        }
    }
}

enum TelegramReadiness: Equatable {
    case off, ready
    case idle(TelegramGap)
}

enum TelegramConnection: Equatable {
    case connected(username: String, title: String)
    case badToken
    case unreachable
    case notAForum
    case notAdmin
    case missingManageTopics
    case missingPinMessages
    case failed(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var message: String {
        switch self {
        case .connected(let username, let title): "Connected as @\(username) in \(title)"
        case .badToken: "Bad token"
        case .unreachable: "Unreachable"
        case .notAForum: "Not a forum"
        case .notAdmin: "Bot is not an admin"
        case .missingManageTopics: "Missing Manage Topics"
        case .missingPinMessages: "Missing Pin Messages"
        case .failed(let description): description
        }
    }
}

enum TelegramCheck {
    static func verdict(bot: [String: Any], chat: [String: Any], member: [String: Any]) -> TelegramConnection {
        guard let username = bot["username"] as? String else { return .failed("Telegram did not return a bot username.") }
        guard chat["type"] as? String == "supergroup", chat["is_forum"] as? Bool == true else { return .notAForum }
        guard let status = member["status"] as? String, status == "administrator" || status == "creator" else { return .notAdmin }
        guard member["can_manage_topics"] as? Bool == true else { return .missingManageTopics }
        guard member["can_pin_messages"] as? Bool == true else { return .missingPinMessages }
        return .connected(username: username, title: chat["title"] as? String ?? "")
    }

    static func run(token: String, chatId: Int64, base: URL,
                    transport: TelegramClient.Transport? = nil) async -> TelegramConnection {
        let client = TelegramClient(base: base, token: token,
                                    transport: transport ?? { try await TelegramClient.liveTransport($0) })

        let bot: [String: Any]
        switch await client.reply("getMe") {
        case .reply(let value): bot = value
        case .failure(let result): return failure(result, method: "getMe")
        }
        guard let botId = bot["id"] as? Int else { return .failed("Telegram did not return a bot id.") }

        let chat: [String: Any]
        switch await client.reply("getChat", body: TelegramCall.json("getChat", ["chat_id": chatId]).body) {
        case .reply(let value): chat = value
        case .failure(let result): return failure(result, method: "getChat")
        }

        let member: [String: Any]
        switch await client.reply("getChatMember", body: TelegramCall.json("getChatMember", ["chat_id": chatId, "user_id": botId]).body) {
        case .reply(let value): member = value
        case .failure(let result): return failure(result, method: "getChatMember")
        }

        return verdict(bot: bot, chat: chat, member: member)
    }

    private static func failure(_ result: TelegramResult, method: String) -> TelegramConnection {
        switch result {
        case .unreachable: return .unreachable
        case .retryAfter(let seconds): return .failed("Telegram is rate limited. Try again in \(seconds) s.")
        case .failed(_, let description):
            if description.contains("Unauthorized") { return .badToken }
            if method == "getChat", description.contains("chat not found") { return .failed("Chat not found") }
            return .failed(description)
        case .ok, .threadGone, .notModified: return .failed("Unexpected Telegram response")
        }
    }
}

/// `VibeJump --telegram-check [host]` runs the Settings check headlessly. A token piped on stdin
/// stands in for the saved one, so a test instance can check against a stub without touching the Keychain.
@MainActor
enum TelegramCheckCommand {
    static func run(host: String?, defaults: UserDefaults) async -> Int32 {
        let settings = TelegramSettings(defaults: defaults, secrets: KeychainService(name: TelegramSettings.service))
        let account = host.map(TelegramSettings.remoteAccount) ?? TelegramSettings.localAccount
        let piped = isatty(STDIN_FILENO) == 0
            ? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        let candidate = piped.isEmpty ? settings.token(account) : piped
        if let gap = settings.gap(token: candidate) {
            print(gap.warning)
            return 2
        }
        guard let token = candidate, let chatId = settings.chatID else { return 2 }
        guard let base = TelegramAPI.baseURL(setting: nil) else {
            print("The Bot API base URL is invalid.")
            return 2
        }
        let result = await TelegramCheck.run(token: token, chatId: chatId, base: base)
        print(result.message)
        return result.isConnected ? 0 : 1
    }
}

/// `VibeJump --bridge-config <host>` prints the lines `vibe-jump --bridge-setup <host>` reads on stdin.
/// The token goes through a pipe, never an argv, a temp file, or the log.
@MainActor
enum BridgeConfig {
    static func lines(token: String, chatId: Int64, allowlist: TelegramAllowlist) -> String {
        "TG_TOKEN=\(token)\nTG_CHAT_ID=\(chatId)\nTG_ALLOW=\(allowlist.wire)\n"
    }

    static func run(host: String, defaults: UserDefaults) -> Int32 {
        let settings = TelegramSettings(defaults: defaults, secrets: KeychainService(name: TelegramSettings.service))
        guard let token = settings.token(TelegramSettings.remoteAccount(host)) else {
            FileHandle.standardError.write(Data("error: no bot token saved for \(host)\n".utf8))
            return 2
        }
        guard let chatId = settings.chatID else {
            FileHandle.standardError.write(Data("error: no group chat id saved\n".utf8))
            return 2
        }
        let allowlist = settings.allowlist
        guard !allowlist.isEmpty else {
            FileHandle.standardError.write(Data("error: no allowed users saved\n".utf8))
            return 2
        }
        guard isatty(STDOUT_FILENO) == 0 else {
            FileHandle.standardError.write(Data("error: pipe this into vibe-jump --bridge-setup <host>, never a terminal\n".utf8))
            return 2
        }
        FileHandle.standardOutput.write(Data(lines(token: token, chatId: chatId, allowlist: allowlist).utf8))
        return 0
    }
}
