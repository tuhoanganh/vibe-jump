import AppKit
import Foundation

extension SelfTest {
    static func checkNaming(_ engine: Engine) async {
        checkGroupingPersistence()
        checkNamesPersistence()
        checkNameKeys()
        await checkNamesOnStore(engine)
        await checkProjectGrouping(engine)
    }

    private static func suite(_ label: String) -> (name: String, defaults: UserDefaults) {
        let name = "local.vibejump.selftest.naming.\(label).\(UUID().uuidString)"
        return (name, UserDefaults(suiteName: name)!)
    }

    private static func checkGroupingPersistence() {
        let (name, defaults) = suite("group")
        defer { defaults.removePersistentDomain(forName: name) }

        check("grouping defaults to hosts and offers hosts or projects",
              Grouping(defaults: defaults) == .host && Grouping.allCases.map(\.label) == ["Host", "Project"])
        Grouping.project.save(to: defaults)
        check("the group-by setting round-trips as a raw string",
              Grouping(defaults: defaults) == .project && defaults.string(forKey: "group.by") == "project")
        defaults.set("team", forKey: "group.by")
        check("an unknown stored grouping falls back to hosts", Grouping(defaults: defaults) == .host)
    }

    private static func checkNamesPersistence() {
        let (name, defaults) = suite("names")
        defer { defaults.removePersistentDomain(forName: name) }

        var names = DisplayNames()
        check("a fresh set of names is empty", names.isEmpty)
        names.rename("  Release checklist\n", for: .session("pane|h|api"))
        names.rename("Build box", for: .host("h"))
        check("a rename trims its whitespace", names.session("pane|h|api") == "Release checklist" && names.host("h") == "Build box")
        check("a session name and a host name stay in their own tables", names.session("h") == nil && names.host("pane|h|api") == nil)
        names.save(to: defaults)
        check("display names round-trip through UserDefaults", DisplayNames(defaults: defaults) == names)
        check("display names store one dictionary each",
              defaults.dictionary(forKey: "names.sessions") as? [String: String] == ["pane|h|api": "Release checklist"]
              && defaults.dictionary(forKey: "names.hosts") as? [String: String] == ["h": "Build box"])
        names.rename("   ", for: .session("pane|h|api"))
        check("a blank name clears the session override", names.session("pane|h|api") == nil && names.host("h") == "Build box")

        let (blanksName, blanks) = suite("blank")
        defer { blanks.removePersistentDomain(forName: blanksName) }
        blanks.set(["pane|h|api": "  "], forKey: "names.sessions")
        blanks.set(["h": " Box "], forKey: "names.hosts")
        check("a stored blank name loads as no name and a stored name is trimmed",
              DisplayNames(defaults: blanks) == DisplayNames(sessions: [:], hosts: ["h": "Box"]))
        let (emptyName, empty) = suite("empty")
        defer { empty.removePersistentDomain(forName: emptyName) }
        check("missing stored names load empty", DisplayNames(defaults: empty) == DisplayNames())
    }

    private static func checkNameKeys() {
        func card(_ id: String, _ pane: String, session: String = "claude-api", names: DisplayNames = DisplayNames()) -> SessionCard? {
            let json = """
            {"id":"\(id)","host":"h","hostLabel":"box","session":"\(session)","name":"api","pane":"\(pane)","cwd":"/work/api"}
            """
            guard let decoded = try? JSONDecoder().decode(Session.self, from: Data(json.utf8)) else { return nil }
            return SessionCard(row: .polled(decoded, live: nil), hostLabels: [:], names: names)
        }
        guard let first = card("h|%1", "%1"), let second = card("h|%9", "%9") else {
            check("the name-key fixture decodes", false)
            return
        }
        check("a pane-backed name key names the host and tmux session", first.nameKey == "pane|h|claude-api", first.nameKey)
        check("the name key ignores the pane id", first.nameKey == second.nameKey && first.id != second.id,
              "\(first.nameKey) \(second.nameKey)")

        let live = LiveSession(key: SessionKey(host: SessionKey.local, sessionId: "abc-123"), place: nil, pid: nil,
                               cwd: "/work/api", transcriptPath: "", phase: .working, lastEventAt: Date())
        let hookCard = SessionCard(row: .hookOnly(live), hostLabels: [:])
        check("a hook-only name key names the host and Claude session id", hookCard.nameKey == "hook|local|abc-123", hookCard.nameKey)

        let names = DisplayNames(sessions: [NameKey.pane(host: "h", session: "claude-api"): "Deploy"], hosts: ["h": "Build box"])
        guard let named = card("h|%1", "%1", names: names) else { check("the named fixture decodes", false); return }
        check("a card reads its custom names by the stable key",
              named.customTitle == "Deploy" && named.hostLabel == "Build box" && named.title(.host) == "Deploy")
        check("without a custom name the project heads the title", first.title(.host) == "api" && first.title(.project) == "box · api",
              "\(first.title(.host)) / \(first.title(.project))")
    }

    private static func checkNamesOnStore(_ engine: Engine) async {
        let (suiteName, defaults) = suite("store")
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SessionStore(engine: engine, defaults: defaults)
        store.refresh()
        while let task = store.refreshTask { await task.value }
        store.resetForOpen()
        guard let card = store.cards.first(where: { $0.name == "my-project" }) else {
            check("the naming fixture has the my-project card", false)
            return
        }

        check("a fresh store groups by host with no custom names",
              store.grouping == .host && store.names.isEmpty && store.sections.map(\.key) == store.groups.map(\.key))
        check("the default title is the session name", card.title(.host) == "my-project", card.title(.host))
        check("the default header shows the engine's host label", store.groups.first { $0.key == card.host }?.label == "192.0.2.10")

        store.beginRename(.session(card.nameKey))
        check("opening a rename fills the field and owns the keyboard",
              store.renaming == .session(card.nameKey) && store.renameDraft.isEmpty && store.answerFieldFocused)
        store.renameDraft = " Release checklist "
        store.commitRename()
        check("a committed custom name replaces the title",
              store.cards.first { $0.id == card.id }?.title(.host) == "Release checklist")
        check("committing a rename releases the keyboard", store.renaming == nil && !store.answerFieldFocused)
        check("a rename persists to the app's defaults", DisplayNames(defaults: defaults).session(card.nameKey) == "Release checklist")
        store.query = "release"
        check("search matches a custom session name", store.filtered.map(\.id) == [card.id], "\(store.filtered.map(\.name))")
        store.query = ""

        store.beginRename(.host(card.host))
        check("opening a host rename starts from the default label", store.renameDraft.isEmpty)
        store.renameDraft = "Build box"
        store.commitRename()
        check("a custom host name replaces the header label", store.groups.first { $0.key == card.host }?.label == "Build box")
        check("a custom host name replaces the label on every card",
              store.cards.filter { $0.host == card.host }.allSatisfy { $0.hostLabel == "Build box" })
        store.query = "build box"
        check("search matches a custom host name", store.filtered.map(\.name) == ["my-project", "infra-2"], "\(store.filtered.map(\.name))")
        store.query = ""

        store.setGrouping(.project)
        check("project grouping puts the host where the project was",
              store.cards.first { $0.name == "infra-2" }?.title(.project) == "Build box · infra-2",
              store.cards.first { $0.name == "infra-2" }?.title(.project) ?? "nil")
        check("a custom session name wins in project grouping too",
              store.cards.first { $0.id == card.id }?.title(.project) == "Release checklist")
        check("a grouping change is saved", Grouping(defaults: defaults) == .project)
        store.setGrouping(.host)

        let reopened = SessionStore(engine: engine, defaults: defaults)
        check("a reopened store reads the saved grouping", reopened.grouping == .host)
        reopened.refresh()
        while let task = reopened.refreshTask { await task.value }
        check("a reopened store shows the saved custom names",
              reopened.cards.first { $0.id == card.id }?.title(.host) == "Release checklist"
              && reopened.groups.first { $0.key == card.host }?.label == "Build box")

        store.beginRename(.session(card.nameKey))
        check("opening a rename fills an existing custom name", store.renameDraft == "Release checklist")
        store.renameDraft = "   "
        store.commitRename()
        check("an empty rename clears the custom name",
              store.cards.first { $0.id == card.id }?.customTitle == nil
              && store.cards.first { $0.id == card.id }?.title(.host) == "my-project"
              && DisplayNames(defaults: defaults).session(card.nameKey) == nil)

        store.beginRename(.session(card.nameKey))
        store.renameDraft = "Deploy"
        store.commitRename()
        store.beginRename(.host(card.host))
        store.renameDraft = "Box"
        store.commitRename()
        store.resetNames()
        check("reset custom names clears every name and the stored copy",
              store.names.isEmpty && DisplayNames(defaults: defaults).isEmpty
              && store.cards.first { $0.id == card.id }?.title(.host) == "my-project")
        check("reset restores the host header", store.groups.first { $0.key == card.host }?.label == "192.0.2.10")
        check("renaming clears on empty and leaves the keyboard free", !store.answerFieldFocused)
    }

    private static func checkProjectGrouping(_ engine: Engine) async {
        let store = await loadedStore(engine)
        store.resetForOpen()
        store.setGrouping(.project)
        check("project grouping orders named projects alphabetically",
              store.sections.map(\.label) == ["infra", "long", "my-project"], "\(store.sections.map(\.label))")
        check("project grouping puts each card under its project",
              store.sections.map { $0.cards.map(\.name) } == [["infra-2"], ["a-very-long-session-name-that-should-truncate-in-the-middle-of-the-row"], ["my-project"]])
        check("keyboard order follows the project groups",
              store.filtered.map(\.name) == ["infra-2", "a-very-long-session-name-that-should-truncate-in-the-middle-of-the-row", "my-project"])

        store.apply(hook(.userPromptSubmit(prompt: "x"), session: "np", host: nil, pane: nil, iterm: nil, cwd: ""))
        check("a card with no project goes in a last group",
              store.sections.last?.label == "No project" && store.sections.last?.cards.compactMap { $0.sessionKey?.sessionId } == ["np"],
              "\(store.sections.map(\.label))")

        func ago(_ seconds: Double) -> Date { Date().addingTimeInterval(-seconds) }
        store.apply(hook(.userPromptSubmit(prompt: "live"), session: "live-a", host: nil, pane: nil, iterm: nil, cwd: "/w/shared", at: ago(5)))
        store.apply(hook(.stop(lastAssistantMessage: "done"), session: "old-b", host: nil, pane: nil, iterm: nil, cwd: "/w/shared", at: ago(7200)))
        check("a dormant card sinks within its project",
              store.sections.first { $0.key == "shared" }?.cards.compactMap { $0.sessionKey?.sessionId } == ["live-a", "old-b"],
              "\(store.sections.first { $0.key == "shared" }?.cards.compactMap { $0.sessionKey?.sessionId } ?? [])")

        store.presentAttention(SessionKey(host: SessionKey.local, sessionId: "live-a"), done: true)
        check("focus mode keeps project grouping",
              store.sections.map(\.label) == ["shared"] && store.filtered.compactMap { $0.sessionKey?.sessionId } == ["live-a"],
              "\(store.sections.map(\.label)) \(store.filtered.map(\.name))")
        store.showAll()
        check("leaving focus restores every project", store.sections.map(\.label) == ["infra", "long", "my-project", "shared", "No project"],
              "\(store.sections.map(\.label))")
    }

    static func renderNaming(prefix: String, engine: Engine) async {
        func write(_ store: SessionStore, _ name: String) async {
            for dark in [false, true] {
                guard let (data, size) = await PanelRender.png(of: store, dark: dark) else { continue }
                let file = "\(prefix)-\(name)\(dark ? "-dark" : "").png"
                try? data.write(to: URL(fileURLWithPath: file))
                print("wrote \(file) \(Int(size.width))x\(Int(size.height)) \(name)")
            }
        }

        let hostStore = await loadedStore(engine)
        hostStore.resetForOpen()
        hostStore.setGrouping(.host)
        await write(hostStore, "group-host")

        let projectStore = await loadedStore(engine)
        projectStore.resetForOpen()
        projectStore.setGrouping(.project)
        await write(projectStore, "group-project")

        let namedStore = await loadedStore(engine)
        namedStore.resetForOpen()
        namedStore.setGrouping(.host)
        if let card = namedStore.cards.first(where: { $0.name == "my-project" }) {
            namedStore.beginRename(.session(card.nameKey))
            namedStore.renameDraft = "Release checklist"
            namedStore.commitRename()
        }
        namedStore.beginRename(.host("dev@192.0.2.11"))
        namedStore.renameDraft = "Build box"
        namedStore.commitRename()
        await write(namedStore, "names")
    }
}
