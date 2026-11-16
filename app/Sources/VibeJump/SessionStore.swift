import Foundation
import SwiftUI

enum PanelCommand {
    case closePanel, openSettings, quit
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
            selection = filtered.first?.id
        }
    }
    @Published var selection: Session.ID?
    @Published private(set) var pendingAction: PendingAction?
    @Published var banner: String?
    @Published var route: Route = .list
    @Published var pendingKill: Session?
    @Published var draft = NewSessionDraft()
    @Published private(set) var live = SessionTable()

    var onCommand: (PanelCommand) -> Void = { _ in }
    private(set) var refreshTask: Task<Void, Never>?

    private let engine: Engine
    private var refreshQueued = false
    private var timer: Timer?
    private var panelVisible = false

    init(engine: Engine = .resolve()) {
        self.engine = engine
    }

    var snapshot: Snapshot? { state.snapshot }

    var rows: [SessionRow] { live.rows(snapshot: snapshot) }

    func apply(_ request: HookRequest) {
        guard let change = live.apply(request) else { return }
        AppLog.write("session \(change.key.host) \(change.key.sessionId.prefix(8)) \(change.old.label) -> \(change.new.label)")
    }

    var groups: [HostGroup] {
        guard let snapshot else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        return HostGroup.build(
            hosts: snapshot.hosts,
            sessions: SessionFilter.apply(snapshot.sessions, query: query),
            includeEmpty: trimmed.isEmpty
        )
    }

    var filtered: [Session] { groups.flatMap(\.sessions) }

    var reachableHosts: [HostInfo] { snapshot?.hosts.filter(\.reachable) ?? [] }

    var selectedSession: Session? {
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
        reschedule()
        if visible { refresh() }
    }

    func resetForOpen() {
        route = .list
        pendingKill = nil
        banner = nil
        query = ""
        selection = filtered.first?.id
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
            do {
                let fresh = try await engine.list()
                live.prune(snapshot: fresh, polledAt: polledAt)
                state = .loaded(fresh)
            } catch {
                let message = error.localizedDescription
                AppLog.write("list failed: \(message)")
                state = .failed(message: message, previous: previous)
            }
            reconcileSelection()
            refreshTask = nil
            if refreshQueued {
                refreshQueued = false
                refresh()
            }
        }
    }

    private func reschedule() {
        timer?.invalidate()
        let interval: TimeInterval = panelVisible ? 5 : 60
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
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
        if let session = selectedSession { attach(session) }
    }

    func attach(_ session: Session) {
        guard pendingAction == nil else { return }
        banner = nil
        pendingAction = .attach(session.id)
        Task {
            defer { pendingAction = nil }
            do {
                try await engine.attach(host: session.host, session: session.session, pane: session.pane)
                onCommand(.closePanel)
            } catch {
                report("Couldn't attach \(session.name)", error)
            }
        }
    }

    func requestKill(_ session: Session) {
        guard pendingAction == nil else { return }
        pendingKill = session
    }

    func requestKillSelected() {
        if let session = selectedSession { requestKill(session) }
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
        if let preferred = selectedSession?.host, hosts.contains(where: { $0.key == preferred }) {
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
