import CryptoKit
import Foundation

/// The avatar this bot last set: which bot, and the hash of the exact MP4. Setting again is only needed
/// when either changes, so a relaunch with the same bot and file makes no API call.
struct AvatarRecord: Codable, Equatable, Sendable {
    var botId: Int64
    var hash: String
}

/// Sets the bot's animated creature avatar with setMyProfilePhoto, once per bot and file. A failure is
/// logged as metadata and retried on the next connect, never in a loop.
enum TelegramAvatar {
    static let fileName = "telegram-avatar.json"
    static let resourceName = "creature-A-indigo"
    /// The static frame is the working creature, which is what a client shows before the clip plays.
    static let mainFrame = 3.5
    /// setMyProfilePhoto takes one `photo` parameter: a JSON-serialized InputProfilePhoto that names
    /// the file part with attach://anim. The file part itself is separate.
    static var photoJSON: String {
        "{\"type\":\"animated\",\"animation\":\"attach://anim\",\"main_frame_timestamp\":\(mainFrame)}"
    }

    static func fields() -> [String: String] { ["photo": photoJSON] }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// True when the recorded avatar is not this bot and this exact file.
    static func needsSet(_ record: AvatarRecord?, botId: Int64, hash: String) -> Bool {
        guard let record else { return true }
        return record.botId != botId || record.hash != hash
    }

    static func ensure(client: TelegramClient, botId: Int64, supportDir: URL,
                       bundle: Bundle = .main, log: @escaping @Sendable (String) -> Void = { AppLog.write($0) }) async {
        guard let url = bundle.url(forResource: resourceName, withExtension: "mp4"),
              let data = try? Data(contentsOf: url) else {
            log("tg avatar absent")
            return
        }
        let digest = hash(data)
        let recordURL = supportDir.appendingPathComponent(fileName)
        guard needsSet(load(recordURL), botId: botId, hash: digest) else { return }
        let result = await client.callMultipart(
            "setMyProfilePhoto",
            fields: Self.fields(),
            fileField: "anim", fileName: "creature.mp4", fileData: data,
            contentType: "video/mp4", timeout: 30)
        switch result {
        case .ok, .notModified:
            save(AvatarRecord(botId: botId, hash: digest), to: recordURL)
            log("tg avatar set bytes=\(data.count)")
        case .failed(let code, _):
            log(code.map { "tg avatar failed code=\($0)" } ?? "tg avatar failed")
        default:
            log("tg avatar failed")
        }
    }

    static func load(_ url: URL) -> AvatarRecord? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(AvatarRecord.self, from: data)
    }

    static func save(_ record: AvatarRecord, to url: URL) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? HookInstaller.writeAtomically(data, to: url, mode: 0o600)
    }
}
