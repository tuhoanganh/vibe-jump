import Combine
import Foundation
import SwiftUI

enum PanelCommand {
    case closePanel, openSettings, quit, refreshUsage
}

enum HeldPrompt: Equatable {
    case permission(PermissionPrompt)
    case plan(PlanPrompt)
    case question(QuestionAsk)

    var isPermission: Bool { if case .permission = self { true } else { false } }
    var isQuestion: Bool { if case .question = self { true } else { false } }
}

private enum AskChannel {
    case hook(CheckedContinuation<HookReply, Never>)
    /// The hook already returned, so nothing waits on VibeJump. A click sends the dialog's digit, or a question's
    /// key script, to this pane.
    case pane(host: String, pane: String)
}

/// An answer on its way to a pane. The ask's controls stay disabled until the host replies.
enum PaneSend: Equatable {
    case answer(PermissionAnswer)
    case choices

    var answer: PermissionAnswer? { if case .answer(let answer) = self { answer } else { nil } }
}

struct HeldAsk {
    let id: UUID
    let tool: ToolCall
    let prompt: HeldPrompt
    let at: Date
    fileprivate let channel: AskChannel
    fileprivate(set) var sending: PaneSend?

    var route: AnswerRoute { if case .pane = channel { .pane } else { .hook } }
    var card: CardAsk { CardAsk(id: id, prompt: prompt, route: route, sending: sending) }
}

/// Where the session runs, which only changes how its terminal is named.
enum Machine: Equatable, Sendable {
    case local, remote
}

enum AnswerSource: String, Equatable, Sendable {
    case vibejump, telegram, terminal

    func label(on machine: Machine) -> String {
        switch self {
        case .vibejump: return "VibeJump"
        case .telegram: return "Telegram"
        case .terminal: return machine == .local ? "Terminal (Local Machine)" : "Terminal (Remote Machine)"
        }
    }
}

/// How a held ask ended, which the Telegram bridge writes on the ask's message.
enum AskEnd: Equatable, Sendable {
    case answered(by: AnswerSource, label: String?)
    case replaced
    case gone

    static let terminal = AskEnd.answered(by: .terminal, label: nil)
}

struct CardAsk: Equatable {
    let id: UUID
    let prompt: HeldPrompt
    let route: AnswerRoute
    let sending: PaneSend?
}

/// The hook payload a conversation message needs. The text lives only in memory: it is never logged or persisted.
enum TelegramHook: Equatable, Sendable {
    /// A main-thread turn's reply, carrying the Stop hook's `last_assistant_message`.
    case reply(SessionKey, text: String)
    /// A user turn reached the session, with what the card shows and the raw payload for the echo match.
    case prompt(SessionKey, text: String, raw: String)
    case systemTurn(SessionKey)
    case notification(SessionKey, type: String)
    /// The error kind only, never the hook's error text.
    case failure(SessionKey, kind: String)
    case compacting(SessionKey, started: Bool)
    /// A main-thread Agent call, which names the subagent the next SubagentStart will report.
    case agentCall(SessionKey, type: String, description: String?)
    /// The started subagent and the session transcript its meta file sits beside.
    case agentStart(SessionKey, agentId: String, type: String, sessionTranscript: String)
    /// The finished subagent's transcript, when the payload names it, and the session transcript its
    /// fallback path derives from.
    case agentStop(SessionKey, agentId: String, type: String, transcript: String?, sessionTranscript: String)

    var key: SessionKey {
        switch self {
        case .reply(let key, _), .prompt(let key, _, _), .systemTurn(let key), .notification(let key, _),
             .failure(let key, _), .compacting(let key, _),
             .agentCall(let key, _, _), .agentStart(let key, _, _, _), .agentStop(let key, _, _, _, _):
            key
        }
    }
}

enum SessionChange: Equatable, Sendable {
    case live
    case archived
    case names
    case dropped([SessionKey])
    /// A panel rename committed for a Remote Machine session, carrying the display name the topic title's name part resolves to.
    case renamed(SessionKey, name: String)
    case archiveChanged(SessionKey, archived: Bool)
    /// A hook event the Telegram bridge turns into a reply, an echo, or a one-liner.
    case telegram(TelegramHook)
    case askHeld(SessionKey)
    case askEnded(SessionKey, id: UUID, AskEnd)
}

struct ScrollRequest: Equatable {
    let id: SessionCard.ID
    private let token = UUID()

    init(id: SessionCard.ID) { self.id = id }
}

@MainActor
final class SessionStore: ObservableObject {
    enum Route { case list, newSession }
    enum PendingAction: Equatable { case attach(Session.ID), kill(Session.ID), newSession }
    struct NewSessionDraft { var host = ""; var dir = "~"; var kind = NewSessionKind.claude }

    @Published private(set) var state: LoadState = .idle
    @Published var query = "" {
        didSet {
            guard query != oldValue else { return }
            if !ListScope.isBlank(query) { scope = .all }
            selection = filtered.first?.id
        }
    }
    @Published var selection: SessionCard.ID?
    @Published private(set) var scrollRequest: ScrollRequest?
    @Published private(set) var pendingAction: PendingAction?
    @Published var banner: String?
    @Published var theme = PanelTheme()
    @Published private(set) var grouping: Grouping
    @Published private(set) var names: DisplayNames
    @Published private(set) var renaming: RenameTarget?
    @Published var renameDraft = ""
    @Published var route: Route = .list
    @Published var pendingKill: Session?
    @Published var draft = NewSessionDraft()
    @Published private(set) var live = SessionTable()
    @Published private(set) var held: [SessionKey: HeldAsk] = [:]
    @Published private(set) var agents: [String: LocalAgent] = [:]
    @Published var tunnels: [String: TunnelPhase] = [:]
    @Published private(set) var usage: [String: HostUsage] = [:]
    /// OmniRoute's last answer for This Machine. Nil until a fetch answers, and again once the key is removed.
    @Published private(set) var routerReport: RouterReport?
    @Published private(set) var accountLabels: AccountLabels
    @Published private(set) var accountPins: AccountPins
    /// The account list popover on the This Machine header.
    @Published var showingAccounts = false
    @Published private(set) var archived: Set<SessionKey> = []
    @Published private(set) var expanded: Set<SessionCard.ID> = []
    @Published private(set) var scope = ListScope.all
    /// The clock compaction reads. The refresh timer advances it, so a card crossing the threshold compacts while the panel is open.
    @Published var now = Date()

    var onCommand: (PanelCommand) -> Void = { _ in }
    var onAttention: (AttentionEvent) -> Void = { _ in }
    let changeFeed = PassthroughSubject<SessionChange, Never>()
    private(set) var refreshTask: Task<Void, Never>?

    private let engine: Engine
    private let defaults: UserDefaults?
    private var refreshQueued = false
    private var timer: Timer?
    private var panelVisible = false
    var answerFieldFocused = false
    private var answeredAt: [SessionKey: Date] = [:]
    static let openGrace: TimeInterval = 0.6

    init(engine: Engine = .resolve(), defaults: UserDefaults? = nil) {
        self.engine = engine
        self.defaults = defaults
        grouping = defaults.map { Grouping(defaults: $0) } ?? .host
        names = defaults.map { DisplayNames(defaults: $0) } ?? DisplayNames()
        accountLabels = defaults.map { AccountLabels(defaults: $0) } ?? AccountLabels()
        accountPins = defaults.map { AccountPins(defaults: $0) } ?? AccountPins()
    }

    var snapshot: Snapshot? { state.snapshot }

    var cards: [SessionCard] {
        let labels = Dictionary(snapshot?.hosts.map { ($0.key, $0.label) } ?? [], uniquingKeysWith: { first, _ in first })
        return live.rows(snapshot: snapshot)
            .map { SessionCard(row: $0, hostLabels: labels, agents: agents, held: held, names: names) }
            .filter { $0.sessionKey.map { !archived.contains($0) } ?? true }
    }

    var archivedCount: Int { archived.count }

    /// Hides the card until the session has new activity. A card holding a permission or question stays, because Claude is blocked on it.
    func archive(_ key: SessionKey) {
        guard live.records[key] != nil, held[key] == nil, archived.insert(key).inserted else { return }
        AppLog.write("archive \(key.host) \(key.sessionId.prefix(8))")
        reconcileSelection()
        changeFeed.send(.archived)
        if key.host != SessionKey.local { changeFeed.send(.archiveChanged(key, archived: true)) }
    }

    func unarchiveAll() {
        guard !archived.isEmpty else { return }
        let cleared = archived
        for key in cleared { AppLog.write("unarchive \(key.host) \(key.sessionId.prefix(8)) all") }
        archived = []
        changeFeed.send(.archived)
        for key in cleared where key.host != SessionKey.local {
            changeFeed.send(.archiveChanged(key, archived: false))
        }
    }

    private func unarchive(_ key: SessionKey, reason: String) {
        guard archived.remove(key) != nil else { return }
        AppLog.write("unarchive \(key.host) \(key.sessionId.prefix(8)) \(reason)")
        changeFeed.send(.archived)
        if key.host != SessionKey.local { changeFeed.send(.archiveChanged(key, archived: false)) }
    }

    private func dropArchivedGone() {
        for key in archived where live.records[key] == nil { unarchive(key, reason: "gone") }
    }

    func apply(_ request: HookRequest) {
        let key = SessionKey(request)
        switch request.event.kind {
        case .userPromptSubmit(let prompt) where PromptText.isUserPrompt(prompt): unarchive(key, reason: "prompt")
        case .permissionRequest: unarchive(key, reason: "permission")
        case .sessionStart: unarchive(key, reason: "started")
        default: break
        }
        let before = live.records[key]?.work
        let change = live.apply(request)
        if let after = live.records[key]?.work { logWork(key, before, after) }
        releaseStale()
        log(change)
        if let change {
            if change.finishes { onAttention(.raised(.finished, change.key)) }
            if change.new.isFailed, !change.old.isFailed { onAttention(.raised(.failed, change.key)) }
        }
        if let hook = telegramHook(key, request, change) { changeFeed.send(.telegram(hook)) }
        changeFeed.send(.live)
    }

    /// Only this Local Machine's sessions reach the Local Machine bot. A Remote Machine session is the Remote Machine bridge's to post.
    private func telegramHook(_ key: SessionKey, _ request: HookRequest, _ change: PhaseChange?) -> TelegramHook? {
        guard key.host == SessionKey.local else { return nil }
        // The subagent list is the one place an agent-scoped event reaches Telegram, and only its two
        // lifecycle events; a tool call inside the subagent stays out.
        switch request.event.kind {
        case .subagentStart(let agent):
            return .agentStart(key, agentId: agent.id, type: agent.type,
                               sessionTranscript: request.event.transcriptPath)
        case .subagentStop(let agent):
            return .agentStop(key, agentId: agent.id, type: agent.type,
                              transcript: request.event.agentTranscript,
                              sessionTranscript: request.event.transcriptPath)
        case .preToolUse(let call) where request.event.agent == nil && call.name == "Agent":
            return .agentCall(key, type: Self.agentField(call, "subagent_type") ?? "agent",
                              description: Self.agentField(call, "description"))
        default:
            break
        }
        guard request.event.agent == nil else { return nil }
        switch request.event.kind {
        case .stop(let message):
            // The reply ignores the panel's Finished rule. A turn that leaves background work running, or a
            // system turn, still ends with text the owner reads. A repeated Stop at done changes no phase.
            guard change?.new.isDone == true, let message,
                  !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return .reply(key, text: message)
        case .userPromptSubmit(let prompt):
            guard let shown = PromptText.display(prompt) else { return .systemTurn(key) }
            return .prompt(key, text: shown, raw: prompt)
        case .notification(_, let type):
            return .notification(key, type: type)
        case .stopFailure(let error):
            return .failure(key, kind: error ?? "unknown")
        case .preCompact where change != nil:
            return .compacting(key, started: true)
        case .postCompact where change != nil:
            return .compacting(key, started: false)
        default:
            return nil
        }
    }

    private static func agentField(_ call: ToolCall, _ name: String) -> String? {
        guard case .object(let input) = call.input, case .string(let text)? = input[name], !text.isEmpty
        else { return nil }
        return text
    }

    func applyStatusline(_ post: StatuslinePost) {
        if let usage = post.usage { applyUsage(usage, host: post.host) }
        if let meta = post.meta, live.applyMeta(meta, host: post.host) { changeFeed.send(.live) }
    }

    func applyUsage(_ new: HostUsage, host: String) {
        let old = usage[host]
        if let old, old.receivedAt > new.receivedAt { return }
        usage[host] = new
        if old?.summary != new.summary { AppLog.write("usage \(host) \(new.summary)") }
    }

    func applyRouterReport(_ new: RouterReport?) {
        routerReport = new
        if new == nil { showingAccounts = false }
    }

    var usageBoard: UsageBoard? {
        routerReport.map { UsageBoard(report: $0, labels: accountLabels, pins: accountPins, now: now) }
    }

    func pinAccount(_ id: String, _ pinned: Bool) {
        accountPins.set(id, pinned: pinned)
        if let defaults { accountPins.save(to: defaults) }
    }

    func renameAccount(_ id: String, to name: String) {
        accountLabels.rename(id, to: name)
        if let defaults { accountLabels.save(to: defaults) }
    }

    /// Counts only. Task subjects, subagent descriptions and commands stay out of the log.
    private func logWork(_ key: SessionKey, _ before: SessionWork?, _ after: SessionWork) {
        let was = [before?.tasks.count ?? 0, before?.subagents.count ?? 0, before?.runningSubagents ?? 0]
        let now = [after.tasks.count, after.subagents.count, after.runningSubagents]
        guard was != now else { return }
        AppLog.write("work \(key.host) \(key.sessionId.prefix(8)) tasks=\(now[0]) subagents=\(now[1]) running=\(now[2])")
    }

    private func log(_ change: PhaseChange?) {
        guard let change else { return }
        AppLog.write("session \(change.key.host) \(change.key.sessionId.prefix(8)) \(change.old.label) -> \(change.new.label)")
    }

    /// A permission, plan, or question from a Remote Machine tmux pane returns at once with no decision, so Vibe Island and the
    /// terminal answer as if VibeJump were absent. The panel answers it with keys in the pane, as the Remote Machine's Telegram bot
    /// does, so both take the pane's lock and one answer lands (D8).
    func reply(to request: HookRequest) async -> HookReply {
        guard case .permissionRequest(let tool, _) = request.event.kind else { return .empty }
        let key = SessionKey(request)
        guard let prompt = live.records[key]?.phase.prompt(for: tool) else { return .empty }
        let id = UUID()
        if case .pane(let host, let pane)? = SessionPlace(source: request.source) {
            hold(key, HeldAsk(id: id, tool: tool, prompt: prompt, at: request.receivedAt, channel: .pane(host: host, pane: pane)))
            return .empty
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                hold(key, HeldAsk(id: id, tool: tool, prompt: prompt, at: request.receivedAt, channel: .hook(continuation)))
            }
        } onCancel: {
            Task { @MainActor in self.release(key, id: id, reason: "peer closed", outcome: .dismissed, end: .terminal) }
        }
    }

    private func hold(_ key: SessionKey, _ ask: HeldAsk) {
        release(key, reason: "replaced", end: .replaced)
        held[key] = ask
        AppLog.write("ask hold \(key.host) \(key.sessionId.prefix(8)) \(ask.tool.name)\(ask.route == .pane ? " on the pane" : "")")
        changeFeed.send(.askHeld(key))
        onAttention(.raised(ask.prompt.isQuestion ? .question : .permission, key))
    }

    func answer(_ key: SessionKey, _ answer: PermissionAnswer, by source: AnswerSource = .vibejump) {
        guard let ask = held[key], case .permission(let prompt) = ask.prompt, ask.sending == nil, prompt.offers(answer, on: ask.route) else { return }
        answeredAt[key] = Date()
        switch ask.channel {
        case .hook:
            guard let reply = answer.hookReply(suggestions: prompt.suggestions) else { return }
            release(key, reply, reason: "answered \(answer.rawValue)", outcome: answer.outcome(on: .hook),
                    end: .answered(by: source, label: answer.label(on: .hook)))
        case .pane(let host, let pane):
            held[key]?.sending = .answer(answer)
            AppLog.write("ask send \(key.host) \(key.sessionId.prefix(8)) \(ask.tool.name) \(answer.rawValue) to \(pane)")
            Task {
                let result: Result<PaneAnswer, Error>
                do { result = .success(try await engine.answer(host: host, pane: pane, answer, expect: prompt.expect)) } catch { result = .failure(error) }
                sent(result, for: key, ask: ask.id, headline: "Couldn't answer \(answer.label(on: .pane)) on \(names.host(host) ?? host)",
                     logged: "answered \(answer.rawValue) on the pane", outcome: answer.outcome(on: .pane),
                     end: .answered(by: source, label: answer.label(on: .pane)))
            }
        }
    }

    private func sent(_ result: Result<PaneAnswer, Error>, for key: SessionKey, ask id: UUID, headline: String, logged: String,
                      outcome: AskOutcome, end: AskEnd) {
        guard held[key]?.id == id else { return }
        switch result {
        case .success(.sent(cleared: true)):
            answeredAt[key] = Date()
            release(key, reason: logged, outcome: outcome, end: end)
        case .success(.sent(cleared: false)):
            held[key]?.sending = nil
            report(headline, EngineError.rejected("The key was sent, but Claude still shows the prompt."))
        case .success(.refused(let reason, dialogShown: false)):
            release(key, reason: "no dialog on the pane", outcome: .dismissed, end: .gone)
            report(headline, EngineError.rejected(reason))
        case .success(.refused(let reason, dialogShown: true)):
            held[key]?.sending = nil
            report(headline, EngineError.rejected(reason))
        case .failure(let error):
            held[key]?.sending = nil
            report(headline, error)
        }
    }

    /// A plan is answered through its held hook only. A Remote Machine pane's dialog has no key VibeJump has measured, so nothing is sent there.
    func answer(_ key: SessionKey, plan answer: PlanAnswer) {
        guard let ask = held[key], case .plan(let prompt) = ask.prompt, case .hook = ask.channel,
              let reply = prompt.hookReply(answer) else { return }
        answeredAt[key] = Date()
        release(key, reply, reason: "answered plan \(answer.logLabel)", outcome: answer.outcome,
                end: .answered(by: .vibejump, label: nil))
    }

    /// The end carries no label: each Telegram question message writes its own question's answer. On a Remote Machine pane the
    /// choices go to answer.py's key script, which keys only a dialog that shows these questions untouched.
    func answer(_ key: SessionKey, choices: [QuestionChoice], by source: AnswerSource = .vibejump) {
        guard let pending = held[key], case .question(let ask) = pending.prompt, pending.sending == nil,
              let reply = ask.reply(choices: choices) else { return }
        guard case .pane(let host, let pane) = pending.channel else {
            answeredAt[key] = Date()
            release(key, reply, reason: "answered question", outcome: .allowed, end: .answered(by: source, label: nil))
            return
        }
        let headline = "Couldn't answer the question on \(names.host(host) ?? host)"
        guard let request = ask.paneRequest(choices: choices) else {
            report(headline, EngineError.rejected(QuestionAsk.paneTextRule))
            return
        }
        answeredAt[key] = Date()
        held[key]?.sending = .choices
        AppLog.write("ask send \(key.host) \(key.sessionId.prefix(8)) questions=\(choices.count) to \(pane)")
        Task {
            let result: Result<PaneAnswer, Error>
            do { result = .success(try await engine.answerQuestion(host: host, pane: pane, request: request)) } catch { result = .failure(error) }
            sent(result, for: key, ask: pending.id, headline: headline, logged: "answered question on the pane", outcome: .allowed,
                 end: .answered(by: source, label: nil))
        }
    }

    private func release(_ key: SessionKey, id: UUID? = nil, _ reply: HookReply = .empty, reason: String, outcome: AskOutcome? = nil,
                         end: AskEnd) {
        guard let ask = held[key], id == nil || ask.id == id else { return }
        held[key] = nil
        AppLog.write("ask release \(key.host) \(key.sessionId.prefix(8)) \(ask.tool.name) \(reason)")
        if let outcome { log(live.resolve(key, tool: ask.tool, outcome)) }
        if case .hook(let continuation) = ask.channel { continuation.resume(returning: reply) }
        if held.isEmpty { onAttention(.emptied) }
        changeFeed.send(.askEnded(key, id: ask.id, end))
    }

    private func releaseStale() {
        for (key, ask) in held {
            switch live.records[key]?.phase {
            case let phase? where phase.prompt(for: ask.tool) != nil: continue
            case .needsPermission?, .answeringQuestion?: release(key, reason: "replaced", end: .replaced)
            case nil: release(key, reason: "session gone", end: .gone)
            default: release(key, reason: "phase changed", end: .terminal)
            }
        }
    }

    nonisolated static func processAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno != ESRCH }

    private var orderedCards: [SessionCard] {
        Compaction.order(scope.apply(to: cards, query: query), now: now)
    }

    var groups: [HostGroup] {
        HostGroup.build(
            hosts: snapshot?.hosts.filter(\.connect) ?? [],
            cards: orderedCards,
            includeEmpty: ListScope.isBlank(query) && !focusActive,
            tunnels: tunnels,
            usage: usage,
            accounts: usageBoard,
            names: names
        )
    }

    var sections: [PanelSection] {
        switch grouping {
        case .host:
            return groups.map { PanelSection(key: $0.key, label: $0.label, cards: $0.cards, host: $0) }
        case .project:
            return projectSections
        }
    }

    /// Named projects alphabetically, case-insensitive, then the cards with no project.
    private var projectSections: [PanelSection] {
        let byProject = Dictionary(grouping: orderedCards, by: \.project)
        let named = byProject.keys.filter { !$0.isEmpty }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return (byProject[""] == nil ? named : named + [""]).map {
            PanelSection(key: $0, label: $0.isEmpty ? "No project" : $0, cards: byProject[$0] ?? [], host: nil)
        }
    }

    var filtered: [SessionCard] { sections.flatMap(\.cards) }

    func setGrouping(_ new: Grouping) {
        guard new != grouping else { return }
        grouping = new
        cancelRename()
        if let defaults { new.save(to: defaults) }
    }

    func resetNames() {
        names = DisplayNames()
        saveNames()
        cancelRename()
        changeFeed.send(.names)
    }

    func beginRename(_ target: RenameTarget) {
        renaming = target
        renameDraft = switch target {
        case .session(let key): names.session(key) ?? ""
        case .host(let key): names.host(key) ?? ""
        }
        answerFieldFocused = true
    }

    func commitRename() {
        guard let target = renaming else { return }
        names.rename(renameDraft, for: target)
        saveNames()
        cancelRename()
        changeFeed.send(.names)
        notifyRename(target)
    }

    func clearName(_ target: RenameTarget) {
        names.rename("", for: target)
        saveNames()
        changeFeed.send(.names)
        notifyRename(target)
    }

    func cancelRename() {
        renaming = nil
        renameDraft = ""
        answerFieldFocused = false
    }

    private func notifyRename(_ target: RenameTarget) {
        guard case .session(let nameKey) = target,
              let key = sessionKey(forNameKey: nameKey),
              live.records[key] != nil else { return }
        changeFeed.send(.renamed(key, name: names.session(nameKey) ?? ""))
    }

    private func sessionKey(forNameKey raw: String) -> SessionKey? {
        switch NameKey.parse(raw) {
        case .hook(let host, let sessionId):
            guard host != SessionKey.local else { return nil }
            return SessionKey(host: host, sessionId: sessionId)
        case .pane(let host, let session):
            guard host != SessionKey.local,
                  let polled = snapshot?.sessions.first(where: { $0.host == host && $0.session == session })
            else { return nil }
            let place = SessionPlace.pane(host: host, pane: polled.pane)
            return live.records.values.first { $0.place == place }?.key
        case nil:
            return nil
        }
    }

    func renameSession(_ key: SessionKey, to name: String) {
        names.rename(name, for: .session(NameKey.hook(host: key.host, sessionId: key.sessionId)))
        saveNames()
        changeFeed.send(.names)
    }

    private func saveNames() {
        if let defaults { names.save(to: defaults) }
    }

    var focusActive: Bool { scope.isFocusing(cards: cards, query: query) }

    var hiddenCount: Int { scope.hiddenCount(cards: cards, query: query) }

    func showAll() { scope = .all }

    func isCompact(_ card: SessionCard) -> Bool {
        Compaction.isCompact(card, now: now, selected: selection == card.id, expanded: expanded.contains(card.id))
    }

    var reachableHosts: [HostInfo] { snapshot?.hosts.filter { $0.reachable && $0.connect } ?? [] }

    var selectedCard: SessionCard? {
        guard let selection else { return nil }
        return filtered.first { $0.id == selection }
    }

    func cwdSuggestions(for host: String) -> [String] {
        var seen = Set<String>()
        return (snapshot?.sessions ?? [])
            .filter { $0.host == host && !$0.cwd.isEmpty }
            .map(\.cwd)
            .filter { seen.insert($0).inserted }
    }

    func start() {
        reschedule()
        refresh()
    }

    func setPanelVisible(_ visible: Bool) {
        panelVisible = visible
        if !visible { expanded = [] }
        reschedule()
        if visible { refresh() }
    }

    /// Expanding shows a done card's full reply. It is independent of the selection, so moving or clicking never opens a reply.
    func toggleExpanded(_ id: SessionCard.ID) {
        if expanded.remove(id) == nil { expanded.insert(id) }
    }

    func presentAttention(_ key: SessionKey, done: Bool) {
        scope = .focused([key])
        select(key, expand: done)
    }

    func select(_ key: SessionKey, expand: Bool = false) {
        if expand { scope = scope.joining(key) }
        guard let id = filtered.first(where: { $0.sessionKey == key })?.id else { return }
        selection = id
        if expand { expanded = [id] }
        scrollRequest = ScrollRequest(id: id)
    }

    func resetForOpen() {
        now = Date()
        cancelRename()
        route = .list
        pendingKill = nil
        banner = nil
        scope = .all
        query = ""
        selection = filtered.first?.id
        scrollRequest = nil
        expanded = []
        showingAccounts = false
    }

    func refresh() {
        if refreshTask != nil {
            refreshQueued = true
            return
        }
        state = .loading(previous: snapshot)
        refreshTask = Task {
            let previous = snapshot
            let polledAt = Date()
            async let listed = fetchAgents()
            do {
                let fresh = try await engine.list()
                live.prune(snapshot: fresh, polledAt: polledAt)
                state = .loaded(fresh)
            } catch {
                let message = error.localizedDescription
                AppLog.write("list failed: \(message)")
                state = .failed(message: message, previous: previous)
            }
            let dropped = live.dropDead(isAlive: Self.processAlive)
            for key in dropped {
                AppLog.write("session \(key.host) \(key.sessionId.prefix(8)) dropped, process gone")
            }
            dropArchivedGone()
            releaseStale()
            if let fetched = await listed, fetched != agents {
                agents = fetched
                changeFeed.send(.live)
            }
            reconcileSelection()
            if !dropped.isEmpty { changeFeed.send(.dropped(dropped)) }
            changeFeed.send(.live)
            refreshTask = nil
            if refreshQueued {
                refreshQueued = false
                refresh()
            }
        }
    }

    private func fetchAgents() async -> [String: LocalAgent]? {
        do {
            let list = try await engine.localAgents()
            return Dictionary(list.map { ($0.sessionId, $0) }, uniquingKeysWith: { first, _ in first })
        } catch {
            AppLog.write("local agents failed: \(error.localizedDescription)")
            return nil
        }
    }

    private func reschedule() {
        timer?.invalidate()
        let interval: TimeInterval = panelVisible ? 5 : 60
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.now = Date()
                self?.refresh()
            }
        }
    }

    private func reconcileSelection() {
        let ids = filtered.map(\.id)
        if let selection, ids.contains(selection) { return }
        selection = ids.first
    }

    func moveSelection(_ delta: Int) {
        let ids = filtered.map(\.id)
        guard !ids.isEmpty else { return }
        let current = selection.flatMap { ids.firstIndex(of: $0) } ?? (delta > 0 ? -1 : ids.count)
        selection = ids[min(max(current + delta, 0), ids.count - 1)]
    }

    func attachSelected() {
        if let card = selectedCard { open(card) }
    }

    func hotkeyContext(shown: Bool) -> HotkeyContext {
        let all = cards
        let asks = all.compactMap { card -> HotkeyContext.Ask? in
            guard let key = card.sessionKey, let ask = held[key] else { return nil }
            return HotkeyContext.Ask(key: key, card: card.id, isPermission: ask.prompt.isPermission, at: ask.at)
        }
        let selected: HotkeyContext.Selected = switch (selectedCard?.sessionKey, selectedCard?.heldPrompt) {
        case (let key?, .permission?): .permission(key)
        case (_, .question?): .question
        default: .nothing
        }
        return HotkeyContext(shown: shown, selected: selected, asks: asks,
                             done: all.filter { $0.status == .done }.map { HotkeyContext.Done(card: $0.id, at: $0.since) })
    }

    /// Opens the card as Return would. False when the card is gone or has nothing to open.
    func jump(to id: SessionCard.ID) -> Bool {
        guard let card = cards.first(where: { $0.id == id }) else { return false }
        if case .none = card.target { return false }
        open(card)
        return true
    }

    func selectCard(_ id: SessionCard.ID) {
        guard filtered.contains(where: { $0.id == id }) else { return }
        selection = id
        scrollRequest = ScrollRequest(id: id)
    }

    func open(_ card: SessionCard) {
        guard pendingAction == nil else { return }
        if let key = card.sessionKey, let answered = answeredAt[key], Date().timeIntervalSince(answered) < Self.openGrace { return }
        let jump: () async throws -> Void
        switch card.target {
        case .pane(let session):
            jump = { [engine] in try await engine.attach(host: session.host, session: session.session, pane: session.pane) }
        case .iterm(let id):
            jump = { [engine] in try await engine.focusITerm(id: id) }
        case .background(let id, let name):
            jump = { [engine] in try await engine.attachBackground(id: id, name: name) }
        case .none:
            return
        }
        banner = nil
        pendingAction = .attach(card.id)
        Task {
            defer { pendingAction = nil }
            do {
                try await jump()
                onCommand(.closePanel)
            } catch {
                report("Couldn't open \(card.title(grouping))", error)
            }
        }
    }

    func requestKill(_ session: Session) {
        guard pendingAction == nil else { return }
        pendingKill = session
    }

    func requestKillSelected() {
        if let session = selectedCard?.session { requestKill(session) }
    }

    func cancelKill() { pendingKill = nil }

    func confirmKill() {
        guard let session = pendingKill, pendingAction == nil else { return }
        pendingKill = nil
        banner = nil
        pendingAction = .kill(session.id)
        Task {
            defer { pendingAction = nil }
            do {
                try await engine.kill(host: session.host, pane: session.pane)
                refresh()
            } catch {
                report("Couldn't end \(session.name)", error)
            }
        }
    }

    func openNewSession() {
        let hosts = reachableHosts
        if let preferred = selectedCard?.host, hosts.contains(where: { $0.key == preferred }) {
            draft.host = preferred
        } else {
            draft.host = hosts.first?.key ?? ""
        }
        draft.dir = "~"
        draft.kind = .claude
        banner = nil
        route = .newSession
    }

    func closeNewSession() { route = .list }

    func submitNewSession() {
        let dir = draft.dir.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pendingAction == nil, !draft.host.isEmpty else { return }
        let host = draft.host
        let kind = draft.kind
        banner = nil
        pendingAction = .newSession
        Task {
            defer { pendingAction = nil }
            do {
                try await engine.newSession(host: host, dir: dir.isEmpty ? "~" : dir, kind: kind)
                route = .list
                onCommand(.closePanel)
                try? await Task.sleep(for: .seconds(3))
                refresh()
            } catch {
                report(kind == .claude ? "Couldn't start a session" : "Couldn't open a shell", error)
            }
        }
    }

    private func report(_ headline: String, _ error: Error) {
        AppLog.write("\(headline): \(error.localizedDescription)")
        banner = "\(headline). \(error.localizedDescription)"
    }
}
