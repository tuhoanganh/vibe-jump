import Foundation

enum TelegramAllowEntry: Hashable, Sendable {
    case id(Int64)
    case username(String)

    init?(_ token: Substring) {
        if !token.hasPrefix("@"), token.allSatisfy({ $0.isASCII && $0.isNumber }) {
            guard let id = Int64(token), id > 0 else { return nil }
            self = .id(id)
            return
        }
        let name = token.hasPrefix("@") ? token.dropFirst() : token
        guard (5...32).contains(name.count),
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) else { return nil }
        self = .username(String(name))
    }

    var wire: String {
        switch self {
        case .id(let id): String(id)
        case .username(let name): "@" + name
        }
    }
}

struct TelegramPin: Equatable, Sendable {
    let username: String
    let userId: Int64
}

enum TelegramAdmission: Equatable, Sendable {
    case allowed(alsoPin: TelegramPin?)
    case pinning(TelegramPin)
    case denied(TelegramDropReason)

    var pin: TelegramPin? {
        switch self {
        case .allowed(let pin): pin
        case .pinning(let pin): pin
        case .denied: nil
        }
    }
}

/// The Bot API cannot look up an id from a username, and a username can change hands.
struct TelegramAllowlist: Equatable, Sendable {
    let entries: [TelegramAllowEntry]

    init(_ entries: [TelegramAllowEntry]) {
        var seen = Set<TelegramAllowEntry>()
        // Telegram usernames are case-insensitive.
        self.entries = entries.map { entry in
            if case .username(let name) = entry { return .username(name.lowercased()) }
            return entry
        }.filter { seen.insert($0).inserted }
    }

    init(parsing raw: String) {
        self.init(raw.split(whereSeparator: { $0 == "," || $0.isWhitespace }).compactMap(TelegramAllowEntry.init))
    }

    var isEmpty: Bool { entries.isEmpty }

    var usernames: [String] {
        entries.compactMap {
            if case .username(let name) = $0 { return name }
            return nil
        }
    }

    var wire: String { entries.map(\.wire).joined(separator: ",") }

    func admit(_ user: TelegramUser?, pins: [String: Int64]) -> TelegramAdmission {
        guard let id = user?.id else { return .denied(.sender) }
        let names = usernames
        let held = user?.username.map { $0.lowercased() }.flatMap { names.contains($0) ? $0 : nil }
        let claim = held.flatMap { pins[$0] == nil ? TelegramPin(username: $0, userId: id) : nil }
        if entries.contains(.id(id)) || names.contains(where: { pins[$0] == id }) { return .allowed(alsoPin: claim) }
        if let claim { return .pinning(claim) }
        return .denied(held == nil ? .sender : .pinMismatch)
    }
}

enum TelegramPinFile {
    static let fileName = "telegram-pins.json"

    private struct Wire: Codable {
        var version: Int
        var pins: [String: Int64]
    }

    static func load(_ url: URL) -> [String: Int64] {
        guard let data = try? Data(contentsOf: url),
              let wire = try? JSONDecoder().decode(Wire.self, from: data), wire.version == 1 else { return [:] }
        return wire.pins
    }

    static func save(_ pins: [String: Int64], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try HookInstaller.writeAtomically(try encoder.encode(Wire(version: 1, pins: pins)), to: url, mode: 0o600)
    }
}
