import AppKit
import Foundation

extension SelfTest {
    private static let s04Reply = #"{"hookSpecificOutput": {"hookEventName": "PermissionRequest", "decision": {"behavior": "allow", "updatedInput": {"questions": [{"question": "Pick a color.", "header": "Color", "options": [{"label": "Red", "description": "Choose red."}, {"label": "Blue", "description": "Choose blue."}], "multiSelect": false}], "answers": {"Pick a color.": "Blue"}}}}}"#

    static func checkQuestions(_ engine: Engine, samplesDir: URL) async {
        guard let fixture = loadReplay(samplesDir, prefix: "s04-ask-perm", count: 3).last,
              case .permissionRequest(let fixtureTool, _) = fixture.event.kind, let fixtureAsk = QuestionAsk(tool: fixtureTool) else {
            check("the S0.4 ask fixture loads", false)
            return
        }
        checkQuestionReplies(fixtureAsk)
        checkQuestionPhases(fixtureAsk)
        checkQuestionDraft()
        await checkHeldQuestions(engine, samplesDir: samplesDir, fixture: fixture, fixtureAsk: fixtureAsk)
        await checkQuestionScroll(engine)
    }

    private static func json(_ reply: HookReply?) -> JSONValue? {
        guard case .json(let data)? = reply else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    private static func updatedInput(_ reply: HookReply?) -> [String: JSONValue]? { updatedInput(json(reply)) }

    private static func updatedInput(_ value: JSONValue?) -> [String: JSONValue]? {
        guard case .object(let root)? = value, case .object(let output)? = root["hookSpecificOutput"],
              case .object(let decision)? = output["decision"], case .object(let input)? = decision["updatedInput"] else { return nil }
        return input
    }

    private static func questionTool(_ questions: [JSONValue], extra: [String: JSONValue] = [:]) -> QuestionAsk? {
        QuestionAsk(tool: tool("AskUserQuestion", input: .object(extra.merging(["questions": .array(questions)]) { a, _ in a })))
    }

    private static func question(_ text: String, _ labels: [String], multi: Bool = false) -> JSONValue {
        .object(["question": .string(text), "header": .string("H"), "multiSelect": .bool(multi),
                 "options": .array(labels.map { .object(["label": .string($0), "description": .string("about \($0)")]) })])
    }

    private static func checkQuestionReplies(_ fixtureAsk: QuestionAsk) {
        let blue = fixtureAsk.reply(choices: [.options(["Blue"])])
        check("the reply for Blue on the S0.4 ask equals the reply Claude accepted in S0.4",
              json(blue) == (try? JSONDecoder().decode(JSONValue.self, from: Data(s04Reply.utf8))), String(describing: json(blue)))
        check("the reply names the PermissionRequest event with behavior allow", {
            guard case .object(let root)? = json(blue), case .object(let output)? = root["hookSpecificOutput"], case .object(let decision)? = output["decision"] else { return false }
            return output["hookEventName"] == .string("PermissionRequest") && decision["behavior"] == .string("allow")
        }())

        let extra: [String: JSONValue] = ["metadata": .object(["source": .string("x")]), "note": .number(3)]
        if let ask = questionTool([question("Pick a color.", ["Red", "Blue"])], extra: extra), case .object(let original) = ask.tool.input {
            let sent = updatedInput(ask.reply(choices: [.options(["Red"])])) ?? [:]
            check("the reply echoes the questions unchanged and keeps every other tool_input key",
                  sent["questions"] == original["questions"] && sent["metadata"] == original["metadata"] && sent["note"] == original["note"]
                      && Set(sent.keys) == Set(original.keys).union(["answers"]))
        } else { check("the reply echoes the questions unchanged and keeps every other tool_input key", false) }

        let separator = QuestionAsk.multiSelectSeparator
        let multi = questionTool([question("Which?", ["A", "B", "C"], multi: true)])
        check("a multiSelect answer joins the picked labels in option order, not pick order",
              updatedInput(multi?.reply(choices: [.options(["C", "A"])]))?["answers"] == .object(["Which?": .string(["A", "C"].joined(separator: separator))]))
        check("a multiSelect answer with one pick is just that label", updatedInput(multi?.reply(choices: [.options(["B"])]))?["answers"] == .object(["Which?": .string("B")]))
        check("the multiSelect separator is a comma and a space until the native one is measured", separator == ", ")

        check("a free-text answer is the typed text, trimmed",
              updatedInput(multi?.reply(choices: [.text("  my own \n")]))?["answers"] == .object(["Which?": .string("my own")]))

        let two = questionTool([question("First one?", ["Yes", "No"]), question("Second, with a period.", ["X", "Y", "Z"], multi: true)])
        check("two questions are answered positionally and keyed by their exact text",
              updatedInput(two?.reply(choices: [.options(["No"]), .options(["Z", "X"])]))?["answers"]
                  == .object(["First one?": .string("No"), "Second, with a period.": .string("X, Z")]))

        let single = questionTool([question("One?", ["Yes", "No"])])
        let incomplete: [(String, QuestionAsk?, [QuestionChoice])] = [
            ("no choices", single, []),
            ("an empty option list", single, [.options([])]),
            ("blank text", single, [.text("   \n")]),
            ("an unknown label", single, [.options(["Maybe"])]),
            ("two picks on a single-select question", single, [.options(["Yes", "No"])]),
            ("too many choices", single, [.options(["Yes"]), .options(["Yes"])]),
            ("one blank question of two", two, [.options(["Yes"]), .options([])]),
            ("one choice for two questions", two, [.options(["Yes"])]),
        ]
        for (label, ask, choices) in incomplete {
            check("an incomplete answer gives no reply: \(label)", ask?.reply(choices: choices) == nil)
        }
        check("a complete answer on the same asks does give a reply", single?.reply(choices: [.options(["Yes"])]) != nil && two?.reply(choices: [.options(["Yes"]), .options(["Y"])]) != nil)

        check("a text field owns Return and the arrows only while typing",
              [36, 76, 125, 126].allSatisfy { AnswerKeys.fieldOwns(keyCode: $0, typing: true) && !AnswerKeys.fieldOwns(keyCode: $0, typing: false) }
                  && !AnswerKeys.fieldOwns(keyCode: 53, typing: true))
    }

    private static func checkQuestionDraft() {
        var draft = QuestionDraft(multi: [false, true, false])
        check("a fresh draft starts on the first question with Back and Next unavailable", draft.page == 0 && draft.isFirst && !draft.canNext && !draft.isComplete)
        draft.back()
        check("Back on the first question stays on it", draft.page == 0)
        draft.pick("A")
        check("a pick on a single-select question that is not the last advances to the next question",
              draft.page == 1 && draft.choices()[0] == .options(["A"]))
        check("Next is unavailable on a question with no choice", !draft.canNext)
        draft.next()
        check("Next does nothing on a question with no choice", draft.page == 1)
        draft.pick("X")
        draft.pick("Y")
        let both: Set<String> = { if case .options(let got) = draft.choices()[1] { Set(got) } else { [] } }()
        check("picks on a multiSelect question do not advance", draft.page == 1 && both == ["X", "Y"])
        draft.pick("X")
        check("a second pick on a multiSelect option toggles it off", draft.page == 1 && draft.choices()[1] == .options(["Y"]))
        check("Next becomes available once the multiSelect question has a choice", draft.canNext)
        draft.next()
        check("Next moves to the following question", draft.page == 2 && draft.isLast && !draft.canNext)
        check("the draft is incomplete until the last question is answered", !draft.isComplete)
        draft.pick("Z")
        check("a pick on the last single-select question stays on it and completes the draft", draft.page == 2 && draft.isComplete)
        draft.back()
        draft.back()
        check("Back keeps every earlier choice", draft.page == 0 && draft.choices() == [.options(["A"]), .options(["Y"]), .options(["Z"])] && draft.isComplete)
        draft.pick("B")
        check("a different pick after Back replaces that answer, advances, and keeps the others",
              draft.page == 1 && draft.choices() == [.options(["B"]), .options(["Y"]), .options(["Z"])])

        draft.back()
        draft.setText("  typed answer ")
        check("typing text clears the picks of that question and becomes its choice", draft.choices()[0] == .text("  typed answer ") && draft.page == 0)
        draft.pick("A")
        check("a pick clears the typed text of that question", draft.choices()[0] == .options(["A"]) && !draft.hasText(0) && draft.page == 1)
        draft.back()
        draft.setText("   \n")
        check("blank text neither clears the pick nor counts as a choice", draft.choices()[0] == .options(["A"]))

        var enter = QuestionDraft(multi: [false, false])
        check("Return on a non-last question with no choice neither moves nor sends", !enter.confirm() && enter.page == 0)
        enter.setText("hello")
        check("Return on a non-last question with text moves on without sending", !enter.confirm() && enter.page == 1)
        check("Return on the last question sends only once every question is answered", !enter.confirm())
        enter.setText("world")
        check("Return on the last question sends when complete", enter.confirm() && enter.isComplete)
        var one = QuestionDraft(multi: [false])
        one.setText("solo")
        check("Return in the field of a one-question ask sends", one.confirm())
        check("the seed clamps an out-of-range page", QuestionDraft(multi: [false, false], page: 9).page == 1 && QuestionDraft(multi: [false], page: -3).page == 0)
    }

    private static func checkQuestionPhases(_ ask: QuestionAsk) {
        let phase = SessionPhase.answeringQuestion(ask)
        check("an answered question moves the phase to working", phase.after(.allowed, of: ask.tool) == .working)
        check("a dismissed question moves the phase to waitingInput", phase.after(.dismissed, of: ask.tool) == .waitingInput)
        check("an outcome for another tool leaves a question phase alone", phase.after(.allowed, of: tool("Bash")) == phase)
    }

    private static func click(_ name: String, in window: NSWindow, size: CGSize, frames: FrameLog) -> Bool {
        guard let frame = frames.frames[name] else { return false }
        press(window, at: NSPoint(x: frame.midX, y: size.height - frame.midY))
        return true
    }

    private static func checkHeldQuestions(_ engine: Engine, samplesDir: URL, fixture: HookRequest, fixtureAsk: QuestionAsk) async {
        let dir = tempDir(), home = tempDir()
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: home) }
        let store = await loadedStore(engine)
        guard let (server, config) = await startServer(dir: dir, log: HookEventLog(), handler: { request in
            await MainActor.run { store.apply(request) }
            return await store.reply(to: request)
        }) else { check("question hold server starts", false); return }
        defer { server.stop() }
        try? HookInstaller.writeCurlConfig(config, in: home.appendingPathComponent("Library/Application Support/VibeJump"))

        func key(_ session: String) -> SessionKey { SessionKey(host: SessionKey.local, sessionId: session) }
        func ask(_ session: String, _ questions: [JSONValue]) async -> HookCall? {
            let call = HookCall(command: HookInstaller.permissionCommand, home: home,
                                body: body("PermissionRequest", session: session, tool: "AskUserQuestion", input: ["questions": questions.map(raw)]))
            return await waitFor { store.held[key(session)] != nil } ? call : nil
        }
        func finished(_ call: HookCall?, seconds: Double = 2) async -> Bool { await waitFor(seconds: seconds) { call?.finished == true } }
        func phase(_ session: String) -> SessionPhase? { store.live.records[key(session)]?.phase }
        func card(_ session: String) -> SessionCard? { store.cards.first { $0.sessionKey == key(session) } }
        func output(_ call: HookCall?) -> JSONValue? { call.flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0.output) } }

        let color = HookCall(command: HookInstaller.permissionCommand, home: home, body: (try? JSONSerialization.data(withJSONObject: fixtureBody(fixture, session: "q1"))) ?? Data())
        let heldColor = await waitFor { store.held[key("q1")] != nil }
        check("an AskUserQuestion PermissionRequest is held and its card shows the question",
              heldColor && card("q1")?.heldPrompt == .question(fixtureAsk) && card("q1")?.status == .question && phase("q1") == .answeringQuestion(fixtureAsk))
        try? await Task.sleep(for: .milliseconds(500))
        check("the held question prints nothing until answered", color.finished == false && color.output.isEmpty)

        store.answer(key("q1"), .allowOnce)
        store.answer(key("q1"), choices: [.options([])])
        store.answer(key("q1"), choices: [.options(["Purple"])])
        try? await Task.sleep(for: .milliseconds(200))
        check("Allow, an empty choice and an unknown label do not release a held question", store.held[key("q1")] != nil && !color.finished)

        store.resetForOpen()
        store.query = "work"
        store.select(key("q1"))
        var frames = FrameLog()
        var (window, size) = await hostPanel(store, frames: frames)
        defer { window.orderOut(nil) }
        let clicked = click("q0.Blue", in: window, size: size, frames: frames)
        let released = await finished(color)
        check("a click on an option of a one-question single-select ask releases the hold and curl prints the S0.4 reply",
              clicked && released && output(color) == (try? JSONDecoder().decode(JSONValue.self, from: Data(s04Reply.utf8))), "clicked \(clicked), size \(size), \(String(decoding: color.output, as: UTF8.self))")
        check("an answered question moves the card to working with no question", phase("q1") == .working && card("q1")?.heldPrompt == nil && store.held[key("q1")] == nil)

        let twoQuestions = [question("First one?", ["Yes", "No"]), question("Second one?", ["Left", "Right"])]
        func showing(_ names: String...) async -> Bool { await waitFor(seconds: 1) { names.allSatisfy { frames.frames[$0] != nil } } }
        func hostAsk(_ session: String, seed: QuestionDraft? = nil) async {
            store.resetForOpen()
            store.query = "work"
            store.select(key(session))
            window.orderOut(nil)
            frames = FrameLog()
            (window, size) = await hostPanel(store, seed: seed, frames: frames)
        }
        func holds(_ call: HookCall?, _ session: String) async -> Bool {
            try? await Task.sleep(for: .milliseconds(300))
            return store.held[key(session)] != nil && call?.finished == false
        }

        let pair = await ask("q2", twoQuestions)
        await hostAsk("q2")
        let onFirst = await showing("q0.Yes", "q0.No", "next")
        let blankNext = click("next", in: window, size: size, frames: frames)
        let heldBlank = await holds(pair, "q2")
        check("a two-question ask shows only the first question, and Next with no answer stays on it",
              onFirst && blankNext && heldBlank && frames.frames["q1.Left"] == nil && frames.frames["submit"] == nil)
        let firstClick = click("q0.No", in: window, size: size, frames: frames)
        let onSecond = await showing("q1.Left", "q1.Right", "submit")
        let heldAfterOption = await holds(pair, "q2")
        check("a pick on the first single-select question advances to the second without sending",
              firstClick && onSecond && heldAfterOption && frames.frames["q0.Yes"] == nil)
        let blankSubmit = click("submit", in: window, size: size, frames: frames)
        let heldBlankSubmit = await holds(pair, "q2")
        check("Submit with the second question unanswered sends nothing", blankSubmit && heldBlankSubmit)
        let secondClick = click("q1.Right", in: window, size: size, frames: frames)
        let heldFull = await holds(pair, "q2")
        check("answering the last question does not send until Submit", secondClick && heldFull)
        let submitted = click("submit", in: window, size: size, frames: frames)
        let pairDone = await finished(pair)
        check("Submit sends both answers keyed by their exact question text",
              submitted && pairDone && updatedInput(output(pair))?["answers"] == .object(["First one?": .string("No"), "Second one?": .string("Right")]), String(decoding: pair?.output ?? Data(), as: UTF8.self))

        let redo = await ask("q7", twoQuestions)
        await hostAsk("q7")
        let pickedFirst = click("q0.No", in: window, size: size, frames: frames)
        let reachedSecond = await showing("q1.Left", "q1.Right")
        let backClicked = click("back", in: window, size: size, frames: frames)
        let backOnFirst = await showing("q0.Yes", "q0.No", "next")
        let nextClicked = click("next", in: window, size: size, frames: frames)
        let forwardAgain = await showing("q1.Left", "q1.Right", "submit")
        check("Back returns to the first question and keeps its answer, so Next is enabled and moves forward again",
              pickedFirst && reachedSecond && backClicked && backOnFirst && nextClicked && forwardAgain && store.held[key("q7")] != nil)
        _ = click("back", in: window, size: size, frames: frames)
        _ = await showing("q0.Yes")
        let changed = click("q0.Yes", in: window, size: size, frames: frames)
        _ = await showing("q1.Left")
        let leftClick = click("q1.Left", in: window, size: size, frames: frames)
        _ = await holds(redo, "q7")
        let redoSent = click("submit", in: window, size: size, frames: frames)
        let redoDone = await finished(redo)
        check("Back and a different pick change the answer that is sent",
              changed && leftClick && redoSent && redoDone && updatedInput(output(redo))?["answers"] == .object(["First one?": .string("Yes"), "Second one?": .string("Left")]), String(decoding: redo?.output ?? Data(), as: UTF8.self))

        let typed = await ask("q6", twoQuestions)
        await hostAsk("q6", seed: QuestionDraft(multi: [false, false], text: ["", "  free text \n"]))
        let fieldClicked = click("field", in: window, size: size, frames: frames)
        let focusedField = await waitFor(seconds: 1) { store.answerFieldFocused }
        check("a click on the answer field activates the app and focuses it, so typing and Return reach it", fieldClicked && focusedField)
        let picked = click("q0.Yes", in: window, size: size, frames: frames)
        _ = await showing("q1.Left", "submit")
        let sentTyped = click("submit", in: window, size: size, frames: frames)
        let typedDone = await finished(typed)
        check("typed text in the field is sent trimmed as that question's answer on Submit",
              picked && sentTyped && typedDone && updatedInput(output(typed))?["answers"] == .object(["First one?": .string("Yes"), "Second one?": .string("free text")]), String(decoding: typed?.output ?? Data(), as: UTF8.self))
        check("moving to the next question releases the field focus", !store.answerFieldFocused)

        let dropped = await ask("q3", [question("Gone?", ["Yes"])])
        dropped?.killCurl()
        _ = await waitFor { store.held[key("q3")] == nil }
        check("a closed hook client moves a held question to waitingInput with no question on the card", phase("q3") == .waitingInput && card("q3")?.heldPrompt == nil)

        let older = await ask("q4", [question("Old one?", ["A"])])
        let secretLabel = "ANSWER-SECRET-\(UUID().uuidString)"
        let newerAsk = [question("New one?", ["B", secretLabel])]
        let newer = await ask("q4", newerAsk)
        check("a newer question for the same session releases the older with no output and holds itself",
              await finished(older) && older?.output.isEmpty == true && newer?.finished == false
                  && { if case .question(let q)? = store.held[key("q4")]?.prompt { q.questions.first?.question == "New one?" } else { false } }())
        store.answer(key("q4"), choices: [.options([secretLabel])])
        check("the newer question is answered on its own", await finished(newer) && updatedInput(output(newer))?["answers"] == .object(["New one?": .string(secretLabel)]))

        let malformed = HookCall(command: HookInstaller.permissionCommand, home: home,
                                 body: body("PermissionRequest", session: "q5", tool: "AskUserQuestion", input: ["questions": "not a list"]))
        check("a malformed AskUserQuestion is not held", await finished(malformed) && malformed.output.isEmpty && store.held[key("q5")] == nil)

        let log = String(decoding: (try? Data(contentsOf: URL(fileURLWithPath: AppLog.path))) ?? Data(), as: UTF8.self)
        check("the app log records the question answer and never the answer text", log.contains("answered question") && !log.contains(secretLabel))
    }

    private static func checkQuestionScroll(_ engine: Engine) async {
        let dir = tempDir(), home = tempDir()
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: home) }
        let store = await loadedStore(engine)
        var shown = false
        store.onAttention = { event in
            switch AttentionPolicy().decide(event, shown: shown, auto: true, asking: !store.held.isEmpty).panel {
            case .open(let key, _): store.resetForOpen(); store.select(key)
            case .select(let key, _): store.select(key)
            case .close, .none: break
            }
        }
        guard let (server, config) = await startServer(dir: dir, log: HookEventLog(), handler: { request in
            await MainActor.run { store.apply(request) }
            return await store.reply(to: request)
        }) else { check("scroll server starts", false); return }
        defer { server.stop() }
        try? HookInstaller.writeCurlConfig(config, in: home.appendingPathComponent("Library/Application Support/VibeJump"))

        for n in 1...6 {
            store.apply(hook(.userPromptSubmit(prompt: "p"), session: "list\(n)", host: nil, pane: nil, iterm: "w0t0p\(n):L", at: Date(timeIntervalSinceNow: 3600 + Double(n))))
        }
        let described: [JSONValue] = [.object(["question": .string("Which environment should this deployment go to once the checks pass?"), "header": .string("Environment"), "multiSelect": .bool(false),
            "options": .array(["Staging", "Preview", "Production", "Canary"].map { .object(["label": .string($0), "description": .string("A description long enough to wrap onto a second line of the card for \($0).")]) })]),
            question("Second one?", ["Left", "Right"])]

        for (name, panelOpen) in [("opens with its card selected", false), ("is already selecting its card", true)] {
            let last = SessionKey(host: SessionKey.local, sessionId: "scroll-\(panelOpen)")
            store.apply(hook(.userPromptSubmit(prompt: "p"), session: last.sessionId, host: nil, pane: nil, iterm: "w0t0p9:\(panelOpen)"))
            store.resetForOpen()
            let frames = FrameLog()
            var window: NSWindow?
            if panelOpen {
                store.select(last)
                window = await hostPanel(store, frames: frames).window
                shown = true
            }
            let call = HookCall(command: HookInstaller.permissionCommand, home: home,
                                body: body("PermissionRequest", session: last.sessionId, tool: "AskUserQuestion", input: ["questions": described.map(raw)]))
            _ = await waitFor { store.held[last] != nil }
            if !panelOpen { window = await hostPanel(store, frames: frames).window }
            try? await Task.sleep(for: .milliseconds(600))
            let viewport = frames.frames["viewport"]
            let tall = store.filtered.last?.sessionKey == last && viewport?.height == PanelView.questionCap
            check("a held four-option question card is last in a list taller than its viewport (panel \(name))", tall, "viewport \(String(describing: viewport)), \(store.filtered.count) cards")
            for control in ["q0.Staging", "q0.Canary", "field", "next"] {
                let frame = frames.frames[control]
                check("\(control) lies inside the scroll area on the first page when the panel \(name)", frame.map { viewport?.contains($0) == true } ?? false,
                      "\(control) \(String(describing: frame)), viewport \(String(describing: viewport))")
            }
            call.killCurl()
            _ = await waitFor { store.held[last] == nil }
            window?.orderOut(nil)
            shown = false
            store.apply(hook(.userPromptSubmit(prompt: "p"), session: last.sessionId, host: nil, pane: nil, iterm: "w0t0p9:\(panelOpen)", at: Date(timeIntervalSinceNow: 3600)))
        }
    }

    private static func raw(_ value: JSONValue) -> Any {
        guard let data = try? JSONEncoder().encode(value), let object = try? JSONSerialization.jsonObject(with: data) else { return NSNull() }
        return object
    }

    private static func fixtureBody(_ request: HookRequest, session: String) -> [String: Any] {
        guard case .permissionRequest(let tool, _) = request.event.kind else { return [:] }
        return ["session_id": session, "cwd": "/work", "transcript_path": request.event.transcriptPath,
                "hook_event_name": "PermissionRequest", "tool_name": tool.name, "tool_input": raw(tool.input)]
    }
}
