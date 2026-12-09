import Foundation

/// Per-session facts a statusLine post carries. Everything else in the body is dropped unseen.
struct SessionMeta: Equatable, Sendable {
    let sessionId: String
    let model: String?
    let effort: String?
    var version: String? = nil
    /// `workspace.project_dir`: the folder the session started in, which a `cd` does not move.
    var projectDir: String? = nil
    /// Never the derived `<folder>-<hex>` placeholder.
    var sessionName: String? = nil

    static func decode(_ body: Data) -> SessionMeta? {
        guard case .object(let fields)? = try? JSONDecoder().decode(JSONValue.self, from: body),
              case .string(let id)? = fields["session_id"], !id.isEmpty else { return nil }
        let model = fields.nestedString("model", "display_name").map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64)) }.flatMap { $0.isEmpty ? nil : $0 }
        let effort = fields.nestedString("effort", "level").flatMap(SessionEffort.normalized)
        let version = StatuslineText.clean(fields.string("version"), limit: 32)
        let projectDir = StatuslineText.path(fields.nestedString("workspace", "project_dir"))
        let sessionName = StatuslineText.clean(fields.string("session_name"), limit: 128)
        guard model != nil || effort != nil || version != nil || projectDir != nil || sessionName != nil else { return nil }
        return SessionMeta(sessionId: id, model: model, effort: effort, version: version,
                           projectDir: projectDir, sessionName: sessionName)
    }
}

extension ModelName {
    private static let families = ["opus", "sonnet", "haiku", "fable"]

    /// A display name with a space or a capital is already for people. A router can report its own id there, such as `claude-combo-opus-5-5`.
    /// Only an id naming a known family is rewritten, so an unknown id reaches the card as sent.
    static func readable(_ raw: String) -> String {
        if raw.contains(where: { $0 == " " || $0.isUppercase }) { return raw }
        let id = raw.split(separator: "[", maxSplits: 1).first.map(String.init) ?? raw
        guard families.contains(where: id.contains) else { return raw }
        return short(id) ?? raw
    }
}

enum StatuslineText {
    static let pathLimit = 1024

    static func clean(_ raw: String?, limit: Int) -> String? {
        guard let raw, !hasControl(raw) else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        var cut = ""
        cut.unicodeScalars.append(contentsOf: text.unicodeScalars.prefix(limit))
        return cut
    }

    static func path(_ raw: String?) -> String? {
        guard let raw, raw.hasPrefix("/"), raw.unicodeScalars.count <= pathLimit, !hasControl(raw) else { return nil }
        return raw
    }

    private static func hasControl(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }
    }
}

struct StatuslinePost: Sendable {
    let host: String
    let usage: HostUsage?
    let meta: SessionMeta?
}

enum SessionEffort {
    /// Lowercased, trimmed and capped. nil when nothing is left.
    static func normalized(_ raw: String) -> String? {
        let level = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().prefix(16))
        return level.isEmpty ? nil : level
    }

    static func label(_ level: String) -> String {
        level.lowercased() == "xhigh" ? "XHigh" : level.capitalized
    }
}
