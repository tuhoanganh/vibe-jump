import SwiftUI

/// The words a machine's row shows. Pure, so a table test covers every combination of tunnel
/// phase, `connect`, setup version, and bundled setup version.
enum RemoteMachineStatus {
    struct Line: Equatable {
        let status: SettingsStatus
        let text: String
    }

    /// A usage figure older than this is dropped. The Mac only learns a VM's usage from a statusLine
    /// post while a Claude session runs there, and the account is shared, so an hour-old number can
    /// already be wrong.
    static let usageStaleAfter: TimeInterval = 3600
    static let failingAfter = 3
    /// A reason longer than this is cut, so the retry time stays on screen.
    static let reasonLimit = 100

    static func tunnel(connect: Bool, phase: TunnelPhase?, now: Date) -> Line {
        guard connect else { return Line(status: .off, text: "Disconnected") }
        switch phase {
        case nil, .connecting?:
            return Line(status: .busy, text: "Connecting…")
        case .up(_, let since)?:
            return Line(status: .ok, text: "Connected for \(age(now.timeIntervalSince(since)))")
        case .down(let reason, let retryAt, let failures)?:
            let seconds = max(0, Int(retryAt.timeIntervalSince(now).rounded(.up)))
            let retry = seconds == 0 ? "Retrying now" : "Retrying in \(seconds) s"
            return Line(status: failures >= failingAfter ? .error : .warning, text: "Not connected. \(clean(reason)). \(retry)")
        }
    }

    /// `version` is the best known setup version. `answered` is whether the last poll reached the
    /// machine, which is the only time a missing version means "not set up".
    static func setup(version: Int?, current: Int?, answered: Bool) -> Line {
        guard let version else {
            return answered ? Line(status: .warning, text: "Not set up") : Line(status: .off, text: "Setup status unknown")
        }
        if let current, version < current { return Line(status: .warning, text: "Needs update, \(version) to \(current)") }
        return Line(status: .ok, text: "Set up, version \(version)")
    }

    static func usage(_ usage: HostUsage?, now: Date) -> String {
        guard let usage, now.timeIntervalSince(usage.receivedAt) <= usageStaleAfter else { return "Usage unknown" }
        let live = [usage.fiveHour, usage.sevenDay].compactMap { $0 }.filter { $0.resetsAt.map { $0 > now } ?? true }
        guard let used = live.map(\.percent).max() else { return "Usage unknown" }
        return "Usage \(used)% used"
    }

    /// The dot's color: nothing when disconnected, else the worse of the two lines.
    static func overall(connect: Bool, tunnel: Line, setup: Line) -> SettingsStatus {
        guard connect else { return .off }
        return rank(tunnel.status) >= rank(setup.status) ? tunnel.status : setup.status
    }

    private static func rank(_ status: SettingsStatus) -> Int {
        switch status {
        case .off: 0
        case .ok: 1
        case .busy: 2
        case .warning: 3
        case .error: 4
        }
    }

    private static func age(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        switch s {
        case ..<60: return "under 1 min"
        case ..<3600: return "\(s / 60) min"
        case ..<86400: return "\(s / 3600) h"
        default: return "\(s / 86400) d"
        }
    }

    private static func clean(_ reason: String) -> String {
        var text = reason.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        while text.hasSuffix(".") { text.removeLast() }
        return text.count > reasonLimit ? String(text.prefix(reasonLimit)) + "…" : text
    }
}

/// One host row, resolved from the list, the poll, the tunnels, and the usage.
struct RemoteMachineEntry: Identifiable, Equatable {
    let key: String
    let fromFile: Bool
    let connect: Bool
    let tunnel: RemoteMachineStatus.Line
    let setup: RemoteMachineStatus.Line
    let usage: String
    let overall: SettingsStatus
    let busy: Bool
    let setupVersion: Int?

    var id: String { key }
    var mono: Bool { HostAddress.isLiteral(String(key.split(separator: "@").last ?? "")) }
    var setupTitle: String { setupVersion == nil ? "Set up" : "Re-setup" }

    struct Inputs {
        var snapshotHosts: [HostInfo] = []
        var remoteSetupVersion: Int?
        var tunnels: [String: TunnelPhase] = [:]
        var usage: [String: HostUsage] = [:]
        var known: [String: Int] = [:]
        var outcomes: [String: SetupResult] = [:]
        var busy: Set<String> = []
        var now = Date()
    }

    /// The list's hosts first, then the hosts-file hosts the list does not hold.
    static func build(list: [RemoteHost], _ inputs: Inputs) -> [RemoteMachineEntry] {
        let listed = Set(list.map(\.key))
        let fromFile = inputs.snapshotHosts.filter { $0.source == "file" && !listed.contains($0.key) }.map(\.key)
        return list.map { row(key: $0.key, connect: $0.connect, fromFile: false, inputs) }
            + fromFile.map { row(key: $0, connect: true, fromFile: true, inputs) }
    }

    private static func row(key: String, connect: Bool, fromFile: Bool, _ inputs: Inputs) -> RemoteMachineEntry {
        let info = inputs.snapshotHosts.first { $0.key == key }
        let answered = connect && info?.reachable == true
        let outcome = inputs.outcomes[key]
        let polled = info?.setupVersion
        let version = (outcome?.ok == true ? outcome?.version : nil) ?? (answered ? polled : polled ?? inputs.known[key])
        let tunnel = RemoteMachineStatus.tunnel(connect: connect, phase: inputs.tunnels[key], now: inputs.now)
        let busy = inputs.busy.contains(key)
        let setup: RemoteMachineStatus.Line
        if busy {
            setup = .init(status: .busy, text: "Setting up…")
        } else if let outcome, !outcome.ok {
            setup = .init(status: .error, text: "Setup failed: \(SetupResult.reason(of: outcome.line))")
        } else {
            setup = RemoteMachineStatus.setup(version: version, current: inputs.remoteSetupVersion, answered: answered || outcome?.ok == true)
        }
        return RemoteMachineEntry(key: key, fromFile: fromFile, connect: connect, tunnel: tunnel, setup: setup,
                                usage: RemoteMachineStatus.usage(inputs.usage[key], now: inputs.now),
                                overall: RemoteMachineStatus.overall(connect: connect, tunnel: tunnel, setup: setup),
                                busy: busy, setupVersion: version)
    }
}

extension SetupResult {
    /// The word after `VJ_SETUP_FAIL`.
    static func reason(of line: String) -> String {
        let prefix = "VJ_SETUP_FAIL "
        return line.hasPrefix(prefix) ? String(line.dropFirst(prefix.count)) : line
    }
}

/// What the Remote Machines pane reads and changes: the list, the setup runs, and the one-time
/// import. It never touches Telegram, so Disconnect leaves a machine's bridge running.
@MainActor
final class RemoteMachinesModel: ObservableObject {
    @Published private(set) var hosts: [RemoteHost] = []
    @Published private(set) var loadError: String?
    @Published private(set) var busy: Set<String> = []
    @Published private(set) var outcomes: [String: SetupResult] = [:]
    @Published private(set) var importNote: String?
    @Published private(set) var vibeIslandReadable = false
    private(set) var known: [String: Int] = [:]

    let store: RemoteHostStore
    private let engine: Engine
    private let source: VibeIslandSource?
    private let refresh: () -> Void

    init(store: RemoteHostStore, engine: Engine, source: VibeIslandSource?, refresh: @escaping () -> Void) {
        self.store = store
        self.engine = engine
        self.source = source
        self.refresh = refresh
    }

    func reload() {
        do {
            hosts = try loadList()
            loadError = nil
        } catch {
            hosts = []
            loadError = "The machine list could not be read."
        }
        outcomes = outcomes.filter { busy.contains($0.key) }
        importNote = nil
        vibeIslandReadable = source?.snapshot().preference != nil
    }

    /// Remembers each answered machine's setup version, so a disconnected row can still show it.
    func note(_ snapshotHosts: [HostInfo]) {
        for host in snapshotHosts where host.connect && host.reachable {
            if let version = host.setupVersion { known[host.key] = version } else { known[host.key] = nil }
        }
    }

    func seedKnown(_ versions: [String: Int]) { known = versions }

    func setConnect(_ key: String, _ on: Bool) {
        do {
            var list = try loadList()
            guard let index = list.firstIndex(where: { $0.key == key }), list[index].connect != on else { return }
            list[index].connect = on
            try store.save(list)
            hosts = list
            loadError = nil
            refresh()
        } catch {
            loadError = "The machine list could not be saved."
        }
    }

    func setUp(_ key: String) async {
        guard !busy.contains(key) else { return }
        busy.insert(key)
        outcomes[key] = nil
        let result = await engine.setup(host: key)
        busy.remove(key)
        outcomes[key] = result
        if result.ok, let version = result.version { known[key] = version }
        refresh()
    }

    /// Adds the Vibe Island machines the list does not hold. Never changes or removes a listed one.
    @discardableResult
    func importAgain() -> Int? {
        guard let source else { return nil }
        do {
            var list = try loadList()
            let snapshot = source.snapshot()
            let found = VibeIslandImport.hosts(pref: snapshot.preference, tunnelTargets: snapshot.tunnelTargets)
            let listed = Set(list.map(\.key))
            let added = found.hosts.filter { !listed.contains($0.key) }
            if !added.isEmpty {
                list += added
                try store.save(list)
                refresh()
            }
            hosts = list
            loadError = nil
            importNote = added.isEmpty ? "No new machines to add." : "Added \(added.count) \(added.count == 1 ? "machine" : "machines")."
            AppLog.write("remotes import-again vibe-island added=\(added.count)")
            return added.count
        } catch {
            importNote = "The machine list could not be read, so nothing was added."
            return nil
        }
    }

    private func loadList() throws -> [RemoteHost] {
        store.exists ? try store.load() : []
    }
}

/// Fixed inputs for a render: a poll, tunnels, usage, and a clock. A real pane reads these from the store.
struct RemoteMachinesFixture {
    var snapshotHosts: [HostInfo]
    var remoteSetupVersion: Int?
    var tunnels: [String: TunnelPhase]
    var usage: [String: HostUsage]
    var known: [String: Int]
    var now: Date
}

struct RemoteMachinesPane: View {
    @ObservedObject var model: RemoteMachinesModel
    @ObservedObject var store: SessionStore
    var fixture: RemoteMachinesFixture?
    var onAdd: (() -> Void)?
    var onEdit: ((String) -> Void)?
    var onRemove: ((String) -> Void)?

    @State private var now = Date()
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var inputs: RemoteMachineEntry.Inputs {
        if let fixture {
            return .init(snapshotHosts: fixture.snapshotHosts, remoteSetupVersion: fixture.remoteSetupVersion, tunnels: fixture.tunnels,
                         usage: fixture.usage, known: fixture.known, outcomes: model.outcomes, busy: model.busy, now: fixture.now)
        }
        return .init(snapshotHosts: store.snapshot?.hosts ?? [], remoteSetupVersion: store.snapshot?.remoteSetupVersion,
                     tunnels: store.tunnels, usage: store.usage, known: model.known, outcomes: model.outcomes, busy: model.busy, now: now)
    }

    var body: some View {
        let rows = RemoteMachineEntry.build(list: model.hosts, inputs)
        Form {
            IntroCard(lead: "Follow and answer Claude sessions on your remote machines.",
                      detail: "Add a machine, set it up, then connect. VibeJump signs in with your SSH key.")
            Section("Machines") {
                if let error = model.loadError { StatusLine(.error, error) }
                ForEach(rows) { machine($0) }
                if rows.isEmpty, model.loadError == nil {
                    Text("No machines yet.").font(TypeRole.secondary.font(scale: 1)).foregroundStyle(Ink.secondary)
                }
                AddRow(title: "Add Machine…") { onAdd?() }
                    .disabled(onAdd == nil)
            }
            if model.vibeIslandReadable {
                DisclosureCard(title: "Vibe Island", symbol: "square.and.arrow.down") {
                    SettingsRow(title: "Import again from Vibe Island",
                                detail: "Adds machines set up in Vibe Island that are not in this list. Machines already listed stay as they are.") {
                        SettingsAction("Import") { model.importAgain() }
                    }
                    if let note = model.importNote { StatusLine(.ok, note) }
                }
            }
        }
        .onAppear {
            model.reload()
            model.note(store.snapshot?.hosts ?? [])
        }
        .onChange(of: store.snapshot?.generatedAt) { model.note(store.snapshot?.hosts ?? []) }
        .onReceive(tick) { if fixture == nil { now = $0 } }
    }

    private func tunnelLine(_ row: RemoteMachineEntry) -> some View {
        StatusLine(row.tunnel.status, row.tunnel.text).help(row.tunnel.text)
    }

    private func setupLine(_ row: RemoteMachineEntry) -> some View {
        StatusLine(row.setup.status, row.setup.text).lineLimit(1).fixedSize()
    }

    private func usageText(_ row: RemoteMachineEntry) -> some View {
        Text(row.usage).font(TypeRole.secondary.font(scale: 1)).foregroundStyle(Ink.secondary).lineLimit(1).fixedSize()
    }

    private func machine(_ row: RemoteMachineEntry) -> some View {
        VStack(alignment: .leading, spacing: Space.two) {
            HStack(spacing: Space.two) {
                Circle().fill(row.overall.color).frame(width: 8, height: 8).accessibilityHidden(true)
                Text(row.key)
                    .font(.system(size: TypeRole.title.size, weight: .semibold, design: row.mono ? .monospaced : .default))
                    .textSelection(.enabled)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Space.three) {
                    tunnelLine(row).lineLimit(1).fixedSize()
                    setupLine(row)
                    Spacer(minLength: 0)
                    usageText(row)
                }
                VStack(alignment: .leading, spacing: Space.half) {
                    tunnelLine(row).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: Space.three) {
                        setupLine(row)
                        Spacer(minLength: 0)
                        usageText(row)
                    }
                }
            }
            SettingsActions(leading: {
                SettingsAction(row.setupTitle) { Task { await model.setUp(row.key) } }
                    .disabled(row.busy)
                    .accessibilityLabel("\(row.setupTitle) \(row.key)")
                if !row.fromFile {
                    SettingsAction(row.connect ? "Disconnect" : "Connect") { model.setConnect(row.key, !row.connect) }
                        .accessibilityLabel("\(row.connect ? "Disconnect" : "Connect") \(row.key)")
                }
            }, trailing: {
                if row.fromFile {
                    Text("From ~/.config/vibe-jump/hosts").font(TypeRole.secondary.font(scale: 1)).foregroundStyle(Ink.secondary)
                } else {
                    SettingsAction("Edit") { onEdit?(row.key) }
                        .disabled(onEdit == nil)
                        .accessibilityLabel("Edit \(row.key)")
                    SettingsAction("Remove", confirmation: .init(
                        title: "Remove \(row.key)?",
                        message: "VibeJump removes its hooks, shell and tmux blocks, and the Telegram bridge from that machine, then forgets it. Backups stay on the machine.",
                        button: "Remove")) { onRemove?(row.key) }
                        .disabled(onRemove == nil)
                        .accessibilityLabel("Remove \(row.key)")
                }
            })
        }
        .padding(.vertical, Space.half)
        .accessibilityElement(children: .contain)
    }
}
