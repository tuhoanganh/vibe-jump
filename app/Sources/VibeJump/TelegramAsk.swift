import Foundation

/// What a button does. Bypass, and Auto Mode on a pane, take a second tap on Confirm. A question's option
/// picks at once, or for a multiSelect question toggles until Submit. Other… asks for a typed answer.
enum AskButton: Equatable, Sendable {
    case answer(PermissionAnswer)
    case confirm(PermissionAnswer)
    case back
    case option(Int)
    case toggle(Int, on: Bool)
    case other
    case submit

    /// An option gets a row of its own, so a long label keeps the full width.
    var ownRow: Bool {
        switch self {
        case .option, .toggle: true
        case .answer, .confirm, .back, .other, .submit: false
        }
    }
}

struct TelegramButton: Equatable, Sendable {
    let text: String
    let data: String
}

/// The keyboard on screen. An answering press spends its token, so a repeat or stale tap never reaches SessionStore.
struct ButtonGrant: Equatable, Sendable {
    let token: String
    let buttons: [AskButton]

    init(_ buttons: [AskButton]) {
        token = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)).lowercased()
        self.buttons = buttons
    }

    private init(token: String, buttons: [AskButton]) {
        self.token = token
        self.buttons = buttons
    }

    /// A multiSelect tap flips one mark and keeps the token, so a tap that beats the keyboard edit still counts.
    func toggling(_ index: Int) -> ButtonGrant {
        var buttons = buttons
        if case .toggle(let option, let on) = buttons[index] { buttons[index] = .toggle(option, on: !on) }
        return ButtonGrant(token: token, buttons: buttons)
    }

    var toggled: [Int] { buttons.compactMap { if case .toggle(let option, true) = $0 { option } else { nil } } }

    /// `ask:<token>:<index>` stays far under Telegram's 64-byte callback_data limit.
    func keyboard(_ label: (AskButton) -> String) -> [[TelegramButton]] {
        var rows: [[TelegramButton]] = []
        var pair: [TelegramButton] = []
        for (index, button) in buttons.enumerated() {
            let key = TelegramButton(text: label(button), data: "ask:\(token):\(index)")
            if button.ownRow {
                rows.append([key])
                continue
            }
            pair.append(key)
            if pair.count == 2 {
                rows.append(pair)
                pair = []
            }
        }
        return pair.isEmpty ? rows : rows + [pair]
    }
}

/// One Telegram message of a held ask. A permission has one, a question set has one per question.
struct AskPart: Hashable, Comparable, Sendable {
    let ask: UUID
    let index: Int

    static func < (a: AskPart, b: AskPart) -> Bool { (a.ask.uuidString, a.index) < (b.ask.uuidString, b.index) }
}

enum AskKind: Equatable, Sendable {
    case permission([PermissionAnswer])
    /// One question of the ask's `count`. The part's index numbers it.
    case question(AskedQuestion, count: Int)
}

enum AskState: Equatable, Sendable {
    case open(ButtonGrant)
    /// This question has its choice and lost its buttons. The ask waits for its other questions.
    case picked(QuestionChoice)
    /// A press reached SessionStore. Its end report follows.
    case answering
    /// The final text the message owes, with its buttons removed.
    case ended(String)
}

enum AskPost: Equatable, Sendable {
    case owed
    case sending(threadId: Int)
    case sent(messageId: Int, threadId: Int)
}

struct AskMessage: Equatable, Sendable {
    let key: SessionKey
    let part: AskPart
    let route: AnswerRoute
    let text: String
    let kind: AskKind
    var post: AskPost
    var state: AskState

    func keyboard(_ grant: ButtonGrant) -> [[TelegramButton]] {
        grant.keyboard { button in
            switch button {
            case .answer(let answer): answer.label(on: route)
            case .confirm(let answer): "Confirm \(answer.label(on: route))"
            case .back: "Back"
            case .option(let option): AskText.button(option, optionLabel(option))
            case .toggle(let option, let on): (on ? "✓ " : "") + AskText.button(option, optionLabel(option))
            case .other: "Other…"
            case .submit: "Submit"
            }
        }
    }

    func optionLabel(_ option: Int) -> String {
        guard case .question(let question, _) = kind, question.options.indices.contains(option) else { return "" }
        return question.options[option].label
    }

    /// This question's answer as Claude will read it, once it has one.
    var picked: String? {
        guard case .picked(let choice) = state, case .question(let question, _) = kind else { return nil }
        return question.answer(choice).map { AskText.cut($0, AskText.answerLimit) }
    }
}

enum AskOp: Equatable, Sendable {
    case post(SessionKey, threadId: Int, part: AskPart, text: String, keyboard: [[TelegramButton]])
    case keyboard(SessionKey, messageId: Int, keyboard: [[TelegramButton]])
    /// A question that has its choice while the others wait: its text with the pick, and no buttons.
    case edit(SessionKey, messageId: Int, text: String)
    /// Other…'s ForceReply prompt. The owner's reply to it becomes the question's typed answer.
    case prompt(SessionKey, threadId: Int, part: AskPart, text: String, sequence: Int)
    /// The final text, with the buttons removed. `part` is nil for a message an earlier launch left.
    case close(SessionKey, messageId: Int, part: AskPart?, text: String)

    var key: SessionKey {
        switch self {
        case .post(let key, _, _, _, _), .keyboard(let key, _, _), .edit(let key, _, _), .prompt(let key, _, _, _, _),
             .close(let key, _, _, _): key
        }
    }

    var threadId: Int? {
        switch self {
        case .post(_, let threadId, _, _, _), .prompt(_, let threadId, _, _, _): threadId
        case .keyboard, .edit, .close: nil
        }
    }

    /// Edits of one message share a key, so a final edit replaces an edit still waiting.
    var queueKey: String {
        switch self {
        case .post(_, _, let part, _, _): "ask:\(part.ask.uuidString):\(part.index)"
        case .prompt(_, _, let part, _, let sequence): "askprompt:\(part.ask.uuidString):\(sequence)"
        case .keyboard(_, let messageId, _), .edit(_, let messageId, _), .close(_, let messageId, _, _): "askedit:\(messageId)"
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
        case .prompt(_, let threadId, _, let text, _):
            return [.json("sendMessage", ["chat_id": chatId, "message_thread_id": threadId, "text": text, "parse_mode": "HTML",
                                          "reply_markup": ["force_reply": true, "input_field_placeholder": "Your answer"]])]
        case .keyboard(_, let messageId, let keyboard):
            return [.json("editMessageReplyMarkup", ["chat_id": chatId, "message_id": messageId,
                                                     "reply_markup": markup(keyboard)])]
        case .edit(_, let messageId, let text), .close(_, let messageId, _, let text):
            return [.json("editMessageText", ["chat_id": chatId, "message_id": messageId, "text": text,
                                              "parse_mode": "HTML", "reply_markup": markup([])])]
        }
    }
}

enum AskPress: Equatable {
    case expired
    case repeated
    /// The ask still waits. The bridge sends the op, if any, and shows the reply.
    case update(AskOp?, reply: String)
    case answer(SessionKey, PermissionAnswer, label: String)
    /// Every question has its choice, in question order, for the panel's own answer path.
    case choose(SessionKey, [QuestionChoice], reply: String)

    /// What the owner sees: a press's callback answer, or the notice under an Other… reply.
    var reply: String {
        switch self {
        case .expired: "expired"
        case .repeated: "already answered"
        case .update(_, let reply), .choose(_, _, let reply): reply
        case .answer(_, _, let label): label
        }
    }
}

/// Every ask message this launch posted, plus the refs an earlier launch left. Pure state: the bridge sends the ops.
struct TelegramAsks {
    static let expiredText = "Expired: VibeJump restarted. Answer in the terminal."

    private(set) var messages: [AskPart: AskMessage] = [:]
    /// Posted asks not yet closed, persisted so the next launch can expire them.
    private(set) var refs: Set<PendingRef>
    /// Every Other… prompt this launch posted, by message id. A reply to one answers its question while that
    /// waits, and a later reply is answered expired, so it is never taken for a prompt to the session.
    private(set) var prompts: [Int: AskPart] = [:]
    private var leftovers: [PendingRef]
    private var spent: Set<String> = []
    private var promptSequence = 0

    init(leftovers: [PendingRef]) {
        self.leftovers = leftovers
        refs = Set(leftovers)
    }

    var keys: Set<SessionKey> { Set(messages.values.map(\.key)) }

    mutating func hold(_ key: SessionKey, _ ask: HeldAsk) {
        guard !messages.keys.contains(where: { $0.ask == ask.id }) else { return }
        switch ask.prompt {
        case .permission(let prompt):
            let answers = PermissionAnswer.allCases.filter { prompt.offers($0, on: ask.route) }
            let part = AskPart(ask: ask.id, index: 0)
            messages[part] = AskMessage(key: key, part: part, route: ask.route, text: AskText.html(prompt, tool: ask.tool),
                                        kind: .permission(answers), post: .owed,
                                        state: .open(ButtonGrant(answers.map(AskButton.answer))))
        case .question(let question):
            let count = question.questions.count
            for (index, asked) in question.questions.enumerated() {
                let options = asked.options.indices
                let buttons: [AskButton] = asked.multiSelect
                    ? options.map { .toggle($0, on: false) } + [.other, .submit]
                    : options.map(AskButton.option) + [.other]
                let part = AskPart(ask: ask.id, index: index)
                messages[part] = AskMessage(key: key, part: part, route: ask.route,
                                            text: AskText.question(asked, number: index + 1, of: count),
                                            kind: .question(asked, count: count), post: .owed, state: .open(ButtonGrant(buttons)))
            }
        case .plan:
            return
        }
    }

    /// `thread` answers nil while the ask's topic cannot take a message yet.
    mutating func posts(thread: (SessionKey) -> Int?) -> [AskOp] {
        var ops: [AskOp] = []
        for part in messages.keys.sorted() {
            guard var message = messages[part], message.post == .owed, case .open(let grant) = message.state,
                  let threadId = thread(message.key) else { continue }
            message.post = .sending(threadId: threadId)
            messages[part] = message
            ops.append(.post(message.key, threadId: threadId, part: part, text: message.text, keyboard: message.keyboard(grant)))
        }
        return ops
    }

    mutating func expiries() -> [AskOp] {
        defer { leftovers = [] }
        return leftovers.map { .close($0.key, messageId: $0.messageId, part: nil, text: Self.expiredText) }
    }

    /// Closes every message of the ask, whichever of its questions had a choice.
    mutating func end(_ id: UUID, _ end: AskEnd) -> [AskOp] {
        var ops: [AskOp] = []
        for part in messages.keys.filter({ $0.ask == id }).sorted() {
            guard var message = messages[part] else { continue }
            let text = AskText.closing(message, end)
            message.state = .ended(text)
            switch message.post {
            case .owed:
                messages[part] = nil
            case .sending:
                messages[part] = message
            case .sent(let messageId, _):
                messages[part] = message
                ops.append(.close(message.key, messageId: messageId, part: part, text: text))
            }
        }
        return ops
    }

    /// `current` answers whether SessionStore still holds that ask with no answer on its way.
    mutating func press(token: String, index: Int, current: (SessionKey, UUID) -> Bool) -> AskPress {
        if spent.contains(token) { return .repeated }
        guard let part = messages.first(where: { $0.value.state.token == token })?.key, var message = messages[part],
              case .open(let grant) = message.state, grant.buttons.indices.contains(index),
              current(message.key, part.ask) else { return .expired }
        switch grant.buttons[index] {
        case .answer(.bypass):
            spent.insert(token)
            return regrant(&message, [.confirm(.bypass), .back],
                           reply: "Tap Confirm to \(PermissionAnswer.bypass.label(on: message.route))")
        case .back:
            spent.insert(token)
            guard case .permission(let answers) = message.kind else { return .expired }
            return regrant(&message, answers.map(AskButton.answer), reply: "")
        case .answer(let answer), .confirm(let answer):
            spent.insert(token)
            message.state = .answering
            messages[part] = message
            return .answer(message.key, answer, label: answer.label(on: message.route))
        case .option(let option):
            spent.insert(token)
            return pick(&message, .options([message.optionLabel(option)]), reply: AskText.cut(message.optionLabel(option), 200))
        case .toggle:
            let toggled = grant.toggling(index)
            message.state = .open(toggled)
            messages[part] = message
            return .update(keyboardEdit(message, toggled), reply: "")
        case .submit:
            let picked = grant.toggled.map(message.optionLabel)
            guard !picked.isEmpty else { return .update(nil, reply: "Pick at least one first") }
            spent.insert(token)
            return pick(&message, .options(picked), reply: "Submitted")
        case .other:
            guard case .sent(_, let threadId) = message.post else { return .expired }
            promptSequence += 1
            return .update(.prompt(message.key, threadId: threadId, part: part, text: AskText.prompt(message),
                                   sequence: promptSequence), reply: "Reply to the prompt with your answer")
        }
    }

    /// An Other… reply. The parser admits only allowlisted senders replying to an id in `prompts`.
    mutating func reply(to messageId: Int, text: String, current: (SessionKey, UUID) -> Bool) -> AskPress {
        guard let part = prompts[messageId], var message = messages[part], current(message.key, part.ask) else { return .expired }
        guard case .open(let grant) = message.state else { return .repeated }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .update(nil, reply: "Send your answer as text") }
        spent.insert(grant.token)
        return pick(&message, .text(text), reply: "")
    }

    private mutating func pick(_ message: inout AskMessage, _ choice: QuestionChoice, reply: String) -> AskPress {
        message.state = .picked(choice)
        messages[message.part] = message
        if let choices = choices(message.part.ask) { return .choose(message.key, choices, reply: reply) }
        guard case .sent(let messageId, _) = message.post else { return .update(nil, reply: reply) }
        return .update(.edit(message.key, messageId: messageId, text: AskText.picked(message)), reply: reply)
    }

    /// The ask's choices in question order, once every question has one.
    private func choices(_ id: UUID) -> [QuestionChoice]? {
        let parts = messages.values.filter { $0.part.ask == id }.sorted { $0.part.index < $1.part.index }
        guard case .question(_, let count)? = parts.first?.kind, parts.count == count else { return nil }
        let choices = parts.compactMap { if case .picked(let choice) = $0.state { choice } else { nil } }
        return choices.count == count ? choices : nil
    }

    private func keyboardEdit(_ message: AskMessage, _ grant: ButtonGrant) -> AskOp? {
        guard case .sent(let messageId, _) = message.post else { return nil }
        return .keyboard(message.key, messageId: messageId, keyboard: message.keyboard(grant))
    }

    private mutating func regrant(_ message: inout AskMessage, _ buttons: [AskButton], reply: String) -> AskPress {
        let grant = ButtonGrant(buttons)
        message.state = .open(grant)
        messages[message.part] = message
        return .update(keyboardEdit(message, grant), reply: reply)
    }

    /// The edit a message still owes once its post lands: a pick or an end that came while it was on its way.
    mutating func finish(_ op: AskOp, _ result: TelegramResult) -> AskOp? {
        switch op {
        case .post(let key, let threadId, let part, _, _):
            guard var message = messages[part] else { return nil }
            guard case .ok(let reply) = result, let messageId = reply.messageId else {
                if result == .threadGone, case .open = message.state {
                    message.post = .owed
                    messages[part] = message
                } else {
                    messages[part] = nil
                }
                return nil
            }
            message.post = .sent(messageId: messageId, threadId: threadId)
            messages[part] = message
            refs.insert(PendingRef(key: key, messageId: messageId))
            switch message.state {
            case .open, .answering: return nil
            case .picked: return .edit(key, messageId: messageId, text: AskText.picked(message))
            case .ended(let text): return .close(key, messageId: messageId, part: part, text: text)
            }
        case .prompt(_, _, let part, _, _):
            if case .ok(let reply) = result, let messageId = reply.messageId { prompts[messageId] = part }
            return nil
        case .keyboard, .edit:
            return nil
        case .close(let key, let messageId, let part, _):
            refs.remove(PendingRef(key: key, messageId: messageId))
            if let part { messages[part] = nil }
            return nil
        }
    }
}

private extension AskState {
    var token: String? { if case .open(let grant) = self { grant.token } else { nil } }
}

/// The Other… prompt ids the poller matches replies against. It parses off the main actor, so it reads them here.
final class ForceReplyIds: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: Set<Int> = []

    func replace(_ new: Set<Int>) { lock.withLock { ids = new } }

    func contains(_ id: Int) -> Bool { lock.withLock { ids.contains(id) } }
}

enum AskText {
    static let limit = 1000
    /// Visible characters of an option label on its button. The message body lists every label in full.
    static let buttonLimit = 32
    static let answerLimit = 200

    static func cut(_ text: String, _ limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit - 1)) + "…"
    }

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

    /// The header, the question, and every option numbered as its button is, with its description.
    static func question(_ question: AskedQuestion, number: Int, of count: Int) -> String {
        let header = question.header.flatMap { $0.isEmpty ? nil : $0 } ?? "Question"
        var html = "<b>❓ \(TelegramHTML.escape(cut(header, 60)))</b>"
        if count > 1 { html += " (\(number) of \(count))" }
        html += "\n" + TelegramHTML.escape(cut(question.question, limit)) + "\n"
        for (index, option) in question.options.enumerated() {
            html += "\n\(index + 1). <b>\(TelegramHTML.escape(cut(option.label, answerLimit)))</b>"
            if let description = option.description, !description.isEmpty {
                html += "\n" + TelegramHTML.escape(cut(description, 300))
            }
        }
        if question.multiSelect { html += "\n\nPick any, then Submit." }
        return html
    }

    static func button(_ option: Int, _ label: String) -> String { "\(option + 1). " + cut(label, buttonLimit) }

    static func prompt(_ message: AskMessage) -> String {
        guard case .question(let question, let count) = message.kind else { return "" }
        let which = count > 1 ? " to question \(message.part.index + 1)" : ""
        return "✏️ Reply to this message with your answer\(which).\n<i>\(TelegramHTML.escape(cut(question.question, answerLimit)))</i>"
    }

    static func picked(_ message: AskMessage) -> String {
        message.text + "\n\n" + TelegramHTML.escape("Picked: " + (message.picked ?? ""))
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

    static func outcome(_ end: AskEnd, on machine: Machine = .local) -> String {
        switch end {
        case .answered(let source, let label):
            let place = "Answered in " + source.label(on: machine)
            return label.map { "\(place): \($0)" } ?? place
        case .replaced, .gone: return "No longer pending"
        }
    }

    /// A question answered from Telegram names its own question's answer, which only the bridge holds.
    static func closing(_ message: AskMessage, _ end: AskEnd, on machine: Machine = .local) -> String {
        var end = end
        if case .answered(.telegram, _) = end, let picked = message.picked { end = .answered(by: .telegram, label: picked) }
        return message.text + "\n\n" + TelegramHTML.escape(outcome(end, on: machine))
    }
}

enum PendingKind: String, Sendable {
    case ask
    case queuedPrompt
}

/// A posted ask's message, so the next launch can expire it, or a queued prompt's message, so the next launch can
/// say it was dropped. It holds no text.
struct PendingRef: Hashable, Sendable {
    let key: SessionKey
    let messageId: Int
    var kind: PendingKind = .ask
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
        return wire.refs.compactMap { ref in
            PendingKind(rawValue: ref.kind).map {
                PendingRef(key: SessionKey(host: ref.host, sessionId: ref.sessionId), messageId: ref.messageId, kind: $0)
            }
        }
    }

    static func save(_ refs: Set<PendingRef>, to dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let wire = refs.sorted {
            ($0.key.host, $0.key.sessionId, $0.messageId, $0.kind.rawValue)
                < ($1.key.host, $1.key.sessionId, $1.messageId, $1.kind.rawValue)
        }.map { WireRef(host: $0.key.host, sessionId: $0.key.sessionId, messageId: $0.messageId, kind: $0.kind.rawValue) }
        let data = try JSONEncoder().encode(Wire(version: 1, refs: wire))
        try HookInstaller.writeAtomically(data, to: dir.appendingPathComponent(fileName), mode: 0o600)
    }
}
