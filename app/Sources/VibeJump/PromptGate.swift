import Foundation

/// When a Telegram prompt may reach a session, and the FIFO it waits in otherwise. Pure: the bridge feeds it the
/// session's state and performs the actions. The Remote Machine bridge's prompts.py must decide the same, held to it by
/// bridge-golden/prompts/gate.json, which the self-test writes from these types.
enum PromptPhase: String, CaseIterable, Sendable {
    case starting, working, thinking, waiting, compacting, failed, permission, question, done, ended

    init(_ phase: SessionPhase) {
        switch phase {
        case .starting: self = .starting
        case .working: self = .working
        case .thinking: self = .thinking
        case .compacting: self = .compacting
        case .failed: self = .failed
        case .waitingInput: self = .waiting
        case .needsPermission: self = .permission
        case .answeringQuestion: self = .question
        case .done: self = .done
        case .ended: self = .ended
        }
    }

    var deliverable: Bool { self == .done || self == .waiting || self == .starting }

    /// A dialog phase outlives its ask when no hook follows the answer: a deny, or Escape in the terminal, leaves
    /// Claude idle with the phase unchanged until the next prompt. With no ask pending the prompt may go, and the
    /// delivery's box check holds it while a dialog or a turn still shows.
    var dialog: Bool { self == .permission || self == .question }
}

enum PromptVerdict: Equatable, Sendable {
    case prompt(lines: [String])
    case command
    case control
    case blank

    /// A first `/` or `!` runs a Claude command or a shell line, and a control character would be typed as a key.
    /// Any Unicode space or invisible format character before the first `/` or `!` still counts as leading.
    /// A last line ending in `\` gets a space, because `\` then Enter makes a new line in Claude's box, not a submit.
    static func of(_ text: String) -> PromptVerdict {
        let scalars = text.unicodeScalars
        guard let first = scalars.first(where: { !isLeadingBlank($0) }) else { return .blank }
        if first == "/" || first == "!" { return .command }
        if scalars.contains(where: { $0 != "\n" && $0.properties.generalCategory == .control }) { return .control }
        var lines = text.components(separatedBy: "\n")
        if let last = lines.last, last.hasSuffix("\\") { lines[lines.count - 1] = last + " " }
        return .prompt(lines: lines)
    }

    private static func isLeadingBlank(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "\n" { return true }
        switch scalar.properties.generalCategory {
        case .spaceSeparator, .lineSeparator, .paragraphSeparator, .format: return true
        default: return false
        }
    }

    var word: String {
        switch self {
        case .prompt: "prompt"
        case .command: "command"
        case .control: "control"
        case .blank: "blank"
        }
    }
}

struct GateState: Equatable, Sendable {
    var phase: PromptPhase = .starting
    var ask = false
    var topicOpen = true
    var terminal = true
}

enum GateDecision: String, Sendable {
    case deliver, queue, ended
    case readOnly = "read_only"

    static func decide(_ state: GateState) -> GateDecision {
        if !state.topicOpen || state.phase == .ended { return .ended }
        if !state.terminal { return .readOnly }
        if (state.phase.deliverable || state.phase.dialog) && !state.ask { return .deliver }
        return .queue
    }
}

enum PromptReply: String, CaseIterable, Sendable {
    case queued, ended
    case readOnly = "read_only"
    case refusedCommand = "refused_command"
    case refusedControl = "refused_control"
    case heldDialog = "held_dialog"
    case heldDraft = "held_draft"
    case heldCleared = "held_cleared"
    case heldBusy = "held_busy"
    case heldUnknown = "held_unknown"
    case heldQuiet = "held_quiet"
    case heldNormal = "held_normal"
    case failed
    case dropped
    /// Not a message: the bridge marks the owner's prompt with this reaction once it is typed.
    case delivered
    /// Not a message: the bridge marks the owner's prompt with this reaction when the turn's answer posts.
    case answered
    /// Not a message: the bridge marks the owner's prompt with this reaction when the turn ends in an error reply.
    case errored

    /// The emoji a reaction reply puts on the owner's message. A text reply has none.
    var reaction: String? {
        switch self {
        case .queued, .heldBusy, .heldQuiet: "🥱"
        case .heldDialog: "🤔"
        case .heldDraft, .heldCleared: "🕊"
        case .delivered: "👀"
        case .answered: "🎉"
        case .errored: "🔥"
        default: nil
        }
    }

    var text: String? {
        switch self {
        case .queued, .heldDialog, .heldDraft, .heldCleared, .heldBusy, .heldQuiet, .delivered, .answered, .errored: nil
        case .ended: "This session has ended."
        case .readOnly: "This session has no terminal VibeJump can type into, so it is read-only from Telegram."
        case .refusedCommand: "A prompt that starts with / or ! runs a command in Claude, so VibeJump didn't send it."
        case .refusedControl: "This prompt has a control character VibeJump can't type, so it wasn't sent."
        case .heldUnknown: "VibeJump can't read Claude's input box, so your prompt waits."
        case .heldNormal: "Claude's input box is in vim normal mode, so your prompt waits until it is back in insert mode."
        case .failed: "VibeJump couldn't reach Claude's terminal, so your prompt wasn't sent."
        case .dropped: "Dropped: VibeJump restarted. Send it again."
        }
    }

    /// A prompt that was lost needs the owner's attention; every other reply answers a message they just sent.
    var silent: Bool { self != .failed && self != .dropped }
}

/// What a delivery reports. A held outcome typed nothing and retries; `heldQuiet` is answer.py's quiet window after
/// a key, which only the Remote Machine has.
enum PromptOutcome: String, CaseIterable, Sendable {
    case delivered, failed
    case heldDialog = "held_dialog"
    case heldDraft = "held_draft"
    case heldCleared = "held_cleared"
    case heldBusy = "held_busy"
    case heldUnknown = "held_unknown"
    case heldQuiet = "held_quiet"
    case heldNormal = "held_normal"

    var held: PromptReply? {
        switch self {
        case .heldDialog: .heldDialog
        case .heldDraft: .heldDraft
        case .heldCleared: .heldCleared
        case .heldBusy: .heldBusy
        case .heldUnknown: .heldUnknown
        case .heldQuiet: .heldQuiet
        case .heldNormal: .heldNormal
        case .delivered, .failed: nil
        }
    }

    /// The box or the pane lock is behind the hook that freed the prompt: Claude draws its box busy until its Stop
    /// hooks return, and the quiet window after the last prompt's Enter can outlast a fast turn. Time alone ends
    /// either, and no hook says when.
    var lag: Bool { self == .heldBusy || self == .heldQuiet }

    /// The outcome of finding the box in this state at delivery, for every state but empty.
    init?(holding box: BoxKind) {
        switch box {
        case .empty: return nil
        case .draft: self = .heldDraft
        case .dialog: self = .heldDialog
        case .busy: self = .heldBusy
        case .unknown: self = .heldUnknown
        case .normal: self = .heldNormal
        }
    }
}

enum PromptAction: Equatable, Sendable {
    /// A reply to the owner's prompt message, by its message id.
    case reply(Int, PromptReply)
    case dispatch(Int, lines: [String])
}

struct QueuedPrompt: Equatable, Sendable {
    let id: Int
    let lines: [String]
}

/// One session's prompts. A prompt goes out only while the gate says deliver, one per move into a deliverable
/// state: after a delivery the next waits until the session has left that state and come back, or until
/// `moveWait` has passed with no move seen. Each prompt gets at most one waiting text reply over its life; a reaction
/// reply is sent whenever it changes the reaction already on the message and never counts as that text reply.
struct PromptQueue: Sendable {
    static let retry: TimeInterval = 10
    static let lagRetry: TimeInterval = 1
    static let moveWait: TimeInterval = 15

    private(set) var items: [QueuedPrompt] = []
    private(set) var inflight: QueuedPrompt?
    /// Set after a delivery while the session still reads deliverable: no prompt goes before a move or this time.
    private(set) var moveDeadline: TimeInterval?
    private(set) var state = GateState()
    /// The session left a deliverable state while the prompt in flight was typed: the move a delivery waits for.
    private var movedInFlight = false
    private var retryAt: TimeInterval?
    /// Lag holds in a row for the head prompt since the session last moved: each doubles the next retry from
    /// `lagRetry`, up to `retry`.
    private var lags = 0
    private var told: Set<Int> = []
    /// The busy phase an interrupt key found. No Stop hook follows an interrupt, so while the session still reads
    /// that phase the head prompt may go, and the delivery's box check holds it until Claude is idle.
    private var interruptedIn: PromptPhase?

    /// The gate's decision for a state, with the hold of the phase an interrupt found lifted.
    func decision(for state: GateState) -> GateDecision {
        let decision = GateDecision.decide(state)
        return decision == .queue && !state.ask && state.phase == interruptedIn ? .deliver : decision
    }

    /// The reaction last sent for each prompt message, so a repeated hold does not set it again.
    private var reactions: [Int: String] = [:]

    /// What persists, with no text: the prompt being delivered, then the waiting ones in order.
    var refs: [Int] { (inflight.map { [$0.id] } ?? []) + items.map(\.id) }

    mutating func setState(_ state: GateState, now: TimeInterval) -> [PromptAction] {
        if state.phase != interruptedIn { interruptedIn = nil }
        self.state = state
        let decision = self.decision(for: state)
        if decision == .ended || decision == .readOnly {
            let reply: PromptReply = decision == .ended ? .ended : .readOnly
            let out = items.map { PromptAction.reply($0.id, reply) }
            told.subtract(items.map(\.id))
            for item in items { reactions[item.id] = nil }
            items = []
            retryAt = nil
            moveDeadline = nil
            lags = 0
            return out
        }
        if decision != .deliver {
            moveDeadline = nil
            lags = 0
            if inflight != nil { movedInFlight = true }
        }
        return drain(now: now)
    }

    mutating func receive(id: Int, text: String, now: TimeInterval) -> [PromptAction] {
        let lines: [String]
        switch PromptVerdict.of(text) {
        case .blank: return []
        case .command: return [.reply(id, .refusedCommand)]
        case .control: return [.reply(id, .refusedControl)]
        case .prompt(let parsed): lines = parsed
        }
        switch GateDecision.decide(state) {
        case .ended: return [.reply(id, .ended)]
        case .readOnly: return [.reply(id, .readOnly)]
        case .deliver, .queue: break
        }
        items.append(QueuedPrompt(id: id, lines: lines))
        var out = drain(now: now)
        if !out.contains(where: { if case .dispatch(id, _) = $0 { true } else { false } }) {
            let waiting: PromptReply = state.ask ? .heldDialog : .queued
            out.append(.reply(id, waiting))
            reactions[id] = waiting.reaction
        }
        return out
    }

    mutating func settle(id: Int, outcome: PromptOutcome, now: TimeInterval) -> [PromptAction] {
        guard let item = inflight, item.id == id else { return [] }
        inflight = nil
        let lags = self.lags
        self.lags = 0
        var out: [PromptAction] = []
        switch outcome {
        case .delivered:
            interruptedIn = nil
            // A move seen while the prompt was typed is the one to wait for: still under way, or already over.
            moveDeadline = GateDecision.decide(state) == .deliver && !movedInFlight ? now + Self.moveWait : nil
            told.remove(id)
            reactions[id] = nil
            out = [.reply(id, .delivered)]
        case .failed:
            told.remove(id)
            reactions[id] = nil
            out = [.reply(id, .failed)]
        case .heldDialog, .heldDraft, .heldCleared, .heldBusy, .heldUnknown, .heldQuiet, .heldNormal:
            switch GateDecision.decide(state) {
            case .ended:
                told.remove(id)
                reactions[id] = nil
                out = [.reply(id, .ended)]
            case .readOnly:
                told.remove(id)
                reactions[id] = nil
                out = [.reply(id, .readOnly)]
            case .deliver, .queue:
                items.insert(item, at: 0)
                if outcome.lag {
                    let wait = min(Self.retry, Self.lagRetry * pow(2, Double(lags)))
                    retryAt = now + wait
                    self.lags = wait < Self.retry ? lags + 1 : lags
                } else {
                    retryAt = now + Self.retry
                }
                if let held = outcome.held {
                    if let emoji = held.reaction {
                        if reactions[id] != emoji {
                            out = [.reply(id, held)]
                            reactions[id] = emoji
                        }
                    } else if !told.contains(id) {
                        out = [.reply(id, held)]
                        told.insert(id)
                    }
                }
            }
        }
        return out + drain(now: now)
    }

    mutating func tick(now: TimeInterval) -> [PromptAction] { drain(now: now) }

    mutating func typedNow(now: TimeInterval) -> [PromptAction] {
        if inflight == nil, GateDecision.decide(state) == .deliver {
            moveDeadline = now + Self.moveWait
            movedInFlight = false
        }
        return []
    }

    /// An interrupt key reached the session's terminal.
    mutating func interrupted(now: TimeInterval) -> [PromptAction] {
        if state.phase == .working || state.phase == .thinking { interruptedIn = state.phase }
        return drain(now: now)
    }

    private mutating func drain(now: TimeInterval) -> [PromptAction] {
        if let moveDeadline, now >= moveDeadline { self.moveDeadline = nil }
        guard inflight == nil, moveDeadline == nil, !items.isEmpty else { return [] }
        if let retryAt, now < retryAt { return [] }
        guard decision(for: state) == .deliver else { return [] }
        let head = items.removeFirst()
        inflight = head
        movedInFlight = false
        retryAt = nil
        return [.dispatch(head.id, lines: head.lines)]
    }
}

struct BoxRead: Equatable, Sendable {
    let kind: BoxKind
    let busy: Bool
}

enum BoxKind: String, Sendable {
    case empty, draft, dialog, busy, unknown
    /// Vim mode with the box out of insert mode, where typed letters run vim commands.
    case normal
}

/// Reads Claude's input box from a plain screen, the only form iTerm2's `contents` gives: no SGR and no cursor.
/// Claude's startup placeholder is the one box text taken as empty; any other text is a draft.
enum PromptBox {
    /// The box from iTerm2's API, where Claude's prompt suggestion and startup placeholder are faint and the owner's
    /// text, a Tab-accepted suggestion included, is not. The box is empty only when it is blank once faint cells are
    /// blanked, so text the owner typed that looks like the placeholder is a draft, and only with the cursor right
    /// after the marker, where every measured empty box put it.
    static func classify(_ screen: StyledScreen, vim: Bool = false, busyOK: Bool = false) -> BoxRead {
        var lines = screen.lines
        guard let (marker, bottom) = box(in: lines) else {
            return classifyPlain(lines.joined(separator: "\n"), vim: vim, busyOK: busyOK)
        }
        for row in marker..<bottom {
            lines[row] = screen.rows[row].enumerated().map { column, cell in
                cell.faint && (row > marker || column >= 2) ? " " : cell.text
            }.joined()
        }
        let read = classifyPlain(lines.joined(separator: "\n"), vim: vim, busyOK: busyOK)
        guard read.kind == .empty else { return read }
        let blank = lines[marker].dropFirst(2).allSatisfy(\.isWhitespace)
        return BoxRead(kind: blank && screen.cursor == StyledScreen.Cursor(x: 2, row: marker) ? .empty : .draft,
                       busy: read.busy)
    }

    static func classifyPlain(_ screen: String, vim: Bool = false, busyOK: Bool = false) -> BoxRead {
        let lines = screen.components(separatedBy: "\n")
        if let (marker, bottom) = box(in: lines) {
            let footer = lines[(bottom + 1)...].filter { !$0.allSatisfy(\.isWhitespace) }
            var busy = false
            if footer.first?.contains("esc to interrupt") == true || spinning(lines, above: marker - 1) {
                if !busyOK { return BoxRead(kind: .busy, busy: false) }
                busy = true
            }
            if footer.first?.lowercased().contains("again to exit") == true {
                return BoxRead(kind: .unknown, busy: false)
            }
            if vim && !footer.contains(where: { $0.contains("-- INSERT --") }) {
                return BoxRead(kind: .normal, busy: busy)
            }
            let first = String(lines[marker].dropFirst(2)).trimmingCharacters(in: .whitespaces)
            let rest = lines[(marker + 1)..<bottom]
            guard rest.allSatisfy({ $0.allSatisfy(\.isWhitespace) }) else {
                return BoxRead(kind: .draft, busy: busy)
            }
            return BoxRead(kind: first.isEmpty || isPlaceholder(first) ? .empty : .draft, busy: busy)
        }
        return BoxRead(kind: lines.contains(where: isPointer) ? .dialog : .unknown, busy: false)
    }

    /// Whether the nearest line above the box's top rule that starts in column 0 is a working spinner, such as
    /// `✢ Prestidigitating…`. Claude Code 2.1.351 in iTerm2 shows no `esc to interrupt` while it works. A finished
    /// line, `✻ Brewed for 22s · done 1:19 PM`, has no ellipsis after its word, and transcript lines start with ⏺
    /// or ❯. Indented lines between, such as a `⎿  Tip:` line or a right-aligned notice, are skipped.
    static func spinning(_ lines: [String], above rule: Int) -> Bool {
        guard let line = lines[..<rule].last(where: { $0.first.map { !$0.isWhitespace } ?? false }) else { return false }
        return line.range(of: #"^[^\w\s❯⏺] \S+…"#, options: .regularExpression) != nil
    }

    static func box(in lines: [String]) -> (marker: Int, bottom: Int)? {
        guard let marker = lines.indices.last(where: { $0 > 0 && isMarker(lines[$0]) && isRule(lines[$0 - 1]) }),
              let bottom = lines.indices.first(where: { $0 > marker && isRule(lines[$0]) }) else { return nil }
        return (marker, bottom)
    }

    static func boxText(in lines: [String]) -> String? {
        guard let (marker, bottom) = box(in: lines) else { return nil }
        return lines[marker...bottom].joined(separator: "\n")
    }

    /// Claude Code's startup hint, `Try "<example>"`, measured on 2.1.337 and 2.1.346 (fixtures/claude-2.1.346-local).
    private static func isPlaceholder(_ text: String) -> Bool {
        text.range(of: #"^Try "[^"]+"$"#, options: .regularExpression) != nil
    }

    /// A dialog's option pointer, `❯ 1.`, with any spacing around the arrow.
    private static func isPointer(_ line: String) -> Bool {
        let afterArrow = line.drop { $0.isWhitespace }
        guard afterArrow.first == "❯" else { return false }
        let number = afterArrow.dropFirst().drop { $0.isWhitespace }
        let digits = number.prefix { $0.isASCII && $0.isNumber }
        return !digits.isEmpty && number.dropFirst(digits.count).first == "."
    }

    static func isRule(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && trimmed.allSatisfy { $0 == "─" }
    }

    static func isMarker(_ line: String) -> Bool {
        line.hasPrefix("❯ ") || line.hasPrefix("❯\u{a0}")
    }
}
