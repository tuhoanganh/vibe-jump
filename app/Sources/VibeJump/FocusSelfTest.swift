import Foundation

extension SelfTest {
    private static let focusDev = "dev@192.0.2.11"

    struct FocusFixture {
        let store: SessionStore
        let done: SessionKey
        let other: SessionKey
        let working: SessionKey
        let local: SessionKey
    }

    static func focusStore(_ engine: Engine, reply: String = "Done. The retry is in `fetchAll` and all 14 tests pass.") async -> FocusFixture {
        let store = await loadedStore(engine)
        func ago(_ seconds: Double) -> Date { Date().addingTimeInterval(-seconds) }
        store.apply(hook(.userPromptSubmit(prompt: "Add a retry to the sync job and update its tests."), session: "g1", pane: "%0", cwd: "/home/user/my-project", at: ago(300)))
        store.apply(hook(.stop(lastAssistantMessage: reply), session: "g1", pane: "%0", cwd: "/home/user/my-project", at: ago(20)))
        store.apply(hook(.stop(lastAssistantMessage: "Second reply."), session: "g2", pane: "%3", cwd: "/home/user/infra", at: ago(900)))
        store.apply(hook(.userPromptSubmit(prompt: "Rebuild the image"), session: "g3", host: focusDev, pane: "%1", cwd: "/srv/dev/long", at: ago(60)))
        store.apply(hook(.userPromptSubmit(prompt: "Fix the layout"), session: "g4", host: nil, pane: nil, iterm: "w0t1p0:0F0F0F0F-1111-2222-3333-444444444444", cwd: "/Users/user/code/site", at: ago(45)))
        store.resetForOpen()
        func key(_ id: String, _ host: String?) -> SessionKey { SessionKey(host: host ?? SessionKey.local, sessionId: id) }
        return FocusFixture(store: store, done: key("g1", remoteHost), other: key("g2", remoteHost), working: key("g3", focusDev), local: key("g4", nil))
    }

    static func checkFocus(_ engine: Engine) async {
        let fixture = await focusStore(engine)
        let store = fixture.store
        func shown() -> Set<SessionKey> { Set(store.filtered.compactMap(\.sessionKey)) }
        check("a fresh store shows every card, and none is hidden", store.hiddenCount == 0 && !store.focusActive && store.filtered.count == store.cards.count, "\(store.filtered.count) of \(store.cards.count)")
        let all = store.cards.count

        store.presentAttention(fixture.done, done: true)
        check("a done auto-open shows only the finished session", shown() == [fixture.done], "\(shown())")
        check("a done auto-open selects and expands the finished card", store.selection == store.filtered.first?.id && store.expanded == [store.filtered[0].id])
        check("hiddenCount is the cards the full list would show minus the shown ones", store.hiddenCount == all - 1, "\(store.hiddenCount) of \(all)")
        check("focus shows only hosts that have a shown card", store.groups.map(\.key) == [remoteHost] && store.groups.allSatisfy { !$0.cards.isEmpty }, "\(store.groups.map(\.key))")
        check("navigation covers only the shown cards", { store.moveSelection(1); store.moveSelection(1); return store.selection == store.filtered.last?.id && store.filtered.count == 1 }())

        store.select(fixture.other, expand: true)
        check("a later finish joins the focus and keeps the first session", shown() == [fixture.done, fixture.other] && store.hiddenCount == all - 2, "\(shown())")
        check("the later finish is selected and expanded alone", store.selection == store.filtered.first { $0.sessionKey == fixture.other }?.id && store.expanded.count == 1)

        store.archive(fixture.working)
        check("an archived card does not count as hidden", store.hiddenCount == all - 3 && store.archivedCount == 1, "\(store.hiddenCount)")
        store.unarchiveAll()

        let ask = hook(.permissionRequest(tool("Bash", input: .object(["command": .string("ls")])), suggestions: []), session: "g3", host: focusDev, pane: "%1")
        store.apply(ask)
        Task { _ = await store.reply(to: ask) }
        _ = await waitFor { !store.held.isEmpty }
        check("a card with a held ask shows in focus", shown() == [fixture.done, fixture.other, fixture.working] && store.hiddenCount == all - 3, "\(shown())")
        check("focus shows the host of a held card with its header", store.groups.map(\.key).contains(focusDev))
        finishTool(store, fixture.working)

        store.query = "infra"
        check("a non-empty query leaves focus and shows every match", !store.focusActive && store.hiddenCount == 0 && store.filtered.map(\.name) == ["infra-2"], "\(store.filtered.map(\.name))")
        store.query = ""
        check("clearing the query does not re-enter focus", store.filtered.count == all && store.hiddenCount == 0 && store.scope == .all)

        store.presentAttention(fixture.done, done: true)
        store.showAll()
        check("showing all leaves focus and keeps the selection", store.filtered.count == all && store.hiddenCount == 0 && store.selection != nil)
        check("leaving focus restores the empty hosts", store.groups.count > 1 && store.groups.contains { $0.cards.isEmpty })
        store.presentAttention(fixture.done, done: true)
        store.resetForOpen()
        check("opening the panel resets focus", store.filtered.count == all && store.hiddenCount == 0 && store.scope == .all)
        store.select(fixture.done)
        check("a manual reveal stays unfocused", store.filtered.count == all && store.hiddenCount == 0)
        store.select(fixture.other, expand: true)
        check("joining without a focus changes nothing", store.scope == .all)

        let gone = ListScope.focused([SessionKey(host: SessionKey.local, sessionId: "none")])
        check("a focused session that left the card list shows everything with nothing hidden", gone.apply(to: store.cards, query: "").count == store.cards.count && gone.hiddenCount(cards: store.cards, query: "") == 0 && !gone.isFocusing(cards: store.cards, query: ""))
        let heldOnly = store.cards.filter { $0.sessionKey != fixture.done }
        let lone = ListScope.focused([fixture.done])
        check("a focus whose card is gone shows all of the remaining cards", lone.apply(to: heldOnly, query: "").count == heldOnly.count && lone.hiddenCount(cards: heldOnly, query: "") == 0)
        check("a whitespace query is not a query", lone.isFocusing(cards: store.cards, query: "  ") && !lone.isFocusing(cards: store.cards, query: "x"))

        store.presentAttention(fixture.done, done: true)
        store.archive(fixture.done)
        check("archiving the only focused card shows every session", !store.focusActive && store.hiddenCount == 0 && store.filtered.count == store.cards.count && store.filtered.count == all - 1, "\(store.filtered.count) of \(store.cards.count)")
        store.unarchiveAll()

        store.resetForOpen()
        store.presentAttention(fixture.done, done: true)
        let heldAsk = hook(.permissionRequest(tool("Bash", input: .object(["command": .string("ls")])), suggestions: []), session: "g3", host: focusDev, pane: "%1")
        store.apply(heldAsk)
        Task { _ = await store.reply(to: heldAsk) }
        _ = await waitFor { !store.held.isEmpty }
        store.archive(fixture.done)
        check("a held card keeps focus when the focused card is gone", store.focusActive && shown() == [fixture.working] && store.hiddenCount == store.cards.count - 1, "\(shown())")
        finishTool(store, fixture.working)
        store.unarchiveAll()
    }

    static func checkAskAutoOpenFocus(_ engine: Engine) async {
        let permission = await focusStore(engine)
        let store = permission.store
        let all = store.cards.count
        let permissionAsk = hook(.permissionRequest(tool("Bash", input: .object(["command": .string("ls")])), suggestions: []),
                                 session: "g3", host: focusDev, pane: "%1")
        store.apply(permissionAsk)
        Task { _ = await store.reply(to: permissionAsk) }
        _ = await waitFor { !store.held.isEmpty }
        let permissionDecision = AttentionPolicy().decide(.raised(.permission, permission.working), shown: false, auto: false, asking: !store.held.isEmpty)
        guard case .open(let permissionKey, let permissionTimed) = permissionDecision.panel else {
            check("a permission auto-open opens the panel", false, "\(permissionDecision)")
            return
        }
        store.presentAttention(permissionKey, done: permissionTimed)
        check("a permission auto-open shows only the asking session",
              Set(store.filtered.compactMap(\.sessionKey)) == [permission.working], "\(store.filtered.map(\.name))")
        check("a permission auto-open hides the other sessions behind the row", store.hiddenCount == all - 1, "\(store.hiddenCount) of \(all)")
        store.answer(permission.working, .deny)

        let question = await focusStore(engine)
        let qStore = question.store
        let qAll = qStore.cards.count
        let questionAsk = hook(.permissionRequest(tool("AskUserQuestion", input: ask("Pick?")), suggestions: []),
                               session: "g3", host: focusDev, pane: "%1")
        qStore.apply(questionAsk)
        Task { _ = await qStore.reply(to: questionAsk) }
        _ = await waitFor { !qStore.held.isEmpty }
        let questionDecision = AttentionPolicy().decide(.raised(.question, question.working), shown: false, auto: false, asking: !qStore.held.isEmpty)
        guard case .open(let questionKey, let questionTimed) = questionDecision.panel else {
            check("a question auto-open opens the panel", false, "\(questionDecision)")
            return
        }
        qStore.presentAttention(questionKey, done: questionTimed)
        check("a question auto-open shows only the asking session",
              Set(qStore.filtered.compactMap(\.sessionKey)) == [question.working], "\(qStore.filtered.map(\.name))")
        check("a question auto-open hides the other sessions behind the row", qStore.hiddenCount == qAll - 1, "\(qStore.hiddenCount) of \(qAll)")
        qStore.answer(question.working, choices: [.options(["Yes"])])
    }

    static func renderFocus(prefix: String, engine: Engine) async {
        let plain = await focusStore(engine, reply: richReply)
        plain.store.applyUsage(usageFixture(), host: usageHost)
        plain.store.presentAttention(plain.done, done: true)
        let held = await focusStore(engine)
        held.store.applyUsage(usageFixture(), host: usageHost)
        let ask = hook(.permissionRequest(tool("Bash", input: .object(["command": .string("rm -rf build && swift build -c release")])), suggestions: []), session: "g3", host: focusDev, pane: "%1")
        held.store.apply(ask)
        Task { _ = await held.store.reply(to: ask) }
        _ = await waitFor { !held.store.held.isEmpty }
        held.store.presentAttention(held.done, done: true)
        defer { finishTool(held.store, held.working) }
        for (name, store, dark) in [("focus", plain.store, false), ("focus-dark", plain.store, true), ("focus-held", held.store, false), ("focus-held-dark", held.store, true)] {
            guard let (data, size) = await PanelRender.png(of: store, dark: dark) else { continue }
            let file = "\(prefix)-\(name).png"
            try? data.write(to: URL(fileURLWithPath: file))
            print("wrote \(file) \(Int(size.width))x\(Int(size.height)) shown \(store.filtered.count) hidden \(store.hiddenCount)")
        }
    }
}
