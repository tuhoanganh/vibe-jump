import Foundation

/// Per-session facts a statusLine post carries. Everything else in the body is dropped unseen.
struct SessionMeta: Equatable, Sendable {
    let sessionId: String
    let model: String?
    let effort: String?

    static func decode(_ body: Data) -> SessionMeta? {
        guard case .object(let fields)? = try? JSONDecoder().decode(JSONValue.self, from: body),
              case .string(let id)? = fields["session_id"], !id.isEmpty else { return nil }
        let model = fields.nestedString("model", "display_name").map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64)) }.flatMap { $0.isEmpty ? nil : $0 }
        let effort = fields.nestedString("effort", "level").flatMap(SessionEffort.normalized)
        guard model != nil || effort != nil else { return nil }
        return SessionMeta(sessionId: id, model: model, effort: effort)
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
