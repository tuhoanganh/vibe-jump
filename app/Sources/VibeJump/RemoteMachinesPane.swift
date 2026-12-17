import AppKit
import SwiftUI

/// The words a machine's row shows. Pure, so a table test covers every combination of tunnel
/// phase, `connect`, setup version, and bundled setup version.
enum RemoteMachineStatus {
    struct Line: Equatable {
        let status: SettingsStatus
        let text: String
    }

    /// A usage figure older than this is dropped. The Local Machine only learns a Remote Machine's usage from a statusLine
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
    let removing: Bool
    let removeFailure: String?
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
        var removing: Set<String> = []
        var removeFailures: [String: String] = [:]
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
        let removing = inputs.removing.contains(key)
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
                                overall: removing ? .busy : RemoteMachineStatus.overall(connect: connect, tunnel: tunnel, setup: setup),
                                busy: busy, removing: removing, removeFailure: inputs.removeFailures[key], setupVersion: version)
    }
}

extension SetupResult {
    /// The word after `VJ_SETUP_FAIL`.
    static func reason(of line: String) -> String {
        let prefix = "VJ_SETUP_FAIL "
        return line.hasPrefix(prefix) ? String(line.dropFirst(prefix.count)) : line
    }
}

/// The words a Test connection result shows. Pure, so a table test covers every reason the engine
/// reports. The host-key text never offers to skip the check.
enum RemoteHostSheetText {
    static func line(_ result: TestHostResult, key: String) -> (status: SettingsStatus, text: String) {
        guard result.ok else { return (.error, failure(result.reason ?? "engine", key: key)) }
        var sentences = ["Connection works."]
        var warning = false
        if let setup = result.setup {
            sentences.append("Set up, version \(setup).")
        } else {
            sentences.append("The machine is not set up yet.")
            warning = true
        }
        var missing: [String] = []
        if !result.tmux { missing.append("tmux") }
        if !result.python3 { missing.append("python3") }
        if !missing.isEmpty {
            sentences.append("\(listing(missing)) not installed.")
            warning = true
        }
        if result.dropped > 0 {
            sentences.append(result.dropped == 1 ? "1 SSH option is not passed to ssh." : "\(result.dropped) SSH options are not passed to ssh.")
        }
        return (warning ? .warning : .ok, sentences.joined(separator: " "))
    }

    static func failure(_ reason: String, key: String) -> String {
        switch reason {
        case "bad-host":
            return "That user or host is not valid. Check both, then test again."
        case "auth":
            return "Sign-in failed. Add your SSH key to that machine's ~/.ssh/authorized_keys, then test again."
        case "hostkey":
            return "This machine's host key is not trusted yet. Connect once in Terminal with ssh \(key) to accept it, then test again."
        case "unreachable":
            return "The machine did not answer. Check that it is on, that its address is right, and that sshd is running."
        case "timeout":
            return "The connection timed out. Check the network, then test again."
        case "no-engine":
            return "VibeJump's engine is missing, so the connection cannot be tested."
        case "engine":
            return "The connection test failed. Try again."
        default:
            guard reason.hasPrefix("exit-") else { return "The connection test failed." }
            return "The connection test failed (exit \(reason.dropFirst("exit-".count)))."
        }
    }

    private static func listing(_ items: [String]) -> String {
        switch items.count {
        case 1: return "\(items[0]) is"
        case 2: return "\(items[0]) and \(items[1]) are"
        default: return items.dropLast().joined(separator: ", ") + ", and \(items.last!) are"
        }
    }
}

/// What the Remote Machines pane reads and changes: the list, the setup runs, and the one-time
/// import. It never touches Telegram, so Disconnect leaves a machine's bridge running.
@MainActor
final class RemoteMachinesModel: ObservableObject {
    /// A Remove the engine could not finish. The pane shows the reason in the row and asks for a
    /// second confirm that names what stays on the machine.
    struct RemoveFailure: Equatable {
        let key: String
        let reason: String
    }

    @Published private(set) var hosts: [RemoteHost] = []
    @Published private(set) var loadError: String?
    @Published private(set) var busy: Set<String> = []
    @Published private(set) var removing: Set<String> = []
    @Published private(set) var removeFailures: [String: String] = [:]
    @Published private(set) var forgetCandidate: RemoveFailure?
    @Published private(set) var outcomes: [String: SetupResult] = [:]
    @Published private(set) var importNote: String?
    @Published private(set) var vibeIslandReadable = false
    private(set) var known: [String: Int] = [:]

    let store: RemoteHostStore
    private let engine: Engine
    private let source: VibeIslandSource?
    /// The token and Telegram machine list Remove forgets. A test instance without one cannot
    /// complete a removal, so the pane keeps Remove disabled.
    let telegram: TelegramSettings?
    private let refresh: () -> Void

    init(store: RemoteHostStore, engine: Engine, source: VibeIslandSource?, refresh: @escaping () -> Void,
         telegram: TelegramSettings? = nil) {
        self.store = store
        self.engine = engine
        self.source = source
        self.refresh = refresh
        self.telegram = telegram
    }

    var canRemove: Bool { telegram != nil }

    func reload() {
        do {
            hosts = try loadList()
            loadError = nil
        } catch {
            hosts = []
            loadError = "The machine list could not be read."
        }
        outcomes = outcomes.filter { busy.contains($0.key) }
        let listed = Set(hosts.map(\.key))
        removeFailures = removeFailures.filter { listed.contains($0.key) }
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

    func testHost(user: String, host: String, sshOptions: String) async -> TestHostResult {
        await engine.testHost(user: user, host: host, sshOptions: sshOptions)
    }

    /// Adds one machine the sheet built. A key already in the file is refused by `store.save`, so
    /// two rows can never share a tunnel or a Telegram token.
    func add(_ host: RemoteHost) throws {
        var list = try loadList()
        guard !list.contains(where: { $0.key == host.key }) else { throw RemoteHostStoreError.duplicateKey(host.key) }
        list.append(host)
        try store.save(list)
        hosts = list
        loadError = nil
        refresh()
    }

    /// Changes only the options and the connect flag. The key is what the tunnel, the Telegram
    /// token, and topics share, so a new address is Remove then Add.
    func update(_ host: RemoteHost) throws {
        var list = try loadList()
        guard let index = list.firstIndex(where: { $0.key == host.key }) else { throw RemoteHostStoreError.duplicateKey(host.key) }
        list[index].sshOptions = host.sshOptions
        list[index].connect = host.connect
        try store.save(list)
        hosts = list
        loadError = nil
        refresh()
    }

    func setUp(_ key: String) async {
        guard !busy.contains(key), !removing.contains(key) else { return }
        busy.insert(key)
        outcomes[key] = nil
        let result = await engine.setup(host: key)
        busy.remove(key)
        outcomes[key] = result
        if result.ok, let version = result.version { known[key] = version }
        refresh()
    }

    /// Uninstalls VibeJump from the machine while the key is still listed, because the engine
    /// refuses an unknown host. Only a success forgets the key, its token, and its Telegram entry.
    func remove(_ key: String) async {
        guard !removing.contains(key), !busy.contains(key) else { return }
        removing.insert(key)
        removeFailures[key] = nil
        let result = await engine.uninstallRemote(host: key)
        removing.remove(key)
        guard result.ok else {
            let failure = RemoveFailure(key: key, reason: result.reason ?? "engine")
            removeFailures[key] = failure.reason
            forgetCandidate = failure
            return
        }
        forget(key)
    }

    /// The second confirm's Forget anyway. Nothing contacted the machine a second time.
    func forgetAnyway(_ key: String) {
        forget(key)
        forgetCandidate = nil
    }

    func dismissForget() { forgetCandidate = nil }

    private func forget(_ key: String) {
        telegram?.forgetRemoteHost(key)
        removeFailures[key] = nil
        do {
            var list = try loadList()
            list.removeAll { $0.key == key }
            try store.save(list)
            hosts = list
            loadError = nil
            refresh()
        } catch {
            loadError = "The machine list could not be saved."
        }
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
    var removing: Set<String> = []
    var removeFailures: [String: String] = [:]
}

/// The Add and Edit sheet's state: the fields, their validation, the Test connection result, and
/// the save. The engine and the store arrive as closures, so a test drives it without either.
@MainActor
final class RemoteHostEditor: ObservableObject, Identifiable {
    enum Mode: Equatable {
        case add
        case edit(RemoteHost)
    }

    typealias TestAction = (_ user: String, _ host: String, _ sshOptions: String) async -> TestHostResult
    typealias SaveAction = (RemoteHost) throws -> Void

    let id = UUID()
    let mode: Mode
    private let existing: Set<String>
    private let testAction: TestAction?
    private let saveAction: SaveAction

    @Published var user: String
    @Published var host: String
    @Published var connect: Bool
    @Published var fields: SSHOptions.Fields
    @Published private(set) var testing = false
    @Published private(set) var result: TestHostResult?
    @Published private(set) var saveError: String?
    /// Set by the first Add or Save, so an empty field starts explaining itself only then.
    @Published private(set) var attempted = false

    init(mode: Mode, existing: [RemoteHost], test: TestAction? = nil, result: TestHostResult? = nil,
         save: @escaping SaveAction) {
        self.mode = mode
        self.existing = Set(existing.map(\.key))
        self.testAction = test
        self.result = result
        self.saveAction = save
        switch mode {
        case .add:
            user = ""
            host = ""
            connect = true
            fields = SSHOptions.Fields()
        case .edit(let original):
            user = original.user
            host = original.host
            connect = original.connect
            fields = SSHOptions.split(original.sshOptions)
        }
    }

    var isEditing: Bool { if case .edit = mode { true } else { false } }
    var title: String { isEditing ? "Edit Machine" : "Add Machine" }
    var saveTitle: String { isEditing ? "Save" : "Add" }
    var key: String { "\(trimmedUser)@\(trimmedHost)" }

    var userError: String? {
        let value = trimmedUser
        if value.isEmpty { return attempted ? "Enter a user name." : nil }
        if case .failure = RemoteHost.validated(user: value, host: "example.test") {
            return "Use letters, digits, dots, dashes, and underscores."
        }
        return nil
    }

    var hostError: String? {
        if duplicate { return "Already in the list." }
        let value = trimmedHost
        if value.isEmpty { return attempted ? "Enter a host name or address." : nil }
        if case .failure = RemoteHost.validated(user: "user", host: value) {
            return "Use a name or IPv4 address with letters, digits, dots, and dashes."
        }
        return nil
    }

    var duplicate: Bool {
        guard case .add = mode, !trimmedUser.isEmpty, !trimmedHost.isEmpty else { return false }
        return existing.contains(key)
    }

    var canTest: Bool {
        guard !testing, !trimmedUser.isEmpty, !trimmedHost.isEmpty else { return false }
        guard case .success = RemoteHost.validated(user: trimmedUser, host: "example.test") else { return false }
        guard case .success = RemoteHost.validated(user: "user", host: trimmedHost) else { return false }
        return true
    }

    var canSave: Bool {
        !trimmedUser.isEmpty && !trimmedHost.isEmpty && userError == nil && hostError == nil
    }

    var droppedNote: String? {
        let count = SSHOptions.droppedTokens(SSHOptions.raw(port: fields.port, identity: fields.identity, other: fields.other))
        guard count > 0 else { return nil }
        return count == 1 ? "1 SSH option is not passed to ssh." : "\(count) SSH options are not passed to ssh."
    }

    /// Sends the fields before the allowlist, so the engine's `dropped` count says what it refused.
    func test() async {
        guard let testAction, canTest else { return }
        testing = true
        result = nil
        let options = SSHOptions.raw(port: fields.port, identity: fields.identity, other: fields.other)
        result = await testAction(trimmedUser, trimmedHost, options)
        testing = false
    }

    @discardableResult
    func save() -> Bool {
        attempted = true
        guard canSave, let remote = validatedHost() else { return false }
        do {
            try saveAction(remote)
            saveError = nil
            return true
        } catch RemoteHostStoreError.duplicateKey {
            saveError = "Already in the list."
            return false
        } catch {
            saveError = "The machine list could not be saved."
            return false
        }
    }

    private var trimmedUser: String { user.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func validatedHost() -> RemoteHost? {
        guard case .success(let remote) = RemoteHost.validated(
            user: trimmedUser, host: trimmedHost,
            sshOptions: SSHOptions.compose(port: fields.port, identity: fields.identity, other: fields.other),
            connect: connect) else { return nil }
        return remote
    }
}

/// The Add and Edit sheet. Add takes a user and host; Edit shows them as text because the key is
/// what the tunnel, the Telegram token, and topics share.
struct RemoteHostSheet: View {
    @ObservedObject var editor: RemoteHostEditor
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.three) {
            Text(editor.title).font(.system(size: SettingsMetrics.headerTitle, weight: .semibold))
            Form {
                Section { machineRows }
                Section { optionRows }
                Section {
                    SettingsRow(title: editor.isEditing ? "Connect" : "Connect after adding",
                                detail: "VibeJump keeps the tunnel up while this machine is connected.") {
                        Toggle("", isOn: $editor.connect).labelsHidden()
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(height: SettingsMetrics.sheetFormHeight)
            HStack(spacing: SettingsMetrics.actionGap) {
                SettingsAction(editor.testing ? "Testing…" : "Test Connection") {
                    Task { await editor.test() }
                }
                .disabled(!editor.canTest)
                if editor.testing { ProgressView().controlSize(.small) }
                Spacer(minLength: 0)
            }
            if let result = editor.result {
                let line = RemoteHostSheetText.line(result, key: editor.key)
                StatusLine(line.status, line.text)
            }
            if let saveError = editor.saveError { StatusLine(.error, saveError) }
            HStack(spacing: SettingsMetrics.actionGap) {
                Spacer(minLength: 0)
                Button("Cancel", action: dismiss).keyboardShortcut(.cancelAction)
                Button(editor.saveTitle) { if editor.save() { dismiss() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!editor.canSave)
            }
        }
        .padding(.horizontal, Space.three)
        .padding(.vertical, Space.three)
        .frame(width: SettingsMetrics.sheetWidth)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder private var machineRows: some View {
        if editor.isEditing {
            SettingsRow(title: "User") {
                Text(editor.user).font(TypeRole.body.font(scale: 1)).textSelection(.enabled)
            }
            SettingsRow(title: "Host") {
                Text(editor.host)
                    .font(.system(size: TypeRole.body.size, design: HostAddress.isLiteral(editor.host) ? .monospaced : .default))
                    .textSelection(.enabled)
            }
        } else {
            SettingsRow(title: "User", detail: editor.userError, detailColor: SettingsStatus.error.textColor) {
                TextField("User", text: $editor.user, prompt: Text("juniper"))
                    .labelsHidden().textFieldStyle(.roundedBorder).frame(width: SettingsMetrics.secretField)
            }
            SettingsRow(title: "Host", detail: editor.hostError, detailColor: SettingsStatus.error.textColor) {
                TextField("Host", text: $editor.host, prompt: Text("192.0.2.10"))
                    .labelsHidden().textFieldStyle(.roundedBorder).frame(width: SettingsMetrics.secretField)
            }
        }
    }

    @ViewBuilder private var optionRows: some View {
        SettingsRow(title: "Port", detail: "Leave empty for 22.") {
            TextField("Port", text: $editor.fields.port, prompt: Text("22"))
                .labelsHidden().textFieldStyle(.roundedBorder).frame(width: SettingsMetrics.portField)
        }
        SettingsRow(title: "Identity file") {
            HStack(spacing: Space.two) {
                TextField("Identity file", text: $editor.fields.identity, prompt: Text("~/.ssh/id_ed25519"))
                    .labelsHidden().textFieldStyle(.roundedBorder).frame(width: SettingsMetrics.secretField)
                SettingsAction("Choose…", action: chooseIdentity)
            }
        }
        SettingsRow(title: "Other SSH options",
                    detail: editor.droppedNote ?? "For example -o ServerAliveInterval=30.",
                    detailColor: editor.droppedNote == nil ? Ink.secondary : SettingsStatus.warning.textColor) {
            TextField("Other SSH options", text: $editor.fields.other, prompt: Text("-o ServerAliveInterval=30"))
                .labelsHidden().textFieldStyle(.roundedBorder).frame(width: SettingsMetrics.secretField)
        }
    }

    private func chooseIdentity() {
        let panel = NSOpenPanel()
        panel.title = "Choose an Identity File"
        panel.directoryURL = URL(fileURLWithPath: NSString(string: "~/.ssh").expandingTildeInPath, isDirectory: true)
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        editor.fields.identity = (url.path as NSString).abbreviatingWithTildeInPath
    }
}

struct RemoteMachinesPane: View {
    @ObservedObject var model: RemoteMachinesModel
    @ObservedObject var store: SessionStore
    var fixture: RemoteMachinesFixture?
    /// A render shows the sheet over the pane. The real window presents it as a sheet.
    var previewSheet: RemoteHostEditor?

    @State private var editor: RemoteHostEditor?
    @State private var now = Date()
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var inputs: RemoteMachineEntry.Inputs {
        if let fixture {
            return .init(snapshotHosts: fixture.snapshotHosts, remoteSetupVersion: fixture.remoteSetupVersion, tunnels: fixture.tunnels,
                         usage: fixture.usage, known: fixture.known, outcomes: model.outcomes, busy: model.busy,
                         removing: fixture.removing, removeFailures: fixture.removeFailures, now: fixture.now)
        }
        return .init(snapshotHosts: store.snapshot?.hosts ?? [], remoteSetupVersion: store.snapshot?.remoteSetupVersion,
                     tunnels: store.tunnels, usage: store.usage, known: model.known, outcomes: model.outcomes, busy: model.busy,
                     removing: model.removing, removeFailures: model.removeFailures, now: now)
    }

    /// The second confirm that follows a failed uninstall. The row keeps the reason after Keep.
    private var forgetPresented: Binding<Bool> {
        Binding(get: { model.forgetCandidate != nil }, set: { if !$0 { model.dismissForget() } })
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
                AddRow(title: "Add Machine…") { present(.add) }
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
        .sheet(item: $editor) { editor in
            RemoteHostSheet(editor: editor) { self.editor = nil }
        }
        .confirmationDialog("Forget it anyway?", isPresented: forgetPresented, titleVisibility: .visible,
                            presenting: model.forgetCandidate) { failure in
            Button("Forget anyway", role: .destructive) { model.forgetAnyway(failure.key) }
            Button("Keep", role: .cancel) { model.dismissForget() }
        } message: { failure in
            Text("\(failure.reason)\n\nVibeJump stays installed on that machine.")
        }
        .overlay {
            if let previewSheet { sheetPreview(previewSheet) }
        }
    }

    /// Add and Edit both open the sheet. The engine and the store arrive as closures, so the sheet
    /// stays testable without either.
    private func present(_ mode: RemoteHostEditor.Mode) {
        editor = RemoteHostEditor(mode: mode, existing: model.hosts,
                                  test: { user, host, options in await model.testHost(user: user, host: host, sshOptions: options) },
                                  save: { host in
                                      switch mode {
                                      case .add: try model.add(host)
                                      case .edit: try model.update(host)
                                      }
                                  })
    }

    private func sheetPreview(_ editor: RemoteHostEditor) -> some View {
        ZStack {
            Color.black.opacity(0.28)
            RemoteHostSheet(editor: editor, dismiss: {})
                .clipShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: Radius.card, style: .continuous).strokeBorder(Ink.separator)
                }
                .shadow(color: .black.opacity(0.3), radius: 24, y: 10)
                .padding(Space.three)
        }
        .ignoresSafeArea()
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
            if row.removing {
                StatusLine(.busy, "Removing VibeJump…")
            } else {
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
            }
            SettingsActions(leading: {
                SettingsAction(row.setupTitle) { Task { await model.setUp(row.key) } }
                    .disabled(row.busy || row.removing)
                    .accessibilityLabel("\(row.setupTitle) \(row.key)")
                if !row.fromFile {
                    SettingsAction(row.connect ? "Disconnect" : "Connect") { model.setConnect(row.key, !row.connect) }
                        .disabled(row.removing)
                        .accessibilityLabel("\(row.connect ? "Disconnect" : "Connect") \(row.key)")
                }
            }, trailing: {
                if row.fromFile {
                    Text("From ~/.config/vibe-jump/hosts").font(TypeRole.secondary.font(scale: 1)).foregroundStyle(Ink.secondary)
                } else {
                    SettingsAction("Edit") {
                        if let host = model.hosts.first(where: { $0.key == row.key }) { present(.edit(host)) }
                    }
                    .disabled(row.removing)
                    .accessibilityLabel("Edit \(row.key)")
                    SettingsAction("Remove", confirmation: .init(
                        title: "Remove \(row.key)?",
                        message: "VibeJump removes its hooks, shell and tmux blocks, and the Telegram bridge from that machine, then forgets it. Backups stay on the machine.",
                        button: "Remove")) { Task { await model.remove(row.key) } }
                        .disabled(!model.canRemove || row.removing)
                        .accessibilityLabel("Remove \(row.key)")
                }
            })
            if let failure = row.removeFailure {
                StatusLine(.error, "Remove failed: \(failure)")
            }
        }
        .padding(.vertical, Space.half)
        .accessibilityElement(children: .contain)
    }
}
