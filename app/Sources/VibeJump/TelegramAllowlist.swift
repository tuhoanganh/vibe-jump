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

    /// With `usernames` false, only numeric ids admit and no pin is claimed.
    func admit(_ user: TelegramUser?, pins: [String: Int64], usernames on: Bool = true) -> TelegramAdmission {
        guard let id = user?.id else { return .denied(.sender) }
        let listed = usernames
        let held = user?.username.map { $0.lowercased() }.flatMap { listed.contains($0) ? $0 : nil }
        let claim = on ? held.flatMap { pins[$0] == nil ? TelegramPin(username: $0, userId: id) : nil } : nil
        if entries.contains(.id(id)) { return .allowed(alsoPin: claim) }
        guard on else { return .denied(held == nil ? .sender : .usernamesOff) }
        if listed.contains(where: { pins[$0] == id }) { return .allowed(alsoPin: claim) }
        if let claim { return .pinning(claim) }
        return .denied(held == nil ? .sender : .pinMismatch)
    }
}

enum TelegramPinLoad: Equatable, Sendable {
    /// No file: a first run, so the first sender pins.
    case absent
    case loaded([String: Int64])
    case unreadable
}

enum TelegramPinFile {
    static let fileName = "telegram-pins.json"
    static let badFileName = "telegram-pins.bad.json"

    private struct Wire: Codable {
        var version: Int
        var pins: [String: Int64]
    }

    static func badURL(_ url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(badFileName)
    }

    /// A `.bad` copy left by an earlier run keeps usernames off until the owner forgets it. A
    /// corrupt file is renamed so a later save cannot hide the evidence.
    static func load(_ url: URL) -> TelegramPinLoad {
        let fm = FileManager.default
        let bad = badURL(url)
        if fm.fileExists(atPath: bad.path) { return .unreadable }
        guard fm.fileExists(atPath: url.path) else { return .absent }
        guard let data = try? Data(contentsOf: url),
              let wire = try? JSONDecoder().decode(Wire.self, from: data), wire.version == 1 else {
            try? fm.removeItem(at: bad)
            try? fm.moveItem(at: url, to: bad)
            return .unreadable
        }
        return .loaded(wire.pins)
    }

    static func save(_ pins: [String: Int64], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try HookInstaller.writeAtomically(try encoder.encode(Wire(version: 1, pins: pins)), to: url, mode: 0o600)
    }
}
