import Foundation

/// What a permission button does. Bypass, and Auto Mode on a pane, take a second tap on Confirm.
enum AskButton: Equatable, Sendable {
    case answer(PermissionAnswer)
    case confirm(PermissionAnswer)
    case back

    func label(on route: AnswerRoute) -> String {
        switch self {
        case .answer(let answer): answer.label(on: route)
        case .confirm(let answer): "Confirm \(answer.label(on: route))"
        case .back: "Back"
        }
    }
}

struct TelegramButton: Equatable, Sendable {
    let text: String
    let data: String
}

/// The keyboard on screen. The first press spends its token, so a repeat or stale tap never reaches SessionStore.
struct ButtonGrant: Equatable, Sendable {
    let token: String
    let buttons: [AskButton]

    init(_ buttons: [AskButton]) {
        token = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)).lowercased()
        self.buttons = buttons
    }

    /// `ask:<token>:<index>` stays far under Telegram's 64-byte callback_data limit.
    func keyboard(on route: AnswerRoute) -> [[TelegramButton]] {
        let row = buttons.enumerated().map { TelegramButton(text: $1.label(on: route), data: "ask:\(token):\($0)") }
        return stride(from: 0, to: row.count, by: 2).map { Array(row[$0..<min($0 + 2, row.count)]) }
    }
}

enum AskState: Equatable, Sendable {
    case open(ButtonGrant)
    /// A press reached SessionStore. Its end report follows.
    case answering
    case ended(AskEnd)
}

enum AskPost: Equatable, Sendable {
    case owed, sending
    case sent(messageId: Int)
}

struct AskMessage: Equatable, Sendable {
    let key: SessionKey
    let id: UUID
    let route: AnswerRoute
    let text: String
    let answers: [PermissionAnswer]
    var post: AskPost
    var state: AskState
}

enum AskOp: Equatable, Sendable {
    case post(SessionKey, threadId: Int, askId: UUID, text: String, keyboard: [[TelegramButton]])
    case keyboard(SessionKey, messageId: Int, keyboard: [[TelegramButton]])
    /// The final text, with the buttons removed. `askId` is nil for a message an earlier launch left.
    case close(SessionKey, messageId: Int, askId: UUID?, text: String)

    var key: SessionKey {
        switch self {
        case .post(let key, _, _, _, _), .keyboard(let key, _, _), .close(let key, _, _, _): key
        }
    }

    var threadId: Int? {
        if case .post(_, let threadId, _, _, _) = self { threadId } else { nil }
    }

    /// Edits of one message share a key, so a final edit replaces a keyboard edit still waiting.
    var queueKey: String {
        switch self {
        case .post(_, _, let askId, _, _): "ask:\(askId.uuidString)"
        case .keyboard(_, let messageId, _), .close(_, let messageId, _, _): "askedit:\(messageId)"
        }
    }

    func calls(chatId: Int64) -> [TelegramCall] {
        func markup(_ keyboard: [[TelegramButton]]) -> [String: Any] {
            ["inline_keyboard": keyboard.map { $0.map { ["text": $0.text, "callback_data": $0.data] } }]
        }
        switch self {
        case .post(_, let threadId, _, let text, let keyboard):
            return [.json("sendMessage", ["chat_id": chatId, "message_thread_id": threadId, "text": text,
                                          "parse_mode": "HTML", "reply_markup": markup(keyboard)])]
        case .keyboard(_, let messageId, let keyboard):
            return [.json("editMessageReplyMarkup", ["chat_id": chatId, "message_id": messageId,
                                                     "reply_markup": markup(keyboard)])]
        case .close(_, let messageId, _, let text):
            return [.json("editMessageText", ["chat_id": chatId, "message_id": messageId, "text": text,
                                              "parse_mode": "HTML", "reply_markup": markup([])])]
        }
    }
}

enum AskPress: Equatable {
    case expired
    case repeated
    case regrant(AskOp?, reply: String)
    case answer(SessionKey, PermissionAnswer, label: String)
}

/// Every permission message this launch posted, plus the refs an earlier launch left. Pure state: the bridge sends the ops.
struct TelegramAsks {
    static let expiredText = "Expired: VibeJump restarted. Answer in the terminal."

    private(set) var messages: [UUID: AskMessage] = [:]
    /// Posted asks not yet closed, persisted so the next launch can expire them.
    private(set) var refs: Set<PendingRef>
    private var leftovers: [PendingRef]
    private var spent: Set<String> = []

    init(leftovers: [PendingRef]) {
        self.leftovers = leftovers
        refs = Set(leftovers)
    }

    var keys: Set<SessionKey> { Set(messages.values.map(\.key)) }

    mutating func hold(_ key: SessionKey, _ ask: HeldAsk) {
        guard messages[ask.id] == nil, case .permission(let prompt) = ask.prompt else { return }
        let answers = PermissionAnswer.allCases.filter { prompt.offers($0, on: ask.route) }
        messages[ask.id] = AskMessage(key: key, id: ask.id, route: ask.route, text: AskText.html(prompt, tool: ask.tool),
                                      answers: answers, post: .owed, state: .open(ButtonGrant(answers.map(AskButton.answer))))
    }

    /// `thread` answers nil while the ask's topic cannot take a message yet.
    mutating func posts(thread: (SessionKey) -> Int?) -> [AskOp] {
        var ops: [AskOp] = []
        for id in messages.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard var message = messages[id], message.post == .owed, case .open(let grant) = message.state,
                  let threadId = thread(message.key) else { continue }
            message.post = .sending
            messages[id] = message
            ops.append(.post(message.key, threadId: threadId, askId: id, text: message.text,
                             keyboard: grant.keyboard(on: message.route)))
        }
        return ops
    }

    mutating func expiries() -> [AskOp] {
        defer { leftovers = [] }
        return leftovers.map { .close($0.key, messageId: $0.messageId, askId: nil, text: Self.expiredText) }
    }

    mutating func end(_ id: UUID, _ end: AskEnd) -> AskOp? {
        guard var message = messages[id] else { return nil }
        message.state = .ended(end)
        switch message.post {
        case .owed:
            messages[id] = nil
            return nil
        case .sending:
            messages[id] = message
            return nil
        case .sent(let messageId):
            messages[id] = message
            return .close(message.key, messageId: messageId, askId: id, text: AskText.closing(message.text, end))
        }
    }

    /// `current` answers whether SessionStore still holds that ask with no answer on its way.
    mutating func press(token: String, index: Int, current: (SessionKey, UUID) -> Bool) -> AskPress {
        if spent.contains(token) { return .repeated }
        guard let id = messages.first(where: { $0.value.state.token == token })?.key, var message = messages[id],
              case .open(let grant) = message.state, grant.buttons.indices.contains(index),
              current(message.key, id) else { return .expired }
        spent.insert(token)
        switch grant.buttons[index] {
        case .answer(.bypass):
            return regrant(&message, [.confirm(.bypass), .back],
                           reply: "Tap Confirm to \(PermissionAnswer.bypass.label(on: message.route))")
        case .back:
            return regrant(&message, message.answers.map(AskButton.answer), reply: "")
        case .answer(let answer), .confirm(let answer):
            message.state = .answering
            messages[id] = message
            return .answer(message.key, answer, label: answer.label(on: message.route))
        }
    }

    private mutating func regrant(_ message: inout AskMessage, _ buttons: [AskButton], reply: String) -> AskPress {
        let grant = ButtonGrant(buttons)
        message.state = .open(grant)
        messages[message.id] = message
        guard case .sent(let messageId) = message.post else { return .regrant(nil, reply: reply) }
        return .regrant(.keyboard(message.key, messageId: messageId, keyboard: grant.keyboard(on: message.route)), reply: reply)
    }

    /// The close an ask that ended while its post was on its way still owes.
    mutating func finish(_ op: AskOp, _ result: TelegramResult) -> AskOp? {
        switch op {
        case .post(let key, _, let id, _, _):
            guard var message = messages[id] else { return nil }
            guard case .ok(let reply) = result, let messageId = reply.messageId else {
                if result == .threadGone, case .open = message.state {
                    message.post = .owed
                    messages[id] = message
                } else {
                    messages[id] = nil
                }
                return nil
            }
            message.post = .sent(messageId: messageId)
            messages[id] = message
            refs.insert(PendingRef(key: key, messageId: messageId))
            guard case .ended(let end) = message.state else { return nil }
            return .close(key, messageId: messageId, askId: id, text: AskText.closing(message.text, end))
        case .keyboard:
            return nil
        case .close(let key, let messageId, let id, _):
            refs.remove(PendingRef(key: key, messageId: messageId))
            if let id { messages[id] = nil }
            return nil
        }
    }
}

private extension AskState {
    var token: String? { if case .open(let grant) = self { grant.token } else { nil } }
}

enum AskText {
    static let limit = 1000

    /// The tool title, its code line, and for Edit and Write a diff excerpt, cut so the visible text stays within `limit`.
    static func html(_ prompt: PermissionPrompt, tool: ToolCall) -> String {
        var left = limit
        func take(_ text: String) -> String {
            let kept = text.count <= left ? text : String(text.prefix(left - 1)) + "…"
            left -= kept.count + 1
            return kept
        }
        var html = "<b>\(TelegramHTML.escape(take("🔐 " + prompt.title)))</b>"
        for block in [prompt.code, excerpt(tool)].compactMap({ $0 }) where !block.isEmpty && left > 1 {
            html += "\n<pre>\(TelegramHTML.escape(take(block)))</pre>"
        }
        return html
    }

    static func excerpt(_ tool: ToolCall) -> String? {
        guard case .object(let input) = tool.input else { return nil }
        func lines(_ field: String, _ mark: String) -> [String] {
            guard case .string(let text)? = input[field] else { return [] }
            return text.split(separator: "\n", omittingEmptySubsequences: false).map { mark + $0 }
        }
        let diff: [String] = switch tool.name {
        case "Edit": lines("old_string", "- ") + lines("new_string", "+ ")
        case "Write": lines("content", "+ ")
        default: []
        }
        return diff.isEmpty ? nil : diff.joined(separator: "\n")
    }

    static func outcome(_ end: AskEnd) -> String {
        switch end {
        case .answered(let source, let label):
            let place = source == .mac ? "Answered on Mac" : "Answered in Telegram"
            return label.map { "\(place): \($0)" } ?? place
        case .terminal: return "Answered in the terminal"
        case .replaced, .gone: return "No longer pending"
        }
    }

    static func closing(_ text: String, _ end: AskEnd) -> String {
        text + "\n\n" + TelegramHTML.escape(outcome(end))
    }
}

/// A posted ask's message, so the next launch can expire it. It holds no text.
struct PendingRef: Hashable, Sendable {
    let key: SessionKey
    let messageId: Int
}

enum PendingPersistence {
    static let fileName = "telegram-pending.json"

    private struct Wire: Codable {
        var version: Int
        var refs: [WireRef]
    }

    private struct WireRef: Codable {
        var host: String
        var sessionId: String
        var messageId: Int
        var kind: String
    }

    static func load(from dir: URL) -> [PendingRef] {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(fileName)),
              let wire = try? JSONDecoder().decode(Wire.self, from: data) else { return [] }
        return wire.refs.filter { $0.kind == "ask" }
            .map { PendingRef(key: SessionKey(host: $0.host, sessionId: $0.sessionId), messageId: $0.messageId) }
    }

    static func save(_ refs: Set<PendingRef>, to dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let wire = refs.sorted { ($0.key.host, $0.key.sessionId, $0.messageId) < ($1.key.host, $1.key.sessionId, $1.messageId) }
            .map { WireRef(host: $0.key.host, sessionId: $0.key.sessionId, messageId: $0.messageId, kind: "ask") }
        let data = try JSONEncoder().encode(Wire(version: 1, refs: wire))
        try HookInstaller.writeAtomically(data, to: dir.appendingPathComponent(fileName), mode: 0o600)
    }
}
