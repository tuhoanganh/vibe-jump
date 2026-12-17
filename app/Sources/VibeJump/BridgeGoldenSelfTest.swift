import Foundation

@MainActor
extension SelfTest {
    private enum GoldenStep {
        case sample(String)
        case synthesized([String: Any])
    }

    private struct GoldenCase {
        let name: String
        let steps: [GoldenStep]
    }

    /// Writes the Swift reducer's decisions for each hook sequence to bridge-golden/reducer, so the Python bridge replays them.
    static func checkBridgeGolden(samplesDir: URL) async {
        let outDir = samplesDir.deletingLastPathComponent().appendingPathComponent("bridge-golden/reducer")
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let cases = bridgeGoldenCases()
        var written = 0
        for goldenCase in cases {
            guard let document = bridgeGoldenDocument(goldenCase, samplesDir: samplesDir) else {
                check("bridge golden \(goldenCase.name) (\(goldenCase.steps.count) steps)", false, "replay failed")
                continue
            }
            do {
                try document.write(to: outDir.appendingPathComponent("\(goldenCase.name).json"), options: .atomic)
                written += 1
                check("bridge golden \(goldenCase.name) (\(goldenCase.steps.count) steps)", true)
            } catch {
                check("bridge golden \(goldenCase.name) (\(goldenCase.steps.count) steps)", false, "\(error)")
            }
        }
        check("bridge golden writes one file per case", written == cases.count, "wrote \(written) of \(cases.count)")
        writeTopicsGolden(to: samplesDir.deletingLastPathComponent().appendingPathComponent("bridge-golden/topics"))
        writeConversationGolden(to: samplesDir)
        writeSubagentsGolden(to: samplesDir.deletingLastPathComponent().appendingPathComponent("bridge-golden/subagents"))
        checkSubagentTranscript(samplesDir: samplesDir)
        await writeAsksGolden(to: samplesDir.deletingLastPathComponent().appendingPathComponent("bridge-golden/asks"))
        await writeQuestionsGolden(to: samplesDir.deletingLastPathComponent().appendingPathComponent("bridge-golden/asks"))
        writePromptsGolden(to: samplesDir.deletingLastPathComponent().appendingPathComponent("bridge-golden/prompts"))
        writeCommandsGolden(to: samplesDir.deletingLastPathComponent().appendingPathComponent("bridge-golden/commands"))
    }

    /// The Remote Machine bridge posts a question set the way the Local Machine would: a message per question with the same text and buttons,
    /// the empty Submit and a toggle on a multiSelect question, Other…'s prompt, the pick each question shows, each
    /// ending's text, and the answer.py request the panel sends for the same choices. Typed answers here are one clean
    /// line, the only kind a Remote Machine pastes; text_rules holds the cleaning both sides apply before a paste.
    private static func writeQuestionsGolden(to outDir: URL) async {
        func option(_ label: String, _ description: String? = nil) -> [String: Any] {
            description.map { ["label": label, "description": $0] } ?? ["label": label]
        }
        let inputs: [(questions: [[String: Any]], choices: [QuestionChoice])] = [
            ([["question": "Pick a color?", "header": "Color", "multiSelect": false, "options": [option("Red", "Warm <hot> & bright"), option("Blue", "Cool")]],
              ["question": "Pick letters?", "header": "Letters", "multiSelect": true, "options": [option("A"), option("B"), option("C <c> & d")]],
              ["question": "Type a word?", "header": "Word", "multiSelect": false, "options": [option("Foo"), option("Bar")]]],
             [.options(["Blue"]), .options(["C <c> & d", "A"]), .text("VJP text here")]),
            ([["question": "Which city should the trip start in, given the weather this week and the train times between them?",
               "options": [option(String(repeating: "Ho Chi Minh City ", count: 3)), option("Huế", "Cố đô")]]],
             [.text("Đà Nẵng")]),
            ([["question": "Which toppings?", "header": "Toppings", "multiSelect": true, "options": [option("Cheese"), option("Olives"), option("Ham")]]],
             [.options(["Olives"])]),
        ]
        let endings: [(source: String, end: AskEnd)] = [
            ("vibejump", .answered(by: .vibejump, label: nil)), ("telegram", .answered(by: .telegram, label: nil)),
            ("terminal", .terminal), ("gone", .gone),
        ]
        let store = SessionStore(engine: Engine(path: "/nonexistent"))
        var asks: [[String: Any]] = []
        for (index, item) in inputs.enumerated() {
            let name = "bridge golden questions \(index)"
            let input: [String: Any] = ["questions": item.questions]
            guard let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]),
                  let json = try? JSONDecoder().decode(JSONValue.self, from: data) else {
                check(name, false, "input did not encode")
                continue
            }
            let request = hook(.permissionRequest(ToolCall(name: "AskUserQuestion", input: json, useId: nil), suggestions: []),
                               session: "golden-question-\(index)")
            let key = SessionKey(request)
            store.apply(request)
            _ = await store.reply(to: request)
            guard let held = store.held[key], case .question(let ask) = held.prompt, held.route == .pane,
                  let paneRequest = ask.paneRequest(choices: item.choices) else {
                check(name, false, "no pane question held")
                continue
            }
            var table = TelegramAsks(leftovers: [])
            table.hold(key, held)
            let posts = table.posts(thread: { _ in 7 })
            var messages: [[String: Any]] = []
            for (number, post) in posts.enumerated() {
                guard case .post(_, let thread, let part, let text, let keyboard) = post else { continue }
                _ = table.finish(.post(key, threadId: thread, part: part, text: text, keyboard: keyboard),
                                 .ok(TelegramReply(messageId: 900 + number)))
                guard var message = table.messages[part], case .question(let asked, _) = message.kind else { continue }
                var entry: [String: Any] = ["html": text, "rows": keyboard.map { $0.map(\.text) }, "prompt": AskText.prompt(message)]
                if asked.multiSelect, let token = keyboard.joined().last.map({ String($0.data.split(separator: ":")[1]) }) {
                    if case .update(nil, let reply) = table.press(token: token, index: keyboard.joined().count - 1, current: { _, _ in true }) {
                        entry["empty_submit"] = reply
                    }
                    if case .update(.keyboard(_, _, let toggled)?, _) = table.press(token: token, index: 0, current: { _, _ in true }) {
                        entry["toggled_rows"] = toggled.map { $0.map(\.text) }
                    }
                }
                message.state = .picked(item.choices[part.index])
                entry["picked"] = AskText.picked(message)
                entry["endings"] = endings.map { ["source": $0.source, "text": AskText.closing(message, $0.end, on: .remote)] }
                messages.append(entry)
            }
            let choices: [[String: Any]] = item.choices.map {
                switch $0 {
                case .options(let labels): ["options": labels]
                case .text(let text): ["text": text]
                }
            }
            asks.append(["tool_input": input, "messages": messages, "choices": choices,
                         "request": String(decoding: paneRequest, as: UTF8.self)])
            store.apply(hook(.stop(lastAssistantMessage: "Done."), session: "golden-question-\(index)"))
            check(name, messages.count == item.questions.count, "\(messages.count) messages")
        }
        let raws = ["  Da\nNang ", "a\u{200B}b\tc\u{2028}d", "/compact", "  !ls", "\u{1B}[201~x", "\n\t ", String(repeating: "x", count: 501)]
        let rules: [[String: Any]] = raws.map { ["raw": $0, "text": QuestionAsk.paneText($0) ?? NSNull()] }
        let document: [String: Any] = ["case": "question", "asks": asks, "text_rules": rules]
        do {
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try (data + Data("\n".utf8)).write(to: outDir.appendingPathComponent("question.json"), options: .atomic)
            check("bridge golden questions writes every case", asks.count == inputs.count, "wrote \(asks.count) of \(inputs.count)")
        } catch {
            check("bridge golden questions writes every case", false, "\(error)")
        }
    }

    /// The Remote Machine bridge posts a pane permission the way the Local Machine would: the same text, the dialog's expected request,
    /// the pane-route buttons and their answer.py words, the Auto Mode confirm step, and each ending's text.
    private static func writeAsksGolden(to outDir: URL) async {
        let writeLines = (1...80).map { "line \($0) of the generated file" }.joined(separator: "\n")
        let longCommand = (1...40).map { "echo step-\($0)" }.joined(separator: " &&\n  ")
        let inputs: [(name: String, input: [String: Any])] = [
            ("Bash", ["command": "python3 -c 'print(4201)'", "description": "Print the number 4201"]),
            ("Bash", ["command": longCommand, "description": "Run forty steps"]),
            ("Bash", ["command": "grep -n '<b>' a.html && echo \"x > y\" | tee   out.txt\n\tdone"]),
            ("Bash", ["command": "ls -la ~/Tải xuống", "description": "  Liệt kê thư mục Tải xuống  "]),
            ("Edit", ["file_path": "/home/juniper/proj/app.py", "old_string": "a = 1\nb = <2>", "new_string": "a = 1\nb = 3 & 4"]),
            ("Write", ["file_path": "/home/juniper/proj/generated.txt", "content": writeLines]),
            ("Write", ["file_path": "/home/juniper/proj/notes/", "content": ""]),
            ("Read", ["file_path": "/etc/hosts"]),
            ("WebFetch", ["url": "https://example.com/a?b=1&c=2", "prompt": "Summarize the page"]),
            ("mcp__notion__search", ["query": "vibe jump", "limit": 5]),
        ]
        let endings: [(source: String, end: AskEnd)] = [
            ("vibejump", .answered(by: .vibejump, label: PermissionAnswer.allowOnce.label(on: .pane))),
            ("telegram", .answered(by: .telegram, label: PermissionAnswer.bypass.label(on: .pane))),
            ("terminal", .terminal),
            ("gone", .gone),
        ]
        let store = SessionStore(engine: Engine(path: "/nonexistent"))
        var asks: [[String: Any]] = []
        for (index, item) in inputs.enumerated() {
            let name = "bridge golden asks \(item.name) \(index)"
            guard let data = try? JSONSerialization.data(withJSONObject: item.input, options: [.sortedKeys]),
                  let input = try? JSONDecoder().decode(JSONValue.self, from: data) else {
                check(name, false, "input did not encode")
                continue
            }
            let tool = ToolCall(name: item.name, input: input, useId: nil)
            let session = "golden-ask-\(index)"
            let request = hook(.permissionRequest(tool, suggestions: []), session: session)
            let key = SessionKey(request)
            store.apply(request)
            _ = await store.reply(to: request)
            guard let held = store.held[key], case .permission(let prompt) = held.prompt, held.route == .pane else {
                check(name, false, "no pane permission held")
                continue
            }
            var table = TelegramAsks(leftovers: [])
            table.hold(key, held)
            guard case .post(_, let thread, let part, let text, let keyboard)? = table.posts(thread: { _ in 7 }).first,
                  let message = table.messages[part] else {
                check(name, false, "no post")
                continue
            }
            _ = table.finish(.post(key, threadId: thread, part: part, text: text, keyboard: keyboard),
                             .ok(TelegramReply(messageId: 900 + index)))
            let buttons = keyboard.joined().map(\.text)
            let token = keyboard.joined().last.map { String($0.data.split(separator: ":")[1]) } ?? ""
            guard let auto = buttons.firstIndex(of: PermissionAnswer.bypass.label(on: .pane)),
                  case .update(.keyboard(_, _, let confirm)?, let reply) = table.press(token: token, index: auto, current: { _, _ in true })
            else {
                check(name, false, "no Auto Mode confirm step")
                continue
            }
            asks.append([
                "tool_name": item.name,
                "tool_input": item.input,
                "html": text,
                "expect": prompt.expect,
                "rows": keyboard.map { $0.map(\.text) },
                "confirm_rows": confirm.map { $0.map(\.text) },
                "confirm_reply": reply,
                // The golden replays on the Remote Machine bridge, whose sessions run on a remote machine.
                "endings": endings.map { ["source": $0.source, "text": AskText.closing(message, $0.end, on: .remote)] },
            ])
            store.apply(hook(.stop(lastAssistantMessage: "Done."), session: session))
            check(name, true)
        }
        let choices = PermissionAnswer.allCases.map { ["label": $0.label(on: .pane), "choice": $0.paneChoice] }
        let document: [String: Any] = ["case": "permission", "choices": choices, "asks": asks]
        do {
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try (data + Data("\n".utf8)).write(to: outDir.appendingPathComponent("permission.json"), options: .atomic)
            check("bridge golden asks writes every case", asks.count == inputs.count, "wrote \(asks.count) of \(inputs.count)")
        } catch {
            check("bridge golden asks writes every case", false, "\(error)")
        }
    }

    /// The Remote Machine bridge renders one subagent list per turn to the same HTML the Local Machine posts. One case per
    /// shape the owner named: a single subagent, three, two that finish out of order, a running row
    /// refreshed by a tick, the stop-resume-stop a background subagent produces, and events that
    /// match no row.
    private static func writeSubagentsGolden(to outDir: URL) {
        func meta(_ type: String, _ description: String, parent: String? = nil) -> [String: Any] {
            var value: [String: Any] = ["type": type, "description": description]
            if let parent { value["parent"] = parent }
            return value
        }
        func stop(_ id: String, _ type: String, tokens: Int?, elapsedMS: Int?,
                  meta: [String: Any]? = nil) -> [String: Any] {
            var step: [String: Any] = ["kind": "stop", "id": id, "type": type]
            if let tokens { step["tokens"] = tokens }
            if let elapsedMS { step["elapsed_ms"] = elapsedMS }
            if let meta { step["meta"] = meta }
            return step
        }
        let cases: [(name: String, steps: [[String: Any]])] = [
            ("one", [
                ["kind": "turn"],
                ["kind": "call", "type": "pstack:poteto-agent", "description": "Telegram S2.3 VM replies"],
                ["kind": "start", "id": "a1", "type": "pstack:poteto-agent"],
                stop("a1", "pstack:poteto-agent", tokens: 180666, elapsedMS: 1347582),
            ]),
            ("three", [
                ["kind": "turn"],
                ["kind": "call", "type": "pstack:poteto-agent", "description": "Build <b> & the \"docs\""],
                ["kind": "call", "type": "Explore", "description": "Find every caller"],
                ["kind": "call", "type": "general-purpose", "description": "Run the suite"],
                ["kind": "start", "id": "a1", "type": "pstack:poteto-agent"],
                ["kind": "start", "id": "a2", "type": "Explore"],
                ["kind": "start", "id": "a3", "type": "general-purpose"],
                stop("a1", "pstack:poteto-agent", tokens: 950, elapsedMS: 45000),
                stop("a2", "Explore", tokens: 1_200_000, elapsedMS: 3_720_000),
                stop("a3", "general-purpose", tokens: nil, elapsedMS: nil),
            ]),
            ("out-of-order", [
                ["kind": "turn"],
                ["kind": "call", "type": "general-purpose", "description": "Sweep the logs"],
                ["kind": "call", "type": "general-purpose", "description": "Write the notes"],
                ["kind": "start", "id": "b1", "type": "general-purpose"],
                ["kind": "start", "id": "b2", "type": "general-purpose"],
                stop("b2", "general-purpose", tokens: 12_345, elapsedMS: 61000),
                stop("b1", "general-purpose", tokens: 180_666, elapsedMS: 1_347_582),
            ]),
            // A subagent that stops with live background work is resumed: the repeat start flips its
            // row back to running and the second stop replaces the first stop's numbers.
            ("stop-resume-stop", [
                ["kind": "turn"],
                ["kind": "call", "type": "pstack:poteto-agent", "description": "Run the suite in the background"],
                ["kind": "start", "id": "r1", "type": "pstack:poteto-agent"],
                stop("r1", "pstack:poteto-agent", tokens: 100, elapsedMS: 5000),
                ["kind": "start", "id": "r1", "type": "pstack:poteto-agent"],
                stop("r1", "pstack:poteto-agent", tokens: 200_000, elapsedMS: 1_200_000),
            ]),
            // A refresh tick gives a running row the done row's formats; a missing timestamp or usage
            // shows only what was readable, and a tick whose numbers do not move changes nothing.
            ("running-stats", [
                ["kind": "turn"],
                ["kind": "call", "type": "pstack:poteto-agent", "description": "Fix missing Telegram replies"],
                ["kind": "call", "type": "Explore", "description": "Find every caller"],
                ["kind": "start", "id": "s1", "type": "pstack:poteto-agent"],
                ["kind": "start", "id": "s2", "type": "Explore"],
                ["kind": "run", "id": "s1", "tokens": 41_200, "elapsed_ms": 192_000],
                ["kind": "run", "id": "s1", "tokens": 41_200, "elapsed_ms": 192_000],
                ["kind": "run", "id": "s1", "tokens": 50_000, "elapsed_ms": 252_000],
                ["kind": "run", "id": "s2", "tokens": 700],
                stop("s1", "pstack:poteto-agent", tokens: 60_000, elapsedMS: 300_000),
            ]),
            // An event that matches no row never makes an empty row; a row it can name from the
            // meta file still shows, done.
            ("unmatched", [
                ["kind": "turn"],
                ["kind": "call", "type": "general-purpose", "description": "Sweep the logs"],
                ["kind": "start", "id": "u1", "type": "general-purpose"],
                stop("ghost", "", tokens: nil, elapsedMS: nil),
                stop("ghost2", "", tokens: 700, elapsedMS: 3000,
                     meta: meta("Explore", "Named only by its meta file")),
            ]),
            // A blank start falls back to the meta file for its type and description.
            ("meta-fallback", [
                ["kind": "turn"],
                ["kind": "start", "id": "m1", "type": "",
                 "meta": meta("Explore", "Found in the meta file")],
                stop("m1", "", tokens: 1234, elapsedMS: 9000),
            ]),
            // A nested agent, one a subagent started, stays out of the main thread's list.
            ("nested", [
                ["kind": "turn"],
                ["kind": "call", "type": "general-purpose", "description": "Delegate the search"],
                ["kind": "start", "id": "n1", "type": "general-purpose"],
                ["kind": "start", "id": "n2", "type": "Explore",
                 "meta": meta("Explore", "Child of n1", parent: "n1")],
                stop("n2", "Explore", tokens: 10, elapsedMS: 1000,
                     meta: meta("Explore", "Child of n1", parent: "n1")),
            ]),
        ]
        var written = 0
        func agentMeta(_ step: [String: Any]) -> AgentMeta? {
            guard let fields = step["meta"] as? [String: Any] else { return nil }
            return AgentMeta(type: fields["type"] as? String,
                             description: fields["description"] as? String,
                             parentAgentId: fields["parent"] as? String)
        }
        for goldenCase in cases {
            var list = SubagentList()
            var texts: [Any] = []
            for step in goldenCase.steps {
                switch step["kind"] as? String {
                case "turn":
                    list.startTurn()
                case "call":
                    list.call(type: step["type"] as? String ?? "", description: step["description"] as? String)
                case "start":
                    list.start(id: step["id"] as? String ?? "", type: step["type"] as? String ?? "",
                               meta: agentMeta(step))
                case "run":
                    list.observe(id: step["id"] as? String ?? "",
                                 stats: AgentRunStats(tokens: step["tokens"] as? Int,
                                                      elapsedMS: step["elapsed_ms"] as? Int))
                case "stop":
                    list.stop(id: step["id"] as? String ?? "", type: step["type"] as? String ?? "",
                              stats: AgentRunStats(tokens: step["tokens"] as? Int,
                                                   elapsedMS: step["elapsed_ms"] as? Int),
                              meta: agentMeta(step))
                default:
                    break
                }
                texts.append(list.text ?? NSNull())
            }
            let document: [String: Any] = ["case": goldenCase.name, "steps": goldenCase.steps, "texts": texts]
            guard let data = try? JSONSerialization.data(withJSONObject: document,
                                                         options: [.prettyPrinted, .sortedKeys,
                                                                   .withoutEscapingSlashes]) else { continue }
            do {
                try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
                try (data + Data("\n".utf8)).write(to: outDir.appendingPathComponent("\(goldenCase.name).json"),
                                                   options: .atomic)
                written += 1
                check("bridge subagents golden \(goldenCase.name) (\(goldenCase.steps.count) steps)", true)
            } catch {
                check("bridge subagents golden \(goldenCase.name)", false, "\(error)")
            }
        }
        check("bridge subagents golden writes one file per case", written == cases.count,
              "wrote \(written) of \(cases.count)")
    }

    /// The stripped real transcript must give Claude Code's own figures: 180666 tokens and 1347582 ms.
    private static func checkSubagentTranscript(samplesDir: URL) {
        let path = samplesDir.deletingLastPathComponent()
            .appendingPathComponent("fixtures/agent-aefa466a22bcab1ca.jsonl").path
        let stats = SubagentTranscript.stats(atPath: path)
        check("the real subagent transcript sums 180666 tokens", stats.tokens == 180666, "\(stats.tokens ?? -1)")
        check("the real subagent transcript spans 1347582 ms", stats.elapsedMS == 1347582,
              "\(stats.elapsedMS ?? -1)")
        let expected = SubagentTranscript.path(
            agentId: "aefa466a22bcab1ca", sessionId: "60fe5f43-e3b2-49c2-a809-71a1fe59e70a",
            sessionTranscript: "/Users/x/.claude/projects/-p/60fe5f43-e3b2-49c2-a809-71a1fe59e70a.jsonl",
            explicit: nil)
        check("a SubagentStop without a transcript path derives one beside the session transcript",
              expected == "/Users/x/.claude/projects/-p/60fe5f43-e3b2-49c2-a809-71a1fe59e70a/subagents/agent-aefa466a22bcab1ca.jsonl",
              expected ?? "nil")
        check("a missing transcript yields no numbers",
              SubagentTranscript.stats(atPath: path + ".absent") == AgentRunStats())
        // A running transcript has no last stamp yet, so its elapsed runs from the first stamp to now.
        let synthetic = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vj-running-\(UUID().uuidString.prefix(6)).jsonl")
        let lines = #"{"type":"user","timestamp":"2026-12-10T00:00:00.000Z"}"# + "\n"
            + #"{"type":"assistant","timestamp":"2026-12-10T00:00:30.000Z","message":{"usage":{"input_tokens":41000,"output_tokens":200}}}"# + "\n"
        try? Data(lines.utf8).write(to: synthetic)
        defer { try? FileManager.default.removeItem(at: synthetic) }
        let at = Date(timeIntervalSince1970: 1_796_860_992) // 2026-12-10T00:03:12Z
        check("a running transcript measures elapsed from its first stamp to the clock",
              SubagentTranscript.runningStats(atPath: synthetic.path, now: at)
                == AgentRunStats(tokens: 41_200, elapsedMS: 192_000),
              "\(SubagentTranscript.runningStats(atPath: synthetic.path, now: at))")
        check("a missing running transcript yields no numbers",
              SubagentTranscript.runningStats(atPath: path + ".absent", now: at) == AgentRunStats())
        let meta = SubagentTranscript.meta(in: Data(#"{"agentType":"Explore","description":"From the meta file","parentAgentId":"p"}"#.utf8))
        check("a meta file gives a row its type, description, and parent",
              meta == AgentMeta(type: "Explore", description: "From the meta file", parentAgentId: "p"),
              "\(String(describing: meta))")
        check("the meta path sits beside the session transcript",
              SubagentTranscript.metaPath(agentId: "a1", sessionId: "s",
                                          sessionTranscript: "/p/s.jsonl", explicit: nil)
                == "/p/s/subagents/agent-a1.meta.json")
    }

    /// The Remote Machine bridge turns the same hook samples into the same reply, echo, and one-liner posts.
    private static func writeConversationGolden(to samplesDir: URL) {
        let outDir = samplesDir.deletingLastPathComponent().appendingPathComponent("bridge-golden/conversation")
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let names = [
            "remote-006-UserPromptSubmit.json",
            "remote-010-Stop.json",
            "local-run2-005-Notification.json",
            "doc-s21-001-PreCompact.json",
            "doc-s21-002-PostCompact.json",
            "doc-s21-003-StopFailure.json",
        ]
        let partsPerOp = TelegramOutbox.budget - TelegramOutbox.askReserve
        var written = 0
        for name in names {
            guard let data = try? Data(contentsOf: samplesDir.appendingPathComponent(name)),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let body = root["body"] as? [String: Any],
                  let bodyData = try? JSONSerialization.data(withJSONObject: body),
                  let event = try? HookEvent.decode(from: bodyData) else { continue }
            var posts: [[String: Any]] = []
            func post(_ parts: [String], silent: Bool, html: Bool) {
                posts.append(["parts": parts, "silent": silent, "html": html])
            }
            switch event.kind {
            case .userPromptSubmit(let prompt):
                guard let shown = PromptText.display(prompt) else { continue }
                let parts = PromptEchoes.htmlParts(shown)
                for start in stride(from: 0, to: parts.count, by: partsPerOp) {
                    post(Array(parts[start..<min(start + partsPerOp, parts.count)]), silent: true, html: true)
                }
            case .stop(let message):
                guard let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                let parts = TelegramHTML.parts(message)
                for start in stride(from: 0, to: parts.count, by: partsPerOp) {
                    post(Array(parts[start..<min(start + partsPerOp, parts.count)]), silent: false, html: true)
                }
            case .notification(_, let type):
                if type == "idle_prompt" {
                    post(["⏳ Waiting for your input"], silent: false, html: false)
                } else if type == "permission_prompt" {
                    post(["🔐 Waiting for permission"], silent: false, html: false)
                } else {
                    continue
                }
            case .stopFailure(let error):
                post(["⚠️ Error: " + (error ?? "unknown")], silent: false, html: false)
            case .preCompact:
                post(["🗜 Compacting the conversation"], silent: true, html: false)
            case .postCompact:
                post(["✅ Compaction finished"], silent: true, html: false)
            default:
                continue
            }
            let document: [String: Any] = ["sample": name, "posts": posts]
            guard let payload = try? JSONSerialization.data(withJSONObject: document,
                                                            options: [.prettyPrinted, .sortedKeys,
                                                                      .withoutEscapingSlashes]) else { continue }
            do {
                try (payload + Data("\n".utf8)).write(to: outDir.appendingPathComponent(name),
                                                      options: .atomic)
                written += 1
            } catch {
                check("bridge conversation golden \(name)", false, "\(error)")
            }
        }
        check("bridge conversation golden writes one file per sample", written == names.count,
              "wrote \(written) of \(names.count)")
        writeConversationTurnsGolden(to: outDir)
    }

    private static func writeTopicsGolden(to outDir: URL) {
        let sid = "f80bd79a-5dc6-4513-b162-dd6f365c2b43"
        let deep = "/home/juniper/a/b/c/deep/folder"
        let hundred = String(repeating: "n", count: 100)
        let longDir = "/home/juniper/Downloads/a/b/" + String(repeating: "d", count: 30)
        let titleInputs: [(host: String, home: String, path: String?, custom: String?, sessionName: String?)] = [
            ("Local", "/Users/x", "/Users/x/Downloads/ai-artifacts", nil, nil),
            ("Local", "/Users/x", "/Users/x", "Mine", "Casual greeting"),
            ("Local", "/Users/x", "/Users/xavier/proj", nil, "Casual greeting"),
            ("Local", "/Users/x/", "/Users/x/proj", "  ", nil),
            ("10.98.99.100", "/home/juniper", deep, hundred, nil),
            ("10.98.99.100", "/home/juniper", deep, String(repeating: "n", count: 118), nil),
            ("10.98.99.100", "/home/juniper", "/private/var/folders/sq/T/vjs19/work/proj", hundred, nil),
            ("10.98.99.100", "/home/juniper", deep, String(repeating: "x", count: 200), nil),
            ("10.98.99.100", "/home/juniper", deep, String(repeating: "b", count: 100) + "👨‍👩‍👧‍👦", nil),
            ("10.98.99.100", "/home/juniper", "/home/juniper/Downloads/ai-artifacts/vibe-jump/app/Sources/VibeJump/Telegram/Bridge/Topics/Naming/Golden",
             nil, "Kết nối USB-C trên TV Samsung qua cổng HDMI và cách khắc phục lỗi không nhận tín hiệu"),
            ("Local", "/home/juniper", longDir, String(repeating: "n", count: 108), nil),
            ("Local", "/home/juniper", "/home/juniper", nil, nil),
            ("Local", "/home/juniper", "/opt", nil, nil),
            ("10.98.99.100", "/home/juniper", "/home/juniper/proj", nil, nil),
            ("Local", "/home/juniper", nil, nil, nil),
        ]
        let titles: [[String: Any]] = titleInputs.map { input in
            let shown = input.path.map { TopicNaming.abbreviate($0, home: input.home) } ?? ""
            let name = TopicNaming.name(sessionId: sid, custom: input.custom, sessionName: input.sessionName)
            return ["host": input.host, "home": input.home, "path": input.path ?? NSNull(),
                    "session_id": sid, "custom": input.custom ?? NSNull(), "session_name": input.sessionName ?? NSNull(),
                    "title": TopicNaming.title(host: input.host, path: shown, name: name)]
        }
        let openingInputs: [(version: String?, model: String?, effort: String?, path: String)] = [
            ("2.1.339", "claude-combo-opus-5-5", "xhigh", "~/Downloads/ai-artifacts"),
            (nil, nil, nil, "~/proj"),
            ("2.1.337", "Sonnet 5.5", nil, "~/proj"),
            (nil, nil, "high", "/private/tmp/scratch"),
            ("2.1.337", nil, "medium", ""),
        ]
        let openings: [[String: Any]] = openingInputs.map { input in
            let opening = TopicOpening(version: input.version, model: input.model, effort: input.effort, path: input.path)
            return ["version": input.version ?? NSNull(), "model": input.model ?? NSNull(), "effort": input.effort ?? NSNull(),
                    "path": input.path, "text": opening.text, "complete": opening.complete]
        }
        let document: [String: Any] = ["case": "naming", "titles": titles, "openings": openings]
        do {
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: document,
                                                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try (data + Data("\n".utf8)).write(to: outDir.appendingPathComponent("naming.json"), options: .atomic)
            check("bridge golden topics naming (\(titles.count) titles, \(openings.count) openings)", true)
        } catch {
            check("bridge golden topics naming", false, "\(error)")
        }
    }

    private static func bridgeBody(_ name: String, session: String, cwd: String, transcript: String,
                                   _ extra: [String: Any] = [:]) -> [String: Any] {
        var object: [String: Any] = ["hook_event_name": name, "session_id": session, "cwd": cwd, "transcript_path": transcript]
        object.merge(extra) { _, new in new }
        return object
    }

    private static func bridgeGoldenCases() -> [GoldenCase] {
        let projectCwd = "/work/project"
        let projectTranscript = "/work/project/transcript.jsonl"
        let compactSession = "00000000-0000-4000-8000-000000000021"
        let compactCwd = "/tmp/scratch"
        let compactTranscript = "/home/user/.claude/projects/-tmp-scratch/\(compactSession).jsonl"
        let bashSession = "a1b2c3d4-0000-4000-8000-000000000001"
        let agentSession = "b2c3d4e5-0000-4000-8000-000000000002"
        let taskSession = "c3d4e5f6-0000-4000-8000-000000000003"
        let planSession = "d4e5f6a7-0000-4000-8000-000000000004"

        func stepper(session: String, cwd: String, transcript: String) -> (String, [String: Any]) -> [String: Any] {
            { name, extra in bridgeBody(name, session: session, cwd: cwd, transcript: transcript, extra) }
        }
        let compactStep = stepper(session: compactSession, cwd: compactCwd, transcript: compactTranscript)
        let bashStep = stepper(session: bashSession, cwd: projectCwd, transcript: projectTranscript)
        let agentStep = stepper(session: agentSession, cwd: projectCwd, transcript: projectTranscript)
        let taskStep = stepper(session: taskSession, cwd: projectCwd, transcript: projectTranscript)
        let planStep = stepper(session: planSession, cwd: projectCwd, transcript: projectTranscript)

        let bashCommand = "sleep 15; echo BG-DONE-4711"
        let bashInput: [String: Any] = ["command": bashCommand, "description": "Sleep then print", "run_in_background": true]
        let notification = "<task-notification>\n<task-id>bt1</task-id>\n<status>completed</status>\n<summary>Background command \"Sleep then print\" completed (exit code 0)</summary>\n</task-notification>"
        let agentInput: [String: Any] = ["description": "fg echo", "subagent_type": "general-purpose"]
        let planText = "## Plan\n\n1. Add the formatter.\n2. Test it."
        let planInput: [String: Any] = ["plan": planText, "planFilePath": "/home/user/.claude/plans/plan-ask.md"]

        return [
            GoldenCase(name: "plain-turn", steps: [
                .sample("local-012-UserPromptSubmit.json"),
                .sample("local-013-Stop.json"),
            ]),
            GoldenCase(name: "permission-ask", steps: [
                .sample("local-001-UserPromptSubmit.json"),
                .sample("local-002-PreToolUse.json"),
                .sample("local-003-PermissionRequest.json"),
                .sample("local-004-PostToolUse.json"),
                .sample("local-005-Stop.json"),
            ]),
            GoldenCase(name: "plan-ask", steps: [
                .synthesized(planStep("UserPromptSubmit", ["prompt": "plan the change"])),
                .synthesized(planStep("PreToolUse", ["tool_name": "ExitPlanMode", "tool_input": planInput, "tool_use_id": "call-plan"])),
                .synthesized(planStep("PermissionRequest", ["tool_name": "ExitPlanMode", "tool_input": planInput, "tool_use_id": "call-plan"])),
                .synthesized(planStep("PostToolUse", ["tool_name": "ExitPlanMode", "tool_input": planInput,
                                                      "tool_response": ["plan": planText], "tool_use_id": "call-plan"])),
                .synthesized(planStep("Stop", ["last_assistant_message": "Plan approved.", "background_tasks": []])),
            ]),
            GoldenCase(name: "question", steps: [
                .sample("s04-ask-perm-001-UserPromptSubmit.json"),
                .sample("s04-ask-perm-002-PreToolUse.json"),
                .sample("s04-ask-perm-003-PermissionRequest.json"),
                .sample("s04-ask-perm-004-PostToolUse.json"),
                .sample("s04-ask-perm-005-Stop.json"),
            ]),
            GoldenCase(name: "session-end", steps: [
                .sample("local-012-UserPromptSubmit.json"),
                .sample("local-013-Stop.json"),
                .sample("local-014-SessionEnd.json"),
            ]),
            GoldenCase(name: "compaction", steps: [
                .synthesized(compactStep("UserPromptSubmit", ["prompt": "compact please"])),
                .sample("doc-s21-001-PreCompact.json"),
                .sample("doc-s21-001-PreCompact.json"),
                .sample("doc-s21-002-PostCompact.json"),
                .synthesized(compactStep("Stop", ["last_assistant_message": "ok"])),
            ]),
            GoldenCase(name: "background-bash", steps: [
                .synthesized(bashStep("UserPromptSubmit", ["prompt": "run the sleep in the background and end your turn"])),
                .synthesized(bashStep("PreToolUse", ["tool_name": "Bash", "tool_input": bashInput, "tool_use_id": "call-bg-bash"])),
                .synthesized(bashStep("PostToolUse", ["tool_name": "Bash", "tool_input": bashInput,
                                                      "tool_response": ["stdout": "", "backgroundTaskId": "bt1"],
                                                      "tool_use_id": "call-bg-bash"])),
                .synthesized(bashStep("Stop", ["last_assistant_message": "Started it.",
                                               "background_tasks": [["id": "bt1", "type": "shell", "status": "running",
                                                                     "description": "Sleep then print", "command": bashCommand]]])),
                .synthesized(bashStep("UserPromptSubmit", ["prompt": notification])),
                .synthesized(bashStep("PreToolUse", ["tool_name": "Read", "tool_input": ["file_path": "/work/tasks/bt1.output"],
                                                     "tool_use_id": "call-read"])),
                .synthesized(bashStep("PostToolUse", ["tool_name": "Read", "tool_input": ["file_path": "/work/tasks/bt1.output"],
                                                     "tool_response": ["content": "BG-DONE-4711"], "tool_use_id": "call-read"])),
                .synthesized(bashStep("Stop", ["last_assistant_message": "It printed BG-DONE-4711.", "background_tasks": []])),
            ]),
            GoldenCase(name: "subagent", steps: [
                .synthesized(agentStep("UserPromptSubmit", ["prompt": "run one agent"])),
                .synthesized(agentStep("PreToolUse", ["tool_name": "Agent", "tool_input": agentInput, "tool_use_id": "call-fg"])),
                .synthesized(agentStep("SubagentStart", ["agent_id": "a-fg", "agent_type": "general-purpose"])),
                .synthesized(agentStep("SubagentStop", ["agent_id": "a-fg", "agent_type": "general-purpose"])),
                .synthesized(agentStep("PostToolUse", ["tool_name": "Agent", "tool_input": agentInput,
                                                       "tool_response": ["agentId": "a-fg", "status": "completed"],
                                                       "tool_use_id": "call-fg"])),
                .synthesized(agentStep("UserPromptSubmit", ["prompt": "<agent-message from=\"a-fg\">\n[Subagent hand-back]\nreport\n</agent-message>"])),
                .synthesized(agentStep("Stop", ["last_assistant_message": "The agent finished.", "background_tasks": []])),
            ]),
            GoldenCase(name: "tasks", steps: [
                .synthesized(taskStep("UserPromptSubmit", ["prompt": "track the work"])),
                .synthesized(taskStep("TaskCreated", ["task_id": "t1", "task_subject": "Sweep logs"])),
                .synthesized(taskStep("TaskCreated", ["task_id": "t2", "task_subject": "Write notes"])),
                .synthesized(taskStep("TaskCompleted", ["task_id": "t1", "task_subject": "Sweep logs"])),
                .synthesized(taskStep("TaskCompleted", ["task_id": "t2", "task_subject": "Write notes"])),
                .synthesized(taskStep("Stop", ["last_assistant_message": "done", "background_tasks": []])),
            ]),
        ]
    }

    private static func bridgeGoldenDocument(_ goldenCase: GoldenCase, samplesDir: URL) -> Data? {
        var table = SessionTable()
        var key: SessionKey?
        var steps: [[String: Any]] = []
        for (index, step) in goldenCase.steps.enumerated() {
            var sample: String?
            let body: [String: Any]
            switch step {
            case .sample(let name):
                guard let data = try? Data(contentsOf: samplesDir.appendingPathComponent(name)),
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let parsed = root["body"] as? [String: Any] else { return nil }
                sample = name
                body = parsed
            case .synthesized(let parsed):
                body = parsed
            }
            guard let bodyData = try? JSONSerialization.data(withJSONObject: body),
                  let event = try? HookEvent.decode(from: bodyData) else { return nil }
            if key == nil { key = SessionKey(host: SessionKey.local, sessionId: event.sessionId) }
            let change = table.apply(HookRequest(source: HookSource(), event: event,
                                                 receivedAt: Date(timeIntervalSinceReferenceDate: Double(index))))
            guard let key, let record = table.records[key] else { return nil }
            let tasks: Any = record.work.taskSummary ?? NSNull()
            var entry: [String: Any] = [
                "body": body,
                "expect": [
                    "phase": record.phase.label,
                    "status": record.status.label,
                    "finishes": change?.finishes ?? false,
                    "running": record.work.runningBackground,
                    "tasks": tasks,
                ],
            ]
            if let sample { entry["sample"] = sample }
            steps.append(entry)
        }
        guard !steps.isEmpty else { return nil }
        let document: [String: Any] = ["case": goldenCase.name, "steps": steps]
        guard let data = try? JSONSerialization.data(withJSONObject: document,
                                                     options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return data + Data("\n".utf8)
    }
}
